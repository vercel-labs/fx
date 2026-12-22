//! fx's hooks runtime for one process: the loaded hook files, reloaded when
//! they change, and the one call every fx event makes.

const std = @import("std");
const fmt_rt = @import("../shared/fmt_rt.zig");
const collections = @import("../shared/collections.zig");
const text_utils = @import("../shared/text_utils.zig");
const hooks = @import("../../hooks/hooks.zig");
const loader = @import("loader.zig");
const NativeHost = @import("native.zig").NativeHost;
const io_mod = @import("../shared/io.zig");
const debug_trace = @import("../shared/debug_trace.zig");
const close_latch = @import("../shared/close_latch.zig");
const trust = @import("trust.zig");
const profile_paths = @import("../shared/profile_paths.zig");
const process = @import("process.zig");
const process_group = @import("../shared/process_group.zig");
const testing_hook_signal = if (@import("builtin").is_test)
    @import("../shared/testing_hook_signal.zig")
else
    struct {};
const testing_fifo = @import("../shared/testing_fifo.zig");
const testing_pid = @import("../shared/testing_pid.zig");

pub const Options = struct {
    /// The `experimental.hooks` setting. When false, fx reads no hook file and runs no hook.
    enabled: bool,
    home: ?[]const u8,
    workspace_root: []const u8,
};

/// Counts for notices, `fx hook list`, and `fx status`.
pub const Summary = struct { hooks: usize = 0, pending: usize = 0, problems: usize = 0, disabled: usize = 0 };

/// Lock-only snapshot of runtime state for `/trace`; reads no files and allocates nothing.
pub const TraceSnapshot = struct {
    enabled: bool = false,
    trusted: usize = 0,
    waiting: usize = 0,
    changed: usize = 0,
    disabled: usize = 0,
    trust_refused: bool = false,
    v1_migrating: bool = false,
    newer_version: bool = false,
    in_flight_event: ?[]const u8 = null,
};

/// What a surface knows about a session when it starts; copied by the runtime.
const SessionInfo = struct {
    session_id: []const u8,
    surface: hooks.Surface,
    cwd: []const u8,
    /// The mode the session's turn started in. SessionEnd reports it only when
    /// `deinit` ends a session that its surface left open; `endSession` takes
    /// the mode the session ends in.
    permission_mode: []const u8,
    /// Whether this surface's hooks must be trusted before they run.
    trust_required: bool,
};

/// A session that started in this process and has not ended. Its strings and context are owned.
const SessionEntry = struct {
    info: SessionInfo,
    /// The start context, already cut to the text limit.
    context: ?[]u8 = null,
    /// The key of the held-hooks notice the person was last told in this session, or 0. Changes only under `mutex`.
    held_notice_key: u64 = 0,
    /// Whether this session was already told about a v1 or newer trust file. Changes only under `mutex`.
    warned_v1: bool = false,
    warned_newer: bool = false,
};

/// The hook files whose hooks do not run here, as the notices name them: repo files by their path in the workspace,
/// the person's own files as `~/.fx/...`. Strings are allocated with the caller's arena.
pub const Held = struct {
    /// How many enabled hooks wait for trust, and their files.
    waiting_hooks: usize = 0,
    waiting_files: []const []const u8 = &.{},
    /// The files whose hooks changed since the person approved them.
    changed_files: []const []const u8 = &.{},
};

/// A note for one session's next turn. Both strings are owned.
const PendingNote = struct {
    session_id: []u8,
    text: []u8,
};

/// One answer an InstructionsLoaded hook gave. The session id and the path are owned.
const InstructionDecision = struct {
    session_id: []u8,
    path: []u8,
    stamp: u64,
    allow: bool,
};

/// One loaded snapshot and how many threads hold it. `refs` changes only under the runtime's mutex.
const Shared = struct { snapshot: loader.Snapshot, refs: u32 = 0 };

/// Notes queued for sessions' next turns, across every session. Past the cap the oldest note is evicted and
/// traced. A note waits only for its session's next turn, and a turn takes them all, so a long-lived ACP
/// server must not grow the queue without bound when some sessions never take theirs.
const max_pending_notes: usize = 64;
const trace_mask_bytes: usize = 256;
const trace_line_mask_bytes: usize = 512;

/// Answers InstructionsLoaded hooks remember, across every session and path. Past the cap the oldest
/// answer is forgotten. A forgotten answer only makes its hook run again for that file.
const max_instruction_decisions: usize = 512;

/// Background runs from `dispatchDetached` that may run at once. Past the cap a new run is dropped and
/// traced, so a burst of observe-only events cannot start a thread for each one.
const max_detached_runs: usize = 8;

/// How long the SessionEnd hooks of one exit may run together, in milliseconds (R2.5). A SessionEnd hook
/// that needs longer is stopped at this budget. The sessions of one exit share it, so exit waits at most
/// this long for them.
const session_end_exit_budget_ms: i64 = 1500;

