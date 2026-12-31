const std = @import("std");
const experiment_build = @import("../config/experiment_build.zig");
const input_loop_guard = @import("../shared/input_loop_guard.zig");
const testing_allocator = @import("../shared/testing_allocator.zig");
const builtin = @import("builtin");
const host_target = @import("../hosts/target.zig");
const command_admission = @import("../permissions/command_admission.zig");
const command_contract = @import("command_contract.zig");
const command_environment = @import("command_environment.zig");
const command_runner = @import("command_runner.zig");
const monitor_capture = @import("../monitor/capture.zig");
const child_env = @import("../child_env/child_env.zig");
const contract = @import("managed_execution_contract.zig");
const debug_trace = @import("../shared/debug_trace.zig");
const execution_router = @import("router.zig");
const sandbox_launch = @import("../runner/runner.zig");
const io_mod = @import("../shared/io.zig");
const process_tree = @import("process_tree.zig");
const types = @import("../shared/types.zig");
const command_replay_store = @import("../session/command_replay_store.zig");
const quiet_notice = @import("quiet_notice.zig");
const session_child_store = @import("../session/session_child_store.zig");
const text_utils = @import("../shared/text_utils.zig");
const yield_test_controls = @import("yield_test_controls.zig");

const Allocator = std.mem.Allocator;
pub const AtomicI64 = @import("../mcp/atomic_value.zig").Value(i64);
pub const max_wait_ceiling_ms = contract.max_wait_ceiling_ms;
const max_entries = contract.max_live_entries + contract.max_tombstones;
const captured_stop_settle_timeout_ms: i64 = if (builtin.is_test)
    100
else
    command_runner.termination_settle_timeout_ms + 1_000;
/// The longest a captured wait blocks between its checks. The worker wakes
/// every captured wait when it settles the entry; the poll still drives the
/// cancel, yield, steering and quiet checks, which have no wake signal.
const captured_wait_poll_ms: i64 = 10;
/// The wake-up tests set a poll longer than their commands run, so on a
/// loaded runner a woken wait still runs no poll out, and one that missed its
/// wake-up runs one out, which `test_wait_poll_timeouts` counts.
var test_captured_wait_poll_ms: ?i64 = null;
/// How many captured waits ran a whole poll out in tests, so a test can tell
/// a wait that the worker woke from one that only its poll ended, without
/// reading a clock (`RULES.md` V6).
var test_wait_poll_timeouts = std.atomic.Value(usize).init(0);
/// Tests set a long termination grace, so on a loaded runner it runs out only
/// when a stop grants it where it should kill at once, and the stop's `core`
/// trace lines show which one it did.
var test_termination_grace_ms: ?i64 = null;

/// Test-only: runs in `stopAllAndJoin` after it listed the live commands and before it joins them, the window in
/// which another call can drop its last hold on one of them.
const StopWindowHook = struct { context: *anyopaque, run: *const fn (*anyopaque) void };
pub var test_stop_window_hook: ?StopWindowHook = null;
/// Test-only: runs in `startCaptured` after `prepareSnapshot` and before it
/// updates `published_running`, so a test can let the worker exit in that window.
var test_start_prepare_window_hook: ?StopWindowHook = null;
/// Test-only: set once a call of `joinEntry` holds the entry's join lock and
/// joins its worker, so a test can start a second join while the first runs.
var test_join_entered: ?*std.Io.Event = null;

fn capturedWaitPollMs() i64 {
    if (builtin.is_test) {
        if (test_captured_wait_poll_ms) |ms| return ms;
    }
    return captured_wait_poll_ms;
}

/// Lifecycle events (v=1) cover captured admission, delete-mark, release, and
/// live-runtime removal (not TTY admission, tombstone eviction, spawn rollback,
/// or runtime teardown).
const trace_scope = "managed-execution";

const TraceId = struct {
    const max_len = 256;
    buf: [max_len]u8 = undefined,
    len: u16 = 0,

    fn capture(trace_on: bool, id: []const u8) ?TraceId {
        if (!trace_on) return null;
        const n = @min(id.len, max_len);
        var out: TraceId = .{ .len = @intCast(n) };
        @memcpy(out.buf[0..n], id[0..n]);
        return out;
    }

    fn slice(self: *const TraceId) []const u8 {
        return self.buf[0..self.len];
    }
};

fn traceDroppedCrossing(
    quiet_wait: quiet_notice.Wait,
    now_ms: i64,
    last_output_ms: i64,
    limit_ms: u64,
    execution_id: []const u8,
    reason: []const u8,
) void {
    if (!quiet_notice.crossedAt(quiet_wait, now_ms, last_output_ms, limit_ms)) return;
    debug_trace.logf(
        "managed-execution",
        "event=quiet_crossing_dropped reason={s} execution={s} quiet_ms={d}",
        .{ reason, execution_id, quiet_notice.quietMs(now_ms, last_output_ms) },
    );
}

/// The quiet limit (`quiet_notice.zig`), or the shorter one the end-to-end
/// tests set with `FX_TEST_SHELL_QUIET_NOTICE_MS`. Read when a wait or a
/// result needs it, since `Runtime.init` also runs at compile time as a
/// default field value.
fn quietLimitMs() u64 {
    return quiet_notice.limitFromValue(io_mod.getenv("FX_TEST_SHELL_QUIET_NOTICE_MS"));
}

/// Minimum wait ceiling (capped below `limit_ms / 2`) for refreshing an
/// unarmed wait's activity baseline at wait start, so a later `interact`
/// measures its own window instead of activity between waits while a zero-ms
/// poll keeps its previous baseline.
const min_activity_baseline_window_ms: u64 = 1_000;

/// How long a wait still runs after it starts when steering asks it to
/// yield, so a quick command, shell startup included, returns its result
/// instead of a session. A command already past it yields at once.
const default_steer_yield_grace_ms: i64 = 1_000;

/// The steering yield grace, or the one the end-to-end tests set with
/// `FX_TEST_STEER_YIELD_GRACE_MS` to hold steering behind a running command.
/// Read once per wait.
pub fn steerYieldGraceMs() i64 {
    return steerYieldGraceFromValue(io_mod.getenv("FX_TEST_STEER_YIELD_GRACE_MS"));
}

/// The grace `value` names in whole milliseconds, or the default when it is
/// missing, not a number, or negative.
fn steerYieldGraceFromValue(value: ?[]const u8) i64 {
    const raw = value orelse return default_steer_yield_grace_ms;
    const parsed = std.fmt.parseInt(i64, raw, 10) catch return default_steer_yield_grace_ms;
    return if (parsed < 0) default_steer_yield_grace_ms else parsed;
}

fn shouldYieldNow(user_requested: bool, mail_since_ms: i64, started_ms: i64, now_ms: i64, grace_ms: i64) bool {
    return now_ms -| started_ms >= grace_ms and (user_requested or (mail_since_ms > 0 and now_ms -| mail_since_ms >= grace_ms));
}

/// Whether a wait that began at `started_ms` stops now for steering or queued
/// child mail: `grace_ms` has passed since `started_ms` and either `flag` is
/// set or `mail_since` has been armed for at least `grace_ms`.
pub fn steerYieldDue(flag: ?*const std.atomic.Value(bool), mail_since: ?*const AtomicI64, started_ms: i64, now_ms: i64, grace_ms: i64) bool {
    return shouldYieldNow(flag != null and flag.?.load(.seq_cst), if (mail_since) |m| m.load(.seq_cst) else 0, started_ms, now_ms, grace_ms);
}

pub const StartCapturedInput = struct {
    monitor_output: ?monitor_capture.Config = null,
    execution_id: []const u8,
    command: []const u8,
    cwd: []const u8,
    environment: command_environment.Environment,
    authority: command_admission.CommandExecutionAuthority,
    /// The provider launch of a placed command, from the policy. Borrowed for
    /// the call; the entry keeps its own copy. Null for a local command.
    sandbox: ?*const sandbox_launch.Launch = null,
    max_output_bytes: usize,
    timeout_ms: ?usize,
    command_artifact_dir: ?[]const u8,
    replay_capability: ?*const session_child_store.SessionChildCapability = null,
    output_chunk_lifecycle_id: ?types.ToolLifecycleId = null,
    output_chunk_ctx: ?*anyopaque = null,
    on_output_chunk: ?command_runner.CommandOutputCallback = null,
    yield_time_ms: u32 = contract.default_yield_time_ms,
    cancel_flag: ?*std.atomic.Value(bool) = null,
    /// When set, `startCaptured` stops waiting before `yield_time_ms` and
    /// returns the command running (`steerYieldDue`). It never stops it.
    tool_yield_flag: ?*const std.atomic.Value(bool) = null,
    mail_yield_since_ms: ?*const AtomicI64 = null,
    steer_yield_immediate: bool = false,
    /// Where the agent that starts the command runs (`child_env`). Copied
    /// before `startCaptured` returns.
    identity: child_env.Identity = .{},
    /// Added to the command's environment. Copied before `startCaptured`
    /// returns.
    extra_environment: []const command_runner.EnvironmentVariable = &.{},
    /// Sent once: when the command this input starts has ended, or before
    /// `startCaptured` returns when the input starts none.
    end_notice: ?EndNotice = null,
};

/// Tells the caller that a command has ended, so what the caller holds for
/// the command can end with it. `notify` runs once, without a lock of this
/// runtime held, and must not call into it.
pub const EndNotice = struct {
    id: u64,
    notify: *const fn (id: u64) void,

    fn send(self: EndNotice) void {
        self.notify(self.id);
    }
};

pub const PendingRun = struct {
    /// Non-owning slice aliasing `StartCapturedInput.execution_id` when returned
    /// by `startCapturedDeferred`; replace with a duplicate to outlive it.
    execution_id: []const u8,
    started_ms: i64,
    yield_time_ms: u32,
    quiet_wait: quiet_notice.Wait,
    steer_yield_immediate: bool = false,
    /// Non-zero when waiting on an existing execution (`beginWaitDeferred`);
    /// 0 for a newly started execution (`startCapturedDeferred`).
    waiter_id: u64 = 0,
    hold_ceiling: bool = false,
    ceiling_reached: bool = false,
};

const DeferredStart = union(enum) {
    pending: PendingRun,
    existing: PreparedSnapshot,
};

const PollPending = union(enum) {
    still_running,
    ready: PreparedSnapshot,
    cancelled,
};

pub const TtyCursor = struct {
    segment: u64 = 1,
    offset: u64 = 0,

    fn validate(self: TtyCursor) !void {
        if (self.segment == 0) return error.InvalidTtyCursor;
    }
};

const TtyUpdate = struct {
    execution_id: []const u8,
    command: []const u8,
    cwd: ?[]const u8 = null,
    state: SnapshotState,
    output: []const u8 = "",
    replay_output: ?[]const u8 = null,
    next_cursor: ?TtyCursor = null,
    output_incomplete: bool = false,
    output_truncated: bool = false,
    error_name: ?[]const u8 = null,
    max_output_bytes: usize,
    published_running: bool,
    capacity_reserved: bool = false,
    replay_capability: ?*const session_child_store.SessionChildCapability = null,
};

pub const SnapshotState = union(enum) {
    running,
    completed: command_contract.CommandStatus,
    stopped: ?command_contract.CommandStatus,
    lost,
};

/// Byte offsets in output_delta. The text between them is a display marker,
/// not command output. The first retained tail byte can be mid-line.
pub const OutputGap = struct {
    head_len: usize,
    tail_start: usize,
    tail_starts_line: bool,
    omitted_bytes: u64 = 0,
};

pub const Snapshot = struct {
    execution_id: []u8,
    command: []u8,
    cwd: []u8,
    retained: bool,
    state: SnapshotState,
    backend: contract.Backend = .captured,
    persistence: contract.Persistence = .process,
    output_delta: []u8,
    output_gap: ?OutputGap = null,
    monitor_result: ?monitor_capture.Result = null,
    output_truncated: bool,
    output_incomplete: bool = false,
    prior_output_truncated: bool = false,
    duration_ms: ?u64 = null,
    output_file: ?[]u8 = null,
    output_framed_bytes: usize = 0,
    stdout_bytes: usize = 0,
    stderr_bytes: usize = 0,
    error_name: ?[]u8 = null,
    /// How long a running captured command has run and printed nothing, and
    /// whether that quiet time has reached the limit
    /// (`quiet_notice.zig`). Null and false on every other snapshot.
    running_ms: ?u64 = null,
    quiet_ms: ?u64 = null,
    quiet_notice: bool = false,
    quiet_activity: quiet_notice.Activity = .{},
    /// Set when a wait ends with the command still running past the quiet
    /// limit after seeing it under the limit (`quiet_notice.crossedAt`), and
    /// neither CPU nor write activity grew. An active crossing is deferred to
    /// the first idle wait in the same spell so each spell crosses at most
    /// once (`tests/tla/managed_execution/QuietWait.tla`).
    quiet_crossed: bool = false,

    pub fn deinit(self: *Snapshot, alloc: Allocator) void {
        alloc.free(self.execution_id);
        alloc.free(self.command);
        alloc.free(self.cwd);
        alloc.free(self.output_delta);
        if (self.monitor_result) |result| if (result.matched) |line| alloc.free(line);
        if (self.output_file) |value| alloc.free(value);
        if (self.error_name) |value| alloc.free(value);
        self.* = undefined;
    }
};

/// Why the host ended a placed command itself: its timeout (N7, with the timeout in ms) or a
/// force stop (N6). A local command leaves none.
pub const HostNote = union(enum) {
    timed_out: usize,
    force_stopped,
};

/// The note a timeout leaves: only a placed command has one, and only with a timeout set.
fn timeoutNote(placement: command_environment.Placement, timeout_ms: ?usize) ?HostNote {
    if (comptime !experiment_build.included or host_target.is_wasm) return null;
    if (placement == .local) return null;
    return .{ .timed_out = timeout_ms orelse return null };
}

/// The note a force stop leaves: only a placed command has one.
fn forceStopNote(placement: command_environment.Placement) ?HostNote {
    if (comptime !experiment_build.included or host_target.is_wasm) return null;
    return if (placement == .local) null else .force_stopped;
}

test "only a placed command leaves the host's timeout and force-stop notes" {
    try std.testing.expectEqual(@as(?HostNote, null), timeoutNote(.local, 1000));
    try std.testing.expectEqual(@as(?HostNote, null), forceStopNote(.local));
    try std.testing.expectEqual(@as(?HostNote, null), timeoutNote(.remote, null));
    try std.testing.expectEqual(HostNote{ .timed_out = 1000 }, timeoutNote(.remote, 1000).?);
    try std.testing.expectEqual(HostNote.force_stopped, forceStopNote(.isolated).?);
}

test "a host note goes only to a result that reports the command's end" {
    if (comptime builtin.target.os.tag == .wasi) return;
    const alloc = std.testing.allocator;
    var runtime = Runtime.init(alloc);
    defer runtime.deinit();
    var input = StartCapturedInput{
        .execution_id = "host-note-at-end",
        .command = "sleep 1; printf done",
        .cwd = "/tmp",
        .environment = .legacy,
        .authority = undefined,
        .max_output_bytes = 4096,
        .timeout_ms = state_wait_ms,
        .command_artifact_dir = null,
        .yield_time_ms = 0,
    };
    input.authority = testAuthority(input);
    var started = try runtime.startCaptured(alloc, input);
    defer started.deinit(alloc);
    try runtime.commitDelivery(started.snapshot.execution_id, started.reservation_id);
    const entry = runtime.acquireEntry(input.execution_id).?;
    defer runtime.releaseEntry(entry);
    entry.host_note = .force_stopped;
    try std.testing.expectEqual(@as(?HostNote, null), runtime.takeHostNoteAtEnd(input.execution_id, .running));
    try std.testing.expectEqual(HostNote.force_stopped, runtime.takeHostNoteAtEnd(input.execution_id, .lost).?);
    try std.testing.expectEqual(@as(?HostNote, null), runtime.takeHostNote(input.execution_id));
}

test "detachOutputContext lets a call in progress finish and sends no later call" {
    if (comptime builtin.target.os.tag == .wasi) return;
    // A call that is still in progress when the detach starts, and a second
    // line printed only after the detach returns. The second line must not
    // reach the target. Nothing here waits on a clock: the probe's callback
    // waits on `gate`, and the command waits on a file the test makes.
    const DetachProbe = struct {
        calls: std.atomic.Value(u32) = .init(0),
        finished: std.atomic.Value(u32) = .init(0),
        entered: std.Io.Event = .unset,
        gate: std.Io.Event = .unset,

        fn onChunk(
            raw: *anyopaque,
            _: ?types.ToolLifecycleId,
            _: command_contract.CommandOutputStream,
            _: []const u8,
        ) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            const zio = io_mod.getIo();
            _ = self.calls.fetchAdd(1, .seq_cst);
            self.entered.set(zio);
            // Holds the call open, so the detach must wait for it.
            self.gate.waitUncancelable(zio);
            _ = self.finished.fetchAdd(1, .seq_cst);
        }

        fn detach(runtime: *Runtime, probe: *@This()) void {
            runtime.detachOutputContext(probe);
        }
    };
    const alloc = std.testing.allocator;
    const zio = io_mod.getIo();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(tmp_path);
    const go_path = try std.Io.Dir.path.join(alloc, &.{ tmp_path, "go" });
    defer alloc.free(go_path);
    const command = try alloc.print("printf 'a\\n'; while [ ! -e '{s}' ]; do sleep 0.01; done; printf 'b\\n'", .{go_path});
    defer alloc.free(command);

    var runtime = Runtime.init(alloc);
    defer runtime.deinit();
    var probe = DetachProbe{};
    var input = StartCapturedInput{
        .execution_id = "detach-output",
        .command = command,
        .cwd = "/tmp",
        .environment = .legacy,
        .authority = undefined,
        .max_output_bytes = 4096,
        .timeout_ms = state_wait_ms,
        .command_artifact_dir = null,
        .output_chunk_lifecycle_id = .{ .turn_id = 1, .call_id = "detach_call" },
        .output_chunk_ctx = &probe,
        .on_output_chunk = DetachProbe.onChunk,
        .yield_time_ms = 0,
    };
    input.authority = testAuthority(input);
    var started = try runtime.startCaptured(alloc, input);
    defer started.deinit(alloc);
    try runtime.commitDelivery(started.snapshot.execution_id, started.reservation_id);

    try std.testing.expect(runtime.commandRunningForOutputContext(&probe, "detach_call"));
    try std.testing.expect(!runtime.commandRunningForOutputContext(&probe, "other_call"));

    try probe.entered.waitTimeout(zio, .{ .duration = .{ .raw = .fromMilliseconds(state_wait_ms), .clock = .awake } });
    errdefer probe.gate.set(zio);
    const detacher = try std.Thread.spawn(.{}, DetachProbe.detach, .{ &runtime, &probe });
    probe.gate.set(zio);
    detacher.join();
    try std.testing.expectEqual(probe.calls.load(.seq_cst), probe.finished.load(.seq_cst));
    try std.testing.expectEqual(@as(u32, 1), probe.calls.load(.seq_cst));

    try tmp.dir.writeFile(zio, .{ .sub_path = "go", .data = "go\n" });
    var done = try runtime.wait(alloc, input.execution_id, state_wait_ms, null);
    defer done.deinit(alloc);
    try std.testing.expect(std.meta.activeTag(done.snapshot.state) != .running);
    try std.testing.expectEqual(@as(u32, 1), probe.calls.load(.seq_cst));
    try std.testing.expectEqual(@as(u32, 1), probe.finished.load(.seq_cst));
    try std.testing.expect(!runtime.commandRunningForOutputContext(&probe, "detach_call"));
}

pub const PreparedSnapshot = struct {
    snapshot: Snapshot,
    reservation_id: u64,

    pub fn deinit(self: *PreparedSnapshot, alloc: Allocator) void {
        self.snapshot.deinit(alloc);
        self.* = undefined;
    }
};

pub fn modelOutputDelta(
    alloc: Allocator,
    encoded: []const u8,
) Allocator.Error!?[]u8 {
    var parsed = std.json.parseFromSlice(
        std.json.Value,
        alloc,
        encoded,
        .{},
    ) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => null,
    };
    defer parsed.deinit();
    const object = switch (parsed.value) {
        .object => |value| value,
        else => return null,
    };
    const output_delta = switch (object.get("output_delta") orelse return null) {
        .string => |value| value,
        else => return null,
    };
    return try alloc.dupe(u8, output_delta);
}

const ListItem = struct {
    execution_id: []u8,
    command: []u8,
    state: SnapshotState,
    backend: contract.Backend,
    persistence: contract.Persistence,

    pub fn deinit(self: *ListItem, alloc: Allocator) void {
        alloc.free(self.execution_id);
        alloc.free(self.command);
        self.* = undefined;
    }
};

const CapturedAuthority = struct {
    route: execution_router.PreparedCommandRoute,
};

const TtyAuthority = struct {
    session_id: []const u8,
    cursor: TtyCursor,
};

const BackendState = union(enum) {
    captured: CapturedAuthority,
    tty: TtyAuthority,
    tombstone,
};

