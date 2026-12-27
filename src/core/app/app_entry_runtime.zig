const std = @import("std");
const profile_paths = @import("../shared/profile_paths.zig");
const doctor_areas = @import("../cli/doctor_areas.zig");
const agents = @import("../agents/agents.zig");
const builtin = @import("builtin");
const app_session_runtime = @import("app_session_runtime.zig");
const app_lifecycle = @import("app_lifecycle.zig");
const auto_upgrade = @import("../upgrade/auto_upgrade.zig");
const acp_runner = @import("../cli/acp_runner.zig");
const cli_surface = @import("../cli/cli_surface.zig");
const debug_trace = @import("../shared/debug_trace.zig");
const types = @import("../shared/types.zig");
const config_runtime = @import("../config/config_runtime.zig");
const output_contracts = @import("../output/output_contracts.zig");
const credentials = @import("../auth/credentials.zig");
const process_provider = @import("../execution/process_provider.zig");
const gateway_provider = @import("../gateway/gateway_provider.zig");
const provider_set = @import("../gateway/provider_set.zig");
const host = @import("../hosts/host.zig");
const host_target = @import("../hosts/target.zig");
const io_mod = @import("../shared/io.zig");
const text_utils = @import("../shared/text_utils.zig");
const crash_panic = @import("crash_panic.zig");
const trace_report = @import("trace_report.zig");
const prompt_policy = @import("../config/prompt_policy.zig");
const terminal_env = @import("../shared/terminal_env.zig");
const vt_emulator = @import("../terminal/engine.zig");
const ui_terminal = @import("../../ui/terminal/terminal.zig");
const program_status = @import("../../ui/terminal/program_status.zig");
const skill_contract = @import("../skills/skill_contract.zig");
const command_specs = @import("../slash_commands/command_specs.zig");
const context_contract = @import("../workspace/context_contract.zig");
const mode_registry = @import("../modes/mode_registry.zig");
const mcp_contract = @import("../mcp/mcp_contract.zig");
const mcp_health = @import("../mcp/health.zig");
const mcp_host = @import("../mcp_host/host.zig");
const mcp_verbs = @import("../mcp_host/verbs.zig");
const tool_set_contract = @import("../tooling/tool_set.zig");
const update_target = @import("../upgrade/update_target.zig");
const upgrade_helpers = @import("../upgrade/upgrade_helpers.zig");
const app_control_runtime = @import("app_control_runtime.zig");
const test_builtin_gateway = if (builtin.is_test)
    @import("../../builtins/gateway.zig")
else
    struct {};
const test_builtin_commands = if (builtin.is_test)
    @import("../../builtins/commands.zig")
else
    struct {};

const Allocator = std.mem.Allocator;

pub const Config = struct {
    version: []const u8 = "",
    revision: []const u8 = "",
    /// The build's number on main, or 0 when unknown
    /// (`update_target.CurrentBuild.build`).
    build_number: u32 = 0,
    build_channel: update_target.Channel = .stable,
    auth_mode: credentials.AuthMode = .local,
    command_catalog: command_specs.TopLevelRegistry,
    default_model: []const u8,
    default_agent_step_limit: usize,
    models_path: []const u8,
    gateway_retry_count: usize,
    gateway_chat_url: []const u8,
    gateway_provider: gateway_provider.Provider,
    provider_set: provider_set.Set,
    process_provider: process_provider.Provider = process_provider.unavailable_provider,
    url_opener: host.UrlOpener,
    secret_store: host.SecretStore,
    prompt_policy: prompt_policy.Policy,
    skill_root_policy: skill_contract.RootPolicy,
    ignored_list_entries: []const []const u8,
    max_list_entries: usize,
    max_read_file_bytes: usize,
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

pub const RunOutcome = union(enum) {
    returned,
    exit: u8,
};

const BeforeInteractiveResult = union(enum) {
    interactive: cli_surface.InteractiveLaunch,
    returned,
    exit: u8,
};

const RunIfRequestedFn = *const fn (?*anyopaque, Allocator, []const [:0]const u8, cli_surface.Config) anyerror!cli_surface.RunResult;
const GetenvFn = *const fn (?*anyopaque, []const u8) ?[]const u8;
const WriteFn = *const fn (?*anyopaque, []const u8) anyerror!void;
const FormatUnexpectedErrorFn = *const fn ([]u8, anyerror) anyerror![]const u8;
/// The last argument is the one fd the new program inherits, if any: the read
/// end of the control dir's key pipe.
const ReplaceProcessFn = *const fn (
    ?*anyopaque,
    std.Io,
    std.process.ReplaceOptions,
    ?i32,
) std.process.ReplaceError;
const RunDeps = struct {
    cli_ctx: ?*anyopaque = null,
    run_if_requested: RunIfRequestedFn = if (host_target.is_wasm)
        unavailableCliDispatch
    else
        runIfRequestedDefault,
    env_ctx: ?*anyopaque = null,
    getenv: GetenvFn = getenvDefault,
    stderr_ctx: ?*anyopaque = null,
    write_stderr: WriteFn = writeRealStderr,
    stdout_ctx: ?*anyopaque = null,
    write_stdout: WriteFn = writeRealStdout,
    format_unexpected_error: FormatUnexpectedErrorFn = formatUnexpectedError,
    replace_ctx: ?*anyopaque = null,
    replace_process: ReplaceProcessFn = replaceWithIo,
};

fn runWithDeps(comptime App: type, alloc: Allocator, args: []const [:0]const u8, cfg: Config, deps: RunDeps) !RunOutcome {
    var launch: cli_surface.InteractiveLaunch = .{};
    defer launch.deinit(alloc);

    const before = try runBeforeInteractiveWithDeps(alloc, args, cfg, deps);
    switch (before) {
        .interactive => |value| launch = value,
        .returned => return .returned,
        .exit => |code| return .{ .exit = code },
    }

    var app: App = undefined;
    return runInteractiveWithDeps(App, false, &app, alloc, &launch, cfg.auth_mode, deps);
}

/// Arms the crash record for an interactive run before any of its setup runs, so
/// a panic in that setup still saves a record. A CLI command arms nothing, and a
/// panic in it saves no record.
pub fn armCrashRecord(cfg: Config, args: []const [:0]const u8) void {
    if (!cli_surface.isInteractiveInvocation(cfg.command_catalog, args)) return;
    if (io_mod.homeDir()) |home| crash_panic.prepare(home);
}

pub fn runBeforeInteractive(alloc: Allocator, args: []const [:0]const u8, cfg: Config) !BeforeInteractiveResult {
    const run_result = cli_surface.runIfRequested(alloc, args, cliSurfaceConfig(cfg)) catch |err| switch (err) {
        error.UnknownCliCommand => return .{ .exit = output_contracts.usage_exit_code },
        else => return commandFailure(.{}, err),
    };

    return beforeInteractiveResultFromRunResult(alloc, run_result, benchEnabled());
}

fn runBeforeInteractiveWithDeps(alloc: Allocator, args: []const [:0]const u8, cfg: Config, deps: RunDeps) !BeforeInteractiveResult {
    const run_result = deps.run_if_requested(deps.cli_ctx, alloc, args, cliSurfaceConfig(cfg)) catch |err| switch (err) {
        error.UnknownCliCommand => return .{ .exit = output_contracts.usage_exit_code },
        else => return commandFailure(deps, err),
    };

    return beforeInteractiveResultFromRunResult(alloc, run_result, deps.getenv(deps.env_ctx, "FX_BENCH") != null);
}

fn beforeInteractiveResultFromRunResult(alloc: Allocator, run_result: cli_surface.RunResult, bench: bool) BeforeInteractiveResult {
    switch (run_result) {
        .interactive => |launch| {
            if (bench) {
                var mutable_launch = launch;
                mutable_launch.deinit(alloc);
                return .returned;
            }
            return .{ .interactive = launch };
        },
        .handled_success => return .returned,
        .handled_failure => return .{ .exit = 1 },
        .handled_exit => |code| return if (code == 0) .returned else .{ .exit = code },
    }
}

fn benchEnabled() bool {
    if (comptime builtin.link_libc) {
        return std.c.getenv("FX_BENCH") != null;
    }
    return io_mod.getenv("FX_BENCH") != null;
}

/// `app` is uninitialized storage that must stay valid until the process
/// exits: interactive shutdown stops background threads without joining them,
/// so they can still reach the app after this returns.
pub fn runInteractive(comptime App: type, app: *App, alloc: Allocator, launch: *cli_surface.InteractiveLaunch, auth_mode: credentials.AuthMode) !RunOutcome {
    return runInteractiveWithDeps(App, false, app, alloc, launch, auth_mode, .{});
}

/// Runs the interactive product without native CLI dispatch, process replacement,
/// or a worker thread. Single-threaded hosts must arrange cooperative prompt work.
pub fn runInteractiveCooperative(comptime App: type, alloc: Allocator, launch: *cli_surface.InteractiveLaunch, auth_mode: credentials.AuthMode) !RunOutcome {
    var app: App = undefined;
    return runInteractiveWithDeps(App, true, &app, alloc, launch, auth_mode, .{});
}

fn unavailableCliDispatch(_: ?*anyopaque, _: Allocator, _: []const [:0]const u8, _: cli_surface.Config) anyerror!cli_surface.RunResult {
    return error.UnknownCliCommand;
}

/// The exit for an interactive launch whose app could not start.
fn initFailure(deps: RunDeps, launch: *cli_surface.InteractiveLaunch, alloc: Allocator, err: anyerror) anyerror!RunOutcome {
    // This thread is the main loop's: the only one besides agents' workers
    // that reads an agent (design section 10).
    agents.markLoopThread();
    if (isTerminalHangUp(err)) return .returned;
    switch (err) {
        error.NotATerminal => {
            writeStderr(deps, "fx requires an interactive terminal (TTY).\n");
            return .{ .exit = 1 };
        },
        error.DumbTerminal => {
            writeStderr(deps, "fx: TERM=dumb can't show the interactive session; use fx ask, or run fx in a terminal that supports cursor movement\n");
            return .{ .exit = 1 };
        },
        error.TerminalTooLarge => {
            writeStderr(deps, ui_terminal.too_large_message);
            return .returned;
        },
        error.RecordingStartFailed,
        error.RecordingDiskFull,
        error.RecordingFileTooBig,
        error.RecordingAccessDenied,
        error.RecordingReadOnly,
        error.RecordingPathUnsafe,
        => {
            writeStderr(deps, recordingStartMessage(err));
            return .{ .exit = 1 };
        },
        error.ControlKeyNotSocket => {
            writeStderr(deps, "fx: --control-key-fd must name one end of a Unix socket pair; a pipe or a file could expose the key while fx starts\n");
            return .{ .exit = 2 };
        },
        error.ControlKeyUnreadable, error.ControlKeyInvalid => {
            writeStderr(deps, "fx: --control-key-fd must give 64 hex digits and then end; fx reads it once at startup\n");
            return .{ .exit = 2 };
        },
        error.ControlProtectFailed => {
            writeStderr(deps, "fx: --control-dir could not stop other processes from reading fx's memory, so control is not started\n");
            return .{ .exit = 1 };
        },
        error.ControlDirUnsafe => {
            writeStderr(deps, "fx: --control-dir needs a folder path other than /\n");
            return .{ .exit = 2 };
        },
        error.NoRememberedSession => {
            writeStderr(deps, "fx: no remembered session for this workspace; choose one with fx -r or fx --resume <id>\n");
            return .{ .exit = 1 };
        },
        error.RememberedSessionUnavailable => {
            writeStderr(deps, "fx: the remembered session ID could not be read; choose one with fx -r or fx --resume <id>\n");
            return .{ .exit = 1 };
        },
        error.NoSavedSessions => {
            writeStderr(deps, "fx: no saved sessions for this workspace.\n");
            return .{ .exit = 1 };
        },
        error.NoReadableSessions => {
            // The unreadable sessions can belong to any workspace, so only
            // the absence of a readable one is tied to this workspace.
            writeStderr(deps, "fx: no readable saved sessions for this workspace, and some saved sessions are unreadable; run `" ++ doctor_areas.Area.command(.sessions) ++ "` for recovery guidance.\n");
            return .{ .exit = 1 };
        },
        error.SessionNotFound => {
            writeStderr(deps, "fx: saved session not found.\n");
            return .{ .exit = 1 };
        },
        error.SessionBusy => {
            writeStderr(deps, "fx: another fx process may be using this session (running or suspended); check other terminals or run jobs, then use fg or quit that process\n");
            return .{ .exit = 1 };
        },
        error.SessionLockUnsupported => {
            writeStderr(deps, "fx: the filesystem cannot provide the required session lock\n");
            return .{ .exit = 1 };
        },
        error.SessionAuthorityBoundaryUnavailable,
        error.SessionCommitBoundaryUnavailable,
        => {
            writeStderr(deps, "fx: a saved session has an unfinished update that could not be recovered; run `" ++ doctor_areas.Area.command(.sessions) ++ "` to identify the affected session\n");
            return .{ .exit = 1 };
        },
        error.OneOffSessionNotResumable => {
            writeStderr(deps, "fx: subagent child sessions cannot be resumed directly; message the named agent from its parent session\n");
            return .{ .exit = 1 };
        },
        error.InvalidSessionFormat => {
            if (launch.resume_refusal) |reason| {
                const message = alloc.print("fx: this session can't be converted (InvalidSessionFormat): {s}\n", .{reason}) catch null;
                defer if (message) |text| alloc.free(text);
                writeStderr(deps, message orelse "fx: this session can't be converted (InvalidSessionFormat)\n");
            } else writeStderr(deps, "fx: saved session is unreadable. Run `" ++ doctor_areas.Area.command(.sessions) ++ "`; if it is recoverable, use `fx session recover <id>`.\n");
            return .{ .exit = 1 };
        },
        error.UnsupportedSessionSchema => {
            writeStderr(deps, "fx: saved session uses an unsupported version and cannot be resumed by this fx build.\n");
            return .{ .exit = 1 };
        },
        error.RetargetedAdditionalDirectory => {
            writeStderr(deps, "fx: an inherited --add-dir folder changed during update restart, so fx quit instead of restarting.\n");
            return .{ .exit = 1 };
        },
        else => {
            // A storage fault is named (D29).
            if (v2StorageFaultMessage(err)) |message| {
                writeStderr(deps, message);
                return .{ .exit = 1 };
            }
            reportUnexpectedInteractiveError(deps, err);
            return err;
        },
    }
}

fn firstFrameCommitted(comptime App: type, app: *const App) bool {
    if (comptime @hasField(App, "shell")) {
        if (comptime @hasField(@TypeOf(app.shell), "has_committed_frame")) {
            return app.shell.has_committed_frame;
        }
    }
    return true;
}

fn runInteractiveWithDeps(comptime App: type, comptime cooperative: bool, app: *App, alloc: Allocator, launch: *cli_surface.InteractiveLaunch, auth_mode: credentials.AuthMode, deps: RunDeps) !RunOutcome {
    var resume_requested = launch.requested_resume != null;
    // NO_COLOR keeps the session and removes its colors. Set before
    // the session starts any other thread.
    if (terminal_env.noColor()) vt_emulator.colors_enabled = false;
    if (comptime @hasDecl(App, "readControlKeyInput")) {
        App.readControlKeyInput(alloc, &launch.modifiers) catch |err| return initFailure(deps, launch, alloc, err);
    }
    app.* = App.init(alloc, launch, auth_mode) catch |first_err| fresh: {
        // An update relaunched a session that had no turn, which v2 never
        // saved (D2): the new build opens a fresh session instead (D81).
        if (first_err == error.SessionNotFound and launch.upgrade_relaunch != null) {
            debug_trace.logf("session", "event=upgrade_relaunch_fresh_session reason=SessionNotFound", .{});
            if (launch.requested_resume) |*target| target.deinit(alloc);
            launch.requested_resume = null;
            resume_requested = false;
            if (App.init(alloc, launch, auth_mode)) |started| break :fresh started else |err| return initFailure(deps, launch, alloc, err);
        }
        return initFailure(deps, launch, alloc, first_err);
    };
    // `App.init` built the app in a local and copied it here: whatever holds
    // a pointer to the app needs this address instead.
    if (@hasDecl(App, "rebindAfterInit")) app.rebindAfterInit(&app.main_agent);
    var app_needs_deinit = true;
    defer if (app_needs_deinit) {
        if (comptime cooperative) {
            app.deinit();
        } else {
            var shutdown = app.shutdownForProcessExit(null);
            defer shutdown.deinit(alloc);
            if (app_lifecycle.claimExitLines()) writeLastWords(deps, shutdown.dropped_prompts);
            if (shutdown.failure) |err| reportShutdownFailure(deps, err);
        }
    };
    if (comptime !cooperative) {
        if (resume_requested) app.startResumedSessionWarmup();
        if (@hasDecl(App, "configureNotifications")) try app.configureNotifications(&app.main_agent);
        if (@hasDecl(App, "playStartupSound") and launch.upgrade_relaunch == null) app.playStartupSound();
        if (@hasDecl(App, "startAutoUpgrade")) app.startAutoUpgrade();
        if (@hasDecl(App, "startFileIndex")) app.startFileIndex();
        // No chat's worker thread starts here: each starts with its chat's
        // first work (`app_process_runtime.startWorkerForWork`).
        if (@hasDecl(App, "launchStartupInstances")) app.launchStartupInstances();
        app.startModelCacheWarmup();
        if (resume_requested and @hasDecl(App, "startPendingResume") and firstFrameCommitted(App, app)) {
            app.startPendingResume(&app.main_agent);
        }
    }
    // A cooperative host paints the resumed session's first frame during the
    // resume (`commitStartupResumeReplayAnchor`), so the resend queued here
    // waits for it, as the native branch's call does.
    if (comptime cooperative) {
        if (resume_requested and @hasDecl(App, "startPendingResume") and firstFrameCommitted(App, app)) {
            app.startPendingResume(&app.main_agent);
        }
    }

    app.run() catch |err| {
        // The terminal hung up: its input closed, or a frame write failed
        // because it hung up (`error.TerminalHungUp` from the frame sink).
        const hung_up = isTerminalHangUp(err);
        if (err == error.TerminalHungUp) {
            debug_trace.logf("core", "interactive run ended: the terminal hung up during a frame write", .{});
        }
        // Before the terminal is released, which puts back SIGHUP's default
        // action: a closed window with a turn running ends fx here.
        if (comptime !cooperative and @hasDecl(App, "closeOnHangup")) {
            if (hung_up) app.closeOnHangup();
        }
        // Saved before the terminal is released, while the renderer state the
        // report reads is still the one that failed.
        const report: CrashReportOutcome = if (comptime !cooperative and @hasDecl(App, "writeCrashReport")) saveCrashReport(App, app, err) else .skipped;
        defer report.deinit(app.alloc);
        releaseTerminalNamed(App, app);
        if (hung_up) {
            app_needs_deinit = false;
            if (comptime cooperative) {
                app.deinit();
            } else {
                var shutdown = app.shutdownForProcessExit(null);
                defer shutdown.deinit(alloc);
                if (shutdown.failure) |failure| {
                    reportShutdownFailure(deps, failure);
                    return .{ .exit = 1 };
                }
            }
            return .returned;
        }
        reportUnexpectedInteractiveError(deps, err);
        reportCrashReport(deps, report);
        return err;
    };
    if (comptime !cooperative and @hasDecl(App, "hasPendingCloseSignal") and @hasDecl(App, "presentCloseSignalExit")) {
        if (app.hasPendingCloseSignal()) {
            app_needs_deinit = false;
            app.presentCloseSignalExit();
            return .returned;
        }
    }
    var relaunch_request: ?auto_upgrade.RelaunchRequest = if (comptime cooperative)
        null
    else if (comptime @hasDecl(App, "takeUpgradeRelaunchRequest"))
        app.takeUpgradeRelaunchRequest()
    else
        null;
    // The control dir crosses the relaunch with the same key, before the
    // shutdown below closes it. When it cannot, fx quits instead of starting
    // a new fx that no controller could reach.
    var control_handoff: ?app_control_runtime.Handoff = null;
    defer if (control_handoff) |*handoff| handoff.deinit(alloc);
    if (comptime !cooperative and @hasDecl(App, "takeControlHandoff")) {
        if (relaunch_request != null) switch (app.takeControlHandoff()) {
            .off => {},
            .ready => |handoff| control_handoff = handoff,
            .failed => |err| {
                debug_trace.logf("upgrade", "event=relaunch_skipped reason=control_handoff_failed err={s}", .{@errorName(err)});
                writeStderr(deps, "fx: update installed, but fx could not hand its control dir to the new version, so it quit instead of restarting.\n");
                relaunch_request = null;
            },
        };
    }
    var upgrade_args: [][]u8 = &.{};
    defer cli_surface.freeArgs(alloc, upgrade_args);
    if (relaunch_request != null) {
        const copied: app_session_runtime.Runtime(App).UpgradeRestartArgsError![][]u8 =
            if (comptime @hasField(App, "launch_args")) blk: {
                validateUpgradeAddDirs(App, app, alloc, app.launch_args) catch |err| break :blk err;
                break :blk app_session_runtime.Runtime(App).upgradeRestartArgs(app, alloc);
            } else app_session_runtime.Runtime(App).upgradeRestartArgs(app, alloc);
        upgrade_args = copied catch |err| blk: {
            const msg = switch (err) {
                error.InstancePermissionModeConflict => "fx: update installed, but the session's permission modes, profile, or workspace folders changed from the restart flags, so fx quit instead of restarting.\n",
                error.OutOfMemory => "fx: update installed, but fx could not copy its launch flags to the new version, so it quit instead of restarting.\n",
            };
            debug_trace.logf("upgrade", "event=relaunch_skipped reason=restart_args_failed err={s}", .{@errorName(err)});
            writeStderr(deps, msg);
            relaunch_request = null;
            break :blk &.{};
        };
    }
    var folder_relaunch: ?app_session_runtime.FolderRelaunch = if (comptime cooperative)
        null
    else if (comptime @hasDecl(App, "takeSessionFolderRelaunch"))
        app.takeSessionFolderRelaunch()
    else
        null;
    // Frees the restart's launch prompt and flags on every return: a restart
    // that starts replaces the process and never returns.
    defer if (folder_relaunch) |*relaunch| relaunch.deinit(alloc);
    // A quit the user chose removes the terminal's resume record. A relaunch
    // keeps it, since the process and its pid continue. A hang-up or a signal
    // never reaches this line.
    if (!cooperative and relaunch_request == null) {
        debug_trace.logf("shutdown", "stage_begin name=exit_records_clear", .{});
        if (comptime @hasDecl(App, "clearProgramResume")) {
            if (folder_relaunch == null) app.clearProgramResume();
        }
    }
    var upgrade_env = if (relaunch_request != null) upgradeRelaunchEnviron(App, app, alloc) else null;
    defer if (upgrade_env) |*env| env.deinit();
    const upgrade: ?Upgrade = if (relaunch_request) |*request| .{
        .request = request,
        .control = control_handoff,
        .environ = if (upgrade_env) |*env| env else null,
        .args = upgrade_args,
    } else null;
    app_needs_deinit = false;
    const shutdown: app_session_runtime.ShutdownOutcome = if (comptime cooperative) blk: {
        app.deinit();
        break :blk .{};
    } else app.shutdownForProcessExit(upgrade);
    // The next fx takes over the status record an update restart kept only once the exec below starts it, so every
    // return from here quits. The terminal is given back by now, so a failed write leaves no one to tell.
    defer if (app_lifecycle.takeKeptStatusRecord()) deps.write_stdout(deps.stdout_ctx, program_status.clear_sequence) catch {};
    // The exit's last words appear once: a close signal from here on ends fx
    // at once, and its handler writes them when this did not take them first
    // (`app_lifecycle.claimExitLines`).
    const writes_last_words = cooperative or app_lifecycle.claimExitLines();
    if (writes_last_words) writeLastWords(deps, shutdown.dropped_prompts);
    const handoff_value = shutdown.handoff;
    if (shutdown.failure) |err| {
        if (handoff_value) |value| {
            var handoff = value;
            handoff.deinit(alloc);
        }
        reportShutdownFailure(deps, err);
        if (folder_relaunch) |*relaunch| writeFolderRelaunchSkipped(alloc, deps, relaunch, error.SessionNotSaved);
        return .{ .exit = 1 };
    }
    if (upgrade) |restart| {
        // Before the exec, which never returns when it starts the new fx.
        if (folder_relaunch) |*relaunch| writeFolderRelaunchSkipped(alloc, deps, relaunch, error.UpdateRestartsInstead);
        if (handoff_value) |value| {
            var handoff = value;
            defer handoff.deinit(alloc);
            var args: UpgradeArgs = undefined;
            if (args.build(alloc, restart, handoff.session_id)) |argv| {
                defer alloc.free(argv);
                const replace_err = deps.replace_process(deps.replace_ctx, io_mod.getIo(), .{
                    .argv = argv,
                    .environ_map = restart.environ,
                }, restart.keepFd());
                writeUpgradeRelaunchFailure(deps, replace_err, handoff.session_id);
            } else |err| writeUpgradeRelaunchFailure(deps, err, handoff.session_id);
        } else {
            writeStderr(
                deps,
                "fx: update installed, but no validated resume handoff was available. Your conversation remains on disk; run `" ++ doctor_areas.Area.command(.sessions) ++ "`.\n",
            );
        }
        return .{ .exit = 1 };
    }
    if (folder_relaunch) |*relaunch| {
        // The restart opens another session, so the resume command for this
        // one is not shown; it is saved, and the picker lists it.
        if (handoff_value) |value| {
            var handoff = value;
            handoff.deinit(alloc);
        }
        relaunchInSessionFolder(App, alloc, deps, relaunch);
        return .{ .exit = 1 };
    }
    if (handoff_value) |value| {
        var handoff = value;
        defer handoff.deinit(alloc);
        var message_buffer: [512]u8 = undefined;
        const message = (if (comptime @hasDecl(App, "formatResumeHandoff"))
            App.formatResumeHandoff(&message_buffer, handoff.session_id)
        else
            formatResumeHandoff(&message_buffer, handoff.session_id)) catch return .returned;
        debug_trace.logf("shutdown", "stage_begin name=resume_line_write", .{});
        if (writes_last_words) deps.write_stdout(deps.stdout_ctx, message) catch {};
    }
    debug_trace.logf("shutdown", "exit_ready", .{});
    return .returned;
}

/// The exit's own end of its last words, before the resume line: the notices no frame showed, which the exit kept
/// as it began (`app_lifecycle.OwedNotices`), then the line for the prompts it dropped.
fn writeLastWords(deps: RunDeps, prompts: app_lifecycle.ExitPrompts) void {
    const owed = app_lifecycle.keptOwedNotices();
    // fx is on its way out and the terminal is already restored, so a failed write has no one left to tell.
    if (owed.len > 0) deps.write_stdout(deps.stdout_ctx, owed) catch {};
    writeUnsentPrompts(deps, prompts);
}

/// Says which prompts the exit dropped, on the resume line's stream and
/// before it, so none is dropped in silence (RULES D9).
fn writeUnsentPrompts(deps: RunDeps, prompts: app_lifecycle.ExitPrompts) void {
    var buffer: [app_lifecycle.exit_prompts_line_max_bytes]u8 = undefined;
    const text = app_lifecycle.unsentPromptsLine(&buffer, prompts) orelse return;
    // fx is on its way out and the terminal is already restored, so a failed write has no one left to tell.
    deps.write_stdout(deps.stdout_ctx, text) catch {};
}

/// Gives the terminal back on an error path, before the shutdown that follows: restoring a terminal can wait, so
/// the trace names the step first. It keeps the close handlers, as the exit's own release does: the bounded exit
/// that follows removes them once it took its end, so a close signal until then still cuts it
/// (`tests/tla/tui_close/TuiClose.tla` KeyExit).
fn releaseTerminalNamed(comptime App: type, app: *App) void {
    debug_trace.logf("shutdown", "stage_begin name=terminal_release", .{});
    if (comptime @hasDecl(App, "releaseTerminalForProcessExit")) {
        app.releaseTerminalForProcessExit();
    } else {
        app.releaseTerminal();
    }
}

fn reportShutdownFailure(deps: RunDeps, err: anyerror) void {
    var buffer: [256]u8 = undefined;
    var plain_buf: [96]u8 = undefined;
    const text = std.mem.print(&buffer, "fx: couldn't save the session: {s}\n", .{types.plainErrorText(@errorName(err), &plain_buf)}) catch
        "fx: couldn't save the session\n";
    writeStderr(deps, text);
}

/// Marks every fd above stderr close-on-exec before the relaunch replaces
/// the process: the standard library's `Io.Threaded` keeps a cached
/// `/dev/null` fd without close-on-exec, so each relaunch kept one more.
/// A relaunch passes on only argv and stdio.
fn markFdsCloseOnExec() void {
    if (comptime builtin.target.os.tag != .linux) return;
    const linux = std.os.linux;
    const rc = linux.close_range(3, @bitCast(@as(u32, std.math.maxInt(u32))), .{ .UNSHARE = false, .CLOEXEC = true });
    const err = linux.errno(rc);
    if (err != .SUCCESS) debug_trace.logf("upgrade", "event=relaunch_cloexec_failed errno={s}", .{@tagName(err)});
}

test "a relaunch marks inherited fds close-on-exec" {
    if (comptime builtin.target.os.tag != .linux) return error.SkipZigTest;
    const linux = std.os.linux;
    const open_rc = linux.open("/dev/null", .{ .ACCMODE = .RDWR }, 0);
    try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(open_rc));
    const fd: i32 = @intCast(open_rc);
    defer _ = linux.close(fd);

    const before = linux.fcntl(fd, linux.F.GETFD, 0);
    try std.testing.expectEqual(@as(usize, 0), before & linux.FD_CLOEXEC);
    markFdsCloseOnExec();
    const after = linux.fcntl(fd, linux.F.GETFD, 0);
    try std.testing.expect(after & linux.FD_CLOEXEC != 0);
}

