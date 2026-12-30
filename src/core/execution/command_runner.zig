const std = @import("std");
const fmt_rt = @import("../shared/fmt_rt.zig");
const builtin = @import("builtin");
const debug_trace = @import("../shared/debug_trace.zig");
const command_contract = @import("command_contract.zig");
const command_environment = @import("command_environment.zig");
const process_tree = @import("process_tree.zig");
const process_group = @import("../shared/process_group.zig");
const io_mod = @import("../shared/io.zig");
const experiments = @import("../config/experiments.zig");
const env_secrets = @import("../config/env_secrets.zig");
const poll_once = @import("../shared/poll_once.zig");
const mem_utils = @import("../shared/mem_utils.zig");
const self_exe = @import("../shared/self_exe.zig");
const config_runtime = @import("../config/config_runtime.zig");
const env_settings = @import("../config/env_settings.zig");
const session_child_store = @import("../session/session_child_store.zig");
const artifact_digest = @import("../session/artifact_digest.zig");
const text_utils = @import("../shared/text_utils.zig");
const types = @import("../shared/types.zig");
const shell_resolver = @import("../terminal/shell_resolver.zig");
const shell_snapshot = @import("../terminal/shell_snapshot.zig");
const darwin_process_spawn = @import("../shared/darwin_process_spawn.zig");
const child_env = @import("../child_env/child_env.zig");
const testing_pid = @import("../shared/testing_pid.zig");
const testing_timeout = @import("../shared/testing_timeout.zig");

const Allocator = std.mem.Allocator;
const CommandOutputStream = command_contract.CommandOutputStream;
pub const CommandOutputCallback = command_contract.CommandOutputCallback;
pub const CommandExecutionResult = command_contract.RunCommandResult;

/// Foreground command execution configuration. Borrowed slices and callbacks
/// must remain valid for the duration of executeCommand.
pub const Config = struct {
    max_command_output_bytes: usize,
    cancel_flag: ?*std.atomic.Value(bool) = null,
    force_cancel_flag: ?*std.atomic.Value(bool) = null,
    output_chunk_lifecycle_id: ?types.ToolLifecycleId = null,
    output_chunk_ctx: ?*anyopaque = null,
    on_output_chunk: ?CommandOutputCallback = null,
    accepted_output_chunk_ctx: ?*anyopaque = null,
    on_accepted_output_chunk: ?CommandOutputCallback = null,
    callback_projection: CallbackProjection = .model_safe,
    timeout_ms: ?usize = null,
    timeout_started_ms: ?i64 = null,
    command_artifact_capability: ?*session_child_store.SessionChildCapability = null,
    command_artifact_dir: ?[]const u8 = null,
    /// Shell snapshot epoch of the remembered grant that admitted a `user`
    /// profile command, or null when it was not admitted by a grant.
    shell_grant_epoch: ?u64 = null,
    /// How long a stop waits after SIGTERM before SIGKILL, in milliseconds and
    /// positive. Null keeps the built-in grace, 700 ms. The parent's own
    /// escalation waits 100 ms longer.
    termination_grace_ms: ?i64 = null,
    /// What a timeout does. A local command is killed at once (`force`). A runner
    /// launch gets the stop a `stop` gets (`graceful`): SIGTERM, then SIGKILL
    /// after the grace, so the runner can clean up its remote command (spec L3, RULES D10).
    timeout_stop: TimeoutStop = .force,
    /// Where the agent that runs the command runs, for the variables
    /// `child_env` gives the command. Borrowed for the run.
    identity: child_env.Identity = .{},
    /// Variables added to the command's environment after `child_env`'s,
    /// such as the `fx mcp call` bridge's address. Borrowed for the run.
    extra_environment: []const EnvironmentVariable = &.{},
    /// What the command gets of fx's variables whose names look secret. A
    /// sandbox runner's own launch keeps them: it is fx itself, signing in with
    /// the person's credentials, and the sandbox config's `env` list decides
    /// what reaches the remote command.
    secrets: SecretsUse = .agent_rule,
    /// Optional lifecycle hooks for the spawned command process (`pid` is valid
    /// between `on_process_started` and `on_process_exited`).
    process_observer_ctx: ?*anyopaque = null,
    on_process_started: ?*const fn (ctx: ?*anyopaque, pid: std.posix.pid_t, include_root: bool) void = null,
    on_process_exited: ?*const fn (ctx: ?*anyopaque) void = null,
};

pub const EnvironmentVariable = struct {
    name: []const u8,
    value: []const u8,
};

const SecretsUse = enum {
    /// The agent's rule (`env_secrets.removeFrom`).
    agent_rule,
    /// Every variable of fx's.
    keep_all,
};

/// The secrets go first, so fx's own variables and the bridge's are always
/// the ones it sets.
fn applyCommandEnvironment(environment: *std.process.Environ.Map, cfg: Config) !void {
    switch (cfg.secrets) {
        .agent_rule => env_secrets.removeFrom(environment),
        .keep_all => {},
    }
    try child_env.apply(environment, cfg.identity, .{ .identity = experiments.on(.child_cooperation) });
    for (cfg.extra_environment) |variable| try environment.put(variable.name, variable.value);
    if (cfg.secrets != .keep_all and environment.get("PYTHONUNBUFFERED") == null) {
        try environment.put("PYTHONUNBUFFERED", "1");
    }
}

test "a command the bridge did not register loses the inherited bridge names, and a registered one gets its own" {
    var environment = std.process.Environ.Map.init(std.testing.allocator);
    defer environment.deinit();
    // An outer fx's command started this fx, so fx's own environment holds
    // that command's access to the outer chat, under the new and the older names.
    const names = [_][]const u8{ "FX_SOCKET", "FX_TOKEN", "FX_MCP_CALL_SOCKET", "FX_MCP_CALL_TOKEN" };
    for (names) |name| try environment.put(name, "outer");
    try environment.put("PATH", "/usr/bin");

    try applyCommandEnvironment(&environment, .{ .max_command_output_bytes = 1 });
    for (names) |name| try std.testing.expect(environment.get(name) == null);
    try std.testing.expectEqualStrings("/usr/bin", environment.get("PATH").?);

    for (names) |name| try environment.put(name, "outer");
    const registered = [_]EnvironmentVariable{
        .{ .name = "FX_MCP_CALL_SOCKET", .value = "/tmp/fx-mcp-inner/s" },
        .{ .name = "FX_MCP_CALL_TOKEN", .value = "inner-token" },
    };
    try applyCommandEnvironment(&environment, .{ .max_command_output_bytes = 1, .extra_environment = &registered });
    try std.testing.expectEqualStrings("/tmp/fx-mcp-inner/s", environment.get("FX_MCP_CALL_SOCKET").?);
    try std.testing.expectEqualStrings("inner-token", environment.get("FX_MCP_CALL_TOKEN").?);
    // A registration that gives only the older names leaves none of an outer fx's new ones.
    try std.testing.expect(environment.get("FX_SOCKET") == null);
    try std.testing.expect(environment.get("FX_TOKEN") == null);
}

test "a command loses fx's secret names but keeps its registered bridge token, and a runner launch keeps every name" {
    experiments.forceForTest(.remove_env_secrets, true);
    var environment = std.process.Environ.Map.init(std.testing.allocator);
    defer environment.deinit();
    try environment.put("AI_GATEWAY_API_KEY", "fx-own-key");
    try environment.put("PATH", "/usr/bin");
    const registered = [_]EnvironmentVariable{
        .{ .name = "FX_SOCKET", .value = "/tmp/fx-mcp-inner/s" },
        .{ .name = "FX_TOKEN", .value = "inner-token" },
        .{ .name = "FX_MCP_CALL_SOCKET", .value = "/tmp/fx-mcp-inner/s" },
        .{ .name = "FX_MCP_CALL_TOKEN", .value = "inner-token" },
    };
    try applyCommandEnvironment(&environment, .{ .max_command_output_bytes = 1, .extra_environment = &registered });
    try std.testing.expect(environment.get("AI_GATEWAY_API_KEY") == null);
    // Both token names look like a secret's, and the bridge's are set after the secrets go.
    try std.testing.expectEqualStrings("inner-token", environment.get("FX_TOKEN").?);
    try std.testing.expectEqualStrings("inner-token", environment.get("FX_MCP_CALL_TOKEN").?);
    try std.testing.expectEqualStrings("/usr/bin", environment.get("PATH").?);

    try environment.put("AI_GATEWAY_API_KEY", "fx-own-key");
    try applyCommandEnvironment(&environment, .{ .max_command_output_bytes = 1, .secrets = .keep_all });
    try std.testing.expectEqualStrings("fx-own-key", environment.get("AI_GATEWAY_API_KEY").?);
}

test "captured command environment sets PYTHONUNBUFFERED only when unset under agent_rule" {
    var environment = std.process.Environ.Map.init(std.testing.allocator);
    defer environment.deinit();

    try applyCommandEnvironment(&environment, .{ .max_command_output_bytes = 1, .secrets = .keep_all });
    try std.testing.expect(environment.get("PYTHONUNBUFFERED") == null);

    try applyCommandEnvironment(&environment, .{ .max_command_output_bytes = 1 });
    try std.testing.expectEqualStrings("1", environment.get("PYTHONUNBUFFERED").?);

    try environment.put("PYTHONUNBUFFERED", "0");
    try applyCommandEnvironment(&environment, .{ .max_command_output_bytes = 1 });
    try std.testing.expectEqualStrings("0", environment.get("PYTHONUNBUFFERED").?);

    try environment.put("PYTHONUNBUFFERED", "");
    try applyCommandEnvironment(&environment, .{ .max_command_output_bytes = 1 });
    try std.testing.expectEqualStrings("", environment.get("PYTHONUNBUFFERED").?);

    _ = environment.swapRemove("PYTHONUNBUFFERED");
    const extra = [_]EnvironmentVariable{.{ .name = "PYTHONUNBUFFERED", .value = "0" }};
    try applyCommandEnvironment(&environment, .{ .max_command_output_bytes = 1, .extra_environment = &extra });
    try std.testing.expectEqualStrings("0", environment.get("PYTHONUNBUFFERED").?);
}

const CallbackProjection = enum {
    model_safe,
    raw,
};

const command_artifact_file_prefix = "fx-command-";
const command_artifact_fallback_dir_name = "fx-command-output";
const command_artifact_log_suffix = ".log";
const command_artifact_stdout_suffix = ".stdout.log";
const command_artifact_stderr_suffix = ".stderr.log";
const pending_output_flush_bytes: usize = 4096;
/// Idle wait between stop checks while capturing output. Reads return as soon
/// as output arrives, so this bounds only how long a silent command takes to
/// observe a cancel or force-kill request.
const capture_stop_poll_ms: i64 = 20;
/// After a command finishes on its own, capture keeps reading its leftover
/// output until it has waited this long in total for more. Leftover output is
/// already in the pipes and reads without waiting, so time spent delivering it
/// never ends the drain. Only a detached daemon that kept a pipe open can keep
/// the pipes from reaching end of file, and this bounds waiting on it.
const natural_completion_wait_ms: i64 = 1_000;
/// Live delivery of drained output ends this long after a natural completion,
/// so a reader too slow to keep up with a detached writer cannot hold the
/// call. Capture keeps reading and collecting the output after that.
const natural_completion_live_ms: i64 = 10_000;
/// Most output capture reads after a natural completion. A finished command
/// leaves at most one pipe buffer per stream behind, and Linux lets a pipe
/// buffer grow to 1 MiB by default, so reading this much means the command's
/// own output is done and a detached process is still writing.
const natural_completion_drain_max_bytes: usize = 2 * 1024 * 1024;
pub const termination_settle_timeout_ms: i64 = 5_000;
pub const supports_foreground_session = builtin.link_libc and
    std.process.can_spawn and
    std.process.can_replace and
    builtin.target.os.tag != .windows and
    builtin.target.os.tag != .wasi;
const foreground_session_token = "__fx_foreground_session__";
const foreground_session_ready_byte: u8 = 0x1e;
const foreground_session_release_byte: u8 = 0x06;
const foreground_session_setup_timeout_ms: i64 = 5000;
const TimeoutStop = enum { force, graceful };
const foreground_target_termination_grace_ms: i64 = 700;
const foreground_target_cleanup_wait_ms: i64 = 250;
/// The parent waits this much longer than the supervisor's grace before it
/// sends SIGKILL itself, so the supervisor's own SIGKILL comes first.
const parent_termination_escalation_margin_ms: i64 = 100;
/// How long `finishDetachedSession` waits after closing the lifeline. The
/// supervisor's own cleanup ends within its termination grace and cleanup
/// wait; the rest is margin.
const detached_session_exit_wait_ms: i64 =
    foreground_target_termination_grace_ms + foreground_target_cleanup_wait_ms + 1000;
const foreground_supervisor_handoff_ms: i64 = 200;
const foreground_session_replace_failure_exit_code: u8 = 125;
const foreground_session_failure_nonce_bytes: usize = 16;
const foreground_session_failure_nonce_hex_bytes: usize = foreground_session_failure_nonce_bytes * 2;
const foreground_session_script_length_bytes = @sizeOf(u64);
const foreground_session_release_index = foreground_session_failure_nonce_hex_bytes;
const foreground_session_script_length_index = foreground_session_release_index + 1;
const foreground_session_control_bytes = foreground_session_script_length_index +
    foreground_session_script_length_bytes;
const foreground_session_replace_failure_prefix = "\x00FX_FOREGROUND_EXEC_FAILED:";
const foreground_session_replace_failure_marker_bytes =
    foreground_session_replace_failure_prefix.len +
    foreground_session_failure_nonce_hex_bytes + 1;
const foreground_session_force_signal = std.posix.SIG.USR1;
comptime {
    // A close's stop asks a supervisor to stop through the process door.
    if (supports_foreground_session) {
        std.debug.assert(foreground_session_force_signal == process_group.supervisor_stop_signal);
    }
}
const ForegroundSessionTerminationRequest = enum(std.c.sig_atomic_t) {
    none,
    graceful,
    force,
};
var foreground_session_termination_request: std.c.sig_atomic_t =
    @backingInt(ForegroundSessionTerminationRequest.none);
const foreground_session_replace_error_name_bytes = blk: {
    var max_len: usize = 0;
    for (@typeInfo(std.process.ReplaceError).error_set.error_names.?) |error_name| {
        max_len = @max(max_len, error_name.len);
    }
    break :blk max_len;
};
const script_from_stdin_launcher =
    "script=$(command cat; command printf .)\n" ++
    "script=${script%.}\n" ++
    "eval \"$script\" </dev/null";

pub fn isForegroundSessionInvocation(args: []const [:0]const u8) bool {
    if (comptime !supports_foreground_session) return false;
    return args.len > 0 and std.mem.eql(u8, args[0], foreground_session_token);
}

fn readForegroundSessionInputExact(buffer: []u8) !void {
    const zio = io_mod.getIo();
    var offset: usize = 0;
    while (offset < buffer.len) {
        const read_len = std.Io.File.stdin().readStreaming(
            zio,
            &.{buffer[offset..]},
        ) catch |err| switch (err) {
            error.EndOfStream => return error.InvalidForegroundSessionRelease,
            else => |read_err| return read_err,
        };
        if (read_len == 0) return error.InvalidForegroundSessionRelease;
        offset += read_len;
    }
}

/// What the foreground supervisor's control argument carries: the deadline
/// (null for none) and the stop grace after SIGTERM.
const ForegroundSessionControl = struct {
    deadline_ms: ?i64,
    termination_grace_ms: i64,
    /// The request the deadline makes: a graceful stop or a force kill.
    at_deadline: ForegroundSessionTerminationRequest,
};

/// Parses `<deadline|none>` or `<deadline|none>:<grace_ms>`. Without a grace the
/// supervisor uses `foreground_target_termination_grace_ms`.
fn parseForegroundSessionControl(text: []const u8) !ForegroundSessionControl {
    var fields = std.mem.splitScalar(u8, text, ':');
    const deadline_text = fields.next() orelse return error.InvalidForegroundSessionInvocation;
    const deadline_ms: ?i64 = if (std.mem.eql(u8, deadline_text, "none"))
        null
    else
        std.fmt.parseInt(i64, deadline_text, 10) catch
            return error.InvalidForegroundSessionInvocation;
    const termination_grace_ms: i64 = if (fields.next()) |grace_text| blk: {
        const grace = std.fmt.parseInt(i64, grace_text, 10) catch
            return error.InvalidForegroundSessionInvocation;
        if (grace <= 0) return error.InvalidForegroundSessionInvocation;
        break :blk grace;
    } else foreground_target_termination_grace_ms;
    const at_deadline: ForegroundSessionTerminationRequest = if (fields.next()) |mode| blk: {
        if (std.mem.eql(u8, mode, "force")) break :blk .force;
        if (std.mem.eql(u8, mode, "graceful")) break :blk .graceful;
        return error.InvalidForegroundSessionInvocation;
    } else .force;
    if (fields.next() != null) return error.InvalidForegroundSessionInvocation;
    return .{
        .deadline_ms = deadline_ms,
        .termination_grace_ms = termination_grace_ms,
        .at_deadline = at_deadline,
    };
}

/// Writes the control argument that `parseForegroundSessionControl` reads. A
/// null grace writes the deadline alone, so the supervisor keeps its built-in
/// grace.
fn formatForegroundSessionControl(
    scratch: Allocator,
    deadline_ms: ?i64,
    termination_grace_ms: ?i64,
    at_deadline: ForegroundSessionTerminationRequest,
) ![]const u8 {
    const deadline_text = if (deadline_ms) |value|
        try fmt_rt.allocPrint(scratch, "{d}", .{value})
    else
        "none";
    if (at_deadline == .graceful) {
        const grace = termination_grace_ms orelse foreground_target_termination_grace_ms;
        if (grace <= 0) return error.InvalidTerminationGrace;
        return fmt_rt.allocPrint(scratch, "{s}:{d}:graceful", .{ deadline_text, grace });
    }
    const grace = termination_grace_ms orelse return deadline_text;
    if (grace <= 0) return error.InvalidTerminationGrace;
    return fmt_rt.allocPrint(scratch, "{s}:{d}", .{ deadline_text, grace });
}

/// The request a deadline makes: a graceful stop for a runner launch (spec L3),
/// a force kill for a local command, as `main` has always done.
fn deadlineRequest(stop: TimeoutStop) ForegroundSessionTerminationRequest {
    return switch (stop) {
        .force => .force,
        .graceful => .graceful,
    };
}

/// The signal a timed-out run sends its process group or supervisor first.
fn timeoutIntent(stop: TimeoutStop) TerminationIntent {
    return switch (stop) {
        .force => .force,
        .graceful => .cooperative,
    };
}

pub fn runForegroundSessionBootstrap(args: []const [:0]const u8) !void {
    if (comptime !supports_foreground_session) {
        return error.OperationUnsupported;
    }
    if (!isForegroundSessionInvocation(args) or args.len < 3) {
        return error.InvalidForegroundSessionInvocation;
    }
    const supervisor_control = try parseForegroundSessionControl(args[1]);
    const deadline_ms = supervisor_control.deadline_ms;
    const command_session = std.c.setsid();
    if (command_session == -1) return error.ForegroundSessionSetupFailed;

    const zio = io_mod.getIo();
    try std.Io.File.stderr().writeStreamingAll(
        zio,
        &.{foreground_session_ready_byte},
    );

    var control: [foreground_session_control_bytes]u8 = undefined;
    try readForegroundSessionInputExact(&control);
    const failure_nonce = control[0..foreground_session_failure_nonce_hex_bytes];
    if (control[foreground_session_release_index] != foreground_session_release_byte) {
        return error.InvalidForegroundSessionRelease;
    }
    const script_len = std.math.cast(usize, std.mem.readInt(
        u64,
        control[foreground_session_script_length_index..][0..foreground_session_script_length_bytes],
        .little,
    )) orelse {
        writeForegroundSessionReplaceFailure(
            failure_nonce,
            error.InvalidForegroundSessionScriptLength,
        );
        std.process.exit(foreground_session_replace_failure_exit_code);
    };
    const script = std.heap.page_allocator.alloc(u8, script_len) catch |err| {
        writeForegroundSessionReplaceFailure(failure_nonce, err);
        std.process.exit(foreground_session_replace_failure_exit_code);
    };
    defer std.heap.page_allocator.free(script);
    readForegroundSessionInputExact(script) catch |err| {
        writeForegroundSessionReplaceFailure(failure_nonce, err);
        std.process.exit(foreground_session_replace_failure_exit_code);
    };

    @as(*volatile std.c.sig_atomic_t, &foreground_session_termination_request).* =
        @backingInt(ForegroundSessionTerminationRequest.none);
    const supervisor_action: std.posix.Sigaction = .{
        .handler = .{ .handler = recordForegroundSessionTermination },
        .mask = foregroundSupervisorSignalMask(),
        .flags = 0,
    };
    std.posix.sigaction(std.posix.SIG.TERM, &supervisor_action, null);
    std.posix.sigaction(foreground_session_force_signal, &supervisor_action, null);
    if (comptime builtin.target.os.tag == .linux) {
        _ = try std.posix.prctl(.SET_CHILD_SUBREAPER, .{@as(usize, 1)});
    }
    var process_witness: ?process_tree.DarwinProcessWitness =
        if (comptime builtin.target.os.tag == .macos)
            try .init()
        else
            null;
    defer if (process_witness) |*witness| witness.deinit();
    const spawn_options: std.process.SpawnOptions = .{
        .argv = args[2..],
        .stdin = .pipe,
        .stdout = .inherit,
        .stderr = .inherit,
        .start_suspended = builtin.target.os.tag == .macos,
    };
    var target = (if (comptime builtin.target.os.tag == .macos)
        darwin_process_spawn.spawn_inheriting_fd(
            zio,
            spawn_options,
            process_witness.?.childFd(),
        )
    else
        std.process.spawn(zio, spawn_options)) catch |err| {
        writeForegroundSessionReplaceFailure(failure_nonce, err);
        std.process.exit(foreground_session_replace_failure_exit_code);
    };
    if (process_witness) |*witness| witness.closeChildCopy();
    var target_input = target.stdin orelse {
        target.kill(zio);
        writeForegroundSessionReplaceFailure(
            failure_nonce,
            error.ForegroundTargetInputMissing,
        );
        std.process.exit(foreground_session_replace_failure_exit_code);
    };
    target.stdin = null;
    var script_writer: ?std.Thread = null;
    if (script.len <= foreground_session_inline_script_bytes) {
        target_input.writeStreamingAll(zio, script) catch |err| {
            target_input.close(zio);
            target.kill(zio);
            writeForegroundSessionReplaceFailure(failure_nonce, err);
            std.process.exit(foreground_session_replace_failure_exit_code);
        };
        target_input.close(zio);
    } else {
        // A large script can exceed the pipe buffer, and on macOS the target
        // stays suspended until waitForForegroundTarget resumes it, so it is
        // written while the target runs. The target already exec'd with the
        // default SIGPIPE disposition; ignoring it here only keeps a target
        // that stops reading from killing the supervisor.
        const ignore_action: std.posix.Sigaction = .{
            .handler = .{ .handler = std.posix.SIG.IGN },
            .mask = std.posix.sigemptyset(),
            .flags = 0,
        };
        std.posix.sigaction(std.posix.SIG.PIPE, &ignore_action, null);
        script_writer = std.Thread.spawn(
            .{},
            writeForegroundTargetScript,
            .{ target_input, script },
        ) catch |err| {
            target_input.close(zio);
            target.kill(zio);
            writeForegroundSessionReplaceFailure(failure_nonce, err);
            std.process.exit(foreground_session_replace_failure_exit_code);
        };
    }
    const term = waitForForegroundTarget(
        &target,
        if (process_witness) |*witness| witness else null,
        deadline_ms,
        command_session,
        supervisor_control.termination_grace_ms,
        supervisor_control.at_deadline,
    ) catch |err| {
        target.kill(zio);
        writeForegroundSessionReplaceFailure(failure_nonce, err);
        std.process.exit(foreground_session_replace_failure_exit_code);
    };
    // The target has exited, so the writer finished or saw a broken pipe.
    if (script_writer) |writer| writer.join();
    exitForegroundSessionSupervisor(term);
}

/// Scripts up to this size fit in any pipe buffer, so they are written before
/// the target is resumed.
const foreground_session_inline_script_bytes: usize = 4096;

fn writeForegroundTargetScript(target_input: std.Io.File, script: []const u8) void {
    const zio = io_mod.getIo();
    target_input.writeStreamingAll(zio, script) catch |err| {
        debug_trace.logf("core", "foreground session script write stopped err={t}", .{err});
    };
    target_input.close(zio);
}

fn recordForegroundSessionTermination(signal: std.posix.SIG) callconv(.c) void {
    const request = @as(*volatile std.c.sig_atomic_t, &foreground_session_termination_request);
    request.* = @backingInt(mergeForegroundSessionTerminationRequest(
        @fromBackingInt(@intCast(request.*)),
        signal,
    ));
}

fn foregroundSupervisorSignalMask() std.posix.sigset_t {
    var mask = std.posix.sigemptyset();
    std.posix.sigaddset(&mask, std.posix.SIG.TERM);
    std.posix.sigaddset(&mask, foreground_session_force_signal);
    return mask;
}

fn mergeForegroundSessionTerminationRequest(
    current: ForegroundSessionTerminationRequest,
    signal: std.posix.SIG,
) ForegroundSessionTerminationRequest {
    if (current == .force or signal == foreground_session_force_signal) return .force;
    if (current == .none and signal == std.posix.SIG.TERM) return .graceful;
    return current;
}

fn foregroundSessionTerminationRequest() ForegroundSessionTerminationRequest {
    return @fromBackingInt(@intCast(
        @as(*volatile std.c.sig_atomic_t, &foreground_session_termination_request).*,
    ));
}

const ForegroundTerminationAction = enum {
    none,
    begin_graceful,
    force,
};

fn decideForegroundTerminationAction(
    request: ForegroundSessionTerminationRequest,
    termination_started_ms: ?i64,
    forced: bool,
    now_ms: i64,
    termination_grace_ms: i64,
) ForegroundTerminationAction {
    if (forced or request == .none) return .none;
    if (request == .force) return .force;
    const started_ms = termination_started_ms orelse return .begin_graceful;
    if (now_ms >= started_ms and
        now_ms - started_ms >= termination_grace_ms)
    {
        return .force;
    }
    return .none;
}

fn foregroundRequestAtDeadline(
    observed: ForegroundSessionTerminationRequest,
    owner_alive: bool,
    deadline_ms: ?i64,
    now_ms: i64,
    at_deadline: ForegroundSessionTerminationRequest,
) ForegroundSessionTerminationRequest {
    if (!owner_alive) return .force;
    if (observed != .none) return observed;
    const deadline = deadline_ms orelse return .none;
    return if (now_ms >= deadline) at_deadline else .none;
}

fn foregroundSessionOwnerAlive() bool {
    var poll_fds = [_]std.posix.pollfd{.{
        .fd = std.posix.STDIN_FILENO,
        .events = std.posix.POLL.IN,
        .revents = 0,
    }};
    return (std.posix.poll(&poll_fds, 0) catch return false) == 0;
}

const ChildWaiter = struct {
    child: *std.process.Child,
    io: std.Io,
    ready: std.atomic.Value(bool) = .init(false),
    /// Set with `ready`, so a loop that waits on it wakes when the child exits.
    done: std.Io.Event = .unset,
    result: std.process.Child.WaitError!std.process.Child.Term = undefined,
    /// The child's entry in the process door, released as soon as the wait
    /// reaps it.
    door_slot: ?process_group.Slot = null,
    /// When the wait returned. Valid once `ready` is observed.
    completed_ms: i64 = 0,
    future: ?std.Io.Future(void) = null,

    fn init(child: *std.process.Child) ChildWaiter {
        return .{
            .child = child,
            .io = io_mod.getIo(),
        };
    }

    fn start(self: *ChildWaiter) !void {
        self.future = try std.Io.concurrent(
            self.io,
            ChildWaiter.waitMain,
            .{self},
        );
    }

    fn waitMain(self: *ChildWaiter) void {
        self.result = self.child.wait(self.io);
        // Right after the reap, so no stop names the id once it is free.
        if (self.door_slot) |slot| process_group.release(slot);
        self.completed_ms = io_mod.milliTimestamp();
        self.ready.store(true, .release);
        self.done.set(self.io);
    }

    fn isReady(self: *const ChildWaiter) bool {
        return self.ready.load(.acquire);
    }

    fn awaitReady(self: *ChildWaiter) !std.process.Child.Term {
        std.debug.assert(self.isReady());
        var future = &self.future.?;
        future.await(self.io);
        return try self.result;
    }

    fn awaitDiscard(self: *ChildWaiter) void {
        var future = &self.future.?;
        future.await(self.io);
    }

    fn abort(self: *ChildWaiter, pid: std.posix.pid_t) void {
        if (self.isReady()) {
            self.awaitDiscard();
            return;
        }
        signalProcess(pid, std.posix.SIG.KILL) catch {};
        self.awaitDiscard();
    }
};

/// The pace at which the foreground supervisor refreshes the target's process
/// tree. On macOS a refresh lists the children of every tracked process, and
/// each list scans the whole process table, so a refresh every millisecond
/// costs a supervisor whose command only waits several percent of a core.
///
/// The pace stays at `foreground_refresh_fast_ns` while the tree can change
/// quickly: for `foreground_refresh_fast_window_ms` after the command starts
/// and after the tracked set grows, and while a stop is in progress. A quiet
/// tree waits twice as long after each refresh, up to
/// `foreground_refresh_slow_ns`, and never past the command's deadline. The
/// target's exit wakes the supervisor at once, so the pace never delays a
/// command's completion. A process that a short-lived parent starts in a
/// quiet stretch is still found: on macOS the lineage scan matches its
/// original parent or the inherited witness when the target exits or a stop
/// begins, and on Linux the supervisor is its subreaper.
const ForegroundRefreshPace = struct {
    interval_ns: u64 = foreground_refresh_fast_ns,
    fast_until_ms: i64,
    tracked: usize = 0,

    fn init(now_ms: i64) ForegroundRefreshPace {
        return .{ .fast_until_ms = now_ms +| foreground_refresh_fast_window_ms };
    }

    /// The wait before the next refresh, after a refresh at `now_ms` that
    /// tracked `tracked` descendants.
    fn next(
        self: *ForegroundRefreshPace,
        now_ms: i64,
        tracked: usize,
        stopping: bool,
        deadline_ms: ?i64,
    ) u64 {
        if (tracked != self.tracked) {
            self.tracked = tracked;
            self.fast_until_ms = now_ms +| foreground_refresh_fast_window_ms;
        }
        self.interval_ns = if (stopping or now_ms < self.fast_until_ms)
            foreground_refresh_fast_ns
        else
            @min(self.interval_ns *| 2, foreground_refresh_slow_ns);
        const deadline = deadline_ms orelse return self.interval_ns;
        if (deadline <= now_ms) return foreground_refresh_fast_ns;
        const left_ns = @as(u64, @intCast(deadline - now_ms)) *| std.time.ns_per_ms;
        return @max(foreground_refresh_fast_ns, @min(self.interval_ns, left_ns));
    }
};

const foreground_refresh_fast_ns: u64 = std.time.ns_per_ms;
const foreground_refresh_slow_ns: u64 = 25 * std.time.ns_per_ms;
const foreground_refresh_fast_window_ms: i64 = 100;

fn waitForForegroundTarget(
    target: *std.process.Child,
    process_witness: ?*const process_tree.DarwinProcessWitness,
    deadline_ms: ?i64,
    command_session: std.posix.pid_t,
    termination_grace_ms: i64,
    at_deadline: ForegroundSessionTerminationRequest,
) !std.process.Child.Term {
    const target_pid = target.id orelse return error.ForegroundTargetMissing;
    var descendants = try process_tree.Tracker.init(std.heap.page_allocator);
    defer descendants.deinit();
    // A tracked orphan can die after the last refresh, so reap once more
    // before the supervisor exits and leaves its zombies to another parent.
    defer _ = descendants.reapExitedChildren(target_pid);
    if (process_witness) |witness| {
        descendants.bindProcessWitness(witness);
    }
    if (comptime builtin.target.os.tag == .macos) {
        try descendants.refresh(target_pid);
        try std.posix.kill(target_pid, std.posix.SIG.CONT);
    }
    var waiter = ChildWaiter.init(target);
    try waiter.start();
    var wait_pending = true;
    defer if (wait_pending) waiter.abort(target_pid);
    var termination_started_ms: ?i64 = null;
    var forced = false;
    var owner_alive = true;
    var pace = ForegroundRefreshPace.init(io_mod.milliTimestamp());

    while (true) {
        const now_ms = io_mod.milliTimestamp();
        if (owner_alive and !foregroundSessionOwnerAlive()) {
            owner_alive = false;
            debug_trace.logf(
                "core",
                "captured command owner liveness closed; forcing process tree cleanup",
                .{},
            );
        }
        const request = foregroundRequestAtDeadline(
            foregroundSessionTerminationRequest(),
            owner_alive,
            deadline_ms,
            now_ms,
            at_deadline,
        );
        if (request == .force) {
            @as(*volatile std.c.sig_atomic_t, &foreground_session_termination_request).* =
                @backingInt(ForegroundSessionTerminationRequest.force);
        }
        try refreshForegroundTargetTree(&descendants, target_pid);
        advanceForegroundTargetTermination(
            &descendants,
            request,
            now_ms,
            &termination_started_ms,
            &forced,
            termination_grace_ms,
        );

        if (waiter.isReady()) {
            wait_pending = false;
            const term = try waiter.awaitReady();
            try refreshForegroundTargetTree(&descendants, target_pid);
            advanceForegroundTargetTermination(
                &descendants,
                foregroundSessionTerminationRequest(),
                io_mod.milliTimestamp(),
                &termination_started_ms,
                &forced,
                termination_grace_ms,
            );
            if (termination_started_ms) |started_ms| {
                try waitForForegroundTargetDescendants(
                    &descendants,
                    target_pid,
                    started_ms,
                    &forced,
                    termination_grace_ms,
                );
                return term;
            }
            const cleanup = try cleanupCompletedForegroundTarget(
                &descendants,
                target_pid,
                command_session,
            );
            if (cleanup.terminated > 0 or cleanup.kept_detached > 0 or cleanup.incomplete) {
                debug_trace.logf(
                    "core",
                    "captured command target completed; tracked descendants terminated count={d} detached daemons kept count={d} incomplete={s}",
                    .{
                        cleanup.terminated,
                        cleanup.kept_detached,
                        if (cleanup.incomplete) "true" else "false",
                    },
                );
            }
            return term;
        }
        const wait_ns = pace.next(
            io_mod.milliTimestamp(),
            descendants.activeProcessCount(),
            request != .none or termination_started_ms != null,
            deadline_ms,
        );
        waiter.done.waitTimeout(waiter.io, .{ .duration = .{
            .raw = .fromNanoseconds(@intCast(wait_ns)),
            .clock = .awake,
        } }) catch {};
    }
}

const CompletedTargetCleanup = struct {
    terminated: usize = 0,
    kept_detached: usize = 0,
    /// The latest pass could not inspect or signal every tracked process.
    incomplete: bool = false,

    fn record(self: *CompletedTargetCleanup, delivery: process_tree.CompletionDelivery) void {
        self.terminated += delivery.delivery.delivered;
        self.kept_detached = delivery.kept_detached;
        self.incomplete = delivery.delivery.incomplete;
    }
};

/// Stops what a naturally completed command left in its session. Daemons
/// that moved to their own session keep running, so background servers that
/// tools start survive between calls. Cancellation, timeout, and owner loss
/// still stop them.
fn cleanupCompletedForegroundTarget(
    descendants: *process_tree.Tracker,
    target_pid: std.posix.pid_t,
    command_session: std.posix.pid_t,
) !CompletedTargetCleanup {
    const started_ms = io_mod.milliTimestamp();
    var cleanup: CompletedTargetCleanup = .{};
    var empty_scans: u8 = 0;
    while (io_mod.milliTimestamp() - started_ms <
        foreground_target_cleanup_wait_ms)
    {
        try refreshForegroundTargetTree(descendants, target_pid);
        cleanup.record(descendants.signalAttached(std.posix.SIG.KILL, command_session));
        if (descendants.anyAttachedAlive(command_session)) {
            empty_scans = 0;
        } else {
            empty_scans += 1;
            if (empty_scans >= 2) return cleanup;
        }
        io_mod.sleep(std.time.ns_per_ms);
    }
    try refreshForegroundTargetTree(descendants, target_pid);
    cleanup.record(descendants.signalAttached(std.posix.SIG.KILL, command_session));
    return cleanup;
}

fn refreshForegroundTargetTree(
    descendants: *process_tree.Tracker,
    target_pid: std.posix.pid_t,
) !void {
    return refreshForegroundTargetTreeWithAdditionalRoot(descendants, target_pid, std.c.getpid());
}

fn refreshForegroundTargetTreeWithAdditionalRoot(
    descendants: *process_tree.Tracker,
    target_pid: std.posix.pid_t,
    additional_root_pid: std.posix.pid_t,
) !void {
    try descendants.refresh(target_pid);
    if (comptime builtin.target.os.tag == .linux) {
        try descendants.refreshAdditionalRoot(additional_root_pid);
        // The supervisor is the child subreaper of the command's tree, so each
        // orphan in it is now the supervisor's child, and a killed one stays a
        // zombie, which `kill -0` counts as alive, until the supervisor reaps
        // it. Reap before the prune below drops the zombies from the list.
        // Only a process's own children can be reaped.
        if (additional_root_pid == std.c.getpid()) {
            _ = descendants.reapExitedChildren(target_pid);
        }
    }
    if (comptime builtin.target.os.tag == .macos) {
        if (foregroundSessionTerminationRequest() != .none) {
            try descendants.refreshLineageProcesses();
        }
    }
    descendants.pruneExited();
}

fn advanceForegroundTargetTermination(
    descendants: *process_tree.Tracker,
    request: ForegroundSessionTerminationRequest,
    now_ms: i64,
    termination_started_ms: *?i64,
    forced: *bool,
    termination_grace_ms: i64,
) void {
    switch (decideForegroundTerminationAction(
        request,
        termination_started_ms.*,
        forced.*,
        now_ms,
        termination_grace_ms,
    )) {
        .none => {},
        .begin_graceful => {
            termination_started_ms.* = now_ms;
            const count = descendants.signalOutsideProcessGroup(
                std.posix.SIG.TERM,
                std.c.getpid(),
            );
            debug_trace.logf(
                "core",
                "captured command termination reached tracked descendants count={d}",
                .{count},
            );
        },
        .force => {
            if (termination_started_ms.* == null) termination_started_ms.* = now_ms;
            forced.* = true;
            forceKillForegroundTargetDescendants(descendants);
        },
    }
}

fn waitForForegroundTargetDescendants(
    descendants: *process_tree.Tracker,
    target_pid: std.posix.pid_t,
    termination_started_ms: i64,
    forced: *bool,
    termination_grace_ms: i64,
) !void {
    var empty_scans: u8 = 0;
    var started_ms: ?i64 = termination_started_ms;
    while (true) {
        const request = foregroundRequestAtDeadline(foregroundSessionTerminationRequest(), foregroundSessionOwnerAlive(), 0, 0, .graceful);
        if (request == .force) @as(*volatile std.c.sig_atomic_t, &foreground_session_termination_request).* = @backingInt(ForegroundSessionTerminationRequest.force);
        try refreshForegroundTargetTree(descendants, target_pid);
        const now_ms = io_mod.milliTimestamp();
        advanceForegroundTargetTermination(descendants, request, now_ms, &started_ms, forced, termination_grace_ms);
        if (forced.*) {
            _ = descendants.signalAll(std.posix.SIG.KILL);
        }
        if (descendants.anyAlive()) {
            empty_scans = 0;
        } else {
            empty_scans += 1;
            if (empty_scans >= 2) return;
        }
        if (forced.* and
            now_ms - termination_started_ms >=
                termination_grace_ms + foreground_target_cleanup_wait_ms)
        {
            return;
        }
        io_mod.sleep(std.time.ns_per_ms);
    }
}

fn forceKillForegroundTargetDescendants(
    descendants: *process_tree.Tracker,
) void {
    const count = descendants.signalAll(std.posix.SIG.KILL);
    debug_trace.logf(
        "core",
        "captured command force-killed tracked descendants count={d}",
        .{count},
    );
}

fn writeForegroundSessionReplaceFailure(
    nonce: []const u8,
    err: anyerror,
) void {
    var buffer: [256]u8 = undefined;
    const message = std.mem.print(
        &buffer,
        foreground_session_replace_failure_prefix ++ "{s}:{s}\n",
        .{ nonce, @errorName(err) },
    ) catch foreground_session_replace_failure_prefix ++ "unknown\n";
    std.Io.File.stderr().writeStreamingAll(io_mod.getIo(), message) catch {};
}

fn exitForegroundSessionSupervisor(term: std.process.Child.Term) noreturn {
    switch (term) {
        .exited => |code| std.process.exit(code),
        .signal => |signal| {
            if (signal != std.posix.SIG.KILL and signal != std.posix.SIG.STOP) {
                const default_action: std.posix.Sigaction = .{
                    .handler = .{ .handler = std.posix.SIG.DFL },
                    .mask = std.posix.sigemptyset(),
                    .flags = 0,
                };
                std.posix.sigaction(signal, &default_action, null);
            }
            var signal_mask = std.posix.sigemptyset();
            std.posix.sigaddset(&signal_mask, signal);
            std.posix.sigprocmask(std.posix.SIG.UNBLOCK, &signal_mask, null);
            std.posix.raise(signal) catch {};
            std.process.exit(128 + @as(u8, @truncate(@backingInt(signal))));
        },
        .stopped, .unknown => std.process.exit(127),
    }
}

/// Executes one command and returns an owned formatted result.
fn executeCommand(
    cfg: Config,
    arena: Allocator,
    command: []const u8,
    cwd: []const u8,
) !command_contract.RunCommandResult {
    var scratch_state = std.heap.ArenaAllocator.init(arena);
    defer mem_utils.deinit_arena_ref(&scratch_state);
    const scratch = scratch_state.allocator();

    var effective_cfg = cfg;
    if (effective_cfg.timeout_started_ms == null) effective_cfg.timeout_started_ms = io_mod.milliTimestamp();
    try ExecutionControl.init(effective_cfg).check();
    return executeRawBash(arena, scratch, effective_cfg, command, cwd);
}

pub fn executeCommandInEnvironment(
    cfg: Config,
    arena: Allocator,
    command: []const u8,
    cwd: []const u8,
    environment: command_environment.Environment,
) !command_contract.RunCommandResult {
    switch (environment) {
        .legacy => return executeCommand(cfg, arena, command, cwd),
        .workspace_clean => return error.InvalidCommandEnvironment,
        .clean, .user => {},
    }

    var scratch_state = std.heap.ArenaAllocator.init(arena);
    defer mem_utils.deinit_arena_ref(&scratch_state);
    const scratch = scratch_state.allocator();

    var effective_cfg = cfg;
    if (effective_cfg.timeout_started_ms == null) effective_cfg.timeout_started_ms = io_mod.milliTimestamp();
    try ExecutionControl.init(effective_cfg).check();
    switch (environment) {
        .user => |shell_path| if (snapshotEligible(shell_path, command)) {
            if (try executeWithSnapshot(arena, scratch, effective_cfg, command, cwd, shell_path)) |result| {
                return result;
            }
        },
        else => {},
    }
    var path_restore_bytes: usize = 0;
    const effective_command = switch (environment) {
        .user => blk: {
            const inherited = io_mod.getenv("PATH") orelse break :blk command;
            if (command.len > shell_resolver.max_path_restore_arg_bytes) {
                debug_trace.logf("core", "command runner path restore bytes={d} skipped={}", .{ @as(usize, 0), true });
                break :blk command;
            }
            const prelude = try shell_resolver.formatPathResetRestore(scratch, inherited) orelse break :blk command;
            if (prelude.len > shell_resolver.max_path_restore_arg_bytes - command.len) {
                debug_trace.logf("core", "command runner path restore bytes={d} skipped={}", .{ prelude.len, true });
                break :blk command;
            }
            path_restore_bytes = prelude.len;
            debug_trace.logf("core", "command runner path restore bytes={d} skipped={}", .{ prelude.len, false });
            break :blk try std.mem.concat(scratch, u8, &.{ prelude, command });
        },
        else => command,
    };
    const invocation = try shell_resolver.capturedInvocation(scratch, environment, effective_command);
    debug_trace.logf(
        "core",
        "command runner explicit environment={s} shell={s} path_restore_bytes={d}",
        .{ @tagName(std.meta.activeTag(environment)), invocation.path, path_restore_bytes },
    );
    return executeRawInvocation(
        arena,
        scratch,
        effective_cfg,
        command,
        cwd,
        &invocation,
    );
}

/// Runs a placed command's launch text (spec L3) as `/bin/sh -c` without `-l`. The
/// runner keeps fx's own environment: no clean start, no zsh prelude and no snapshot
/// replay, so no startup file can change it.
pub fn executeRunnerLaunch(
    cfg: Config,
    arena: Allocator,
    launch_text: []const u8,
    cwd: []const u8,
) !command_contract.RunCommandResult {
    var scratch_state = std.heap.ArenaAllocator.init(arena);
    defer mem_utils.deinit_arena_ref(&scratch_state);
    const scratch = scratch_state.allocator();

    var effective_cfg = cfg;
    effective_cfg.timeout_stop = .graceful;
    effective_cfg.secrets = .keep_all;
    if (effective_cfg.timeout_started_ms == null) effective_cfg.timeout_started_ms = io_mod.milliTimestamp();
    try ExecutionControl.init(effective_cfg).check();
    const invocation = shell_resolver.runnerLaunch(launch_text);
    return executeRawInvocation(arena, scratch, effective_cfg, launch_text, cwd, &invocation);
}

/// Whether this build runs `user` profile commands from the shell snapshot at
/// all. A build without it, such as the single-threaded WebAssembly one,
/// never starts a capture.
pub const runs_from_snapshot = shell_snapshot.isSupported() and supports_foreground_session;

/// Whether a `user` profile command runs in a shell restored from the
/// snapshot. Any other runs the startup files in full.
pub fn snapshotEligible(shell_path: []const u8, command: []const u8) bool {
    if (comptime !runs_from_snapshot) return false;
    // A NUL cannot travel through the stdin script; keep today's argv path,
    // where the process door rejects it.
    return shell_resolver.shellKind(shell_path) != null and
        std.mem.findScalar(u8, command, 0) == null;
}

/// What a command whose approval predates a shell refresh prints instead of
/// running.
const approval_reset_text = "fx did not run this command: the shell startup files changed after it was approved. Request it again to ask for approval.\n";

/// The result for a command whose remembered approval predates a shell
/// refresh. Nothing ran; requesting the command again asks for approval. The
/// refusal is the command's only output, so it reaches the live output and
/// the accepted output, which a running command's result shows as its
/// `output_delta`, as a command's own stderr would.
fn approvalResetResult(
    arena: Allocator,
    cfg: Config,
    command: []const u8,
    cwd: []const u8,
) !command_contract.RunCommandResult {
    debug_trace.logf("core", "command runner rejected stale shell approval", .{});
    try emitAcceptedOutputChunk(cfg, .stderr, approval_reset_text);
    if (cfg.output_chunk_ctx) |ctx| if (cfg.on_output_chunk) |callback| {
        emitOutputChunk(ctx, callback, cfg.output_chunk_lifecycle_id, .stderr, approval_reset_text, cfg.callback_projection) catch |err| {
            debug_trace.logf("core", "command runner dropped the live stale approval notice err={t}", .{err});
        };
    };
    return formatOutputWithStatus(
        arena,
        command,
        cwd,
        .{ .exit_code = 126 },
        "",
        approval_reset_text,
        null,
        false,
    );
}

/// Runs a `user` profile command in a clean shell restored from the process
/// snapshot. Returns null when the command must use full startup instead:
/// no snapshot is available, or its replay failed before the command started.
fn executeWithSnapshot(
    arena: Allocator,
    scratch: Allocator,
    cfg: Config,
    command: []const u8,
    cwd: []const u8,
    shell_path: []const u8,
) !?command_contract.RunCommandResult {
    const owner = shell_snapshot.processOwner();
    const acquired = owner.acquire(shell_path, cwd, .{
        .cancel_flag = cfg.cancel_flag,
        .deadline_ms = ExecutionControl.init(cfg).deadlineMs(),
    }) catch |err| return switch (err) {
        error.Cancelled => error.CancelledBeforeExecution,
        error.TimeoutExpired => error.TimeoutExpired,
    };
    const lease = switch (acquired) {
        .snapshot => |value| value,
        .full_startup => {
            if (cfg.shell_grant_epoch) |epoch| {
                if (epoch != owner.approvalEpoch()) return try approvalResetResult(arena, cfg, command, cwd);
            }
            return null;
        },
    };
    defer lease.release();
    const generation = lease.generation;
    if (cfg.shell_grant_epoch) |epoch| {
        if (epoch != generation.epoch) return try approvalResetResult(arena, cfg, command, cwd);
    }

    var nonce_raw: [foreground_session_failure_nonce_bytes]u8 = undefined;
    io_mod.getIo().random(&nonce_raw);
    const nonce = std.fmt.bytesToHex(nonce_raw, .lower);
    const failure_marker = try std.mem.concat(scratch, u8, &.{
        shell_resolver.snapshot_replay_failure_prefix,
        &nonce,
    });
    const invocation = try shell_resolver.snapshotInvocation(scratch, generation.shell_path, failure_marker);
    const kind = shell_resolver.shellKind(generation.shell_path) orelse return error.UnsupportedShell;
    const script = try shell_resolver.snapshotScript(scratch, kind, generation.replay, command);
    debug_trace.logf(
        "core",
        "command runner snapshot generation={d} shell={s} replay_bytes={d}",
        .{ generation.id, generation.shell_path, generation.replay.len },
    );
    var snapshot_cfg = cfg;
    var presented: ?ReplayMarkerFilter = null;
    var accepted: ?ReplayMarkerFilter = null;
    ReplayMarkerFilter.install(
        &presented,
        failure_marker,
        &snapshot_cfg.output_chunk_ctx,
        &snapshot_cfg.on_output_chunk,
    );
    ReplayMarkerFilter.install(
        &accepted,
        failure_marker,
        &snapshot_cfg.accepted_output_chunk_ctx,
        &snapshot_cfg.on_accepted_output_chunk,
    );
    const result = executeProcessWithScript(
        scratch,
        snapshot_cfg,
        invocation.argv(),
        cwd,
        script,
        &generation.environ,
    ) catch |err| {
        // A run that timed out or was cancelled still reports the output it
        // produced, including any bytes held as a possible marker.
        if (presented) |*filter| filter.finishOrLog();
        if (accepted) |*filter| filter.finishOrLog();
        return err;
    };
    if (snapshotReplayFailed(result, failure_marker)) {
        // The replay stopped before the command started, so the command has
        // not run. Fail this snapshot and let the caller run it once with
        // full startup.
        debug_trace.logf(
            "core",
            "command runner snapshot replay failed generation={d}; dropped its failure marker from the live output; rerunning with full startup",
            .{generation.id},
        );
        owner.markReplayFailed(generation);
        return null;
    }
    if (presented) |*filter| filter.finishOrLog();
    if (accepted) |*filter| try filter.finish();
    return try formatCollectedOutput(arena, command, cwd, result);
}

/// Passes a snapshot run's output on to one of the caller's callbacks without
/// the replay failure marker. A run whose replay failed is discarded and the
/// command reruns with full startup, so the marker must reach neither the live
/// view nor the output the model reads. Stderr bytes that could begin the
/// marker wait for the next chunk, or for `finish` when the run is kept.
const ReplayMarkerFilter = struct {
    const marker_bytes = shell_resolver.snapshot_replay_failure_prefix.len + foreground_session_failure_nonce_hex_bytes;

    marker: []const u8,
    ctx: *anyopaque,
    callback: CommandOutputCallback,
    lifecycle_id: ?types.ToolLifecycleId = null,
    held: [marker_bytes]u8 = undefined,
    held_len: usize = 0,

    /// Puts a filter in `slot` in front of the callback the two fields name,
    /// and points the fields at it. Leaves `slot` null when there is no
    /// callback. `slot` must outlive the run.
    fn install(
        slot: *?ReplayMarkerFilter,
        marker: []const u8,
        ctx_field: *?*anyopaque,
        callback_field: *?CommandOutputCallback,
    ) void {
        std.debug.assert(marker.len == marker_bytes);
        const ctx = ctx_field.* orelse return;
        const callback = callback_field.* orelse return;
        slot.* = .{ .marker = marker, .ctx = ctx, .callback = callback };
        ctx_field.* = &slot.*.?;
        callback_field.* = onChunk;
    }

    fn onChunk(
        raw: *anyopaque,
        lifecycle_id: ?types.ToolLifecycleId,
        stream: CommandOutputStream,
        chunk: []const u8,
    ) anyerror!void {
        const self: *ReplayMarkerFilter = @ptrCast(@alignCast(raw));
        if (stream == .stdout) return self.callback(self.ctx, lifecycle_id, stream, chunk);
        self.lifecycle_id = lifecycle_id;
        var rest = chunk;
        if (self.held_len > 0) rest = try self.resolveHeld(chunk) orelse return;
        while (std.mem.find(u8, rest, self.marker)) |index| {
            try self.forward(rest[0..index]);
            rest = rest[index + self.marker.len ..];
        }
        const keep = markerPrefixAtEnd(rest, self.marker);
        try self.forward(rest[0 .. rest.len - keep]);
        @memcpy(self.held[0..keep], rest[rest.len - keep ..]);
        self.held_len = keep;
    }

    /// Delivers the bytes still held when a kept run ends.
    fn finish(self: *ReplayMarkerFilter) !void {
        const held_len = self.held_len;
        self.held_len = 0;
        try self.forward(self.held[0..held_len]);
    }

    /// `finish` for a path that cannot return the callback's error.
    fn finishOrLog(self: *ReplayMarkerFilter) void {
        const held_len = self.held_len;
        self.finish() catch |err| debug_trace.logf(
            "core",
            "command output dropped {d} held stderr bytes err={t}",
            .{ held_len, err },
        );
    }

    /// Decides the held bytes against the start of `chunk`: forwards the ones
    /// that cannot begin the marker and drops a completed marker. Returns the
    /// part of `chunk` still to scan, or null when all of it is held.
    fn resolveHeld(self: *ReplayMarkerFilter, chunk: []const u8) !?[]const u8 {
        var window: [2 * marker_bytes]u8 = undefined;
        const held_len = self.held_len;
        const take = @min(chunk.len, self.marker.len);
        @memcpy(window[0..held_len], self.held[0..held_len]);
        @memcpy(window[held_len..][0..take], chunk[0..take]);
        const joined = window[0 .. held_len + take];
        self.held_len = 0;

        var start: usize = 0;
        while (start < held_len) : (start += 1) {
            const candidate = joined[start..];
            const compared = @min(candidate.len, self.marker.len);
            if (std.mem.eql(u8, candidate[0..compared], self.marker[0..compared])) break;
        }
        try self.forward(joined[0..start]);
        if (start == held_len) return chunk;
        const candidate = joined[start..];
        if (candidate.len >= self.marker.len) return chunk[start + self.marker.len - held_len ..];
        // Still a partial marker, which means `take` consumed the whole chunk.
        std.debug.assert(take == chunk.len);
        @memcpy(self.held[0..candidate.len], candidate);
        self.held_len = candidate.len;
        return null;
    }

    fn forward(self: *ReplayMarkerFilter, bytes: []const u8) !void {
        if (bytes.len == 0) return;
        try self.callback(self.ctx, self.lifecycle_id, .stderr, bytes);
    }

    /// Length of the longest proper prefix of `marker` that `bytes` ends with.
    fn markerPrefixAtEnd(bytes: []const u8, marker: []const u8) usize {
        var keep = @min(bytes.len, marker.len - 1);
        while (keep > 0) : (keep -= 1) {
            if (std.mem.eql(u8, bytes[bytes.len - keep ..], marker[0..keep])) return keep;
        }
        return 0;
    }
};

fn snapshotReplayFailed(result: CollectedProcess, failure_marker: []const u8) bool {
    return switch (result.status) {
        .exit_code => |code| code == shell_snapshot_replay_failure_exit_code and
            std.mem.find(u8, result.stderr, failure_marker) != null,
        else => false,
    };
}

const shell_snapshot_replay_failure_exit_code: i64 = 125;

const ExecutionControl = struct {
    cancel_flag: ?*std.atomic.Value(bool),
    timeout_ms: ?usize,
    started_ms: i64,

    fn init(cfg: Config) ExecutionControl {
        return .{
            .cancel_flag = cfg.cancel_flag,
            .timeout_ms = cfg.timeout_ms,
            .started_ms = cfg.timeout_started_ms orelse io_mod.milliTimestamp(),
        };
    }

    fn check(self: ExecutionControl) !void {
        if (cancelRequested(self.cancel_flag)) return error.CancelledBeforeExecution;
        if (self.timeout_ms) |timeout_ms| {
            const now_ms = io_mod.milliTimestamp();
            const elapsed_ms: u64 = if (now_ms > self.started_ms) @intCast(now_ms - self.started_ms) else 0;
            if (elapsed_ms >= timeout_ms) return error.TimeoutExpired;
        }
    }

    fn deadlineMs(self: ExecutionControl) ?i64 {
        const timeout_ms = self.timeout_ms orelse return null;
        const timeout_i64 = std.math.cast(i64, timeout_ms) orelse return std.math.maxInt(i64);
        const sum = @addWithOverflow(self.started_ms, timeout_i64);
        return if (sum[1] == 0) sum[0] else std.math.maxInt(i64);
    }
};

fn foreground_supervisor_fallback_deadline_ms(deadline_ms: ?i64) ?i64 {
    const deadline = deadline_ms orelse return null;
    return deadline +| foreground_supervisor_handoff_ms;
}

fn cancelRequested(cancel_flag: ?*std.atomic.Value(bool)) bool {
    return if (cancel_flag) |flag| flag.load(.seq_cst) else false;
}

fn emitAcceptedOutputChunk(
    cfg: Config,
    stream: CommandOutputStream,
    bytes: []const u8,
) !void {
    if (bytes.len == 0) return;
    const ctx = cfg.accepted_output_chunk_ctx orelse return;
    const callback = cfg.on_accepted_output_chunk orelse return;
    try callback(ctx, cfg.output_chunk_lifecycle_id, stream, bytes);
}

const CollectedProcess = struct {
    status: command_contract.CommandStatus,
    output_incomplete: bool = false,
    stdout: []const u8,
    stderr: []const u8,
    stdout_bytes: usize,
    stderr_bytes: usize,
    duration_ms: ?u64 = null,
    truncated: bool = false,
    output_file: ?[]const u8 = null,
    stdout_file: ?[]const u8 = null,
    stderr_file: ?[]const u8 = null,
    stdout_preview: StreamPreviewSnapshot = .{},
    stderr_preview: StreamPreviewSnapshot = .{},
    cancelled: bool = false,
};

const StreamPreviewSnapshot = struct {
    head: []const u8 = "",
    tail: []const u8 = "",
    total_bytes: usize = 0,
    max_bytes: usize = 0,
};

const StreamPreview = struct {
    max_bytes: usize,
    head_limit: usize,
    tail_limit: usize,
    total_bytes: usize = 0,
    head: std.ArrayList(u8) = .empty,
    tail: std.ArrayList(u8) = .empty,

    fn init(max_bytes: usize) StreamPreview {
        const head_limit = if (max_bytes == 0) 0 else (max_bytes + 1) / 2;
        return .{
            .max_bytes = max_bytes,
            .head_limit = head_limit,
            .tail_limit = if (max_bytes > head_limit) max_bytes - head_limit else 0,
        };
    }

    fn deinit(self: *StreamPreview, alloc: Allocator) void {
        self.head.deinit(alloc);
        self.tail.deinit(alloc);
        self.* = undefined;
    }

    fn append(self: *StreamPreview, alloc: Allocator, bytes: []const u8) !void {
        if (bytes.len == 0) return;
        self.total_bytes += bytes.len;

        if (self.head.items.len < self.head_limit) {
            const take = @min(self.head_limit - self.head.items.len, bytes.len);
            try self.head.appendSlice(alloc, bytes[0..take]);
        }

        if (self.tail_limit == 0) return;
        try self.appendTail(alloc, bytes);
    }

    fn appendTail(self: *StreamPreview, alloc: Allocator, bytes: []const u8) !void {
        if (bytes.len >= self.tail_limit) {
            self.tail.clearRetainingCapacity();
            try self.tail.appendSlice(alloc, bytes[bytes.len - self.tail_limit ..]);
            return;
        }

        if (self.tail.items.len + bytes.len > self.tail_limit) {
            const drop = self.tail.items.len + bytes.len - self.tail_limit;
            const keep = self.tail.items.len - drop;
            @memmove(self.tail.items[0..keep], self.tail.items[drop..]);
            self.tail.items.len = keep;
        }
        try self.tail.appendSlice(alloc, bytes);
    }

    fn snapshot(self: *StreamPreview, alloc: Allocator) !StreamPreviewSnapshot {
        return .{
            .head = try self.head.toOwnedSlice(alloc),
            .tail = try self.tail.toOwnedSlice(alloc),
            .total_bytes = self.total_bytes,
            .max_bytes = self.max_bytes,
        };
    }
};

const ArtifactFile = union(enum) {
    external: std.Io.File,
    managed: session_child_store.ManagedFile,

    fn writeAll(self: *ArtifactFile, bytes: []const u8) !void {
        switch (self.*) {
            .external => |file| try file.writeStreamingAll(io_mod.getIo(), bytes),
            .managed => |*file| try file.writeAll(bytes),
        }
    }

    fn sync(self: *ArtifactFile) !void {
        switch (self.*) {
            .external => |file| try file.sync(io_mod.getIo()),
            .managed => |*file| try file.sync(),
        }
    }

    fn close(self: *ArtifactFile) void {
        switch (self.*) {
            .external => |file| file.close(io_mod.getIo()),
            .managed => |*file| file.deinit(),
        }
    }
};

const CommandArtifact = struct {
    output_file: []const u8,
    stdout_file: []const u8,
    stderr_file: []const u8,
    output: ArtifactFile,
    stdout: ArtifactFile,
    stderr: ArtifactFile,
    managed_capability: ?*session_child_store.SessionChildCapability = null,
    output_hasher: std.crypto.hash.sha2.Sha256 =
        std.crypto.hash.sha2.Sha256.init(.{}),

    fn append(self: *CommandArtifact, stream: CommandOutputStream, bytes: []const u8) !void {
        if (bytes.len == 0) return;
        try self.output.writeAll(bytes);
        switch (stream) {
            .stdout => try self.stdout.writeAll(bytes),
            .stderr => try self.stderr.writeAll(bytes),
        }
        self.output_hasher.update(bytes);
    }

    fn close(self: *CommandArtifact) void {
        self.output.close();
        self.stdout.close();
        self.stderr.close();
    }

    fn sync(self: *CommandArtifact) !void {
        try self.output.sync();
        try self.stdout.sync();
        try self.stderr.sync();
    }

    fn contentAddressManagedOutput(
        self: *CommandArtifact,
        alloc: Allocator,
    ) !void {
        const capability = self.managed_capability orelse return;
        var digest: [std.crypto.hash.sha2.Sha256.digest_length]u8 = undefined;
        var hasher = self.output_hasher;
        hasher.final(&digest);
        const source_handle = std.Io.Dir.path.basename(self.output_file);
        const target_handle = try artifact_digest.contentAddressedHandle(
            alloc,
            source_handle,
            command_artifact_log_suffix,
            digest,
        );
        defer alloc.free(target_handle);
        const parent = std.Io.Dir.path.dirname(self.output_file) orelse
            return error.InvalidCommandArtifactPath;
        const target_path = try std.Io.Dir.path.join(
            alloc,
            &.{ parent, target_handle },
        );
        errdefer alloc.free(target_path);
        capability.rename(
            .command_artifacts,
            source_handle,
            target_handle,
        ) catch |err| {
            if (err == error.SessionChildCommitIndeterminate and
                try capability.confirmIndeterminateEntry(
                    .command_artifacts,
                    target_handle,
                ))
            {
                self.output_file = target_path;
                debug_trace.logf(
                    "core",
                    "command artifact rename durability confirmed handle={s}",
                    .{target_handle},
                );
                return;
            }
            return err;
        };
        self.output_file = target_path;
    }
};

const OutputCollector = struct {
    alloc: Allocator,
    cfg: Config,
    stdout: std.ArrayList(u8) = .empty,
    stderr: std.ArrayList(u8) = .empty,
    stdout_preview: StreamPreview,
    stderr_preview: StreamPreview,
    stdout_bytes: usize = 0,
    stderr_bytes: usize = 0,
    artifact: ?CommandArtifact = null,

    fn init(alloc: Allocator, cfg: Config) OutputCollector {
        const preview_limit = streamPreviewLimit(cfg.max_command_output_bytes);
        return .{
            .alloc = alloc,
            .cfg = cfg,
            .stdout_preview = StreamPreview.init(preview_limit),
            .stderr_preview = StreamPreview.init(preview_limit),
        };
    }

    fn deinit(self: *OutputCollector) void {
        if (self.artifact) |*artifact| artifact.close();
        self.stdout.deinit(self.alloc);
        self.stderr.deinit(self.alloc);
        self.stdout_preview.deinit(self.alloc);
        self.stderr_preview.deinit(self.alloc);
        self.* = undefined;
    }

    fn append(self: *OutputCollector, stream: CommandOutputStream, bytes: []const u8) !void {
        if (bytes.len == 0) return;

        switch (stream) {
            .stdout => {
                self.stdout_bytes += bytes.len;
                try self.stdout_preview.append(self.alloc, bytes);
            },
            .stderr => {
                self.stderr_bytes += bytes.len;
                try self.stderr_preview.append(self.alloc, bytes);
            },
        }

        if (self.artifact) |*artifact| {
            try artifact.append(stream, bytes);
            return;
        }

        if (self.totalBytes() > self.cfg.max_command_output_bytes and !self.hasArtifactDestination()) {
            self.stdout.clearRetainingCapacity();
            self.stderr.clearRetainingCapacity();
            return;
        }

        switch (stream) {
            .stdout => try self.stdout.appendSlice(self.alloc, bytes),
            .stderr => try self.stderr.appendSlice(self.alloc, bytes),
        }

        if (self.totalBytes() > self.cfg.max_command_output_bytes) {
            try self.startArtifact();
        }
    }

    fn finish(
        self: *OutputCollector,
        status: command_contract.CommandStatus,
        output_incomplete: bool,
    ) !CollectedProcess {
        if (self.artifact) |*artifact| {
            try artifact.sync();
            try artifact.contentAddressManagedOutput(self.alloc);
            const truncated = self.totalBytes() > self.cfg.max_command_output_bytes;
            return .{
                .status = status,
                .output_incomplete = output_incomplete,
                .stdout = "",
                .stderr = "",
                .stdout_bytes = self.stdout_bytes,
                .stderr_bytes = self.stderr_bytes,
                .truncated = truncated,
                .output_file = artifact.output_file,
                .stdout_file = artifact.stdout_file,
                .stderr_file = artifact.stderr_file,
                .stdout_preview = if (truncated) try self.stdout_preview.snapshot(self.alloc) else .{},
                .stderr_preview = if (truncated) try self.stderr_preview.snapshot(self.alloc) else .{},
            };
        }

        if (self.totalBytes() > self.cfg.max_command_output_bytes) {
            const stdout_preview = try self.stdout_preview.snapshot(self.alloc);
            errdefer {
                self.alloc.free(stdout_preview.head);
                self.alloc.free(stdout_preview.tail);
            }
            const stderr_preview = try self.stderr_preview.snapshot(self.alloc);
            return .{
                .status = status,
                .output_incomplete = output_incomplete,
                .stdout = "",
                .stderr = "",
                .stdout_bytes = self.stdout_bytes,
                .stderr_bytes = self.stderr_bytes,
                .truncated = true,
                .stdout_preview = stdout_preview,
                .stderr_preview = stderr_preview,
            };
        }

        return .{
            .status = status,
            .output_incomplete = output_incomplete,
            .stdout = try self.stdout.toOwnedSlice(self.alloc),
            .stderr = try self.stderr.toOwnedSlice(self.alloc),
            .stdout_bytes = self.stdout_bytes,
            .stderr_bytes = self.stderr_bytes,
        };
    }

    fn totalBytes(self: OutputCollector) usize {
        return self.stdout_bytes + self.stderr_bytes;
    }

    fn hasArtifactDestination(self: OutputCollector) bool {
        return self.cfg.command_artifact_capability != null or self.cfg.command_artifact_dir != null;
    }

    fn startArtifact(self: *OutputCollector) !void {
        if (self.artifact != null) return;
        var artifact = try createCommandArtifact(
            self.alloc,
            self.cfg.command_artifact_capability,
            self.cfg.command_artifact_dir,
        );
        errdefer artifact.close();
        try artifact.append(.stdout, self.stdout.items);
        try artifact.append(.stderr, self.stderr.items);
        debug_trace.logf(
            "core",
            "command output artifact created output_file={s} stdout_file={s} stderr_file={s} stdout_bytes={d} stderr_bytes={d}",
            .{ artifact.output_file, artifact.stdout_file, artifact.stderr_file, self.stdout_bytes, self.stderr_bytes },
        );
        self.stdout.clearRetainingCapacity();
        self.stderr.clearRetainingCapacity();
        self.artifact = artifact;
    }
};

fn finishCollectedProcess(
    output: *OutputCollector,
    status: command_contract.CommandStatus,
    output_incomplete: bool,
    duration_ms: u64,
    source: TerminationSource,
    preserve_cancelled_status: bool,
) !CollectedProcess {
    switch (source) {
        .timed_out => return error.TimeoutExpired,
        .natural => {},
        .cancelled => {
            if (!preserve_cancelled_status and output.totalBytes() == 0) {
                return error.Cancelled;
            }
            if (output.totalBytes() != 0 and output.artifact == null and output.hasArtifactDestination()) {
                output.startArtifact() catch |err| {
                    debug_trace.logf("core", "cancelled command artifact promotion failed err={t}", .{err});
                    return error.Cancelled;
                };
            }
        },
    }

    var result = output.finish(status, output_incomplete) catch |err| {
        if (source != .cancelled) return err;
        debug_trace.logf("core", "cancelled command artifact finalization failed err={t}", .{err});
        return error.Cancelled;
    };
    result.duration_ms = duration_ms;
    result.cancelled = source == .cancelled;
    return result;
}

/// `environ_map` replaces the inherited environment for the command when set.
fn executeProcessWithScript(
    scratch: Allocator,
    cfg: Config,
    argv: []const []const u8,
    cwd: []const u8,
    script: []const u8,
    environ_map: ?*const std.process.Environ.Map,
) !CollectedProcess {
    if (comptime !supports_foreground_session) return error.OperationUnsupported;
    var environment = if (environ_map) |map|
        try map.clone(scratch)
    else
        try io_mod.cloneEnvironMap(scratch);
    defer environment.deinit();
    try applyCommandEnvironment(&environment, cfg);
    return executeProcessWithDetachedSession(
        scratch,
        cfg,
        argv,
        cwd,
        script,
        &environment,
    );
}

const ForegroundSessionPhase = enum {
    pre_ready,
    group_ready,
};

fn executeProcessWithDetachedSession(
    scratch: Allocator,
    cfg: Config,
    argv: []const []const u8,
    cwd: []const u8,
    script: []const u8,
    environ_map: ?*const std.process.Environ.Map,
) !CollectedProcess {
    const executable = try foregroundSessionExecutable(scratch);
    var nonce_bytes: [foreground_session_failure_nonce_bytes]u8 = undefined;
    io_mod.getIo().random(&nonce_bytes);
    const nonce = std.fmt.bytesToHex(nonce_bytes, .lower);
    var failure_marker: [foreground_session_replace_failure_marker_bytes]u8 = undefined;
    @memcpy(
        failure_marker[0..foreground_session_replace_failure_prefix.len],
        foreground_session_replace_failure_prefix,
    );
    @memcpy(
        failure_marker[foreground_session_replace_failure_prefix.len..][0..nonce.len],
        &nonce,
    );
    failure_marker[failure_marker.len - 1] = ':';

    var helper_argv: std.ArrayList([]const u8) = .empty;
    try helper_argv.append(scratch, executable);
    try helper_argv.append(scratch, foreground_session_token);
    const deadline_ms = ExecutionControl.init(cfg).deadlineMs();
    const supervisor_deadline_ms = foreground_supervisor_fallback_deadline_ms(deadline_ms);
    const control_text = try formatForegroundSessionControl(
        scratch,
        supervisor_deadline_ms,
        cfg.termination_grace_ms,
        deadlineRequest(cfg.timeout_stop),
    );
    try helper_argv.append(scratch, control_text);
    try helper_argv.appendSlice(scratch, argv);

    const started_ms = io_mod.milliTimestamp();
    // The supervisor passes its environment through to the target shell. A
    // close's stop gives it its force request, and it stops the command's
    // tree.
    const spawned = try process_group.spawn(io_mod.getIo(), .{
        .argv = helper_argv.items,
        .stdin = .pipe,
        .stdout = .pipe,
        .stderr = .pipe,
        .cwd = .{ .path = cwd },
        .environ_map = environ_map,
    }, .{ .supervisor = true });
    // Released at the end, after the cleanup below reaped the supervisor.
    defer process_group.release(spawned.slot);
    var child = spawned.child;

    var output = OutputCollector.init(scratch, cfg);
    defer output.deinit();

    var phase: ForegroundSessionPhase = .pre_ready;
    var child_needs_cleanup = true;
    errdefer if (child_needs_cleanup) {
        cleanupForegroundSessionChild(&child, phase);
    };

    try waitForForegroundSessionReady(&child, cfg);
    phase = .group_ready;
    try ExecutionControl.init(cfg).check();

    const script_write = child.stdin orelse return error.SpawnFailed;
    child.stdin = null;
    defer script_write.close(io_mod.getIo());

    var script_length: [foreground_session_script_length_bytes]u8 = undefined;
    std.mem.writeInt(u64, &script_length, @intCast(script.len), .little);
    try script_write.writeStreamingAll(io_mod.getIo(), &nonce);
    try script_write.writeStreamingAll(
        io_mod.getIo(),
        &.{foreground_session_release_byte},
    );
    try script_write.writeStreamingAll(io_mod.getIo(), &script_length);
    try script_write.writeStreamingAll(io_mod.getIo(), script);

    var launch_failure_probe = ForegroundLaunchFailureProbe.init(&failure_marker);
    const process_group_id = child.id;
    child_needs_cleanup = false;
    var collected = try collectSpawnedProcess(
        scratch,
        &child,
        &output,
        cfg,
        &launch_failure_probe,
        process_group_id,
        .foreground_supervisor,
        spawned.slot,
    );
    // Judge the deadline at the supervisor's exit, not after the output drain.
    collected.source = reconcileForegroundTerminationSource(
        collected.source,
        deadline_ms,
        collected.natural_completion_ms orelse io_mod.milliTimestamp(),
    );
    const duration_ms = elapsedMs(started_ms, io_mod.milliTimestamp());

    if (foregroundSessionReplacementError(
        collected.status,
        launch_failure_probe,
    )) |launch_err| return launch_err;
    return finishCollectedProcess(
        &output,
        collected.status,
        collected.output_incomplete,
        duration_ms,
        collected.source,
        cfg.force_cancel_flag != null,
    );
}

/// Starts `argv` in a new session through the foreground supervisor, so it
/// has no controlling terminal: an interactive login shell can neither stop
/// on nor draw over the terminal fx runs in. The target's stdin is empty;
/// stdout and stderr are pipes. `child.stdin` stays open as the supervisor's
/// lifeline: closing it ends the session. The caller owns the session and
/// ends it with `finishDetachedSession`.
pub fn spawnDetachedSession(
    scratch: Allocator,
    argv: []const []const u8,
    cwd: []const u8,
    environ_map: ?*const std.process.Environ.Map,
) !DetachedSession {
    if (comptime !supports_foreground_session) return error.OperationUnsupported;
    const executable = try foregroundSessionExecutable(scratch);
    var helper_argv: std.ArrayList([]const u8) = .empty;
    try helper_argv.appendSlice(scratch, &.{ executable, foreground_session_token, "none" });
    try helper_argv.appendSlice(scratch, argv);
    const started_ms = io_mod.milliTimestamp();
    const spawned = try process_group.spawn(io_mod.getIo(), .{
        .argv = helper_argv.items,
        .stdin = .pipe,
        .stdout = .pipe,
        .stderr = .pipe,
        .cwd = .{ .path = cwd },
        .environ_map = environ_map,
    }, .{ .supervisor = true });
    errdefer process_group.release(spawned.slot);
    var child = spawned.child;
    debug_trace.logf("core", "detached session supervisor spawned pid={?d} elapsed_ms={d}", .{
        child.id,
        io_mod.milliTimestamp() - started_ms,
    });
    var phase: ForegroundSessionPhase = .pre_ready;
    errdefer cleanupForegroundSessionChild(&child, phase);
    try waitForForegroundSessionReady(&child, .{ .max_command_output_bytes = 0 });
    phase = .group_ready;
    debug_trace.logf("core", "detached session supervisor ready pid={?d} elapsed_ms={d}", .{
        child.id,
        io_mod.milliTimestamp() - started_ms,
    });

    const input = child.stdin orelse return error.SpawnFailed;
    var nonce_bytes: [foreground_session_failure_nonce_bytes]u8 = undefined;
    io_mod.getIo().random(&nonce_bytes);
    const nonce = std.fmt.bytesToHex(nonce_bytes, .lower);
    var control: [foreground_session_control_bytes]u8 = undefined;
    @memcpy(control[0..nonce.len], &nonce);
    control[foreground_session_release_index] = foreground_session_release_byte;
    std.mem.writeInt(
        u64,
        control[foreground_session_script_length_index..][0..foreground_session_script_length_bytes],
        0,
        .little,
    );
    try input.writeStreamingAll(io_mod.getIo(), &control);
    debug_trace.logf("core", "detached session released pid={?d} elapsed_ms={d}", .{
        child.id,
        io_mod.milliTimestamp() - started_ms,
    });
    return .{ .child = child, .slot = spawned.slot };
}

/// A session from `spawnDetachedSession`: its supervisor, and the entry the
/// process door lists it in until `finishDetachedSession` reaps it.
const DetachedSession = struct {
    child: std.process.Child,
    slot: process_group.Slot,
};

/// Ends a live session from `spawnDetachedSession` and returns how its
/// supervisor exited. Closing the lifeline makes the supervisor stop the
/// target and every descendant it tracks, then exit on its own. fx does not
/// signal the supervisor first: it is a child subreaper, and on gVisor
/// killing a subreaper that still has children ends the whole sandbox. Its
/// process group is killed only if it is still running after
/// `detached_session_exit_wait_ms`.
pub fn finishDetachedSession(
    session: *DetachedSession,
) std.process.Child.WaitError!std.process.Child.Term {
    // After the wait below reaped the supervisor.
    defer process_group.release(session.slot);
    const child = &session.child;
    const io = io_mod.getIo();
    const pid = child.id.?;
    if (child.stdin) |lifeline| {
        lifeline.close(io);
        child.stdin = null;
    }
    debug_trace.logf("core", "detached session lifeline closed pid={d}", .{pid});
    var waiter = ChildWaiter.init(child);
    waiter.door_slot = session.slot;
    waiter.start() catch |err| {
        // The supervisor still exits on its own, so wait for it here.
        debug_trace.logf("core", "detached session exit watch unavailable pid={d} err={t}", .{ pid, err });
        return child.wait(io);
    };
    const deadline_ms = io_mod.milliTimestamp() + detached_session_exit_wait_ms;
    while (!waiter.isReady()) {
        if (io_mod.milliTimestamp() >= deadline_ms) {
            debug_trace.logf(
                "core",
                "detached session supervisor still running after {d} ms; killing its process group pid={d}",
                .{ detached_session_exit_wait_ms, pid },
            );
            signalProcessGroup(pid, std.posix.SIG.KILL) catch |err| {
                debug_trace.logf("core", "detached session process group kill failed pid={d} err={t}", .{ pid, err });
            };
            break;
        }
        io_mod.sleep(std.time.ns_per_ms);
    }
    waiter.awaitDiscard();
    return waiter.result;
}

fn foregroundSessionExecutable(scratch: Allocator) ![]const u8 {
    return self_exe.pathForReexec(scratch);
}

fn waitForForegroundSessionReady(
    child: *std.process.Child,
    cfg: Config,
) !void {
    const ready_read = child.stderr orelse return error.SpawnFailed;
    const setup_started_ms = io_mod.milliTimestamp();
    const control = ExecutionControl.init(cfg);

    while (true) {
        try control.check();
        const now_ms = io_mod.milliTimestamp();
        const setup_elapsed_ms = if (now_ms > setup_started_ms)
            now_ms - setup_started_ms
        else
            0;
        if (setup_elapsed_ms >= foreground_session_setup_timeout_ms) {
            return error.ForegroundSessionSetupTimedOut;
        }

        const remaining_ms = foreground_session_setup_timeout_ms - setup_elapsed_ms;
        const poll_timeout_ms: i32 = @intCast(@min(@as(i64, 50), remaining_ms));
        var poll_fds = [_]std.posix.pollfd{.{
            .fd = ready_read.handle,
            .events = std.posix.POLL.IN,
            .revents = 0,
        }};
        if (try poll_once.pollOnce(&poll_fds, poll_timeout_ms) != .ready) continue;

        const revents = poll_fds[0].revents;
        if ((revents & std.posix.POLL.IN) != 0) {
            var marker: [1]u8 = undefined;
            const marker_len = try std.posix.read(ready_read.handle, &marker);
            if (marker_len == 0) return error.ForegroundSessionSetupFailed;
            if (marker[0] != foreground_session_ready_byte) {
                return error.InvalidForegroundSessionReady;
            }
            return;
        }
        if ((revents & (std.posix.POLL.HUP | std.posix.POLL.ERR | std.posix.POLL.NVAL)) != 0) {
            return error.ForegroundSessionSetupFailed;
        }
    }
}

fn cleanupForegroundSessionChild(
    child: *std.process.Child,
    phase: ForegroundSessionPhase,
) void {
    if (comptime !supports_foreground_session) {
        cleanupChild(child);
        return;
    }
    const pid = child.id orelse return;
    const target_pid = switch (phase) {
        .pre_ready => pid,
        .group_ready => -pid,
    };
    std.posix.kill(target_pid, std.posix.SIG.KILL) catch |err| switch (err) {
        error.ProcessNotFound => {},
        else => debug_trace.logf(
            "core",
            "foreground session cleanup kill failed phase={s} err={t}",
            .{ @tagName(phase), err },
        ),
    };
    _ = child.wait(io_mod.getIo()) catch |err| {
        debug_trace.logf(
            "core",
            "foreground session cleanup wait failed phase={s} err={t}",
            .{ @tagName(phase), err },
        );
    };
}

fn foregroundSessionReplacementError(
    status: command_contract.CommandStatus,
    probe: ForegroundLaunchFailureProbe,
) ?(std.process.ReplaceError || error{CommandLaunchFailed}) {
    switch (status) {
        .exit_code => |code| if (code != foreground_session_replace_failure_exit_code) return null,
        else => return null,
    }
    if (probe.status != .failed) return null;
    return probe.replacement_error orelse error.CommandLaunchFailed;
}

fn streamPreviewLimit(max_command_output_bytes: usize) usize {
    if (max_command_output_bytes == 0) return 0;
    return @max(@as(usize, 1), max_command_output_bytes / 2);
}

fn createCommandArtifact(
    alloc: Allocator,
    capability: ?*session_child_store.SessionChildCapability,
    preferred_dir: ?[]const u8,
) !CommandArtifact {
    if (capability) |managed| {
        return createManagedCommandArtifact(alloc, managed);
    }
    if (preferred_dir) |dir| {
        if (createCommandArtifactInDir(alloc, dir)) |artifact| {
            return artifact;
        } else |err| {
            debug_trace.logf("core", "command artifact preferred dir failed dir={s} err={t}", .{ dir, err });
        }
    }

    const temp_root = io_mod.getenvAbsolutePath("TMPDIR") orelse "/tmp";
    const fallback_dir = try fallbackCommandArtifactDirIn(alloc, temp_root);
    defer alloc.free(fallback_dir);
    return createCommandArtifactInPrivateChild(alloc, temp_root, std.Io.Dir.path.basename(fallback_dir), true) catch |err| {
        if (err == error.OutOfMemory or std.mem.eql(u8, temp_root, "/tmp")) return err;
        const tmp_dir = try fallbackCommandArtifactDirIn(alloc, "/tmp");
        defer alloc.free(tmp_dir);
        return createCommandArtifactInPrivateChild(alloc, "/tmp", std.Io.Dir.path.basename(tmp_dir), true);
    };
}

fn createManagedCommandArtifact(
    alloc: Allocator,
    capability: *session_child_store.SessionChildCapability,
) !CommandArtifact {
    const stem = try alloc.print(
        "{s}{d}-{d}",
        .{
            command_artifact_file_prefix,
            io_mod.milliTimestamp(),
            io_mod.nanoTimestamp(),
        },
    );
    defer alloc.free(stem);
    const output_name = try artifactName(
        alloc,
        stem,
        command_artifact_log_suffix,
    );
    defer alloc.free(output_name);
    const stdout_name = try artifactName(
        alloc,
        stem,
        command_artifact_stdout_suffix,
    );
    defer alloc.free(stdout_name);
    const stderr_name = try artifactName(
        alloc,
        stem,
        command_artifact_stderr_suffix,
    );
    defer alloc.free(stderr_name);

    var output = try capability.createExclusiveFile(
        alloc,
        .command_artifacts,
        output_name,
    );
    errdefer {
        output.deinit();
        capability.delete(.command_artifacts, output_name) catch {};
    }
    var stdout = try capability.createExclusiveFile(
        alloc,
        .command_artifacts,
        stdout_name,
    );
    errdefer {
        stdout.deinit();
        capability.delete(.command_artifacts, stdout_name) catch {};
    }
    var stderr = try capability.createExclusiveFile(
        alloc,
        .command_artifacts,
        stderr_name,
    );
    errdefer {
        stderr.deinit();
        capability.delete(.command_artifacts, stderr_name) catch {};
    }
    const output_file = try alloc.dupe(u8, output.displayPath().?);
    errdefer alloc.free(output_file);
    const stdout_file = try alloc.dupe(u8, stdout.displayPath().?);
    errdefer alloc.free(stdout_file);
    const stderr_file = try alloc.dupe(u8, stderr.displayPath().?);
    errdefer alloc.free(stderr_file);

    return .{
        .output_file = output_file,
        .stdout_file = stdout_file,
        .stderr_file = stderr_file,
        .output = .{ .managed = output },
        .stdout = .{ .managed = stdout },
        .stderr = .{ .managed = stderr },
        .managed_capability = capability,
    };
}

fn createCommandArtifactInDir(alloc: Allocator, dir: []const u8) !CommandArtifact {
    if (!std.Io.Dir.path.isAbsolute(dir)) return error.InvalidPath;
    const trimmed = std.mem.trimEnd(u8, dir, &.{std.Io.Dir.path.sep});
    const parent_path = std.Io.Dir.path.dirname(trimmed) orelse return error.InvalidPath;
    const leaf = std.Io.Dir.path.basename(trimmed);
    if (leaf.len == 0) return error.InvalidPath;
    try config_runtime.makeAbsolutePath(parent_path);
    return createCommandArtifactInPrivateChild(alloc, parent_path, leaf, false);
}

fn createCommandArtifactInPrivateChild(
    alloc: Allocator,
    parent_path: []const u8,
    leaf: []const u8,
    remove_empty_dir_on_err: bool,
) !CommandArtifact {
    const zio = io_mod.getIo();
    var parent = try std.Io.Dir.openDirAbsolute(zio, parent_path, .{ .iterate = true });
    defer parent.close(zio);
    errdefer if (remove_empty_dir_on_err) {
        // Best-effort removal of the newly created nonce dir after closing `verified` (RULES S6).
        parent.deleteDir(zio, leaf) catch {};
    };
    var verified = try io_mod.openOrCreateVerifiedPrivateDirFromDir(parent, leaf);
    defer verified.close();

    const dir = try std.Io.Dir.path.join(alloc, &.{ parent_path, leaf });
    defer alloc.free(dir);
    const stem = try alloc.print(
        "{s}{d}-{d}",
        .{ command_artifact_file_prefix, io_mod.milliTimestamp(), io_mod.nanoTimestamp() },
    );
    defer alloc.free(stem);

    const output_name = try artifactName(alloc, stem, command_artifact_log_suffix);
    defer alloc.free(output_name);
    const stdout_name = try artifactName(alloc, stem, command_artifact_stdout_suffix);
    defer alloc.free(stdout_name);
    const stderr_name = try artifactName(alloc, stem, command_artifact_stderr_suffix);
    defer alloc.free(stderr_name);

    const output_file = try std.Io.Dir.path.join(alloc, &.{ dir, output_name });
    errdefer alloc.free(output_file);
    const stdout_file = try std.Io.Dir.path.join(alloc, &.{ dir, stdout_name });
    errdefer alloc.free(stdout_file);
    const stderr_file = try std.Io.Dir.path.join(alloc, &.{ dir, stderr_name });
    errdefer alloc.free(stderr_file);

    var output = try verified.dir.createFile(zio, output_name, .{
        .exclusive = true,
        .permissions = std.Io.File.Permissions.fromMode(0o600),
    });
    errdefer {
        output.close(zio);
        // Best-effort cleanup of sibling files if a later creation fails.
        verified.dir.deleteFile(zio, output_name) catch {};
    }
    var stdout = try verified.dir.createFile(zio, stdout_name, .{
        .exclusive = true,
        .permissions = std.Io.File.Permissions.fromMode(0o600),
    });
    errdefer {
        stdout.close(zio);
        // Best-effort cleanup of sibling files if a later creation fails.
        verified.dir.deleteFile(zio, stdout_name) catch {};
    }
    const stderr = try verified.dir.createFile(zio, stderr_name, .{
        .exclusive = true,
        .permissions = std.Io.File.Permissions.fromMode(0o600),
    });

    return .{
        .output_file = output_file,
        .stdout_file = stdout_file,
        .stderr_file = stderr_file,
        .output = .{ .external = output },
        .stdout = .{ .external = stdout },
        .stderr = .{ .external = stderr },
    };
}

fn artifactName(
    alloc: Allocator,
    stem: []const u8,
    suffix: []const u8,
) ![]u8 {
    return fmt_rt.allocPrint(alloc, "{s}{s}", .{ stem, suffix });
}

fn fallbackCommandArtifactDirIn(alloc: Allocator, temp_root: []const u8) ![]u8 {
    var nonce: [16]u8 = undefined;
    io_mod.getIo().random(&nonce);
    const nonce_hex = std.fmt.bytesToHex(nonce, .lower);
    const leaf = try fmt_rt.allocPrint(alloc, "{s}-{s}", .{ command_artifact_fallback_dir_name, &nonce_hex });
    defer alloc.free(leaf);
    return std.Io.Dir.path.join(alloc, &.{ temp_root, leaf });
}

fn elapsedMs(started_ms: i64, finished_ms: i64) u64 {
    return if (finished_ms > started_ms) @intCast(finished_ms - started_ms) else 0;
}

fn executeRawBash(
    alloc: Allocator,
    scratch: Allocator,
    cfg: Config,
    command: []const u8,
    cwd: []const u8,
) !command_contract.RunCommandResult {
    return executeRawBashWithResultCommand(
        alloc,
        scratch,
        cfg,
        command,
        command,
        cwd,
    );
}

fn executeRawBashWithResultCommand(
    alloc: Allocator,
    scratch: Allocator,
    cfg: Config,
    execution_command: []const u8,
    result_command: []const u8,
    cwd: []const u8,
) !command_contract.RunCommandResult {
    const argv = [_][]const u8{
        "sh",
        "-lc",
        script_from_stdin_launcher,
    };
    const result = try executeProcessWithScript(
        scratch,
        cfg,
        &argv,
        cwd,
        execution_command,
        null,
    );
    return formatCollectedOutput(alloc, result_command, cwd, result);
}

fn executeRawInvocation(
    alloc: Allocator,
    scratch: Allocator,
    cfg: Config,
    command: []const u8,
    cwd: []const u8,
    invocation: *const shell_resolver.Invocation,
) !command_contract.RunCommandResult {
    if (builtin.target.os.tag == .windows or builtin.target.os.tag == .wasi) {
        return error.InvalidCommandEnvironment;
    }
    const result = try executeProcessWithScript(
        scratch,
        cfg,
        invocation.argv(),
        cwd,
        "",
        null,
    );
    return formatCollectedOutput(alloc, command, cwd, result);
}

test "explicit captured profiles execute exact shells without synthetic stderr" {
    if (builtin.target.os.tag == .windows or builtin.target.os.tag == .wasi) return;
    std.Io.Dir.accessAbsolute(io_mod.getIo(), "/bin/bash", .{}) catch
        return error.SkipZigTest;
    shell_snapshot.resetProcessOwnerForTest(shell_snapshot.real_capture_fn);
    defer shell_snapshot.resetProcessOwnerForTest(shell_snapshot.real_capture_fn);
    const shell_path = "/bin/bash";

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const cfg = Config{
        .max_command_output_bytes = 16 * 1024,
    };
    const command = "printf 'profile-stdout'; printf 'profile-stderr' >&2";

    const clean = try executeCommandInEnvironment(
        cfg,
        arena,
        command,
        "/tmp",
        .{ .clean = shell_path },
    );
    try std.testing.expect(std.mem.find(u8, clean.output, "profile-stdout") != null);
    try std.testing.expect(std.mem.find(u8, clean.output, "profile-stderr") != null);

    const user = try executeCommandInEnvironment(
        cfg,
        arena,
        command,
        "/tmp",
        .{ .user = shell_path },
    );
    try std.testing.expectEqualStrings(
        "exit_code=0\n<stdout>\nprofile-stdout\n</stdout>\n<stderr>\nprofile-stderr\n</stderr>\n",
        user.output,
    );
    if (std.Io.Dir.accessAbsolute(io_mod.getIo(), "/bin/zsh", .{})) {
        const zsh_user = try executeCommandInEnvironment(
            cfg,
            arena,
            command,
            "/tmp",
            .{ .user = "/bin/zsh" },
        );
        try std.testing.expectEqualStrings(
            "exit_code=0\n<stdout>\nprofile-stdout\n</stdout>\n<stderr>\nprofile-stderr\n</stderr>\n",
            zsh_user.output,
        );
    } else |_| {}
}

test "zsh user profile reports natural SIGTERM after alias-safe startup" {
    if (builtin.target.os.tag == .windows or builtin.target.os.tag == .wasi) return;
    std.Io.Dir.accessAbsolute(io_mod.getIo(), "/bin/zsh", .{}) catch
        return error.SkipZigTest;
    shell_snapshot.resetProcessOwnerForTest(shell_snapshot.real_capture_fn);
    defer shell_snapshot.resetProcessOwnerForTest(shell_snapshot.real_capture_fn);

    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "home");
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    try tmp.dir.createDirPath(io_mod.getIo(), "wrapper");

    const home = try io_mod.dirRealpathAlloc(arena, tmp.dir, "home");
    const workspace = try io_mod.dirRealpathAlloc(arena, tmp.dir, "workspace");
    const wrapper_dir = try io_mod.dirRealpathAlloc(arena, tmp.dir, "wrapper");
    const wrapper_path = try std.Io.Dir.path.join(arena, &.{ wrapper_dir, "zsh" });
    const debug_log = try std.Io.Dir.path.join(arena, &.{ workspace, "debug.log" });
    const quoted_home = try shellQuote(arena, home);
    const quoted_debug_log = try shellQuote(arena, debug_log);

    {
        var zshrc = try tmp.dir.createFile(
            io_mod.getIo(),
            "home/.zshrc",
            .{ .truncate = true },
        );
        defer zshrc.close(io_mod.getIo());
        try zshrc.writeStreamingAll(
            io_mod.getIo(),
            "alias builtin='print -r -- INTERCEPTED'\n" ++
                "TRAPDEBUG() { print -r -- \"$ZSH_DEBUG_CMD\" >> \"$FX_SIGTERM_DEBUG_LOG\"; }\n",
        );
    }
    {
        var wrapper = try tmp.dir.createFile(
            io_mod.getIo(),
            "wrapper/zsh",
            .{ .truncate = true },
        );
        defer wrapper.close(io_mod.getIo());
        const source = try arena.print(
            "#!/bin/sh\nexport HOME={s}\nexport ZDOTDIR={s}\nexport FX_SIGTERM_DEBUG_LOG={s}\nexec /bin/zsh \"$@\"\n",
            .{ quoted_home, quoted_home, quoted_debug_log },
        );
        try wrapper.writeStreamingAll(io_mod.getIo(), source);
        try wrapper.setPermissions(
            io_mod.getIo(),
            std.Io.File.Permissions.fromMode(0o700),
        );
    }

    const config = Config{ .max_command_output_bytes = 4096 };
    const signaled = try executeCommandInEnvironment(
        config,
        arena,
        "kill -TERM $$",
        workspace,
        .{ .user = wrapper_path },
    );
    try std.testing.expect(std.mem.startsWith(u8, signaled.output, "signal=15\n"));
    const foreground = signaled.command_result.?;
    try std.testing.expectEqual(@as(?i64, null), foreground.exit_code);
    try std.testing.expectEqual(@as(?u32, @backingInt(std.posix.SIG.TERM)), foreground.signal);

    // The startup files ran once into the snapshot. The aliased `builtin`
    // could not intercept the alias-safe `\builtin eval` that runs the
    // command, and the replayed TRAPDEBUG still observed it. The log holds a
    // line for each command TRAPDEBUG saw, and Debian's and Ubuntu's global
    // compinit defines hundreds of functions, so it can pass 64 KiB.
    const debug_output = try readAbsoluteFile(arena, debug_log, 4 * 1024 * 1024);
    try std.testing.expect(std.mem.find(u8, debug_output, "builtin eval") != null);
    try std.testing.expect(std.mem.find(u8, debug_output, "kill -TERM $$") != null);
    try std.testing.expect(std.mem.find(u8, signaled.output, "INTERCEPTED") == null);

    const trapped = try executeCommandInEnvironment(
        config,
        arena,
        "trap 'exit 42' TERM; kill -TERM $$",
        workspace,
        .{ .user = wrapper_path },
    );
    try std.testing.expectEqual(@as(?i64, 42), trapped.command_result.?.exit_code);
    try std.testing.expectEqual(@as(?u32, null), trapped.command_result.?.signal);
}

const SnapshotTestShell = struct { home: []const u8, workspace: []const u8, shell: []const u8 };

fn writeSnapshotTestShell(
    arena: Allocator,
    tmp: *std.testing.TmpDir,
    zshrc: []const u8,
) !SnapshotTestShell {
    return writeSnapshotTestShellFor(arena, tmp, "zsh", ".zshrc", zshrc);
}

/// Writes a wrapper named after the shell that pins HOME (and ZDOTDIR) to a
/// temporary home holding `rc_name`.
fn writeSnapshotTestShellFor(
    arena: Allocator,
    tmp: *std.testing.TmpDir,
    shell_name: []const u8,
    rc_name: []const u8,
    rc: []const u8,
) !SnapshotTestShell {
    try tmp.dir.createDirPath(io_mod.getIo(), "home");
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    try tmp.dir.createDirPath(io_mod.getIo(), "wrapper");
    const home = try io_mod.dirRealpathAlloc(arena, tmp.dir, "home");
    const workspace = try io_mod.dirRealpathAlloc(arena, tmp.dir, "workspace");
    const wrapper_dir = try io_mod.dirRealpathAlloc(arena, tmp.dir, "wrapper");
    const rc_path = try std.Io.Dir.path.join(arena, &.{ "home", rc_name });
    try tmp.dir.writeFile(io_mod.getIo(), .{ .sub_path = rc_path, .data = rc });
    const source = try arena.print(
        "#!/bin/sh\nexport HOME={s}\nexport ZDOTDIR={s}\nexec /bin/{s} \"$@\"\n",
        .{ try shellQuote(arena, home), try shellQuote(arena, home), shell_name },
    );
    const wrapper_path = try std.Io.Dir.path.join(arena, &.{ "wrapper", shell_name });
    var wrapper = try tmp.dir.createFile(io_mod.getIo(), wrapper_path, .{ .truncate = true });
    defer wrapper.close(io_mod.getIo());
    try wrapper.writeStreamingAll(io_mod.getIo(), source);
    try wrapper.setPermissions(io_mod.getIo(), std.Io.File.Permissions.fromMode(0o700));
    return .{
        .home = home,
        .workspace = workspace,
        .shell = try std.Io.Dir.path.join(arena, &.{ wrapper_dir, shell_name }),
    };
}

test "bash user profile commands reuse one startup-file snapshot" {
    if (comptime !shell_snapshot.isSupported() or !supports_foreground_session) return;
    std.Io.Dir.accessAbsolute(io_mod.getIo(), "/bin/bash", .{}) catch
        return error.SkipZigTest;
    shell_snapshot.resetProcessOwnerForTest(shell_snapshot.real_capture_fn);
    defer shell_snapshot.resetProcessOwnerForTest(shell_snapshot.real_capture_fn);

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const paths = try writeSnapshotTestShellFor(
        arena,
        &tmp,
        "bash",
        ".bash_profile",
        "printf 'loaded\\n' >> \"$HOME/rc-loads.log\"\n" ++
            "alias fxsnap_alias='printf alias-ok'\n" ++
            "fxsnap_fn() { printf function-ok; }\n" ++
            "export PATH=\"$HOME/marker-bin:$PATH\"\n" ++
            "export FXSNAP_EXPORT=exported\n",
    );

    const config = Config{ .max_command_output_bytes = 64 * 1024 };
    const first = try executeCommandInEnvironment(
        config,
        arena,
        "trap 'echo trap-ok >&2' EXIT; echo stderr-ok >&2; " ++
            "fxsnap_alias; echo; fxsnap_fn; echo; echo $FXSNAP_EXPORT; " ++
            "case :$PATH: in *:$HOME/marker-bin:*) echo path-ok;; esac; cat; echo stdin-closed",
        paths.workspace,
        .{ .user = paths.shell },
    );
    // The command and its exit trap write to stderr after the replay hid it.
    inline for (.{ "alias-ok", "function-ok", "exported", "path-ok", "stdin-closed", "stderr-ok", "trap-ok" }) |expected| {
        try std.testing.expect(std.mem.find(u8, first.output, expected) != null);
    }
    try std.testing.expect(std.mem.startsWith(u8, first.output, "exit_code=0\n"));

    _ = try executeCommandInEnvironment(config, arena, "cd /; export FXSNAP_LEAK=1", paths.workspace, .{ .user = paths.shell });
    const third = try executeCommandInEnvironment(
        config,
        arena,
        "echo \"pwd=$PWD leak=${FXSNAP_LEAK-unset}\"; exit 7",
        paths.workspace,
        .{ .user = paths.shell },
    );
    const expected_pwd = try arena.print("pwd={s} leak=unset", .{paths.workspace});
    try std.testing.expect(std.mem.find(u8, third.output, expected_pwd) != null);
    try std.testing.expectEqual(@as(?i64, 7), third.command_result.?.exit_code);

    const loads_path = try std.Io.Dir.path.join(arena, &.{ paths.home, "rc-loads.log" });
    try std.testing.expectEqualStrings("loaded\n", try readAbsoluteFile(arena, loads_path, 4096));
}

test "bash user profile snapshot restores a helper that needs extglob" {
    if (comptime !shell_snapshot.isSupported() or !supports_foreground_session) return;
    std.Io.Dir.accessAbsolute(io_mod.getIo(), "/bin/bash", .{}) catch
        return error.SkipZigTest;
    shell_snapshot.resetProcessOwnerForTest(shell_snapshot.real_capture_fn);
    defer shell_snapshot.resetProcessOwnerForTest(shell_snapshot.real_capture_fn);

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    // bash parses `@(a|b)` only with extglob on, so a replay that defines
    // the helper before it restores the option fails as a whole.
    const paths = try writeSnapshotTestShellFor(
        arena,
        &tmp,
        "bash",
        ".bash_profile",
        "printf 'loaded\\n' >> \"$HOME/rc-loads.log\"\n" ++
            "shopt -s extglob\n" ++
            "_fxsnap_glob_helper() { case $1 in @(a|b)) printf 'glob-ok\\n';; esac; }\n",
    );
    const config = Config{ .max_command_output_bytes = 16 * 1024 };
    for (0..2) |_| {
        const result = try executeCommandInEnvironment(config, arena, "_fxsnap_glob_helper a", paths.workspace, .{ .user = paths.shell });
        try std.testing.expectEqualStrings("exit_code=0\n<stdout>\nglob-ok\n</stdout>\n", result.output);
    }
    // Both commands ran from the snapshot, so startup ran only for its capture.
    const loads_path = try std.Io.Dir.path.join(arena, &.{ paths.home, "rc-loads.log" });
    try std.testing.expectEqualStrings("loaded\n", try readAbsoluteFile(arena, loads_path, 4096));
}

test "user profile commands reuse one startup-file snapshot" {
    if (comptime !shell_snapshot.isSupported() or !supports_foreground_session) return;
    std.Io.Dir.accessAbsolute(io_mod.getIo(), "/bin/zsh", .{}) catch
        return error.SkipZigTest;
    shell_snapshot.resetProcessOwnerForTest(shell_snapshot.real_capture_fn);
    defer shell_snapshot.resetProcessOwnerForTest(shell_snapshot.real_capture_fn);

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    // Thousands of functions push the replay past the pipe buffer, so the
    // supervisor must stream it while the shell reads.
    const paths = try writeSnapshotTestShell(
        arena,
        &tmp,
        "print -r -- loaded >> \"$HOME/rc-loads.log\"\n" ++
            "alias fxsnap_alias='print -r -- alias-ok'\n" ++
            "fxsnap_fn() { print -r -- function-ok; }\n" ++
            "export PATH=\"$HOME/marker-bin:$PATH\"\n" ++
            "export FXSNAP_EXPORT=exported\n" ++
            "for i in {1..3000}; do eval \"fxsnap_bulk_$i() { print -r -- bulk-$i; }\"; done\n",
    );

    const config = Config{ .max_command_output_bytes = 64 * 1024 };
    const first = try executeCommandInEnvironment(
        config,
        arena,
        "trap 'print -r -- trap-ok >&2' EXIT; print -r -- stderr-ok >&2; " ++
            "fxsnap_alias; fxsnap_fn; print -r -- $FXSNAP_EXPORT; " ++
            "case :$PATH: in *:$HOME/marker-bin:*) print -r -- path-ok;; esac; " ++
            "fxsnap_bulk_2999; cat; print -r -- stdin-closed",
        paths.workspace,
        .{ .user = paths.shell },
    );
    // The command and its exit trap write to stderr after the replay hid it.
    inline for (.{ "alias-ok", "function-ok", "exported", "path-ok", "bulk-2999", "stdin-closed", "stderr-ok", "trap-ok" }) |expected| {
        try std.testing.expect(std.mem.find(u8, first.output, expected) != null);
    }
    try std.testing.expect(std.mem.startsWith(u8, first.output, "exit_code=0\n"));

    _ = try executeCommandInEnvironment(
        config,
        arena,
        "cd /; export FXSNAP_LEAK=1; alias fxsnap_new='print leaked'",
        paths.workspace,
        .{ .user = paths.shell },
    );
    const third = try executeCommandInEnvironment(
        config,
        arena,
        "print -r -- \"pwd=$PWD leak=${FXSNAP_LEAK-unset}\"; " ++
            "alias fxsnap_new >/dev/null 2>&1 || print -r -- alias-unset; exit 7",
        paths.workspace,
        .{ .user = paths.shell },
    );
    const expected_pwd = try arena.print("pwd={s} leak=unset", .{paths.workspace});
    try std.testing.expect(std.mem.find(u8, third.output, expected_pwd) != null);
    try std.testing.expect(std.mem.find(u8, third.output, "alias-unset") != null);
    try std.testing.expectEqual(@as(?i64, 7), third.command_result.?.exit_code);

    const loads_path = try std.Io.Dir.path.join(arena, &.{ paths.home, "rc-loads.log" });
    const loads = try readAbsoluteFile(arena, loads_path, 4096);
    try std.testing.expectEqualStrings("loaded\n", loads);
}

test "bash user profile snapshot restores a replay larger than the pipe buffer" {
    if (comptime !shell_snapshot.isSupported() or !supports_foreground_session) return;
    std.Io.Dir.accessAbsolute(io_mod.getIo(), "/bin/bash", .{}) catch
        return error.SkipZigTest;
    shell_snapshot.resetProcessOwnerForTest(shell_snapshot.real_capture_fn);
    defer shell_snapshot.resetProcessOwnerForTest(shell_snapshot.real_capture_fn);

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    // bash 3.2, macOS's /bin/bash, sources a pipe only as far as the bytes
    // it holds at that moment. Thousands of functions push the replay well
    // past that, so a partial read would lose the last ones and the command.
    const paths = try writeSnapshotTestShellFor(
        arena,
        &tmp,
        "bash",
        ".bash_profile",
        "printf 'loaded\\n' >> \"$HOME/rc-loads.log\"\n" ++
            "for i in {1..3000}; do eval \"fxsnap_bulk_$i() { printf 'bulk-$i\\n'; }\"; done\n",
    );
    const config = Config{ .max_command_output_bytes = 16 * 1024 };
    for (0..2) |_| {
        const result = try executeCommandInEnvironment(config, arena, "fxsnap_bulk_2999", paths.workspace, .{ .user = paths.shell });
        try std.testing.expectEqualStrings("exit_code=0\n<stdout>\nbulk-2999\n</stdout>\n", result.output);
    }
    // Both commands ran from the snapshot, so startup ran only for its capture.
    const loads_path = try std.Io.Dir.path.join(arena, &.{ paths.home, "rc-loads.log" });
    try std.testing.expectEqualStrings("loaded\n", try readAbsoluteFile(arena, loads_path, 4096));
}

test "zsh user profile snapshot restores a function that replaces a default alias" {
    if (comptime !shell_snapshot.isSupported() or !supports_foreground_session) return;
    std.Io.Dir.accessAbsolute(io_mod.getIo(), "/bin/zsh", .{}) catch
        return error.SkipZigTest;
    shell_snapshot.resetProcessOwnerForTest(shell_snapshot.real_capture_fn);
    defer shell_snapshot.resetProcessOwnerForTest(shell_snapshot.real_capture_fn);

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    // zsh starts with a `run-help` alias, and Debian's and Ubuntu's global
    // zshrc replace it with a function, as this startup file does.
    const paths = try writeSnapshotTestShell(
        arena,
        &tmp,
        "print -r -- loaded >> \"$HOME/rc-loads.log\"\n" ++
            "unalias run-help\n" ++
            "run-help() { print -r -- run-help-function; }\n",
    );
    const config = Config{ .max_command_output_bytes = 16 * 1024 };
    for (0..2) |_| {
        const result = try executeCommandInEnvironment(config, arena, "run-help", paths.workspace, .{ .user = paths.shell });
        try std.testing.expectEqualStrings("exit_code=0\n<stdout>\nrun-help-function\n</stdout>\n", result.output);
    }
    // Both commands ran from the snapshot, so startup ran only for its capture.
    const loads_path = try std.Io.Dir.path.join(arena, &.{ paths.home, "rc-loads.log" });
    try std.testing.expectEqualStrings("loaded\n", try readAbsoluteFile(arena, loads_path, 4096));
}

test "user profile command with an approval from an earlier shell epoch does not run" {
    if (comptime !shell_snapshot.isSupported() or !supports_foreground_session) return;
    std.Io.Dir.accessAbsolute(io_mod.getIo(), "/bin/zsh", .{}) catch
        return error.SkipZigTest;
    shell_snapshot.resetProcessOwnerForTest(shell_snapshot.real_capture_fn);
    defer shell_snapshot.resetProcessOwnerForTest(shell_snapshot.real_capture_fn);

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const paths = try writeSnapshotTestShell(arena, &tmp, "alias fxsnap_alias='print -r -- alias-ok'\n");
    const marker_path = try std.Io.Dir.path.join(arena, &.{ paths.workspace, "ran.log" });
    const command = try arena.print("print -r -- ran >> {s}", .{try shellQuote(arena, marker_path)});

    // The grant was checked under epoch 0; a refresh moved the shell to 1.
    shell_snapshot.processOwner().markDirty(.user_reload);
    var live: StreamCapture = .{ .alloc = std.testing.allocator };
    defer live.deinit();
    var accepted: StreamCapture = .{ .alloc = std.testing.allocator };
    defer accepted.deinit();
    const stale = try executeCommandInEnvironment(
        .{
            .max_command_output_bytes = 16 * 1024,
            .shell_grant_epoch = 0,
            .output_chunk_ctx = &live,
            .on_output_chunk = StreamCapture.onChunk,
            .accepted_output_chunk_ctx = &accepted,
            .on_accepted_output_chunk = StreamCapture.onChunk,
        },
        arena,
        command,
        paths.workspace,
        .{ .user = paths.shell },
    );
    try std.testing.expectEqual(@as(?i64, 126), stale.command_result.?.exit_code);
    try std.testing.expect(std.mem.find(u8, stale.output, "changed after it was approved") != null);
    // The agent and the person see why nothing ran, as they see a command's
    // own stderr.
    try std.testing.expect(live.contains(.stderr, approval_reset_text));
    try std.testing.expect(accepted.contains(.stderr, approval_reset_text));
    std.Io.Dir.accessAbsolute(io_mod.getIo(), marker_path, .{}) catch |err| {
        try std.testing.expectEqual(error.FileNotFound, err);
    };

    const current = try executeCommandInEnvironment(
        .{ .max_command_output_bytes = 16 * 1024, .shell_grant_epoch = shell_snapshot.processOwner().approvalEpoch() },
        arena,
        command,
        paths.workspace,
        .{ .user = paths.shell },
    );
    try std.testing.expectEqual(@as(?i64, 0), current.command_result.?.exit_code);
    try std.testing.expectEqualStrings("ran\n", try readAbsoluteFile(arena, marker_path, 4096));
}

fn brokenReplayCapture(request: shell_snapshot.CaptureRequest) shell_snapshot.CaptureOutcome {
    const generation = shell_snapshot.Generation.create() catch return .{ .failed = .out_of_memory };
    const alloc = generation.arena.allocator();
    generation.shell_path = alloc.dupe(u8, request.shell_path) catch {
        generation.destroy();
        return .{ .failed = .out_of_memory };
    };
    generation.replay = "fxsnap_broken() {\n";
    generation.environ.put("PATH", "/usr/bin:/bin") catch {};
    return .{ .ready = generation };
}

/// Runs `command` once with both output callbacks captured, through a replay
/// that fails, and checks that only the full-startup rerun's stdout `done\n`
/// reached either callback: no replay error and no failure marker.
fn expectFailedReplayHidden(
    arena: Allocator,
    command: []const u8,
    paths: SnapshotTestShell,
) !void {
    var presented: StreamCapture = .{ .alloc = arena };
    var accepted: StreamCapture = .{ .alloc = arena };
    const config = Config{
        .max_command_output_bytes = 16 * 1024,
        .output_chunk_ctx = &presented,
        .on_output_chunk = StreamCapture.onChunk,
        .accepted_output_chunk_ctx = &accepted,
        .on_accepted_output_chunk = StreamCapture.onChunk,
    };
    const result = try executeCommandInEnvironment(config, arena, command, paths.workspace, .{ .user = paths.shell });
    for ([_]*const StreamCapture{ &presented, &accepted }) |capture| {
        var streamed: std.ArrayList(u8) = .empty;
        for (capture.streams.items, capture.chunks.items) |stream, chunk| {
            try std.testing.expectEqual(CommandOutputStream.stdout, stream);
            try streamed.appendSlice(arena, chunk);
        }
        try std.testing.expectEqualStrings("done\n", streamed.items);
    }
    try std.testing.expect(std.mem.startsWith(u8, result.output, "exit_code=0\n"));
    try std.testing.expect(std.mem.find(u8, result.output, "done") != null);
    try std.testing.expect(std.mem.find(u8, result.output, shell_resolver.snapshot_replay_failure_prefix) == null);
}

test "user profile command reruns once with full startup after a failed replay" {
    if (comptime !shell_snapshot.isSupported() or !supports_foreground_session) return;
    std.Io.Dir.accessAbsolute(io_mod.getIo(), "/bin/zsh", .{}) catch
        return error.SkipZigTest;
    shell_snapshot.resetProcessOwnerForTest(brokenReplayCapture);
    defer shell_snapshot.resetProcessOwnerForTest(shell_snapshot.real_capture_fn);

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const paths = try writeSnapshotTestShell(
        arena,
        &tmp,
        "print -r -- loaded >> \"$HOME/rc-loads.log\"\n",
    );
    const marker_path = try std.Io.Dir.path.join(arena, &.{ paths.workspace, "runs.log" });
    const command = try arena.print("print -r -- ran >> {s}; print -r -- done", .{try shellQuote(arena, marker_path)});
    const config = Config{ .max_command_output_bytes = 16 * 1024 };

    try expectFailedReplayHidden(arena, command, paths);
    try std.testing.expectEqualStrings("ran\n", try readAbsoluteFile(arena, marker_path, 4096));

    // Later commands fall back to full startup without retrying the replay.
    _ = try executeCommandInEnvironment(config, arena, command, paths.workspace, .{ .user = paths.shell });
    try std.testing.expectEqualStrings("ran\nran\n", try readAbsoluteFile(arena, marker_path, 4096));
    const loads_path = try std.Io.Dir.path.join(arena, &.{ paths.home, "rc-loads.log" });
    try std.testing.expectEqualStrings("loaded\nloaded\n", try readAbsoluteFile(arena, loads_path, 4096));
    var notice_buffer: [256]u8 = undefined;
    const notice = shell_snapshot.processOwner().takeUiNotice(&notice_buffer).?;
    try std.testing.expect(std.mem.find(u8, notice, "could not be restored") != null);
}

test "bash user profile command hides a failed replay from its output" {
    if (comptime !shell_snapshot.isSupported() or !supports_foreground_session) return;
    std.Io.Dir.accessAbsolute(io_mod.getIo(), "/bin/bash", .{}) catch
        return error.SkipZigTest;
    shell_snapshot.resetProcessOwnerForTest(brokenReplayCapture);
    defer shell_snapshot.resetProcessOwnerForTest(shell_snapshot.real_capture_fn);

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const paths = try writeSnapshotTestShellFor(arena, &tmp, "bash", ".bash_profile", "");
    try expectFailedReplayHidden(arena, "echo done", paths);
}

test "timed-out user profile command keeps stderr that could begin the replay marker" {
    if (comptime !shell_snapshot.isSupported() or !supports_foreground_session) return;
    std.Io.Dir.accessAbsolute(io_mod.getIo(), "/bin/zsh", .{}) catch
        return error.SkipZigTest;
    shell_snapshot.resetProcessOwnerForTest(shell_snapshot.real_capture_fn);
    defer shell_snapshot.resetProcessOwnerForTest(shell_snapshot.real_capture_fn);

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const paths = try writeSnapshotTestShell(arena, &tmp, "");
    // Capture the snapshot first so the timeout covers only the command.
    _ = try executeCommandInEnvironment(
        .{ .max_command_output_bytes = 1024 },
        arena,
        "true",
        paths.workspace,
        .{ .user = paths.shell },
    );

    // The trailing `f` could begin the marker, so the filter holds it until
    // the run ends, which here is a timeout. The command writes its ready file
    // after the text, so a run that its timeout stopped before then checks
    // nothing (`testing_timeout`).
    const Run = struct {
        arena: Allocator,
        command: []const u8,
        workspace: []const u8,
        shell: []const u8,
        ready_path: []const u8,
        accepted: StreamCapture,

        fn attempt(self: *@This(), timeout_ms: usize) !bool {
            self.accepted = .{ .alloc = self.arena };
            try std.testing.expectError(error.TimeoutExpired, executeCommandInEnvironment(.{
                .max_command_output_bytes = 1024,
                .accepted_output_chunk_ctx = &self.accepted,
                .on_accepted_output_chunk = StreamCapture.onChunk,
                .timeout_ms = timeout_ms,
            }, self.arena, self.command, self.workspace, .{ .user = self.shell }));
            return absoluteFileExists(self.ready_path);
        }
    };
    const ready_path = try std.Io.Dir.path.join(arena, &.{ paths.workspace, "stderr-ready.txt" });
    var run: Run = .{
        .arena = arena,
        .command = try arena.print("printf 'waiting f' >&2; : > {s}; sleep 30", .{try shellQuote(arena, ready_path)}),
        .workspace = paths.workspace,
        .shell = paths.shell,
        .ready_path = ready_path,
        .accepted = .{ .alloc = arena },
    };
    _ = try testing_timeout.doubleUntilStarted(1000, marker_wait_ms, &run, Run.attempt);
    var streamed: std.ArrayList(u8) = .empty;
    for (run.accepted.streams.items, run.accepted.chunks.items) |stream, chunk| {
        try std.testing.expectEqual(CommandOutputStream.stderr, stream);
        try streamed.appendSlice(arena, chunk);
    }
    try std.testing.expectEqualStrings("waiting f", streamed.items);
}

test "replay marker filter drops the marker however chunks split it" {
    const marker = shell_resolver.snapshot_replay_failure_prefix ++ "0123456789abcdef0123456789abcdef";
    const Sink = struct {
        alloc: Allocator,
        stdout: std.ArrayList(u8) = .empty,
        stderr: std.ArrayList(u8) = .empty,

        fn onChunk(ctx: *anyopaque, _: ?types.ToolLifecycleId, stream: CommandOutputStream, chunk: []const u8) !void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            const list = switch (stream) {
                .stdout => &self.stdout,
                .stderr => &self.stderr,
            };
            try list.appendSlice(self.alloc, chunk);
        }
    };
    const cases = [_]struct { input: []const u8, expected: []const u8 }{
        .{ .input = marker, .expected = "" },
        .{ .input = "warning\n" ++ marker, .expected = "warning\n" },
        .{ .input = "ff" ++ marker ++ "f", .expected = "fff" },
        // Partial markers that never complete pass through unchanged.
        .{ .input = "err\nfx-shell-snapshot\nfx-done\n", .expected = "err\nfx-shell-snapshot\nfx-done\n" },
        .{ .input = "ends with fx-shell-snap", .expected = "ends with fx-shell-snap" },
    };
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for (cases) |case| {
        // Every cut into two chunks, then one byte per chunk.
        for (0..case.input.len + 2) |cut| {
            var sink: Sink = .{ .alloc = arena };
            var slot: ?ReplayMarkerFilter = null;
            var ctx: ?*anyopaque = &sink;
            var callback: ?CommandOutputCallback = Sink.onChunk;
            ReplayMarkerFilter.install(&slot, marker, &ctx, &callback);
            if (cut <= case.input.len) {
                try callback.?(ctx.?, null, .stderr, case.input[0..cut]);
                // Stdout is never filtered.
                try callback.?(ctx.?, null, .stdout, marker);
                try callback.?(ctx.?, null, .stderr, case.input[cut..]);
            } else {
                for (case.input, 0..) |_, index| {
                    try callback.?(ctx.?, null, .stderr, case.input[index..][0..1]);
                }
                try callback.?(ctx.?, null, .stdout, marker);
            }
            try slot.?.finish();
            try std.testing.expectEqualStrings(case.expected, sink.stderr.items);
            try std.testing.expectEqualStrings(marker, sink.stdout.items);
        }
    }
}

test "zsh commands keep words that start with = literal in every captured profile" {
    if (comptime !shell_snapshot.isSupported() or !supports_foreground_session) return;
    std.Io.Dir.accessAbsolute(io_mod.getIo(), "/bin/zsh", .{}) catch
        return error.SkipZigTest;
    shell_snapshot.resetProcessOwnerForTest(shell_snapshot.real_capture_fn);
    defer shell_snapshot.resetProcessOwnerForTest(shell_snapshot.real_capture_fn);

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    // Startup files that turn the option on explicitly do not reach the command.
    const paths = try writeSnapshotTestShell(
        arena,
        &tmp,
        "print -r -- loaded >> \"$HOME/rc-loads.log\"\nsetopt equals\n",
    );
    const loads_path = try std.Io.Dir.path.join(arena, &.{ paths.home, "rc-loads.log" });
    const command = "echo before; echo ======; [ x == x ] && echo same; echo after";
    const expected = "exit_code=0\n<stdout>\nbefore\n======\nsame\nafter\n</stdout>\n";
    const config = Config{ .max_command_output_bytes = 16 * 1024 };

    const clean = try executeCommandInEnvironment(config, arena, command, paths.workspace, .{ .clean = "/bin/zsh" });
    try std.testing.expectEqualStrings(expected, clean.output);

    const snapshot = try executeCommandInEnvironment(config, arena, command, paths.workspace, .{ .user = paths.shell });
    try std.testing.expectEqualStrings(expected, snapshot.output);
    try std.testing.expectEqualStrings("loaded\n", try readAbsoluteFile(arena, loads_path, 4096));

    shell_snapshot.resetProcessOwnerForTest(brokenReplayCapture);
    const full_startup = try executeCommandInEnvironment(config, arena, command, paths.workspace, .{ .user = paths.shell });
    try std.testing.expectEqualStrings(expected, full_startup.output);
    try std.testing.expectEqualStrings("loaded\nloaded\n", try readAbsoluteFile(arena, loads_path, 4096));
}

test "zsh commands keep unmatched globs literal in every captured profile" {
    if (comptime !shell_snapshot.isSupported() or !supports_foreground_session) return;
    std.Io.Dir.accessAbsolute(io_mod.getIo(), "/bin/zsh", .{}) catch
        return error.SkipZigTest;
    shell_snapshot.resetProcessOwnerForTest(shell_snapshot.real_capture_fn);
    defer shell_snapshot.resetProcessOwnerForTest(shell_snapshot.real_capture_fn);

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    // Startup files that turn the option on explicitly do not reach the command.
    const paths = try writeSnapshotTestShell(
        arena,
        &tmp,
        "print -r -- loaded >> \"$HOME/rc-loads.log\"\nsetopt nomatch\n",
    );
    const hit_path = try std.Io.Dir.path.join(arena, &.{ paths.workspace, "match.txt" });
    var hit_file = try std.Io.Dir.createFileAbsolute(io_mod.getIo(), hit_path, .{});
    hit_file.close(io_mod.getIo());
    const loads_path = try std.Io.Dir.path.join(arena, &.{ paths.home, "rc-loads.log" });
    // Both unmatched globs (`*` and `?`) stay literal while matching globs still expand.
    const command = "echo before; echo *.nope https://example.com?a=1 *.txt; echo after";
    const expected = "exit_code=0\n<stdout>\nbefore\n*.nope https://example.com?a=1 match.txt\nafter\n</stdout>\n";
    const config = Config{ .max_command_output_bytes = 16 * 1024 };

    const clean = try executeCommandInEnvironment(config, arena, command, paths.workspace, .{ .clean = "/bin/zsh" });
    try std.testing.expectEqualStrings(expected, clean.output);

    const snapshot = try executeCommandInEnvironment(config, arena, command, paths.workspace, .{ .user = paths.shell });
    try std.testing.expectEqualStrings(expected, snapshot.output);
    try std.testing.expectEqualStrings("loaded\n", try readAbsoluteFile(arena, loads_path, 4096));

    shell_snapshot.resetProcessOwnerForTest(brokenReplayCapture);
    const full_startup = try executeCommandInEnvironment(config, arena, command, paths.workspace, .{ .user = paths.shell });
    try std.testing.expectEqualStrings(expected, full_startup.output);
    try std.testing.expectEqualStrings("loaded\nloaded\n", try readAbsoluteFile(arena, loads_path, 4096));

    // A command that opts back in keeps zsh's nomatch failure.
    const opt_in = try executeCommandInEnvironment(config, arena, "setopt nomatch; echo *.nope", paths.workspace, .{ .clean = "/bin/zsh" });
    try std.testing.expect(std.mem.startsWith(u8, opt_in.output, "exit_code=1\n"));
    try std.testing.expect(std.mem.find(u8, opt_in.output, "no matches found") != null);
}

test "a startup file's builtin function never runs in place of fx's shell setup" {
    if (comptime !shell_snapshot.isSupported() or !supports_foreground_session) return;
    defer shell_snapshot.resetProcessOwnerForTest(shell_snapshot.real_capture_fn);

    // zsh and bash run a function before a builtin of the same name, so this
    // one would run in place of every `\builtin` line fx adds. It leaves a log
    // each time it runs.
    const rc = "builtin() { echo hijacked >> \"$HOME/hijack.log\"; }\n";
    const command = "echo before; echo ======; echo after";
    const expected = "exit_code=0\n<stdout>\nbefore\n======\nafter\n</stdout>\n";
    const config = Config{ .max_command_output_bytes = 16 * 1024 };
    const Shell = struct { name: []const u8, rc_name: []const u8 };
    for ([_]Shell{
        .{ .name = "zsh", .rc_name = ".zshrc" },
        .{ .name = "bash", .rc_name = ".bash_profile" },
    }) |shell| {
        const real = try std.mem.concat(std.testing.allocator, u8, &.{ "/bin/", shell.name });
        defer std.testing.allocator.free(real);
        std.Io.Dir.accessAbsolute(io_mod.getIo(), real, .{}) catch continue;

        var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const paths = try writeSnapshotTestShellFor(arena, &tmp, shell.name, shell.rc_name, rc);
        const log_path = try std.Io.Dir.path.join(arena, &.{ paths.home, "hijack.log" });

        shell_snapshot.resetProcessOwnerForTest(shell_snapshot.real_capture_fn);
        const snapshot = try executeCommandInEnvironment(config, arena, command, paths.workspace, .{ .user = paths.shell });
        try std.testing.expectEqualStrings(expected, snapshot.output);

        shell_snapshot.resetProcessOwnerForTest(brokenReplayCapture);
        const full_startup = try executeCommandInEnvironment(config, arena, command, paths.workspace, .{ .user = paths.shell });
        try std.testing.expectEqualStrings(expected, full_startup.output);

        try std.testing.expectError(error.FileNotFound, std.Io.Dir.accessAbsolute(io_mod.getIo(), log_path, .{}));
    }
}

fn formatOutputWithStatus(
    alloc: Allocator,
    command: []const u8,
    cwd: []const u8,
    status: command_contract.CommandStatus,
    stdout_raw: []const u8,
    stderr_raw: []const u8,
    duration_ms: ?u64,
    output_incomplete: bool,
) !command_contract.RunCommandResult {
    return command_contract.formatCommandResult(alloc, .{
        .command = command,
        .cwd = cwd,
        .status = status,
        .stdout_display = stdout_raw,
        .stderr_display = stderr_raw,
        .stdout_bytes = stdout_raw.len,
        .stderr_bytes = stderr_raw.len,
        .output_incomplete = output_incomplete,
        .duration_ms = duration_ms,
    });
}

fn commandStatusFromTerm(term: std.process.Child.Term) command_contract.CommandStatus {
    return switch (term) {
        .exited => |code| .{ .exit_code = @intCast(code) },
        .signal => |sig| .{ .signal = @backingInt(sig) },
        .stopped, .unknown => .indeterminate,
    };
}

fn formatCollectedOutput(alloc: Allocator, command: []const u8, cwd: []const u8, result: CollectedProcess) !command_contract.RunCommandResult {
    return formatCollectedOutputValue(alloc, command, cwd, result) catch |err| {
        if (!result.cancelled) return err;
        debug_trace.logf("core", "cancelled command result formatting failed err={t}", .{err});
        return error.Cancelled;
    };
}

fn formatCollectedOutputValue(alloc: Allocator, command: []const u8, cwd: []const u8, result: CollectedProcess) !command_contract.RunCommandResult {
    if (result.output_file == null and !result.truncated) {
        var formatted = try formatOutputWithStatus(
            alloc,
            command,
            cwd,
            result.status,
            result.stdout,
            result.stderr,
            result.duration_ms,
            result.output_incomplete,
        );
        formatted.cancelled = result.cancelled;
        return formatted;
    }

    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    try command_contract.writeStatusLine(&out.writer, result.status);
    try out.writer.print("truncated={s}\n", .{if (result.truncated) "true" else "false"});
    try out.writer.print("stdout_bytes={d}\n", .{result.stdout_bytes});
    try out.writer.print("stderr_bytes={d}\n", .{result.stderr_bytes});
    const output_file = if (result.output_file) |path| try writeMetadataPath(&out, "output_file=", path) else null;
    const stdout_file = if (result.stdout_file) |path| try writeMetadataPath(&out, "stdout_file=", path) else null;
    const stderr_file = if (result.stderr_file) |path| try writeMetadataPath(&out, "stderr_file=", path) else null;
    if (result.truncated) {
        try writePreviewEnvelope(alloc, &out.writer, "stdout", result.stdout_preview);
        try writePreviewEnvelope(alloc, &out.writer, "stderr", result.stderr_preview);
    }
    const output = try out.toOwnedSlice();
    const status = command_contract.projectStatus(result.status);
    return .{
        .output = output,
        .cancelled = result.cancelled,
        .command_result = .{
            .command = command,
            .cwd = cwd,
            .exit_code = status.exit_code,
            .signal = status.signal,
            .termination_indeterminate = status.termination_indeterminate,
            .output_incomplete = result.output_incomplete,
            .duration_ms = result.duration_ms,
            .stdout_bytes = result.stdout_bytes,
            .stderr_bytes = result.stderr_bytes,
            .truncated = result.truncated,
            .output_file = if (output_file) |range| output[range.start..range.end] else null,
            .stdout_file = if (stdout_file) |range| output[range.start..range.end] else null,
            .stderr_file = if (stderr_file) |range| output[range.start..range.end] else null,
        },
    };
}

const MetadataSlice = struct {
    start: usize,
    end: usize,
};

fn writeMetadataPath(out: *std.Io.Writer.Allocating, prefix: []const u8, path: []const u8) !MetadataSlice {
    try out.writer.writeAll(prefix);
    const start = out.written().len;
    try out.writer.writeAll(path);
    const end = out.written().len;
    try out.writer.writeByte('\n');
    return .{ .start = start, .end = end };
}

fn writePreviewEnvelope(alloc: Allocator, writer: *std.Io.Writer, label: []const u8, preview: StreamPreviewSnapshot) !void {
    if (preview.total_bytes == 0) return;

    try writer.print("<{s}>\n", .{label});
    var scratch_state = std.heap.ArenaAllocator.init(alloc);
    defer mem_utils.deinit_arena_ref(&scratch_state);
    const scratch = scratch_state.allocator();

    if (preview.total_bytes <= preview.max_bytes) {
        var full: std.Io.Writer.Allocating = .init(scratch);
        defer full.deinit();
        try full.writer.writeAll(preview.head);
        const overlap = if (preview.head.len + preview.tail.len > preview.total_bytes)
            preview.head.len + preview.tail.len - preview.total_bytes
        else
            0;
        if (preview.tail.len > overlap) try full.writer.writeAll(preview.tail[overlap..]);
        const safe = try text_utils.sanitizeModelText(scratch, full.writer.buffered());
        try writer.writeAll(safe);
        if (!std.mem.endsWith(u8, safe, "\n")) try writer.writeByte('\n');
        try writer.print("</{s}>\n", .{label});
        return;
    }

    const safe_head = try text_utils.sanitizeModelText(scratch, preview.head);
    const safe_tail = try text_utils.sanitizeModelText(scratch, preview.tail);
    const omitted = preview.total_bytes - preview.max_bytes;
    if (safe_head.len > 0) {
        try writer.writeAll(safe_head);
        if (!std.mem.endsWith(u8, safe_head, "\n")) try writer.writeByte('\n');
    }
    try writer.print("[... {d} bytes truncated ...]\n", .{omitted});
    if (safe_tail.len > 0) {
        try writer.writeAll(safe_tail);
        if (!std.mem.endsWith(u8, safe_tail, "\n")) try writer.writeByte('\n');
    }
    try writer.print("</{s}>\n", .{label});
}

const TerminationSource = enum {
    natural,
    cancelled,
    timed_out,
};

const CollectedOutput = struct {
    source: TerminationSource,
    output_incomplete: bool = false,
    /// When the leader was seen exiting on its own, before any output drain.
    natural_completion_ms: ?i64 = null,
};

fn reconcileForegroundTerminationSource(
    source: TerminationSource,
    deadline_ms: ?i64,
    now_ms: i64,
) TerminationSource {
    if (source != .natural) return source;
    const deadline = deadline_ms orelse return .natural;
    return if (now_ms >= deadline) .timed_out else .natural;
}

const TerminationProtocol = enum {
    foreground_supervisor,
};

const TerminationIntent = enum {
    cooperative,
    force,
};

fn pending_termination_source(
    protocol: TerminationProtocol,
    cancel_requested: bool,
    deadline_ms: ?i64,
    now_ms: i64,
) TerminationSource {
    if (protocol == .foreground_supervisor) {
        if (foreground_supervisor_fallback_deadline_ms(deadline_ms)) |fallback_deadline_ms| {
            if (now_ms >= fallback_deadline_ms) return .timed_out;
        }
    }
    if (cancel_requested) return .cancelled;
    const deadline = deadline_ms orelse return .natural;
    return if (now_ms >= deadline) .timed_out else .natural;
}

const TerminationSignalPlan = struct {
    scope: enum { process_group, supervisor },
    signal: std.posix.SIG,
};

fn terminationSignalPlan(
    protocol: TerminationProtocol,
    intent: TerminationIntent,
) TerminationSignalPlan {
    return switch (protocol) {
        .foreground_supervisor => switch (intent) {
            .cooperative => .{
                .scope = .process_group,
                .signal = std.posix.SIG.TERM,
            },
            .force => .{
                .scope = .supervisor,
                .signal = foreground_session_force_signal,
            },
        },
    };
}

const OutputChunkEmitter = struct {
    stdout_pending: std.ArrayList(u8) = .empty,
    stderr_pending: std.ArrayList(u8) = .empty,
    presentation_suppressed: bool = false,
    /// Set during the drain after a natural completion. Live delivery ends at
    /// this time or on a cancel, while the output is still collected.
    live_until_ms: ?i64 = null,

    fn deinit(self: *@This(), arena: Allocator) void {
        self.stdout_pending.deinit(arena);
        self.stderr_pending.deinit(arena);
    }

    fn append(
        self: *@This(),
        arena: Allocator,
        output: *OutputCollector,
        stream: CommandOutputStream,
        bytes: []const u8,
        cfg: Config,
    ) !void {
        try output.append(stream, bytes);
        try emitAcceptedOutputChunk(cfg, stream, bytes);
        self.emitPending(arena, self.pendingFor(stream), stream, bytes, cfg, false);
    }

    fn flush(self: *@This(), arena: Allocator, cfg: Config) void {
        self.emitPending(arena, &self.stdout_pending, .stdout, "", cfg, true);
        self.emitPending(arena, &self.stderr_pending, .stderr, "", cfg, true);
    }

    fn pendingFor(self: *@This(), stream: CommandOutputStream) *std.ArrayList(u8) {
        return switch (stream) {
            .stdout => &self.stdout_pending,
            .stderr => &self.stderr_pending,
        };
    }

    fn emitPending(
        self: *@This(),
        arena: Allocator,
        pending: *std.ArrayList(u8),
        stream: CommandOutputStream,
        new_bytes: []const u8,
        cfg: Config,
        flush_remainder: bool,
    ) void {
        if (self.presentation_suppressed) return;
        const ctx = cfg.output_chunk_ctx orelse return;
        const callback = cfg.on_output_chunk orelse return;
        if (new_bytes.len > 0) pending.appendSlice(arena, new_bytes) catch |err| {
            self.suppressPresentation(err);
            return;
        };

        var line_start: usize = 0;
        while (std.mem.findScalarPos(u8, pending.items, line_start, '\n')) |newline_index| {
            if (self.liveDeliveryEnded(cfg)) {
                self.suppressPresentation(error.OutputDrainInterrupted);
                return;
            }
            const line = pending.items[line_start .. newline_index + 1];
            emitOutputChunk(ctx, callback, cfg.output_chunk_lifecycle_id, stream, line, cfg.callback_projection) catch |err| {
                self.suppressPresentation(err);
                return;
            };
            line_start = newline_index + 1;
        }
        if (line_start > 0) {
            const remaining = pending.items.len - line_start;
            @memmove(pending.items[0..remaining], pending.items[line_start..]);
            pending.items.len = remaining;
        }
        // The final flush always delivers the last partial line. It is one
        // callback, so it cannot stretch the drain.
        if (!flush_remainder and pending.items.len > 0 and self.liveDeliveryEnded(cfg)) {
            self.suppressPresentation(error.OutputDrainInterrupted);
            return;
        }

        if (!flush_remainder and pending.items.len >= pending_output_flush_bytes) {
            emitOutputChunk(ctx, callback, cfg.output_chunk_lifecycle_id, stream, pending.items, cfg.callback_projection) catch |err| {
                self.suppressPresentation(err);
                return;
            };
            pending.clearRetainingCapacity();
        }

        if (flush_remainder and pending.items.len > 0) {
            emitOutputChunk(ctx, callback, cfg.output_chunk_lifecycle_id, stream, pending.items, cfg.callback_projection) catch |err| {
                self.suppressPresentation(err);
                return;
            };
            pending.clearRetainingCapacity();
        }
    }

    fn liveDeliveryEnded(self: *const @This(), cfg: Config) bool {
        const until_ms = self.live_until_ms orelse return false;
        return cancelRequested(cfg.cancel_flag) or io_mod.milliTimestamp() >= until_ms;
    }

    fn suppressPresentation(self: *@This(), err: anyerror) void {
        debug_trace.logf(
            "core",
            "command output presentation suppressed err={t}",
            .{err},
        );
        self.presentation_suppressed = true;
        self.stdout_pending.clearRetainingCapacity();
        self.stderr_pending.clearRetainingCapacity();
    }
};

const ForegroundLaunchFailureProbe = struct {
    const Status = enum {
        matching,
        passthrough,
        failed,
    };

    expected: []const u8,
    status: Status = .matching,
    pending: [foreground_session_replace_failure_marker_bytes]u8 = undefined,
    pending_len: usize = 0,
    error_name: [foreground_session_replace_error_name_bytes]u8 = undefined,
    error_name_len: usize = 0,
    error_name_done: bool = false,
    error_name_invalid: bool = false,
    replacement_error: ?std.process.ReplaceError = null,

    fn init(expected: []const u8) @This() {
        std.debug.assert(expected.len <= foreground_session_replace_failure_marker_bytes);
        return .{ .expected = expected };
    }

    fn append(
        self: *@This(),
        arena: Allocator,
        emitter: *OutputChunkEmitter,
        output: *OutputCollector,
        bytes: []const u8,
        cfg: Config,
    ) !void {
        switch (self.status) {
            .passthrough => return emitter.append(
                arena,
                output,
                .stderr,
                bytes,
                cfg,
            ),
            .failed => return self.appendErrorName(bytes),
            .matching => {},
        }

        var index: usize = 0;
        while (index < bytes.len) : (index += 1) {
            self.pending[self.pending_len] = bytes[index];
            self.pending_len += 1;

            if (!std.mem.eql(
                u8,
                self.pending[0..self.pending_len],
                self.expected[0..self.pending_len],
            )) {
                self.status = .passthrough;
                try emitter.append(
                    arena,
                    output,
                    .stderr,
                    self.pending[0..self.pending_len],
                    cfg,
                );
                if (index + 1 < bytes.len) {
                    try emitter.append(
                        arena,
                        output,
                        .stderr,
                        bytes[index + 1 ..],
                        cfg,
                    );
                }
                return;
            }
            if (self.pending_len == self.expected.len) {
                self.status = .failed;
                if (index + 1 < bytes.len) {
                    self.appendErrorName(bytes[index + 1 ..]);
                }
                return;
            }
        }
    }

    fn appendErrorName(self: *@This(), bytes: []const u8) void {
        if (self.error_name_done) return;
        for (bytes) |byte| {
            if (byte == '\n') {
                self.error_name_done = true;
                if (!self.error_name_invalid) {
                    self.replacement_error = parseReplaceError(self.error_name[0..self.error_name_len]);
                }
                return;
            }
            if (self.error_name_len == self.error_name.len) {
                self.error_name_invalid = true;
                continue;
            }
            self.error_name[self.error_name_len] = byte;
            self.error_name_len += 1;
        }
    }

    fn flush(
        self: *@This(),
        arena: Allocator,
        emitter: *OutputChunkEmitter,
        output: *OutputCollector,
        cfg: Config,
    ) !void {
        if (self.status != .matching or self.pending_len == 0) return;
        self.status = .passthrough;
        try emitter.append(
            arena,
            output,
            .stderr,
            self.pending[0..self.pending_len],
            cfg,
        );
    }
};

fn parseReplaceError(name: []const u8) ?std.process.ReplaceError {
    inline for (comptime @typeInfo(std.process.ReplaceError).error_set.error_names.?) |error_name| {
        if (std.mem.eql(u8, name, error_name)) {
            return @field(std.process.ReplaceError, error_name);
        }
    }
    return null;
}

const ProcessObserver = struct {
    waiter: ChildWaiter,
    process_id: std.process.Child.Id,
    stdout: std.Io.File,
    stderr: std.Io.File,
    detached_pipes: bool = false,

    fn init(child: *std.process.Child) !ProcessObserver {
        const process_id = child.id orelse return error.SpawnFailed;
        const stdout = child.stdout orelse return error.SpawnFailed;
        const stderr = child.stderr orelse return error.SpawnFailed;
        const detached_pipes = comptime builtin.target.os.tag != .windows and
            builtin.target.os.tag != .wasi;
        if (detached_pipes) {
            child.stdout = null;
            child.stderr = null;
        }
        return .{
            .waiter = ChildWaiter.init(child),
            .process_id = process_id,
            .stdout = stdout,
            .stderr = stderr,
            .detached_pipes = detached_pipes,
        };
    }

    fn deinit(self: *ProcessObserver) void {
        if (self.detached_pipes) {
            self.stdout.close(self.waiter.io);
            self.stderr.close(self.waiter.io);
        }
        self.* = undefined;
    }

    fn start(self: *ProcessObserver) !void {
        if (comptime builtin.target.os.tag == .windows or builtin.target.os.tag == .wasi) return;
        try self.waiter.start();
    }

    fn observe(self: *ProcessObserver) ?command_contract.CommandStatus {
        if (comptime builtin.target.os.tag == .windows or builtin.target.os.tag == .wasi) return null;
        if (!self.waiter.isReady()) return null;
        const term = self.waiter.awaitReady() catch |err| {
            return indeterminateStatus(err);
        };
        return statusFromTerm(term);
    }

    fn awaitTermination(
        self: *ProcessObserver,
        source: TerminationSource,
    ) !command_contract.CommandStatus {
        if (comptime builtin.target.os.tag != .windows and builtin.target.os.tag != .wasi) {
            self.waiter.awaitDiscard();
            return self.observe().?;
        }
        const term = self.waiter.child.wait(self.waiter.io) catch |err| {
            return switch (source) {
                .natural => blk: {
                    break :blk indeterminateStatus(err);
                },
                .cancelled, .timed_out => mapTerminationError(
                    source,
                    null,
                    "process wait",
                    err,
                ),
            };
        };
        return statusFromTerm(term);
    }

    fn statusFromTerm(
        term: std.process.Child.Term,
    ) command_contract.CommandStatus {
        if (indeterminateAfterExitForced(io_mod.getenv("FX_TEST_COMMAND_INDETERMINATE_AFTER_EXIT"))) {
            debug_trace.logf(
                "core",
                "command termination became indeterminate reason=injected_after_exit",
                .{},
            );
            return .indeterminate;
        }
        const status = commandStatusFromTerm(term);
        switch (status) {
            .indeterminate => debug_trace.logf(
                "core",
                "command termination became indeterminate boundary=child_term term={s}",
                .{@tagName(std.meta.activeTag(term))},
            ),
            .exit_code, .signal, .finished => {},
        }
        return status;
    }

    fn indeterminateStatus(
        err: anyerror,
    ) command_contract.CommandStatus {
        debug_trace.logf(
            "core",
            "command termination became indeterminate boundary=process_wait err={t}",
            .{err},
        );
        return .indeterminate;
    }

    fn signal(
        self: *ProcessObserver,
        process_group_id: ?std.posix.pid_t,
        protocol: TerminationProtocol,
        intent: TerminationIntent,
    ) !void {
        if (builtin.target.os.tag == .windows or builtin.target.os.tag == .wasi) {
            self.waiter.child.kill(self.waiter.io);
            return;
        }
        const target_pid = process_group_id orelse self.process_id;
        const plan = terminationSignalPlan(protocol, intent);
        return switch (plan.scope) {
            .process_group => signalProcessGroup(target_pid, plan.signal),
            .supervisor => signalProcess(target_pid, plan.signal),
        };
    }

    fn abort(self: *ProcessObserver, process_group_id: ?std.posix.pid_t) void {
        if (builtin.target.os.tag == .windows or builtin.target.os.tag == .wasi) {
            cleanupChild(self.waiter.child);
            return;
        }
        if (self.waiter.isReady()) {
            if (process_group_id) |pid| {
                terminateRemainingProcessGroup(pid);
            }
            self.waiter.awaitDiscard();
            return;
        }
        const pid = process_group_id orelse self.process_id;
        signalProcessGroup(pid, std.posix.SIG.KILL) catch |err| {
            debug_trace.logf(
                "core",
                "command observer cleanup kill failed err={t}",
                .{err},
            );
        };
        self.waiter.awaitDiscard();
    }
};

fn termination_settle_expired(
    signal_started_ms: ?i64,
    force_kill_sent: bool,
    now_ms: i64,
) bool {
    const started_ms = signal_started_ms orelse return false;
    return force_kill_sent and
        now_ms >= started_ms and
        now_ms - started_ms >= termination_settle_timeout_ms;
}

fn collectOutput(
    arena: Allocator,
    observer: *ProcessObserver,
    output: *OutputCollector,
    cfg: Config,
    source: *TerminationSource,
    launch_failure_probe: ?*ForegroundLaunchFailureProbe,
    process_group_id: ?std.posix.pid_t,
    termination_protocol: TerminationProtocol,
    leader_status: *?command_contract.CommandStatus,
) !CollectedOutput {
    const zio = io_mod.getIo();
    var multi_reader_buffer: std.Io.File.MultiReader.Buffer(2) = undefined;
    var multi_reader: std.Io.File.MultiReader = undefined;
    multi_reader.init(arena, zio, multi_reader_buffer.toStreams(), &.{ observer.stdout, observer.stderr });
    defer multi_reader.deinit();

    const stdout_r = multi_reader.reader(0);
    const stderr_r = multi_reader.reader(1);

    var emitter: OutputChunkEmitter = .{};
    defer emitter.deinit(arena);

    const control = ExecutionControl.init(cfg);
    const started_ms = control.started_ms;
    const deadline_ms = control.deadlineMs();
    var signal_started_ms: ?i64 = null;
    var force_kill_sent = false;
    var streams_finished = false;
    var output_incomplete = false;
    var natural_drain: ?NaturalDrain = null;

    while (true) {
        // Observe the leader before any deadline or cancel so a command that
        // already exited on its own is never signaled or reclassified.
        if (leader_status.* == null) {
            if (observer.observe()) |status| {
                leader_status.* = status;
                if (source.* == .natural) {
                    const drain: NaturalDrain = .{ .completed_ms = observer.waiter.completed_ms };
                    emitter.live_until_ms = drain.liveUntilMs(deadline_ms);
                    natural_drain = drain;
                }
                if (process_group_id) |pid| {
                    if (source.* == .natural) {
                        terminateRemainingProcessGroup(pid);
                        debug_trace.logf(
                            "core",
                            "captured command leader completed; remaining process group terminated",
                            .{},
                        );
                    } else {
                        debug_trace.logf(
                            "core",
                            "captured command leader completed during {s}; termination cleanup continuing",
                            .{@tagName(source.*)},
                        );
                    }
                }
            }
        }
        if (natural_drain == null) {
            try updateTerminationSignal(
                observer,
                process_group_id,
                termination_protocol,
                cfg,
                started_ms,
                source,
                &signal_started_ms,
                &force_kill_sent,
            );
        }

        const now_ms = io_mod.milliTimestamp();
        if (termination_settle_expired(
            signal_started_ms,
            force_kill_sent,
            now_ms,
        )) {
            debug_trace.logf(
                "core",
                "command termination settlement expired boundary=post_force source={s} wait_ready={s}",
                .{
                    @tagName(source.*),
                    if (observer.waiter.isReady()) "true" else "false",
                },
            );
            recordOutputDrainFailure(
                &output_incomplete,
                "termination_settle_deadline",
                error.Timeout,
            );
            break;
        }
        if (natural_drain) |*drain| drain_stop: {
            if (streams_finished) break :drain_stop;
            const reason = drain.stop(
                now_ms,
                cancelRequested(cfg.cancel_flag),
                deadline_ms,
            ) orelse break :drain_stop;
            const cuts_output = drain.cutsCommandOutput(reason);
            if (cuts_output and !drain.confirming) {
                // One more read shows whether the command's own output is
                // still waiting or has all been read.
                drain.confirming = true;
                break :drain_stop;
            }
            debug_trace.logf(
                "core",
                "captured command output drain stopped after natural completion reason={s} bytes={d} waited_ms={d} output_cut={s}",
                .{
                    @tagName(reason),
                    drain.bytes,
                    @divTrunc(drain.waited_ns, std.time.ns_per_ms),
                    if (cuts_output) "true" else "false",
                },
            );
            if (cuts_output) {
                recordOutputDrainFailure(
                    &output_incomplete,
                    @tagName(reason),
                    error.OutputDrainInterrupted,
                );
            }
            break;
        }

        if (streams_finished) {
            if (source.* == .natural or
                signal_started_ms == null or
                force_kill_sent or
                !remainingProcessGroupAlive(process_group_id))
            {
                break;
            }
            io_mod.sleep(10 * std.time.ns_per_ms);
            continue;
        }

        const fill_started_ns = io_mod.nanoTimestamp();
        var fill_timed_out = false;
        const keep_reading = if (multi_reader.fill(4096, .{ .duration = .{ .raw = .{ .nanoseconds = capture_stop_poll_ms * std.time.ns_per_ms }, .clock = .awake } }))
            true
        else |err| switch (err) {
            error.EndOfStream => false,
            error.Timeout => blk: {
                fill_timed_out = true;
                break :blk true;
            },
            else => |e| blk: {
                if (source.* != .natural or
                    (natural_drain == null and cancelRequested(cfg.cancel_flag)))
                {
                    return e;
                }
                recordOutputDrainFailure(
                    &output_incomplete,
                    "reader_coordination",
                    e,
                );
                break :blk false;
            },
        };

        const stdout_buf = stdout_r.buffered();
        const stderr_buf = stderr_r.buffered();
        if (natural_drain) |*drain| {
            drain.record(
                stdout_buf.len + stderr_buf.len,
                fill_timed_out,
                io_mod.nanoTimestamp() - fill_started_ns,
            );
        }
        if (stdout_buf.len > 0) {
            try emitter.append(arena, output, .stdout, stdout_buf, cfg);
            stdout_r.tossBuffered();
        }
        if (stderr_buf.len > 0) {
            if (launch_failure_probe) |probe| {
                try probe.append(arena, &emitter, output, stderr_buf, cfg);
            } else {
                try emitter.append(arena, output, .stderr, stderr_buf, cfg);
            }
            stderr_r.tossBuffered();
        }
        if (natural_drain == null and emitter.presentation_suppressed and
            cancelRequested(cfg.cancel_flag))
        {
            return error.Cancelled;
        }
        if (source.* == .natural) {
            recordMultiReaderFailure(&multi_reader, &output_incomplete);
            if (output_incomplete) break;
        }

        if (!keep_reading) {
            streams_finished = true;
            if (source.* == .natural or
                signal_started_ms == null or
                force_kill_sent or
                !remainingProcessGroupAlive(process_group_id))
            {
                break;
            }
        }
    }

    if (launch_failure_probe) |probe| {
        try probe.flush(arena, &emitter, output, cfg);
    }
    emitter.flush(arena, cfg);
    if (source.* == .natural) {
        recordMultiReaderFailure(&multi_reader, &output_incomplete);
    }
    return .{
        .source = source.*,
        .output_incomplete = output_incomplete,
        .natural_completion_ms = if (natural_drain) |drain| drain.completed_ms else null,
    };
}

/// Leftover-output drain after a command finishes on its own.
const NaturalDrain = struct {
    completed_ms: i64,
    waited_ns: i128 = 0,
    bytes: usize = 0,
    /// A read that found nothing for a whole poll shows the command's own
    /// leftover output has all been read. Later output is a daemon's.
    leftover_read: bool = false,
    /// One more read is confirming whether a stop would cut command output.
    confirming: bool = false,

    const Stop = enum {
        wait_limit,
        cancelled,
        deadline,
        byte_limit,
    };

    /// Records one read. Every wait counts, because leftover output reads
    /// without waiting and only a detached writer makes capture wait.
    fn record(self: *NaturalDrain, read_len: usize, timed_out: bool, waited_ns: i128) void {
        self.bytes +|= read_len;
        self.waited_ns +|= @max(waited_ns, 0);
        if (timed_out) self.leftover_read = true;
        // A read that returns nothing without timing out ended one stream,
        // which settles nothing about the other, so confirmation starts over.
        if (read_len == 0) self.confirming = false;
    }

    /// Reading ends at end of file, at the wait limit, on a cancel, at the
    /// deadline, or once the byte budget shows a detached writer.
    fn stop(
        self: NaturalDrain,
        now_ms: i64,
        cancel_requested: bool,
        deadline_ms: ?i64,
    ) ?Stop {
        if (cancel_requested) return .cancelled;
        if (deadline_ms) |deadline| {
            if (now_ms >= deadline) return .deadline;
        }
        if (self.bytes >= natural_completion_drain_max_bytes) return .byte_limit;
        if (self.waited_ns >= natural_completion_wait_ms * std.time.ns_per_ms) return .wait_limit;
        return null;
    }

    /// Whether stopping now can drop the command's own output. The wait limit
    /// and the byte budget are reached only after that output was read.
    fn cutsCommandOutput(self: NaturalDrain, reason: Stop) bool {
        return switch (reason) {
            .cancelled, .deadline => !self.leftover_read,
            .wait_limit, .byte_limit => false,
        };
    }

    /// When live delivery of drained output ends, so a slow reader cannot
    /// hold the drain past its deadline or live limit.
    fn liveUntilMs(self: NaturalDrain, deadline_ms: ?i64) i64 {
        const limit_ms = self.completed_ms + natural_completion_live_ms;
        const deadline = deadline_ms orelse return limit_ms;
        return @min(deadline, limit_ms);
    }
};

fn recordMultiReaderFailure(
    multi_reader: *const std.Io.File.MultiReader,
    output_incomplete: *bool,
) void {
    multi_reader.checkAnyError() catch |err| {
        recordOutputDrainFailure(output_incomplete, "stream_read", err);
    };
}

fn recordOutputDrainFailure(
    output_incomplete: *bool,
    reason: []const u8,
    err: anyerror,
) void {
    if (output_incomplete.*) return;
    output_incomplete.* = true;
    debug_trace.logf(
        "core",
        "command output drain incomplete reason={s} err={t}",
        .{ reason, err },
    );
}

fn collectOutputForProcess(
    arena: Allocator,
    observer: *ProcessObserver,
    output: *OutputCollector,
    cfg: Config,
    launch_failure_probe: ?*ForegroundLaunchFailureProbe,
    process_group_id: ?std.posix.pid_t,
    termination_protocol: TerminationProtocol,
    leader_status: *?command_contract.CommandStatus,
) !CollectedOutput {
    var source: TerminationSource = .natural;
    return collectOutput(
        arena,
        observer,
        output,
        cfg,
        &source,
        launch_failure_probe,
        process_group_id,
        termination_protocol,
        leader_status,
    ) catch |err|
        return mapTerminationError(source, cfg.cancel_flag, "output collection", err);
}

fn waitForCollectedProcess(
    observer: *ProcessObserver,
    source: TerminationSource,
    process_group_id: ?std.posix.pid_t,
    leader_status: ?command_contract.CommandStatus,
) !command_contract.CommandStatus {
    if (leader_status) |status| {
        if (comptime builtin.target.os.tag != .windows and builtin.target.os.tag != .wasi) {
            observer.waiter.awaitDiscard();
        }
        return status;
    }
    const status = try observer.awaitTermination(source);
    if (process_group_id) |pid| {
        terminateRemainingProcessGroup(pid);
    }
    return status;
}

const CollectedTermination = struct {
    source: TerminationSource,
    status: command_contract.CommandStatus,
    output_incomplete: bool = false,
    natural_completion_ms: ?i64 = null,
};

fn collectSpawnedProcess(
    arena: Allocator,
    child: *std.process.Child,
    output: *OutputCollector,
    cfg: Config,
    launch_failure_probe: ?*ForegroundLaunchFailureProbe,
    process_group_id: ?std.posix.pid_t,
    termination_protocol: TerminationProtocol,
    door_slot: ?process_group.Slot,
) !CollectedTermination {
    var observer = ProcessObserver.init(child) catch |err| {
        cleanupChild(child);
        return err;
    };
    observer.waiter.door_slot = door_slot;
    defer observer.deinit();
    observer.start() catch |err| {
        debug_trace.logf(
            "core",
            "command wait authority unavailable after spawn err={t}",
            .{err},
        );
        cleanupChild(child);
        return .{
            .source = .natural,
            .status = .indeterminate,
        };
    };

    var process_notified = false;
    defer if (process_notified) if (cfg.on_process_exited) |cb| cb(cfg.process_observer_ctx);

    var wait_pending = true;
    defer if (wait_pending) observer.abort(process_group_id);

    if (comptime builtin.target.os.tag != .windows and builtin.target.os.tag != .wasi) {
        if (cfg.on_process_started) |cb| {
            cb(cfg.process_observer_ctx, observer.process_id, termination_protocol != .foreground_supervisor);
            process_notified = true;
        }
    }

    var leader_status: ?command_contract.CommandStatus = null;
    const collected_output = try collectOutputForProcess(
        arena,
        &observer,
        output,
        cfg,
        launch_failure_probe,
        process_group_id,
        termination_protocol,
        &leader_status,
    );
    if (collected_output.output_incomplete and leader_status == null) {
        debug_trace.logf(
            "core",
            "command output drain failed before process status; aborting command",
            .{},
        );
        if (wait_pending) {
            observer.abort(process_group_id);
            wait_pending = false;
        }
        if (process_notified) {
            if (cfg.on_process_exited) |cb| cb(cfg.process_observer_ctx);
            process_notified = false;
        }
        return .{
            .source = collected_output.source,
            .status = .indeterminate,
            .output_incomplete = true,
        };
    }
    const status = try waitForCollectedProcess(
        &observer,
        collected_output.source,
        process_group_id,
        leader_status,
    );
    wait_pending = false;
    if (process_notified) {
        if (cfg.on_process_exited) |cb| cb(cfg.process_observer_ctx);
        process_notified = false;
    }
    var output_incomplete = collected_output.output_incomplete;
    if (outputIncompleteAfterExitForced(io_mod.getenv("FX_TEST_COMMAND_OUTPUT_INCOMPLETE_AFTER_EXIT"))) {
        recordOutputDrainFailure(
            &output_incomplete,
            "injected_after_exit",
            error.Unexpected,
        );
    }
    return .{
        .source = collected_output.source,
        .status = status,
        .output_incomplete = output_incomplete,
        .natural_completion_ms = collected_output.natural_completion_ms,
    };
}

/// Whether `raw`, the value of `FX_TEST_COMMAND_INDETERMINATE_AFTER_EXIT`,
/// makes a finished command's status indeterminate. Only an on value such as
/// `1` turns it on.
fn indeterminateAfterExitForced(raw: ?[]const u8) bool {
    return env_settings.testSwitchOn(raw);
}

/// Whether `raw`, the value of `FX_TEST_COMMAND_OUTPUT_INCOMPLETE_AFTER_EXIT`,
/// makes a finished command's output incomplete. Only an on value such as `1`
/// turns it on.
fn outputIncompleteAfterExitForced(raw: ?[]const u8) bool {
    return env_settings.testSwitchOn(raw);
}

fn mapTerminationError(
    source: TerminationSource,
    cancel_flag: ?*std.atomic.Value(bool),
    phase: []const u8,
    err: anyerror,
) anyerror {
    const effective_source: TerminationSource = if (source == .natural and cancelRequested(cancel_flag))
        .cancelled
    else
        source;
    return switch (effective_source) {
        .natural => err,
        .cancelled => blk: {
            debug_trace.logf("core", "cancelled command {s} failed err={t}", .{ phase, err });
            break :blk error.Cancelled;
        },
        .timed_out => blk: {
            debug_trace.logf("core", "timed out command {s} failed err={t}", .{ phase, err });
            break :blk error.TimeoutExpired;
        },
    };
}

/// How long the parent waits after SIGTERM before it sends SIGKILL itself. It
/// is the supervisor's grace plus a margin, so the supervisor's SIGKILL comes
/// first. Null keeps the built-in grace, which gives 800 ms.
fn parentTerminationEscalationMs(cfg: Config) i64 {
    return (cfg.termination_grace_ms orelse foreground_target_termination_grace_ms) +
        parent_termination_escalation_margin_ms;
}

fn updateTerminationSignal(
    observer: *ProcessObserver,
    process_group_id: ?std.posix.pid_t,
    termination_protocol: TerminationProtocol,
    cfg: Config,
    started_ms: i64,
    source: *TerminationSource,
    signal_started_ms: *?i64,
    force_kill_sent: *bool,
) !void {
    const now_ms = io_mod.milliTimestamp();
    if (signal_started_ms.* == null) {
        const control = ExecutionControl{
            .cancel_flag = cfg.cancel_flag,
            .timeout_ms = cfg.timeout_ms,
            .started_ms = started_ms,
        };
        source.* = pending_termination_source(
            termination_protocol,
            cancelRequested(cfg.cancel_flag),
            control.deadlineMs(),
            now_ms,
        );
        switch (source.*) {
            .natural => {},
            .cancelled => {
                const force = cancelRequested(cfg.force_cancel_flag);
                try observer.signal(
                    process_group_id,
                    termination_protocol,
                    if (force) .force else .cooperative,
                );
                force_kill_sent.* = force;
                debug_trace.logf(
                    "core",
                    "command termination requested source=cancelled force={s}",
                    .{if (force) "true" else "false"},
                );
                signal_started_ms.* = now_ms;
            },
            .timed_out => {
                const intent = timeoutIntent(cfg.timeout_stop);
                try observer.signal(process_group_id, termination_protocol, intent);
                force_kill_sent.* = intent == .force;
                debug_trace.logf("core", "command termination requested source=timeout stop={s}", .{@tagName(cfg.timeout_stop)});
                signal_started_ms.* = now_ms;
            },
        }
    }

    if (signal_started_ms.*) |sent_ms| {
        if (!force_kill_sent.*) {
            // A force request (process exit) escalates a cooperative stop
            // that is still inside its grace window.
            const grace_expired = now_ms - sent_ms >= parentTerminationEscalationMs(cfg);
            if (grace_expired or cancelRequested(cfg.force_cancel_flag)) {
                try observer.signal(process_group_id, termination_protocol, .force);
                debug_trace.logf(
                    "core",
                    "command force-killed reason={s}",
                    .{if (grace_expired) "termination_grace_expired" else "force_cancel"},
                );
                force_kill_sent.* = true;
            }
        }
    }
}

fn emitOutputChunk(
    ctx: *anyopaque,
    callback: CommandOutputCallback,
    lifecycle_id: ?types.ToolLifecycleId,
    stream: CommandOutputStream,
    chunk: []const u8,
    projection: CallbackProjection,
) !void {
    if (chunk.len == 0) return;
    if (projection == .model_safe and !text_utils.isModelSafeText(chunk)) return;
    try callback(ctx, lifecycle_id, stream, chunk);
}

fn signalProcess(pid: std.posix.pid_t, signal: std.posix.SIG) !void {
    std.posix.kill(pid, signal) catch |err| switch (err) {
        error.ProcessNotFound => {},
        else => return err,
    };
}

fn signalProcessGroup(pid: std.posix.pid_t, signal: std.posix.SIG) !void {
    return signalProcess(-pid, signal);
}

fn terminateRemainingProcessGroup(pid: std.posix.pid_t) void {
    signalProcessGroup(pid, std.posix.SIG.KILL) catch |err| {
        debug_trace.logf(
            "core",
            "remaining captured process group cleanup failed err={t}",
            .{err},
        );
    };
}

const GroupProbeResult = enum {
    alive,
    not_found,
    permission_denied,
    other_error,
};

fn processGroupAliveFromProbe(probe: GroupProbeResult, live_members: ?usize) bool {
    return switch (probe) {
        .alive => true,
        .not_found => false,
        .permission_denied => if (live_members) |count| count > 0 else true,
        .other_error => true,
    };
}

fn remainingProcessGroupAlive(process_group_id: ?std.posix.pid_t) bool {
    if (comptime builtin.target.os.tag == .windows or builtin.target.os.tag == .wasi) return false;
    const pid = process_group_id orelse return false;
    const probe: GroupProbeResult = blk: {
        std.posix.kill(-pid, @fromBackingInt(@intCast(0))) catch |err| break :blk switch (err) {
            error.ProcessNotFound => .not_found,
            error.PermissionDenied => .permission_denied,
            else => .other_error,
        };
        break :blk .alive;
    };
    // On macOS, kill(-pgid, 0) briefly returns EPERM right after wait4 reaps
    // the group leader; settle it by counting live members in the group.
    const live_members: ?usize = if (comptime builtin.target.os.tag == .macos)
        if (probe == .permission_denied) process_tree.darwinProcessGroupLiveMemberCount(pid) else null
    else
        null;
    return processGroupAliveFromProbe(probe, live_members);
}

fn cleanupChild(child: *std.process.Child) void {
    if (child.id == null) {
        closeChildPipes(child);
        return;
    }
    if (builtin.target.os.tag == .windows or builtin.target.os.tag == .wasi) {
        child.kill(io_mod.getIo());
        return;
    }
    const pid = child.id orelse return;
    std.posix.kill(-pid, std.posix.SIG.KILL) catch |err| switch (err) {
        error.ProcessNotFound => {},
        else => debug_trace.logf("core", "command cleanup kill failed err={t}", .{err}),
    };
    _ = child.wait(io_mod.getIo()) catch |err| {
        debug_trace.logf("core", "command cleanup wait failed err={t}", .{err});
    };
}

fn closeChildPipes(child: *std.process.Child) void {
    if (child.stdin) |input| {
        input.close(io_mod.getIo());
        child.stdin = null;
    }
    if (child.stdout) |output| {
        output.close(io_mod.getIo());
        child.stdout = null;
    }
    if (child.stderr) |output| {
        output.close(io_mod.getIo());
        child.stderr = null;
    }
}

fn shellQuote(arena: Allocator, input: []const u8) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    defer out.deinit();
    try out.writer.writeByte('\'');
    for (input) |ch| {
        if (ch == '\'') {
            try out.writer.writeAll("'\\''");
        } else {
            try out.writer.writeByte(ch);
        }
    }
    try out.writer.writeByte('\'');
    return try out.toOwnedSlice();
}

test "format output covers stdout stderr empty signal and unknown statuses" {
    const result = try formatOutputWithStatus(std.testing.allocator, "printf hello", "/tmp", commandStatusFromTerm(.{ .exited = 0 }), " hello\n", "", 3, false);
    defer std.testing.allocator.free(result.output);
    try std.testing.expectEqualStrings("exit_code=0\n<stdout>\nhello\n</stdout>\n", result.output);

    const both = try formatOutputWithStatus(std.testing.allocator, "cmd", "/tmp", commandStatusFromTerm(.{ .exited = 7 }), "out", "err", null, false);
    defer std.testing.allocator.free(both.output);
    try std.testing.expect(std.mem.find(u8, both.output, "exit_code=7\n") != null);
    try std.testing.expect(std.mem.find(u8, both.output, "<stdout>\nout\n</stdout>\n") != null);
    try std.testing.expect(std.mem.find(u8, both.output, "<stderr>\nerr\n</stderr>\n") != null);

    const none = try formatOutputWithStatus(std.testing.allocator, "cmd", "/tmp", commandStatusFromTerm(.{ .unknown = 9 }), "", "", null, false);
    defer std.testing.allocator.free(none.output);
    try std.testing.expect(std.mem.find(
        u8,
        none.output,
        "termination_indeterminate=true\n",
    ) != null);

    const signaled = try formatOutputWithStatus(std.testing.allocator, "cmd", "/tmp", commandStatusFromTerm(.{ .signal = .TERM }), "", "", null, false);
    defer std.testing.allocator.free(signaled.output);
    try std.testing.expectEqualStrings("signal=15\n(no output)\n", signaled.output);
}

test "raw process execution returns foreground output" {
    const result = try executeCommand(.{
        .max_command_output_bytes = 4096,
    }, std.testing.allocator, "printf 'hello'", "/tmp");
    defer std.testing.allocator.free(result.output);

    try std.testing.expect(std.mem.find(u8, result.output, "exit_code=0\n") != null);
    try std.testing.expect(std.mem.find(u8, result.output, "<stdout>\nhello\n</stdout>\n") != null);
    const command_result = result.command_result.?;
    try std.testing.expectEqualStrings("printf 'hello'", command_result.command);
    try std.testing.expectEqualStrings("/tmp", command_result.cwd);
    try std.testing.expectEqual(@as(?i64, 0), command_result.exit_code);
    try std.testing.expectEqual(@as(?u32, null), command_result.signal);
    try std.testing.expect(!command_result.timed_out);
    try std.testing.expectEqual(@as(usize, 5), command_result.stdout_bytes);
    try std.testing.expectEqual(@as(usize, 0), command_result.stderr_bytes);
    try std.testing.expect(!command_result.truncated);
}

test "commands receive fx agent environment" {
    const result = try executeCommand(
        .{ .max_command_output_bytes = 4096 },
        std.testing.allocator,
        "printf '%s' \"$AI_AGENT\"",
        "/tmp",
    );
    defer std.testing.allocator.free(result.output);

    try std.testing.expect(std.mem.find(
        u8,
        result.output,
        "<stdout>\nfx\n</stdout>",
    ) != null);
}

test "agent environment preserves the supplied environment without mutating it" {
    if (builtin.target.os.tag != .macos and builtin.target.os.tag != .linux) return error.SkipZigTest;

    var environment = std.process.Environ.Map.init(std.testing.allocator);
    defer environment.deinit();
    try environment.put("AI_AGENT", "other-agent");
    try environment.put("FX_AGENT_FIXTURE", "retained");

    var scratch_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer scratch_state.deinit();
    const result = try executeProcessWithScript(
        scratch_state.allocator(),
        .{ .max_command_output_bytes = 4096 },
        &.{ "/bin/sh", "-c", "printf '%s:%s' \"$AI_AGENT\" \"$FX_AGENT_FIXTURE\"" },
        "/tmp",
        "",
        &environment,
    );

    try std.testing.expectEqualStrings("fx:retained", result.stdout);
    try std.testing.expectEqualStrings("", result.stderr);
    try std.testing.expectEqualStrings("other-agent", environment.get("AI_AGENT").?);
}

test "command environment clears inherited FX_SESSION_ID unless session_id is non-empty" {
    if (builtin.target.os.tag != .macos and builtin.target.os.tag != .linux) return error.SkipZigTest;

    var environment = std.process.Environ.Map.init(std.testing.allocator);
    defer environment.deinit();
    try environment.put("FX_SESSION_ID", "outer-session");

    var scratch_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer scratch_state.deinit();
    const cleared = try executeProcessWithScript(
        scratch_state.allocator(),
        .{ .max_command_output_bytes = 4096 },
        &.{ "/bin/sh", "-c", "printf '%s' \"${FX_SESSION_ID-unset}\"" },
        "/tmp",
        "",
        &environment,
    );
    try std.testing.expectEqualStrings("unset", cleared.stdout);
    try std.testing.expectEqualStrings("outer-session", environment.get("FX_SESSION_ID").?);

    const cleared_empty = try executeProcessWithScript(
        scratch_state.allocator(),
        .{ .max_command_output_bytes = 4096, .identity = .{ .session_id = "" } },
        &.{ "/bin/sh", "-c", "printf '%s' \"${FX_SESSION_ID-unset}\"" },
        "/tmp",
        "",
        &environment,
    );
    try std.testing.expectEqualStrings("unset", cleared_empty.stdout);
    try std.testing.expectEqualStrings("outer-session", environment.get("FX_SESSION_ID").?);

    const overridden = try executeProcessWithScript(
        scratch_state.allocator(),
        .{ .max_command_output_bytes = 4096, .identity = .{ .session_id = "inner-subagent" } },
        &.{ "/bin/sh", "-c", "printf '%s' \"${FX_SESSION_ID-unset}\"" },
        "/tmp",
        "",
        &environment,
    );
    try std.testing.expectEqualStrings("inner-subagent", overridden.stdout);
    try std.testing.expectEqualStrings("outer-session", environment.get("FX_SESSION_ID").?);
}

test "while child_cooperation is off, a command learns no chat, agent, outer chat, or fx path, not even inherited ones" {
    if (builtin.target.os.tag != .macos and builtin.target.os.tag != .linux) return error.SkipZigTest;
    experiments.forceForTest(.child_cooperation, false);
    defer experiments.forceForTest(.child_cooperation, true);

    var environment = std.process.Environ.Map.init(std.testing.allocator);
    defer environment.deinit();
    try environment.put("FX_SESSION_ID", "outer-session");
    try environment.put("FX_AGENT", "outer-agent");
    try environment.put("FX_PARENT_SESSION_ID", "outer-parent");
    try environment.put("FX_BIN", "/outer/fx");

    var scratch_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer scratch_state.deinit();
    const result = try executeProcessWithScript(
        scratch_state.allocator(),
        .{ .max_command_output_bytes = 4096, .identity = .{
            .session_id = "chat-1",
            .agent = "reviewer",
            .parent_session_id = "outer-session",
            .executable = "/opt/fx/bin/fx",
        } },
        &.{ "/bin/sh", "-c", "printf '%s/%s/%s/%s %s' \"${FX_SESSION_ID-unset}\" \"${FX_AGENT-unset}\" \"${FX_PARENT_SESSION_ID-unset}\" \"${FX_BIN-unset}\" \"${AI_AGENT-unset}\"" },
        "/tmp",
        "",
        &environment,
    );
    try std.testing.expectEqualStrings("unset/unset/unset/unset fx", result.stdout);
}

test "authorized command executes exactly once" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cwd = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(cwd);
    const marker = try std.Io.Dir.path.join(alloc, &.{ cwd, "attempts" });
    defer alloc.free(marker);
    const quoted_marker = try shellQuote(alloc, marker);
    defer alloc.free(quoted_marker);
    const command = try alloc.print("printf x >> {s}", .{quoted_marker});
    defer alloc.free(command);

    const result = try executeCommand(.{
        .max_command_output_bytes = 4096,
    }, alloc, command, cwd);
    defer alloc.free(result.output);

    const attempts = try readAbsoluteFile(alloc, marker, 16);
    defer alloc.free(attempts);
    try std.testing.expectEqualStrings("x", attempts);
}

fn spawnForegroundSessionBootstrapForTest(
    workspace: []const u8,
    target_script: []const u8,
) !std.process.Child {
    const product_path = try foregroundSessionExecutable(std.testing.allocator);
    defer std.testing.allocator.free(product_path);
    const argv = [_][]const u8{
        product_path,
        foreground_session_token,
        "none",
        "/bin/sh",
        "-c",
        target_script,
    };
    return std.process.spawn(io_mod.getIo(), .{
        .argv = &argv,
        .stdin = .pipe,
        .stdout = .pipe,
        .stderr = .pipe,
        .cwd = .{ .path = workspace },
    });
}

const foreground_session_test_nonce = "00000000000000000000000000000000";

fn writeForegroundSessionFrameForTest(
    output: std.Io.File,
    release: u8,
    script: []const u8,
) !void {
    var script_length: [foreground_session_script_length_bytes]u8 = undefined;
    std.mem.writeInt(u64, &script_length, @intCast(script.len), .little);
    try output.writeStreamingAll(io_mod.getIo(), foreground_session_test_nonce);
    try output.writeStreamingAll(io_mod.getIo(), &.{release});
    try output.writeStreamingAll(io_mod.getIo(), &script_length);
    try output.writeStreamingAll(io_mod.getIo(), script);
}

fn expectForegroundSessionReadyForTest(child: *std.process.Child) !void {
    const ready_read = child.stderr orelse return error.TestUnexpectedResult;
    var ready: [1]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 1), try std.posix.read(ready_read.handle, &ready));
    try std.testing.expectEqual(foreground_session_ready_byte, ready[0]);
}

fn expectChildExitCodeForTest(child: *std.process.Child, expected: u8) !void {
    switch (try child.wait(io_mod.getIo())) {
        .exited => |code| try std.testing.expectEqual(expected, code),
        else => return error.TestUnexpectedResult,
    }
}

fn expectRejectedForegroundSessionReleaseForTest(release: ?u8) !void {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(workspace);
    const marker_path = try std.Io.Dir.path.join(alloc, &.{ workspace, "rejected-release-target.txt" });
    defer alloc.free(marker_path);
    const quoted_marker = try shellQuote(alloc, marker_path);
    defer alloc.free(quoted_marker);
    const target_script = try alloc.print("printf unexpected > {s}", .{quoted_marker});
    defer alloc.free(target_script);

    var child = try spawnForegroundSessionBootstrapForTest(workspace, target_script);
    defer child.kill(io_mod.getIo());
    try expectForegroundSessionReadyForTest(&child);

    var release_write = child.stdin orelse return error.TestUnexpectedResult;
    child.stdin = null;
    if (release) |byte| {
        try writeForegroundSessionFrameForTest(release_write, byte, "");
    }
    release_write.close(io_mod.getIo());

    try expectChildExitCodeForTest(&child, 1);
    try std.testing.expect(!absoluteFileExists(marker_path));
}

fn spawnUnreadyForegroundSessionChildForTest(argv: []const []const u8) !std.process.Child {
    return std.process.spawn(io_mod.getIo(), .{
        .argv = argv,
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .pipe,
    });
}

fn expectReapedChildForTest(child: *std.process.Child, pid: std.posix.pid_t) !void {
    try std.testing.expect(child.id == null);
    try std.testing.expectError(error.ProcessNotFound, std.posix.kill(pid, @fromBackingInt(@intCast(0))));
}

test "a timeout gives a runner launch a graceful stop, and kills a local command at once" {
    try self_exe.requireInstalledForTest();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const dir = try io_mod.dirRealpathAlloc(arena, tmp.dir, ".");

    // The trap writes its marker only when SIGTERM arrives before the kill.
    // The script writes `<name>-ready.txt` once the trap is set, so a run
    // that its timeout stopped before then checks nothing (`testing_timeout`).
    // Its 5 s sleep outlasts every timeout the test gives it.
    const Launch = struct {
        arena: Allocator,
        dir: []const u8,
        runner: bool,
        script: []const u8,
        ready_path: []const u8,

        fn attempt(self: *@This(), timeout_ms: usize) !bool {
            const cfg: Config = .{ .max_command_output_bytes = 1024, .timeout_ms = timeout_ms };
            // The timeout stops the command, so the test reads only the markers it leaves.
            if (self.runner) {
                _ = executeRunnerLaunch(cfg, self.arena, self.script, self.dir) catch {};
            } else {
                _ = executeCommand(cfg, self.arena, self.script, self.dir) catch {};
            }
            return absoluteFileExists(self.ready_path);
        }
    };
    var runner: Launch = .{
        .arena = arena,
        .dir = dir,
        .runner = true,
        .script = "trap 'echo stopped > runner.txt' TERM; : > runner-ready.txt; sleep 5 & wait",
        .ready_path = try std.Io.Dir.path.join(arena, &.{ dir, "runner-ready.txt" }),
    };
    _ = try testing_timeout.doubleUntilStarted(300, 2400, &runner, Launch.attempt);
    const runner_marker = try readAbsoluteFile(arena, try std.Io.Dir.path.join(arena, &.{ dir, "runner.txt" }), 64);
    try std.testing.expectEqualStrings("stopped\n", runner_marker);

    var local: Launch = .{
        .arena = arena,
        .dir = dir,
        .runner = false,
        .script = "trap 'echo stopped > local.txt' TERM; : > local-ready.txt; sleep 5 & wait",
        .ready_path = try std.Io.Dir.path.join(arena, &.{ dir, "local-ready.txt" }),
    };
    _ = try testing_timeout.doubleUntilStarted(300, 2400, &local, Launch.attempt);
    try std.testing.expectError(
        error.FileNotFound,
        readAbsoluteFile(arena, try std.Io.Dir.path.join(arena, &.{ dir, "local.txt" }), 64),
    );
}

test "the timeout decision asks a runner launch for a graceful stop, and a local command for a force kill" {
    try std.testing.expectEqual(ForegroundSessionTerminationRequest.graceful, deadlineRequest(.graceful));
    try std.testing.expectEqual(ForegroundSessionTerminationRequest.force, deadlineRequest(.force));
    try std.testing.expectEqual(TerminationIntent.cooperative, timeoutIntent(.graceful));
    try std.testing.expectEqual(TerminationIntent.force, timeoutIntent(.force));
    try std.testing.expectEqual(
        ForegroundSessionTerminationRequest.graceful,
        foregroundRequestAtDeadline(.none, true, 1700, 1700, deadlineRequest(.graceful)),
    );
    try std.testing.expectEqual(
        ForegroundSessionTerminationRequest.force,
        foregroundRequestAtDeadline(.none, true, 1700, 1700, deadlineRequest(.force)),
    );
}

test "a graceful deadline control round-trips, and a control with no mode keeps the force kill" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const text = try formatForegroundSessionControl(arena, 1500, 2500, .graceful);
    try std.testing.expectEqualStrings("1500:2500:graceful", text);
    const parsed = try parseForegroundSessionControl(text);
    try std.testing.expectEqual(ForegroundSessionTerminationRequest.graceful, parsed.at_deadline);
    try std.testing.expectEqual(@as(?i64, 1500), parsed.deadline_ms);
    try std.testing.expectEqual(@as(i64, 2500), parsed.termination_grace_ms);
    const old = try parseForegroundSessionControl("1500:2500");
    try std.testing.expectEqual(ForegroundSessionTerminationRequest.force, old.at_deadline);
    try std.testing.expectError(error.InvalidForegroundSessionInvocation, parseForegroundSessionControl("1500:2500:sideways"));
}

/// How long a test waits for a file that a command it started writes. The
/// wait ends as soon as the file is there, so the bound only guards against
/// a hang: a loaded runner can take seconds to start a shell or Python.
const marker_wait_ms: i64 = 30_000;

/// The timeout a test gives a command that it expects to end on its own or
/// by its cancel. It only guards against a hang, so it outlasts
/// `marker_wait_ms`: a test that waits that long for the command's marker
/// still cancels it before the timeout.
const command_guard_timeout_ms: usize = 2 * marker_wait_ms;

/// Spawns, before its readiness, a child that writes `marker_path` only once
/// it has lived 30 s, so a cleanup that kills it leaves no file and one that
/// waits for its own end leaves one, on a runner of any speed. It is one
/// process, so the kill of its PID ends it.
fn spawnLateMarkerChildForTest(marker_path: []const u8) !std.process.Child {
    const argv = [_][]const u8{
        "/bin/sh",
        "-c",
        "exec python3 -c 'import sys,time; time.sleep(30); open(sys.argv[1],\"w\").close()' \"$0\"",
        marker_path,
    };
    return spawnUnreadyForegroundSessionChildForTest(&argv);
}

/// Fails unless the trace says that the output drain after the command's
/// natural end stopped for `reason`.
fn expectDrainStopReasonForTest(alloc: std.mem.Allocator, trace_path: []const u8, reason: []const u8) !void {
    var file = try std.Io.Dir.openFileAbsolute(io_mod.getIo(), trace_path, .{});
    defer file.close(io_mod.getIo());
    const trace = try io_mod.readFileToEnd(alloc, &file, 1024 * 1024);
    defer alloc.free(trace);
    const needle = try alloc.print("output drain stopped after natural completion reason={s} ", .{reason});
    defer alloc.free(needle);
    if (std.mem.find(u8, trace, needle) == null) {
        std.debug.print("no drain stop reason={s} in the trace:\n{s}\n", .{ reason, trace });
        return error.TestUnexpectedResult;
    }
}

fn expectProcessGoneWithinForTest(pid: std.posix.pid_t, timeout_ms: i64) !void {
    _ = testing_pid.check(pid) catch return error.TestUnexpectedResult;
    const deadline_ms = io_mod.milliTimestamp() + timeout_ms;
    while (io_mod.milliTimestamp() < deadline_ms) {
        std.posix.kill(pid, @fromBackingInt(@intCast(0))) catch |err| switch (err) {
            error.ProcessNotFound => return,
            else => return err,
        };
        io_mod.sleep(std.time.ns_per_ms);
    }
    return error.TestUnexpectedResult;
}

test "captured foreground command runs beneath a detached session supervisor" {
    if (builtin.target.os.tag == .windows or builtin.target.os.tag == .wasi) return;

    const command =
        "exec python3 -c 'import os,sys; " ++
        "pid=os.getpid(); pgid=os.getpgid(0); sid=os.getsid(0); " ++
        "print(f\"pid={pid} pgid={pgid} sid={sid}\"); " ++
        "sys.exit(0 if pid != pgid and pgid == sid else 1)'";
    const result = try executeCommand(.{
        .max_command_output_bytes = 4096,
    }, std.testing.allocator, command, "/tmp");
    defer std.testing.allocator.free(result.output);

    try std.testing.expectEqual(@as(?i64, 0), result.command_result.?.exit_code);
}

test "foreground session bootstrap waits for release before executing target" {
    if (comptime !supports_foreground_session) return;

    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(workspace);
    const marker_path = try std.Io.Dir.path.join(alloc, &.{ workspace, "released-target.txt" });
    defer alloc.free(marker_path);
    const quoted_marker = try shellQuote(alloc, marker_path);
    defer alloc.free(quoted_marker);
    const target_script = try alloc.print("printf released > {s}", .{quoted_marker});
    defer alloc.free(target_script);
    var child = try spawnForegroundSessionBootstrapForTest(workspace, target_script);
    defer child.kill(io_mod.getIo());

    try expectForegroundSessionReadyForTest(&child);
    try std.testing.expect(!absoluteFileExists(marker_path));

    var release_write = child.stdin orelse return error.TestUnexpectedResult;
    child.stdin = null;
    defer release_write.close(io_mod.getIo());
    try writeForegroundSessionFrameForTest(
        release_write,
        foreground_session_release_byte,
        "",
    );

    try expectChildExitCodeForTest(&child, 0);
    const marker = try readAbsoluteFile(alloc, marker_path, 32);
    defer alloc.free(marker);
    try std.testing.expectEqualStrings("released", marker);
}

test "foreground session owner loss kills the target and descendant before delayed effects" {
    if (comptime !supports_foreground_session) return;

    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(workspace);
    const pids_path = try std.Io.Dir.path.join(alloc, &.{ workspace, "owner-loss.pids" });
    defer alloc.free(pids_path);
    const effect_path = try std.Io.Dir.path.join(alloc, &.{ workspace, "owner-loss.finished" });
    defer alloc.free(effect_path);
    const quoted_pids = try shellQuote(alloc, pids_path);
    defer alloc.free(quoted_pids);
    const quoted_effect = try shellQuote(alloc, effect_path);
    defer alloc.free(quoted_effect);
    // Keep a write window open, but publish readiness only after the PID
    // record is complete. The temp file is named for this shell, as every
    // test pid writer's is. The descendant outlives `marker_wait_ms`, so only
    // the kill can end it within the wait for it to be gone.
    const target_script = try alloc.print(
        "sleep 120 & child=$!; (sleep 0.05; printf '%s %s' \"$$\" \"$child\") > {s}.$$.pending && mv {s}.$$.pending {s}; sleep 3; printf FINISHED > {s}",
        .{ quoted_pids, quoted_pids, quoted_pids, quoted_effect },
    );
    defer alloc.free(target_script);

    var child = try spawnForegroundSessionBootstrapForTest(workspace, target_script);
    defer child.kill(io_mod.getIo());
    try expectForegroundSessionReadyForTest(&child);

    const owner_write = child.stdin orelse return error.TestUnexpectedResult;
    child.stdin = null;
    var owner_open = true;
    errdefer if (owner_open) {
        owner_write.close(io_mod.getIo());
        _ = child.wait(io_mod.getIo()) catch {};
    };
    try writeForegroundSessionFrameForTest(
        owner_write,
        foreground_session_release_byte,
        "",
    );

    const marker_deadline_ms = io_mod.milliTimestamp() + marker_wait_ms;
    while (!absoluteFileExists(pids_path) and
        io_mod.milliTimestamp() < marker_deadline_ms)
    {
        io_mod.sleep(std.time.ns_per_ms);
    }
    const pids_text = try readAbsoluteFile(alloc, pids_path, 128);
    defer alloc.free(pids_text);
    try std.testing.expectEqual(true, pids_text.len > 0);
    var pids = std.mem.tokenizeAny(u8, pids_text, " \r\n\t");
    const target_pid = try testing_pid.parse(pids.next() orelse return error.TestUnexpectedResult);
    const descendant_pid = try testing_pid.parse(pids.next() orelse return error.TestUnexpectedResult);
    try std.testing.expect(pids.next() == null);
    var target_alive = true;
    var descendant_alive = true;
    defer if (target_alive) signalProcess(target_pid, std.posix.SIG.KILL) catch {};
    defer if (descendant_alive) signalProcess(descendant_pid, std.posix.SIG.KILL) catch {};

    owner_write.close(io_mod.getIo());
    owner_open = false;
    _ = try child.wait(io_mod.getIo());
    try expectProcessGoneWithinForTest(target_pid, marker_wait_ms);
    target_alive = false;
    try expectProcessGoneWithinForTest(descendant_pid, marker_wait_ms);
    descendant_alive = false;
    try std.testing.expect(!absoluteFileExists(effect_path));
}

test "finishing a detached session leaves cleanup to its supervisor" {
    if (comptime !supports_foreground_session) return;

    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(workspace);
    const pid_path = try std.Io.Dir.path.join(alloc, &.{ workspace, "grouped.pid" });
    defer alloc.free(pid_path);
    const quoted_pid = try shellQuote(alloc, pid_path);
    defer alloc.free(quoted_pid);
    // The descendant leaves the supervisor's process group before it records
    // its PID, so killing that group cannot stop it. Only the supervisor's
    // own cleanup can. It ignores SIGHUP: the kernel's hang-up of an orphaned group could end it.
    // Its temp file is named for its own PID, as every test pid writer's is.
    // It outlives `marker_wait_ms`, so only the cleanup can end it within the
    // wait for it to be gone.
    const script = try alloc.print(
        "python3 -c 'import os,signal,sys,time; signal.signal(signal.SIGHUP,signal.SIG_IGN); os.setpgid(0,0); p=sys.argv[1]; " ++
            "t=p+\".\"+str(os.getpid())+\".pending\"; open(t,\"w\").write(str(os.getpid())); os.rename(t,p); " ++
            "time.sleep(120)' {s} & wait",
        .{quoted_pid},
    );
    defer alloc.free(script);

    var scratch_state = std.heap.ArenaAllocator.init(alloc);
    defer scratch_state.deinit();
    var child = try spawnDetachedSession(
        scratch_state.allocator(),
        &.{ "/bin/sh", "-c", script },
        workspace,
        null,
    );
    var finished = false;
    defer if (!finished) {
        _ = finishDetachedSession(&child) catch {};
    };

    const marker_deadline_ms = io_mod.milliTimestamp() + marker_wait_ms;
    while (!absoluteFileExists(pid_path) and
        io_mod.milliTimestamp() < marker_deadline_ms)
    {
        io_mod.sleep(std.time.ns_per_ms);
    }
    const pid_text = try readAbsoluteFile(alloc, pid_path, 32);
    defer alloc.free(pid_text);
    const descendant_pid = try testing_pid.parse(pid_text);
    var descendant_alive = true;
    defer if (descendant_alive) signalProcess(descendant_pid, std.posix.SIG.KILL) catch {};

    finished = true;
    _ = try finishDetachedSession(&child);
    try expectProcessGoneWithinForTest(descendant_pid, marker_wait_ms);
    descendant_alive = false;
}

test "foreground session bootstrap EOF executes no target" {
    if (comptime !supports_foreground_session) return;
    try expectRejectedForegroundSessionReleaseForTest(null);
}

test "foreground session bootstrap invalid release executes no target" {
    if (comptime !supports_foreground_session) return;
    try expectRejectedForegroundSessionReleaseForTest(0xff);
}

test "foreground session protocol bytes do not enter captured output" {
    if (comptime !supports_foreground_session) return;

    const stdout_text = "stdout-bytes";
    const stderr_text = "stderr-bytes";
    const result = try executeCommand(.{
        .max_command_output_bytes = 4096,
    }, std.testing.allocator, "printf 'stdout-bytes'; printf 'stderr-bytes' >&2", "/tmp");
    defer std.testing.allocator.free(result.output);

    const foreground = result.command_result.?;
    try std.testing.expectEqual(stdout_text.len, foreground.stdout_bytes);
    try std.testing.expectEqual(stderr_text.len, foreground.stderr_bytes);
    try std.testing.expect(std.mem.findScalar(u8, result.output, foreground_session_ready_byte) == null);
    try std.testing.expect(std.mem.findScalar(u8, result.output, foreground_session_release_byte) == null);
    try std.testing.expect(std.mem.find(u8, result.output, foreground_session_replace_failure_prefix) == null);
    try std.testing.expect(std.mem.find(u8, result.output, stdout_text) != null);
    try std.testing.expect(std.mem.find(u8, result.output, stderr_text) != null);
}

test "target replacement marker prefix remains ordinary stderr" {
    if (comptime !supports_foreground_session) return;

    const stderr_text = foreground_session_replace_failure_prefix ++ "target-data\n";
    const result = try executeCommand(.{
        .max_command_output_bytes = 4096,
    }, std.testing.allocator, "printf '\\000FX_FOREGROUND_EXEC_FAILED:target-data\\n' >&2; exit 125", "/tmp");
    defer std.testing.allocator.free(result.output);

    const foreground = result.command_result.?;
    try std.testing.expectEqual(@as(?i64, 125), foreground.exit_code);
    try std.testing.expectEqual(@as(usize, 0), foreground.stdout_bytes);
    try std.testing.expectEqual(stderr_text.len, foreground.stderr_bytes);
    try std.testing.expect(std.mem.find(u8, result.output, stderr_text) != null);
}

test "target cannot recover replacement nonce from supervisor" {
    if (builtin.target.os.tag != .macos and builtin.target.os.tag != .linux) return error.SkipZigTest;

    const token_probe = if (builtin.target.os.tag == .linux)
        "tr '\\000' '\\n' < /proc/$PPID/cmdline | grep -E '^[0-9a-f]{32}$' | head -1"
    else
        "ps -ww -p $PPID -o command= | grep -Eo '[0-9a-f]{32}' | head -1";
    const command = try std.testing.allocator.print(
        "token=$({s}); printf '\\000FX_FOREGROUND_EXEC_FAILED:%s:FileNotFound\\n' \"$token\" >&2; exit 125",
        .{token_probe},
    );
    defer std.testing.allocator.free(command);
    const result = try executeCommand(.{
        .max_command_output_bytes = 4096,
    }, std.testing.allocator, command, "/tmp");
    defer std.testing.allocator.free(result.output);

    const foreground = result.command_result.?;
    try std.testing.expectEqual(@as(?i64, 125), foreground.exit_code);
    try std.testing.expect(std.mem.find(
        u8,
        result.output,
        foreground_session_replace_failure_prefix,
    ) != null);
    try std.testing.expect(std.mem.find(u8, result.output, "FileNotFound") != null);
}

test "invalid readiness directly kills and reaps helper pid" {
    if (comptime !supports_foreground_session) return;

    const argv = [_][]const u8{
        "/bin/sh",
        "-c",
        "printf X >&2; exec /bin/sleep 2",
    };
    var child = try spawnUnreadyForegroundSessionChildForTest(&argv);
    defer child.kill(io_mod.getIo());
    const pid = child.id orelse return error.TestUnexpectedResult;
    const cfg = Config{
        .max_command_output_bytes = 1024,
    };

    try std.testing.expectError(
        error.InvalidForegroundSessionReady,
        waitForForegroundSessionReady(&child, cfg),
    );
    cleanupForegroundSessionChild(&child, .pre_ready);

    try expectReapedChildForTest(&child, pid);
}

test "readiness EOF directly kills and reaps helper pid" {
    if (comptime !supports_foreground_session) return;

    const argv = [_][]const u8{
        "/bin/sh",
        "-c",
        "exec 2>&-; exec /bin/sleep 2",
    };
    var child = try spawnUnreadyForegroundSessionChildForTest(&argv);
    defer child.kill(io_mod.getIo());
    const pid = child.id orelse return error.TestUnexpectedResult;
    const cfg = Config{
        .max_command_output_bytes = 1024,
    };

    try std.testing.expectError(
        error.ForegroundSessionSetupFailed,
        waitForForegroundSessionReady(&child, cfg),
    );
    cleanupForegroundSessionChild(&child, .pre_ready);

    try expectReapedChildForTest(&child, pid);
}

test "pre-ready cancellation directly kills and reaps helper pid" {
    if (comptime !supports_foreground_session) return;

    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(workspace);
    const marker_path = try std.Io.Dir.path.join(alloc, &.{ workspace, "ended-on-its-own" });
    defer alloc.free(marker_path);
    var child = try spawnLateMarkerChildForTest(marker_path);
    defer child.kill(io_mod.getIo());
    const pid = child.id orelse return error.TestUnexpectedResult;
    var cancel = std.atomic.Value(bool).init(true);
    const cfg = Config{
        .max_command_output_bytes = 1024,
        .cancel_flag = &cancel,
    };

    try std.testing.expectError(error.CancelledBeforeExecution, waitForForegroundSessionReady(&child, cfg));
    cleanupForegroundSessionChild(&child, .pre_ready);

    // The cleanup killed it: a cleanup that waited for it to end would find
    // the file it writes then.
    try std.testing.expect(!absoluteFileExists(marker_path));
    try expectReapedChildForTest(&child, pid);
}

test "pre-ready configured timeout directly kills and reaps helper pid" {
    if (comptime !supports_foreground_session) return;

    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(workspace);
    const marker_path = try std.Io.Dir.path.join(alloc, &.{ workspace, "ended-on-its-own" });
    defer alloc.free(marker_path);
    var child = try spawnLateMarkerChildForTest(marker_path);
    defer child.kill(io_mod.getIo());
    const pid = child.id orelse return error.TestUnexpectedResult;
    const cfg = Config{
        .max_command_output_bytes = 1024,
        .timeout_ms = 1,
        .timeout_started_ms = io_mod.milliTimestamp() - 10,
    };

    try std.testing.expectError(error.TimeoutExpired, waitForForegroundSessionReady(&child, cfg));
    cleanupForegroundSessionChild(&child, .pre_ready);

    // The cleanup killed it: a cleanup that waited for it to end would find
    // the file it writes then.
    try std.testing.expect(!absoluteFileExists(marker_path));
    try expectReapedChildForTest(&child, pid);
}

test "foreground session setup has a bounded internal ceiling" {
    if (comptime !supports_foreground_session) return;

    // The child outlives the ceiling by far, so only the ceiling can end the
    // wait with a timeout: the child's own end would end it as a failed
    // setup instead.
    const argv = [_][]const u8{ "/bin/sleep", "30" };
    var child = try spawnUnreadyForegroundSessionChildForTest(&argv);
    defer child.kill(io_mod.getIo());
    const cfg = Config{
        .max_command_output_bytes = 1024,
    };

    const started_ms = io_mod.milliTimestamp();
    try std.testing.expectError(
        error.ForegroundSessionSetupTimedOut,
        waitForForegroundSessionReady(&child, cfg),
    );
    const elapsed_ms = io_mod.milliTimestamp() - started_ms;
    cleanupForegroundSessionChild(&child, .pre_ready);

    try std.testing.expect(child.id == null);
    try std.testing.expect(elapsed_ms >= foreground_session_setup_timeout_ms);
}

test "detached session preserves replacement failure with a zero output budget" {
    if (comptime !supports_foreground_session) return;

    var scratch_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer scratch_state.deinit();
    const argv = [_][]const u8{"/definitely/missing/fx-command-target"};

    try std.testing.expectError(
        error.FileNotFound,
        executeProcessWithDetachedSession(
            scratch_state.allocator(),
            .{
                .max_command_output_bytes = 0,
            },
            &argv,
            "/tmp",
            "",
            null,
        ),
    );
}

const long_script_filler_line =
    "# long script transport filler ............................................................................................................................\n";

test "raw process execution transports long scripts without exposing stdin" {
    const alloc = std.testing.allocator;
    var script: std.ArrayList(u8) = .empty;
    defer script.deinit(alloc);
    for (0..160) |_| try script.appendSlice(alloc, long_script_filler_line);
    try script.appendSlice(
        alloc,
        "if IFS= read -r value; then printf 'stdin=pipe:%s\\n' \"$value\"; else printf 'stdin=eof\\n'; fi\nprintf 'long-script-ok\\n'\n",
    );
    try std.testing.expect(script.items.len > 20 * 1024);

    const result = try executeCommand(.{
        .max_command_output_bytes = 4096,
    }, alloc, script.items, "/tmp");
    defer alloc.free(result.output);

    try std.testing.expect(std.mem.find(u8, result.output, "exit_code=0\n") != null);
    try std.testing.expect(std.mem.find(u8, result.output, "stdin=eof\n") != null);
    try std.testing.expect(std.mem.find(u8, result.output, "long-script-ok\n") != null);
}

test "raw process execution transports a script larger than any pipe buffer" {
    // On macOS the target starts suspended, so a helper that writes the script
    // before the target reads it hangs once the script outgrows the pipe. The
    // test above fits an idle 64 KiB pipe whole; this one exceeds every pipe
    // buffer.
    const alloc = std.testing.allocator;
    var script: std.ArrayList(u8) = .empty;
    defer script.deinit(alloc);
    for (0..2048) |_| try script.appendSlice(alloc, long_script_filler_line);
    try script.appendSlice(alloc, "printf 'huge-script-ok\\n'\n");
    try std.testing.expect(script.items.len > 256 * 1024);

    const result = try executeCommand(.{
        .max_command_output_bytes = 4096,
    }, alloc, script.items, "/tmp");
    defer alloc.free(result.output);

    try std.testing.expect(std.mem.find(u8, result.output, "exit_code=0\n") != null);
    try std.testing.expect(std.mem.find(u8, result.output, "huge-script-ok\n") != null);
}

test "large stdout writes command artifact and returns bounded preview" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    try tmp.dir.createDirPath(io_mod.getIo(), "session/logs/commands");
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);
    const artifact_dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "session/logs/commands");
    defer alloc.free(artifact_dir);

    const output_text = "HEAD-1234567890-TAIL";
    const result = try executeCommand(.{
        .max_command_output_bytes = 16,
        .command_artifact_dir = artifact_dir,
    }, alloc, "printf 'HEAD-1234567890-TAIL'", workspace);
    defer alloc.free(result.output);

    try std.testing.expect(std.mem.find(u8, result.output, "exit_code=0\n") != null);
    try std.testing.expect(std.mem.find(u8, result.output, "truncated=true\n") != null);
    try std.testing.expect(std.mem.find(u8, result.output, "stdout_bytes=20\n") != null);
    try std.testing.expect(std.mem.find(u8, result.output, "stderr_bytes=0\n") != null);
    try std.testing.expect(std.mem.find(u8, result.output, "<stdout>\nHEAD\n[... 12 bytes truncated ...]\nTAIL\n</stdout>\n") != null);

    const output_path = metadataField(result.output, "output_file=").?;
    try std.testing.expect(std.mem.startsWith(u8, output_path, artifact_dir));
    const artifact = try readAbsoluteFile(alloc, output_path, 128);
    defer alloc.free(artifact);
    try std.testing.expectEqualStrings(output_text, artifact);
}

test "large stderr writes command artifact and returns bounded preview" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    try tmp.dir.createDirPath(io_mod.getIo(), "session/logs/commands");
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);
    const artifact_dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "session/logs/commands");
    defer alloc.free(artifact_dir);

    const output_text = "ERR-1234567890-END";
    const result = try executeCommand(.{
        .max_command_output_bytes = 16,
        .command_artifact_dir = artifact_dir,
    }, alloc, "printf 'ERR-1234567890-END' >&2", workspace);
    defer alloc.free(result.output);

    try std.testing.expect(std.mem.find(u8, result.output, "exit_code=0\n") != null);
    try std.testing.expect(std.mem.find(u8, result.output, "truncated=true\n") != null);
    try std.testing.expect(std.mem.find(u8, result.output, "stdout_bytes=0\n") != null);
    try std.testing.expect(std.mem.find(u8, result.output, "stderr_bytes=18\n") != null);
    try std.testing.expect(std.mem.find(u8, result.output, "<stderr>\nERR-\n[... 10 bytes truncated ...]\n-END\n</stderr>\n") != null);

    const stderr_path = metadataField(result.output, "stderr_file=").?;
    try std.testing.expect(std.mem.startsWith(u8, stderr_path, artifact_dir));
    const artifact = try readAbsoluteFile(alloc, stderr_path, 128);
    defer alloc.free(artifact);
    try std.testing.expectEqualStrings(output_text, artifact);
}

test "overflow and cancellation without artifact destination create no files and keep preview and cancelled status" {
    if (comptime builtin.target.os.tag == .windows or builtin.target.os.tag == .wasi) return;
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    try tmp.dir.createDirPath(io_mod.getIo(), "tmpdir");
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);
    const tmpdir_path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "tmpdir");
    defer alloc.free(tmpdir_path);

    const previous_env = io_mod.environMap();
    defer if (previous_env) |prev| io_mod.setEnvironMap(prev) else io_mod.resetEnvironForTest();
    var env = try io_mod.cloneEnvironMap(alloc);
    defer env.deinit();
    try env.put("TMPDIR", tmpdir_path);
    io_mod.setEnvironMap(&env);

    // Overflow emits bounded preview and creates zero files.
    const overflow = try executeCommand(.{
        .max_command_output_bytes = 16,
    }, alloc, "printf 'HEAD-1234567890-TAIL'", workspace);
    defer alloc.free(overflow.output);
    try std.testing.expect(std.mem.find(u8, overflow.output, "truncated=true\n") != null);
    try std.testing.expect(std.mem.find(u8, overflow.output, "<stdout>\nHEAD\n[... 12 bytes truncated ...]\nTAIL\n</stdout>\n") != null);
    try std.testing.expect(metadataField(overflow.output, "output_file=") == null);
    try std.testing.expect(overflow.command_result.?.truncated);
    try std.testing.expect(overflow.command_result.?.output_file == null);

    // Below-cap cancellation preserves `cancelled = true` and creates zero files.
    var cancel = std.atomic.Value(bool).init(false);
    var trigger = CancelAfterOutput{ .flag = &cancel, .needle = "CANCEL-NO-FILE" };
    const cancelled = try executeCommand(.{
        .max_command_output_bytes = 4096,
        .cancel_flag = &cancel,
        .output_chunk_ctx = @ptrCast(&trigger),
        .on_output_chunk = CancelAfterOutput.onChunk,
    }, alloc, "trap 'exit 0' TERM; printf 'CANCEL-NO-FILE\\n'; while :; do :; done", workspace);
    defer alloc.free(cancelled.output);
    try std.testing.expect(trigger.seen);
    try std.testing.expect(cancelled.cancelled);
    try std.testing.expect(cancelled.command_result.?.output_file == null);

    var tmpdir = try tmp.dir.openDir(io_mod.getIo(), "tmpdir", .{ .iterate = true });
    defer tmpdir.close(io_mod.getIo());
    var it = tmpdir.iterate();
    try std.testing.expect((try it.next(io_mod.getIo())) == null);
}

test "truncated output without artifact destination never spoofs command_result paths" {
    if (comptime builtin.target.os.tag == .windows or builtin.target.os.tag == .wasi) return;
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);

    const payload = try alloc.alloc(u8, 65 * 1024);
    defer alloc.free(payload);
    @memset(payload, 'a');
    const spoofed = "output_file=/evil/path\nstdout_file=/evil/stdout\nstderr_file=/evil/stderr\n";
    @memcpy(payload[0..spoofed.len], spoofed);
    try tmp.dir.writeFile(io_mod.getIo(), .{ .sub_path = "workspace/payload.txt", .data = payload });

    const result = try executeCommand(.{
        .max_command_output_bytes = 64 * 1024,
    }, alloc, "cat payload.txt; printf 'output_file=/evil/stderr\\n' >&2", workspace);
    defer alloc.free(result.output);

    const command_result = result.command_result.?;
    try std.testing.expect(command_result.truncated);
    try std.testing.expectEqual(@as(usize, 65 * 1024), command_result.stdout_bytes);
    try std.testing.expect(std.mem.find(u8, result.output, "output_file=/evil/path\n") != null);
    try std.testing.expect(std.mem.find(u8, result.output, "output_file=/evil/stderr\n") != null);
    try std.testing.expect(command_result.output_file == null);
    try std.testing.expect(command_result.stdout_file == null);
    try std.testing.expect(command_result.stderr_file == null);
    try std.testing.expect(metadataField(result.output, "output_file=") == null);
    try std.testing.expect(metadataField(result.output, "stdout_file=") == null);
    try std.testing.expect(metadataField(result.output, "stderr_file=") == null);

    // Typed artifact paths stay borrowed from `formatted.output` after the
    // source buffer is freed, while null sibling fields ignore preview lines.
    const typed_path = try alloc.dupe(u8, "/Users/example/real.log");
    const formatted = blk: {
        defer alloc.free(typed_path);
        break :blk try formatCollectedOutputValue(alloc, "cmd", workspace, .{
            .status = .{ .exit_code = 0 },
            .stdout = "",
            .stderr = "",
            .stdout_bytes = spoofed.len,
            .stderr_bytes = 0,
            .truncated = true,
            .output_file = typed_path,
            .stdout_preview = .{
                .head = spoofed,
                .total_bytes = spoofed.len,
                .max_bytes = spoofed.len,
            },
        });
    };
    defer alloc.free(formatted.output);
    try std.testing.expectEqualStrings("/Users/example/real.log", formatted.command_result.?.output_file.?);
    try std.testing.expect(formatted.command_result.?.stdout_file == null);
    try std.testing.expect(formatted.command_result.?.stderr_file == null);
}

test "fallback command artifact dir uses absolute TMPDIR, random nonce, and private permissions" {
    if (comptime builtin.target.os.tag == .windows or builtin.target.os.tag == .wasi) return;
    const alloc = std.testing.allocator;
    const previous_env = io_mod.environMap();
    defer if (previous_env) |prev| io_mod.setEnvironMap(prev) else io_mod.resetEnvironForTest();

    var env = std.process.Environ.Map.init(alloc);
    defer env.deinit();
    io_mod.setEnvironMap(&env);

    for ([_][]const u8{ "", "relative/tmp" }) |bad| {
        try env.put("TMPDIR", bad);
        const dir = try fallbackCommandArtifactDirIn(alloc, io_mod.getenvAbsolutePath("TMPDIR") orelse "/tmp");
        defer alloc.free(dir);
        try std.testing.expect(std.mem.startsWith(u8, dir, "/tmp/fx-command-output-"));
        try std.testing.expectEqual("/tmp/fx-command-output-".len + 32, dir.len);
    }

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    // Pre-existing shared `fx-command-output` dir (0755) must not be used.
    try tmp.dir.createDir(io_mod.getIo(), command_artifact_fallback_dir_name, .fromMode(0o755));
    const abs_tmp = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(abs_tmp);
    try env.put("TMPDIR", abs_tmp);

    const first_dir = try fallbackCommandArtifactDirIn(alloc, io_mod.getenvAbsolutePath("TMPDIR") orelse "/tmp");
    defer alloc.free(first_dir);
    const second_dir = try fallbackCommandArtifactDirIn(alloc, io_mod.getenvAbsolutePath("TMPDIR") orelse "/tmp");
    defer alloc.free(second_dir);
    try std.testing.expect(std.mem.startsWith(u8, first_dir, abs_tmp));
    try std.testing.expect(!std.mem.eql(u8, first_dir, second_dir));

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // A regular file as preferred_dir forces the fallback path.
    try tmp.dir.writeFile(io_mod.getIo(), .{ .sub_path = "blocker", .data = "x" });
    const blocker = try std.Io.Dir.path.join(arena, &.{ abs_tmp, "blocker" });
    var artifact = try createCommandArtifact(arena, null, blocker);
    defer artifact.close();

    const artifact_parent = std.Io.Dir.path.dirname(artifact.output_file).?;
    try std.testing.expect(std.mem.startsWith(u8, artifact_parent, abs_tmp));
    try std.testing.expect(std.mem.startsWith(u8, std.Io.Dir.path.basename(artifact_parent), "fx-command-output-"));
    var opened_dir = try std.Io.Dir.openDirAbsolute(io_mod.getIo(), artifact_parent, .{});
    defer opened_dir.close(io_mod.getIo());
    const dir_stat = try opened_dir.stat(io_mod.getIo());
    try std.testing.expectEqual(@as(u32, 0o700), @as(u32, @intCast(dir_stat.permissions.toMode() & 0o777)));
    const file_stat = try std.Io.Dir.cwd().statFile(io_mod.getIo(), artifact.output_file, .{ .follow_symlinks = false });
    try std.testing.expectEqual(@as(u32, 0o600), @as(u32, @intCast(file_stat.permissions.toMode() & 0o777)));

    // Missing TMPDIR falls back to /tmp without failing.
    const missing_tmp = try std.Io.Dir.path.join(arena, &.{ abs_tmp, "does-not-exist" });
    try env.put("TMPDIR", missing_tmp);
    var tmp_artifact = try createCommandArtifact(arena, null, blocker);
    const tmp_parent = std.Io.Dir.path.dirname(tmp_artifact.output_file).?;
    defer {
        tmp_artifact.close();
        // Clean up the test fallback directory created inside /tmp.
        std.Io.Dir.cwd().deleteTree(io_mod.getIo(), tmp_parent) catch {};
    }
    try std.testing.expect(std.mem.startsWith(u8, tmp_parent, "/tmp/fx-command-output-"));
}

const FailFirstCommandArtifactSync = struct {
    calls: usize = 0,

    fn syncDir(raw: ?*anyopaque, _: std.Io.Dir) anyerror!void {
        const self: *FailFirstCommandArtifactSync =
            @ptrCast(@alignCast(raw.?));
        self.calls += 1;
        if (self.calls == 1) return error.InjectedParentSyncFailure;
    }
};

const FailCommandArtifactSync = struct {
    calls: usize = 0,

    fn syncDir(raw: ?*anyopaque, _: std.Io.Dir) anyerror!void {
        const self: *FailCommandArtifactSync =
            @ptrCast(@alignCast(raw.?));
        self.calls += 1;
        return error.InjectedParentSyncFailure;
    }
};

test "managed command artifact confirms an indeterminate rename target" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    try tmp.dir.createDir(
        io_mod.getIo(),
        "session",
        std.Io.File.Permissions.fromMode(0o700),
    );
    const workspace = try io_mod.dirRealpathAlloc(
        alloc,
        tmp.dir,
        "workspace",
    );
    defer alloc.free(workspace);
    const session_path = try io_mod.dirRealpathAlloc(
        alloc,
        tmp.dir,
        "session",
    );
    defer alloc.free(session_path);
    const commands = try std.Io.Dir.path.join(
        alloc,
        &.{ session_path, "logs", "commands" },
    );
    defer alloc.free(commands);
    var session_dir = try tmp.dir.openDir(
        io_mod.getIo(),
        "session",
        .{
            .iterate = true,
            .follow_symlinks = false,
        },
    );
    defer session_dir.close(io_mod.getIo());
    var sync_state = FailFirstCommandArtifactSync{};
    var capability = try session_child_store.SessionChildCapability.initForTesting(
        alloc,
        session_dir,
        session_path,
        .writable,
        .{
            .replace_ops = .{
                .ctx = &sync_state,
                .sync_dir = FailFirstCommandArtifactSync.syncDir,
            },
        },
    );
    defer capability.deinit();

    const result = try executeCommand(.{
        .max_command_output_bytes = 8,
        .command_artifact_capability = &capability,
    }, alloc, "printf 'managed-command-output'", workspace);
    defer alloc.free(result.output);

    var entries = try capability.iterate(alloc, .command_artifacts);
    defer entries.deinit();
    try std.testing.expectEqual(@as(usize, 3), entries.names.len);
    const output_path = metadataField(result.output, "output_file=").?;
    try std.testing.expect(std.mem.startsWith(u8, output_path, commands));
    const output_handle = std.Io.Dir.path.basename(output_path);
    try std.testing.expect(!capability.hasIndeterminateEntry(
        .command_artifacts,
        output_handle,
    ));
    const output = try readAbsoluteFile(alloc, output_path, 128);
    defer alloc.free(output);
    var output_digest: [std.crypto.hash.sha2.Sha256.digest_length]u8 =
        undefined;
    std.crypto.hash.sha2.Sha256.hash(output, &output_digest, .{});
    try std.testing.expect(artifact_digest.handleMatchesContentDigest(
        output_handle,
        command_artifact_log_suffix,
        output_digest,
    ));
    try std.testing.expectEqual(@as(usize, 2), sync_state.calls);
}

test "managed command artifact rejects an unconfirmed rename target" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    try tmp.dir.createDir(
        io_mod.getIo(),
        "session",
        std.Io.File.Permissions.fromMode(0o700),
    );
    const workspace = try io_mod.dirRealpathAlloc(
        alloc,
        tmp.dir,
        "workspace",
    );
    defer alloc.free(workspace);
    const session_path = try io_mod.dirRealpathAlloc(
        alloc,
        tmp.dir,
        "session",
    );
    defer alloc.free(session_path);
    var session_dir = try tmp.dir.openDir(
        io_mod.getIo(),
        "session",
        .{
            .iterate = true,
            .follow_symlinks = false,
        },
    );
    defer session_dir.close(io_mod.getIo());
    var sync_state = FailCommandArtifactSync{};
    var capability = try session_child_store.SessionChildCapability.initForTesting(
        alloc,
        session_dir,
        session_path,
        .writable,
        .{
            .replace_ops = .{
                .ctx = &sync_state,
                .sync_dir = FailCommandArtifactSync.syncDir,
            },
        },
    );
    defer capability.deinit();

    try std.testing.expectError(
        error.SessionChildCommitIndeterminate,
        executeCommand(.{
            .max_command_output_bytes = 8,
            .command_artifact_capability = &capability,
        }, alloc, "printf 'managed-command-output'", workspace),
    );
    try std.testing.expectEqual(@as(usize, 2), sync_state.calls);
    var entries = try capability.iterate(alloc, .command_artifacts);
    defer entries.deinit();
    const pending = for (entries.names) |entry| {
        if (capability.hasIndeterminateEntry(.command_artifacts, entry)) break entry;
    } else return error.TestExpectedEqual;
    _ = try capability.stat(.command_artifacts, pending);
}

fn metadataField(output: []const u8, prefix: []const u8) ?[]const u8 {
    var remaining = output;
    while (remaining.len > 0) {
        const line_end = std.mem.findScalar(u8, remaining, '\n') orelse remaining.len;
        const line = remaining[0..line_end];
        if (std.mem.eql(u8, line, "<stdout>") or std.mem.eql(u8, line, "<stderr>")) return null;
        if (std.mem.startsWith(u8, line, prefix)) return line[prefix.len..];
        if (line_end == remaining.len) break;
        remaining = remaining[line_end + 1 ..];
    }
    return null;
}

fn readAbsoluteFile(alloc: Allocator, path: []const u8, max_bytes: usize) ![]u8 {
    var file = try std.Io.Dir.openFileAbsolute(io_mod.getIo(), path, .{});
    defer file.close(io_mod.getIo());
    return io_mod.readFileToEnd(alloc, &file, max_bytes);
}

fn absoluteFileExists(path: []const u8) bool {
    var file = std.Io.Dir.openFileAbsolute(io_mod.getIo(), path, .{}) catch return false;
    file.close(io_mod.getIo());
    return true;
}

const StreamCapture = struct {
    alloc: Allocator,
    chunks: std.ArrayList([]u8) = .empty,
    streams: std.ArrayList(CommandOutputStream) = .empty,

    fn onChunk(ctx: *anyopaque, _: ?types.ToolLifecycleId, stream: CommandOutputStream, chunk: []const u8) !void {
        const self: *@This() = @ptrCast(@alignCast(ctx));
        const owned = try self.alloc.dupe(u8, chunk);
        errdefer self.alloc.free(owned);
        try self.chunks.append(self.alloc, owned);
        errdefer self.chunks.items.len -= 1;
        try self.streams.append(self.alloc, stream);
    }

    fn deinit(self: *@This()) void {
        for (self.chunks.items) |chunk| self.alloc.free(chunk);
        self.chunks.deinit(self.alloc);
        self.streams.deinit(self.alloc);
    }

    fn contains(self: *const @This(), stream: CommandOutputStream, text: []const u8) bool {
        for (self.streams.items, self.chunks.items) |seen_stream, chunk| {
            if (seen_stream == stream and std.mem.eql(u8, chunk, text)) return true;
        }
        return false;
    }
};

const CancelAfterOutput = struct {
    flag: *std.atomic.Value(bool),
    needle: []const u8,
    seen: bool = false,

    fn onChunk(ctx: *anyopaque, _: ?types.ToolLifecycleId, _: CommandOutputStream, chunk: []const u8) !void {
        const self: *@This() = @ptrCast(@alignCast(ctx));
        if (std.mem.find(u8, chunk, self.needle) == null) return;
        self.seen = true;
        self.flag.store(true, .seq_cst);
    }
};

const FailOutput = struct {
    cancel_flag: ?*std.atomic.Value(bool) = null,
    needle: ?[]const u8 = null,
    seen: bool = false,

    fn onChunk(ctx: *anyopaque, _: ?types.ToolLifecycleId, _: CommandOutputStream, chunk: []const u8) !void {
        const self: *@This() = @ptrCast(@alignCast(ctx));
        if (self.needle) |needle| {
            if (std.mem.find(u8, chunk, needle) == null) return;
        }
        self.seen = true;
        if (self.cancel_flag) |flag| flag.store(true, .seq_cst);
        return error.TestOutputCallbackFailure;
    }
};

const DelayAfterOutput = struct {
    needle: []const u8,
    delay_ns: u64,
    seen: bool = false,

    fn onChunk(ctx: *anyopaque, _: ?types.ToolLifecycleId, _: CommandOutputStream, chunk: []const u8) !void {
        const self: *@This() = @ptrCast(@alignCast(ctx));
        if (std.mem.find(u8, chunk, self.needle) == null) return;
        self.seen = true;
        io_mod.sleep(self.delay_ns);
    }
};

test "line buffered streaming emits lines and tail" {
    var capture = StreamCapture{ .alloc = std.testing.allocator };
    defer capture.deinit();

    const result = try executeCommand(.{
        .max_command_output_bytes = 4096,
        .output_chunk_ctx = @ptrCast(&capture),
        .on_output_chunk = StreamCapture.onChunk,
    }, std.testing.allocator, "printf 'one\\ntwo'", "/tmp");
    defer std.testing.allocator.free(result.output);

    try std.testing.expectEqual(@as(usize, 2), capture.chunks.items.len);
    try std.testing.expectEqual(.stdout, capture.streams.items[0]);
    try std.testing.expectEqualStrings("one\n", capture.chunks.items[0]);
    try std.testing.expectEqualStrings("two", capture.chunks.items[1]);
}

test "line buffered streaming preserves stderr stream and tail" {
    var capture = StreamCapture{ .alloc = std.testing.allocator };
    defer capture.deinit();

    const result = try executeCommand(.{
        .max_command_output_bytes = 4096,
        .output_chunk_ctx = @ptrCast(&capture),
        .on_output_chunk = StreamCapture.onChunk,
    }, std.testing.allocator, "printf 'out\\n'; printf 'err\\ntail' >&2", "/tmp");
    defer std.testing.allocator.free(result.output);

    try std.testing.expectEqual(@as(usize, 3), capture.chunks.items.len);
    try std.testing.expect(capture.contains(.stdout, "out\n"));
    try std.testing.expect(capture.contains(.stderr, "err\n"));
    try std.testing.expect(capture.contains(.stderr, "tail"));
}

test "multi-reader stream failure marks output incomplete" {
    if (builtin.target.os.tag == .windows or builtin.target.os.tag == .wasi) return;

    const failed_pipe = try std.Io.Threaded.pipe2(.{});
    const clean_pipe = try std.Io.Threaded.pipe2(.{});
    var failed_read = std.Io.File{
        .handle = failed_pipe[0],
        .flags = .{ .nonblocking = false },
    };
    var failed_write = std.Io.File{
        .handle = failed_pipe[1],
        .flags = .{ .nonblocking = false },
    };
    var clean_read = std.Io.File{
        .handle = clean_pipe[0],
        .flags = .{ .nonblocking = false },
    };
    var clean_write = std.Io.File{
        .handle = clean_pipe[1],
        .flags = .{ .nonblocking = false },
    };
    failed_read.close(std.testing.io);
    failed_write.close(std.testing.io);
    clean_write.close(std.testing.io);
    defer clean_read.close(std.testing.io);

    var buffer: std.Io.File.MultiReader.Buffer(2) = undefined;
    var multi_reader: std.Io.File.MultiReader = undefined;
    multi_reader.init(
        std.testing.allocator,
        std.testing.io,
        buffer.toStreams(),
        &.{ failed_read, clean_read },
    );
    defer multi_reader.deinit();

    var output_incomplete = false;
    try multi_reader.fill(1, .none);
    recordMultiReaderFailure(&multi_reader, &output_incomplete);
    try std.testing.expect(output_incomplete);
    try std.testing.expectError(error.EndOfStream, multi_reader.fill(1, .none));
}

test "presentation failure preserves the complete command result" {
    if (builtin.target.os.tag == .windows or builtin.target.os.tag == .wasi) return;

    var trigger = FailOutput{};
    const result = try executeCommand(.{
        .max_command_output_bytes = 4096,
        .output_chunk_ctx = @ptrCast(&trigger),
        .on_output_chunk = FailOutput.onChunk,
    }, std.testing.allocator, "printf 'first\\nsecond\\n'", "/tmp");
    defer std.testing.allocator.free(result.output);

    try std.testing.expect(trigger.seen);
    try std.testing.expectEqual(@as(?i64, 0), result.command_result.?.exit_code);
    try std.testing.expect(std.mem.find(u8, result.output, "first\nsecond") != null);
}

test "raw callback projection preserves bytes without changing command result" {
    if (builtin.target.os.tag == .windows or builtin.target.os.tag == .wasi) return;

    var safe_capture = StreamCapture{ .alloc = std.testing.allocator };
    defer safe_capture.deinit();
    const safe_result = try executeCommand(.{
        .max_command_output_bytes = 4096,
        .output_chunk_ctx = @ptrCast(&safe_capture),
        .on_output_chunk = StreamCapture.onChunk,
    }, std.testing.allocator, "printf '\\000\\377'", "/tmp");
    defer std.testing.allocator.free(safe_result.output);
    try std.testing.expectEqual(@as(usize, 0), safe_capture.chunks.items.len);

    var raw_capture = StreamCapture{ .alloc = std.testing.allocator };
    defer raw_capture.deinit();
    const raw_result = try executeCommand(.{
        .max_command_output_bytes = 4096,
        .output_chunk_ctx = @ptrCast(&raw_capture),
        .on_output_chunk = StreamCapture.onChunk,
        .callback_projection = .raw,
    }, std.testing.allocator, "printf '\\000\\377'", "/tmp");
    defer std.testing.allocator.free(raw_result.output);

    try std.testing.expectEqual(@as(usize, 1), raw_capture.chunks.items.len);
    try std.testing.expectEqualSlices(
        u8,
        &.{ 0x00, 0xff },
        raw_capture.chunks.items[0],
    );
    try std.testing.expectEqualSlices(u8, safe_result.output, raw_result.output);
}

test "accepted callbacks preserve repeated newline-free stream order" {
    var capture = StreamCapture{ .alloc = std.testing.allocator };
    defer capture.deinit();
    const cfg = Config{
        .max_command_output_bytes = 4096,
        .accepted_output_chunk_ctx = @ptrCast(&capture),
        .on_accepted_output_chunk = StreamCapture.onChunk,
    };
    var output = OutputCollector.init(std.testing.allocator, cfg);
    defer output.deinit();
    var emitter: OutputChunkEmitter = .{};
    defer emitter.deinit(std.testing.allocator);

    try emitter.append(std.testing.allocator, &output, .stderr, "E1", cfg);
    try emitter.append(std.testing.allocator, &output, .stdout, "O1", cfg);
    try emitter.append(std.testing.allocator, &output, .stderr, "E2", cfg);
    try emitter.append(std.testing.allocator, &output, .stdout, "O2", cfg);
    emitter.flush(std.testing.allocator, cfg);

    try std.testing.expectEqual(@as(usize, 4), capture.chunks.items.len);
    try std.testing.expectEqual(.stderr, capture.streams.items[0]);
    try std.testing.expectEqualStrings("E1", capture.chunks.items[0]);
    try std.testing.expectEqual(.stdout, capture.streams.items[1]);
    try std.testing.expectEqualStrings("O1", capture.chunks.items[1]);
    try std.testing.expectEqual(.stderr, capture.streams.items[2]);
    try std.testing.expectEqualStrings("E2", capture.chunks.items[2]);
    try std.testing.expectEqual(.stdout, capture.streams.items[3]);
    try std.testing.expectEqualStrings("O2", capture.chunks.items[3]);
}

test "cancellation requested by a failing output callback dominates its error" {
    if (builtin.target.os.tag == .windows or builtin.target.os.tag == .wasi) return;

    var cancel = std.atomic.Value(bool).init(false);
    var trigger = FailOutput{ .cancel_flag = &cancel };

    try std.testing.expectError(error.Cancelled, executeCommand(.{
        .max_command_output_bytes = 4096,
        .cancel_flag = &cancel,
        .output_chunk_ctx = @ptrCast(&trigger),
        .on_output_chunk = FailOutput.onChunk,
    }, std.testing.allocator, "printf 'CANCEL-AND-FAIL\\n'; sleep 5", "/tmp"));
    try std.testing.expect(trigger.seen);
}

test "cancellation preserves the termination grace beneath the session supervisor" {
    if (builtin.target.os.tag == .windows or builtin.target.os.tag == .wasi) return;

    var cancel = std.atomic.Value(bool).init(false);
    var trigger = CancelAfterOutput{
        .flag = &cancel,
        .needle = "GRACE-READY",
    };
    const started_ms = io_mod.milliTimestamp();
    const result = try executeCommand(.{
        .max_command_output_bytes = 4096,
        .cancel_flag = &cancel,
        .output_chunk_ctx = @ptrCast(&trigger),
        .on_output_chunk = CancelAfterOutput.onChunk,
    }, std.testing.allocator, "trap 'sleep 3; exit 130' TERM; printf 'GRACE-READY\\n'; while :; do sleep 1; done", "/tmp");
    defer std.testing.allocator.free(result.output);

    try std.testing.expect(trigger.seen);
    try std.testing.expect(result.cancelled);
    try std.testing.expect(io_mod.milliTimestamp() - started_ms >= 500);
}

test "cancellation preserves the termination grace in an invoked script" {
    if (builtin.target.os.tag == .windows or builtin.target.os.tag == .wasi) return;

    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);
    {
        var script = try tmp.dir.createFile(
            io_mod.getIo(),
            "workspace/grace-script.sh",
            .{ .truncate = true },
        );
        defer script.close(io_mod.getIo());
        try script.writeStreamingAll(
            io_mod.getIo(),
            "#!/bin/sh\n" ++
                "trap 'sleep 3; exit 130' TERM\n" ++
                "printf 'GRACE-READY\\n'\n" ++
                "while :; do sleep 1; done\n",
        );
        try script.setPermissions(
            io_mod.getIo(),
            std.Io.File.Permissions.fromMode(0o700),
        );
    }

    var cancel = std.atomic.Value(bool).init(false);
    var trigger = CancelAfterOutput{
        .flag = &cancel,
        .needle = "GRACE-READY",
    };
    const started_ms = io_mod.milliTimestamp();
    const result = try executeCommand(.{
        .max_command_output_bytes = 4096,
        .cancel_flag = &cancel,
        .output_chunk_ctx = @ptrCast(&trigger),
        .on_output_chunk = CancelAfterOutput.onChunk,
    }, alloc, "./grace-script.sh", workspace);
    defer alloc.free(result.output);

    try std.testing.expect(trigger.seen);
    try std.testing.expect(result.cancelled);
    try std.testing.expect(io_mod.milliTimestamp() - started_ms >= 500);
}

test "cap-crossing cancellation returns a synchronized bounded result" {
    if (builtin.target.os.tag == .windows or builtin.target.os.tag == .wasi) return;

    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    try tmp.dir.createDirPath(io_mod.getIo(), "artifacts");
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);
    const artifact_dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "artifacts");
    defer alloc.free(artifact_dir);

    var cancel = std.atomic.Value(bool).init(false);
    var trigger = CancelAfterOutput{
        .flag = &cancel,
        .needle = "CANCEL-READY",
    };
    const expected = "HEAD-1234567890-TAIL\nCANCEL-READY\n";
    const result = try executeCommand(.{
        .max_command_output_bytes = 16,
        .cancel_flag = &cancel,
        .output_chunk_ctx = @ptrCast(&trigger),
        .on_output_chunk = CancelAfterOutput.onChunk,
        .command_artifact_dir = artifact_dir,
    }, alloc, "trap 'exit 0' TERM; printf 'HEAD-1234567890-TAIL\\nCANCEL-READY\\n'; while :; do :; done", workspace);
    defer alloc.free(result.output);

    try std.testing.expect(trigger.seen);
    try std.testing.expect(result.cancelled);
    const foreground = result.command_result.?;
    try std.testing.expect(foreground.truncated);
    try std.testing.expectEqual(expected.len, foreground.stdout_bytes);
    try std.testing.expectEqual(@as(usize, 0), foreground.stderr_bytes);
    try std.testing.expect(std.mem.find(u8, result.output, "truncated=true\n") != null);
    try std.testing.expect(std.mem.find(u8, result.output, "bytes truncated") != null);

    const output_path = foreground.output_file orelse return error.TestExpectedEqual;
    const artifact = try readAbsoluteFile(alloc, output_path, 256);
    defer alloc.free(artifact);
    try std.testing.expectEqualStrings(expected, artifact);
}

test "cancelled managed command confirms an indeterminate artifact target" {
    if (builtin.target.os.tag == .windows or builtin.target.os.tag == .wasi) return;

    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    try tmp.dir.createDir(
        io_mod.getIo(),
        "session",
        std.Io.File.Permissions.fromMode(0o700),
    );
    const workspace = try io_mod.dirRealpathAlloc(
        alloc,
        tmp.dir,
        "workspace",
    );
    defer alloc.free(workspace);
    const session_path = try io_mod.dirRealpathAlloc(
        alloc,
        tmp.dir,
        "session",
    );
    defer alloc.free(session_path);
    var session_dir = try tmp.dir.openDir(
        io_mod.getIo(),
        "session",
        .{
            .iterate = true,
            .follow_symlinks = false,
        },
    );
    defer session_dir.close(io_mod.getIo());
    var sync_state = FailFirstCommandArtifactSync{};
    var capability = try session_child_store.SessionChildCapability.initForTesting(
        alloc,
        session_dir,
        session_path,
        .writable,
        .{
            .replace_ops = .{
                .ctx = &sync_state,
                .sync_dir = FailFirstCommandArtifactSync.syncDir,
            },
        },
    );
    defer capability.deinit();

    var cancel = std.atomic.Value(bool).init(false);
    var trigger = CancelAfterOutput{
        .flag = &cancel,
        .needle = "CANCEL-READY",
    };
    const result = try executeCommand(.{
        .max_command_output_bytes = 8,
        .cancel_flag = &cancel,
        .output_chunk_ctx = @ptrCast(&trigger),
        .on_output_chunk = CancelAfterOutput.onChunk,
        .command_artifact_capability = &capability,
    }, alloc, "trap 'printf \"TERM-TAIL\\n\"; exit 0' TERM; printf 'CANCEL-READY\\n'; while :; do :; done", workspace);
    defer alloc.free(result.output);

    try std.testing.expect(trigger.seen);
    try std.testing.expect(result.cancelled);
    const foreground = result.command_result.?;
    const output_path = foreground.output_file orelse
        return error.TestExpectedEqual;
    const output_handle = std.Io.Dir.path.basename(output_path);
    try std.testing.expect(!capability.hasIndeterminateEntry(
        .command_artifacts,
        output_handle,
    ));
    const output = try readAbsoluteFile(alloc, output_path, 128);
    defer alloc.free(output);
    try std.testing.expect(std.mem.startsWith(
        u8,
        output,
        "CANCEL-READY\n",
    ));
    try std.testing.expect(std.mem.find(
        u8,
        output,
        "TERM-TAIL\n",
    ) != null);
    var digest: [std.crypto.hash.sha2.Sha256.digest_length]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(output, &digest, .{});
    try std.testing.expect(artifact_digest.handleMatchesContentDigest(
        output_handle,
        command_artifact_log_suffix,
        digest,
    ));
    var entries = try capability.iterate(alloc, .command_artifacts);
    defer entries.deinit();
    try std.testing.expectEqual(@as(usize, 3), entries.names.len);
    try std.testing.expectEqual(@as(usize, 2), sync_state.calls);
}

test "below-cap cancellation retains complete artifact and non-truncated metadata" {
    if (builtin.target.os.tag == .windows or builtin.target.os.tag == .wasi) return;

    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    try tmp.dir.createDirPath(io_mod.getIo(), "artifacts");
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);
    const artifact_dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "artifacts");
    defer alloc.free(artifact_dir);

    var cancel = std.atomic.Value(bool).init(false);
    var trigger = CancelAfterOutput{
        .flag = &cancel,
        .needle = "BELOW-CAP-READY",
    };
    const ready = "BELOW-CAP-READY-12345678901234567890123456789012345678901234567890\n";
    const term_tail = "TERM-TAIL-ONLY\n";
    const expected = ready ++ term_tail;
    const cap = 128;
    try std.testing.expect(expected.len > streamPreviewLimit(cap));
    try std.testing.expect(expected.len <= cap);

    const result = try executeCommand(.{
        .max_command_output_bytes = cap,
        .cancel_flag = &cancel,
        .output_chunk_ctx = @ptrCast(&trigger),
        .on_output_chunk = CancelAfterOutput.onChunk,
        .command_artifact_dir = artifact_dir,
    }, alloc, "trap 'printf \"TERM-TAIL-ONLY\\n\"; exit 0' TERM; printf 'BELOW-CAP-READY-12345678901234567890123456789012345678901234567890\\n'; while :; do :; done", workspace);
    defer alloc.free(result.output);

    try std.testing.expect(trigger.seen);
    try std.testing.expect(result.cancelled);
    try std.testing.expect(std.mem.find(u8, result.output, "bytes truncated") == null);
    try std.testing.expect(std.mem.find(u8, result.output, "truncated=false\n") != null);

    const foreground = result.command_result.?;
    try std.testing.expect(!foreground.truncated);
    try std.testing.expectEqual(expected.len, foreground.stdout_bytes);
    try std.testing.expectEqual(@as(usize, 0), foreground.stderr_bytes);
    const output_path = foreground.output_file orelse return error.TestExpectedEqual;
    const artifact = try readAbsoluteFile(alloc, output_path, 256);
    defer alloc.free(artifact);
    try std.testing.expectEqualStrings(expected, artifact);
}

test "zero-output cancellation remains a bare error" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(workspace);
    const ready_path = try std.Io.Dir.path.join(alloc, &.{ workspace, "zero-output-ready" });
    defer alloc.free(ready_path);
    const quoted_ready = try shellQuote(alloc, ready_path);
    defer alloc.free(quoted_ready);
    // The sleep outlasts the guard timeout, so only the cancel ends the
    // command, however late the watcher sees the marker.
    const command = try alloc.print(
        ": > {s}; exec sleep 120",
        .{quoted_ready},
    );
    defer alloc.free(command);

    var cancel = std.atomic.Value(bool).init(false);
    var ready_seen = std.atomic.Value(bool).init(false);
    const Watcher = struct {
        fn run(
            path: []const u8,
            flag: *std.atomic.Value(bool),
            seen: *std.atomic.Value(bool),
        ) void {
            const started_ms = io_mod.milliTimestamp();
            while (io_mod.milliTimestamp() - started_ms < marker_wait_ms) {
                if (absoluteFileExists(path)) {
                    seen.store(true, .seq_cst);
                    break;
                }
                io_mod.sleep(10 * std.time.ns_per_ms);
            }
            flag.store(true, .seq_cst);
        }
    };
    const thread = try std.Thread.spawn(
        .{},
        Watcher.run,
        .{ ready_path, &cancel, &ready_seen },
    );
    defer thread.join();

    try std.testing.expectError(error.Cancelled, executeCommand(.{
        .max_command_output_bytes = 1024,
        .cancel_flag = &cancel,
        .timeout_ms = command_guard_timeout_ms,
    }, alloc, command, workspace));
    try std.testing.expect(ready_seen.load(.seq_cst));
}

test "artifact write failure after cancellation remains a bare error" {
    if (builtin.target.os.tag == .windows or builtin.target.os.tag == .wasi) return;

    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(workspace);
    const ready_path = try std.Io.Dir.path.join(alloc, &.{ workspace, "cancel-ready" });
    defer alloc.free(ready_path);
    const quoted_ready = try shellQuote(alloc, ready_path);
    defer alloc.free(quoted_ready);
    const script = try alloc.print(
        "trap 'printf \"CANCEL-TAIL\\n\"; exit 0' TERM; : > {s}; while :; do :; done",
        .{quoted_ready},
    );
    defer alloc.free(script);
    const argv = [_][]const u8{ "/bin/sh", "-c", script };
    var child = try std.process.spawn(io_mod.getIo(), .{
        .argv = &argv,
        .stdin = .ignore,
        .stdout = .pipe,
        .stderr = .pipe,
        .cwd = .{ .path = workspace },
        .pgid = 0,
    });
    defer cleanupChild(&child);

    var cancel = std.atomic.Value(bool).init(false);
    const cfg = Config{
        .max_command_output_bytes = 1024,
        .cancel_flag = &cancel,
    };
    var output = OutputCollector.init(alloc, cfg);
    defer output.deinit();
    output.artifact = .{
        .output_file = "/dev/null",
        .stdout_file = "/dev/null",
        .stderr_file = "/dev/null",
        .output = .{ .external = try std.Io.Dir.openFileAbsolute(io_mod.getIo(), "/dev/null", .{}) },
        .stdout = .{ .external = try std.Io.Dir.openFileAbsolute(io_mod.getIo(), "/dev/null", .{}) },
        .stderr = .{ .external = try std.Io.Dir.openFileAbsolute(io_mod.getIo(), "/dev/null", .{}) },
    };

    const Watcher = struct {
        fn run(path: []const u8, flag: *std.atomic.Value(bool), seen: *std.atomic.Value(bool)) void {
            const started_ms = io_mod.milliTimestamp();
            while (io_mod.milliTimestamp() - started_ms < marker_wait_ms) {
                if (absoluteFileExists(path)) {
                    seen.store(true, .seq_cst);
                    break;
                }
                io_mod.sleep(10 * std.time.ns_per_ms);
            }
            flag.store(true, .seq_cst);
        }
    };
    var ready_seen = std.atomic.Value(bool).init(false);
    const watcher = try std.Thread.spawn(.{}, Watcher.run, .{ ready_path, &cancel, &ready_seen });
    defer watcher.join();

    const process_group_id = child.id;
    var observer = try ProcessObserver.init(&child);
    defer observer.deinit();
    try observer.start();
    defer observer.abort(process_group_id);
    var leader_status: ?command_contract.CommandStatus = null;
    try std.testing.expectError(error.Cancelled, collectOutputForProcess(
        alloc,
        &observer,
        &output,
        cfg,
        null,
        process_group_id,
        .foreground_supervisor,
        &leader_status,
    ));
    try std.testing.expect(ready_seen.load(.seq_cst));
}

test "timeout source is distinct from cancellation" {
    try std.testing.expectError(error.TimeoutExpired, executeCommand(.{
        .max_command_output_bytes = 1024,
        .timeout_ms = 120,
    }, std.testing.allocator, "sleep 5", "/tmp"));
}

test "foreground force cleanup preserves the supervisor" {
    const mask = foregroundSupervisorSignalMask();
    try std.testing.expect(std.posix.sigismember(&mask, std.posix.SIG.TERM));
    try std.testing.expect(std.posix.sigismember(&mask, foreground_session_force_signal));

    try std.testing.expectEqual(
        ForegroundSessionTerminationRequest.force,
        mergeForegroundSessionTerminationRequest(.graceful, foreground_session_force_signal),
    );
    try std.testing.expectEqual(
        ForegroundSessionTerminationRequest.force,
        mergeForegroundSessionTerminationRequest(.force, std.posix.SIG.TERM),
    );

    const timeout = terminationSignalPlan(.foreground_supervisor, .force);
    try std.testing.expect(timeout.scope == .supervisor);
    try std.testing.expectEqual(foreground_session_force_signal, timeout.signal);

    const cancellation = terminationSignalPlan(.foreground_supervisor, .cooperative);
    try std.testing.expect(cancellation.scope == .process_group);
    try std.testing.expectEqual(std.posix.SIG.TERM, cancellation.signal);
}

test "foreground force request dominates graceful termination" {
    try std.testing.expectEqual(
        ForegroundTerminationAction.none,
        decideForegroundTerminationAction(.none, null, false, 1000, foreground_target_termination_grace_ms),
    );
    try std.testing.expectEqual(
        ForegroundTerminationAction.begin_graceful,
        decideForegroundTerminationAction(.graceful, null, false, 1000, foreground_target_termination_grace_ms),
    );
    try std.testing.expectEqual(
        ForegroundTerminationAction.none,
        decideForegroundTerminationAction(.graceful, 1000, false, 1699, foreground_target_termination_grace_ms),
    );
    try std.testing.expectEqual(
        ForegroundTerminationAction.force,
        decideForegroundTerminationAction(.graceful, 1000, false, 1700, foreground_target_termination_grace_ms),
    );
    try std.testing.expectEqual(
        ForegroundTerminationAction.force,
        decideForegroundTerminationAction(.force, 1000, false, 1001, foreground_target_termination_grace_ms),
    );
    try std.testing.expectEqual(
        ForegroundTerminationAction.none,
        decideForegroundTerminationAction(.force, 1000, true, 2000, foreground_target_termination_grace_ms),
    );

    try std.testing.expectEqual(
        ForegroundSessionTerminationRequest.none,
        foregroundRequestAtDeadline(.none, true, 1700, 1699, .force),
    );
    try std.testing.expectEqual(
        ForegroundSessionTerminationRequest.force,
        foregroundRequestAtDeadline(.none, true, 1700, 1700, .force),
    );
    try std.testing.expectEqual(
        ForegroundSessionTerminationRequest.graceful,
        foregroundRequestAtDeadline(.graceful, true, 1700, 2000, .force),
    );
    try std.testing.expectEqual(
        ForegroundSessionTerminationRequest.force,
        foregroundRequestAtDeadline(.none, false, null, 1000, .force),
    );
    try std.testing.expectEqual(
        ForegroundSessionTerminationRequest.force,
        foregroundRequestAtDeadline(.graceful, false, 1700, 1000, .force),
    );
}

test "termination result follows the delivered signal source" {
    try std.testing.expectEqual(
        TerminationSource.natural,
        reconcileForegroundTerminationSource(.natural, 1700, 1699),
    );
    try std.testing.expectEqual(
        TerminationSource.timed_out,
        reconcileForegroundTerminationSource(.natural, 1700, 2000),
    );
    try std.testing.expectEqual(
        TerminationSource.cancelled,
        reconcileForegroundTerminationSource(.cancelled, 1700, 2000),
    );
}

test "foreground session control carries an optional termination grace" {
    const plain = try parseForegroundSessionControl("1000");
    try std.testing.expectEqual(@as(?i64, 1000), plain.deadline_ms);
    try std.testing.expectEqual(foreground_target_termination_grace_ms, plain.termination_grace_ms);

    const none = try parseForegroundSessionControl("none");
    try std.testing.expectEqual(@as(?i64, null), none.deadline_ms);
    try std.testing.expectEqual(foreground_target_termination_grace_ms, none.termination_grace_ms);

    const graced = try parseForegroundSessionControl("1000:2500");
    try std.testing.expectEqual(@as(?i64, 1000), graced.deadline_ms);
    try std.testing.expectEqual(@as(i64, 2500), graced.termination_grace_ms);

    const none_graced = try parseForegroundSessionControl("none:1500");
    try std.testing.expectEqual(@as(?i64, null), none_graced.deadline_ms);
    try std.testing.expectEqual(@as(i64, 1500), none_graced.termination_grace_ms);

    for ([_][]const u8{ "", "x", "none:", "1000:", "none:abc", "1000:0", "1000:-5" }) |bad| {
        try std.testing.expectError(
            error.InvalidForegroundSessionInvocation,
            parseForegroundSessionControl(bad),
        );
    }
}

test "foreground session control writes the form the supervisor reads" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try std.testing.expectEqualStrings("none", try formatForegroundSessionControl(arena, null, null, .force));
    try std.testing.expectEqualStrings("1000", try formatForegroundSessionControl(arena, 1000, null, .force));
    try std.testing.expectEqualStrings("1000:2500", try formatForegroundSessionControl(arena, 1000, 2500, .force));
    try std.testing.expectEqualStrings("none:1500", try formatForegroundSessionControl(arena, null, 1500, .force));
    try std.testing.expectError(
        error.InvalidTerminationGrace,
        formatForegroundSessionControl(arena, 1000, 0, .force),
    );
}

test "foreground termination honors a custom stop grace" {
    // With a 1500 ms grace, SIGKILL moves from 1700 ms to 2500 ms after SIGTERM.
    try std.testing.expectEqual(
        ForegroundTerminationAction.none,
        decideForegroundTerminationAction(.graceful, 1000, false, 2499, 1500),
    );
    try std.testing.expectEqual(
        ForegroundTerminationAction.force,
        decideForegroundTerminationAction(.graceful, 1000, false, 2500, 1500),
    );
    try std.testing.expectEqual(
        ForegroundTerminationAction.begin_graceful,
        decideForegroundTerminationAction(.graceful, null, false, 1000, 1500),
    );
}

test "a null termination grace keeps the 700 ms supervisor and 800 ms parent graces" {
    const default_config: Config = .{ .max_command_output_bytes = 1 };
    try std.testing.expectEqual(@as(i64, 800), parentTerminationEscalationMs(default_config));

    const plain = try parseForegroundSessionControl("1000");
    try std.testing.expectEqual(@as(i64, 700), plain.termination_grace_ms);
    try std.testing.expectEqual(
        ForegroundTerminationAction.none,
        decideForegroundTerminationAction(.graceful, 1000, false, 1699, plain.termination_grace_ms),
    );
    try std.testing.expectEqual(
        ForegroundTerminationAction.force,
        decideForegroundTerminationAction(.graceful, 1000, false, 1700, plain.termination_grace_ms),
    );

    const custom: Config = .{ .max_command_output_bytes = 1, .termination_grace_ms = 1500 };
    try std.testing.expectEqual(@as(i64, 1600), parentTerminationEscalationMs(custom));
}

test "forced termination settlement expires only after its deadline" {
    try std.testing.expect(!termination_settle_expired(null, true, 10_000));
    try std.testing.expect(!termination_settle_expired(5_000, false, 10_000));
    try std.testing.expect(!termination_settle_expired(5_000, true, 9_999));
    try std.testing.expect(termination_settle_expired(5_000, true, 10_000));
}

test "nonterminal child terms remain indeterminate" {
    try std.testing.expectEqual(
        command_contract.CommandStatus.indeterminate,
        commandStatusFromTerm(.{ .unknown = 0 }),
    );
    try std.testing.expectEqual(
        command_contract.CommandStatus.indeterminate,
        commandStatusFromTerm(.{ .stopped = std.posix.SIG.STOP }),
    );
}

test "pending termination source makes supervisor fallback timeout dominant" {
    const deadline_ms: i64 = 1000;
    const fallback_deadline_ms = deadline_ms + foreground_supervisor_handoff_ms;

    try std.testing.expectEqual(
        TerminationSource.natural,
        pending_termination_source(.foreground_supervisor, false, deadline_ms, 999),
    );
    try std.testing.expectEqual(
        TerminationSource.cancelled,
        pending_termination_source(.foreground_supervisor, true, deadline_ms, 1000),
    );
    try std.testing.expectEqual(
        TerminationSource.timed_out,
        pending_termination_source(.foreground_supervisor, false, deadline_ms, 1000),
    );
    try std.testing.expectEqual(
        TerminationSource.timed_out,
        pending_termination_source(.foreground_supervisor, true, deadline_ms, fallback_deadline_ms),
    );
}

test "timeout prevents captured user shell from evaluating trailing statements" {
    if (builtin.target.os.tag == .windows or builtin.target.os.tag == .wasi) return;
    std.Io.Dir.accessAbsolute(io_mod.getIo(), "/bin/zsh", .{}) catch
        return error.SkipZigTest;
    // The timeout can expire while the process owner is still capturing the
    // user's zsh. Resetting the owner on the way out joins that capture, so
    // the capture never outlives this test or its allocator.
    shell_snapshot.resetProcessOwnerForTest(shell_snapshot.real_capture_fn);
    defer shell_snapshot.resetProcessOwnerForTest(shell_snapshot.real_capture_fn);

    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);
    const effect_path = try std.Io.Dir.path.join(alloc, &.{ workspace, "post-timeout-effect.txt" });
    defer alloc.free(effect_path);
    const quoted_effect = try shellQuote(alloc, effect_path);
    defer alloc.free(quoted_effect);
    var capture = StreamCapture{ .alloc = alloc };
    defer capture.deinit();
    const command = try alloc.print(
        "sleep 2; printf 'SHOULD-NOT-RUN\\n'; printf 'SHOULD-NOT-RUN' > {s}",
        .{quoted_effect},
    );
    defer alloc.free(command);

    try std.testing.expectError(error.TimeoutExpired, executeCommandInEnvironment(.{
        .max_command_output_bytes = 1024,
        .output_chunk_ctx = @ptrCast(&capture),
        .on_output_chunk = StreamCapture.onChunk,
        .timeout_ms = 120,
    }, alloc, command, workspace, .{ .user = "/bin/zsh" }));
    try std.testing.expect(!capture.contains(.stdout, "SHOULD-NOT-RUN\n"));
    try std.testing.expect(!absoluteFileExists(effect_path));
}

test "child commands inherit the test runner environment" {
    // A test fixture that installs its own environment resets it on teardown.
    // One that leaves even an empty map behind gives the child processes of
    // every later test no environment, so a login shell whose startup files
    // read `$HOME` fails.
    var expected = try std.process.Environ.createMap(std.testing.environ, std.testing.allocator);
    defer expected.deinit();
    const home = expected.get("HOME") orelse return error.SkipZigTest;
    var inherited = try io_mod.cloneEnvironMap(std.testing.allocator);
    defer inherited.deinit();
    try std.testing.expectEqualStrings(home, inherited.get("HOME") orelse "");
}

test "timeout remains dominant when its output callback fails" {
    var trigger = FailOutput{};
    try std.testing.expectError(
        error.TestOutputCallbackFailure,
        FailOutput.onChunk(@ptrCast(&trigger), null, .stdout, "TIMEOUT-FAIL"),
    );
    try std.testing.expect(trigger.seen);
    try std.testing.expect(
        mapTerminationError(
            .timed_out,
            null,
            "output collection",
            error.TestOutputCallbackFailure,
        ) == error.TimeoutExpired,
    );
}

test "timeout terminates foreground process group descendants" {
    if (builtin.target.os.tag == .windows or builtin.target.os.tag == .wasi) return;

    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);
    const ready_path = try std.Io.Dir.path.join(alloc, &.{ workspace, "timeout-ready.txt" });
    defer alloc.free(ready_path);
    const quoted_ready = try shellQuote(alloc, ready_path);
    defer alloc.free(quoted_ready);
    const command = try alloc.print(
        "sleep 30 & child=$!; printf '%s' \"$child\" > {s}; wait",
        .{quoted_ready},
    );
    defer alloc.free(command);

    const Reported = struct {
        /// The child's pid, or null when the shell wrote none before the
        /// timeout stopped it.
        fn pid(path: []const u8) !?std.posix.pid_t {
            const text = readAbsoluteFile(std.testing.allocator, path, 64) catch |err| switch (err) {
                error.FileNotFound => return null,
                else => return err,
            };
            defer std.testing.allocator.free(text);
            if (text.len == 0) return null;
            return try testing_pid.parse(text);
        }
    };
    // A run that its timeout stopped before the shell started the child
    // checks nothing (`testing_timeout`).
    const Run = struct {
        command: []const u8,
        workspace: []const u8,
        ready_path: []const u8,
        pid: ?std.posix.pid_t = null,

        fn attempt(self: *@This(), timeout_ms: usize) !bool {
            try std.testing.expectError(error.TimeoutExpired, executeCommand(.{
                .max_command_output_bytes = 1024,
                .timeout_ms = timeout_ms,
            }, std.testing.allocator, self.command, self.workspace));
            self.pid = try Reported.pid(self.ready_path);
            return self.pid != null;
        }
    };
    var run: Run = .{ .command = command, .workspace = workspace, .ready_path = ready_path };
    _ = try testing_timeout.doubleUntilStarted(2000, marker_wait_ms, &run, Run.attempt);
    const pid = run.pid.?;
    _ = testing_pid.check(pid) catch return error.TestUnexpectedResult;
    // Best-effort test cleanup if the process survived past the wait.
    errdefer std.posix.kill(pid, std.posix.SIG.KILL) catch {};
    try expectProcessGoneWithinForTest(pid, 1000);
}

test "a command that stops a daemon it started sees the daemon gone" {
    if (builtin.target.os.tag == .windows or builtin.target.os.tag == .wasi) return;

    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(workspace);
    // The inner shell exits at once, so the daemon is an orphan, and on Linux
    // the supervisor adopts it. A killed process answers `kill -0` until its
    // parent reaps it, so the wait ends only if the supervisor reaps what it
    // adopts. The command names its file relative to `workspace`.
    const command =
        "sh -c 'sleep 30 </dev/null >/dev/null 2>&1 & echo $! > daemon.pid'; " ++
        "pid=$(cat daemon.pid); kill \"$pid\"; " ++
        "while kill -0 \"$pid\" 2>/dev/null; do sleep 0.01; done; echo stopped";

    const result = try executeCommand(.{
        .max_command_output_bytes = 1024,
        .timeout_ms = command_guard_timeout_ms,
    }, alloc, command, workspace);
    defer alloc.free(result.output);

    try std.testing.expectEqual(@as(?i64, 0), result.command_result.?.exit_code);
    try std.testing.expect(std.mem.find(u8, result.output, "stopped") != null);
}

test "a command's exit code stays its own while the supervisor reaps orphans that exit with it" {
    if (builtin.target.os.tag == .windows or builtin.target.os.tag == .wasi) return;

    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(workspace);
    // Each orphan exits with 3 as the command exits with 7, so the supervisor
    // reaps orphans while its wait for the command runs. Only the command's
    // own wait may take the command's exit status.
    const command =
        "i=0; while [ \"$i\" -lt 16 ]; do sh -c '(sleep 0.05; exit 3) &'; i=$((i+1)); done; " ++
        "sleep 0.05; exit 7";

    for (0..8) |_| {
        const result = try executeCommand(.{
            .max_command_output_bytes = 1024,
            .timeout_ms = command_guard_timeout_ms,
        }, alloc, command, workspace);
        defer alloc.free(result.output);
        try std.testing.expectEqual(@as(?i64, 7), result.command_result.?.exit_code);
    }
}

test "timeout terminates redirected descendant after setsid" {
    if (builtin.target.os.tag == .windows or builtin.target.os.tag == .wasi) return;

    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(workspace);
    // The command runs in `workspace` and names its files relative to it, so a quote
    // or a space in the checkout path cannot break the command text.
    const pid_name = "escaped-timeout.pid";
    const pid_path = try std.Io.Dir.path.join(alloc, &.{ workspace, pid_name });
    defer alloc.free(pid_path);
    const command = try alloc.print(
        "python3 -c 'import os,time\n" ++
            "pid=os.fork()\n" ++
            "if pid == 0:\n" ++
            " os.setsid()\n" ++
            " null=os.open(\"/dev/null\",os.O_RDWR)\n" ++
            " os.dup2(null,0); os.dup2(null,1); os.dup2(null,2)\n" ++
            " open(\"{s}\",\"w\").write(str(os.getpid()))\n" ++
            " time.sleep(30)\n" ++
            "else:\n" ++
            " while True: time.sleep(1)'",
        .{pid_name},
    );
    defer alloc.free(command);

    try expectProcessGone(try timedOutDescendantPidForTest(command, workspace, pid_path));
}

test "timeout terminates double-forked descendant after setsid" {
    if (builtin.target.os.tag == .windows or builtin.target.os.tag == .wasi) return;

    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(workspace);
    const pid_name = "double-fork-timeout.pid";
    const pid_path = try std.Io.Dir.path.join(alloc, &.{ workspace, pid_name });
    defer alloc.free(pid_path);
    const command = try alloc.print(
        "python3 -c 'import os,time\n" ++
            "pid=os.fork()\n" ++
            "if pid == 0:\n" ++
            " os.setsid()\n" ++
            " grandchild=os.fork()\n" ++
            " if grandchild > 0: os._exit(0)\n" ++
            " null=os.open(\"/dev/null\",os.O_RDWR)\n" ++
            " os.dup2(null,0); os.dup2(null,1); os.dup2(null,2)\n" ++
            " open(\"{s}\",\"w\").write(str(os.getpid()))\n" ++
            " time.sleep(30)\n" ++
            "else:\n" ++
            " while True: time.sleep(1)'",
        .{pid_name},
    );
    defer alloc.free(command);

    try expectProcessGone(try timedOutDescendantPidForTest(command, workspace, pid_path));
}

test "timeout terminates environment-sanitized double-fork descendants" {
    if (builtin.target.os.tag != .macos) return error.SkipZigTest;

    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(workspace);
    const pid_name = "env-clear-timeout.pids";
    const pid_path = try std.Io.Dir.path.join(alloc, &.{ workspace, pid_name });
    defer alloc.free(pid_path);
    const command = try alloc.print(
        "/usr/bin/env -i PATH=/usr/bin:/bin /usr/bin/python3 -c 'import os,time\n" ++
            "for index in range(16):\n" ++
            " pid=os.fork()\n" ++
            " if pid == 0:\n" ++
            "  os.setsid()\n" ++
            "  grandchild=os.fork()\n" ++
            "  if grandchild > 0: os._exit(0)\n" ++
            "  with open(\"{s}\",\"a\") as output: output.write(str(os.getpid())+\"\\n\")\n" ++
            "  null=os.open(\"/dev/null\",os.O_RDWR)\n" ++
            "  os.dup2(null,0); os.dup2(null,1); os.dup2(null,2)\n" ++
            "  time.sleep(30)\n" ++
            "while True: time.sleep(1)'",
        .{pid_name},
    );
    defer alloc.free(command);

    // A run that its timeout stopped before every descendant wrote its whole
    // line checks nothing (`testing_timeout`).
    const Run = struct {
        command: []const u8,
        workspace: []const u8,
        pid_path: []const u8,

        fn attempt(self: *@This(), timeout_ms: usize) !bool {
            try deleteAbsoluteFileForTest(self.pid_path);
            try std.testing.expectError(error.TimeoutExpired, executeCommand(.{
                .max_command_output_bytes = 1024,
                .timeout_ms = timeout_ms,
            }, std.testing.allocator, self.command, self.workspace));
            const text = readAbsoluteFile(std.testing.allocator, self.pid_path, 4096) catch |err| switch (err) {
                error.FileNotFound => return false,
                else => return err,
            };
            defer std.testing.allocator.free(text);
            return std.mem.count(u8, text, "\n") == 16;
        }
    };
    var run: Run = .{ .command = command, .workspace = workspace, .pid_path = pid_path };
    _ = try testing_timeout.doubleUntilStarted(2000, marker_wait_ms, &run, Run.attempt);
    const pid_text = try readAbsoluteFile(alloc, pid_path, 4096);
    defer alloc.free(pid_text);
    var pids: std.ArrayList(std.posix.pid_t) = .empty;
    defer pids.deinit(alloc);
    var lines = std.mem.tokenizeAny(u8, pid_text, " \t\r\n");
    while (lines.next()) |line| {
        const pid = try testing_pid.parse(line);
        try pids.append(alloc, pid);
    }
    // Pids before `gone` are confirmed exited, so the cleanup signals only the rest.
    var gone: usize = 0;
    defer for (pids.items[gone..]) |pid| {
        std.posix.kill(pid, std.posix.SIG.KILL) catch {};
    };
    try std.testing.expectEqual(@as(usize, 16), pids.items.len);
    for (pids.items) |pid| {
        try expectProcessGone(pid);
        gone += 1;
    }
}

/// Runs `command`, whose descendant writes its pid to `pid_path` and then
/// sleeps 30 s, until its timeout stops it after the descendant wrote its
/// whole pid, and returns that pid. A run that its timeout stopped before
/// then checks nothing (`testing_timeout`).
fn timedOutDescendantPidForTest(command: []const u8, workspace: []const u8, pid_path: []const u8) !std.posix.pid_t {
    const Run = struct {
        command: []const u8,
        workspace: []const u8,
        pid_path: []const u8,
        pid: ?std.posix.pid_t = null,

        fn attempt(self: *@This(), timeout_ms: usize) !bool {
            try deleteAbsoluteFileForTest(self.pid_path);
            try std.testing.expectError(error.TimeoutExpired, executeCommand(.{
                .max_command_output_bytes = 1024,
                .timeout_ms = timeout_ms,
            }, std.testing.allocator, self.command, self.workspace));
            const text = readAbsoluteFile(std.testing.allocator, self.pid_path, 64) catch |err| switch (err) {
                error.FileNotFound => return false,
                else => return err,
            };
            defer std.testing.allocator.free(text);
            const digits = std.mem.trim(u8, text, " \t\r\n");
            if (digits.len == 0) return false;
            self.pid = try testing_pid.parse(digits);
            return true;
        }
    };
    var run: Run = .{ .command = command, .workspace = workspace, .pid_path = pid_path };
    _ = try testing_timeout.doubleUntilStarted(2000, marker_wait_ms, &run, Run.attempt);
    return run.pid.?;
}

/// Deletes `path`, a file a test's command writes, if it is there.
fn deleteAbsoluteFileForTest(path: []const u8) !void {
    std.Io.Dir.deleteFileAbsolute(io_mod.getIo(), path) catch |err| switch (err) {
        error.FileNotFound => {},
        else => return err,
    };
}

fn expectProcessGone(pid: std.posix.pid_t) !void {
    _ = testing_pid.check(pid) catch return error.TestUnexpectedResult;
    const started_ms = io_mod.milliTimestamp();
    while (true) {
        if (!try process_tree.processIsAlive(std.testing.allocator, pid)) return;
        if (io_mod.milliTimestamp() - started_ms > 1000) {
            std.posix.kill(pid, std.posix.SIG.KILL) catch {};
            return error.TestUnexpectedResult;
        }
        io_mod.sleep(10 * std.time.ns_per_ms);
    }
}

test "natural command completion terminates background child inheriting pipes" {
    if (builtin.target.os.tag == .windows or builtin.target.os.tag == .wasi) return;

    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(workspace);
    const pid_path = try std.Io.Dir.path.join(alloc, &.{ workspace, "inherited-child.pid" });
    defer alloc.free(pid_path);
    const quoted_pid_path = try shellQuote(alloc, pid_path);
    defer alloc.free(quoted_pid_path);
    const command = try alloc.print(
        "sleep 30 & child=$!; printf '%s' \"$child\" > {s}",
        .{quoted_pid_path},
    );
    defer alloc.free(command);

    const result = try executeCommand(.{
        .max_command_output_bytes = 1024,
        .timeout_ms = command_guard_timeout_ms,
    }, alloc, command, workspace);
    defer alloc.free(result.output);
    try std.testing.expectEqual(@as(?i64, 0), result.command_result.?.exit_code);

    const pid_text = try readAbsoluteFile(alloc, pid_path, 64);
    defer alloc.free(pid_text);
    const pid = try std.fmt.parseInt(
        std.posix.pid_t,
        std.mem.trim(u8, pid_text, " \t\r\n"),
        10,
    );
    try expectProcessGone(pid);
}

test "natural command completion terminates background child with redirected streams" {
    if (builtin.target.os.tag == .windows or builtin.target.os.tag == .wasi) return;

    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(workspace);
    const pid_path = try std.Io.Dir.path.join(alloc, &.{ workspace, "redirected-child.pid" });
    defer alloc.free(pid_path);
    const quoted_pid_path = try shellQuote(alloc, pid_path);
    defer alloc.free(quoted_pid_path);
    const command = try alloc.print(
        "sleep 30 >/dev/null 2>&1 & child=$!; printf '%s' \"$child\" > {s}",
        .{quoted_pid_path},
    );
    defer alloc.free(command);

    const result = try executeCommand(.{
        .max_command_output_bytes = 1024,
        .timeout_ms = command_guard_timeout_ms,
    }, alloc, command, workspace);
    defer alloc.free(result.output);
    try std.testing.expectEqual(@as(?i64, 0), result.command_result.?.exit_code);

    const pid_text = try readAbsoluteFile(alloc, pid_path, 64);
    defer alloc.free(pid_text);
    const pid = try std.fmt.parseInt(
        std.posix.pid_t,
        std.mem.trim(u8, pid_text, " \t\r\n"),
        10,
    );
    try expectProcessGone(pid);
}

test "natural command completion keeps a daemon that detached after setsid" {
    if (builtin.target.os.tag == .windows or builtin.target.os.tag == .wasi) return;

    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(workspace);
    const pid_name = "escaped-child.pid";
    const pid_path = try std.Io.Dir.path.join(alloc, &.{ workspace, pid_name });
    defer alloc.free(pid_path);
    // Natural cleanup stops the child while it is still in the command
    // session, so the parent waits for readiness after setsid and redirection.
    const command = try alloc.print(
        "python3 -c 'import os,time\n" ++
            "ready_r,ready_w=os.pipe()\n" ++
            "pid=os.fork()\n" ++
            "if pid == 0:\n" ++
            " os.close(ready_r)\n" ++
            " os.setsid()\n" ++
            " null=os.open(\"/dev/null\",os.O_RDWR)\n" ++
            " os.dup2(null,0); os.dup2(null,1); os.dup2(null,2)\n" ++
            " with open(\"{s}\",\"w\") as f: f.write(str(os.getpid()))\n" ++
            " os.write(ready_w,b\"R\"); os.close(ready_w)\n" ++
            " time.sleep(30)\n" ++
            "else:\n" ++
            " os.close(ready_w)\n" ++
            " if os.read(ready_r,1) != b\"R\": raise SystemExit(1)\n" ++
            " os.close(ready_r)'",
        .{pid_name},
    );
    defer alloc.free(command);

    const result = try executeCommand(.{
        .max_command_output_bytes = 1024,
        .timeout_ms = command_guard_timeout_ms,
    }, alloc, command, workspace);
    defer alloc.free(result.output);
    try std.testing.expectEqual(@as(?i64, 0), result.command_result.?.exit_code);

    const pids = try readPidsForTest(alloc, pid_path);
    defer alloc.free(pids);
    defer stopProcessesForTest(pids);
    try std.testing.expectEqual(@as(usize, 1), pids.len);
    try std.testing.expect(try process_tree.processIsAlive(alloc, pids[0]));
}

test "natural command completion keeps a double-forked daemon and its children" {
    if (builtin.target.os.tag == .windows or builtin.target.os.tag == .wasi) return;

    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(workspace);
    const pid_name = "daemon.pids";
    const pid_path = try std.Io.Dir.path.join(alloc, &.{ workspace, pid_name });
    defer alloc.free(pid_path);
    // The daemon keeps every inherited descriptor except the output streams,
    // like CLIs that spawn a detached background server and a browser child.
    const command = try alloc.print(
        "python3 -c 'import os,time\n" ++
            "ready_r,ready_w=os.pipe()\n" ++
            "if os.fork() == 0:\n" ++
            " os.close(ready_r)\n" ++
            " os.setsid()\n" ++
            " if os.fork() > 0: os._exit(0)\n" ++
            " null=os.open(\"/dev/null\",os.O_RDWR)\n" ++
            " os.dup2(null,0); os.dup2(null,1); os.dup2(null,2)\n" ++
            " worker=os.fork()\n" ++
            " if worker == 0:\n" ++
            "  time.sleep(30)\n" ++
            "  os._exit(0)\n" ++
            " with open(\"{s}\",\"w\") as f: f.write(str(os.getpid())+\" \"+str(worker))\n" ++
            " os.write(ready_w,b\"R\"); os.close(ready_w)\n" ++
            " time.sleep(30)\n" ++
            " os._exit(0)\n" ++
            "os.close(ready_w)\n" ++
            "if os.read(ready_r,1) != b\"R\": raise SystemExit(1)\n" ++
            "print(\"DAEMON-STARTED\")'",
        .{pid_name},
    );
    defer alloc.free(command);

    const result = try executeCommand(.{
        .max_command_output_bytes = 1024,
        .timeout_ms = command_guard_timeout_ms,
    }, alloc, command, workspace);
    defer alloc.free(result.output);
    try std.testing.expectEqual(@as(?i64, 0), result.command_result.?.exit_code);
    try std.testing.expect(std.mem.find(u8, result.output, "DAEMON-STARTED") != null);

    const pids = try readPidsForTest(alloc, pid_path);
    defer alloc.free(pids);
    defer stopProcessesForTest(pids);
    try std.testing.expectEqual(@as(usize, 2), pids.len);
    for (pids) |pid| {
        try std.testing.expect(try process_tree.processIsAlive(alloc, pid));
    }
}

test "natural command completion returns while a detached daemon keeps command output" {
    if (builtin.target.os.tag == .windows or builtin.target.os.tag == .wasi) return;

    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(workspace);
    const pid_name = "output-holder.pid";
    const pid_path = try std.Io.Dir.path.join(alloc, &.{ workspace, pid_name });
    defer alloc.free(pid_path);
    const trace_path = try std.Io.Dir.path.join(alloc, &.{ workspace, "trace.log" });
    defer alloc.free(trace_path);
    debug_trace.resetForTest();
    try debug_trace.configureForTestWithScopes(alloc, trace_path, "core");
    defer debug_trace.resetForTest();
    // The daemon keeps a duplicate of the output pipe on a high descriptor,
    // so end of file never arrives while it runs.
    const command = try alloc.print(
        "python3 -c 'import os,time\n" ++
            "ready_r,ready_w=os.pipe()\n" ++
            "if os.fork() == 0:\n" ++
            " os.close(ready_r)\n" ++
            " os.setsid()\n" ++
            " kept=os.dup(1)\n" ++
            " null=os.open(\"/dev/null\",os.O_RDWR)\n" ++
            " os.dup2(null,0); os.dup2(null,1); os.dup2(null,2)\n" ++
            " with open(\"{s}\",\"w\") as f: f.write(str(os.getpid()))\n" ++
            " os.write(ready_w,b\"R\"); os.close(ready_w)\n" ++
            " time.sleep(30)\n" ++
            " os._exit(0)\n" ++
            "os.close(ready_w)\n" ++
            "if os.read(ready_r,1) != b\"R\": raise SystemExit(1)\n" ++
            "print(\"BEFORE-EXIT\", flush=True)'",
        .{pid_name},
    );
    defer alloc.free(command);

    const started_ms = io_mod.milliTimestamp();
    const result = try executeCommand(.{
        .max_command_output_bytes = 1024,
        .timeout_ms = command_guard_timeout_ms,
    }, alloc, command, workspace);
    defer alloc.free(result.output);
    const elapsed_ms = io_mod.milliTimestamp() - started_ms;
    try std.testing.expectEqual(@as(?i64, 0), result.command_result.?.exit_code);
    try std.testing.expect(std.mem.find(u8, result.output, "BEFORE-EXIT") != null);
    try std.testing.expect(elapsed_ms >= natural_completion_wait_ms);
    // The drain ended at its wait limit, not at the deadline or when the
    // daemon ends.
    try expectDrainStopReasonForTest(alloc, trace_path, "wait_limit");

    const pids = try readPidsForTest(alloc, pid_path);
    defer alloc.free(pids);
    defer stopProcessesForTest(pids);
    try std.testing.expectEqual(@as(usize, 1), pids.len);
    try std.testing.expect(try process_tree.processIsAlive(alloc, pids[0]));
}

test "natural command completion keeps a detached daemon that hides its descriptors" {
    if (builtin.target.os.tag == .windows or builtin.target.os.tag == .wasi) return;

    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(workspace);
    const pid_name = "hidden-daemon.pid";
    const pid_path = try std.Io.Dir.path.join(alloc, &.{ workspace, pid_name });
    defer alloc.free(pid_path);
    // Like ssh-agent, the daemon turns off Linux process inspection, then it
    // closes every descriptor. Neither may decide whether it survives.
    const command = try alloc.print(
        "python3 -c 'import ctypes,os,sys,time\n" ++
            "ready_r,ready_w=os.pipe()\n" ++
            "if os.fork() == 0:\n" ++
            " os.close(ready_r)\n" ++
            " os.setsid()\n" ++
            " if sys.platform.startswith(\"linux\"): ctypes.CDLL(None).prctl(4,0,0,0,0)\n" ++
            " with open(\"{s}\",\"w\") as f: f.write(str(os.getpid()))\n" ++
            " os.write(ready_w,b\"R\")\n" ++
            " os.closerange(0,65536)\n" ++
            " time.sleep(30)\n" ++
            " os._exit(0)\n" ++
            "os.close(ready_w)\n" ++
            "if os.read(ready_r,1) != b\"R\": raise SystemExit(1)\n" ++
            "time.sleep(0.1)'",
        .{pid_name},
    );
    defer alloc.free(command);

    const result = try executeCommand(.{
        .max_command_output_bytes = 1024,
        .timeout_ms = command_guard_timeout_ms,
    }, alloc, command, workspace);
    defer alloc.free(result.output);
    try std.testing.expectEqual(@as(?i64, 0), result.command_result.?.exit_code);

    const pids = try readPidsForTest(alloc, pid_path);
    defer alloc.free(pids);
    defer stopProcessesForTest(pids);
    try std.testing.expectEqual(@as(usize, 1), pids.len);
    try std.testing.expect(try process_tree.processIsAlive(alloc, pids[0]));
}

test "natural completion drain counts every wait and cuts output only before the leftover is read" {
    const wait_limit_ns: i128 = natural_completion_wait_ms * std.time.ns_per_ms;
    var drain: NaturalDrain = .{ .completed_ms = 1_000 };
    // Leftover output reads without waiting, however slowly it is delivered.
    drain.record(4096, false, 0);
    try std.testing.expectEqual(@as(?NaturalDrain.Stop, null), drain.stop(9_000, false, null));
    try std.testing.expect(drain.cutsCommandOutput(.cancelled));
    try std.testing.expect(drain.cutsCommandOutput(.deadline));
    try std.testing.expect(!drain.cutsCommandOutput(.wait_limit));
    try std.testing.expect(!drain.cutsCommandOutput(.byte_limit));

    // Waits count even when a detached writer's output ends them.
    drain.record(16, false, wait_limit_ns - 1);
    try std.testing.expectEqual(@as(?NaturalDrain.Stop, null), drain.stop(9_000, false, null));
    drain.record(16, false, 1);
    try std.testing.expectEqual(@as(?NaturalDrain.Stop, .wait_limit), drain.stop(9_000, false, null));

    // A stream reaching end of file restarts a confirmation but proves
    // nothing about the other stream.
    drain.confirming = true;
    drain.record(0, false, 0);
    try std.testing.expect(!drain.confirming);
    try std.testing.expect(drain.cutsCommandOutput(.cancelled));

    // A read that finds nothing for a whole poll shows the command's own
    // output is done.
    drain.record(0, true, 0);
    try std.testing.expect(!drain.cutsCommandOutput(.cancelled));
    try std.testing.expect(!drain.cutsCommandOutput(.deadline));

    var busy: NaturalDrain = .{ .completed_ms = 1_000 };
    busy.record(0, false, -5);
    try std.testing.expectEqual(@as(i128, 0), busy.waited_ns);
    try std.testing.expectEqual(@as(?NaturalDrain.Stop, .cancelled), busy.stop(1_001, true, null));
    try std.testing.expectEqual(@as(?NaturalDrain.Stop, .deadline), busy.stop(1_500, false, 1_500));
    try std.testing.expectEqual(@as(?NaturalDrain.Stop, null), busy.stop(1_499, false, 1_500));
    // The live limit ends only delivery. Reading continues past it.
    const limit_ms = busy.completed_ms + natural_completion_live_ms;
    try std.testing.expectEqual(@as(?NaturalDrain.Stop, null), busy.stop(limit_ms + 1, false, null));
    try std.testing.expectEqual(limit_ms, busy.liveUntilMs(null));
    try std.testing.expectEqual(@as(i64, 1_500), busy.liveUntilMs(1_500));
    try std.testing.expectEqual(limit_ms, busy.liveUntilMs(limit_ms + 1));
    busy.record(natural_completion_drain_max_bytes, false, 0);
    try std.testing.expectEqual(@as(?NaturalDrain.Stop, .byte_limit), busy.stop(1_499, false, null));
}

const SlowOutputConsumer = struct {
    delay_ms: u64,
    lines: usize = 0,

    fn onChunk(ctx: *anyopaque, _: ?types.ToolLifecycleId, _: CommandOutputStream, bytes: []const u8) !void {
        const self: *@This() = @ptrCast(@alignCast(ctx));
        self.lines += std.mem.countScalar(u8, bytes, '\n');
        io_mod.sleep(self.delay_ms * std.time.ns_per_ms);
    }
};

test "natural completion delivers all leftover output to a slow consumer" {
    if (builtin.target.os.tag == .windows or builtin.target.os.tag == .wasi) return;

    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(workspace);
    // The command exits with its last lines still in the pipe, and delivery
    // takes 10 ms per line, so draining them takes well over one second.
    var consumer = SlowOutputConsumer{ .delay_ms = 10 };
    const result = try executeCommand(.{
        .max_command_output_bytes = 1024,
        .timeout_ms = command_guard_timeout_ms,
        .output_chunk_ctx = @ptrCast(&consumer),
        .on_output_chunk = SlowOutputConsumer.onChunk,
    }, alloc, "python3 -c 'import sys; sys.stdout.write((\"y\"*99+\"\\n\")*200)'", workspace);
    defer alloc.free(result.output);
    const command_result = result.command_result.?;
    try std.testing.expectEqual(@as(?i64, 0), command_result.exit_code);
    try std.testing.expectEqual(@as(usize, 20_000), command_result.stdout_bytes);
    try std.testing.expect(!command_result.output_incomplete);
}

test "natural command completion stops a same-session process that left the process group" {
    if (builtin.target.os.tag == .windows or builtin.target.os.tag == .wasi) return;

    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(workspace);
    const pid_name = "own-group.pid";
    const pid_path = try std.Io.Dir.path.join(alloc, &.{ workspace, pid_name });
    defer alloc.free(pid_path);
    // A process group kill cannot reach this child, so only the session
    // rule stops it. It ignores SIGHUP: the kernel's hang-up of an orphaned group could end it.
    const command = try alloc.print(
        "python3 -c 'import os,signal,time\n" ++
            "ready_r,ready_w=os.pipe()\n" ++
            "if os.fork() == 0:\n" ++
            " os.close(ready_r)\n" ++
            " signal.signal(signal.SIGHUP,signal.SIG_IGN)\n" ++
            " os.setpgid(0,0)\n" ++
            " null=os.open(\"/dev/null\",os.O_RDWR)\n" ++
            " os.dup2(null,0); os.dup2(null,1); os.dup2(null,2)\n" ++
            " with open(\"{s}\",\"w\") as f: f.write(str(os.getpid()))\n" ++
            " os.write(ready_w,b\"R\"); os.close(ready_w)\n" ++
            " time.sleep(30)\n" ++
            " os._exit(0)\n" ++
            "os.close(ready_w)\n" ++
            "if os.read(ready_r,1) != b\"R\": raise SystemExit(1)'",
        .{pid_name},
    );
    defer alloc.free(command);

    const result = try executeCommand(.{
        .max_command_output_bytes = 1024,
        .timeout_ms = command_guard_timeout_ms,
    }, alloc, command, workspace);
    defer alloc.free(result.output);
    try std.testing.expectEqual(@as(?i64, 0), result.command_result.?.exit_code);

    const pids = try readPidsForTest(alloc, pid_path);
    defer alloc.free(pids);
    var pids_alive = true;
    defer if (pids_alive) stopProcessesForTest(pids);
    try std.testing.expectEqual(@as(usize, 1), pids.len);
    try expectProcessGone(pids[0]);
    pids_alive = false;
}

test "natural completion keeps its exit when the deadline passes during the output drain" {
    if (builtin.target.os.tag == .windows or builtin.target.os.tag == .wasi) return;

    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(workspace);
    const pid_name = "drain-deadline.pid";
    const pid_path = try std.Io.Dir.path.join(alloc, &.{ workspace, pid_name });
    defer alloc.free(pid_path);
    const on_time_name = "drain-deadline.on-time";
    const on_time_path = try std.Io.Dir.path.join(alloc, &.{ workspace, on_time_name });
    defer alloc.free(on_time_path);
    const trace_path = try std.Io.Dir.path.join(alloc, &.{ workspace, "trace.log" });
    defer alloc.free(trace_path);
    // The command exits 500 ms before its deadline while a detached daemon
    // keeps the output open, so the deadline lands inside the drain, which
    // waits up to natural_completion_wait_ms. It times its exit by the wall
    // clock and writes the on-time file only when it is ready before that
    // exit time. A run with no on-time file started too slowly for its
    // deadline and checks nothing (`testing_timeout`). Its last line has no
    // newline, so only the final flush delivers it live.
    const Run = struct {
        workspace: []const u8,
        pid_path: []const u8,
        on_time_path: []const u8,
        trace_path: []const u8,

        fn attempt(self: *@This(), timeout_ms: usize) !bool {
            const run_alloc = std.testing.allocator;
            try deleteAbsoluteFileForTest(self.pid_path);
            try deleteAbsoluteFileForTest(self.on_time_path);
            try deleteAbsoluteFileForTest(self.trace_path);
            debug_trace.resetForTest();
            try debug_trace.configureForTestWithScopes(run_alloc, self.trace_path, "core");
            defer debug_trace.resetForTest();
            const started_ms = io_mod.milliTimestamp();
            const exit_at_ms = started_ms + @as(i64, @intCast(timeout_ms)) - 500;
            const command = try run_alloc.print(
                "python3 -c 'import os,sys,time\n" ++
                    "exit_at={d}/1000.0\n" ++
                    "if time.time() > exit_at: raise SystemExit(3)\n" ++
                    "ready_r,ready_w=os.pipe()\n" ++
                    "if os.fork() == 0:\n" ++
                    " os.close(ready_r)\n" ++
                    " os.setsid()\n" ++
                    " kept=os.dup(1)\n" ++
                    " null=os.open(\"/dev/null\",os.O_RDWR)\n" ++
                    " os.dup2(null,0); os.dup2(null,1); os.dup2(null,2)\n" ++
                    " with open(\"{s}\",\"w\") as f: f.write(str(os.getpid()))\n" ++
                    " os.write(ready_w,b\"R\"); os.close(ready_w)\n" ++
                    " time.sleep(30)\n" ++
                    " os._exit(0)\n" ++
                    "os.close(ready_w)\n" ++
                    "if os.read(ready_r,1) != b\"R\": raise SystemExit(1)\n" ++
                    "if time.time() > exit_at: raise SystemExit(3)\n" ++
                    "open(\"{s}\",\"w\").close()\n" ++
                    "time.sleep(max(0.0, exit_at - time.time()))\n" ++
                    "sys.stdout.write(\"FINISHED-BEFORE-DEADLINE\"); sys.stdout.flush()'",
                .{ exit_at_ms, pid_name, on_time_name },
            );
            defer run_alloc.free(command);

            var recorder = LiveOutputRecorder{};
            defer recorder.delivered.deinit(std.testing.allocator);
            const outcome = executeCommand(.{
                .max_command_output_bytes = 1024,
                .timeout_ms = timeout_ms,
                .timeout_started_ms = started_ms,
                .output_chunk_ctx = @ptrCast(&recorder),
                .on_output_chunk = LiveOutputRecorder.onChunk,
            }, run_alloc, command, self.workspace);
            defer if (outcome) |value| run_alloc.free(value.output) else |_| {};
            // A slow run can still have started the daemon.
            const pids = if (absoluteFileExists(self.pid_path)) try readPidsForTest(run_alloc, self.pid_path) else try run_alloc.alloc(std.posix.pid_t, 0);
            defer run_alloc.free(pids);
            defer stopProcessesForTest(pids);
            // A late start times out, or exits early with no on-time file.
            // Any other error is real.
            if (!absoluteFileExists(self.on_time_path)) {
                if (outcome) |_| {} else |err| if (err != error.TimeoutExpired) return err;
                return false;
            }

            const result = try outcome;
            try std.testing.expectEqual(@as(?i64, 0), result.command_result.?.exit_code);
            try std.testing.expect(
                std.mem.find(u8, result.output, "FINISHED-BEFORE-DEADLINE") != null,
            );
            // The drain ended at the deadline, not at its wait limit or when the
            // daemon ends.
            try expectDrainStopReasonForTest(run_alloc, self.trace_path, "deadline");
            try std.testing.expect(!result.command_result.?.output_incomplete);
            try std.testing.expect(std.mem.endsWith(u8, recorder.delivered.items, "FINISHED-BEFORE-DEADLINE"));
            try std.testing.expectEqual(@as(usize, 1), pids.len);
            try std.testing.expect(try process_tree.processIsAlive(run_alloc, pids[0]));
            return true;
        }
    };
    // The daemon sleeps 30 s and must outlive the longest run.
    var run: Run = .{ .workspace = workspace, .pid_path = pid_path, .on_time_path = on_time_path, .trace_path = trace_path };
    _ = try testing_timeout.doubleUntilStarted(3_000, 12_000, &run, Run.attempt);
}

test "natural completion stops waiting on a detached daemon that keeps writing" {
    if (builtin.target.os.tag == .windows or builtin.target.os.tag == .wasi) return;

    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(workspace);
    const pid_name = "chatty-daemon.pid";
    const pid_path = try std.Io.Dir.path.join(alloc, &.{ workspace, pid_name });
    defer alloc.free(pid_path);
    const trace_path = try std.Io.Dir.path.join(alloc, &.{ workspace, "trace.log" });
    defer alloc.free(trace_path);
    debug_trace.resetForTest();
    try debug_trace.configureForTestWithScopes(alloc, trace_path, "core");
    defer debug_trace.resetForTest();
    // The daemon writes to the command's output every 5 ms, so the pipes
    // never reach end of file and no read waits a whole poll.
    const command = try alloc.print(
        "python3 -c 'import os,time\n" ++
            "ready_r,ready_w=os.pipe()\n" ++
            "if os.fork() == 0:\n" ++
            " os.close(ready_r)\n" ++
            " os.setsid()\n" ++
            " with open(\"{s}\",\"w\") as f: f.write(str(os.getpid()))\n" ++
            " os.write(ready_w,b\"R\"); os.close(ready_w)\n" ++
            " end=time.time()+30\n" ++
            " while time.time() < end:\n" ++
            "  os.write(1,b\"tick\\n\")\n" ++
            "  time.sleep(0.005)\n" ++
            " os._exit(0)\n" ++
            "os.close(ready_w)\n" ++
            "if os.read(ready_r,1) != b\"R\": raise SystemExit(1)\n" ++
            "print(\"COMMAND-DONE\", flush=True)'",
        .{pid_name},
    );
    defer alloc.free(command);

    const result = try executeCommand(.{
        .max_command_output_bytes = 1024,
        .timeout_ms = command_guard_timeout_ms,
    }, alloc, command, workspace);
    defer alloc.free(result.output);

    const pids = try readPidsForTest(alloc, pid_path);
    defer alloc.free(pids);
    defer stopProcessesForTest(pids);
    const command_result = result.command_result.?;
    try std.testing.expectEqual(@as(?i64, 0), command_result.exit_code);
    try std.testing.expect(!command_result.output_incomplete);
    // The waits the daemon's output ended add up to the wait limit, so the
    // drain ends there, not at the deadline or when the daemon ends.
    try expectDrainStopReasonForTest(alloc, trace_path, "wait_limit");
}

const CancelOnOutput = struct {
    cancel: *std.atomic.Value(bool),
    needle: []const u8,
    /// Matching chunks to receive before cancelling.
    cancel_after: usize = 1,
    /// Time each matching chunk takes to deliver.
    delay_ms: u64 = 0,
    seen: usize = 0,

    fn onChunk(ctx: *anyopaque, _: ?types.ToolLifecycleId, _: CommandOutputStream, bytes: []const u8) !void {
        const self: *@This() = @ptrCast(@alignCast(ctx));
        if (std.mem.find(u8, bytes, self.needle) == null) return;
        self.seen += 1;
        io_mod.sleep(self.delay_ms * std.time.ns_per_ms);
        if (self.seen >= self.cancel_after) self.cancel.store(true, .release);
    }
};

test "natural completion ends live delivery of drained output at a cancel" {
    if (builtin.target.os.tag == .windows or builtin.target.os.tag == .wasi) return;

    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(workspace);
    const pid_name = "burst-daemon.pid";
    const pid_path = try std.Io.Dir.path.join(alloc, &.{ workspace, pid_name });
    defer alloc.free(pid_path);
    // After the command exits, the daemon writes 200 lines at once, and the
    // reader takes 20 ms per line and cancels at the 20th.
    const command = try alloc.print(
        "python3 -c 'import os,time\n" ++
            "ready_r,ready_w=os.pipe()\n" ++
            "if os.fork() == 0:\n" ++
            " os.close(ready_r)\n" ++
            " os.setsid()\n" ++
            " with open(\"{s}\",\"w\") as f: f.write(str(os.getpid()))\n" ++
            " os.write(ready_w,b\"R\"); os.close(ready_w)\n" ++
            " time.sleep(0.3)\n" ++
            " os.write(1,b\"\".join(b\"DAEMON-LINE-%03d\\n\" % i for i in range(200)))\n" ++
            " time.sleep(30)\n" ++
            " os._exit(0)\n" ++
            "os.close(ready_w)\n" ++
            "if os.read(ready_r,1) != b\"R\": raise SystemExit(1)\n" ++
            "print(\"COMMAND-DONE\", flush=True)'",
        .{pid_name},
    );
    defer alloc.free(command);

    var cancel = std.atomic.Value(bool).init(false);
    var trigger = CancelOnOutput{
        .cancel = &cancel,
        .needle = "DAEMON-LINE",
        .cancel_after = 20,
        .delay_ms = 20,
    };
    const result = try executeCommand(.{
        .max_command_output_bytes = 1024,
        .timeout_ms = command_guard_timeout_ms,
        .cancel_flag = &cancel,
        .output_chunk_ctx = @ptrCast(&trigger),
        .on_output_chunk = CancelOnOutput.onChunk,
    }, alloc, command, workspace);
    defer alloc.free(result.output);

    const pids = try readPidsForTest(alloc, pid_path);
    defer alloc.free(pids);
    defer stopProcessesForTest(pids);
    const command_result = result.command_result.?;
    try std.testing.expectEqual(@as(usize, 20), trigger.seen);
    try std.testing.expectEqual(@as(?i64, 0), command_result.exit_code);
    try std.testing.expect(!command_result.output_incomplete);
}

test "natural completion keeps complete output when a cancel follows the command's last line" {
    if (builtin.target.os.tag == .windows or builtin.target.os.tag == .wasi) return;

    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(workspace);
    // Delivering the last line takes long enough for the command to exit
    // and both pipes to reach end of file before the cancel lands.
    var cancel = std.atomic.Value(bool).init(false);
    var trigger = CancelOnOutput{ .cancel = &cancel, .needle = "FINAL-LINE", .delay_ms = 300 };
    const result = try executeCommand(.{
        .max_command_output_bytes = 1024,
        .timeout_ms = command_guard_timeout_ms,
        .cancel_flag = &cancel,
        .output_chunk_ctx = @ptrCast(&trigger),
        .on_output_chunk = CancelOnOutput.onChunk,
    }, alloc, "printf 'FINAL-LINE\\n'", workspace);
    defer alloc.free(result.output);
    const command_result = result.command_result.?;
    try std.testing.expect(cancel.load(.acquire));
    try std.testing.expectEqual(@as(?i64, 0), command_result.exit_code);
    try std.testing.expectEqual(@as(?u32, null), command_result.signal);
    try std.testing.expect(!command_result.output_incomplete);
    try std.testing.expect(std.mem.find(u8, result.output, "FINAL-LINE") != null);
}

test "natural completion keeps complete output when a cancel follows only daemon output" {
    if (builtin.target.os.tag == .windows or builtin.target.os.tag == .wasi) return;

    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(workspace);
    const pid_name = "late-daemon.pid";
    const pid_path = try std.Io.Dir.path.join(alloc, &.{ workspace, pid_name });
    defer alloc.free(pid_path);
    const trace_path = try std.Io.Dir.path.join(alloc, &.{ workspace, "trace.log" });
    defer alloc.free(trace_path);
    debug_trace.resetForTest();
    try debug_trace.configureForTestWithScopes(alloc, trace_path, "core");
    defer debug_trace.resetForTest();
    // The daemon writes once after the command exits, and that output
    // triggers the cancel, so only daemon output is left unread.
    const command = try alloc.print(
        "python3 -c 'import os,time\n" ++
            "ready_r,ready_w=os.pipe()\n" ++
            "if os.fork() == 0:\n" ++
            " os.close(ready_r)\n" ++
            " os.setsid()\n" ++
            " with open(\"{s}\",\"w\") as f: f.write(str(os.getpid()))\n" ++
            " os.write(ready_w,b\"R\"); os.close(ready_w)\n" ++
            " time.sleep(0.6)\n" ++
            " os.write(1,b\"LATE-DAEMON-OUTPUT\\n\")\n" ++
            " time.sleep(30)\n" ++
            " os._exit(0)\n" ++
            "os.close(ready_w)\n" ++
            "if os.read(ready_r,1) != b\"R\": raise SystemExit(1)\n" ++
            "print(\"COMMAND-DONE\", flush=True)'",
        .{pid_name},
    );
    defer alloc.free(command);

    var cancel = std.atomic.Value(bool).init(false);
    var trigger = CancelOnOutput{ .cancel = &cancel, .needle = "LATE-DAEMON-OUTPUT" };
    const result = try executeCommand(.{
        .max_command_output_bytes = 1024,
        .timeout_ms = command_guard_timeout_ms,
        .cancel_flag = &cancel,
        .output_chunk_ctx = @ptrCast(&trigger),
        .on_output_chunk = CancelOnOutput.onChunk,
    }, alloc, command, workspace);
    defer alloc.free(result.output);

    const pids = try readPidsForTest(alloc, pid_path);
    defer alloc.free(pids);
    defer stopProcessesForTest(pids);
    const command_result = result.command_result.?;
    try std.testing.expect(cancel.load(.acquire));
    try std.testing.expectEqual(@as(?i64, 0), command_result.exit_code);
    try std.testing.expectEqual(@as(?u32, null), command_result.signal);
    try std.testing.expect(!command_result.output_incomplete);
    try std.testing.expect(std.mem.find(u8, result.output, "COMMAND-DONE") != null);
    // The cancel ended the drain, not its wait limit or the daemon's end.
    try expectDrainStopReasonForTest(alloc, trace_path, "cancelled");
}

const LiveOutputRecorder = struct {
    delivered: std.ArrayList(u8) = .empty,
    calls: usize = 0,

    fn onChunk(ctx: *anyopaque, _: ?types.ToolLifecycleId, _: CommandOutputStream, bytes: []const u8) !void {
        const self: *@This() = @ptrCast(@alignCast(ctx));
        self.calls += 1;
        try self.delivered.appendSlice(std.testing.allocator, bytes);
    }
};

test "output emitter delivers each line once and flushes the last partial line after live delivery ends" {
    const alloc = std.testing.allocator;
    var recorder = LiveOutputRecorder{};
    defer recorder.delivered.deinit(alloc);
    const cfg: Config = .{
        .max_command_output_bytes = 1024,
        .output_chunk_ctx = @ptrCast(&recorder),
        .on_output_chunk = LiveOutputRecorder.onChunk,
    };

    var emitter: OutputChunkEmitter = .{};
    defer emitter.deinit(alloc);
    emitter.emitPending(alloc, &emitter.stdout_pending, .stdout, "one\ntw", cfg, false);
    emitter.emitPending(alloc, &emitter.stdout_pending, .stdout, "o\nthree\nfour", cfg, false);
    try std.testing.expectEqualStrings("one\ntwo\nthree\n", recorder.delivered.items);
    try std.testing.expectEqual(@as(usize, 3), recorder.calls);

    // Once live delivery has ended, the final flush still delivers the last
    // partial line.
    emitter.live_until_ms = 0;
    emitter.flush(alloc, cfg);
    try std.testing.expectEqualStrings("one\ntwo\nthree\nfour", recorder.delivered.items);
    try std.testing.expectEqual(@as(usize, 4), recorder.calls);

    // Later lines are collected by the caller but no longer delivered live.
    var ended: OutputChunkEmitter = .{ .live_until_ms = 0 };
    defer ended.deinit(alloc);
    ended.emitPending(alloc, &ended.stdout_pending, .stdout, "late\n", cfg, false);
    try std.testing.expect(ended.presentation_suppressed);
    try std.testing.expectEqual(@as(usize, 4), recorder.calls);
}

test "natural completion marks output incomplete when the deadline cuts leftover output" {
    if (builtin.target.os.tag == .windows or builtin.target.os.tag == .wasi) return;

    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(workspace);
    const on_time_name = "leftover.on-time";
    const on_time_path = try std.Io.Dir.path.join(alloc, &.{ workspace, on_time_name });
    defer alloc.free(on_time_path);
    // The command exits at once, but delivering its 200 lines takes about
    // eight seconds, so the deadline lands while its output is still unread.
    // It writes the on-time file after its output only when it got there
    // 500 ms before the deadline. A run with no on-time file started too
    // slowly for its deadline and checks nothing (`testing_timeout`).
    const Run = struct {
        workspace: []const u8,
        on_time_path: []const u8,

        fn attempt(self: *@This(), timeout_ms: usize) !bool {
            const run_alloc = std.testing.allocator;
            try deleteAbsoluteFileForTest(self.on_time_path);
            const started_ms = io_mod.milliTimestamp();
            const late_at_ms = started_ms + @as(i64, @intCast(timeout_ms)) - 500;
            const command = try run_alloc.print(
                "python3 -c 'import sys,time; sys.stdout.write((\"y\"*99+\"\\n\")*200); sys.stdout.flush()\n" ++
                    "if time.time() <= {d}/1000.0: open(\"{s}\",\"w\").close()'",
                .{ late_at_ms, on_time_name },
            );
            defer run_alloc.free(command);

            var consumer = SlowOutputConsumer{ .delay_ms = 40 };
            const outcome = executeCommand(.{
                .max_command_output_bytes = 1024,
                .timeout_ms = timeout_ms,
                .timeout_started_ms = started_ms,
                .output_chunk_ctx = @ptrCast(&consumer),
                .on_output_chunk = SlowOutputConsumer.onChunk,
            }, run_alloc, command, self.workspace);
            defer if (outcome) |value| run_alloc.free(value.output) else |_| {};
            // A late start times out, or exits early with no on-time file.
            // Any other error is real.
            if (!absoluteFileExists(self.on_time_path)) {
                if (outcome) |_| {} else |err| if (err != error.TimeoutExpired) return err;
                return false;
            }

            const command_result = (try outcome).command_result.?;
            try std.testing.expectEqual(@as(?i64, 0), command_result.exit_code);
            try std.testing.expect(!command_result.timed_out);
            try std.testing.expect(command_result.output_incomplete);
            // Live delivery ends at the deadline, so the confirming read is not
            // delivered line by line: no more lines than fit before the
            // deadline, with one second's lines to spare.
            const lines_before_deadline = @as(u64, timeout_ms) / consumer.delay_ms;
            const spare_lines = std.time.ms_per_s / consumer.delay_ms;
            try std.testing.expect(consumer.lines < lines_before_deadline + spare_lines);
            return true;
        }
    };
    // Delivery takes about eight seconds, so every deadline stays inside it.
    var run: Run = .{ .workspace = workspace, .on_time_path = on_time_path };
    _ = try testing_timeout.doubleUntilStarted(3_000, 6_000, &run, Run.attempt);
}

/// Reads whitespace-separated PIDs. The caller owns the returned slice.
fn readPidsForTest(alloc: Allocator, path: []const u8) ![]std.posix.pid_t {
    const text = try readAbsoluteFile(alloc, path, 256);
    defer alloc.free(text);
    var pids: std.ArrayList(std.posix.pid_t) = .empty;
    errdefer pids.deinit(alloc);
    var tokens = std.mem.tokenizeAny(u8, text, " \t\r\n");
    while (tokens.next()) |token| {
        const pid = try testing_pid.parse(token);
        try pids.append(alloc, pid);
    }
    return pids.toOwnedSlice(alloc);
}

fn stopProcessesForTest(pids: []const std.posix.pid_t) void {
    for (pids) |pid| {
        _ = testing_pid.check(pid) catch continue;
        // A process that already exited has nothing left to stop, so its kill error is not a test failure.
        std.posix.kill(pid, std.posix.SIG.KILL) catch {};
    }
}

test "the process-gone probes refuse a pid that names no one process before they signal anything, and stopProcessesForTest signals none" {
    if (builtin.target.os.tag == .windows or builtin.target.os.tag == .wasi) return;

    for ([_]std.posix.pid_t{ 1, 0, -1, std.math.minInt(std.posix.pid_t) }) |pid| {
        try std.testing.expectError(error.TestUnexpectedResult, expectProcessGoneWithinForTest(pid, 1000));
        try std.testing.expectError(error.TestUnexpectedResult, expectProcessGone(pid));
    }
    stopProcessesForTest(&.{ 1, 0, -1, std.math.minInt(std.posix.pid_t) });
}

test "readPidsForTest reads every pid in the file and refuses a file with one that names no one process" {
    if (builtin.target.os.tag == .windows or builtin.target.os.tag == .wasi) return;

    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(workspace);
    const pid_path = try std.Io.Dir.path.join(alloc, &.{ workspace, "pids" });
    defer alloc.free(pid_path);

    try tmp.dir.writeFile(io_mod.getIo(), .{ .sub_path = "pids", .data = "12 34\n" });
    const pids = try readPidsForTest(alloc, pid_path);
    defer alloc.free(pids);
    try std.testing.expectEqualSlices(std.posix.pid_t, &.{ 12, 34 }, pids);

    for ([_][]const u8{ "12 0", "-1", "-2147483648", "12 x" }) |text| {
        try tmp.dir.writeFile(io_mod.getIo(), .{ .sub_path = "pids", .data = text });
        try std.testing.expectError(error.NotOneProcess, readPidsForTest(alloc, pid_path));
    }
}

test "cancellation preserves grace and removes an escaped descendant" {
    if (builtin.target.os.tag == .windows or builtin.target.os.tag == .wasi) return;

    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(workspace);
    const pid_name = "escaped-cancel.pid";
    const pid_path = try std.Io.Dir.path.join(alloc, &.{ workspace, pid_name });
    defer alloc.free(pid_path);
    const term_name = "escaped-cancel.term";
    const term_path = try std.Io.Dir.path.join(alloc, &.{ workspace, term_name });
    defer alloc.free(term_path);
    const command = try alloc.print(
        "python3 -c 'import os,signal,time\n" ++
            "pid=os.fork()\n" ++
            "if pid == 0:\n" ++
            " os.setsid()\n" ++
            " open(\"{s}\",\"w\").write(str(os.getpid()))\n" ++
            " def stop(signum,frame):\n" ++
            "  open(\"{s}\",\"w\").write(\"TERM\")\n" ++
            "  time.sleep(3)\n" ++
            "  raise SystemExit(130)\n" ++
            " signal.signal(signal.SIGTERM,stop)\n" ++
            " time.sleep(0.2)\n" ++
            " print(\"ESCAPED-GRACE-READY\",flush=True)\n" ++
            " while True: time.sleep(1)\n" ++
            "else:\n" ++
            " while True: time.sleep(1)'",
        .{ pid_name, term_name },
    );
    defer alloc.free(command);

    var cancel = std.atomic.Value(bool).init(false);
    var trigger = CancelAfterOutput{
        .flag = &cancel,
        .needle = "ESCAPED-GRACE-READY",
    };
    const started_ms = io_mod.milliTimestamp();
    const result = try executeCommand(.{
        .max_command_output_bytes = 4096,
        .cancel_flag = &cancel,
        .output_chunk_ctx = @ptrCast(&trigger),
        .on_output_chunk = CancelAfterOutput.onChunk,
    }, alloc, command, workspace);
    defer alloc.free(result.output);

    try std.testing.expect(trigger.seen);
    try std.testing.expect(result.cancelled);
    try std.testing.expect(io_mod.milliTimestamp() - started_ms >= 500);
    const term_text = try readAbsoluteFile(alloc, term_path, 64);
    defer alloc.free(term_text);
    try std.testing.expectEqualStrings("TERM", term_text);
    const pid_text = try readAbsoluteFile(alloc, pid_path, 64);
    defer alloc.free(pid_text);
    const pid = try std.fmt.parseInt(
        std.posix.pid_t,
        std.mem.trim(u8, pid_text, " \t\r\n"),
        10,
    );
    try expectProcessGone(pid);
}

test "execution control reuses configured timeout start time" {
    const started_ms = io_mod.milliTimestamp() - 50;
    const control = ExecutionControl.init(.{
        .max_command_output_bytes = 1024,
        .timeout_ms = 1000,
        .timeout_started_ms = started_ms,
    });
    try std.testing.expectEqual(started_ms, control.started_ms);
}

test "foreground supervisor fallback leaves the parent two termination polls" {
    try std.testing.expectEqual(
        @as(?i64, null),
        foreground_supervisor_fallback_deadline_ms(null),
    );
    try std.testing.expectEqual(
        @as(?i64, 1200),
        foreground_supervisor_fallback_deadline_ms(1000),
    );
    try std.testing.expectEqual(
        @as(?i64, std.math.maxInt(i64)),
        foreground_supervisor_fallback_deadline_ms(std.math.maxInt(i64) - 100),
    );
}

/// Walks `pace` through a quiet tree from `now_ms` until it reaches the slow
/// pace, and returns the time then.
fn quietForegroundRefreshPaceForTest(pace: *ForegroundRefreshPace, now_ms: i64) i64 {
    var now = now_ms;
    while (true) {
        const wait_ns = pace.next(now, pace.tracked, false, null);
        if (wait_ns == foreground_refresh_slow_ns) return now;
        now += @intCast(wait_ns / std.time.ns_per_ms);
    }
}

test "foreground refresh pace stays fast while a command starts" {
    var pace = ForegroundRefreshPace.init(1_000);
    var now: i64 = 1_000;
    while (now < 1_000 + foreground_refresh_fast_window_ms) : (now += 1) {
        try std.testing.expectEqual(foreground_refresh_fast_ns, pace.next(now, 0, false, null));
    }
}

test "foreground refresh pace backs off on a quiet tree" {
    const ms = std.time.ns_per_ms;
    var pace = ForegroundRefreshPace.init(0);
    const quiet = foreground_refresh_fast_window_ms;
    try std.testing.expectEqual(2 * ms, pace.next(quiet, 0, false, null));
    try std.testing.expectEqual(4 * ms, pace.next(quiet + 2, 0, false, null));
    try std.testing.expectEqual(8 * ms, pace.next(quiet + 6, 0, false, null));
    try std.testing.expectEqual(16 * ms, pace.next(quiet + 14, 0, false, null));
    try std.testing.expectEqual(foreground_refresh_slow_ns, pace.next(quiet + 30, 0, false, null));
    try std.testing.expectEqual(foreground_refresh_slow_ns, pace.next(quiet + 55, 0, false, null));
}

test "foreground refresh pace turns fast again when the tree grows" {
    var pace = ForegroundRefreshPace.init(0);
    const now = quietForegroundRefreshPaceForTest(&pace, foreground_refresh_fast_window_ms);
    try std.testing.expectEqual(foreground_refresh_fast_ns, pace.next(now, 1, false, null));
    try std.testing.expectEqual(
        foreground_refresh_fast_ns,
        pace.next(now + foreground_refresh_fast_window_ms - 1, 1, false, null),
    );
    try std.testing.expectEqual(
        2 * std.time.ns_per_ms,
        pace.next(now + foreground_refresh_fast_window_ms, 1, false, null),
    );
}

test "foreground refresh pace stays fast while a stop is in progress" {
    var pace = ForegroundRefreshPace.init(0);
    const now = quietForegroundRefreshPaceForTest(&pace, foreground_refresh_fast_window_ms);
    try std.testing.expectEqual(foreground_refresh_fast_ns, pace.next(now, 0, true, null));
    try std.testing.expectEqual(foreground_refresh_fast_ns, pace.next(now + 500, 0, true, null));
}

test "foreground refresh pace never waits past the command deadline" {
    var pace = ForegroundRefreshPace.init(0);
    const now = quietForegroundRefreshPaceForTest(&pace, foreground_refresh_fast_window_ms);
    try std.testing.expectEqual(7 * std.time.ns_per_ms, pace.next(now, 0, false, now + 7));
    try std.testing.expectEqual(foreground_refresh_fast_ns, pace.next(now, 0, false, now));
    try std.testing.expectEqual(foreground_refresh_fast_ns, pace.next(now, 0, false, now - 5));
}

test "a quiet two-second command refreshes its tree a tenth as often as a fixed millisecond pace" {
    var pace = ForegroundRefreshPace.init(0);
    const two_seconds_ns: u64 = 2 * std.time.ns_per_s;
    var now_ns: u64 = 0;
    var refreshes: u64 = 0;
    while (now_ns < two_seconds_ns) : (refreshes += 1) {
        now_ns += pace.next(@intCast(now_ns / std.time.ns_per_ms), 0, false, null);
    }
    // A fixed one-millisecond pace refreshes 2,000 times.
    try std.testing.expect(refreshes <= two_seconds_ns / std.time.ns_per_ms / 10);
}

test "cancel and timeout tie chooses cancellation" {
    var cancel = std.atomic.Value(bool).init(true);
    try std.testing.expectError(error.CancelledBeforeExecution, executeCommand(.{
        .max_command_output_bytes = 1024,
        .cancel_flag = &cancel,
        .timeout_ms = 1,
    }, std.testing.allocator, "sleep 5", "/tmp"));
}

test "runtime cancellation observed at the timeout deadline stays graceful" {
    if (builtin.target.os.tag == .windows or builtin.target.os.tag == .wasi) return;

    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(workspace);
    // The trap sits inside single quotes, so a quoted path would end them at a
    // quote in the checkout path. The command names its files relative to `workspace`.
    const term_name = "tie.term";
    const term_path = try std.Io.Dir.path.join(alloc, &.{ workspace, term_name });
    defer alloc.free(term_path);
    // `wait` lets the trap run as soon as TERM arrives. A shell defers it
    // while a foreground `sleep` runs, and a `sleep` that starts after
    // fx's last look at the process tree outlasts the grace period.
    const command = try alloc.print(
        "trap 'printf TERM > {s}; sleep 3; exit 130' TERM; printf 'READY\\n'; while :; do sleep 1 & wait $!; done",
        .{term_name},
    );
    defer alloc.free(command);

    // Hold output delivery once the shell prints READY (after installing its
    // TERM trap) until `deadline_ms`, then set `cancel` synchronously before
    // returning into `updateTerminationSignal`. That guarantees
    // `updateTerminationSignal` observes `cancel_requested == true` at
    // `now_ms >= deadline_ms` inside the 200 ms supervisor handoff margin.
    const CancelAtDeadline = struct {
        cancel: *std.atomic.Value(bool),
        deadline_ms: i64,
        seen: bool = false,
        fired: bool = false,
        fired_at_ms: i64 = 0,

        fn onChunk(ctx: *anyopaque, _: ?types.ToolLifecycleId, _: CommandOutputStream, chunk: []const u8) !void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (self.seen or std.mem.find(u8, chunk, "READY") == null) return;
            self.seen = true;
            while (io_mod.milliTimestamp() < self.deadline_ms) {
                io_mod.sleep(std.time.ns_per_ms);
            }
            self.cancel.store(true, .seq_cst);
            self.fired = true;
            self.fired_at_ms = io_mod.milliTimestamp();
        }
    };
    const Run = struct {
        workspace: []const u8,
        command: []const u8,
        term_path: []const u8,

        fn attempt(self: *@This(), timeout_ms: usize) !bool {
            try deleteAbsoluteFileForTest(self.term_path);
            const started_ms = io_mod.milliTimestamp();
            const deadline_ms = started_ms + @as(i64, @intCast(timeout_ms));
            const fallback_deadline_ms = deadline_ms + foreground_supervisor_handoff_ms;
            var cancel = std.atomic.Value(bool).init(false);
            var hook: CancelAtDeadline = .{
                .cancel = &cancel,
                .deadline_ms = deadline_ms,
            };
            const outcome = executeCommand(.{
                .max_command_output_bytes = 4096,
                .cancel_flag = &cancel,
                .output_chunk_ctx = @ptrCast(&hook),
                .on_output_chunk = CancelAtDeadline.onChunk,
                .timeout_ms = timeout_ms,
                .timeout_started_ms = started_ms,
            }, std.testing.allocator, self.command, self.workspace);
            const finished_ms = io_mod.milliTimestamp();
            defer if (outcome) |value| std.testing.allocator.free(value.output) else |_| {};
            // A slow start never printed READY before the deadline; an early
            // TimeoutExpired before `deadline_ms` is a real bug and fails now.
            if (!hook.seen) {
                if (outcome) |_| {} else |err| switch (err) {
                    error.TimeoutExpired => if (finished_ms < deadline_ms) return err,
                    error.Cancelled, error.CancelledBeforeExecution => {},
                    else => return err,
                }
                return false;
            }
            // Only retry a TimeoutExpired if a severe host stall held the
            // callback past the 200 ms supervisor handoff margin, where the
            // fallback timeout legitimately wins.
            if (outcome) |_| {} else |err| {
                if (err == error.TimeoutExpired and
                    finished_ms >= fallback_deadline_ms and
                    hook.fired and
                    hook.fired_at_ms >= fallback_deadline_ms)
                {
                    return false;
                }
            }

            if (outcome) |value| {
                try std.testing.expect(value.cancelled);
            } else |err| {
                try std.testing.expectEqual(error.Cancelled, err);
            }
            try std.testing.expect(finished_ms - started_ms >= @as(i64, @intCast(timeout_ms)));
            try std.testing.expect(absoluteFileExists(self.term_path));
            const term_text = try readAbsoluteFile(std.testing.allocator, self.term_path, 64);
            defer std.testing.allocator.free(term_text);
            try std.testing.expectEqualStrings("TERM", term_text);
            return true;
        }
    };
    var run: Run = .{ .workspace = workspace, .command = command, .term_path = term_path };
    for (0..3) |_| {
        _ = try testing_timeout.doubleUntilStarted(1000, 8000, &run, Run.attempt);
    }
}

test "accepted short timeout matrix returns timeout errors" {
    if (builtin.target.os.tag == .windows or builtin.target.os.tag == .wasi) return;

    for ([_]usize{ 1, 2, 5, 10, 25, 50 }) |timeout_ms| {
        try std.testing.expectError(error.TimeoutExpired, executeCommand(.{
            .max_command_output_bytes = 1024,
            .timeout_ms = timeout_ms,
        }, std.testing.allocator, "sleep 30", "/tmp"));
    }
}

test "supervisor handoff does not extend the parent timeout deadline" {
    if (builtin.target.os.tag == .windows or builtin.target.os.tag == .wasi) return;

    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(workspace);
    const effect_path = try std.Io.Dir.path.join(alloc, &.{ workspace, "handoff-effect" });
    defer alloc.free(effect_path);
    const quoted_effect = try shellQuote(alloc, effect_path);
    defer alloc.free(quoted_effect);
    const command = try alloc.print(
        "sleep 0.6; printf trailing > {s}",
        .{quoted_effect},
    );
    defer alloc.free(command);

    try std.testing.expectError(error.TimeoutExpired, executeCommand(.{
        .max_command_output_bytes = 1024,
        .timeout_ms = 500,
    }, alloc, command, workspace));
    try std.testing.expect(!absoluteFileExists(effect_path));
}

test "supervisor fallback force remains timeout dominant" {
    if (builtin.target.os.tag == .windows or builtin.target.os.tag == .wasi) return;

    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(workspace);
    const term_path = try std.Io.Dir.path.join(alloc, &.{ workspace, "fallback.term" });
    defer alloc.free(term_path);
    // This test asserts that the file is absent, so the trap must write to the
    // absolute path in whatever folder a login shell profile leaves the command.
    // The path travels in the environment, which needs no quoting inside the trap.
    const environment = [_]EnvironmentVariable{.{ .name = "FX_TEST_TERM", .value = term_path }};
    const command = "trap 'printf TERM > \"$FX_TEST_TERM\"; exit 130' TERM; printf 'FALLBACK-BLOCK\n'; while :; do sleep 1; done";

    const CancelNearDeadline = struct {
        fn run(flag: *std.atomic.Value(bool), request_at_ms: i64) void {
            while (io_mod.milliTimestamp() < request_at_ms) {
                io_mod.sleep(std.time.ns_per_ms);
            }
            flag.store(true, .seq_cst);
        }
    };
    // The output callback holds delivery until half a second past the
    // deadline, and a cancel comes 25 ms before it. A run that its timeout
    // stopped before the command printed checks nothing (`testing_timeout`):
    // nothing held delivery, so the cancel may come first and stop the
    // command with SIGTERM.
    const Run = struct {
        workspace: []const u8,
        term_path: []const u8,
        environment: []const EnvironmentVariable,

        fn attempt(self: *@This(), timeout_ms: usize) !bool {
            try deleteAbsoluteFileForTest(self.term_path);
            const started_ms = io_mod.milliTimestamp();
            var cancel = std.atomic.Value(bool).init(false);
            const thread = try std.Thread.spawn(
                .{},
                CancelNearDeadline.run,
                .{ &cancel, started_ms + @as(i64, @intCast(timeout_ms)) - 25 },
            );
            defer thread.join();
            var delay = DelayAfterOutput{
                .needle = "FALLBACK-BLOCK",
                .delay_ns = (timeout_ms + 500) * std.time.ns_per_ms,
            };

            const outcome = executeCommand(.{
                .max_command_output_bytes = 4096,
                .cancel_flag = &cancel,
                .output_chunk_ctx = @ptrCast(&delay),
                .on_output_chunk = DelayAfterOutput.onChunk,
                .timeout_ms = timeout_ms,
                .timeout_started_ms = started_ms,
                .extra_environment = self.environment,
            }, std.testing.allocator, command, self.workspace);
            defer if (outcome) |value| std.testing.allocator.free(value.output) else |_| {};
            if (!delay.seen) return false;
            if (outcome) |_| return error.TestUnexpectedResult else |err| try std.testing.expectEqual(error.TimeoutExpired, err);
            try std.testing.expect(!absoluteFileExists(self.term_path));
            return true;
        }
    };
    var run: Run = .{ .workspace = workspace, .term_path = term_path, .environment = &environment };
    _ = try testing_timeout.doubleUntilStarted(2000, 8000, &run, Run.attempt);
}

test "only an on value makes a finished command's status indeterminate" {
    try std.testing.expect(!indeterminateAfterExitForced(null));
    try std.testing.expect(!indeterminateAfterExitForced("0"));
    try std.testing.expect(!indeterminateAfterExitForced(""));
    try std.testing.expect(!indeterminateAfterExitForced("false"));
    try std.testing.expect(indeterminateAfterExitForced("1"));
}

test "only an on value makes a finished command's output incomplete" {
    try std.testing.expect(!outputIncompleteAfterExitForced(null));
    try std.testing.expect(!outputIncompleteAfterExitForced("0"));
    try std.testing.expect(!outputIncompleteAfterExitForced(""));
    try std.testing.expect(!outputIncompleteAfterExitForced("false"));
    try std.testing.expect(outputIncompleteAfterExitForced("1"));
}

test "collectSpawnedProcess aborts process group before reporting exit on drain failure" {
    if (builtin.target.os.tag == .windows or builtin.target.os.tag == .wasi) return;

    const alloc = std.testing.allocator;
    const io = io_mod.getIo();
    const Recorder = struct {
        started_count: usize = 0,
        exited_count: usize = 0,
        pgid: ?std.posix.pid_t = null,
        exited_while_alive: bool = false,
        started_before_exit: bool = false,

        fn onStarted(raw: ?*anyopaque, pid: std.posix.pid_t, _: bool) void {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            self.started_count += 1;
            self.pgid = pid;
        }

        fn onExited(raw: ?*anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            if (self.started_count > 0) self.started_before_exit = true;
            self.exited_count += 1;
            if (remainingProcessGroupAlive(self.pgid)) {
                self.exited_while_alive = true;
            }
        }
    };

    var recorder: Recorder = .{};
    const cfg = Config{
        .max_command_output_bytes = 1024,
        .process_observer_ctx = @ptrCast(&recorder),
        .on_process_started = Recorder.onStarted,
        .on_process_exited = Recorder.onExited,
    };

    var child = try std.process.spawn(io, .{
        .argv = &.{ "/bin/sh", "-c", "exec sleep 30" },
        .stdin = .ignore,
        .stdout = .pipe,
        .stderr = .pipe,
        .pgid = 0,
    });
    const pgid = child.id;
    defer cleanupChild(&child);
    if (child.stdout) |out| {
        out.close(io);
        child.stdout = null;
    }
    child.stdout = try std.Io.Dir.openFileAbsolute(io, "/dev/null", .{ .mode = .write_only });

    var output = OutputCollector.init(alloc, cfg);
    defer output.deinit();
    const collected = try collectSpawnedProcess(
        alloc,
        &child,
        &output,
        cfg,
        null,
        pgid,
        .foreground_supervisor,
        null,
    );

    try std.testing.expectEqual(command_contract.CommandStatus.indeterminate, collected.status);
    try std.testing.expect(collected.output_incomplete);
    try std.testing.expectEqual(@as(usize, 1), recorder.started_count);
    try std.testing.expectEqual(@as(usize, 1), recorder.exited_count);
    try std.testing.expect(recorder.started_before_exit);
    try std.testing.expect(!recorder.exited_while_alive);

    // Normal completion keeps the same 1:1 callback order and post-wait guarantee.
    var normal: Recorder = .{};
    const normal_result = try executeCommand(.{
        .max_command_output_bytes = 1024,
        .process_observer_ctx = @ptrCast(&normal),
        .on_process_started = Recorder.onStarted,
        .on_process_exited = Recorder.onExited,
    }, alloc, "printf ok", "/tmp");
    defer alloc.free(normal_result.output);
    try std.testing.expectEqual(@as(usize, 1), normal.started_count);
    try std.testing.expectEqual(@as(usize, 1), normal.exited_count);
    try std.testing.expect(normal.started_before_exit);
    try std.testing.expect(!normal.exited_while_alive);

    // Error unwind from on_accepted_output_chunk still aborts the group before
    // reporting process exit.
    const FailingAcceptedChunk = struct {
        fn onChunk(_: *anyopaque, _: ?types.ToolLifecycleId, _: CommandOutputStream, _: []const u8) !void {
            return error.TestInjectedFailure;
        }
    };
    var unwind: Recorder = .{};
    const unwind_cfg = Config{
        .max_command_output_bytes = 1024,
        .accepted_output_chunk_ctx = @ptrCast(&unwind),
        .on_accepted_output_chunk = FailingAcceptedChunk.onChunk,
        .process_observer_ctx = @ptrCast(&unwind),
        .on_process_started = Recorder.onStarted,
        .on_process_exited = Recorder.onExited,
    };
    var unwind_child = try std.process.spawn(io, .{
        .argv = &.{ "/bin/sh", "-c", "printf hello; exec sleep 30" },
        .stdin = .ignore,
        .stdout = .pipe,
        .stderr = .pipe,
        .pgid = 0,
    });
    const unwind_pgid = unwind_child.id;
    defer cleanupChild(&unwind_child);

    var unwind_output = OutputCollector.init(alloc, unwind_cfg);
    defer unwind_output.deinit();
    try std.testing.expectError(
        error.TestInjectedFailure,
        collectSpawnedProcess(
            alloc,
            &unwind_child,
            &unwind_output,
            unwind_cfg,
            null,
            unwind_pgid,
            .foreground_supervisor,
            null,
        ),
    );
    try std.testing.expectEqual(@as(usize, 1), unwind.started_count);
    try std.testing.expectEqual(@as(usize, 1), unwind.exited_count);
    try std.testing.expectEqual(true, unwind.started_before_exit);
    try std.testing.expectEqual(false, unwind.exited_while_alive);
}

test "processGroupAliveFromProbe settles PermissionDenied only when zero live group members remain" {
    try std.testing.expectEqual(false, processGroupAliveFromProbe(.not_found, null));
    try std.testing.expectEqual(false, processGroupAliveFromProbe(.not_found, 1));
    try std.testing.expectEqual(false, processGroupAliveFromProbe(.permission_denied, 0));
    try std.testing.expectEqual(true, processGroupAliveFromProbe(.permission_denied, 1));
    try std.testing.expectEqual(true, processGroupAliveFromProbe(.permission_denied, null));
    try std.testing.expectEqual(true, processGroupAliveFromProbe(.alive, null));
    try std.testing.expectEqual(true, processGroupAliveFromProbe(.alive, 0));
    try std.testing.expectEqual(true, processGroupAliveFromProbe(.other_error, 0));
}

const AbortCaseFailure = enum { none, before_abort, after_gone_check };

/// Stands for a gone check that fails, after the process is really gone.
fn goneCheck(pid: std.posix.pid_t, fail_at: AbortCaseFailure) !void {
    try expectProcessGone(pid);
    if (fail_at == .after_gone_check) return error.TestInjectedFailure;
}

fn runReadyWaiterAbortCase(alloc: Allocator, pgid: std.posix.pid_t, child: *std.process.Child, fail_at: AbortCaseFailure, cleanup_kills: *u32) !void {
    const io = io_mod.getIo();
    var observer = try ProcessObserver.init(child);
    defer observer.deinit();
    try observer.start();
    var aborted = false;
    defer if (!aborted) observer.abort(pgid);

    const raw_pid = try io_mod.readFileToEnd(alloc, &observer.stdout, 64);
    defer alloc.free(raw_pid);
    const bg_pid = try testing_pid.parse(raw_pid);
    // Until the abort is seen to end it, so its pid is never signalled after another process may reuse it.
    var bg_alive = true;
    defer if (bg_alive) {
        // In the injected failure after the gone check the process is known to be gone, so the count stands for
        // the kill and no signal goes to a pid that may be reused.
        cleanup_kills.* += 1;
        if (fail_at != .after_gone_check) _ = std.posix.kill(bg_pid, std.posix.SIG.KILL) catch {};
    };

    if (fail_at == .before_abort) return error.TestInjectedFailure;

    try observer.waiter.done.waitTimeout(io, .{ .duration = .{
        .raw = .fromMilliseconds(marker_wait_ms),
        .clock = .awake,
    } });
    try std.testing.expectEqual(true, observer.waiter.isReady());
    try std.testing.expectEqual(true, remainingProcessGroupAlive(pgid));
    var pre_fds = [_]std.posix.pollfd{.{
        .fd = observer.stderr.handle,
        .events = std.posix.POLL.IN,
        .revents = 0,
    }};
    try std.testing.expectEqual(@as(usize, 0), try std.posix.poll(&pre_fds, 0));

    aborted = true;
    observer.abort(pgid);

    // The background child outlives `marker_wait_ms`, so only the abort can
    // close its stderr within the wait.
    const eof_deadline_ms = io_mod.milliTimestamp() + marker_wait_ms;
    var eof_reached = false;
    while (true) {
        const remaining_ms = eof_deadline_ms - io_mod.milliTimestamp();
        if (remaining_ms <= 0) break;
        var poll_fds = [_]std.posix.pollfd{.{
            .fd = observer.stderr.handle,
            .events = std.posix.POLL.IN,
            .revents = 0,
        }};
        if (try std.posix.poll(&poll_fds, @intCast(remaining_ms)) == 0) break;
        const revents = poll_fds[0].revents;
        if ((revents & std.posix.POLL.IN) != 0) {
            var buf: [64]u8 = undefined;
            if (try std.posix.read(observer.stderr.handle, &buf) == 0) {
                eof_reached = true;
                break;
            }
            continue;
        }
        if ((revents & (std.posix.POLL.HUP | std.posix.POLL.ERR)) != 0) {
            eof_reached = true;
            break;
        }
    }
    try std.testing.expectEqual(true, eof_reached);
    try goneCheck(bg_pid, fail_at);
    bg_alive = false;
}

test "ProcessObserver.abort terminates remaining process group even when waiter is already ready" {
    if (builtin.target.os.tag == .windows or builtin.target.os.tag == .wasi) return;

    const alloc = std.testing.allocator;
    const io = io_mod.getIo();
    // Keep stderr inherited by the background child so its EOF signals exit.
    var child = try std.process.spawn(io, .{
        .argv = &.{ "/bin/sh", "-c", "sleep 120 >/dev/null & echo $!; exit 0" },
        .stdin = .ignore,
        .stdout = .pipe,
        .stderr = .pipe,
        .pgid = 0,
    });
    const pgid = child.id.?;
    defer cleanupChild(&child);
    // Best-effort test cleanup: the process group may already be gone.
    errdefer _ = std.posix.kill(-pgid, std.posix.SIG.KILL) catch {};

    var cleanup_kills: u32 = 0;
    try runReadyWaiterAbortCase(alloc, pgid, &child, .none, &cleanup_kills);
    try std.testing.expectEqual(@as(u32, 0), cleanup_kills);
}

test "ProcessObserver.abort test cleans up started observer on early error" {
    if (builtin.target.os.tag == .windows or builtin.target.os.tag == .wasi) return;

    const alloc = std.testing.allocator;
    const io = io_mod.getIo();
    var child = try std.process.spawn(io, .{
        .argv = &.{ "/bin/sh", "-c", "sleep 120 >/dev/null & echo $!; exit 0" },
        .stdin = .ignore,
        .stdout = .pipe,
        .stderr = .pipe,
        .pgid = 0,
    });
    const pgid = child.id.?;
    defer cleanupChild(&child);
    // Best-effort test cleanup: the process group may already be gone.
    errdefer _ = std.posix.kill(-pgid, std.posix.SIG.KILL) catch {};

    var cleanup_kills: u32 = 0;
    try std.testing.expectError(
        error.TestInjectedFailure,
        runReadyWaiterAbortCase(alloc, pgid, &child, .before_abort, &cleanup_kills),
    );
    try std.testing.expectEqual(@as(u32, 1), cleanup_kills);
    var group_alive = true;
    for (0..100) |_| {
        if (!remainingProcessGroupAlive(pgid)) {
            group_alive = false;
            break;
        }
        io_mod.sleep(5 * std.time.ns_per_ms);
    }
    try std.testing.expectEqual(false, group_alive);
}

test "ProcessObserver.abort test kills the background child after a failed gone check, and not after a passed one" {
    if (builtin.target.os.tag == .windows or builtin.target.os.tag == .wasi) return;

    const alloc = std.testing.allocator;
    const io = io_mod.getIo();
    var child = try std.process.spawn(io, .{
        .argv = &.{ "/bin/sh", "-c", "sleep 120 >/dev/null & echo $!; exit 0" },
        .stdin = .ignore,
        .stdout = .pipe,
        .stderr = .pipe,
        .pgid = 0,
    });
    const pgid = child.id.?;
    defer cleanupChild(&child);
    // Best-effort test cleanup: the process group may already be gone.
    errdefer _ = std.posix.kill(-pgid, std.posix.SIG.KILL) catch {};

    var cleanup_kills: u32 = 0;
    try std.testing.expectError(
        error.TestInjectedFailure,
        runReadyWaiterAbortCase(alloc, pgid, &child, .after_gone_check, &cleanup_kills),
    );
    try std.testing.expectEqual(@as(u32, 1), cleanup_kills);
}

test "refreshForegroundTargetTree prunes exited short-lived children while keeping root" {
    if (builtin.target.os.tag != .linux and builtin.target.os.tag != .macos) return error.SkipZigTest;
    const io = std.testing.io;
    var parent = try std.process.spawn(io, .{
        .argv = &.{
            "sh",
            "-c",
            "i=0; while [ \"$i\" -lt 30 ]; do sh -c 'printf C; exec sleep 30' </dev/null & cpid=$!; read ack; kill \"$cpid\" 2>/dev/null || true; wait \"$cpid\" 2>/dev/null || true; printf D; i=$((i+1)); done",
        },
        .stdin = .pipe,
        .stdout = .pipe,
        .stderr = .ignore,
    });
    defer {
        if (parent.stdin) |in_pipe| {
            in_pipe.close(io);
            parent.stdin = null;
        }
        _ = parent.kill(io);
    }

    var own_root = try std.process.spawn(io, .{
        .argv = &.{ "sh", "-c", "exec sleep 30" },
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
    });
    defer _ = own_root.kill(io);

    var descendants = try process_tree.Tracker.init(std.testing.allocator);
    defer descendants.deinit();

    var byte: [1]u8 = undefined;
    for (0..30) |_| {
        try std.testing.expectEqual(@as(usize, 1), try parent.stdout.?.readStreaming(io, &.{&byte}));
        try std.testing.expectEqual(@as(u8, 'C'), byte[0]);
        // Pass a dedicated idle root instead of the test runner PID, which holds
        // process-wide test helper children (e.g. mcp/io/process.zig's reaper).
        try refreshForegroundTargetTreeWithAdditionalRoot(&descendants, parent.id.?, own_root.id.?);
        try std.testing.expect(descendants.processes.items.len >= 1);
        try parent.stdin.?.writeStreamingAll(io, "\n");
        try std.testing.expectEqual(@as(usize, 1), try parent.stdout.?.readStreaming(io, &.{&byte}));
        try std.testing.expectEqual(@as(u8, 'D'), byte[0]);
    }
    if (comptime builtin.target.os.tag == .macos) {
        // Advance past the macOS lineage cooldown so the final check prunes immediately without sleeping.
        descendants.last_macos_lineage_scan_ms = null;
    }
    try refreshForegroundTargetTreeWithAdditionalRoot(&descendants, parent.id.?, own_root.id.?);
    if (comptime builtin.target.os.tag == .macos) {
        // The root may exit before refresh(), which scans first and starts the cooldown.
        const due_ms = if (descendants.last_macos_lineage_scan_ms) |last_ms|
            last_ms +% process_tree.Tracker.macos_lineage_prune_interval_ms
        else
            0;
        descendants.pruneMacOSExitedAt(due_ms, process_tree.Tracker.SystemLineageScan);
    }
    try std.testing.expect(descendants.root != null);
    try std.testing.expectEqual(parent.id.?, descendants.root.?.pid);
    try std.testing.expectEqual(@as(usize, 0), descendants.processes.items.len);
}

test "refreshForegroundTargetTree adopts macOS grandchild without witness fd when middle parent exits" {
    if (builtin.target.os.tag != .macos) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    var witness = try process_tree.DarwinProcessWitness.init();
    defer witness.deinit();

    const py_script =
        \\import os, subprocess, sys
        \\sys.stdout.write(f"M {os.getpid()}\n")
        \\sys.stdout.flush()
        \\sys.stdin.readline()
        \\gc = subprocess.Popen(
        \\    ["/bin/sleep", "45"],
        \\    stdin=subprocess.DEVNULL,
        \\    stdout=subprocess.DEVNULL,
        \\    stderr=subprocess.DEVNULL,
        \\    close_fds=True,
        \\    start_new_session=True,
        \\)
        \\sys.stdout.write(f"G {gc.pid}\n")
        \\sys.stdout.flush()
        \\os._exit(0)
    ;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(tmp_path);
    const py_path = try std.Io.Dir.path.join(alloc, &.{ tmp_path, "mid.py" });
    defer alloc.free(py_path);
    {
        var f = try tmp.dir.createFile(io, "mid.py", .{});
        defer f.close(io);
        try f.writeStreamingAll(io, py_script);
    }

    var sh_buf: [std.Io.Dir.max_path_bytes + 256]u8 = undefined;
    const sh_script = try std.mem.print(
        &sh_buf,
        "exec 3<&0\n" ++
            "python3 \"{s}\" <&3 &\n" ++
            "mpid=$!\n" ++
            "wait \"$mpid\" 2>/dev/null || true\n" ++
            "printf \"D\\n\"\n" ++
            "exec sleep 30\n",
        .{py_path},
    );

    var target = try darwin_process_spawn.spawn_inheriting_fd(io, .{
        .argv = &.{ "/bin/sh", "-c", sh_script },
        .stdin = .pipe,
        .stdout = .pipe,
        .stderr = .ignore,
    }, witness.childFd());
    witness.closeChildCopy();

    var grandchild_pid: ?std.posix.pid_t = null;
    defer {
        if (target.stdin) |in_pipe| {
            in_pipe.close(io);
            target.stdin = null;
        }
        _ = target.kill(io);
        if (grandchild_pid) |pid| {
            // Best-effort cleanup when the test fails before stopAll terminates the grandchild.
            _ = std.posix.kill(pid, std.posix.SIG.KILL) catch {};
        }
    }

    var descendants = try process_tree.Tracker.init(alloc);
    defer descendants.deinit();
    descendants.bindProcessWitness(&witness);

    const out_fd = target.stdout.?.handle;
    var line_buf: [128]u8 = undefined;
    var line_len: usize = 0;
    while (line_len < line_buf.len) {
        var pfd = [_]std.posix.pollfd{.{ .fd = out_fd, .events = std.posix.POLL.IN, .revents = 0 }};
        if ((try std.posix.poll(&pfd, @intCast(marker_wait_ms))) == 0) return error.TestTimedOut;
        const got = try std.posix.read(out_fd, line_buf[line_len .. line_len + 1]);
        if (got == 0) return error.TestUnexpectedResult;
        if (line_buf[line_len] == '\n') break;
        line_len += 1;
    }
    const m_line = line_buf[0..line_len];
    try std.testing.expect(std.mem.startsWith(u8, m_line, "M "));
    const middle_pid = try testing_pid.parse(m_line[2..]);

    try refreshForegroundTargetTree(&descendants, target.id.?);
    var saw_middle = false;
    for (descendants.processes.items) |proc| {
        if (proc.pid == middle_pid) saw_middle = true;
    }
    try std.testing.expect(saw_middle);

    // Let middle spawn a close_fds grandchild and exit; sh reaps middle and emits D.
    try target.stdin.?.writeStreamingAll(io, "\n");
    line_len = 0;
    while (line_len < line_buf.len) {
        var pfd = [_]std.posix.pollfd{.{ .fd = out_fd, .events = std.posix.POLL.IN, .revents = 0 }};
        if ((try std.posix.poll(&pfd, @intCast(marker_wait_ms))) == 0) return error.TestTimedOut;
        const got = try std.posix.read(out_fd, line_buf[line_len .. line_len + 1]);
        if (got == 0) return error.TestUnexpectedResult;
        if (line_buf[line_len] == '\n') break;
        line_len += 1;
    }
    const g_line = line_buf[0..line_len];
    try std.testing.expect(std.mem.startsWith(u8, g_line, "G "));
    const g_pid = try testing_pid.parse(g_line[2..]);
    grandchild_pid = g_pid;
    line_len = 0;
    while (line_len < line_buf.len) {
        var pfd = [_]std.posix.pollfd{.{ .fd = out_fd, .events = std.posix.POLL.IN, .revents = 0 }};
        if ((try std.posix.poll(&pfd, @intCast(marker_wait_ms))) == 0) return error.TestTimedOut;
        const got = try std.posix.read(out_fd, line_buf[line_len .. line_len + 1]);
        if (got == 0) return error.TestUnexpectedResult;
        if (line_buf[line_len] == '\n') break;
        line_len += 1;
    }
    const d_line = line_buf[0..line_len];
    try std.testing.expectEqualStrings("D", d_line);

    // Refresh + pruneExited must adopt the grandchild before dropping the exited middle parent.
    try refreshForegroundTargetTree(&descendants, target.id.?);
    var saw_grandchild = false;
    var middle_still_present = false;
    for (descendants.processes.items) |proc| {
        if (proc.pid == g_pid) saw_grandchild = true;
        if (proc.pid == middle_pid) middle_still_present = true;
    }
    try std.testing.expect(!middle_still_present);
    try std.testing.expect(saw_grandchild);

    // Forced stop must terminate the adopted grandchild.
    forceKillForegroundTargetDescendants(&descendants);
    try expectProcessGone(g_pid);
    grandchild_pid = null;
}

test "embedded NUL: executeCommandInEnvironment rejects NUL without running" {
    if (comptime builtin.target.os.tag == .windows or builtin.target.os.tag == .wasi) return error.SkipZigTest;
    const io = io_mod.getIo();
    std.Io.Dir.accessAbsolute(io, "/bin/bash", .{}) catch return error.SkipZigTest;
    shell_snapshot.resetProcessOwnerForTest(shell_snapshot.real_capture_fn);
    defer shell_snapshot.resetProcessOwnerForTest(shell_snapshot.real_capture_fn);

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const cwd = path_buffer[0..try tmp.dir.realPath(io, &path_buffer)];

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const cfg = Config{ .max_command_output_bytes = 16 * 1024 };

    const envs = [_]command_environment.Environment{
        .{ .clean = "/bin/bash" },
        .{ .user = "/bin/bash" },
    };
    for (envs) |env| {
        const result = executeCommandInEnvironment(cfg, arena_state.allocator(), "touch before.txt\x00 && true", cwd, env);
        if (result) |_| {
            std.debug.print("executeCommandInEnvironment unexpectedly succeeded for profile {s}\n", .{@tagName(std.meta.activeTag(env))});
            return error.TestExpectedError;
        } else |err| {
            try std.testing.expectEqual(error.BadPathName, err);
        }
    }
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, "before.txt", .{}));
}

test "fuzz: foreground descendant termination decision invariants across 10000 seeded inputs" {
    var prng = std.Random.DefaultPrng.init(0x9e37_79b9_7f4a_7c15);
    const rand = prng.random();
    const requests = [_]ForegroundSessionTerminationRequest{ .none, .graceful, .force };
    for (0..10_000) |_| {
        const observed = requests[rand.uintLessThan(usize, requests.len)];
        const owner_alive = rand.boolean();
        const forced = rand.boolean();
        const started_ms = rand.intRangeAtMost(i64, -1_000_000_000, 1_000_000_000);
        const grace_ms = rand.intRangeAtMost(i64, 0, 100_000);
        const now_ms = switch (rand.uintLessThan(u8, 4)) {
            0 => started_ms - rand.intRangeAtMost(i64, 1, 100_000),
            1 => started_ms + grace_ms - 1,
            2 => started_ms + grace_ms,
            else => rand.intRangeAtMost(i64, -1_000_000_000, 1_000_000_000),
        };
        const req = foregroundRequestAtDeadline(observed, owner_alive, 0, 0, .graceful);
        const must_force_now = observed == .force or !owner_alive;
        try std.testing.expectEqual(if (must_force_now) ForegroundSessionTerminationRequest.force else .graceful, req);
        const action = decideForegroundTerminationAction(req, started_ms, forced, now_ms, grace_ms);
        try std.testing.expect(action != .begin_graceful);
        const expected: ForegroundTerminationAction = if (forced)
            .none
        else if (must_force_now)
            .force
        else if (now_ms >= started_ms and now_ms - started_ms >= grace_ms)
            .force
        else
            .none;
        try std.testing.expectEqual(expected, action);
    }
}

fn testWaitPidGone(pid: std.posix.pid_t, timeout_ms: i64) !void {
    const deadline = io_mod.milliTimestamp() + timeout_ms;
    while (true) {
        std.posix.kill(pid, @fromBackingInt(@intCast(0))) catch |err| switch (err) {
            error.ProcessNotFound => return,
            else => return err,
        };
        if (io_mod.milliTimestamp() >= deadline) return error.Timeout;
        std.Thread.yield() catch {};
    }
}

test "foreground descendant wait escalates on force cancel and keeps grace on cooperative cancel" {
    if (comptime !supports_foreground_session) return;
    const alloc = std.testing.allocator;
    const zio = io_mod.getIo();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(workspace);

    // 1. Cooperative cancel followed by force cancel while wrapper has exited
    //    leaving a grandchild that ignores TERM must escalate before 60 s grace.
    {
        const cpid_path = try std.Io.Dir.path.join(alloc, &.{ workspace, "force.cpid" });
        defer alloc.free(cpid_path);
        const script = try alloc.print(
            \\exec python3 -c '
            \\import os, signal, subprocess, sys, time
            \\cp = sys.argv[1]
            \\child = f"import os,signal,time\nsignal.signal(signal.SIGTERM,signal.SIG_IGN)\nopen({{cp!r}}+\".t\",\"w\").write(str(os.getpid()))\nos.replace({{cp!r}}+\".t\",{{cp!r}})\ntime.sleep(60)\n"
            \\p = subprocess.Popen([sys.executable, "-c", child], start_new_session=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
            \\while not os.path.exists(cp): time.sleep(0.005)
            \\def on_term(*a):
            \\ os.write(1, b"WRAPPER_EXIT\n")
            \\ os._exit(0)
            \\signal.signal(signal.SIGTERM, on_term)
            \\os.write(1, f"READY {{os.getpid()}} {{p.pid}}\n".encode())
            \\time.sleep(60)
            \\' {s}
        , .{cpid_path});
        defer alloc.free(script);

        const Probe = struct {
            ready: std.Io.Event = .unset,
            exited: std.Io.Event = .unset,
            buf: [128]u8 = undefined,
            len: usize = 0,
            wpid: std.atomic.Value(std.posix.pid_t) = .init(0),
            cpid: std.atomic.Value(std.posix.pid_t) = .init(0),
            fn onChunk(raw: *anyopaque, _: ?types.ToolLifecycleId, _: CommandOutputStream, chunk: []const u8) !void {
                const self: *@This() = @ptrCast(@alignCast(raw));
                const copy_len = @min(chunk.len, self.buf.len - self.len);
                @memcpy(self.buf[self.len..][0..copy_len], chunk[0..copy_len]);
                self.len += copy_len;
                const data = self.buf[0..self.len];
                if (!self.ready.isSet()) if (std.mem.find(u8, data, "READY ")) |idx| {
                    const rest = data[idx + "READY ".len ..];
                    if (std.mem.findScalar(u8, rest, '\n')) |nl| {
                        var it = std.mem.splitScalar(u8, rest[0..nl], ' ');
                        if (it.next()) |ws| if (std.fmt.parseInt(std.posix.pid_t, ws, 10)) |pid| self.wpid.store(pid, .seq_cst) else |_| {};
                        if (it.next()) |cs| if (std.fmt.parseInt(std.posix.pid_t, cs, 10)) |pid| self.cpid.store(pid, .seq_cst) else |_| {};
                        self.ready.set(io_mod.getIo());
                    }
                };
                if (std.mem.find(u8, data, "WRAPPER_EXIT") != null) {
                    self.exited.set(io_mod.getIo());
                }
            }
        };
        var probe: Probe = .{};
        var cancel = std.atomic.Value(bool).init(false);
        var force = std.atomic.Value(bool).init(false);
        const Runner = struct {
            cancelled: bool = false,
            err: ?anyerror = null,
            fn run(self: *@This(), a: Allocator, cmd: []const u8, ws: []const u8, c: *std.atomic.Value(bool), f: *std.atomic.Value(bool), p: *Probe) void {
                var arena = std.heap.ArenaAllocator.init(a);
                defer mem_utils.deinit_arena_ref(&arena);
                const res = executeCommand(.{
                    .max_command_output_bytes = 4096,
                    .cancel_flag = c,
                    .force_cancel_flag = f,
                    .termination_grace_ms = 60_000,
                    .timeout_ms = 120_000,
                    .output_chunk_ctx = p,
                    .on_output_chunk = Probe.onChunk,
                }, arena.allocator(), cmd, ws) catch |e| {
                    self.err = e;
                    return;
                };
                self.cancelled = res.cancelled;
            }
        };
        var runner: Runner = .{};
        const thread = try std.Thread.spawn(.{}, Runner.run, .{ &runner, alloc, script, workspace, &cancel, &force, &probe });
        var joined = false;
        defer {
            force.store(true, .seq_cst);
            cancel.store(true, .seq_cst);
            if (!joined) thread.join();
            const wpid_cleanup = probe.wpid.load(.seq_cst);
            if (wpid_cleanup > 0) std.posix.kill(wpid_cleanup, std.posix.SIG.KILL) catch {};
            const cpid_cleanup = probe.cpid.load(.seq_cst);
            if (cpid_cleanup > 0) std.posix.kill(cpid_cleanup, std.posix.SIG.KILL) catch {};
        }

        try probe.ready.waitTimeout(zio, .{ .duration = .{ .raw = .fromMilliseconds(15_000), .clock = .awake } });
        const wpid = probe.wpid.load(.seq_cst);
        try std.testing.expect(wpid > 0);
        cancel.store(true, .seq_cst);
        try probe.exited.waitTimeout(zio, .{ .duration = .{ .raw = .fromMilliseconds(15_000), .clock = .awake } });
        try testWaitPidGone(wpid, 5_000);
        const started_ms = io_mod.milliTimestamp();
        force.store(true, .seq_cst);
        thread.join();
        joined = true;
        const elapsed_ms = io_mod.milliTimestamp() - started_ms;
        try std.testing.expectEqual(@as(?anyerror, null), runner.err);
        try std.testing.expect(runner.cancelled);
        try std.testing.expect(elapsed_ms < 5_000);
        const pid = probe.cpid.load(.seq_cst);
        try std.testing.expect(pid > 0);
        try std.testing.expectError(error.ProcessNotFound, std.posix.kill(pid, @fromBackingInt(@intCast(0))));
    }

    // 2. Cooperative cancel (force stays false, owner stays alive) keeps grace
    //    so a descendant can finish a 200 ms TERM handler and write a marker.
    {
        const marker_path = try std.Io.Dir.path.join(alloc, &.{ workspace, "grace.marker" });
        defer alloc.free(marker_path);
        const script = try alloc.print(
            \\python3 -c '
            \\import os, signal, subprocess, sys, time
            \\mk = sys.argv[1]
            \\cp = mk + ".cpid"
            \\child = f"import os,signal,time\ndef h(*a):\n time.sleep(0.2)\n f=open({{mk!r}},\"w\"); f.write(\"SAVED\"); f.close()\n os._exit(0)\nsignal.signal(signal.SIGTERM,h)\nopen({{cp!r}}+\".t\",\"w\").write(str(os.getpid()))\nos.replace({{cp!r}}+\".t\",{{cp!r}})\ntime.sleep(60)\n"
            \\p = subprocess.Popen([sys.executable, "-c", child], start_new_session=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
            \\while not os.path.exists(cp): time.sleep(0.005)
            \\signal.signal(signal.SIGTERM, lambda *a: os._exit(0))
            \\os.write(1, b"READY\n")
            \\time.sleep(60)
            \\' {s}
        , .{marker_path});
        defer alloc.free(script);

        var cancel = std.atomic.Value(bool).init(false);
        var force = std.atomic.Value(bool).init(false);
        const OnReady = struct {
            cancel_flag: *std.atomic.Value(bool),
            fn onChunk(raw: *anyopaque, _: ?types.ToolLifecycleId, _: CommandOutputStream, chunk: []const u8) !void {
                const self: *@This() = @ptrCast(@alignCast(raw));
                if (std.mem.find(u8, chunk, "READY") != null) self.cancel_flag.store(true, .seq_cst);
            }
        };
        var on_ready: OnReady = .{ .cancel_flag = &cancel };
        var coop_arena = std.heap.ArenaAllocator.init(alloc);
        defer mem_utils.deinit_arena_ref(&coop_arena);
        const coop_res = try executeCommand(.{
            .max_command_output_bytes = 4096,
            .cancel_flag = &cancel,
            .force_cancel_flag = &force,
            .termination_grace_ms = 2_000,
            .timeout_ms = 15_000,
            .output_chunk_ctx = &on_ready,
            .on_output_chunk = OnReady.onChunk,
        }, coop_arena.allocator(), script, workspace);
        try std.testing.expect(coop_res.cancelled);
        var mf = try std.Io.Dir.openFileAbsolute(zio, marker_path, .{});
        defer mf.close(zio);
        const contents = try io_mod.readFileToEnd(alloc, &mf, 64);
        defer alloc.free(contents);
        try std.testing.expectEqualStrings("SAVED", contents);
    }
}

test "foreground descendant wait escalates immediately when owner liveness pipe closes" {
    if (comptime !supports_foreground_session) return;
    const alloc = std.testing.allocator;
    const zio = io_mod.getIo();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(workspace);
    const cpid_path = try std.Io.Dir.path.join(alloc, &.{ workspace, "owner.cpid" });
    defer alloc.free(cpid_path);
    const script = try alloc.print(
        \\exec python3 -c '
        \\import os, signal, subprocess, sys, time
        \\cp = sys.argv[1]
        \\child = f"import os,signal,time\nsignal.signal(signal.SIGTERM,signal.SIG_IGN)\nopen({{cp!r}}+\".t\",\"w\").write(str(os.getpid()))\nos.replace({{cp!r}}+\".t\",{{cp!r}})\ntime.sleep(60)\n"
        \\subprocess.Popen([sys.executable, "-c", child], start_new_session=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        \\while not os.path.exists(cp): time.sleep(0.005)
        \\def on_term(*a):
        \\ os.write(1, b"WRAPPER_EXIT\n")
        \\ os._exit(0)
        \\signal.signal(signal.SIGTERM, on_term)
        \\os.write(1, f"READY {{os.getpid()}}\n".encode())
        \\time.sleep(60)
        \\' {s}
    , .{cpid_path});
    defer alloc.free(script);

    const executable = try foregroundSessionExecutable(alloc);
    defer alloc.free(executable);
    const helper_argv = [_][]const u8{ executable, foreground_session_token, "none:60000", "/bin/sh", "-c", script_from_stdin_launcher };
    const spawned = try process_group.spawn(zio, .{
        .argv = &helper_argv,
        .stdin = .pipe,
        .stdout = .pipe,
        .stderr = .pipe,
        .cwd = .{ .path = workspace },
    }, .{ .supervisor = true });
    defer process_group.release(spawned.slot);
    var child = spawned.child;
    var stdin_open = true;
    var waiter_started = false;
    errdefer if (!waiter_started) {
        if (child.id) |pid| std.posix.kill(-pid, std.posix.SIG.KILL) catch {};
        _ = child.wait(zio) catch {};
    };
    try waitForForegroundSessionReady(&child, .{ .max_command_output_bytes = 4096 });
    const stdin_file = child.stdin.?;
    child.stdin = null;
    defer if (stdin_open) stdin_file.close(zio);
    var nonce: [foreground_session_failure_nonce_hex_bytes]u8 = @splat('a');
    var script_len: [foreground_session_script_length_bytes]u8 = undefined;
    std.mem.writeInt(u64, &script_len, @intCast(script.len), .little);
    try stdin_file.writeStreamingAll(zio, &nonce);
    try stdin_file.writeStreamingAll(zio, &.{foreground_session_release_byte});
    try stdin_file.writeStreamingAll(zio, &script_len);
    try stdin_file.writeStreamingAll(zio, script);

    const stdout_file = child.stdout.?;
    var buf: [256]u8 = undefined;
    var total: usize = 0;
    while (std.mem.findScalar(u8, buf[0..total], '\n') == null) {
        const n = try stdout_file.readStreaming(zio, &.{buf[total..]});
        try std.testing.expect(n > 0);
        total += n;
    }
    const ready_idx = std.mem.find(u8, buf[0..total], "READY ") orelse return error.TestUnexpectedResult;
    const ready_rest = buf[ready_idx + "READY ".len .. total];
    const ready_end = std.mem.findScalar(u8, ready_rest, '\n') orelse ready_rest.len;
    const wpid = try std.fmt.parseInt(std.posix.pid_t, std.mem.trim(u8, ready_rest[0..ready_end], " \r\n"), 10);
    errdefer std.posix.kill(wpid, std.posix.SIG.KILL) catch {};
    var cf = try std.Io.Dir.openFileAbsolute(zio, cpid_path, .{});
    defer cf.close(zio);
    const cpid_raw = try io_mod.readFileToEnd(alloc, &cf, 64);
    defer alloc.free(cpid_raw);
    const cpid = try std.fmt.parseInt(std.posix.pid_t, std.mem.trim(u8, cpid_raw, " \r\n"), 10);
    errdefer std.posix.kill(cpid, std.posix.SIG.KILL) catch {};

    try std.posix.kill(-child.id.?, std.posix.SIG.TERM);
    // Wait until wrapper prints WRAPPER_EXIT and is reaped by ChildWaiter.
    total = 0;
    while (std.mem.find(u8, buf[0..total], "WRAPPER_EXIT") == null) {
        const n = try stdout_file.readStreaming(zio, &.{buf[total..]});
        try std.testing.expect(n > 0);
        total += n;
    }
    try testWaitPidGone(wpid, 5_000);

    var waiter = ChildWaiter.init(&child);
    try waiter.start();
    waiter_started = true;
    var wait_pending = true;
    defer if (wait_pending) waiter.abort(child.id.?);
    const started_ms = io_mod.milliTimestamp();
    stdin_file.close(zio);
    stdin_open = false;
    try waiter.done.waitTimeout(zio, .{ .duration = .{ .raw = .fromMilliseconds(5_000), .clock = .awake } });
    wait_pending = false;
    _ = try waiter.awaitReady();
    const elapsed_ms = io_mod.milliTimestamp() - started_ms;
    try std.testing.expect(elapsed_ms < 5_000);
    try std.testing.expectError(error.ProcessNotFound, std.posix.kill(cpid, @fromBackingInt(@intCast(0))));
}