const Entry = struct {
    runtime: *Runtime,
    arena: *std.heap.ArenaAllocator,
    execution_id: []const u8,
    command: []const u8,
    cwd: []const u8,
    environment: command_environment.Environment,
    max_output_bytes: usize,
    timeout_ms: ?usize,
    command_artifact_dir: ?[]const u8,
    backend_kind: contract.Backend,
    persistence_kind: contract.Persistence,
    mutex: std.Io.Mutex = .init,
    state: contract.State = .starting,
    barrier: contract.CompletionBarrier = .{},
    backend_state: BackendState,
    /// Output not yet delivered (`appendBoundedOutput`). Once some was
    /// dropped, `output.items[0..output_gap_at]` is its start, the rest its
    /// newest bytes, and `output_dropped` bytes between them were left out.
    output: std.ArrayList(u8) = .empty,
    output_gap_at: usize = 0,
    output_dropped: u64 = 0,
    output_tail_starts_line: bool = false,
    // Only the command worker touches capture. Readers see the result under mutex.
    capture: ?*monitor_capture.Capture = null,
    monitor_result: ?monitor_capture.Result = null,
    replay_capture: ?*command_replay_store.Capture = null,
    replay_capability: ?*session_child_store.SessionChildCapability = null,
    output_chunk_lifecycle_id: ?types.ToolLifecycleId = null,
    /// The target of `output_chunk_ctx` and `on_output_chunk`. The worker
    /// calls them through `forwardOutputChunk` under this mutex, and
    /// `Runtime.detachOutputContext` takes it to clear them, so a call in
    /// progress ends before a detach returns and none starts after it.
    output_mutex: std.Io.Mutex = .init,
    /// Whether the worker gets `forwardOutputChunk`. Set at admission, so a
    /// detach never changes which callback the runner holds.
    forwards_output: bool = false,
    output_chunk_ctx: ?*anyopaque = null,
    on_output_chunk: ?command_runner.CommandOutputCallback = null,
    identity: child_env.Identity = .{},
    extra_environment: []const command_runner.EnvironmentVariable = &.{},
    output_handle: ?[]const u8 = null,
    output_framed_bytes: usize = 0,
    stdout_bytes: usize = 0,
    stderr_bytes: usize = 0,
    output_truncated: bool = false,
    output_incomplete: bool = false,
    ever_output_truncated: bool = false,
    /// When the entry was made, and when its command last printed: its
    /// start until then. Guarded by `mutex`.
    started_ms: i64 = 0,
    last_output_ms: i64 = 0,
    /// Live child root PID and last sampled process-tree activity for quiet
    /// checks. Guarded by `mutex`.
    process_pid: ?std.posix.pid_t = null,
    process_include_root: bool = true,
    activity_tracker: ?process_tree.Tracker = null,
    activity_sample: ?process_tree.ActivitySample = null,
    activity_sampled_output_ms: ?i64 = null,
    /// `last_output_ms` of a quiet spell whose crossing was withheld while the
    /// command was actively using CPU or writing files; cleared once an idle
    /// wait emits `quiet_crossed` or a new spell starts. Guarded by `mutex`.
    quiet_deferred_output_ms: ?i64 = null,
    delivery: contract.DeliveryState = .{},
    active_waiter: ?u64 = null,
    preempted_waiter: ?u64 = null,
    result: ?command_contract.RunCommandResult = null,
    error_name: ?[]const u8 = null,
    cancel: std.atomic.Value(bool) = .init(false),
    force_cancel: std.atomic.Value(bool) = .init(false),
    start_gate: std.Io.Event = .unset,
    /// Set by `workerMain` once it has settled the entry; wakes every captured wait.
    worker_done: std.Io.Event = .unset,
    thread: ?std.Thread = null,
    /// Serializes joins of `thread`; see `Runtime.joinEntry`.
    join_mutex: std.Io.Mutex = .init,
    published_running: bool = false,
    /// The turn whose steering returned this command running, if one did.
    /// An explicit cancel of that turn stops the command
    /// (`Runtime.takeDetached`).
    steering_detached_turn_id: ?u64 = null,
    /// The turn whose `run` call returned this command running after its
    /// nonzero `yield_time_ms` expired. Set once when first started (never by
    /// `interact` or `yield_time_ms == 0` or monitors) and taken only when the
    /// caller asks `takeDetached` to include timeout-yielded commands.
    timeout_yielded_turn_id: ?u64 = null,
    tombstone_sequence: std.atomic.Value(u32) = .init(0),
    active_operations: usize = 0,
    pending_delete: bool = false,
    /// Where the command runs (spec A1). A placed command's timeout and force stop leave a
    /// `host_note` for its result.
    placement: command_environment.Placement = .local,
    /// The host's note for the placed command's end. The first result that reports the end takes
    /// it (`Runtime.takeHostNote`), so a note is delivered once. Guarded by `mutex`.
    host_note: ?HostNote = null,
    /// Sent by the worker when the command has ended. Set once, at `init`.
    end_notice: ?EndNotice = null,

    fn init(runtime: *Runtime, input: StartCapturedInput) !*Entry {
        const entry = try runtime.alloc.create(Entry);
        errdefer runtime.alloc.destroy(entry);
        const arena = try runtime.alloc.create(std.heap.ArenaAllocator);
        arena.* = std.heap.ArenaAllocator.init(runtime.alloc);
        errdefer {
            arena.deinit();
            runtime.alloc.destroy(arena);
        }
        const owned = arena.allocator();
        const command = try owned.dupe(u8, input.command);
        const cwd = try owned.dupe(u8, input.cwd);
        const execution_id = try owned.dupe(u8, input.execution_id);
        const environment = try dupeEnvironment(owned, input.environment);
        const identity = try input.identity.dupe(owned);
        const extra_environment = try owned.alloc(command_runner.EnvironmentVariable, input.extra_environment.len);
        for (input.extra_environment, extra_environment) |source, *target| {
            // check_alloc_literals: `owned` is `arena.allocator()`, a `std.heap.ArenaAllocator` made above.
            target.* = .{ .name = try owned.dupe(u8, source.name), .value = try owned.dupe(u8, source.value) };
        }
        const command_artifact_dir = if (input.command_artifact_dir) |path|
            try owned.dupe(u8, path)
        else
            null;
        const command_ctx = try entryCommandContext(owned, input, command, cwd, environment);
        var route = try execution_router.prepareAuthorizedRoute(
            owned,
            command_ctx,
            input.authority,
        );
        errdefer route.deinit(owned);
        if (builtin.is_test) {
            if (test_termination_grace_ms) |grace| switch (route) {
                .approved_shell => |*shell| shell.termination_grace_ms = grace,
                .direct_read_only => {},
            };
        }
        const replay_capability = try duplicateReplayCapability(
            runtime,
            input.replay_capability,
        );
        errdefer deinitReplayCapability(runtime, replay_capability);
        const replay_capture = if (replay_capability) |capability|
            try command_replay_store.Capture.create(owned, 0, capability)
        else
            try command_replay_store.Capture.createEphemeral(
                owned,
                0,
                &runtime.replay_store,
            );
        const capture: ?*monitor_capture.Capture = if (comptime experiment_build.included and !host_target.is_wasm)
            if (input.monitor_output) |config|
                try monitor_capture.Capture.init(owned, config, identity.session_id)
            else
                null
        else
            null;
        const output_chunk_lifecycle_id = if (input.output_chunk_lifecycle_id) |id|
            types.ToolLifecycleId{
                .turn_id = id.turn_id,
                .step_id = id.step_id,
                .call_id = try owned.dupe(u8, id.call_id),
            }
        else
            null;
        entry.* = .{
            .runtime = runtime,
            .arena = arena,
            .execution_id = execution_id,
            .command = command,
            .cwd = cwd,
            .environment = environment,
            .max_output_bytes = input.max_output_bytes,
            .timeout_ms = input.timeout_ms,
            .command_artifact_dir = command_artifact_dir,
            .backend_kind = .captured,
            .persistence_kind = .process,
            .backend_state = .{ .captured = .{ .route = route } },
            .placement = command_ctx.placement,
            .capture = capture,
            .monitor_result = if (comptime experiment_build.included and !host_target.is_wasm)
                if (capture) |c| c.result else null
            else
                null,
            .replay_capture = replay_capture,
            .replay_capability = replay_capability,
            .output_chunk_lifecycle_id = output_chunk_lifecycle_id,
            .output_chunk_ctx = input.output_chunk_ctx,
            .on_output_chunk = input.on_output_chunk,
            .forwards_output = input.on_output_chunk != null,
            .identity = identity,
            .extra_environment = extra_environment,
            .end_notice = input.end_notice,
        };
        entry.started_ms = io_mod.awakeMilliTimestamp();
        entry.last_output_ms = entry.started_ms;
        return entry;
    }

    fn initTty(runtime: *Runtime, input: TtyUpdate) !*Entry {
        if (input.next_cursor) |cursor| try cursor.validate();
        const entry = try runtime.alloc.create(Entry);
        errdefer runtime.alloc.destroy(entry);
        const arena = try runtime.alloc.create(std.heap.ArenaAllocator);
        arena.* = std.heap.ArenaAllocator.init(runtime.alloc);
        errdefer {
            arena.deinit();
            runtime.alloc.destroy(arena);
        }
        const owned = arena.allocator();
        const execution_id = try owned.dupe(u8, input.execution_id);
        const command = try owned.dupe(u8, input.command);
        const cwd = try owned.dupe(u8, input.cwd orelse "");
        const replay_capability = try duplicateReplayCapability(
            runtime,
            input.replay_capability,
        );
        errdefer deinitReplayCapability(runtime, replay_capability);
        const replay_capture = if (replay_capability) |capability|
            try command_replay_store.Capture.create(owned, 0, capability)
        else
            try command_replay_store.Capture.createEphemeral(
                owned,
                0,
                &runtime.replay_store,
            );
        const raw_output = input.replay_output orelse input.output;
        if (raw_output.len != 0) {
            replay_capture.appendAccepted(owned, .stdout, raw_output);
        }
        const error_name = if (input.error_name) |value|
            try owned.dupe(u8, value)
        else
            null;
        entry.* = .{
            .runtime = runtime,
            .arena = arena,
            .execution_id = execution_id,
            .command = command,
            .cwd = cwd,
            .environment = .legacy,
            .max_output_bytes = input.max_output_bytes,
            .timeout_ms = null,
            .command_artifact_dir = null,
            .backend_kind = .tty,
            .persistence_kind = .session,
            .state = contractStateFromSnapshot(input.state),
            .backend_state = .{ .tty = .{
                .session_id = execution_id,
                .cursor = input.next_cursor orelse .{},
            } },
            .replay_capture = replay_capture,
            .replay_capability = replay_capability,
            .published_running = input.published_running,
            .output_incomplete = input.output_incomplete,
            .stdout_bytes = raw_output.len,
            .error_name = error_name,
        };
        errdefer entry.output.deinit(runtime.alloc);
        try entry.appendBoundedOutput(input.output);
        entry.output_truncated, entry.ever_output_truncated = .{ entry.output_truncated or input.output_truncated or input.output_incomplete, entry.ever_output_truncated or input.output_truncated or input.output_incomplete };
        if (entry.isTerminal()) entry.finalizeReplayLocked();
        return entry;
    }

    fn deinit(self: *Entry) void {
        std.debug.assert(self.active_operations == 0);
        std.debug.assert(self.thread == null);
        switch (self.backend_state) {
            .captured => |*captured| captured.route.deinit(self.arena.allocator()),
            .tty, .tombstone => {},
        }
        if (self.replay_capture) |capture| {
            capture.releaseRetained(self.arena.allocator());
        }
        if (self.activity_tracker) |*tracker| tracker.deinit();
        deinitReplayCapability(self.runtime, self.replay_capability);
        self.output.deinit(self.runtime.alloc);
        self.arena.deinit();
        self.runtime.alloc.destroy(self.arena);
        self.runtime.alloc.destroy(self);
    }

    fn matchesCapturedInput(self: *const Entry, input: StartCapturedInput) bool {
        return self.backend_kind == .captured and
            std.mem.eql(u8, self.command, input.command) and
            std.mem.eql(u8, self.cwd, input.cwd) and
            self.environment.eql(input.environment) and
            self.max_output_bytes == input.max_output_bytes and
            self.timeout_ms == input.timeout_ms and
            optionalStringEql(self.command_artifact_dir, input.command_artifact_dir) and
            self.identity.eql(input.identity);
    }

    fn statusSnapshot(self: *Entry) SnapshotState {
        return switch (self.state) {
            .starting, .running, .stopping => .running,
            .completed => |status| .{ .completed = status },
            .stopped => |status| .{ .stopped = status },
            .lost => .lost,
        };
    }

    fn isTerminal(self: *Entry) bool {
        return self.state.isTerminal();
    }

    fn backend(self: *const Entry) contract.Backend {
        return self.backend_kind;
    }

    fn persistence(self: *const Entry) contract.Persistence {
        return self.persistence_kind;
    }

    /// Keeps at most `max_output_bytes` of the output not yet delivered:
    /// all of it while it fits, then its first half as a head and its newest
    /// bytes as a rolling tail, so a long command's end stays in view
    /// (`command_runner.StreamPreview` splits the same way).
    fn appendBoundedOutput(self: *Entry, chunk: []const u8) !void {
        if (chunk.len == 0) return;
        const alloc = self.runtime.alloc;
        if (self.output_dropped == 0 and
            chunk.len <= self.max_output_bytes -| self.output.items.len)
        {
            return self.output.appendSlice(alloc, chunk);
        }
        // The output never grows past the limit from here.
        try self.output.ensureTotalCapacity(alloc, self.max_output_bytes);
        var rest = chunk;
        if (self.output_dropped == 0) {
            const head_limit = (self.max_output_bytes + 1) / 2;
            if (self.output.items.len < head_limit) {
                const take = head_limit - self.output.items.len;
                self.output.appendSliceAssumeCapacity(rest[0..take]);
                rest = rest[take..];
            }
            self.output_gap_at = head_limit;
        }
        const tail_limit = self.max_output_bytes - self.output_gap_at;
        const tail_len = self.output.items.len - self.output_gap_at;
        if (rest.len >= tail_limit) {
            const discarded = rest.len - tail_limit;
            self.output_tail_starts_line = if (discarded > 0)
                rest[discarded - 1] == '\n'
            else
                tail_len > 0 and self.output.items[self.output.items.len - 1] == '\n';
            self.output_dropped += tail_len + discarded;
            self.output.items.len = self.output_gap_at;
            self.output.appendSliceAssumeCapacity(rest[rest.len - tail_limit ..]);
        } else {
            const drop = (tail_len + rest.len) -| tail_limit;
            if (drop != 0) {
                const tail = self.output.items[self.output_gap_at..];
                self.output_tail_starts_line = tail[drop - 1] == '\n';
                @memmove(tail[0 .. tail.len - drop], tail[drop..]);
                self.output.items.len -= drop;
                self.output_dropped += drop;
            }
            self.output.appendSliceAssumeCapacity(rest);
        }
        self.output_truncated = true;
        self.ever_output_truncated = true;
    }

    /// The output not yet delivered, counted as the command printed it,
    /// dropped bytes included: the unit of `delivery`'s ranges.
    fn pendingOutputBytes(self: *const Entry) u64 {
        return @as(u64, self.output.items.len) + self.output_dropped;
    }

    /// Removes the first `delivered` bytes of the output not yet delivered,
    /// counted as `pendingOutputBytes` counts them. What stays is exactly
    /// the output after them, with the bytes of it that were dropped still
    /// counted in `output_dropped`.
    fn removeDeliveredOutput(self: *Entry, delivered: u64) error{InvalidOutputRange}!void {
        if (delivered > self.pendingOutputBytes()) return error.InvalidOutputRange;
        const len = self.output.items.len;
        const gap_at: u64 = if (self.output_dropped == 0) len else self.output_gap_at;
        const gap_end = gap_at + self.output_dropped;
        // How many kept bytes go.
        var removed: usize = undefined;
        if (delivered <= gap_at) {
            // Delivered ends in the head.
            removed = @intCast(delivered);
            self.output_gap_at = @intCast(gap_at - delivered);
        } else if (delivered >= gap_end) {
            // Delivered ends in the tail; nothing ahead was dropped.
            removed = @intCast(delivered - self.output_dropped);
            self.output_gap_at = 0;
            self.output_dropped = 0;
        } else {
            // Delivered ends in the gap; what stays starts with dropped bytes.
            removed = @intCast(gap_at);
            self.output_gap_at = 0;
            self.output_dropped = gap_end - delivered;
        }
        @memmove(self.output.items[0 .. len - removed], self.output.items[removed..]);
        self.output.items.len -= removed;
    }

    /// The output not yet delivered as a snapshot shows it: whole, or its
    /// head, a line that counts the bytes left out, and its tail, both cut
    /// on UTF-8 boundaries. Caller owns the returned bytes.
    fn outputDeltaAlloc(self: *const Entry, alloc: Allocator) !struct { bytes: []u8, gap: ?OutputGap = null } {
        if (self.output_dropped == 0) return .{ .bytes = try alloc.dupe(u8, self.output.items) };
        const kept_head = self.output.items[0..self.output_gap_at];
        const head = withoutCutSequence(kept_head);
        const kept_tail = self.output.items[self.output_gap_at..];
        const tail = kept_tail[text_utils.utf8ForwardBoundary(kept_tail, 0)..];
        const omitted = self.output_dropped + (kept_head.len - head.len) + (kept_tail.len - tail.len);
        const line_break = if (head.len == 0 or std.mem.endsWith(u8, head, "\n")) "" else "\n";
        const bytes = try alloc.print("{s}{s}[... {d} bytes truncated ...]\n{s}", .{ head, line_break, omitted, tail });
        return .{ .bytes = bytes, .gap = .{
            .head_len = head.len,
            .tail_start = bytes.len - tail.len,
            .tail_starts_line = self.output_tail_starts_line and tail.len == kept_tail.len,
            .omitted_bytes = omitted,
        } };
    }

    fn appendOutput(raw: *anyopaque, _: ?@import("../shared/types.zig").ToolLifecycleId, stream: command_contract.CommandOutputStream, chunk: []const u8) !void {
        const self: *Entry = @ptrCast(@alignCast(raw));
        if (chunk.len == 0) return;
        // A slow log write throttles the producer, not a UI snapshot or stop.
        if (comptime experiment_build.included and !host_target.is_wasm) {
            if (self.capture) |c| c.accept(chunk);
        }
        const zio = io_mod.getIo();
        self.mutex.lockUncancelable(zio);
        defer self.mutex.unlock(zio);
        if (comptime experiment_build.included and !host_target.is_wasm) {
            if (self.capture) |c| self.monitor_result = c.result;
        }
        self.last_output_ms = io_mod.awakeMilliTimestamp();
        if (self.replay_capture) |capture| {
            capture.appendAccepted(self.arena.allocator(), stream, chunk);
        }
        switch (stream) {
            .stdout => self.stdout_bytes +|= chunk.len,
            .stderr => self.stderr_bytes +|= chunk.len,
        }
        try self.appendBoundedOutput(chunk);
    }

    /// The output callback the worker gives the runner. It calls the target
    /// under `output_mutex`, so a detach waits for a call in progress and no
    /// call reaches a target after it is cleared.
    fn forwardOutputChunk(
        raw: *anyopaque,
        lifecycle_id: ?types.ToolLifecycleId,
        stream: command_contract.CommandOutputStream,
        chunk: []const u8,
    ) anyerror!void {
        const self: *Entry = @ptrCast(@alignCast(raw));
        const zio = io_mod.getIo();
        self.output_mutex.lockUncancelable(zio);
        defer self.output_mutex.unlock(zio);
        const ctx = self.output_chunk_ctx orelse return;
        const callback = self.on_output_chunk orelse return;
        try callback(ctx, lifecycle_id, stream, chunk);
    }

    fn outputTargetIs(self: *Entry, ctx: *anyopaque) bool {
        const zio = io_mod.getIo();
        self.output_mutex.lockUncancelable(zio);
        defer self.output_mutex.unlock(zio);
        const target = self.output_chunk_ctx orelse return false;
        return target == ctx;
    }

    fn workerMain(self: *Entry) void {
        self.start_gate.waitUncancelable(io_mod.getIo());
        const captured = switch (self.backend_state) {
            .captured => |*value| value,
            .tty, .tombstone => return,
        };
        // Keep on `.real` to match `command_runner` and `direct_command` (`timeout_started_ms`).
        const started_ms = io_mod.milliTimestamp();
        const routed = execution_router.executePreparedRoute(.{
            .max_command_output_bytes = self.max_output_bytes,
            .cancel_flag = &self.cancel,
            .force_cancel_flag = &self.force_cancel,
            .output_chunk_lifecycle_id = self.output_chunk_lifecycle_id,
            .output_chunk_ctx = if (self.forwards_output) @as(*anyopaque, self) else null,
            .on_output_chunk = if (self.forwards_output) forwardOutputChunk else null,
            .accepted_output_chunk_ctx = self,
            .on_accepted_output_chunk = appendOutput,
            .callback_projection = .raw,
            .timeout_ms = self.timeout_ms,
            .timeout_started_ms = started_ms,
            .command_artifact_dir = self.command_artifact_dir,
            .identity = self.identity,
            .extra_environment = self.extra_environment,
            .process_observer_ctx = self,
            .on_process_started = onProcessStarted,
            .on_process_exited = onProcessExited,
        }, self.arena.allocator(), captured.route) catch |err| {
            if (comptime experiment_build.included and !host_target.is_wasm) {
                if (self.capture) |c| c.finish();
            }
            const zio = io_mod.getIo();
            self.mutex.lockUncancelable(zio);
            if (comptime experiment_build.included and !host_target.is_wasm) {
                if (self.capture) |c| self.monitor_result = c.result;
            }
            self.finalizeReplayLocked();
            self.error_name = @errorName(err);
            if (err == error.TimeoutExpired) self.host_note = timeoutNote(self.placement, self.timeout_ms);
            self.state = state_for_worker_error(err, self.state);
            debug_trace.logf(
                "core",
                "managed execution worker failed boundary=worker_route execution_id={s} err={t} state={s}",
                .{ self.execution_id, err, @tagName(self.state) },
            );
            self.barrier.output_drained = true;
            self.mutex.unlock(zio);
            self.worker_done.set(zio);
            self.runtime.signalAnyChanged(zio);
            if (self.end_notice) |notice| notice.send();
            return;
        };

        const status = statusFromResult(self.execution_id, routed.result);
        if (comptime experiment_build.included and !host_target.is_wasm) {
            if (self.capture) |c| c.finish();
        }
        const zio = io_mod.getIo();
        self.mutex.lockUncancelable(zio);
        if (comptime experiment_build.included and !host_target.is_wasm) {
            if (self.capture) |c| self.monitor_result = c.result;
        }
        self.finalizeReplayLocked();
        self.result = routed.result;
        var next = contract.transition(
            self.state,
            self.barrier,
            .{ .process_terminated = status },
        );
        next = contract.transition(next.state, next.barrier, .output_drained);
        self.state = next.state;
        self.barrier = next.barrier;
        self.mutex.unlock(zio);
        self.worker_done.set(zio);
        self.runtime.signalAnyChanged(zio);
        if (self.end_notice) |notice| notice.send();
    }

    /// Blocks until the worker settles the entry or `poll_ms` passes, so every
    /// captured wait runs its checks again as soon as the command ends.
    fn waitForWorkerOrPoll(self: *Entry, io: std.Io, poll_ms: i64) void {
        self.worker_done.waitTimeout(io, .{ .duration = .{
            .raw = .fromMilliseconds(poll_ms),
            .clock = .awake,
        } }) catch |err| switch (err) {
            // Canceled is ignored, as io_mod.sleep ignored it before. Every
            // caller's loop re-runs its checks, so both errors fall through.
            error.Timeout => if (builtin.is_test) {
                _ = test_wait_poll_timeouts.fetchAdd(1, .monotonic);
            },
            error.Canceled => {},
        };
    }

    fn finalizeReplayLocked(self: *Entry) void {
        if (self.output_handle != null) return;
        const capture = self.replay_capture orelse return;
        const replay = capture.retain(self.arena.allocator()) orelse return;
        switch (replay) {
            .available => |descriptor| {
                self.output_handle = self.arena.allocator().dupe(
                    u8,
                    descriptor.handle,
                ) catch null;
                self.output_framed_bytes = descriptor.framed_bytes;
            },
            .unavailable => {},
        }
        capture.releaseRetained(self.arena.allocator());
    }

    fn onProcessStarted(raw: ?*anyopaque, pid: std.posix.pid_t, include_root: bool) void {
        const self: *Entry = @ptrCast(@alignCast(raw orelse return));
        const zio = io_mod.getIo();
        self.mutex.lockUncancelable(zio);
        defer self.mutex.unlock(zio);
        if (self.activity_tracker) |*tracker| {
            tracker.deinit();
            self.activity_tracker = null;
        }
        self.process_pid = pid;
        self.process_include_root = include_root;
        self.activity_sample = null;
        self.activity_sampled_output_ms = null;
        self.quiet_deferred_output_ms = null;
    }

    fn onProcessExited(raw: ?*anyopaque) void {
        const self: *Entry = @ptrCast(@alignCast(raw orelse return));
        const zio = io_mod.getIo();
        self.mutex.lockUncancelable(zio);
        defer self.mutex.unlock(zio);
        self.process_pid = null;
    }

    fn sampleProcessActivityLocked(self: *Entry) ?process_tree.ActivitySample {
        const pid = self.process_pid orelse return null;
        if (self.isTerminal()) return null;
        if (self.activity_tracker == null) {
            self.activity_tracker = process_tree.Tracker.init(self.runtime.alloc) catch return null;
        }
        return self.activity_tracker.?.sampleActivity(pid, self.process_include_root);
    }

    fn refreshActivityBaselineLocked(self: *Entry, output_ms: i64) void {
        const sample = self.sampleProcessActivityLocked() orelse return;
        self.activity_sample = sample;
        self.activity_sampled_output_ms = output_ms;
    }

    fn maybeRefreshBaselineAtWaitStartLocked(self: *Entry, armed: bool, ceiling_ms: u64, limit_ms: u64) void {
        if (armed or self.process_pid == null) return;
        const min_window_ms = @min(limit_ms / 2, min_activity_baseline_window_ms);
        if (self.activity_sampled_output_ms != self.last_output_ms or ceiling_ms >= min_window_ms) {
            self.refreshActivityBaselineLocked(self.last_output_ms);
        }
    }

    fn resolveQuietCrossingLocked(
        self: *Entry,
        crossed: bool,
        notice: bool,
        activity: quiet_notice.Activity,
    ) bool {
        if (!notice) {
            self.quiet_deferred_output_ms = null;
            return false;
        }
        const deferred = self.quiet_deferred_output_ms == self.last_output_ms;
        if (!crossed and !deferred) return false;
        if (activity.cpu or activity.writes) {
            self.quiet_deferred_output_ms = self.last_output_ms;
            return false;
        }
        self.quiet_deferred_output_ms = null;
        return true;
    }

    fn maybeRefreshActivityBaselineLocked(self: *Entry, active: bool, now_ms: i64, limit_ms: u64) void {
        if (active and self.process_pid != null and
            self.activity_sampled_output_ms != self.last_output_ms and
            quiet_notice.quietMs(now_ms, self.last_output_ms) >= limit_ms / 2)
        {
            self.refreshActivityBaselineLocked(self.last_output_ms);
        }
    }

    fn sampleQuietActivityLocked(self: *Entry, output_ms: i64) quiet_notice.Activity {
        const current = self.sampleProcessActivityLocked() orelse return .{};
        const previous = self.activity_sample;
        self.activity_sample = current;
        self.activity_sampled_output_ms = output_ms;
        const prev = previous orelse return .{};
        const growth = process_tree.compareActivity(prev, current);
        return .{ .cpu = growth.cpu, .writes = growth.writes };
    }
};