/// Do not copy a Runtime after `init`: the host it gives the engine points into it.
pub const Runtime = struct {
    alloc: std.mem.Allocator,
    enabled: std.atomic.Value(bool),
    home: ?[]u8,
    workspace_root: []u8,
    /// Tests set `native.base_env`.
    native: NativeHost = .{},
    mutex: std.Io.Mutex = .init,
    /// Serializes appends to the run log. Separate from `mutex`, so a slow disk never holds the registry. Changes only under `log_mutex`.
    log_mutex: std.Io.Mutex = .init,
    current: ?*Shared = null,
    /// Incremented under `mutex` whenever `enabled` or `workspace_root` changes so a concurrent `refresh` drops stale loads.
    generation: u64 = 1,
    /// The `generation` that produced `current`, or 0 before the first load. Changes only under `mutex`.
    loaded_generation: u64 = 0,
    /// Sessions that started here and have not ended. Changes only under `mutex`.
    sessions: collections.List(SessionEntry) = .empty,
    /// The held-hooks notice key last told to a turn with no session (`--no-save`). Changes only under `mutex`.
    process_held_notice_key: u64 = 0,
    /// Whether a turn with no session (`--no-save`) was already told about a v1 or newer trust file. Changes only under `mutex`.
    process_warned_v1: bool = false,
    process_warned_newer: bool = false,
    /// The file name of the most recently entered event currently executing in `engine.run`, or null when idle.
    /// Guarded by `in_flight_count` (not LIFO save/restore) so concurrent runs finishing out of order never leave it stale.
    /// Changes only under `mutex`.
    in_flight_event: ?[]const u8 = null,
    /// Number of `engine.run` calls currently executing. Changes only under `mutex`.
    in_flight_count: usize = 0,
    /// Notes queued for a session's next turn, in the order they were queued. Changes only under `mutex`.
    pending_notes: collections.List(PendingNote) = .empty,
    /// The answers InstructionsLoaded hooks gave, one per session and path. Changes only under `mutex`.
    instruction_decisions: collections.List(InstructionDecision) = .empty,
    /// Background runs from `dispatchDetached` that have not finished, for the cap. Changes only under `mutex`.
    detached_running: usize = 0,
    /// Every background run from `dispatchDetached`. `waitDetached` awaits it, so `deinit` waits for the last one.
    detached_group: std.Io.Group = .init,
    /// Set when `deinit` begins. A background run that sees it stops at once, so exit does not wait out its timeout.
    exiting: std.atomic.Value(bool) = .init(false),
    /// Set when the process is ending on an interrupting signal; exit `SessionEnd` hooks are skipped.
    interrupted_exit: std.atomic.Value(bool) = .init(false),
    /// The awake-clock time this runtime's exit SessionEnd hooks must finish by. Zero until the first exit sets it.
    exit_deadline_ms: std.atomic.Value(i64) = .init(0),

    /// Copies the paths. Reads no file; the first `refresh` does.
    pub fn init(alloc: std.mem.Allocator, options: Options) std.mem.Allocator.Error!Runtime {
        const workspace_root = try alloc.dupe(u8, options.workspace_root);
        errdefer alloc.free(workspace_root);
        const home = if (options.home) |path| try alloc.dupe(u8, path) else null;
        return .{
            .alloc = alloc,
            .enabled = .init(options.enabled),
            .home = home,
            .workspace_root = workspace_root,
            .native = .{ .owner = process_group.newOwner() },
        };
    }

    pub fn isEnabled(self: *const Runtime) bool {
        return self.enabled.load(.acquire);
    }

    /// Updates `experimental.hooks` atomically, bumps the refresh generation, and clears `current` when disabling.
    pub fn setEnabled(self: *Runtime, on: bool) void {
        const io = io_mod.getIo();
        var old: ?*Shared = null;
        self.mutex.lockUncancelable(io);
        self.enabled.store(on, .release);
        self.generation += 1;
        if (!on) old = self.replaceCurrentLocked(null);
        self.mutex.unlock(io);
        if (old) |finished| self.destroyShared(finished);
    }

    pub fn owner(self: *const Runtime) process_group.Owner {
        return self.native.owner;
    }

    /// Marks this runtime's exit as interrupted by a signal so exit `SessionEnd` hooks are skipped.
    pub fn markInterruptedExit(self: *Runtime) void {
        self.interrupted_exit.store(true, .release);
    }

    /// The awake-clock time an exit's SessionEnd hooks must finish by, or null for a session that does not end
    /// at exit. The first exit sets the deadline, and every later exit of this runtime uses it, so the runtime
    /// shares one budget (R2.5). TUI and ACP reach it through `endSession`, and `deinit` through `endOpenSessions`.
    fn exitDeadline(self: *Runtime, reason: []const u8) ?i64 {
        if (!std.mem.eql(u8, reason, "exit")) return null;
        const proposed = awakeMs() + session_end_exit_budget_ms;
        // Zero means not set yet. A failed swap means another exit set it first, so its deadline is the one to use.
        if (self.exit_deadline_ms.cmpxchgStrong(0, proposed, .acq_rel, .acquire)) |set| return set;
        return proposed;
    }

    /// Sets the awake-clock time by which the SessionEnd hooks of the process's exit must finish: the time the
    /// exit hands over to its save (`closer.exitHandoverMs`), so the hooks share the exit's one budget instead of a
    /// budget of their own (R2.5). An exit deadline set first stands.
    pub fn setExitDeadline(self: *Runtime, deadline_ms: i64) void {
        _ = self.exit_deadline_ms.cmpxchgStrong(0, deadline_ms, .acq_rel, .acquire);
    }

    pub fn deinit(self: *Runtime) void {
        // Exit stays fast (R2.5): background runs stop at once, and the SessionEnd hooks run under a budget.
        // `exiting` is set under `mutex`, the lock `dispatchDetached` holds while it starts a run, so no run starts after this.
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        self.exiting.store(true, .release);
        self.mutex.unlock(io);
        // Stop live hook groups this runtime started before awaiting background runs, so exit does not wait on them (R3.9).
        process_group.killOwned(self.native.owner);
        // A background run still reads this runtime, so wait for it before anything is freed.
        self.waitDetached();
        if (!self.interrupted_exit.load(.acquire) and !process_group.isStopping()) {
            self.endOpenSessions();
        } else {
            self.freeOpenSessions();
        }
        // Stops the hook groups this runtime started and still has live (R3.9). Each runtime stops only its own
        // groups, so a temporary runtime, such as the one `/hook test` makes, leaves the app's hooks running.
        process_group.killOwned(self.native.owner);
        self.freePendingNotes();
        self.freeInstructionDecisions();
        if (self.current) |shared| {
            std.debug.assert(shared.refs == 0);
            self.destroyShared(shared);
        }
        if (self.home) |path| self.alloc.free(path);
        self.alloc.free(self.workspace_root);
        self.* = undefined;
    }

    /// Reads the hook files on the first call, after `setWorkspace`, and whenever a
    /// watched file changed. Otherwise it only stats files. It never fails: an
    /// allocation failure keeps the old snapshot and writes a trace line.
    pub fn refresh(self: *Runtime) void {
        if (!self.isEnabled()) return;
        const io = io_mod.getIo();

        var stale = false;
        var current: ?*Shared = null;
        self.mutex.lockUncancelable(io);
        if (!self.isEnabled()) {
            self.mutex.unlock(io);
            return;
        }
        stale = self.loaded_generation != self.generation;
        current = self.current;
        if (current) |shared| shared.refs += 1;
        self.mutex.unlock(io);

        var need = false;
        if (current) |shared| {
            need = stale or loader.changed(&shared.snapshot);
            self.release(shared);
        } else {
            need = true;
        }
        if (!need) return;

        // Copy the paths under the lock so a concurrent setWorkspace cannot free
        // them while the files are read.
        var home_copy: ?[]u8 = null;
        var root_copy: ?[]u8 = null;
        var gen: u64 = 0;
        self.mutex.lockUncancelable(io);
        if (!self.isEnabled()) {
            self.mutex.unlock(io);
            return;
        }
        gen = self.generation;
        copyPaths(self.alloc, self.home, self.workspace_root, &home_copy, &root_copy) catch {
            self.mutex.unlock(io);
            debug_trace.logf("hooks", "could not reload hook files: out of memory; keeping the last ones", .{});
            return;
        };
        self.mutex.unlock(io);
        defer if (home_copy) |text| self.alloc.free(text);
        defer if (root_copy) |text| self.alloc.free(text);

        var snapshot = loader.load(self.alloc, .{
            .home = home_copy,
            .workspace_root = root_copy.?,
        }) catch {
            debug_trace.logf("hooks", "could not reload hook files: out of memory; keeping the last ones", .{});
            return;
        };

        var dropped = false;
        var out_of_memory = false;
        var old: ?*Shared = null;
        self.mutex.lockUncancelable(io);
        if (!self.isEnabled() or self.generation != gen) {
            dropped = true;
        } else if (self.alloc.create(Shared)) |shared| {
            shared.* = .{ .snapshot = snapshot };
            // Decided under the lock: at zero references no thread can take a new
            // one, since the snapshot is no longer current. Above zero, the last
            // release frees it.
            old = self.replaceCurrentLocked(shared);
            self.loaded_generation = gen;
        } else |_| {
            out_of_memory = true;
        }
        self.mutex.unlock(io);

        if (dropped) {
            snapshot.deinit(self.alloc);
            return;
        }
        if (out_of_memory) {
            snapshot.deinit(self.alloc);
            debug_trace.logf("hooks", "could not reload hook files: out of memory; keeping the last ones", .{});
            return;
        }
        if (old) |finished| self.destroyShared(finished);
    }

    /// Points the runtime at another workspace; clears the active snapshot and cached instruction answers so the next refresh reloads.
    pub fn setWorkspace(self: *Runtime, workspace_root: []const u8) std.mem.Allocator.Error!void {
        const copy = try self.alloc.dupe(u8, workspace_root);
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        const old = self.workspace_root;
        self.workspace_root = copy;
        self.generation += 1;
        const old_shared = self.replaceCurrentLocked(null);
        self.mutex.unlock(io);
        self.alloc.free(old);
        if (old_shared) |finished| self.destroyShared(finished);
    }

    /// Whether any runnable hook listens for this event.
    pub fn wants(self: *Runtime, name: hooks.EventName, match_value: ?[]const u8, trust_required: bool) bool {
        return self.wantsEvent(.{ .name = name, .scope = match_only_scope, .match_value = match_value }, trust_required);
    }

    /// Whether any runnable hook listens for `ev`, by the engine's own check
    /// before a run (`Engine.wantsEvent`): each of its names, and a name an
    /// older fx gave its tool.
    pub fn wantsEvent(self: *Runtime, ev: hooks.Event, trust_required: bool) bool {
        if (!self.isEnabled()) return false;

        const shared = self.acquire() orelse return false;
        defer self.release(shared);

        const runnable = shared.snapshot.runnable(self.alloc, trust_required) catch {
            debug_trace.logf("hooks", "could not list runnable hooks: out of memory", .{});
            return true;
        };
        defer self.alloc.free(runnable);

        const engine = hooks.Engine{ .host = self.native.host() };
        return engine.wantsEvent(runnable, ev);
    }

    /// Runs every runnable hook for `ev` and merges their answers.
    /// Null when nothing listens. The caller owns the outcome, allocated with `alloc`.
    pub fn dispatch(
        self: *Runtime,
        alloc: std.mem.Allocator,
        ev: hooks.Event,
        trust_required: bool,
        cancel: ?*const std.atomic.Value(bool),
    ) std.mem.Allocator.Error!?hooks.Outcome {
        return self.dispatchOn(alloc, ev, trust_required, cancel, null);
    }

    /// Runs every matching hook in `snapshot` allowed by `filter`, without checking `isEnabled()` or `exiting`
    /// (used by `fx hook test` on one pre-loaded snapshot and by pinned `dispatchDetached` runs).
    /// Null when nothing listens. The caller owns the outcome, allocated with `alloc`.
    pub fn dispatchWithSnapshot(
        self: *Runtime,
        alloc: std.mem.Allocator,
        snapshot: *const loader.Snapshot,
        ev: hooks.Event,
        filter: loader.RunFilter,
        cancel: ?*const std.atomic.Value(bool),
    ) std.mem.Allocator.Error!?hooks.Outcome {
        close_latch.holdWhileClosing("hook");
        return self.dispatchSnapshot(alloc, snapshot, ev, filter, cancel, null);
    }

    /// `dispatch` with an optional awake-clock deadline. The exit path passes `exitDeadline`.
    ///
    /// Every hook fx runs, in the foreground or the background, passes `close_latch.holdWhileClosing` before taking
    /// any lock, so once a close saved the turns, no hook runs (`tests/tla/recovery/HeadlessClose.tla` NoStepAfterClose).
    fn dispatchOn(
        self: *Runtime,
        alloc: std.mem.Allocator,
        ev: hooks.Event,
        trust_required: bool,
        cancel: ?*const std.atomic.Value(bool),
        deadline_ms: ?i64,
    ) std.mem.Allocator.Error!?hooks.Outcome {
        close_latch.holdWhileClosing("hook");
        if (!self.isEnabled()) return null;
        const shared = self.acquire() orelse return null;
        defer self.release(shared);
        const filter: loader.RunFilter = if (trust_required) .trusted_and_changed else .all;
        return self.dispatchSnapshot(alloc, &shared.snapshot, ev, filter, cancel, deadline_ms);
    }

    fn dispatchSnapshot(
        self: *Runtime,
        alloc: std.mem.Allocator,
        snapshot: *const loader.Snapshot,
        ev: hooks.Event,
        filter: loader.RunFilter,
        cancel: ?*const std.atomic.Value(bool),
        deadline_ms: ?i64,
    ) std.mem.Allocator.Error!?hooks.Outcome {
        const runnable = try snapshot.runnableFiltered(alloc, filter);
        defer alloc.free(runnable);

        var run_host = RunHost{
            .native = &self.native,
            .deadline_ms = deadline_ms,
            .snapshot = snapshot,
            .trust_required = filter != .all,
            .cancel = cancel,
        };
        const engine = hooks.Engine{ .host = run_host.host() };
        if (!engine.wantsEvent(runnable, ev)) return null;

        self.enterInFlight(ev.name.fileName());
        defer self.leaveInFlight();

        const outcome = try engine.run(alloc, runnable, ev, cancel);
        // Background runs come through here too, so one call logs both.
        if (outcome.ran > 0 or outcome.changed > 0) self.logRun(ev, &outcome);
        return outcome;
    }

    /// Appends one line for a run where a user hook ran. It takes only `log_mutex`, never `mutex`,
    /// so a slow disk cannot hold up the registry. A failure drops the line and traces why.
    fn logRun(self: *Runtime, ev: hooks.Event, outcome: *const hooks.Outcome) void {
        const home = self.home orelse {
            debug_trace.logf("hooks", "dropped hook run log line: no home directory", .{});
            return;
        };
        const line = runLogLine(self.alloc, ev, outcome) catch |err| {
            debug_trace.logf("hooks", "dropped hook run log line: {s}", .{@errorName(err)});
            return;
        };
        defer self.alloc.free(line);

        const io = io_mod.getIo();
        self.log_mutex.lockUncancelable(io);
        defer self.log_mutex.unlock(io);
        appendRunLog(home, line) catch |err| {
            if (err == error.TrustFileBusy) {
                debug_trace.logf("hooks", "dropped kind=run log line bytes={d} reason=busy", .{line.len});
                return;
            }
            if (err == error.DurablePathUnsafe) {
                debug_trace.logf("hooks", "dropped kind=run log line bytes={d} reason=unsafe path or permissions", .{line.len});
                return;
            }
            debug_trace.logf("hooks", "dropped hook run log line: {s}", .{@errorName(err)});
        };
    }

    /// Runs the hooks for an observe-only event as a background `std.Io` task against the pinned current snapshot
    /// and returns at once. The outcome is not used; its notices are traced. `deinit` waits for every run started here.
    pub fn dispatchDetached(self: *Runtime, ev: hooks.Event, trust_required: bool) void {
        if (!self.wantsEvent(ev, trust_required)) return;
        const label = ev.name.fileName();

        // The enabled/exit check, the cap, the snapshot pin, and the group call share one lock hold. `deinit` sets
        // `exiting` under the same lock before it awaits the group, so every run this call starts is one `deinit` waits for.
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (!self.isEnabled()) return;
        if (self.exiting.load(.acquire)) {
            debug_trace.logf("hooks", "dropped background {s} hooks: the runtime is exiting", .{label});
            return;
        }
        if (self.detached_running >= max_detached_runs) {
            debug_trace.logf("hooks", "dropped kind=background hook run event={s} bytes={d} reason=too many running", .{ label, eventBytes(ev) });
            return;
        }
        const shared = self.current orelse return;

        // The job copies every string the event borrows, so the caller's buffers may go away.
        const job = self.alloc.create(DetachedJob) catch {
            debug_trace.logf("hooks", "dropped background {s} hooks: out of memory", .{label});
            return;
        };
        job.arena = std.heap.ArenaAllocator.init(self.alloc);
        job.event = copyEvent(job.arena.allocator(), ev) catch {
            job.arena.deinit();
            self.alloc.destroy(job);
            debug_trace.logf("hooks", "dropped background {s} hooks: out of memory", .{label});
            return;
        };
        job.snapshot = shared;
        job.filter = if (trust_required) .trusted_and_changed else .all;

        // Pin the snapshot and take the running slot before the task starts. On error both unwind under the same lock.
        shared.refs += 1;
        self.detached_running += 1;
        self.detached_group.concurrent(io, detachedMain, .{ self, job }) catch |err| {
            self.detached_running -= 1;
            shared.refs -= 1;
            job.arena.deinit();
            self.alloc.destroy(job);
            debug_trace.logf("hooks", "dropped background {s} hooks: {s}", .{ label, @errorName(err) });
            return;
        };
    }

    /// Waits until every background run started by `dispatchDetached` has finished.
    pub fn waitDetached(self: *Runtime) void {
        const io = io_mod.getIo();
        const prev = io.swapCancelProtection(.blocked);
        defer _ = io.swapCancelProtection(prev);
        self.detached_group.await(io) catch |err| {
            debug_trace.logf("hooks", "waitDetached failed: {s}", .{@errorName(err)});
        };
    }

    /// Keeps `note` for the session's next turn only. It works whether or not the session has had a
    /// turn yet. The note is cut to the text limit, with a trace when it is cut. When the queue is
    /// full, the oldest queued note is evicted.
    pub fn queueSessionNote(self: *Runtime, session_id: []const u8, note: []const u8) std.mem.Allocator.Error!void {
        const cut = hooks.limits.cutChars(note, hooks.limits.text_chars);
        if (cut.was_cut and debug_trace.isScopeEnabled("hooks")) {
            var id_buf: [trace_mask_bytes]u8 = undefined;
            debug_trace.logf("hooks", "note for {s} cut to {d} characters", .{ maskTrace(&id_buf, session_id), hooks.limits.text_chars });
        }
        const owned_id = try self.alloc.dupe(u8, session_id);
        errdefer self.alloc.free(owned_id);
        const owned_text = try self.alloc.dupe(u8, cut.text);
        errdefer self.alloc.free(owned_text);

        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (self.pending_notes.items.len >= max_pending_notes) {
            const oldest = self.pending_notes.orderedRemove(0);
            debug_trace.logf("hooks", "dropped kind=queued hook note bytes={d} reason=queue full", .{oldest.text.len});
            freePendingNote(self.alloc, oldest);
            self.pending_notes.appendAssumeCapacity(.{ .session_id = owned_id, .text = owned_text });
            return;
        }
        try self.pending_notes.append(self.alloc, .{ .session_id = owned_id, .text = owned_text });
    }

    /// Removes and frees every note queued for `session_id`.
    pub fn clearSessionNotes(self: *Runtime, session_id: []const u8) void {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        _ = self.removeSessionNotesLocked(session_id);
    }

    /// Takes the newest notes queued for `session_id` that fit within `hooks.limits.max_merged_context_chars`,
    /// joined by a blank line in the order they were queued. Null when there are none. All queued notes for
    /// `session_id` leave the queue, so each reaches at most one turn.
    pub fn takeSessionNotes(self: *Runtime, alloc: std.mem.Allocator, session_id: []const u8) std.mem.Allocator.Error!?[]u8 {
        comptime std.debug.assert(hooks.limits.text_chars <= hooks.limits.max_merged_context_chars);
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);

        // Walk backward to select the newest notes that fit within the combined character cap,
        // then build the joined text in queue order before removing any note so OOM keeps them all.
        var total_chars: usize = 0;
        var first_kept_index: ?usize = null;
        var dropped_older = false;
        var rev = self.pending_notes.items.len;
        while (rev > 0) {
            rev -= 1;
            const note = self.pending_notes.items[rev];
            if (!std.mem.eql(u8, note.session_id, session_id)) continue;
            const note_chars = hooks.limits.cutChars(note.text, hooks.limits.max_merged_context_chars).chars;
            const sep_chars: usize = if (first_kept_index != null) 2 else 0;
            if (total_chars + sep_chars + note_chars > hooks.limits.max_merged_context_chars) {
                dropped_older = true;
                break;
            }
            total_chars += sep_chars + note_chars;
            first_kept_index = rev;
        }
        const start = first_kept_index orelse return null;

        var joined: std.ArrayList(u8) = .empty;
        errdefer joined.deinit(alloc);
        var found = false;
        for (self.pending_notes.items[start..]) |note| {
            if (!std.mem.eql(u8, note.session_id, session_id)) continue;
            if (found) try joined.appendSlice(alloc, "\n\n");
            try joined.appendSlice(alloc, note.text);
            found = true;
        }
        const text = try joined.toOwnedSlice(alloc);
        _ = self.removeSessionNotesLocked(session_id);
        if (dropped_older) {
            debug_trace.logf("hooks", "dropped older queued hook notes past {d} character cap", .{hooks.limits.max_merged_context_chars});
        }
        return text;
    }

    /// The answer the session's InstructionsLoaded hooks gave for `path` at `stamp`, or null when none
    /// was given at that stamp. A changed stamp is no answer, so the file is asked again.
    pub fn instructionDecision(self: *Runtime, session_id: []const u8, path: []const u8, stamp: u64) ?bool {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        for (self.instruction_decisions.items) |decision| {
            if (!std.mem.eql(u8, decision.session_id, session_id)) continue;
            if (!std.mem.eql(u8, decision.path, path)) continue;
            return if (decision.stamp == stamp) decision.allow else null;
        }
        return null;
    }

    /// Remembers the answer for `path` in `session_id` at `stamp`. A new stamp for the same path
    /// replaces the answer kept for it.
    pub fn rememberInstructionDecision(self: *Runtime, session_id: []const u8, path: []const u8, stamp: u64, allow: bool) std.mem.Allocator.Error!void {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        for (self.instruction_decisions.items) |*decision| {
            if (!std.mem.eql(u8, decision.session_id, session_id)) continue;
            if (!std.mem.eql(u8, decision.path, path)) continue;
            decision.stamp = stamp;
            decision.allow = allow;
            return;
        }
        const owned_session = try self.alloc.dupe(u8, session_id);
        errdefer self.alloc.free(owned_session);
        const owned_path = try self.alloc.dupe(u8, path);
        errdefer self.alloc.free(owned_path);
        try self.instruction_decisions.append(self.alloc, .{
            .session_id = owned_session,
            .path = owned_path,
            .stamp = stamp,
            .allow = allow,
        });
        if (self.instruction_decisions.items.len > max_instruction_decisions) {
            const oldest = self.instruction_decisions.orderedRemove(0);
            debug_trace.logf("hooks", "dropped kind=instruction answer bytes={d} reason=cache full", .{oldest.path.len});
            freeInstructionDecision(self.alloc, oldest);
        }
    }

    /// Removes and frees the queued notes for `session_id`. Returns how many. Caller holds `mutex`.
    fn removeSessionNotesLocked(self: *Runtime, session_id: []const u8) usize {
        var removed: usize = 0;
        var index: usize = 0;
        while (index < self.pending_notes.items.len) {
            if (std.mem.eql(u8, self.pending_notes.items[index].session_id, session_id)) {
                freePendingNote(self.alloc, self.pending_notes.orderedRemove(index));
                removed += 1;
            } else {
                index += 1;
            }
        }
        return removed;
    }

    /// Removes and frees the instruction answers for `session_id`. Returns how many. Caller holds `mutex`.
    fn removeInstructionDecisionsLocked(self: *Runtime, session_id: []const u8) usize {
        var removed: usize = 0;
        var index: usize = 0;
        while (index < self.instruction_decisions.items.len) {
            if (std.mem.eql(u8, self.instruction_decisions.items[index].session_id, session_id)) {
                freeInstructionDecision(self.alloc, self.instruction_decisions.orderedRemove(index));
                removed += 1;
            } else {
                index += 1;
            }
        }
        return removed;
    }

    /// Drops what an ended session left here: its queued notes and its instruction answers.
    /// Caller holds `mutex`. Traces the counts when anything was dropped.
    fn dropSessionStateLocked(self: *Runtime, session_id: []const u8) void {
        const notes = self.removeSessionNotesLocked(session_id);
        const decisions = self.removeInstructionDecisionsLocked(session_id);
        if (notes + decisions > 0) {
            debug_trace.logf("hooks", "ended session dropped {d} queued notes and {d} instruction answers", .{ notes, decisions });
        }
    }

    /// Frees every remembered instruction answer while keeping the backing list. Caller holds `mutex`.
    fn clearInstructionDecisionsLocked(self: *Runtime) void {
        for (self.instruction_decisions.items) |decision| freeInstructionDecision(self.alloc, decision);
        self.instruction_decisions.clearRetainingCapacity();
    }

    /// Frees the answers InstructionsLoaded hooks gave. Only `deinit` calls it, after the background runs finish.
    fn freeInstructionDecisions(self: *Runtime) void {
        for (self.instruction_decisions.items) |decision| freeInstructionDecision(self.alloc, decision);
        self.instruction_decisions.deinit(self.alloc);
    }

    /// Frees the notes that nothing took. Only `deinit` calls it, after the background runs finish.
    fn freePendingNotes(self: *Runtime) void {
        for (self.pending_notes.items) |note| freePendingNote(self.alloc, note);
        self.pending_notes.deinit(self.alloc);
    }

    /// The hook files whose hooks wait for trust or changed since the person approved them, for the notices. Empty when
    /// hooks are off, nothing is loaded, or the trust file was refused (a problem says so). Runs no hook.
    pub fn heldHooks(self: *Runtime, arena: std.mem.Allocator) std.mem.Allocator.Error!Held {
        if (!self.isEnabled()) return .{};
        const shared = self.acquire() orelse return .{};
        defer self.release(shared);
        const snapshot = &shared.snapshot;
        if (snapshot.trust_refused) return .{};
        var held: Held = .{ .waiting_hooks = snapshot.countInState(.waits_for_trust) };
        var waiting: collections.List([]const u8) = .empty;
        var changed_files: collections.List([]const u8) = .empty;
        for (snapshot.hooks, 0..) |_, index| {
            if (snapshot.disabled[index]) continue;
            const list = switch (snapshot.stateOf(index)) {
                .runs => continue,
                .waits_for_trust => &waiting,
                .changed => &changed_files,
            };
            const shown = try loader.shownName(arena, snapshot.sources[index], snapshot.workspace_root);
            if (!containsText(list.items, shown)) try list.append(arena, shown);
        }
        held.waiting_files = waiting.items;
        held.changed_files = changed_files.items;
        return held;
    }

    /// Records `key`, the held-hooks notice built for this turn, as the one the person was last told, and returns
    /// whether it is new: not 0 and not the one told before. A key of 0 (nothing held) clears the record, so hooks
    /// held again later are told again. The empty id is the key of a turn with no session (`--no-save`): no session
    /// has it, since `session_layout.validateSessionId` refuses an empty id. A session that did not start here is
    /// never told. Changes only under `mutex`, and runs no hook.
    pub fn heldNoticeDue(self: *Runtime, session_id: []const u8, key: u64) bool {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        const told: *u64 = if (session_id.len == 0) &self.process_held_notice_key else blk: {
            const index = self.sessionIndexLocked(session_id) orelse return false;
            break :blk &self.sessions.items[index].held_notice_key;
        };
        const was = told.*;
        told.* = key;
        return key != 0 and key != was;
    }

    /// True once per session (or once per process when `session_id` is null or empty) while the loaded trust file is
    /// schema version 1 and awaits re-trust upgrade. Resets if a later snapshot is no longer migrating.
    pub fn shouldWarnV1Migration(self: *Runtime, session_id: ?[]const u8) bool {
        return self.shouldWarnTrustVersion(session_id, .v1);
    }

    /// True once per session (or once per process when `session_id` is null or empty) while the loaded trust file uses
    /// a schema version newer than this fx knows. Resets if a later snapshot is no longer newer.
    pub fn shouldWarnNewerVersion(self: *Runtime, session_id: ?[]const u8) bool {
        return self.shouldWarnTrustVersion(session_id, .newer);
    }

    fn shouldWarnTrustVersion(self: *Runtime, session_id: ?[]const u8, comptime kind: enum { v1, newer }) bool {
        if (!self.isEnabled()) return false;
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        const shared = self.current orelse return false;
        const active = switch (kind) {
            .v1 => shared.snapshot.trust_v1_migrating,
            .newer => shared.snapshot.trust_newer_version,
        };
        const id = session_id orelse "";
        const warned: *bool = if (id.len == 0) switch (kind) {
            .v1 => &self.process_warned_v1,
            .newer => &self.process_warned_newer,
        } else blk: {
            const index = self.sessionIndexLocked(id) orelse return false;
            break :blk switch (kind) {
                .v1 => &self.sessions.items[index].warned_v1,
                .newer => &self.sessions.items[index].warned_newer,
            };
        };
        const was = warned.*;
        warned.* = active;
        return active and !was;
    }

    pub fn summary(self: *Runtime) Summary {
        if (!self.isEnabled()) return .{};
        const shared = self.acquire() orelse return .{};
        defer self.release(shared);
        return .{
            .hooks = shared.snapshot.hooks.len,
            .pending = shared.snapshot.countInState(.waits_for_trust),
            .problems = shared.snapshot.problems.len,
            .disabled = shared.snapshot.disabledCount(),
        };
    }

    /// Whether a snapshot is either still unloaded/stale for the latest generation or loaded with zero hooks.
    pub fn mayBeEmptySnapshot(self: *Runtime) bool {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (self.current == null or self.loaded_generation != self.generation) return true;
        return self.current.?.snapshot.hooks.len == 0;
    }

    /// Returns a point-in-time view of loaded counts and any event executing right now. Performs no I/O or refresh.
    pub fn traceSnapshot(self: *Runtime) TraceSnapshot {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        const enabled = self.isEnabled();
        var out: TraceSnapshot = .{
            .enabled = enabled,
            .in_flight_event = self.in_flight_event,
        };
        if (!enabled) return out;
        const shared = self.current orelse return out;
        const snapshot = &shared.snapshot;
        out.trusted = snapshot.countInState(.runs);
        out.waiting = snapshot.countInState(.waits_for_trust);
        out.changed = snapshot.countInState(.changed);
        out.disabled = snapshot.disabledCount();
        out.trust_refused = snapshot.trust_refused;
        out.v1_migrating = snapshot.trust_v1_migrating;
        out.newer_version = snapshot.trust_newer_version;
        return out;
    }

    /// Records that `info.session_id` started in this process. True only the first time for an id.
    pub fn beginSession(self: *Runtime, info: SessionInfo) std.mem.Allocator.Error!bool {
        const entry = try copySession(self.alloc, info);
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        if (self.sessionIndexLocked(info.session_id) != null) {
            self.mutex.unlock(io);
            freeSession(self.alloc, entry);
            return false;
        }
        self.sessions.append(self.alloc, entry) catch |err| {
            self.mutex.unlock(io);
            freeSession(self.alloc, entry);
            return err;
        };
        self.mutex.unlock(io);
        return true;
    }

    /// Keeps `context` as the session's start context, cut to the text limit. A session that did not
    /// start here gets no context, and the drop is traced.
    pub fn setSessionContext(self: *Runtime, session_id: []const u8, context: []const u8) std.mem.Allocator.Error!void {
        const cut = hooks.limits.cutChars(context, hooks.limits.text_chars);
        if (cut.was_cut and debug_trace.isScopeEnabled("hooks")) {
            var id_buf: [trace_mask_bytes]u8 = undefined;
            debug_trace.logf("hooks", "session context for {s} cut to {d} characters", .{ maskTrace(&id_buf, session_id), hooks.limits.text_chars });
        }
        const copy = try self.alloc.dupe(u8, cut.text);
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        const index = self.sessionIndexLocked(session_id) orelse {
            self.mutex.unlock(io);
            self.alloc.free(copy);
            if (debug_trace.isScopeEnabled("hooks")) {
                var id_buf: [trace_mask_bytes]u8 = undefined;
                debug_trace.logf("hooks", "dropped session context: {s} did not start in this process", .{maskTrace(&id_buf, session_id)});
            }
            return;
        };
        const old = self.sessions.items[index].context;
        self.sessions.items[index].context = copy;
        self.mutex.unlock(io);
        if (old) |text| self.alloc.free(text);
    }

    /// A copy, in `alloc`, of the session's start context; null when it has none.
    pub fn sessionContext(self: *Runtime, alloc: std.mem.Allocator, session_id: []const u8) std.mem.Allocator.Error!?[]u8 {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        const index = self.sessionIndexLocked(session_id) orelse return null;
        const text = self.sessions.items[index].context orelse return null;
        return try alloc.dupe(u8, text);
    }

    /// Removes a started-session record without firing `SessionEnd` and without dropping queued notes or instruction
    /// answers (used when `SessionStart` is cancelled so the next turn retries it while preserving `PostModelSwitch` notes).
    pub fn unmarkSession(self: *Runtime, session_id: []const u8) void {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        const index = self.sessionIndexLocked(session_id) orelse {
            self.mutex.unlock(io);
            return;
        };
        const entry = self.sessions.swapRemove(index);
        self.mutex.unlock(io);
        freeSession(self.alloc, entry);
    }

    /// Removes a session record (if present) and drops its queued notes and instruction answers without firing `SessionEnd`.
    pub fn evictSession(self: *Runtime, session_id: []const u8) void {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        const entry: ?SessionEntry = if (self.sessionIndexLocked(session_id)) |index|
            self.sessions.swapRemove(index)
        else
            null;
        self.dropSessionStateLocked(session_id);
        self.mutex.unlock(io);
        if (entry) |removed| freeSession(self.alloc, removed);
    }

    /// Ends a session that started here: removes it and what it left in the queued notes and the
    /// instruction answers, runs its SessionEnd hooks with `reason`, and frees it. An exit runs them under
    /// the exit budget and waits for them (unless exit was interrupted or process shutdown began); any other
    /// reason (a switch) runs them in the background and returns at once. An unknown session does nothing.
    /// The hooks report `permission_mode`, the mode the session works in as it ends.
    pub fn endSession(self: *Runtime, session_id: []const u8, reason: []const u8, permission_mode: []const u8) void {
        const io = io_mod.getIo();
        const skip_exit_hook = std.mem.eql(u8, reason, "exit") and
            (self.interrupted_exit.load(.acquire) or process_group.isStopping());
        self.mutex.lockUncancelable(io);
        const index = self.sessionIndexLocked(session_id) orelse {
            self.mutex.unlock(io);
            return;
        };
        const entry = self.sessions.swapRemove(index);
        self.dropSessionStateLocked(session_id);
        if (skip_exit_hook) {
            self.mutex.unlock(io);
            freeSession(self.alloc, entry);
            return;
        }
        const project_dir = self.alloc.dupe(u8, self.workspace_root);
        self.mutex.unlock(io);
        defer if (project_dir) |text| self.alloc.free(text) else |_| {};
        self.finishSession(entry, project_dir, reason, self.exitDeadline(reason), permission_mode);
    }

    /// Idempotently ends every still-open session with reason "exit" (for callers such as `fx ask` that flush stdout
    /// before running `SessionEnd`). Skips spawning hooks when exit was interrupted or process shutdown began.
    pub fn endOpenSessionsNow(self: *Runtime) void {
        if (self.interrupted_exit.load(.acquire) or process_group.isStopping()) {
            self.freeOpenSessions();
            return;
        }
        self.endOpenSessions();
    }

    /// Ends every session still open, with reason "exit". The list and the workspace copy are taken
    /// under the lock; the hooks run after it is released.
    fn endOpenSessions(self: *Runtime) void {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        var open = self.sessions;
        self.sessions = .empty;
        const project_dir = self.alloc.dupe(u8, self.workspace_root);
        self.mutex.unlock(io);
        defer if (project_dir) |text| self.alloc.free(text) else |_| {};
        defer open.deinit(self.alloc);
        // One deadline for all of them, so exit with many open sessions still waits at most one budget.
        const deadline = self.exitDeadline("exit");
        for (open.items) |entry| self.finishSession(entry, project_dir, "exit", deadline, entry.info.permission_mode);
    }

    /// Removes and frees every open session entry without spawning `SessionEnd`.
    fn freeOpenSessions(self: *Runtime) void {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        var open = self.sessions;
        self.sessions = .empty;
        self.mutex.unlock(io);
        for (open.items) |entry| freeSession(self.alloc, entry);
        open.deinit(self.alloc);
    }

    /// Runs SessionEnd for an ended session, then frees it. `project_dir` is the workspace copy the caller
    /// made under the lock; it is borrowed here.
    /// `deadline` is the exit budget's end on the awake clock, or null when the session does not end at exit, in
    /// which case the hooks run in the background. `permission_mode` is the mode the hooks report.
    fn finishSession(
        self: *Runtime,
        entry: SessionEntry,
        project_dir: std.mem.Allocator.Error![]u8,
        reason: []const u8,
        deadline: ?i64,
        permission_mode: []const u8,
    ) void {
        defer freeSession(self.alloc, entry);
        // Subagent sessions end with SubagentStop, not SessionEnd.
        if (entry.info.surface == .subagent) return;
        if (!self.isEnabled()) return;
        const project = project_dir catch |err| {
            traceSessionEndErr(entry.info.session_id, err);
            return;
        };
        var arena = std.heap.ArenaAllocator.init(self.alloc);
        defer arena.deinit();
        const fields = [_]hooks.Field{.{ .key = "reason", .value = .{ .string = reason } }};
        const event = hooks.Event{
            .name = .session_end,
            .scope = .{
                .surface = entry.info.surface,
                .session_id = entry.info.session_id,
                .cwd = entry.info.cwd,
                .project_dir = project,
                .permission_mode = permission_mode,
            },
            .match_value = reason,
            .fields = &fields,
        };
        // A switch is not an exit, so its hooks run on a background thread and the caller returns at once (R2.1).
        // `dispatchDetached` copies the event before it returns, so `project` and the arena may go away after it.
        if (deadline == null) {
            self.dispatchDetached(event, entry.info.trust_required);
            return;
        }
        // Only an exit reaches here: the early return above took every other end, so the deadline is set.
        // Check interrupted/stopping here and pass `&self.interrupted_exit` so a mid-exit interrupt stops
        // the current session's hook and skips remaining open sessions.
        if (self.interrupted_exit.load(.acquire) or process_group.isStopping()) return;
        const outcome = self.dispatchOn(arena.allocator(), event, entry.info.trust_required, &self.interrupted_exit, deadline.?) catch |err| {
            traceSessionEndErr(entry.info.session_id, err);
            return;
        };
        // No surface can show a notice once its session has ended, so each notice is traced instead.
        if (outcome) |value| {
            if (debug_trace.isScopeEnabled("hooks")) {
                var id_buf: [trace_mask_bytes]u8 = undefined;
                const masked_id = maskTrace(&id_buf, entry.info.session_id);
                for (value.notices) |notice| debug_trace.logf("hooks", "SessionEnd notice for {s}: kind={s} bytes={d}", .{ masked_id, @tagName(notice.kind), notice.text.len });
            }
        }
    }

    /// The index of the session with this id. The caller holds `mutex`.
    fn sessionIndexLocked(self: *const Runtime, session_id: []const u8) ?usize {
        for (self.sessions.items, 0..) |entry, index| {
            if (std.mem.eql(u8, entry.info.session_id, session_id)) return index;
        }
        return null;
    }

    fn enterInFlight(self: *Runtime, event_name: []const u8) void {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        self.in_flight_count += 1;
        self.in_flight_event = event_name;
        self.mutex.unlock(io);
    }

    fn leaveInFlight(self: *Runtime) void {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        self.in_flight_count -= 1;
        if (self.in_flight_count == 0) self.in_flight_event = null;
        self.mutex.unlock(io);
    }

    fn acquire(self: *Runtime) ?*Shared {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        const shared = self.current orelse return null;
        shared.refs += 1;
        return shared;
    }

    fn replaceCurrentLocked(self: *Runtime, next: ?*Shared) ?*Shared {
        const old = self.current;
        self.current = next;
        self.clearInstructionDecisionsLocked();
        return if (old) |value| if (value.refs == 0) value else null else null;
    }

    fn destroyShared(self: *Runtime, shared: *Shared) void {
        shared.snapshot.deinit(self.alloc);
        self.alloc.destroy(shared);
    }

    fn release(self: *Runtime, shared: *Shared) void {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        shared.refs -= 1;
        const free_now = shared.refs == 0 and shared != self.current;
        self.mutex.unlock(io);
        if (free_now) self.destroyShared(shared);
    }
};