/// Confirms every `--add-dir=<path>` word in `args` still names the same
/// canonical directory as an available command-line entry in `app.workspace.access`.
fn validateUpgradeAddDirs(
    comptime App: type,
    app: *const App,
    alloc: Allocator,
    args: []const []const u8,
) app_session_runtime.Runtime(App).UpgradeRestartArgsError!void {
    if (comptime !@hasField(App, "workspace") or !@hasField(@FieldType(App, "workspace"), "access")) return;
    for (args) |word| {
        const path = cli_surface.addDirFromRelaunchWord(word) orelse continue;
        const canonical = (try io_mod.realFolderAlloc(alloc, path)) orelse return error.InstancePermissionModeConflict;
        defer alloc.free(canonical);
        if (!std.mem.eql(u8, canonical, path)) return error.InstancePermissionModeConflict;
        var matched = false;
        for (app.workspace.access.entries) |entry| {
            if (entry.command_line and entry.available and std.mem.eql(u8, entry.path, canonical)) {
                matched = true;
                break;
            }
        }
        if (!matched) return error.InstancePermissionModeConflict;
    }
}

const UpgradeArgs = struct {
    key_fd: [16]u8,

    /// Builds `exe`, any control handoff flags, `upgrade.args`, `resume <id> --upgrade-relaunch`,
    /// and the previous revision when present. Borrows every word (including `self.key_fd`);
    /// caller frees the returned slice.
    fn build(self: *UpgradeArgs, alloc: Allocator, upgrade: Upgrade, id: []const u8) Allocator.Error![]const []const u8 {
        const control_words: usize = if (upgrade.control != null) 4 else 0;
        const revision = upgrade.request.previousRevision();
        const revision_words: usize = if (revision != null) 1 else 0;
        const argv = try alloc.alloc([]const u8, 1 + control_words + upgrade.args.len + 3 + revision_words);
        argv[0] = upgrade.request.executablePath();
        var count: usize = 1;
        if (upgrade.control) |control| {
            const fd = std.mem.print(&self.key_fd, "{d}", .{control.read_fd}) catch unreachable;
            argv[1..5].* = .{ "--control-dir", control.root_dir, "--control-key-fd", fd };
            count = 5;
        }
        @memcpy(argv[count..][0..upgrade.args.len], upgrade.args);
        count += upgrade.args.len;
        argv[count..][0..3].* = .{ "resume", id, cli_surface.upgrade_relaunch_arg };
        count += 3;
        if (revision) |rev| {
            argv[count] = rev;
            count += 1;
        }
        return argv;
    }
};

/// The entry point owns the request, control pipe, launch args, and environment until shutdown returns.
pub const Upgrade = struct {
    request: *const auto_upgrade.RelaunchRequest,
    control: ?app_control_runtime.Handoff,
    environ: ?*const std.process.Environ.Map,
    args: []const []const u8 = &.{},

    fn keepFd(self: Upgrade) ?i32 {
        return if (self.control) |control| control.read_fd else null;
    }

    /// Freeze the session ID and all exec storage before teardown can free them.
    fn prepareDeadline(self: Upgrade, arena: Allocator, id: []const u8) !app_lifecycle.DeadlineRestart {
        var args: UpgradeArgs = undefined;
        const words = try args.build(arena, self, id);
        const argv = try arena.allocSentinel(?[*:0]const u8, words.len, null);
        for (words, 0..) |word, i| argv[i] = (try arena.dupeSentinel(u8, word, 0)).ptr;
        const env = self.environ orelse &(try io_mod.cloneEnvironMap(arena));
        const block = try env.createPosixBlock(arena, .{});
        return .{ .argv = argv, .envp = block.slice, .keep_fd = self.keepFd(), .replace = replaceAtDeadline };
    }
};

pub fn deadlineRestart(arena: Allocator, upgrade: ?Upgrade, session_id: ?[]const u8, save_failure: ?anyerror) app_lifecycle.RestartPlan {
    const restart = upgrade orelse return .none;
    if (save_failure != null or session_id == null) return .unavailable;
    const prepared = restart.prepareDeadline(arena, session_id.?) catch |err| {
        debug_trace.logf("upgrade", "event=deadline_relaunch_unavailable err={s}", .{@errorName(err)});
        return .unavailable;
    };
    return .{ .ready = prepared };
}

test "deadline restart owns its arguments and environment and requires a valid handoff" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var request: auto_upgrade.RelaunchRequest = .{ .executable_path_len = 7, .previous_revision_len = 3 };
    @memcpy(request.executable_path_buf[0..7], "/bin/fx");
    @memcpy(request.previous_revision_buf[0..3], "abc");
    var env = std.process.Environ.Map.init(std.testing.allocator);
    defer env.deinit();
    try env.put("HOME", "/example");
    var id = "before".*;
    var root = "/control".*;
    const upgrade: Upgrade = .{ .request = &request, .control = .{ .root_dir = &root, .read_fd = 27 }, .environ = &env };
    const alloc = arena.allocator();
    try std.testing.expect(deadlineRestart(alloc, null, &id, null) == .none);
    try std.testing.expect(deadlineRestart(alloc, upgrade, null, null) == .unavailable);
    try std.testing.expect(deadlineRestart(alloc, upgrade, &id, error.InputOutput) == .unavailable);
    const plan = deadlineRestart(alloc, upgrade, &id, null);
    try std.testing.expect(plan == .ready);
    @memset(&id, 'x');
    @memset(&root, 'x');
    @memset(&request.executable_path_buf, 'x');
    @memset(&request.previous_revision_buf, 'x');
    env.clearRetainingCapacity();
    const expected = [_][]const u8{ "/bin/fx", "--control-dir", "/control", "--control-key-fd", "27", "resume", "before", "--upgrade-relaunch", "abc" };
    try std.testing.expectEqual(expected.len, plan.ready.argv.len);
    for (expected, plan.ready.argv) |arg, actual| try std.testing.expectEqualStrings(arg, std.mem.span(actual.?));
    try std.testing.expectEqual(@as(?i32, 27), plan.ready.keep_fd);
    try std.testing.expectEqualStrings("HOME=/example", std.mem.span(plan.ready.envp[0].?));
}

test "deadline restart preserves and owns upgrade launch flags and fails closed on OOM" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var request: auto_upgrade.RelaunchRequest = .{ .executable_path_len = 7, .previous_revision_len = 3 };
    @memcpy(request.executable_path_buf[0..7], "/bin/fx");
    @memcpy(request.previous_revision_buf[0..3], "abc");
    var env = std.process.Environ.Map.init(std.testing.allocator);
    defer env.deinit();
    var id = "before".*;
    var flag0 = "--ask".*;
    var flag1 = "--permission-mode=ask".*;
    var flag2 = "--no-additional-dirs".*;
    const raw_args = [_][]const u8{ &flag0, &flag1, &flag2 };
    const upgrade: Upgrade = .{
        .request = &request,
        .control = null,
        .environ = &env,
        .args = &raw_args,
    };
    const plan = deadlineRestart(arena.allocator(), upgrade, &id, null);
    try std.testing.expect(plan == .ready);
    @memset(&flag0, 'x');
    @memset(&flag1, 'x');
    @memset(&flag2, 'x');
    const expected = [_][]const u8{ "/bin/fx", "--ask", "--permission-mode=ask", "--no-additional-dirs", "resume", "before", "--upgrade-relaunch", "abc" };
    try std.testing.expectEqual(expected.len, plan.ready.argv.len);
    for (expected, plan.ready.argv) |want, got| try std.testing.expectEqualStrings(want, std.mem.span(got.?));

    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });
    try std.testing.expect(deadlineRestart(failing.allocator(), upgrade, "before", null) == .unavailable);
}

test "UpgradeArgs.build handles more than nine arguments without truncation" {
    const alloc = std.testing.allocator;
    var request: auto_upgrade.RelaunchRequest = .{ .executable_path_len = 7, .previous_revision_len = 3 };
    @memcpy(request.executable_path_buf[0..7], "/bin/fx");
    @memcpy(request.previous_revision_buf[0..3], "abc");
    var many: [20][]const u8 = undefined;
    for (&many) |*slot| slot.* = "--ask";
    var root = "/ctrl".*;
    var builder: UpgradeArgs = undefined;
    const argv = try builder.build(alloc, .{
        .request = &request,
        .control = .{ .root_dir = &root, .read_fd = 9 },
        .environ = null,
        .args = &many,
    }, "sess");
    defer alloc.free(argv);
    try std.testing.expectEqual(@as(usize, 29), argv.len);
    try std.testing.expectEqualStrings("/bin/fx", argv[0]);
    try std.testing.expectEqualStrings("--control-dir", argv[1]);
    try std.testing.expectEqualStrings("9", argv[4]);
    for (argv[5..25]) |arg| try std.testing.expectEqualStrings("--ask", arg);
    try std.testing.expectEqualStrings("resume", argv[25]);
    try std.testing.expectEqualStrings("sess", argv[26]);
    try std.testing.expectEqualStrings("--upgrade-relaunch", argv[27]);
    try std.testing.expectEqualStrings("abc", argv[28]);
}