pub const Runtime = struct {
    alloc: Allocator,
    mutex: std.Io.Mutex = .init,
    any_changed_mutex: std.Io.Mutex = .init,
    any_changed: std.Io.Condition = .init,
    change_seq: u64 = 0,
    entries: [max_entries]?*Entry = @splat(null),
    next_reservation_id: u64 = 1,
    next_generated_id: u64 = 1,
    next_tombstone_sequence: std.atomic.Value(u32) = .init(1),
    shutting_down: bool = false,
    replay_store: command_replay_store.EphemeralStore,
    pending_admissions: usize = 0,
    /// Work on this runtime's commands that runs after the call that starts
    /// it returns, such as the stops of the commands steering moved to the
    /// background in a cancelled turn. Tasks start only through
    /// `startBackground`, and `stopAllAndJoin` awaits them; at process exit
    /// it cancels them first.
    background: std.Io.Group = .init,
    /// Set when process exit begins (`terminateForProcessExit`). Background
    /// tasks pass it as the cancel flag of their terminal requests and start
    /// no new work after it is set.
    background_cancel: std.atomic.Value(bool) = .init(false),

    pub fn init(alloc: Allocator) Runtime {
        return .{
            .alloc = alloc,
            .replay_store = command_replay_store.EphemeralStore.init(alloc),
        };
    }

    pub fn deinit(self: *Runtime) void {
        self.shutdown();
        const zio = io_mod.getIo();
        self.mutex.lockUncancelable(zio);
        for (&self.entries) |*slot| {
            const entry = slot.* orelse continue;
            std.debug.assert(entry.active_operations == 0);
            slot.* = null;
            self.joinEntry(entry);
            entry.deinit();
        }
        self.replay_store.deinit();
        self.mutex.unlock(zio);
        self.* = undefined;
    }

    pub fn generatedId(self: *Runtime, buffer: []u8) ![]const u8 {
        const zio = io_mod.getIo();
        self.mutex.lockUncancelable(zio);
        defer self.mutex.unlock(zio);
        const value = self.next_generated_id;
        self.next_generated_id +%= 1;
        if (self.next_generated_id == 0) self.next_generated_id = 1;
        return std.mem.print(buffer, "shell-{d}", .{value});
    }

    pub fn replayStore(
        self: *Runtime,
    ) *command_replay_store.EphemeralStore {
        return &self.replay_store;
    }

    /// Clears the output target of every entry whose target is `ctx`. A call
    /// in progress finishes before this returns, and no call starts after it,
    /// so the caller may free `ctx` then. Lock order: `mutex`, then an
    /// entry's `output_mutex`. The caller must hold neither the ACP output
    /// locks nor any lock a forwarded call waits for.
    pub fn detachOutputContext(self: *Runtime, ctx: *anyopaque) void {
        const zio = io_mod.getIo();
        self.mutex.lockUncancelable(zio);
        defer self.mutex.unlock(zio);
        for (self.entries) |candidate| {
            const entry = candidate orelse continue;
            entry.output_mutex.lockUncancelable(zio);
            defer entry.output_mutex.unlock(zio);
            const target = entry.output_chunk_ctx orelse continue;
            if (target != ctx) continue;
            entry.output_chunk_ctx = null;
            entry.on_output_chunk = null;
        }
    }

    /// Whether a command whose output goes to `ctx` and whose call is
    /// `call_id` still runs. Lock order: the registry `mutex`, then each
    /// entry's `output_mutex` and its `mutex`, one at a time, never nested.
    pub fn commandRunningForOutputContext(self: *Runtime, ctx: *anyopaque, call_id: []const u8) bool {
        const zio = io_mod.getIo();
        self.mutex.lockUncancelable(zio);
        defer self.mutex.unlock(zio);
        for (self.entries) |candidate| {
            const entry = candidate orelse continue;
            const lifecycle = entry.output_chunk_lifecycle_id orelse continue;
            if (!std.mem.eql(u8, lifecycle.call_id, call_id)) continue;
            if (!entry.outputTargetIs(ctx)) continue;
            entry.mutex.lockUncancelable(zio);
            defer entry.mutex.unlock(zio);
            if (!entry.isTerminal()) return true;
        }
        return false;
    }

    fn signalAnyChanged(self: *Runtime, zio: std.Io) void {
        self.any_changed_mutex.lockUncancelable(zio);
        self.change_seq +%= 1;
        self.any_changed.broadcast(zio);
        self.any_changed_mutex.unlock(zio);
    }

    pub noinline fn waitAnyChanged(self: *Runtime, since_seq: u64, timeout_ms: i64) u64 {
        const zio = io_mod.getIo();
        self.any_changed_mutex.lockUncancelable(zio);
        defer self.any_changed_mutex.unlock(zio);
        if (self.change_seq == since_seq and timeout_ms > 0) {
            self.any_changed.waitTimeout(zio, &self.any_changed_mutex, .{ .duration = .{ .raw = .fromMilliseconds(@min(timeout_ms, capturedWaitPollMs())), .clock = .awake } }) catch {}; // Canceled/Timeout re-poll with latest sequence.
        }
        return self.change_seq;
    }

    /// Admits a captured command; `.pending.execution_id` borrows `input.execution_id`.
    pub noinline fn startCapturedDeferred(self: *Runtime, alloc: Allocator, input: *const StartCapturedInput) !DeferredStart {
        if (input.yield_time_ms > contract.max_wait_ceiling_ms) {
            if (input.end_notice) |n| n.send();
            return error.InvalidYieldTime;
        }
        if (input.cancel_flag) |f| if (f.load(.seq_cst)) {
            if (input.end_notice) |n| n.send();
            return error.Cancelled;
        };
        const admission = self.admitCaptured(input.*) catch |err| {
            if (input.end_notice) |n| n.send();
            return err;
        };
        const entry = admission.entry;
        defer self.releaseEntry(entry);
        errdefer if (admission.created) self.cancelUnpublished(entry.execution_id);
        if (!admission.created) {
            if (input.end_notice) |n| n.send();
            return .{ .existing = try self.prepareSnapshot(alloc, entry.execution_id) };
        }
        const zio = io_mod.getIo();
        if (input.yield_time_ms == 0) {
            const prepared = try self.prepareSnapshot(alloc, entry.execution_id);
            entry.mutex.lockUncancelable(zio);
            entry.published_running = true;
            entry.mutex.unlock(zio);
            entry.start_gate.set(zio);
            return .{ .existing = prepared };
        }
        entry.start_gate.set(zio);
        const started_ms = io_mod.awakeMilliTimestamp();
        const limit_ms = quietLimitMs();
        entry.mutex.lockUncancelable(zio);
        const quiet_wait = quiet_notice.beginWait(started_ms, entry.last_output_ms, input.yield_time_ms, limit_ms);
        entry.maybeRefreshBaselineAtWaitStartLocked(quiet_wait.armed, input.yield_time_ms, limit_ms);
        entry.mutex.unlock(zio);
        return .{ .pending = .{
            .execution_id = input.execution_id,
            .started_ms = started_ms,
            .yield_time_ms = input.yield_time_ms,
            .quiet_wait = quiet_wait,
            .steer_yield_immediate = input.steer_yield_immediate,
        } };
    }

    const CapturedStep = union(enum) { still_running, done: bool, cancelled };

    noinline fn stepCapturedRun(entry: *Entry, pending: *PendingRun, cancel_flag: ?*std.atomic.Value(bool), tool_yield_flag: ?*const std.atomic.Value(bool), mail_yield_since_ms: ?*const AtomicI64) CapturedStep {
        const limit_ms = quietLimitMs();
        const yield_grace_ms: i64 = if ((tool_yield_flag != null or mail_yield_since_ms != null) and !pending.steer_yield_immediate) steerYieldGraceMs() else 0;
        const zio = io_mod.getIo();
        entry.mutex.lockUncancelable(zio);
        const terminal = entry.isTerminal();
        const last_output_ms = entry.last_output_ms;
        entry.maybeRefreshActivityBaselineLocked(!terminal, io_mod.awakeMilliTimestamp(), limit_ms);
        entry.mutex.unlock(zio);
        if (terminal) return .{ .done = false };
        if (cancel_flag) |flag| if (flag.load(.seq_cst)) {
            traceDroppedCrossing(pending.quiet_wait, io_mod.awakeMilliTimestamp(), last_output_ms, limit_ms, entry.execution_id, "cancelled");
            return .cancelled;
        };
        const now_ms = io_mod.awakeMilliTimestamp();
        const step = quiet_notice.poll(pending.quiet_wait, now_ms, last_output_ms, limit_ms);
        pending.quiet_wait = step.wait;
        if (step.end == .ceiling and !pending.hold_ceiling) {
            if (pending.waiter_id == 0) yield_test_controls.holdTimedYield();
            return .{ .done = step.crossed };
        }
        if (step.end == .ceiling) pending.ceiling_reached = true;
        if (steerYieldDue(tool_yield_flag, mail_yield_since_ms, pending.started_ms, now_ms, yield_grace_ms)) {
            debug_trace.logf("managed-execution", "{s} yielded for steering execution={s} elapsed_ms={d} grace_ms={d}", .{ if (pending.waiter_id != 0) "wait" else "run", entry.execution_id, now_ms - pending.started_ms, yield_grace_ms });
            return .{ .done = quiet_notice.crossedAt(pending.quiet_wait, now_ms, last_output_ms, limit_ms) };
        }
        return .still_running;
    }

    pub noinline fn pollPendingRun(self: *Runtime, alloc: Allocator, pending: *PendingRun, cancel_flag: ?*std.atomic.Value(bool), tool_yield_flag: ?*const std.atomic.Value(bool), mail_yield_since_ms: ?*const AtomicI64) !PollPending {
        const entry = self.acquireEntry(pending.execution_id) orelse return error.ExecutionNotFound;
        defer self.releaseEntry(entry);
        const zio = io_mod.getIo();
        if (pending.waiter_id != 0) {
            entry.mutex.lockUncancelable(zio);
            const preempted = entry.preempted_waiter == pending.waiter_id;
            const last_output_ms = entry.last_output_ms;
            entry.mutex.unlock(zio);
            if (preempted) {
                traceDroppedCrossing(pending.quiet_wait, io_mod.awakeMilliTimestamp(), last_output_ms, quietLimitMs(), pending.execution_id, "preempted");
                self.clearActiveWaiter(entry, pending.waiter_id);
                return error.WaitPreempted;
            }
        }
        const quiet_crossed = switch (stepCapturedRun(entry, pending, cancel_flag, tool_yield_flag, mail_yield_since_ms)) {
            .still_running => return .still_running,
            .cancelled => {
                if (pending.waiter_id != 0) self.clearActiveWaiter(entry, pending.waiter_id) else self.cancelUnpublished(pending.execution_id);
                return .cancelled;
            },
            .done => |crossed| crossed,
        };
        if (pending.waiter_id != 0) {
            defer self.clearActiveWaiter(entry, pending.waiter_id);
            return .{ .ready = try self.prepareSnapshotForEntryWithCrossing(alloc, entry, quiet_crossed) };
        }
        errdefer self.cancelUnpublished(pending.execution_id);
        const prepared = try self.prepareSnapshotById(alloc, pending.execution_id, quiet_crossed);
        entry.mutex.lockUncancelable(zio);
        if (prepared.snapshot.state == .running) entry.published_running = true;
        entry.mutex.unlock(zio);
        return .{ .ready = prepared };
    }

    pub noinline fn startCaptured(self: *Runtime, alloc: Allocator, input: StartCapturedInput) !PreparedSnapshot {
        var pending = switch (try self.startCapturedDeferred(alloc, &input)) {
            .existing => |prepared| return prepared,
            .pending => |run| run,
        };
        const entry = self.acquireEntry(pending.execution_id) orelse return error.ExecutionNotFound;
        defer self.releaseEntry(entry);
        var published = false;
        errdefer if (!published) self.cancelUnpublished(pending.execution_id);
        const zio = io_mod.getIo();
        const quiet_crossed = while (true) {
            switch (stepCapturedRun(entry, &pending, input.cancel_flag, input.tool_yield_flag, input.mail_yield_since_ms)) {
                .still_running => entry.waitForWorkerOrPoll(zio, capturedWaitPollMs()),
                .done => |crossed| break crossed,
                .cancelled => {
                    entry.cancel.store(true, .seq_cst);
                    self.joinEntry(entry);
                    published = true;
                    return self.prepareSnapshot(alloc, pending.execution_id);
                },
            }
        };
        const prepared = try self.prepareSnapshotById(alloc, pending.execution_id, quiet_crossed);
        if (builtin.is_test) if (test_start_prepare_window_hook) |hook| hook.run(hook.context);
        entry.mutex.lockUncancelable(zio);
        if (prepared.snapshot.state == .running) entry.published_running = true;
        entry.mutex.unlock(zio);
        published = true;
        return prepared;
    }

    /// The id of the end notice a captured command will send, while it has
    /// not ended (`StartCapturedInput.end_notice`).
    pub fn endNoticeId(self: *Runtime, execution_id: []const u8) ?u64 {
        const entry = self.acquireEntry(execution_id) orelse return null;
        defer self.releaseEntry(entry);
        const notice = entry.end_notice orelse return null;
        const zio = io_mod.getIo();
        entry.mutex.lockUncancelable(zio);
        defer entry.mutex.unlock(zio);
        if (entry.isTerminal()) return null;
        return notice.id;
    }

    pub fn registerTty(
        self: *Runtime,
        alloc: Allocator,
        input: TtyUpdate,
    ) !PreparedSnapshot {
        const zio = io_mod.getIo();
        self.mutex.lockUncancelable(zio);
        if (self.shutting_down) {
            self.mutex.unlock(zio);
            return error.RuntimeStopping;
        }
        if (self.findEntryLocked(input.execution_id)) |existing| {
            if (input.capacity_reserved and self.pending_admissions != 0) {
                self.pending_admissions -= 1;
            }
            existing.active_operations += 1;
            self.mutex.unlock(zio);
            defer self.releaseEntry(existing);
            return self.updateTtyEntry(alloc, existing, input);
        }
        if (input.capacity_reserved) {
            if (self.pending_admissions == 0) {
                self.mutex.unlock(zio);
                return error.InvalidCapacityReservation;
            }
        } else if (contract.decideAdmission(
            self.liveCountLocked() + self.pending_admissions,
        ) == .capacity_exhausted) {
            self.mutex.unlock(zio);
            return error.ExecutionCapacityExceeded;
        }
        self.evictOldestTombstoneLocked();
        const slot = self.emptySlotLocked() orelse {
            self.mutex.unlock(zio);
            return error.ExecutionCapacityExceeded;
        };
        const entry = Entry.initTty(self, input) catch |err| {
            self.mutex.unlock(zio);
            return err;
        };
        entry.active_operations = 1;
        self.entries[slot] = entry;
        if (input.capacity_reserved) self.pending_admissions -= 1;
        self.mutex.unlock(zio);
        defer self.releaseEntry(entry);
        return self.prepareSnapshotForEntry(alloc, entry);
    }

    pub fn reserveTtyCapacity(self: *Runtime) !void {
        const zio = io_mod.getIo();
        self.mutex.lockUncancelable(zio);
        defer self.mutex.unlock(zio);
        if (self.shutting_down) return error.RuntimeStopping;
        if (contract.decideAdmission(
            self.liveCountLocked() + self.pending_admissions,
        ) == .capacity_exhausted) {
            return error.ExecutionCapacityExceeded;
        }
        self.pending_admissions += 1;
    }

    pub fn releaseTtyCapacity(self: *Runtime) void {
        const zio = io_mod.getIo();
        self.mutex.lockUncancelable(zio);
        defer self.mutex.unlock(zio);
        if (self.pending_admissions != 0) self.pending_admissions -= 1;
    }

    pub fn updateTty(
        self: *Runtime,
        alloc: Allocator,
        input: TtyUpdate,
    ) !PreparedSnapshot {
        const entry = self.acquireEntry(input.execution_id) orelse
            return error.ExecutionNotFound;
        defer self.releaseEntry(entry);
        return self.updateTtyEntry(alloc, entry, input);
    }

    pub fn observeTtyState(
        self: *Runtime,
        execution_id: []const u8,
        state: SnapshotState,
    ) void {
        const entry = self.acquireEntry(execution_id) orelse return;
        defer self.releaseEntry(entry);
        const zio = io_mod.getIo();
        entry.mutex.lockUncancelable(zio);
        if (entry.backend() != .tty or entry.backend_state == .tombstone) {
            entry.mutex.unlock(zio);
            return;
        }
        entry.state = contractStateFromSnapshot(state);
        entry.mutex.unlock(zio);
    }

    pub fn backendFor(
        self: *Runtime,
        execution_id: []const u8,
    ) ?contract.Backend {
        const entry = self.acquireEntry(execution_id) orelse return null;
        defer self.releaseEntry(entry);
        const zio = io_mod.getIo();
        entry.mutex.lockUncancelable(zio);
        defer entry.mutex.unlock(zio);
        return entry.backend();
    }

    /// Copies retained captured-command metadata without reserving output or changing authority.
    /// The caller owns the returned bytes. Missing and TTY executions return null.
    pub fn captured_command_alloc(
        self: *Runtime,
        alloc: Allocator,
        execution_id: []const u8,
    ) Allocator.Error!?[]u8 {
        const entry = self.acquireEntry(execution_id) orelse return null;
        defer self.releaseEntry(entry);
        const zio = io_mod.getIo();
        entry.mutex.lockUncancelable(zio);
        defer entry.mutex.unlock(zio);
        if (entry.backend() != .captured) return null;
        return try alloc.dupe(u8, entry.command);
    }

    pub fn stateFor(
        self: *Runtime,
        execution_id: []const u8,
    ) ?SnapshotState {
        const entry = self.acquireEntry(execution_id) orelse return null;
        defer self.releaseEntry(entry);
        const zio = io_mod.getIo();
        entry.mutex.lockUncancelable(zio);
        defer entry.mutex.unlock(zio);
        return entry.statusSnapshot();
    }

    /// How many bytes of output a captured command printed that no result has
    /// delivered yet, or null when `execution_id` is not a live entry. Reads
    /// only, so a monitor can look at a quiet command without taking a
    /// snapshot of it.
    pub fn pendingOutputBytesFor(
        self: *Runtime,
        execution_id: []const u8,
    ) ?u64 {
        const entry = self.acquireEntry(execution_id) orelse return null;
        defer self.releaseEntry(entry);
        const zio = io_mod.getIo();
        entry.mutex.lockUncancelable(zio);
        defer entry.mutex.unlock(zio);
        return entry.pendingOutputBytes();
    }

    pub fn ttyCursorFor(
        self: *Runtime,
        execution_id: []const u8,
    ) ?TtyCursor {
        const entry = self.acquireEntry(execution_id) orelse return null;
        defer self.releaseEntry(entry);
        const zio = io_mod.getIo();
        entry.mutex.lockUncancelable(zio);
        defer entry.mutex.unlock(zio);
        return switch (entry.backend_state) {
            .tty => |tty| tty.cursor,
            .captured, .tombstone => null,
        };
    }

    pub fn refreshTty(
        self: *Runtime,
        input: TtyUpdate,
    ) !void {
        const entry = self.acquireEntry(input.execution_id) orelse
            return error.ExecutionNotFound;
        defer self.releaseEntry(entry);
        const zio = io_mod.getIo();
        entry.mutex.lockUncancelable(zio);
        defer entry.mutex.unlock(zio);
        try applyTtyUpdateLocked(entry, input);
    }

    pub fn markOutputTruncated(self: *Runtime, execution_id: []const u8) void {
        const entry = self.acquireEntry(execution_id) orelse return;
        defer self.releaseEntry(entry);
        const zio = io_mod.getIo();
        entry.mutex.lockUncancelable(zio);
        entry.ever_output_truncated = true;
        entry.mutex.unlock(zio);
    }

    pub fn retainedTerminalSnapshot(
        self: *Runtime,
        alloc: Allocator,
        execution_id: []const u8,
    ) !?PreparedSnapshot {
        const entry = self.acquireEntry(execution_id) orelse
            return error.ExecutionNotFound;
        defer self.releaseEntry(entry);
        const zio = io_mod.getIo();
        entry.mutex.lockUncancelable(zio);
        const tombstone = entry.backend_state == .tombstone;
        entry.mutex.unlock(zio);
        if (!tombstone) return null;
        return try self.prepareSnapshotForEntry(alloc, entry);
    }

    pub fn isTombstone(
        self: *Runtime,
        execution_id: []const u8,
    ) bool {
        const entry = self.acquireEntry(execution_id) orelse return false;
        defer self.releaseEntry(entry);
        const zio = io_mod.getIo();
        entry.mutex.lockUncancelable(zio);
        defer entry.mutex.unlock(zio);
        return entry.backend_state == .tombstone;
    }

    pub fn reserveExternalWait(
        self: *Runtime,
        execution_id: []const u8,
    ) !u64 {
        const entry = self.acquireEntry(execution_id) orelse
            return error.ExecutionNotFound;
        defer self.releaseEntry(entry);
        const waiter_id = self.nextReservationId();
        const zio = io_mod.getIo();
        entry.mutex.lockUncancelable(zio);
        defer entry.mutex.unlock(zio);
        if (entry.active_waiter != null or entry.delivery.reservation != null) {
            return error.ExecutionBusy;
        }
        entry.active_waiter = waiter_id;
        return waiter_id;
    }

    pub fn externalWaitPreempted(
        self: *Runtime,
        execution_id: []const u8,
        waiter_id: u64,
    ) bool {
        const entry = self.acquireEntry(execution_id) orelse return true;
        defer self.releaseEntry(entry);
        const zio = io_mod.getIo();
        entry.mutex.lockUncancelable(zio);
        defer entry.mutex.unlock(zio);
        return entry.preempted_waiter == waiter_id;
    }

    pub fn releaseExternalWait(
        self: *Runtime,
        execution_id: []const u8,
        waiter_id: u64,
    ) void {
        const entry = self.acquireEntry(execution_id) orelse return;
        defer self.releaseEntry(entry);
        self.clearActiveWaiter(entry, waiter_id);
    }

    pub fn preemptWait(
        self: *Runtime,
        execution_id: []const u8,
    ) void {
        const entry = self.acquireEntry(execution_id) orelse return;
        defer self.releaseEntry(entry);
        const zio = io_mod.getIo();
        var woke = false;
        entry.mutex.lockUncancelable(zio);
        if (entry.active_waiter) |waiter_id| {
            entry.preempted_waiter = waiter_id;
            woke = true;
        }
        entry.mutex.unlock(zio);
        if (woke) self.signalAnyChanged(zio);
    }

    pub fn wait(
        self: *Runtime,
        alloc: Allocator,
        execution_id: []const u8,
        wait_ceiling_ms: u32,
        cancel_flag: ?*std.atomic.Value(bool),
    ) !PreparedSnapshot {
        // `waitOrYield` without steering, for callers no steering reaches,
        // such as tests.
        return self.waitOrYield(alloc, execution_id, wait_ceiling_ms, cancel_flag, null, null, false);
    }

    /// `wait`, which also returns the command running once `tool_yield_flag`
    /// is set and `steerYieldDue` passes, so steering need not wait for it.
    pub noinline fn beginWaitDeferred(self: *Runtime, execution_id: []const u8, wait_ceiling_ms: u32, steer_yield_immediate: bool) !PendingRun {
        if (wait_ceiling_ms > contract.max_wait_ceiling_ms) return error.InvalidWaitCeiling;
        const entry = self.acquireEntry(execution_id) orelse return error.ExecutionNotFound;
        defer self.releaseEntry(entry);
        const zio = io_mod.getIo();
        const waiter_id = self.nextReservationId();
        entry.mutex.lockUncancelable(zio);
        defer entry.mutex.unlock(zio);
        if (entry.backend() != .captured) return error.TtyEffectRequired;
        if (entry.active_waiter != null or entry.delivery.reservation != null) return error.ExecutionBusy;
        entry.active_waiter = waiter_id;
        const limit_ms = quietLimitMs();
        const started_ms = io_mod.awakeMilliTimestamp();
        const quiet_wait = quiet_notice.beginWait(started_ms, entry.last_output_ms, wait_ceiling_ms, limit_ms);
        entry.maybeRefreshBaselineAtWaitStartLocked(quiet_wait.armed, wait_ceiling_ms, limit_ms);
        return .{ .execution_id = execution_id, .started_ms = started_ms, .yield_time_ms = wait_ceiling_ms, .quiet_wait = quiet_wait, .steer_yield_immediate = steer_yield_immediate, .waiter_id = waiter_id };
    }

    pub fn cancelPendingWait(self: *Runtime, execution_id: []const u8, waiter_id: u64) void {
        const entry = self.acquireEntry(execution_id) orelse return;
        defer self.releaseEntry(entry);
        self.clearActiveWaiter(entry, waiter_id);
    }

    pub fn waitOrYield(
        self: *Runtime,
        alloc: Allocator,
        execution_id: []const u8,
        wait_ceiling_ms: u32,
        cancel_flag: ?*std.atomic.Value(bool),
        tool_yield_flag: ?*const std.atomic.Value(bool),
        mail_yield_since_ms: ?*const AtomicI64,
        steer_yield_immediate: bool,
    ) !PreparedSnapshot {
        var pending = try self.beginWaitDeferred(execution_id, wait_ceiling_ms, steer_yield_immediate);
        const entry = self.acquireEntry(execution_id) orelse {
            self.cancelPendingWait(execution_id, pending.waiter_id);
            return error.ExecutionNotFound;
        };
        defer self.releaseEntry(entry);
        const zio = io_mod.getIo();
        const poll_ms = capturedWaitPollMs();
        while (true) {
            switch (try self.pollPendingRun(alloc, &pending, cancel_flag, tool_yield_flag, mail_yield_since_ms)) {
                .still_running => entry.waitForWorkerOrPoll(zio, poll_ms),
                .cancelled => return error.Cancelled,
                .ready => |prepared| return prepared,
            }
        }
    }

    /// The host's note for a placed command (N6, N7), taken once. The first result that reports
    /// the command's end takes it, and later results get none.
    fn takeHostNote(self: *Runtime, execution_id: []const u8) ?HostNote {
        const entry = self.acquireEntry(execution_id) orelse return null;
        defer self.releaseEntry(entry);
        const zio = io_mod.getIo();
        entry.mutex.lockUncancelable(zio);
        defer entry.mutex.unlock(zio);
        const note = entry.host_note;
        entry.host_note = null;
        return note;
    }

    /// The host's note for a placed command (N6, N7), handed out once like `takeHostNote`, but only
    /// to a result that reports the command's end. A running result leaves the note in place for
    /// the later call that reports the end.
    pub fn takeHostNoteAtEnd(self: *Runtime, execution_id: []const u8, state: SnapshotState) ?HostNote {
        if (std.meta.activeTag(state) == .running) return null;
        return self.takeHostNote(execution_id);
    }

    pub fn stop(
        self: *Runtime,
        alloc: Allocator,
        execution_id: []const u8,
        force: bool,
    ) !PreparedSnapshot {
        return self.stop_with_ceiling(
            alloc,
            execution_id,
            force,
            captured_stop_settle_timeout_ms,
        );
    }

    fn stop_with_ceiling(
        self: *Runtime,
        alloc: Allocator,
        execution_id: []const u8,
        force: bool,
        settle_timeout_ms: i64,
    ) !PreparedSnapshot {
        const entry = self.acquireEntry(execution_id) orelse return error.ExecutionNotFound;
        defer self.releaseEntry(entry);
        const zio = io_mod.getIo();
        entry.mutex.lockUncancelable(zio);
        if (entry.backend() != .captured) {
            entry.mutex.unlock(zio);
            return error.TtyEffectRequired;
        }
        var woke = false;
        if (!entry.isTerminal()) {
            const next = contract.transition(entry.state, entry.barrier, .stop_requested);
            entry.state = next.state;
            entry.barrier = next.barrier;
            // Only the first force stop leaves the note, so a second one adds none.
            if (force and !entry.force_cancel.load(.seq_cst)) entry.host_note = forceStopNote(entry.placement);
            // Force only escalates: a later cooperative stop must not undo a
            // force-kill already requested, such as the one at process exit.
            if (force) entry.force_cancel.store(true, .seq_cst);
            entry.cancel.store(true, .seq_cst);
            if (entry.active_waiter) |waiter_id| {
                entry.preempted_waiter = waiter_id;
                woke = true;
            }
        }
        entry.mutex.unlock(zio);
        if (woke) self.signalAnyChanged(zio);
        const started_ms = io_mod.awakeMilliTimestamp();
        const poll_ms = capturedWaitPollMs();
        while (true) {
            entry.mutex.lockUncancelable(zio);
            const terminal = entry.isTerminal();
            entry.mutex.unlock(zio);
            if (terminal) break;
            const now_ms = io_mod.awakeMilliTimestamp();
            if (stop_wait_expired(started_ms, now_ms, settle_timeout_ms)) {
                debug_trace.logf(
                    "core",
                    "managed execution stop became lost boundary=settle_deadline execution_id={s} force={s}",
                    .{ execution_id, if (force) "true" else "false" },
                );
                var prepared = try self.prepareSnapshotForEntry(alloc, entry);
                if (prepared.snapshot.state == .running) {
                    prepared.snapshot.state = .lost;
                    prepared.snapshot.output_incomplete = true;
                    // Time fields belong to a running command only.
                    prepared.snapshot.running_ms = null;
                    prepared.snapshot.quiet_ms = null;
                    prepared.snapshot.quiet_notice = false;
                    if (prepared.snapshot.error_name) |name| alloc.free(name);
                    prepared.snapshot.error_name = try alloc.dupe(
                        u8,
                        "StopSettlementTimedOut",
                    );
                }
                return prepared;
            }
            entry.waitForWorkerOrPoll(zio, poll_ms);
        }
        return self.prepareSnapshotForEntry(alloc, entry);
    }

    pub fn list(self: *Runtime, alloc: Allocator) ![]ListItem {
        const zio = io_mod.getIo();
        self.mutex.lockUncancelable(zio);
        defer self.mutex.unlock(zio);
        var result: std.ArrayList(ListItem) = .empty;
        errdefer {
            for (result.items) |*item| item.deinit(alloc);
            result.deinit(alloc);
        }
        for (self.entries) |candidate| {
            const entry = candidate orelse continue;
            entry.mutex.lockUncancelable(zio);
            defer entry.mutex.unlock(zio);
            if (entry.isTerminal() and
                (entry.backend() != .tty or entry.backend_state == .tombstone))
            {
                continue;
            }
            const execution_id = try alloc.dupe(u8, entry.execution_id);
            errdefer alloc.free(execution_id);
            const command = try alloc.dupe(u8, entry.command);
            errdefer alloc.free(command);
            try result.append(alloc, .{
                .execution_id = execution_id,
                .command = command,
                .state = entry.statusSnapshot(),
                .backend = entry.backend(),
                .persistence = entry.persistence(),
            });
        }
        return result.toOwnedSlice(alloc);
    }

    /// Records that steering in turn `turn_id` returned the running command
    /// `execution_id` to the model, so it now runs in the background. A
    /// later mark replaces an earlier one. A missing or ended command is
    /// left alone.
    pub fn markSteeringDetached(
        self: *Runtime,
        execution_id: []const u8,
        turn_id: u64,
    ) void {
        const entry = self.acquireEntry(execution_id) orelse return;
        defer self.releaseEntry(entry);
        const zio = io_mod.getIo();
        entry.mutex.lockUncancelable(zio);
        defer entry.mutex.unlock(zio);
        if (entry.isTerminal()) return;
        entry.steering_detached_turn_id = turn_id;
    }

    /// Marks a running, non-monitor command started in `turn_id` that returned
    /// running after waiting on a nonzero `yield_time_ms`. Recorded once;
    /// ended, missing, already-marked, and monitor entries are left alone.
    pub fn markTimeoutYielded(
        self: *Runtime,
        execution_id: []const u8,
        turn_id: u64,
    ) void {
        const entry = self.acquireEntry(execution_id) orelse return;
        defer self.releaseEntry(entry);
        const zio = io_mod.getIo();
        entry.mutex.lockUncancelable(zio);
        defer entry.mutex.unlock(zio);
        if (entry.isTerminal()) return;
        if (comptime experiment_build.included and !host_target.is_wasm) {
            if (entry.capture != null or entry.monitor_result != null) return;
        }
        if (entry.timeout_yielded_turn_id == null) {
            entry.timeout_yielded_turn_id = turn_id;
        }
    }

    /// The ids of the commands steering detached in turn `turn_id` that
    /// still run, for an explicit cancel of that turn to stop. When
    /// `include_timeout_yielded` is true, also takes running commands marked
    /// by `markTimeoutYielded` for `turn_id`. Each entry is returned at most
    /// once and each taken mark is cleared. Commands the model left in the
    /// background itself, and those of other turns, are not returned.
    /// The caller owns the slice and each id.
    pub fn takeDetached(
        self: *Runtime,
        alloc: Allocator,
        turn_id: u64,
        include_timeout_yielded: bool,
    ) Allocator.Error![][]u8 {
        const zio = io_mod.getIo();
        self.mutex.lockUncancelable(zio);
        defer self.mutex.unlock(zio);
        var result: std.ArrayList([]u8) = .empty;
        errdefer {
            for (result.items) |id| alloc.free(id);
            result.deinit(alloc);
        }
        for (self.entries) |candidate| {
            const entry = candidate orelse continue;
            entry.mutex.lockUncancelable(zio);
            defer entry.mutex.unlock(zio);
            const match_steer = if (entry.steering_detached_turn_id) |m| m == turn_id else false;
            const match_timeout = if (entry.timeout_yielded_turn_id) |m| m == turn_id else false;
            if (entry.isTerminal()) {
                if (match_steer) entry.steering_detached_turn_id = null;
                if (match_timeout) entry.timeout_yielded_turn_id = null;
                continue;
            }
            const take_timeout = include_timeout_yielded and match_timeout;
            if (!match_steer and !take_timeout) continue;
            try result.ensureUnusedCapacity(alloc, 1);
            result.appendAssumeCapacity(try alloc.dupe(u8, entry.execution_id));
            if (match_steer) entry.steering_detached_turn_id = null;
            if (take_timeout) entry.timeout_yielded_turn_id = null;
        }
        return result.toOwnedSlice(alloc);
    }

    pub fn commitDelivery(
        self: *Runtime,
        execution_id: []const u8,
        reservation_id: u64,
    ) !void {
        const entry = self.acquireEntry(execution_id) orelse return error.ExecutionNotFound;
        defer self.releaseEntry(entry);
        return self.commitEntryDelivery(entry, reservation_id);
    }

    fn commitEntryDelivery(
        self: *Runtime,
        entry: *Entry,
        reservation_id: u64,
    ) !void {
        const zio = io_mod.getIo();
        entry.mutex.lockUncancelable(zio);
        const reservation = entry.delivery.reservation orelse {
            entry.mutex.unlock(zio);
            return error.UnknownReservation;
        };
        const next = entry.delivery.commit(reservation_id) catch |err| {
            entry.mutex.unlock(zio);
            return err;
        };
        entry.removeDeliveredOutput(reservation.range.end - reservation.range.start) catch |err| {
            entry.mutex.unlock(zio);
            return err;
        };
        entry.delivery = next;
        entry.output_truncated = entry.output_dropped != 0;
        const terminal = entry.isTerminal();
        const should_remove = terminal and !entry.published_running;
        if (terminal and entry.published_running) self.clearAuthorityLocked(entry);
        entry.mutex.unlock(zio);
        if (should_remove) self.markDelete(entry);
    }

    pub fn cancelDelivery(
        self: *Runtime,
        execution_id: []const u8,
        reservation_id: u64,
    ) !void {
        const entry = self.acquireEntry(execution_id) orelse return error.ExecutionNotFound;
        defer self.releaseEntry(entry);
        return self.cancelEntryDelivery(entry, reservation_id);
    }

    fn cancelEntryDelivery(
        self: *Runtime,
        entry: *Entry,
        reservation_id: u64,
    ) !void {
        const zio = io_mod.getIo();
        entry.mutex.lockUncancelable(zio);
        entry.delivery = entry.delivery.cancel(reservation_id) catch |err| {
            entry.mutex.unlock(zio);
            return err;
        };
        const should_remove = entry.isTerminal() and !entry.published_running;
        entry.mutex.unlock(zio);
        if (should_remove) self.markDelete(entry);
    }

    pub fn commitReservation(
        self: *Runtime,
        reservation_id: u64,
    ) !void {
        const entry = self.acquireEntryForReservation(reservation_id) orelse
            return error.UnknownReservation;
        defer self.releaseEntry(entry);
        return self.commitEntryDelivery(entry, reservation_id);
    }

    pub fn cancelReservation(
        self: *Runtime,
        reservation_id: u64,
    ) !void {
        const entry = self.acquireEntryForReservation(reservation_id) orelse
            return error.UnknownReservation;
        defer self.releaseEntry(entry);
        return self.cancelEntryDelivery(entry, reservation_id);
    }

    /// Stops this runtime's commands and lets its background tasks finish,
    /// as an agent or instance close needs: the close does not end tty
    /// commands, so the stops of steered ones must run to their end.
    pub fn shutdown(self: *Runtime) void {
        self.stopAllAndJoin(.cooperative);
    }

    /// Process exit: force-kill every live command's process group instead of
    /// granting the cooperative termination grace, then wait only for each
    /// worker thread to observe the kill so no command outlives fx. It also
    /// cancels the background tasks' terminal requests, since the caller
    /// closes every terminal next.
    pub fn terminateForProcessExit(self: *Runtime) void {
        self.stopAllAndJoin(.force);
    }

    const StopMode = enum { cooperative, force };

    /// Runs `function` with `args` as a task of this runtime's background
    /// group, on a thread of its own. Shutdown awaits the task, so the
    /// runtime outlives it. Fails with `error.RuntimeStopping` once shutdown
    /// began, and with `error.ConcurrencyUnavailable` when no thread can
    /// take the task; then it never runs.
    pub fn startBackground(
        self: *Runtime,
        function: anytype,
        args: std.meta.ArgsTuple(@TypeOf(function)),
    ) error{ RuntimeStopping, ConcurrencyUnavailable }!void {
        const zio = io_mod.getIo();
        // Held while the task starts, so shutdown never awaits the group
        // while a task joins it.
        self.mutex.lockUncancelable(zio);
        defer self.mutex.unlock(zio);
        if (self.shutting_down) return error.RuntimeStopping;
        return self.background.concurrent(zio, function, args);
    }

    /// The flag background tasks pass as the cancel flag of their terminal
    /// requests. It is set once process exit begins.
    pub fn backgroundCancelFlag(self: *Runtime) *std.atomic.Value(bool) {
        return &self.background_cancel;
    }

    /// Whether process exit began, so a background task must start no new
    /// work.
    pub fn backgroundCancelled(self: *const Runtime) bool {
        return self.background_cancel.load(.acquire);
    }

    /// Whether any captured background shell or registered TTY command is
    /// still starting, running, or stopping on this runtime.
    pub fn hasRunningExecution(self: *Runtime) bool {
        const zio = io_mod.getIo();
        self.mutex.lockUncancelable(zio);
        defer self.mutex.unlock(zio);
        if (self.pending_admissions > 0) return true;
        for (self.entries) |candidate| {
            const entry = candidate orelse continue;
            entry.mutex.lockUncancelable(zio);
            const running = !entry.isTerminal();
            entry.mutex.unlock(zio);
            if (running) return true;
        }
        return false;
    }

    fn stopAllAndJoin(self: *Runtime, mode: StopMode) void {
        const zio = io_mod.getIo();
        self.mutex.lockUncancelable(zio);
        if (self.shutting_down) {
            self.mutex.unlock(zio);
            return;
        }
        self.shutting_down = true;
        // No background task starts after this. A cooperative shutdown, as
        // an agent or instance close does, lets the running tasks finish:
        // the close does not end tty commands, and the app closes terminals
        // only when it exits, so a stop cut short would leave its command
        // running. Only process exit, which closes every terminal next,
        // cancels the tasks' terminal requests, and they log the stops they
        // drop.
        if (mode == .force) self.background_cancel.store(true, .release);
        var live: [contract.max_live_entries]*Entry = undefined;
        var live_len: usize = 0;
        for (self.entries) |candidate| {
            const entry = candidate orelse continue;
            entry.mutex.lockUncancelable(zio);
            if (!entry.isTerminal()) {
                if (mode == .force) entry.force_cancel.store(true, .seq_cst);
                entry.cancel.store(true, .seq_cst);
                entry.start_gate.set(zio);
                // A hold of its own, as `acquireEntry` takes, so the entry outlives the join below: the call that
                // ran the command can commit its last delivery and release it meanwhile, and the last release of
                // an entry marked for deletion frees it (`releaseEntry`).
                entry.active_operations += 1;
                live[live_len] = entry;
                live_len += 1;
            }
            entry.mutex.unlock(zio);
        }
        self.mutex.unlock(zio);
        // Read once: the same token decides the listed wait and the await.
        // `Group.await` would read it again, and a group that drained since
        // would return without the wait the listed site counts on.
        const background = self.background.token.load(.acquire);
        // Only a stop that has something to wait for is the listed wait.
        const known: ?input_loop_guard.KnownWaitScope = if (live_len > 0 or background != null)
            input_loop_guard.beginKnownWait(.command_threads_stop, &.{ .group_await, .thread_join })
        else
            null;
        defer if (known) |scope| scope.end();
        if (builtin.is_test) {
            if (test_stop_window_hook) |hook| hook.run(hook.context);
        }
        // After the commands are told to end, so a background stop that
        // waits on one returns soon, and before the joins and the caller's
        // teardown, which the tasks still use. A group that drained since
        // the read returns at once.
        if (background) |token| zio.vtable.groupAwait(zio.userdata, &self.background, token) catch |err| debug_trace.logf(
            "shell",
            "background command work awaited at shutdown err={t}",
            .{err},
        );
        if (live_len > 0) input_loop_guard.noteBlockingWork(.thread_join);
        for (live[0..live_len]) |entry| {
            self.joinEntry(entry);
            self.releaseEntry(entry);
        }
    }

    const AdmissionResult = struct {
        entry: *Entry,
        created: bool,
    };

    /// Caller owns one `active_operations` hold on `entry` and releases it via `releaseEntry`.
    fn admitCaptured(self: *Runtime, input: StartCapturedInput) !AdmissionResult {
        const trace_on = debug_trace.isScopeEnabled(trace_scope);
        var admitted: ?struct { created: bool, active_operations: usize, pending_delete: bool } = null;
        defer if (trace_on) if (admitted) |info| {
            const id = input.execution_id[0..@min(input.execution_id.len, TraceId.max_len)];
            debug_trace.logf(
                trace_scope,
                "event=execution.entry.admitted v=1 id={s} created={} active_operations={d} pending_delete={}",
                .{ id, info.created, info.active_operations, info.pending_delete },
            );
        };
        const zio = io_mod.getIo();
        self.mutex.lockUncancelable(zio);
        defer self.mutex.unlock(zio);
        if (self.shutting_down) return error.RuntimeStopping;
        if (self.findEntryLocked(input.execution_id)) |existing| {
            if (!existing.matchesCapturedInput(input)) {
                return error.ExecutionIdentityConflict;
            }
            existing.active_operations += 1;
            admitted = .{
                .created = false,
                .active_operations = existing.active_operations,
                .pending_delete = existing.pending_delete,
            };
            return .{ .entry = existing, .created = false };
        }
        const live_count = self.liveCountLocked() + self.pending_admissions;
        if (contract.decideAdmission(live_count) == .capacity_exhausted) {
            return error.ExecutionCapacityExceeded;
        }
        self.evictOldestTombstoneLocked();
        const slot = self.emptySlotLocked() orelse return error.ExecutionCapacityExceeded;
        const entry = try Entry.init(self, input);
        self.entries[slot] = entry;
        if (comptime builtin.single_threaded) {
            self.entries[slot] = null;
            entry.deinit();
            return error.ManagedExecutionUnavailable;
        } else {
            entry.thread = std.Thread.spawn(.{}, Entry.workerMain, .{entry}) catch |err| {
                self.entries[slot] = null;
                entry.deinit();
                return err;
            };
        }
        entry.active_operations = 1;
        const next = contract.transition(entry.state, entry.barrier, .child_started);
        entry.state = next.state;
        entry.barrier = next.barrier;
        admitted = .{
            .created = true,
            .active_operations = entry.active_operations,
            .pending_delete = entry.pending_delete,
        };
        return .{ .entry = entry, .created = true };
    }

    fn prepareSnapshot(
        self: *Runtime,
        alloc: Allocator,
        execution_id: []const u8,
    ) !PreparedSnapshot {
        return self.prepareSnapshotById(alloc, execution_id, null);
    }

    fn prepareSnapshotById(
        self: *Runtime,
        alloc: Allocator,
        execution_id: []const u8,
        wait_crossed: ?bool,
    ) !PreparedSnapshot {
        const entry = self.acquireEntry(execution_id) orelse return error.ExecutionNotFound;
        defer self.releaseEntry(entry);
        return self.prepareSnapshotForEntryWithCrossing(alloc, entry, wait_crossed);
    }

    fn prepareSnapshotForEntry(
        self: *Runtime,
        alloc: Allocator,
        entry: *Entry,
    ) !PreparedSnapshot {
        return self.prepareSnapshotForEntryWithCrossing(alloc, entry, null);
    }

    fn prepareSnapshotForEntryWithCrossing(
        self: *Runtime,
        alloc: Allocator,
        entry: *Entry,
        wait_crossed: ?bool,
    ) !PreparedSnapshot {
        const reservation_id = self.nextReservationId();
        const zio = io_mod.getIo();
        entry.mutex.lockUncancelable(zio);
        defer entry.mutex.unlock(zio);
        entry.delivery = try entry.delivery.prepare(
            reservation_id,
            entry.delivery.committed + entry.pendingOutputBytes(),
        );
        errdefer entry.delivery = entry.delivery.cancel(reservation_id) catch entry.delivery;
        const metadata = if (entry.result) |result|
            result.command_result orelse return error.InvalidCommandResult
        else
            null;
        const execution_id = try alloc.dupe(u8, entry.execution_id);
        errdefer alloc.free(execution_id);
        const command = try alloc.dupe(u8, entry.command);
        errdefer alloc.free(command);
        const cwd = try alloc.dupe(u8, entry.cwd);
        errdefer alloc.free(cwd);
        const output_delta = try entry.outputDeltaAlloc(alloc);
        errdefer alloc.free(output_delta.bytes);
        const output_file = if (entry.output_handle) |handle|
            try alloc.dupe(u8, handle)
        else
            null;
        errdefer if (output_file) |value| alloc.free(value);
        const error_name = if (entry.error_name) |name|
            try alloc.dupe(u8, name)
        else
            null;
        errdefer if (error_name) |name| alloc.free(name);
        var monitor_result = entry.monitor_result;
        if (monitor_result) |*result| {
            if (result.matched) |line| result.matched = try alloc.dupe(u8, line);
        }
        // Only a running captured command reports its time: a terminal
        // session waits for input by design.
        const times = if (entry.backend() == .captured)
            quiet_notice.timesFor(
                !entry.isTerminal(),
                io_mod.awakeMilliTimestamp(),
                entry.started_ms,
                entry.last_output_ms,
                quietLimitMs(),
            )
        else
            null;
        const notice = if (times) |value| value.notice else false;
        const quiet_activity: quiet_notice.Activity = if (notice)
            entry.sampleQuietActivityLocked(entry.last_output_ms)
        else
            .{};
        const resolved_crossed = if (wait_crossed) |crossed|
            entry.resolveQuietCrossingLocked(crossed, notice, quiet_activity)
        else
            false;
        return .{
            .reservation_id = reservation_id,
            .snapshot = .{
                .execution_id = execution_id,
                .command = command,
                .cwd = cwd,
                .retained = entry.published_running or !entry.isTerminal(),
                .state = entry.statusSnapshot(),
                .backend = entry.backend(),
                .persistence = entry.persistence(),
                .output_delta = output_delta.bytes,
                .output_gap = output_delta.gap,
                .monitor_result = monitor_result,
                .output_truncated = entry.output_truncated,
                .output_incomplete = entry.output_incomplete or
                    if (metadata) |value| value.output_incomplete else false,
                .prior_output_truncated = entry.ever_output_truncated,
                .duration_ms = if (metadata) |value| value.duration_ms else null,
                .output_file = output_file,
                .output_framed_bytes = entry.output_framed_bytes,
                .stdout_bytes = if (metadata) |value|
                    value.stdout_bytes
                else
                    entry.stdout_bytes,
                .stderr_bytes = if (metadata) |value|
                    value.stderr_bytes
                else
                    entry.stderr_bytes,
                .error_name = error_name,
                .running_ms = if (times) |value| value.running_ms else null,
                .quiet_ms = if (times) |value| value.quiet_ms else null,
                .quiet_notice = notice,
                .quiet_activity = quiet_activity,
                .quiet_crossed = resolved_crossed,
            },
        };
    }

    fn updateTtyEntry(
        self: *Runtime,
        alloc: Allocator,
        entry: *Entry,
        input: TtyUpdate,
    ) !PreparedSnapshot {
        const zio = io_mod.getIo();
        entry.mutex.lockUncancelable(zio);
        if (entry.backend() != .tty or entry.backend_state == .tombstone) {
            entry.mutex.unlock(zio);
            return error.InvalidBackend;
        }
        applyTtyUpdateLocked(entry, input) catch |err| {
            entry.mutex.unlock(zio);
            return err;
        };
        entry.mutex.unlock(zio);
        return self.prepareSnapshotForEntry(alloc, entry);
    }

    fn nextReservationId(self: *Runtime) u64 {
        const zio = io_mod.getIo();
        self.mutex.lockUncancelable(zio);
        defer self.mutex.unlock(zio);
        const result = self.next_reservation_id;
        self.next_reservation_id +%= 1;
        if (self.next_reservation_id == 0) self.next_reservation_id = 1;
        return result;
    }

    fn clearActiveWaiter(
        _: *Runtime,
        entry: *Entry,
        waiter_id: u64,
    ) void {
        const zio = io_mod.getIo();
        entry.mutex.lockUncancelable(zio);
        if (entry.active_waiter == waiter_id) entry.active_waiter = null;
        if (entry.preempted_waiter == waiter_id) entry.preempted_waiter = null;
        entry.mutex.unlock(zio);
    }

    pub fn cancelUnpublished(self: *Runtime, execution_id: []const u8) void {
        const entry = self.acquireEntry(execution_id) orelse return;
        entry.cancel.store(true, .seq_cst);
        entry.start_gate.set(io_mod.getIo());
        self.joinEntry(entry);
        self.markDelete(entry);
        self.releaseEntry(entry);
    }

    fn acquireEntry(self: *Runtime, execution_id: []const u8) ?*Entry {
        const zio = io_mod.getIo();
        self.mutex.lockUncancelable(zio);
        defer self.mutex.unlock(zio);
        const entry = self.findEntryLocked(execution_id) orelse return null;
        entry.active_operations += 1;
        return entry;
    }

    fn acquireEntryForReservation(
        self: *Runtime,
        reservation_id: u64,
    ) ?*Entry {
        const zio = io_mod.getIo();
        self.mutex.lockUncancelable(zio);
        defer self.mutex.unlock(zio);
        for (self.entries) |candidate| {
            const entry = candidate orelse continue;
            entry.mutex.lockUncancelable(zio);
            const matches = if (entry.delivery.reservation) |reservation|
                reservation.waiter_id == reservation_id
            else
                false;
            entry.mutex.unlock(zio);
            if (matches) {
                entry.active_operations += 1;
                return entry;
            }
        }
        return null;
    }

    fn releaseEntry(self: *Runtime, entry: *Entry) void {
        const trace_on = debug_trace.isScopeEnabled(trace_scope);
        const zio = io_mod.getIo();
        self.mutex.lockUncancelable(zio);
        std.debug.assert(entry.active_operations > 0);
        entry.active_operations -= 1;
        const destroy = entry.active_operations == 0 and entry.pending_delete;
        if (destroy) self.removeEntryLocked(entry);
        const active_operations = entry.active_operations;
        const pending_delete = entry.pending_delete;
        const trace_id = TraceId.capture(trace_on, entry.execution_id);
        self.mutex.unlock(zio);
        if (trace_id) |captured| {
            debug_trace.logf(
                trace_scope,
                "event=execution.entry.released v=1 id={s} active_operations={d} pending_delete={} destroy={}",
                .{ captured.slice(), active_operations, pending_delete, destroy },
            );
        }
        if (destroy) {
            self.joinEntry(entry);
            entry.deinit();
            if (trace_id) |captured| {
                debug_trace.logf(trace_scope, "event=execution.entry.destroyed v=1 id={s}", .{captured.slice()});
            }
        }
    }

    fn markDelete(self: *Runtime, entry: *Entry) void {
        const trace_on = debug_trace.isScopeEnabled(trace_scope);
        const zio = io_mod.getIo();
        self.mutex.lockUncancelable(zio);
        entry.pending_delete = true;
        const trace_id = TraceId.capture(trace_on, entry.execution_id);
        const active_operations = entry.active_operations;
        self.mutex.unlock(zio);
        if (trace_id) |captured| {
            debug_trace.logf(
                trace_scope,
                "event=execution.entry.delete_marked v=1 id={s} active_operations={d}",
                .{ captured.slice(), active_operations },
            );
        }
    }

    fn clearAuthorityLocked(self: *Runtime, entry: *Entry) void {
        if (entry.backend_state == .tombstone) return;
        self.joinEntry(entry);
        switch (entry.backend_state) {
            .captured => |*captured| captured.route.deinit(entry.arena.allocator()),
            .tty => {},
            .tombstone => unreachable,
        }
        if (entry.replay_capture) |capture| {
            capture.releaseRetained(entry.arena.allocator());
            entry.replay_capture = null;
        }
        deinitReplayCapability(self, entry.replay_capability);
        entry.replay_capability = null;
        entry.backend_state = .tombstone;
        entry.tombstone_sequence.store(
            self.next_tombstone_sequence.fetchAdd(1, .seq_cst),
            .seq_cst,
        );
    }

    /// Joins the entry's worker thread exactly once. A cancelled foreground
    /// wait and runtime shutdown can both reach this concurrently; the second
    /// caller blocks until the first join finishes, so every caller returns
    /// only after the thread has exited.
    fn joinEntry(_: *Runtime, entry: *Entry) void {
        const zio = io_mod.getIo();
        entry.join_mutex.lockUncancelable(zio);
        defer entry.join_mutex.unlock(zio);
        if (entry.thread) |thread| {
            if (builtin.is_test) {
                if (test_join_entered) |entered| entered.set(zio);
            }
            thread.join();
            entry.thread = null;
        }
    }

    fn findEntryLocked(self: *Runtime, execution_id: []const u8) ?*Entry {
        for (self.entries) |candidate| {
            const entry = candidate orelse continue;
            if (std.mem.eql(u8, entry.execution_id, execution_id)) return entry;
        }
        return null;
    }

    fn liveCountLocked(self: *Runtime) usize {
        var count: usize = 0;
        const zio = io_mod.getIo();
        for (self.entries) |candidate| {
            const entry = candidate orelse continue;
            entry.mutex.lockUncancelable(zio);
            if (entry.backend_state != .tombstone) count += 1;
            entry.mutex.unlock(zio);
        }
        return count;
    }

    fn emptySlotLocked(self: *Runtime) ?usize {
        for (self.entries, 0..) |entry, index| {
            if (entry == null) return index;
        }
        return null;
    }

    fn evictOldestTombstoneLocked(self: *Runtime) void {
        var tombstone_count: usize = 0;
        var oldest: ?*Entry = null;
        for (self.entries) |candidate| {
            const entry = candidate orelse continue;
            if (entry.backend_state != .tombstone) continue;
            tombstone_count += 1;
            if (entry.active_operations != 0) continue;
            if (oldest == null or
                entry.tombstone_sequence.load(.seq_cst) <
                    oldest.?.tombstone_sequence.load(.seq_cst))
            {
                oldest = entry;
            }
        }
        if (tombstone_count < contract.max_tombstones) return;
        const entry = oldest orelse return;
        self.removeEntryLocked(entry);
        entry.deinit();
    }

    fn removeEntryLocked(self: *Runtime, entry: *Entry) void {
        for (&self.entries) |*slot| {
            if (slot.* != entry) continue;
            slot.* = null;
            return;
        }
        unreachable;
    }
};

