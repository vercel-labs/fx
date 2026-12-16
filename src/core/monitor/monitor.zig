//! Monitors: commands an agent starts once and hears from only when they
//! print. A monitor is a managed shell command (`managed_execution.zig`) the
//! agent started with the `monitor` tool. This module owns stable `mon-N` IDs,
//! the mapping to each backing execution, `until` line matching, the 100-event
//! cap, and the events' text and pace (`event.zig`). The app's loop reads the
//! commands' output and posts each event directly to the worker's mail queue
//! (`src/core/app/app_monitor_runtime.zig`).

const std = @import("std");
const fmt_rt = @import("../shared/fmt_rt.zig");
const debug_trace = @import("../shared/debug_trace.zig");
const io_mod = @import("../shared/io.zig");
const testing_allocator = @import("../shared/testing_allocator.zig");
const text_utils = @import("../shared/text_utils.zig");
const child_env = @import("../child_env/child_env.zig");
const command_admission = @import("../permissions/command_admission.zig");
const command_contract = @import("../execution/command_contract.zig");
const command_environment = @import("../execution/command_environment.zig");
const managed_execution = @import("../execution/managed_execution.zig");
const regex = @import("../regex/regex.zig");
const sandbox_runner = @import("../runner/runner.zig");

const event_mod = @import("event.zig");
const schedule_mod = @import("schedule.zig");

const Allocator = std.mem.Allocator;

pub const event = event_mod;
pub const schedule = schedule_mod;
pub const saved = @import("saved.zig");
pub const output_log = @import("output_log.zig");
pub const menu = @import("menu.zig");

/// The browser shell can return a result but cannot keep a process running.
pub const supported = !@import("../hosts/target.zig").is_wasm;

/// The most monitors one agent runs at once.
pub const max_monitors = saved.max_entries;

/// The most recently ended monitors retained for menu inspection and restart.
pub const max_history = saved.max_history;

/// Upper bound on total rows returned by `Registry.snapshotMenuRows`.
pub const max_menu_rows: usize = max_monitors + max_history;

/// The most events one monitor emits before ending itself.
pub const max_events: u32 = event_mod.max_events;

/// Remaining events at which a monitor emits its one-time low-events warning.
pub const low_events_warning_remaining: u32 = 10;

/// Maximum bytes of bounded, terminal-safe latest output kept in memory per monitor (R3.7, R4.6).
pub const max_latest_output_bytes = saved.max_preview_bytes;

/// Maximum trailing bytes inspected when building `Item.latest_output` so a
/// multi-MiB burst never causes a full scan for a 1 KiB preview.
const latest_output_scan_bytes: usize = max_latest_output_bytes * 4;

/// Maximum trailing lines kept in `Item.latest_output`.
pub const max_latest_output_lines: usize = 6;

/// Maximum unposted monitor warning notices buffered per registry (R3.7).
pub const max_pending_notices: usize = 32;
/// Bounded synchronous save attempts before confirming a stop or pre-launch transition.
pub const stop_save_max_attempts: u8 = 3;

/// Bounded periodic background save retries per registry version.
pub const periodic_save_max_retries: u8 = 5;

/// Origin metadata captured at start time and preserved in v2 snapshots.
pub const OriginMeta = struct {
    started_at_ms: i64 = 0,
    workspace_root: ?[]const u8 = null,
    placement: ?command_environment.Placement = null,
    placement_profile: ?[]const u8 = null,
    pending_launch: bool = false,
};

/// Active backing execution info captured before clean shutdown.
pub const ActiveExec = struct {
    id: []u8,
    kind: SourceKind,
    exec_id: []u8,

    pub fn deinit(self: ActiveExec, alloc: Allocator) void {
        alloc.free(self.id);
        alloc.free(self.exec_id);
    }
};

/// Result of a synchronous snapshot save (`Registry.persistNow`).
/// Distinguishes confirmed saves from unsaved conversations, read-only
/// records, skipped/mismatched/released sessions, and I/O failures.
pub const PersistResult = union(enum) {
    saved: usize,
    unsaved_session,
    read_only,
    skipped,
    failed: anyerror,
};

/// A monitor's or its backing execution's id as a trace writes it. A trace
/// (`debug_trace`: `FX_TRACE_LOG`, `FX_TRACE_STDERR`) can leave the machine in
/// a person's report, so it holds no label, command, or prompt text: `mon-N`
/// and `shell-N` show as they are, and any other id, such as one an older fx
/// made from a label and a saved session still holds, shows as `mon-?`.
pub fn traceId(id: []const u8) TraceId {
    return .{ .id = id };
}

pub const TraceId = struct {
    id: []const u8,

    pub fn format(self: TraceId, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        const shown = if (isNumberedId(self.id, "mon-") or isNumberedId(self.id, "shell-")) self.id else masked_trace_id;
        try writer.writeAll(shown);
    }
};

/// What a trace writes for an id that is not `mon-N` or `shell-N`.
pub const masked_trace_id = "mon-?";

/// Whether `id` is `prefix` and then 1 to 20 decimal digits.
fn isNumberedId(id: []const u8, prefix: []const u8) bool {
    if (!std.mem.startsWith(u8, id, prefix)) return false;
    const digits = id[prefix.len..];
    if (digits.len == 0 or digits.len > 20) return false;
    for (digits) |byte| if (!std.ascii.isDigit(byte)) return false;
    return true;
}

/// The output of a monitor's command that the loop has not read yet, at most.
/// The loop reads about once a second, and a read can come two seconds late
/// near an event, so this bounds how fast a command can print and still reach
/// the file whole. A burst past it keeps its first and last halves.
pub const max_unread_output_bytes: usize = 1024 * 1024;

/// What a monitor keeps of its command's output between two events. The file
/// holds all of it (`output_log`), so what does not fit here only misses the
/// next event's words.
pub const max_pending_bytes: usize = 64 * 1024;

/// The longest incomplete line buffered for `until` matching across reads.
pub const max_until_line_bytes: usize = 64 * 1024;

/// The least time between two events of one monitor. `FX_TEST_MONITOR_GAP_MS`
/// shortens it, to 100 ms at least, so a test need not wait ten seconds.
pub fn gapMs() i64 {
    const text = io_mod.getenv("FX_TEST_MONITOR_GAP_MS") orelse return event_mod.min_gap_ms;
    const ms = std.fmt.parseInt(i64, text, 10) catch return event_mod.min_gap_ms;
    return if (ms < 100) event_mod.min_gap_ms else ms;
}

/// Effective schedule interval in milliseconds. `FX_TEST_MONITOR_EVERY_MS`
/// overrides parsed valid intervals (down to 100 ms) so E2E tests validate
/// real `30s`..`30d` inputs without waiting 30 seconds per tick.
pub fn effectiveIntervalMs(parsed_ms: i64) i64 {
    const text = io_mod.getenv("FX_TEST_MONITOR_EVERY_MS") orelse return parsed_ms;
    const ms = std.fmt.parseInt(i64, text, 10) catch return parsed_ms;
    return if (ms < 100) parsed_ms else ms;
}

/// Per-run timeout for scheduled commands (60 seconds in production).
/// `FX_TEST_MONITOR_RUN_TIMEOUT_MS` shortens it (down to 100 ms) for E2E tests.
pub fn runTimeoutMs() usize {
    const text = io_mod.getenv("FX_TEST_MONITOR_RUN_TIMEOUT_MS") orelse return schedule_mod.run_timeout_ms;
    const ms = std.fmt.parseInt(usize, text, 10) catch return schedule_mod.run_timeout_ms;
    return if (ms < 100) schedule_mod.run_timeout_ms else ms;
}

/// How often the loop looks at its monitors: once a second, or faster when a
/// test shortens the event gap, schedule interval, or run timeout.
pub fn pollGapMs() i64 {
    var poll = @min(event_mod.poll_gap_ms, gapMs());
    poll = @min(poll, effectiveIntervalMs(poll));
    const timeout_i64: i64 = @intCast(@min(runTimeoutMs(), @as(usize, @intCast(event_mod.poll_gap_ms))));
    poll = @min(poll, timeout_i64);
    return @max(poll, 100);
}

pub const SourceKind = saved.EntryKind;

pub const Status = enum { running, stopping, paused, ended };

pub const StopReason = saved.StopReason;
const EndedItem = saved.EndedItem;

pub const AdmissionAction = enum {
    resume_stream,
    resume_scheduled,
    resume_reminder,
    restart,
    change_interval,
};

/// Typed deferred control request queued on the owning monitor registry during
/// input and executed on that owner's main-loop tick (R2.1).
pub const DeferredAction = union(enum) {
    admission: AdmissionRequest,
    check_now: []const u8,
    confirm_stop: []const u8,

    pub fn deinit(self: DeferredAction, alloc: Allocator) void {
        switch (self) {
            .admission => |req| req.deinit(alloc),
            .check_now, .confirm_stop => |id| alloc.free(id),
        }
    }

    pub fn monitorId(self: DeferredAction) []const u8 {
        return switch (self) {
            .admission => |req| req.monitor_id,
            .check_now, .confirm_stop => |id| id,
        };
    }

    pub fn clone(self: DeferredAction, alloc: Allocator) Allocator.Error!DeferredAction {
        return switch (self) {
            .admission => |req| .{ .admission = try req.clone(alloc) },
            .check_now => |id| .{ .check_now = try alloc.dupe(u8, id) },
            .confirm_stop => |id| .{ .confirm_stop = try alloc.dupe(u8, id) },
        };
    }
};

/// Typed request for control actions that require a fresh permission check.
/// Carries only the monitor definition. The caller must obtain fresh authority.
/// Caller owns all slices and frees with `deinit(alloc)`.
pub const AdmissionRequest = struct {
    action: AdmissionAction,
    monitor_id: []u8,
    kind: SourceKind,
    label: []u8,
    body: []u8,
    start_args_json: ?[]u8 = null,
    current_every: ?[]u8 = null,
    requested_every: ?[]u8 = null,
    requested_every_ms: ?i64 = null,
    until_pattern: ?[]u8 = null,

    pub fn deinit(self: AdmissionRequest, alloc: Allocator) void {
        alloc.free(self.monitor_id);
        alloc.free(self.label);
        alloc.free(self.body);
        if (self.start_args_json) |raw| alloc.free(raw);
        if (self.current_every) |v| alloc.free(v);
        if (self.requested_every) |v| alloc.free(v);
        if (self.until_pattern) |v| alloc.free(v);
    }

    pub fn clone(self: AdmissionRequest, alloc: Allocator) Allocator.Error!AdmissionRequest {
        const monitor_id = try alloc.dupe(u8, self.monitor_id);
        errdefer alloc.free(monitor_id);
        const label = try alloc.dupe(u8, self.label);
        errdefer alloc.free(label);
        const body = try alloc.dupe(u8, self.body);
        errdefer alloc.free(body);
        const raw_args = if (self.start_args_json) |raw| try alloc.dupe(u8, raw) else null;
        errdefer if (raw_args) |raw| alloc.free(raw);
        const current_every: ?[]u8 = if (self.current_every) |v| try alloc.dupe(u8, v) else null;
        errdefer if (current_every) |v| alloc.free(v);
        const requested_every: ?[]u8 = if (self.requested_every) |v| try alloc.dupe(u8, v) else null;
        errdefer if (requested_every) |v| alloc.free(v);
        const until_pattern: ?[]u8 = if (self.until_pattern) |v| try alloc.dupe(u8, v) else null;
        errdefer if (until_pattern) |v| alloc.free(v);
        return .{
            .action = self.action,
            .monitor_id = monitor_id,
            .kind = self.kind,
            .label = label,
            .body = body,
            .start_args_json = raw_args,
            .current_every = current_every,
            .requested_every = requested_every,
            .requested_every_ms = self.requested_every_ms,
            .until_pattern = until_pattern,
        };
    }
};

pub const PauseOutcome = struct {
    id: []u8,
    err_name: ?[]u8 = null,

    pub fn deinit(self: PauseOutcome, alloc: Allocator) void {
        alloc.free(self.id);
        if (self.err_name) |err| alloc.free(err);
    }
};

pub const StoppingExec = struct {
    id: []u8,
    exec_id: []u8,

    pub fn deinit(self: StoppingExec, alloc: Allocator) void {
        alloc.free(self.id);
        alloc.free(self.exec_id);
    }
};

pub const PauseResult = union(enum) {
    not_found,
    already_paused,
    already_stopping,
    paused,
    stopping: struct {
        kind: SourceKind,
        stop_exec_id: []u8,
    },

    pub fn deinit(self: PauseResult, alloc: Allocator) void {
        switch (self) {
            .stopping => |s| alloc.free(s.stop_exec_id),
            .not_found, .already_paused, .already_stopping, .paused => {},
        }
    }
};

pub const ResumeResult = union(enum) {
    not_found,
    not_paused,
    stopping,
    needs_admission: AdmissionRequest,

    pub fn deinit(self: ResumeResult, alloc: Allocator) void {
        switch (self) {
            .needs_admission => |req| req.deinit(alloc),
            .not_found, .not_paused, .stopping => {},
        }
    }
};

pub const CheckNowResult = union(enum) {
    not_found,
    not_scheduled,
    paused,
    stopping,
    already_running,
    missing_run_config,
    launch: ScheduledLaunch,

    pub fn deinit(self: *CheckNowResult, alloc: Allocator) void {
        switch (self.*) {
            .launch => |*l| l.deinit(alloc),
            else => {},
        }
    }
};

/// Ownership-transferred batch of deferred actions drained with the registry's
/// own allocator (no clone, no allocation on drain).
pub const DrainedActions = struct {
    list: std.ArrayList(DeferredAction) = .empty,
    alloc: Allocator,

    pub fn items(self: *const DrainedActions) []const DeferredAction {
        return self.list.items;
    }

    pub fn deinit(self: *DrainedActions) void {
        for (self.list.items) |act| act.deinit(self.alloc);
        self.list.deinit(self.alloc);
    }
};

pub const RestartCheck = enum { ok, not_found, at_capacity };

pub const IntervalApplyCheck = enum { ok, not_found, stopping, run_active };

pub const ChangeIntervalResult = union(enum) {
    not_found,
    not_schedulable,
    stopping,
    run_active,
    invalid_format,
    out_of_range,
    unchanged,
    needs_admission: AdmissionRequest,

    pub fn deinit(self: ChangeIntervalResult, alloc: Allocator) void {
        switch (self) {
            .needs_admission => |req| req.deinit(alloc),
            else => {},
        }
    }
};

pub const RestartResult = union(enum) {
    not_found,
    at_capacity,
    needs_admission: AdmissionRequest,

    pub fn deinit(self: RestartResult, alloc: Allocator) void {
        switch (self) {
            .needs_admission => |req| req.deinit(alloc),
            .not_found, .at_capacity => {},
        }
    }
};

/// Borrowed execution settings captured at `start` for a scheduled command.
pub const RunConfigInput = struct {
    cwd: []const u8,
    environment: command_environment.Environment,
    authority: command_admission.CommandExecutionAuthority,
    sandbox: ?*const sandbox_runner.Launch = null,
    identity: child_env.Identity = .{},
    command_artifact_dir: ?[]const u8 = null,
    shell_grant_epoch: u64 = 0,
};

/// Owned copy of the `start`-time approval, runner, sandbox, and shell epoch
/// reused on every subsequent run of a scheduled command monitor.
pub const StoredRunConfig = struct {
    arena: std.heap.ArenaAllocator,
    cwd: []const u8,
    environment: command_environment.Environment,
    authority: command_admission.CommandExecutionAuthority,
    sandbox: ?sandbox_runner.Launch = null,
    identity: child_env.Identity = .{},
    command_artifact_dir: ?[]const u8 = null,
    shell_grant_epoch: u64 = 0,

    pub fn cloneFrom(backing: Allocator, src: RunConfigInput) Allocator.Error!StoredRunConfig {
        var arena = std.heap.ArenaAllocator.init(backing);
        errdefer arena.deinit();
        const a = arena.allocator();
        const cwd = try a.dupe(u8, src.cwd);
        const environment = try cloneEnvironment(a, src.environment);
        const authority = try cloneAuthority(a, src.authority);
        const sandbox = if (src.sandbox) |sb| try sandbox_runner.duplicateLaunch(sb, a) else null;
        const identity = try cloneIdentity(a, src.identity);
        const command_artifact_dir = if (src.command_artifact_dir) |dir| try a.dupe(u8, dir) else null;
        return .{
            .arena = arena,
            .cwd = cwd,
            .environment = environment,
            .authority = authority,
            .sandbox = sandbox,
            .identity = identity,
            .command_artifact_dir = command_artifact_dir,
            .shell_grant_epoch = src.shell_grant_epoch,
        };
    }

    pub fn deinit(self: *StoredRunConfig) void {
        self.arena.deinit();
    }

    pub fn toInput(self: *const StoredRunConfig) RunConfigInput {
        return .{
            .cwd = self.cwd,
            .environment = self.environment,
            .authority = self.authority,
            .sandbox = if (self.sandbox) |*sb| sb else null,
            .identity = self.identity,
            .command_artifact_dir = self.command_artifact_dir,
            .shell_grant_epoch = self.shell_grant_epoch,
        };
    }
};

fn cloneEnvironment(alloc: Allocator, env: command_environment.Environment) Allocator.Error!command_environment.Environment {
    return switch (env) {
        .legacy => .legacy,
        .workspace_clean => .workspace_clean,
        .clean => |path| .{ .clean = try alloc.dupe(u8, path) },
        .user => |path| .{ .user = try alloc.dupe(u8, path) },
    };
}

fn cloneFingerprint(alloc: Allocator, fp: command_admission.AdmissionFingerprint) Allocator.Error!command_admission.AdmissionFingerprint {
    return .{
        .command = try alloc.dupe(u8, fp.command),
        .resolved_cwd = try alloc.dupe(u8, fp.resolved_cwd),
        .target_os = fp.target_os,
        .environment = try cloneEnvironment(alloc, fp.environment),
        .execution_mode = fp.execution_mode,
        .placement = fp.placement,
        .placement_profile = if (fp.placement_profile) |prof| try alloc.dupe(u8, prof) else null,
        .monitor_kind = fp.monitor_kind,
        .monitor_every = if (fp.monitor_every) |every| try alloc.dupe(u8, every) else null,
    };
}

fn cloneAuthority(alloc: Allocator, auth: command_admission.CommandExecutionAuthority) Allocator.Error!command_admission.CommandExecutionAuthority {
    return switch (auth) {
        .direct_only => |fp| .{ .direct_only = try cloneFingerprint(alloc, fp) },
        .shell_allowed => |allowed| .{ .shell_allowed = .{
            .fingerprint = try cloneFingerprint(alloc, allowed.fingerprint),
            .source = allowed.source,
            .grant_epoch = allowed.grant_epoch,
        } },
    };
}

fn cloneIdentity(alloc: Allocator, id: child_env.Identity) Allocator.Error!child_env.Identity {
    return .{
        .session_id = if (id.session_id) |value| try alloc.dupe(u8, value) else null,
        .agent = if (id.agent) |value| try alloc.dupe(u8, value) else null,
        .parent_session_id = if (id.parent_session_id) |value| try alloc.dupe(u8, value) else null,
    };
}

/// One running monitor. Strings, compiled regex, and stored run config are owned
/// by the registry.
pub const Item = struct {
    kind: SourceKind = .stream,
    /// Stable monitor ID minted by the registry, such as `mon-3`.
    id: []u8,
    /// Active backing `managed_execution` ID, such as `shell-7`, or empty when
    /// a scheduled command is between runs or for a reminder.
    exec_id: []u8,
    label: []u8,
    command: []u8,
    /// Optional `until` regex source text and compiled program.
    until_pattern: ?[]u8 = null,
    until_regex: ?regex.Regex = null,
    /// Schedule interval string (`5m`, `1d`) and effective interval in ms.
    every_text: ?[]u8 = null,
    every_ms: i64 = 0,
    /// Wall-clock epoch ms when this monitor was originally started.
    started_at_ms: i64 = 0,
    /// Wall-clock epoch ms of the next scheduled launch or reminder firing.
    next_run_ms: ?i64 = null,
    /// Reminder prompt text (non-null only for `.reminder`).
    prompt: ?[]u8 = null,
    /// Raw start arguments JSON for `.reminder`, used to re-check live
    /// saved-session permission rules on each firing and readmission.
    start_args_json: ?[]u8 = null,
    /// Baseline of the last completed non-timeout scheduled command run.
    baseline: ?schedule_mod.RunFingerprint = null,
    first_run_done: bool = false,
    /// Reused approval, runner, sandbox, and shell epoch for scheduled runs.
    run_config: ?StoredRunConfig = null,
    /// Workspace root where the monitor was created.
    workspace_root: ?[]u8 = null,
    /// Original sandbox placement and profile for command monitors.
    placement: ?command_environment.Placement = null,
    placement_profile: ?[]u8 = null,
    /// Whether this monitor is paused (kept in registry/snapshot, never polled).
    paused: bool = false,
    pause_reason: ?[]u8 = null,
    /// True while a stream or scheduled command execution is active or pending
    /// settlement; cleared only after confirmed stop or completed run.
    in_flight: bool = false,
    last_event_ms: ?i64 = null,
    last_hash: ?u64 = null,
    /// Events emitted by this monitor (each posted immediately to the worker).
    events_emitted: u32 = 0,
    /// Output read since the last event, up to `max_pending_bytes`, for the
    /// next event to carry (streaming monitors only).
    pending: std.ArrayList(u8) = .empty,
    /// Trailing incomplete line buffered across reads for `until` matching.
    partial_line: std.ArrayList(u8) = .empty,
    /// Set when an unterminated line exceeds `max_until_line_bytes`.
    partial_overflow: bool = false,
    /// Explicitly verified safe to stop and restart across an automatic
    /// upgrade by the recovery layer. Never inferred from command text or
    /// saved record fields alone.
    restart_safe: bool = false,
    /// True while a pause-initiated stop waits on the active `exec_id` to exit.
    stopping: bool = false,
    stop_error: ?[]u8 = null,
    /// Wall-clock epoch ms of the latest completed check, stream output read, or reminder firing.
    last_check_ms: ?i64 = null,
    /// Exit code of the latest completed non-timeout scheduled command run.
    last_exit_code: ?i64 = null,
    /// Whether the latest completed scheduled command run timed out.
    last_timed_out: bool = false,
    /// Bounded, terminal-safe preview of the latest command output retained in memory (R3.7, R4.6).
    latest_output: ?[]u8 = null,
    /// Whether `mon-N.log` has been written for this monitor in the active session.
    has_log_file: bool = false,
    /// Whether the one-time 10/100 remaining events warning has been emitted.
    low_events_warned: bool = false,
    /// Fingerprint of the latest failure/timeout notice emitted, cleared on exit 0.
    last_notice_fingerprint: ?u64 = null,
};

pub const NoticePriority = enum(u8) {
    low_events = 1,
    failed = 2,
    timed_out = 3,
    unexpected_stop = 4,
};

pub const UnexpectedStop = union(enum) {
    exit_code: i64,
    signal: u32,
    unknown,
    event_limit,
    policy_denied: []u8,

    pub fn deinit(self: UnexpectedStop, alloc: Allocator) void {
        switch (self) {
            .policy_denied => |reason| alloc.free(reason),
            else => {},
        }
    }
};

pub const NoticeKind = union(enum) {
    low_events: u32,
    failed: i64,
    timed_out: usize,
    unexpected_stop: UnexpectedStop,

    pub fn priority(self: NoticeKind) NoticePriority {
        return switch (self) {
            .low_events => .low_events,
            .failed => .failed,
            .timed_out => .timed_out,
            .unexpected_stop => .unexpected_stop,
        };
    }

    pub fn deinit(self: NoticeKind, alloc: Allocator) void {
        switch (self) {
            .unexpected_stop => |stop| stop.deinit(alloc),
            else => {},
        }
    }
};

/// Visible warning notice produced by a monitor transition. Owned by the
/// registry allocator and transferred to the caller via `Registry.takeNotices`.
pub const Notice = struct {
    monitor_id: []u8,
    label: []u8,
    kind: NoticeKind,
    fingerprint: u64,

    pub fn deinit(self: Notice, alloc: Allocator) void {
        alloc.free(self.monitor_id);
        alloc.free(self.label);
        self.kind.deinit(alloc);
    }
};

/// Owned batch transferred out of `Registry.takeNotices` without cloning.
/// Free with `deinit(registry.alloc)`.
pub const NoticeBatch = struct {
    list: std.ArrayList(Notice) = .empty,

    pub fn items(self: NoticeBatch) []const Notice {
        return self.list.items;
    }

    pub fn deinit(self: *NoticeBatch, alloc: Allocator) void {
        for (self.list.items) |notice| notice.deinit(alloc);
        self.list.deinit(alloc);
        self.list = .empty;
    }
};

/// One active streaming monitor eligible to drain before an automatic upgrade.
pub const UpgradeCandidate = struct {
    monitor_id: []u8,
    exec_id: []u8,

    pub fn deinit(self: UpgradeCandidate, alloc: Allocator) void {
        alloc.free(self.monitor_id);
        alloc.free(self.exec_id);
    }
};

/// Why a registry's monitors cannot be drained for an automatic upgrade.
pub const UpgradeBlockReason = enum {
    unsaved_session,
    unsaved_changes,
    unconsumed_events,
    unsafe_stream,
    in_flight_schedule,
    read_only_record,
};

/// Owned copy of one active (non-paused) streaming monitor's readmission metadata.
/// Free with `deinit`.
pub const ActiveStreamMeta = struct {
    id: []u8,
    exec_id: []u8,
    label: []u8,
    command: []u8,
    until: ?[]u8 = null,
    workspace_root: ?[]u8 = null,
    placement: ?command_environment.Placement = null,
    placement_profile: ?[]u8 = null,
    events_emitted: u32 = 0,

    pub fn deinit(self: ActiveStreamMeta, alloc: Allocator) void {
        alloc.free(self.id);
        alloc.free(self.exec_id);
        alloc.free(self.label);
        alloc.free(self.command);
        if (self.until) |v| alloc.free(v);
        if (self.workspace_root) |v| alloc.free(v);
        if (self.placement_profile) |v| alloc.free(v);
    }
};

/// Typed snapshot of active streaming monitors for automatic upgrade readiness.
/// Owned by the allocator passed to `Registry.upgradeCandidateSnapshot`; free
/// with `deinit`.
pub const UpgradeCandidateSnapshot = struct {
    session_id: ?[]u8 = null,
    saved_version: u64 = 0,
    block_reason: ?UpgradeBlockReason = null,
    candidates: []UpgradeCandidate = &.{},

    pub fn deinit(self: *UpgradeCandidateSnapshot, alloc: Allocator) void {
        if (self.session_id) |sid| alloc.free(sid);
        for (self.candidates) |candidate| candidate.deinit(alloc);
        if (self.candidates.len > 0) alloc.free(self.candidates);
        self.* = .{};
    }

    pub fn isBlocked(self: *const UpgradeCandidateSnapshot) bool {
        return self.block_reason != null;
    }

    pub fn hasEligibleStreams(self: *const UpgradeCandidateSnapshot) bool {
        return self.block_reason == null and self.candidates.len > 0;
    }
};

/// Formats a terminal-safe visible transcript warning body for `notice`.
/// Failed/timed-out scheduled checks explicitly state they retry on schedule so
/// they stay distinct from stopped watches. Caller owns the returned slice.
pub fn formatNoticeBody(alloc: Allocator, notice: Notice) Allocator.Error![]u8 {
    var safe_label = try text_utils.encodeTerminalSafeInline(alloc, notice.label, 64);
    defer safe_label.deinit(alloc);
    return switch (notice.kind) {
        .low_events => |rem| fmt_rt.allocPrint(alloc, "Monitor {s} ({s}) has {d}/{d} events remaining.", .{ notice.monitor_id, safe_label.bytes, rem, max_events }),
        .failed => |code| fmt_rt.allocPrint(alloc, "Monitor {s} ({s}) check failed (exit {d}); retrying on schedule.", .{ notice.monitor_id, safe_label.bytes, code }),
        .timed_out => |timeout_ms| blk: {
            var dur_buf: [32]u8 = undefined;
            const dur = if (timeout_ms >= 1000 and timeout_ms % 1000 == 0)
                std.mem.print(&dur_buf, "{d}s", .{timeout_ms / 1000}) catch "60s"
            else
                std.mem.print(&dur_buf, "{d}ms", .{timeout_ms}) catch "60000ms";
            break :blk fmt_rt.allocPrint(alloc, "Monitor {s} ({s}) check timed out after {s}; retrying on schedule.", .{ notice.monitor_id, safe_label.bytes, dur });
        },
        .unexpected_stop => |stop| switch (stop) {
            .exit_code => |code| fmt_rt.allocPrint(alloc, "Monitor {s} ({s}) stopped unexpectedly (exit {d}).", .{ notice.monitor_id, safe_label.bytes, code }),
            .signal => |sig| fmt_rt.allocPrint(alloc, "Monitor {s} ({s}) stopped unexpectedly (signal {d}).", .{ notice.monitor_id, safe_label.bytes, sig }),
            .unknown => fmt_rt.allocPrint(alloc, "Monitor {s} ({s}) stopped unexpectedly.", .{ notice.monitor_id, safe_label.bytes }),
            .event_limit => fmt_rt.allocPrint(alloc, "Monitor {s} ({s}) stopped after reaching {d} events.", .{ notice.monitor_id, safe_label.bytes, max_events }),
            .policy_denied => |reason| blk: {
                var safe_reason = try text_utils.encodeTerminalSafeInline(alloc, reason, 128);
                defer safe_reason.deinit(alloc);
                break :blk fmt_rt.allocPrint(alloc, "Monitor {s} ({s}) stopped: {s}.", .{ notice.monitor_id, safe_label.bytes, safe_reason.bytes });
            },
        },
    };
}

/// A copy of what the loop needs about one monitor.
pub const Seen = struct {
    kind: SourceKind,
    id: []u8,
    exec_id: []u8,
    label: []u8,
    last_event_ms: ?i64,
    next_run_ms: ?i64,
    start_args_json: ?[]u8 = null,

    pub fn deinit(self: Seen, alloc: Allocator) void {
        alloc.free(self.id);
        alloc.free(self.exec_id);
        alloc.free(self.label);
        if (self.start_args_json) |args| alloc.free(args);
    }
};

/// Owned plan returned by `Registry.beginScheduledLaunch` so the app loop can
/// verify policy and spawn a fresh 60s `managed_execution` outside the lock.
pub const ScheduledLaunch = struct {
    command: []u8,
    label: []u8,
    run_config: StoredRunConfig,

    pub fn deinit(self: *ScheduledLaunch, alloc: Allocator) void {
        alloc.free(self.command);
        alloc.free(self.label);
        self.run_config.deinit();
    }
};

/// Why a read produced no event.
pub const SkipReason = enum { blank, repeat, queue_full, baseline_ok, unchanged };

/// Why a monitor ended during `ingest`, `completeScheduledRun`, or `fireReminder`.
pub const EndReason = enum { until, event_limit, command_ended, policy_denied };

/// What the app loop should do after `Registry.ingest` evaluates one read.
/// Owned by the allocator passed to `ingest`; free with `deinit`.
pub const IngestResult = union(enum) {
    /// Monitor was removed (for example by a concurrent `stop`) before ingest ran.
    gone,
    /// Command still runs and the 10-second gap has not elapsed; output buffered.
    buffered,
    /// Output produced no event (blank, repeat, or worker queue full).
    skipped: SkipReason,
    /// Post one ordinary event (`.message`, using the caller's reserved queue slot).
    post_event: struct {
        label: []u8,
        body: []u8,
        more_lines: usize,
    },
    /// Monitor ended and was removed from the registry; post final event (`.report`).
    post_final: struct {
        label: []u8,
        body: []u8,
        more_lines: usize,
        reason: EndReason,
        /// Backing execution to stop asynchronously when non-null.
        stop_exec_id: ?[]u8,
    },

    pub fn deinit(self: IngestResult, alloc: Allocator) void {
        switch (self) {
            .gone, .buffered, .skipped => {},
            .post_event => |ev| {
                alloc.free(ev.label);
                alloc.free(ev.body);
            },
            .post_final => |ev| {
                alloc.free(ev.label);
                alloc.free(ev.body);
                if (ev.stop_exec_id) |exec_id| alloc.free(exec_id);
            },
        }
    }
};

/// Where to anchor line scroll once an async log page lands in the viewer.
pub const LogAnchor = enum { head, tail };