/// One background run: its event, with every string copied into `arena`, and its pinned snapshot reference.
const DetachedJob = struct {
    arena: std.heap.ArenaAllocator,
    event: hooks.Event,
    snapshot: *Shared,
    filter: loader.RunFilter,
};

/// The run log is kept at most about this size. Past it, the log moves to `hooks.jsonl.1` before the next line.
const run_log_max_bytes: u64 = 1024 * 1024;
const run_log_name = "hooks.jsonl";
const run_log_lock_name = "hooks.jsonl.lock";
/// How long a run log line waits for the log lock. Zero means one try, and a busy log drops the
/// line with a trace. A hook run can happen on the UI loop, which never waits on another process.
const run_log_lock_wait_ms: u32 = 0;
const run_log_old_name = "hooks.jsonl.1";
/// How many characters of a decision's reason one log line keeps (after secret masking).
const run_log_reason_chars: usize = 200;
/// How many characters of `match`, `decided_by`, or each `changed` entry one log line keeps (after secret masking).
const run_log_field_chars: usize = 200;

/// `<profile>/logs/hooks.jsonl`: one JSON line for each event where at least one user hook ran.
pub fn logPath(alloc: std.mem.Allocator, home: []const u8) ![]u8 {
    const dir = try profile_paths.logsDir(alloc, home);
    defer alloc.free(dir);
    return std.Io.Dir.path.join(alloc, &.{ dir, run_log_name });
}

/// `<profile>/logs/hooks.jsonl.1`: the older run log, moved aside when the current one reached the cap.
pub fn oldLogPath(alloc: std.mem.Allocator, home: []const u8) ![]u8 {
    const dir = try profile_paths.logsDir(alloc, home);
    defer alloc.free(dir);
    return std.Io.Dir.path.join(alloc, &.{ dir, run_log_old_name });
}

/// One JSON line for a run: when it happened, the event and match, what decided it, the hooks that changed since they
/// were trusted and did not start, and how many notices. Secrets are masked before truncation.
fn runLogLine(alloc: std.mem.Allocator, ev: hooks.Event, outcome: *const hooks.Outcome) ![]u8 {
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    const w = &out.writer;
    try fmt_rt.print(w, "{{\"time_ms\":{d},\"event\":", .{io_mod.milliTimestamp()});
    try text_utils.writeJsonCompact(ev.name.fileName(), w);
    try w.writeAll(",\"match\":");
    try writeOptionalMaskedJsonText(arena, w, ev.match_value, run_log_field_chars);
    try fmt_rt.print(w, ",\"surface\":\"{s}\",\"session_id\":", .{@tagName(ev.scope.surface)});
    try writeOptionalJsonText(w, ev.scope.session_id);
    // A cancelled run has no decision of its own: fx stopped its hooks, and a block on failure is not a deny.
    const decided = !outcome.cancelled;
    const decision: []const u8 = if (decided) outcome.decisionName() else "cancelled";
    const decider: ?[]const u8 = if (decided) outcome.decided_by else null;
    const reason: ?[]const u8 = if (decided) outcome.reason else null;
    try fmt_rt.print(w, ",\"ran\":{d},\"decision\":\"{s}\",\"decided_by\":", .{ outcome.ran, decision });
    try writeOptionalMaskedJsonText(arena, w, decider, run_log_field_chars);
    try w.writeAll(",\"reason\":");
    try writeOptionalMaskedJsonText(arena, w, reason, run_log_reason_chars);
    try w.writeAll(",\"changed\":[");
    var first_changed = true;
    for (outcome.notices) |notice| {
        if (notice.kind != .changed) continue;
        if (!first_changed) try w.writeAll(",");
        first_changed = false;
        try writeMaskedJsonText(arena, w, notice.hook_id, run_log_field_chars);
    }
    try fmt_rt.print(w, "],\"notices\":{d}}}\n", .{outcome.notices.len});
    return try out.toOwnedSlice();
}

/// Writes `text` as JSON after masking secrets (strictly before truncation) and bounding to `max_chars`.
fn writeMaskedJsonText(arena: std.mem.Allocator, writer: *std.Io.Writer, text: []const u8, max_chars: usize) !void {
    const masked = try text_utils.maskSecretsCutShort(arena, text);
    try text_utils.writeJsonCompact(hooks.limits.cutChars(masked, max_chars).text, writer);
}

fn writeOptionalMaskedJsonText(arena: std.mem.Allocator, writer: *std.Io.Writer, text: ?[]const u8, max_chars: usize) !void {
    if (text) |value| {
        try writeMaskedJsonText(arena, writer, value, max_chars);
    } else {
        try writer.writeAll("null");
    }
}

/// Writes a string as JSON, or `null` when it is absent.
fn writeOptionalJsonText(writer: *std.Io.Writer, text: ?[]const u8) !void {
    if (text) |value| {
        try text_utils.writeJsonCompact(value, writer);
    } else {
        try writer.writeAll("null");
    }
}

/// Appends `line` to the run log in the profile. When the log is past the cap, it moves to `hooks.jsonl.1`
/// first, replacing the older file. A failed check or move skips the line, so the cap and symlink policy hold.
fn appendRunLog(home: []const u8, line: []const u8) !void {
    const io = io_mod.getIo();
    var logs_dir = try trust.openLogsDir(home);
    defer logs_dir.close();

    // One lock covers the size check, the move to the old file, and the append, so
    // two fx processes never rotate or write the log at the same time. `log_mutex`
    // already keeps the threads of this process apart.
    var lock = io_mod.acquireTimedAdvisoryLock(&logs_dir, run_log_lock_name, run_log_lock_wait_ms) catch |err| switch (err) {
        error.LockBusy => return error.TrustFileBusy,
        else => return err,
    };
    defer lock.release();

    if (runLogTooLarge(io, logs_dir.dir, run_log_name)) {
        if (try validateLogEntry(io, logs_dir.dir, run_log_name)) |stat| {
            if (stat.size > run_log_max_bytes) {
                _ = try validateLogEntry(io, logs_dir.dir, run_log_old_name);
                try logs_dir.dir.rename(run_log_name, logs_dir.dir, run_log_old_name, io);
            }
        }
    }
    // The append open never follows symlinks and never waits on a FIFO; non-regular or group/world-writable files fail with DurablePathUnsafe.
    var file = try io_mod.openAppendNoFollow(logs_dir.dir, run_log_name);
    defer file.close(io);
    const stat = try file.stat(io);
    if (stat.kind != .file or stat.nlink != 1 or io_mod.othersCanWrite(stat.permissions)) return error.DurablePathUnsafe;
    try file.writeStreamingAll(io, line);
}