fn applyTtyUpdateLocked(entry: *Entry, input: TtyUpdate) !void {
    const tty = switch (entry.backend_state) {
        .tty => |*value| value,
        .captured, .tombstone => return error.InvalidBackend,
    };
    if (input.next_cursor) |cursor| {
        try cursor.validate();
        if (cursor.segment < tty.cursor.segment or
            (cursor.segment == tty.cursor.segment and
                cursor.offset < tty.cursor.offset))
        {
            return error.InvalidTtyCursor;
        }
        tty.cursor = cursor;
    }
    if (!entry.state.isTerminal()) {
        entry.state = contractStateFromSnapshot(input.state);
    }
    entry.published_running = entry.published_running or input.published_running;
    const replay_output = input.replay_output orelse input.output;
    if (replay_output.len != 0) {
        entry.stdout_bytes +|= replay_output.len;
        if (entry.replay_capture) |capture| {
            capture.appendAccepted(
                entry.arena.allocator(),
                .stdout,
                replay_output,
            );
        }
    }
    try entry.appendBoundedOutput(input.output);
    entry.output_truncated, entry.ever_output_truncated = .{ entry.output_truncated or input.output_truncated or input.output_incomplete, entry.ever_output_truncated or input.output_truncated or input.output_incomplete };
    entry.output_incomplete = entry.output_incomplete or input.output_incomplete;
    if (input.error_name) |error_name| {
        entry.error_name = try entry.arena.allocator().dupe(u8, error_name);
    }
    if (entry.isTerminal()) entry.finalizeReplayLocked();
}

/// `text` without the UTF-8 sequence its end cuts short, if it ends in one.
fn withoutCutSequence(text: []const u8) []const u8 {
    var start = text.len;
    while (start > 0 and text.len - start < 4) {
        start -= 1;
        if (text[start] & 0b1100_0000 == 0b1000_0000) continue;
        const sequence_len = std.unicode.utf8ByteSequenceLength(text[start]) catch return text;
        return if (text.len - start < sequence_len) text[0..start] else text;
    }
    return text;
}

fn optionalStringEql(left: ?[]const u8, right: ?[]const u8) bool {
    if ((left == null) != (right == null)) return false;
    if (left) |value| return std.mem.eql(u8, value, right.?);
    return true;
}

fn duplicateReplayCapability(
    runtime: *Runtime,
    source: ?*const session_child_store.SessionChildCapability,
) !?*session_child_store.SessionChildCapability {
    const value = source orelse return null;
    const owned = try runtime.alloc.create(
        session_child_store.SessionChildCapability,
    );
    errdefer runtime.alloc.destroy(owned);
    owned.* = try value.duplicate(runtime.alloc);
    return owned;
}

fn deinitReplayCapability(
    runtime: *Runtime,
    capability: ?*session_child_store.SessionChildCapability,
) void {
    const value = capability orelse return;
    value.deinit();
    runtime.alloc.destroy(value);
}

fn dupeEnvironment(
    alloc: Allocator,
    environment: command_environment.Environment,
) !command_environment.Environment {
    return switch (environment) {
        .legacy => .legacy,
        .workspace_clean => .workspace_clean,
        .clean => |path| .{ .clean = try alloc.dupe(u8, path) },
        .user => |path| .{ .user = try alloc.dupe(u8, path) },
    };
}

/// The fingerprint that an admitted command authority approved.
pub fn admittedFingerprint(
    authority: command_admission.CommandExecutionAuthority,
) command_admission.AdmissionFingerprint {
    return switch (authority) {
        .direct_only => |fingerprint| fingerprint,
        .shell_allowed => |shell| shell.fingerprint,
    };
}

/// The context an entry runs with. A placed command keeps the placement that
/// admission approved, and its launch is copied into `owned`, because the entry
/// outlives the request that admitted it. A placed command without a launch
/// keeps its placement, so the router refuses it instead of running it here.
fn entryCommandContext(
    owned: Allocator,
    input: StartCapturedInput,
    command: []const u8,
    cwd: []const u8,
    environment: command_environment.Environment,
) !command_admission.CommandContext {
    var command_ctx: command_admission.CommandContext = .{
        .command = command,
        .resolved_cwd = cwd,
        .target_os = builtin.target.os.tag,
        .environment = environment,
    };
    command_ctx.timeout_ms = input.timeout_ms;
    const approved = admittedFingerprint(input.authority);
    command_ctx.monitor_kind = approved.monitor_kind;
    if (approved.monitor_every) |every| {
        command_ctx.monitor_every = try owned.dupe(u8, every);
    }
    if (approved.placement == .local) return command_ctx;
    command_ctx.placement = approved.placement;
    if (approved.placement_profile) |name| {
        command_ctx.placement_profile = try owned.dupe(u8, name);
    }
    if (comptime experiment_build.included and !host_target.is_wasm) {
        if (input.sandbox) |source| command_ctx.sandbox = try dupeLaunch(owned, source);
    }
    return command_ctx;
}

fn dupeLaunch(alloc: Allocator, source: *const sandbox_launch.Launch) !*const sandbox_launch.Launch {
    const copy = try alloc.create(sandbox_launch.Launch);
    copy.* = try sandbox_launch.duplicateLaunch(source, alloc);
    return copy;
}

fn statusFromResult(
    execution_id: []const u8,
    result: command_contract.RunCommandResult,
) command_contract.CommandStatus {
    const command = result.command_result orelse {
        debug_trace.logf(
            "core",
            "managed execution termination indeterminate boundary=missing_command_result execution_id={s}",
            .{execution_id},
        );
        return .indeterminate;
    };
    if (command.termination_indeterminate) {
        debug_trace.logf(
            "core",
            "managed execution termination indeterminate boundary=command_result execution_id={s}",
            .{execution_id},
        );
        return .indeterminate;
    }
    if (command.exit_code) |code| return .{ .exit_code = code };
    if (command.signal) |signal| return .{ .signal = signal };
    return .finished;
}

/// The state a worker error ends the entry in, from the state it was in.
/// `CancelledBeforeExecution` comes only before anything ran: before the script
/// reaches a shell, or before a direct command's first stage starts. So when a
/// requested stop (`.stopping`) caused it, the command surely ended.
/// A plain `Cancelled` can come after the command started, so its end is
/// unknown.
fn state_for_worker_error(err: anyerror, current: contract.State) contract.State {
    if (err == error.TimeoutExpired) return .{ .stopped = null };
    if (err == error.CancelledBeforeExecution and current == .stopping) return .{ .stopped = null };
    return .lost;
}

test "worker errors do not turn ambiguous cancellation into success" {
    try std.testing.expectEqual(
        contract.State.lost,
        state_for_worker_error(error.Cancelled, .stopping),
    );
    try std.testing.expectEqual(
        contract.State{ .stopped = null },
        state_for_worker_error(error.TimeoutExpired, .running),
    );
    try std.testing.expectEqual(
        contract.State.lost,
        state_for_worker_error(error.Unexpected, .stopping),
    );
    try std.testing.expectEqual(
        contract.State{ .stopped = null },
        state_for_worker_error(error.CancelledBeforeExecution, .stopping),
    );
    try std.testing.expectEqual(
        contract.State.lost,
        state_for_worker_error(error.CancelledBeforeExecution, .running),
    );
}

const gated_execution_id = "cancel-before-start";

/// The route a gated test command takes, and a command that takes it.
const GatedRoute = enum {
    shell,
    direct,

    fn command(route: GatedRoute) []const u8 {
        return switch (route) {
            // `trap` keeps it on the shell route, as in
            // `tests/e2e/tui-terminal-tool.test.ts` "force stop settles a
            // stubborn captured command and permits later work".
            .shell => "trap '' TERM; printf ran",
            // A bare `printf` takes the direct read-only route
            // (`src/core/permissions/direct_command.zig`).
            .direct => "printf ran",
        };
    }
};

/// Admits the command for `route`, published as a zero-yield run is, whose
/// worker waits at the closed start gate, in front of its first cancel point,
/// until the test opens the gate: the order a slow supervisor start gives on
/// macOS. Caller releases the returned entry via `runtime.releaseEntry`.
fn admitBehindClosedGate(runtime: *Runtime, route: GatedRoute) !*Entry {
    var input = StartCapturedInput{
        .execution_id = gated_execution_id,
        .command = route.command(),
        .cwd = "/tmp",
        .environment = .legacy,
        .authority = undefined,
        .max_output_bytes = 4096,
        .timeout_ms = state_wait_ms,
        .command_artifact_dir = null,
        .yield_time_ms = 0,
    };
    input.authority = testAuthority(input);
    const entry = (try runtime.admitCaptured(input)).entry;
    errdefer runtime.releaseEntry(entry);
    const zio = io_mod.getIo();
    entry.mutex.lockUncancelable(zio);
    entry.published_running = true;
    entry.mutex.unlock(zio);
    try std.testing.expectEqual(
        route == .direct,
        entry.backend_state.captured.route == .direct_read_only,
    );
    return entry;
}

fn expectStopBeforeStartReportsStopped(route: GatedRoute, mode: Runtime.StopMode) !void {
    const alloc = std.testing.allocator;
    var runtime = Runtime.init(alloc);
    defer runtime.deinit();
    const entry = try admitBehindClosedGate(&runtime, route);
    defer runtime.releaseEntry(entry);

    // A zero settle ceiling requests the stop and returns at once, while the
    // worker still waits at the gate. That unsettled answer is not under test.
    var requested = try runtime.stop_with_ceiling(alloc, gated_execution_id, mode == .force, 0);
    defer requested.deinit(alloc);
    try runtime.commitDelivery(requested.snapshot.execution_id, requested.reservation_id);
    entry.start_gate.set(io_mod.getIo());
    var settled = try runtime.wait(alloc, gated_execution_id, state_wait_ms, null);
    defer settled.deinit(alloc);
    try runtime.commitDelivery(settled.snapshot.execution_id, settled.reservation_id);

    try std.testing.expectEqualStrings("CancelledBeforeExecution", settled.snapshot.error_name.?);
    try std.testing.expectEqual(SnapshotState{ .stopped = null }, settled.snapshot.state);
    try std.testing.expectEqual(@as(usize, 0), settled.snapshot.output_delta.len);
}

test "a force stop that lands before its command starts reports it stopped" {
    if (comptime builtin.target.os.tag == .wasi) return;
    try expectStopBeforeStartReportsStopped(.shell, .force);
}

test "a cooperative stop that lands before its command starts reports it stopped" {
    if (comptime builtin.target.os.tag == .wasi) return;
    try expectStopBeforeStartReportsStopped(.shell, .cooperative);
}

test "a stop that lands before a direct command starts reports it stopped" {
    if (comptime builtin.target.os.tag == .wasi) return;
    try expectStopBeforeStartReportsStopped(.direct, .force);
}

test "a cooperative stop that lands before a direct command starts reports it stopped" {
    if (comptime builtin.target.os.tag == .wasi) return;
    try expectStopBeforeStartReportsStopped(.direct, .cooperative);
}

fn expectNoStopCancelBeforeStartLeavesLost(route: GatedRoute) !void {
    const alloc = std.testing.allocator;
    var runtime = Runtime.init(alloc);
    defer runtime.deinit();
    const entry = try admitBehindClosedGate(&runtime, route);
    defer runtime.releaseEntry(entry);

    // Shutdown sets `cancel` with no stop request, then opens the gate and
    // joins the worker.
    runtime.shutdown();
    var settled = try runtime.prepareSnapshot(alloc, gated_execution_id);
    defer settled.deinit(alloc);
    try runtime.commitDelivery(settled.snapshot.execution_id, settled.reservation_id);

    try std.testing.expectEqualStrings("CancelledBeforeExecution", settled.snapshot.error_name.?);
    try std.testing.expectEqual(SnapshotState.lost, settled.snapshot.state);
}

test "a cancel with no stop before its command starts leaves it lost" {
    if (comptime builtin.target.os.tag == .wasi) return;
    try expectNoStopCancelBeforeStartLeavesLost(.shell);
}

test "a cancel with no stop before a direct command starts leaves it lost" {
    if (comptime builtin.target.os.tag == .wasi) return;
    try expectNoStopCancelBeforeStartLeavesLost(.direct);
}

fn stop_wait_expired(started_ms: i64, now_ms: i64, settle_timeout_ms: i64) bool {
    return now_ms >= started_ms and
        now_ms - started_ms >= settle_timeout_ms;
}

test "stop wait expires only at its deterministic bound" {
    try std.testing.expect(!stop_wait_expired(1_000, 999, 100));
    try std.testing.expect(!stop_wait_expired(1_000, 1_099, 100));
    try std.testing.expect(stop_wait_expired(1_000, 1_100, 100));
}

fn contractStateFromSnapshot(state: SnapshotState) contract.State {
    return switch (state) {
        .running => .running,
        .completed => |status| .{ .completed = status },
        .stopped => |status| .{ .stopped = status },
        .lost => .lost,
    };
}

fn testAuthority(input: StartCapturedInput) command_admission.CommandExecutionAuthority {
    const ctx = command_admission.CommandContext{
        .command = input.command,
        .resolved_cwd = input.cwd,
        .target_os = builtin.target.os.tag,
        .environment = input.environment,
    };
    return .{ .shell_allowed = .{
        .fingerprint = .init(ctx),
        .source = .yolo,
    } };
}

test "captured managed execution yields one handle and delivers ordered output once" {
    if (comptime builtin.target.os.tag == .wasi) return;
    const alloc = testing_allocator.no_resize;
    var runtime = Runtime.init(alloc);
    defer runtime.deinit();
    var input = StartCapturedInput{
        .execution_id = "managed-yield",
        .command = "printf first; printf second",
        .cwd = "/tmp",
        .environment = .legacy,
        .authority = undefined,
        .max_output_bytes = 4096,
        .timeout_ms = state_wait_ms,
        .command_artifact_dir = null,
        .yield_time_ms = 0,
    };
    input.authority = testAuthority(input);
    var started = try runtime.startCaptured(alloc, input);
    defer started.deinit(alloc);
    try std.testing.expectEqual(SnapshotState.running, started.snapshot.state);
    try std.testing.expectEqual(@as(?[]u8, null), try runtime.captured_command_alloc(alloc, "missing"));
    var failing = std.testing.FailingAllocator.init(alloc, .{ .fail_index = 0 });
    try std.testing.expectError(error.OutOfMemory, runtime.captured_command_alloc(failing.allocator(), input.execution_id));
    const command = (try runtime.captured_command_alloc(alloc, input.execution_id)).?;
    defer alloc.free(command);
    try std.testing.expectEqualStrings(input.command, command);
    command[0] = 'P';
    try runtime.commitDelivery(started.snapshot.execution_id, started.reservation_id);

    var completed = try runtime.wait(alloc, input.execution_id, state_wait_ms, null);
    defer completed.deinit(alloc);
    try std.testing.expect(completed.snapshot.state != .running);
    const first_in_started = std.mem.find(u8, started.snapshot.output_delta, "first") != null;
    const first_in_completed = std.mem.find(u8, completed.snapshot.output_delta, "first") != null;
    const second_in_started = std.mem.find(u8, started.snapshot.output_delta, "second") != null;
    const second_in_completed = std.mem.find(u8, completed.snapshot.output_delta, "second") != null;
    try std.testing.expect(first_in_started != first_in_completed);
    try std.testing.expect(second_in_started != second_in_completed);
    try runtime.commitDelivery(completed.snapshot.execution_id, completed.reservation_id);

    var repeated = try runtime.wait(alloc, input.execution_id, 0, null);
    defer repeated.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 0), repeated.snapshot.output_delta.len);
    try runtime.commitDelivery(repeated.snapshot.execution_id, repeated.reservation_id);
    const retained_command = (try runtime.captured_command_alloc(alloc, input.execution_id)).?;
    defer alloc.free(retained_command);
    try std.testing.expectEqualStrings(input.command, retained_command);
    try std.testing.expect(runtime.isTombstone(input.execution_id));
}

test "process-exit termination joins a command a cancelled foreground wait is already joining" {
    if (comptime builtin.target.os.tag == .wasi or builtin.target.os.tag == .windows) return;
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(tmp_path);
    const trace_path = try std.Io.Dir.path.join(alloc, &.{ tmp_path, "trace.log" });
    defer alloc.free(trace_path);
    debug_trace.resetForTest();
    try debug_trace.configureForTestWithScopes(alloc, trace_path, "core");
    defer debug_trace.resetForTest();
    // Set when the cancelled foreground wait joins the worker. It goes only
    // after the runtime and every thread that joins are gone.
    var join_entered: std.Io.Event = .unset;
    test_join_entered = &join_entered;
    defer test_join_entered = null;
    var runtime = Runtime.init(alloc);
    defer runtime.deinit();
    // A cooperative stop grants the whole grace to a command that ignores
    // TERM, and process exit kills it at once. The grace is long, so on a
    // runner of any speed it runs out only when process exit grants it.
    const grace_ms: i64 = 60_000;
    test_termination_grace_ms = grace_ms;
    defer test_termination_grace_ms = null;

    const OutputSeen = struct {
        event: std.Io.Event = .unset,

        fn append(
            raw: *anyopaque,
            _: ?types.ToolLifecycleId,
            _: command_contract.CommandOutputStream,
            _: []const u8,
        ) !void {
            const seen: *@This() = @ptrCast(@alignCast(raw));
            seen.event.set(io_mod.getIo());
        }
    };
    var output_seen: OutputSeen = .{};
    var cancel = std.atomic.Value(bool).init(false);
    var input = StartCapturedInput{
        .execution_id = "exit-while-cancelling",
        // Ignoring TERM keeps the cancelled foreground wait inside its join
        // for the whole cooperative termination grace. The command prints
        // once its trap is set.
        .command = "trap '' TERM; printf 'ready\\n'; while :; do sleep 1; done",
        .cwd = "/tmp",
        .environment = .legacy,
        .authority = undefined,
        .max_output_bytes = 4096,
        .timeout_ms = 2 * grace_ms,
        .command_artifact_dir = null,
        .yield_time_ms = 2 * grace_ms,
        .cancel_flag = &cancel,
        .output_chunk_ctx = &output_seen,
        .on_output_chunk = OutputSeen.append,
    };
    input.authority = testAuthority(input);

    const Foreground = struct {
        fn run(rt: *Runtime, start_input: StartCapturedInput) void {
            var prepared = rt.startCaptured(std.testing.allocator, start_input) catch return;
            prepared.deinit(std.testing.allocator);
        }
    };
    const foreground = try std.Thread.spawn(.{}, Foreground.run, .{ &runtime, input });
    defer foreground.join();
    // A failed wait below still ends the command, so the join above returns.
    errdefer runtime.terminateForProcessExit();

    try output_seen.event.waitTimeout(io_mod.getIo(), .{ .duration = .{
        .raw = .fromMilliseconds(first_output_wait_ms),
        .clock = .awake,
    } });
    // Cancel the foreground wait so it parks in joinEntry behind the ignored
    // TERM. Process-exit termination then joins the same thread;
    // unserialized, glibc rejects the second pthread_join with EINVAL, and a
    // join that races the first one's completion reuses a released handle.
    cancel.store(true, .seq_cst);
    try join_entered.waitTimeout(io_mod.getIo(), .{ .duration = .{
        .raw = .fromMilliseconds(state_wait_ms),
        .clock = .awake,
    } });

    runtime.terminateForProcessExit();
    var trace_file = try std.Io.Dir.openFileAbsolute(io_mod.getIo(), trace_path, .{});
    defer trace_file.close(io_mod.getIo());
    const trace = try io_mod.readFileToEnd(alloc, &trace_file, 1024 * 1024);
    defer alloc.free(trace);
    errdefer std.debug.print("trace:\n{s}\n", .{trace});
    // Process exit asked for the kill: it escalated the cancel's stop, or
    // the cancel had not stopped the command yet and the first stop was the
    // kill. A stop whose grace ran out was not killed by it.
    try std.testing.expect(std.mem.find(u8, trace, "command force-killed reason=force_cancel") != null or
        std.mem.find(u8, trace, "command termination requested source=cancelled force=true") != null);
    try std.testing.expect(std.mem.find(u8, trace, "termination_grace_expired") == null);
}

test "captured stop returns lost when its worker cannot settle" {
    if (comptime builtin.target.os.tag == .wasi) return;
    const alloc = std.testing.allocator;
    var runtime = Runtime.init(alloc);
    defer runtime.deinit();

    // The output callback holds the worker until the test releases it, so
    // the worker cannot settle the entry.
    const BlockingOutput = struct {
        entered: std.Io.Event = .unset,
        release: std.Io.Event = .unset,

        fn append(
            raw: *anyopaque,
            _: ?types.ToolLifecycleId,
            _: command_contract.CommandOutputStream,
            _: []const u8,
        ) !void {
            const blocking: *@This() = @ptrCast(@alignCast(raw));
            blocking.entered.set(io_mod.getIo());
            blocking.release.waitUncancelable(io_mod.getIo());
        }
    };
    var blocking: BlockingOutput = .{};
    // Every way out releases the worker, so the runtime's deinit can join
    // it: a failed check ends the test instead of hanging it.
    defer blocking.release.set(io_mod.getIo());
    var input = StartCapturedInput{
        .execution_id = "managed-stop-stalled",
        .command = "printf 'ready\\n'; sleep 30",
        .cwd = "/tmp",
        .environment = .legacy,
        .authority = undefined,
        .max_output_bytes = 4096,
        .timeout_ms = null,
        .command_artifact_dir = null,
        .yield_time_ms = 0,
        .output_chunk_ctx = &blocking,
        .on_output_chunk = BlockingOutput.append,
    };
    input.authority = testAuthority(input);
    var started = try runtime.startCaptured(alloc, input);
    defer started.deinit(alloc);
    try runtime.commitDelivery(started.snapshot.execution_id, started.reservation_id);
    try blocking.entered.waitTimeout(io_mod.getIo(), .{ .duration = .{
        .raw = .fromMilliseconds(first_output_wait_ms),
        .clock = .awake,
    } });

    var stop_finished: std.Io.Event = .unset;
    var stop_lost = std.atomic.Value(bool).init(false);
    var stop_failed = std.atomic.Value(bool).init(false);
    const StopTask = struct {
        fn run(
            rt: *Runtime,
            finished: *std.Io.Event,
            lost: *std.atomic.Value(bool),
            failed: *std.atomic.Value(bool),
        ) void {
            defer finished.set(io_mod.getIo());
            var stopped = rt.stop(std.testing.allocator, "managed-stop-stalled", true) catch {
                failed.store(true, .seq_cst);
                return;
            };
            // A lost result carries no running time, quiet time, or notice:
            // those belong to a command still running.
            lost.store(
                stopped.snapshot.state == .lost and
                    stopped.snapshot.output_incomplete and
                    stopped.snapshot.running_ms == null and
                    stopped.snapshot.quiet_ms == null and
                    !stopped.snapshot.quiet_notice and
                    if (stopped.snapshot.error_name) |name|
                        std.mem.eql(u8, name, "StopSettlementTimedOut")
                    else
                        false,
                .seq_cst,
            );
            rt.commitDelivery(stopped.snapshot.execution_id, stopped.reservation_id) catch {
                failed.store(true, .seq_cst);
            };
            stopped.deinit(std.testing.allocator);
        }
    };
    const timeouts_before = test_wait_poll_timeouts.load(.monotonic);
    const stop_thread = try std.Thread.spawn(
        .{},
        StopTask.run,
        .{ &runtime, &stop_finished, &stop_lost, &stop_failed },
    );
    // A stop that waits for the worker returns only after the release
    // below, so this wait only guards against a hang.
    const settled_before_release = if (stop_finished.waitTimeout(io_mod.getIo(), .{ .duration = .{
        .raw = .fromMilliseconds(state_wait_ms),
        .clock = .awake,
    } })) |_| true else |_| false;
    const stop_poll_timeouts = test_wait_poll_timeouts.load(.monotonic) - timeouts_before;
    blocking.release.set(io_mod.getIo());
    stop_thread.join();

    try std.testing.expect(settled_before_release);
    try std.testing.expect(stop_lost.load(.seq_cst));
    try std.testing.expect(!stop_failed.load(.seq_cst));
    // Each poll that runs out lasts a poll at least, so a stop that gives up
    // at its settle deadline runs out at most this many, one more for the
    // milliseconds the deadline check rounds off, on a runner of any speed.
    // A stop that waited longer runs out more.
    const max_stop_poll_timeouts: usize = @intCast(@divTrunc(captured_stop_settle_timeout_ms, captured_wait_poll_ms) + 1);
    errdefer std.debug.print("the stop ran out {d} polls\n", .{stop_poll_timeouts});
    try std.testing.expect(stop_poll_timeouts <= max_stop_poll_timeouts);
}

test "generated captured execution identities do not depend on provider call ids" {
    if (comptime builtin.target.os.tag == .wasi) return;
    const alloc = std.testing.allocator;
    var runtime = Runtime.init(alloc);
    defer runtime.deinit();
    var first_id_buffer: [64]u8 = undefined;
    const first_id = try runtime.generatedId(&first_id_buffer);
    var first = StartCapturedInput{
        .execution_id = first_id,
        .command = "sleep 1",
        .cwd = "/tmp",
        .environment = .legacy,
        .authority = undefined,
        .max_output_bytes = 1024,
        .timeout_ms = state_wait_ms,
        .command_artifact_dir = null,
        .yield_time_ms = 0,
    };
    first.authority = testAuthority(first);
    var started = try runtime.startCaptured(alloc, first);
    defer started.deinit(alloc);
    try runtime.commitDelivery(started.snapshot.execution_id, started.reservation_id);

    var second_id_buffer: [64]u8 = undefined;
    const second_id = try runtime.generatedId(&second_id_buffer);
    try std.testing.expect(!std.mem.eql(u8, first_id, second_id));

    var second = first;
    second.execution_id = second_id;
    second.command = "printf should-run";
    second.authority = testAuthority(second);
    var next = try runtime.startCaptured(alloc, second);
    defer next.deinit(alloc);
    try runtime.commitDelivery(next.snapshot.execution_id, next.reservation_id);
}

test "captured managed execution capacity rejects before spawn" {
    if (comptime builtin.target.os.tag == .wasi) return;
    const alloc = std.testing.allocator;
    var runtime = Runtime.init(alloc);
    defer runtime.deinit();
    var reservations: usize = 0;
    defer while (reservations != 0) {
        runtime.releaseTtyCapacity();
        reservations -= 1;
    };
    for (0..contract.max_live_entries) |_| {
        try runtime.reserveTtyCapacity();
        reservations += 1;
    }
    var overflow = StartCapturedInput{
        .execution_id = "managed-capacity-overflow",
        .command = "printf should-not-run",
        .cwd = "/tmp",
        .environment = .legacy,
        .authority = undefined,
        .max_output_bytes = 1024,
        .timeout_ms = 1_000,
        .command_artifact_dir = null,
        .yield_time_ms = 0,
    };
    overflow.authority = testAuthority(overflow);
    try std.testing.expectError(
        error.ExecutionCapacityExceeded,
        runtime.startCaptured(alloc, overflow),
    );
}

test "steering yield returns a captured command running and keeps it running" {
    if (comptime builtin.target.os.tag == .wasi) return;
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(tmp_path);
    const trace_path = try std.Io.Dir.path.join(alloc, &.{ tmp_path, "trace.log" });
    defer alloc.free(trace_path);
    debug_trace.resetForTest();
    try debug_trace.configureForTestWithScopes(alloc, trace_path, "managed-execution");
    defer debug_trace.resetForTest();
    const Trace = struct {
        fn has(trace_alloc: std.mem.Allocator, path: []const u8, line: []const u8) !bool {
            var file = try std.Io.Dir.openFileAbsolute(io_mod.getIo(), path, .{});
            defer file.close(io_mod.getIo());
            const text = try io_mod.readFileToEnd(trace_alloc, &file, 1024 * 1024);
            defer trace_alloc.free(text);
            return std.mem.find(u8, text, line) != null;
        }
    };

    var runtime = Runtime.init(alloc);
    defer runtime.deinit();
    var yield_flag = std.atomic.Value(bool).init(true);
    var input = StartCapturedInput{
        .execution_id = "managed-steer-yield",
        .command = "sleep 4; printf done",
        .cwd = "/tmp",
        .environment = .legacy,
        .authority = undefined,
        .max_output_bytes = 4096,
        .timeout_ms = state_wait_ms,
        .command_artifact_dir = null,
        .yield_time_ms = contract.max_yield_time_ms,
        .tool_yield_flag = &yield_flag,
    };
    input.authority = testAuthority(input);
    const started_ms = io_mod.awakeMilliTimestamp();
    const timeouts_before = test_wait_poll_timeouts.load(.monotonic);
    var started = try runtime.startCaptured(alloc, input);
    defer started.deinit(alloc);
    // It returns for steering, not at `yield_time_ms` or when the command
    // ends, and after the grace time.
    try std.testing.expect(try Trace.has(alloc, trace_path, "run yielded for steering execution=managed-steer-yield "));
    try std.testing.expectEqual(SnapshotState.running, started.snapshot.state);
    try std.testing.expect(io_mod.awakeMilliTimestamp() - started_ms >= steerYieldGraceMs());
    // Each poll the wait ran out lasted a whole poll, so a wait that yields
    // once the grace has passed runs out no more polls than the grace holds,
    // on a runner of any speed (`RULES.md` V6).
    const start_poll_timeouts = test_wait_poll_timeouts.load(.monotonic) - timeouts_before;
    try std.testing.expect(start_poll_timeouts <= @divTrunc(steerYieldGraceMs(), capturedWaitPollMs()) + 1);
    try runtime.commitDelivery(started.snapshot.execution_id, started.reservation_id);

    // A follow-up wait yields too, once its own grace has passed and within
    // as many polls, and the command still runs.
    const wait_timeouts_before = test_wait_poll_timeouts.load(.monotonic);
    const wait_started_ms = io_mod.awakeMilliTimestamp();
    var followed = try runtime.waitOrYield(alloc, input.execution_id, state_wait_ms, null, &yield_flag, null, false);
    defer followed.deinit(alloc);
    try std.testing.expect(try Trace.has(alloc, trace_path, "wait yielded for steering execution=managed-steer-yield "));
    try std.testing.expect(io_mod.awakeMilliTimestamp() - wait_started_ms >= steerYieldGraceMs());
    const wait_poll_timeouts = test_wait_poll_timeouts.load(.monotonic) - wait_timeouts_before;
    try std.testing.expect(wait_poll_timeouts <= @divTrunc(steerYieldGraceMs(), capturedWaitPollMs()) + 1);
    try std.testing.expectEqual(SnapshotState.running, followed.snapshot.state);
    try runtime.commitDelivery(followed.snapshot.execution_id, followed.reservation_id);

    // Once the turn takes its steering, a wait sees the command finish.
    yield_flag.store(false, .seq_cst);
    var completed = try runtime.wait(alloc, input.execution_id, state_wait_ms, null);
    defer completed.deinit(alloc);
    switch (completed.snapshot.state) {
        .completed => {},
        else => return error.TestUnexpectedResult,
    }
    try std.testing.expect(std.mem.find(u8, completed.snapshot.output_delta, "done") != null);
    try runtime.commitDelivery(completed.snapshot.execution_id, completed.reservation_id);
}

test "a command that ends inside the steering grace returns its result" {
    if (comptime builtin.target.os.tag == .wasi) return;
    const alloc = std.testing.allocator;
    var runtime = Runtime.init(alloc);
    defer runtime.deinit();
    var yield_flag = std.atomic.Value(bool).init(true);
    var input = StartCapturedInput{
        .execution_id = "managed-steer-grace",
        .command = "printf quick",
        .cwd = "/tmp",
        .environment = .legacy,
        .authority = undefined,
        .max_output_bytes = 4096,
        .timeout_ms = state_wait_ms,
        .command_artifact_dir = null,
        .yield_time_ms = contract.max_yield_time_ms,
        .tool_yield_flag = &yield_flag,
    };
    input.authority = testAuthority(input);
    var started = try runtime.startCaptured(alloc, input);
    defer started.deinit(alloc);
    switch (started.snapshot.state) {
        .completed => {},
        else => return error.TestUnexpectedResult,
    }
    try std.testing.expect(std.mem.find(u8, started.snapshot.output_delta, "quick") != null);
    try runtime.commitDelivery(started.snapshot.execution_id, started.reservation_id);
}