/// Completed background log-page load transferred from `Registry` to the UI
/// main loop via `takeCompletedLogLoad`. Free with `deinit(registry.alloc)`.
pub const CompletedLogLoad = struct {
    request_id: u64,
    anchor: LogAnchor,
    result: output_log.PageResult,

    pub fn deinit(self: CompletedLogLoad, alloc: Allocator) void {
        self.result.deinit(alloc);
    }
};

/// A snapshot of active monitors and the monotonic counter to save to disk.
pub const Change = struct {
    next_id: u64,
    entries: []saved.Entry,
    recent: []EndedItem = &.{},

    pub fn deinit(self: Change, alloc: Allocator) void {
        freeEntries(alloc, self.entries);
        alloc.free(self.entries);
        for (self.recent) |entry| freeEndedItem(alloc, entry);
        alloc.free(self.recent);
    }
};

/// One agent's monitors. The tool adds and removes on the agent's worker
/// thread; the main loop reads, ingests, and saves. Every call takes the
/// registry's lock and releases it before returning.
pub const Registry = struct {
    alloc: Allocator = std.heap.c_allocator,
    mutex: std.Io.Mutex = .init,
    /// Serializes snapshot disk writes across worker tool stops and main-loop
    /// saves without holding `mutex` across file I/O. Lock order: `save_mutex`
    /// outer, `mutex` inner.
    save_mutex: std.Io.Mutex = .init,
    items: std.ArrayList(Item) = .empty,
    /// Bounded recent ended monitors (newest first, at most `max_history`).
    history: std.ArrayList(EndedItem) = .empty,
    /// Settled pause-stop outcomes waiting for the main loop to report.
    pause_outcomes: std.ArrayList(PauseOutcome) = .empty,
    /// Owner-bound deferred control actions queued on input and drained on tick.
    pending_actions: std.ArrayList(DeferredAction) = .empty,
    /// Monotonic counter for `mon-N` IDs within the active session.
    next_id: u64 = 1,
    last_poll_ms: i64 = 0,
    /// Counts each add and remove, so the loop saves the record only when it
    /// changed (`takeChange`).
    version: u64 = 0,
    saved_version: u64 = 0,
    /// What the agent reads after a restart that ended its monitors, until the
    /// loop posts it. Owned.
    restart_note: ?[]u8 = null,
    last_note_ms: i64 = 0,
    last_save_ms: i64 = 0,
    /// How many monitors the footer last showed (`takeCountChange`).
    shown_count: usize = 0,
    /// Bumped whenever monitors start, stop, or emit an event (`takeMenuChange`).
    menu_revision: u64 = 0,
    shown_menu_revision: u64 = 0,
    shown_menu_version: u64 = 0,
    /// The session whose monitors these are, so a switch to another session
    /// (`/new`, `/resume`) is noticed (`followSession`). Owned.
    session: ?[]u8 = null,
    /// The conversation whose monitors these are, so a `/new` or `/clear`
    /// between two conversations that save no session is noticed too.
    conversation: u64 = 0,
    /// Bounded queue of visible monitor warning notices waiting for the loop to emit.
    pending_notices: std.ArrayList(Notice) = .empty,
    /// Monotonic token and single-slot mailbox for async `/monitor` View log loads.
    log_request_seq: u64 = 0,
    active_log_request_id: u64 = 0,
    completed_log_load: ?CompletedLogLoad = null,
    /// Set when the opened session's monitor record uses a newer or malformed
    /// schema we must not rewrite or delete (RULES.md R3.5).
    read_only_record: bool = false,
    /// Set once `releaseSession` runs right before `closeV2Session` drops the
    /// session's exclusive writer lock, preventing late writes after unlock (R3.6).
    session_released: bool = false,
    /// Latched after the first save failure in a streak so the user sees one
    /// warning notice rather than one every second until saves recover.
    save_failure_reported: bool = false,
    /// Counts failed periodic background saves for `periodic_save_failed_version`.
    periodic_save_failures: u8 = 0,
    periodic_save_failed_version: u64 = 0,
    /// Number of `persistNow` disk writes currently executing. Checked
    /// lock-free by upgrade readiness so pending writes block without waiting
    /// on `save_mutex` on the input/render loop (R2.1).
    active_saves: std.atomic.Value(usize) = .init(0),

    pub const AddError = error{ TooManyMonitors, InvalidUntil, UntilTooLong, OutOfMemory };
    pub const RestoreError = error{ TooManyMonitors, DuplicateId, InvalidId, InvalidSchedule, InvalidUntil, UntilTooLong, EventLimitReached, OutOfMemory };

    pub fn deinit(self: *Registry) void {
        for (self.items.items) |item| freeItem(self.alloc, item);
        self.items.deinit(self.alloc);
        for (self.history.items) |entry| freeEndedItem(self.alloc, entry);
        self.history.deinit(self.alloc);
        for (self.pause_outcomes.items) |outcome| outcome.deinit(self.alloc);
        self.pause_outcomes.deinit(self.alloc);
        if (self.pending_actions.items.len > 0) {
            debug_trace.logf("monitor", "event=control_dropped count={d} reason=shutdown", .{self.pending_actions.items.len});
            for (self.pending_actions.items) |action| action.deinit(self.alloc);
        }
        self.pending_actions.deinit(self.alloc);
        for (self.pending_notices.items) |notice| notice.deinit(self.alloc);
        self.pending_notices.deinit(self.alloc);
        if (self.completed_log_load) |load| load.deinit(self.alloc);
        self.completed_log_load = null;
        if (self.restart_note) |text| self.alloc.free(text);
        if (self.session) |id| self.alloc.free(id);
    }

    /// Raises the next minted `mon-N` number to at least `min_next`, so a
    /// resumed session never collides with IDs or logs from before a restart.
    pub fn raiseNextId(self: *Registry, min_next: u64) void {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (min_next > self.next_id) self.next_id = min_next;
    }

    /// Registers a running command under a newly minted `mon-N` ID. An empty
    /// `until_pattern` counts as no `until`. Caller owns the returned ID copy
    /// allocated with `alloc`.
    pub fn add(
        self: *Registry,
        alloc: Allocator,
        exec_id: []const u8,
        label: []const u8,
        command: []const u8,
        until_pattern: ?[]const u8,
    ) AddError![]u8 {
        return self.addWithMeta(alloc, exec_id, label, command, until_pattern, .{});
    }

    pub fn addWithMeta(
        self: *Registry,
        alloc: Allocator,
        exec_id: []const u8,
        label: []const u8,
        command: []const u8,
        until_pattern: ?[]const u8,
        meta: OriginMeta,
    ) AddError![]u8 {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (self.items.items.len >= max_monitors) return error.TooManyMonitors;

        const clean_until: ?[]const u8 = if (until_pattern) |pattern|
            (if (pattern.len > 0) pattern else null)
        else
            null;
        var compiled_until: ?regex.Regex = null;
        errdefer if (compiled_until) |*re| re.deinit(self.alloc);
        var owned_until: ?[]u8 = null;
        errdefer if (owned_until) |pat| self.alloc.free(pat);
        if (clean_until) |pattern| {
            compiled_until = regex.compile(self.alloc, pattern) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.InvalidPattern => return error.InvalidUntil,
                error.PatternTooLong => return error.UntilTooLong,
            };
            owned_until = try self.alloc.dupe(u8, pattern);
        }

        const minted_num = if (self.next_id == 0) 1 else self.next_id;
        const owned_id = try fmt_rt.allocPrint(self.alloc, "mon-{d}", .{minted_num});
        errdefer self.alloc.free(owned_id);
        const owned_exec_id = try self.alloc.dupe(u8, exec_id);
        errdefer self.alloc.free(owned_exec_id);
        const owned_label = try self.alloc.dupe(u8, label);
        errdefer self.alloc.free(owned_label);
        const owned_command = try self.alloc.dupe(u8, command);
        errdefer self.alloc.free(owned_command);
        const owned_ws: ?[]u8 = if (meta.workspace_root) |ws| (if (ws.len > 0) try self.alloc.dupe(u8, ws) else null) else null;
        errdefer if (owned_ws) |ws| self.alloc.free(ws);
        const owned_profile: ?[]u8 = if (meta.placement_profile) |p| (if (p.len > 0) try self.alloc.dupe(u8, p) else null) else null;
        errdefer if (owned_profile) |p| self.alloc.free(p);
        const caller_id = try alloc.dupe(u8, owned_id);
        errdefer alloc.free(caller_id);

        const started_at = if (meta.started_at_ms > 0) meta.started_at_ms else io_mod.milliTimestamp();
        try self.items.append(self.alloc, .{
            .id = owned_id,
            .exec_id = owned_exec_id,
            .label = owned_label,
            .command = owned_command,
            .until_pattern = owned_until,
            .until_regex = compiled_until,
            .started_at_ms = started_at,
            .workspace_root = owned_ws,
            .placement = meta.placement,
            .placement_profile = owned_profile,
            .in_flight = exec_id.len > 0,
        });
        self.next_id = minted_num +| 1;
        self.version += 1;
        return caller_id;
    }

    /// Registers a scheduled command monitor whose first run (`initial_exec_id`)
    /// has already launched. Stores a cloned copy of the start-time execution
    /// config so subsequent runs reuse the exact approval, runner, and sandbox.
    /// Caller owns the returned `mon-N` ID allocated with `alloc`.
    pub fn addScheduledCommand(
        self: *Registry,
        alloc: Allocator,
        initial_exec_id: []const u8,
        label: []const u8,
        command: []const u8,
        every_text: []const u8,
        every_ms: i64,
        next_run_ms: i64,
        until_pattern: ?[]const u8,
        run_config: RunConfigInput,
    ) AddError![]u8 {
        return self.addScheduledCommandWithMeta(alloc, initial_exec_id, label, command, every_text, every_ms, next_run_ms, until_pattern, run_config, .{});
    }

    pub fn addScheduledCommandWithMeta(
        self: *Registry,
        alloc: Allocator,
        initial_exec_id: []const u8,
        label: []const u8,
        command: []const u8,
        every_text: []const u8,
        every_ms: i64,
        next_run_ms: i64,
        until_pattern: ?[]const u8,
        run_config: RunConfigInput,
        meta: OriginMeta,
    ) AddError![]u8 {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (self.items.items.len >= max_monitors) return error.TooManyMonitors;

        const clean_until: ?[]const u8 = if (until_pattern) |pattern|
            (if (pattern.len > 0) pattern else null)
        else
            null;
        var compiled_until: ?regex.Regex = null;
        errdefer if (compiled_until) |*re| re.deinit(self.alloc);
        var owned_until: ?[]u8 = null;
        errdefer if (owned_until) |pat| self.alloc.free(pat);
        if (clean_until) |pattern| {
            compiled_until = regex.compile(self.alloc, pattern) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.InvalidPattern => return error.InvalidUntil,
                error.PatternTooLong => return error.UntilTooLong,
            };
            owned_until = try self.alloc.dupe(u8, pattern);
        }

        const minted_num = if (self.next_id == 0) 1 else self.next_id;
        const owned_id = try fmt_rt.allocPrint(self.alloc, "mon-{d}", .{minted_num});
        errdefer self.alloc.free(owned_id);
        const owned_exec_id = try self.alloc.dupe(u8, initial_exec_id);
        errdefer self.alloc.free(owned_exec_id);
        const owned_label = try self.alloc.dupe(u8, label);
        errdefer self.alloc.free(owned_label);
        const owned_command = try self.alloc.dupe(u8, command);
        errdefer self.alloc.free(owned_command);
        const owned_every = try self.alloc.dupe(u8, every_text);
        errdefer self.alloc.free(owned_every);
        var stored = try StoredRunConfig.cloneFrom(self.alloc, run_config);
        errdefer stored.deinit();
        const fp = managed_execution.admittedFingerprint(run_config.authority);
        const ws_src = meta.workspace_root orelse fp.resolved_cwd;
        const owned_ws: ?[]u8 = if (ws_src.len > 0) try self.alloc.dupe(u8, ws_src) else null;
        errdefer if (owned_ws) |ws| self.alloc.free(ws);
        const placement = meta.placement orelse fp.placement;
        const prof_src = meta.placement_profile orelse fp.placement_profile;
        const owned_profile: ?[]u8 = if (prof_src) |p| (if (p.len > 0) try self.alloc.dupe(u8, p) else null) else null;
        errdefer if (owned_profile) |p| self.alloc.free(p);
        const caller_id = try alloc.dupe(u8, owned_id);
        errdefer alloc.free(caller_id);

        const started_at = if (meta.started_at_ms > 0) meta.started_at_ms else io_mod.milliTimestamp();
        try self.items.append(self.alloc, .{
            .kind = .scheduled_command,
            .id = owned_id,
            .exec_id = owned_exec_id,
            .label = owned_label,
            .command = owned_command,
            .until_pattern = owned_until,
            .until_regex = compiled_until,
            .every_text = owned_every,
            .every_ms = every_ms,
            .started_at_ms = started_at,
            .next_run_ms = next_run_ms,
            .run_config = stored,
            .workspace_root = owned_ws,
            .placement = placement,
            .placement_profile = owned_profile,
            .in_flight = initial_exec_id.len > 0 or meta.pending_launch,
        });
        self.next_id = minted_num +| 1;
        self.version += 1;
        return caller_id;
    }

    /// Registers a recurring reminder (`every` + `prompt`, no command). First
    /// firing happens at `next_run_ms` (one interval after `start`). Caller
    /// owns the returned `mon-N` ID allocated with `alloc`.
    pub fn addReminder(
        self: *Registry,
        alloc: Allocator,
        label: []const u8,
        prompt: []const u8,
        every_text: []const u8,
        every_ms: i64,
        next_run_ms: i64,
        start_args_json: ?[]const u8,
    ) AddError![]u8 {
        return self.addReminderWithMeta(alloc, label, prompt, every_text, every_ms, next_run_ms, start_args_json, .{});
    }

    pub fn addReminderWithMeta(
        self: *Registry,
        alloc: Allocator,
        label: []const u8,
        prompt: []const u8,
        every_text: []const u8,
        every_ms: i64,
        next_run_ms: i64,
        start_args_json: ?[]const u8,
        meta: OriginMeta,
    ) AddError![]u8 {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (self.items.items.len >= max_monitors) return error.TooManyMonitors;

        const minted_num = if (self.next_id == 0) 1 else self.next_id;
        const owned_id = try fmt_rt.allocPrint(self.alloc, "mon-{d}", .{minted_num});
        errdefer self.alloc.free(owned_id);
        const owned_exec_id = try self.alloc.dupe(u8, "");
        errdefer self.alloc.free(owned_exec_id);
        const owned_label = try self.alloc.dupe(u8, label);
        errdefer self.alloc.free(owned_label);
        const owned_command = try self.alloc.dupe(u8, "");
        errdefer self.alloc.free(owned_command);
        const owned_every = try self.alloc.dupe(u8, every_text);
        errdefer self.alloc.free(owned_every);
        const owned_prompt = try self.alloc.dupe(u8, prompt);
        errdefer self.alloc.free(owned_prompt);
        const owned_args: ?[]u8 = if (start_args_json) |raw| try self.alloc.dupe(u8, raw) else null;
        errdefer if (owned_args) |raw| self.alloc.free(raw);
        const owned_ws: ?[]u8 = if (meta.workspace_root) |ws| (if (ws.len > 0) try self.alloc.dupe(u8, ws) else null) else null;
        errdefer if (owned_ws) |ws| self.alloc.free(ws);
        const caller_id = try alloc.dupe(u8, owned_id);
        errdefer alloc.free(caller_id);

        const started_at = if (meta.started_at_ms > 0) meta.started_at_ms else io_mod.milliTimestamp();
        try self.items.append(self.alloc, .{
            .kind = .reminder,
            .id = owned_id,
            .exec_id = owned_exec_id,
            .label = owned_label,
            .command = owned_command,
            .every_text = owned_every,
            .every_ms = every_ms,
            .started_at_ms = started_at,
            .next_run_ms = next_run_ms,
            .prompt = owned_prompt,
            .start_args_json = owned_args,
            .workspace_root = owned_ws,
        });
        self.next_id = minted_num +| 1;
        self.version += 1;
        return caller_id;
    }

    /// Restores a previously saved reminder in place with its original `mon-N`
    /// ID, start time, due timestamp, and event count without bumping `version`.
    pub fn restoreReminder(
        self: *Registry,
        id: []const u8,
        label: []const u8,
        prompt: []const u8,
        every_text: []const u8,
        every_ms: i64,
        started_at_ms: i64,
        next_run_ms: i64,
        events_emitted: u32,
        workspace_root: ?[]const u8,
        start_args_json: ?[]const u8,
    ) RestoreError!void {
        const number = saved.parseMonitorNumber(id) orelse return error.InvalidId;
        if (every_ms <= 0 or next_run_ms <= 0) return error.InvalidSchedule;
        if (events_emitted >= max_events) return error.EventLimitReached;

        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (self.items.items.len >= max_monitors) return error.TooManyMonitors;
        if (self.indexOfLocked(id) != null) return error.DuplicateId;

        var safe_label = try text_utils.encodeTerminalSafeInline(self.alloc, if (label.len > 0) label else prompt, 48);
        defer safe_label.deinit(self.alloc);

        const owned_id = try self.alloc.dupe(u8, id);
        errdefer self.alloc.free(owned_id);
        const owned_exec_id = try self.alloc.dupe(u8, "");
        errdefer self.alloc.free(owned_exec_id);
        const owned_label = try self.alloc.dupe(u8, safe_label.bytes);
        errdefer self.alloc.free(owned_label);
        const owned_command = try self.alloc.dupe(u8, "");
        errdefer self.alloc.free(owned_command);
        const owned_every = try self.alloc.dupe(u8, every_text);
        errdefer self.alloc.free(owned_every);
        const owned_prompt = try self.alloc.dupe(u8, prompt);
        errdefer self.alloc.free(owned_prompt);
        const owned_args: ?[]u8 = if (start_args_json) |raw| try self.alloc.dupe(u8, raw) else null;
        errdefer if (owned_args) |raw| self.alloc.free(raw);
        const owned_ws: ?[]u8 = if (workspace_root) |ws| (if (ws.len > 0) try self.alloc.dupe(u8, ws) else null) else null;
        errdefer if (owned_ws) |ws| self.alloc.free(ws);

        try self.items.append(self.alloc, .{
            .kind = .reminder,
            .id = owned_id,
            .exec_id = owned_exec_id,
            .label = owned_label,
            .command = owned_command,
            .every_text = owned_every,
            .every_ms = every_ms,
            .started_at_ms = started_at_ms,
            .next_run_ms = next_run_ms,
            .prompt = owned_prompt,
            .start_args_json = owned_args,
            .workspace_root = owned_ws,
            .events_emitted = events_emitted,
        });
        if (number +| 1 > self.next_id) self.next_id = number +| 1;
        self.menu_revision +%= 1;
    }

    /// Restores a readmitted scheduled command monitor in place with its
    /// original ID, start time, next due time, baseline, and fresh run config
    /// from the permission gate (never constructing authority from disk).
    pub fn restoreScheduledCommand(
        self: *Registry,
        id: []const u8,
        label: []const u8,
        command: []const u8,
        every_text: []const u8,
        every_ms: i64,
        started_at_ms: i64,
        next_run_ms: i64,
        until_pattern: ?[]const u8,
        events_emitted: u32,
        first_run_done: bool,
        baseline: ?schedule_mod.RunFingerprint,
        last_hash: ?u64,
        workspace_root: ?[]const u8,
        placement: ?command_environment.Placement,
        placement_profile: ?[]const u8,
        run_config: RunConfigInput,
    ) RestoreError!void {
        const number = saved.parseMonitorNumber(id) orelse return error.InvalidId;
        if (every_ms <= 0 or next_run_ms <= 0) return error.InvalidSchedule;
        if (events_emitted >= max_events) return error.EventLimitReached;

        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (self.items.items.len >= max_monitors) return error.TooManyMonitors;
        if (self.indexOfLocked(id) != null) return error.DuplicateId;

        const clean_until: ?[]const u8 = if (until_pattern) |pattern| (if (pattern.len > 0) pattern else null) else null;
        var compiled_until: ?regex.Regex = null;
        errdefer if (compiled_until) |*re| re.deinit(self.alloc);
        var owned_until: ?[]u8 = null;
        errdefer if (owned_until) |pat| self.alloc.free(pat);
        if (clean_until) |pattern| {
            compiled_until = regex.compile(self.alloc, pattern) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.InvalidPattern => return error.InvalidUntil,
                error.PatternTooLong => return error.UntilTooLong,
            };
            owned_until = try self.alloc.dupe(u8, pattern);
        }

        var safe_label = try text_utils.encodeTerminalSafeInline(self.alloc, if (label.len > 0) label else command, 48);
        defer safe_label.deinit(self.alloc);

        const owned_id = try self.alloc.dupe(u8, id);
        errdefer self.alloc.free(owned_id);
        const owned_exec_id = try self.alloc.dupe(u8, "");
        errdefer self.alloc.free(owned_exec_id);
        const owned_label = try self.alloc.dupe(u8, safe_label.bytes);
        errdefer self.alloc.free(owned_label);
        const owned_command = try self.alloc.dupe(u8, command);
        errdefer self.alloc.free(owned_command);
        const owned_every = try self.alloc.dupe(u8, every_text);
        errdefer self.alloc.free(owned_every);
        var stored = try StoredRunConfig.cloneFrom(self.alloc, run_config);
        errdefer stored.deinit();
        const owned_ws: ?[]u8 = if (workspace_root) |ws| (if (ws.len > 0) try self.alloc.dupe(u8, ws) else null) else null;
        errdefer if (owned_ws) |ws| self.alloc.free(ws);
        const owned_profile: ?[]u8 = if (placement_profile) |p| (if (p.len > 0) try self.alloc.dupe(u8, p) else null) else null;
        errdefer if (owned_profile) |p| self.alloc.free(p);

        try self.items.append(self.alloc, .{
            .kind = .scheduled_command,
            .id = owned_id,
            .exec_id = owned_exec_id,
            .label = owned_label,
            .command = owned_command,
            .until_pattern = owned_until,
            .until_regex = compiled_until,
            .every_text = owned_every,
            .every_ms = every_ms,
            .started_at_ms = started_at_ms,
            .next_run_ms = next_run_ms,
            .baseline = baseline,
            .first_run_done = first_run_done,
            .run_config = stored,
            .workspace_root = owned_ws,
            .placement = placement,
            .placement_profile = owned_profile,
            .last_hash = last_hash,
            .events_emitted = events_emitted,
            .in_flight = false,
        });
        if (number +| 1 > self.next_id) self.next_id = number +| 1;
        self.menu_revision +%= 1;
    }

    /// Restores a readmitted stream command monitor in place with its original
    /// ID, start time, `until` regex, event count, and repeat hash.
    pub fn restoreStream(
        self: *Registry,
        id: []const u8,
        exec_id: []const u8,
        label: []const u8,
        command: []const u8,
        started_at_ms: i64,
        until_pattern: ?[]const u8,
        events_emitted: u32,
        last_hash: ?u64,
        workspace_root: ?[]const u8,
        placement: ?command_environment.Placement,
        placement_profile: ?[]const u8,
        in_flight: bool,
    ) RestoreError!void {
        const number = saved.parseMonitorNumber(id) orelse return error.InvalidId;
        if (events_emitted >= max_events) return error.EventLimitReached;

        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (self.items.items.len >= max_monitors) return error.TooManyMonitors;
        if (self.indexOfLocked(id) != null) return error.DuplicateId;

        const clean_until: ?[]const u8 = if (until_pattern) |pattern| (if (pattern.len > 0) pattern else null) else null;
        var compiled_until: ?regex.Regex = null;
        errdefer if (compiled_until) |*re| re.deinit(self.alloc);
        var owned_until: ?[]u8 = null;
        errdefer if (owned_until) |pat| self.alloc.free(pat);
        if (clean_until) |pattern| {
            compiled_until = regex.compile(self.alloc, pattern) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.InvalidPattern => return error.InvalidUntil,
                error.PatternTooLong => return error.UntilTooLong,
            };
            owned_until = try self.alloc.dupe(u8, pattern);
        }

        var safe_label = try text_utils.encodeTerminalSafeInline(self.alloc, if (label.len > 0) label else command, 48);
        defer safe_label.deinit(self.alloc);

        const owned_id = try self.alloc.dupe(u8, id);
        errdefer self.alloc.free(owned_id);
        const owned_exec_id = try self.alloc.dupe(u8, exec_id);
        errdefer self.alloc.free(owned_exec_id);
        const owned_label = try self.alloc.dupe(u8, safe_label.bytes);
        errdefer self.alloc.free(owned_label);
        const owned_command = try self.alloc.dupe(u8, command);
        errdefer self.alloc.free(owned_command);
        const owned_ws: ?[]u8 = if (workspace_root) |ws| (if (ws.len > 0) try self.alloc.dupe(u8, ws) else null) else null;
        errdefer if (owned_ws) |ws| self.alloc.free(ws);
        const owned_profile: ?[]u8 = if (placement_profile) |p| (if (p.len > 0) try self.alloc.dupe(u8, p) else null) else null;
        errdefer if (owned_profile) |p| self.alloc.free(p);

        try self.items.append(self.alloc, .{
            .kind = .stream,
            .id = owned_id,
            .exec_id = owned_exec_id,
            .label = owned_label,
            .command = owned_command,
            .until_pattern = owned_until,
            .until_regex = compiled_until,
            .started_at_ms = started_at_ms,
            .workspace_root = owned_ws,
            .placement = placement,
            .placement_profile = owned_profile,
            .last_hash = last_hash,
            .events_emitted = events_emitted,
            .in_flight = in_flight,
        });
        if (number +| 1 > self.next_id) self.next_id = number +| 1;
        if (in_flight) self.version += 1;
        self.menu_revision +%= 1;
    }

    /// Restores a valid v2 monitor entry in paused (inactive) state, preserving
    /// its ID, timings, counts, baseline, workspace, placement, and arguments
    /// on disk without launching or polling it.
    pub fn restorePaused(self: *Registry, entry: saved.Entry, reason: []const u8) RestoreError!void {
        const number = saved.parseMonitorNumber(entry.id) orelse return error.InvalidId;
        const kind: SourceKind = switch (entry.kind orelse return error.InvalidId) {
            .stream => .stream,
            .scheduled_command => .scheduled_command,
            .reminder => .reminder,
        };
        if (entry.events_emitted >= max_events) return error.EventLimitReached;

        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (self.items.items.len >= max_monitors) return error.TooManyMonitors;
        if (self.indexOfLocked(entry.id) != null) return error.DuplicateId;

        const default_label = if (entry.command.len > 0) entry.command else (entry.prompt orelse entry.id);
        var safe_label = try text_utils.encodeTerminalSafeInline(self.alloc, if (entry.label.len > 0) entry.label else default_label, 48);
        defer safe_label.deinit(self.alloc);
        var safe_reason = try text_utils.encodeTerminalSafeInline(self.alloc, reason, 256);
        defer safe_reason.deinit(self.alloc);

        const owned_id = try self.alloc.dupe(u8, entry.id);
        errdefer self.alloc.free(owned_id);
        const owned_exec_id = try self.alloc.dupe(u8, "");
        errdefer self.alloc.free(owned_exec_id);
        const owned_label = try self.alloc.dupe(u8, safe_label.bytes);
        errdefer self.alloc.free(owned_label);
        const owned_command = try self.alloc.dupe(u8, entry.command);
        errdefer self.alloc.free(owned_command);
        const owned_until: ?[]u8 = if (entry.until) |u| (if (u.len > 0) try self.alloc.dupe(u8, u) else null) else null;
        errdefer if (owned_until) |u| self.alloc.free(u);
        const owned_every: ?[]u8 = if (entry.every) |e| (if (e.len > 0) try self.alloc.dupe(u8, e) else null) else null;
        errdefer if (owned_every) |e| self.alloc.free(e);
        const owned_prompt: ?[]u8 = if (entry.prompt) |p| (if (p.len > 0) try self.alloc.dupe(u8, p) else null) else null;
        errdefer if (owned_prompt) |p| self.alloc.free(p);
        const owned_args: ?[]u8 = if (entry.start_args_json) |a| (if (a.len > 0) try self.alloc.dupe(u8, a) else null) else null;
        errdefer if (owned_args) |a| self.alloc.free(a);
        const owned_ws: ?[]u8 = if (entry.workspace_root) |ws| (if (ws.len > 0) try self.alloc.dupe(u8, ws) else null) else null;
        errdefer if (owned_ws) |ws| self.alloc.free(ws);
        const owned_profile: ?[]u8 = if (entry.placement_profile) |p| (if (p.len > 0) try self.alloc.dupe(u8, p) else null) else null;
        errdefer if (owned_profile) |p| self.alloc.free(p);
        const owned_reason: ?[]u8 = if (safe_reason.bytes.len > 0) try self.alloc.dupe(u8, safe_reason.bytes) else null;
        errdefer if (owned_reason) |r| self.alloc.free(r);

        const every_ms: i64 = if (entry.every) |e|
            (if (schedule_mod.parseEvery(e)) |parsed| effectiveIntervalMs(parsed) else |_| 0)
        else
            0;
        const baseline: ?schedule_mod.RunFingerprint = if (entry.baseline) |b|
            .{ .output_hash = b.output_hash, .exit_code = b.exit_code }
        else
            null;
        const placement: ?command_environment.Placement = if (entry.placement) |p| fromSavedPlacement(p) else null;

        try self.items.append(self.alloc, .{
            .kind = kind,
            .id = owned_id,
            .exec_id = owned_exec_id,
            .label = owned_label,
            .command = owned_command,
            .until_pattern = owned_until,
            .every_text = owned_every,
            .every_ms = every_ms,
            .started_at_ms = entry.started_at_ms,
            .next_run_ms = entry.next_run_ms,
            .prompt = owned_prompt,
            .start_args_json = owned_args,
            .baseline = baseline,
            .first_run_done = entry.first_run_done,
            .workspace_root = owned_ws,
            .placement = placement,
            .placement_profile = owned_profile,
            .paused = true,
            .pause_reason = owned_reason,
            .in_flight = entry.in_flight,
            .last_hash = entry.last_hash,
            .events_emitted = entry.events_emitted,
        });
        if (number +| 1 > self.next_id) self.next_id = number +| 1;
        self.menu_revision +%= 1;
    }

    /// Attaches a restarted backing `exec_id` to a restored stream monitor.
    pub fn attachStreamExec(self: *Registry, id: []const u8, exec_id: []const u8) Allocator.Error!bool {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        const index = self.indexOfLocked(id) orelse return false;
        const item = &self.items.items[index];
        if (item.kind != .stream or item.paused) return false;
        const owned = try self.alloc.dupe(u8, exec_id);
        self.alloc.free(item.exec_id);
        item.exec_id = owned;
        item.in_flight = exec_id.len > 0;
        return true;
    }

    /// Marks monitor `id` paused with `reason` (keeping it in the registry and
    /// snapshot without polling it).
    pub fn pauseItem(self: *Registry, id: []const u8, reason: []const u8, clear_in_flight: bool) void {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        const index = self.indexOfLocked(id) orelse return;
        const item = &self.items.items[index];
        item.paused = true;
        if (clear_in_flight) item.in_flight = false;
        if (self.alloc.dupe(u8, reason)) |owned| {
            if (item.pause_reason) |old| self.alloc.free(old);
            item.pause_reason = owned;
        } else |_| {}
        self.version += 1;
        self.menu_revision +%= 1;
    }

    /// Takes `id` out. Returns false when it is not a monitor.
    pub fn remove(self: *Registry, id: []const u8) bool {
        return self.removeWithReason(id, .user_stopped, null);
    }

    /// Takes `id` out and records it in recent ended history with `reason` and
    /// optional `detail`. Returns false when it is not a monitor.
    pub fn removeWithReason(self: *Registry, id: []const u8, reason: StopReason, detail: ?[]const u8) bool {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        for (self.items.items, 0..) |item, index| {
            if (!std.mem.eql(u8, item.id, id)) continue;
            const removed = self.items.orderedRemove(index);
            self.recordEndedLocked(&removed, reason, detail, io_mod.milliTimestamp());
            freeItem(self.alloc, removed);
            self.version += 1;
            return true;
        }
        return false;
    }

    /// Removes `id` because its backing execution disappeared unexpectedly,
    /// records it in recent history, and queues one unexpected-stop notice.
    /// Returns false if already removed.
    pub fn removeUnexpected(self: *Registry, id: []const u8) bool {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        for (self.items.items, 0..) |item, index| {
            if (!std.mem.eql(u8, item.id, id)) continue;
            self.queueNoticeLocked(item.id, item.label, .{ .unexpected_stop = .unknown }, noticeFingerprint(.unexpected_stop, 0)) catch |err|
                debug_trace.logf("monitor", "event=notice_dropped id={f} reason={s}", .{ traceId(item.id), @errorName(err) });
            const removed = self.items.orderedRemove(index);
            self.recordEndedLocked(&removed, .command_ended, "entry gone", io_mod.milliTimestamp());
            freeItem(self.alloc, removed);
            self.version += 1;
            return true;
        }
        return false;
    }

    /// Notes that `mon-N.log` now exists on disk so an open menu refreshes once.
    /// Updates recent history too when the final read wrote after removal.
    pub fn noteLogWritten(self: *Registry, id: []const u8) void {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (self.indexOfLocked(id)) |index| {
            const item = &self.items.items[index];
            if (!item.has_log_file) {
                item.has_log_file = true;
                self.version += 1;
                self.menu_revision +%= 1;
            }
            return;
        }
        for (self.history.items) |*entry| {
            if (!std.mem.eql(u8, entry.id, id)) continue;
            if (!entry.has_log_file) {
                entry.has_log_file = true;
                self.version += 1;
                self.menu_revision +%= 1;
            }
            return;
        }
    }

    /// Starts a new monotonic async log-load request and supersedes any prior
    /// in-flight or unread log load so stale output can never land.
    pub fn beginLogRequest(self: *Registry) u64 {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        self.log_request_seq += 1;
        self.active_log_request_id = self.log_request_seq;
        if (self.completed_log_load) |old| {
            old.deinit(self.alloc);
            self.completed_log_load = null;
        }
        return self.active_log_request_id;
    }

    /// Cancels any active or unread log load (on Back, Close, Quit, or switch).
    pub fn cancelLogRequest(self: *Registry) void {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        self.cancelLogRequestLocked();
    }

    fn cancelLogRequestLocked(self: *Registry) void {
        self.active_log_request_id = 0;
        if (self.completed_log_load) |old| {
            old.deinit(self.alloc);
            self.completed_log_load = null;
        }
    }

    /// Stores `result` (owned by `self.alloc`) only when `request_id` is still
    /// the active request; otherwise frees `result` immediately and returns false.
    pub fn finishLogRequest(self: *Registry, request_id: u64, anchor: LogAnchor, result: output_log.PageResult) bool {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (self.active_log_request_id == 0 or self.active_log_request_id != request_id) {
            result.deinit(self.alloc);
            return false;
        }
        if (self.completed_log_load) |old| old.deinit(self.alloc);
        self.completed_log_load = .{
            .request_id = request_id,
            .anchor = anchor,
            .result = result,
        };
        return true;
    }

    /// Transfers any completed log load out of the mailbox. Caller frees with
    /// `load.deinit(registry.alloc)`.
    pub fn takeCompletedLogLoad(self: *Registry) ?CompletedLogLoad {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        const load = self.completed_log_load orelse return null;
        self.completed_log_load = null;
        return load;
    }

    pub fn hasPendingNotices(self: *Registry) bool {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        return self.pending_notices.items.len > 0;
    }

    /// Transfers ownership of all queued warning notices without cloning or
    /// reallocating. Free the returned batch with `batch.deinit(registry.alloc)`.
    pub fn takeNotices(self: *Registry) NoticeBatch {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        const batch: NoticeBatch = .{ .list = self.pending_notices };
        self.pending_notices = .empty;
        return batch;
    }

    /// Moves `id` out whole, preserving its execution ID, `until` regex,
    /// pending output, partial line, and event count, so a failed stop can put
    /// it back with `restore`. Free a successful stop with `freeKept` or
    /// `freeKeptWithReason`.
    pub fn removeKeeping(self: *Registry, id: []const u8) ?Item {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        for (self.items.items, 0..) |item, index| {
            if (!std.mem.eql(u8, item.id, id)) continue;
            const kept = self.items.orderedRemove(index);
            self.version += 1;
            return kept;
        }
        return null;
    }

    /// Puts a monitor `removeKeeping` moved out back into the registry.
    pub fn restore(self: *Registry, kept: Item) void {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        self.items.append(self.alloc, kept) catch |err| {
            debug_trace.logf("monitor", "event=restore_failed id={f} err={s}", .{ traceId(kept.id), @errorName(err) });
            freeItem(self.alloc, kept);
            return;
        };
        self.version += 1;
    }

    pub fn freeKept(self: *Registry, kept: Item) void {
        self.freeKeptWithReason(kept, .agent_stopped, null);
    }

    pub fn freeKeptWithReason(self: *Registry, kept: Item, reason: StopReason, detail: ?[]const u8) void {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        self.recordEndedLocked(&kept, reason, detail, io_mod.milliTimestamp());
        self.mutex.unlock(io);
        freeItem(self.alloc, kept);
    }

    pub fn contains(self: *Registry, id: []const u8) bool {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        for (self.items.items) |item| if (std.mem.eql(u8, item.id, id)) return true;
        return false;
    }

    /// Returns an owned copy of the monitor ID (`mon-N`) that owns
    /// `exec_or_mon_id` (matching either its `mon-N` ID or backing `shell-K`),
    /// or null when it is not a monitor. Caller frees the result with `alloc`.
    pub fn monitorIdForExecution(self: *Registry, alloc: Allocator, exec_or_mon_id: []const u8) Allocator.Error!?[]u8 {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        for (self.items.items) |item| {
            if (std.mem.eql(u8, item.id, exec_or_mon_id) or (item.exec_id.len > 0 and std.mem.eql(u8, item.exec_id, exec_or_mon_id))) {
                return try alloc.dupe(u8, item.id);
            }
        }
        return null;
    }

    /// Live non-reminder watch activity on one registry: count of active
    /// stream and scheduled-command monitors and the earliest registration
    /// timestamp among them (0 when none or untimed).
    pub const Activity = struct {
        count: usize = 0,
        earliest_started_at_ms: i64 = 0,
        reminders: usize = 0,
    };

    fn isActive(item: Item) bool {
        return !item.paused and !item.stopping;
    }

    fn activeCountLocked(self: *const Registry) usize {
        var active: usize = 0;
        for (self.items.items) |item| {
            if (isActive(item)) active += 1;
        }
        return active;
    }

    /// Number of active (running) monitors.
    pub fn count(self: *Registry) usize {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        return self.activeCountLocked();
    }

    /// Total monitors held in the registry, including paused entries.
    pub fn totalCount(self: *Registry) usize {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        return self.items.items.len;
    }

    fn pausedCount(self: *Registry) usize {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        var paused: usize = 0;
        for (self.items.items) |item| {
            if (item.paused) paused += 1;
        }
        return paused;
    }

    pub fn historyCount(self: *Registry) usize {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        return self.history.items.len;
    }

    /// Counts live non-reminder watches (stream and scheduled commands) and
    /// finds their earliest registration timestamp under the registry lock.
    pub fn activity(self: *Registry) Activity {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        var result: Activity = .{};
        for (self.items.items) |item| {
            if (!isActive(item)) continue;
            if (item.kind == .reminder) {
                result.reminders += 1;
                continue;
            }
            result.count += 1;
            if (item.started_at_ms > 0 and (result.earliest_started_at_ms == 0 or item.started_at_ms < result.earliest_started_at_ms)) {
                result.earliest_started_at_ms = item.started_at_ms;
            }
        }
        return result;
    }

    /// Whether the number of active monitors changed since the last call, so the
    /// footer that shows it is drawn again.
    pub fn takeCountChange(self: *Registry) bool {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        const active = self.activeCountLocked();
        if (active == self.shown_count) return false;
        self.shown_count = active;
        return true;
    }

    /// Whether any monitor state changed since the last call.
    pub fn takeMenuChange(self: *Registry) bool {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (self.menu_revision == self.shown_menu_revision and self.version == self.shown_menu_version) return false;
        self.shown_menu_revision = self.menu_revision;
        self.shown_menu_version = self.version;
        return true;
    }

    /// Pauses monitor `id`. When an execution is active, keeps `exec_id` bound
    /// in `.stopping` state until `finishPauseStop` confirms it exited so
    /// immediate resume/check/interval actions cannot overlap the old command.
    pub fn pause(self: *Registry, alloc: Allocator, id: []const u8) Allocator.Error!PauseResult {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);

        const index = self.indexOfLocked(id) orelse return .not_found;
        const item = &self.items.items[index];
        if (item.stopping) return .already_stopping;
        if (item.paused) return .already_paused;

        // Trace discarded buffered output counts without content (R3.8).
        if (item.pending.items.len > 0 or item.partial_line.items.len > 0) {
            debug_trace.logf(
                "monitor",
                "event=buffer_dropped id={f} reason=pause pending_bytes={d} partial_bytes={d}",
                .{ traceId(item.id), item.pending.items.len, item.partial_line.items.len },
            );
        }
        item.pending.clearRetainingCapacity();
        item.partial_line.clearRetainingCapacity();
        item.partial_overflow = false;
        if (item.stop_error) |old| {
            self.alloc.free(old);
            item.stop_error = null;
        }

        if (item.exec_id.len > 0) {
            const stop_exec_id = try alloc.dupe(u8, item.exec_id);
            item.stopping = true;
            item.paused = false;
            self.version += 1;
            self.menu_revision +%= 1;
            return .{ .stopping = .{
                .kind = item.kind,
                .stop_exec_id = stop_exec_id,
            } };
        }

        item.paused = true;
        item.in_flight = false;
        item.stopping = false;
        self.version += 1;
        self.menu_revision +%= 1;
        return .paused;
    }

    /// Settles a pause-initiated stop for `(id, exec_id)`. When `err_name` is
    /// null, clears `exec_id` and enters `.paused`; on failure, keeps
    /// `.stopping` bound to `exec_id` with `stop_error` so no overlap occurs.
    pub fn finishPauseStop(self: *Registry, id: []const u8, exec_id: []const u8, err_name: ?[]const u8) void {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);

        const index = self.indexOfLocked(id) orelse return;
        const item = &self.items.items[index];
        if (!item.stopping or !std.mem.eql(u8, item.exec_id, exec_id)) return;

        if (err_name) |err_text| {
            if (item.stop_error) |old| self.alloc.free(old);
            item.stop_error = self.alloc.dupe(u8, err_text) catch null;
            self.pushPauseOutcomeLocked(id, err_text);
            self.menu_revision +%= 1;
            return;
        }

        const empty_exec = self.alloc.dupe(u8, "") catch return;
        self.alloc.free(item.exec_id);
        item.exec_id = empty_exec;
        if (item.stop_error) |old| {
            self.alloc.free(old);
            item.stop_error = null;
        }
        item.stopping = false;
        item.paused = true;
        item.in_flight = false;
        self.pushPauseOutcomeLocked(id, null);
        self.version += 1;
        self.menu_revision +%= 1;
    }

    fn pushPauseOutcomeLocked(self: *Registry, id: []const u8, err_name: ?[]const u8) void {
        self.queuePauseOutcomeLocked(id, err_name) catch |err| {
            debug_trace.logf("monitor", "event=pause_notice_dropped id={f} reason={s}", .{ traceId(id), @errorName(err) });
        };
    }

    fn queuePauseOutcomeLocked(self: *Registry, id: []const u8, err_name: ?[]const u8) Allocator.Error!void {
        const owned_id = try self.alloc.dupe(u8, id);
        errdefer self.alloc.free(owned_id);
        const owned_err: ?[]u8 = if (err_name) |e| try self.alloc.dupe(u8, e) else null;
        errdefer if (owned_err) |e| self.alloc.free(e);
        if (self.pause_outcomes.items.len >= max_monitors) {
            self.pause_outcomes.orderedRemove(0).deinit(self.alloc);
        }
        try self.pause_outcomes.append(self.alloc, .{ .id = owned_id, .err_name = owned_err });
    }

    /// Returns all currently `.stopping` monitor/exec pairs for reconciliation.
    /// Caller frees each entry with `deinit(alloc)` and the slice with `alloc`.
    pub fn stoppingExecs(self: *Registry, alloc: Allocator) Allocator.Error![]StoppingExec {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        var out: std.ArrayList(StoppingExec) = .empty;
        errdefer {
            for (out.items) |entry| entry.deinit(alloc);
            out.deinit(alloc);
        }
        for (self.items.items) |item| {
            if (!item.stopping or item.exec_id.len == 0) continue;
            const id = try alloc.dupe(u8, item.id);
            errdefer alloc.free(id);
            const exec_id = try alloc.dupe(u8, item.exec_id);
            errdefer alloc.free(exec_id);
            try out.append(alloc, .{ .id = id, .exec_id = exec_id });
        }
        return out.toOwnedSlice(alloc);
    }

    /// Drains settled pause-stop outcomes. Caller frees each with `deinit(alloc)`
    /// and the slice with `alloc`.
    pub fn drainPauseOutcomes(self: *Registry, alloc: Allocator) Allocator.Error![]PauseOutcome {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (self.pause_outcomes.items.len == 0) return &.{};
        var out: std.ArrayList(PauseOutcome) = .empty;
        errdefer {
            for (out.items) |o| o.deinit(alloc);
            out.deinit(alloc);
        }
        for (self.pause_outcomes.items) |entry| {
            const id = try alloc.dupe(u8, entry.id);
            errdefer alloc.free(id);
            const err_name: ?[]u8 = if (entry.err_name) |e| try alloc.dupe(u8, e) else null;
            errdefer if (err_name) |e| alloc.free(e);
            try out.append(alloc, .{ .id = id, .err_name = err_name });
        }
        const owned = try out.toOwnedSlice(alloc);
        for (self.pause_outcomes.items) |entry| entry.deinit(self.alloc);
        self.pause_outcomes.clearRetainingCapacity();
        return owned;
    }

    fn hasPendingActionLocked(self: *const Registry, id: []const u8) bool {
        for (self.pending_actions.items) |existing| {
            if (std.mem.eql(u8, existing.monitorId(), id)) return true;
        }
        return false;
    }

    /// Enqueues a typed deferred control action bound to this owner's registry.
    /// Returns false if the queue is full or an action for the same monitor ID
    /// is already queued.
    pub fn enqueueDeferredAction(self: *Registry, action: DeferredAction) Allocator.Error!bool {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (action == .confirm_stop) {
            for (self.pending_actions.items, 0..) |pending, i| {
                if (!std.mem.eql(u8, pending.monitorId(), action.monitorId())) continue;
                debug_trace.logf("monitor", "event=control_dropped id={f} reason=user_stop", .{traceId(action.monitorId())});
                self.pending_actions.orderedRemove(i).deinit(self.alloc);
                break;
            }
        }
        if (self.pending_actions.items.len >= max_monitors) return false;
        if (self.hasPendingActionLocked(action.monitorId())) return false;
        const owned = try action.clone(self.alloc);
        errdefer owned.deinit(self.alloc);
        try self.pending_actions.append(self.alloc, owned);
        return true;
    }

    /// Moves all queued deferred actions out of this registry without cloning
    /// or allocating. Caller frees with `drained.deinit()`.
    pub fn drainDeferredActions(self: *Registry) DrainedActions {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        const moved = self.pending_actions;
        self.pending_actions = .empty;
        return .{ .list = moved, .alloc = self.alloc };
    }

    /// Builds a fresh-permission request to resume a paused monitor (stream,
    /// scheduled command, or reminder). Blocks while `.stopping`.
    pub fn requestResume(self: *Registry, alloc: Allocator, id: []const u8) Allocator.Error!ResumeResult {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);

        const index = self.indexOfLocked(id) orelse return .not_found;
        const item = &self.items.items[index];
        if (item.stopping) return .stopping;
        if (!item.paused) return .not_paused;

        const action: AdmissionAction = switch (item.kind) {
            .stream => .resume_stream,
            .scheduled_command => .resume_scheduled,
            .reminder => .resume_reminder,
        };
        const req_every: ?[]const u8 = if (item.kind == .stream) null else item.every_text;
        const req_ms: ?i64 = if (req_every) |e| (schedule_mod.parseEvery(e) catch null) else null;
        return .{ .needs_admission = try buildAdmissionRequestFromItem(
            alloc,
            action,
            item,
            req_every,
            req_ms,
        ) };
    }

    /// Whether stream monitor `id` is still paused with no active/stopping exec.
    pub fn canResumeStream(self: *Registry, id: []const u8) bool {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        const index = self.indexOfLocked(id) orelse return false;
        const item = &self.items.items[index];
        return item.kind == .stream and item.paused and !item.stopping and item.exec_id.len == 0;
    }

    /// Attaches a freshly admitted stream execution to the same paused `mon-N`
    /// ID. Returns false if the monitor changed state or was removed (caller
    /// must stop `new_exec_id`).
    pub fn completeResumeStream(self: *Registry, id: []const u8, new_exec_id: []const u8) Allocator.Error!bool {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        const index = self.indexOfLocked(id) orelse return false;
        const item = &self.items.items[index];
        if (item.kind != .stream or !item.paused or item.stopping or item.exec_id.len > 0) return false;
        const owned_exec = try self.alloc.dupe(u8, new_exec_id);
        self.alloc.free(item.exec_id);
        item.exec_id = owned_exec;
        if (item.pause_reason) |reason| self.alloc.free(reason);
        item.pause_reason = null;
        item.paused = false;
        item.in_flight = true;
        item.pending.clearRetainingCapacity();
        item.partial_line.clearRetainingCapacity();
        item.partial_overflow = false;
        if (item.stop_error) |old| {
            self.alloc.free(old);
            item.stop_error = null;
        }
        self.version += 1;
        self.menu_revision +%= 1;
        return true;
    }

    /// Installs a freshly admitted `run_config` and resumes paused scheduled
    /// command `id` without overlapping any active or stopping execution.
    pub fn completeResumeScheduled(self: *Registry, id: []const u8, run_config: RunConfigInput, now_ms: i64) Allocator.Error!bool {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        const index = self.indexOfLocked(id) orelse return false;
        const item = &self.items.items[index];
        if (item.kind != .scheduled_command or !item.paused or item.stopping or item.exec_id.len > 0) return false;
        const fresh_cfg = try StoredRunConfig.cloneFrom(self.alloc, run_config);
        if (item.run_config) |*old| old.deinit();
        item.run_config = fresh_cfg;
        if (item.pause_reason) |reason| self.alloc.free(reason);
        item.pause_reason = null;
        item.paused = false;
        item.in_flight = false;
        if (item.next_run_ms) |next_ms| {
            item.next_run_ms = schedule_mod.advanceNext(now_ms, next_ms, item.every_ms);
        } else if (item.every_ms > 0) {
            item.next_run_ms = now_ms +| item.every_ms;
        }
        self.version += 1;
        self.menu_revision +%= 1;
        return true;
    }

    /// Updates `start_args_json` and resumes paused reminder `id`.
    pub fn completeResumeReminder(self: *Registry, id: []const u8, start_args_json: []const u8, now_ms: i64) Allocator.Error!bool {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        const index = self.indexOfLocked(id) orelse return false;
        const item = &self.items.items[index];
        if (item.kind != .reminder or !item.paused or item.stopping) return false;
        const owned_args = try self.alloc.dupe(u8, start_args_json);
        if (item.start_args_json) |old| self.alloc.free(old);
        item.start_args_json = owned_args;
        if (item.pause_reason) |reason| self.alloc.free(reason);
        item.pause_reason = null;
        item.paused = false;
        item.in_flight = false;
        if (item.next_run_ms) |next_ms| {
            item.next_run_ms = schedule_mod.advanceNext(now_ms, next_ms, item.every_ms);
        } else if (item.every_ms > 0) {
            item.next_run_ms = now_ms +| item.every_ms;
        }
        self.version += 1;
        self.menu_revision +%= 1;
        return true;
    }

    /// Checks whether monitor `id` may currently accept an interval change
    /// (must exist, be schedulable, not stopping, and have no active run).
    pub fn canChangeInterval(self: *Registry, id: []const u8) IntervalApplyCheck {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        const index = self.indexOfLocked(id) orelse return .not_found;
        const item = &self.items.items[index];
        if (item.kind == .stream) return .not_found;
        if (item.stopping) return .stopping;
        if (item.exec_id.len > 0) return .run_active;
        return .ok;
    }

    /// Commits a freshly admitted interval change to scheduled command or
    /// reminder `id`, refusing stopping or inflight runs and preserving prior
    /// state on any refusal or allocation failure.
    pub fn applyAdmittedInterval(
        self: *Registry,
        id: []const u8,
        new_every_text: []const u8,
        new_every_ms: i64,
        now_ms: i64,
        new_run_config: ?RunConfigInput,
        new_start_args_json: ?[]const u8,
    ) Allocator.Error!bool {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        const index = self.indexOfLocked(id) orelse return false;
        const item = &self.items.items[index];
        if (item.kind == .stream or item.stopping or item.exec_id.len > 0) return false;
        if (item.kind == .scheduled_command and new_run_config == null) return false;
        if (item.kind == .reminder and new_start_args_json == null) return false;

        const owned_every = try self.alloc.dupe(u8, new_every_text);
        errdefer self.alloc.free(owned_every);
        var fresh_cfg: ?StoredRunConfig = if (item.kind == .scheduled_command)
            try StoredRunConfig.cloneFrom(self.alloc, new_run_config.?)
        else
            null;
        errdefer if (fresh_cfg) |*cfg| cfg.deinit();
        const owned_args: ?[]u8 = if (item.kind == .reminder)
            try self.alloc.dupe(u8, new_start_args_json.?)
        else
            null;

        if (item.every_text) |old| self.alloc.free(old);
        item.every_text = owned_every;
        const eff_ms = effectiveIntervalMs(new_every_ms);
        item.every_ms = eff_ms;
        item.next_run_ms = now_ms +| @max(eff_ms, 1);
        if (fresh_cfg) |cfg| {
            if (item.run_config) |*old| old.deinit();
            item.run_config = cfg;
        }
        if (owned_args) |args| {
            if (item.start_args_json) |old| self.alloc.free(old);
            item.start_args_json = args;
        }
        self.version += 1;
        self.menu_revision +%= 1;
        return true;
    }

    /// Prepares an immediate run for a running scheduled command without
    /// overlapping an active, stopping, or queued-control run and without
    /// modifying `next_run_ms`.
    pub fn beginCheckNow(self: *Registry, alloc: Allocator, id: []const u8) Allocator.Error!CheckNowResult {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);

        const index = self.indexOfLocked(id) orelse return .not_found;
        const item = &self.items.items[index];
        if (item.kind != .scheduled_command) return .not_scheduled;
        if (item.stopping) return .stopping;
        if (item.paused) return .paused;
        if (item.exec_id.len > 0 or item.in_flight or self.hasPendingActionLocked(id)) return .already_running;
        const run_cfg = if (item.run_config) |*cfg| cfg else return .missing_run_config;
        const cmd = try alloc.dupe(u8, item.command);
        errdefer alloc.free(cmd);
        const label = try alloc.dupe(u8, item.label);
        errdefer alloc.free(label);
        var cloned = try StoredRunConfig.cloneFrom(alloc, run_cfg.toInput());
        errdefer cloned.deinit();
        item.in_flight = true;
        self.version += 1;
        return .{ .launch = .{ .command = cmd, .label = label, .run_config = cloned } };
    }

    /// Validates a new `every` duration via `schedule.parseEvery` and returns a
    /// typed `AdmissionRequest` without mutating the schedule. Blocks while
    /// stopping or while a scheduled run or pending control action is active.
    pub fn requestChangeInterval(self: *Registry, alloc: Allocator, id: []const u8, raw_every: []const u8) Allocator.Error!ChangeIntervalResult {
        const parsed_ms = schedule_mod.parseEvery(raw_every) catch |err| switch (err) {
            error.InvalidFormat => return .invalid_format,
            error.OutOfRange => return .out_of_range,
        };
        const trimmed = std.mem.trim(u8, raw_every, " \t\r\n");

        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);

        const index = self.indexOfLocked(id) orelse return .not_found;
        const item = &self.items.items[index];
        if (item.stopping) return .stopping;
        if (item.kind == .stream) return .not_schedulable;
        if (item.exec_id.len > 0 or self.hasPendingActionLocked(id)) return .run_active;
        if (item.every_text) |cur| {
            if (std.mem.eql(u8, cur, trimmed)) return .unchanged;
        }
        return .{ .needs_admission = try buildAdmissionRequestFromItem(
            alloc,
            .change_interval,
            item,
            trimmed,
            parsed_ms,
        ) };
    }

    /// Verifies total capacity (including paused/stopping items) and that the
    /// exact ended monitor definition is still present in recent history before
    /// permission checks or process spawn.
    pub fn canRestartEnded(self: *Registry, req: AdmissionRequest) RestartCheck {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (self.items.items.len >= max_monitors) return .at_capacity;
        for (self.history.items) |entry| {
            if (!std.mem.eql(u8, entry.id, req.monitor_id)) continue;
            if (entry.kind != req.kind) return .not_found;
            if (!std.mem.eql(u8, entry.body, req.body)) return .not_found;
            if (!std.mem.eql(u8, entry.label, req.label)) return .not_found;
            const same_every = optionalSliceEql(entry.every_text, req.requested_every orelse req.current_every);
            const same_until = optionalSliceEql(entry.until_pattern, req.until_pattern);
            return if (same_every and same_until) .ok else .not_found;
        }
        return .not_found;
    }

    /// Builds a typed fresh-permission request to restart an ended monitor.
    pub fn requestRestartEnded(self: *Registry, alloc: Allocator, id: []const u8) Allocator.Error!RestartResult {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (self.items.items.len >= max_monitors) return .at_capacity;
        for (self.history.items) |*entry| {
            if (!std.mem.eql(u8, entry.id, id)) continue;
            return .{ .needs_admission = try buildAdmissionRequestFromEnded(alloc, entry) };
        }
        return .not_found;
    }

    /// Copies every running monitor's loop facts. Caller frees each with `deinit`
    /// and the slice with `alloc`.
    pub fn seen(self: *Registry, alloc: Allocator) Allocator.Error![]Seen {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        var out: std.ArrayList(Seen) = .empty;
        errdefer {
            for (out.items) |copy| copy.deinit(alloc);
            out.deinit(alloc);
        }
        for (self.items.items) |item| {
            if (!isActive(item)) continue;
            const id = try alloc.dupe(u8, item.id);
            errdefer alloc.free(id);
            const exec_id = try alloc.dupe(u8, item.exec_id);
            errdefer alloc.free(exec_id);
            const label = try alloc.dupe(u8, item.label);
            errdefer alloc.free(label);
            const start_args: ?[]u8 = if (item.start_args_json) |raw| try alloc.dupe(u8, raw) else null;
            errdefer if (start_args) |raw| alloc.free(raw);
            try out.append(alloc, .{
                .kind = item.kind,
                .id = id,
                .exec_id = exec_id,
                .label = label,
                .last_event_ms = item.last_event_ms,
                .next_run_ms = item.next_run_ms,
                .start_args_json = start_args,
            });
        }
        return out.toOwnedSlice(alloc);
    }

    /// Whether `id` keeps output for its next event.
    pub fn hasPending(self: *Registry, id: []const u8) bool {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        for (self.items.items) |item| {
            if (std.mem.eql(u8, item.id, id)) return item.pending.items.len > 0;
        }
        return false;
    }

    /// Evaluates one read of monitor `id` atomically under the registry lock:
    /// 1. `until` on whole lines (reassembling split lines and flushing at EOF);
    ///    the first matching line ends the monitor immediately, bypassing the
    ///    gap, repeat check, and 100-event tie.
    /// 2. If still running and not due, buffers `output_delta` in `pending`.
    /// 3. Composes `pending + output_delta`; suppresses blank and repeat runs.
    /// 4. Ends on command exit or on the 100th event (posting as `.report` and
    ///    removing the monitor); otherwise drops on queue full without counting
    ///    against the 100-event cap, or emits one ordinary `.message` event.
    pub fn ingest(
        self: *Registry,
        alloc: Allocator,
        id: []const u8,
        output_delta: []const u8,
        state: managed_execution.SnapshotState,
        now_ms: i64,
        due: bool,
        queue_slot_available: bool,
    ) Allocator.Error!IngestResult {
        // Build the bounded 1 KiB preview outside the registry lock and best-effort
        // so neither a multi-MiB burst nor preview OOM can block or drop delivery.
        var preview: ?[]u8 = if (output_delta.len > 0)
            composeLatestOutputBestEffort(self.alloc, id, output_delta)
        else
            null;
        defer if (preview) |bytes| self.alloc.free(bytes);

        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);

        const index = self.indexOfLocked(id) orelse return .gone;
        const item = &self.items.items[index];
        if (!isActive(item.*)) return .gone;
        const running = state == .running;

        if (output_delta.len > 0) {
            item.last_check_ms = now_ms;
            if (preview) |bytes| {
                if (item.latest_output) |old| self.alloc.free(old);
                item.latest_output = bytes;
                preview = null;
            }
            self.menu_revision +%= 1;
        }

        // Step 1: `until` runs before the 10-second gap, repeat check, and 100-event tie.
        if (item.until_regex) |*re| {
            if (try self.scanUntilLocked(alloc, item, re, output_delta, !running)) |matched_line| {
                defer alloc.free(matched_line);
                const composed = try event_mod.compose(alloc, matched_line);
                defer composed.deinit(alloc);
                const body = try appendEnding(alloc, composed.text, .until);
                errdefer alloc.free(body);
                const label = try alloc.dupe(u8, item.label);
                errdefer alloc.free(label);
                const stop_exec_id: ?[]u8 = if (running) try alloc.dupe(u8, item.exec_id) else null;
                const removed = self.items.orderedRemove(index);
                self.recordEndedLocked(&removed, .until_matched, null, now_ms);
                freeItem(self.alloc, removed);
                self.version += 1;
                return .{ .post_final = .{
                    .label = label,
                    .body = body,
                    .more_lines = composed.more_lines,
                    .reason = .until,
                    .stop_exec_id = stop_exec_id,
                } };
            }
        }

        // Step 2: still running inside the 10-second gap.
        if (running and !due) {
            try appendCapped(&item.pending, self.alloc, output_delta, max_pending_bytes);
            return .buffered;
        }

        // Step 3: compose pending + output_delta.
        var joined: ?[]u8 = null;
        defer if (joined) |bytes| alloc.free(bytes);
        const combined = if (item.pending.items.len > 0) blk: {
            joined = try std.mem.concat(alloc, u8, &.{ item.pending.items, output_delta });
            break :blk joined.?;
        } else output_delta;

        const composed = try event_mod.compose(alloc, combined);
        errdefer composed.deinit(alloc);

        if (running and composed.text.len == 0) {
            composed.deinit(alloc);
            item.pending.clearRetainingCapacity();
            return .{ .skipped = .blank };
        }

        const hash = event_mod.textHash(composed.text);
        if (running and item.last_hash == hash) {
            composed.deinit(alloc);
            item.pending.clearRetainingCapacity();
            item.last_event_ms = now_ms;
            return .{ .skipped = .repeat };
        }

        // Step 4: command exit, 100-event cap, queue full, or ordinary event.
        if (!running) {
            defer composed.deinit(alloc);
            const ended = endedOf(state);
            const body = try appendEnding(alloc, composed.text, ended);
            errdefer alloc.free(body);
            const label = try alloc.dupe(u8, item.label);
            errdefer alloc.free(label);
            var detail_buf: [64]u8 = undefined;
            const detail = formatEndedDetail(&detail_buf, ended);
            self.maybeQueueUnexpectedStopLocked(item, ended);
            const removed = self.items.orderedRemove(index);
            self.recordEndedLocked(&removed, .command_ended, detail, now_ms);
            freeItem(self.alloc, removed);
            self.version += 1;
            return .{ .post_final = .{
                .label = label,
                .body = body,
                .more_lines = composed.more_lines,
                .reason = .command_ended,
                .stop_exec_id = null,
            } };
        }

        if (item.events_emitted + 1 >= max_events) {
            defer composed.deinit(alloc);
            const body = try appendEnding(alloc, composed.text, .event_limit);
            errdefer alloc.free(body);
            const label = try alloc.dupe(u8, item.label);
            errdefer alloc.free(label);
            const stop_exec_id = try alloc.dupe(u8, item.exec_id);
            errdefer alloc.free(stop_exec_id);
            self.queueNoticeBestEffortLocked(item.id, item.label, .{ .unexpected_stop = .event_limit }, noticeFingerprint(.unexpected_stop, 1));
            const removed = self.items.orderedRemove(index);
            self.recordEndedLocked(&removed, .event_limit, null, now_ms);
            freeItem(self.alloc, removed);
            self.version += 1;
            return .{ .post_final = .{
                .label = label,
                .body = body,
                .more_lines = composed.more_lines,
                .reason = .event_limit,
                .stop_exec_id = stop_exec_id,
            } };
        }

        if (!queue_slot_available) {
            composed.deinit(alloc);
            item.pending.clearRetainingCapacity();
            item.last_event_ms = now_ms;
            return .{ .skipped = .queue_full };
        }

        const label = try alloc.dupe(u8, item.label);
        errdefer alloc.free(label);
        item.events_emitted += 1;
        self.version += 1;
        self.menu_revision +%= 1;
        item.last_event_ms = now_ms;
        item.last_check_ms = now_ms;
        item.last_hash = hash;
        item.pending.clearRetainingCapacity();
        self.maybeWarnLowEventsLocked(item);
        return .{ .post_event = .{
            .label = label,
            .body = composed.text,
            .more_lines = composed.more_lines,
        } };
    }

    /// Checks whether a scheduled command monitor `id` is due at `now_ms`.
    /// Clamps backward clock jumps; skips launching if a prior run is still
    /// active (`active_exec_id.len > 0` or `in_flight`) while advancing
    /// `next_run_ms` strictly past `now_ms` (`tests/tla/monitor/MonitorSchedule.tla`
    /// NoOverlapAndNoReminderProcess, SingleCatchUpAfterSleep). When ready to
    /// launch, marks `in_flight = true`, advances `next_run_ms`, and returns an
    /// owned `ScheduledLaunch` so the caller persists `in_flight` before spawn.
    pub fn beginScheduledLaunch(self: *Registry, alloc: Allocator, id: []const u8, now_ms: i64) Allocator.Error!?ScheduledLaunch {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);

        const index = self.indexOfLocked(id) orelse return null;
        const item = &self.items.items[index];
        if (item.kind != .scheduled_command or !isActive(item.*)) return null;
        const next_ms = item.next_run_ms orelse return null;
        const advanced = schedule_mod.advanceNext(now_ms, next_ms, item.every_ms);
        if (now_ms < next_ms) {
            // Backward wall-clock jump clamp: pull `next_run_ms` in without launching.
            if (advanced != next_ms) {
                item.next_run_ms = advanced;
                self.version += 1;
            }
            return null;
        }
        // Always advance strictly past `now_ms` (coalescing sleep/wake gaps).
        item.next_run_ms = advanced;
        self.version += 1;
        // Skip overlapping tick while the previous run or a pending control action is active.
        if (item.exec_id.len > 0 or item.in_flight or self.hasPendingActionLocked(id)) return null;
        const run_cfg = if (item.run_config) |*cfg| cfg else return null;
        const cmd = try alloc.dupe(u8, item.command);
        errdefer alloc.free(cmd);
        const label = try alloc.dupe(u8, item.label);
        errdefer alloc.free(label);
        var cloned = try StoredRunConfig.cloneFrom(alloc, run_cfg.toInput());
        errdefer cloned.deinit();
        item.in_flight = true;
        return .{ .command = cmd, .label = label, .run_config = cloned };
    }

    /// Clears `in_flight` on a scheduled command whose pre-launch persist or
    /// process spawn failed before any child started.
    pub fn cancelScheduledInFlight(self: *Registry, id: []const u8) void {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        const index = self.indexOfLocked(id) orelse return;
        const item = &self.items.items[index];
        if (item.kind != .scheduled_command or item.exec_id.len > 0) return;
        if (item.in_flight) {
            item.in_flight = false;
            self.version += 1;
        }
    }

    /// Records the newly started `exec_id` on scheduled command monitor `id`.
    /// Returns false if the monitor was removed, paused, or already has an
    /// active execution (caller should stop `exec_id`).
    pub fn attachScheduledExec(self: *Registry, id: []const u8, exec_id: []const u8) Allocator.Error!bool {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        const index = self.indexOfLocked(id) orelse return false;
        const item = &self.items.items[index];
        if (item.kind != .scheduled_command or !isActive(item.*) or item.exec_id.len > 0) return false;
        const owned = try self.alloc.dupe(u8, exec_id);
        self.alloc.free(item.exec_id);
        item.exec_id = owned;
        self.menu_revision +%= 1;
        item.in_flight = exec_id.len > 0;
        return true;
    }

    /// Evaluates one completed or timed-out run of scheduled command monitor
    /// `id` atomically under the registry lock (`tests/tla/monitor/MonitorSchedule.tla`):
    /// 1. 60s timeout emits one timeout event, counts toward 100 events, and
    ///    NEVER sets or changes `baseline` (`TimeoutNeverSetsBaseline`).
    /// 2. `until` is checked on every completed non-timeout run including run 1;
    ///    a match ends the monitor immediately as a terminal `.report`.
    /// 3. First completed non-timeout run sets `baseline`: exit 0 stays silent
    ///    (`FirstRunOkSilent`), non-zero exit emits an event (unless queue full,
    ///    which leaves baseline unset so the failure is not lost).
    /// 4. Subsequent runs wake only when output hash or exit code differs from
    ///    `baseline`; queue full leaves `baseline` unchanged.
    /// 5. The 100th delivered event removes the monitor and posts as `.report`.
    pub fn completeScheduledRun(
        self: *Registry,
        alloc: Allocator,
        id: []const u8,
        output: []const u8,
        exit_code: i64,
        timed_out: bool,
        now_ms: i64,
        queue_slot_available: bool,
    ) Allocator.Error!IngestResult {
        // Compute bounded 1 KiB preview outside the lock and best-effort so OOM
        // or multi-MiB output never delays or aborts run completion.
        var preview: ?[]u8 = composeLatestOutputBestEffort(self.alloc, id, output);
        defer if (preview) |bytes| self.alloc.free(bytes);

        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);

        const index = self.indexOfLocked(id) orelse return .gone;
        const item = &self.items.items[index];
        if (item.kind != .scheduled_command or !isActive(item.*)) return .gone;

        // Clear active execution slot and mark settled now that the run finished.
        if (item.exec_id.len > 0) {
            const empty_id = try self.alloc.dupe(u8, "");
            self.alloc.free(item.exec_id);
            item.exec_id = empty_id;
            self.menu_revision +%= 1;
        }
        item.in_flight = false;
        self.version += 1;
        item.partial_line.clearRetainingCapacity();
        item.partial_overflow = false;
        item.last_check_ms = now_ms;
        item.last_timed_out = timed_out;
        item.last_exit_code = if (timed_out) null else exit_code;
        if (item.latest_output) |old| self.alloc.free(old);
        item.latest_output = preview;
        preview = null;
        self.menu_revision +%= 1;

        // 1. Timeout: emits one event, NEVER becomes baseline.
        if (timed_out) {
            const composed = try event_mod.compose(alloc, output);
            defer composed.deinit(alloc);
            const timeout_ms = runTimeoutMs();
            const raw_body = try event_mod.timeoutBody(alloc, composed.text, timeout_ms);
            errdefer alloc.free(raw_body);
            if (item.events_emitted + 1 >= max_events) {
                defer alloc.free(raw_body);
                const body = try appendEnding(alloc, raw_body, .event_limit);
                errdefer alloc.free(body);
                const label = try alloc.dupe(u8, item.label);
                errdefer alloc.free(label);
                self.queueNoticeBestEffortLocked(item.id, item.label, .{ .unexpected_stop = .event_limit }, noticeFingerprint(.unexpected_stop, 1));
                const removed = self.items.orderedRemove(index);
                self.recordEndedLocked(&removed, .event_limit, null, now_ms);
                freeItem(self.alloc, removed);
                self.version += 1;
                return .{ .post_final = .{
                    .label = label,
                    .body = body,
                    .more_lines = composed.more_lines,
                    .reason = .event_limit,
                    .stop_exec_id = null,
                } };
            }
            self.maybeQueueTimeoutNoticeLocked(item, timeout_ms);
            if (!queue_slot_available) {
                alloc.free(raw_body);
                return .{ .skipped = .queue_full };
            }
            const label = try alloc.dupe(u8, item.label);
            errdefer alloc.free(label);
            item.events_emitted += 1;
            item.last_event_ms = now_ms;
            self.maybeWarnLowEventsLocked(item);
            return .{ .post_event = .{
                .label = label,
                .body = raw_body,
                .more_lines = composed.more_lines,
            } };
        }

        // 2. `until` checked on every completed non-timeout run, including run 1.
        if (item.until_regex) |*re| {
            if (try self.scanUntilLocked(alloc, item, re, output, true)) |matched_line| {
                defer alloc.free(matched_line);
                const composed = try event_mod.compose(alloc, matched_line);
                defer composed.deinit(alloc);
                const body = try appendEnding(alloc, composed.text, .until);
                errdefer alloc.free(body);
                const label = try alloc.dupe(u8, item.label);
                errdefer alloc.free(label);
                const removed = self.items.orderedRemove(index);
                self.recordEndedLocked(&removed, .until_matched, null, now_ms);
                freeItem(self.alloc, removed);
                self.version += 1;
                return .{ .post_final = .{
                    .label = label,
                    .body = body,
                    .more_lines = composed.more_lines,
                    .reason = .until,
                    .stop_exec_id = null,
                } };
            }
        }

        const composed = try event_mod.compose(alloc, output);
        defer composed.deinit(alloc);
        const fp: schedule_mod.RunFingerprint = .{
            .output_hash = event_mod.textHash(output),
            .exit_code = exit_code,
        };

        // 3. First completed non-timeout run: exit 0 sets baseline silently;
        //    non-zero exit emits an event and sets baseline.
        if (!item.first_run_done) {
            if (exit_code == 0) {
                item.first_run_done = true;
                item.baseline = fp;
                item.last_notice_fingerprint = null;
                return .{ .skipped = .baseline_ok };
            }
            const raw_body = try event_mod.scheduledRunBody(alloc, composed.text, exit_code);
            errdefer alloc.free(raw_body);
            if (item.events_emitted + 1 >= max_events) {
                defer alloc.free(raw_body);
                const body = try appendEnding(alloc, raw_body, .event_limit);
                errdefer alloc.free(body);
                const label = try alloc.dupe(u8, item.label);
                errdefer alloc.free(label);
                self.queueNoticeBestEffortLocked(item.id, item.label, .{ .unexpected_stop = .event_limit }, noticeFingerprint(.unexpected_stop, 1));
                const removed = self.items.orderedRemove(index);
                self.recordEndedLocked(&removed, .event_limit, null, now_ms);
                freeItem(self.alloc, removed);
                self.version += 1;
                return .{ .post_final = .{
                    .label = label,
                    .body = body,
                    .more_lines = composed.more_lines,
                    .reason = .event_limit,
                    .stop_exec_id = null,
                } };
            }
            self.maybeQueueFailureNoticeLocked(item, exit_code);
            if (!queue_slot_available) {
                alloc.free(raw_body);
                return .{ .skipped = .queue_full };
            }
            const label = try alloc.dupe(u8, item.label);
            errdefer alloc.free(label);
            item.first_run_done = true;
            item.baseline = fp;
            item.events_emitted += 1;
            item.last_event_ms = now_ms;
            self.maybeWarnLowEventsLocked(item);
            return .{ .post_event = .{
                .label = label,
                .body = raw_body,
                .more_lines = composed.more_lines,
            } };
        }

        // 4. Subsequent runs: wake only when output or exit code changed.
        if (exit_code == 0) item.last_notice_fingerprint = null;
        if (item.baseline) |prev| {
            if (prev.eql(fp)) {
                if (exit_code != 0) self.maybeQueueFailureNoticeLocked(item, exit_code);
                return .{ .skipped = .unchanged };
            }
        }

        const raw_body = try event_mod.scheduledRunBody(alloc, composed.text, exit_code);
        errdefer alloc.free(raw_body);
        if (item.events_emitted + 1 >= max_events) {
            defer alloc.free(raw_body);
            const body = try appendEnding(alloc, raw_body, .event_limit);
            errdefer alloc.free(body);
            const label = try alloc.dupe(u8, item.label);
            errdefer alloc.free(label);
            self.queueNoticeBestEffortLocked(item.id, item.label, .{ .unexpected_stop = .event_limit }, noticeFingerprint(.unexpected_stop, 1));
            const removed = self.items.orderedRemove(index);
            self.recordEndedLocked(&removed, .event_limit, null, now_ms);
            freeItem(self.alloc, removed);
            self.version += 1;
            return .{ .post_final = .{
                .label = label,
                .body = body,
                .more_lines = composed.more_lines,
                .reason = .event_limit,
                .stop_exec_id = null,
            } };
        }
        if (exit_code != 0) self.maybeQueueFailureNoticeLocked(item, exit_code);
        if (!queue_slot_available) {
            alloc.free(raw_body);
            return .{ .skipped = .queue_full };
        }
        const label = try alloc.dupe(u8, item.label);
        errdefer alloc.free(label);
        item.baseline = fp;
        item.events_emitted += 1;
        item.last_event_ms = now_ms;
        self.maybeWarnLowEventsLocked(item);
        return .{ .post_event = .{
            .label = label,
            .body = raw_body,
            .more_lines = composed.more_lines,
        } };
    }

    /// Evaluates one due tick for a reminder monitor `id`. Reminders skip
    /// `until` and repeat suppression (`ReminderNeverSuppressed`); event 100
    /// posts as `.report` even when the worker `.message` queue is full.
    pub fn fireReminder(
        self: *Registry,
        alloc: Allocator,
        id: []const u8,
        now_ms: i64,
        queue_slot_available: bool,
    ) Allocator.Error!IngestResult {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);

        const index = self.indexOfLocked(id) orelse return .gone;
        const item = &self.items.items[index];
        if (item.kind != .reminder or !isActive(item.*)) return .gone;
        const next_ms = item.next_run_ms orelse return .gone;
        const advanced = schedule_mod.advanceNext(now_ms, next_ms, item.every_ms);
        if (now_ms < next_ms) {
            if (advanced != next_ms) {
                item.next_run_ms = advanced;
                self.version += 1;
            }
            return .buffered;
        }
        item.next_run_ms = advanced;
        self.version += 1;

        const prompt = item.prompt orelse "";
        var safe = try text_utils.encodeTerminalSafe(alloc, prompt, schedule_mod.max_prompt_bytes);
        defer safe.deinit(alloc);

        if (item.events_emitted + 1 >= max_events) {
            const body = try appendEnding(alloc, safe.bytes, .event_limit);
            errdefer alloc.free(body);
            const label = try alloc.dupe(u8, item.label);
            errdefer alloc.free(label);
            self.queueNoticeBestEffortLocked(item.id, item.label, .{ .unexpected_stop = .event_limit }, noticeFingerprint(.unexpected_stop, 1));
            const removed = self.items.orderedRemove(index);
            self.recordEndedLocked(&removed, .event_limit, null, now_ms);
            freeItem(self.alloc, removed);
            self.version += 1;
            return .{ .post_final = .{
                .label = label,
                .body = body,
                .more_lines = 0,
                .reason = .event_limit,
                .stop_exec_id = null,
            } };
        }
        if (!queue_slot_available) return .{ .skipped = .queue_full };

        const label = try alloc.dupe(u8, item.label);
        errdefer alloc.free(label);
        const body = try alloc.dupe(u8, safe.bytes);
        errdefer alloc.free(body);
        item.events_emitted += 1;
        self.menu_revision +%= 1;
        item.last_event_ms = now_ms;
        item.last_check_ms = now_ms;
        self.maybeWarnLowEventsLocked(item);
        return .{ .post_event = .{
            .label = label,
            .body = body,
            .more_lines = 0,
        } };
    }

    /// Removes monitor `id` because a permission rule, sandbox placement, or
    /// shell startup-file epoch revoked its schedule, returning a terminal
    /// `.report` telling the agent why.
    pub fn revokeMonitor(self: *Registry, alloc: Allocator, id: []const u8, reason: []const u8) Allocator.Error!IngestResult {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);

        const index = self.indexOfLocked(id) orelse return .gone;
        const item = &self.items.items[index];
        const body = try event_mod.endedText(alloc, .{ .policy_denied = reason });
        errdefer alloc.free(body);
        const label = try alloc.dupe(u8, item.label);
        errdefer alloc.free(label);
        const stop_exec_id: ?[]u8 = if (item.exec_id.len > 0) try alloc.dupe(u8, item.exec_id) else null;
        errdefer if (stop_exec_id) |exec_id| alloc.free(exec_id);
        if (self.alloc.dupe(u8, reason)) |owned_reason| {
            self.queueNoticeBestEffortLocked(
                item.id,
                item.label,
                .{ .unexpected_stop = .{ .policy_denied = owned_reason } },
                noticeFingerprint(.unexpected_stop, event_mod.textHash(reason)),
            );
        } else |err| {
            debug_trace.logf("monitor", "event=notice_dropped id={f} reason={s}", .{ traceId(item.id), @errorName(err) });
        }
        const removed = self.items.orderedRemove(index);
        self.recordEndedLocked(&removed, .policy_denied, reason, io_mod.milliTimestamp());
        freeItem(self.alloc, removed);
        self.version += 1;
        return .{ .post_final = .{
            .label = label,
            .body = body,
            .more_lines = 0,
            .reason = .policy_denied,
            .stop_exec_id = stop_exec_id,
        } };
    }

    fn indexOfLocked(self: *const Registry, id: []const u8) ?usize {
        for (self.items.items, 0..) |item, index| {
            if (std.mem.eql(u8, item.id, id)) return index;
        }
        return null;
    }

    fn maybeQueueUnexpectedStopLocked(self: *Registry, item: *const Item, ended: event_mod.Ended) void {
        const stop: UnexpectedStop = switch (ended) {
            .exit_code => |code| if (code == 0) return else .{ .exit_code = code },
            .signal => |sig| .{ .signal = sig },
            .unknown => .unknown,
            .event_limit => .event_limit,
            .until, .policy_denied => return,
        };
        const detail: u64 = switch (stop) {
            .exit_code => |code| @bitCast(code),
            .signal => |sig| sig,
            .unknown => 0,
            .event_limit => 1,
            .policy_denied => 2,
        };
        self.queueNoticeBestEffortLocked(item.id, item.label, .{ .unexpected_stop = stop }, noticeFingerprint(.unexpected_stop, detail));
    }

    fn maybeQueueTimeoutNoticeLocked(self: *Registry, item: *Item, timeout_ms: usize) void {
        const fp = noticeFingerprint(.timed_out, @intCast(timeout_ms));
        if (item.last_notice_fingerprint == fp) return;
        if (self.queueNoticeLocked(item.id, item.label, .{ .timed_out = timeout_ms }, fp)) |_| {
            item.last_notice_fingerprint = fp;
        } else |err| {
            debug_trace.logf("monitor", "event=notice_dropped id={f} reason={s}", .{ traceId(item.id), @errorName(err) });
        }
    }

    fn maybeQueueFailureNoticeLocked(self: *Registry, item: *Item, exit_code: i64) void {
        const fp = noticeFingerprint(.failed, @bitCast(exit_code));
        if (item.last_notice_fingerprint == fp) return;
        if (self.queueNoticeLocked(item.id, item.label, .{ .failed = exit_code }, fp)) |_| {
            item.last_notice_fingerprint = fp;
        } else |err| {
            debug_trace.logf("monitor", "event=notice_dropped id={f} reason={s}", .{ traceId(item.id), @errorName(err) });
        }
    }

    fn maybeWarnLowEventsLocked(self: *Registry, item: *Item) void {
        if (item.low_events_warned) return;
        const remaining = max_events -| item.events_emitted;
        if (remaining == 0 or remaining > low_events_warning_remaining) return;
        if (self.queueNoticeLocked(item.id, item.label, .{ .low_events = remaining }, noticeFingerprint(.low_events, remaining))) |_| {
            item.low_events_warned = true;
        } else |err| {
            debug_trace.logf("monitor", "event=notice_dropped id={f} reason={s}", .{ traceId(item.id), @errorName(err) });
        }
    }

    fn queueNoticeBestEffortLocked(self: *Registry, mon_id: []const u8, label: []const u8, kind: NoticeKind, fingerprint: u64) void {
        self.queueNoticeLocked(mon_id, label, kind, fingerprint) catch |err| {
            debug_trace.logf("monitor", "event=notice_dropped id={f} reason={s}", .{ traceId(mon_id), @errorName(err) });
        };
    }

    /// Takes ownership of `kind` on both success and failure (freeing it if dropped or on OOM).
    /// Priority rules per monitor:
    /// - `unexpected_stop` supersedes every lower-priority pending notice for the monitor.
    /// - `timed_out` supersedes `failed` (and drops duplicate identical notices).
    /// - `low_events` is orthogonal to retrying `timed_out`/`failed` so hitting 10/100
    ///   remaining on a failing or timing-out run still surfaces the one-time budget
    ///   warning, ordered after any higher-priority notice for the same monitor.
    fn queueNoticeLocked(self: *Registry, mon_id: []const u8, label: []const u8, kind: NoticeKind, fingerprint: u64) Allocator.Error!void {
        errdefer kind.deinit(self.alloc);
        const new_prio = @backingInt(kind.priority());

        // 1. Terminal stop supersedes all pending lower-priority notices for this monitor.
        if (kind == .unexpected_stop) {
            var idx: usize = 0;
            while (idx < self.pending_notices.items.len) {
                const existing = &self.pending_notices.items[idx];
                if (!std.mem.eql(u8, existing.monitor_id, mon_id)) {
                    idx += 1;
                    continue;
                }
                if (existing.kind == .unexpected_stop and existing.fingerprint == fingerprint) {
                    kind.deinit(self.alloc);
                    return;
                }
                const removed = self.pending_notices.orderedRemove(idx);
                removed.deinit(self.alloc);
            }
            if (self.pending_notices.items.len >= max_pending_notices) {
                debug_trace.logf("monitor", "event=notice_dropped id={f} reason=queue_full", .{traceId(mon_id)});
                kind.deinit(self.alloc);
                return;
            }
            const owned_id = try self.alloc.dupe(u8, mon_id);
            errdefer self.alloc.free(owned_id);
            const owned_label = try self.alloc.dupe(u8, label);
            errdefer self.alloc.free(owned_label);
            try self.pending_notices.append(self.alloc, .{
                .monitor_id = owned_id,
                .label = owned_label,
                .kind = kind,
                .fingerprint = fingerprint,
            });
            return;
        }

        // 2. Budget warning (`low_events`): keep alongside retrying health warnings,
        //    ordered after them; drop only if monitor already stopped or already queued.
        if (kind == .low_events) {
            for (self.pending_notices.items) |existing| {
                if (!std.mem.eql(u8, existing.monitor_id, mon_id)) continue;
                if (existing.kind == .unexpected_stop or existing.kind == .low_events) {
                    kind.deinit(self.alloc);
                    return;
                }
            }
            if (self.pending_notices.items.len >= max_pending_notices) {
                debug_trace.logf("monitor", "event=notice_dropped id={f} reason=queue_full", .{traceId(mon_id)});
                kind.deinit(self.alloc);
                return;
            }
            const owned_id = try self.alloc.dupe(u8, mon_id);
            errdefer self.alloc.free(owned_id);
            const owned_label = try self.alloc.dupe(u8, label);
            errdefer self.alloc.free(owned_label);
            try self.pending_notices.append(self.alloc, .{
                .monitor_id = owned_id,
                .label = owned_label,
                .kind = kind,
                .fingerprint = fingerprint,
            });
            return;
        }

        // 3. Health warning (`timed_out` or `failed`): rank against existing health/stop
        //    notices for this monitor, and insert before any pending `low_events`.
        var low_events_idx: ?usize = null;
        for (self.pending_notices.items, 0..) |*existing, idx| {
            if (!std.mem.eql(u8, existing.monitor_id, mon_id)) continue;
            if (existing.kind == .low_events) {
                if (low_events_idx == null) low_events_idx = idx;
                continue;
            }
            const cur_prio = @backingInt(existing.kind.priority());
            if (new_prio < cur_prio) {
                kind.deinit(self.alloc);
                return;
            }
            if (new_prio == cur_prio and existing.fingerprint == fingerprint) {
                kind.deinit(self.alloc);
                return;
            }
            const owned_id = try self.alloc.dupe(u8, mon_id);
            errdefer self.alloc.free(owned_id);
            const owned_label = try self.alloc.dupe(u8, label);
            errdefer self.alloc.free(owned_label);
            existing.deinit(self.alloc);
            existing.* = .{
                .monitor_id = owned_id,
                .label = owned_label,
                .kind = kind,
                .fingerprint = fingerprint,
            };
            return;
        }
        if (self.pending_notices.items.len >= max_pending_notices) {
            debug_trace.logf("monitor", "event=notice_dropped id={f} reason=queue_full", .{traceId(mon_id)});
            kind.deinit(self.alloc);
            return;
        }
        const owned_id = try self.alloc.dupe(u8, mon_id);
        errdefer self.alloc.free(owned_id);
        const owned_label = try self.alloc.dupe(u8, label);
        errdefer self.alloc.free(owned_label);
        const entry: Notice = .{
            .monitor_id = owned_id,
            .label = owned_label,
            .kind = kind,
            .fingerprint = fingerprint,
        };
        if (low_events_idx) |insert_at| {
            try self.pending_notices.insert(self.alloc, insert_at, entry);
        } else {
            try self.pending_notices.append(self.alloc, entry);
        }
    }

    /// Scans `output_delta` line-by-line against `re`, reassembling lines split
    /// across reads in `item.partial_line`. Returns an owned copy of the first
    /// matching whole line (trailing `\r` stripped), or null if none matched.
    fn scanUntilLocked(
        self: *Registry,
        alloc: Allocator,
        item: *Item,
        re: *const regex.Regex,
        output_delta: []const u8,
        eof: bool,
    ) Allocator.Error!?[]u8 {
        var pos: usize = 0;
        while (pos < output_delta.len) {
            const newline = std.mem.findScalarPos(u8, output_delta, pos, '\n');
            const chunk = output_delta[pos .. newline orelse output_delta.len];
            if (newline == null) {
                try appendPartial(item, self.alloc, chunk);
                break;
            }
            if (item.partial_line.items.len == 0 and !item.partial_overflow) {
                const line = std.mem.trimEnd(u8, chunk, "\r");
                if (re.matches(line)) return try alloc.dupe(u8, line);
            } else {
                try appendPartial(item, self.alloc, chunk);
                const line = std.mem.trimEnd(u8, item.partial_line.items, "\r");
                const matched = re.matches(line);
                if (matched) {
                    const owned = try alloc.dupe(u8, line);
                    item.partial_line.clearRetainingCapacity();
                    item.partial_overflow = false;
                    return owned;
                }
                item.partial_line.clearRetainingCapacity();
                item.partial_overflow = false;
            }
            pos = newline.? + 1;
        }
        if (eof and item.partial_line.items.len > 0) {
            const line = std.mem.trimEnd(u8, item.partial_line.items, "\r");
            const matched = re.matches(line);
            if (matched) {
                const owned = try alloc.dupe(u8, line);
                item.partial_line.clearRetainingCapacity();
                item.partial_overflow = false;
                return owned;
            }
            item.partial_line.clearRetainingCapacity();
            item.partial_overflow = false;
        }
        return null;
    }

    /// What happens to a session's log folder when that session closes.
    pub const CloseLogAction = enum { keep, remove_logs };

    /// Flush plan produced right before a session closes (while its writer lock
    /// is still held). Free `change` with `Change.deinit` when non-null.
    pub const ClosePlan = struct {
        change: ?Change = null,
        log_action: CloseLogAction = .remove_logs,

        pub fn deinit(self: ClosePlan, alloc: Allocator) void {
            if (self.change) |change| change.deinit(alloc);
        }
    };

    /// Pure rule for whether a closing session keeps its log folder.
    pub fn closeLogAction(has_live: bool, has_pending_note: bool) CloseLogAction {
        return if (has_live or has_pending_note) .keep else .remove_logs;
    }

    /// Captures any unsaved monitor record change for `session_id` (bypassing
    /// `saveDue`) and decides whether to keep or remove its log folder. Returns
    /// null when the registry currently belongs to a different session.
    pub fn flushForSession(self: *Registry, alloc: Allocator, session_id: []const u8) Allocator.Error!?ClosePlan {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (self.session) |known| {
            if (!std.mem.eql(u8, known, session_id)) return null;
        }
        if (self.read_only_record) {
            return .{ .change = null, .log_action = .keep };
        }
        const log_action = closeLogAction(self.items.items.len > 0 or self.history.items.len > 0, self.restart_note != null);
        const change = try self.takeChangeLocked(alloc);
        return .{ .change = change, .log_action = log_action };
    }

    /// Whether a restart note is loaded in memory and has not yet posted.
    pub fn hasRestartNote(self: *Registry) bool {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        return self.restart_note != null;
    }

    /// Marks the current session's on-disk record read-only (e.g. a newer
    /// schema version), preventing any overwrite or delete until session switch.
    pub fn setReadOnlyRecord(self: *Registry, value: bool) void {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        self.read_only_record = value;
    }

    pub fn isReadOnlyRecord(self: *Registry) bool {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        return self.read_only_record;
    }

    /// The monitors and next ID to save when they changed since the last save,
    /// copied, or null when the record is current. An empty `entries` slice
    /// means the record goes. Free with `Change.deinit`.
    pub fn takeChange(self: *Registry, alloc: Allocator) Allocator.Error!?Change {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        return self.takeChangeLocked(alloc);
    }

    /// Copies active backing executions (`exec_id.len > 0`) for clean shutdown
    /// to stop synchronously and drain final output before flushing the record.
    pub fn snapshotActiveExecsForClose(self: *Registry, alloc: Allocator) Allocator.Error![]ActiveExec {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        var out: std.ArrayList(ActiveExec) = .empty;
        errdefer {
            for (out.items) |entry| entry.deinit(alloc);
            out.deinit(alloc);
        }
        for (self.items.items) |item| {
            if (item.exec_id.len == 0) continue;
            const id = try alloc.dupe(u8, item.id);
            errdefer alloc.free(id);
            const exec_id = try alloc.dupe(u8, item.exec_id);
            errdefer alloc.free(exec_id);
            try out.append(alloc, .{ .id = id, .kind = item.kind, .exec_id = exec_id });
        }
        return out.toOwnedSlice(alloc);
    }

    /// Records that stream monitor `id`'s child process was confirmed stopped
    /// during clean shutdown, permitting safe stream restart on next reopen.
    pub fn markStreamStoppedForClose(self: *Registry, id: []const u8) void {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        const index = self.indexOfLocked(id) orelse return;
        const item = &self.items.items[index];
        if (item.kind != .stream) return;
        if (item.exec_id.len > 0) {
            if (self.alloc.dupe(u8, "")) |empty| {
                self.alloc.free(item.exec_id);
                item.exec_id = empty;
            } else |_| {}
        }
        item.in_flight = false;
        self.version += 1;
    }

    /// Clears `exec_id` during close while keeping `in_flight = true` so an
    /// interrupted run or unconfirmed stop stays paused on reopen (R3.3).
    pub fn clearExecKeepingInFlight(self: *Registry, id: []const u8) void {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        const index = self.indexOfLocked(id) orelse return;
        const item = &self.items.items[index];
        if (item.exec_id.len > 0) {
            if (self.alloc.dupe(u8, "")) |empty| {
                self.alloc.free(item.exec_id);
                item.exec_id = empty;
            } else |_| {}
        }
        item.in_flight = true;
        self.version += 1;
    }

    /// Marks `session_id` released right before `v2.close()` drops the session's
    /// exclusive writer lock so no worker or late callback writes after release (R3.6).
    pub fn releaseSession(self: *Registry, session_id: []const u8) void {
        const io = io_mod.getIo();
        self.save_mutex.lockUncancelable(io);
        defer self.save_mutex.unlock(io);
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (self.session) |known| {
            if (!std.mem.eql(u8, known, session_id)) return;
        }
        self.session_released = true;
    }

    /// Synchronously persists the current registry snapshot under `save_mutex`
    /// with up to `max_attempts` bounded tries. Guards against mismatched known
    /// session IDs, post-release writes (R3.6), and read-only records (R3.5).
    pub fn persistNow(
        self: *Registry,
        alloc: Allocator,
        home_opt: ?[]const u8,
        session_override: ?[]const u8,
        max_attempts: u8,
    ) PersistResult {
        _ = self.active_saves.fetchAdd(1, .acquire);
        defer _ = self.active_saves.fetchSub(1, .release);
        const io = io_mod.getIo();
        self.save_mutex.lockUncancelable(io);
        defer self.save_mutex.unlock(io);

        var sid_buf: [64]u8 = undefined;
        var sid_len: usize = 0;
        var snap_version: u64 = 0;
        var change: Change = undefined;
        {
            self.mutex.lockUncancelable(io);
            defer self.mutex.unlock(io);
            if (self.read_only_record) return .read_only;
            if (self.session_released) return .skipped;
            if (self.restart_note != null) return .skipped;
            const sid: []const u8 = if (session_override) |req| blk: {
                if (self.session) |known| {
                    if (!std.mem.eql(u8, known, req)) return .skipped;
                }
                break :blk req;
            } else (self.session orelse return .unsaved_session);
            if (sid.len == 0 or sid.len > sid_buf.len) return .skipped;
            if (home_opt == null) return .skipped;
            @memcpy(sid_buf[0..sid.len], sid);
            sid_len = sid.len;
            snap_version = self.version;
            change = self.snapshotEntriesLocked(alloc) catch |err| return .{ .failed = err };
        }
        defer change.deinit(alloc);
        const home = home_opt.?;
        const sid = sid_buf[0..sid_len];

        const attempts = @max(max_attempts, 1);
        var last_err: anyerror = error.Unexpected;
        var attempt: u8 = 0;
        while (attempt < attempts) : (attempt += 1) {
            if (saved.saveWithHistory(alloc, home, sid, change.next_id, change.entries, change.recent)) |_| {
                self.mutex.lockUncancelable(io);
                defer self.mutex.unlock(io);
                if (self.version == snap_version) {
                    self.saved_version = snap_version;
                }
                self.save_failure_reported = false;
                self.periodic_save_failures = 0;
                return .{ .saved = change.entries.len };
            } else |err| {
                last_err = err;
                if (err == error.RecordTooLarge or err == error.InvalidSessionId) break;
            }
        }
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        self.saved_version = self.version -% 1;
        return .{ .failed = last_err };
    }

    fn takeChangeLocked(self: *Registry, alloc: Allocator) Allocator.Error!?Change {
        if (self.read_only_record) return null;
        if (self.version == self.saved_version) return null;
        // Keep the on-disk record intact while an unposted restart note still
        // depends on it (`tests/tla/monitor/MonitorRecords.tla` NoteNotLostBeforePost).
        if (self.restart_note != null) return null;
        const change = try self.snapshotEntriesLocked(alloc);
        self.saved_version = self.version;
        return change;
    }

    fn snapshotEntriesLocked(self: *Registry, alloc: Allocator) Allocator.Error!Change {
        var out: std.ArrayList(saved.Entry) = .empty;
        errdefer {
            freeEntries(alloc, out.items);
            out.deinit(alloc);
        }
        for (self.items.items) |item| {
            const id = try alloc.dupe(u8, item.id);
            errdefer alloc.free(id);
            const label = try alloc.dupe(u8, item.label);
            errdefer alloc.free(label);
            const command = try alloc.dupe(u8, item.command);
            errdefer alloc.free(command);
            const until: ?[]u8 = if (item.until_pattern) |pattern| try alloc.dupe(u8, pattern) else null;
            errdefer if (until) |pattern| alloc.free(pattern);
            const every: ?[]u8 = if (item.every_text) |value| try alloc.dupe(u8, value) else null;
            errdefer if (every) |value| alloc.free(value);
            const prompt: ?[]u8 = if (item.prompt) |value| try alloc.dupe(u8, value) else null;
            errdefer if (prompt) |value| alloc.free(value);
            const workspace_root: ?[]u8 = if (item.workspace_root) |value| try alloc.dupe(u8, value) else null;
            errdefer if (workspace_root) |value| alloc.free(value);
            const placement_profile: ?[]u8 = if (item.placement_profile) |value| try alloc.dupe(u8, value) else null;
            errdefer if (placement_profile) |value| alloc.free(value);
            const start_args_json: ?[]u8 = if (item.start_args_json) |value| try alloc.dupe(u8, value) else null;
            errdefer if (start_args_json) |value| alloc.free(value);
            const pause_reason: ?[]u8 = if (item.pause_reason) |value| try alloc.dupe(u8, value) else null;
            errdefer if (pause_reason) |value| alloc.free(value);
            const preview = if (item.latest_output) |text| try alloc.dupe(u8, text) else null;
            errdefer if (preview) |text| alloc.free(text);
            const baseline: ?saved.Baseline = if (item.baseline) |b|
                .{ .output_hash = b.output_hash, .exit_code = b.exit_code }
            else
                null;
            try out.append(alloc, .{
                .id = id,
                .kind = item.kind,
                .details = .{
                    .last_check_ms = item.last_check_ms,
                    .last_event_ms = item.last_event_ms,
                    .last_exit_code = item.last_exit_code,
                    .last_timed_out = item.last_timed_out,
                    .latest_output = preview,
                    .has_log_file = item.has_log_file,
                    .low_events_warned = item.low_events_warned,
                    .last_notice_fingerprint = item.last_notice_fingerprint,
                },
                .label = label,
                .command = command,
                .until = until,
                .every = every,
                .prompt = prompt,
                .started_at_ms = item.started_at_ms,
                .next_run_ms = item.next_run_ms,
                .events_emitted = item.events_emitted,
                .first_run_done = item.first_run_done,
                .baseline = baseline,
                .last_hash = item.last_hash,
                .workspace_root = workspace_root,
                .placement = if (item.placement) |p| toSavedPlacement(p) else null,
                .placement_profile = placement_profile,
                .start_args_json = start_args_json,
                .paused = item.paused or item.stopping,
                .pause_reason = pause_reason,
                .in_flight = item.in_flight,
            });
        }
        const recent = try alloc.alloc(EndedItem, self.history.items.len);
        var copied: usize = 0;
        errdefer {
            for (recent[0..copied]) |entry| freeEndedItem(alloc, entry);
            alloc.free(recent);
        }
        for (self.history.items, recent) |entry, *copy| {
            copy.* = try cloneEndedItem(alloc, entry);
            copied += 1;
        }
        return .{ .next_id = self.next_id, .entries = try out.toOwnedSlice(alloc), .recent = recent };
    }

    /// Whether the record is out of date, read without copying anything.
    pub fn hasUnsaved(self: *Registry) bool {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (self.read_only_record) return false;
        return self.version != self.saved_version;
    }

    /// Marks streaming monitor `id` as explicitly verified restart-safe (or not)
    /// by the recovery layer. Returns false when `id` is missing, paused, or not a stream.
    pub fn setRestartSafe(self: *Registry, id: []const u8, safe: bool) bool {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        const index = self.indexOfLocked(id) orelse return false;
        const item = &self.items.items[index];
        if (item.kind != .stream or item.paused) return false;
        item.restart_safe = safe;
        return true;
    }

    /// Snapshots metadata of all active (non-paused) streaming monitors so the
    /// app runtime can re-run exact noninteractive readmission without holding
    /// `self.mutex`. Caller frees each element with `deinit` and the slice with `alloc`.
    pub fn snapshotActiveStreamsForUpgrade(self: *Registry, alloc: Allocator) Allocator.Error![]ActiveStreamMeta {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        var out: std.ArrayList(ActiveStreamMeta) = .empty;
        errdefer {
            for (out.items) |entry| entry.deinit(alloc);
            out.deinit(alloc);
        }
        for (self.items.items) |item| {
            if (item.paused or item.kind != .stream) continue;
            const id = try alloc.dupe(u8, item.id);
            errdefer alloc.free(id);
            const exec_id = try alloc.dupe(u8, item.exec_id);
            errdefer alloc.free(exec_id);
            const label = try alloc.dupe(u8, item.label);
            errdefer alloc.free(label);
            const command = try alloc.dupe(u8, item.command);
            errdefer alloc.free(command);
            const until: ?[]u8 = if (item.until_pattern) |v| try alloc.dupe(u8, v) else null;
            errdefer if (until) |v| alloc.free(v);
            const workspace_root: ?[]u8 = if (item.workspace_root) |v| try alloc.dupe(u8, v) else null;
            errdefer if (workspace_root) |v| alloc.free(v);
            const placement_profile: ?[]u8 = if (item.placement_profile) |v| try alloc.dupe(u8, v) else null;
            errdefer if (placement_profile) |v| alloc.free(v);
            try out.append(alloc, .{
                .id = id,
                .exec_id = exec_id,
                .label = label,
                .command = command,
                .until = until,
                .workspace_root = workspace_root,
                .placement = item.placement,
                .placement_profile = placement_profile,
                .events_emitted = item.events_emitted,
            });
        }
        return out.toOwnedSlice(alloc);
    }

    /// Typed snapshot of active (non-paused) streaming monitors eligible to
    /// drain before an automatic upgrade. Paused items never block; in-flight
    /// scheduled checks (including settled checks not yet consumed) and pending
    /// writes block; clean quiet schedules allow; active streams require a saved
    /// session, no unsaved changes, no unconsumed events, writable snapshot, and
    /// explicit `restart_safe` verification.
    pub fn upgradeCandidateSnapshot(
        self: *Registry,
        alloc: Allocator,
        active_session_id: ?[]const u8,
    ) Allocator.Error!UpgradeCandidateSnapshot {
        if (self.active_saves.load(.acquire) > 0) {
            return .{ .block_reason = .unsaved_changes };
        }
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);

        if (self.restart_note != null or self.pending_actions.items.len > 0 or self.pending_notices.items.len > 0 or self.pause_outcomes.items.len > 0) {
            return .{ .saved_version = self.saved_version, .block_reason = .unconsumed_events };
        }
        if (!self.read_only_record and self.version != self.saved_version) {
            return .{ .saved_version = self.saved_version, .block_reason = .unsaved_changes };
        }

        var stream_count: usize = 0;
        for (self.items.items) |item| {
            if (item.stopping) return .{ .block_reason = .unsaved_changes };
            if (item.paused) continue;
            switch (item.kind) {
                .stream => stream_count += 1,
                .scheduled_command => {
                    if (item.in_flight or item.exec_id.len > 0) {
                        return .{
                            .saved_version = self.saved_version,
                            .block_reason = .in_flight_schedule,
                        };
                    }
                },
                .reminder => {},
            }
        }
        if (stream_count == 0) {
            return .{ .saved_version = self.saved_version };
        }
        if (self.read_only_record) {
            return .{
                .saved_version = self.saved_version,
                .block_reason = .read_only_record,
            };
        }

        const sid = active_session_id orelse return .{
            .saved_version = self.saved_version,
            .block_reason = .unsaved_session,
        };
        const known = self.session orelse return .{
            .saved_version = self.saved_version,
            .block_reason = .unsaved_session,
        };
        if (sid.len == 0 or !std.mem.eql(u8, known, sid)) {
            return .{
                .saved_version = self.saved_version,
                .block_reason = .unsaved_session,
            };
        }

        for (self.items.items) |item| {
            if (item.paused or item.kind != .stream) continue;
            if (item.pending.items.len > 0 or item.partial_line.items.len > 0 or item.partial_overflow) {
                return .{
                    .saved_version = self.saved_version,
                    .block_reason = .unconsumed_events,
                };
            }
            if (!item.restart_safe or item.exec_id.len == 0 or item.events_emitted >= max_events) {
                return .{
                    .saved_version = self.saved_version,
                    .block_reason = .unsafe_stream,
                };
            }
        }

        const owned_sid = try alloc.dupe(u8, sid);
        errdefer alloc.free(owned_sid);
        var out: std.ArrayList(UpgradeCandidate) = .empty;
        errdefer {
            for (out.items) |candidate| candidate.deinit(alloc);
            out.deinit(alloc);
        }
        for (self.items.items) |item| {
            if (item.paused or item.kind != .stream) continue;
            const monitor_id = try alloc.dupe(u8, item.id);
            errdefer alloc.free(monitor_id);
            const exec_id = try alloc.dupe(u8, item.exec_id);
            errdefer alloc.free(exec_id);
            try out.append(alloc, .{
                .monitor_id = monitor_id,
                .exec_id = exec_id,
            });
        }
        return .{
            .session_id = owned_sid,
            .saved_version = self.saved_version,
            .block_reason = null,
            .candidates = try out.toOwnedSlice(alloc),
        };
    }

    /// Whether periodic background saving still has retry budget for the
    /// current `version` (resets automatically on any new mutation or success).
    pub fn canRetryPeriodicSave(self: *Registry) bool {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (self.read_only_record or self.version == self.saved_version) return false;
        if (self.periodic_save_failed_version != self.version) return true;
        return self.periodic_save_failures < periodic_save_max_retries;
    }

    /// Records a periodic background save failure under the bounded retry cap.
    /// Returns true only on the first failure in a streak so the UI warns once.
    pub fn notePeriodicSaveFailed(self: *Registry) bool {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        self.saved_version = self.version -% 1;
        if (self.periodic_save_failed_version != self.version) {
            self.periodic_save_failed_version = self.version;
            self.periodic_save_failures = 1;
        } else {
            self.periodic_save_failures +|= 1;
        }
        if (self.save_failure_reported) return false;
        self.save_failure_reported = true;
        return true;
    }

    /// Records a save failure, marking the registry unsaved again. Returns
    /// true only on the first failure in a streak so the UI notifies once.
    pub fn noteSaveFailed(self: *Registry) bool {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        self.saved_version = self.version -% 1;
        if (self.save_failure_reported) return false;
        self.save_failure_reported = true;
        return true;
    }

    /// Clears the save-failure latch and retry count once a snapshot save succeeds.
    pub fn noteSaveSucceeded(self: *Registry) void {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        self.save_failure_reported = false;
        self.periodic_save_failures = 0;
    }

    /// Keeps `text` for the loop to post, and frees the one it replaces.
    pub fn setRestartNote(self: *Registry, text: []u8) void {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (self.restart_note) |old| self.alloc.free(old);
        self.restart_note = text;
    }

    /// The restart note, once, and at most one try a poll gap, so a post that
    /// keeps failing does not spin the loop. Caller frees it with `alloc`.
    pub fn takeRestartNote(self: *Registry, now_ms: i64) ?[]u8 {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        const text = self.restart_note orelse return null;
        if (!event_mod.pollDue(now_ms, self.last_note_ms, event_mod.poll_gap_ms)) return null;
        self.last_note_ms = now_ms;
        self.restart_note = null;
        return text;
    }

    /// Whether a save may be tried now: at most once a poll gap, so a record
    /// that cannot be written is retried slowly.
    pub fn saveDue(self: *Registry, now_ms: i64) bool {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (!event_mod.pollDue(now_ms, self.last_save_ms, event_mod.poll_gap_ms)) return false;
        self.last_save_ms = now_ms;
        return true;
    }

    /// A save failed: the record is out of date again.
    pub fn markUnsaved(self: *Registry) void {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        self.saved_version = self.version -% 1;
    }

    /// Monitors of a session that is no longer open. Free with `freeDeparted`.
    /// `exec_ids` holds the backing `managed_execution` IDs for `stopAll`.
    pub const Departed = struct { session: ?[]u8, exec_ids: [][]u8 };

    /// What `followSession` saw: the monitors of the session that closed, if
    /// any ran, and whether another session opened, whichever way it opened
    /// (launch, the picker, `/resume`, `/new`).
    pub const Followed = struct { departed: ?Departed = null, opened: bool = false };

    pub fn freeDeparted(self: *Registry, departed: Departed) void {
        if (departed.session) |session| self.alloc.free(session);
        for (departed.exec_ids) |id| self.alloc.free(id);
        self.alloc.free(departed.exec_ids);
    }

    /// Records `id` as the open session. When monitors of another session
    /// are still listed, takes them all out and gives their backing execution
    /// IDs back, so the loop stops them: they belong to a conversation that is
    /// gone. Resets `next_id` to 1 for the new conversation before resume raises
    /// it past any saved IDs or log files.
    pub fn followSession(self: *Registry, id: ?[]const u8, conversation: u64) Allocator.Error!Followed {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        const same_session = if (self.session) |known| (id != null and std.mem.eql(u8, known, id.?)) else id == null;
        if (same_session and self.conversation == conversation) return .{};
        const replacement: ?[]u8 = if (same_session) null else if (id) |open| try self.alloc.dupe(u8, open) else null;
        errdefer if (replacement) |value| self.alloc.free(value);
        const departed = try self.takeDeparted();
        for (self.history.items) |entry| freeEndedItem(self.alloc, entry);
        self.history.clearRetainingCapacity();
        for (self.pause_outcomes.items) |outcome| outcome.deinit(self.alloc);
        self.pause_outcomes.clearRetainingCapacity();
        if (self.pending_actions.items.len > 0) {
            debug_trace.logf("monitor", "event=control_dropped count={d} reason=session_changed", .{self.pending_actions.items.len});
            for (self.pending_actions.items) |action| action.deinit(self.alloc);
            self.pending_actions.clearRetainingCapacity();
        }
        self.cancelLogRequestLocked();
        self.menu_revision +%= 1;
        self.conversation = conversation;
        self.next_id = 1;
        self.read_only_record = false;
        self.session_released = false;
        self.save_failure_reported = false;
        self.periodic_save_failures = 0;
        self.periodic_save_failed_version = 0;
        // The departing session's record was already flushed before its writer
        // lock closed; start the newly opened session with no pending save so
        // `saveChange` never overwrites its saved record before resume loads it.
        self.saved_version = self.version;
        if (!same_session) {
            if (self.session) |old| self.alloc.free(old);
            self.session = replacement;
        }
        // A restart note not yet posted belongs to the conversation that closed;
        // its on-disk record stays intact for the next time that session opens.
        if (self.restart_note) |note| {
            self.alloc.free(note);
            self.restart_note = null;
            debug_trace.logf("monitor", "event=restart_note_dropped reason=session_changed", .{});
        }
        if (self.pending_notices.items.len > 0) {
            debug_trace.logf("monitor", "event=notices_dropped count={d} reason=session_changed", .{self.pending_notices.items.len});
            for (self.pending_notices.items) |notice| notice.deinit(self.alloc);
            self.pending_notices.clearRetainingCapacity();
        }
        return .{ .departed = departed, .opened = replacement != null };
    }

    /// Takes out every listed monitor, with the session they ran in, for the
    /// loop to stop. Null when none is listed.
    fn takeDeparted(self: *Registry) Allocator.Error!?Departed {
        if (self.items.items.len == 0) return null;
        const old: ?[]u8 = if (self.session) |known| try self.alloc.dupe(u8, known) else null;
        errdefer if (old) |value| self.alloc.free(value);
        var exec_list: std.ArrayList([]u8) = .empty;
        errdefer {
            for (exec_list.items) |copy| self.alloc.free(copy);
            exec_list.deinit(self.alloc);
        }
        for (self.items.items) |item| {
            if (item.exec_id.len == 0) continue;
            const copy = try self.alloc.dupe(u8, item.exec_id);
            errdefer self.alloc.free(copy);
            try exec_list.append(self.alloc, copy);
        }
        const exec_ids = try exec_list.toOwnedSlice(self.alloc);
        for (self.items.items) |item| freeItem(self.alloc, item);
        self.items.clearRetainingCapacity();
        return .{ .session = old, .exec_ids = exec_ids };
    }

    /// Whether the loop looks now, and records the look when it does.
    pub fn takePoll(self: *Registry, now_ms: i64) bool {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (self.activeCountLocked() == 0) return false;
        if (!event_mod.pollDue(now_ms, self.last_poll_ms, pollGapMs())) return false;
        self.last_poll_ms = now_ms;
        return true;
    }

    pub fn restoreRecent(self: *Registry, recent: []const EndedItem) Allocator.Error!void {
        if (recent.len == 0) return;
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (self.history.items.len != 0) return;
        try self.history.ensureTotalCapacity(self.alloc, recent.len);
        errdefer {
            for (self.history.items) |entry| freeEndedItem(self.alloc, entry);
            self.history.clearRetainingCapacity();
        }
        for (recent) |entry| self.history.appendAssumeCapacity(try cloneEndedItem(self.alloc, entry));
        self.menu_revision +%= 1;
    }

    pub fn restoreDetails(self: *Registry, entry: saved.Entry) Allocator.Error!void {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        const index = self.indexOfLocked(entry.id) orelse return;
        const item = &self.items.items[index];
        const details = entry.details;
        const latest = if (details.latest_output) |text| try self.alloc.dupe(u8, text) else null;
        if (item.latest_output) |old| self.alloc.free(old);
        item.latest_output = latest;
        item.has_log_file = details.has_log_file;
        item.last_event_ms = details.last_event_ms;
        item.last_check_ms = details.last_check_ms;
        item.last_exit_code = details.last_exit_code;
        item.last_timed_out = details.last_timed_out;
        item.low_events_warned = details.low_events_warned;
        item.last_notice_fingerprint = details.last_notice_fingerprint;
    }

    fn recordEndedLocked(self: *Registry, item: *const Item, reason: StopReason, detail: ?[]const u8, now_ms: i64) void {
        const ended = buildEndedItem(self.alloc, item, reason, detail, now_ms) catch |err| {
            debug_trace.logf("monitor", "event=history_drop id={f} reason={s}", .{ traceId(item.id), @errorName(err) });
            return;
        };
        self.history.insert(self.alloc, 0, ended) catch |err| {
            freeEndedItem(self.alloc, ended);
            debug_trace.logf("monitor", "event=history_drop id={f} reason={s}", .{ traceId(item.id), @errorName(err) });
            return;
        };
        self.version += 1;
        while (self.history.items.len > max_history) {
            if (self.history.pop()) |oldest| freeEndedItem(self.alloc, oldest);
        }
        self.menu_revision +%= 1;
    }

    /// Snapshots all running, paused, stopping, and recently ended monitors for
    /// the inline `/monitor` menu without performing disk I/O (derives log paths
    /// purely from `has_log_file`, `home`, `session_id`, and `mon-N` ID).
    /// Caller owns the slice and each row (`row.deinit(alloc)`).
    pub fn snapshotMenuRows(
        self: *Registry,
        alloc: Allocator,
        home: ?[]const u8,
        session_id: ?[]const u8,
    ) Allocator.Error![]menu.Row {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        const total = self.items.items.len + self.history.items.len;
        const out = try alloc.alloc(menu.Row, total);
        var built: usize = 0;
        errdefer {
            for (out[0..built]) |row| row.deinit(alloc);
            alloc.free(out);
        }
        for (self.items.items) |item| {
            const id = try alloc.dupe(u8, item.id);
            errdefer alloc.free(id);
            const label = try alloc.dupe(u8, item.label);
            errdefer alloc.free(label);
            const raw_body = if (item.kind == .reminder) (item.prompt orelse "") else item.command;
            const body = try alloc.dupe(u8, raw_body);
            errdefer alloc.free(body);
            const every: ?[]u8 = if (item.every_text) |e| try alloc.dupe(u8, e) else null;
            errdefer if (every) |e| alloc.free(e);
            const until: ?[]u8 = if (item.until_pattern) |u| try alloc.dupe(u8, u) else null;
            errdefer if (until) |u| alloc.free(u);
            const latest_output: ?[]u8 = if (item.latest_output) |text| try alloc.dupe(u8, text) else null;
            errdefer if (latest_output) |text| alloc.free(text);
            const log_path = try derivedLogPath(alloc, item.kind, item.has_log_file, item.id, home, session_id);
            errdefer if (log_path) |p| alloc.free(p);
            const reason = if (item.paused) item.pause_reason else item.stop_error;
            const stop_detail: ?[]u8 = if (reason) |e| try alloc.dupe(u8, e) else null;
            errdefer if (stop_detail) |e| alloc.free(e);
            out[built] = .{
                .id = id,
                .label = label,
                .kind = item.kind,
                .live_state = liveStateOf(item),
                .body = body,
                .every = every,
                .until = until,
                .events_emitted = item.events_emitted,
                .started_at_ms = item.started_at_ms,
                .last_check_ms = item.last_check_ms,
                .last_exit_code = item.last_exit_code,
                .last_timed_out = item.last_timed_out,
                .next_run_ms = item.next_run_ms,
                .latest_output = latest_output,
                .log_path = log_path,
                .has_log_file = log_path != null,
                .status = if (item.stopping) .stopping else if (item.paused) .paused else .running,
                .stop_detail = stop_detail,
                .run_active = isActive(item) and item.kind == .scheduled_command and item.exec_id.len > 0,
            };
            built += 1;
        }
        for (self.history.items) |entry| {
            const id = try alloc.dupe(u8, entry.id);
            errdefer alloc.free(id);
            const label = try alloc.dupe(u8, entry.label);
            errdefer alloc.free(label);
            const body = try alloc.dupe(u8, entry.body);
            errdefer alloc.free(body);
            const every: ?[]u8 = if (entry.every_text) |e| try alloc.dupe(u8, e) else null;
            errdefer if (every) |e| alloc.free(e);
            const until: ?[]u8 = if (entry.until_pattern) |u| try alloc.dupe(u8, u) else null;
            errdefer if (until) |u| alloc.free(u);
            const latest_output: ?[]u8 = if (entry.latest_output) |text| try alloc.dupe(u8, text) else null;
            errdefer if (latest_output) |text| alloc.free(text);
            const stop_detail: ?[]u8 = if (entry.stop_detail) |d| try alloc.dupe(u8, d) else null;
            errdefer if (stop_detail) |d| alloc.free(d);
            const log_path = try derivedLogPath(alloc, entry.kind, entry.has_log_file, entry.id, home, session_id);
            errdefer if (log_path) |p| alloc.free(p);
            out[built] = .{
                .id = id,
                .label = label,
                .kind = entry.kind,
                .body = body,
                .every = every,
                .until = until,
                .events_emitted = entry.events_emitted,
                .started_at_ms = entry.started_at_ms,
                .last_check_ms = entry.last_check_ms,
                .last_exit_code = entry.last_exit_code,
                .last_timed_out = entry.last_timed_out,
                .latest_output = latest_output,
                .log_path = log_path,
                .has_log_file = log_path != null,
                .status = .ended,
                .stop_reason = entry.stop_reason,
                .stop_detail = stop_detail,
            };
            built += 1;
        }
        return out;
    }

    /// The `list` answer: one line per monitor with its ID, label, command or
    /// prompt, `every` schedule, `until` regex, and event count, or a sentence
    /// when none run. Caller owns the result.
    pub fn listText(self: *Registry, alloc: Allocator) Allocator.Error![]u8 {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (self.items.items.len == 0) return alloc.dupe(u8, "No monitors are running.");
        var out: std.Io.Writer.Allocating = .init(alloc);
        errdefer out.deinit();
        for (self.items.items) |item| {
            const raw_what = if (item.kind == .reminder) (item.prompt orelse "") else item.command;
            var safe_what = try text_utils.encodeTerminalSafeInline(alloc, raw_what, 256);
            defer safe_what.deinit(alloc);
            fmt_rt.print(&out.writer, "{s}\t{s}\t{s}{s}", .{
                item.id,
                item.label,
                if (item.kind == .reminder) "prompt: " else "",
                safe_what.bytes,
            }) catch return error.OutOfMemory;
            if (item.every_text) |every| {
                fmt_rt.print(&out.writer, "\tevery: {s}", .{every}) catch return error.OutOfMemory;
            }
            if (item.until_pattern) |pattern| {
                var safe_until = try text_utils.encodeTerminalSafeInline(alloc, pattern, 128);
                defer safe_until.deinit(alloc);
                fmt_rt.print(&out.writer, "\tuntil: {s} ({d}/{d} events)", .{ safe_until.bytes, item.events_emitted, max_events }) catch return error.OutOfMemory;
            } else {
                fmt_rt.print(&out.writer, "\t{d}/{d} events", .{ item.events_emitted, max_events }) catch return error.OutOfMemory;
            }
            if (item.stopping) {
                out.writer.writeAll("\t[stopping]\n") catch return error.OutOfMemory;
            } else if (item.paused) {
                if (item.pause_reason) |reason| {
                    var safe_reason = try text_utils.encodeTerminalSafeInline(alloc, reason, 128);
                    defer safe_reason.deinit(alloc);
                    fmt_rt.print(&out.writer, "\t[paused: {s}]\n", .{safe_reason.bytes}) catch return error.OutOfMemory;
                } else {
                    out.writer.writeAll("\t[paused]\n") catch return error.OutOfMemory;
                }
            } else {
                out.writer.writeByte('\n') catch return error.OutOfMemory;
            }
        }
        return out.toOwnedSlice();
    }
};