/// Verifies `name` in `dir` is absent or an owner-only single-link regular file (without following symlinks).
fn validateLogEntry(io: std.Io, dir: std.Io.Dir, name: []const u8) !?std.Io.File.Stat {
    const stat = dir.statFile(io, name, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    if (stat.kind != .file or stat.nlink != 1 or io_mod.othersCanWrite(stat.permissions)) return error.DurablePathUnsafe;
    return stat;
}

/// Whether the run log is past the cap. A log that cannot be read or is not a regular file returns false, and the append decides.
fn runLogTooLarge(io: std.Io, dir: std.Io.Dir, name: []const u8) bool {
    // A stat never opens the file, so a FIFO here cannot block fx.
    const stat = dir.statFile(io, name, .{ .follow_symlinks = false }) catch return false;
    return stat.kind == .file and stat.size > run_log_max_bytes;
}

/// The bytes of text an event carries: its match value, and each field's key and text. A trace reports
/// this size for a dropped event, never the text.
fn eventBytes(ev: hooks.Event) usize {
    var total: usize = if (ev.match_value) |value| value.len else 0;
    for (ev.fields) |field| {
        total += field.key.len;
        total += switch (field.value) {
            .string, .json => |text| text.len,
            else => 0,
        };
    }
    return total;
}

/// Stack-local host wrapping `NativeHost` for one `dispatchSnapshot` run: optionally enforces a shared awake-clock
/// exit deadline (R2.5) and, when `trust_required` is true, re-checks each hook right before launch with
/// `loader.checkBeforeRun` (`tests/tla/hooks/FolderTrust.tla` CheckBeforeRun).
const RunHost = struct {
    native: *NativeHost,
    /// The awake-clock time, in milliseconds, when the exit budget ends, or null when unbounded by an exit budget.
    deadline_ms: ?i64 = null,
    /// The snapshot this run uses, which maps each hook pointer to its exact index and source.
    snapshot: *const loader.Snapshot,
    /// Whether each hook must pass `loader.checkBeforeRun` before starting. False for `RunFilter.all`.
    trust_required: bool,
    /// Cooperative cancel flag for this dispatch, used to mark interrupted `end` traces as cancelled.
    cancel: ?*const std.atomic.Value(bool) = null,

    fn host(self: *RunHost) hooks.Host {
        return .{
            .ctx = self,
            .run_process = runProcess,
            .now_ms = nowMs,
            .trace = trace,
            .trace_enabled = traceEnabled,
            .hook_gate = if (self.trust_required) &hookGate else null,
        };
    }

    fn runProcess(
        ctx: *anyopaque,
        alloc: std.mem.Allocator,
        request: hooks.host.ProcessRequest,
    ) std.mem.Allocator.Error!hooks.host.ProcessResult {
        const self: *RunHost = @ptrCast(@alignCast(ctx));
        var capped = request;
        if (self.deadline_ms) |deadline| {
            const left_ms = deadline - awakeMs();
            if (left_ms <= 0) {
                debug_trace.logf("hooks", "dropped kind=session end hook bytes={d} reason=exit budget spent", .{process.argvBytes(request.argv)});
                return .timed_out;
            }
            capped.timeout_ms = @intCast(@min(left_ms, @as(i64, request.timeout_ms)));
        }
        const inner = self.native.host();
        return inner.run_process(inner.ctx, alloc, capped);
    }

    fn nowMs(ctx: *anyopaque) u64 {
        const self: *RunHost = @ptrCast(@alignCast(ctx));
        const inner = self.native.host();
        return inner.now_ms(inner.ctx);
    }

    fn trace(ctx: *anyopaque, line: []const u8) void {
        const self: *RunHost = @ptrCast(@alignCast(ctx));
        const inner = self.native.host();
        var mask_buf: [trace_line_mask_bytes]u8 = undefined;
        const masked = text_utils.maskSecretsCutShortInto(trace_line_mask_bytes, &mask_buf, line);
        const cancelled = if (self.cancel) |flag| flag.load(.acquire) else false;
        var verdict_buf: [trace_line_mask_bytes]u8 = undefined;
        const final = if (cancelled) withCancelledVerdict(&verdict_buf, masked) else masked;
        inner.trace(inner.ctx, final);
    }

    fn traceEnabled(ctx: *anyopaque) bool {
        _ = ctx;
        return debug_trace.isScopeEnabled("hooks");
    }

    fn hookGate(ctx: *anyopaque, alloc: std.mem.Allocator, hook: *const hooks.config.Hook) std.mem.Allocator.Error!hooks.host.Gate {
        const self: *RunHost = @ptrCast(@alignCast(ctx));
        const hook_index = for (self.snapshot.hooks, 0..) |candidate, position| {
            if (candidate == hook) break position;
        } else return .waits;
        return switch (try loader.checkBeforeRun(alloc, self.snapshot, hook_index)) {
            .runs => .run,
            .waits_for_trust => .waits,
            .changed => .changed,
        };
    }
};

fn maskTrace(buf: *[trace_mask_bytes]u8, text: []const u8) []const u8 {
    return text_utils.maskSecretsCutShortInto(trace_mask_bytes, buf, text);
}

fn traceSessionEndErr(session_id: []const u8, err: anyerror) void {
    if (!debug_trace.isScopeEnabled("hooks")) return;
    var id_buf: [trace_mask_bytes]u8 = undefined;
    debug_trace.logf("hooks", "dropped SessionEnd hooks for {s}: {s}", .{ maskTrace(&id_buf, session_id), @errorName(err) });
}

/// Rewrites ` verdict=<old>` to ` verdict=cancelled` on an engine `end ` trace line when
/// cancellation fired before the hook completed. Returns `line` unchanged otherwise or if the
/// rewritten line would exceed `buf.len`.
fn withCancelledVerdict(buf: *[trace_line_mask_bytes]u8, line: []const u8) []const u8 {
    if (!std.mem.startsWith(u8, line, "end ")) return line;
    const marker = " verdict=";
    const start = std.mem.findLast(u8, line, marker) orelse return line;
    const val_start = start + marker.len;
    const val_end = std.mem.findScalarPos(u8, line, val_start, ' ') orelse line.len;
    if (std.mem.eql(u8, line[val_start..val_end], "cancelled")) return line;
    const replacement = "cancelled";
    const tail = line[val_end..];
    const needed = val_start + replacement.len + tail.len;
    if (needed > buf.len) return line;
    @memcpy(buf[0..val_start], line[0..val_start]);
    @memcpy(buf[val_start..][0..replacement.len], replacement);
    @memcpy(buf[val_start + replacement.len ..][0..tail.len], tail);
    return buf[0..needed];
}

fn containsText(items: []const []const u8, wanted: []const u8) bool {
    for (items) |item| {
        if (std.mem.eql(u8, item, wanted)) return true;
    }
    return false;
}

/// The awake clock in milliseconds: the clock process.zig waits on, so a budget and a timeout agree.
fn awakeMs() i64 {
    return std.Io.Clock.awake.now(io_mod.getIo()).toMilliseconds();
}

fn detachedMain(self: *Runtime, job: *DetachedJob) void {
    const io = io_mod.getIo();
    const label = job.event.name.fileName();
    defer {
        const snapshot = job.snapshot;
        job.arena.deinit();
        self.alloc.destroy(job);
        self.release(snapshot);
        self.mutex.lockUncancelable(io);
        self.detached_running -= 1;
        self.mutex.unlock(io);
    }

    var run_arena = std.heap.ArenaAllocator.init(self.alloc);
    defer run_arena.deinit();
    // The exit cancels a background run (see `deinit`), so exit does not wait out the hook's timeout.
    const maybe_outcome = self.dispatchWithSnapshot(run_arena.allocator(), &job.snapshot.snapshot, job.event, job.filter, &self.exiting) catch |err| {
        debug_trace.logf("hooks", "dropped background {s} hooks: {s}", .{ label, @errorName(err) });
        return;
    };
    const outcome = maybe_outcome orelse return;
    for (outcome.notices) |notice| debug_trace.logf("hooks", "{s} notice: kind={s} bytes={d}", .{ label, @tagName(notice.kind), notice.text.len });
}

/// Copies every string and field slice an event borrows into `alloc`, so the copy does not depend on the caller's
/// memory. Release it by freeing an owning arena.
pub fn copyEvent(alloc: std.mem.Allocator, ev: hooks.Event) std.mem.Allocator.Error!hooks.Event {
    const fields = try alloc.alloc(hooks.Field, ev.fields.len);
    var copied_fields: usize = 0;
    errdefer {
        for (fields[0..copied_fields]) |field| freeField(alloc, field);
        alloc.free(fields);
    }
    for (ev.fields, fields) |source, *target| {
        const key = try alloc.dupe(u8, source.key);
        errdefer alloc.free(key);
        const value = try copyValue(alloc, source.value);
        target.* = .{ .key = key, .value = value };
        copied_fields += 1;
    }
    const session_id = try dupeOptional(alloc, ev.scope.session_id);
    errdefer if (session_id) |text| alloc.free(text);
    const chat_session_id = try dupeOptional(alloc, ev.scope.chat_session_id);
    errdefer if (chat_session_id) |text| alloc.free(text);
    const agent = try dupeOptional(alloc, ev.scope.agent);
    errdefer if (agent) |text| alloc.free(text);
    const cwd = try alloc.dupe(u8, ev.scope.cwd);
    errdefer alloc.free(cwd);
    const project_dir = try alloc.dupe(u8, ev.scope.project_dir);
    errdefer alloc.free(project_dir);
    const permission_mode = try alloc.dupe(u8, ev.scope.permission_mode);
    errdefer alloc.free(permission_mode);
    const transcript_path = try dupeOptional(alloc, ev.scope.transcript_path);
    errdefer if (transcript_path) |text| alloc.free(text);
    const match_value = try dupeOptional(alloc, ev.match_value);
    errdefer if (match_value) |text| alloc.free(text);
    const alt_match_value = try dupeOptional(alloc, ev.alt_match_value);
    return .{
        .name = ev.name,
        .scope = .{
            .surface = ev.scope.surface,
            .session_id = session_id,
            .chat_session_id = chat_session_id,
            .agent = agent,
            .turn_id = ev.scope.turn_id,
            .subagent_id = ev.scope.subagent_id,
            .cwd = cwd,
            .project_dir = project_dir,
            .permission_mode = permission_mode,
            .transcript_path = transcript_path,
        },
        .match_value = match_value,
        .alt_match_value = alt_match_value,
        .older_name = ev.older_name,
        .allow_stands = ev.allow_stands,
        .fields = fields,
        .updated_input_max_depth = ev.updated_input_max_depth,
    };
}

fn freeField(alloc: std.mem.Allocator, field: hooks.Field) void {
    alloc.free(field.key);
    switch (field.value) {
        .string, .json => |text| alloc.free(text),
        .boolean, .integer, .null_value => {},
    }
}

fn copyValue(alloc: std.mem.Allocator, value: hooks.Value) std.mem.Allocator.Error!hooks.Value {
    return switch (value) {
        .string => |text| .{ .string = try alloc.dupe(u8, text) },
        .json => |text| .{ .json = try alloc.dupe(u8, text) },
        .boolean, .integer, .null_value => value,
    };
}

fn dupeOptional(alloc: std.mem.Allocator, text: ?[]const u8) std.mem.Allocator.Error!?[]u8 {
    const value = text orelse return null;
    return try alloc.dupe(u8, value);
}

/// Copies a session's strings, so the registry owns them.
fn copySession(alloc: std.mem.Allocator, info: SessionInfo) std.mem.Allocator.Error!SessionEntry {
    const session_id = try alloc.dupe(u8, info.session_id);
    errdefer alloc.free(session_id);
    const cwd = try alloc.dupe(u8, info.cwd);
    errdefer alloc.free(cwd);
    const permission_mode = try alloc.dupe(u8, info.permission_mode);
    errdefer alloc.free(permission_mode);
    return .{ .info = .{
        .session_id = session_id,
        .surface = info.surface,
        .cwd = cwd,
        .permission_mode = permission_mode,
        .trust_required = info.trust_required,
    } };
}

fn freeInstructionDecision(alloc: std.mem.Allocator, decision: InstructionDecision) void {
    alloc.free(decision.session_id);
    alloc.free(decision.path);
}

fn freePendingNote(alloc: std.mem.Allocator, note: PendingNote) void {
    alloc.free(note.session_id);
    alloc.free(note.text);
}

fn freeSession(alloc: std.mem.Allocator, entry: SessionEntry) void {
    alloc.free(entry.info.session_id);
    alloc.free(entry.info.cwd);
    alloc.free(entry.info.permission_mode);
    if (entry.context) |text| alloc.free(text);
}

/// The scope of an event built only to ask which hooks listen: matching reads
/// an event's name and match values, never its scope.
const match_only_scope: hooks.Scope = .{ .surface = .ask, .cwd = "", .project_dir = "", .permission_mode = "" };

/// Copies the two paths under the caller's lock. Sets both outputs only on success.
fn copyPaths(
    alloc: std.mem.Allocator,
    home: ?[]const u8,
    workspace_root: []const u8,
    home_out: *?[]u8,
    root_out: *?[]u8,
) std.mem.Allocator.Error!void {
    if (home) |path| {
        const copied_home = try alloc.dupe(u8, path);
        root_out.* = alloc.dupe(u8, workspace_root) catch |err| {
            alloc.free(copied_home);
            return err;
        };
        home_out.* = copied_home;
    } else {
        root_out.* = try alloc.dupe(u8, workspace_root);
    }
}

const Fixture = struct {
    tmp: std.testing.TmpDir,
    home: []u8,
    workspace: []u8,

    fn init(alloc: std.mem.Allocator) !Fixture {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        try tmp.dir.createDirPath(io_mod.getIo(), "home");
        try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
        const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
        errdefer alloc.free(home);
        const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
        return .{ .tmp = tmp, .home = home, .workspace = workspace };
    }

    fn deinit(self: *Fixture, alloc: std.mem.Allocator) void {
        alloc.free(self.home);
        alloc.free(self.workspace);
        self.tmp.cleanup();
        self.* = undefined;
    }
};

fn writeFixture(alloc: std.mem.Allocator, file_path: []const u8, text: []const u8) !void {
    try io_mod.writeFileAtomic(alloc, file_path, text);
    try std.Io.Dir.cwd().setFilePermissions(io_mod.getIo(), file_path, std.Io.File.Permissions.fromMode(0o600), .{});
}

fn writeProfile(alloc: std.mem.Allocator, fixture: *const Fixture, text: []const u8) !void {
    const io = io_mod.getIo();
    try fixture.tmp.dir.createDirPath(io, "home/.fx");
    var fx_dir = try fixture.tmp.dir.openDir(io, "home/.fx", .{});
    defer fx_dir.close(io);
    try fx_dir.setPermissions(io, .fromMode(0o700));
    const file_path = try profilePath(alloc, fixture);
    defer alloc.free(file_path);
    try writeFixture(alloc, file_path, text);
}

fn profilePath(alloc: std.mem.Allocator, fixture: *const Fixture) ![]u8 {
    return profile_paths.rootPath(alloc, fixture.home, &.{"hooks.json"});
}

fn writeProject(alloc: std.mem.Allocator, fixture: *const Fixture, text: []const u8) !void {
    try fixture.tmp.dir.createDirPath(io_mod.getIo(), "workspace/.fx");
    const file_path = try std.Io.Dir.path.join(alloc, &.{ fixture.workspace, ".fx/hooks.json" });
    defer alloc.free(file_path);
    try writeFixture(alloc, file_path, text);
}

fn testEnv(alloc: std.mem.Allocator) std.mem.Allocator.Error!std.process.Environ.Map {
    var env = std.process.Environ.Map.init(alloc);
    errdefer env.deinit();
    try env.put("PATH", "/usr/bin:/bin");
    return env;
}

fn testEvent(workspace: []const u8, fields: []const hooks.Field) hooks.Event {
    return .{
        .name = .pre_tool_use,
        .scope = .{
            .surface = .interactive,
            .cwd = workspace,
            .project_dir = workspace,
            .permission_mode = "auto",
        },
        .match_value = "shell",
        .fields = fields,
    };
}

const profile_deny_text =
    \\{"hooks":{"PreToolUse":[{"matcher":"*","hooks":[{"type":"command","command":"printf '%s' '{\"hookSpecificOutput\":{\"permissionDecision\":\"deny\",\"permissionDecisionReason\":\"no\"}}'"}]}]}}
;

test "a disabled runtime loads and runs no hooks" {
    const alloc = std.testing.allocator;
    var fixture = try Fixture.init(alloc);
    defer fixture.deinit(alloc);

    var runtime = try Runtime.init(alloc, .{ .enabled = false, .home = fixture.home, .workspace_root = fixture.workspace });
    defer runtime.deinit();
    runtime.refresh();

    const fields = [_]hooks.Field{
        .{ .key = "tool_name", .value = .{ .string = "shell" } },
    };
    const outcome = try runtime.dispatch(alloc, testEvent(fixture.workspace, &fields), true, null);
    try std.testing.expect(outcome == null);

    const counts = runtime.summary();
    try std.testing.expectEqual(@as(usize, 0), counts.hooks);
    try std.testing.expectEqual(@as(usize, 0), counts.pending);
    try std.testing.expectEqual(@as(usize, 0), counts.problems);
}

test "held hooks name each waiting file once, in any layer" {
    const alloc = std.testing.allocator;
    var fixture = try Fixture.init(alloc);
    defer fixture.deinit(alloc);
    try writeProfile(alloc, &fixture, profile_deny_text);
    try writeProject(alloc, &fixture, "{\"hooks\":{\"PreToolUse\":[{\"matcher\":\"*\",\"hooks\":[{\"type\":\"command\",\"command\":\"exit 0\"},{\"type\":\"command\",\"command\":\"exit 1\"}]}]}}");

    var runtime = try Runtime.init(alloc, .{ .enabled = true, .home = fixture.home, .workspace_root = fixture.workspace });
    defer runtime.deinit();
    runtime.refresh();

    try std.testing.expectEqual(@as(usize, 3), runtime.summary().pending);
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const held = try runtime.heldHooks(arena_state.allocator());
    try std.testing.expectEqual(@as(usize, 3), held.waiting_hooks);
    try std.testing.expectEqual(@as(usize, 2), held.waiting_files.len);
    try std.testing.expectEqualStrings(".fx/hooks.json", held.waiting_files[1]);
    try std.testing.expectEqual(@as(usize, 0), held.changed_files.len);
}

test "a held-hooks notice is due once for each new key, and again after nothing was held" {
    const alloc = std.testing.allocator;
    var fixture = try Fixture.init(alloc);
    defer fixture.deinit(alloc);
    var runtime = try Runtime.init(alloc, .{ .enabled = true, .home = fixture.home, .workspace_root = fixture.workspace });
    defer runtime.deinit();

    try std.testing.expect(runtime.heldNoticeDue("", 7));
    try std.testing.expect(!runtime.heldNoticeDue("", 7));
    try std.testing.expect(runtime.heldNoticeDue("", 8));
    try std.testing.expect(!runtime.heldNoticeDue("", 0));
    try std.testing.expect(runtime.heldNoticeDue("", 8));
    // A session that did not start here is never told.
    try std.testing.expect(!runtime.heldNoticeDue("not-started", 9));
}

/// Trusts the workspace and approves every hook source with the hash of its hooks now, as `fx hook trust` does.
const folder_trust = @import("folder_trust.zig");

fn trustFolderNow(alloc: std.mem.Allocator, fixture: *const Fixture) !void {
    var snapshot = try loader.load(alloc, .{ .home = fixture.home, .workspace_root = fixture.workspace });
    defer snapshot.deinit(alloc);
    const trust_file = try trust.path(alloc, fixture.home);
    defer alloc.free(trust_file);
    var store = try trust.load(alloc, trust_file);
    defer store.deinit(alloc);
    _ = try store.trustFolder(alloc, fixture.workspace);
    for (snapshot.hook_files) |hook_file| {
        _ = try store.approve(alloc, hook_file.source(fixture.workspace), hook_file.hooks_sha256);
    }
    _ = try trust.save(alloc, trust_file, &store);
}

test "trust decides which hooks run" {
    const alloc = std.testing.allocator;
    var fixture = try Fixture.init(alloc);
    defer fixture.deinit(alloc);
    try writeProfile(alloc, &fixture, profile_deny_text);
    try trustFolderNow(alloc, &fixture);
    try writeProject(alloc, &fixture, "{\"hooks\":{\"PreToolUse\":[{\"matcher\":\"*\",\"hooks\":[{\"type\":\"command\",\"command\":\"exit 0\"}]}]}}");

    var env = try testEnv(alloc);
    defer env.deinit();
    var runtime = try Runtime.init(alloc, .{ .enabled = true, .home = fixture.home, .workspace_root = fixture.workspace });
    defer runtime.deinit();
    runtime.native.base_env = &env;
    runtime.refresh();

    const counts = runtime.summary();
    try std.testing.expectEqual(@as(usize, 2), counts.hooks);
    try std.testing.expectEqual(@as(usize, 1), counts.pending);

    const fields = [_]hooks.Field{
        .{ .key = "tool_name", .value = .{ .string = "shell" } },
    };
    const event = testEvent(fixture.workspace, &fields);

    var trusted_only = (try runtime.dispatch(alloc, event, true, null)).?;
    defer trusted_only.deinit(alloc);
    try std.testing.expectEqual(hooks.Decision.deny, trusted_only.decision);
    try std.testing.expectEqualStrings("no", trusted_only.reason.?);
    try std.testing.expectEqual(@as(usize, 1), trusted_only.ran);
    // The project file came after the trust step, so its hook waits: a run that needs trust skips it.
    try std.testing.expectEqual(@as(usize, 1), runtime.traceSnapshot().waiting);

    var everything = (try runtime.dispatch(alloc, event, false, null)).?;
    defer everything.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 2), everything.ran);
}

test "a hook whose file changed after the load does not start, and a run that needs no trust still runs it" {
    const alloc = std.testing.allocator;
    var fixture = try Fixture.init(alloc);
    defer fixture.deinit(alloc);
    const marks = try std.Io.Dir.path.join(alloc, &.{ fixture.workspace, "marks.txt" });
    defer alloc.free(marks);
    try writeProject(alloc, &fixture, "{\"hooks\":{\"PreToolUse\":[{\"matcher\":\"*\",\"hooks\":[{\"type\":\"command\",\"id\":\"guard\",\"command\":\"echo ran >> marks.txt\"}]}]}}");
    try trustFolderNow(alloc, &fixture);

    var env = try testEnv(alloc);
    defer env.deinit();
    var runtime = try Runtime.init(alloc, .{ .enabled = true, .home = fixture.home, .workspace_root = fixture.workspace });
    defer runtime.deinit();
    runtime.native.base_env = &env;
    runtime.refresh();

    const fields = [_]hooks.Field{
        .{ .key = "tool_name", .value = .{ .string = "shell" } },
    };
    const event = testEvent(fixture.workspace, &fields);

    var first = (try runtime.dispatch(alloc, event, true, null)).?;
    defer first.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 1), first.ran);

    // The hook file changes after the load and before the next run, with no refresh between: the check right before
    // the hook starts reads the file again, so the hook does not start, and the call it guards is denied.
    try writeProject(alloc, &fixture, "{\"hooks\":{\"PreToolUse\":[{\"matcher\":\"*\",\"hooks\":[{\"type\":\"command\",\"id\":\"guard\",\"command\":\"echo changed >> marks.txt\"}]}]}}");
    var second = (try runtime.dispatch(alloc, event, true, null)).?;
    defer second.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 0), second.ran);
    try std.testing.expectEqual(@as(usize, 1), second.changed);
    try std.testing.expectEqual(hooks.Decision.deny, second.decision);
    try std.testing.expectEqualStrings("hook guard changed since you trusted this folder. Run /trust or fx hook trust to review it.", second.reason.?);
    try std.testing.expectEqual(hooks.answer.NoticeKind.changed, second.notices[0].kind);
    const after = try readRunLog(alloc, marks);
    defer alloc.free(after);
    try std.testing.expectEqualStrings("ran\n", after);

    // The person's own test needs no trust, so it runs the snapshot's hook.
    var person = (try runtime.dispatch(alloc, event, false, null)).?;
    defer person.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 1), person.ran);
}