test "a captured command's end notice is sent once when the command ends" {
    if (comptime builtin.target.os.tag == .wasi) return;
    const alloc = std.testing.allocator;
    const Notices = struct {
        var count: std.atomic.Value(u32) = .init(0);
        var last_id: std.atomic.Value(u64) = .init(0);
        var sent: std.Io.Event = .unset;

        fn notify(id: u64) void {
            last_id.store(id, .release);
            _ = count.fetchAdd(1, .acq_rel);
            sent.set(io_mod.getIo());
        }
    };
    var runtime = Runtime.init(alloc);
    defer runtime.deinit();
    var input = StartCapturedInput{
        .execution_id = "managed-end-notice",
        .command = "printf done",
        .cwd = "/tmp",
        .environment = .legacy,
        .authority = undefined,
        .max_output_bytes = 4096,
        .timeout_ms = state_wait_ms,
        .command_artifact_dir = null,
        .yield_time_ms = contract.max_yield_time_ms,
        .end_notice = .{ .id = 7, .notify = Notices.notify },
    };
    input.authority = testAuthority(input);
    var started = try runtime.startCaptured(alloc, input);
    defer started.deinit(alloc);
    switch (started.snapshot.state) {
        .completed => {},
        else => return error.TestUnexpectedResult,
    }
    try runtime.commitDelivery(started.snapshot.execution_id, started.reservation_id);

    // The worker sends the notice after it settles the command, so the test
    // waits for the send itself.
    try Notices.sent.waitTimeout(io_mod.getIo(), .{ .duration = .{
        .raw = .fromMilliseconds(state_wait_ms),
        .clock = .awake,
    } });
    try std.testing.expectEqual(@as(u64, 7), Notices.last_id.load(.acquire));
    try std.testing.expectEqual(@as(u32, 1), Notices.count.load(.acquire));
    try std.testing.expectEqual(@as(?u64, null), runtime.endNoticeId(input.execution_id));
}

test "a start that is refused or reuses an entry sends its end notice" {
    if (comptime builtin.target.os.tag == .wasi) return;
    const alloc = std.testing.allocator;
    const Notices = struct {
        var count: std.atomic.Value(u32) = .init(0);
        var last_id: std.atomic.Value(u64) = .init(0);

        fn notify(id: u64) void {
            last_id.store(id, .release);
            _ = count.fetchAdd(1, .acq_rel);
        }
    };
    var runtime = Runtime.init(alloc);
    defer runtime.deinit();
    var owner_input = StartCapturedInput{
        .execution_id = "managed-end-notice-owner",
        .command = "sleep 5; printf done",
        .cwd = "/tmp",
        .environment = .legacy,
        .authority = undefined,
        .max_output_bytes = 4096,
        .timeout_ms = state_wait_ms,
        .command_artifact_dir = null,
        .yield_time_ms = 0,
        .end_notice = .{ .id = 1, .notify = Notices.notify },
    };
    owner_input.authority = testAuthority(owner_input);
    var owner = try runtime.startCaptured(alloc, owner_input);
    defer owner.deinit(alloc);
    try runtime.commitDelivery(owner.snapshot.execution_id, owner.reservation_id);
    try std.testing.expectEqual(@as(?u64, 1), runtime.endNoticeId(owner_input.execution_id));
    try std.testing.expectEqual(@as(u32, 0), Notices.count.load(.acquire));

    var refused = owner_input;
    refused.execution_id = "managed-end-notice-refused";
    refused.yield_time_ms = contract.max_wait_ceiling_ms + 1;
    refused.end_notice = .{ .id = 2, .notify = Notices.notify };
    try std.testing.expectError(error.InvalidYieldTime, runtime.startCaptured(alloc, refused));
    try std.testing.expectEqual(@as(u64, 2), Notices.last_id.load(.acquire));
    try std.testing.expectEqual(@as(u32, 1), Notices.count.load(.acquire));

    var conflicting = owner_input;
    conflicting.command = "printf other";
    conflicting.end_notice = .{ .id = 3, .notify = Notices.notify };
    try std.testing.expectError(error.ExecutionIdentityConflict, runtime.startCaptured(alloc, conflicting));
    try std.testing.expectEqual(@as(u64, 3), Notices.last_id.load(.acquire));
    try std.testing.expectEqual(@as(u32, 2), Notices.count.load(.acquire));

    // A start that reuses the running entry keeps the owner's notice.
    var reused_input = owner_input;
    reused_input.end_notice = .{ .id = 4, .notify = Notices.notify };
    var reused = try runtime.startCaptured(alloc, reused_input);
    defer reused.deinit(alloc);
    try runtime.commitDelivery(reused.snapshot.execution_id, reused.reservation_id);
    try std.testing.expectEqual(@as(u64, 4), Notices.last_id.load(.acquire));
    try std.testing.expectEqual(@as(u32, 3), Notices.count.load(.acquire));
    try std.testing.expectEqual(@as(?u64, 1), runtime.endNoticeId(owner_input.execution_id));
}

var timed_yield_holds: u32 = 0;
var timed_yield_held_at_ms: i64 = 0;

fn holdTimedYieldForTest() void {
    timed_yield_holds += 1;
    timed_yield_held_at_ms = io_mod.awakeMilliTimestamp();
}

test "a timed yield returns its command running only after the test hold lets it go" {
    if (comptime builtin.target.os.tag == .wasi) return;
    const alloc = std.testing.allocator;
    var runtime = Runtime.init(alloc);
    defer runtime.deinit();
    timed_yield_holds = 0;
    yield_test_controls.test_hold = holdTimedYieldForTest;
    defer yield_test_controls.test_hold = null;
    var input = StartCapturedInput{
        .execution_id = "managed-held-yield",
        .command = "sleep 1; printf done",
        .cwd = "/tmp",
        .environment = .legacy,
        .authority = undefined,
        .max_output_bytes = 4096,
        .timeout_ms = state_wait_ms,
        .command_artifact_dir = null,
        .yield_time_ms = 50,
    };
    input.authority = testAuthority(input);
    const started_ms = io_mod.awakeMilliTimestamp();
    var started = try runtime.startCaptured(alloc, input);
    const returned_ms = io_mod.awakeMilliTimestamp();
    defer started.deinit(alloc);
    try std.testing.expectEqual(SnapshotState.running, started.snapshot.state);
    try std.testing.expectEqual(@as(u32, 1), timed_yield_holds);
    try std.testing.expect(timed_yield_held_at_ms - started_ms >= input.yield_time_ms);
    try std.testing.expect(returned_ms >= timed_yield_held_at_ms);
    try runtime.commitDelivery(started.snapshot.execution_id, started.reservation_id);

    var completed = try runtime.wait(alloc, input.execution_id, state_wait_ms, null);
    defer completed.deinit(alloc);
    switch (completed.snapshot.state) {
        .completed => {},
        else => return error.TestUnexpectedResult,
    }
    try runtime.commitDelivery(completed.snapshot.execution_id, completed.reservation_id);
}

test "a command that ends before its yield time never reaches the test hold" {
    if (comptime builtin.target.os.tag == .wasi) return;
    const alloc = std.testing.allocator;
    var runtime = Runtime.init(alloc);
    defer runtime.deinit();
    timed_yield_holds = 0;
    yield_test_controls.test_hold = holdTimedYieldForTest;
    defer yield_test_controls.test_hold = null;
    var input = StartCapturedInput{
        .execution_id = "managed-unheld-yield",
        .command = "printf quick",
        .cwd = "/tmp",
        .environment = .legacy,
        .authority = undefined,
        .max_output_bytes = 4096,
        .timeout_ms = state_wait_ms,
        .command_artifact_dir = null,
        .yield_time_ms = state_wait_ms,
    };
    input.authority = testAuthority(input);
    var started = try runtime.startCaptured(alloc, input);
    defer started.deinit(alloc);
    switch (started.snapshot.state) {
        .completed => {},
        else => return error.TestUnexpectedResult,
    }
    try std.testing.expectEqual(@as(u32, 0), timed_yield_holds);
    try runtime.commitDelivery(started.snapshot.execution_id, started.reservation_id);
}

test "cancelling or preempting a run or wait past the quiet limit traces the dropped crossing without command text" {
    if (comptime builtin.target.os.tag == .wasi) return;
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(tmp_path);
    const trace_path = try std.Io.Dir.path.join(alloc, &.{ tmp_path, "trace.log" });
    defer alloc.free(trace_path);
    debug_trace.resetForTest();
    try debug_trace.configureForTestWithScopes(alloc, trace_path, "managed-execution");
    defer debug_trace.resetForTest();

    var env = std.process.Environ.Map.init(alloc);
    defer env.deinit();
    try env.put("FX_TEST_SHELL_QUIET_NOTICE_MS", "100");
    io_mod.setEnvironMap(&env);
    defer io_mod.resetEnvironForTest();

    var runtime = Runtime.init(alloc);
    defer runtime.deinit();

    const WaitUntilQuiet = struct {
        fn waitForNotice(
            rt: *Runtime,
            execution_id: []const u8,
            require_active_waiter: bool,
            stop_helper: *const std.atomic.Value(bool),
            timed_out: *std.atomic.Value(bool),
        ) void {
            const zio = io_mod.getIo();
            const limit_ms = quietLimitMs();
            const deadline_ms = io_mod.awakeMilliTimestamp() + state_wait_ms;
            while (!stop_helper.load(.seq_cst) and io_mod.awakeMilliTimestamp() < deadline_ms) {
                if (rt.acquireEntry(execution_id)) |entry| {
                    defer rt.releaseEntry(entry);
                    entry.mutex.lockUncancelable(zio);
                    const running = !entry.isTerminal();
                    const has_waiter = entry.active_waiter != null;
                    const times = quiet_notice.timesFor(
                        running,
                        io_mod.awakeMilliTimestamp(),
                        entry.started_ms,
                        entry.last_output_ms,
                        limit_ms,
                    );
                    entry.mutex.unlock(zio);
                    if (times) |value| {
                        if (value.notice and (!require_active_waiter or has_waiter)) return;
                    }
                    entry.waitForWorkerOrPoll(zio, 5);
                } else {
                    std.Thread.yield() catch std.atomic.spinLoopHint();
                }
            }
            if (!stop_helper.load(.seq_cst)) timed_out.store(true, .seq_cst);
        }

        fn cancel(
            rt: *Runtime,
            execution_id: []const u8,
            require_active_waiter: bool,
            flag: *std.atomic.Value(bool),
            stop_helper: *const std.atomic.Value(bool),
            timed_out: *std.atomic.Value(bool),
        ) void {
            waitForNotice(rt, execution_id, require_active_waiter, stop_helper, timed_out);
            flag.store(true, .seq_cst);
        }

        fn preempt(
            rt: *Runtime,
            execution_id: []const u8,
            stop_helper: *const std.atomic.Value(bool),
            timed_out: *std.atomic.Value(bool),
        ) void {
            waitForNotice(rt, execution_id, true, stop_helper, timed_out);
            if (!stop_helper.load(.seq_cst)) rt.preemptWait(execution_id);
        }
    };

    var run_cancel = std.atomic.Value(bool).init(false);
    var run_helper_stop = std.atomic.Value(bool).init(false);
    var run_timed_out = std.atomic.Value(bool).init(false);
    const run_thread = try std.Thread.spawn(
        .{},
        WaitUntilQuiet.cancel,
        .{ &runtime, "managed-cancel-run-quiet", false, &run_cancel, &run_helper_stop, &run_timed_out },
    );
    defer run_thread.join();
    defer run_helper_stop.store(true, .seq_cst);

    var run_input = StartCapturedInput{
        .execution_id = "managed-cancel-run-quiet",
        .command = "sleep 30",
        .cwd = "/tmp",
        .environment = .legacy,
        .authority = undefined,
        .max_output_bytes = 4096,
        .timeout_ms = 2 * state_wait_ms,
        .command_artifact_dir = null,
        .yield_time_ms = state_wait_ms,
        .cancel_flag = &run_cancel,
    };
    run_input.authority = testAuthority(run_input);
    var run_cancelled = try runtime.startCaptured(alloc, run_input);
    defer run_cancelled.deinit(alloc);
    try std.testing.expect(!run_timed_out.load(.seq_cst));
    try std.testing.expect(!run_cancelled.snapshot.quiet_crossed);
    try runtime.commitDelivery(run_cancelled.snapshot.execution_id, run_cancelled.reservation_id);

    var start_input = StartCapturedInput{
        .execution_id = "managed-cancel-wait-quiet",
        .command = "sleep 30",
        .cwd = "/tmp",
        .environment = .legacy,
        .authority = undefined,
        .max_output_bytes = 4096,
        .timeout_ms = 2 * state_wait_ms,
        .command_artifact_dir = null,
        .yield_time_ms = 0,
    };
    start_input.authority = testAuthority(start_input);
    var started = try runtime.startCaptured(alloc, start_input);
    const wait_execution_id = started.snapshot.execution_id;
    try runtime.commitDelivery(wait_execution_id, started.reservation_id);
    defer started.deinit(alloc);

    var wait_cancel = std.atomic.Value(bool).init(false);
    var wait_helper_stop = std.atomic.Value(bool).init(false);
    var wait_timed_out = std.atomic.Value(bool).init(false);
    {
        const wait_thread = try std.Thread.spawn(
            .{},
            WaitUntilQuiet.cancel,
            .{ &runtime, wait_execution_id, true, &wait_cancel, &wait_helper_stop, &wait_timed_out },
        );
        defer wait_thread.join();
        defer wait_helper_stop.store(true, .seq_cst);
        try std.testing.expectError(
            error.Cancelled,
            runtime.waitOrYield(alloc, wait_execution_id, state_wait_ms, &wait_cancel, null, null, false),
        );
    }
    try std.testing.expect(!wait_timed_out.load(.seq_cst));

    var preempt_start_input = StartCapturedInput{
        .execution_id = "managed-preempt-wait-quiet",
        .command = "sleep 30",
        .cwd = "/tmp",
        .environment = .legacy,
        .authority = undefined,
        .max_output_bytes = 4096,
        .timeout_ms = 2 * state_wait_ms,
        .command_artifact_dir = null,
        .yield_time_ms = 0,
    };
    preempt_start_input.authority = testAuthority(preempt_start_input);
    var preempt_started = try runtime.startCaptured(alloc, preempt_start_input);
    const preempt_execution_id = preempt_started.snapshot.execution_id;
    try runtime.commitDelivery(preempt_execution_id, preempt_started.reservation_id);
    defer preempt_started.deinit(alloc);

    var preempt_helper_stop = std.atomic.Value(bool).init(false);
    var preempt_timed_out = std.atomic.Value(bool).init(false);
    {
        const preempt_thread = try std.Thread.spawn(
            .{},
            WaitUntilQuiet.preempt,
            .{ &runtime, preempt_execution_id, &preempt_helper_stop, &preempt_timed_out },
        );
        defer preempt_thread.join();
        defer preempt_helper_stop.store(true, .seq_cst);
        try std.testing.expectError(
            error.WaitPreempted,
            runtime.waitOrYield(alloc, preempt_execution_id, state_wait_ms, null, null, null, false),
        );
    }
    try std.testing.expect(!preempt_timed_out.load(.seq_cst));

    var stopped = try runtime.stop(alloc, wait_execution_id, true);
    defer stopped.deinit(alloc);
    try runtime.commitDelivery(stopped.snapshot.execution_id, stopped.reservation_id);

    var preempt_stopped = try runtime.stop(alloc, preempt_execution_id, true);
    defer preempt_stopped.deinit(alloc);
    try runtime.commitDelivery(preempt_stopped.snapshot.execution_id, preempt_stopped.reservation_id);

    var trace_file = try std.Io.Dir.openFileAbsolute(io_mod.getIo(), trace_path, .{});
    defer trace_file.close(io_mod.getIo());
    const trace = try io_mod.readFileToEnd(alloc, &trace_file, 1024 * 1024);
    defer alloc.free(trace);
    try std.testing.expect(std.mem.find(u8, trace, "event=quiet_crossing_dropped reason=cancelled execution=managed-cancel-run-quiet quiet_ms=") != null);
    try std.testing.expect(std.mem.find(u8, trace, "event=quiet_crossing_dropped reason=cancelled execution=managed-cancel-wait-quiet quiet_ms=") != null);
    try std.testing.expect(std.mem.find(u8, trace, "event=quiet_crossing_dropped reason=preempted execution=managed-preempt-wait-quiet quiet_ms=") != null);
    try std.testing.expect(std.mem.find(u8, trace, "sleep 30") == null);
}

/// The poll the wake-up tests set, longer than any of their commands run, so
/// a wait that the worker woke runs no poll out, and one that missed its
/// wake-up runs one out (`test_wait_poll_timeouts`), on a runner of any speed.
const wake_test_poll_ms: i64 = 60_000;
/// How long a test waits for a command's first output. It only guards
/// against a hang: a loaded runner can take seconds to start a shell.
const first_output_wait_ms: i64 = 30_000;
/// How long a test lets a short command run, or waits for a state that a
/// loaded runner can delay, such as a command's end or a quiet notice coming
/// due. Each wait ends as soon as the state comes, so the bound only guards
/// against a hang.
const state_wait_ms = 30_000;

test "captured run returns when its command ends without waiting out the poll" {
    if (comptime builtin.target.os.tag == .wasi) return;
    const alloc = std.testing.allocator;
    var runtime = Runtime.init(alloc);
    defer runtime.deinit();
    test_captured_wait_poll_ms = wake_test_poll_ms;
    defer test_captured_wait_poll_ms = null;
    var input = StartCapturedInput{
        .execution_id = "managed-wake-on-end",
        .command = "sleep 0.05",
        .cwd = "/tmp",
        .environment = .legacy,
        .authority = undefined,
        .max_output_bytes = 4096,
        .timeout_ms = 2 * wake_test_poll_ms,
        .command_artifact_dir = null,
        .yield_time_ms = 2 * wake_test_poll_ms,
    };
    input.authority = testAuthority(input);
    const timeouts_before = test_wait_poll_timeouts.load(.monotonic);
    var started = try runtime.startCaptured(alloc, input);
    defer started.deinit(alloc);
    try std.testing.expectEqual(timeouts_before, test_wait_poll_timeouts.load(.monotonic));
    switch (started.snapshot.state) {
        .completed => |status| try std.testing.expectEqual(command_contract.CommandStatus{ .exit_code = 0 }, status),
        else => return error.TestUnexpectedResult,
    }
    try runtime.commitDelivery(started.snapshot.execution_id, started.reservation_id);
}

test "captured wait returns when its command ends without waiting out the poll" {
    if (comptime builtin.target.os.tag == .wasi) return;
    const alloc = std.testing.allocator;
    var runtime = Runtime.init(alloc);
    defer runtime.deinit();
    test_captured_wait_poll_ms = wake_test_poll_ms;
    defer test_captured_wait_poll_ms = null;
    var input = StartCapturedInput{
        .execution_id = "managed-wait-on-end",
        .command = "sleep 0.3",
        .cwd = "/tmp",
        .environment = .legacy,
        .authority = undefined,
        .max_output_bytes = 4096,
        .timeout_ms = 2 * wake_test_poll_ms,
        .command_artifact_dir = null,
        .yield_time_ms = 0,
    };
    input.authority = testAuthority(input);
    var started = try runtime.startCaptured(alloc, input);
    defer started.deinit(alloc);
    try std.testing.expectEqual(SnapshotState.running, started.snapshot.state);
    try runtime.commitDelivery(started.snapshot.execution_id, started.reservation_id);

    const timeouts_before = test_wait_poll_timeouts.load(.monotonic);
    var completed = try runtime.wait(alloc, input.execution_id, 2 * wake_test_poll_ms, null);
    defer completed.deinit(alloc);
    try std.testing.expectEqual(timeouts_before, test_wait_poll_timeouts.load(.monotonic));
    switch (completed.snapshot.state) {
        .completed => |status| try std.testing.expectEqual(command_contract.CommandStatus{ .exit_code = 0 }, status),
        else => return error.TestUnexpectedResult,
    }
    try runtime.commitDelivery(completed.snapshot.execution_id, completed.reservation_id);
}

test "captured stop returns when the command settles without waiting out the poll" {
    if (comptime builtin.target.os.tag == .wasi) return;
    const alloc = std.testing.allocator;
    var runtime = Runtime.init(alloc);
    defer runtime.deinit();
    test_captured_wait_poll_ms = wake_test_poll_ms;
    defer test_captured_wait_poll_ms = null;

    const OutputSeen = struct {
        event: std.Io.Event = .unset,

        fn append(
            raw: *anyopaque,
            _: ?types.ToolLifecycleId,
            _: command_contract.CommandOutputStream,
            _: []const u8,
        ) !void {
            const seen: *@This() = @ptrCast(@alignCast(raw));
            seen.event.set(io_mod.getIo());
        }
    };
    var output_seen: OutputSeen = .{};
    var input = StartCapturedInput{
        .execution_id = "managed-stop-on-settle",
        .command = "printf 'ready\\n'; sleep 60",
        .cwd = "/tmp",
        .environment = .legacy,
        .authority = undefined,
        .max_output_bytes = 4096,
        .timeout_ms = 2 * wake_test_poll_ms,
        .command_artifact_dir = null,
        .yield_time_ms = 0,
        .output_chunk_ctx = &output_seen,
        .on_output_chunk = OutputSeen.append,
    };
    input.authority = testAuthority(input);
    var started = try runtime.startCaptured(alloc, input);
    defer started.deinit(alloc);
    try runtime.commitDelivery(started.snapshot.execution_id, started.reservation_id);

    // The stop must follow the command's start, or it lands before the child spawns.
    try output_seen.event.waitTimeout(io_mod.getIo(), .{ .duration = .{
        .raw = .fromMilliseconds(first_output_wait_ms),
        .clock = .awake,
    } });

    const timeouts_before = test_wait_poll_timeouts.load(.monotonic);
    var stopped = try runtime.stop(alloc, input.execution_id, false);
    defer stopped.deinit(alloc);
    try std.testing.expectEqual(timeouts_before, test_wait_poll_timeouts.load(.monotonic));
    switch (stopped.snapshot.state) {
        .stopped => {},
        else => return error.TestUnexpectedResult,
    }
    try runtime.commitDelivery(stopped.snapshot.execution_id, stopped.reservation_id);
}

test "a shutdown holds each command it stops until it joined it, so a call's last release meanwhile frees nothing it joins" {
    if (comptime builtin.target.os.tag == .wasi) return;
    const alloc = std.testing.allocator;
    var runtime = Runtime.init(alloc);
    defer runtime.deinit();

    const OutputSeen = struct {
        event: std.Io.Event = .unset,

        fn append(
            raw: *anyopaque,
            _: ?types.ToolLifecycleId,
            _: command_contract.CommandOutputStream,
            _: []const u8,
        ) !void {
            const seen: *@This() = @ptrCast(@alignCast(raw));
            seen.event.set(io_mod.getIo());
        }
    };
    var output_seen: OutputSeen = .{};
    var input = StartCapturedInput{
        .execution_id = "managed-shutdown-hold",
        .command = "printf 'ready\\n'; sleep 60",
        .cwd = "/tmp",
        .environment = .legacy,
        .authority = undefined,
        .max_output_bytes = 4096,
        .timeout_ms = 2 * wake_test_poll_ms,
        .command_artifact_dir = null,
        .yield_time_ms = 0,
        .output_chunk_ctx = &output_seen,
        .on_output_chunk = OutputSeen.append,
    };
    input.authority = testAuthority(input);
    var started = try runtime.startCaptured(alloc, input);
    defer started.deinit(alloc);
    try runtime.commitDelivery(started.snapshot.execution_id, started.reservation_id);
    try output_seen.event.waitTimeout(io_mod.getIo(), .{ .duration = .{ .raw = .fromMilliseconds(first_output_wait_ms), .clock = .awake } });

    // The shell call that ran the command still holds it, and its last delivery marked it for deletion, as a
    // cancelled turn's call does while a close stops the command.
    const Call = struct {
        runtime: *Runtime,
        entry: *Entry,
        kept_through_release: ?bool = null,

        fn release(raw: *anyopaque) void {
            const call: *@This() = @ptrCast(@alignCast(raw));
            call.runtime.releaseEntry(call.entry);
            call.kept_through_release = call.runtime.acquireEntry("managed-shutdown-hold") != null;
            if (call.kept_through_release.?) call.runtime.releaseEntry(call.entry);
        }
    };
    var call: Call = .{ .runtime = &runtime, .entry = runtime.acquireEntry("managed-shutdown-hold").? };
    runtime.markDelete(call.entry);
    test_stop_window_hook = .{ .context = &call, .run = Call.release };
    defer test_stop_window_hook = null;

    runtime.shutdown();

    try std.testing.expectEqual(@as(?bool, true), call.kept_through_release);
    try std.testing.expect(runtime.acquireEntry("managed-shutdown-hold") == null);
}

test "a stop on the input loop whose background work drains before its await waits as its listed site, never as a stale one" {
    if (comptime builtin.target.os.tag == .wasi or builtin.single_threaded) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var runtime = Runtime.init(alloc);
    defer runtime.deinit();
    const Work = struct {
        release: std.Io.Event = .unset,

        fn run(self: *@This()) void {
            self.release.waitUncancelable(io_mod.getIo());
        }
    };
    var work: Work = .{};
    try runtime.startBackground(Work.run, .{&work});
    // In the window after the stop read the group's token, the work ends
    // and the group drains, as a background stop that ends then does.
    const Drain = struct {
        runtime: *Runtime,
        work: *Work,

        fn run(raw: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.work.release.set(io_mod.getIo());
            var spins: u64 = 0;
            while (self.runtime.background.token.load(.acquire) != null and spins < 1 << 31) : (spins += 1) std.atomic.spinLoopHint();
        }
    };
    var drain: Drain = .{ .runtime = &runtime, .work = &work };
    test_stop_window_hook = .{ .context = &drain, .run = Drain.run };
    defer test_stop_window_hook = null;

    input_loop_guard.enter();
    defer input_loop_guard.leave();
    const reports = input_loop_guard.reportCountForTest();
    const stale = input_loop_guard.staleReportCountForTest();
    runtime.shutdown();
    try std.testing.expectEqual(stale, input_loop_guard.staleReportCountForTest());
    try std.testing.expectEqual(reports, input_loop_guard.reportCountForTest());
}

test "a cancel takes only the running commands steering detached in its turn" {
    if (comptime builtin.target.os.tag == .wasi) return;
    const alloc = std.testing.allocator;
    var runtime = Runtime.init(alloc);
    defer runtime.deinit();
    const ids = [_][]const u8{ "steered-in-7", "steered-in-8", "background", "ended" };
    for (ids) |id| {
        var input = StartCapturedInput{
            .execution_id = id,
            .command = if (std.mem.eql(u8, id, "ended")) "printf done" else "sleep 30",
            .cwd = "/tmp",
            .environment = .legacy,
            .authority = undefined,
            .max_output_bytes = 4096,
            .timeout_ms = 2 * state_wait_ms,
            .command_artifact_dir = null,
            .yield_time_ms = 0,
        };
        input.authority = testAuthority(input);
        var started = try runtime.startCaptured(alloc, input);
        defer started.deinit(alloc);
        try runtime.commitDelivery(started.snapshot.execution_id, started.reservation_id);
    }
    var ended = try runtime.wait(alloc, "ended", state_wait_ms, null);
    defer ended.deinit(alloc);
    try std.testing.expect(ended.snapshot.state != .running);
    try runtime.commitDelivery(ended.snapshot.execution_id, ended.reservation_id);

    runtime.markSteeringDetached("steered-in-7", 7);
    runtime.markSteeringDetached("steered-in-8", 8);
    // An ended command and an unknown id take no mark.
    runtime.markSteeringDetached("ended", 7);
    runtime.markSteeringDetached("missing", 7);

    const taken = try runtime.takeDetached(alloc, 7, false);
    defer {
        for (taken) |id| alloc.free(id);
        alloc.free(taken);
    }
    try std.testing.expectEqual(@as(usize, 1), taken.len);
    try std.testing.expectEqualStrings("steered-in-7", taken[0]);

    // Each id is taken once, and a turn with no steered command takes none.
    const again = try runtime.takeDetached(alloc, 7, false);
    defer alloc.free(again);
    try std.testing.expectEqual(@as(usize, 0), again.len);
    const unmarked = try runtime.takeDetached(alloc, 9, false);
    defer alloc.free(unmarked);
    try std.testing.expectEqual(@as(usize, 0), unmarked.len);

    // A later steering mark moves the command to its own turn.
    runtime.markSteeringDetached("steered-in-8", 9);
    const moved_from = try runtime.takeDetached(alloc, 8, false);
    defer alloc.free(moved_from);
    try std.testing.expectEqual(@as(usize, 0), moved_from.len);
    const moved_to = try runtime.takeDetached(alloc, 9, false);
    defer {
        for (moved_to) |id| alloc.free(id);
        alloc.free(moved_to);
    }
    try std.testing.expectEqual(@as(usize, 1), moved_to.len);
    try std.testing.expectEqualStrings("steered-in-8", moved_to[0]);
    try std.testing.expectEqual(SnapshotState.running, runtime.stateFor("background").?);
}

test "takeDetached includes timeout-yielded commands only when requested, deduplicates both marks, and keeps first turn" {
    if (comptime builtin.target.os.tag == .wasi) return;
    const alloc = std.testing.allocator;
    var runtime = Runtime.init(alloc);
    defer runtime.deinit();
    const ids = [_][]const u8{ "timeout-only", "both-marks", "other-turn", "ended" };
    for (ids) |id| {
        var input = StartCapturedInput{
            .execution_id = id,
            .command = if (std.mem.eql(u8, id, "ended")) "printf done" else "sleep 30",
            .cwd = "/tmp",
            .environment = .legacy,
            .authority = undefined,
            .max_output_bytes = 4096,
            .timeout_ms = 2 * state_wait_ms,
            .command_artifact_dir = null,
            .yield_time_ms = 0,
        };
        input.authority = testAuthority(input);
        var started = try runtime.startCaptured(alloc, input);
        defer started.deinit(alloc);
        try runtime.commitDelivery(started.snapshot.execution_id, started.reservation_id);
    }
    var ended = try runtime.wait(alloc, "ended", state_wait_ms, null);
    defer ended.deinit(alloc);
    try runtime.commitDelivery(ended.snapshot.execution_id, ended.reservation_id);

    runtime.markTimeoutYielded("timeout-only", 7);
    // A second mark on the same entry does not overwrite its starting turn.
    runtime.markTimeoutYielded("timeout-only", 9);
    runtime.markTimeoutYielded("both-marks", 7);
    runtime.markSteeringDetached("both-marks", 7);
    runtime.markTimeoutYielded("other-turn", 8);
    runtime.markTimeoutYielded("ended", 7);

    // Steering-only take leaves timeout-only marked and returns only both-marks.
    const steer_only = try runtime.takeDetached(alloc, 7, false);
    defer {
        for (steer_only) |id| alloc.free(id);
        alloc.free(steer_only);
    }
    try std.testing.expectEqual(@as(usize, 1), steer_only.len);
    try std.testing.expectEqualStrings("both-marks", steer_only[0]);

    // Re-mark steering on both-marks and confirm include_timeout_yielded returns each id once.
    runtime.markSteeringDetached("both-marks", 7);
    const with_timeout = try runtime.takeDetached(alloc, 7, true);
    defer {
        for (with_timeout) |id| alloc.free(id);
        alloc.free(with_timeout);
    }
    try std.testing.expectEqual(@as(usize, 2), with_timeout.len);
    const has_timeout_only = std.mem.eql(u8, with_timeout[0], "timeout-only") or std.mem.eql(u8, with_timeout[1], "timeout-only");
    const has_both_marks = std.mem.eql(u8, with_timeout[0], "both-marks") or std.mem.eql(u8, with_timeout[1], "both-marks");
    try std.testing.expect(has_timeout_only and has_both_marks);
    const empty_again = try runtime.takeDetached(alloc, 7, true);
    defer alloc.free(empty_again);
    try std.testing.expectEqual(@as(usize, 0), empty_again.len);
    const not_moved = try runtime.takeDetached(alloc, 9, true);
    defer alloc.free(not_moved);
    try std.testing.expectEqual(@as(usize, 0), not_moved.len);
    const other = try runtime.takeDetached(alloc, 8, true);
    defer {
        for (other) |id| alloc.free(id);
        alloc.free(other);
    }
    try std.testing.expectEqual(@as(usize, 1), other.len);
    try std.testing.expectEqualStrings("other-turn", other[0]);
}

test "a close awaits background work to its end and process exit cancels it" {
    if (comptime builtin.single_threaded) return;
    const Work = struct {
        runtime: *Runtime,
        /// Set once the stop began and before it awaits the tasks
        /// (`test_stop_window_hook`), so the work cannot end before it.
        stop_began: std.Io.Event = .unset,
        saw_cancel: std.atomic.Value(bool) = .init(false),
        done: std.atomic.Value(bool) = .init(false),

        fn run(self: *@This()) void {
            // A stop whose command ends only after the close began, as a stop
            // waiting on a stubborn command does. It notes whether the close
            // had cancelled it by then.
            self.stop_began.waitUncancelable(io_mod.getIo());
            self.saw_cancel.store(self.runtime.backgroundCancelled(), .release);
            self.done.store(true, .release);
        }

        fn stopBegan(context: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.stop_began.set(io_mod.getIo());
        }
    };

    // An agent or instance close lets the work finish uncancelled, since the
    // close does not end tty commands.
    {
        var runtime = Runtime.init(std.testing.allocator);
        var work: Work = .{ .runtime = &runtime };
        test_stop_window_hook = .{ .context = &work, .run = Work.stopBegan };
        defer test_stop_window_hook = null;
        // Before the hook goes, so a failed check still lets the work end.
        defer runtime.deinit();
        runtime.startBackground(Work.run, .{&work}) catch |err| switch (err) {
            error.ConcurrencyUnavailable => return error.SkipZigTest,
            else => return err,
        };
        try std.testing.expect(!work.done.load(.acquire));
        runtime.shutdown();
        try std.testing.expect(work.done.load(.acquire));
        try std.testing.expect(!work.saw_cancel.load(.acquire));
        try std.testing.expect(!runtime.backgroundCancelled());
        try std.testing.expectError(error.RuntimeStopping, runtime.startBackground(Work.run, .{&work}));
    }
    // Process exit cancels the work before it awaits it.
    {
        var runtime = Runtime.init(std.testing.allocator);
        var work: Work = .{ .runtime = &runtime };
        test_stop_window_hook = .{ .context = &work, .run = Work.stopBegan };
        defer test_stop_window_hook = null;
        defer runtime.deinit();
        runtime.startBackground(Work.run, .{&work}) catch |err| switch (err) {
            error.ConcurrencyUnavailable => return error.SkipZigTest,
            else => return err,
        };
        runtime.terminateForProcessExit();
        try std.testing.expect(work.saw_cancel.load(.acquire));
        try std.testing.expect(work.done.load(.acquire));
        try std.testing.expect(runtime.backgroundCancelled());
        try std.testing.expectError(error.RuntimeStopping, runtime.startBackground(Work.run, .{&work}));
    }
}