test "upgradeRestartArgs preserves chosen owner mode and refuses widening siblings" {
    const ChosenAgent = struct {
        permission_mode: ?types.PermissionMode = null,
        permission_mode_chosen: bool = false,
        session_grants: void = {},
        role: enum { instance, subagent } = .instance,
        root_instance: ?*@This() = null,
        child_run: ?void = null,
        profile: struct { profile: struct { name: []const u8 = "main" } = .{} } = .{},
    };
    const ChosenChild = struct { agent: ChosenAgent };
    const ChosenApp = struct {
        alloc: Allocator = std.testing.allocator,
        screen_owner: ?*ChosenAgent = null,
        permission_engine: struct { mode: types.PermissionMode = .ask } = .{},
        permission_state: struct {} = .{},
        launch_args: []const []const u8 = &.{},
        launch_permission_override: ?types.PermissionMode = null,
        workspace: struct { launch_dir_removed: bool = false } = .{},
        instances: struct { first_open: bool = true, seed: struct { profile_name: ?[]const u8 = null } = .{} } = .{},
        child_agents: struct { items: []const *ChosenChild = &.{} } = .{},
        main_agent: ChosenAgent = .{},
    };
    const alloc = std.testing.allocator;
    const Session = app_session_runtime.Runtime(ChosenApp);

    var app: ChosenApp = .{
        .launch_args = &.{ "--full-access", "--model=x" },
        .launch_permission_override = .yolo,
        .main_agent = .{ .permission_mode = .yolo, .permission_mode_chosen = false },
    };
    const unchosen = try Session.upgradeRestartArgs(&app, alloc);
    defer cli_surface.freeArgs(alloc, unchosen);
    try std.testing.expectEqual(@as(usize, 2), unchosen.len);
    try std.testing.expectEqualStrings("--full-access", unchosen[0]);
    try std.testing.expectEqualStrings("--model=x", unchosen[1]);

    // Switching the owning instance to ask appends --permission-mode=ask even if a
    // focused subagent holds a looser mode.
    app.main_agent.permission_mode = .ask;
    app.main_agent.permission_mode_chosen = true;
    var sub_child: ChosenChild = .{ .agent = .{
        .permission_mode = .yolo,
        .role = .subagent,
        .root_instance = &app.main_agent,
    } };
    app.screen_owner = &sub_child.agent;
    const chosen = try Session.upgradeRestartArgs(&app, alloc);
    defer cli_surface.freeArgs(alloc, chosen);
    try std.testing.expectEqual(@as(usize, 3), chosen.len);
    try std.testing.expectEqualStrings("--permission-mode=ask", chosen[2]);

    // A looser override (--full-access) is refused when an open sibling runs in ask.
    var restricted_sibling: ChosenChild = .{ .agent = .{ .permission_mode = .ask, .role = .instance } };
    app.main_agent.permission_mode = .yolo;
    app.main_agent.permission_mode_chosen = false;
    app.screen_owner = &app.main_agent;
    app.child_agents = .{ .items = &.{&restricted_sibling} };
    try std.testing.expectError(error.InstancePermissionModeConflict, Session.upgradeRestartArgs(&app, alloc));

    // A stricter override (--ask) does not widen a looser sibling and succeeds.
    app.launch_args = &.{"--ask"};
    app.launch_permission_override = .ask;
    app.main_agent.permission_mode = .ask;
    restricted_sibling.agent.permission_mode = .yolo;
    const narrowed = try Session.upgradeRestartArgs(&app, alloc);
    defer cli_surface.freeArgs(alloc, narrowed);
    try std.testing.expectEqual(@as(usize, 1), narrowed.len);
    try std.testing.expectEqualStrings("--ask", narrowed[0]);

    // A closed main_agent does not trigger a spurious conflict for a looser sibling.
    app.instances.first_open = false;
    app.launch_args = &.{"--full-access"};
    app.launch_permission_override = .yolo;
    app.screen_owner = &restricted_sibling.agent;
    const closed_main = try Session.upgradeRestartArgs(&app, alloc);
    defer cli_surface.freeArgs(alloc, closed_main);
    try std.testing.expectEqual(@as(usize, 1), closed_main.len);
    try std.testing.expectEqualStrings("--full-access", closed_main[0]);

    // An explicit --profile launch flag is refused when the resumed instance runs a different profile.
    app.launch_args = &.{"--profile=writer"};
    app.launch_permission_override = null;
    app.instances.seed.profile_name = "writer";
    restricted_sibling.agent.profile.profile.name = "reviewer";
    try std.testing.expectError(error.InstancePermissionModeConflict, Session.upgradeRestartArgs(&app, alloc));

    // When the resumed instance runs the same explicit profile, restart succeeds.
    restricted_sibling.agent.profile.profile.name = "writer";
    const same_profile = try Session.upgradeRestartArgs(&app, alloc);
    defer cli_surface.freeArgs(alloc, same_profile);
    try std.testing.expectEqual(@as(usize, 1), same_profile.len);
    try std.testing.expectEqualStrings("--profile=writer", same_profile[0]);

    // A subagent with an explicit narrowing override, or an open sibling with an
    // unpreserved session-scoped permission choice, blocks restart when no global
    // override enforces it; an inheriting subagent on an unchanged sibling does not.
    var narrowed_sub: ChosenChild = .{ .agent = .{ .permission_mode = .ask, .role = .subagent, .root_instance = &restricted_sibling.agent } };
    app.child_agents = .{ .items = &.{ &restricted_sibling, &narrowed_sub } };
    app.instances.first_open = true;
    app.screen_owner = &app.main_agent;
    app.main_agent.permission_mode = .yolo;
    app.instances.seed.profile_name = null;
    try std.testing.expectError(error.InstancePermissionModeConflict, Session.upgradeRestartArgs(&app, alloc));
    narrowed_sub.agent.permission_mode = null;
    restricted_sibling.agent.permission_mode = .ask;
    restricted_sibling.agent.permission_mode_chosen = true;
    try std.testing.expectError(error.InstancePermissionModeConflict, Session.upgradeRestartArgs(&app, alloc));
    restricted_sibling.agent.permission_mode_chosen = false;
    const inheriting_sub = try Session.upgradeRestartArgs(&app, alloc);
    defer cli_surface.freeArgs(alloc, inheriting_sub);
    try std.testing.expectEqual(@as(usize, 1), inheriting_sub.len);

    // Removing a launch --add-dir directory during the session blocks restart.
    app.workspace.launch_dir_removed = true;
    try std.testing.expectError(error.InstancePermissionModeConflict, Session.upgradeRestartArgs(&app, alloc));
}

test "validateUpgradeAddDirs rejects symlink aliases, missing folders, and unmatched roots" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(std.testing.io, "approved", .default_dir);
    try tmp.dir.symLink(std.testing.io, "approved", "alias", .{ .is_directory = true });
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const approved = try std.Io.Dir.path.join(alloc, &.{ root, "approved" });
    defer alloc.free(approved);
    const alias = try std.Io.Dir.path.join(alloc, &.{ root, "alias" });
    defer alloc.free(alias);
    const alias_z = try alloc.dupeSentinel(u8, alias, 0);
    defer alloc.free(alias_z);

    // `parseInteractiveLaunch` stores the canonical path for an existing symlink `--add-dir`.
    var parsed = try cli_surface.parseInteractiveLaunch(alloc, &.{ "--add-dir", alias_z }, test_builtin_commands.top_level_registry);
    var launch = switch (parsed) {
        .interactive => |v| v,
        .noninteractive => |*v| {
            v.deinit(alloc);
            return error.TestExpectedInteractiveLaunch;
        },
    };
    defer launch.deinit(alloc);
    try std.testing.expectEqualStrings(approved, cli_surface.addDirFromRelaunchWord(launch.modifiers.relaunch_args[0]).?);
    try std.testing.expectEqual(@as(?[]const u8, null), cli_surface.addDirFromRelaunchWord("--ask"));

    const Entry = struct { path: []const u8, command_line: bool, available: bool };
    const WsApp = struct {
        workspace: struct { access: struct { entries: []const Entry } },
    };
    const approved_arg = try std.mem.concat(alloc, u8, &.{ "--add-dir=", approved });
    defer alloc.free(approved_arg);
    const alias_arg = try std.mem.concat(alloc, u8, &.{ "--add-dir=", alias });
    defer alloc.free(alias_arg);

    const ok_app: WsApp = .{ .workspace = .{ .access = .{ .entries = &.{.{ .path = approved, .command_line = true, .available = true }} } } };
    try validateUpgradeAddDirs(WsApp, &ok_app, alloc, &.{ "--ask", approved_arg });
    try std.testing.expectError(error.InstancePermissionModeConflict, validateUpgradeAddDirs(WsApp, &ok_app, alloc, &.{alias_arg}));
    const saved_only: WsApp = .{ .workspace = .{ .access = .{ .entries = &.{.{ .path = approved, .command_line = false, .available = true }} } } };
    try std.testing.expectError(error.InstancePermissionModeConflict, validateUpgradeAddDirs(WsApp, &saved_only, alloc, &.{approved_arg}));
    const unavailable: WsApp = .{ .workspace = .{ .access = .{ .entries = &.{.{ .path = approved, .command_line = true, .available = false }} } } };
    try std.testing.expectError(error.InstancePermissionModeConflict, validateUpgradeAddDirs(WsApp, &unavailable, alloc, &.{approved_arg}));
    try std.testing.expectError(error.InstancePermissionModeConflict, validateUpgradeAddDirs(WsApp, &ok_app, alloc, &.{"--add-dir=/no/such/fx-dir"}));
}

test "an upgrade relaunch refuses to restart instead of dropping flags when allocation fails" {
    const base_alloc = std.testing.allocator;
    var saw_copy_skip = false;
    var saw_build_fail = false;
    for (0..12) |fail_index| {
        var failing = std.testing.FailingAllocator.init(base_alloc, .{ .fail_index = fail_index });
        var capture = TestCapture.init(.{ .interactive = .{} });
        defer capture.deinit();
        capture.resume_handoff_id = "session-123";
        capture.upgrade_relaunch_path = "/tmp/fx-upgraded";
        capture.resume_token_kept = false;
        capture.launch_args = &.{ "--ask", "--provider-strict" };
        var launch: cli_surface.InteractiveLaunch = .{};
        var app: TestApp = undefined;
        _ = runInteractiveWithDeps(TestApp, false, &app, failing.allocator(), &launch, .local, capture.deps()) catch |err|
            try std.testing.expectEqual(error.OutOfMemory, err);
        if (capture.replace_calls > 0) {
            try std.testing.expectEqual(@as(usize, 6), capture.replace_arg_count);
            try std.testing.expectEqualStrings("--ask", capture.replaceArg(1));
            try std.testing.expectEqualStrings("--provider-strict", capture.replaceArg(2));
        } else if (std.mem.find(u8, capture.stderr.written(), "could not copy its launch flags") != null) {
            saw_copy_skip = true;
        } else if (std.mem.find(u8, capture.stderr.written(), "relaunch failed") != null) {
            saw_build_fail = true;
        }
    }
    try std.testing.expect(saw_copy_skip);
    try std.testing.expect(saw_build_fail);
}

const Replacement = union(enum) {
    standard: struct { io: std.Io, options: std.process.ReplaceOptions },
    prepared: *const app_lifecycle.DeadlineRestart,
};

fn replaceWithIo(_: ?*anyopaque, zio: std.Io, options: std.process.ReplaceOptions, keep_fd: ?i32) std.process.ReplaceError {
    return replaceProcessDefault(.{ .standard = .{ .io = zio, .options = options } }, keep_fd);
}

fn replaceAtDeadline(restart: *const app_lifecycle.DeadlineRestart) void {
    const err = replaceProcessDefault(.{ .prepared = restart }, restart.keep_fd);
    debug_trace.logf("upgrade", "event=deadline_relaunch_failed err={s}", .{@errorName(err)});
}

fn replaceProcessDefault(replacement: Replacement, keep_fd: ?i32) std.process.ReplaceError {
    markFdsCloseOnExec();
    if (keep_fd) |fd| try keepAcrossExec(fd);
    switch (replacement) {
        .standard => |launch| return std.process.replace(launch.io, launch.options),
        .prepared => |launch| {
            // The main thread may be blocked in I/O. Use only the prebuilt vectors here.
            const rc = std.c.execve(launch.argv[0].?, launch.argv.ptr, launch.envp.ptr);
            debug_trace.logf("upgrade", "event=deadline_exec_failed errno={s}", .{@tagName(std.posix.errno(rc))});
            return error.SystemResources;
        },
    }
}

/// Lets `fd` alone cross the exec: every other fd is close-on-exec by then.
fn keepAcrossExec(fd: i32) error{SystemResources}!void {
    if (std.c.fcntl(fd, std.c.F.SETFD, @as(c_int, 0)) != 0) return error.SystemResources;
}

test "a relaunch keeps only the key pipe's read end across the exec" {
    var fds: [2]std.c.fd_t = undefined;
    try std.testing.expectEqual(@as(c_int, 0), std.c.pipe(&fds));
    defer for (fds) |fd| {
        _ = std.c.close(fd);
    };
    for (fds) |fd| _ = std.c.fcntl(fd, std.c.F.SETFD, @as(c_int, std.c.FD_CLOEXEC));
    markFdsCloseOnExec();
    try keepAcrossExec(fds[0]);
    try std.testing.expectEqual(@as(c_int, 0), std.c.fcntl(fds[0], std.c.F.GETFD, @as(c_int, 0)) & std.c.FD_CLOEXEC);
    try std.testing.expect(std.c.fcntl(fds[1], std.c.F.GETFD, @as(c_int, 0)) & std.c.FD_CLOEXEC != 0);
}

/// Starts fx again as `fx <launch flags> --resume <id>` in the session's
/// folder, which the picker's folder question chose (D112). The launch then
/// reads that folder's settings, instructions, skills, hooks, and MCP
/// servers, as any launch there does, but keeps this launch's flags and the
/// permission mode in use (`FolderRelaunch.restartArgs`). Returns only when
/// the start failed, after it says how to resume by hand.
fn relaunchInSessionFolder(comptime App: type, alloc: Allocator, deps: RunDeps, relaunch: *const app_session_runtime.FolderRelaunch) void {
    // First, so every way the restart can fail prints it too (RULES D9).
    writeUnsentLaunchPrompt(alloc, deps, relaunch);
    const zio = io_mod.getIo();
    var exe_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    // As the upgrade relaunch reads it: once an update renamed the new fx over
    // this one's file, Linux names it "<path> (deleted)", and the restart
    // starts the fx installed at the path.
    const exe_path = upgrade_helpers.currentExecutablePath(&exe_buf) catch |err| return writeFolderRelaunchFailure(deps, err, relaunch);
    // `std.process.replace` keeps the process folder on Linux whatever its
    // `cwd` says, so the folder changes here.
    std.process.setCurrentPath(zio, relaunch.folder()) catch |err| return writeFolderRelaunchFailure(deps, err, relaunch);
    const argv = relaunch.argv(alloc, exe_path) catch |err| return writeFolderRelaunchFailure(deps, err, relaunch);
    defer alloc.free(argv);
    var relaunch_environ: ?std.process.Environ.Map = if (comptime @hasDecl(App, "putProgramResumeToken"))
        relaunchEnvironWithResumeToken(App, alloc)
    else
        null;
    defer if (relaunch_environ) |*environ| environ.deinit();
    const err = deps.replace_process(deps.replace_ctx, zio, .{
        .argv = argv,
        .environ_map = if (relaunch_environ) |*environ| environ else null,
    }, null);
    writeFolderRelaunchFailure(deps, err, relaunch);
}

/// The launch's first prompt was for another session than the one the
/// restart opens, or for none (D112), so the restart does not send it. It
/// goes to stderr, which stays in the terminal's scrollback, so it is not
/// lost (RULES D9).
fn writeUnsentLaunchPrompt(alloc: Allocator, deps: RunDeps, relaunch: *const app_session_runtime.FolderRelaunch) void {
    const prompt = relaunch.unsent_prompt orelse return;
    debug_trace.logf("input", "event=launch_prompt_unsent_on_restart named_session={} prompt_bytes={d}", .{ relaunch.unsent_named_session, prompt.len });
    const reason = relaunch.unsentReason();
    const message = alloc.print("fx: {s}:\n{f}\n", .{ reason, text_utils.terminalSafe(prompt) }) catch {
        writeStderr(deps, "fx: ");
        writeStderr(deps, reason);
        return writeStderr(deps, ".\n");
    };
    defer alloc.free(message);
    writeStderr(deps, message);
}

/// The exit does not run the folder restart the question asked for (D112),
/// for `reason`, so it says what a failed restart says: the launch prompt it
/// would not have sent, how to resume the session from its folder, and that
/// the prompt it would have sent was not sent (RULES D9).
fn writeFolderRelaunchSkipped(alloc: Allocator, deps: RunDeps, relaunch: *const app_session_runtime.FolderRelaunch, reason: anyerror) void {
    writeUnsentLaunchPrompt(alloc, deps, relaunch);
    writeFolderRelaunchFailure(deps, reason, relaunch);
}

fn writeFolderRelaunchFailure(deps: RunDeps, err: anyerror, relaunch: *const app_session_runtime.FolderRelaunch) void {
    debug_trace.logf("session", "event=folder_relaunch_failed err={s}", .{@errorName(err)});
    var buffer: [std.Io.Dir.max_path_bytes + 512]u8 = undefined;
    var words: [128]u8 = undefined;
    const message = std.mem.print(
        &buffer,
        "fx: couldn't start again in {f}: {s}\nResume the session from that folder with:\nfx --resume {s}\n{s}",
        .{
            text_utils.terminalSafe(relaunch.folder()),
            types.plainErrorText(@errorName(err), &words),
            relaunch.sessionId(),
            if (relaunch.launch_prompt != null) "The launch's first prompt was not sent.\n" else "",
        },
    ) catch "fx: couldn't start again in the session's folder; run `fx --resume` there.\n";
    writeStderr(deps, message);
}

fn writeUpgradeRelaunchFailure(
    deps: RunDeps,
    err: anyerror,
    session_id: []const u8,
) void {
    debug_trace.logf("core", "upgrade relaunch failed err={s}", .{@errorName(err)});
    var buffer: [768]u8 = undefined;
    var words: [128]u8 = undefined;
    const message = std.mem.print(
        &buffer,
        "fx: update installed, but relaunch failed: {s}\nResume this session with:\nfx --resume {s}\n",
        .{ types.plainErrorText(@errorName(err), &words), session_id },
    ) catch "fx: update installed, but relaunch failed; run `" ++ doctor_areas.Area.command(.install) ++ "`.\n";
    writeStderr(deps, message);
}

/// The environment the relaunch starts with: the current one plus the program
/// resume token the App keeps. Null when there is no token, or when the copy or
/// the put fails, so the relaunch then starts with the process environment alone.
fn relaunchEnvironWithResumeToken(comptime App: type, alloc: Allocator) ?std.process.Environ.Map {
    if (comptime @hasDecl(App, "hasProgramResumeToken")) {
        if (!App.hasProgramResumeToken()) return null;
    }
    var environ = io_mod.cloneEnvironMap(alloc) catch |err| {
        traceResumeTokenDropped(err);
        return null;
    };
    const put = App.putProgramResumeToken(&environ) catch |err| {
        environ.deinit();
        traceResumeTokenDropped(err);
        return null;
    };
    if (!put) {
        environ.deinit();
        return null;
    }
    return environ;
}

/// The environment of the update restart: the process environment with what the next fx takes over, the terminal's
/// resume token and the status record this exit leaves in the terminal. Null when there is nothing to hand over, or
/// when the copy fails, so the restart then starts with the process environment alone.
fn upgradeRelaunchEnviron(comptime App: type, app: *const App, alloc: Allocator) ?std.process.Environ.Map {
    const held: ?program_status.Held = if (comptime @hasDecl(App, "programStatusForRelaunch")) app.programStatusForRelaunch() else null;
    const with_token: ?std.process.Environ.Map = if (comptime @hasDecl(App, "putProgramResumeToken")) relaunchEnvironWithResumeToken(App, alloc) else null;
    const record = held orelse return with_token;
    var environ = with_token orelse (io_mod.cloneEnvironMap(alloc) catch |err| {
        traceRelaunchStatusDropped(err);
        return null;
    });
    program_status.putRelaunchRecord(&environ, record) catch |err| traceRelaunchStatusDropped(err);
    return environ;
}

/// The next fx then writes its first status report again, as a new start does.
fn traceRelaunchStatusDropped(err: anyerror) void {
    debug_trace.logf("upgrade", "event=relaunch_status_dropped err={s}", .{@errorName(err)});
}

fn traceResumeTokenDropped(err: anyerror) void {
    debug_trace.logf("core", "upgrade relaunch keeps no program resume token err={s}", .{@errorName(err)});
}

fn cliSurfaceConfig(cfg: Config) cli_surface.Config {
    return .{
        .version = cfg.version,
        .revision = cfg.revision,
        .build_number = cfg.build_number,
        .build_channel = cfg.build_channel,
        .auth_mode = cfg.auth_mode,
        .command_catalog = cfg.command_catalog,
        .default_model = cfg.default_model,
        .default_agent_step_limit = cfg.default_agent_step_limit,
        .models_path = cfg.models_path,
        .gateway_retry_count = cfg.gateway_retry_count,
        .gateway_chat_url = cfg.gateway_chat_url,
        .gateway_provider = cfg.gateway_provider,
        .provider_set = cfg.provider_set,
        .process_provider = cfg.process_provider,
        .url_opener = cfg.url_opener,
        .secret_store = cfg.secret_store,
        .prompt_policy = cfg.prompt_policy,
        .skill_root_policy = cfg.skill_root_policy,
        .ignored_list_entries = cfg.ignored_list_entries,
        .max_list_entries = cfg.max_list_entries,
        .max_read_file_bytes = cfg.max_read_file_bytes,
        .max_read_file_lines = cfg.max_read_file_lines,
        .max_read_file_line_len = cfg.max_read_file_line_len,
        .max_command_output_bytes = cfg.max_command_output_bytes,
        .max_tool_result_bytes = cfg.max_tool_result_bytes,
        .max_history_turns = cfg.max_history_turns,
        .context_registry = cfg.context_registry,
        .mode_registry = cfg.mode_registry,
        .tool_set = cfg.tool_set,
        .inspect_mcp_profile_config = cfg.inspect_mcp_profile_config,
        .inspect_mcp_local_config = cfg.inspect_mcp_local_config,
        .load_mcp_host = cfg.load_mcp_host,
        .mcp_server_names = cfg.mcp_server_names,
        .acp_runner = cfg.acp_runner,
    };
}

fn runIfRequestedDefault(_: ?*anyopaque, alloc: Allocator, args: []const [:0]const u8, cfg: cli_surface.Config) !cli_surface.RunResult {
    return cli_surface.runIfRequested(alloc, args, cfg);
}

fn getenvDefault(_: ?*anyopaque, key: []const u8) ?[]const u8 {
    return io_mod.getenv(key);
}

fn writeRealStderr(_: ?*anyopaque, text: []const u8) !void {
    try std.Io.File.stderr().writeStreamingAll(io_mod.getIo(), text);
}

fn writeRealStdout(_: ?*anyopaque, text: []const u8) !void {
    try std.Io.File.stdout().writeStreamingAll(io_mod.getIo(), text);
}

fn formatResumeHandoff(buffer: []u8, session_id: []const u8) ![]const u8 {
    return std.mem.print(buffer, "Resume this session with:\nfx --resume {s}\n", .{session_id});
}