test "a hook whose folder lost its trust after the load waits: it does not start and does not deny" {
    const alloc = std.testing.allocator;
    var fixture = try Fixture.init(alloc);
    defer fixture.deinit(alloc);
    try writeProject(alloc, &fixture, "{\"hooks\":{\"PreToolUse\":[{\"matcher\":\"*\",\"hooks\":[{\"type\":\"command\",\"id\":\"guard\",\"command\":\"echo ran >> marks.txt\"}]}]}}");
    try trustFolderNow(alloc, &fixture);

    var env = try testEnv(alloc);
    defer env.deinit();
    var runtime = try Runtime.init(alloc, .{ .enabled = true, .home = fixture.home, .workspace_root = fixture.workspace });
    defer runtime.deinit();
    runtime.native.base_env = &env;
    runtime.refresh();

    _ = try folder_trust.untrust(alloc, fixture.home, fixture.workspace);
    const fields = [_]hooks.Field{
        .{ .key = "tool_name", .value = .{ .string = "shell" } },
    };
    const event = testEvent(fixture.workspace, &fields);
    if (try runtime.dispatch(alloc, event, true, null)) |outcome_value| {
        var outcome = outcome_value;
        defer outcome.deinit(alloc);
        try std.testing.expectEqual(@as(usize, 0), outcome.ran);
        try std.testing.expectEqual(@as(usize, 0), outcome.changed);
        try std.testing.expectEqual(hooks.Decision.proceed, outcome.decision);
    }
}

test "a hook from a snapshot older than the file does not start, even after the person approves the file now" {
    const alloc = std.testing.allocator;
    var fixture = try Fixture.init(alloc);
    defer fixture.deinit(alloc);
    const marks = try std.Io.Dir.path.join(alloc, &.{ fixture.workspace, "marks.txt" });
    defer alloc.free(marks);
    try writeProject(alloc, &fixture, "{\"hooks\":{\"PreToolUse\":[{\"matcher\":\"*\",\"hooks\":[{\"type\":\"command\",\"id\":\"guard\",\"command\":\"echo old >> marks.txt\"}]}]}}");
    try trustFolderNow(alloc, &fixture);

    var env = try testEnv(alloc);
    defer env.deinit();
    var runtime = try Runtime.init(alloc, .{ .enabled = true, .home = fixture.home, .workspace_root = fixture.workspace });
    defer runtime.deinit();
    runtime.native.base_env = &env;
    runtime.refresh();

    // The file changes and the person approves the new hooks, with no refresh between: the snapshot still holds the
    // old command, which is not what the person approved now, so it does not start.
    try writeProject(alloc, &fixture, "{\"hooks\":{\"PreToolUse\":[{\"matcher\":\"*\",\"hooks\":[{\"type\":\"command\",\"id\":\"guard\",\"command\":\"echo new >> marks.txt\"}]}]}}");
    try trustFolderNow(alloc, &fixture);
    const fields = [_]hooks.Field{
        .{ .key = "tool_name", .value = .{ .string = "shell" } },
    };
    const event = testEvent(fixture.workspace, &fields);
    var stale = (try runtime.dispatch(alloc, event, true, null)).?;
    defer stale.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 0), stale.ran);
    try std.testing.expectEqual(hooks.Decision.deny, stale.decision);
    try std.testing.expectError(error.FileNotFound, readRunLog(alloc, marks));

    // The next refresh loads the approved hooks, and they run.
    runtime.refresh();
    var fresh = (try runtime.dispatch(alloc, event, true, null)).?;
    defer fresh.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 1), fresh.ran);
    const after = try readRunLog(alloc, marks);
    defer alloc.free(after);
    try std.testing.expectEqualStrings("new\n", after);
}

/// The run log's text, read in full.
fn readRunLog(alloc: std.mem.Allocator, path: []const u8) ![]u8 {
    const io = io_mod.getIo();
    var file = try std.Io.Dir.openFileAbsolute(io, path, .{});
    defer file.close(io);
    return io_mod.readFileToEnd(alloc, &file, run_log_max_bytes * 4);
}

fn countLines(text: []const u8) usize {
    var count: usize = 0;
    for (text) |byte| {
        if (byte == '\n') count += 1;
    }
    return count;
}

test "a hook run writes one log line" {
    const alloc = std.testing.allocator;
    var fixture = try Fixture.init(alloc);
    defer fixture.deinit(alloc);
    try writeProfile(alloc, &fixture, profile_deny_text);

    var env = try testEnv(alloc);
    defer env.deinit();
    var runtime = try Runtime.init(alloc, .{ .enabled = true, .home = fixture.home, .workspace_root = fixture.workspace });
    defer runtime.deinit();
    runtime.native.base_env = &env;
    runtime.refresh();

    const fields = [_]hooks.Field{.{ .key = "tool_name", .value = .{ .string = "shell" } }};
    var outcome = (try runtime.dispatch(alloc, testEvent(fixture.workspace, &fields), false, null)).?;
    defer outcome.deinit(alloc);
    try std.testing.expectEqual(hooks.Decision.deny, outcome.decision);

    const path = try logPath(alloc, fixture.home);
    defer alloc.free(path);
    const text = try readRunLog(alloc, path);
    defer alloc.free(text);
    try std.testing.expectEqual(@as(usize, 1), countLines(text));

    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, std.mem.trimEnd(u8, text, "\n"), .{});
    defer parsed.deinit();
    const object = parsed.value.object;
    try std.testing.expectEqualStrings("PreToolUse", object.get("event").?.string);
    try std.testing.expectEqual(@as(i64, 1), object.get("ran").?.integer);
    try std.testing.expectEqualStrings("deny", object.get("decision").?.string);
    try std.testing.expectEqualStrings(outcome.decided_by.?, object.get("decided_by").?.string);
    try std.testing.expectEqualStrings(outcome.reason.?, object.get("reason").?.string);
    try std.testing.expectEqual(@as(i64, 0), object.get("notices").?.integer);
}

test "a run log line for a cancelled run has decision cancelled and no decider or reason" {
    const alloc = std.testing.allocator;
    const event = testEvent(".", &.{});
    // A block on failure that fx cancelled: merge still sets the deny, but the log must not report it as one.
    var cancelled: hooks.Outcome = .{
        .decision = .deny,
        .reason = @constCast("slow-block failed and is set to block on failure: was cancelled"),
        .decided_by = @constCast("slow-block"),
        .ran = 1,
        .cancelled = true,
    };
    const cancelled_line = try runLogLine(alloc, event, &cancelled);
    defer alloc.free(cancelled_line);
    const cancelled_at = std.mem.find(u8, cancelled_line, ",\"event\"").?;
    try std.testing.expectEqualStrings(
        ",\"event\":\"PreToolUse\",\"match\":\"shell\",\"surface\":\"interactive\",\"session_id\":null,\"ran\":1," ++
            "\"decision\":\"cancelled\",\"decided_by\":null,\"reason\":null,\"changed\":[],\"notices\":0}\n",
        cancelled_line[cancelled_at..],
    );

    var ordinary: hooks.Outcome = .{
        .decision = .deny,
        .reason = @constCast("no rm"),
        .decided_by = @constCast("guard"),
        .ran = 1,
    };
    const ordinary_line = try runLogLine(alloc, event, &ordinary);
    defer alloc.free(ordinary_line);
    const ordinary_at = std.mem.find(u8, ordinary_line, ",\"event\"").?;
    try std.testing.expectEqualStrings(
        ",\"event\":\"PreToolUse\",\"match\":\"shell\",\"surface\":\"interactive\",\"session_id\":null,\"ran\":1," ++
            "\"decision\":\"deny\",\"decided_by\":\"guard\",\"reason\":\"no rm\",\"changed\":[],\"notices\":0}\n",
        ordinary_line[ordinary_at..],
    );
}

test "no hook run writes no log line" {
    const alloc = std.testing.allocator;
    var fixture = try Fixture.init(alloc);
    defer fixture.deinit(alloc);
    try writeProfile(alloc, &fixture, profile_deny_text);

    var runtime = try Runtime.init(alloc, .{ .enabled = true, .home = fixture.home, .workspace_root = fixture.workspace });
    defer runtime.deinit();
    runtime.refresh();

    var event = testEvent(fixture.workspace, &.{});
    event.name = .stop;
    event.match_value = null;
    const outcome = try runtime.dispatch(alloc, event, false, null);
    try std.testing.expect(outcome == null);

    const path = try logPath(alloc, fixture.home);
    defer alloc.free(path);
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.openFileAbsolute(io_mod.getIo(), path, .{}));
}

test "a run log line is not written while another writer holds the log lock" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    const log = try logPath(alloc, home);
    defer alloc.free(log);

    const held = try trust.lockWriters(alloc, log, 0);
    defer held.release();
    try std.testing.expectError(error.TrustFileBusy, appendRunLog(home, "line\n"));
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.openFileAbsolute(io, log, .{}));
}

test "a FIFO run log fails the append at once, and the lock is still released" {
    if (comptime @import("builtin").target.os.tag == .windows or @import("builtin").target.os.tag == .wasi) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    const log = try logPath(alloc, home);
    defer alloc.free(log);
    try io_mod.makeDirRecursive(std.Io.Dir.path.dirname(log) orelse return error.TestUnexpectedResult);
    const fifo = try std.Io.Dir.path.joinZ(alloc, &.{log});
    defer alloc.free(fifo);
    try testing_fifo.makeFifo(fifo.ptr);

    var guard: testing_fifo.ReaderGuard = .{};
    try guard.start(fifo.ptr);
    defer guard.finish();

    const appended = appendRunLog(home, "line\n");
    if (guard.fired.load(.seq_cst)) return error.FifoOpenBlocked;
    try std.testing.expectError(error.DurablePathUnsafe, appended);
    const again = try trust.lockWriters(alloc, log, 0);
    again.release();
}

test "a regular run log takes each appended line in order, and its lock is released after each" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    try appendRunLog(home, "first\n");
    try appendRunLog(home, "second\n");

    const log = try logPath(alloc, home);
    defer alloc.free(log);
    var file = try std.Io.Dir.openFileAbsolute(io, log, .{});
    defer file.close(io);
    const bytes = try io_mod.readFileToEnd(alloc, &file, 64);
    defer alloc.free(bytes);
    try std.testing.expectEqualStrings("first\nsecond\n", bytes);
    const again = try trust.lockWriters(alloc, log, 0);
    again.release();
}

test "a run log append holds a lock beside the log, so two processes never rotate at once" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);

    try appendRunLog(home, "first\n");

    const log = try logPath(alloc, home);
    defer alloc.free(log);
    const lock_path = try alloc.print("{s}.lock", .{log});
    defer alloc.free(lock_path);
    var lock_file = try std.Io.Dir.openFileAbsolute(io, lock_path, .{});
    lock_file.close(io);
}

test "a FIFO run log is not opened to measure it, and a large log still counts" {
    if (comptime @import("builtin").target.os.tag == .windows or @import("builtin").target.os.tag == .wasi) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const fifo = try std.Io.Dir.path.joinZ(alloc, &.{ root, "hooks.jsonl" });
    defer alloc.free(fifo);
    try testing_fifo.makeFifo(fifo.ptr);

    var guard: testing_fifo.WriterGuard = .{};
    try guard.start(fifo.ptr);
    defer guard.finish();

    const fifo_too_large = runLogTooLarge(io_mod.getIo(), tmp.dir, "hooks.jsonl");
    if (guard.fired.load(.seq_cst)) return error.FifoOpenBlocked;
    try std.testing.expect(!fifo_too_large);

    const filler = try alloc.alloc(u8, run_log_max_bytes + 1);
    defer alloc.free(filler);
    @memset(filler, 'x');
    var big = try tmp.dir.createFile(io_mod.getIo(), "big.jsonl", .{});
    defer big.close(io_mod.getIo());
    try big.writeStreamingAll(io_mod.getIo(), filler);
    try std.testing.expect(runLogTooLarge(io_mod.getIo(), tmp.dir, "big.jsonl"));
}

test "the run log is cut at 1 MiB" {
    const alloc = std.testing.allocator;
    var fixture = try Fixture.init(alloc);
    defer fixture.deinit(alloc);
    try writeProfile(alloc, &fixture, profile_deny_text);
    try fixture.tmp.dir.createDirPath(io_mod.getIo(), "home/.fx/logs");

    const path = try logPath(alloc, fixture.home);
    defer alloc.free(path);
    const old_path = try std.Io.Dir.path.join(alloc, &.{ std.Io.Dir.path.dirname(path).?, run_log_old_name });
    defer alloc.free(old_path);
    // An earlier run filled the log to one byte past the cap.
    const filler = try alloc.alloc(u8, run_log_max_bytes + 1);
    defer alloc.free(filler);
    @memset(filler, 'x');
    try writeFixture(alloc, path, filler);

    var env = try testEnv(alloc);
    defer env.deinit();
    var runtime = try Runtime.init(alloc, .{ .enabled = true, .home = fixture.home, .workspace_root = fixture.workspace });
    defer runtime.deinit();
    runtime.native.base_env = &env;
    runtime.refresh();

    const fields = [_]hooks.Field{.{ .key = "tool_name", .value = .{ .string = "shell" } }};
    var outcome = (try runtime.dispatch(alloc, testEvent(fixture.workspace, &fields), false, null)).?;
    defer outcome.deinit(alloc);

    // The full log moved aside unchanged, and the new log holds the one line.
    const old_text = try readRunLog(alloc, old_path);
    defer alloc.free(old_text);
    try std.testing.expectEqual(filler.len, old_text.len);
    const text = try readRunLog(alloc, path);
    defer alloc.free(text);
    try std.testing.expectEqual(@as(usize, 1), countLines(text));
}

test "an event nothing listens for has no outcome" {
    const alloc = std.testing.allocator;
    var fixture = try Fixture.init(alloc);
    defer fixture.deinit(alloc);
    try writeProfile(alloc, &fixture, profile_deny_text);

    var runtime = try Runtime.init(alloc, .{ .enabled = true, .home = fixture.home, .workspace_root = fixture.workspace });
    defer runtime.deinit();
    runtime.refresh();

    try std.testing.expect(!runtime.wants(.stop, null, true));
    var event = testEvent(fixture.workspace, &.{});
    event.name = .stop;
    event.match_value = null;
    const outcome = try runtime.dispatch(alloc, event, true, null);
    try std.testing.expect(outcome == null);
}

test "a changed file reloads, an unchanged one does not" {
    const alloc = std.testing.allocator;
    var fixture = try Fixture.init(alloc);
    defer fixture.deinit(alloc);
    try writeProfile(alloc, &fixture, "{\"hooks\":{\"PreToolUse\":[{\"hooks\":[{\"type\":\"command\",\"command\":\"exit 0\"}]}]}}");
    try writeProject(alloc, &fixture, "{\"hooks\":{\"Stop\":[{\"hooks\":[{\"type\":\"command\",\"command\":\"exit 0\"}]}]}}");

    var runtime = try Runtime.init(alloc, .{ .enabled = true, .home = fixture.home, .workspace_root = fixture.workspace });
    defer runtime.deinit();
    runtime.refresh();
    try std.testing.expectEqual(@as(usize, 2), runtime.summary().hooks);

    try writeProject(alloc, &fixture, "{\"hooks\":{\"Stop\":[{\"hooks\":[{\"type\":\"command\",\"command\":\"exit 0\"},{\"type\":\"command\",\"command\":\"exit 0 --again\"}]}]}}");
    runtime.refresh();
    try std.testing.expectEqual(@as(usize, 3), runtime.summary().hooks);

    const before = runtime.current;
    runtime.refresh();
    try std.testing.expectEqual(before, runtime.current);
    try std.testing.expectEqual(@as(usize, 3), runtime.summary().hooks);
}

test "another workspace replaces the project hooks" {
    const alloc = std.testing.allocator;
    var fixture = try Fixture.init(alloc);
    defer fixture.deinit(alloc);
    try writeProfile(alloc, &fixture, "{\"hooks\":{\"PreToolUse\":[{\"hooks\":[{\"type\":\"command\",\"command\":\"exit 0\"}]}]}}");
    try writeProject(alloc, &fixture, "{\"hooks\":{\"Stop\":[{\"hooks\":[{\"type\":\"command\",\"command\":\"exit 0\"}]}]}}");

    var runtime = try Runtime.init(alloc, .{ .enabled = true, .home = fixture.home, .workspace_root = fixture.workspace });
    defer runtime.deinit();
    runtime.refresh();
    try std.testing.expectEqual(@as(usize, 2), runtime.summary().hooks);

    try fixture.tmp.dir.createDirPath(io_mod.getIo(), "second/.fx");
    const second = try io_mod.dirRealpathAlloc(alloc, fixture.tmp.dir, "second");
    defer alloc.free(second);
    const second_file = try std.Io.Dir.path.join(alloc, &.{ second, ".fx/hooks.json" });
    defer alloc.free(second_file);
    try writeFixture(alloc, second_file, "{\"hooks\":{\"Stop\":[{\"hooks\":[{\"type\":\"command\",\"command\":\"exit 0\"}]},{\"hooks\":[{\"type\":\"command\",\"command\":\"exit 0\"}]}]}}");

    try runtime.setWorkspace(second);
    runtime.refresh();
    try std.testing.expectEqual(@as(usize, 2), runtime.summary().hooks);
    try std.testing.expect(runtime.wants(.stop, null, false));
    try std.testing.expect(!runtime.wants(.stop, null, true));
}

const DispatchJob = struct {
    runtime: *Runtime,
    event: hooks.Event,
    failures: usize = 0,

    fn run(self: *DispatchJob) void {
        var index: usize = 0;
        while (index < 10) : (index += 1) {
            var outcome = self.runtime.dispatch(std.testing.allocator, self.event, false, null) catch {
                self.failures += 1;
                continue;
            };
            if (outcome) |*value| value.deinit(std.testing.allocator);
        }
    }
};

const RefreshJob = struct {
    runtime: *Runtime,
    fixture: *const Fixture,

    fn run(self: *RefreshJob) void {
        var index: usize = 0;
        while (index < 10) : (index += 1) {
            // A round whose text or write fails is skipped: the other rounds still race the refresh.
            const text = std.testing.allocator.print(
                "{{\"hooks\":{{\"Stop\":[{{\"hooks\":[{{\"type\":\"command\",\"command\":\"exit 0 # {d}\"}}]}}]}}}}",
                .{index},
            ) catch continue;
            defer std.testing.allocator.free(text);
            writeProject(std.testing.allocator, self.fixture, text) catch continue;
            self.runtime.refresh();
        }
    }
};

test "many threads may dispatch while files reload" {
    const alloc = std.testing.allocator;
    var fixture = try Fixture.init(alloc);
    defer fixture.deinit(alloc);
    try writeProfile(alloc, &fixture, "{\"hooks\":{\"PreToolUse\":[{\"hooks\":[{\"type\":\"command\",\"command\":\"exit 0\"}]}]}}");
    try writeProject(alloc, &fixture, "{\"hooks\":{\"Stop\":[{\"hooks\":[{\"type\":\"command\",\"command\":\"exit 0\"}]}]}}");

    var env = try testEnv(alloc);
    defer env.deinit();
    var runtime = try Runtime.init(alloc, .{ .enabled = true, .home = fixture.home, .workspace_root = fixture.workspace });
    defer runtime.deinit();
    runtime.native.base_env = &env;
    runtime.refresh();

    const fields = [_]hooks.Field{
        .{ .key = "tool_name", .value = .{ .string = "shell" } },
    };
    var first = DispatchJob{ .runtime = &runtime, .event = testEvent(fixture.workspace, &fields) };
    var second = DispatchJob{ .runtime = &runtime, .event = testEvent(fixture.workspace, &fields) };
    var reloads = RefreshJob{ .runtime = &runtime, .fixture = &fixture };

    const one = try std.Thread.spawn(.{}, DispatchJob.run, .{&first});
    const two = try std.Thread.spawn(.{}, DispatchJob.run, .{&second});
    const three = try std.Thread.spawn(.{}, RefreshJob.run, .{&reloads});
    one.join();
    two.join();
    three.join();

    try std.testing.expectEqual(@as(usize, 0), first.failures);
    try std.testing.expectEqual(@as(usize, 0), second.failures);
    try std.testing.expect(runtime.summary().hooks >= 1);
}