test "steering yield waits out its grace time" {
    var flag = std.atomic.Value(bool).init(false);
    try std.testing.expect(!steerYieldDue(&flag, null, 0, 10_000, 1_000));
    flag.store(true, .seq_cst);
    try std.testing.expect(!steerYieldDue(&flag, null, 0, 999, 1_000));
    try std.testing.expect(steerYieldDue(&flag, null, 0, 1_000, 1_000));
    try std.testing.expect(!steerYieldDue(null, null, 0, 10_000, 1_000));
}

test "shouldYieldNow and steerYieldDue enforce started and mail grace without overflow" {
    const min_i = std.math.minInt(i64);
    const max_i = std.math.maxInt(i64);
    // Neither user nor mail.
    try std.testing.expect(!shouldYieldNow(false, 0, 0, 10_000, 1_000));
    try std.testing.expect(!shouldYieldNow(false, -5, 0, 10_000, 1_000));
    // User waits only for started_ms grace, never for fresh mail burst grace.
    try std.testing.expect(!shouldYieldNow(true, 1, 1_000, 1_999, 1_000));
    try std.testing.expect(shouldYieldNow(true, 2_000, 1_000, 2_000, 1_000));
    // Mail requires both started_ms grace and mail_since_ms grace.
    try std.testing.expect(!shouldYieldNow(false, 100, 1_500, 2_499, 1_000));
    try std.testing.expect(!shouldYieldNow(false, 2_000, 1_000, 2_999, 1_000));
    try std.testing.expect(shouldYieldNow(false, 2_000, 1_000, 3_000, 1_000));
    // Zero grace yields once now_ms reaches started_ms (and mail_since_ms for mail).
    try std.testing.expect(shouldYieldNow(true, 0, 500, 500, 0));
    try std.testing.expect(shouldYieldNow(false, 500, 500, 500, 0));
    try std.testing.expect(!shouldYieldNow(false, 501, 500, 500, 0));
    // Extreme timestamps saturate without signed overflow.
    try std.testing.expect(!shouldYieldNow(true, 1, 1, min_i, 1));
    try std.testing.expect(shouldYieldNow(true, 0, min_i, 0, 1_000));
    try std.testing.expect(shouldYieldNow(false, min_i + 1, min_i, 0, 1_000) == false);
    try std.testing.expect(shouldYieldNow(false, 1, min_i, max_i, max_i - 1));
    try std.testing.expect(!shouldYieldNow(false, max_i, min_i, 0, 1));

    var flag = std.atomic.Value(bool).init(false);
    var mail = std.atomic.Value(i64).init(2_000);
    try std.testing.expect(!steerYieldDue(&flag, &mail, 1_000, 2_999, 1_000));
    try std.testing.expect(steerYieldDue(&flag, &mail, 1_000, 3_000, 1_000));
    try std.testing.expect(steerYieldDue(null, &mail, 1_000, 3_000, 1_000));
    flag.store(true, .seq_cst);
    try std.testing.expect(steerYieldDue(&flag, &mail, 1_000, 2_000, 1_000));
    mail.store(0, .seq_cst);
    try std.testing.expect(!steerYieldDue(null, &mail, 1_000, 10_000, 1_000));
}

test "shouldYieldNow fixed-seed fuzz matches saturating reference without overflow" {
    const corners = [_]i64{ std.math.minInt(i64), std.math.minInt(i64) + 1, -1, 0, 1, 999, 1_000, std.math.maxInt(i64) - 1, std.math.maxInt(i64) };
    var prng = std.Random.DefaultPrng.init(0x1a2b_3c4d_5e6f_0001);
    const rng = prng.random();
    const pick = struct {
        fn val(r: std.Random) i64 {
            return if (r.uintLessThan(u8, 4) == 0) corners[r.uintLessThan(usize, corners.len)] else r.int(i64);
        }
    }.val;
    for (0..4096) |_| {
        const user = rng.boolean();
        const mail = pick(rng);
        const started = pick(rng);
        const now = pick(rng);
        const grace = pick(rng);
        const got = shouldYieldNow(user, mail, started, now, grace);
        const expected = now -| started >= grace and (user or (mail > 0 and now -| mail >= grace));
        try std.testing.expectEqual(expected, got);
        if (got) {
            try std.testing.expect(shouldYieldNow(true, mail, started, now, grace));
            try std.testing.expect(shouldYieldNow(user, mail, started, now, grace -| 1));
            try std.testing.expect(shouldYieldNow(user, mail, started, now +| 1, grace));
            try std.testing.expect(shouldYieldNow(user, mail, started -| 1, now, grace));
            if (mail > 1) try std.testing.expect(shouldYieldNow(user, mail - 1, started, now, grace));
        } else {
            try std.testing.expect(!shouldYieldNow(user, mail, started, now, grace +| 1));
            try std.testing.expect(!shouldYieldNow(user, mail, started, now -| 1, grace));
            try std.testing.expect(!shouldYieldNow(user, mail, started +| 1, now, grace));
            if (mail > 0 and mail < std.math.maxInt(i64)) try std.testing.expect(!shouldYieldNow(user, mail + 1, started, now, grace));
        }
    }
}

test "the steering grace falls back to the default for a bad test value" {
    try std.testing.expectEqual(default_steer_yield_grace_ms, steerYieldGraceFromValue(null));
    try std.testing.expectEqual(default_steer_yield_grace_ms, steerYieldGraceFromValue(""));
    try std.testing.expectEqual(default_steer_yield_grace_ms, steerYieldGraceFromValue("-5"));
    try std.testing.expectEqual(default_steer_yield_grace_ms, steerYieldGraceFromValue("abc"));
    try std.testing.expectEqual(@as(i64, 0), steerYieldGraceFromValue("0"));
    try std.testing.expectEqual(@as(i64, 2_500), steerYieldGraceFromValue("2500"));
}

test "captured managed execution exposes full output only by opaque replay handle" {
    if (comptime builtin.target.os.tag == .wasi) return;
    const alloc = std.testing.allocator;
    var runtime = Runtime.init(alloc);
    defer runtime.deinit();
    var input = StartCapturedInput{
        .execution_id = "managed-large-output",
        .command = "i=0; while [ $i -lt 100 ]; do printf 'chunk-%03d\\n' \"$i\"; i=$((i+1)); done",
        .cwd = "/tmp",
        .environment = .legacy,
        .authority = undefined,
        .max_output_bytes = 64,
        .timeout_ms = state_wait_ms,
        .command_artifact_dir = null,
        .yield_time_ms = 0,
    };
    input.authority = testAuthority(input);
    var started = try runtime.startCaptured(alloc, input);
    defer started.deinit(alloc);
    try runtime.commitDelivery(started.snapshot.execution_id, started.reservation_id);
    var completed = try runtime.wait(alloc, input.execution_id, state_wait_ms, null);
    defer completed.deinit(alloc);
    try std.testing.expect(completed.snapshot.output_truncated);
    const handle = completed.snapshot.output_file orelse return error.TestExpectedEqual;
    try std.testing.expect(std.Io.Dir.path.dirname(handle) == null);
    try runtime.commitDelivery(completed.snapshot.execution_id, completed.reservation_id);

    var reader = try command_replay_store.Reader.openEphemeralHandle(
        alloc,
        runtime.replayStore(),
        handle,
    );
    defer reader.deinit();
    var replay: std.ArrayList(u8) = .empty;
    defer replay.deinit(alloc);
    while (try reader.next(alloc)) |frame| {
        defer alloc.free(frame.payload);
        try replay.appendSlice(alloc, frame.payload);
    }
    try std.testing.expect(std.mem.find(u8, replay.items, "chunk-099") != null);
}

test "managed execution retains thirty two authority free terminal snapshots" {
    const alloc = std.testing.allocator;
    var runtime = Runtime.init(alloc);
    defer runtime.deinit();
    var ids: [contract.max_tombstones + 1][32]u8 = undefined;
    var id_lengths: [ids.len]usize = undefined;
    for (0..ids.len) |index| {
        const id = try std.mem.print(&ids[index], "tty-tombstone-{d}", .{index});
        id_lengths[index] = id.len;
        var prepared = try runtime.registerTty(alloc, .{
            .execution_id = id,
            .command = "true",
            .state = .{ .completed = .{ .exit_code = 0 } },
            .max_output_bytes = 64,
            .published_running = true,
        });
        defer prepared.deinit(alloc);
        try runtime.commitDelivery(
            prepared.snapshot.execution_id,
            prepared.reservation_id,
        );
    }
    try std.testing.expectError(
        error.ExecutionNotFound,
        runtime.retainedTerminalSnapshot(alloc, ids[0][0..id_lengths[0]]),
    );
    var retained = (try runtime.retainedTerminalSnapshot(
        alloc,
        ids[ids.len - 1][0..id_lengths[id_lengths.len - 1]],
    )).?;
    defer retained.deinit(alloc);
    try std.testing.expect(retained.snapshot.state != .running);
    try runtime.commitDelivery(
        retained.snapshot.execution_id,
        retained.reservation_id,
    );
}

test "delivery reservation pins a tombstone across capacity eviction" {
    const alloc = std.testing.allocator;
    var runtime = Runtime.init(alloc);
    defer runtime.deinit();
    var ids: [contract.max_tombstones + 1][32]u8 = undefined;
    var lengths: [ids.len]usize = undefined;
    for (0..contract.max_tombstones) |index| {
        const id = try std.mem.print(&ids[index], "tty-pinned-{d}", .{index});
        lengths[index] = id.len;
        var prepared = try runtime.registerTty(alloc, .{
            .execution_id = id,
            .command = "true",
            .state = .{ .completed = .{ .exit_code = 0 } },
            .max_output_bytes = 64,
            .published_running = true,
        });
        defer prepared.deinit(alloc);
        try runtime.commitDelivery(
            prepared.snapshot.execution_id,
            prepared.reservation_id,
        );
    }

    var reserved = (try runtime.retainedTerminalSnapshot(
        alloc,
        ids[0][0..lengths[0]],
    )).?;
    defer reserved.deinit(alloc);
    const pinned = runtime.acquireEntryForReservation(
        reserved.reservation_id,
    ) orelse return error.TestExpectedEqual;
    defer runtime.releaseEntry(pinned);

    const replacement_id = try std.mem.print(
        &ids[contract.max_tombstones],
        "tty-pinned-{d}",
        .{contract.max_tombstones},
    );
    lengths[contract.max_tombstones] = replacement_id.len;
    var replacement = try runtime.registerTty(alloc, .{
        .execution_id = replacement_id,
        .command = "true",
        .state = .{ .completed = .{ .exit_code = 0 } },
        .max_output_bytes = 64,
        .published_running = true,
    });
    defer replacement.deinit(alloc);
    try runtime.commitDelivery(
        replacement.snapshot.execution_id,
        replacement.reservation_id,
    );

    try runtime.commitEntryDelivery(pinned, reserved.reservation_id);
    var retained = (try runtime.retainedTerminalSnapshot(
        alloc,
        ids[0][0..lengths[0]],
    )).?;
    defer retained.deinit(alloc);
    try runtime.commitDelivery(
        retained.snapshot.execution_id,
        retained.reservation_id,
    );
    try std.testing.expectError(
        error.ExecutionNotFound,
        runtime.retainedTerminalSnapshot(
            alloc,
            ids[1][0..lengths[1]],
        ),
    );
}

test "prior_output_truncated persists across delivery, incomplete refresh, and tombstones" {
    const alloc = std.testing.allocator;
    var runtime = Runtime.init(alloc);
    defer runtime.deinit();

    // Unknown IDs are ignored.
    runtime.markOutputTruncated("missing-execution");

    // markOutputTruncated survives delivery commit into tombstone.
    {
        var p1 = try runtime.registerTty(alloc, .{
            .execution_id = "tty-mark-trunc",
            .command = "tty-mark",
            .state = .running,
            .output = "part1\n",
            .max_output_bytes = 4096,
            .published_running = true,
        });
        defer p1.deinit(alloc);
        try std.testing.expect(!p1.snapshot.prior_output_truncated);
        runtime.markOutputTruncated("tty-mark-trunc");
        try runtime.commitDelivery(p1.snapshot.execution_id, p1.reservation_id);

        var p2 = try runtime.updateTty(alloc, .{
            .execution_id = "tty-mark-trunc",
            .command = "tty-mark",
            .state = .{ .completed = .{ .exit_code = 0 } },
            .output = "part2\n",
            .max_output_bytes = 4096,
            .published_running = true,
        });
        defer p2.deinit(alloc);
        try std.testing.expect(!p2.snapshot.output_truncated);
        try std.testing.expect(p2.snapshot.prior_output_truncated);
        try std.testing.expect(p2.snapshot.output_file != null);
        try runtime.commitDelivery(p2.snapshot.execution_id, p2.reservation_id);

        var retained = (try runtime.retainedTerminalSnapshot(alloc, "tty-mark-trunc")).?;
        defer retained.deinit(alloc);
        try std.testing.expect(retained.snapshot.prior_output_truncated);
        try std.testing.expect(retained.snapshot.output_file != null);
        try runtime.commitDelivery(retained.snapshot.execution_id, retained.reservation_id);
    }

    // applyTtyUpdateLocked with output_incomplete sets prior_output_truncated.
    {
        var p1 = try runtime.registerTty(alloc, .{
            .execution_id = "tty-incomplete-trunc",
            .command = "tty-incomplete",
            .state = .running,
            .output = "ok\n",
            .max_output_bytes = 4096,
            .published_running = true,
        });
        defer p1.deinit(alloc);
        try runtime.commitDelivery(p1.snapshot.execution_id, p1.reservation_id);

        try runtime.refreshTty(.{
            .execution_id = "tty-incomplete-trunc",
            .command = "tty-incomplete",
            .state = .running,
            .output = "gap\n",
            .output_incomplete = true,
            .max_output_bytes = 4096,
            .published_running = true,
        });

        var p2 = try runtime.updateTty(alloc, .{
            .execution_id = "tty-incomplete-trunc",
            .command = "tty-incomplete",
            .state = .{ .completed = .{ .exit_code = 0 } },
            .output = "end\n",
            .max_output_bytes = 4096,
            .published_running = true,
        });
        defer p2.deinit(alloc);
        try std.testing.expect(p2.snapshot.prior_output_truncated);
        try runtime.commitDelivery(p2.snapshot.execution_id, p2.reservation_id);
    }
}

test "terminal tombstone retains raw output behind an opaque replay handle" {
    const alloc = std.testing.allocator;
    var runtime = Runtime.init(alloc);
    defer runtime.deinit();
    var prepared = try runtime.registerTty(alloc, .{
        .execution_id = "tty-replay",
        .command = "full-screen-command",
        .state = .{ .completed = .{ .exit_code = 0 } },
        .output = "current screen",
        .replay_output = "raw-frame-one\nraw-frame-two\n",
        .max_output_bytes = 8,
        .published_running = true,
    });
    defer prepared.deinit(alloc);
    const handle = prepared.snapshot.output_file orelse
        return error.TestExpectedEqual;
    try std.testing.expect(prepared.snapshot.output_truncated);
    try runtime.commitDelivery(
        prepared.snapshot.execution_id,
        prepared.reservation_id,
    );
    var reader = try command_replay_store.Reader.openEphemeralHandle(
        alloc,
        runtime.replayStore(),
        handle,
    );
    defer reader.deinit();
    const frame = (try reader.next(alloc)) orelse return error.TestExpectedEqual;
    defer alloc.free(frame.payload);
    try std.testing.expectEqualStrings(
        "raw-frame-one\nraw-frame-two\n",
        frame.payload,
    );
}

test "terminal tombstone releases consumed replay authority" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(
        io_mod.getIo(),
        "session",
        std.Io.File.Permissions.fromMode(0o700),
    );
    var session_dir = try tmp.dir.openDir(io_mod.getIo(), "session", .{
        .iterate = true,
        .follow_symlinks = false,
    });
    defer session_dir.close(io_mod.getIo());
    const display_path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "session");
    defer alloc.free(display_path);
    var capability = try session_child_store.SessionChildCapability.initForTesting(
        alloc,
        session_dir,
        display_path,
        .writable,
        .{},
    );
    defer capability.deinit();

    var runtime = Runtime.init(alloc);
    defer runtime.deinit();
    var prepared = try runtime.registerTty(alloc, .{
        .execution_id = "tty-saved-replay",
        .command = "saved-replay-command",
        .state = .{ .completed = .{ .exit_code = 0 } },
        .output = "current screen",
        .replay_output = "durable raw output\n",
        .max_output_bytes = 64,
        .published_running = true,
        .replay_capability = &capability,
    });
    defer prepared.deinit(alloc);
    const handle = prepared.snapshot.output_file orelse
        return error.TestExpectedEqual;
    try runtime.commitDelivery(
        prepared.snapshot.execution_id,
        prepared.reservation_id,
    );

    const entry = runtime.acquireEntry(prepared.snapshot.execution_id) orelse
        return error.TestExpectedEqual;
    defer runtime.releaseEntry(entry);
    try std.testing.expect(entry.backend_state == .tombstone);
    try std.testing.expect(entry.replay_capture == null);
    try std.testing.expect(entry.replay_capability == null);

    var reader = try command_replay_store.Reader.openHandle(
        alloc,
        &capability,
        handle,
    );
    defer reader.deinit();
    const frame = (try reader.next(alloc)) orelse return error.TestExpectedEqual;
    defer alloc.free(frame.payload);
    try std.testing.expectEqualStrings("durable raw output\n", frame.payload);
}

test "TTY cursor advances monotonically and delivers each delta once" {
    const alloc = std.testing.allocator;
    var runtime = Runtime.init(alloc);
    defer runtime.deinit();
    var started = try runtime.registerTty(alloc, .{
        .execution_id = "tty-cursor",
        .command = "interactive",
        .state = .running,
        .next_cursor = .{ .segment = 1, .offset = 5 },
        .max_output_bytes = 64,
        .published_running = true,
    });
    defer started.deinit(alloc);
    try runtime.commitDelivery(
        started.snapshot.execution_id,
        started.reservation_id,
    );
    try std.testing.expectEqual(@as(?[]u8, null), try runtime.captured_command_alloc(alloc, "tty-cursor"));

    try runtime.refreshTty(.{
        .execution_id = "tty-cursor",
        .command = "interactive",
        .state = .running,
        .output = "ab",
        .replay_output = "ab",
        .next_cursor = .{ .segment = 1, .offset = 7 },
        .max_output_bytes = 64,
        .published_running = true,
    });
    var delivered = try runtime.updateTty(alloc, .{
        .execution_id = "tty-cursor",
        .command = "interactive",
        .state = .running,
        .next_cursor = .{ .segment = 1, .offset = 7 },
        .max_output_bytes = 64,
        .published_running = true,
    });
    defer delivered.deinit(alloc);
    try std.testing.expectEqualStrings("ab", delivered.snapshot.output_delta);
    try runtime.commitDelivery(
        delivered.snapshot.execution_id,
        delivered.reservation_id,
    );
    try std.testing.expectEqual(
        TtyCursor{ .segment = 1, .offset = 7 },
        runtime.ttyCursorFor("tty-cursor").?,
    );
    try std.testing.expectError(error.InvalidTtyCursor, runtime.refreshTty(.{
        .execution_id = "tty-cursor",
        .command = "interactive",
        .state = .running,
        .next_cursor = .{ .segment = 1, .offset = 6 },
        .max_output_bytes = 64,
        .published_running = true,
    }));
}

/// An entry with only what the output buffer uses.
fn testOutputEntry(runtime: *Runtime, max_output_bytes: usize) Entry {
    return .{
        .runtime = runtime,
        .arena = undefined,
        .execution_id = "output-test",
        .command = "true",
        .cwd = "/tmp",
        .environment = .legacy,
        .max_output_bytes = max_output_bytes,
        .timeout_ms = null,
        .command_artifact_dir = null,
        .backend_kind = .captured,
        .persistence_kind = .process,
        .backend_state = .tombstone,
    };
}

fn expectOutputDelta(entry: *const Entry, expected: []const u8) !void {
    const delta = (try entry.outputDeltaAlloc(std.testing.allocator)).bytes;
    defer std.testing.allocator.free(delta);
    try std.testing.expectEqualStrings(expected, delta);
}

const TestDeltaParts = struct { head: []const u8, omitted: ?u64, tail: []const u8 };

/// Splits a delta of output with no line breaks at its marker.
fn splitTestDelta(delta: []const u8) !TestDeltaParts {
    const open = "[... ";
    const close = " bytes truncated ...]\n";
    const at = std.mem.find(u8, delta, open) orelse return .{ .head = delta, .omitted = null, .tail = "" };
    const count_end = std.mem.findPos(u8, delta, at, close) orelse return error.TestUnexpectedDelta;
    var head = delta[0..at];
    if (std.mem.endsWith(u8, head, "\n")) head = head[0 .. head.len - 1];
    return .{
        .head = head,
        .omitted = try std.fmt.parseInt(u64, delta[at + open.len .. count_end], 10),
        .tail = delta[count_end + close.len ..],
    };
}

test "command output under the limit is kept whole" {
    var runtime = Runtime.init(std.testing.allocator);
    defer runtime.deinit();
    var entry = testOutputEntry(&runtime, 16);
    defer entry.output.deinit(std.testing.allocator);
    try entry.appendBoundedOutput("abc");
    try entry.appendBoundedOutput("");
    try entry.appendBoundedOutput("defghijklmnop");
    try std.testing.expect(!entry.output_truncated);
    try std.testing.expectEqual(@as(u64, 16), entry.pendingOutputBytes());
    try expectOutputDelta(&entry, "abcdefghijklmnop");
}

test "command output over the limit keeps its head and newest tail for any chunk size" {
    const stream = "0123456789ABCDEF";
    for (1..stream.len + 1) |chunk_len| {
        var runtime = Runtime.init(std.testing.allocator);
        defer runtime.deinit();
        var entry = testOutputEntry(&runtime, 10);
        defer entry.output.deinit(std.testing.allocator);
        var start: usize = 0;
        while (start < stream.len) : (start += chunk_len) {
            try entry.appendBoundedOutput(stream[start..@min(stream.len, start + chunk_len)]);
        }
        try std.testing.expect(entry.output_truncated);
        try std.testing.expectEqual(@as(usize, 10), entry.output.items.len);
        try std.testing.expectEqual(@as(u64, stream.len), entry.pendingOutputBytes());
        try expectOutputDelta(&entry, "01234\n[... 6 bytes truncated ...]\nBCDEF");
    }
}

test "terminal snapshot with empty delta after prior overflow clears output_truncated while keeping prior_output_truncated" {
    if (comptime builtin.target.os.tag == .wasi or builtin.target.os.tag == .windows) return;
    const alloc = std.testing.allocator;
    const zio = io_mod.getIo();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cwd = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(cwd);

    var runtime = Runtime.init(alloc);
    defer runtime.deinit();

    const burst_len: usize = 201;
    const Progress = struct {
        seen: std.atomic.Value(usize) = .init(0),
        burst: std.Io.Event = .unset,

        fn onChunk(
            raw: *anyopaque,
            _: ?@import("../shared/types.zig").ToolLifecycleId,
            _: command_contract.CommandOutputStream,
            chunk: []const u8,
        ) !void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            if (self.seen.fetchAdd(chunk.len, .acq_rel) + chunk.len >= burst_len) {
                self.burst.set(io_mod.getIo());
            }
        }
    };
    var progress: Progress = .{};

    var input = StartCapturedInput{
        .execution_id = "empty-stop-after-overflow",
        .command = "mkfifo gate && dd if=/dev/zero bs=200 count=1 2>/dev/null | tr '\\0' 'x' && printf '\\n' && { read -r _ < gate || true; }",
        .cwd = cwd,
        .environment = .legacy,
        .authority = undefined,
        .max_output_bytes = 64,
        .timeout_ms = state_wait_ms,
        .command_artifact_dir = null,
        .output_chunk_ctx = &progress,
        .on_output_chunk = Progress.onChunk,
        .yield_time_ms = 0,
    };
    input.authority = testAuthority(input);
    var started = try runtime.startCaptured(alloc, input);
    defer started.deinit(alloc);
    try progress.burst.waitTimeout(zio, .{ .duration = .{ .raw = .fromMilliseconds(state_wait_ms), .clock = .awake } });
    try runtime.commitDelivery(started.snapshot.execution_id, started.reservation_id);

    var mid = try runtime.wait(alloc, input.execution_id, 0, null);
    defer mid.deinit(alloc);
    const started_kept: u64 = if (started.snapshot.output_gap) |g|
        @as(u64, g.head_len) + @as(u64, started.snapshot.output_delta.len - g.tail_start)
    else
        started.snapshot.output_delta.len;
    const mid_kept: u64 = if (mid.snapshot.output_gap) |g|
        @as(u64, g.head_len) + @as(u64, mid.snapshot.output_delta.len - g.tail_start)
    else
        mid.snapshot.output_delta.len;
    const total_omitted = (if (started.snapshot.output_gap) |g| g.omitted_bytes else 0) +
        (if (mid.snapshot.output_gap) |g| g.omitted_bytes else 0);
    try std.testing.expectEqual(@as(u64, burst_len), started_kept + mid_kept + total_omitted);
    try std.testing.expect(total_omitted > 0);
    try runtime.commitDelivery(mid.snapshot.execution_id, mid.reservation_id);

    var stopped = try runtime.stop(alloc, input.execution_id, false);
    defer stopped.deinit(alloc);
    try std.testing.expectEqualStrings("", stopped.snapshot.output_delta);
    try std.testing.expectEqual(false, stopped.snapshot.output_truncated);
    try std.testing.expectEqual(true, stopped.snapshot.prior_output_truncated);
    try std.testing.expectEqual(true, stopped.snapshot.output_file != null);
    try runtime.commitDelivery(stopped.snapshot.execution_id, stopped.reservation_id);
}

test "monitor output gap distinguishes a whole tail line from a clipped line for every chunk size" {
    const alloc = std.testing.allocator;
    var runtime = Runtime.init(alloc);
    defer runtime.deinit();
    for ([_][]const u8{ "DONE LATER\nNOT DONE\n", "DONE LATER\nDONE\n" }) |stream| {
        for (1..stream.len + 1) |size| {
            var entry = testOutputEntry(&runtime, 10);
            defer entry.output.deinit(alloc);
            var pos: usize = 0;
            while (pos < stream.len) : (pos += size) try entry.appendBoundedOutput(stream[pos..@min(stream.len, pos + size)]);
            const delta = try entry.outputDeltaAlloc(alloc);
            defer alloc.free(delta.bytes);
            const gap = delta.gap.?;
            try std.testing.expectEqualStrings("DONE ", delta.bytes[0..gap.head_len]);
            try std.testing.expectEqualStrings("DONE\n", delta.bytes[gap.tail_start..]);
            try std.testing.expectEqual(stream[stream.len - 6] == '\n', gap.tail_starts_line);
        }
    }
}

test "command output head and tail are cut on UTF-8 boundaries" {
    var runtime = Runtime.init(std.testing.allocator);
    defer runtime.deinit();
    var entry = testOutputEntry(&runtime, 10);
    defer entry.output.deinit(std.testing.allocator);
    // The head's fifth byte starts "é", and the tail's first two bytes end "€".
    try entry.appendBoundedOutput("abcd\xc3\xa9XYZ\xe2\x82\xaclmn");
    const delta = (try entry.outputDeltaAlloc(std.testing.allocator)).bytes;
    defer std.testing.allocator.free(delta);
    try std.testing.expectEqualStrings("abcd\n[... 8 bytes truncated ...]\nlmn", delta);
    try std.testing.expect(std.unicode.utf8ValidateSlice(delta));
}

test "a delivery that ends in the head, the gap, or the tail keeps exactly the later output" {
    const alloc = std.testing.allocator;
    var runtime = Runtime.init(alloc);
    defer runtime.deinit();

    // Ends in the head: the output overflows while the delivery is pending.
    var head = testOutputEntry(&runtime, 10);
    defer head.output.deinit(alloc);
    try head.appendBoundedOutput("abc");
    const head_delivered = head.pendingOutputBytes();
    try head.appendBoundedOutput("defghijklmnop");
    try head.removeDeliveredOutput(head_delivered);
    try std.testing.expectEqual(@as(u64, 13), head.pendingOutputBytes());
    try expectOutputDelta(&head, "de\n[... 6 bytes truncated ...]\nlmnop");

    // Ends in the gap: more bytes were dropped than the tail held.
    var gap = testOutputEntry(&runtime, 10);
    defer gap.output.deinit(alloc);
    try gap.appendBoundedOutput("0123456789ABCDEF");
    const gap_delivered = gap.pendingOutputBytes();
    try gap.appendBoundedOutput("ghijklm");
    try gap.removeDeliveredOutput(gap_delivered);
    try std.testing.expectEqual(@as(u64, 7), gap.pendingOutputBytes());
    try expectOutputDelta(&gap, "[... 2 bytes truncated ...]\nijklm");

    // Ends in the tail: nothing after the delivery was dropped.
    var tail = testOutputEntry(&runtime, 10);
    defer tail.output.deinit(alloc);
    try tail.appendBoundedOutput("0123456789ABCDEF");
    const tail_delivered = tail.pendingOutputBytes();
    try tail.appendBoundedOutput("gh");
    try tail.removeDeliveredOutput(tail_delivered);
    try std.testing.expectEqual(@as(u64, 2), tail.pendingOutputBytes());
    try std.testing.expectEqual(@as(u64, 0), tail.output_dropped);
    try expectOutputDelta(&tail, "gh");

    try std.testing.expectError(error.InvalidOutputRange, tail.removeDeliveredOutput(3));
}

test "command output deliveries neither repeat nor skip bytes when output, delivery, and cancel interleave" {
    const alloc = std.testing.allocator;
    var prng = std.Random.DefaultPrng.init(0x5eed_0f_0a7);
    const random = prng.random();
    for ([_]usize{ 1, 2, 7, 10, 33 }) |max| {
        var runtime = Runtime.init(alloc);
        defer runtime.deinit();
        var entry = testOutputEntry(&runtime, max);
        defer entry.output.deinit(alloc);
        var stream: std.ArrayList(u8) = .empty;
        defer stream.deinit(alloc);
        var committed: u64 = 0;
        var pending: ?u64 = null;
        for (0..2000) |_| {
            switch (random.uintLessThan(u8, 4)) {
                0, 1 => {
                    var chunk: [80]u8 = undefined;
                    const chunk_len = random.uintAtMost(usize, @min(chunk.len, 3 * max));
                    for (chunk[0..chunk_len]) |*byte| byte.* = 'a' + random.uintLessThan(u8, 26);
                    try stream.appendSlice(alloc, chunk[0..chunk_len]);
                    try entry.appendBoundedOutput(chunk[0..chunk_len]);
                },
                2 => if (pending) |end| {
                    try entry.removeDeliveredOutput(end - committed);
                    committed = end;
                    pending = null;
                } else {
                    const end = committed + entry.pendingOutputBytes();
                    const delta = (try entry.outputDeltaAlloc(alloc)).bytes;
                    defer alloc.free(delta);
                    const delivered = stream.items[@intCast(committed)..@intCast(end)];
                    const parts = try splitTestDelta(delta);
                    if (parts.omitted) |omitted| {
                        try std.testing.expectEqual(@as(u64, delivered.len), parts.head.len + omitted + parts.tail.len);
                        try std.testing.expectEqualStrings(delivered[0..parts.head.len], parts.head);
                        try std.testing.expectEqualStrings(delivered[delivered.len - parts.tail.len ..], parts.tail);
                        try std.testing.expect(parts.head.len <= (max + 1) / 2);
                        try std.testing.expect(parts.head.len + parts.tail.len <= max);
                    } else {
                        try std.testing.expectEqualStrings(delivered, delta);
                    }
                    pending = end;
                },
                // A delivery the caller drops is shown again with the next one.
                else => pending = null,
            }
            try std.testing.expect(entry.output.items.len <= max);
            try std.testing.expectEqual(@as(u64, stream.items.len) - committed, entry.pendingOutputBytes());
        }
    }
}

test "terminal output keeps its head and tail through restore, refresh, and delivery" {
    const alloc = std.testing.allocator;
    var runtime = Runtime.init(alloc);
    defer runtime.deinit();
    var restored = try runtime.registerTty(alloc, .{
        .execution_id = "tty-head-tail",
        .command = "interactive",
        .state = .running,
        .output = "0123456789ABCDEF",
        .max_output_bytes = 10,
        .published_running = true,
    });
    defer restored.deinit(alloc);
    try std.testing.expect(restored.snapshot.output_truncated);
    try std.testing.expectEqualStrings("01234\n[... 6 bytes truncated ...]\nBCDEF", restored.snapshot.output_delta);

    // Output that arrives before the delivery commits comes in the next one.
    try runtime.refreshTty(.{
        .execution_id = "tty-head-tail",
        .command = "interactive",
        .state = .running,
        .output = "gh",
        .max_output_bytes = 10,
        .published_running = true,
    });
    try runtime.commitDelivery(restored.snapshot.execution_id, restored.reservation_id);
    var next = try runtime.updateTty(alloc, .{
        .execution_id = "tty-head-tail",
        .command = "interactive",
        .state = .running,
        .max_output_bytes = 10,
        .published_running = true,
    });
    defer next.deinit(alloc);
    try std.testing.expectEqualStrings("gh", next.snapshot.output_delta);
    try std.testing.expect(!next.snapshot.output_truncated);
    try runtime.commitDelivery(next.snapshot.execution_id, next.reservation_id);
}