/// An error that ended the interactive session, in plain words
/// (`types.plainErrorText`) unless fx has a message of its own for it.
fn formatUnexpectedError(buffer: []u8, err: anyerror) ![]const u8 {
    const alloc = std.heap.c_allocator;
    if (config_runtime.configuredProviderMessage(alloc, err) catch null) |message| {
        defer alloc.free(message);
        return std.mem.print(buffer, "fx: {s}\n", .{message});
    }
    var words: [128]u8 = undefined;
    const message = terminalWriteMessage(err) orelse
        config_runtime.modelNotSelectedMessage(err) orelse
        mcp_verbs.profileConfigNotice(err) orelse
        types.plainErrorText(@errorName(err), &words);
    return std.mem.print(buffer, "fx: {s}\n", .{message});
}

/// A frame write that ended fx, in one sentence; null for any other error.
fn terminalWriteMessage(err: anyerror) ?[]const u8 {
    return switch (err) {
        // `terminal_diff.recoverPartialFrame`: a busy terminal took only part
        // of a full redraw, such as a resize's or a theme change's, and fx
        // could not keep the redraw's unsent tail owed.
        error.TerminalRedrawCut => "the terminal was too busy to take a full redraw, so fx stopped",
        // `terminal_diff.recoverPartialFrame`: fx could not follow what a
        // busy terminal took of a frame.
        error.TerminalCutShadowLost => "a busy terminal took part of a frame that fx could not follow, so fx stopped",
        // `frame_surface.FrameSurface.feedAnsiBand`: a row fx drew held bytes
        // its own terminal engine could not read.
        error.AnsiBandUnreadable => "a row fx drew held bytes that fx could not read back, so fx stopped",
        else => null,
    };
}

/// A v2 session that cannot be written at startup, in one sentence; null
/// for any other error.
fn v2StorageFaultMessage(err: anyerror) ?[]const u8 {
    return switch (err) {
        error.AccessDenied => profile_paths.displayText("fx: this session cannot be opened for writing: permission denied. Check the permissions under ~/.fx/sessions/v2, then resume again.\n"),
        error.ReadOnlyFileSystem => "fx: this session cannot be opened for writing: the disk is read-only.\n",
        error.NoSpaceLeft => "fx: this session cannot be saved: the disk is full. Free some space, then resume again.\n",
        error.FileTooBig => "fx: this session cannot be saved: a file-size limit was reached.\n",
        else => null,
    };
}

/// Why a terminal recording asked for with FX_DEBUG_RECORD could not start,
/// by the failure `record_tape.startFailure` named.
fn recordingStartMessage(err: anyerror) []const u8 {
    return switch (err) {
        error.RecordingDiskFull => "fx: unable to start terminal recording: the disk is full. Free some space, or unset FX_DEBUG_RECORD.\n",
        error.RecordingFileTooBig => "fx: unable to start terminal recording: a file-size limit was reached.\n",
        error.RecordingAccessDenied => "fx: unable to start terminal recording: permission denied.\n",
        error.RecordingReadOnly => "fx: unable to start terminal recording: the disk is read-only.\n",
        error.RecordingPathUnsafe => "fx: unable to start terminal recording: FX_RECORD must name a regular file, not a FIFO, device, or folder. Unset FX_RECORD, or name a regular file.\n",
        else => "fx: unable to start terminal recording.\n",
    };
}

/// The raw error name goes only to the trace.
fn reportUnexpectedInteractiveError(deps: RunDeps, err: anyerror) void {
    debug_trace.logf("core", "interactive error err={s}", .{@errorName(err)});
    var buffer: [1024]u8 = undefined;
    const message = deps.format_unexpected_error(&buffer, err) catch return;
    deps.write_stderr(deps.stderr_ctx, message) catch {};
}

/// The error a closed terminal leaves: nobody is left to read a crash report.
fn isTerminalHangUp(err: anyerror) bool {
    return err == error.TerminalInputClosed or err == error.TerminalHungUp;
}

/// What saving the crash report left to say. `skipped` is a hang-up, when nobody
/// is left to read a report, or an app that has no report to write.
const CrashReportOutcome = union(enum) {
    skipped,
    saved: trace_report.SavedCrashReport,
    not_saved: anyerror,

    /// Frees the saved path, which the caller owns.
    fn deinit(self: CrashReportOutcome, alloc: Allocator) void {
        if (self == .saved) alloc.free(self.saved.path);
    }
};

/// Saves the crash report for an unexpected error. A hang-up saves nothing. The
/// app's save returns the saved report, null when it has nothing to save, or the
/// error that stopped the save.
fn saveCrashReport(comptime App: type, app: *App, err: anyerror) CrashReportOutcome {
    if (isTerminalHangUp(err)) return .skipped;
    const saved: ?trace_report.SavedCrashReport = app.writeCrashReport(err) catch |save_err| return .{ .not_saved = save_err };
    const report = saved orelse return .skipped;
    // The full report is in place. A panic from here on, such as one during
    // shutdown, must not replace it with the short panic record.
    crash_panic.noteReportSaved();
    return .{ .saved = report };
}

/// Says where the crash report is, or that it could not be saved.
fn reportCrashReport(deps: RunDeps, outcome: CrashReportOutcome) void {
    switch (outcome) {
        .skipped => {},
        .saved => |saved| reportCrashReportSaved(deps, saved),
        .not_saved => |err| {
            var buffer: [512]u8 = undefined;
            writeStderr(deps, crashReportNotSavedText(&buffer, err));
        },
    }
}

/// The line that says why a crash report was not saved: the next step when fx
/// knows one, else the error's name. Error names are short, so the name always
/// fits `buffer`; the fallback is the same line without the name.
fn crashReportNotSavedText(buffer: []u8, err: anyerror) []const u8 {
    if (crashReportSaveFaultMessage(err)) |message| return message;
    return std.mem.print(buffer, "fx: crash report not saved ({s})\n", .{@errorName(err)}) catch "fx: crash report not saved\n";
}

/// The next step for a save error the person can fix, in one sentence, as
/// `v2StorageFaultMessage` gives for a session; null for any other error.
fn crashReportSaveFaultMessage(err: anyerror) ?[]const u8 {
    return switch (err) {
        error.AccessDenied => profile_paths.displayText("fx: crash report not saved: permission denied. Check the permissions under ~/.fx/diagnostics, then reproduce the error.\n"),
        error.ReadOnlyFileSystem => "fx: crash report not saved: the disk is read-only. Make it writable, then reproduce the error.\n",
        error.PrivateStatePermissionsUnsupported => "fx: crash report not saved: the disk is read-only, or does not keep private file permissions. Make it writable if it is read-only, then reproduce the error.\n",
        error.NoSpaceLeft, error.DiskQuota => "fx: crash report not saved: the disk is full. Free some space, then reproduce the error.\n",
        error.CrashRootUnsafe => profile_paths.displayText("fx: crash report not saved: ~/.fx is a link or is not a folder. fx saves only in a real ~/.fx folder, so make it one, then reproduce the error.\n"),
        error.CrashDiagnosticsUnsafe => profile_paths.displayText("fx: crash report not saved: ~/.fx/diagnostics is a link or is not a folder. Make it a folder, then reproduce the error.\n"),
        error.CrashReportFileUnsafe => profile_paths.displayText("fx: crash report not saved: ~/.fx/diagnostics/last-crash.jsonl is a link or is not a file. Remove that file, then reproduce the error.\n"),
        error.NoHomeDir => "fx: crash report not saved: HOME is not set, or is not a full path. Set HOME, then reproduce the error.\n",
        else => null,
    };
}

/// The note that follows the saved path when the disk did not confirm the save.
fn syncNote(synced: bool) []const u8 {
    return if (synced) "" else " (not synced to disk)";
}

/// Says where the crash report was saved, and that the disk did not confirm it
/// when it did not. A path too long for the buffer gives the folder instead, which
/// is always short; the trace log records the length.
fn reportCrashReportSaved(deps: RunDeps, saved: trace_report.SavedCrashReport) void {
    var buffer: [1024]u8 = undefined;
    const message = std.mem.print(&buffer, "fx: crash report saved to {s}{s}\n", .{ saved.path, syncNote(saved.synced) }) catch {
        debug_trace.logf("core", "crash report path not shown: {d} bytes do not fit the message buffer", .{saved.path.len});
        writeStderr(deps, if (saved.synced)
            profile_paths.displayText("fx: crash report saved under ~/.fx/diagnostics\n")
        else
            profile_paths.displayText("fx: crash report saved under ~/.fx/diagnostics (not synced to disk)\n"));
        return;
    };
    // Ignored on purpose: the report is saved before this line runs, and this line
    // only says where it is. If stderr is closed or broken, nothing else can tell the
    // user, and the run returns its error next.
    deps.write_stderr(deps.stderr_ctx, message) catch {};
}

fn writeStderr(deps: RunDeps, text: []const u8) void {
    deps.write_stderr(deps.stderr_ctx, text) catch {};
}

/// The status a shell reports for a process SIGPIPE ended: 128 + 13.
const output_reader_gone_exit_code: u8 = 141;

/// How a command that ended on `err` exits. One whose output reader went
/// away, as `head` does, ends quietly with SIGPIPE's status, as the commands
/// that finish before fx's I/O starts do when SIGPIPE ends them. A command whose
/// terminal hung up ends quietly with SIGHUP's status (`tests/tla/cli_hangup/CliHangup.tla`).
fn commandFailure(deps: RunDeps, err: anyerror) BeforeInteractiveResult {
    if (isTerminalHangUp(err)) {
        debug_trace.logf("core", "command ended after its terminal hung up err={t}", .{err});
        return .{ .exit = output_contracts.terminal_hung_up_exit_code };
    }
    if (err == error.OutputReaderGone) {
        debug_trace.logf("core", "command ended after its output reader went away", .{});
        return .{ .exit = output_reader_gone_exit_code };
    }
    tryWriteErrorMessage(deps, err);
    return .{ .exit = 1 };
}

/// Reports an error that ended a command, such as `fx ask`, in plain words
/// (`types.plainErrorText`). The raw name goes only to the trace.
fn tryWriteErrorMessage(deps: RunDeps, err: anyerror) void {
    debug_trace.logf("core", "command error err={t}", .{err});
    const alloc = std.heap.c_allocator;
    if (config_runtime.configuredProviderMessage(alloc, err) catch null) |message| {
        defer alloc.free(message);
        writeStderr(deps, "fx: ");
        writeStderr(deps, message);
        writeStderr(deps, "\n");
        return;
    }
    var words: [128]u8 = undefined;
    writeStderr(deps, "fx: ");
    writeStderr(deps, config_runtime.modelNotSelectedMessage(err) orelse types.plainErrorText(@errorName(err), &words));
    writeStderr(deps, "\n");
}

fn gatherNoopContextForTest(_: Allocator, _: context_contract.InitialContextInput) context_contract.ProviderError!context_contract.ProviderContext {
    return .{};
}

fn appendNoopStaticContextForTest(_: context_contract.StaticContextInput, _: Allocator, _: *std.ArrayList(@import("../shared/types.zig").ChatMessage)) context_contract.ProviderError!void {}

fn appendNoopTransientContextForTest(_: context_contract.TransientContextInput, _: Allocator, _: *std.ArrayList(@import("../shared/types.zig").ChatMessage)) context_contract.ProviderError!void {}

const test_entry_context_registry = context_contract.Registry{ .default_provider = .{
    .id = "test.entry_context",
    .gather_project_context_fn = gatherNoopContextForTest,
    .select_applicable_project_context_fn = context_contract.selectNoApplicableProjectContext,
    .append_static_fn = appendNoopStaticContextForTest,
    .append_transient_fn = appendNoopTransientContextForTest,
} };

fn noMcpConfigInspectionForTest(
    _: Allocator,
) error{OutOfMemory}!mcp_contract.ProfileConfigDiagnostic {
    return .clear;
}

fn unexpectedAcpRunForTest(_: ?*anyopaque, _: Allocator, _: acp_runner.Config) anyerror!void {
    return error.TestUnexpectedAcpRun;
}

fn testConfig() Config {
    return .{
        .version = "0.2.10",
        .command_catalog = test_builtin_commands.top_level_registry,
        .default_model = "model",
        .default_agent_step_limit = 12,
        .models_path = "/models",
        .gateway_retry_count = 2,
        .gateway_chat_url = "https://gateway/chat",
        .gateway_provider = test_builtin_gateway.provider,
        .provider_set = provider_set.gateway_only(test_builtin_gateway.provider_bundle),
        .url_opener = host.unavailable_url_opener,
        .secret_store = host.unavailable_secret_store,
        .prompt_policy = .{ .system_prompt = "system" },
        .skill_root_policy = .{ .managed_root_source = .global_fx },
        .ignored_list_entries = &.{ ".git", "zig-out" },
        .max_list_entries = 100,
        .max_read_file_bytes = 1024,
        .max_read_file_lines = 10,
        .max_read_file_line_len = 80,
        .max_command_output_bytes = 2048,
        .max_tool_result_bytes = 2048,
        .max_history_turns = 32,
        .context_registry = test_entry_context_registry,
        .mode_registry = .{ .default_mode_id = "entry" },
        .inspect_mcp_profile_config = noMcpConfigInspectionForTest,
        .acp_runner = .{ .run_fn = unexpectedAcpRunForTest },
        .tool_set = .{
            .registry = .{ .tools = &.{} },
            .order = &.{"entry_test_tool"},
            .read_only_tool_names = &.{},
        },
    };
}

var test_events: [16][]const u8 = undefined;
var test_event_count: usize = 0;
var test_init_event_buf: [128]u8 = undefined;
var active_capture: ?*TestCapture = null;
var test_sigint_count = std.atomic.Value(usize).init(0);

fn testSigintHandler(_: std.posix.SIG) callconv(.c) void {
    _ = test_sigint_count.fetchAdd(1, .seq_cst);
}

fn resetTestEvents() void {
    test_event_count = 0;
}

fn appendTestEvent(text: []const u8) void {
    test_events[test_event_count] = text;
    test_event_count += 1;
}

fn appendInitEvent(launch: *const cli_surface.InteractiveLaunch) void {
    if (launch.requested_resume) |target| {
        switch (target) {
            .pick => appendTestEvent("init:pick"),
            .last => appendTestEvent("init:last"),
            .remembered => appendTestEvent("init:remembered"),
            .id => |id| appendTestEvent(std.mem.print(&test_init_event_buf, "init:{s}", .{id}) catch "init:<invalid>"),
            .folder => appendTestEvent("init:folder"),
        }
    } else {
        appendTestEvent("init:none");
    }
}

fn expectEvents(expected: []const []const u8) !void {
    try std.testing.expectEqual(expected.len, test_event_count);
    for (expected, test_events[0..test_event_count]) |want, got| {
        try std.testing.expectEqualStrings(want, got);
    }
}

const TestCapture = struct {
    run_result: cli_surface.RunResult,
    /// The error the command run returns in place of `run_result`.
    cli_error: ?anyerror = null,
    cli_calls: usize = 0,
    seen_config: ?cli_surface.Config = null,
    stderr: std.Io.Writer.Allocating,
    stdout: std.Io.Writer.Allocating,
    bench_value: ?[]const u8 = null,
    init_error: ?anyerror = null,
    /// `init_error` fails only the first init.
    init_error_once: bool = false,
    run_error: ?anyerror = null,
    stderr_error: ?anyerror = null,
    stdout_error: ?anyerror = null,
    stderr_calls: usize = 0,
    stdout_calls: usize = 0,
    record_stderr_event: bool = false,
    record_stdout_event: bool = false,
    /// The path `TestApp.writeCrashReport` returns; null means no report is saved.
    crash_report_path: ?[]const u8 = null,
    /// The error `TestApp.writeCrashReport` returns instead of saving, when set.
    crash_report_error: ?anyerror = null,
    crash_report_synced: bool = true,
    resume_handoff_id: ?[]const u8 = null,
    /// The prompts `TestApp`'s shutdown says it dropped.
    dropped_prompts: app_lifecycle.ExitPrompts = .{},
    shutdown_failure: ?anyerror = null,
    raise_sigint_during_deinit: bool = false,
    upgrade_relaunch_path: ?[]const u8 = null,
    upgrade_previous_revision: ?[]const u8 = null,
    /// The folder restart `TestApp` hands to the exit; its prompts are owned
    /// by `std.testing.allocator`, and the exit frees them.
    folder_relaunch: ?app_session_runtime.FolderRelaunch = null,
    /// Whether `TestApp` reports a program resume token to the relaunch.
    resume_token_kept: bool = true,
    program_resume_clears: usize = 0,
    startup_sound_calls: usize = 0,
    replace_error: std.process.ReplaceError = error.InvalidExe,
    replace_calls: usize = 0,
    replace_arg_count: usize = 0,
    replace_arg_bufs: [32][128]u8 = undefined,
    replace_arg_lens: [32]usize = @splat(0),
    launch_args: []const []const u8 = &.{},
    replace_keep_fd: ?i32 = null,
    /// The control root `TestApp` hands to the relaunch, or null for no
    /// control dir.
    control_handoff_root: ?[]const u8 = null,
    control_handoff_fails: bool = false,
    replace_has_environ: bool = false,
    replace_token_buf: [128]u8 = undefined,
    /// Null when the replace options carried no OSC7577_TOKEN.
    replace_token_len: ?usize = null,
    /// The status record `TestApp` holds for the next fx of an update restart.
    relaunch_status: ?program_status.Held = null,
    /// The status record the replace options handed over; null for none.
    replace_status: ?program_status.Held = null,
    fail_unexpected_format: bool = false,

    fn init(run_result: cli_surface.RunResult) TestCapture {
        resetTestEvents();
        return .{
            .run_result = run_result,
            .stderr = .init(std.testing.allocator),
            .stdout = .init(std.testing.allocator),
        };
    }

    fn deinit(self: *TestCapture) void {
        active_capture = null;
        // A folder restart the exit never took, such as when the run failed.
        if (self.folder_relaunch) |*relaunch| relaunch.deinit(std.testing.allocator);
        self.stderr.deinit();
        self.stdout.deinit();
    }

    fn deps(self: *TestCapture) RunDeps {
        active_capture = self;
        return .{
            .cli_ctx = self,
            .run_if_requested = runIfRequestedForTest,
            .env_ctx = self,
            .getenv = getenvForTest,
            .stderr_ctx = self,
            .write_stderr = writeStderrForTest,
            .stdout_ctx = self,
            .write_stdout = writeStdoutForTest,
            .format_unexpected_error = if (self.fail_unexpected_format)
                failUnexpectedErrorFormatForTest
            else
                formatUnexpectedError,
            .replace_ctx = self,
            .replace_process = replaceProcessForTest,
        };
    }

    fn replaceArg(self: *const TestCapture, index: usize) []const u8 {
        return self.replace_arg_bufs[index][0..self.replace_arg_lens[index]];
    }

    fn replaceToken(self: *const TestCapture) ?[]const u8 {
        const len = self.replace_token_len orelse return null;
        return self.replace_token_buf[0..len];
    }
};

fn runIfRequestedForTest(ctx: ?*anyopaque, _: Allocator, _: []const [:0]const u8, cfg: cli_surface.Config) !cli_surface.RunResult {
    const capture: *TestCapture = @ptrCast(@alignCast(ctx.?));
    capture.cli_calls += 1;
    capture.seen_config = cfg;
    if (capture.cli_error) |err| return err;
    return capture.run_result;
}

fn getenvForTest(ctx: ?*anyopaque, key: []const u8) ?[]const u8 {
    const capture: *TestCapture = @ptrCast(@alignCast(ctx.?));
    if (std.mem.eql(u8, key, "FX_BENCH")) return capture.bench_value;
    return null;
}

fn writeStderrForTest(ctx: ?*anyopaque, text: []const u8) !void {
    const capture: *TestCapture = @ptrCast(@alignCast(ctx.?));
    capture.stderr_calls += 1;
    if (capture.record_stderr_event) appendTestEvent("stderr-attempt");
    if (capture.stderr_error) |err| return err;
    try capture.stderr.writer.writeAll(text);
}

fn writeStdoutForTest(ctx: ?*anyopaque, text: []const u8) !void {
    const capture: *TestCapture = @ptrCast(@alignCast(ctx.?));
    capture.stdout_calls += 1;
    if (capture.record_stdout_event) appendTestEvent("stdout-attempt");
    if (capture.stdout_error) |err| return err;
    try capture.stdout.writer.writeAll(text);
}