fn appendCapped(list: *std.ArrayList(u8), alloc: Allocator, bytes: []const u8, limit: usize) Allocator.Error!void {
    const room = limit -| list.items.len;
    if (room == 0) return;
    try list.appendSlice(alloc, bytes[0..@min(bytes.len, room)]);
}

fn appendPartial(item: *Item, alloc: Allocator, bytes: []const u8) Allocator.Error!void {
    if (item.partial_overflow or bytes.len == 0) return;
    const room = max_until_line_bytes -| item.partial_line.items.len;
    if (bytes.len > room) {
        if (room > 0) try item.partial_line.appendSlice(alloc, bytes[0..room]);
        item.partial_overflow = true;
        return;
    }
    try item.partial_line.appendSlice(alloc, bytes);
}

fn appendEnding(alloc: Allocator, composed_text: []const u8, how: event_mod.Ended) Allocator.Error![]u8 {
    const ending = try event_mod.endedText(alloc, how);
    defer alloc.free(ending);
    if (composed_text.len == 0) return alloc.dupe(u8, ending);
    return fmt_rt.allocPrint(alloc, "{s}\n{s}", .{ composed_text, ending });
}

/// How a command in `state` ended, for its last event.
pub fn endedOf(state: managed_execution.SnapshotState) event_mod.Ended {
    return switch (state) {
        .running => .unknown,
        .completed => |status| endedFromStatus(status),
        .stopped => |status| if (status) |known| endedFromStatus(known) else .unknown,
        .lost => .unknown,
    };
}