test "caller defer releases reserved TTY admission once and concurrent reservation stays valid on failure" {
    const alloc = std.testing.allocator;
    {
        var runtime = Runtime.init(alloc);
        defer runtime.deinit();

        try runtime.reserveTtyCapacity();
        var capacity_reserved = true;
        defer if (capacity_reserved) runtime.releaseTtyCapacity();
        try std.testing.expectEqual(@as(usize, 1), runtime.pending_admissions);
        try std.testing.expect(runtime.hasRunningExecution());

        if (runtime.registerTty(alloc, .{
            .execution_id = "tty-reserved-init-fail",
            .command = "interactive",
            .state = .running,
            .max_output_bytes = 64,
            .published_running = true,
            .capacity_reserved = true,
            .next_cursor = .{ .segment = 0, .offset = 0 },
        })) |prepared_value| {
            var prepared = prepared_value;
            prepared.deinit(alloc);
            capacity_reserved = false;
            return error.TestExpectedEqual;
        } else |err| {
            try std.testing.expectEqual(error.InvalidTtyCursor, err);
        }

        // Caller's defer (as in src/tools/shell/shell.zig) must release the
        // reservation once, leaving pending_admissions at 0 and idle false.
        if (capacity_reserved) {
            runtime.releaseTtyCapacity();
            capacity_reserved = false;
        }
        try std.testing.expectEqual(@as(usize, 0), runtime.pending_admissions);
        try std.testing.expect(!runtime.hasRunningExecution());
    }

    {
        var runtime = Runtime.init(alloc);
        defer runtime.deinit();

        try runtime.reserveTtyCapacity();
        var first_reserved = true;
        defer if (first_reserved) runtime.releaseTtyCapacity();

        try runtime.reserveTtyCapacity();
        var second_reserved = true;
        defer if (second_reserved) runtime.releaseTtyCapacity();
        try std.testing.expectEqual(@as(usize, 2), runtime.pending_admissions);

        // First caller fails in registerTty and releases its own reservation once.
        try std.testing.expectError(
            error.InvalidTtyCursor,
            runtime.registerTty(alloc, .{
                .execution_id = "tty-first-fail",
                .command = "interactive",
                .state = .running,
                .max_output_bytes = 64,
                .published_running = true,
                .capacity_reserved = true,
                .next_cursor = .{ .segment = 0, .offset = 0 },
            }),
        );
        if (first_reserved) {
            runtime.releaseTtyCapacity();
            first_reserved = false;
        }
        try std.testing.expectEqual(@as(usize, 1), runtime.pending_admissions);

        // Second concurrent start must still hold its reservation and register.
        var second = try runtime.registerTty(alloc, .{
            .execution_id = "tty-second-ok",
            .command = "interactive",
            .state = .running,
            .max_output_bytes = 64,
            .published_running = true,
            .capacity_reserved = true,
        });
        second_reserved = false;
        defer second.deinit(alloc);
        try std.testing.expectEqual(@as(usize, 0), runtime.pending_admissions);
        try std.testing.expect(runtime.hasRunningExecution());
    }
}

test "a managed rebuild keeps a placed command's placement, profile, and launch" {
    var owned_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer owned_state.deinit();
    const owned = owned_state.allocator();

    const provider = [_][]const u8{"/opt/fx/vercel.sh"};
    const provider_args = [_][]const u8{ "--scope", "team" };
    const env = [_][]const u8{"CI_TOKEN_1"};
    const media_args = [_][]const u8{"--gpu"};
    const launch_value: sandbox_launch.Launch = .{
        .provider = &provider,
        .provider_args = &provider_args,
        .state_dir = "/Users/example/.fx/sandbox/state",
        .workspace_root = "/Users/example/repo",
        .env = &env,
        .profiles = &.{.{ .name = "media", .args = &media_args }},
        .grace_ms = 2500,
    };
    const admitted: command_admission.CommandContext = .{
        .command = "convert a b",
        .resolved_cwd = "/Users/example/repo",
        .target_os = builtin.target.os.tag,
        .placement = .isolated,
        .placement_profile = "media",
        .sandbox = &launch_value,
    };
    const authority: command_admission.CommandExecutionAuthority = .{ .shell_allowed = .{
        .fingerprint = .init(admitted),
        .source = .yolo,
    } };
    const input: StartCapturedInput = .{
        .execution_id = "placed",
        .command = "convert a b",
        .cwd = "/Users/example/repo",
        .environment = .legacy,
        .authority = authority,
        .sandbox = &launch_value,
        .max_output_bytes = 1024,
        .timeout_ms = null,
        .command_artifact_dir = null,
    };

    const rebuilt = try entryCommandContext(owned, input, input.command, input.cwd, input.environment);
    try std.testing.expectEqual(command_environment.Placement.isolated, rebuilt.placement);
    try std.testing.expectEqualStrings("media", rebuilt.placement_profile.?);
    const run = rebuilt.sandbox orelse return error.TestExpectedLaunch;
    try std.testing.expect(run != &launch_value);
    try std.testing.expectEqualStrings("/opt/fx/vercel.sh", run.provider[0]);
    try std.testing.expectEqualStrings("team", run.provider_args[1]);
    try std.testing.expectEqualStrings("/Users/example/.fx/sandbox/state", run.state_dir);
    try std.testing.expectEqualStrings("/Users/example/repo", run.workspace_root);
    try std.testing.expectEqualStrings("CI_TOKEN_1", run.env[0]);
    try std.testing.expectEqualStrings("media", run.profiles[0].name);
    try std.testing.expectEqualStrings("--gpu", run.profiles[0].args[0]);
    try std.testing.expectEqual(@as(u32, 2500), run.grace_ms);

    // The rebuilt context matches the admitted fingerprint, so the route keeps the
    // placement and runs the provider invocation.
    try std.testing.expect(admittedFingerprint(authority).matches(rebuilt));
    const route = try execution_router.prepareAuthorizedRoute(owned, rebuilt, authority);
    try std.testing.expect(route == .approved_shell);
    const run_command = route.approved_shell.run_command orelse return error.TestExpectedInvocation;
    try std.testing.expect(std.mem.find(u8, run_command, "--profile media --gpu -- 'convert a b'") != null);
}

test "a managed rebuild without a launch refuses a placed command instead of running it here" {
    var owned_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer owned_state.deinit();
    const owned = owned_state.allocator();
    const admitted: command_admission.CommandContext = .{
        .command = "zig build test",
        .resolved_cwd = "/Users/example/repo",
        .target_os = builtin.target.os.tag,
        .placement = .remote,
    };
    const authority: command_admission.CommandExecutionAuthority = .{ .shell_allowed = .{
        .fingerprint = .init(admitted),
        .source = .yolo,
    } };
    const input: StartCapturedInput = .{
        .execution_id = "placed-no-launch",
        .command = "zig build test",
        .cwd = "/Users/example/repo",
        .environment = .legacy,
        .authority = authority,
        .max_output_bytes = 1024,
        .timeout_ms = null,
        .command_artifact_dir = null,
    };
    const rebuilt = try entryCommandContext(owned, input, input.command, input.cwd, input.environment);
    try std.testing.expectEqual(command_environment.Placement.remote, rebuilt.placement);
    try std.testing.expect(rebuilt.sandbox == null);
    try std.testing.expectError(
        error.SandboxUnavailable,
        execution_router.prepareAuthorizedRoute(owned, rebuilt, authority),
    );
}

fn expectStartCapturedError(
    runtime: *Runtime,
    alloc: Allocator,
    input: StartCapturedInput,
    expected: anyerror,
) !void {
    if (runtime.startCaptured(alloc, input)) |started_value| {
        var started = started_value;
        started.deinit(alloc);
        return error.TestExpectedError;
    } else |err| {
        try std.testing.expectEqual(expected, err);
    }
}

fn makeAuthority(
    admitted: command_admission.CommandContext,
    direct: bool,
) command_admission.CommandExecutionAuthority {
    return if (direct)
        .{ .direct_only = .init(admitted) }
    else
        .{ .shell_allowed = .{ .fingerprint = .init(admitted), .source = .yolo } };
}

test "startCaptured accepts matching direct and shell authority fingerprints" {
    if (comptime builtin.target.os.tag == .wasi or builtin.target.os.tag == .windows) return error.SkipZigTest;
    const alloc = testing_allocator.no_resize;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const cwd = try io_mod.dirRealpathAlloc(arena_state.allocator(), tmp.dir, ".");

    var runtime = Runtime.init(alloc);
    defer runtime.deinit();

    for ([_]struct { id: []const u8, direct: bool }{
        .{ .id = "match-direct", .direct = true },
        .{ .id = "match-shell", .direct = false },
    }) |case| {
        const admitted: command_admission.CommandContext = .{
            .command = "pwd",
            .resolved_cwd = cwd,
            .target_os = builtin.target.os.tag,
            .environment = .legacy,
        };
        var started = try runtime.startCaptured(alloc, .{
            .execution_id = case.id,
            .command = "pwd",
            .cwd = cwd,
            .environment = .legacy,
            .authority = makeAuthority(admitted, case.direct),
            .max_output_bytes = 4096,
            .timeout_ms = state_wait_ms,
            .command_artifact_dir = null,
            .yield_time_ms = state_wait_ms,
        });
        defer started.deinit(alloc);
        try runtime.commitDelivery(started.snapshot.execution_id, started.reservation_id);
        if (started.snapshot.state == .running) {
            var done = try runtime.wait(alloc, started.snapshot.execution_id, state_wait_ms, null);
            defer done.deinit(alloc);
            try runtime.commitDelivery(done.snapshot.execution_id, done.reservation_id);
        }
    }
}

test "startCaptured rejects mismatched authority fingerprint" {
    if (comptime builtin.target.os.tag == .wasi or builtin.target.os.tag == .windows) return error.SkipZigTest;
    const alloc = testing_allocator.no_resize;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "a");
    try tmp.dir.createDirPath(io, "b");
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const cwd_a = try io_mod.dirRealpathAlloc(arena, tmp.dir, "a");
    const cwd_b = try io_mod.dirRealpathAlloc(arena, tmp.dir, "b");
    const other_os: std.Target.Os.Tag = if (builtin.target.os.tag == .windows) .linux else .windows;

    const base: command_admission.CommandContext = .{
        .command = "pwd",
        .resolved_cwd = cwd_a,
        .target_os = builtin.target.os.tag,
        .environment = .legacy,
    };
    const Mutation = enum { command, cwd, environment, execution_mode, target_os };
    const mutations = [_]Mutation{ .command, .cwd, .environment, .execution_mode, .target_os };
    var runtime = Runtime.init(alloc);
    defer runtime.deinit();

    var index: usize = 0;
    for ([_]bool{ true, false }) |direct| {
        const expected = if (direct) error.CommandAdmissionChanged else error.CommandAuthorityContextMismatch;
        for (mutations) |mutation| {
            var mutated = base;
            switch (mutation) {
                .command => mutated.command = "true",
                .cwd => mutated.resolved_cwd = cwd_b,
                .environment => mutated.environment = .{ .clean = "/bin/sh" },
                .execution_mode => mutated.execution_mode = .tty,
                .target_os => mutated.target_os = other_os,
            }
            const id = try arena.print("mismatch-{d}", .{index});
            index += 1;
            try expectStartCapturedError(&runtime, alloc, .{
                .execution_id = id,
                .command = "pwd",
                .cwd = cwd_a,
                .environment = .legacy,
                .authority = makeAuthority(mutated, direct),
                .max_output_bytes = 4096,
                .timeout_ms = state_wait_ms,
                .command_artifact_dir = null,
                .yield_time_ms = 0,
            }, expected);
        }
    }
}

test "startCaptured rejects seeded random single-field authority mutations" {
    if (comptime builtin.target.os.tag == .wasi or builtin.target.os.tag == .windows) return error.SkipZigTest;
    const alloc = testing_allocator.no_resize;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "a");
    try tmp.dir.createDirPath(io, "b");
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const cwd_a = try io_mod.dirRealpathAlloc(arena, tmp.dir, "a");
    const cwd_b = try io_mod.dirRealpathAlloc(arena, tmp.dir, "b");
    const alt_os_list = [_]std.Target.Os.Tag{ .windows, .freebsd, .linux, .macos };

    var prng = std.Random.DefaultPrng.init(0x6d616e61676564);
    const rand = prng.random();
    var runtime = Runtime.init(alloc);
    defer runtime.deinit();

    for (0..80) |trial| {
        const direct = (trial % 2) == 0;
        const expected = if (direct) error.CommandAdmissionChanged else error.CommandAuthorityContextMismatch;
        var admitted: command_admission.CommandContext = .{
            .command = "pwd",
            .resolved_cwd = cwd_a,
            .target_os = builtin.target.os.tag,
            .environment = .legacy,
        };
        switch (rand.uintLessThan(u8, 5)) {
            0 => admitted.command = if (rand.boolean()) "true" else "echo ok",
            1 => admitted.resolved_cwd = cwd_b,
            2 => admitted.environment = switch (rand.uintLessThan(u8, 3)) {
                0 => .{ .clean = "/bin/sh" },
                1 => .{ .user = "/bin/sh" },
                else => .workspace_clean,
            },
            3 => admitted.execution_mode = .tty,
            else => {
                var picked = alt_os_list[rand.uintLessThan(usize, alt_os_list.len)];
                if (picked == builtin.target.os.tag) picked = if (builtin.target.os.tag == .windows) .linux else .windows;
                admitted.target_os = picked;
            },
        }
        const id = try arena.print("rand-mismatch-{d}", .{trial});
        try expectStartCapturedError(&runtime, alloc, .{
            .execution_id = id,
            .command = "pwd",
            .cwd = cwd_a,
            .environment = .legacy,
            .authority = makeAuthority(admitted, direct),
            .max_output_bytes = 4096,
            .timeout_ms = state_wait_ms,
            .command_artifact_dir = null,
            .yield_time_ms = 0,
        }, expected);
    }
}

test "Entry.onProcessStarted resets activity_tracker so a rerun samples the new root" {
    if (builtin.target.os.tag != .linux and builtin.target.os.tag != .macos) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var runtime = Runtime.init(alloc);
    defer runtime.deinit();

    var input = StartCapturedInput{
        .execution_id = "entry-rerun-tracker-reset",
        .command = "true",
        .cwd = "/tmp",
        .environment = .legacy,
        .authority = undefined,
        .max_output_bytes = 4096,
        .timeout_ms = state_wait_ms,
        .command_artifact_dir = null,
        .yield_time_ms = 0,
    };
    input.authority = testAuthority(input);
    const entry = try Entry.init(&runtime, input);
    defer entry.deinit();

    var first = try std.process.spawn(io, .{
        .argv = &.{ "sh", "-c", "printf R; exec sleep 30" },
        .stdin = .ignore,
        .stdout = .pipe,
        .stderr = .ignore,
    });
    defer _ = first.kill(io);
    var second = try std.process.spawn(io, .{
        .argv = &.{ "sh", "-c", "printf R; exec sleep 30" },
        .stdin = .ignore,
        .stdout = .pipe,
        .stderr = .ignore,
    });
    defer _ = second.kill(io);
    var ready: [1]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 1), try first.stdout.?.readStreaming(io, &.{&ready}));
    try std.testing.expectEqual(@as(usize, 1), try second.stdout.?.readStreaming(io, &.{&ready}));

    Entry.onProcessStarted(entry, first.id.?, true);
    {
        entry.mutex.lockUncancelable(io);
        defer entry.mutex.unlock(io);
        _ = entry.sampleProcessActivityLocked() orelse return error.TestExpectedEqual;
        try std.testing.expectEqual(first.id.?, entry.activity_tracker.?.root.?.pid);
    }

    Entry.onProcessStarted(entry, second.id.?, true);
    {
        entry.mutex.lockUncancelable(io);
        defer entry.mutex.unlock(io);
        try std.testing.expect(entry.activity_tracker == null);
        _ = entry.sampleProcessActivityLocked() orelse return error.TestExpectedEqual;
        try std.testing.expectEqual(second.id.?, entry.activity_tracker.?.root.?.pid);
    }
}

test "captured waits, stop settle, and quiet durations ignore wall clock jumps" {
    if (comptime builtin.target.os.tag == .wasi or builtin.single_threaded) return;
    const JumpClock = struct {
        previous: ?std.Io,
        var vtable: std.Io.VTable = undefined;
        var base: std.Io = undefined;
        var real_ms: std.atomic.Value(i64) = .init(0);
        var awake_ms: std.atomic.Value(i64) = .init(0);
        var watched: std.atomic.Value(usize) = .init(0);
        var polls: std.atomic.Value(usize) = .init(0);
        var jump_delta_ms: std.atomic.Value(i64) = .init(0);
        var virtual_now: std.atomic.Value(bool) = .init(true);

        fn install() @This() {
            base = io_mod.getIo();
            vtable = base.vtable.*;
            vtable.now = now;
            vtable.futexWait = futexWait;
            real_ms.store(1_700_000_000_000, .seq_cst);
            awake_ms.store(0, .seq_cst);
            watched.store(0, .seq_cst);
            polls.store(0, .seq_cst);
            jump_delta_ms.store(0, .seq_cst);
            virtual_now.store(true, .seq_cst);
            return .{ .previous = io_mod.replaceIoForTest(.{ .userdata = base.userdata, .vtable = &vtable }) };
        }

        fn deinit(self: *@This()) void {
            io_mod.restoreIoForTest(self.previous);
        }

        fn now(userdata: ?*anyopaque, clock: std.Io.Clock) std.Io.Timestamp {
            if (!virtual_now.load(.seq_cst)) return base.vtable.now(userdata, clock);
            return switch (clock) {
                .awake => .fromNanoseconds(@as(i96, awake_ms.load(.seq_cst)) * std.time.ns_per_ms),
                .real => .fromNanoseconds(@as(i96, real_ms.load(.seq_cst)) * std.time.ns_per_ms),
                else => base.vtable.now(userdata, clock),
            };
        }

        fn futexWait(userdata: ?*anyopaque, ptr: *const u32, expected: u32, timeout: std.Io.Timeout) std.Io.Cancelable!void {
            if (@intFromPtr(ptr) == watched.load(.seq_cst) and timeout == .duration and timeout.duration.clock == .awake) {
                if (@atomicLoad(u32, ptr, .acquire) != expected) return;
                const step = polls.fetchAdd(1, .seq_cst) + 1;
                if (step == 1) _ = real_ms.fetchAdd(jump_delta_ms.load(.seq_cst), .seq_cst);
                const advance: i64 = @intCast(@divTrunc(timeout.duration.raw.nanoseconds, std.time.ns_per_ms));
                _ = awake_ms.fetchAdd(advance, .seq_cst);
                return;
            }
            return base.vtable.futexWait(userdata, ptr, expected, timeout);
        }
    };

    const alloc = std.testing.allocator;
    var clock = JumpClock.install();
    defer clock.deinit();

    var runtime = Runtime.init(alloc);
    defer runtime.deinit();
    const entry = try admitBehindClosedGate(&runtime, .shell);
    defer runtime.releaseEntry(entry);
    defer {
        JumpClock.watched.store(0, .seq_cst);
        JumpClock.virtual_now.store(false, .seq_cst);
        entry.cancel.store(true, .seq_cst);
        entry.start_gate.set(io_mod.getIo());
    }
    JumpClock.watched.store(@intFromPtr(&entry.worker_done), .seq_cst);
    JumpClock.jump_delta_ms.store(1_000_000, .seq_cst);

    var waited = try runtime.waitOrYield(alloc, gated_execution_id, 50, null, null, null, false);
    defer {
        // Cleanup-only retry; the happy path commits below before `stop_with_ceiling`.
        runtime.commitDelivery(waited.snapshot.execution_id, waited.reservation_id) catch {};
        waited.deinit(alloc);
    }
    try std.testing.expectEqual(@as(usize, 5), JumpClock.polls.load(.seq_cst));
    try std.testing.expectEqual(@as(i64, 50), JumpClock.awake_ms.load(.seq_cst));
    try std.testing.expectEqual(@as(?u64, 50), waited.snapshot.running_ms);
    try std.testing.expectEqual(@as(?u64, 50), waited.snapshot.quiet_ms);
    try std.testing.expect(!waited.snapshot.quiet_notice);
    try runtime.commitDelivery(waited.snapshot.execution_id, waited.reservation_id);

    // Stop settle ceiling also ignores a +1_000_000 ms wall-clock jump.
    JumpClock.polls.store(0, .seq_cst);
    var stopped = try runtime.stop_with_ceiling(alloc, gated_execution_id, false, 50);
    defer stopped.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 5), JumpClock.polls.load(.seq_cst));
    try std.testing.expectEqual(@as(i64, 100), JumpClock.awake_ms.load(.seq_cst));
    try std.testing.expectEqual(SnapshotState.lost, stopped.snapshot.state);
    try runtime.commitDelivery(stopped.snapshot.execution_id, stopped.reservation_id);

    // `timeout_started_ms` stays on `.real`, so the supervisor's deadline matches the host wall clock
    // instead of expiring immediately against the smaller `.awake` uptime clock.
    JumpClock.watched.store(0, .seq_cst);
    JumpClock.virtual_now.store(false, .seq_cst);
    var timed_input = StartCapturedInput{
        .execution_id = "timed-exec-clock-check",
        .command = "echo ok",
        .cwd = "/tmp",
        .environment = .legacy,
        .authority = undefined,
        .max_output_bytes = 4096,
        .timeout_ms = 5_000,
        .command_artifact_dir = null,
        .yield_time_ms = 5_000,
    };
    timed_input.authority = testAuthority(timed_input);
    var timed = try runtime.startCaptured(alloc, timed_input);
    defer timed.deinit(alloc);
    try runtime.commitDelivery(timed.snapshot.execution_id, timed.reservation_id);
    try std.testing.expectEqual(SnapshotState{ .completed = .{ .exit_code = 0 } }, timed.snapshot.state);
}

test "startCaptured retains tombstone when worker exits between prepareSnapshot and published_running" {
    if (comptime builtin.target.os.tag == .wasi or builtin.target.os.tag == .windows) return;
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(tmp_path);
    const go_path = try std.Io.Dir.path.join(alloc, &.{ tmp_path, "go" });
    defer alloc.free(go_path);
    const command = try alloc.print("while [ ! -e '{s}' ]; do sleep 0.01; done; printf 'tail\\n'", .{go_path});
    defer alloc.free(command);

    var runtime = Runtime.init(alloc);
    defer runtime.deinit();
    const execution_id = "managed-published-running-race";
    const Window = struct {
        runtime: *Runtime,
        execution_id: []const u8,
        dir: std.Io.Dir,
        entered: bool = false,
        err: ?anyerror = null,

        fn run(raw: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.entered = true;
            const zio = io_mod.getIo();
            self.dir.writeFile(zio, .{ .sub_path = "go", .data = "go\n" }) catch |err| {
                self.err = err;
                return;
            };
            const entry = self.runtime.acquireEntry(self.execution_id) orelse {
                self.err = error.ExecutionNotFound;
                return;
            };
            defer self.runtime.releaseEntry(entry);
            entry.worker_done.waitTimeout(zio, .{ .duration = .{
                .raw = .fromMilliseconds(state_wait_ms),
                .clock = .awake,
            } }) catch |err| {
                self.err = err;
            };
        }
    };
    var window: Window = .{
        .runtime = &runtime,
        .execution_id = execution_id,
        .dir = tmp.dir,
    };
    test_start_prepare_window_hook = .{ .context = &window, .run = Window.run };
    defer test_start_prepare_window_hook = null;

    var input = StartCapturedInput{
        .execution_id = execution_id,
        .command = command,
        .cwd = "/tmp",
        .environment = .legacy,
        .authority = undefined,
        .max_output_bytes = 4096,
        .timeout_ms = state_wait_ms,
        .command_artifact_dir = null,
        .yield_time_ms = 1,
    };
    input.authority = testAuthority(input);
    var started = try runtime.startCaptured(alloc, input);
    defer started.deinit(alloc);

    try std.testing.expect(window.entered);
    if (window.err) |err| return err;
    try std.testing.expectEqual(SnapshotState.running, started.snapshot.state);
    try std.testing.expect(started.snapshot.retained);
    try std.testing.expectEqualStrings("", started.snapshot.output_delta);
    try runtime.commitDelivery(started.snapshot.execution_id, started.reservation_id);

    try std.testing.expect(runtime.isTombstone(execution_id));
    var retained = (try runtime.retainedTerminalSnapshot(alloc, execution_id)) orelse
        return error.TestExpectedEqual;
    defer retained.deinit(alloc);
    try std.testing.expectEqual(SnapshotState{ .completed = .{ .exit_code = 0 } }, retained.snapshot.state);
    try std.testing.expectEqualStrings("tail\n", retained.snapshot.output_delta);
    try runtime.commitDelivery(retained.snapshot.execution_id, retained.reservation_id);
}

test "active quiet crossing is deferred until the first idle wait and fires once" {
    if (comptime builtin.target.os.tag != .linux and builtin.target.os.tag != .macos) return;
    const testing_fifo = @import("../shared/testing_fifo.zig");
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(tmp_path);
    const go_path = try std.Io.Dir.path.join(alloc, &.{ tmp_path, "go-idle" });
    defer alloc.free(go_path);
    const fifo_z = try std.Io.Dir.path.joinZ(alloc, &.{ tmp_path, "idle-fifo" });
    defer alloc.free(fifo_z);
    const fifo_path: []const u8 = fifo_z;
    try testing_fifo.makeFifo(fifo_z);

    var env = std.process.Environ.Map.init(alloc);
    defer env.deinit();
    try env.put("FX_TEST_SHELL_QUIET_NOTICE_MS", "100");
    io_mod.setEnvironMap(&env);
    defer io_mod.resetEnvironForTest();

    var runtime = Runtime.init(alloc);
    defer runtime.deinit();

    // Block directly inside sh on a FIFO read (no exec/ld.so after signalling idle)
    // so opening the FIFO write end non-blocking proves sh has exited its busy loop.
    const command = try alloc.print(
        "sh -c 'while [ ! -f \"{s}\" ]; do :; done; read _ < \"{s}\"'",
        .{ go_path, fifo_path },
    );
    defer alloc.free(command);

    const execution_id = "managed-quiet-active-defer";
    var input = StartCapturedInput{
        .execution_id = execution_id,
        .command = command,
        .cwd = "/tmp",
        .environment = .legacy,
        .authority = undefined,
        .max_output_bytes = 4096,
        .timeout_ms = 2 * state_wait_ms,
        .command_artifact_dir = null,
        .yield_time_ms = 500,
    };
    input.authority = testAuthority(input);
    var first = try runtime.startCaptured(alloc, input);
    defer first.deinit(alloc);
    try runtime.commitDelivery(execution_id, first.reservation_id);
    defer {
        if (runtime.stop(alloc, execution_id, true)) |stopped_val| {
            var stopped = stopped_val;
            runtime.commitDelivery(execution_id, stopped.reservation_id) catch {
                // Best-effort test cleanup after stopping the helper shell.
            };
            stopped.deinit(alloc);
        } else |_| {
            // Entry may already be gone if the test failed early.
        }
    }

    try std.testing.expectEqual(SnapshotState.running, first.snapshot.state);
    try std.testing.expect(first.snapshot.quiet_notice);
    try std.testing.expect(first.snapshot.quiet_activity.cpu);
    try std.testing.expect(!first.snapshot.quiet_crossed);

    // A second wait while still CPU-active stays suppressed.
    var still_busy = try runtime.wait(alloc, execution_id, 300, null);
    defer still_busy.deinit(alloc);
    try runtime.commitDelivery(execution_id, still_busy.reservation_id);
    try std.testing.expect(still_busy.snapshot.quiet_notice);
    try std.testing.expect(still_busy.snapshot.quiet_activity.cpu);
    try std.testing.expect(!still_busy.snapshot.quiet_crossed);

    // Tell the command to stop burning CPU and wait until sh opens the FIFO for reading.
    const zio = io_mod.getIo();
    {
        var file = try tmp.dir.createFile(zio, "go-idle", .{});
        file.close(zio);
    }
    const deadline_ms = io_mod.awakeMilliTimestamp() + state_wait_ms;
    var fifo_write_fd: std.posix.fd_t = -1;
    defer if (fifo_write_fd >= 0) {
        _ = std.c.close(fifo_write_fd);
    };
    while (true) {
        const fd = std.c.open(fifo_z, .{ .ACCMODE = .WRONLY, .NONBLOCK = true }, @as(c_uint, 0));
        if (fd >= 0) {
            fifo_write_fd = fd;
            break;
        }
        try std.testing.expect(io_mod.awakeMilliTimestamp() < deadline_ms);
        if (runtime.acquireEntry(execution_id)) |entry| {
            defer runtime.releaseEntry(entry);
            entry.waitForWorkerOrPoll(zio, 10);
        }
    }
    // Wait for one unchanged activity sample across 30 ms (>1 Linux USER_HZ=100 tick)
    // so any final tick from exiting the busy loop lands before idle_first samples its baseline.
    var previous_activity: ?process_tree.ActivitySample = null;
    while (true) {
        if (runtime.acquireEntry(execution_id)) |entry| {
            defer runtime.releaseEntry(entry);
            entry.mutex.lockUncancelable(zio);
            const sample = entry.sampleProcessActivityLocked();
            entry.mutex.unlock(zio);
            if (sample) |current| {
                if (previous_activity) |prev| {
                    if (current.cpu_time == prev.cpu_time and current.write_bytes == prev.write_bytes) break;
                }
                previous_activity = current;
            }
            entry.waitForWorkerOrPoll(zio, 30);
        }
        try std.testing.expect(io_mod.awakeMilliTimestamp() < deadline_ms);
    }

    // First idle wait fires quiet_crossed once (and sees inactive process tree).
    var idle_first = try runtime.wait(alloc, execution_id, 300, null);
    defer idle_first.deinit(alloc);
    try runtime.commitDelivery(execution_id, idle_first.reservation_id);
    try std.testing.expect(idle_first.snapshot.quiet_notice);
    try std.testing.expect(!idle_first.snapshot.quiet_activity.cpu);
    try std.testing.expect(!idle_first.snapshot.quiet_activity.writes);
    try std.testing.expect(idle_first.snapshot.quiet_crossed);

    // Second idle wait in the same quiet spell does not fire again.
    var idle_second = try runtime.wait(alloc, execution_id, 300, null);
    defer idle_second.deinit(alloc);
    try runtime.commitDelivery(execution_id, idle_second.reservation_id);
    try std.testing.expect(idle_second.snapshot.quiet_notice);
    try std.testing.expect(!idle_second.snapshot.quiet_crossed);
}

test "resolveQuietCrossingLocked defers active crossings until idle and resets on new output" {
    var entry: Entry = undefined;
    entry.last_output_ms = 1_000;
    entry.quiet_deferred_output_ms = null;

    // Initial crossing while CPU-active is deferred.
    try std.testing.expect(!entry.resolveQuietCrossingLocked(true, true, .{ .cpu = true }));
    try std.testing.expectEqual(@as(?i64, 1_000), entry.quiet_deferred_output_ms);
    // Later wait while write-active stays deferred.
    try std.testing.expect(!entry.resolveQuietCrossingLocked(false, true, .{ .writes = true }));
    try std.testing.expectEqual(@as(?i64, 1_000), entry.quiet_deferred_output_ms);
    // First idle wait fires once and clears deferral.
    try std.testing.expect(entry.resolveQuietCrossingLocked(false, true, .{}));
    try std.testing.expectEqual(@as(?i64, null), entry.quiet_deferred_output_ms);
    // Subsequent idle wait in the same spell does not fire again.
    try std.testing.expect(!entry.resolveQuietCrossingLocked(false, true, .{}));

    // New output starts a new spell, invalidating any prior deferral.
    try std.testing.expect(!entry.resolveQuietCrossingLocked(true, true, .{ .writes = true }));
    entry.last_output_ms = 2_000;
    try std.testing.expect(!entry.resolveQuietCrossingLocked(false, true, .{}));
    try std.testing.expect(!entry.resolveQuietCrossingLocked(false, false, .{}));
    try std.testing.expectEqual(@as(?i64, null), entry.quiet_deferred_output_ms);
}

const ev_prefix = "event=execution.entry.";
const ta = std.testing.allocator;
const hook_timeout: std.Io.Timeout = .{
    .duration = .{ .raw = .fromMilliseconds(state_wait_ms), .clock = .awake },
};

fn pinInput(id: []const u8, cmd: []const u8, yield_ms: u32, cancel: ?*std.atomic.Value(bool)) StartCapturedInput {
    var input = StartCapturedInput{
        .execution_id = id,
        .command = cmd,
        .cwd = "/tmp",
        .environment = .legacy,
        .authority = undefined,
        .max_output_bytes = 4096,
        .timeout_ms = state_wait_ms,
        .command_artifact_dir = null,
        .yield_time_ms = yield_ms,
        .cancel_flag = cancel,
    };
    input.authority = testAuthority(input);
    return input;
}

fn commitSnap(rt: *Runtime, prepared: PreparedSnapshot) !void {
    var snap = prepared;
    defer snap.deinit(ta);
    try rt.commitDelivery(snap.snapshot.execution_id, snap.reservation_id);
}

fn commitTty(rt: *Runtime, prefix: []const u8, index: usize) !void {
    var buf: [32]u8 = undefined;
    const id = try std.mem.print(&buf, "{s}{d}", .{ prefix, index });
    try commitSnap(rt, try rt.registerTty(ta, .{
        .execution_id = id,
        .command = "true",
        .state = .{ .completed = .{ .exit_code = 0 } },
        .max_output_bytes = 64,
        .published_running = true,
    }));
}

const PinEnv = struct {
    tmp: std.testing.TmpDir,
    path: []u8,
    last: ?[]u8 = null,
    rt: Runtime,

    fn init() !PinEnv {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        const dir = try io_mod.dirRealpathAlloc(ta, tmp.dir, ".");
        defer ta.free(dir);
        const path = try std.Io.Dir.path.join(ta, &.{ dir, "trace.log" });
        errdefer ta.free(path);
        debug_trace.resetForTest();
        try debug_trace.configureForTestWithScopes(ta, path, trace_scope);
        return .{ .tmp = tmp, .path = path, .rt = Runtime.init(ta) };
    }

    fn deinit(self: *PinEnv) void {
        self.rt.deinit();
        debug_trace.resetForTest();
        if (self.last) |buf| ta.free(buf);
        ta.free(self.path);
        self.tmp.cleanup();
    }

    fn read(self: *PinEnv) ![]const u8 {
        var file = try std.Io.Dir.openFileAbsolute(io_mod.getIo(), self.path, .{});
        defer file.close(io_mod.getIo());
        const buf = try io_mod.readFileToEnd(ta, &file, 1024 * 1024);
        if (self.last) |old| ta.free(old);
        self.last = buf;
        return buf;
    }

    fn expectSeq(text: []const u8, start: usize, needles: []const []const u8) !void {
        var pos = start;
        for (needles) |needle| {
            const rel = std.mem.find(u8, text[pos..], needle) orelse {
                std.debug.print("missing: {s}\ntrace:\n{s}\n", .{ needle, text });
                return error.TestExpectedEqual;
            };
            pos += rel + needle.len;
        }
    }

    fn parseUint(line: []const u8, key: []const u8) !usize {
        var i = (std.mem.find(u8, line, key) orelse return error.TestExpectedEqual) + key.len;
        var value: usize = 0;
        while (i < line.len and std.ascii.isDigit(line[i])) : (i += 1) {
            value = value * 10 + (line[i] - '0');
        }
        return value;
    }
};