fn testSession(session_id: []const u8, cwd: []const u8, trust_required: bool) SessionInfo {
    return .{
        .session_id = session_id,
        .surface = .interactive,
        .cwd = cwd,
        .permission_mode = "auto",
        .trust_required = trust_required,
    };
}

/// Writes a profile whose one SessionEnd hook appends its input to `out_path`.
fn writeSessionEndProfile(alloc: std.mem.Allocator, fixture: *const Fixture, out_path: []const u8) !void {
    const command = try std.mem.concat(alloc, u8, &.{ "cat >> '", out_path, "'" });
    defer alloc.free(command);
    const text = try std.mem.concat(alloc, u8, &.{
        "{\"hooks\":{\"SessionEnd\":[{\"matcher\":\"*\",\"hooks\":[{\"type\":\"command\",\"command\":\"",
        command,
        "\"}]}]}}",
    });
    defer alloc.free(text);
    try writeProfile(alloc, fixture, text);
}

/// What the SessionEnd hook wrote under the fixture's tmp dir, or empty when nothing was written.
fn readSessionEndOutput(alloc: std.mem.Allocator, fixture: *const Fixture) ![]u8 {
    var file = fixture.tmp.dir.openFile(io_mod.getIo(), "workspace/session_end.txt", .{}) catch |err| switch (err) {
        error.FileNotFound => return try alloc.dupe(u8, ""),
        else => return err,
    };
    defer file.close(io_mod.getIo());
    return io_mod.readFileToEnd(alloc, &file, 65536);
}

test "beginSession is true only the first time for a session id" {
    const alloc = std.testing.allocator;
    var fixture = try Fixture.init(alloc);
    defer fixture.deinit(alloc);
    var runtime = try Runtime.init(alloc, .{ .enabled = false, .home = fixture.home, .workspace_root = fixture.workspace });
    defer runtime.deinit();

    try std.testing.expect(try runtime.beginSession(testSession("s-1", fixture.workspace, false)));
    try std.testing.expect(!(try runtime.beginSession(testSession("s-1", fixture.workspace, false))));
    try std.testing.expect(try runtime.beginSession(testSession("s-2", fixture.workspace, false)));
}

test "a session start context is kept, cut to the text limit, and unknown ids get none" {
    const alloc = std.testing.allocator;
    var fixture = try Fixture.init(alloc);
    defer fixture.deinit(alloc);
    var runtime = try Runtime.init(alloc, .{ .enabled = false, .home = fixture.home, .workspace_root = fixture.workspace });
    defer runtime.deinit();
    _ = try runtime.beginSession(testSession("s-1", fixture.workspace, false));

    try runtime.setSessionContext("s-1", "use British spelling");
    const kept = (try runtime.sessionContext(alloc, "s-1")).?;
    defer alloc.free(kept);
    try std.testing.expectEqualStrings("use British spelling", kept);
    try std.testing.expect((try runtime.sessionContext(alloc, "unknown")) == null);

    const long = try alloc.alloc(u8, hooks.limits.text_chars + 5);
    defer alloc.free(long);
    @memset(long, 'a');
    try runtime.setSessionContext("s-1", long);
    const cut = (try runtime.sessionContext(alloc, "s-1")).?;
    defer alloc.free(cut);
    try std.testing.expectEqual(hooks.limits.text_chars, cut.len);
}

test "endSession runs the SessionEnd hooks once, with the reason" {
    const alloc = std.testing.allocator;
    var fixture = try Fixture.init(alloc);
    defer fixture.deinit(alloc);
    const out = try std.Io.Dir.path.join(alloc, &.{ fixture.workspace, "session_end.txt" });
    defer alloc.free(out);
    try writeSessionEndProfile(alloc, &fixture, out);

    var runtime = try Runtime.init(alloc, .{ .enabled = true, .home = fixture.home, .workspace_root = fixture.workspace });
    defer runtime.deinit();
    runtime.refresh();
    _ = try runtime.beginSession(testSession("s-1", fixture.workspace, false));

    // The session started in auto and ends in ask; the hook reports the mode it ends in.
    runtime.endSession("s-1", "clear", "ask");
    // The session is gone after the first end, so a second end runs no hook.
    runtime.endSession("s-1", "clear", "ask");
    // A switch runs its hook in the background, so the test waits for that run before it reads what the hook wrote.
    runtime.waitDetached();

    const written = try readSessionEndOutput(alloc, &fixture);
    defer alloc.free(written);
    try std.testing.expect(std.mem.find(u8, written, "\"hook_event_name\":\"SessionEnd\"") != null);
    try std.testing.expect(std.mem.find(u8, written, "\"reason\":\"clear\"") != null);
    try std.testing.expect(std.mem.find(u8, written, "\"permission_mode\":\"ask\"") != null);
    const first = std.mem.find(u8, written, "SessionEnd") orelse return error.MissingSessionEnd;
    try std.testing.expect(std.mem.find(u8, written[first + 1 ..], "SessionEnd") == null);
}

test "deinit ends a session that is still open, with the reason exit" {
    const alloc = std.testing.allocator;
    var fixture = try Fixture.init(alloc);
    defer fixture.deinit(alloc);
    const out = try std.Io.Dir.path.join(alloc, &.{ fixture.workspace, "session_end.txt" });
    defer alloc.free(out);
    try writeSessionEndProfile(alloc, &fixture, out);

    var runtime = try Runtime.init(alloc, .{ .enabled = true, .home = fixture.home, .workspace_root = fixture.workspace });
    runtime.refresh();
    _ = try runtime.beginSession(testSession("s-2", fixture.workspace, false));
    // No defer: the test ends the runtime itself, and the hook must already have run.
    runtime.deinit();

    const written = try readSessionEndOutput(alloc, &fixture);
    defer alloc.free(written);
    try std.testing.expect(std.mem.find(u8, written, "\"reason\":\"exit\"") != null);
}

test "a subagent session never runs SessionEnd, when it ends or when the runtime is freed" {
    const alloc = std.testing.allocator;
    var fixture = try Fixture.init(alloc);
    defer fixture.deinit(alloc);
    const out = try std.Io.Dir.path.join(alloc, &.{ fixture.workspace, "session_end.txt" });
    defer alloc.free(out);
    try writeSessionEndProfile(alloc, &fixture, out);

    var runtime = try Runtime.init(alloc, .{ .enabled = true, .home = fixture.home, .workspace_root = fixture.workspace });
    runtime.refresh();

    // A control: an interactive session's end runs its hook, so the subagent checks below are not vacuous.
    _ = try runtime.beginSession(testSession("s-1", fixture.workspace, false));
    runtime.endSession("s-1", "clear", "auto");
    runtime.waitDetached();
    const control = try readSessionEndOutput(alloc, &fixture);
    defer alloc.free(control);
    try std.testing.expect(std.mem.find(u8, control, "SessionEnd") != null);

    var child = testSession("child-1", fixture.workspace, false);
    child.surface = .subagent;
    _ = try runtime.beginSession(child);
    runtime.endSession("child-1", "clear", "auto");

    var open_child = testSession("child-2", fixture.workspace, false);
    open_child.surface = .subagent;
    _ = try runtime.beginSession(open_child);
    // No defer: the runtime is freed here, and the subagent still open must not run a hook either.
    runtime.deinit();

    const written = try readSessionEndOutput(alloc, &fixture);
    defer alloc.free(written);
    try std.testing.expectEqualStrings(control, written);
}

/// What a background Notification hook wrote under the fixture's workspace, or empty when nothing was written.
fn readBackgroundOutput(alloc: std.mem.Allocator, fixture: *const Fixture) ![]u8 {
    var file = fixture.tmp.dir.openFile(io_mod.getIo(), "workspace/background.txt", .{}) catch |err| switch (err) {
        error.FileNotFound => return try alloc.dupe(u8, ""),
        else => return err,
    };
    defer file.close(io_mod.getIo());
    return io_mod.readFileToEnd(alloc, &file, 65536);
}

test "a background run reaches the hook, and waitDetached waits for it" {
    const alloc = std.testing.allocator;
    var fixture = try Fixture.init(alloc);
    defer fixture.deinit(alloc);
    const marker = try std.Io.Dir.path.join(alloc, &.{ fixture.workspace, "background.txt" });
    defer alloc.free(marker);
    const command = try std.mem.concat(alloc, u8, &.{ "sleep 0.3; echo ran > '", marker, "'" });
    defer alloc.free(command);
    const text = try std.mem.concat(alloc, u8, &.{
        "{\"hooks\":{\"Notification\":[{\"hooks\":[{\"type\":\"command\",\"command\":\"",
        command,
        "\"}]}]}}",
    });
    defer alloc.free(text);
    try writeProfile(alloc, &fixture, text);

    var env = try testEnv(alloc);
    defer env.deinit();
    var runtime = try Runtime.init(alloc, .{ .enabled = true, .home = fixture.home, .workspace_root = fixture.workspace });
    var runtime_live = true;
    defer if (runtime_live) runtime.deinit();
    runtime.native.base_env = &env;
    runtime.refresh();

    // The event's strings live in buffers the test overwrites right after the call, so the job must hold its own copies.
    const cwd = try alloc.dupe(u8, fixture.workspace);
    defer alloc.free(cwd);
    const mode = try alloc.dupe(u8, "auto");
    defer alloc.free(mode);
    const message = try alloc.dupe(u8, "build finished");
    defer alloc.free(message);
    const fields = [_]hooks.Field{.{ .key = "message", .value = .{ .string = message } }};
    const ev: hooks.Event = .{
        .name = .notification,
        .scope = .{ .surface = .interactive, .cwd = cwd, .project_dir = cwd, .permission_mode = mode },
        .fields = &fields,
    };
    runtime.dispatchDetached(ev, false);
    @memset(cwd, 'x');
    @memset(mode, 'x');
    @memset(message, 'x');

    // Exit cancels background runs (see `deinit`), so this test waits for the run before it exits.
    runtime.waitDetached();
    runtime.deinit();
    runtime_live = false;

    const written = try readBackgroundOutput(alloc, &fixture);
    defer alloc.free(written);
    try std.testing.expectEqualStrings("ran\n", written);
}

test "a background run for an event nothing listens to starts no thread" {
    const alloc = std.testing.allocator;
    var fixture = try Fixture.init(alloc);
    defer fixture.deinit(alloc);
    try writeProfile(alloc, &fixture, "{\"hooks\":{\"PreToolUse\":[{\"hooks\":[{\"type\":\"command\",\"command\":\"exit 0\"}]}]}}");

    var env = try testEnv(alloc);
    defer env.deinit();
    var runtime = try Runtime.init(alloc, .{ .enabled = true, .home = fixture.home, .workspace_root = fixture.workspace });
    defer runtime.deinit();
    runtime.native.base_env = &env;
    runtime.refresh();

    const ev: hooks.Event = .{
        .name = .notification,
        .scope = .{ .surface = .interactive, .cwd = fixture.workspace, .project_dir = fixture.workspace, .permission_mode = "auto" },
    };
    runtime.dispatchDetached(ev, false);

    const io = io_mod.getIo();
    runtime.mutex.lockUncancelable(io);
    const running = runtime.detached_running;
    runtime.mutex.unlock(io);
    try std.testing.expectEqual(@as(usize, 0), running);
}

test "a queued note past the cap evicts the oldest note, and the newer notes stay" {
    const alloc = std.testing.allocator;
    var fixture = try Fixture.init(alloc);
    defer fixture.deinit(alloc);
    var runtime = try Runtime.init(alloc, .{ .enabled = false, .home = fixture.home, .workspace_root = fixture.workspace });
    defer runtime.deinit();

    var index: usize = 0;
    while (index <= max_pending_notes) : (index += 1) {
        var buf: [32]u8 = undefined;
        const note = try std.mem.print(&buf, "note {d}", .{index});
        try runtime.queueSessionNote("s", note);
    }
    try std.testing.expectEqual(max_pending_notes, runtime.pending_notes.items.len);

    const taken = (try runtime.takeSessionNotes(alloc, "s")).?;
    defer alloc.free(taken);
    try std.testing.expect(std.mem.find(u8, taken, "note 0\n\n") == null);
    try std.testing.expect(std.mem.startsWith(u8, taken, "note 1\n\n"));
    try std.testing.expect(std.mem.endsWith(u8, taken, "\n\nnote 64"));
}

test "the instruction answer cache forgets its oldest answer past the cap" {
    const alloc = std.testing.allocator;
    var fixture = try Fixture.init(alloc);
    defer fixture.deinit(alloc);
    var runtime = try Runtime.init(alloc, .{ .enabled = false, .home = fixture.home, .workspace_root = fixture.workspace });
    defer runtime.deinit();

    var index: usize = 0;
    while (index <= max_instruction_decisions) : (index += 1) {
        var buf: [48]u8 = undefined;
        const path = try std.mem.print(&buf, "/fixture/AGENTS-{d}.md", .{index});
        try runtime.rememberInstructionDecision("s", path, 1, true);
    }
    try std.testing.expectEqual(max_instruction_decisions, runtime.instruction_decisions.items.len);
    try std.testing.expectEqual(@as(?bool, null), runtime.instructionDecision("s", "/fixture/AGENTS-0.md", 1));
    try std.testing.expectEqual(@as(?bool, true), runtime.instructionDecision("s", "/fixture/AGENTS-1.md", 1));
    try std.testing.expectEqual(@as(?bool, true), runtime.instructionDecision("s", "/fixture/AGENTS-512.md", 1));
}

test "a background run past the cap does not start, and the earlier runs still finish" {
    const alloc = std.testing.allocator;
    var fixture = try Fixture.init(alloc);
    defer fixture.deinit(alloc);
    const gate = try std.Io.Dir.path.join(alloc, &.{ fixture.workspace, "gate" });
    defer alloc.free(gate);
    const ran = try std.Io.Dir.path.join(alloc, &.{ fixture.workspace, "ran.txt" });
    defer alloc.free(ran);
    // Each run waits for the gate file, then appends one line to ran.txt. The gate stays closed until
    // every dispatch has returned, so no run finishes early and the running count is the cap.
    const command = try std.mem.concat(alloc, u8, &.{ "while [ ! -e '", gate, "' ]; do sleep 0.01; done; echo ran >> '", ran, "'" });
    defer alloc.free(command);
    const text = try std.mem.concat(alloc, u8, &.{
        "{\"hooks\":{\"Notification\":[{\"hooks\":[{\"type\":\"command\",\"command\":\"",
        command,
        "\"}]}]}}",
    });
    defer alloc.free(text);
    try writeProfile(alloc, &fixture, text);

    var env = try testEnv(alloc);
    defer env.deinit();
    var runtime = try Runtime.init(alloc, .{ .enabled = true, .home = fixture.home, .workspace_root = fixture.workspace });
    var runtime_live = true;
    defer if (runtime_live) runtime.deinit();
    runtime.native.base_env = &env;
    runtime.refresh();

    const fields = [_]hooks.Field{.{ .key = "message", .value = .{ .string = "build finished" } }};
    const ev: hooks.Event = .{
        .name = .notification,
        .scope = .{ .surface = .interactive, .cwd = fixture.workspace, .project_dir = fixture.workspace, .permission_mode = "auto" },
        .fields = &fields,
    };
    var index: usize = 0;
    while (index <= max_detached_runs) : (index += 1) runtime.dispatchDetached(ev, false);

    const io = io_mod.getIo();
    runtime.mutex.lockUncancelable(io);
    const running = runtime.detached_running;
    runtime.mutex.unlock(io);
    try std.testing.expectEqual(max_detached_runs, running);

    try writeFixture(alloc, gate, "open");
    runtime.waitDetached();
    runtime.deinit();
    runtime_live = false;

    var file = try fixture.tmp.dir.openFile(io, "workspace/ran.txt", .{});
    defer file.close(io);
    const written = try io_mod.readFileToEnd(alloc, &file, 65536);
    defer alloc.free(written);
    var lines: usize = 0;
    for (written) |byte| {
        if (byte == '\n') lines += 1;
    }
    try std.testing.expectEqual(max_detached_runs, lines);
}

/// How long a test waits for a hook to write its pid. The hook writes it before anything else, so the
/// write is the signal that the hook is running.
const hook_start_deadline_ms = 5000;
/// The longest an exit may take in the tests below. Each of their hooks sleeps 30 s, so this is far below that.
const exit_limit_ms = 5000;

/// The pid that a hook wrote to `signal` with `echo $$ > path`. Gives up after `hook_start_deadline_ms`, so a
/// hook that never starts fails the test instead of hanging it.
fn waitForHookPid(signal: *testing_hook_signal.Signal) !std.posix.pid_t {
    var buf: [64]u8 = undefined;
    const line = signal.waitLine(&buf, hook_start_deadline_ms) catch |err| switch (err) {
        error.Timeout => return error.HookDidNotStart,
        else => return err,
    };
    return testing_pid.parse(line);
}

/// Writes a SessionEnd hook that records its pid in `pid_path` and then sleeps 30 s.
fn writeSleepingSessionEnd(alloc: std.mem.Allocator, fixture: *const Fixture, pid_path: []const u8) !void {
    const command = try std.mem.concat(alloc, u8, &.{ "echo $$ > '", pid_path, "'; exec sleep 30" });
    defer alloc.free(command);
    const text = try std.mem.concat(alloc, u8, &.{
        "{\"hooks\":{\"SessionEnd\":[{\"matcher\":\"*\",\"hooks\":[{\"type\":\"command\",\"command\":\"",
        command,
        "\"}]}]}}",
    });
    defer alloc.free(text);
    try writeProfile(alloc, fixture, text);
}

test "deinit stops a background run at once, and its group is gone" {
    const alloc = std.testing.allocator;
    const io = io_mod.getIo();
    var fixture = try Fixture.init(alloc);
    defer fixture.deinit(alloc);
    var pid_signal = try testing_hook_signal.Signal.create(alloc, fixture.workspace, "background.pid");
    defer pid_signal.deinit(alloc);
    const command = try std.mem.concat(alloc, u8, &.{ "echo $$ > '", pid_signal.path, "'; exec sleep 30" });
    defer alloc.free(command);
    const text = try std.mem.concat(alloc, u8, &.{
        "{\"hooks\":{\"Notification\":[{\"hooks\":[{\"type\":\"command\",\"command\":\"",
        command,
        "\"}]}]}}",
    });
    defer alloc.free(text);
    try writeProfile(alloc, &fixture, text);

    var env = try testEnv(alloc);
    defer env.deinit();
    var runtime = try Runtime.init(alloc, .{ .enabled = true, .home = fixture.home, .workspace_root = fixture.workspace });
    var runtime_live = true;
    defer if (runtime_live) runtime.deinit();
    runtime.native.base_env = &env;
    runtime.refresh();

    const fields = [_]hooks.Field{.{ .key = "message", .value = .{ .string = "build finished" } }};
    const ev: hooks.Event = .{
        .name = .notification,
        .scope = .{ .surface = .interactive, .cwd = fixture.workspace, .project_dir = fixture.workspace, .permission_mode = "auto" },
        .fields = &fields,
    };
    runtime.dispatchDetached(ev, false);
    const pid = try waitForHookPid(&pid_signal);

    const started = std.Io.Clock.awake.now(io).toMilliseconds();
    runtime.deinit();
    runtime_live = false;
    const elapsed = std.Io.Clock.awake.now(io).toMilliseconds() - started;

    try std.testing.expect(elapsed < exit_limit_ms);
    try std.testing.expect(testing_hook_signal.groupGone(pid));
}