fn replaceProcessForTest(
    ctx: ?*anyopaque,
    _: std.Io,
    options: std.process.ReplaceOptions,
    keep_fd: ?i32,
) std.process.ReplaceError {
    const capture: *TestCapture = @ptrCast(@alignCast(ctx.?));
    capture.replace_calls += 1;
    capture.replace_keep_fd = keep_fd;
    capture.replace_arg_count = options.argv.len;
    const count = @min(options.argv.len, capture.replace_arg_bufs.len);
    for (options.argv[0..count], 0..) |arg, index| {
        if (arg.len > capture.replace_arg_bufs[index].len) {
            return error.SystemResources;
        }
        @memcpy(capture.replace_arg_bufs[index][0..arg.len], arg);
        capture.replace_arg_lens[index] = arg.len;
    }
    capture.replace_has_environ = options.environ_map != null;
    capture.replace_token_len = null;
    if (options.environ_map) |environ| {
        if (environ.get("OSC7577_TOKEN")) |value| {
            if (value.len > capture.replace_token_buf.len) return error.SystemResources;
            @memcpy(capture.replace_token_buf[0..value.len], value);
            capture.replace_token_len = value.len;
        }
        if (environ.get(program_status.relaunch_env_name)) |value| capture.replace_status = std.meta.stringToEnum(program_status.Held, value);
    }
    return capture.replace_error;
}

fn failUnexpectedErrorFormatForTest(_: []u8, _: anyerror) ![]const u8 {
    return error.TestUnexpectedErrorFormatFailed;
}

const TestApp = struct {
    alloc: Allocator = std.testing.allocator,
    main_agent: struct {} = .{},
    requested_resume: ?cli_surface.ResumeTarget = null,
    launch_args: []const []const u8 = &.{},
    terminal_released: bool = false,

    fn init(_: Allocator, launch: *cli_surface.InteractiveLaunch, _: credentials.AuthMode) !TestApp {
        appendInitEvent(launch);
        if (active_capture.?.init_error) |err| {
            if (active_capture.?.init_error_once) active_capture.?.init_error = null;
            return err;
        }

        var app = TestApp{ .launch_args = active_capture.?.launch_args };
        if (launch.requested_resume) |target| {
            app.requested_resume = target;
            launch.requested_resume = null;
        }
        return app;
    }

    fn deinit(self: *TestApp) void {
        self.releaseTerminal();
        if (self.requested_resume) |*target| target.deinit(std.testing.allocator);
        appendTestEvent("deinit");
        self.* = undefined;
    }

    fn shutdownForProcessExit(self: *TestApp, _: ?Upgrade) app_session_runtime.ShutdownOutcome {
        const handoff: ?app_session_runtime.ResumeHandoff = if (active_capture.?.resume_handoff_id) |id| blk: {
            const session_id = std.testing.allocator.dupe(u8, id) catch {
                self.deinit();
                return .{ .failure = error.OutOfMemory };
            };
            break :blk .{ .session_id = session_id };
        } else null;
        if (active_capture.?.raise_sigint_during_deinit) {
            _ = std.c.raise(std.posix.SIG.INT);
        }
        self.deinit();
        return .{ .handoff = handoff, .failure = active_capture.?.shutdown_failure, .dropped_prompts = active_capture.?.dropped_prompts };
    }

    pub fn takeUpgradeRelaunchRequest(_: *TestApp) ?auto_upgrade.RelaunchRequest {
        const path = active_capture.?.upgrade_relaunch_path orelse return null;
        var request = auto_upgrade.RelaunchRequest{
            .executable_path_len = path.len,
        };
        @memcpy(request.executable_path_buf[0..path.len], path);
        if (active_capture.?.upgrade_previous_revision) |revision| {
            @memcpy(request.previous_revision_buf[0..revision.len], revision);
            request.previous_revision_len = @intCast(revision.len);
        }
        return request;
    }

    pub fn takeSessionFolderRelaunch(_: *TestApp) ?app_session_runtime.FolderRelaunch {
        const relaunch = active_capture.?.folder_relaunch;
        active_capture.?.folder_relaunch = null;
        return relaunch;
    }

    pub fn hasProgramResumeToken() bool {
        return active_capture.?.resume_token_kept;
    }

    pub fn programStatusForRelaunch(_: *const TestApp) ?program_status.Held {
        return active_capture.?.relaunch_status;
    }

    pub fn takeControlHandoff(_: *TestApp) app_control_runtime.HandoffResult {
        if (active_capture.?.control_handoff_fails) return .{ .failed = error.HandoffTooLarge };
        const root = active_capture.?.control_handoff_root orelse return .off;
        var fds: [2]std.c.fd_t = undefined;
        if (std.c.pipe(&fds) != 0) return .{ .failed = error.HandoffPipeFailed };
        _ = std.c.close(fds[1]);
        const root_copy = std.testing.allocator.dupe(u8, root) catch |err| {
            _ = std.c.close(fds[0]);
            return .{ .failed = err };
        };
        return .{ .ready = .{ .read_fd = fds[0], .root_dir = root_copy } };
    }

    pub fn putProgramResumeToken(environ: *std.process.Environ.Map) !bool {
        if (!active_capture.?.resume_token_kept) return false;
        try environ.put("OSC7577_TOKEN", "fake-token-for-relaunch-test");
        return true;
    }

    pub fn clearProgramResume(_: *TestApp) void {
        active_capture.?.program_resume_clears += 1;
    }

    pub fn closeOnHangup(_: *TestApp) void {
        appendTestEvent("hangup-close");
    }

    /// A copy of the capture's path, owned by the caller, when the test sets one.
    pub fn writeCrashReport(self: *TestApp, _: anyerror) anyerror!?trace_report.SavedCrashReport {
        const capture = active_capture.?;
        if (capture.crash_report_error) |save_error| {
            appendTestEvent("crash-report");
            return save_error;
        }
        const path = capture.crash_report_path orelse return null;
        appendTestEvent("crash-report");
        return .{ .path = try self.alloc.dupe(u8, path), .synced = capture.crash_report_synced };
    }

    fn releaseTerminal(self: *TestApp) void {
        if (self.terminal_released) return;
        self.terminal_released = true;
        appendTestEvent("terminal-release");
        // A test that traces the shutdown reads where in the trace the release ran (`expectReleaseNamedFirst`).
        debug_trace.logf("shutdown", "{s}", .{test_terminal_released_marker});
    }

    fn startResumedSessionWarmup(_: *TestApp) void {
        appendTestEvent("resume-reconciliation");
    }

    pub fn startAutoUpgrade(_: *TestApp) void {
        appendTestEvent("auto-upgrade");
    }

    pub fn playStartupSound(_: *TestApp) void {
        active_capture.?.startup_sound_calls += 1;
    }

    pub fn startFileIndex(_: *TestApp) void {
        appendTestEvent("file-index");
    }

    pub fn rebindAfterInit(_: *TestApp, _: anytype) void {
        appendTestEvent("rebind-after-init");
    }

    fn startModelCacheWarmup(_: *TestApp) void {
        appendTestEvent("model-cache");
    }

    fn run(_: *TestApp) !void {
        appendTestEvent("run");
        if (active_capture.?.run_error) |err| return err;
    }
    pub fn agent(self: anytype) @TypeOf(&self.main_agent) {
        return &self.main_agent;
    }
};

test "app entry returns after handled CLI success without initializing app" {
    const alloc = std.testing.allocator;
    var capture = TestCapture.init(.handled_success);
    defer capture.deinit();
    const skill_roots = [_]skill_contract.RootSpec{
        .{ .source = .workspace_fx, .path = "skills" },
    };
    var cfg = testConfig();
    var url_opener_context: u8 = 0;
    var secret_store_context: u8 = 0;
    cfg.url_opener.context = &url_opener_context;
    cfg.secret_store.context = &secret_store_context;
    cfg.skill_root_policy.workspace_roots = &skill_roots;
    const outcome = try runWithDeps(TestApp, alloc, &.{@constCast("help")}, cfg, capture.deps());

    try std.testing.expectEqual(RunOutcome.returned, outcome);
    try std.testing.expectEqual(@as(usize, 1), capture.cli_calls);
    try std.testing.expectEqualStrings("0.2.10", capture.seen_config.?.version);
    const seen_catalog = capture.seen_config.?.command_catalog;
    try std.testing.expectEqualStrings("help", seen_catalog.specs[0].token.slice(seen_catalog.blob));
    try std.testing.expectEqualStrings("test.entry_context", capture.seen_config.?.context_registry.defaultProvider().id);
    try std.testing.expectEqualStrings("entry", capture.seen_config.?.mode_registry.default_mode_id);
    try std.testing.expectEqualStrings("entry_test_tool", capture.seen_config.?.tool_set.order[0]);
    try std.testing.expectEqualStrings("skills", capture.seen_config.?.skill_root_policy.workspace_roots[0].path);
    try std.testing.expect(capture.seen_config.?.gateway_provider.chat_url.resolve_fn == test_builtin_gateway.chat_url_provider.resolve_fn);
    try std.testing.expect(capture.seen_config.?.provider_set.gateway.cli_model_catalog.?.fetch_fn == test_builtin_gateway.cli_model_catalog_provider.fetch_fn);
    try std.testing.expect(capture.seen_config.?.provider_set.gateway.fx_search.?.execute_fn == test_builtin_gateway.default_web_search_provider.execute_fn);
    try std.testing.expect(capture.seen_config.?.provider_set.gateway.model_catalog.?.fetch_fn == test_builtin_gateway.model_catalog_provider.fetch_fn);
    try std.testing.expect(capture.seen_config.?.url_opener.context == cfg.url_opener.context);
    try std.testing.expect(capture.seen_config.?.url_opener.open_fn == cfg.url_opener.open_fn);
    try std.testing.expect(capture.seen_config.?.secret_store.context == cfg.secret_store.context);
    try std.testing.expect(capture.seen_config.?.secret_store.load_fn == cfg.secret_store.load_fn);
    try std.testing.expect(capture.seen_config.?.inspect_mcp_profile_config == noMcpConfigInspectionForTest);
    try std.testing.expectEqual(@as(usize, 0), test_event_count);
}

test "app entry exits after handled CLI failure" {
    const alloc = std.testing.allocator;
    var capture = TestCapture.init(.handled_failure);
    defer capture.deinit();
    const outcome = try runWithDeps(TestApp, alloc, &.{@constCast("models")}, testConfig(), capture.deps());

    try std.testing.expectEqual(@as(u8, 1), outcome.exit);
    try std.testing.expectEqual(@as(usize, 0), test_event_count);
}

test "app entry maps handled CLI exit without initializing app" {
    const alloc = std.testing.allocator;
    var capture = TestCapture.init(.{ .handled_exit = 42 });
    defer capture.deinit();
    const outcome = try runWithDeps(TestApp, alloc, &.{ @constCast("replay"), @constCast("tape") }, testConfig(), capture.deps());

    try std.testing.expectEqual(@as(u8, 42), outcome.exit);
    try std.testing.expectEqual(@as(usize, 1), capture.cli_calls);
    try std.testing.expectEqual(@as(usize, 0), test_event_count);
}

test "app entry returns after handled zero exit without initializing app" {
    const alloc = std.testing.allocator;
    var capture = TestCapture.init(.{ .handled_exit = 0 });
    defer capture.deinit();
    const outcome = try runWithDeps(TestApp, alloc, &.{ @constCast("replay"), @constCast("tape") }, testConfig(), capture.deps());

    try std.testing.expectEqual(RunOutcome.returned, outcome);
    try std.testing.expectEqual(@as(usize, 1), capture.cli_calls);
    try std.testing.expectEqual(@as(usize, 0), test_event_count);
}

test "app entry honors FX_BENCH before app initialization" {
    const alloc = std.testing.allocator;
    var capture = TestCapture.init(.{ .interactive = .{} });
    defer capture.deinit();
    capture.bench_value = "1";
    const outcome = try runWithDeps(TestApp, alloc, &.{}, testConfig(), capture.deps());

    try std.testing.expectEqual(RunOutcome.returned, outcome);
    try std.testing.expectEqual(@as(usize, 1), capture.cli_calls);
    try std.testing.expectEqual(@as(usize, 0), test_event_count);
}

test "app entry runs interactive startup callbacks in active order" {
    const alloc = std.testing.allocator;
    var capture = TestCapture.init(.{ .interactive = .{} });
    defer capture.deinit();
    const outcome = try runWithDeps(TestApp, alloc, &.{}, testConfig(), capture.deps());

    try std.testing.expectEqual(RunOutcome.returned, outcome);
    try std.testing.expectEqual(@as(usize, 0), capture.stdout_calls);
    try expectEvents(&.{ "init:none", "rebind-after-init", "auto-upgrade", "file-index", "model-cache", "run", "terminal-release", "deinit" });
    try std.testing.expectEqual(@as(usize, 1), capture.startup_sound_calls);
}

test "a cooperative launch rebinds the app at its final address before running it" {
    var capture = TestCapture.init(.{ .interactive = .{} });
    defer capture.deinit();
    var launch: cli_surface.InteractiveLaunch = .{};
    var app: TestApp = undefined;
    const outcome = try runInteractiveWithDeps(TestApp, true, &app, std.testing.allocator, &launch, .local, capture.deps());

    try std.testing.expectEqual(RunOutcome.returned, outcome);
    try expectEvents(&.{ "init:none", "rebind-after-init", "run", "terminal-release", "deinit" });
}

test "app entry reports persistence failure after teardown instead of a successful handoff" {
    const alloc = std.testing.allocator;
    var capture = TestCapture.init(.{ .interactive = .{} });
    defer capture.deinit();
    capture.resume_handoff_id = "session-123";
    capture.shutdown_failure = error.InputOutput;
    capture.record_stderr_event = true;
    const outcome = try runWithDeps(TestApp, alloc, &.{}, testConfig(), capture.deps());
    try std.testing.expectEqual(RunOutcome{ .exit = 1 }, outcome);
    try std.testing.expectEqualStrings("fx: couldn't save the session: a disk read or write failed\n", capture.stderr.written());
    try std.testing.expectEqual(@as(usize, 0), capture.stdout_calls);
    try std.testing.expectEqualStrings("deinit", test_events[test_event_count - 2]);
    try std.testing.expectEqualStrings("stderr-attempt", test_events[test_event_count - 1]);
}

test "app entry writes exact resume handoff after interactive teardown" {
    const alloc = std.testing.allocator;
    var capture = TestCapture.init(.{ .interactive = .{} });
    defer capture.deinit();
    capture.resume_handoff_id = "session-123";
    capture.record_stdout_event = true;

    const outcome = try runWithDeps(TestApp, alloc, &.{}, testConfig(), capture.deps());

    try std.testing.expectEqual(RunOutcome.returned, outcome);
    try std.testing.expectEqualStrings(
        "Resume this session with:\nfx --resume session-123\n",
        capture.stdout.written(),
    );
    try std.testing.expectEqual(@as(usize, 1), capture.stdout_calls);
    try std.testing.expectEqualStrings("", capture.stderr.written());
    try expectEvents(&.{
        "init:none",
        "rebind-after-init",
        "auto-upgrade",
        "file-index",
        "model-cache",
        "run",
        "terminal-release",
        "deinit",
        "stdout-attempt",
    });
}

// The exit no longer holds SIGINT ignored: in the app, its close handler cuts the exit, as a third Ctrl+C does
// (`tests/tla/tui_close/TuiClose.tla` KeyExit).
test "app entry leaves SIGINT to its handler during the exit, so a Ctrl+C then reaches it" {
    const alloc = std.testing.allocator;
    var original_action: std.posix.Sigaction = undefined;
    const test_action: std.posix.Sigaction = .{
        .handler = .{ .handler = testSigintHandler },
        .mask = std.posix.sigemptyset(),
        .flags = 0,
    };
    std.posix.sigaction(std.posix.SIG.INT, &test_action, &original_action);
    defer std.posix.sigaction(std.posix.SIG.INT, &original_action, null);
    test_sigint_count.store(0, .seq_cst);

    var capture = TestCapture.init(.{ .interactive = .{} });
    defer capture.deinit();
    capture.resume_handoff_id = "session-123";
    capture.raise_sigint_during_deinit = true;

    const outcome = try runWithDeps(TestApp, alloc, &.{}, testConfig(), capture.deps());

    try std.testing.expectEqual(RunOutcome.returned, outcome);
    try std.testing.expectEqualStrings(
        "Resume this session with:\nfx --resume session-123\n",
        capture.stdout.written(),
    );
    try std.testing.expectEqual(@as(usize, 1), test_sigint_count.load(.seq_cst));
}

test "an upgrade relaunch with a control dir passes the root and the key pipe's fd, and keeps only that fd" {
    const alloc = std.testing.allocator;
    var capture = TestCapture.init(.{ .interactive = .{} });
    defer capture.deinit();
    capture.resume_handoff_id = "session-123";
    capture.upgrade_relaunch_path = "/tmp/fx-upgraded";
    capture.control_handoff_root = "/tmp/example-control";

    const outcome = try runWithDeps(TestApp, alloc, &.{}, testConfig(), capture.deps());

    try std.testing.expectEqual(@as(u8, 1), outcome.exit);
    try std.testing.expectEqual(@as(usize, 1), capture.replace_calls);
    try std.testing.expectEqual(@as(usize, 8), capture.replace_arg_count);
    try std.testing.expectEqualStrings("/tmp/fx-upgraded", capture.replaceArg(0));
    try std.testing.expectEqualStrings("--control-dir", capture.replaceArg(1));
    try std.testing.expectEqualStrings("/tmp/example-control", capture.replaceArg(2));
    try std.testing.expectEqualStrings("--control-key-fd", capture.replaceArg(3));
    const keep_fd = capture.replace_keep_fd orelse return error.TestExpectedKeptFd;
    var fd_text: [16]u8 = undefined;
    try std.testing.expectEqualStrings(try std.mem.print(&fd_text, "{d}", .{keep_fd}), capture.replaceArg(4));
    try std.testing.expectEqualStrings("resume", capture.replaceArg(5));
    try std.testing.expectEqualStrings("session-123", capture.replaceArg(6));
    try std.testing.expectEqualStrings("--upgrade-relaunch", capture.replaceArg(7));
}

test "an upgrade relaunch passes launch flags on alongside control dir and revision" {
    const alloc = std.testing.allocator;
    var capture = TestCapture.init(.{ .interactive = .{} });
    defer capture.deinit();
    capture.resume_handoff_id = "session-123";
    capture.upgrade_relaunch_path = "/tmp/fx-upgraded";
    capture.upgrade_previous_revision = "abc123";
    capture.control_handoff_root = "/tmp/example-control";
    capture.launch_args = &.{
        "--ask",
        "--no-additional-dirs",
        "--context-limit=skill_file_bytes=123",
        "--tool-placement=shell=on_demand",
        "--provider-strict",
        "--profile=reviewer",
        "--model=openai/gpt-5",
        "--effort=low",
    };

    const outcome = try runWithDeps(TestApp, alloc, &.{}, testConfig(), capture.deps());

    try std.testing.expectEqual(@as(u8, 1), outcome.exit);
    try std.testing.expectEqual(@as(usize, 1), capture.replace_calls);
    const keep_fd = capture.replace_keep_fd orelse return error.TestExpectedKeptFd;
    var fd_text: [16]u8 = undefined;
    const expected_fd = try std.mem.print(&fd_text, "{d}", .{keep_fd});
    const expected = [_][]const u8{
        "/tmp/fx-upgraded",
        "--control-dir",
        "/tmp/example-control",
        "--control-key-fd",
        expected_fd,
        "--ask",
        "--no-additional-dirs",
        "--context-limit=skill_file_bytes=123",
        "--tool-placement=shell=on_demand",
        "--provider-strict",
        "--profile=reviewer",
        "--model=openai/gpt-5",
        "--effort=low",
        "resume",
        "session-123",
        "--upgrade-relaunch",
        "abc123",
    };
    try std.testing.expectEqual(expected.len, capture.replace_arg_count);
    for (expected, 0..) |want, i| try std.testing.expectEqualStrings(want, capture.replaceArg(i));
}

test "an upgrade relaunch whose control dir cannot be handed over quits instead of restarting" {
    const alloc = std.testing.allocator;
    var capture = TestCapture.init(.{ .interactive = .{} });
    defer capture.deinit();
    capture.resume_handoff_id = "session-123";
    capture.upgrade_relaunch_path = "/tmp/fx-upgraded";
    capture.control_handoff_fails = true;

    _ = try runWithDeps(TestApp, alloc, &.{}, testConfig(), capture.deps());

    try std.testing.expectEqual(@as(usize, 0), capture.replace_calls);
    try std.testing.expect(std.mem.find(u8, capture.stderr.written(), "could not hand its control dir to the new version") != null);
}

/// Which launch prompt a test's folder restart holds: the one it sends in the
/// session it opens, or the one it prints because it was for another session.
const FolderRestartPrompt = enum { sends, prints };

/// A folder restart into `folder-session` in a folder that does not exist,
/// which holds `prompt` as its launch prompt.
fn testFolderRelaunch(prompt: []const u8, kind: FolderRestartPrompt) !app_session_runtime.FolderRelaunch {
    var relaunch = try app_session_runtime.FolderRelaunch.init("/no/such/folder/fx-test", "folder-session");
    const text = try std.testing.allocator.dupe(u8, prompt);
    switch (kind) {
        .sends => relaunch.launch_prompt = text,
        .prints => relaunch.unsent_prompt = text,
    }
    return relaunch;
}