const PinHook = struct {
    var active: ?*PinHook = null;

    env: *PinEnv,
    id: []const u8,
    evict_notice_id: u64 = 0,
    before_len: usize = 0,
    err: ?anyerror = null,
    entered: std.Io.Event = .unset,
    done: std.Io.Event = .unset,
    fired: std.atomic.Value(bool) = .init(false),
    aborted: std.atomic.Value(bool) = .init(false),

    fn install(hook: ?*PinHook, use_hold: bool) void {
        if (!use_hold) yield_test_controls.test_hold = null;
        active = hook;
        if (use_hold) yield_test_controls.test_hold = onHold;
    }

    fn clearAndReturn(err: anyerror) anyerror {
        install(null, false);
        return err;
    }

    fn call(self: *PinHook, thread: std.Thread, input: StartCapturedInput) anyerror!PreparedSnapshot {
        defer install(null, false);
        defer thread.join();
        defer self.abort();
        return self.env.rt.startCaptured(ta, input);
    }

    fn onHold() void {
        onNotify(0);
    }

    fn onNotify(notice_id: u64) void {
        const self = active orelse return;
        if (notice_id != self.evict_notice_id) return;
        self.fired.store(true, .seq_cst);
        self.entered.set(io_mod.getIo());
        // Bounded wait prevents stalling inside a void hook if the helper aborts early.
        self.done.waitTimeout(io_mod.getIo(), hook_timeout) catch {};
    }

    fn abort(self: *PinHook) void {
        self.aborted.store(true, .seq_cst);
        self.entered.set(io_mod.getIo());
        self.done.set(io_mod.getIo());
    }

    fn run(self: *PinHook) void {
        defer self.done.set(io_mod.getIo());
        self.err = if (self.work()) |_| null else |err| err;
    }

    fn work(self: *PinHook) !void {
        self.entered.waitTimeout(io_mod.getIo(), hook_timeout) catch return;
        if (self.aborted.load(.seq_cst)) return;
        if (self.evict_notice_id != 0) {
            try commitTty(&self.env.rt, "tty-", contract.max_tombstones);
        } else {
            var stopped = try self.env.rt.stop_with_ceiling(ta, self.id, true, state_wait_ms);
            if (std.meta.activeTag(stopped.snapshot.state) != .stopped) {
                stopped.deinit(ta);
                return error.TestUnexpectedResult;
            }
            try commitSnap(&self.env.rt, stopped);
        }
        self.before_len = (try self.env.read()).len;
    }
};

fn expectFuzzErr(err: anyerror) !void {
    switch (err) {
        error.ExecutionNotFound, error.UnknownReservation, error.ExecutionBusy => {},
        error.ExecutionIdentityConflict, error.OutOfMemory, error.Cancelled, error.ExecutionCapacityExceeded => {},
        else => return err,
    }
}

fn keepReservation(slot: *?u64, alloc: Allocator, result: anyerror!PreparedSnapshot) !void {
    var snap = result catch |err| return expectFuzzErr(err);
    defer snap.deinit(alloc);
    slot.* = snap.reservation_id;
}

test "admitCaptured and startCapturedDeferred pin entries and borrow pending id" {
    if (comptime builtin.target.os.tag == .wasi or builtin.target.os.tag == .windows or builtin.single_threaded) return;
    var env = try PinEnv.init();
    defer env.deinit();

    // 1. Timed yield stays pinned across concurrent force stop and delivery commit.
    var y_hook: PinHook = .{ .env = &env, .id = "yield-pin" };
    PinHook.install(&y_hook, true);
    const y_thr = std.Thread.spawn(.{}, PinHook.run, .{&y_hook}) catch |e| return PinHook.clearAndReturn(e);
    var y_res = y_hook.call(y_thr, pinInput("yield-pin", "exec sleep 30", 1, null));
    defer if (y_res) |*s| s.deinit(ta) else |_| {};
    const t1 = try env.read();
    const before = t1[0..y_hook.before_len];
    try std.testing.expect(y_hook.fired.load(.seq_cst) and y_hook.err == null);
    try std.testing.expect(std.mem.find(u8, before, "destroy=true") == null);
    try std.testing.expect(std.mem.find(u8, before, ev_prefix ++ "destroyed v=1 id=yield-pin") == null);
    try PinEnv.expectSeq(before, 0, &.{
        ev_prefix ++ "admitted v=1 id=yield-pin created=true active_operations=1 pending_delete=false",
        ev_prefix ++ "released v=1 id=yield-pin active_operations=0 pending_delete=false destroy=false",
        ev_prefix ++ "delete_marked v=1 id=yield-pin active_operations=2",
        ev_prefix ++ "released v=1 id=yield-pin active_operations=1 pending_delete=true destroy=false",
    });
    const y_snap = try y_res;
    try std.testing.expectEqual(.stopped, std.meta.activeTag(y_snap.snapshot.state));
    try std.testing.expectError(error.UnknownReservation, env.rt.commitReservation(y_snap.reservation_id));
    try PinEnv.expectSeq(t1, y_hook.before_len, &.{
        ev_prefix ++ "released v=1 id=yield-pin active_operations=0 pending_delete=true destroy=true",
        ev_prefix ++ "destroyed v=1 id=yield-pin",
    });

    // 2. Reusing a tombstoned entry pins it against concurrent tombstone eviction.
    var tomb_in = pinInput("tomb-0", "printf ok", 0, null);
    try commitSnap(&env.rt, try env.rt.startCaptured(ta, tomb_in));
    try commitSnap(&env.rt, try env.rt.wait(ta, "tomb-0", state_wait_ms, null));
    try std.testing.expect(env.rt.isTombstone("tomb-0"));
    for (1..contract.max_tombstones) |i| try commitTty(&env.rt, "tty-", i);
    var e_hook: PinHook = .{ .env = &env, .id = "tomb-0", .evict_notice_id = 91 };
    tomb_in.end_notice = .{ .id = 91, .notify = PinHook.onNotify };
    PinHook.install(&e_hook, false);
    const e_thr = std.Thread.spawn(.{}, PinHook.run, .{&e_hook}) catch |e| return PinHook.clearAndReturn(e);
    var r_res = e_hook.call(e_thr, tomb_in);
    defer if (r_res) |*s| s.deinit(ta) else |_| {};
    const t2 = try env.read();
    try std.testing.expect(e_hook.fired.load(.seq_cst) and e_hook.err == null);
    try std.testing.expect(std.mem.find(u8, t2, ev_prefix ++ "destroyed v=1 id=tomb-0") == null);
    try PinEnv.expectSeq(t2, 0, &.{ev_prefix ++ "admitted v=1 id=tomb-0 created=false active_operations=1"});
    const reused = try r_res;
    try std.testing.expectEqualStrings("tomb-0", reused.snapshot.execution_id);
    try std.testing.expectEqual(.completed, std.meta.activeTag(reused.snapshot.state));
    try env.rt.commitDelivery(reused.snapshot.execution_id, reused.reservation_id);
    try std.testing.expect(env.rt.isTombstone("tomb-0"));
    try std.testing.expectError(error.ExecutionNotFound, env.rt.retainedTerminalSnapshot(ta, "tty-1"));

    // 3. Unpublished-cancel snapshot failure releases the admission hold only after cancelUnpublished.
    var failing = std.testing.FailingAllocator.init(ta, .{ .fail_index = 0 });
    const oom_res = env.rt.startCaptured(failing.allocator(), pinInput("unpub-oom", "printf ok", 0, null));
    try std.testing.expectError(error.OutOfMemory, oom_res);
    try std.testing.expectError(error.ExecutionNotFound, env.rt.retainedTerminalSnapshot(ta, "unpub-oom"));
    try PinEnv.expectSeq(try env.read(), 0, &.{
        ev_prefix ++ "admitted v=1 id=unpub-oom created=true active_operations=1 pending_delete=false",
        ev_prefix ++ "delete_marked v=1 id=unpub-oom active_operations=2",
        ev_prefix ++ "released v=1 id=unpub-oom active_operations=1 pending_delete=true destroy=false",
        ev_prefix ++ "released v=1 id=unpub-oom active_operations=0 pending_delete=true destroy=true",
        ev_prefix ++ "destroyed v=1 id=unpub-oom",
    });

    // 4. startCapturedDeferred .pending borrows caller execution_id and releases its hold before return.
    const def_in = pinInput("def-pin", "exec sleep 30", 1, null);
    const deferred = try env.rt.startCapturedDeferred(ta, &def_in);
    var pending = if (deferred == .pending) deferred.pending else return error.TestUnexpectedResult;
    try std.testing.expectEqual(def_in.execution_id, pending.execution_id);
    try PinEnv.expectSeq(try env.read(), 0, &.{
        ev_prefix ++ "admitted v=1 id=def-pin created=true active_operations=1 pending_delete=false",
        ev_prefix ++ "released v=1 id=def-pin active_operations=0 pending_delete=false destroy=false",
    });
    const def_stopped = try env.rt.stop_with_ceiling(ta, "def-pin", true, state_wait_ms);
    try std.testing.expectEqual(.stopped, std.meta.activeTag(def_stopped.snapshot.state));
    try commitSnap(&env.rt, def_stopped);
    try PinEnv.expectSeq(try env.read(), 0, &.{ev_prefix ++ "destroyed v=1 id=def-pin"});
    try std.testing.expectEqualStrings("def-pin", pending.execution_id);
    try std.testing.expectError(error.ExecutionNotFound, env.rt.pollPendingRun(ta, &pending, null, null, null));
}

test "startCaptured fixed seed random sequence preserves refcount invariants" {
    if (comptime builtin.target.os.tag == .wasi or builtin.target.os.tag == .windows or builtin.single_threaded) return;
    var env = try PinEnv.init();
    defer env.deinit();
    for (0..contract.max_tombstones - 2) |i| try commitTty(&env.rt, "fz-tty-", i);
    const ids = [_][]const u8{ "fz-0", "fz-1", "fz-2", "fz-3", "fz-4", "fz-5", "fz-6", "fz-7" };
    var reservations: [ids.len]?u64 = @splat(null);
    var prng = std.Random.DefaultPrng.init(0x5eed_c0de_1234_5678);
    const rng = prng.random();
    for (0..60) |step| {
        const idx = rng.uintLessThan(usize, ids.len);
        switch (rng.uintLessThan(u8, 6)) {
            0 => {
                var cancel: std.atomic.Value(bool) = .init(rng.boolean());
                var failing = std.testing.FailingAllocator.init(ta, .{ .fail_index = 0 });
                const alloc = if (rng.uintLessThan(u8, 6) == 0) failing.allocator() else ta;
                const input = pinInput(ids[idx], "printf x", rng.uintLessThan(u32, 2), &cancel);
                try keepReservation(&reservations[idx], alloc, env.rt.startCaptured(alloc, input));
            },
            1 => {
                var hook: PinHook = .{ .env = &env, .id = ids[idx] };
                PinHook.install(&hook, true);
                const thr = std.Thread.spawn(.{}, PinHook.run, .{&hook}) catch |e| return PinHook.clearAndReturn(e);
                const input = pinInput(ids[idx], "exec sleep 30", 1, null);
                try keepReservation(&reservations[idx], ta, hook.call(thr, input));
                if (hook.err) |err| try expectFuzzErr(err);
            },
            2 => try keepReservation(&reservations[idx], ta, env.rt.stop_with_ceiling(ta, ids[idx], rng.boolean(), 0)),
            3 => try keepReservation(&reservations[idx], ta, env.rt.waitOrYield(ta, ids[idx], 0, null, null, null, false)),
            4 => if (reservations[idx]) |rid| {
                reservations[idx] = null;
                const res = switch (rng.uintLessThan(u8, 3)) {
                    0 => env.rt.commitDelivery(ids[idx], rid),
                    1 => env.rt.cancelDelivery(ids[idx], rid),
                    else => env.rt.commitReservation(rid),
                };
                res catch |err| try expectFuzzErr(err);
            },
            else => try commitTty(&env.rt, "fz-tty-", contract.max_tombstones + step),
        }
    }
    for (ids, &reservations) |id, *slot| {
        if (slot.*) |rid| env.rt.cancelDelivery(id, rid) catch |err| try expectFuzzErr(err);
    }

    const State = enum { absent, alive, delete_marked };
    var states: [ids.len]State = @splat(.absent);
    var seen_admit = false;
    var seen_delete = false;
    var seen_destroy = false;
    var lines = std.mem.splitScalar(u8, try env.read(), '\n');
    while (lines.next()) |line| {
        const start = (std.mem.find(u8, line, " id=fz-") orelse continue) + 4;
        if (start + 4 > line.len or line[start + 3] < '0' or line[start + 3] > '7') continue;
        if (start + 4 < line.len and line[start + 4] != ' ') continue;
        const idx = line[start + 3] - '0';
        if (std.mem.find(u8, line, ev_prefix ++ "admitted ") != null) {
            seen_admit = true;
            const reused = std.mem.find(u8, line, "created=false") != null;
            // Tombstone eviction is untraced, so an .alive entry may be recreated.
            try std.testing.expect(try PinEnv.parseUint(line, "active_operations=") >= 1);
            try std.testing.expect(if (reused) states[idx] != .absent else states[idx] != .delete_marked);
            if (!reused) states[idx] = .alive;
        } else if (std.mem.find(u8, line, ev_prefix ++ "delete_marked ") != null) {
            seen_delete = true;
            try std.testing.expect(states[idx] != .absent);
            try std.testing.expect(try PinEnv.parseUint(line, "active_operations=") >= 1);
            states[idx] = .delete_marked;
        } else if (std.mem.find(u8, line, ev_prefix ++ "released ") != null) {
            const ops = try PinEnv.parseUint(line, "active_operations=");
            const destroyed = std.mem.find(u8, line, "destroy=true") != null;
            try std.testing.expect(states[idx] != .absent);
            try std.testing.expectEqual(ops == 0 and states[idx] == .delete_marked, destroyed);
        } else if (std.mem.find(u8, line, ev_prefix ++ "destroyed ") != null) {
            seen_destroy = true;
            try std.testing.expectEqual(.delete_marked, states[idx]);
            states[idx] = .absent;
        }
    }
    try std.testing.expect(seen_admit and seen_delete and seen_destroy);
}

test "beginWaitDeferred overlaps waits, rejects busy, wakes on preempt, and cancels without stopping" {
    if (comptime builtin.target.os.tag == .wasi or builtin.single_threaded) return;
    var rt = Runtime.init(ta);
    defer rt.deinit();
    try commitSnap(&rt, try rt.startCaptured(ta, pinInput("dw-a", "exec sleep 30", 0, null)));
    try commitSnap(&rt, try rt.startCaptured(ta, pinInput("dw-b", "exec sleep 30", 0, null)));
    defer {
        if (rt.stop(ta, "dw-a", true)) |s| {
            var mut = s;
            mut.deinit(ta);
        } else |_| {}
        if (rt.stop(ta, "dw-b", true)) |s| {
            var mut = s;
            mut.deinit(ta);
        } else |_| {}
    }

    try std.testing.expectError(error.InvalidWaitCeiling, rt.beginWaitDeferred("dw-a", contract.max_wait_ceiling_ms + 1, false));
    try std.testing.expectError(error.ExecutionNotFound, rt.beginWaitDeferred("dw-missing", 100, false));

    const t0 = io_mod.awakeMilliTimestamp();
    var pa = try rt.beginWaitDeferred("dw-a", 250, false);
    var pb = try rt.beginWaitDeferred("dw-b", 250, false);
    try std.testing.expect(pa.waiter_id != 0 and pb.waiter_id != 0 and pa.waiter_id != pb.waiter_id);
    try std.testing.expectError(error.ExecutionBusy, rt.beginWaitDeferred("dw-a", 100, false));

    var done_a = false;
    var done_b = false;
    while (!done_a or !done_b) {
        const seq = rt.waitAnyChanged(0, 0);
        if (!done_a) switch (try rt.pollPendingRun(ta, &pa, null, null, null)) {
            .still_running => {},
            .cancelled => return error.TestUnexpectedResult,
            .ready => |snap| {
                try std.testing.expectEqual(.running, std.meta.activeTag(snap.snapshot.state));
                try commitSnap(&rt, snap);
                done_a = true;
            },
        };
        if (!done_b) switch (try rt.pollPendingRun(ta, &pb, null, null, null)) {
            .still_running => {},
            .cancelled => return error.TestUnexpectedResult,
            .ready => |snap| {
                try std.testing.expectEqual(.running, std.meta.activeTag(snap.snapshot.state));
                try commitSnap(&rt, snap);
                done_b = true;
            },
        };
        if (!done_a or !done_b) _ = rt.waitAnyChanged(seq, 10);
    }
    try std.testing.expect(io_mod.awakeMilliTimestamp() - t0 < 480);

    // Preempt wakes and returns WaitPreempted while clearing active_waiter.
    var pp = try rt.beginWaitDeferred("dw-a", 5_000, false);
    const seq_before = rt.waitAnyChanged(0, 0);
    rt.preemptWait("dw-a");
    try std.testing.expect(rt.waitAnyChanged(seq_before, 0) != seq_before);
    try std.testing.expectError(error.WaitPreempted, rt.pollPendingRun(ta, &pp, null, null, null));

    // cancelPendingWait clears active_waiter without stopping dw-a.
    const pc = try rt.beginWaitDeferred("dw-a", 5_000, false);
    rt.cancelPendingWait("dw-a", pc.waiter_id);
    try std.testing.expectEqual(.running, rt.stateFor("dw-a").?);
    const pc2 = try rt.beginWaitDeferred("dw-a", 5_000, false);
    rt.cancelPendingWait("dw-a", pc2.waiter_id);

    // cancel_flag yields .cancelled and clears active_waiter without stopping dw-b.
    var cancel = std.atomic.Value(bool).init(true);
    var pf = try rt.beginWaitDeferred("dw-b", 5_000, false);
    try std.testing.expectEqual(.cancelled, std.meta.activeTag(try rt.pollPendingRun(ta, &pf, &cancel, null, null)));
    try std.testing.expectEqual(.running, rt.stateFor("dw-b").?);
}

const DeferredWaitFuzzCtx = struct {
    rt: *Runtime,
    entry: *Entry,
};

const deferred_wait_pending_buffer_bytes = 256;

fn fuzzDeferredWaitPending(ctx: DeferredWaitFuzzCtx, smith: *std.testing.Smith) !void {
    var buf: [deferred_wait_pending_buffer_bytes]u8 = undefined;
    const len = smith.slice(&buf);
    const ops = buf[0..len];
    const rt = ctx.rt;
    const entry = ctx.entry;
    entry.state = .running;
    entry.barrier = .{};
    entry.active_waiter = null;
    entry.preempted_waiter = null;
    entry.delivery = .{};
    var active: ?PendingRun = null;
    var preempted_active = false;
    var cancel = std.atomic.Value(bool).init(false);
    var steer = std.atomic.Value(bool).init(false);
    for (ops) |b| {
        switch (b & 7) {
            0 => {
                const ceil: u32 = if ((b & 8) != 0) contract.max_wait_ceiling_ms + 1 else if ((b & 16) != 0) 0 else 60_000;
                const res = rt.beginWaitDeferred(if ((b & 32) != 0) "missing" else "dw-fz", ceil, (b & 64) != 0);
                if (ceil > contract.max_wait_ceiling_ms) {
                    try std.testing.expectError(error.InvalidWaitCeiling, res);
                } else if ((b & 32) != 0) {
                    try std.testing.expectError(error.ExecutionNotFound, res);
                } else if (active != null) {
                    try std.testing.expectError(error.ExecutionBusy, res);
                } else {
                    const p = try res;
                    try std.testing.expect(p.waiter_id != 0);
                    active = p;
                    preempted_active = false;
                }
            },
            1 => {
                if (active != null) {
                    const res = rt.pollPendingRun(ta, &active.?, &cancel, &steer, null);
                    if (preempted_active) {
                        try std.testing.expectError(error.WaitPreempted, res);
                        active = null;
                        preempted_active = false;
                    } else switch (try res) {
                        .still_running => {},
                        .cancelled => active = null,
                        .ready => |snap| {
                            var mut = snap;
                            mut.deinit(ta);
                            entry.delivery = .{};
                            active = null;
                        },
                    }
                }
            },
            2 => {
                rt.preemptWait("dw-fz");
                if (active != null) preempted_active = true;
            },
            3 => {
                if (active) |p| {
                    rt.cancelPendingWait("dw-fz", p.waiter_id);
                    active = null;
                    preempted_active = false;
                }
            },
            4 => cancel.store((b & 8) != 0, .seq_cst),
            5 => steer.store((b & 8) != 0, .seq_cst),
            6 => entry.state = if ((b & 8) != 0) .running else .{ .stopped = null },
            7 => rt.cancelPendingWait("dw-fz", @as(u64, b) +% 999_999),
            else => unreachable,
        }
        try std.testing.expectEqual(if (active) |p| p.waiter_id else null, entry.active_waiter);
    }
    if (active) |p| rt.cancelPendingWait("dw-fz", p.waiter_id);
    try std.testing.expectEqual(@as(?u64, null), entry.active_waiter);
    try std.testing.expectEqual(@as(?u64, null), entry.preempted_waiter);
}

test "deferred_wait_pending saved seeds fit buffer" {
    try @import("fuzz_seed").expectSavedSlicesWithin(@import("fuzz_corpus").deferred_wait_pending, deferred_wait_pending_buffer_bytes);
}

test "deferred_wait_pending preserves active_waiter and ceiling invariants on fuzzed sequences" {
    if (comptime builtin.target.os.tag == .wasi or builtin.single_threaded) return;
    var rt = Runtime.init(ta);
    defer rt.deinit();
    const entry = try Entry.init(&rt, pinInput("dw-fz", "true", 0, null));
    rt.entries[0] = entry;
    try std.testing.fuzz(DeferredWaitFuzzCtx{ .rt = &rt, .entry = entry }, fuzzDeferredWaitPending, .{
        .corpus = &(@import("fuzz_seed").slices(.{
            &.{ 0, 1, 2, 1, 3 },
            &.{ 0, 8, 32, 0, 16, 1 },
            &.{ 0, 4 | 8, 1, 0, 5 | 8, 1 },
            &.{ 0, 6, 1, 0, 7, 3 },
        }) ++ @import("fuzz_corpus").deferred_wait_pending.*),
    });
}

test "cancelDelivery and cancelReservation delete unpublished terminal entries only" {
    if (comptime builtin.target.os.tag == .wasi or builtin.single_threaded) return;
    var rt = Runtime.init(ta);
    defer rt.deinit();
    const zio = io_mod.getIo();

    const unpub = try Entry.init(&rt, pinInput("cd-unpub", "true", 0, null));
    unpub.state = .{ .stopped = null };
    rt.entries[0] = unpub;
    var snap_a = try rt.prepareSnapshot(ta, "cd-unpub");
    defer snap_a.deinit(ta);
    try std.testing.expectError(error.UnknownReservation, rt.cancelDelivery("cd-unpub", snap_a.reservation_id +% 1));
    try std.testing.expect(rt.stateFor("cd-unpub") != null);
    try rt.cancelDelivery("cd-unpub", snap_a.reservation_id);
    try std.testing.expectEqual(@as(?SnapshotState, null), rt.stateFor("cd-unpub"));

    const unpub_res = try Entry.init(&rt, pinInput("cd-res", "true", 0, null));
    unpub_res.state = .{ .stopped = null };
    rt.entries[0] = unpub_res;
    var snap_b = try rt.prepareSnapshot(ta, "cd-res");
    defer snap_b.deinit(ta);
    try rt.cancelReservation(snap_b.reservation_id);
    try std.testing.expectEqual(@as(?SnapshotState, null), rt.stateFor("cd-res"));

    const pub_entry = try Entry.init(&rt, pinInput("cd-pub", "true", 0, null));
    pub_entry.published_running = true;
    pub_entry.state = .{ .stopped = null };
    rt.entries[0] = pub_entry;
    var snap_c = try rt.prepareSnapshot(ta, "cd-pub");
    defer snap_c.deinit(ta);
    try rt.cancelDelivery("cd-pub", snap_c.reservation_id);
    try std.testing.expect(rt.stateFor("cd-pub") != null);
    try std.testing.expect(!pub_entry.pending_delete);

    rt.mutex.lockUncancelable(zio);
    const live = rt.liveCountLocked();
    rt.mutex.unlock(zio);
    try std.testing.expectEqual(@as(usize, 1), live);
}

test "pollPendingRun holds ceiling while requested yet yields on exit, steering, or release" {
    if (comptime builtin.target.os.tag == .wasi or builtin.single_threaded) return;
    var rt = Runtime.init(ta);
    defer rt.deinit();
    const entry = try Entry.init(&rt, pinInput("hc-1", "true", 0, null));
    entry.state = .running;
    rt.entries[0] = entry;
    const now = io_mod.awakeMilliTimestamp();
    var pending: PendingRun = .{
        .execution_id = "hc-1",
        .started_ms = now,
        .yield_time_ms = 0,
        .quiet_wait = quiet_notice.beginWait(now, now, 0, quietLimitMs()),
        .hold_ceiling = true,
    };

    try std.testing.expectEqual(.still_running, std.meta.activeTag(try rt.pollPendingRun(ta, &pending, null, null, null)));
    try std.testing.expect(pending.ceiling_reached);
    try std.testing.expect(!entry.published_running);

    var steer = std.atomic.Value(bool).init(true);
    pending.steer_yield_immediate = true;
    try std.testing.expectEqual(.done, std.meta.activeTag(Runtime.stepCapturedRun(entry, &pending, null, &steer, null)));
    steer.store(false, .seq_cst);
    pending.steer_yield_immediate = false;

    entry.state = .{ .stopped = null };
    switch (try rt.pollPendingRun(ta, &pending, null, null, null)) {
        .ready => |snap| {
            var mut = snap;
            mut.deinit(ta);
        },
        else => return error.TestUnexpectedResult,
    }
    entry.delivery = .{};
    entry.state = .running;
    entry.published_running = false;
    pending.hold_ceiling = false;
    switch (try rt.pollPendingRun(ta, &pending, null, null, null)) {
        .ready => |snap| {
            var mut = snap;
            defer mut.deinit(ta);
            try std.testing.expectEqual(SnapshotState.running, mut.snapshot.state);
        },
        else => return error.TestUnexpectedResult,
    }
    try std.testing.expect(entry.published_running);
}

const pending_run_hold_ceiling_buffer_bytes = 256;

test "pending_run_hold_ceiling saved seeds fit buffer" {
    try @import("fuzz_seed").expectSavedSlicesWithin(@import("fuzz_corpus").pending_run_hold_ceiling, pending_run_hold_ceiling_buffer_bytes);
}

test "pending_run_hold_ceiling preserves ceiling hold and cancel delete invariants" {
    if (comptime builtin.target.os.tag == .wasi or builtin.single_threaded) return;
    const Runner = struct {
        fn run(ctx: DeferredWaitFuzzCtx, smith: *std.testing.Smith) !void {
            var buf: [pending_run_hold_ceiling_buffer_bytes]u8 = undefined;
            const ops = buf[0..smith.slice(&buf)];
            const rt = ctx.rt;
            const entry = ctx.entry;
            entry.state = .running;
            entry.barrier = .{};
            entry.published_running = false;
            entry.pending_delete = false;
            entry.delivery = .{};
            const now = io_mod.awakeMilliTimestamp();
            var pending: PendingRun = .{
                .execution_id = "hc-fz",
                .started_ms = now,
                .yield_time_ms = 0,
                .quiet_wait = quiet_notice.beginWait(now, now, 0, quietLimitMs()),
                .steer_yield_immediate = true,
            };
            var cancel = std.atomic.Value(bool).init(false);
            var steer = std.atomic.Value(bool).init(false);
            var reserved: ?u64 = null;
            var next_rid: u64 = 0;
            for (ops) |b| {
                switch (b & 7) {
                    0 => pending.hold_ceiling = (b & 8) != 0,
                    1 => entry.state = if ((b & 8) != 0) .running else .{ .stopped = null },
                    2 => entry.published_running = (b & 8) != 0,
                    3 => cancel.store((b & 8) != 0, .seq_cst),
                    4 => steer.store((b & 8) != 0, .seq_cst),
                    5 => {
                        const step = Runtime.stepCapturedRun(entry, &pending, &cancel, &steer, null);
                        if (entry.isTerminal()) {
                            try std.testing.expectEqual(Runtime.CapturedStep{ .done = false }, step);
                        } else if (cancel.load(.seq_cst)) {
                            try std.testing.expectEqual(Runtime.CapturedStep.cancelled, step);
                        } else if (pending.hold_ceiling and !steer.load(.seq_cst)) {
                            try std.testing.expectEqual(Runtime.CapturedStep.still_running, step);
                            try std.testing.expect(pending.ceiling_reached);
                        } else {
                            try std.testing.expectEqual(.done, std.meta.activeTag(step));
                        }
                    },
                    6 => if (reserved) |rid| {
                        const bad = (b & 8) != 0;
                        const res = rt.cancelEntryDelivery(entry, if (bad) rid +% 1 else rid);
                        if (bad) {
                            try std.testing.expectError(error.UnknownReservation, res);
                            try std.testing.expect(!entry.pending_delete);
                        } else {
                            try res;
                            reserved = null;
                            try std.testing.expectEqual(entry.isTerminal() and !entry.published_running, entry.pending_delete);
                            try std.testing.expectEqual(@as(?u64, null), if (entry.delivery.reservation) |r| r.waiter_id else null);
                            entry.pending_delete = false;
                        }
                    } else {
                        next_rid += 1;
                        entry.delivery = try entry.delivery.prepare(next_rid, 0);
                        reserved = next_rid;
                    },
                    7 => pending.ceiling_reached = false,
                    else => unreachable,
                }
            }
            entry.delivery = .{};
            entry.pending_delete = false;
        }
    };
    var rt = Runtime.init(ta);
    defer rt.deinit();
    const entry = try Entry.init(&rt, pinInput("hc-fz", "true", 0, null));
    rt.entries[0] = entry;
    try std.testing.fuzz(DeferredWaitFuzzCtx{ .rt = &rt, .entry = entry }, Runner.run, .{
        .corpus = &(@import("fuzz_seed").slices(.{
            &.{ 0 | 8, 5, 0, 5 },
            &.{ 0 | 8, 5, 1, 5, 6, 6 },
            &.{ 0 | 8, 5, 4 | 8, 5, 3 | 8, 5 },
            &.{ 1, 6, 6 | 8, 6, 2 | 8, 6, 6 },
        }) ++ @import("fuzz_corpus").pending_run_hold_ceiling.*),
    });
}

test "registerTty and updateTty propagate output_truncated and output_incomplete" {
    const alloc = std.testing.allocator;
    var runtime = Runtime.init(alloc);
    defer runtime.deinit();

    // initTty with output_truncated=true sets both flags and preserves prior_output_truncated after commitDelivery.
    {
        var p1 = try runtime.registerTty(alloc, .{
            .execution_id = "tty-init-trunc",
            .command = "less",
            .state = .running,
            .output = "page1\n",
            .replay_output = "\x1b[?1049hpage1\n",
            .output_truncated = true,
            .max_output_bytes = 4096,
            .published_running = true,
        });
        defer p1.deinit(alloc);
        try std.testing.expect(p1.snapshot.output_truncated);
        try std.testing.expect(p1.snapshot.prior_output_truncated);
        try runtime.commitDelivery(p1.snapshot.execution_id, p1.reservation_id);

        var p2 = try runtime.updateTty(alloc, .{
            .execution_id = "tty-init-trunc",
            .command = "",
            .state = .{ .completed = .{ .exit_code = 0 } },
            .output = "",
            .max_output_bytes = 4096,
            .published_running = true,
        });
        defer p2.deinit(alloc);
        try std.testing.expect(!p2.snapshot.output_truncated);
        try std.testing.expect(p2.snapshot.prior_output_truncated);
        try std.testing.expect(p2.snapshot.output_file != null);
        try runtime.commitDelivery(p2.snapshot.execution_id, p2.reservation_id);
    }

    // initTty with output_incomplete=true sets output_truncated and prior_output_truncated.
    {
        var p1 = try runtime.registerTty(alloc, .{
            .execution_id = "tty-init-incomp",
            .command = "cat",
            .state = .running,
            .output = "gap\n",
            .output_incomplete = true,
            .max_output_bytes = 4096,
            .published_running = true,
        });
        defer p1.deinit(alloc);
        try std.testing.expect(p1.snapshot.output_truncated);
        try std.testing.expect(p1.snapshot.output_incomplete);
        try std.testing.expect(p1.snapshot.prior_output_truncated);
        try runtime.commitDelivery(p1.snapshot.execution_id, p1.reservation_id);

        var p2 = try runtime.updateTty(alloc, .{
            .execution_id = "tty-init-incomp",
            .command = "",
            .state = .{ .completed = .{ .exit_code = 0 } },
            .output = "done\n",
            .max_output_bytes = 4096,
            .published_running = true,
        });
        defer p2.deinit(alloc);
        try std.testing.expect(p2.snapshot.prior_output_truncated);
        try std.testing.expect(p2.snapshot.output_file != null);
        try runtime.commitDelivery(p2.snapshot.execution_id, p2.reservation_id);
    }

    // applyTtyUpdateLocked with output_truncated=true persists across commitDelivery to terminal snapshot.
    {
        var p1 = try runtime.registerTty(alloc, .{
            .execution_id = "tty-upd-trunc",
            .command = "sh",
            .state = .running,
            .output = "hi\n",
            .max_output_bytes = 4096,
            .published_running = true,
        });
        defer p1.deinit(alloc);
        try std.testing.expect(!p1.snapshot.output_truncated);
        try std.testing.expect(!p1.snapshot.prior_output_truncated);
        try runtime.commitDelivery(p1.snapshot.execution_id, p1.reservation_id);

        var p2 = try runtime.updateTty(alloc, .{
            .execution_id = "tty-upd-trunc",
            .command = "",
            .state = .running,
            .output = "alt\n",
            .output_truncated = true,
            .max_output_bytes = 4096,
            .published_running = true,
        });
        defer p2.deinit(alloc);
        try std.testing.expect(p2.snapshot.output_truncated);
        try std.testing.expect(p2.snapshot.prior_output_truncated);
        try runtime.commitDelivery(p2.snapshot.execution_id, p2.reservation_id);

        var p3 = try runtime.updateTty(alloc, .{
            .execution_id = "tty-upd-trunc",
            .command = "",
            .state = .{ .completed = .{ .exit_code = 0 } },
            .output = "after\n",
            .max_output_bytes = 4096,
            .published_running = true,
        });
        defer p3.deinit(alloc);
        try std.testing.expect(!p3.snapshot.output_truncated);
        try std.testing.expect(p3.snapshot.prior_output_truncated);
        try std.testing.expect(p3.snapshot.output_file != null);
        try runtime.commitDelivery(p3.snapshot.execution_id, p3.reservation_id);
    }
}