fn endedFromStatus(status: command_contract.CommandStatus) event_mod.Ended {
    return switch (status) {
        .exit_code => |code| .{ .exit_code = code },
        .signal => |number| .{ .signal = number },
        .finished, .indeterminate => .unknown,
    };
}

pub fn toSavedPlacement(placement: command_environment.Placement) saved.Placement {
    return switch (placement) {
        .local => .local,
        .isolated => .isolated,
        .remote => .remote,
    };
}

pub fn fromSavedPlacement(placement: saved.Placement) command_environment.Placement {
    return switch (placement) {
        .local => .local,
        .isolated => .isolated,
        .remote => .remote,
    };
}

/// Frees the strings of entries `takeChange` copied, not the slice.
pub fn freeEntries(alloc: Allocator, entries: []const saved.Entry) void {
    for (entries) |entry| {
        if (entry.id.len > 0) alloc.free(entry.id);
        alloc.free(entry.label);
        alloc.free(entry.command);
        if (entry.until) |pattern| alloc.free(pattern);
        if (entry.every) |value| alloc.free(value);
        if (entry.prompt) |value| alloc.free(value);
        if (entry.workspace_root) |value| alloc.free(value);
        if (entry.placement_profile) |value| alloc.free(value);
        if (entry.start_args_json) |value| alloc.free(value);
        if (entry.pause_reason) |value| alloc.free(value);
        if (entry.details.latest_output) |text| alloc.free(text);
    }
}

