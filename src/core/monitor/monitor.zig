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
pub const id_mod = @import("id.zig");

/// The most monitors one agent runs at once.
pub const max_monitors: usize = 16;

/// The most events one monitor emits before ending itself.
pub const max_events: u32 = event_mod.max_events;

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

/// Which kind of subscription a monitor holds.
pub const SourceKind = enum { stream, scheduled_command, reminder };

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
    /// Wall-clock epoch ms of the next scheduled launch or reminder firing.
    next_run_ms: ?i64 = null,
    /// Reminder prompt text (non-null only for `.reminder`).
    prompt: ?[]u8 = null,
    /// Raw start arguments JSON for `.reminder`, used to re-check live
    /// saved-session permission rules on each firing.
    start_args_json: ?[]u8 = null,
    /// Baseline of the last completed non-timeout scheduled command run.
    baseline: ?schedule_mod.RunFingerprint = null,
    first_run_done: bool = false,
    /// Reused approval, runner, sandbox, and shell epoch for scheduled runs.
    run_config: ?StoredRunConfig = null,
    last_event_ms: ?i64 = null,
    last_hash: ?u64 = null,
    /// Events emitted by this monitor (each posted immediately to the worker).
    events_emitted: u32 = 0,
    /// Set on start for command-backed monitors so the runtime removes any
    /// previous `<id>.log` / `<id>.log.1` before writing new output.
    needs_log_reset: bool = false,
    /// Output read since the last event, up to `max_pending_bytes`, for the
    /// next event to carry (streaming monitors only).
    pending: std.ArrayList(u8) = .empty,
    /// Trailing incomplete line buffered across reads for `until` matching.
    partial_line: std.ArrayList(u8) = .empty,
    /// Set when an unterminated line exceeds `max_until_line_bytes`.
    partial_overflow: bool = false,
};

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

/// A snapshot of active monitors to save to disk.
pub const Change = struct {
    entries: []saved.Entry,

    pub fn deinit(self: Change, alloc: Allocator) void {
        freeEntries(alloc, self.entries);
        alloc.free(self.entries);
    }
};