/// What the exit says, once, about a folder restart it does not run for `reason`.
fn folderRestartSkippedText(comptime kind: FolderRestartPrompt, comptime reason: []const u8) []const u8 {
    const unsent = "fx: the first prompt of the launch was for another session, so it was not sent:\nLAUNCH_PROMPT\n";
    const resume_line = "fx: couldn't start again in /no/such/folder/fx-test: " ++ reason ++ "\nResume the session from that folder with:\nfx --resume folder-session\n";
    return switch (kind) {
        .prints => unsent ++ resume_line,
        .sends => resume_line ++ "The launch's first prompt was not sent.\n",
    };
}

test "a save failure that stops the folder restart says what became of the launch prompt, and how to resume (RULES D9; D112)" {
    const alloc = std.testing.allocator;
    inline for (.{ FolderRestartPrompt.prints, FolderRestartPrompt.sends }) |kind| {
        var capture = TestCapture.init(.{ .interactive = .{} });
        defer capture.deinit();
        capture.shutdown_failure = error.TestSaveFailed;
        capture.folder_relaunch = try testFolderRelaunch("LAUNCH_PROMPT", kind);

        const outcome = try runWithDeps(TestApp, alloc, &.{}, testConfig(), capture.deps());

        try std.testing.expectEqual(@as(u8, 1), outcome.exit);
        try std.testing.expectEqual(@as(usize, 0), capture.replace_calls);
        try std.testing.expectEqualStrings(
            "fx: couldn't save the session: test save failed\n" ++ comptime folderRestartSkippedText(kind, "session not saved"),
            capture.stderr.written(),
        );
    }
}

test "an update relaunch that goes ahead of a folder restart says first what became of the launch prompt (RULES D9; D112)" {
    const alloc = std.testing.allocator;
    inline for (.{ FolderRestartPrompt.prints, FolderRestartPrompt.sends }) |kind| {
        var capture = TestCapture.init(.{ .interactive = .{} });
        defer capture.deinit();
        capture.resume_handoff_id = "session-123";
        capture.upgrade_relaunch_path = "/tmp/fx-upgraded";
        capture.folder_relaunch = try testFolderRelaunch("LAUNCH_PROMPT", kind);

        const outcome = try runWithDeps(TestApp, alloc, &.{}, testConfig(), capture.deps());

        try std.testing.expectEqual(@as(u8, 1), outcome.exit);
        try std.testing.expectEqual(@as(usize, 1), capture.replace_calls);
        // Said before the exec, so an exec that starts the new fx keeps it in the scrollback too.
        try std.testing.expectEqualStrings(
            comptime folderRestartSkippedText(kind, "update restarts instead") ++
                "fx: update installed, but relaunch failed: invalid exe\nResume this session with:\nfx --resume session-123\n",
            capture.stderr.written(),
        );
    }
}

test "an update relaunch with no handoff that goes ahead of a folder restart says first what became of the launch prompt (RULES D9; D112)" {
    const alloc = std.testing.allocator;
    inline for (.{ FolderRestartPrompt.prints, FolderRestartPrompt.sends }) |kind| {
        var capture = TestCapture.init(.{ .interactive = .{} });
        defer capture.deinit();
        // No `resume_handoff_id`, so the shutdown hands over no session.
        capture.upgrade_relaunch_path = "/tmp/fx-upgraded";
        capture.folder_relaunch = try testFolderRelaunch("LAUNCH_PROMPT", kind);

        const outcome = try runWithDeps(TestApp, alloc, &.{}, testConfig(), capture.deps());

        try std.testing.expectEqual(@as(u8, 1), outcome.exit);
        try std.testing.expectEqual(@as(usize, 0), capture.replace_calls);
        try std.testing.expectEqualStrings(
            comptime folderRestartSkippedText(kind, "update restarts instead") ++
                "fx: update installed, but no validated resume handoff was available. Your conversation remains on disk; run `" ++ doctor_areas.Area.command(.sessions) ++ "`.\n",
            capture.stderr.written(),
        );
    }
}

test "a save failure that stops a bare fx --resume's folder restart prints its launch prompt as for no session (D112)" {
    const alloc = std.testing.allocator;
    var capture = TestCapture.init(.{ .interactive = .{} });
    defer capture.deinit();
    capture.shutdown_failure = error.TestSaveFailed;
    var relaunch = try testFolderRelaunch("LAUNCH_PROMPT", .prints);
    // `fx -r -- <prompt>` named no session.
    relaunch.unsent_named_session = false;
    capture.folder_relaunch = relaunch;

    const outcome = try runWithDeps(TestApp, alloc, &.{}, testConfig(), capture.deps());

    try std.testing.expectEqual(@as(u8, 1), outcome.exit);
    try std.testing.expectEqualStrings(
        "fx: couldn't save the session: test save failed\n" ++
            "fx: the launch named no session, so its first prompt was not sent:\nLAUNCH_PROMPT\n" ++
            "fx: couldn't start again in /no/such/folder/fx-test: session not saved\nResume the session from that folder with:\nfx --resume folder-session\n",
        capture.stderr.written(),
    );
}

test "a folder restart the exit never takes, because the run failed, is freed with the capture" {
    const alloc = std.testing.allocator;
    var capture = TestCapture.init(.{ .interactive = .{} });
    defer capture.deinit();
    capture.run_error = error.TestRunFailed;
    capture.folder_relaunch = try testFolderRelaunch("LAUNCH_PROMPT", .prints);

    try std.testing.expectError(error.TestRunFailed, runWithDeps(TestApp, alloc, &.{}, testConfig(), capture.deps()));

    // Still the capture's: `std.testing.allocator` reports it as a leak unless `TestCapture.deinit` frees it.
    try std.testing.expect(capture.folder_relaunch != null);
}

test "a folder restart that fails to start prints the launch prompt it would not have sent once (RULES D9)" {
    const alloc = std.testing.allocator;
    var capture = TestCapture.init(.{ .interactive = .{} });
    defer capture.deinit();
    capture.folder_relaunch = try testFolderRelaunch("LAUNCH_PROMPT", .prints);

    const outcome = try runWithDeps(TestApp, alloc, &.{}, testConfig(), capture.deps());

    try std.testing.expectEqual(@as(u8, 1), outcome.exit);
    // The folder does not exist, so the restart fails before it replaces the process.
    try std.testing.expectEqual(@as(usize, 0), capture.replace_calls);
    const written = capture.stderr.written();
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, written, "LAUNCH_PROMPT"));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, written, "fx --resume folder-session\n"));
}

test "app entry relaunches only after teardown with the validated handoff" {
    const alloc = std.testing.allocator;
    var capture = TestCapture.init(.{ .interactive = .{} });
    defer capture.deinit();
    capture.resume_handoff_id = "session-123";
    capture.upgrade_relaunch_path = "/tmp/fx-upgraded";
    capture.record_stderr_event = true;

    const outcome = try runWithDeps(
        TestApp,
        alloc,
        &.{},
        testConfig(),
        capture.deps(),
    );

    try std.testing.expectEqual(@as(u8, 1), outcome.exit);
    try std.testing.expectEqual(@as(usize, 1), capture.replace_calls);
    try std.testing.expectEqual(@as(usize, 4), capture.replace_arg_count);
    try std.testing.expectEqualStrings("/tmp/fx-upgraded", capture.replaceArg(0));
    try std.testing.expectEqualStrings("resume", capture.replaceArg(1));
    try std.testing.expectEqualStrings("session-123", capture.replaceArg(2));
    try std.testing.expectEqualStrings("--upgrade-relaunch", capture.replaceArg(3));
    // With no control dir, no fd crosses the exec.
    try std.testing.expectEqual(@as(?i32, null), capture.replace_keep_fd);
    try std.testing.expect(std.mem.find(
        u8,
        capture.stderr.written(),
        "relaunch failed: invalid exe",
    ) != null);
    try std.testing.expect(std.mem.find(
        u8,
        capture.stderr.written(),
        "relaunch failed: invalid exe\nResume this session with:\nfx --resume session-123\n",
    ) != null);
    try std.testing.expectEqualStrings(
        "fx: update installed, but relaunch failed: invalid exe\nResume this session with:\nfx --resume session-123\n",
        capture.stderr.written(),
    );
    try expectEvents(&.{
        "init:none",
        "rebind-after-init",
        "auto-upgrade",
        "file-index",
        "model-cache",
        "run",
        "terminal-release",
        "deinit",
        "stderr-attempt",
    });
}

test "a folder restart that fails before it starts still prints the launch prompt it does not send (D112)" {
    const alloc = std.testing.allocator;
    var capture = TestCapture.init(.{ .interactive = .{} });
    defer capture.deinit();
    // The folder is gone, so the restart fails where it enters it.
    var relaunch = try app_session_runtime.FolderRelaunch.init("/no/such/folder/fx-test", "session-123");
    defer relaunch.deinit(alloc);
    relaunch.unsent_prompt = try alloc.dupe(u8, "UNSENT_PROMPT");
    relaunch.unsent_named_session = false;

    relaunchInSessionFolder(TestApp, alloc, capture.deps(), &relaunch);

    const written = capture.stderr.written();
    try std.testing.expect(std.mem.find(u8, written, "fx: the launch named no session, so its first prompt was not sent:\nUNSENT_PROMPT\n") != null);
    try std.testing.expect(std.mem.find(u8, written, "fx: couldn't start again in /no/such/folder/fx-test") != null);
}

test "app entry falls back to doctor hint when relaunch failure message overflows" {
    var capture = TestCapture.init(.{ .interactive = .{} });
    defer capture.deinit();
    const long_id: [768]u8 = @splat('s');

    writeUpgradeRelaunchFailure(capture.deps(), error.InvalidExe, &long_id);

    try std.testing.expectEqualStrings(
        "fx: update installed, but relaunch failed; run `fx doctor install`.\n",
        capture.stderr.written(),
    );
}

test "app entry carries the previous revision through upgrade relaunch" {
    const alloc = std.testing.allocator;
    var capture = TestCapture.init(.{ .interactive = .{} });
    defer capture.deinit();
    capture.resume_handoff_id = "session-123";
    capture.upgrade_relaunch_path = "/tmp/fx-upgraded";
    capture.upgrade_previous_revision = "1111111111111111111111111111111111111111";

    _ = try runWithDeps(
        TestApp,
        alloc,
        &.{},
        testConfig(),
        capture.deps(),
    );

    try std.testing.expectEqual(@as(usize, 5), capture.replace_arg_count);
    try std.testing.expectEqualStrings("--upgrade-relaunch", capture.replaceArg(3));
    try std.testing.expectEqualStrings(
        "1111111111111111111111111111111111111111",
        capture.replaceArg(4),
    );
}

test "app entry relaunch passes the program resume token in its environment" {
    const alloc = std.testing.allocator;
    var capture = TestCapture.init(.{ .interactive = .{} });
    defer capture.deinit();
    capture.resume_handoff_id = "session-123";
    capture.upgrade_relaunch_path = "/tmp/fx-upgraded";

    _ = try runWithDeps(TestApp, alloc, &.{}, testConfig(), capture.deps());

    try std.testing.expectEqual(@as(usize, 1), capture.replace_calls);
    try std.testing.expect(capture.replace_has_environ);
    try std.testing.expectEqualStrings(
        "fake-token-for-relaunch-test",
        capture.replaceToken() orelse return error.TestUnexpectedResult,
    );
}

test "app entry relaunch keeps the process environment without a program resume token" {
    const alloc = std.testing.allocator;
    var capture = TestCapture.init(.{ .interactive = .{} });
    defer capture.deinit();
    capture.resume_handoff_id = "session-123";
    capture.upgrade_relaunch_path = "/tmp/fx-upgraded";
    capture.resume_token_kept = false;

    _ = try runWithDeps(TestApp, alloc, &.{}, testConfig(), capture.deps());

    try std.testing.expectEqual(@as(usize, 1), capture.replace_calls);
    try std.testing.expect(!capture.replace_has_environ);
}

test "app entry upgrade relaunch hands the status record to the next fx, with or without a program resume token" {
    const alloc = std.testing.allocator;
    for ([_]bool{ true, false }) |token_kept| {
        var capture = TestCapture.init(.{ .interactive = .{} });
        defer capture.deinit();
        capture.resume_handoff_id = "session-123";
        capture.upgrade_relaunch_path = "/tmp/fx-upgraded";
        capture.resume_token_kept = token_kept;
        capture.relaunch_status = .done;

        _ = try runWithDeps(TestApp, alloc, &.{}, testConfig(), capture.deps());

        try std.testing.expectEqual(@as(usize, 1), capture.replace_calls);
        try std.testing.expect(capture.replace_has_environ);
        try std.testing.expectEqual(@as(?program_status.Held, .done), capture.replace_status);
        try std.testing.expectEqual(token_kept, capture.replaceToken() != null);
    }
}

test "an update restart that starts no next fx clears the status record it kept" {
    const alloc = std.testing.allocator;
    var capture = TestCapture.init(.{ .interactive = .{} });
    defer capture.deinit();
    capture.resume_handoff_id = "session-123";
    capture.upgrade_relaunch_path = "/tmp/fx-upgraded";
    // The exit gave the terminal back with the record kept, as the real app's does for an update restart.
    app_lifecycle.keepStatusRecordForTest();

    const outcome = try runWithDeps(TestApp, alloc, &.{}, testConfig(), capture.deps());

    // The test's exec fails, so fx quits.
    try std.testing.expectEqual(@as(u8, 1), outcome.exit);
    try std.testing.expectEqual(@as(usize, 1), capture.replace_calls);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, capture.stdout.written(), program_status.clear_sequence));
    try std.testing.expect(!app_lifecycle.takeKeptStatusRecord());
}

test "app entry clears the program resume record on a normal interactive exit" {
    const alloc = std.testing.allocator;
    var capture = TestCapture.init(.{ .interactive = .{} });
    defer capture.deinit();

    _ = try runWithDeps(TestApp, alloc, &.{}, testConfig(), capture.deps());

    try std.testing.expectEqual(@as(usize, 0), capture.replace_calls);
    try std.testing.expectEqual(@as(usize, 1), capture.program_resume_clears);
}

test "app entry upgrade relaunch keeps the program resume record" {
    const alloc = std.testing.allocator;
    var capture = TestCapture.init(.{ .interactive = .{} });
    defer capture.deinit();
    capture.resume_handoff_id = "session-123";
    capture.upgrade_relaunch_path = "/tmp/fx-upgraded";

    _ = try runWithDeps(TestApp, alloc, &.{}, testConfig(), capture.deps());

    try std.testing.expectEqual(@as(usize, 1), capture.replace_calls);
    try std.testing.expectEqual(@as(usize, 0), capture.program_resume_clears);
}

/// A `shutdown` trace written to a file in its own temporary folder.
const TestShutdownTrace = struct {
    tmp: std.testing.TmpDir,
    path: []u8,

    fn start(alloc: Allocator) !TestShutdownTrace {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        const dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
        defer alloc.free(dir);
        const path = try std.Io.Dir.path.join(alloc, &.{ dir, "shutdown-trace.log" });
        errdefer alloc.free(path);
        debug_trace.resetForTest();
        try debug_trace.configureForTestWithScopes(alloc, path, "shutdown");
        return .{ .tmp = tmp, .path = path };
    }

    fn deinit(self: *TestShutdownTrace, alloc: Allocator) void {
        debug_trace.resetForTest();
        alloc.free(self.path);
        self.tmp.cleanup();
    }

    /// The trace written so far; an empty trace when nothing was written. Caller owns the text.
    fn read(self: *const TestShutdownTrace, alloc: Allocator) ![]const u8 {
        return switch (io_mod.readRegularFile(alloc, self.path, 64 * 1024)) {
            .bytes => |bytes| bytes,
            .missing => try alloc.dupe(u8, ""),
            .unreadable, .too_large => error.TestUnexpectedResult,
        };
    }
};

const exit_records_clear_line = "[shutdown] stage_begin name=exit_records_clear";

test "app entry traces the exit records clear on a normal interactive exit" {
    const alloc = std.testing.allocator;
    var trace = try TestShutdownTrace.start(alloc);
    defer trace.deinit(alloc);
    var capture = TestCapture.init(.{ .interactive = .{} });
    defer capture.deinit();

    _ = try runWithDeps(TestApp, alloc, &.{}, testConfig(), capture.deps());

    const text = try trace.read(alloc);
    defer alloc.free(text);
    try std.testing.expect(std.mem.find(u8, text, exit_records_clear_line) != null);
    try std.testing.expect(std.mem.find(u8, text, "[shutdown] exit_ready") != null);
}

test "app entry upgrade relaunch keeps the exit records and traces no clear of them" {
    const alloc = std.testing.allocator;
    var trace = try TestShutdownTrace.start(alloc);
    defer trace.deinit(alloc);
    var capture = TestCapture.init(.{ .interactive = .{} });
    defer capture.deinit();
    capture.resume_handoff_id = "session-123";
    capture.upgrade_relaunch_path = "/tmp/fx-upgraded";

    _ = try runWithDeps(TestApp, alloc, &.{}, testConfig(), capture.deps());

    try std.testing.expectEqual(@as(usize, 1), capture.replace_calls);
    const text = try trace.read(alloc);
    defer alloc.free(text);
    try std.testing.expect(std.mem.find(u8, text, exit_records_clear_line) == null);
}

test "a cooperative exit keeps the exit records and traces no clear of them" {
    const alloc = std.testing.allocator;
    var trace = try TestShutdownTrace.start(alloc);
    defer trace.deinit(alloc);
    var capture = TestCapture.init(.{ .interactive = .{} });
    defer capture.deinit();
    var launch: cli_surface.InteractiveLaunch = .{};
    var app: TestApp = undefined;

    const outcome = try runInteractiveWithDeps(TestApp, true, &app, alloc, &launch, .local, capture.deps());

    try std.testing.expectEqual(RunOutcome.returned, outcome);
    const text = try trace.read(alloc);
    defer alloc.free(text);
    try std.testing.expect(std.mem.find(u8, text, "[shutdown] exit_ready") != null);
    try std.testing.expect(std.mem.find(u8, text, exit_records_clear_line) == null);
}

test "app entry never relaunches without a validated handoff" {
    const alloc = std.testing.allocator;
    var capture = TestCapture.init(.{ .interactive = .{} });
    defer capture.deinit();
    capture.upgrade_relaunch_path = "/tmp/fx-upgraded";

    const outcome = try runWithDeps(
        TestApp,
        alloc,
        &.{},
        testConfig(),
        capture.deps(),
    );

    try std.testing.expectEqual(@as(u8, 1), outcome.exit);
    try std.testing.expectEqual(@as(usize, 0), capture.replace_calls);
    try std.testing.expect(std.mem.find(
        u8,
        capture.stderr.written(),
        "no validated resume handoff",
    ) != null);
    try std.testing.expectEqualStrings(
        "fx: update installed, but no validated resume handoff was available. Your conversation remains on disk; run `fx doctor sessions`.\n",
        capture.stderr.written(),
    );
}

test "app entry says which prompts the exit dropped, before the resume line" {
    const alloc = std.testing.allocator;
    const cases = [_]struct { prompts: app_lifecycle.ExitPrompts, handoff: ?[]const u8, stdout: []const u8 }{
        .{ .prompts = .{ .unsent = 1 }, .handoff = "session-123", .stdout = "1 prompt had not started, so it was not sent.\nResume this session with:\nfx --resume session-123\n" },
        .{ .prompts = .{ .unsent = 3 }, .handoff = "session-123", .stdout = "3 prompts had not started, so they were not sent.\nResume this session with:\nfx --resume session-123\n" },
        // A session with no saved turn has no resume line, and the prompt still is not dropped in silence.
        .{ .prompts = .{ .unsent = 1 }, .handoff = null, .stdout = "1 prompt had not started, so it was not sent.\n" },
        .{ .prompts = .{}, .handoff = "session-123", .stdout = "Resume this session with:\nfx --resume session-123\n" },
        // The queued prompts no session keeps, an instance's and a subagent's, are said too, before the resume line.
        .{
            .prompts = .{ .unsaved = 1, .subagent = 2 },
            .handoff = "session-123",
            .stdout = "1 queued prompt was not sent. It was not saved, so it cannot come back. 2 queued subagent prompts were not sent.\nResume this session with:\nfx --resume session-123\n",
        },
    };
    for (cases) |case| {
        var capture = TestCapture.init(.{ .interactive = .{} });
        defer capture.deinit();
        capture.resume_handoff_id = case.handoff;
        capture.dropped_prompts = case.prompts;

        const outcome = try runWithDeps(TestApp, alloc, &.{}, testConfig(), capture.deps());

        try std.testing.expectEqual(RunOutcome.returned, outcome);
        try std.testing.expectEqualStrings(case.stdout, capture.stdout.written());
        try std.testing.expectEqualStrings("", capture.stderr.written());
    }
}