fn derivedLogPath(
    alloc: Allocator,
    kind: SourceKind,
    has_log_file: bool,
    id: []const u8,
    home: ?[]const u8,
    session_id: ?[]const u8,
) Allocator.Error!?[]u8 {
    if (kind == .reminder or !has_log_file) return null;
    if (saved.parseMonitorNumber(id) == null) return null;
    const h = home orelse return null;
    const sid = session_id orelse return null;
    return output_log.filePath(alloc, h, sid, id) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => null,
    };
}

fn formatEndedDetail(buf: *[64]u8, ended: event_mod.Ended) ?[]const u8 {
    return switch (ended) {
        .exit_code => |code| std.mem.print(buf, "exit {d}", .{code}) catch null,
        .signal => |sig| std.mem.print(buf, "signal {d}", .{sig}) catch null,
        else => null,
    };
}

fn buildEndedItem(
    alloc: Allocator,
    item: *const Item,
    reason: StopReason,
    detail: ?[]const u8,
    ended_ms: i64,
) Allocator.Error!EndedItem {
    return cloneEndedItem(alloc, .{
        .kind = item.kind,
        .id = item.id,
        .label = item.label,
        .body = if (item.kind == .reminder) item.prompt orelse "" else item.command,
        .start_args_json = item.start_args_json,
        .every_text = item.every_text,
        .until_pattern = item.until_pattern,
        .events_emitted = item.events_emitted,
        .started_at_ms = item.started_at_ms,
        .last_check_ms = item.last_check_ms,
        .last_exit_code = item.last_exit_code,
        .last_timed_out = item.last_timed_out,
        .latest_output = item.latest_output,
        .has_log_file = item.has_log_file,
        .stop_reason = reason,
        .stop_detail = detail,
        .ended_ms = ended_ms,
    });
}