/// One agent's monitors. The tool adds and removes on the agent's worker
/// thread; the main loop reads, ingests, and saves. Every call takes the
/// registry's lock and releases it before returning.
pub const Registry = struct {
    alloc: Allocator = std.heap.c_allocator,
    mutex: std.Io.Mutex = .init,
    items: std.ArrayList(Item) = .empty,
    /// IDs of monitors whose stop is still in flight (either inside `callStop`
    /// between `removeKeeping` and `freeKept`/`restore`, or during an async
    /// background stop). Kept reserved until the stop settles so a newly
    /// started monitor with the same label cannot steal the ID or reset its
    /// log while the old stop is still running.
    stopping_ids: std.ArrayList([]u8) = .empty,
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

    pub const AddError = error{ TooManyMonitors, InvalidUntil, UntilTooLong, OutOfMemory };

    pub fn deinit(self: *Registry) void {
        for (self.items.items) |item| freeItem(self.alloc, item);
        self.items.deinit(self.alloc);
        for (self.stopping_ids.items) |id| self.alloc.free(id);
        self.stopping_ids.deinit(self.alloc);
        if (self.restart_note) |text| self.alloc.free(text);
        if (self.session) |id| self.alloc.free(id);
    }

    fn mintUniqueLocked(self: *Registry, label: []const u8, kind: SourceKind) Allocator.Error![]u8 {
        var taken: std.ArrayList([]const u8) = .empty;
        defer taken.deinit(self.alloc);
        try taken.ensureTotalCapacity(self.alloc, self.items.items.len + self.stopping_ids.items.len);
        for (self.items.items) |item| taken.appendAssumeCapacity(item.id);
        for (self.stopping_ids.items) |id| taken.appendAssumeCapacity(id);
        return id_mod.mintUnique(self.alloc, label, kind, taken.items);
    }

    fn holdStoppingIdLocked(self: *Registry, id: []const u8) void {
        if (id.len == 0) return;
        const copy = self.alloc.dupe(u8, id) catch return;
        self.stopping_ids.append(self.alloc, copy) catch self.alloc.free(copy);
    }

    fn releaseStoppingIdLocked(self: *Registry, id: []const u8) void {
        for (self.stopping_ids.items, 0..) |existing, idx| {
            if (std.mem.eql(u8, existing, id)) {
                self.alloc.free(self.stopping_ids.swapRemove(idx));
                return;
            }
        }
    }

    /// Releases a stopping-ID reservation once an async background stop of the
    /// backing execution finishes.
    pub fn releaseStoppingId(self: *Registry, id: []const u8) void {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        self.releaseStoppingIdLocked(id);
    }

    /// Returns the IDs of newly started command monitors whose prior log files
    /// must be reset before writing new output, clearing each pending flag.
    /// Caller owns the slice and each string (allocated with `alloc`).
    pub fn takePendingLogResets(self: *Registry, alloc: Allocator) Allocator.Error![][]u8 {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        var count_pending: usize = 0;
        for (self.items.items) |item| {
            if (item.needs_log_reset) count_pending += 1;
        }
        if (count_pending == 0) return alloc.alloc([]u8, 0);
        var out = try std.ArrayList([]u8).initCapacity(alloc, count_pending);
        errdefer {
            for (out.items) |id| alloc.free(id);
            out.deinit(alloc);
        }
        for (self.items.items) |item| {
            if (!item.needs_log_reset) continue;
            out.appendAssumeCapacity(try alloc.dupe(u8, item.id));
        }
        for (self.items.items) |*item| {
            if (item.needs_log_reset) item.needs_log_reset = false;
        }
        return out.toOwnedSlice(alloc);
    }

    /// Whether live monitor `id` still owns backing execution `exec_id`.
    pub fn ownsExecution(self: *Registry, id: []const u8, exec_id: []const u8) bool {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        const index = self.indexOfLocked(id) orelse return false;
        return std.mem.eql(u8, self.items.items[index].exec_id, exec_id);
    }

    /// Registers a running command under a label-derived ID (such as `fx-main-ci`,
    /// or `monitor` when unlabeled). An empty `until_pattern` counts as no `until`.
    /// Caller owns the returned ID copy allocated with `alloc`.
    pub fn add(
        self: *Registry,
        alloc: Allocator,
        exec_id: []const u8,
        label: []const u8,
        command: []const u8,
        until_pattern: ?[]const u8,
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

        const owned_id = try self.mintUniqueLocked(label, .stream);
        errdefer self.alloc.free(owned_id);
        const owned_exec_id = try self.alloc.dupe(u8, exec_id);
        errdefer self.alloc.free(owned_exec_id);
        const owned_label = try self.alloc.dupe(u8, label);
        errdefer self.alloc.free(owned_label);
        const owned_command = try self.alloc.dupe(u8, command);
        errdefer self.alloc.free(owned_command);
        const caller_id = try alloc.dupe(u8, owned_id);
        errdefer alloc.free(caller_id);

        try self.items.append(self.alloc, .{
            .id = owned_id,
            .exec_id = owned_exec_id,
            .label = owned_label,
            .command = owned_command,
            .until_pattern = owned_until,
            .until_regex = compiled_until,
            .needs_log_reset = true,
        });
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

        const owned_id = try self.mintUniqueLocked(label, .scheduled_command);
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
        const caller_id = try alloc.dupe(u8, owned_id);
        errdefer alloc.free(caller_id);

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
            .next_run_ms = next_run_ms,
            .run_config = stored,
            .needs_log_reset = true,
        });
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
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (self.items.items.len >= max_monitors) return error.TooManyMonitors;

        const owned_id = try self.mintUniqueLocked(label, .reminder);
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
        const caller_id = try alloc.dupe(u8, owned_id);
        errdefer alloc.free(caller_id);

        try self.items.append(self.alloc, .{
            .kind = .reminder,
            .id = owned_id,
            .exec_id = owned_exec_id,
            .label = owned_label,
            .command = owned_command,
            .every_text = owned_every,
            .every_ms = every_ms,
            .next_run_ms = next_run_ms,
            .prompt = owned_prompt,
            .start_args_json = owned_args,
        });
        self.version += 1;
        return caller_id;
    }

    /// Takes `id` out. Returns false when it is not a monitor.
    pub fn remove(self: *Registry, id: []const u8) bool {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        for (self.items.items, 0..) |item, index| {
            if (!std.mem.eql(u8, item.id, id)) continue;
            freeItem(self.alloc, self.items.orderedRemove(index));
            self.version += 1;
            return true;
        }
        return false;
    }

    /// Moves `id` out whole, preserving its execution ID, `until` regex,
    /// pending output, partial line, and event count, so a failed stop can put
    /// it back with `restore`. Keeps `id` reserved in `stopping_ids` until
    /// `restore`, `freeKept`, or `releaseStoppingId` (after `freeKeptKeepingReserved`)
    /// settles the stop.
    pub fn removeKeeping(self: *Registry, id: []const u8) ?Item {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        for (self.items.items, 0..) |item, index| {
            if (!std.mem.eql(u8, item.id, id)) continue;
            self.holdStoppingIdLocked(item.id);
            const kept = self.items.orderedRemove(index);
            self.version += 1;
            return kept;
        }
        return null;
    }

    /// Puts a monitor `removeKeeping` moved out back into the registry and
    /// releases its stopping-ID reservation.
    pub fn restore(self: *Registry, kept: Item) void {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        self.releaseStoppingIdLocked(kept.id);
        self.items.append(self.alloc, kept) catch |err| {
            debug_trace.logf("monitor", "event=restore_failed id={s} err={s}", .{ kept.id, @errorName(err) });
            freeItem(self.alloc, kept);
            return;
        };
        self.version += 1;
    }

    /// Frees a monitor removed with `removeKeeping` and releases its ID for reuse.
    pub fn freeKept(self: *Registry, kept: Item) void {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        self.releaseStoppingIdLocked(kept.id);
        self.mutex.unlock(io);
        freeItem(self.alloc, kept);
    }

    /// Frees a monitor removed with `removeKeeping` while keeping its ID
    /// reserved in `stopping_ids` until the caller's async stop completes and
    /// calls `releaseStoppingId`.
    pub fn freeKeptKeepingReserved(self: *Registry, kept: Item) void {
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

    pub fn count(self: *Registry) usize {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        return self.items.items.len;
    }

    /// Whether the number of monitors changed since the last call, so the
    /// footer that shows it is drawn again.
    pub fn takeCountChange(self: *Registry) bool {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (self.items.items.len == self.shown_count) return false;
        self.shown_count = self.items.items.len;
        return true;
    }

    /// Whether any monitor started, ended, or emitted an event since the last
    /// call, so an open `/monitor` menu refreshes without redrawing on idle ticks.
    pub fn takeMenuChange(self: *Registry) bool {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (self.menu_revision == self.shown_menu_revision and self.version == self.shown_menu_version) return false;
        self.shown_menu_revision = self.menu_revision;
        self.shown_menu_version = self.version;
        return true;
    }

    /// Copies every monitor's loop facts. Caller frees each with `deinit`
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
        return self.ingestChecked(alloc, id, null, output_delta, state, now_ms, due, queue_slot_available);
    }

    /// Same as `ingest`, verifying that live monitor `id` still owns
    /// `expected_exec_id` so a late read from an earlier stopped monitor whose
    /// ID was reused returns `.gone` and never feeds the new monitor or log.
    pub fn ingestForExec(
        self: *Registry,
        alloc: Allocator,
        id: []const u8,
        expected_exec_id: []const u8,
        output_delta: []const u8,
        state: managed_execution.SnapshotState,
        now_ms: i64,
        due: bool,
        queue_slot_available: bool,
    ) Allocator.Error!IngestResult {
        return self.ingestChecked(alloc, id, expected_exec_id, output_delta, state, now_ms, due, queue_slot_available);
    }

    fn ingestChecked(
        self: *Registry,
        alloc: Allocator,
        id: []const u8,
        expected_exec_id: ?[]const u8,
        output_delta: []const u8,
        state: managed_execution.SnapshotState,
        now_ms: i64,
        due: bool,
        queue_slot_available: bool,
    ) Allocator.Error!IngestResult {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);

        const index = self.indexOfLocked(id) orelse return .gone;
        const item = &self.items.items[index];
        if (expected_exec_id) |exec_id| {
            if (!std.mem.eql(u8, item.exec_id, exec_id)) return .gone;
        }
        const running = state == .running;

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
                if (stop_exec_id != null) self.holdStoppingIdLocked(item.id);
                freeItem(self.alloc, self.items.orderedRemove(index));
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
            const body = try appendEnding(alloc, composed.text, endedOf(state));
            errdefer alloc.free(body);
            const label = try alloc.dupe(u8, item.label);
            freeItem(self.alloc, self.items.orderedRemove(index));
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
            self.holdStoppingIdLocked(item.id);
            freeItem(self.alloc, self.items.orderedRemove(index));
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
        item.events_emitted += 1;
        self.menu_revision +%= 1;
        item.last_event_ms = now_ms;
        item.last_hash = hash;
        item.pending.clearRetainingCapacity();
        return .{ .post_event = .{
            .label = label,
            .body = composed.text,
            .more_lines = composed.more_lines,
        } };
    }

    /// Checks whether a scheduled command monitor `id` is due at `now_ms`.
    /// Clamps backward clock jumps; skips launching if a prior run is still
    /// active (`active_exec_id.len > 0`) while advancing `next_run_ms` strictly
    /// past `now_ms` (`tests/tla/monitor/MonitorSchedule.tla`
    /// NoOverlapAndNoReminderProcess, SingleCatchUpAfterSleep). When ready to
    /// launch, returns an owned `ScheduledLaunch` and advances `next_run_ms`.
    pub fn beginScheduledLaunch(self: *Registry, alloc: Allocator, id: []const u8, now_ms: i64) Allocator.Error!?ScheduledLaunch {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);

        const index = self.indexOfLocked(id) orelse return null;
        const item = &self.items.items[index];
        if (item.kind != .scheduled_command) return null;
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
        // Skip overlapping tick while the previous run is still active.
        if (item.exec_id.len > 0) return null;
        const run_cfg = if (item.run_config) |*cfg| cfg else return null;
        const cmd = try alloc.dupe(u8, item.command);
        errdefer alloc.free(cmd);
        const label = try alloc.dupe(u8, item.label);
        errdefer alloc.free(label);
        var cloned = try StoredRunConfig.cloneFrom(alloc, run_cfg.toInput());
        errdefer cloned.deinit();
        return .{ .command = cmd, .label = label, .run_config = cloned };
    }

    /// Records the newly started `exec_id` on scheduled command monitor `id`.
    /// Returns false if the monitor was removed concurrently (caller should stop
    /// `exec_id`).
    pub fn attachScheduledExec(self: *Registry, id: []const u8, exec_id: []const u8) Allocator.Error!bool {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        const index = self.indexOfLocked(id) orelse return false;
        const item = &self.items.items[index];
        if (item.kind != .scheduled_command) return false;
        const owned = try self.alloc.dupe(u8, exec_id);
        self.alloc.free(item.exec_id);
        item.exec_id = owned;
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
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);

        const index = self.indexOfLocked(id) orelse return .gone;
        const item = &self.items.items[index];
        if (item.kind != .scheduled_command) return .gone;

        // Clear active execution slot now that the run has settled.
        if (item.exec_id.len > 0) {
            const empty_id = try self.alloc.dupe(u8, "");
            self.alloc.free(item.exec_id);
            item.exec_id = empty_id;
        }
        item.partial_line.clearRetainingCapacity();
        item.partial_overflow = false;

        // 1. Timeout: emits one event, NEVER becomes baseline.
        if (timed_out) {
            const composed = try event_mod.compose(alloc, output);
            defer composed.deinit(alloc);
            const raw_body = try event_mod.timeoutBody(alloc, composed.text, runTimeoutMs());
            errdefer alloc.free(raw_body);
            if (item.events_emitted + 1 >= max_events) {
                defer alloc.free(raw_body);
                const body = try appendEnding(alloc, raw_body, .event_limit);
                errdefer alloc.free(body);
                const label = try alloc.dupe(u8, item.label);
                freeItem(self.alloc, self.items.orderedRemove(index));
                self.version += 1;
                return .{ .post_final = .{
                    .label = label,
                    .body = body,
                    .more_lines = composed.more_lines,
                    .reason = .event_limit,
                    .stop_exec_id = null,
                } };
            }
            if (!queue_slot_available) {
                alloc.free(raw_body);
                return .{ .skipped = .queue_full };
            }
            const label = try alloc.dupe(u8, item.label);
            item.events_emitted += 1;
            self.menu_revision +%= 1;
            item.last_event_ms = now_ms;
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
                freeItem(self.alloc, self.items.orderedRemove(index));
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
                return .{ .skipped = .baseline_ok };
            }
            const raw_body = try event_mod.scheduledRunBody(alloc, composed.text, exit_code);
            errdefer alloc.free(raw_body);
            if (item.events_emitted + 1 >= max_events) {
                defer alloc.free(raw_body);
                const body = try appendEnding(alloc, raw_body, .event_limit);
                errdefer alloc.free(body);
                const label = try alloc.dupe(u8, item.label);
                freeItem(self.alloc, self.items.orderedRemove(index));
                self.version += 1;
                return .{ .post_final = .{
                    .label = label,
                    .body = body,
                    .more_lines = composed.more_lines,
                    .reason = .event_limit,
                    .stop_exec_id = null,
                } };
            }
            if (!queue_slot_available) {
                alloc.free(raw_body);
                return .{ .skipped = .queue_full };
            }
            const label = try alloc.dupe(u8, item.label);
            item.first_run_done = true;
            item.baseline = fp;
            item.events_emitted += 1;
            self.menu_revision +%= 1;
            item.last_event_ms = now_ms;
            return .{ .post_event = .{
                .label = label,
                .body = raw_body,
                .more_lines = composed.more_lines,
            } };
        }

        // 4. Subsequent runs: wake only when output or exit code changed.
        if (item.baseline) |prev| {
            if (prev.eql(fp)) return .{ .skipped = .unchanged };
        }

        const raw_body = try event_mod.scheduledRunBody(alloc, composed.text, exit_code);
        errdefer alloc.free(raw_body);
        if (item.events_emitted + 1 >= max_events) {
            defer alloc.free(raw_body);
            const body = try appendEnding(alloc, raw_body, .event_limit);
            errdefer alloc.free(body);
            const label = try alloc.dupe(u8, item.label);
            freeItem(self.alloc, self.items.orderedRemove(index));
            self.version += 1;
            return .{ .post_final = .{
                .label = label,
                .body = body,
                .more_lines = composed.more_lines,
                .reason = .event_limit,
                .stop_exec_id = null,
            } };
        }
        if (!queue_slot_available) {
            alloc.free(raw_body);
            return .{ .skipped = .queue_full };
        }
        const label = try alloc.dupe(u8, item.label);
        item.baseline = fp;
        item.events_emitted += 1;
        self.menu_revision +%= 1;
        item.last_event_ms = now_ms;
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
        if (item.kind != .reminder) return .gone;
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
            freeItem(self.alloc, self.items.orderedRemove(index));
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
        item.events_emitted += 1;
        self.menu_revision +%= 1;
        item.last_event_ms = now_ms;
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
        if (stop_exec_id != null) self.holdStoppingIdLocked(item.id);
        freeItem(self.alloc, self.items.orderedRemove(index));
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
        const log_action = closeLogAction(self.items.items.len > 0, self.restart_note != null);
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

    /// The monitors and next ID to save when they changed since the last save,
    /// copied, or null when the record is current. An empty `entries` slice
    /// means the record goes. Free with `Change.deinit`.
    pub fn takeChange(self: *Registry, alloc: Allocator) Allocator.Error!?Change {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        return self.takeChangeLocked(alloc);
    }

    fn takeChangeLocked(self: *Registry, alloc: Allocator) Allocator.Error!?Change {
        if (self.version == self.saved_version) return null;
        // Keep the on-disk record intact while an unposted restart note still
        // depends on it (`tests/tla/monitor/MonitorRecords.tla` NoteNotLostBeforePost).
        if (self.restart_note != null and self.items.items.len == 0) return null;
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
            try out.append(alloc, .{
                .id = id,
                .label = label,
                .command = command,
                .until = until,
                .every = every,
                .prompt = prompt,
                .next_run_ms = item.next_run_ms,
            });
        }
        self.saved_version = self.version;
        return .{ .entries = try out.toOwnedSlice(alloc) };
    }

    /// Whether the record is out of date, read without copying anything.
    pub fn hasUnsaved(self: *Registry) bool {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        return self.version != self.saved_version;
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
        self.conversation = conversation;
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
        if (self.items.items.len == 0) return false;
        if (!event_mod.pollDue(now_ms, self.last_poll_ms, pollGapMs())) return false;
        self.last_poll_ms = now_ms;
        return true;
    }

    /// Snapshots all running monitors for the inline `/monitor` menu. Caller
    /// owns the slice and each row (`row.deinit(alloc)`).
    pub fn snapshotMenuRows(
        self: *Registry,
        alloc: Allocator,
        home: ?[]const u8,
        session_id: ?[]const u8,
    ) Allocator.Error![]menu.Row {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        const out = try alloc.alloc(menu.Row, self.items.items.len);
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
            const log_path: ?[]u8 = blk: {
                if (item.kind == .reminder) break :blk null;
                const h = home orelse break :blk null;
                const sid = session_id orelse break :blk null;
                const path = output_log.filePath(alloc, h, sid, item.id) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    else => break :blk null,
                };
                if (std.Io.Dir.accessAbsolute(io, path, .{})) |_| {
                    break :blk path;
                } else |_| {
                    alloc.free(path);
                    break :blk null;
                }
            };
            errdefer if (log_path) |p| alloc.free(p);
            out[built] = .{
                .id = id,
                .label = label,
                .kind = item.kind,
                .body = body,
                .every = every,
                .until = until,
                .events_emitted = item.events_emitted,
                .log_path = log_path,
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
                fmt_rt.print(&out.writer, "\tuntil: {s} ({d}/{d} events)\n", .{ safe_until.bytes, item.events_emitted, max_events }) catch return error.OutOfMemory;
            } else {
                fmt_rt.print(&out.writer, "\t{d}/{d} events\n", .{ item.events_emitted, max_events }) catch return error.OutOfMemory;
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

/// Frees the strings of entries `takeChange` copied, not the slice.
pub fn freeEntries(alloc: Allocator, entries: []const saved.Entry) void {
    for (entries) |entry| {
        if (entry.id.len > 0) alloc.free(entry.id);
        alloc.free(entry.label);
        alloc.free(entry.command);
        if (entry.until) |pattern| alloc.free(pattern);
        if (entry.every) |value| alloc.free(value);
        if (entry.prompt) |value| alloc.free(value);
    }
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
    if (item.run_config) |cfg_val| {
        var cfg = cfg_val;
        cfg.deinit();
    }
    var pending = item.pending;
    pending.deinit(alloc);
    var partial = item.partial_line;
    partial.deinit(alloc);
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

test "a registry mints label-derived ids, handles clashes, maps exec_ids, and reserves resumed ids" {
    const alloc = std.testing.allocator;
    var registry: Registry = .{ .alloc = alloc };
    defer registry.deinit();

    const m1 = try registry.add(alloc, "shell-7", "fx main CI", "gh pr checks 1 --watch", null);
    defer alloc.free(m1);
    try std.testing.expectEqualStrings("fx-main-ci", m1);
    try std.testing.expect(registry.contains("fx-main-ci"));
    try std.testing.expect(!registry.contains("shell-7"));

    // Both the backing shell-7 and fx-main-ci resolve to fx-main-ci for shell refusal.
    const by_exec = (try registry.monitorIdForExecution(alloc, "shell-7")).?;
    defer alloc.free(by_exec);
    try std.testing.expectEqualStrings("fx-main-ci", by_exec);
    const by_mon = (try registry.monitorIdForExecution(alloc, "fx-main-ci")).?;
    defer alloc.free(by_mon);
    try std.testing.expectEqualStrings("fx-main-ci", by_mon);
    try std.testing.expect((try registry.monitorIdForExecution(alloc, "shell-8")) == null);

    // A failed add (invalid until) never burns an id.
    try std.testing.expectError(error.InvalidUntil, registry.add(alloc, "shell-8", "bad", "true", "("));
    const m2 = try registry.add(alloc, "shell-9", "bad", "true", "");
    defer alloc.free(m2);
    try std.testing.expectEqualStrings("bad", m2);

    // Two live monitors with the same label get -2.
    const m3 = try registry.add(alloc, "shell-10", "fx main CI", "true", null);
    defer alloc.free(m3);
    try std.testing.expectEqualStrings("fx-main-ci-2", m3);

    // Stopping a monitor frees its ID immediately so starting the same label reuses it.
    try std.testing.expect(registry.remove("fx-main-ci"));
    const m4 = try registry.add(alloc, "shell-11", "fx main CI", "true", null);
    defer alloc.free(m4);
    try std.testing.expectEqualStrings("fx-main-ci", m4);
}

test "a monitor whose stop is in flight keeps its id reserved until stop finishes or restores" {
    const alloc = std.testing.allocator;
    var registry: Registry = .{ .alloc = alloc };
    defer registry.deinit();

    const first = try registry.add(alloc, "shell-1", "fx main CI", "sleep 60", null);
    defer alloc.free(first);
    try std.testing.expectEqualStrings("fx-main-ci", first);

    // While `removeKeeping` holds the monitor during an in-flight stop, a new
    // monitor with the same label must NOT steal `fx-main-ci`.
    const kept = registry.removeKeeping("fx-main-ci").?;
    try std.testing.expect(!registry.contains("fx-main-ci"));

    const during_stop = try registry.add(alloc, "shell-2", "fx main CI", "sleep 60", null);
    defer alloc.free(during_stop);
    try std.testing.expectEqualStrings("fx-main-ci-2", during_stop);

    // If the stop fails and restores `kept`, both IDs stay distinct (`fx-main-ci` and `fx-main-ci-2`).
    registry.restore(kept);
    try std.testing.expect(registry.contains("fx-main-ci"));
    try std.testing.expect(registry.contains("fx-main-ci-2"));

    // Once a stop succeeds and `freeKept` finishes, `fx-main-ci` is free again.
    const kept2 = registry.removeKeeping("fx-main-ci").?;
    registry.freeKept(kept2);
    const reused = try registry.add(alloc, "shell-3", "fx main CI", "sleep 60", null);
    defer alloc.free(reused);
    try std.testing.expectEqualStrings("fx-main-ci", reused);

    // A stale read belonging to the earlier `shell-1` execution returns `.gone`
    // and never mixes into the new `shell-3` monitor.
    const stale = try registry.ingestForExec(alloc, "fx-main-ci", "shell-1", "stale line\n", .running, 1000, true, true);
    defer stale.deinit(alloc);
    try std.testing.expect(stale == .gone);

    // An async stop (e.g. `freeKeptKeepingReserved` or `until` with a running
    // backing process) keeps the ID reserved until `releaseStoppingId` runs.
    const kept3 = registry.removeKeeping("fx-main-ci").?;
    registry.freeKeptKeepingReserved(kept3);
    const while_async = try registry.add(alloc, "shell-4", "fx main CI", "sleep 60", null);
    defer alloc.free(while_async);
    try std.testing.expectEqualStrings("fx-main-ci-3", while_async);
    registry.releaseStoppingId("fx-main-ci");
    const after_async = try registry.add(alloc, "shell-5", "fx main CI", "sleep 60", null);
    defer alloc.free(after_async);
    try std.testing.expectEqualStrings("fx-main-ci", after_async);
}

test "the record is taken only when the monitors changed and carries id and until" {
    const alloc = std.testing.allocator;
    var registry: Registry = .{ .alloc = alloc };
    defer registry.deinit();
    try std.testing.expect((try registry.takeChange(alloc)) == null);
    const id = try registry.add(alloc, "shell-1", "ci", "true", "merged");
    defer alloc.free(id);
    const first = (try registry.takeChange(alloc)).?;
    defer first.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 1), first.entries.len);
    try std.testing.expectEqualStrings("ci", first.entries[0].id);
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
    try std.testing.expectEqualStrings("ci\tci\tgh pr checks 9 --watch\tuntil: merged (1/100 events)\n", list);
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
    // New session clears used_ids so "ci" starts cleanly without -2.
    const fresh = try registry.add(alloc, "shell-3", "ci", "true", null);
    defer alloc.free(fresh);
    try std.testing.expectEqualStrings("ci", fresh);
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
    try std.testing.expectEqualStrings("ci\tci\tgh pr checks 9 --watch\t0/100 events\n", one);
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
    try std.testing.expectEqualStrings("ci", plan1.change.?.entries[0].id);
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

    // Once the note posts and no monitors run, closing removes logs.
    const posted = registry.takeRestartNote(20_000).?;
    alloc.free(posted);
    const id2 = try registry.add(alloc, "shell-2", "build", "sleep 60", null);
    defer alloc.free(id2);
    try std.testing.expect(registry.remove(id2));
    const plan3 = (try registry.flushForSession(alloc, "sess-b")) orelse return error.ExpectedPlan;
    defer plan3.deinit(alloc);
    try std.testing.expectEqual(Registry.CloseLogAction.remove_logs, plan3.log_action);
    try std.testing.expect(plan3.change != null);
    try std.testing.expectEqual(@as(usize, 0), plan3.change.?.entries.len);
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

test {
    _ = event_mod;
    _ = schedule_mod;
    _ = saved;
    _ = output_log;
}