test "app entry ignores resume handoff stdout failures" {
    const alloc = std.testing.allocator;
    var capture = TestCapture.init(.{ .interactive = .{} });
    defer capture.deinit();
    capture.resume_handoff_id = "session-123";
    capture.stdout_error = error.TestStdoutWriteFailed;

    const outcome = try runWithDeps(TestApp, alloc, &.{}, testConfig(), capture.deps());

    try std.testing.expectEqual(RunOutcome.returned, outcome);
    try std.testing.expectEqual(@as(usize, 1), capture.stdout_calls);
    try std.testing.expectEqualStrings("", capture.stdout.written());
    try std.testing.expectEqualStrings("", capture.stderr.written());
}

fn runWithOuterCleanup(comptime App: type, alloc: Allocator, args: []const [:0]const u8, cfg: Config, deps: RunDeps) !RunOutcome {
    defer appendTestEvent("outer-defer");
    return runWithDeps(App, alloc, args, cfg, deps);
}

test "a command that ends on an error reports it in plain words" {
    const alloc = std.testing.allocator;
    const cases = [_]struct { err: anyerror, stderr: []const u8 }{
        .{ .err = error.InvalidGatewaySseEvent, .stderr = "fx: unreadable reply\n" },
        .{ .err = error.NoSpaceLeft, .stderr = "fx: the disk is full\n" },
        .{ .err = error.ProviderRequestLimitReached, .stderr = "fx: provider request limit reached\n" },
        .{ .err = error.OutputWriteFailed, .stderr = "fx: couldn't write the output\n" },
    };
    for (cases) |case| {
        var capture = TestCapture.init(.{ .interactive = .{} });
        defer capture.deinit();
        capture.cli_error = case.err;

        const outcome = try runWithDeps(TestApp, alloc, &.{"ask"}, testConfig(), capture.deps());
        try std.testing.expectEqual(RunOutcome{ .exit = 1 }, outcome);
        try std.testing.expectEqualStrings(case.stderr, capture.stderr.written());
    }
}

test "a command whose output reader went away ends quietly with SIGPIPE's status" {
    const alloc = std.testing.allocator;
    var capture = TestCapture.init(.{ .interactive = .{} });
    defer capture.deinit();
    capture.cli_error = error.OutputReaderGone;

    const outcome = try runWithDeps(TestApp, alloc, &.{"ask"}, testConfig(), capture.deps());
    try std.testing.expectEqual(RunOutcome{ .exit = 141 }, outcome);
    try std.testing.expectEqualStrings("", capture.stderr.written());
}

test "a command whose terminal hung up ends quietly with SIGHUP's status" {
    const alloc = std.testing.allocator;
    for ([_]anyerror{ error.TerminalHungUp, error.TerminalInputClosed }) |err| {
        var capture = TestCapture.init(.{ .interactive = .{} });
        defer capture.deinit();
        capture.cli_error = err;

        const outcome = try runWithDeps(TestApp, alloc, &.{"status"}, testConfig(), capture.deps());
        try std.testing.expectEqual(RunOutcome{ .exit = 129 }, outcome);
        try std.testing.expectEqualStrings("", capture.stderr.written());
    }
}

test "app entry reports unexpected init errors once and preserves identity" {
    const alloc = std.testing.allocator;
    var capture = TestCapture.init(.{ .interactive = .{} });
    defer capture.deinit();
    capture.init_error = error.TestInitFailed;
    capture.record_stderr_event = true;

    try std.testing.expectError(error.TestInitFailed, runWithDeps(TestApp, alloc, &.{}, testConfig(), capture.deps()));
    try std.testing.expectEqualStrings("fx: test init failed\n", capture.stderr.written());
    try std.testing.expectEqual(@as(usize, 1), capture.stderr_calls);
    try expectEvents(&.{ "init:none", "stderr-attempt" });
}

test "app entry reports an error that ends startup in plain words, not its name" {
    const alloc = std.testing.allocator;
    var capture = TestCapture.init(.{ .interactive = .{} });
    defer capture.deinit();
    capture.init_error = error.UnknownHostName;

    try std.testing.expectError(error.UnknownHostName, runWithDeps(TestApp, alloc, &.{}, testConfig(), capture.deps()));
    try std.testing.expectEqualStrings("fx: cannot resolve host (check network)\n", capture.stderr.written());
}

test "a launch in a terminal fx cannot draw says what fits and ends cleanly, with no crash report" {
    const alloc = std.testing.allocator;
    const cases = [_]struct { err: anyerror, stderr: []const u8 }{
        .{
            .err = error.TerminalTooLarge,
            .stderr = "fx needs a smaller terminal: at most 262144 cells, rows times columns, and at most 65534 rows or columns.\n",
        },
    };
    for (cases) |case| {
        var capture = TestCapture.init(.{ .interactive = .{} });
        defer capture.deinit();
        capture.init_error = case.err;
        // A saved report would add its own line to stderr.
        capture.crash_report_path = "/tmp/example-crash.jsonl";

        const outcome = try runWithDeps(TestApp, alloc, &.{}, testConfig(), capture.deps());
        try std.testing.expectEqual(RunOutcome.returned, outcome);
        try std.testing.expectEqualStrings(case.stderr, capture.stderr.written());
    }
}

test "app entry says what's wrong with ~/.fx/mcp.json instead of naming the error" {
    const alloc = std.testing.allocator;
    var capture = TestCapture.init(.{ .interactive = .{} });
    defer capture.deinit();
    capture.init_error = error.McpConfigLinkLoop;

    try std.testing.expectError(error.McpConfigLinkLoop, runWithDeps(TestApp, alloc, &.{}, testConfig(), capture.deps()));
    try std.testing.expectEqualStrings(
        profile_paths.displayText("fx: ~/.fx/mcp.json is a link that loops or passes through too many links; replace it with a plain file\n"),
        capture.stderr.written(),
    );
    try std.testing.expectEqual(@as(usize, 1), capture.stderr_calls);
}

const terminal_release_line = "[shutdown] stage_begin name=terminal_release";
const test_terminal_released_marker = "test_terminal_released";

/// Checks that `text`, a shutdown trace, names the terminal release once, and before the release ran.
fn expectReleaseNamedFirst(text: []const u8) !void {
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, text, terminal_release_line));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, text, test_terminal_released_marker));
    const begin = std.mem.find(u8, text, terminal_release_line).?;
    const released = std.mem.find(u8, text, test_terminal_released_marker).?;
    try std.testing.expect(begin < released);
}

test "a run error and a hang-up name the terminal release before they give the terminal back" {
    const alloc = std.testing.allocator;
    for ([_]anyerror{ error.TestRunFailed, error.TerminalInputClosed }) |run_error| {
        var trace = try TestShutdownTrace.start(alloc);
        defer trace.deinit(alloc);
        var capture = TestCapture.init(.{ .interactive = .{} });
        defer capture.deinit();
        capture.run_error = run_error;

        if (run_error == error.TestRunFailed) {
            try std.testing.expectError(error.TestRunFailed, runWithDeps(TestApp, alloc, &.{}, testConfig(), capture.deps()));
        } else {
            // A hang-up ends the run as a normal return.
            try std.testing.expectEqual(RunOutcome.returned, try runWithDeps(TestApp, alloc, &.{}, testConfig(), capture.deps()));
        }

        const text = try trace.read(alloc);
        defer alloc.free(text);
        try expectReleaseNamedFirst(text);
    }
}

test "app entry releases terminal before reporting initial context failures exactly" {
    const alloc = std.testing.allocator;
    const cases = [_]struct { err: context_contract.ProviderError, stderr: []const u8 }{
        .{ .err = error.OutOfMemory, .stderr = "fx: out of memory\n" },
        .{ .err = error.NoSpaceLeft, .stderr = "fx: the disk is full\n" },
        .{ .err = error.WriteFailed, .stderr = "fx: connection dropped\n" },
    };

    for (cases) |case| {
        const expected_error = case.err;
        var capture = TestCapture.init(.{ .interactive = .{} });
        defer capture.deinit();
        capture.run_error = expected_error;
        capture.record_stderr_event = true;

        try std.testing.expectError(
            expected_error,
            runWithDeps(TestApp, alloc, &.{}, testConfig(), capture.deps()),
        );
        try std.testing.expectEqualStrings(case.stderr, capture.stderr.written());
        try std.testing.expectEqual(@as(usize, 1), capture.stderr_calls);
        try expectEvents(&.{
            "init:none",
            "rebind-after-init",
            "auto-upgrade",
            "file-index",
            "model-cache",
            "run",
            "terminal-release",
            "stderr-attempt",
            "deinit",
        });
    }
}

test "app entry reports run errors before deinit and outer cleanup" {
    const alloc = std.testing.allocator;
    var capture = TestCapture.init(.{ .interactive = .{} });
    defer capture.deinit();
    capture.run_error = error.TestRunFailed;
    capture.record_stderr_event = true;

    try std.testing.expectError(error.TestRunFailed, runWithOuterCleanup(TestApp, alloc, &.{}, testConfig(), capture.deps()));
    try std.testing.expectEqualStrings("fx: test run failed\n", capture.stderr.written());
    try std.testing.expectEqual(@as(usize, 1), capture.stderr_calls);
    try std.testing.expectEqual(@as(usize, 0), capture.stdout_calls);
    try expectEvents(&.{ "init:none", "rebind-after-init", "auto-upgrade", "file-index", "model-cache", "run", "terminal-release", "stderr-attempt", "deinit", "outer-defer" });
}

test "app entry saves a crash report before it releases the terminal and says where it is" {
    const alloc = std.testing.allocator;
    var capture = TestCapture.init(.{ .interactive = .{} });
    defer capture.deinit();
    capture.run_error = error.TestRunFailed;
    capture.record_stderr_event = true;
    capture.crash_report_path = "/Users/example/.fx/diagnostics/last-crash.jsonl";

    try std.testing.expectError(error.TestRunFailed, runWithOuterCleanup(TestApp, alloc, &.{}, testConfig(), capture.deps()));
    try std.testing.expectEqualStrings(
        "fx: test run failed\nfx: crash report saved to /Users/example/.fx/diagnostics/last-crash.jsonl\n",
        capture.stderr.written(),
    );
    try std.testing.expectEqual(@as(usize, 2), capture.stderr_calls);
    try std.testing.expectEqual(@as(usize, 0), capture.stdout_calls);
    try expectEvents(&.{ "init:none", "rebind-after-init", "auto-upgrade", "file-index", "model-cache", "run", "crash-report", "terminal-release", "stderr-attempt", "stderr-attempt", "deinit", "outer-defer" });
}

test "app entry says a crash report is saved, and not synced, when the disk did not confirm it" {
    const alloc = std.testing.allocator;
    var capture = TestCapture.init(.{ .interactive = .{} });
    defer capture.deinit();
    capture.run_error = error.TestRunFailed;
    capture.record_stderr_event = true;
    capture.crash_report_path = "/Users/example/.fx/diagnostics/last-crash.jsonl";
    capture.crash_report_synced = false;

    try std.testing.expectError(error.TestRunFailed, runWithOuterCleanup(TestApp, alloc, &.{}, testConfig(), capture.deps()));
    try std.testing.expectEqualStrings(
        "fx: test run failed\nfx: crash report saved to /Users/example/.fx/diagnostics/last-crash.jsonl (not synced to disk)\n",
        capture.stderr.written(),
    );
}

test "app entry names the diagnostics folder when the saved path is too long for its line" {
    const alloc = std.testing.allocator;
    const long_path = try alloc.alloc(u8, 1100);
    defer alloc.free(long_path);
    @memset(long_path, 'x');
    long_path[0] = '/';
    var capture = TestCapture.init(.{ .interactive = .{} });
    defer capture.deinit();
    capture.run_error = error.TestRunFailed;
    capture.record_stderr_event = true;
    capture.crash_report_path = long_path;

    try std.testing.expectError(error.TestRunFailed, runWithOuterCleanup(TestApp, alloc, &.{}, testConfig(), capture.deps()));
    try std.testing.expectEqualStrings(
        "fx: test run failed\nfx: crash report saved under ~/.fx/diagnostics\n",
        capture.stderr.written(),
    );
}

test "app entry says the crash report was not saved, after the error and the terminal release" {
    const alloc = std.testing.allocator;
    var capture = TestCapture.init(.{ .interactive = .{} });
    defer capture.deinit();
    capture.run_error = error.TestRunFailed;
    capture.record_stderr_event = true;
    capture.crash_report_error = error.AccessDenied;

    try std.testing.expectError(error.TestRunFailed, runWithOuterCleanup(TestApp, alloc, &.{}, testConfig(), capture.deps()));
    try std.testing.expectEqualStrings("fx: test run failed\nfx: crash report not saved: permission denied. Check the permissions under ~/.fx/diagnostics, then reproduce the error.\n", capture.stderr.written());
    try std.testing.expectEqual(@as(usize, 2), capture.stderr_calls);
    try expectEvents(&.{ "init:none", "rebind-after-init", "auto-upgrade", "file-index", "model-cache", "run", "crash-report", "terminal-release", "stderr-attempt", "stderr-attempt", "deinit", "outer-defer" });
}

test "crash report not saved names the folder that failed and never says to remove ~/.fx" {
    var buffer: [512]u8 = undefined;
    try std.testing.expectEqualStrings(
        "fx: crash report not saved: ~/.fx is a link or is not a folder. fx saves only in a real ~/.fx folder, so make it one, then reproduce the error.\n",
        crashReportNotSavedText(&buffer, error.CrashRootUnsafe),
    );
    try std.testing.expectEqualStrings(
        "fx: crash report not saved: ~/.fx/diagnostics is a link or is not a folder. Make it a folder, then reproduce the error.\n",
        crashReportNotSavedText(&buffer, error.CrashDiagnosticsUnsafe),
    );
    try std.testing.expectEqualStrings(
        "fx: crash report not saved: ~/.fx/diagnostics/last-crash.jsonl is a link or is not a file. Remove that file, then reproduce the error.\n",
        crashReportNotSavedText(&buffer, error.CrashReportFileUnsafe),
    );
}

test "crash report not saved names the next step for a folder that cannot be made private" {
    var buffer: [512]u8 = undefined;
    try std.testing.expectEqualStrings(
        "fx: crash report not saved: the disk is read-only, or does not keep private file permissions. Make it writable if it is read-only, then reproduce the error.\n",
        crashReportNotSavedText(&buffer, error.PrivateStatePermissionsUnsupported),
    );
}

test "crash report not saved names the next step for a full disk" {
    var buffer: [512]u8 = undefined;
    try std.testing.expectEqualStrings(
        "fx: crash report not saved: the disk is full. Free some space, then reproduce the error.\n",
        crashReportNotSavedText(&buffer, error.NoSpaceLeft),
    );
}

test "crash report not saved keeps the error name for a save error with no next step" {
    var buffer: [512]u8 = undefined;
    try std.testing.expectEqualStrings("fx: crash report not saved (OutOfMemory)\n", crashReportNotSavedText(&buffer, error.OutOfMemory));
}

test "app entry does not save a crash report for a hang-up" {
    const alloc = std.testing.allocator;
    var capture = TestCapture.init(.{ .interactive = .{} });
    defer capture.deinit();
    capture.run_error = error.TerminalInputClosed;
    capture.record_stderr_event = true;
    capture.crash_report_path = "/Users/example/.fx/diagnostics/last-crash.jsonl";

    const outcome = try runWithDeps(TestApp, alloc, &.{}, testConfig(), capture.deps());

    try std.testing.expectEqual(RunOutcome.returned, outcome);
    try std.testing.expectEqualStrings("", capture.stderr.written());
    try std.testing.expectEqual(@as(usize, 0), capture.stderr_calls);
    try expectEvents(&.{
        "init:none",
        "rebind-after-init",
        "auto-upgrade",
        "file-index",
        "model-cache",
        "run",
        "hangup-close",
        "terminal-release",
        "deinit",
    });
}

test "app entry treats terminal input closure as abnormal cleanup without stderr" {
    const alloc = std.testing.allocator;
    var capture = TestCapture.init(.{ .interactive = .{} });
    defer capture.deinit();
    capture.run_error = error.TerminalInputClosed;
    capture.record_stderr_event = true;
    capture.resume_handoff_id = "session-123";

    const outcome = try runWithDeps(
        TestApp,
        alloc,
        &.{},
        testConfig(),
        capture.deps(),
    );

    try std.testing.expectEqual(RunOutcome.returned, outcome);
    try std.testing.expectEqualStrings("", capture.stderr.written());
    try std.testing.expectEqual(@as(usize, 0), capture.stderr_calls);
    try std.testing.expectEqual(@as(usize, 0), capture.stdout_calls);
    // The hang-up close comes before the terminal is released, while
    // SIGHUP still reaches the closer.
    try expectEvents(&.{
        "init:none",
        "rebind-after-init",
        "auto-upgrade",
        "file-index",
        "model-cache",
        "run",
        "hangup-close",
        "terminal-release",
        "deinit",
    });
}

test "app entry closes as a hang-up when a frame write finds the terminal hung up" {
    const alloc = std.testing.allocator;
    var capture = TestCapture.init(.{ .interactive = .{} });
    defer capture.deinit();
    capture.run_error = error.TerminalHungUp;
    capture.record_stderr_event = true;

    const outcome = try runWithDeps(TestApp, alloc, &.{}, testConfig(), capture.deps());

    try std.testing.expectEqual(RunOutcome.returned, outcome);
    try std.testing.expectEqualStrings("", capture.stderr.written());
    try std.testing.expectEqual(@as(usize, 0), capture.stderr_calls);
    try std.testing.expectEqual(@as(usize, 0), capture.stdout_calls);
    try expectEvents(&.{ "init:none", "rebind-after-init", "auto-upgrade", "file-index", "model-cache", "run", "hangup-close", "terminal-release", "deinit" });
}

test "app entry still reports a frame write that fails another way" {
    const alloc = std.testing.allocator;
    var capture = TestCapture.init(.{ .interactive = .{} });
    defer capture.deinit();
    capture.run_error = error.TerminalSyncRecoveryFailed;
    capture.record_stderr_event = true;

    try std.testing.expectError(error.TerminalSyncRecoveryFailed, runWithDeps(TestApp, alloc, &.{}, testConfig(), capture.deps()));
    try std.testing.expectEqualStrings("fx: terminal sync recovery failed\n", capture.stderr.written());
    try expectEvents(&.{ "init:none", "rebind-after-init", "auto-upgrade", "file-index", "model-cache", "run", "terminal-release", "stderr-attempt", "deinit" });
}

test "app entry says a busy terminal could not take a full redraw" {
    const alloc = std.testing.allocator;
    var capture = TestCapture.init(.{ .interactive = .{} });
    defer capture.deinit();
    capture.run_error = error.TerminalRedrawCut;

    try std.testing.expectError(error.TerminalRedrawCut, runWithDeps(TestApp, alloc, &.{}, testConfig(), capture.deps()));
    try std.testing.expectEqualStrings("fx: the terminal was too busy to take a full redraw, so fx stopped\n", capture.stderr.written());
}

test "app entry says fx could not follow what a busy terminal took" {
    const alloc = std.testing.allocator;
    var capture = TestCapture.init(.{ .interactive = .{} });
    defer capture.deinit();
    capture.run_error = error.TerminalCutShadowLost;

    try std.testing.expectError(error.TerminalCutShadowLost, runWithDeps(TestApp, alloc, &.{}, testConfig(), capture.deps()));
    try std.testing.expectEqualStrings("fx: a busy terminal took part of a frame that fx could not follow, so fx stopped\n", capture.stderr.written());
}

test "app entry says fx could not read back a row it drew, not that it ran out of memory" {
    const alloc = std.testing.allocator;
    var capture = TestCapture.init(.{ .interactive = .{} });
    defer capture.deinit();
    capture.run_error = error.AnsiBandUnreadable;

    try std.testing.expectError(error.AnsiBandUnreadable, runWithDeps(TestApp, alloc, &.{}, testConfig(), capture.deps()));
    try std.testing.expectEqualStrings("fx: a row fx drew held bytes that fx could not read back, so fx stopped\n", capture.stderr.written());
}

test "app entry preserves run errors when fatal formatting fails" {
    const alloc = std.testing.allocator;
    var capture = TestCapture.init(.{ .interactive = .{} });
    defer capture.deinit();
    capture.run_error = error.TestRunFailed;
    capture.fail_unexpected_format = true;

    try std.testing.expectError(error.TestRunFailed, runWithDeps(TestApp, alloc, &.{}, testConfig(), capture.deps()));
    try std.testing.expectEqualStrings("", capture.stderr.written());
    try std.testing.expectEqual(@as(usize, 0), capture.stderr_calls);
    try expectEvents(&.{ "init:none", "rebind-after-init", "auto-upgrade", "file-index", "model-cache", "run", "terminal-release", "deinit" });
}