fn cloneEndedItem(alloc: Allocator, item: EndedItem) Allocator.Error!EndedItem {
    var copy = item;
    copy.id = try alloc.dupe(u8, item.id);
    errdefer alloc.free(copy.id);
    copy.label = try alloc.dupe(u8, item.label);
    errdefer alloc.free(copy.label);
    copy.body = try alloc.dupe(u8, item.body);
    errdefer alloc.free(copy.body);
    copy.start_args_json = if (item.start_args_json) |raw| try alloc.dupe(u8, raw) else null;
    errdefer if (copy.start_args_json) |raw| alloc.free(raw);
    copy.every_text = if (item.every_text) |v| try alloc.dupe(u8, v) else null;
    errdefer if (copy.every_text) |v| alloc.free(v);
    copy.until_pattern = if (item.until_pattern) |v| try alloc.dupe(u8, v) else null;
    errdefer if (copy.until_pattern) |v| alloc.free(v);
    copy.latest_output = if (item.latest_output) |v| try alloc.dupe(u8, v) else null;
    errdefer if (copy.latest_output) |v| alloc.free(v);
    copy.stop_detail = if (item.stop_detail) |v| try alloc.dupe(u8, v) else null;
    return copy;
}

fn freeEndedItem(alloc: Allocator, entry: EndedItem) void {
    alloc.free(entry.id);
    alloc.free(entry.label);
    alloc.free(entry.body);
    if (entry.start_args_json) |raw| alloc.free(raw);
    if (entry.every_text) |e| alloc.free(e);
    if (entry.until_pattern) |u| alloc.free(u);
    if (entry.latest_output) |text| alloc.free(text);
    if (entry.stop_detail) |d| alloc.free(d);
}

fn buildAdmissionRequestFromItem(
    alloc: Allocator,
    action: AdmissionAction,
    item: *const Item,
    requested_every: ?[]const u8,
    requested_every_ms: ?i64,
) Allocator.Error!AdmissionRequest {
    const monitor_id = try alloc.dupe(u8, item.id);
    errdefer alloc.free(monitor_id);
    const label = try alloc.dupe(u8, item.label);
    errdefer alloc.free(label);
    const raw_body = if (item.kind == .reminder) (item.prompt orelse "") else item.command;
    const body = try alloc.dupe(u8, raw_body);
    errdefer alloc.free(body);
    const raw_args = if (item.start_args_json) |raw| try alloc.dupe(u8, raw) else null;
    errdefer if (raw_args) |raw| alloc.free(raw);
    const current_every: ?[]u8 = if (item.every_text) |e| try alloc.dupe(u8, e) else null;
    errdefer if (current_every) |e| alloc.free(e);
    const req_every: ?[]u8 = if (requested_every) |e| try alloc.dupe(u8, e) else null;
    errdefer if (req_every) |e| alloc.free(e);
    const until_pattern: ?[]u8 = if (item.until_pattern) |u| try alloc.dupe(u8, u) else null;
    errdefer if (until_pattern) |u| alloc.free(u);
    return .{
        .action = action,
        .monitor_id = monitor_id,
        .kind = item.kind,
        .label = label,
        .body = body,
        .start_args_json = raw_args,
        .current_every = current_every,
        .requested_every = req_every,
        .requested_every_ms = requested_every_ms,
        .until_pattern = until_pattern,
    };
}

fn buildAdmissionRequestFromEnded(alloc: Allocator, entry: *const EndedItem) Allocator.Error!AdmissionRequest {
    const monitor_id = try alloc.dupe(u8, entry.id);
    errdefer alloc.free(monitor_id);
    const label = try alloc.dupe(u8, entry.label);
    errdefer alloc.free(label);
    const body = try alloc.dupe(u8, entry.body);
    errdefer alloc.free(body);
    const raw_args = if (entry.start_args_json) |raw| try alloc.dupe(u8, raw) else null;
    errdefer if (raw_args) |raw| alloc.free(raw);
    const current_every: ?[]u8 = if (entry.every_text) |e| try alloc.dupe(u8, e) else null;
    errdefer if (current_every) |e| alloc.free(e);
    const requested_every: ?[]u8 = if (entry.every_text) |e| try alloc.dupe(u8, e) else null;
    errdefer if (requested_every) |e| alloc.free(e);
    const requested_every_ms: ?i64 = if (entry.every_text) |e| (schedule_mod.parseEvery(e) catch null) else null;
    const until_pattern: ?[]u8 = if (entry.until_pattern) |u| try alloc.dupe(u8, u) else null;
    errdefer if (until_pattern) |u| alloc.free(u);
    return .{
        .action = .restart,
        .monitor_id = monitor_id,
        .kind = entry.kind,
        .label = label,
        .body = body,
        .start_args_json = raw_args,
        .current_every = current_every,
        .requested_every = requested_every,
        .requested_every_ms = requested_every_ms,
        .until_pattern = until_pattern,
    };
}

fn optionalSliceEql(a: ?[]const u8, b: ?[]const u8) bool {
    if (a == null and b == null) return true;
    if (a == null or b == null) return false;
    return std.mem.eql(u8, a.?, b.?);
}

fn liveStateOf(item: Item) menu.LiveState {
    return switch (item.kind) {
        .stream => .watching,
        .scheduled_command => if (item.exec_id.len > 0) .checking else .waiting,
        .reminder => .reminder,
    };
}

fn noticeFingerprint(prio: NoticePriority, detail: u64) u64 {
    var hasher = std.hash.Wyhash.init(0);
    const tag_byte: [1]u8 = .{@backingInt(prio)};
    hasher.update(&tag_byte);
    hasher.update(std.mem.asBytes(&detail));
    return hasher.final();
}

fn composeLatestOutputBestEffort(alloc: Allocator, mon_id: []const u8, output: []const u8) ?[]u8 {
    return composeLatestOutput(alloc, output) catch |err| {
        debug_trace.logf("monitor", "event=latest_output_dropped id={f} reason={s}", .{ traceId(mon_id), @errorName(err) });
        return null;
    };
}

fn utf8StartAtOrAfter(bytes: []const u8, start: usize) usize {
    var i = @min(start, bytes.len);
    while (i < bytes.len and (bytes[i] & 0xC0) == 0x80) i += 1;
    return i;
}

/// Returns the start offset of the last `<= max_bytes` of `encoded` on a UTF-8
/// codepoint boundary without splitting a `\xHH` escape sequence.
fn safeEncodedTailStart(encoded: []const u8, max_bytes: usize) usize {
    if (encoded.len <= max_bytes) return 0;
    var start = utf8StartAtOrAfter(encoded, encoded.len - max_bytes);
    // Avoid starting inside a 4-byte `\xHH` escape emitted by `encodeTerminalSafe`.
    if (start >= 1 and start + 3 <= encoded.len and encoded[start - 1] == '\\' and encoded[start] == 'x') {
        start += 3;
    } else if (start >= 2 and start + 2 <= encoded.len and encoded[start - 2] == '\\' and encoded[start - 1] == 'x') {
        start += 2;
    } else if (start >= 3 and start + 1 <= encoded.len and encoded[start - 3] == '\\' and encoded[start - 2] == 'x') {
        start += 1;
    }
    return utf8StartAtOrAfter(encoded, start);
}

/// Retains a bounded, terminal-safe preview of the newest trailing lines/bytes
/// of `output` in memory (at most `max_latest_output_lines` lines and
/// `max_latest_output_bytes` bytes; R3.7, R4.6). Only inspects the trailing
/// `latest_output_scan_bytes` window so multi-MiB output never triggers a full
/// scan. Preserves the newest bytes/lines on UTF-8 boundaries when an earlier
/// line is oversized. Returns null when blank.
pub fn composeLatestOutput(alloc: Allocator, output: []const u8) Allocator.Error!?[]u8 {
    if (output.len == 0) return null;
    const scan_start = if (output.len > latest_output_scan_bytes)
        utf8StartAtOrAfter(output, output.len - latest_output_scan_bytes)
    else
        0;
    const tail = std.mem.trimEnd(u8, output[scan_start..], "\r\n");
    if (std.mem.trim(u8, tail, " \t\r\n").len == 0) return null;

    // Collect up to `max_latest_output_lines` trailing lines, newest first.
    var rev_raw: [max_latest_output_lines][]const u8 = undefined;
    var raw_count: usize = 0;
    var end: usize = tail.len;
    while (raw_count < max_latest_output_lines) {
        const nl = std.mem.findScalarLast(u8, tail[0..end], '\n');
        const line_start = if (nl) |pos| pos + 1 else 0;
        rev_raw[raw_count] = std.mem.trimEnd(u8, tail[line_start..end], "\r");
        raw_count += 1;
        if (nl) |pos| {
            end = pos;
        } else break;
    }

    // Encode from newest to oldest within `max_latest_output_bytes`, keeping
    // the newest line/bytes intact even when an earlier line is huge.
    var rev_kept: [max_latest_output_lines][]u8 = undefined;
    var kept_count: usize = 0;
    errdefer {
        for (rev_kept[0..kept_count]) |slice| alloc.free(slice);
    }

    var used_bytes: usize = 0;
    for (rev_raw[0..raw_count]) |raw_line| {
        const sep: usize = if (kept_count > 0) 1 else 0;
        if (used_bytes + sep >= max_latest_output_bytes) break;
        const budget = max_latest_output_bytes - used_bytes - sep;
        // `raw_line.len <= latest_output_scan_bytes` (4 KiB), so full escape
        // encoding is bounded (<= 16 KiB) and lets us slice the exact UTF-8 tail.
        var safe = try text_utils.encodeTerminalSafe(alloc, raw_line, latest_output_scan_bytes * 4);
        defer safe.deinit(alloc);
        const start = safeEncodedTailStart(safe.bytes, budget);
        const slice = safe.bytes[start..];
        if (slice.len == 0 and kept_count > 0) break;
        rev_kept[kept_count] = try alloc.dupe(u8, slice);
        kept_count += 1;
        used_bytes += sep + slice.len;
        if (start > 0) break;
    }
    defer {
        for (rev_kept[0..kept_count]) |slice| alloc.free(slice);
    }

    if (kept_count == 0) return null;
    var out = try alloc.alloc(u8, used_bytes);
    errdefer alloc.free(out);
    var pos: usize = 0;
    var i: usize = kept_count;
    while (i > 0) {
        i -= 1;
        if (pos > 0) {
            out[pos] = '\n';
            pos += 1;
        }
        const part = rev_kept[i];
        @memcpy(out[pos .. pos + part.len], part);
        pos += part.len;
    }
    if (std.mem.trim(u8, out[0..pos], " \t\r\n").len == 0) {
        alloc.free(out);
        return null;
    }
    return out;
}

fn freeItem(alloc: Allocator, item: Item) void {
    alloc.free(item.id);
    alloc.free(item.exec_id);
    alloc.free(item.label);
    alloc.free(item.command);
    if (item.until_pattern) |pattern| alloc.free(pattern);
    if (item.until_regex) |re_val| {
        var re = re_val;
        re.deinit(alloc);
    }
    if (item.every_text) |value| alloc.free(value);
    if (item.prompt) |value| alloc.free(value);
    if (item.start_args_json) |value| alloc.free(value);
    if (item.latest_output) |value| alloc.free(value);
    if (item.workspace_root) |value| alloc.free(value);
    if (item.placement_profile) |value| alloc.free(value);
    if (item.pause_reason) |value| alloc.free(value);
    if (item.run_config) |cfg_val| {
        var cfg = cfg_val;
        cfg.deinit();
    }
    var pending = item.pending;
    pending.deinit(alloc);
    var partial = item.partial_line;
    partial.deinit(alloc);
    if (item.stop_error) |err_text| alloc.free(err_text);
}

test "the footer is drawn again only when the number of monitors changes" {
    const alloc = std.testing.allocator;
    var registry: Registry = .{ .alloc = alloc };
    defer registry.deinit();
    try std.testing.expect(!registry.takeCountChange());
    const id1 = try registry.add(alloc, "shell-1", "ci", "true", null);
    defer alloc.free(id1);
    try std.testing.expect(registry.takeCountChange());
    try std.testing.expect(!registry.takeCountChange());
    const id2 = try registry.add(alloc, "shell-2", "log", "true", null);
    defer alloc.free(id2);
    _ = registry.remove(id1);
    // One added and one removed: the same count, nothing to draw.
    try std.testing.expect(!registry.takeCountChange());
    _ = registry.remove(id2);
    try std.testing.expect(registry.takeCountChange());
}

test "a monitor's trace id holds no text of its label, command, or prompt" {
    const alloc = std.testing.allocator;
    var registry: Registry = .{ .alloc = alloc };
    defer registry.deinit();
    const phone = "+1 415 867 5309 call back about the refund";
    const command = "SECRET_TOKEN=sk_live_9f8e7d6c5b sleep 300";
    // With no label the tool passes the prompt or the command as the label.
    const reminder = try registry.addReminder(alloc, phone, phone, "1d", std.time.ms_per_day, 0, null);
    defer alloc.free(reminder);
    const stream = try registry.add(alloc, "shell-4", command, command, null);
    defer alloc.free(stream);
    try std.testing.expectEqualStrings("mon-1", reminder);
    try std.testing.expectEqualStrings("mon-2", stream);

    var line: std.Io.Writer.Allocating = .init(alloc);
    defer line.deinit();
    try line.writer.print("event=start id={f} event=start id={f} exec_id={f}", .{ traceId(reminder), traceId(stream), traceId("shell-4") });
    try std.testing.expectEqualStrings("event=start id=mon-1 event=start id=mon-2 exec_id=shell-4", line.written());

    // An id an older fx made from a label, as a saved session may still hold
    // one, or any other text an id field can carry, shows only as mon-?.
    for ([_][]const u8{ "1-415-867-5309-call-back", "secret-token-sk-live", "fx-main-ci", "mon-", "mon-1x", "shell-", "mon-123456789012345678901", "", "mon-1\x1b[31m" }) |id| {
        line.clearRetainingCapacity();
        try line.writer.print("{f}", .{traceId(id)});
        try std.testing.expectEqualStrings(masked_trace_id, line.written());
    }

    // The label stays where the person's list shows it.
    const listed = try registry.listText(alloc);
    defer alloc.free(listed);
    try std.testing.expect(std.mem.find(u8, listed, "+1 415 867 5309") != null);
}

test "a registry mints mon-N ids, maps exec_ids, and raises next_id past old ids" {
    const alloc = std.testing.allocator;
    var registry: Registry = .{ .alloc = alloc };
    defer registry.deinit();

    const m1 = try registry.add(alloc, "shell-7", "ci", "gh pr checks 1 --watch", null);
    defer alloc.free(m1);
    try std.testing.expectEqualStrings("mon-1", m1);
    try std.testing.expect(registry.contains("mon-1"));
    try std.testing.expect(!registry.contains("shell-7"));

    // Both the backing shell-7 and mon-1 resolve to mon-1 for shell refusal.
    const by_exec = (try registry.monitorIdForExecution(alloc, "shell-7")).?;
    defer alloc.free(by_exec);
    try std.testing.expectEqualStrings("mon-1", by_exec);
    const by_mon = (try registry.monitorIdForExecution(alloc, "mon-1")).?;
    defer alloc.free(by_mon);
    try std.testing.expectEqualStrings("mon-1", by_mon);
    try std.testing.expect((try registry.monitorIdForExecution(alloc, "shell-8")) == null);

    // A failed add (invalid until) never burns a mon-N id.
    try std.testing.expectError(error.InvalidUntil, registry.add(alloc, "shell-8", "bad", "true", "("));
    const m2 = try registry.add(alloc, "shell-9", "ok", "true", "");
    defer alloc.free(m2);
    try std.testing.expectEqualStrings("mon-2", m2);

    // Resume raises next_id past saved records and logs.
    registry.raiseNextId(10);
    const m10 = try registry.add(alloc, "shell-10", "after", "true", null);
    defer alloc.free(m10);
    try std.testing.expectEqualStrings("mon-10", m10);
}

test "the record is taken only when the monitors changed and carries next_id and until" {
    const alloc = std.testing.allocator;
    var registry: Registry = .{ .alloc = alloc };
    defer registry.deinit();
    try std.testing.expect((try registry.takeChange(alloc)) == null);
    const id = try registry.add(alloc, "shell-1", "ci", "true", "merged");
    defer alloc.free(id);
    const first = (try registry.takeChange(alloc)).?;
    defer first.deinit(alloc);
    try std.testing.expectEqual(@as(u64, 2), first.next_id);
    try std.testing.expectEqual(@as(usize, 1), first.entries.len);
    try std.testing.expectEqualStrings("mon-1", first.entries[0].id);
    try std.testing.expectEqualStrings("merged", first.entries[0].until.?);
    try std.testing.expect((try registry.takeChange(alloc)) == null);
    try std.testing.expect(registry.remove(id));
    const empty = (try registry.takeChange(alloc)).?;
    defer empty.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 0), empty.entries.len);
}

test "removeKeeping and restore preserve exec_id, until, pending, and event count" {
    const alloc = std.testing.allocator;
    var registry: Registry = .{ .alloc = alloc };
    defer registry.deinit();
    const id = try registry.add(alloc, "shell-4", "ci", "gh pr checks 9 --watch", "merged");
    defer alloc.free(id);
    const ev = try registry.ingest(alloc, id, "step 1\n", .running, 1000, true, true);
    ev.deinit(alloc);
    const kept = registry.removeKeeping(id).?;
    try std.testing.expect(!registry.contains(id));
    try std.testing.expectEqualStrings("shell-4", kept.exec_id);
    try std.testing.expectEqual(@as(u32, 1), kept.events_emitted);
    registry.restore(kept);
    try std.testing.expect(registry.contains(id));
    const list = try registry.listText(alloc);
    defer alloc.free(list);
    try std.testing.expectEqualStrings("mon-1\tci\tgh pr checks 9 --watch\tuntil: merged (1/100 events)\n", list);
}

test "ingest: until matches a line split across two reads and on the first line" {
    const alloc = std.testing.allocator;
    var registry: Registry = .{ .alloc = alloc };
    defer registry.deinit();
    const id = try registry.add(alloc, "shell-1", "pr", "gh pr checks 1 --watch", "^PR #1 merged$");
    defer alloc.free(id);

    // Split line across two reads, even inside the 10s gap (due = false).
    const first = try registry.ingest(alloc, id, "PR #1 mer", .running, 1000, false, true);
    defer first.deinit(alloc);
    try std.testing.expect(first == .buffered);

    const second = try registry.ingest(alloc, id, "ged\r\nafter\n", .running, 1500, false, true);
    defer second.deinit(alloc);
    try std.testing.expect(second == .post_final);
    try std.testing.expectEqual(EndReason.until, second.post_final.reason);
    try std.testing.expectEqualStrings("PR #1 merged\nmonitor ended: until matched", second.post_final.body);
    try std.testing.expectEqualStrings("shell-1", second.post_final.stop_exec_id.?);
    try std.testing.expect(!registry.contains(id));

    // Match on the very first line on the first read.
    const id2 = try registry.add(alloc, "shell-2", "first", "echo ready", "ready");
    defer alloc.free(id2);
    const hit = try registry.ingest(alloc, id2, "ready\nnoise\n", .running, 2000, true, true);
    defer hit.deinit(alloc);
    try std.testing.expect(hit == .post_final);
    try std.testing.expectEqual(EndReason.until, hit.post_final.reason);
    try std.testing.expectEqualStrings("ready\nmonitor ended: until matched", hit.post_final.body);

    // Partial line closed by command exit (EOF without trailing newline).
    const id3 = try registry.add(alloc, "shell-3", "eof", "printf merged", "merged");
    defer alloc.free(id3);
    const part = try registry.ingest(alloc, id3, "mer", .running, 3000, false, true);
    defer part.deinit(alloc);
    try std.testing.expect(part == .buffered);
    const eof_hit = try registry.ingest(alloc, id3, "ged", .{ .completed = .{ .exit_code = 0 } }, 3500, true, true);
    defer eof_hit.deinit(alloc);
    try std.testing.expect(eof_hit == .post_final);
    try std.testing.expectEqual(EndReason.until, eof_hit.post_final.reason);
    try std.testing.expect(eof_hit.post_final.stop_exec_id == null);
    try std.testing.expectEqualStrings("merged\nmonitor ended: until matched", eof_hit.post_final.body);
}

test "ingest: until wins tie on 100th event and 100th event without until ends monitor" {
    const alloc = std.testing.allocator;
    var registry: Registry = .{ .alloc = alloc };
    defer registry.deinit();

    // Case 1: 99 ordinary events, then `until` matches on event #100 -> `until` wins.
    const id1 = try registry.add(alloc, "shell-1", "tie", "cmd", "merged");
    defer alloc.free(id1);
    var line_buf: [32]u8 = undefined;
    for (1..max_events) |idx| {
        const line = try std.mem.print(&line_buf, "tick-{d}\n", .{idx});
        const res = try registry.ingest(alloc, id1, line, .running, @intCast(idx * 10_000), true, true);
        defer res.deinit(alloc);
        try std.testing.expect(res == .post_event);
    }
    const tie = try registry.ingest(alloc, id1, "PR merged\n", .running, 1_000_000, true, true);
    defer tie.deinit(alloc);
    try std.testing.expect(tie == .post_final);
    try std.testing.expectEqual(EndReason.until, tie.post_final.reason);
    try std.testing.expectEqualStrings("PR merged\nmonitor ended: until matched", tie.post_final.body);
    try std.testing.expect(!registry.contains(id1));

    // Case 2: 100 ordinary events without `until` -> ends on 100th event with `.event_limit`.
    const id2 = try registry.add(alloc, "shell-2", "cap", "cmd", null);
    defer alloc.free(id2);
    for (1..max_events) |idx| {
        const line = try std.mem.print(&line_buf, "step-{d}\n", .{idx});
        const res = try registry.ingest(alloc, id2, line, .running, @intCast(idx * 10_000), true, true);
        defer res.deinit(alloc);
        try std.testing.expect(res == .post_event);
    }
    const last = try registry.ingest(alloc, id2, "step-100\n", .running, 1_000_000, true, true);
    defer last.deinit(alloc);
    try std.testing.expect(last == .post_final);
    try std.testing.expectEqual(EndReason.event_limit, last.post_final.reason);
    try std.testing.expectEqualStrings("step-100\nmonitor ended: reached 100 events", last.post_final.body);
    try std.testing.expectEqualStrings("shell-2", last.post_final.stop_exec_id.?);
    try std.testing.expect(!registry.contains(id2));
}

test "ingest: 1000 lines in one read keeps matching line for until and counts as one event otherwise" {
    const alloc = std.testing.allocator;
    var registry: Registry = .{ .alloc = alloc };
    defer registry.deinit();

    var burst: std.ArrayList(u8) = .empty;
    defer burst.deinit(alloc);
    for (1..1001) |idx| {
        if (idx == 500) {
            try burst.appendSlice(alloc, "TARGET_LINE_500\n");
        } else {
            try burst.print(alloc, "noise-{d}\n", .{idx});
        }
    }

    // With `until`, line 500 is never truncated away by lines 1..499.
    const id1 = try registry.add(alloc, "shell-1", "burst-until", "cmd", "TARGET_LINE_500");
    defer alloc.free(id1);
    const matched = try registry.ingest(alloc, id1, burst.items, .running, 1000, true, true);
    defer matched.deinit(alloc);
    try std.testing.expect(matched == .post_final);
    try std.testing.expectEqual(EndReason.until, matched.post_final.reason);
    try std.testing.expectEqualStrings("TARGET_LINE_500\nmonitor ended: until matched", matched.post_final.body);

    // Without `until`, 1000 lines produce one composed event (+980 more lines) and count as 1 of 100.
    const id2 = try registry.add(alloc, "shell-2", "burst-plain", "cmd", null);
    defer alloc.free(id2);
    const plain = try registry.ingest(alloc, id2, burst.items, .running, 1000, true, true);
    defer plain.deinit(alloc);
    try std.testing.expect(plain == .post_event);
    try std.testing.expectEqual(@as(usize, 980), plain.post_event.more_lines);
    const list = try registry.listText(alloc);
    defer alloc.free(list);
    try std.testing.expect(std.mem.find(u8, list, "1/100 events") != null);
}

test "ingest: stop during ingest returns gone, and queue full drops ordinary events while keeping until and end" {
    const alloc = std.testing.allocator;
    var registry: Registry = .{ .alloc = alloc };
    defer registry.deinit();

    // Concurrent stop before ingest -> `.gone`.
    const id1 = try registry.add(alloc, "shell-1", "stopped", "cmd", null);
    defer alloc.free(id1);
    try std.testing.expect(registry.remove(id1));
    const gone = try registry.ingest(alloc, id1, "late\n", .running, 1000, true, true);
    defer gone.deinit(alloc);
    try std.testing.expect(gone == .gone);

    // Queue full skips ordinary event without incrementing events_emitted,
    // but still delivers `until` (and command exit) as `.post_final`.
    const id2 = try registry.add(alloc, "shell-2", "qfull", "cmd", "merged");
    defer alloc.free(id2);
    const dropped = try registry.ingest(alloc, id2, "ordinary\n", .running, 1000, true, false);
    defer dropped.deinit(alloc);
    try std.testing.expect(dropped == .skipped and dropped.skipped == .queue_full);
    const list = try registry.listText(alloc);
    defer alloc.free(list);
    try std.testing.expect(std.mem.find(u8, list, "(0/100 events)") != null);

    // Even while queue_slot_available is false, `until` fires immediately!
    const final = try registry.ingest(alloc, id2, "merged\n", .running, 1500, false, false);
    defer final.deinit(alloc);
    try std.testing.expect(final == .post_final);
    try std.testing.expectEqual(EndReason.until, final.post_final.reason);
}

test "a switch to another session hands back backing exec_ids and resets next_id" {
    const alloc = std.testing.allocator;
    var registry: Registry = .{ .alloc = alloc };
    defer registry.deinit();
    _ = try registry.followSession("sess-a", 1);
    const m1 = try registry.add(alloc, "shell-1", "ci", "true", null);
    defer alloc.free(m1);
    const m2 = try registry.add(alloc, "shell-2", "log", "true", null);
    defer alloc.free(m2);
    const switched = try registry.followSession("sess-b", 2);
    try std.testing.expect(switched.opened);
    const departed = switched.departed.?;
    defer registry.freeDeparted(departed);
    try std.testing.expectEqualStrings("sess-a", departed.session.?);
    try std.testing.expectEqual(@as(usize, 2), departed.exec_ids.len);
    try std.testing.expectEqualStrings("shell-1", departed.exec_ids[0]);
    try std.testing.expectEqualStrings("shell-2", departed.exec_ids[1]);
    // New session starts from mon-1 again.
    const fresh = try registry.add(alloc, "shell-3", "new", "true", null);
    defer alloc.free(fresh);
    try std.testing.expectEqualStrings("mon-1", fresh);
}

test "a registry refuses monitors past the cap" {
    const alloc = std.testing.allocator;
    var registry: Registry = .{ .alloc = alloc };
    defer registry.deinit();
    var buffer: [16]u8 = undefined;
    for (0..max_monitors) |index| {
        const exec_id = try std.mem.print(&buffer, "shell-{d}", .{index});
        const mon_id = try registry.add(alloc, exec_id, "m", "true", null);
        alloc.free(mon_id);
    }
    try std.testing.expectError(error.TooManyMonitors, registry.add(alloc, "shell-x", "m", "true", null));
}

test "a registry polls at most once a gap, and never with no monitor" {
    const alloc = std.testing.allocator;
    var registry: Registry = .{ .alloc = alloc };
    defer registry.deinit();
    try std.testing.expect(!registry.takePoll(10_000));
    const id = try registry.add(alloc, "shell-1", "m", "true", null);
    defer alloc.free(id);
    try std.testing.expect(registry.takePoll(10_000));
    try std.testing.expect(!registry.takePoll(10_500));
    try std.testing.expect(registry.takePoll(11_000));
}

test "the list names each monitor with its end conditions, and says so when none run" {
    const alloc = std.testing.allocator;
    var registry: Registry = .{ .alloc = alloc };
    defer registry.deinit();
    const none = try registry.listText(alloc);
    defer alloc.free(none);
    try std.testing.expectEqualStrings("No monitors are running.", none);
    const id1 = try registry.add(alloc, "shell-4", "ci", "gh pr checks 9 --watch", null);
    defer alloc.free(id1);
    const one = try registry.listText(alloc);
    defer alloc.free(one);
    try std.testing.expectEqualStrings("mon-1\tci\tgh pr checks 9 --watch\t0/100 events\n", one);
}

test "flushForSession flushes unsaved changes immediately, respects session ownership, and keeps logs while monitors or pending notes exist" {
    const alloc = std.testing.allocator;
    var registry: Registry = .{ .alloc = alloc };
    defer registry.deinit();

    // Open session A and start a monitor, exhausting saveDue so periodic saves would wait.
    _ = try registry.followSession("sess-a", 1);
    try std.testing.expect(registry.saveDue(10_000));
    try std.testing.expect(!registry.saveDue(10_100));
    const id1 = try registry.add(alloc, "shell-1", "ci", "gh pr checks 1 --watch", "merged");
    defer alloc.free(id1);

    // A different session id must not flush or touch sess-a's state.
    try std.testing.expect((try registry.flushForSession(alloc, "sess-b")) == null);
    try std.testing.expect(registry.hasUnsaved());

    // Closing sess-a flushes immediately even inside the saveDue window and keeps logs.
    const plan1 = (try registry.flushForSession(alloc, "sess-a")) orelse return error.ExpectedPlan;
    defer plan1.deinit(alloc);
    try std.testing.expectEqual(Registry.CloseLogAction.keep, plan1.log_action);
    try std.testing.expect(plan1.change != null);
    try std.testing.expectEqual(@as(usize, 1), plan1.change.?.entries.len);
    try std.testing.expectEqualStrings("mon-1", plan1.change.?.entries[0].id);
    try std.testing.expect(!registry.hasUnsaved());

    // Switching to sess-b stops sess-a's monitors without leaving sess-b marked unsaved.
    const switched = try registry.followSession("sess-b", 2);
    if (switched.departed) |departed| registry.freeDeparted(departed);
    try std.testing.expect(switched.opened);
    try std.testing.expect(!registry.hasUnsaved());

    // A pending unposted restart note keeps logs on close even with 0 live monitors,
    // and starting then stopping a monitor before the note posts does not wipe the record.
    registry.setRestartNote(try alloc.dupe(u8, "pending note"));
    const temp_id = try registry.add(alloc, "shell-tmp", "tmp", "sleep 60", null);
    defer alloc.free(temp_id);
    try std.testing.expect(registry.remove(temp_id));
    const plan2 = (try registry.flushForSession(alloc, "sess-b")) orelse return error.ExpectedPlan;
    defer plan2.deinit(alloc);
    try std.testing.expectEqual(Registry.CloseLogAction.keep, plan2.log_action);
    try std.testing.expect(plan2.change == null);

    // Recent monitors still provide access to retained logs.
    const posted = registry.takeRestartNote(20_000).?;
    alloc.free(posted);
    const id2 = try registry.add(alloc, "shell-2", "build", "sleep 60", null);
    defer alloc.free(id2);
    try std.testing.expect(registry.remove(id2));
    const plan3 = (try registry.flushForSession(alloc, "sess-b")) orelse return error.ExpectedPlan;
    defer plan3.deinit(alloc);
    try std.testing.expectEqual(Registry.CloseLogAction.keep, plan3.log_action);
    try std.testing.expect(plan3.change != null);
    try std.testing.expectEqual(@as(usize, 0), plan3.change.?.entries.len);
    try std.testing.expectEqual(2, plan3.change.?.recent.len);
    try std.testing.expectEqualStrings(id2, plan3.change.?.recent[0].id);
    try std.testing.expectEqualStrings(temp_id, plan3.change.?.recent[1].id);

    _ = try registry.followSession("sess-c", 3);
    const empty = (try registry.flushForSession(alloc, "sess-c")).?;
    defer empty.deinit(alloc);
    try std.testing.expectEqual(Registry.CloseLogAction.remove_logs, empty.log_action);
}