fn spawnGroupSleeper(io: std.Io, owner: process_group.Owner) !process_group.Spawned {
    return process_group.spawn(io, .{
        .argv = &.{ "/bin/sh", "-c", "exec sleep 30" },
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
        .pgid = 0,
    }, .{ .owner = owner });
}

fn expectEndedBy(io: std.Io, child: *std.process.Child, expected: std.posix.SIG) !void {
    switch (try child.wait(io)) {
        .signal => |signal| try std.testing.expectEqual(expected, signal),
        else => return error.ChildNotSignaled,
    }
}

test "a second runtime's deinit leaves the first runtime's live hook running" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var first = try Runtime.init(alloc, .{ .enabled = false, .home = null, .workspace_root = "/tmp" });
    var first_live = true;
    defer if (first_live) first.deinit();

    var kept = try spawnGroupSleeper(io, first.native.owner);
    var second = try Runtime.init(alloc, .{ .enabled = false, .home = null, .workspace_root = "/tmp" });
    second.deinit();
    // deinit sends its SIGKILL before it returns, so had it reached the first runtime's group, the group would
    // end by SIGKILL, not by the SIGTERM sent now. The exit signal proves it without a wait on the clock.
    _ = std.c.kill(-kept.child.id.?, std.c.SIG.TERM);
    try expectEndedBy(io, &kept.child, .TERM);
    process_group.release(kept.slot);

    // The first runtime still stops its own group.
    var owned = try spawnGroupSleeper(io, first.native.owner);
    defer process_group.release(owned.slot);
    first.deinit();
    first_live = false;
    try expectEndedBy(io, &owned.child, .KILL);
}

test "a SessionEnd hook that outlives the exit budget is stopped at it, and its group is gone" {
    const alloc = std.testing.allocator;
    const io = io_mod.getIo();
    var fixture = try Fixture.init(alloc);
    defer fixture.deinit(alloc);
    var pid_signal = try testing_hook_signal.Signal.create(alloc, fixture.workspace, "session_end.pid");
    defer pid_signal.deinit(alloc);
    try writeSleepingSessionEnd(alloc, &fixture, pid_signal.path);

    var runtime = try Runtime.init(alloc, .{ .enabled = true, .home = fixture.home, .workspace_root = fixture.workspace });
    runtime.refresh();
    _ = try runtime.beginSession(testSession("s-5", fixture.workspace, false));
    // No defer: the test ends the runtime itself, so the time it takes is the exit.
    const started = std.Io.Clock.awake.now(io).toMilliseconds();
    runtime.deinit();
    const elapsed = std.Io.Clock.awake.now(io).toMilliseconds() - started;

    const pid = try waitForHookPid(&pid_signal);
    try std.testing.expect(elapsed < exit_limit_ms);
    try std.testing.expect(testing_hook_signal.groupGone(pid));
}

test "endSession with reason exit runs its SessionEnd hook under the same budget" {
    const alloc = std.testing.allocator;
    const io = io_mod.getIo();
    var fixture = try Fixture.init(alloc);
    defer fixture.deinit(alloc);
    var pid_signal = try testing_hook_signal.Signal.create(alloc, fixture.workspace, "session_end_exit.pid");
    defer pid_signal.deinit(alloc);
    try writeSleepingSessionEnd(alloc, &fixture, pid_signal.path);

    var runtime = try Runtime.init(alloc, .{ .enabled = true, .home = fixture.home, .workspace_root = fixture.workspace });
    defer runtime.deinit();
    runtime.refresh();
    _ = try runtime.beginSession(testSession("s-6", fixture.workspace, false));
    const started = std.Io.Clock.awake.now(io).toMilliseconds();
    runtime.endSession("s-6", "exit", "auto");
    const elapsed = std.Io.Clock.awake.now(io).toMilliseconds() - started;

    const pid = try waitForHookPid(&pid_signal);
    try std.testing.expect(elapsed < exit_limit_ms);
    try std.testing.expect(testing_hook_signal.groupGone(pid));
}

test "endSession with reason other returns at once, and deinit stops its SessionEnd hook" {
    const alloc = std.testing.allocator;
    const io = io_mod.getIo();
    var fixture = try Fixture.init(alloc);
    defer fixture.deinit(alloc);
    var pid_signal = try testing_hook_signal.Signal.create(alloc, fixture.workspace, "switch_session_end.pid");
    defer pid_signal.deinit(alloc);
    try writeSleepingSessionEnd(alloc, &fixture, pid_signal.path);

    var runtime = try Runtime.init(alloc, .{ .enabled = true, .home = fixture.home, .workspace_root = fixture.workspace });
    var runtime_live = true;
    defer if (runtime_live) runtime.deinit();
    runtime.refresh();
    _ = try runtime.beginSession(testSession("s-9", fixture.workspace, false));

    // A switch is not an exit: its SessionEnd hook runs in the background, so the call returns before the hook's 30 s sleep.
    const switched = std.Io.Clock.awake.now(io).toMilliseconds();
    runtime.endSession("s-9", "other", "auto");
    const switch_elapsed = std.Io.Clock.awake.now(io).toMilliseconds() - switched;
    try std.testing.expect(switch_elapsed < exit_limit_ms);

    // The hook does run: it writes its pid, then sleeps, so its group is alive when the switch has returned.
    const pid = try waitForHookPid(&pid_signal);
    try std.testing.expect(!testing_hook_signal.groupGone(pid));

    // Exit cancels the background run at once, and the hook's group is gone.
    const started = std.Io.Clock.awake.now(io).toMilliseconds();
    runtime.deinit();
    runtime_live = false;
    const exit_elapsed = std.Io.Clock.awake.now(io).toMilliseconds() - started;
    try std.testing.expect(exit_elapsed < exit_limit_ms);
    try std.testing.expect(testing_hook_signal.groupGone(pid));
}

/// What the shared-budget test allows on top of one budget, for the hook's start-up and the trace lines.
const exit_budget_margin_ms = 1000;

test "exit SessionEnd runs of one runtime share one budget, not one budget each" {
    const alloc = std.testing.allocator;
    const io = io_mod.getIo();
    var fixture = try Fixture.init(alloc);
    defer fixture.deinit(alloc);
    var pid_signal = try testing_hook_signal.Signal.create(alloc, fixture.workspace, "shared_budget.pid");
    defer pid_signal.deinit(alloc);
    try writeSleepingSessionEnd(alloc, &fixture, pid_signal.path);

    var runtime = try Runtime.init(alloc, .{ .enabled = true, .home = fixture.home, .workspace_root = fixture.workspace });
    defer runtime.deinit();
    runtime.refresh();
    _ = try runtime.beginSession(testSession("s-7", fixture.workspace, false));
    _ = try runtime.beginSession(testSession("s-8", fixture.workspace, false));
    // Each session's SessionEnd hook would sleep 30 s. With one shared budget, the second exit finds it spent.
    const started = std.Io.Clock.awake.now(io).toMilliseconds();
    runtime.endSession("s-7", "exit", "auto");
    runtime.endSession("s-8", "exit", "auto");
    const elapsed = std.Io.Clock.awake.now(io).toMilliseconds() - started;

    const pid = try waitForHookPid(&pid_signal);
    try std.testing.expect(elapsed < session_end_exit_budget_ms + exit_budget_margin_ms);
    try std.testing.expect(testing_hook_signal.groupGone(pid));
}

test "queued session notes reach one session's next turn, in order, and are taken once" {
    const alloc = std.testing.allocator;
    var fixture = try Fixture.init(alloc);
    defer fixture.deinit(alloc);
    var runtime = try Runtime.init(alloc, .{ .enabled = false, .home = fixture.home, .workspace_root = fixture.workspace });
    defer runtime.deinit();

    try runtime.queueSessionNote("s-1", "first");
    try runtime.queueSessionNote("s-2", "other session");
    try runtime.queueSessionNote("s-1", "second");
    // Nothing takes this note, so deinit must free it.
    try runtime.queueSessionNote("s-3", "left for deinit");

    const both = (try runtime.takeSessionNotes(alloc, "s-1")) orelse return error.MissingNotes;
    defer alloc.free(both);
    try std.testing.expectEqualStrings("first\n\nsecond", both);
    try std.testing.expect((try runtime.takeSessionNotes(alloc, "s-1")) == null);

    const other = (try runtime.takeSessionNotes(alloc, "s-2")) orelse return error.MissingNotes;
    defer alloc.free(other);
    try std.testing.expectEqualStrings("other session", other);
}

test "ending a session drops its queued notes and instruction answers, and keeps another session's" {
    const alloc = std.testing.allocator;
    var fixture = try Fixture.init(alloc);
    defer fixture.deinit(alloc);
    var runtime = try Runtime.init(alloc, .{ .enabled = false, .home = fixture.home, .workspace_root = fixture.workspace });
    defer runtime.deinit();
    try std.testing.expect(try runtime.beginSession(testSession("s-1", fixture.workspace, false)));
    try std.testing.expect(try runtime.beginSession(testSession("s-2", fixture.workspace, false)));
    try runtime.queueSessionNote("s-1", "first session note");
    try runtime.queueSessionNote("s-2", "second session note");
    try runtime.rememberInstructionDecision("s-1", "/workspace/AGENTS.md", 3, true);
    try runtime.rememberInstructionDecision("s-2", "/workspace/AGENTS.md", 3, false);

    runtime.endSession("s-1", "exit", "auto");

    try std.testing.expect((try runtime.takeSessionNotes(alloc, "s-1")) == null);
    try std.testing.expectEqual(@as(?bool, null), runtime.instructionDecision("s-1", "/workspace/AGENTS.md", 3));
    const kept = (try runtime.takeSessionNotes(alloc, "s-2")) orelse return error.MissingNotes;
    defer alloc.free(kept);
    try std.testing.expectEqualStrings("second session note", kept);
    try std.testing.expectEqual(@as(?bool, false), runtime.instructionDecision("s-2", "/workspace/AGENTS.md", 3));
}

test "an instruction decision is remembered per session, path, and stamp" {
    const alloc = std.testing.allocator;
    var fixture = try Fixture.init(alloc);
    defer fixture.deinit(alloc);
    var runtime = try Runtime.init(alloc, .{ .enabled = false, .home = fixture.home, .workspace_root = fixture.workspace });
    defer runtime.deinit();
    const path = "/workspace/sub/AGENTS.md";

    try runtime.rememberInstructionDecision("s-1", path, 7, false);
    try std.testing.expectEqual(@as(?bool, false), runtime.instructionDecision("s-1", path, 7));
    // A changed stamp is no answer, so the file is asked again.
    try std.testing.expectEqual(@as(?bool, null), runtime.instructionDecision("s-1", path, 8));

    // A new stamp replaces the answer kept for the same path.
    try runtime.rememberInstructionDecision("s-1", path, 8, true);
    try std.testing.expectEqual(@as(?bool, true), runtime.instructionDecision("s-1", path, 8));
    try std.testing.expectEqual(@as(?bool, null), runtime.instructionDecision("s-1", path, 7));

    // Another session keeps its own answer for the same path and stamp.
    try std.testing.expectEqual(@as(?bool, null), runtime.instructionDecision("s-2", path, 8));
    try runtime.rememberInstructionDecision("s-2", path, 8, false);
    try std.testing.expectEqual(@as(?bool, false), runtime.instructionDecision("s-2", path, 8));
    try std.testing.expectEqual(@as(?bool, true), runtime.instructionDecision("s-1", path, 8));
}

test "a queued session note is cut to the text limit" {
    const alloc = std.testing.allocator;
    var fixture = try Fixture.init(alloc);
    defer fixture.deinit(alloc);
    var runtime = try Runtime.init(alloc, .{ .enabled = false, .home = fixture.home, .workspace_root = fixture.workspace });
    defer runtime.deinit();

    const long = try alloc.alloc(u8, hooks.limits.text_chars + 5);
    defer alloc.free(long);
    @memset(long, 'x');
    try runtime.queueSessionNote("s-1", long);

    const taken = (try runtime.takeSessionNotes(alloc, "s-1")) orelse return error.MissingNotes;
    defer alloc.free(taken);
    try std.testing.expectEqual(@as(usize, hooks.limits.text_chars), taken.len);
}

test "v1 and newer trust file warnings fire once per session or process" {
    const alloc = std.testing.allocator;
    var fixture = try Fixture.init(alloc);
    defer fixture.deinit(alloc);
    try writeProfile(alloc, &fixture, "{\"hooks\":{}}");
    const trust_file = try trust.path(alloc, fixture.home);
    defer alloc.free(trust_file);
    try writeFixture(alloc, trust_file, "{\"version\":1}");

    var runtime = try Runtime.init(alloc, .{ .enabled = true, .home = fixture.home, .workspace_root = fixture.workspace });
    defer runtime.deinit();
    runtime.refresh();

    const v1_snap = runtime.traceSnapshot();
    try std.testing.expect(v1_snap.enabled);
    try std.testing.expect(v1_snap.v1_migrating);
    try std.testing.expect(!v1_snap.newer_version);
    try std.testing.expect(runtime.shouldWarnV1Migration(null));
    try std.testing.expect(!runtime.shouldWarnV1Migration(null));
    try std.testing.expect(!runtime.shouldWarnV1Migration(""));
    try std.testing.expect(!runtime.shouldWarnV1Migration("not-started"));
    _ = try runtime.beginSession(testSession("s-1", fixture.workspace, true));
    _ = try runtime.beginSession(testSession("s-2", fixture.workspace, true));
    try std.testing.expect(runtime.shouldWarnV1Migration("s-1"));
    try std.testing.expect(!runtime.shouldWarnV1Migration("s-1"));
    try std.testing.expect(runtime.shouldWarnV1Migration("s-2"));
    try std.testing.expect(!runtime.shouldWarnNewerVersion(null));
    try std.testing.expect(!runtime.shouldWarnNewerVersion("s-1"));

    try writeFixture(alloc, trust_file, "{\"version\":3}");
    runtime.refresh();

    const v3_snap = runtime.traceSnapshot();
    try std.testing.expect(!v3_snap.v1_migrating);
    try std.testing.expect(v3_snap.newer_version);
    try std.testing.expect(!runtime.shouldWarnV1Migration(null));
    try std.testing.expect(!runtime.shouldWarnV1Migration("s-1"));
    try std.testing.expect(runtime.shouldWarnNewerVersion(null));
    try std.testing.expect(!runtime.shouldWarnNewerVersion(""));
    try std.testing.expect(runtime.shouldWarnNewerVersion("s-1"));
    try std.testing.expect(!runtime.shouldWarnNewerVersion("s-1"));
    try std.testing.expect(runtime.shouldWarnNewerVersion("s-2"));
}

test "runLogLine masks secrets across the 200-char boundary and in all text fields without leaking" {
    const alloc = std.testing.allocator;
    const prefix: [190]u8 = @splat('a');
    const body_a: [36]u8 = @splat('A');
    const body_b: [36]u8 = @splat('B');
    const body_c: [36]u8 = @splat('C');
    const body_d: [36]u8 = @splat('D');
    const reason = try std.mem.concat(alloc, u8, &.{ &prefix, " ghp_", &body_a, " tail" });
    defer alloc.free(reason);
    const match_val = try std.mem.concat(alloc, u8, &.{ "tool ghp_", &body_b });
    defer alloc.free(match_val);
    const decider = try std.mem.concat(alloc, u8, &.{ "hook ghp_", &body_c });
    defer alloc.free(decider);
    const changed_id = try std.mem.concat(alloc, u8, &.{ "chg ghp_", &body_d });
    defer alloc.free(changed_id);

    var notices = [_]hooks.answer.Notice{.{
        .kind = .changed,
        .hook_id = changed_id,
        .text = @constCast(""),
    }};
    var ev = testEvent("/Users/example/p", &.{});
    ev.match_value = match_val;
    const outcome: hooks.Outcome = .{
        .decision = .deny,
        .reason = reason,
        .decided_by = decider,
        .notices = &notices,
        .ran = 1,
        .changed = 1,
    };
    const line = try runLogLine(alloc, ev, &outcome);
    defer alloc.free(line);

    try std.testing.expect(std.mem.find(u8, line, "ghp_") == null);
    try std.testing.expect(std.mem.find(u8, line, "AAAA") == null);
    try std.testing.expect(std.mem.find(u8, line, "BBBB") == null);
    try std.testing.expect(std.mem.find(u8, line, "CCCC") == null);
    try std.testing.expect(std.mem.find(u8, line, "DDDD") == null);
    try std.testing.expect(std.mem.find(u8, line, "redacted") != null);

    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, std.mem.trimEnd(u8, line, "\n"), .{});
    defer parsed.deinit();
    const obj = parsed.value.object;
    try std.testing.expect(obj.get("reason").?.string.len <= run_log_reason_chars);
    try std.testing.expect(std.mem.find(u8, obj.get("match").?.string, "[redacted]") != null);
    try std.testing.expect(std.mem.find(u8, obj.get("decided_by").?.string, "[redacted]") != null);
    try std.testing.expectEqual(@as(usize, 1), obj.get("changed").?.array.items.len);
    try std.testing.expect(std.mem.find(u8, obj.get("changed").?.array.items[0].string, "[redacted]") != null);
}