test "app entry preserves run errors when fatal writer fails" {
    const alloc = std.testing.allocator;
    var capture = TestCapture.init(.{ .interactive = .{} });
    defer capture.deinit();
    capture.run_error = error.TestRunFailed;
    capture.stderr_error = error.TestStderrWriteFailed;
    capture.record_stderr_event = true;

    try std.testing.expectError(error.TestRunFailed, runWithDeps(TestApp, alloc, &.{}, testConfig(), capture.deps()));
    try std.testing.expectEqualStrings("", capture.stderr.written());
    try std.testing.expectEqual(@as(usize, 1), capture.stderr_calls);
    try expectEvents(&.{ "init:none", "rebind-after-init", "auto-upgrade", "file-index", "model-cache", "run", "terminal-release", "stderr-attempt", "deinit" });
}

test "app entry passes requested resume into app init" {
    const alloc = std.testing.allocator;
    const id = try alloc.dupe(u8, "session-123");
    var capture = TestCapture.init(.{ .interactive = .{ .requested_resume = .{ .id = id } } });
    defer capture.deinit();
    const outcome = try runWithDeps(TestApp, alloc, &.{ @constCast("resume"), @constCast("session-123") }, testConfig(), capture.deps());

    try std.testing.expectEqual(RunOutcome.returned, outcome);
    try expectEvents(&.{ "init:session-123", "rebind-after-init", "resume-reconciliation", "auto-upgrade", "file-index", "model-cache", "run", "terminal-release", "deinit" });
    try std.testing.expectEqual(@as(usize, 1), capture.startup_sound_calls);
}

test "app entry opens a fresh session when an upgrade relaunch hands over a session that saved nothing (D81)" {
    const alloc = std.testing.allocator;
    const id = try alloc.dupe(u8, "pristine-123");
    var capture = TestCapture.init(.{ .interactive = .{ .requested_resume = .{ .id = id }, .upgrade_relaunch = .{} } });
    defer capture.deinit();
    capture.init_error = error.SessionNotFound;
    capture.init_error_once = true;
    const outcome = try runWithDeps(TestApp, alloc, &.{ @constCast("resume"), @constCast("pristine-123"), @constCast("--upgrade-relaunch") }, testConfig(), capture.deps());

    try std.testing.expectEqual(RunOutcome.returned, outcome);
    try std.testing.expectEqualStrings("", capture.stderr.written());
    // The second init has no resume, so no resumed-session warmup runs.
    try expectEvents(&.{ "init:pristine-123", "init:none", "rebind-after-init", "auto-upgrade", "file-index", "model-cache", "run", "terminal-release", "deinit" });
    try std.testing.expectEqual(@as(usize, 0), capture.startup_sound_calls);
}

test "app entry upgrade relaunch with a saved session plays no startup sound" {
    const alloc = std.testing.allocator;
    const id = try alloc.dupe(u8, "session-123");
    var capture = TestCapture.init(.{ .interactive = .{ .requested_resume = .{ .id = id }, .upgrade_relaunch = .{} } });
    defer capture.deinit();
    const outcome = try runWithDeps(TestApp, alloc, &.{ @constCast("resume"), @constCast("session-123"), @constCast("--upgrade-relaunch") }, testConfig(), capture.deps());

    try std.testing.expectEqual(RunOutcome.returned, outcome);
    try std.testing.expectEqual(@as(usize, 0), capture.startup_sound_calls);
}

test "app entry maps noninteractive terminal startup to exit one" {
    const alloc = std.testing.allocator;
    var capture = TestCapture.init(.{ .interactive = .{} });
    defer capture.deinit();
    capture.init_error = error.NotATerminal;
    const outcome = try runWithDeps(TestApp, alloc, &.{}, testConfig(), capture.deps());

    try std.testing.expectEqual(@as(u8, 1), outcome.exit);
    try std.testing.expectEqualStrings("fx requires an interactive terminal (TTY).\n", capture.stderr.written());
    try expectEvents(&.{"init:none"});
}

test "app entry maps missing saved sessions to exit one" {
    const alloc = std.testing.allocator;
    const Case = struct { err: anyerror, stderr: []const u8 };
    for ([_]Case{
        .{ .err = error.NoSavedSessions, .stderr = "fx: no saved sessions for this workspace.\n" },
        // Only an update's own relaunch opens a fresh session instead (D81).
        .{ .err = error.SessionNotFound, .stderr = "fx: saved session not found.\n" },
        .{
            .err = error.NoReadableSessions,
            .stderr = "fx: no readable saved sessions for this workspace, and some saved sessions are unreadable; run `fx doctor sessions` for recovery guidance.\n",
        },
    }) |case| {
        var capture = TestCapture.init(.{ .interactive = .{} });
        defer capture.deinit();
        capture.init_error = case.err;
        const outcome = try runWithDeps(TestApp, alloc, &.{}, testConfig(), capture.deps());

        try std.testing.expectEqual(@as(u8, 1), outcome.exit);
        try std.testing.expectEqualStrings(case.stderr, capture.stderr.written());
    }
}

test "app entry maps unavailable session state to one expected startup failure" {
    const alloc = std.testing.allocator;
    const cases = [_]struct {
        init_error: anyerror,
        message: []const u8,
    }{
        .{
            .init_error = error.SessionBusy,
            .message = "fx: another fx process may be using this session (running or suspended); check other terminals or run jobs, then use fg or quit that process\n",
        },
        .{
            .init_error = error.SessionLockUnsupported,
            .message = "fx: the filesystem cannot provide the required session lock\n",
        },
        .{
            .init_error = error.SessionAuthorityBoundaryUnavailable,
            .message = "fx: a saved session has an unfinished update that could not be recovered; run `fx doctor sessions` to identify the affected session\n",
        },
        .{
            .init_error = error.SessionCommitBoundaryUnavailable,
            .message = "fx: a saved session has an unfinished update that could not be recovered; run `fx doctor sessions` to identify the affected session\n",
        },
        .{
            .init_error = error.OneOffSessionNotResumable,
            .message = "fx: subagent child sessions cannot be resumed directly; message the named agent from its parent session\n",
        },
    };

    for (cases) |case| {
        var capture = TestCapture.init(.{ .interactive = .{} });
        defer capture.deinit();
        capture.init_error = case.init_error;
        capture.fail_unexpected_format = true;

        const outcome = try runWithDeps(TestApp, alloc, &.{}, testConfig(), capture.deps());

        try std.testing.expectEqual(@as(u8, 1), outcome.exit);
        try std.testing.expectEqualStrings(case.message, capture.stderr.written());
        try std.testing.expectEqual(@as(usize, 1), capture.stderr_calls);
        try expectEvents(&.{"init:none"});
    }
}

test "app entry names a v2 storage fault at startup, and v1 keeps the bare error" {
    const alloc = std.testing.allocator;
    const cases = [_]struct {
        init_error: anyerror,
        message: []const u8,
    }{
        .{ .init_error = error.AccessDenied, .message = "fx: this session cannot be opened for writing: permission denied. Check the permissions under ~/.fx/sessions/v2, then resume again.\n" },
        .{ .init_error = error.ReadOnlyFileSystem, .message = "fx: this session cannot be opened for writing: the disk is read-only.\n" },
        .{ .init_error = error.NoSpaceLeft, .message = "fx: this session cannot be saved: the disk is full. Free some space, then resume again.\n" },
        .{ .init_error = error.FileTooBig, .message = "fx: this session cannot be saved: a file-size limit was reached.\n" },
    };
    for (cases) |case| {
        var capture = TestCapture.init(.{ .interactive = .{} });
        defer capture.deinit();
        capture.init_error = case.init_error;
        capture.fail_unexpected_format = true;

        const outcome = try runWithDeps(TestApp, alloc, &.{}, testConfig(), capture.deps());

        try std.testing.expectEqual(@as(u8, 1), outcome.exit);
        try std.testing.expectEqualStrings(case.message, capture.stderr.written());
    }
}

test "app entry says why a terminal recording could not start" {
    const alloc = std.testing.allocator;
    const cases = [_]struct {
        init_error: anyerror,
        message: []const u8,
    }{
        .{ .init_error = error.RecordingStartFailed, .message = "fx: unable to start terminal recording.\n" },
        .{ .init_error = error.RecordingDiskFull, .message = "fx: unable to start terminal recording: the disk is full. Free some space, or unset FX_DEBUG_RECORD.\n" },
        .{ .init_error = error.RecordingFileTooBig, .message = "fx: unable to start terminal recording: a file-size limit was reached.\n" },
        .{ .init_error = error.RecordingAccessDenied, .message = "fx: unable to start terminal recording: permission denied.\n" },
        .{ .init_error = error.RecordingReadOnly, .message = "fx: unable to start terminal recording: the disk is read-only.\n" },
        .{ .init_error = error.RecordingPathUnsafe, .message = "fx: unable to start terminal recording: FX_RECORD must name a regular file, not a FIFO, device, or folder. Unset FX_RECORD, or name a regular file.\n" },
    };
    for (cases) |case| {
        var capture = TestCapture.init(.{ .interactive = .{} });
        defer capture.deinit();
        capture.init_error = case.init_error;
        capture.fail_unexpected_format = true;

        const outcome = try runWithDeps(TestApp, alloc, &.{}, testConfig(), capture.deps());

        try std.testing.expectEqual(@as(u8, 1), outcome.exit);
        try std.testing.expectEqualStrings(case.message, capture.stderr.written());
        try std.testing.expectEqual(@as(usize, 1), capture.stderr_calls);
    }
}

test "app entry returns failure when terminal closure cannot save the session" {
    var capture = TestCapture.init(.{ .interactive = .{} });
    defer capture.deinit();
    capture.run_error = error.TerminalInputClosed;
    capture.shutdown_failure = error.InputOutput;
    capture.resume_handoff_id = "session-123";
    capture.record_stderr_event = true;
    const outcome = try runWithDeps(TestApp, std.testing.allocator, &.{}, testConfig(), capture.deps());
    try std.testing.expectEqual(RunOutcome{ .exit = 1 }, outcome);
    try std.testing.expectEqualStrings("fx: couldn't save the session: a disk read or write failed\n", capture.stderr.written());
    try std.testing.expectEqual(@as(usize, 0), capture.stdout_calls);
    try std.testing.expectEqualStrings("deinit", test_events[test_event_count - 2]);
    try std.testing.expectEqualStrings("stderr-attempt", test_events[test_event_count - 1]);
}

test "app entry treats terminal hang-up during startup as quiet exit without stderr" {
    const alloc = std.testing.allocator;
    for ([_]anyerror{ error.TerminalHungUp, error.TerminalInputClosed }) |err| {
        var capture = TestCapture.init(.{ .interactive = .{} });
        defer capture.deinit();
        capture.init_error = err;
        capture.record_stderr_event = true;

        const outcome = try runWithDeps(TestApp, alloc, &.{}, testConfig(), capture.deps());

        try std.testing.expectEqual(RunOutcome.returned, outcome);
        try std.testing.expectEqualStrings("", capture.stderr.written());
        try std.testing.expectEqual(@as(usize, 0), capture.stderr_calls);
        try std.testing.expectEqual(@as(usize, 0), capture.stdout_calls);
    }
}

const upgrade_relaunch_args_buffer_bytes = 512;

fn checkUpgradeRelaunchRoundTrip(
    alloc: Allocator,
    input_argv: []const [:0]const u8,
    chosen_mode: ?types.PermissionMode,
    with_control: bool,
    with_revision: bool,
) !void {
    const catalog = test_builtin_commands.top_level_registry;
    var parsed = cli_surface.parseInteractiveLaunch(alloc, input_argv, catalog) catch return;
    var launch = switch (parsed) {
        .interactive => |value| value,
        .noninteractive => |*value| {
            value.deinit(alloc);
            return;
        },
    };
    defer launch.deinit(alloc);
    if (launch.requested_resume != null or launch.initial_prompt != null) return;

    const restart_args = try app_session_runtime.FolderRelaunch.restartArgs(alloc, launch.modifiers.relaunch_args, chosen_mode);
    defer cli_surface.freeArgs(alloc, restart_args);

    var request: auto_upgrade.RelaunchRequest = .{ .executable_path_len = 7 };
    @memcpy(request.executable_path_buf[0..7], "/bin/fx");
    if (with_revision) {
        @memcpy(request.previous_revision_buf[0..7], "1234abc");
        request.previous_revision_len = 7;
    }
    var ctrl_root = "/tmp/ctrl".*;
    const control: ?app_control_runtime.Handoff = if (with_control) .{ .root_dir = &ctrl_root, .read_fd = 11 } else null;
    var builder: UpgradeArgs = undefined;
    const built = try builder.build(alloc, .{
        .request = &request,
        .control = control,
        .environ = null,
        .args = restart_args,
    }, "sess-42");
    defer alloc.free(built);

    try std.testing.expectEqualStrings("/bin/fx", built[0]);

    var sentinel = try alloc.alloc([:0]u8, built.len - 1);
    defer {
        for (sentinel) |w| alloc.free(w);
        alloc.free(sentinel);
    }
    for (built[1..], 0..) |word, i| sentinel[i] = try alloc.dupeSentinel(u8, word, 0);
    const sentinel_const = try alloc.alloc([:0]const u8, sentinel.len);
    defer alloc.free(sentinel_const);
    for (sentinel, 0..) |w, i| sentinel_const[i] = w;

    var again = try cli_surface.parseInteractiveLaunch(alloc, sentinel_const, catalog);
    var relaunched = switch (again) {
        .interactive => |value| value,
        .noninteractive => |*value| {
            value.deinit(alloc);
            return error.TestExpectedInteractiveLaunch;
        },
    };
    defer relaunched.deinit(alloc);

    try std.testing.expect(relaunched.upgrade_relaunch != null);
    try std.testing.expectEqualStrings("sess-42", relaunched.requested_resume.?.id);
    if (with_revision) {
        try std.testing.expectEqualStrings("1234abc", relaunched.upgrade_relaunch.?.previous_revision.?);
    } else {
        try std.testing.expectEqual(@as(?[]u8, null), relaunched.upgrade_relaunch.?.previous_revision);
    }
    try std.testing.expectEqual(chosen_mode orelse launch.modifiers.permission_override, relaunched.modifiers.permission_override);
    try std.testing.expectEqual(launch.modifiers.saved_directories_suppressed, relaunched.modifiers.saved_directories_suppressed);
    try std.testing.expectEqual(launch.modifiers.provider_strict_override, relaunched.modifiers.provider_strict_override);
    try std.testing.expectEqual(launch.modifiers.effort_override, relaunched.modifiers.effort_override);
    try std.testing.expectEqual(launch.modifiers.fast_override, relaunched.modifiers.fast_override);
    try std.testing.expectEqual(launch.modifiers.ultrafast_override, relaunched.modifiers.ultrafast_override);
    try std.testing.expectEqual(launch.modifiers.provider_override, relaunched.modifiers.provider_override);
    try std.testing.expectEqual(launch.modifiers.context_limit_overrides.len, relaunched.modifiers.context_limit_overrides.len);
    try std.testing.expectEqual(launch.modifiers.tool_placement_overrides.len, relaunched.modifiers.tool_placement_overrides.len);
    try std.testing.expectEqual(launch.modifiers.additional_directories.len, relaunched.modifiers.additional_directories.len);
    try std.testing.expectEqual(@as(?usize, null), relaunched.modifiers.instances);
    if (launch.modifiers.model_override) |want| {
        try std.testing.expectEqualStrings(want, relaunched.modifiers.model_override.?);
    } else {
        try std.testing.expectEqual(@as(?[]u8, null), relaunched.modifiers.model_override);
    }
    if (launch.modifiers.profile_name) |want| {
        try std.testing.expectEqualStrings(want, relaunched.modifiers.profile_name.?);
    } else {
        try std.testing.expectEqual(@as(?[]u8, null), relaunched.modifiers.profile_name);
    }
    if (with_control) {
        try std.testing.expectEqualStrings("/tmp/ctrl", relaunched.modifiers.control_dir.?);
        try std.testing.expectEqual(@as(?i32, 11), relaunched.modifiers.control_key_fd);
    } else {
        try std.testing.expectEqual(@as(?[]u8, null), relaunched.modifiers.control_dir);
    }
}

fn fuzzUpgradeRelaunchArgs(_: void, smith: *std.testing.Smith) !void {
    const alloc = std.testing.allocator;
    var input: [upgrade_relaunch_args_buffer_bytes]u8 = undefined;
    const len: usize = @intCast(smith.slice(&input));
    const slice = input[0..len];
    if (slice.len == 0) {
        try checkUpgradeRelaunchRoundTrip(alloc, &.{}, null, false, false);
        return;
    }
    const meta = slice[0];
    const chosen_mode: ?types.PermissionMode = switch (meta & 0x3) {
        0 => null,
        1 => .ask,
        2 => .auto,
        else => .yolo,
    };
    const with_control = (meta & 0x4) != 0;
    const with_revision = (meta & 0x8) != 0;
    var owned: std.ArrayList([:0]u8) = .empty;
    defer {
        for (owned.items) |w| alloc.free(w);
        owned.deinit(alloc);
    }
    var it = std.mem.tokenizeScalar(u8, slice[1..], 0);
    while (it.next()) |tok| {
        if (owned.items.len >= 32) break;
        try owned.append(alloc, try alloc.dupeSentinel(u8, tok, 0));
    }
    const argv = try alloc.alloc([:0]const u8, owned.items.len);
    defer alloc.free(argv);
    for (owned.items, 0..) |w, i| argv[i] = w;
    try checkUpgradeRelaunchRoundTrip(alloc, argv, chosen_mode, with_control, with_revision);
}

test "upgrade_relaunch_args: UpgradeArgs.build preserves launch flags and round-trips through parseInteractiveLaunch on fuzzed bytes" {
    try std.testing.fuzz({}, fuzzUpgradeRelaunchArgs, .{
        .corpus = &(@import("fuzz_seed").slices(.{
            "",
            "\x00--ask",
            "\x00--permission-mode\x00ask",
            "\x0c--ask\x00--no-additional-dirs\x00--provider-strict\x00--profile\x00reviewer",
            "\x01--full-access\x00--model\x00openai/gpt-5",
            "\x08--context-limit\x00skill_file_bytes=123\x00--tool-placement\x00shell=on_demand",
            "\x04--instances\x002\x00--control-dir\x00/tmp/old\x00--control-key-fd\x007\x00--ask",
        }) ++ @import("fuzz_corpus").upgrade_relaunch_args.*),
    });
}

test "every saved input of the upgrade_relaunch_args fuzz target starts with the length of the bytes it holds, within its buffer" {
    try @import("fuzz_seed").expectSavedSlicesWithin(@import("fuzz_corpus").upgrade_relaunch_args, upgrade_relaunch_args_buffer_bytes);
}

test "upgrade_relaunch_args: fixed-seed random launch flags round-trip through UpgradeArgs.build" {
    const alloc = std.testing.allocator;
    var prng = std.Random.DefaultPrng.init(0x2b8e_54f1);
    const rng = prng.random();
    const groups = [_][]const [:0]const u8{
        &.{"--ask"},
        &.{"--auto"},
        &.{"--full-access"},
        &.{"--yolo"},
        &.{ "--permission-mode", "ask" },
        &.{"--permission-mode=auto"},
        &.{"--no-additional-dirs"},
        &.{ "--context-limit", "skill_file_bytes=256" },
        &.{ "--tool-placement", "shell=on_demand" },
        &.{"--provider-strict"},
        &.{"--no-provider-strict"},
        &.{ "--model", "openai/gpt-5" },
        &.{ "--effort", "low" },
        &.{ "--profile", "reviewer" },
        &.{"--fast"},
        &.{"--no-fast"},
        &.{"--ultrafast"},
        &.{"--no-ultrafast"},
        &.{ "--add-dir", "/tmp/extra" },
        &.{ "--instances", "3" },
        &.{ "--control-dir", "/tmp/old", "--control-key-fd", "7" },
    };
    const modes = [_]?types.PermissionMode{ null, .ask, .auto, .yolo };
    var buf: [64][:0]const u8 = undefined;
    for (0..500) |_| {
        var n: usize = 0;
        const count = rng.intRangeAtMost(usize, 0, 12);
        for (0..count) |_| {
            const pick = groups[rng.uintLessThan(usize, groups.len)];
            if (n + pick.len > buf.len) break;
            @memcpy(buf[n..][0..pick.len], pick);
            n += pick.len;
        }
        const chosen = modes[rng.uintLessThan(usize, modes.len)];
        try checkUpgradeRelaunchRoundTrip(alloc, buf[0..n], chosen, rng.boolean(), rng.boolean());
    }
}

test "initFailure exits with code 1 on retargeted upgrade add-dir" {
    const alloc = std.testing.allocator;
    var capture = TestCapture.init(.handled_success);
    defer capture.deinit();
    var launch: cli_surface.InteractiveLaunch = .{};
    defer launch.deinit(alloc);
    const outcome = try initFailure(capture.deps(), &launch, alloc, error.RetargetedAdditionalDirectory);
    try std.testing.expectEqual(RunOutcome{ .exit = 1 }, outcome);
    try std.testing.expect(std.mem.find(u8, capture.stderr.written(), "inherited --add-dir folder changed during update restart") != null);
}