fn testRunConfig() RunConfigInput {
    return .{
        .cwd = "/tmp",
        .environment = .legacy,
        .authority = .{ .shell_allowed = .{
            .fingerprint = .{
                .command = "echo ok",
                .resolved_cwd = "/tmp",
                .target_os = .linux,
            },
            .source = .interactive_once,
        } },
    };
}

test "scheduled command: silent baseline, change detection on output or exit code, timeout never sets baseline, skip while running, and 100-event end" {
    const alloc = std.testing.allocator;
    var registry: Registry = .{ .alloc = alloc };
    defer registry.deinit();

    const id = try registry.addScheduledCommand(alloc, "shell-1", "health", "echo ok", "1m", 60_000, 100_000, "DONE", testRunConfig());
    defer alloc.free(id);

    // While run 1 is still active, a due tick skips launching a second run and advances next_run_ms.
    try std.testing.expect((try registry.beginScheduledLaunch(alloc, id, 100_000)) == null);

    // Run 1 times out: emits timeout event, does NOT set baseline!
    const to1 = try registry.completeScheduledRun(alloc, id, "partial", 0, true, 101_000, true);
    defer to1.deinit(alloc);
    try std.testing.expect(to1 == .post_event);
    try std.testing.expect(std.mem.find(u8, to1.post_event.body, "timed out after 60s") != null);

    // Next due tick now launches run 2.
    var launch2 = (try registry.beginScheduledLaunch(alloc, id, 160_000)).?;
    defer launch2.deinit(alloc);
    try std.testing.expect(try registry.attachScheduledExec(id, "shell-2"));

    // Run 2 succeeds with exit 0: sets baseline silently (because timeout never set baseline!).
    const r2 = try registry.completeScheduledRun(alloc, id, "ok\n", 0, false, 161_000, true);
    defer r2.deinit(alloc);
    try std.testing.expectEqual(IngestResult{ .skipped = .baseline_ok }, r2);

    // Run 3 identical output and exit 0: silent unchanged.
    const r3 = try registry.completeScheduledRun(alloc, id, "ok\n", 0, false, 221_000, true);
    defer r3.deinit(alloc);
    try std.testing.expectEqual(IngestResult{ .skipped = .unchanged }, r3);

    // Run 4 same output, different exit code (1): wakes agent!
    const r4 = try registry.completeScheduledRun(alloc, id, "ok\n", 1, false, 281_000, true);
    defer r4.deinit(alloc);
    try std.testing.expect(r4 == .post_event);
    try std.testing.expect(std.mem.find(u8, r4.post_event.body, "exited with code 1") != null);

    // Run 5 same exit 1 and same output: silent!
    const r5 = try registry.completeScheduledRun(alloc, id, "ok\n", 1, false, 341_000, true);
    defer r5.deinit(alloc);
    try std.testing.expectEqual(IngestResult{ .skipped = .unchanged }, r5);

    // Run 6 output changes with queue full: skips without overwriting baseline!
    const r6_full = try registry.completeScheduledRun(alloc, id, "recovered\n", 0, false, 401_000, false);
    defer r6_full.deinit(alloc);
    try std.testing.expectEqual(IngestResult{ .skipped = .queue_full }, r6_full);
    const r6_retry = try registry.completeScheduledRun(alloc, id, "recovered\n", 0, false, 461_000, true);
    defer r6_retry.deinit(alloc);
    try std.testing.expect(r6_retry == .post_event);
    try std.testing.expectEqualStrings("recovered", r6_retry.post_event.body);

    // Run 7 matches until even when queue is full: terminal `.report`!
    const r7 = try registry.completeScheduledRun(alloc, id, "step\nDONE\n", 0, false, 521_000, false);
    defer r7.deinit(alloc);
    try std.testing.expect(r7 == .post_final);
    try std.testing.expectEqual(EndReason.until, r7.post_final.reason);
    try std.testing.expect(!registry.contains(id));
}

test "scheduled command: failed first run emits an event and until matches on the first run" {
    const alloc = std.testing.allocator;
    var registry: Registry = .{ .alloc = alloc };
    defer registry.deinit();

    const id1 = try registry.addScheduledCommand(alloc, "shell-1", "fail1", "false", "1m", 60_000, 100_000, null, testRunConfig());
    defer alloc.free(id1);
    const fail1 = try registry.completeScheduledRun(alloc, id1, "connection refused\n", 7, false, 41_000, true);
    defer fail1.deinit(alloc);
    try std.testing.expect(fail1 == .post_event);
    try std.testing.expect(std.mem.find(u8, fail1.post_event.body, "exited with code 7") != null);

    const id2 = try registry.addScheduledCommand(alloc, "shell-2", "until1", "echo READY", "1m", 60_000, 100_000, "READY", testRunConfig());
    defer alloc.free(id2);
    const hit1 = try registry.completeScheduledRun(alloc, id2, "READY\n", 0, false, 41_000, true);
    defer hit1.deinit(alloc);
    try std.testing.expect(hit1 == .post_final);
    try std.testing.expectEqual(EndReason.until, hit1.post_final.reason);
    try std.testing.expect(!registry.contains(id2));
}

test "reminder: fires every interval without repeat suppression, skips on queue full, and ends at 100 events" {
    const alloc = std.testing.allocator;
    var registry: Registry = .{ .alloc = alloc };
    defer registry.deinit();

    const id = try registry.addReminder(alloc, "daily", "Triage CVEs", "1d", 86_400_000, 100_000, null);
    defer alloc.free(id);

    // Before due: buffered.
    const early = try registry.fireReminder(alloc, id, 99_999, true);
    defer early.deinit(alloc);
    try std.testing.expectEqual(IngestResult.buffered, early);

    // Queue full skips without incrementing event count.
    const full = try registry.fireReminder(alloc, id, 100_000, false);
    defer full.deinit(alloc);
    try std.testing.expectEqual(IngestResult{ .skipped = .queue_full }, full);

    // 99 identical reminders all deliver (no repeat check).
    var t: i64 = 100_000 + 86_400_000;
    for (0..max_events - 1) |_| {
        const res = try registry.fireReminder(alloc, id, t, true);
        defer res.deinit(alloc);
        try std.testing.expect(res == .post_event);
        try std.testing.expectEqualStrings("Triage CVEs", res.post_event.body);
        t += 86_400_000;
    }

    // 100th reminder ends the monitor even when queue is full.
    const last = try registry.fireReminder(alloc, id, t, false);
    defer last.deinit(alloc);
    try std.testing.expect(last == .post_final);
    try std.testing.expectEqual(EndReason.event_limit, last.post_final.reason);
    try std.testing.expect(!registry.contains(id));
}

test "restoreReminder preserves id, started_at_ms, next_run_ms, events_emitted, start_args_json, and 100-event cap without marking unsaved" {
    const alloc = std.testing.allocator;
    var registry: Registry = .{ .alloc = alloc };
    defer registry.deinit();

    const args = "{\"action\":\"start\",\"every\":\"30d\",\"prompt\":\"Rotate keys\",\"label\":\"keys\"}";
    try registry.restoreReminder("mon-4", "keys", "Rotate keys", "30d", 30 * 86_400_000, 1_799_000_000_000, 1_800_000_000_000, 99, "/tmp/ws", args);
    try std.testing.expect(!registry.hasUnsaved());
    try std.testing.expectEqual(@as(usize, 1), registry.count());
    try std.testing.expect(registry.takeCountChange());
    try std.testing.expectError(error.DuplicateId, registry.restoreReminder("mon-4", "dup", "x", "1d", 86_400_000, 1000, 1_800_000_000_000, 0, "/tmp/ws", null));
    try std.testing.expectError(error.InvalidId, registry.restoreReminder("shell-4", "old", "x", "1d", 86_400_000, 1000, 1_800_000_000_000, 0, "/tmp/ws", null));
    try std.testing.expectError(error.EventLimitReached, registry.restoreReminder("mon-5", "done", "x", "1d", 86_400_000, 1000, 1_800_000_000_000, max_events, "/tmp/ws", null));

    // Next minted monitor starts after mon-4.
    const next_id = try registry.addReminder(alloc, "fresh", "Fresh", "1d", 86_400_000, 1_800_000_000_000, null);
    defer alloc.free(next_id);
    try std.testing.expectEqualStrings("mon-5", next_id);

    // takeChange preserves kind, started_at_ms, events_emitted, workspace_root, and start_args_json.
    const change = (try registry.takeChange(alloc)).?;
    defer change.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 2), change.entries.len);
    try std.testing.expectEqualStrings("mon-4", change.entries[0].id);
    try std.testing.expectEqual(saved.EntryKind.reminder, change.entries[0].kind.?);
    try std.testing.expectEqual(@as(i64, 1_799_000_000_000), change.entries[0].started_at_ms);
    try std.testing.expectEqual(@as(u32, 99), change.entries[0].events_emitted);
    try std.testing.expectEqualStrings("/tmp/ws", change.entries[0].workspace_root.?);
    try std.testing.expectEqualStrings(args, change.entries[0].start_args_json.?);

    // Restored at 99/100: its very next due tick is the final 100th event and removes it.
    const final_ev = try registry.fireReminder(alloc, "mon-4", 1_800_000_000_000, false);
    defer final_ev.deinit(alloc);
    try std.testing.expect(final_ev == .post_final);
    try std.testing.expectEqual(EndReason.event_limit, final_ev.post_final.reason);
    try std.testing.expect(!registry.contains("mon-4"));
}

test "restoreScheduledCommand preserves baseline and in_flight transitions, and restorePaused stays inactive in count, poll, and seen" {
    const alloc = std.testing.allocator;
    var registry: Registry = .{ .alloc = alloc };
    defer registry.deinit();

    const base: schedule_mod.RunFingerprint = .{
        .output_hash = event_mod.textHash("green\n"),
        .exit_code = 0,
    };
    try registry.restoreScheduledCommand(
        "mon-2",
        "green",
        "echo green",
        "5m",
        300_000,
        1_799_000_000_000,
        1_800_000_000_000,
        null,
        0,
        true,
        base,
        null,
        "/tmp",
        .local,
        null,
        testRunConfig(),
    );
    try registry.restorePaused(.{
        .id = "mon-3",
        .kind = .stream,
        .label = "watch",
        .command = "sleep 60",
        .started_at_ms = 1_799_000_000_500,
        .workspace_root = "/tmp",
        .placement = .local,
        .paused = true,
        .in_flight = true,
    }, "previous command may still be running after crash");

    // Only active mon-2 counts as running and appears in seen(); paused mon-3 stays in totalCount() and snapshot.
    try std.testing.expectEqual(@as(usize, 1), registry.count());
    try std.testing.expectEqual(@as(usize, 2), registry.totalCount());
    const active = try registry.seen(alloc);
    defer {
        for (active) |s| s.deinit(alloc);
        alloc.free(active);
    }
    try std.testing.expectEqual(@as(usize, 1), active.len);
    try std.testing.expectEqualStrings("mon-2", active[0].id);

    // Overdue tick launches once with in_flight=true, then unchanged output stays silent and clears in_flight.
    var launch = (try registry.beginScheduledLaunch(alloc, "mon-2", 1_800_000_060_000)).?;
    defer launch.deinit(alloc);
    try std.testing.expect((try registry.beginScheduledLaunch(alloc, "mon-2", 1_800_000_061_000)) == null);
    const done = try registry.completeScheduledRun(alloc, "mon-2", "green\n", 0, false, 1_800_000_062_000, true);
    defer done.deinit(alloc);
    try std.testing.expectEqual(IngestResult{ .skipped = .unchanged }, done);

    const listed = try registry.listText(alloc);
    defer alloc.free(listed);
    try std.testing.expect(std.mem.find(u8, listed, "[paused: previous command may still be running after crash]") != null);
}

test "read-only record prevents flush and save changes until session switches, and periodic retries stay bounded" {
    const alloc = std.testing.allocator;
    var registry: Registry = .{ .alloc = alloc };
    defer registry.deinit();

    _ = try registry.followSession("sess-newer", 1);
    registry.setReadOnlyRecord(true);
    registry.markUnsaved();
    try std.testing.expect(!registry.hasUnsaved());
    try std.testing.expect(!registry.canRetryPeriodicSave());
    try std.testing.expect((try registry.takeChange(alloc)) == null);
    const ro_plan = (try registry.flushForSession(alloc, "sess-newer")).?;
    defer ro_plan.deinit(alloc);
    try std.testing.expect(ro_plan.change == null);
    try std.testing.expectEqual(Registry.CloseLogAction.keep, ro_plan.log_action);

    // Switching sessions clears read-only state and bounded periodic retry cap applies per version.
    _ = try registry.followSession("sess-normal", 2);
    try std.testing.expect(!registry.isReadOnlyRecord());
    registry.markUnsaved();
    for (0..periodic_save_max_retries) |attempt| {
        try std.testing.expect(registry.canRetryPeriodicSave());
        const should_notify = registry.notePeriodicSaveFailed();
        try std.testing.expectEqual(attempt == 0, should_notify);
    }
    try std.testing.expect(!registry.canRetryPeriodicSave());
    registry.noteSaveSucceeded();
    try std.testing.expect(registry.noteSaveFailed());
}

test "monitor upgrade snapshot defaults restart_safe false and never infers safety from text" {
    const alloc = std.testing.allocator;
    var registry: Registry = .{ .alloc = alloc };
    defer registry.deinit();

    _ = try registry.followSession("sess-1", 1);
    const stream_id = try registry.add(alloc, "shell-1", "logs", "tail -f /var/log/app.log", null);
    defer alloc.free(stream_id);
    const sched_id = try registry.addScheduledCommand(alloc, "shell-2", "poll", "echo ok", "1m", 60_000, 100_000, null, testRunConfig());
    defer alloc.free(sched_id);
    // Settle initial scheduled run so schedule is quiet while stream is evaluated.
    const settled = try registry.completeScheduledRun(alloc, sched_id, "ok\n", 0, false, 40_000, true);
    defer settled.deinit(alloc);
    const rem_id = try registry.addReminder(alloc, "ping", "check status", "1d", 86_400_000, 100_000, null);
    defer alloc.free(rem_id);

    if (try registry.takeChange(alloc)) |change| change.deinit(alloc);

    // Default restart_safe is false regardless of benign command text.
    try std.testing.expect(!registry.items.items[0].restart_safe);
    var blocked = try registry.upgradeCandidateSnapshot(alloc, "sess-1");
    defer blocked.deinit(alloc);
    try std.testing.expectEqual(@as(?UpgradeBlockReason, .unsafe_stream), blocked.block_reason);
    try std.testing.expect(!blocked.hasEligibleStreams());

    // setRestartSafe rejects non-stream monitors and unknown IDs.
    try std.testing.expect(!registry.setRestartSafe(sched_id, true));
    try std.testing.expect(!registry.setRestartSafe(rem_id, true));
    try std.testing.expect(!registry.setRestartSafe("mon-999", true));
    try std.testing.expect(registry.setRestartSafe(stream_id, true));
    try std.testing.expect(registry.items.items[0].restart_safe);
}

test "monitor upgrade snapshot enforces saved session, no unsaved changes, no unconsumed events, and streams only" {
    const alloc = std.testing.allocator;
    var registry: Registry = .{ .alloc = alloc };
    defer registry.deinit();

    // Empty clean registry has no eligible streams and is not blocked.
    {
        var empty = try registry.upgradeCandidateSnapshot(alloc, null);
        defer empty.deinit(alloc);
        try std.testing.expect(!empty.isBlocked());
        try std.testing.expect(!empty.hasEligibleStreams());
        try std.testing.expectEqual(@as(usize, 0), empty.candidates.len);
    }

    // Add a stream, a settled quiet scheduled command, and a reminder in a saved session.
    _ = try registry.followSession("sess-42", 1);
    const stream_id = try registry.add(alloc, "shell-10", "ci", "tail -f ci.log", "DONE");
    defer alloc.free(stream_id);
    const sched_id = try registry.addScheduledCommand(alloc, "shell-11", "check", "echo ok", "1m", 60_000, 100_000, null, testRunConfig());
    defer alloc.free(sched_id);
    const settled = try registry.completeScheduledRun(alloc, sched_id, "ok\n", 0, false, 40_000, true);
    defer settled.deinit(alloc);
    const rem_id = try registry.addReminder(alloc, "remind", "review", "1d", 86_400_000, 100_000, null);
    defer alloc.free(rem_id);
    try std.testing.expect(registry.setRestartSafe(stream_id, true));

    // Unsaved changes block.
    {
        var snap = try registry.upgradeCandidateSnapshot(alloc, "sess-42");
        defer snap.deinit(alloc);
        try std.testing.expectEqual(@as(?UpgradeBlockReason, .unsaved_changes), snap.block_reason);
    }

    // Save changes.
    if (try registry.takeChange(alloc)) |change| change.deinit(alloc);

    // Unsaved / mismatched session blocks.
    {
        var no_session = try registry.upgradeCandidateSnapshot(alloc, null);
        defer no_session.deinit(alloc);
        try std.testing.expectEqual(@as(?UpgradeBlockReason, .unsaved_session), no_session.block_reason);

        var wrong_session = try registry.upgradeCandidateSnapshot(alloc, "sess-other");
        defer wrong_session.deinit(alloc);
        try std.testing.expectEqual(@as(?UpgradeBlockReason, .unsaved_session), wrong_session.block_reason);
    }

    // Clean saved state returns ONLY the active stream candidate (never scheduled or reminder).
    {
        var eligible = try registry.upgradeCandidateSnapshot(alloc, "sess-42");
        defer eligible.deinit(alloc);
        try std.testing.expect(!eligible.isBlocked());
        try std.testing.expect(eligible.hasEligibleStreams());
        try std.testing.expectEqualStrings("sess-42", eligible.session_id.?);
        try std.testing.expectEqual(@as(usize, 1), eligible.candidates.len);
        try std.testing.expectEqualStrings(stream_id, eligible.candidates[0].monitor_id);
        try std.testing.expectEqualStrings("shell-10", eligible.candidates[0].exec_id);
    }

    // Unconsumed buffered output (inside gap) blocks.
    {
        const buffered = try registry.ingest(alloc, stream_id, "line one\n", .running, 1000, false, true);
        defer buffered.deinit(alloc);
        try std.testing.expectEqual(IngestResult.buffered, buffered);
        var snap = try registry.upgradeCandidateSnapshot(alloc, "sess-42");
        defer snap.deinit(alloc);
        try std.testing.expectEqual(@as(?UpgradeBlockReason, .unconsumed_events), snap.block_reason);

        // Consuming the event unblocks again.
        const posted = try registry.ingest(alloc, stream_id, "", .running, 12_000, true, true);
        defer posted.deinit(alloc);
        try std.testing.expect(posted == .post_event);
        if (try registry.takeChange(alloc)) |change| change.deinit(alloc);
        var after = try registry.upgradeCandidateSnapshot(alloc, "sess-42");
        defer after.deinit(alloc);
        try std.testing.expect(after.hasEligibleStreams());
    }

    // Unconsumed partial `until` line blocks.
    {
        const partial = try registry.ingest(alloc, stream_id, "DO", .running, 13_000, false, true);
        defer partial.deinit(alloc);
        try std.testing.expectEqual(IngestResult.buffered, partial);
        // Clear pending to isolate partial_line check.
        registry.items.items[0].pending.clearRetainingCapacity();
        var snap = try registry.upgradeCandidateSnapshot(alloc, "sess-42");
        defer snap.deinit(alloc);
        try std.testing.expectEqual(@as(?UpgradeBlockReason, .unconsumed_events), snap.block_reason);
        registry.items.items[0].partial_line.clearRetainingCapacity();
    }

    // Unposted restart note blocks.
    {
        registry.setRestartNote(try alloc.dupe(u8, "previous monitor"));
        var snap = try registry.upgradeCandidateSnapshot(alloc, "sess-42");
        defer snap.deinit(alloc);
        try std.testing.expectEqual(@as(?UpgradeBlockReason, .unconsumed_events), snap.block_reason);
        if (registry.takeRestartNote(50_000)) |note| alloc.free(note);
    }

    // markUnsaved blocks again.
    {
        registry.markUnsaved();
        var snap = try registry.upgradeCandidateSnapshot(alloc, "sess-42");
        defer snap.deinit(alloc);
        try std.testing.expectEqual(@as(?UpgradeBlockReason, .unsaved_changes), snap.block_reason);
    }
}

test "monitor upgrade snapshot blocks in-flight schedules and pending writes, allows paused and clean quiet schedules" {
    const alloc = std.testing.allocator;
    var registry: Registry = .{ .alloc = alloc };
    defer registry.deinit();

    _ = try registry.followSession("sess-v2", 1);

    // Paused stream (even with in_flight = true from a prior crash) never blocks upgrade.
    try registry.restorePaused(.{
        .id = "mon-1",
        .kind = .stream,
        .label = "paused-watch",
        .command = "sleep 60",
        .started_at_ms = 1_000,
        .workspace_root = "/tmp",
        .placement = .local,
        .paused = true,
        .in_flight = true,
    }, "previous command may still be running after crash");
    {
        var snap = try registry.upgradeCandidateSnapshot(alloc, "sess-v2");
        defer snap.deinit(alloc);
        try std.testing.expect(!snap.isBlocked());
        try std.testing.expect(!snap.hasEligibleStreams());
        try std.testing.expect(!registry.setRestartSafe("mon-1", true));
    }

    // Scheduled command in flight blocks (even after takeChange persisted in_flight=true,
    // covering both running checks and terminal checks not yet consumed by completeScheduledRun).
    const sched_id = try registry.addScheduledCommand(alloc, "shell-2", "check", "echo ok", "5m", 300_000, 500_000, null, testRunConfig());
    defer alloc.free(sched_id);
    if (try registry.takeChange(alloc)) |change| change.deinit(alloc);
    {
        var snap = try registry.upgradeCandidateSnapshot(alloc, "sess-v2");
        defer snap.deinit(alloc);
        try std.testing.expectEqual(@as(?UpgradeBlockReason, .in_flight_schedule), snap.block_reason);
    }

    // Once settled and saved, a clean quiet schedule allows upgrade.
    const settled = try registry.completeScheduledRun(alloc, sched_id, "ok\n", 0, false, 40_000, true);
    defer settled.deinit(alloc);
    if (try registry.takeChange(alloc)) |change| change.deinit(alloc);
    {
        var snap = try registry.upgradeCandidateSnapshot(alloc, "sess-v2");
        defer snap.deinit(alloc);
        try std.testing.expect(!snap.isBlocked());
        try std.testing.expect(!snap.hasEligibleStreams());
    }

    // Pending write (active_saves > 0) blocks even when version == saved_version.
    _ = registry.active_saves.fetchAdd(1, .acquire);
    {
        var snap = try registry.upgradeCandidateSnapshot(alloc, "sess-v2");
        defer snap.deinit(alloc);
        try std.testing.expectEqual(@as(?UpgradeBlockReason, .unsaved_changes), snap.block_reason);
    }
    _ = registry.active_saves.fetchSub(1, .release);

    // Read-only record with an active stream blocks so we never promise a clean snapshot we cannot write.
    const stream_id = try registry.addWithMeta(alloc, "shell-3", "watch", "sleep 60", null, .{
        .workspace_root = "/tmp",
        .placement = .local,
    });
    defer alloc.free(stream_id);
    try std.testing.expect(registry.setRestartSafe(stream_id, true));
    if (try registry.takeChange(alloc)) |change| change.deinit(alloc);
    registry.setReadOnlyRecord(true);
    {
        var snap = try registry.upgradeCandidateSnapshot(alloc, "sess-v2");
        defer snap.deinit(alloc);
        try std.testing.expectEqual(@as(?UpgradeBlockReason, .read_only_record), snap.block_reason);
    }
}

test "persistNow guards mismatched session IDs, post-release writes, read-only records, and unsaved conversations" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);

    var registry: Registry = .{ .alloc = alloc };
    defer registry.deinit();

    // Unsaved conversation (no session) returns .unsaved_session without touching disk.
    const id1 = try registry.addReminder(alloc, "rem", "Check", "30d", 30 * 86_400_000, 1_800_000_000_000, null);
    defer alloc.free(id1);
    try std.testing.expectEqual(PersistResult.unsaved_session, registry.persistNow(alloc, home, null, 1));

    // Attach to sess-a: mismatched override sess-b is refused (.skipped) and writes nothing for sess-b.
    const followed = try registry.followSession("sess-a", 1);
    if (followed.departed) |d| registry.freeDeparted(d);
    const id2 = try registry.addReminder(alloc, "rem2", "Check 2", "30d", 30 * 86_400_000, 1_800_000_000_000, null);
    defer alloc.free(id2);
    try std.testing.expectEqual(PersistResult.skipped, registry.persistNow(alloc, home, "sess-b", 1));
    try std.testing.expect(saved.load(alloc, home, "sess-b") == null);

    // Matching session saves cleanly.
    try std.testing.expectEqual(PersistResult{ .saved = 1 }, registry.persistNow(alloc, home, "sess-a", 1));
    var loaded = saved.load(alloc, home, "sess-a").?;
    loaded.deinit();

    // Read-only record returns .read_only (never .saved or .skipped).
    registry.setReadOnlyRecord(true);
    try std.testing.expectEqual(PersistResult.read_only, registry.persistNow(alloc, home, "sess-a", 1));
    registry.setReadOnlyRecord(false);

    // Releasing sess-a blocks all subsequent writes to sess-a until another session opens.
    registry.releaseSession("sess-a");
    try std.testing.expectEqual(PersistResult.skipped, registry.persistNow(alloc, home, "sess-a", 1));
    try std.testing.expectEqual(PersistResult.skipped, registry.persistNow(alloc, home, null, 1));
}

test "monitor activity: Item records started_at_ms and Registry.activity excludes reminders and tracks earliest live watch" {
    const alloc = std.testing.allocator;
    var registry: Registry = .{ .alloc = alloc };
    defer registry.deinit();

    // Empty registry reports no live watch activity.
    try std.testing.expectEqual(Registry.Activity{}, registry.activity());

    // A reminder alone is excluded from live watch activity even though it has started_at_ms.
    const rem_id = try registry.addReminder(alloc, "daily", "Check CI", "1d", 86_400_000, 999_000, null);
    defer alloc.free(rem_id);
    try std.testing.expectEqual(@as(usize, 1), registry.count());
    try std.testing.expect(registry.items.items[0].started_at_ms > 0);
    registry.items.items[0].started_at_ms = 1_000;
    try std.testing.expectEqual(Registry.Activity{ .reminders = 1 }, registry.activity());

    // Stream and scheduled command both count; earliest start ignores the earlier reminder.
    const stream_id = try registry.add(alloc, "shell-1", "logs", "tail -f app.log", null);
    defer alloc.free(stream_id);
    try std.testing.expect(registry.items.items[1].started_at_ms > 0);
    registry.items.items[1].started_at_ms = 5_000;

    const run_config: RunConfigInput = .{
        .cwd = "/Users/example/work",
        .environment = .workspace_clean,
        .authority = .{ .direct_only = .{
            .command = "echo ok",
            .resolved_cwd = "/Users/example/work",
            .target_os = .linux,
            .environment = .workspace_clean,
            .execution_mode = .captured,
            .placement = .local,
        } },
    };
    const sched_id = try registry.addScheduledCommand(alloc, "shell-2", "poll", "echo ok", "5m", 300_000, 500_000, null, run_config);
    defer alloc.free(sched_id);
    try std.testing.expect(registry.items.items[2].started_at_ms > 0);
    registry.items.items[2].started_at_ms = 3_000;

    const both = registry.activity();
    try std.testing.expectEqual(@as(usize, 2), both.count);
    try std.testing.expectEqual(@as(i64, 3_000), both.earliest_started_at_ms);

    // Removing and restoring preserves started_at_ms; removing earliest advances to remaining watch.
    const kept = registry.removeKeeping(sched_id).?;
    try std.testing.expectEqual(@as(i64, 3_000), kept.started_at_ms);
    try std.testing.expectEqual(Registry.Activity{ .reminders = 1, .count = 1, .earliest_started_at_ms = 5_000 }, registry.activity());
    registry.restore(kept);
    try std.testing.expectEqual(Registry.Activity{ .reminders = 1, .count = 2, .earliest_started_at_ms = 3_000 }, registry.activity());

    try std.testing.expect(registry.remove(stream_id));
    try std.testing.expect(registry.remove(sched_id));
    try std.testing.expectEqual(Registry.Activity{ .reminders = 1 }, registry.activity());
    try std.testing.expectEqual(@as(usize, 1), registry.count());
}

test "monitor controls: pause binds stopping state to active exec, blocks overlap until settled, retains error on failure, and drops buffered bytes" {
    const alloc = std.testing.allocator;
    var registry: Registry = .{ .alloc = alloc };
    defer registry.deinit();

    const stream_id = try registry.add(alloc, "shell-1", "watch", "tail -f log", "DONE");
    defer alloc.free(stream_id);
    const sched_id = try registry.addScheduledCommand(alloc, "shell-2", "sched", "echo ok", "5m", 300_000, 500_000, null, testRunConfig());
    defer alloc.free(sched_id);

    // Buffer pending and partial-line bytes before pausing to exercise R3.8 discard path.
    const buf_res = try registry.ingest(alloc, stream_id, "line1\npartial", .running, 1000, false, true);
    defer buf_res.deinit(alloc);
    try std.testing.expectEqual(IngestResult.buffered, buf_res);
    try std.testing.expect(registry.hasPending(stream_id));

    try std.testing.expectEqual(@as(usize, 2), registry.count());
    try std.testing.expect(registry.takeCountChange());

    // Pause active stream watch -> enters `.stopping` bound to `shell-1`, excluded from active count & seen.
    const p1 = try registry.pause(alloc, stream_id);
    defer p1.deinit(alloc);
    try std.testing.expect(p1 == .stopping);
    try std.testing.expectEqualStrings("shell-1", p1.stopping.stop_exec_id);
    try std.testing.expectEqual(2, registry.totalCount());
    try std.testing.expectEqual(1, registry.activity().count);
    try std.testing.expect(!registry.hasPending(stream_id));
    try std.testing.expectEqual(@as(usize, 1), registry.count());
    try std.testing.expectEqual(@as(usize, 0), registry.pausedCount());
    try std.testing.expect(registry.takeCountChange());

    // While stopping: bound to shell-1, late ingest returns `.gone`, resume is blocked with `.stopping`.
    const owner = (try registry.monitorIdForExecution(alloc, "shell-1")).?;
    defer alloc.free(owner);
    try std.testing.expectEqualStrings(stream_id, owner);

    const late_stream = try registry.ingest(alloc, stream_id, "late\n", .running, 10_000, true, true);
    defer late_stream.deinit(alloc);
    try std.testing.expectEqual(IngestResult.gone, late_stream);

    const blocked_resume = try registry.requestResume(alloc, stream_id);
    defer blocked_resume.deinit(alloc);
    try std.testing.expectEqual(ResumeResult.stopping, blocked_resume);

    // Stop failure keeps `.stopping` bound to `shell-1` and records the failure outcome.
    registry.finishPauseStop(stream_id, "shell-1", "StopTimedOut");
    try std.testing.expectEqual(@as(usize, 0), registry.pausedCount());
    const fail_outcomes = try registry.drainPauseOutcomes(alloc);
    defer {
        for (fail_outcomes) |o| o.deinit(alloc);
        alloc.free(fail_outcomes);
    }
    try std.testing.expectEqual(@as(usize, 1), fail_outcomes.len);
    try std.testing.expectEqualStrings("StopTimedOut", fail_outcomes[0].err_name.?);

    // Once the execution stops cleanly, `.stopping` settles into `.paused`, then resume returns `.needs_admission`.
    registry.finishPauseStop(stream_id, "shell-1", null);
    try std.testing.expectEqual(@as(usize, 1), registry.pausedCount());
    try std.testing.expect((try registry.monitorIdForExecution(alloc, "shell-1")) == null);
    const ok_outcomes = try registry.drainPauseOutcomes(alloc);
    defer {
        for (ok_outcomes) |o| o.deinit(alloc);
        alloc.free(ok_outcomes);
    }
    try std.testing.expectEqual(@as(usize, 1), ok_outcomes.len);
    try std.testing.expect(ok_outcomes[0].err_name == null);

    const r_stream = try registry.requestResume(alloc, stream_id);
    defer r_stream.deinit(alloc);
    try std.testing.expect(r_stream == .needs_admission);
    try std.testing.expectEqual(AdmissionAction.resume_stream, r_stream.needs_admission.action);
    try std.testing.expect(try registry.completeResumeStream(stream_id, "shell-1-new"));
    try std.testing.expectEqual(@as(usize, 2), registry.count());
    // Re-pause stream so count test below matches expected values.
    const p1b = try registry.pause(alloc, stream_id);
    defer p1b.deinit(alloc);
    registry.finishPauseStop(stream_id, "shell-1-new", null);
    const drained_b = try registry.drainPauseOutcomes(alloc);
    for (drained_b) |o| o.deinit(alloc);
    alloc.free(drained_b);

    // Pause active scheduled command: blocks resume, check_now, change_interval, attach, and late complete while stopping.
    const p2 = try registry.pause(alloc, sched_id);
    defer p2.deinit(alloc);
    try std.testing.expect(p2 == .stopping);
    try std.testing.expectEqualStrings("shell-2", p2.stopping.stop_exec_id);
    try std.testing.expectEqual(@as(usize, 0), registry.count());
    try std.testing.expect(!registry.takePoll(600_000));
    try std.testing.expect((try registry.beginScheduledLaunch(alloc, sched_id, 600_000)) == null);
    try std.testing.expect(!(try registry.attachScheduledExec(sched_id, "shell-late")));
    try std.testing.expectEqual(ResumeResult.stopping, try registry.requestResume(alloc, sched_id));
    var blocked_check = try registry.beginCheckNow(alloc, sched_id);
    defer blocked_check.deinit(alloc);
    try std.testing.expect(blocked_check == .stopping);
    try std.testing.expectEqual(ChangeIntervalResult.stopping, try registry.requestChangeInterval(alloc, sched_id, "10m"));

    const late_sched = try registry.completeScheduledRun(alloc, sched_id, "boom\n", 1, false, 600_000, true);
    defer late_sched.deinit(alloc);
    try std.testing.expectEqual(IngestResult.gone, late_sched);

    // After stop finishes, requestResume returns `.resume_scheduled` and completeResumeScheduled restores polling.
    registry.finishPauseStop(sched_id, "shell-2", null);
    const r_sched = try registry.requestResume(alloc, sched_id);
    defer r_sched.deinit(alloc);
    try std.testing.expect(r_sched == .needs_admission);
    try std.testing.expectEqual(AdmissionAction.resume_scheduled, r_sched.needs_admission.action);
    try std.testing.expect(try registry.completeResumeScheduled(sched_id, testRunConfig(), 600_000));
    try std.testing.expectEqual(@as(usize, 1), registry.count());
    try std.testing.expect(registry.takePoll(600_000));

    // Pausing when no exec is active settles immediately to `.paused`.
    const p3 = try registry.pause(alloc, sched_id);
    defer p3.deinit(alloc);
    try std.testing.expectEqual(PauseResult.paused, p3);
    try std.testing.expectEqual(@as(usize, 2), registry.pausedCount());
}