test "appendRunLog refuses symlink and hardlink run logs and rotation targets" {
    if (comptime @import("builtin").target.os.tag == .windows or @import("builtin").target.os.tag == .wasi) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "home");
    try tmp.dir.writeFile(io, .{ .sub_path = "outside.txt", .data = "keep" });
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home);
    const outside = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "outside.txt");
    defer alloc.free(outside);

    var logs_dir = try trust.openLogsDir(home);
    defer logs_dir.close();

    // Symlink at hooks.jsonl.
    try logs_dir.dir.symLink(io, outside, run_log_name, .{ .is_directory = false });
    try std.testing.expectError(error.DurablePathUnsafe, appendRunLog(home, "line\n"));
    try logs_dir.dir.deleteFile(io, run_log_name);

    // Hardlink at hooks.jsonl.
    try std.testing.expectEqual(@as(c_int, 0), std.c.linkat(tmp.dir.handle, "outside.txt", logs_dir.dir.handle, run_log_name, 0));
    try std.testing.expectError(error.DurablePathUnsafe, appendRunLog(home, "line\n"));
    try logs_dir.dir.deleteFile(io, run_log_name);

    // World-writable regular hooks.jsonl (0666).
    {
        var writable = try logs_dir.dir.createFile(io, run_log_name, .{ .permissions = .fromMode(0o600) });
        defer writable.close(io);
        try writable.writeStreamingAll(io, "orig\n");
    }
    try logs_dir.dir.setFilePermissions(io, run_log_name, .fromMode(0o666), .{});
    try std.testing.expectError(error.DurablePathUnsafe, appendRunLog(home, "line\n"));
    {
        const log = try logPath(alloc, home);
        defer alloc.free(log);
        const contents = try readRunLog(alloc, log);
        defer alloc.free(contents);
        try std.testing.expectEqualStrings("orig\n", contents);
    }
    try logs_dir.dir.deleteFile(io, run_log_name);

    // Oversized hooks.jsonl with symlinked hooks.jsonl.1.
    const filler = try alloc.alloc(u8, run_log_max_bytes + 1);
    defer alloc.free(filler);
    @memset(filler, 'x');
    {
        var big = try logs_dir.dir.createFile(io, run_log_name, .{ .permissions = .fromMode(0o600) });
        defer big.close(io);
        try big.writeStreamingAll(io, filler);
    }
    try logs_dir.dir.symLink(io, outside, run_log_old_name, .{ .is_directory = false });
    try std.testing.expectError(error.DurablePathUnsafe, appendRunLog(home, "line\n"));
    try logs_dir.dir.deleteFile(io, run_log_old_name);

    // Oversized hooks.jsonl with hardlinked hooks.jsonl.1.
    try std.testing.expectEqual(@as(c_int, 0), std.c.linkat(tmp.dir.handle, "outside.txt", logs_dir.dir.handle, run_log_old_name, 0));
    try std.testing.expectError(error.DurablePathUnsafe, appendRunLog(home, "line\n"));

    const kept = try readRunLog(alloc, outside);
    defer alloc.free(kept);
    try std.testing.expectEqualStrings("keep", kept);
}

test "setWorkspace and refresh clear cached instruction decisions and setEnabled clears current" {
    const alloc = std.testing.allocator;
    var fixture = try Fixture.init(alloc);
    defer fixture.deinit(alloc);
    try writeProfile(alloc, &fixture, "{\"hooks\":{\"Stop\":[{\"hooks\":[{\"type\":\"command\",\"command\":\"exit 0\"}]}]}}");
    try fixture.tmp.dir.createDirPath(io_mod.getIo(), "second");
    const second = try io_mod.dirRealpathAlloc(alloc, fixture.tmp.dir, "second");
    defer alloc.free(second);

    var runtime = try Runtime.init(alloc, .{ .enabled = true, .home = fixture.home, .workspace_root = fixture.workspace });
    defer runtime.deinit();
    runtime.refresh();
    try std.testing.expect(runtime.current != null);
    try runtime.rememberInstructionDecision("s-1", "/Users/example/AGENTS.md", 1, true);
    try std.testing.expectEqual(@as(?bool, true), runtime.instructionDecision("s-1", "/Users/example/AGENTS.md", 1));

    try runtime.setWorkspace(second);
    try std.testing.expect(runtime.current == null);
    try std.testing.expectEqual(@as(?bool, null), runtime.instructionDecision("s-1", "/Users/example/AGENTS.md", 1));

    runtime.refresh();
    try std.testing.expect(runtime.current != null);
    try runtime.rememberInstructionDecision("s-1", "/Users/example/AGENTS.md", 2, false);
    try writeProfile(alloc, &fixture, "{\"hooks\":{\"Stop\":[{\"hooks\":[{\"type\":\"command\",\"command\":\"exit 0 # v2\"}]}]}}");
    runtime.refresh();
    try std.testing.expectEqual(@as(?bool, null), runtime.instructionDecision("s-1", "/Users/example/AGENTS.md", 2));

    try runtime.rememberInstructionDecision("s-1", "/Users/example/AGENTS.md", 3, true);
    runtime.setEnabled(false);
    try std.testing.expect(!runtime.isEnabled());
    try std.testing.expect(runtime.current == null);
    try std.testing.expectEqual(@as(?bool, null), runtime.instructionDecision("s-1", "/Users/example/AGENTS.md", 3));
}

test "in_flight_event clears to null when overlapping runs finish out of order" {
    const alloc = std.testing.allocator;
    var runtime = try Runtime.init(alloc, .{ .enabled = false, .home = null, .workspace_root = "/Users/example/ws" });
    defer runtime.deinit();

    try std.testing.expectEqual(@as(?[]const u8, null), runtime.traceSnapshot().in_flight_event);
    runtime.enterInFlight("PreToolUse");
    runtime.enterInFlight("Notification");
    try std.testing.expectEqualStrings("Notification", runtime.traceSnapshot().in_flight_event.?);
    // First caller exits before second: count stays non-zero until both exit, avoiding stale LIFO restore.
    runtime.leaveInFlight();
    try std.testing.expectEqual(@as(usize, 1), runtime.in_flight_count);
    try std.testing.expect(runtime.traceSnapshot().in_flight_event != null);
    runtime.leaveInFlight();
    try std.testing.expectEqual(@as(usize, 0), runtime.in_flight_count);
    try std.testing.expectEqual(@as(?[]const u8, null), runtime.traceSnapshot().in_flight_event);
}

test "interrupted exit skips SessionEnd in deinit and endSession without leaking" {
    const alloc = std.testing.allocator;
    var fixture = try Fixture.init(alloc);
    defer fixture.deinit(alloc);
    const out = try std.Io.Dir.path.join(alloc, &.{ fixture.workspace, "session_end.txt" });
    defer alloc.free(out);
    try writeSessionEndProfile(alloc, &fixture, out);

    {
        var runtime = try Runtime.init(alloc, .{ .enabled = true, .home = fixture.home, .workspace_root = fixture.workspace });
        runtime.refresh();
        _ = try runtime.beginSession(testSession("s-1", fixture.workspace, false));
        try runtime.setSessionContext("s-1", "ctx");
        try runtime.queueSessionNote("s-1", "note");
        try runtime.rememberInstructionDecision("s-1", "/Users/example/AGENTS.md", 1, true);
        runtime.markInterruptedExit();
        runtime.deinit();
    }

    {
        var runtime = try Runtime.init(alloc, .{ .enabled = true, .home = fixture.home, .workspace_root = fixture.workspace });
        defer runtime.deinit();
        runtime.refresh();
        _ = try runtime.beginSession(testSession("s-2", fixture.workspace, false));
        try runtime.setSessionContext("s-2", "ctx-2");
        try runtime.queueSessionNote("s-2", "note-2");
        try runtime.rememberInstructionDecision("s-2", "/Users/example/AGENTS.md", 1, true);
        runtime.markInterruptedExit();
        runtime.endSession("s-2", "exit", "auto");
        try std.testing.expectEqual(@as(usize, 0), runtime.sessions.items.len);
        try std.testing.expect((try runtime.takeSessionNotes(alloc, "s-2")) == null);
        try std.testing.expectEqual(@as(?bool, null), runtime.instructionDecision("s-2", "/Users/example/AGENTS.md", 1));
    }

    const written = try readSessionEndOutput(alloc, &fixture);
    defer alloc.free(written);
    try std.testing.expectEqualStrings("", written);
}

test "unmarkSession preserves pending notes and evictSession drops them without SessionEnd" {
    const alloc = std.testing.allocator;
    var fixture = try Fixture.init(alloc);
    defer fixture.deinit(alloc);
    const out = try std.Io.Dir.path.join(alloc, &.{ fixture.workspace, "session_end.txt" });
    defer alloc.free(out);
    try writeSessionEndProfile(alloc, &fixture, out);

    var runtime = try Runtime.init(alloc, .{ .enabled = true, .home = fixture.home, .workspace_root = fixture.workspace });
    defer runtime.deinit();
    runtime.refresh();

    try std.testing.expect(try runtime.beginSession(testSession("s-1", fixture.workspace, false)));
    try runtime.setSessionContext("s-1", "ctx");
    try runtime.queueSessionNote("s-1", "after model switch");
    runtime.unmarkSession("s-1");
    try std.testing.expect((try runtime.sessionContext(alloc, "s-1")) == null);
    try std.testing.expect(try runtime.beginSession(testSession("s-1", fixture.workspace, false)));
    const kept = (try runtime.takeSessionNotes(alloc, "s-1")) orelse return error.MissingNotes;
    defer alloc.free(kept);
    try std.testing.expectEqualStrings("after model switch", kept);

    try runtime.queueSessionNote("s-1", "drop me");
    try runtime.rememberInstructionDecision("s-1", "/Users/example/AGENTS.md", 4, true);
    runtime.evictSession("s-1");
    try std.testing.expectEqual(@as(usize, 0), runtime.sessions.items.len);
    try std.testing.expect((try runtime.takeSessionNotes(alloc, "s-1")) == null);
    try std.testing.expectEqual(@as(?bool, null), runtime.instructionDecision("s-1", "/Users/example/AGENTS.md", 4));

    const written = try readSessionEndOutput(alloc, &fixture);
    defer alloc.free(written);
    try std.testing.expectEqualStrings("", written);
}

fn testOlderName(_: []const u8, _: []const u8) bool {
    return true;
}

fn testAllowStands(_: bool, _: bool, _: bool) bool {
    return false;
}

test "copyEvent copies every field including matcher callbacks and depth into an owning arena" {
    const alloc = std.testing.allocator;
    const cwd = try alloc.dupe(u8, "/Users/example/ws");
    defer alloc.free(cwd);
    const project = try alloc.dupe(u8, "/Users/example/ws");
    defer alloc.free(project);
    const mode = try alloc.dupe(u8, "auto");
    defer alloc.free(mode);
    const sid = try alloc.dupe(u8, "sess-1");
    defer alloc.free(sid);
    const csid = try alloc.dupe(u8, "chat-1");
    defer alloc.free(csid);
    const agent = try alloc.dupe(u8, "reviewer");
    defer alloc.free(agent);
    const transcript = try alloc.dupe(u8, "/Users/example/log.jsonl");
    defer alloc.free(transcript);
    const match_val = try alloc.dupe(u8, "mcp_srv_tool");
    defer alloc.free(match_val);
    const alt_match = try alloc.dupe(u8, "mcp__srv__tool");
    defer alloc.free(alt_match);
    const fkey = try alloc.dupe(u8, "tool_input");
    defer alloc.free(fkey);
    const fval = try alloc.dupe(u8, "{\"a\":1}");
    defer alloc.free(fval);

    const fields = [_]hooks.Field{.{ .key = fkey, .value = .{ .json = fval } }};
    const ev: hooks.Event = .{
        .name = .pre_tool_use,
        .scope = .{
            .surface = .acp,
            .session_id = sid,
            .chat_session_id = csid,
            .agent = agent,
            .turn_id = 7,
            .subagent_id = 3,
            .cwd = cwd,
            .project_dir = project,
            .permission_mode = mode,
            .transcript_path = transcript,
        },
        .match_value = match_val,
        .alt_match_value = alt_match,
        .older_name = &testOlderName,
        .allow_stands = &testAllowStands,
        .fields = &fields,
        .updated_input_max_depth = 63,
    };

    var copy_arena = std.heap.ArenaAllocator.init(alloc);
    defer copy_arena.deinit();
    const copied = try copyEvent(copy_arena.allocator(), ev);
    for ([_][]u8{ cwd, project, mode, sid, csid, agent, transcript, match_val, alt_match, fkey, fval }) |buf| @memset(buf, 'x');

    try std.testing.expectEqualStrings("/Users/example/ws", copied.scope.cwd);
    try std.testing.expectEqualStrings("sess-1", copied.scope.session_id.?);
    try std.testing.expectEqualStrings("chat-1", copied.scope.chat_session_id.?);
    try std.testing.expectEqualStrings("reviewer", copied.scope.agent.?);
    try std.testing.expectEqual(@as(?u64, 7), copied.scope.turn_id);
    try std.testing.expectEqual(@as(?u64, 3), copied.scope.subagent_id);
    try std.testing.expectEqualStrings("/Users/example/log.jsonl", copied.scope.transcript_path.?);
    try std.testing.expectEqualStrings("mcp_srv_tool", copied.match_value.?);
    try std.testing.expectEqualStrings("mcp__srv__tool", copied.alt_match_value.?);
    try std.testing.expectEqual(@as(@TypeOf(copied.older_name), &testOlderName), copied.older_name);
    try std.testing.expectEqual(@as(@TypeOf(copied.allow_stands), &testAllowStands), copied.allow_stands);
    try std.testing.expectEqual(@as(usize, 63), copied.updated_input_max_depth);
    try std.testing.expectEqual(@as(usize, 1), copied.fields.len);
    try std.testing.expectEqualStrings("tool_input", copied.fields[0].key);
    try std.testing.expectEqualStrings("{\"a\":1}", copied.fields[0].value.json);
}

test "dispatchWithSnapshot ignores enabled and traceSnapshot tracks changed hooks" {
    const alloc = std.testing.allocator;
    var fixture = try Fixture.init(alloc);
    defer fixture.deinit(alloc);
    try writeProject(alloc, &fixture, "{\"hooks\":{\"PreToolUse\":[{\"matcher\":\"shell\",\"hooks\":[{\"type\":\"command\",\"id\":\"g\",\"command\":\"exit 0\"}]}]}}");
    try trustFolderNow(alloc, &fixture);
    try writeProject(alloc, &fixture, "{\"hooks\":{\"PreToolUse\":[{\"matcher\":\"shell\",\"hooks\":[{\"type\":\"command\",\"id\":\"g\",\"command\":\"exit 0 # edited\"}]}]}}");

    var env = try testEnv(alloc);
    defer env.deinit();
    var runtime = try Runtime.init(alloc, .{ .enabled = true, .home = fixture.home, .workspace_root = fixture.workspace });
    defer runtime.deinit();
    runtime.native.base_env = &env;
    try std.testing.expect(runtime.mayBeEmptySnapshot());
    runtime.refresh();
    try std.testing.expect(!runtime.mayBeEmptySnapshot());

    try std.testing.expectEqual(@as(usize, 1), runtime.traceSnapshot().changed);

    runtime.setEnabled(false);
    try std.testing.expect(runtime.mayBeEmptySnapshot());
    try std.testing.expectEqual(@as(usize, 0), runtime.traceSnapshot().changed);

    var snap = try loader.load(alloc, .{ .home = fixture.home, .workspace_root = fixture.workspace });
    defer snap.deinit(alloc);
    var outcome = (try runtime.dispatchWithSnapshot(alloc, &snap, testEvent(fixture.workspace, &.{}), .all, null)).?;
    defer outcome.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 1), outcome.ran);

    runtime.setEnabled(true);
    const trust_file = try trust.path(alloc, fixture.home);
    defer alloc.free(trust_file);
    try writeFixture(alloc, trust_file, "{not-json");
    runtime.refresh();
    try std.testing.expect(runtime.traceSnapshot().trust_refused);
    try std.testing.expectEqual(@as(usize, 0), runtime.traceSnapshot().changed);
}

test "takeSessionNotes keeps newest notes within max_merged_context_chars, and clearSessionNotes and mayBeEmptySnapshot work" {
    const alloc = std.testing.allocator;
    var fixture = try Fixture.init(alloc);
    defer fixture.deinit(alloc);
    var runtime = try Runtime.init(alloc, .{ .enabled = true, .home = fixture.home, .workspace_root = fixture.workspace });
    defer runtime.deinit();

    try std.testing.expect(runtime.mayBeEmptySnapshot());
    runtime.refresh();
    try std.testing.expect(runtime.mayBeEmptySnapshot());
    try runtime.setWorkspace(fixture.workspace);
    try std.testing.expect(runtime.mayBeEmptySnapshot());
    runtime.refresh();
    try std.testing.expect(runtime.mayBeEmptySnapshot());

    const block = try alloc.alloc(u8, hooks.limits.text_chars);
    defer alloc.free(block);
    @memset(block, 'a');
    const tiny = try alloc.alloc(u8, 2_762);
    defer alloc.free(tiny);
    @memset(tiny, '0');

    // Exact fit: 2_762 + 3 * 10_000 + 3 * 2 separators = 32_768.
    try runtime.queueSessionNote("s", tiny);
    try runtime.queueSessionNote("s", block);
    try runtime.queueSessionNote("other", "keep-me");
    try runtime.queueSessionNote("s", block);
    try runtime.queueSessionNote("s", block);
    const exact = (try runtime.takeSessionNotes(alloc, "s")).?;
    defer alloc.free(exact);
    try std.testing.expectEqual(hooks.limits.max_merged_context_chars, exact.len);
    try std.testing.expect(std.mem.startsWith(u8, exact, "000"));
    try std.testing.expect((try runtime.takeSessionNotes(alloc, "s")) == null);

    // Overflow: 100 + 4 * 10_000 keeps only the newest 3 blocks (30_004 chars) and stops before the 4th.
    const b1 = try alloc.dupe(u8, block);
    defer alloc.free(b1);
    @memset(b1, '1');
    const b2 = try alloc.dupe(u8, block);
    defer alloc.free(b2);
    @memset(b2, '2');
    const b3 = try alloc.dupe(u8, block);
    defer alloc.free(b3);
    @memset(b3, '3');
    const b4 = try alloc.dupe(u8, block);
    defer alloc.free(b4);
    @memset(b4, '4');
    try runtime.queueSessionNote("s", "oldest-short");
    try runtime.queueSessionNote("s", b1);
    try runtime.queueSessionNote("s", b2);
    try runtime.queueSessionNote("s", b3);
    try runtime.queueSessionNote("s", b4);
    const capped = (try runtime.takeSessionNotes(alloc, "s")).?;
    defer alloc.free(capped);
    try std.testing.expectEqual(@as(usize, 3 * hooks.limits.text_chars + 4), capped.len);
    try std.testing.expectEqual(@as(u8, '2'), capped[0]);
    try std.testing.expectEqual(@as(u8, '4'), capped[capped.len - 1]);
    try std.testing.expect(std.mem.find(u8, capped, "oldest-short") == null);
    try std.testing.expect((try runtime.takeSessionNotes(alloc, "s")) == null);

    // Other session's note stayed, and clearSessionNotes removes only its own session.
    runtime.clearSessionNotes("missing");
    try runtime.queueSessionNote("drop", "bye");
    runtime.clearSessionNotes("drop");
    try std.testing.expect((try runtime.takeSessionNotes(alloc, "drop")) == null);
    const other = (try runtime.takeSessionNotes(alloc, "other")).?;
    defer alloc.free(other);
    try std.testing.expectEqualStrings("keep-me", other);
}

test "withCancelledVerdict rewrites end trace verdict only on end lines" {
    var buf: [trace_line_mask_bytes]u8 = undefined;
    try std.testing.expectEqualStrings(
        "end event=Stop hook_id=h exit=143 signal=0 verdict=cancelled ms=5 stdout_bytes=0 stderr_bytes=0",
        withCancelledVerdict(&buf, "end event=Stop hook_id=h exit=143 signal=0 verdict=exit_code ms=5 stdout_bytes=0 stderr_bytes=0"),
    );
    try std.testing.expectEqualStrings(
        "end event=Stop hook_id=h exit=-1 signal=0 verdict=cancelled ms=5",
        withCancelledVerdict(&buf, "end event=Stop hook_id=h exit=-1 signal=0 verdict=cancelled ms=5"),
    );
    try std.testing.expectEqualStrings(
        "other verdict=exit_code",
        withCancelledVerdict(&buf, "other verdict=exit_code"),
    );
}