test "monitor controls: check now prevents overlap and preserves next_run_ms" {
    const alloc = std.testing.allocator;
    var registry: Registry = .{ .alloc = alloc };
    defer registry.deinit();

    const id = try registry.addScheduledCommand(alloc, "shell-1", "health", "echo ok", "5m", 300_000, 500_000, null, testRunConfig());
    defer alloc.free(id);

    // While initial run is active, Check now refuses overlap.
    var busy = try registry.beginCheckNow(alloc, id);
    defer busy.deinit(alloc);
    try std.testing.expect(busy == .already_running);

    // Settle initial run -> exec_id is cleared.
    const r1 = try registry.completeScheduledRun(alloc, id, "ok\n", 0, false, 200_000, true);
    defer r1.deinit(alloc);

    // Check now launches and preserves next_run_ms = 500_000!
    var check = try registry.beginCheckNow(alloc, id);
    defer check.deinit(alloc);
    try std.testing.expect(check == .launch);
    try std.testing.expect(try registry.attachScheduledExec(id, "shell-check"));
    // Overlapping attach is rejected.
    try std.testing.expect(!(try registry.attachScheduledExec(id, "shell-overlap")));

    const seen_after = try registry.seen(alloc);
    defer {
        for (seen_after) |s| s.deinit(alloc);
        alloc.free(seen_after);
    }
    try std.testing.expectEqual(@as(?i64, 500_000), seen_after[0].next_run_ms);
    try std.testing.expectEqualStrings("shell-check", seen_after[0].exec_id);
}

test "monitor controls: change interval validates via schedule.parseEvery and returns typed admission request without mutating cadence" {
    const alloc = std.testing.allocator;
    var registry: Registry = .{ .alloc = alloc };
    defer registry.deinit();

    const id = try registry.addScheduledCommand(alloc, "", "ci", "echo ok", "5m", 300_000, 500_000, "^DONE$", testRunConfig());
    defer alloc.free(id);
    const watch_id = try registry.add(alloc, "shell-w", "logs", "tail -f log", null);
    defer alloc.free(watch_id);

    try std.testing.expectEqual(ChangeIntervalResult.invalid_format, try registry.requestChangeInterval(alloc, id, "bogus"));
    try std.testing.expectEqual(ChangeIntervalResult.out_of_range, try registry.requestChangeInterval(alloc, id, "10s"));
    try std.testing.expectEqual(ChangeIntervalResult.out_of_range, try registry.requestChangeInterval(alloc, id, "31d"));
    try std.testing.expectEqual(ChangeIntervalResult.unchanged, try registry.requestChangeInterval(alloc, id, "5m"));
    try std.testing.expectEqual(ChangeIntervalResult.not_schedulable, try registry.requestChangeInterval(alloc, watch_id, "1m"));

    const req_res = try registry.requestChangeInterval(alloc, id, " 10m ");
    defer req_res.deinit(alloc);
    try std.testing.expect(req_res == .needs_admission);
    try std.testing.expectEqual(AdmissionAction.change_interval, req_res.needs_admission.action);
    try std.testing.expectEqualStrings("5m", req_res.needs_admission.current_every.?);
    try std.testing.expectEqualStrings("10m", req_res.needs_admission.requested_every.?);
    try std.testing.expectEqual(@as(?i64, 600_000), req_res.needs_admission.requested_every_ms);
    try std.testing.expectEqualStrings("^DONE$", req_res.needs_admission.until_pattern.?);

    // Cadence must remain 5m until fresh admission succeeds.
    const rows = try registry.snapshotMenuRows(alloc, null, null);
    defer {
        for (rows) |row| row.deinit(alloc);
        alloc.free(rows);
    }
    try std.testing.expectEqualStrings("5m", rows[0].every.?);
}

test "monitor controls: recent ended history is bounded to 16, records stop reasons, clears on session switch, and restart requests fresh admission" {
    const alloc = std.testing.allocator;
    var registry: Registry = .{ .alloc = alloc };
    defer registry.deinit();

    // Add and stop 20 monitors -> history must hold only the most recent 16 (mon-20 down to mon-5).
    var buf: [32]u8 = undefined;
    for (1..21) |i| {
        const exec = try std.mem.print(&buf, "shell-{d}", .{i});
        const id = try registry.add(alloc, exec, "watch", "echo hi", null);
        defer alloc.free(id);
        const kept = registry.removeKeeping(id).?;
        registry.freeKeptWithReason(kept, if (i % 2 == 0) .user_stopped else .agent_stopped, null);
    }
    try std.testing.expectEqual(@as(usize, max_history), registry.historyCount());

    const rows = try registry.snapshotMenuRows(alloc, null, null);
    defer {
        for (rows) |row| row.deinit(alloc);
        alloc.free(rows);
    }
    try std.testing.expectEqual(@as(usize, max_history), rows.len);
    try std.testing.expectEqualStrings("mon-20", rows[0].id);
    try std.testing.expectEqual(Status.ended, rows[0].status);
    try std.testing.expectEqual(StopReason.user_stopped, rows[0].stop_reason.?);
    try std.testing.expectEqualStrings("mon-5", rows[max_history - 1].id);
    try std.testing.expectEqual(StopReason.agent_stopped, rows[max_history - 1].stop_reason.?);

    // Explicit restart of ended monitor returns typed AdmissionRequest with no prior authority.
    const restart = try registry.requestRestartEnded(alloc, "mon-20");
    defer restart.deinit(alloc);
    try std.testing.expect(restart == .needs_admission);
    try std.testing.expectEqual(AdmissionAction.restart, restart.needs_admission.action);
    try std.testing.expectEqualStrings("mon-20", restart.needs_admission.monitor_id);
    try std.testing.expectEqualStrings("echo hi", restart.needs_admission.body);
    try std.testing.expectEqual(@as(usize, 0), registry.count());

    // Evicted monitor is not restartable.
    try std.testing.expectEqual(RestartResult.not_found, try registry.requestRestartEnded(alloc, "mon-1"));

    // Session switch clears history so ended monitors never leak across sessions.
    _ = try registry.followSession("sess-next", 2);
    try std.testing.expectEqual(@as(usize, 0), registry.historyCount());
}

test "monitor controls: requestChangeInterval and applyAdmittedInterval refuse inflight scheduled run and preserve prior state" {
    const alloc = std.testing.allocator;
    var registry: Registry = .{ .alloc = alloc };
    defer registry.deinit();

    const id = try registry.addScheduledCommand(alloc, "shell-active", "ci", "echo ok", "5m", 300_000, 500_000, null, testRunConfig());
    defer alloc.free(id);

    try std.testing.expectEqual(IntervalApplyCheck.run_active, registry.canChangeInterval(id));
    try std.testing.expectEqual(ChangeIntervalResult.run_active, try registry.requestChangeInterval(alloc, id, "10m"));
    try std.testing.expect(!(try registry.applyAdmittedInterval(id, "10m", 600_000, 550_000, testRunConfig(), null)));

    const rows = try registry.snapshotMenuRows(alloc, null, null);
    defer {
        for (rows) |r| r.deinit(alloc);
        alloc.free(rows);
    }
    try std.testing.expectEqualStrings("5m", rows[0].every.?);
    try std.testing.expectEqual(@as(?i64, 500_000), rows[0].next_run_ms);
}

test "monitor controls: restart checks total capacity including paused items and verifies history definition" {
    const alloc = std.testing.allocator;
    var registry: Registry = .{ .alloc = alloc };
    defer registry.deinit();

    // Create and stop mon-1 so it sits in history.
    const ended_id = try registry.add(alloc, "shell-0", "ended", "echo hi", null);
    defer alloc.free(ended_id);
    try std.testing.expect(registry.removeWithReason(ended_id, .user_stopped, null));
    const req_res = try registry.requestRestartEnded(alloc, ended_id);
    defer req_res.deinit(alloc);
    try std.testing.expect(req_res == .needs_admission);
    try std.testing.expectEqual(RestartCheck.ok, registry.canRestartEnded(req_res.needs_admission));

    // Fill registry to max_monitors with running + paused items -> total capacity reached even though active count < max_monitors.
    var buf: [32]u8 = undefined;
    for (0..max_monitors) |i| {
        const exec = try std.mem.print(&buf, "shell-cap-{d}", .{i});
        const id = try registry.add(alloc, exec, "cap", "true", null);
        defer alloc.free(id);
        if (i == 0) {
            const p = try registry.pause(alloc, id);
            defer p.deinit(alloc);
            registry.finishPauseStop(id, exec, null);
        }
    }
    try std.testing.expect(registry.count() < max_monitors);
    try std.testing.expectEqual(RestartResult.at_capacity, try registry.requestRestartEnded(alloc, ended_id));
    try std.testing.expectEqual(RestartCheck.at_capacity, registry.canRestartEnded(req_res.needs_admission));
}

test "monitor controls: deferred action enqueue and transfer drain handle allocation failures without leaking" {
    const Sweep = struct {
        fn run(alloc: Allocator) !void {
            var registry: Registry = .{ .alloc = alloc };
            defer registry.deinit();
            const req: AdmissionRequest = .{
                .action = .change_interval,
                .monitor_id = @constCast("mon-1"),
                .kind = .scheduled_command,
                .label = @constCast("ci"),
                .body = @constCast("echo ok"),
                .current_every = @constCast("5m"),
                .requested_every = @constCast("10m"),
                .requested_every_ms = 600_000,
            };
            try std.testing.expect(try registry.enqueueDeferredAction(.{ .admission = req }));
            var drained = registry.drainDeferredActions();
            defer drained.deinit();
            try std.testing.expectEqual(@as(usize, 1), drained.items().len);
            try std.testing.expectEqualStrings("mon-1", drained.items()[0].monitorId());
        }
    };
    try std.testing.checkAllAllocationFailures(testing_allocator.no_resize, Sweep.run, .{});
}

test "monitor details: snapshot captures live states, timing, bounded safe latest output, and retained log path" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);

    var registry: Registry = .{ .alloc = alloc };
    defer registry.deinit();

    const s_id = try registry.addScheduledCommand(alloc, "shell-1", "ci", "echo ok", "5m", 300_000, 500_000, "^GREEN$", testRunConfig());
    defer alloc.free(s_id);
    const w_id = try registry.add(alloc, "shell-2", "logs", "tail -f app.log", null);
    defer alloc.free(w_id);
    const r_id = try registry.addReminder(alloc, "daily", "Check PRs", "1d", 86_400_000, 900_000, null);
    defer alloc.free(r_id);

    // Initial snapshot: scheduled is checking, stream is watching, reminder is reminder; no log files yet.
    const rows0 = try registry.snapshotMenuRows(alloc, home, "sess-1");
    defer {
        for (rows0) |row| row.deinit(alloc);
        alloc.free(rows0);
    }
    try std.testing.expectEqual(@as(usize, 3), rows0.len);
    try std.testing.expect(rows0[0].started_at_ms > 0);
    try std.testing.expectEqual(menu.LiveState.checking, rows0[0].live_state.?);
    try std.testing.expectEqual(menu.LiveState.watching, rows0[1].live_state.?);
    try std.testing.expectEqual(menu.LiveState.reminder, rows0[2].live_state.?);
    try std.testing.expect(rows0[0].log_path == null);
    try std.testing.expect(rows0[2].next_run_ms == 900_000);

    // Complete run 1 silently with ANSI escape + >6 lines: state flips to waiting,
    // latest_output keeps bounded terminal-safe tail, and menu_revision bumps.
    _ = registry.takeMenuChange();
    const done1 = try registry.completeScheduledRun(alloc, s_id, "l1\nl2\nl3\nl4\nl5\nl6\nl7 \x1b[31mred\x1b[0m\n", 0, false, 120_000, true);
    defer done1.deinit(alloc);
    try std.testing.expectEqual(IngestResult{ .skipped = .baseline_ok }, done1);
    try std.testing.expect(registry.takeMenuChange());

    // Create the log file on disk for mon-1 and notify registry.
    try output_log.append(alloc, home, "sess-1", s_id, "logged line\n");
    registry.noteLogWritten(s_id);
    try std.testing.expect(registry.takeMenuChange());

    const rows1 = try registry.snapshotMenuRows(alloc, home, "sess-1");
    defer {
        for (rows1) |row| row.deinit(alloc);
        alloc.free(rows1);
    }
    try std.testing.expectEqual(menu.LiveState.waiting, rows1[0].live_state.?);
    try std.testing.expectEqual(@as(?i64, 120_000), rows1[0].last_check_ms);
    try std.testing.expectEqual(@as(?i64, 0), rows1[0].last_exit_code);
    try std.testing.expect(!rows1[0].last_timed_out);
    try std.testing.expect(rows1[0].log_path != null);
    try std.testing.expect(std.mem.endsWith(u8, rows1[0].log_path.?, "mon-1.log"));
    const latest = rows1[0].latest_output.?;
    try std.testing.expect(latest.len <= max_latest_output_bytes);
    try std.testing.expect(std.mem.findScalar(u8, latest, 0x1b) == null);
    try std.testing.expect(std.mem.find(u8, latest, "l1") == null);
    try std.testing.expect(std.mem.find(u8, latest, "l7") != null);
    try std.testing.expect(rows1[1].log_path == null);
    try std.testing.expect(rows1[2].log_path == null);

    // Oversized single-line UTF-8 output keeps its newest bytes on a valid UTF-8 boundary.
    var long_utf8: std.ArrayList(u8) = .empty;
    defer long_utf8.deinit(alloc);
    for (0..1000) |_| try long_utf8.appendSlice(alloc, "é");
    try long_utf8.appendSlice(alloc, "TAIL_UTF8_OK");
    const bounded = (try composeLatestOutput(alloc, long_utf8.items)).?;
    defer alloc.free(bounded);
    try std.testing.expect(bounded.len <= max_latest_output_bytes);
    try std.testing.expect(std.unicode.utf8ValidateSlice(bounded));
    try std.testing.expect(std.mem.endsWith(u8, bounded, "TAIL_UTF8_OK"));

    // A long first line followed by a final status line MUST keep the final status line.
    var long_then_final: std.ArrayList(u8) = .empty;
    defer long_then_final.deinit(alloc);
    try long_then_final.appendNTimes(alloc, 'x', max_latest_output_bytes * 2);
    try long_then_final.appendSlice(alloc, "\nFINAL_STATUS_OK\n");
    const kept_final = (try composeLatestOutput(alloc, long_then_final.items)).?;
    defer alloc.free(kept_final);
    try std.testing.expect(kept_final.len <= max_latest_output_bytes);
    try std.testing.expect(std.mem.endsWith(u8, kept_final, "\nFINAL_STATUS_OK"));

    // Multi-MiB burst only inspects its trailing window and keeps the final result.
    const big = try alloc.alloc(u8, 2 * 1024 * 1024);
    defer alloc.free(big);
    @memset(big, 'a');
    const suffix = "\nMULTI_MIB_FINAL_OK\n";
    @memcpy(big[big.len - suffix.len ..], suffix);
    const kept_big = (try composeLatestOutput(alloc, big)).?;
    defer alloc.free(kept_big);
    try std.testing.expect(kept_big.len <= max_latest_output_bytes);
    try std.testing.expect(std.mem.endsWith(u8, kept_big, "MULTI_MIB_FINAL_OK"));
}

test "monitor details: warnings fire once at 10/100 remaining, dedupe identical failures/timeouts, and respect priority" {
    const alloc = std.testing.allocator;
    var registry: Registry = .{ .alloc = alloc };
    defer registry.deinit();

    // 1. Stream monitor: warns once at 10/100 remaining (event 90), never at 91..99, then unexpected stop at 100.
    const stream_id = try registry.add(alloc, "shell-1", "noisy", "cmd", null);
    defer alloc.free(stream_id);
    var line_buf: [32]u8 = undefined;
    var low_count: usize = 0;
    for (1..max_events) |idx| {
        const line = try std.mem.print(&line_buf, "t-{d}\n", .{idx});
        const res = try registry.ingest(alloc, stream_id, line, .running, @intCast(idx * 10_000), true, true);
        defer res.deinit(alloc);
        try std.testing.expect(res == .post_event);
        var drained = registry.takeNotices();
        defer drained.deinit(alloc);
        if (idx == max_events - low_events_warning_remaining) {
            try std.testing.expectEqual(@as(usize, 1), drained.items().len);
            try std.testing.expectEqual(NoticeKind{ .low_events = 10 }, drained.items()[0].kind);
            const body = try formatNoticeBody(alloc, drained.items()[0]);
            defer alloc.free(body);
            try std.testing.expectEqualStrings("Monitor mon-1 (noisy) has 10/100 events remaining.", body);
            low_count += 1;
        } else {
            try std.testing.expectEqual(@as(usize, 0), drained.items().len);
        }
    }
    try std.testing.expectEqual(@as(usize, 1), low_count);
    const end100 = try registry.ingest(alloc, stream_id, "t-100\n", .running, 1_000_000, true, true);
    defer end100.deinit(alloc);
    var end_notices = registry.takeNotices();
    defer end_notices.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 1), end_notices.items().len);
    try std.testing.expectEqual(NoticePriority.unexpected_stop, end_notices.items()[0].kind.priority());

    // 2. Scheduled command: duplicate identical exit-7 failures emit once; recovery clears dedup;
    //    timeout beats pending failure in priority; retrying wording stays distinct from stopped.
    const sched_id = try registry.addScheduledCommand(alloc, "shell-2", "flaky", "false", "1m", 60_000, 100_000, null, testRunConfig());
    defer alloc.free(sched_id);

    const f1 = try registry.completeScheduledRun(alloc, sched_id, "err\n", 7, false, 101_000, true);
    defer f1.deinit(alloc);
    const f2 = try registry.completeScheduledRun(alloc, sched_id, "err\n", 7, false, 161_000, true);
    defer f2.deinit(alloc);
    var fail_notices = registry.takeNotices();
    defer fail_notices.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 1), fail_notices.items().len);
    try std.testing.expectEqual(NoticeKind{ .failed = 7 }, fail_notices.items()[0].kind);
    const fail_body = try formatNoticeBody(alloc, fail_notices.items()[0]);
    defer alloc.free(fail_body);
    try std.testing.expectEqualStrings("Monitor mon-2 (flaky) check failed (exit 7); retrying on schedule.", fail_body);

    // Recovery (exit 0) clears dedup so a later exit 7 warns again, and a queued timeout replaces lower-priority failure.
    const ok1 = try registry.completeScheduledRun(alloc, sched_id, "ok\n", 0, false, 221_000, true);
    defer ok1.deinit(alloc);
    try std.testing.expect(!registry.hasPendingNotices());

    const f3 = try registry.completeScheduledRun(alloc, sched_id, "err2\n", 7, false, 281_000, true);
    defer f3.deinit(alloc);
    const to1 = try registry.completeScheduledRun(alloc, sched_id, "", 1, true, 341_000, true);
    defer to1.deinit(alloc);
    const to2 = try registry.completeScheduledRun(alloc, sched_id, "", 1, true, 401_000, true);
    defer to2.deinit(alloc);
    var prio_notices = registry.takeNotices();
    defer prio_notices.deinit(alloc);
    // Timeout replaced pending failure (priority 3 > 2), and second identical timeout was deduped.
    try std.testing.expectEqual(@as(usize, 1), prio_notices.items().len);
    try std.testing.expectEqual(NoticePriority.timed_out, prio_notices.items()[0].kind.priority());
    const to_body = try formatNoticeBody(alloc, prio_notices.items()[0]);
    defer alloc.free(to_body);
    try std.testing.expect(std.mem.find(u8, to_body, "check timed out after") != null);
    try std.testing.expect(std.mem.find(u8, to_body, "retrying on schedule") != null);

    // Revoking monitor produces an unexpected_stop notice (highest priority).
    const rev = try registry.revokeMonitor(alloc, sched_id, "permission rule now denies this monitor");
    defer rev.deinit(alloc);
    var rev_notices = registry.takeNotices();
    defer rev_notices.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 1), rev_notices.items().len);
    try std.testing.expectEqual(NoticePriority.unexpected_stop, rev_notices.items()[0].kind.priority());

    // 3. Stream unexpected stop (non-zero exit) warns, while clean exit 0 and `until` do not.
    const crash_id = try registry.add(alloc, "shell-3", "crasher", "cmd", null);
    defer alloc.free(crash_id);
    const crashed = try registry.ingest(alloc, crash_id, "boom\n", .{ .completed = .{ .exit_code = 3 } }, 1000, true, true);
    defer crashed.deinit(alloc);
    var crash_notices = registry.takeNotices();
    defer crash_notices.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 1), crash_notices.items().len);
    const crash_body = try formatNoticeBody(alloc, crash_notices.items()[0]);
    defer alloc.free(crash_body);
    try std.testing.expectEqualStrings("Monitor mon-3 (crasher) stopped unexpectedly (exit 3).", crash_body);

    const clean_id = try registry.add(alloc, "shell-4", "clean", "cmd", null);
    defer alloc.free(clean_id);
    const clean = try registry.ingest(alloc, clean_id, "done\n", .{ .completed = .{ .exit_code = 0 } }, 2000, true, true);
    defer clean.deinit(alloc);
    try std.testing.expect(!registry.hasPendingNotices());
}

test "monitor details: event 90 coinciding with a new failure or timeout still surfaces 10-left once in priority order" {
    const alloc = std.testing.allocator;
    var registry: Registry = .{ .alloc = alloc };
    defer registry.deinit();

    // Case A: event 90 is a brand-new failure (exit 9).
    const id_fail = try registry.addScheduledCommand(alloc, "shell-1", "fail90", "cmd", "1m", 60_000, 100_000, null, testRunConfig());
    defer alloc.free(id_fail);
    var buf: [32]u8 = undefined;
    for (1..90) |idx| {
        const out = try std.mem.print(&buf, "ok-{d}\n", .{idx});
        const r = try registry.completeScheduledRun(alloc, id_fail, out, 0, false, @intCast(idx * 60_000), true);
        defer r.deinit(alloc);
        if (idx == 1) {
            try std.testing.expectEqual(IngestResult{ .skipped = .baseline_ok }, r);
        } else {
            try std.testing.expect(r == .post_event);
        }
    }
    // Now at 88 emitted; emit #89 (ok, distinct output) then #90 (new exit 9 failure).
    const r89 = try registry.completeScheduledRun(alloc, id_fail, "ok-90\n", 0, false, 6_000_000, true);
    defer r89.deinit(alloc);
    try std.testing.expect(r89 == .post_event);
    try std.testing.expect(!registry.hasPendingNotices());

    const r90 = try registry.completeScheduledRun(alloc, id_fail, "boom\n", 9, false, 6_060_000, true);
    defer r90.deinit(alloc);
    try std.testing.expect(r90 == .post_event);
    var b90 = registry.takeNotices();
    defer b90.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 2), b90.items().len);
    // Higher-priority failure notice comes first, followed by one-time 10-left warning.
    try std.testing.expectEqual(NoticeKind{ .failed = 9 }, b90.items()[0].kind);
    try std.testing.expectEqual(NoticeKind{ .low_events = 10 }, b90.items()[1].kind);

    // Event 91 with a different failure does NOT repeat low_events.
    const r91 = try registry.completeScheduledRun(alloc, id_fail, "boom2\n", 11, false, 6_120_000, true);
    defer r91.deinit(alloc);
    var b91 = registry.takeNotices();
    defer b91.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 1), b91.items().len);
    try std.testing.expectEqual(NoticeKind{ .failed = 11 }, b91.items()[0].kind);

    // Case B: event 90 is a brand-new timeout.
    const id_to = try registry.addScheduledCommand(alloc, "shell-2", "to90", "cmd", "1m", 60_000, 100_000, null, testRunConfig());
    defer alloc.free(id_to);
    for (1..91) |idx| {
        const out = try std.mem.print(&buf, "s-{d}\n", .{idx});
        const r = try registry.completeScheduledRun(alloc, id_to, out, 0, false, @intCast(idx * 60_000), true);
        defer r.deinit(alloc);
    }
    try std.testing.expect(!registry.hasPendingNotices());
    const to90 = try registry.completeScheduledRun(alloc, id_to, "partial\n", 1, true, 7_000_000, true);
    defer to90.deinit(alloc);
    try std.testing.expect(to90 == .post_event);
    var b_to = registry.takeNotices();
    defer b_to.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 2), b_to.items().len);
    try std.testing.expectEqual(NoticePriority.timed_out, b_to.items()[0].kind.priority());
    try std.testing.expectEqual(NoticeKind{ .low_events = 10 }, b_to.items()[1].kind);
}

test "monitor details: optional preview and notice OOM never drops core delivery or blocks revocation" {
    const alloc = std.testing.allocator;
    var failing = std.testing.FailingAllocator.init(alloc, .{});
    var registry: Registry = .{ .alloc = failing.allocator() };
    defer registry.deinit();

    const s_id = try registry.add(alloc, "shell-1", "stream", "cmd", null);
    defer alloc.free(s_id);
    const c_id = try registry.addScheduledCommand(alloc, "", "sched", "cmd", "1m", 60_000, 100_000, null, testRunConfig());
    defer alloc.free(c_id);

    // Force every future registry-owned allocation (preview + notices) to fail with OOM.
    failing.fail_index = failing.alloc_index;

    // Stream event delivery succeeds even when preview & notice allocations fail.
    const ev = try registry.ingest(alloc, s_id, "hello\n", .running, 1000, true, true);
    defer ev.deinit(alloc);
    try std.testing.expect(ev == .post_event);
    try std.testing.expectEqualStrings("hello", ev.post_event.body);

    // Scheduled failure delivery succeeds even when preview & failure notice allocations fail.
    const sev = try registry.completeScheduledRun(alloc, c_id, "err\n", 7, false, 2000, true);
    defer sev.deinit(alloc);
    try std.testing.expect(sev == .post_event);

    // Revocation succeeds and removes the monitor even when notice allocation fails.
    const rev = try registry.revokeMonitor(alloc, c_id, "permission rule now denies this monitor");
    defer rev.deinit(alloc);
    try std.testing.expect(rev == .post_final);
    try std.testing.expectEqual(EndReason.policy_denied, rev.post_final.reason);
    try std.testing.expect(!registry.contains(c_id));
}

test "monitor log: snapshot uses has_log_file without disk access, preserves across history, and drops stale or post-switch log loads" {
    const alloc = std.testing.allocator;
    var registry: Registry = .{ .alloc = alloc };
    defer registry.deinit();

    const id = try registry.add(alloc, "shell-1", "watch", "tail -f app.log", null);
    defer alloc.free(id);

    // Without noteLogWritten, snapshot sets has_log_file=false and log_path=null even with a valid home/session.
    const rows0 = try registry.snapshotMenuRows(alloc, "/Users/example", "sess-1");
    defer {
        for (rows0) |row| row.deinit(alloc);
        alloc.free(rows0);
    }
    try std.testing.expect(!rows0[0].has_log_file);
    try std.testing.expect(rows0[0].log_path == null);

    // After noteLogWritten, snapshot derives log_path purely in memory (even for a non-existent path: zero disk I/O).
    registry.noteLogWritten(id);
    const rows1 = try registry.snapshotMenuRows(alloc, "/nonexistent-home-no-disk-io", "sess-1");
    defer {
        for (rows1) |row| row.deinit(alloc);
        alloc.free(rows1);
    }
    try std.testing.expect(rows1[0].has_log_file);
    try std.testing.expect(std.mem.endsWith(u8, rows1[0].log_path.?, "mon-1.log"));

    // Stopping the monitor moves it to history while retaining has_log_file for View log on ended watches.
    const kept = registry.removeKeeping(id).?;
    registry.freeKeptWithReason(kept, .user_stopped, null);
    const rows2 = try registry.snapshotMenuRows(alloc, "/nonexistent-home-no-disk-io", "sess-1");
    defer {
        for (rows2) |row| row.deinit(alloc);
        alloc.free(rows2);
    }
    try std.testing.expectEqual(Status.ended, rows2[0].status);
    try std.testing.expect(rows2[0].has_log_file);

    // Async log-load mailbox drops stale/superseded/cancelled loads cleanly without leaks.
    const req1 = registry.beginLogRequest();
    const req2 = registry.beginLogRequest();
    try std.testing.expect(req2 > req1);

    const stale_bytes = try alloc.dupe(u8, "stale-log\n");
    try std.testing.expect(!registry.finishLogRequest(req1, .tail, .{ .loaded = .{
        .bytes = stale_bytes,
        .window_start = 0,
        .window_end = stale_bytes.len,
        .total_bytes = stale_bytes.len,
        .older_bytes = 0,
        .current_bytes = stale_bytes.len,
    } }));
    try std.testing.expect(registry.takeCompletedLogLoad() == null);

    const fresh_bytes = try alloc.dupe(u8, "fresh-log\n");
    try std.testing.expect(registry.finishLogRequest(req2, .tail, .{ .loaded = .{
        .bytes = fresh_bytes,
        .window_start = 0,
        .window_end = fresh_bytes.len,
        .total_bytes = fresh_bytes.len,
        .older_bytes = 0,
        .current_bytes = fresh_bytes.len,
    } }));
    // Switching session cancels and frees any unread completed load and rejects late completions.
    _ = try registry.followSession("sess-2", 2);
    try std.testing.expect(registry.takeCompletedLogLoad() == null);
    const late_bytes = try alloc.dupe(u8, "post-switch\n");
    try std.testing.expect(!registry.finishLogRequest(req2, .tail, .{ .loaded = .{
        .bytes = late_bytes,
        .window_start = 0,
        .window_end = late_bytes.len,
        .total_bytes = late_bytes.len,
        .older_bytes = 0,
        .current_bytes = late_bytes.len,
    } }));
}

test {
    _ = event_mod;
    _ = schedule_mod;
    _ = saved;
    _ = output_log;
}
