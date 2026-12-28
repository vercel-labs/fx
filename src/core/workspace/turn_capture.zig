//! A turn's workspace captures, while `experimental.workspace_capture` is
//! on: the repository holding the session's folder, at the turn's start and
//! end, and each other repository a tool acts in, saved as the session's
//! `workspace_capture` items (D98).
//!
//! A host keeps one `TurnCapture` per session. `begin` runs where the turn
//! starts, beside the prompt's images, then the host saves the user's
//! prompt, then `start` takes the start capture as its own `std.Io` task,
//! beside the turn's first request, and `settle` awaits it before the turn's
//! first tool acts and again as the turn returns; `reach`, `end`, a fresh
//! `begin`, and `deinit` settle first too, so the task never outlives its
//! turn or the session it writes to. `end` runs on the turn's thread before the turn's commit and
//! returns the token that commit uses; a host that commits on that thread
//! may ask `token` instead. A failed commit keeps both the token and the end capture,
//! so a retry of the same turn writes each once; `committed` ends the turn
//! once a commit lands. A capture that fails, times out, or finds no
//! repository still records what happened, and nothing here ever fails the
//! turn.
//!
//! A repository whose worktree root is `/`, the home folder, or an
//! ancestor of it is never captured, so a home folder kept as a dotfiles
//! repository never enters fx's store: a tool that reaches one captures
//! nothing, and a session whose folder lies in one records its start and end
//! as unavailable with reason `private_root`. The trace records each skip
//! (`isPrivateRoot`).
//!
//! In the app, a prompt sent while the previous answer is still drawn
//! arrives after that turn's end capture and before the UI commits it, as a
//! steering message or as an ordinary prompt: either begins a new capture
//! turn, and the session keeps the ended turn's captures for its late
//! commit (`Session.beginCaptureTurnKeeping`). The worker hands
//! each ended turn's token to the UI with its finished prompt
//! (`types.FinishedPrompt.capture_turn`), so every commit uses its own
//! turn's token. The session holds at most one ended turn: when another
//! ends first, the older one's captures are dropped, and its commit, still
//! with its own token, writes none rather than another turn's.
//!
//! A capture waits for no maintenance. Retention's `check` decides whether
//! the profile's captures leave room, within the capture's own deadline;
//! when maintenance is due it starts in the background, one per process
//! (`Maintenance`), and the capture is refused as `budget` at once. Captures
//! stay refused while it runs, and are admitted again once it brings the
//! space under the target. Hosts call `finishMaintenance` as the process
//! ends, which gives it `exit_grace_ms` to finish and then cancels it.
//!
//! The host's cancel flag (`Context.cancel`) ends a capture early, recorded
//! as unavailable with reason `cancelled`. It is set only by a cancel that
//! stops the turn, such as Ctrl+C, an ACP cancel, an `fx ask` interrupt, or
//! a subagent run's cancel, never by a steer or a subagent's report that
//! interrupts the model, so a follow-up sent during a capture leaves it
//! running. Each capture runs as a `std.Io` task that the turn's thread
//! watches; on cancel the task is cancelled, which stops the git run in
//! flight (safe_git ends its process group and passes the cancel on), so the
//! capture ends within a git spawn rather than at its deadline. A capture
//! begun after the cancel is recorded as cancelled without running (unless
//! already skipped as `private_root` or `not_git`), so a cancelled turn's end
//! capture is too.
const std = @import("std");
const experiment_build = @import("../config/experiment_build.zig");
const fmt_rt = @import("../shared/fmt_rt.zig");
const collections = @import("../shared/collections.zig");
const builtin = @import("builtin");
const build_options = @import("build_options");
const io_mod = @import("../shared/io.zig");
const input_loop_guard = @import("../shared/input_loop_guard.zig");
const testing_event = @import("../shared/testing_event.zig");
const testing_threads = @import("../shared/testing_threads.zig");
const debug_trace = @import("../shared/debug_trace.zig");
const capture_store = @import("capture_store.zig");
const capture_retention = @import("capture_retention.zig");
const capture_policy = @import("workspace_capture.zig");
const session_adapter = @import("../session/session_adapter.zig");
const session_sink = @import("../session/session_sink.zig");
const profile_paths = @import("../shared/profile_paths.zig");
const repo_root = @import("repo_root.zig");
const test_controls = @import("turn_capture_test_controls.zig");

const Allocator = std.mem.Allocator;
const Session = session_adapter.Session;

/// Whether this build can capture: it needs processes for git and threads
/// for the indexer, which native stable, the libfx kernel, and WebAssembly
/// builds do not use. Hosts leave the start hook unset and skip the end
/// capture when it is false.
pub const supported = experiment_build.included and !build_options.libfx_kernel and !builtin.single_threaded and switch (builtin.target.os.tag) {
    .wasi, .freestanding => false,
    else => true,
};

/// One budget for a whole capture, every git run included, so a slow
/// repository delays the turn by at most this much. A worktree's first
/// capture, which creates its store or capture index, runs on the store's
/// longer one-time budget instead (`capture_store.zig`).
pub const deadline_ms: i64 = 2000;

/// Bounds background maintenance, measuring included. It runs at most every
/// `capture_retention.measure_interval_ms`, and no turn waits for it.
const maintenance_deadline_ms: i64 = 30_000;

/// How long `finishMaintenance` lets a maintenance running at process end
/// finish before it cancels it.
pub const exit_grace_ms: i64 = 3000;

/// How often a turn waiting for its capture looks at the cancel flag.
const cancel_poll_ms: i64 = 10;

pub const Context = struct {
    session: *Session,
    /// The home the session store uses; captures go under fx's folder in it,
    /// `~/.fx` or `$FX_HOME` (`profile_paths.rootDir`).
    home: []const u8,
    /// The folder the session works in; its repository is captured.
    path: []const u8,
    /// Thread-safe, for the indexer's folder threads; nothing allocated
    /// with it outlives the call.
    alloc: Allocator,
    /// The host's flag for a cancel that stops the turn; once set, a capture
    /// in flight ends and later ones record `cancelled` without running.
    /// Never a flag a steer sets to interrupt the model, such as
    /// `WorkerRuntime.worker_cancel_requested`. Null for a host with none.
    cancel: ?*const std.atomic.Value(bool) = null,
};

/// The context for the session `sink` keeps, or null when its store keeps
/// no workspace captures or the host gives no store home. The sink gives the
/// log the captures go in, so a host never takes the log itself.
pub fn contextFor(
    sink: session_sink.SessionSink,
    home: ?[]const u8,
    path: []const u8,
    alloc: Allocator,
    cancel: ?*const std.atomic.Value(bool),
) ?Context {
    if (comptime !supported) return null;
    const session = sink.captureLog() orelse return null;
    return .{ .session = session, .home = home orelse return null, .path = path, .alloc = alloc, .cancel = cancel };
}

/// Where a host's captures go: the session store's home and the folder whose
/// repository is captured. A subagent run borrows its parent's.
pub const Target = struct {
    home: []const u8,
    path: []const u8,

    pub fn context(target: Target, session: *Session, cancel: ?*const std.atomic.Value(bool)) Context {
        return .{ .session = session, .home = target.home, .path = target.path, .alloc = std.heap.c_allocator, .cancel = cancel };
    }
};

/// Repositories beyond the session's own that one turn captures, so a turn
/// that wanders through many repositories delays its tools a bounded time.
const max_reached = 8;

/// Takes, encodes and saves one capture; `record` outside tests. A `skip`
/// reason saves the capture as unavailable for that reason without taking it.
const Recorder = fn (context: Context, turn: Session.CaptureTurn, phase: capture_store.Phase, lock: *std.Io.Mutex, trigger_tool: ?[]const u8, skip: ?capture_policy.Reason) void;

/// A repository a tool reached, by worktree root. Owned,
/// `std.heap.c_allocator`.
const Reached = struct {
    root: []u8,
    /// Its start capture is running; a parallel call that reaches the same
    /// repository waits on `settled` until it is saved.
    saving: bool,
};

/// One session's turn captures. Hosts call `begin` and `start` on the turn's
/// thread, `reach` from any tool call, possibly in parallel, `end` on the
/// turn's thread, and `token` and `committed` from the thread that commits,
/// which in the app is the UI thread for `committed` only. Every field is read and
/// written under `mutex`, and no capture runs while it is held.
pub const TurnCapture = struct {
    mutex: std.Io.Mutex = .init,
    /// Broadcast whenever a reached repository's start capture is saved.
    settled: std.Io.Condition = .init,
    current: ?Session.CaptureTurn = null,
    /// `begin` ran and the turn's own start capture has not.
    start_pending: bool = false,
    /// The task taking the turn's own start capture beside its first
    /// request (`start`), until `settle` awaits it.
    start_task: ?std.Io.Future(void) = null,
    /// The start capture runs; `settle` callers that did not take
    /// `start_task` wait on `settled` until it clears.
    start_running: bool = false,
    /// Whether this turn's end capture is taken, so a retried commit does
    /// not take a second one.
    ended: bool = false,
    /// The worktree root holding the session's folder, found as the turn
    /// began; null outside a repository. Owned, `std.heap.c_allocator`.
    main_root: ?[]u8 = null,
    /// Why the turn's own start and end are recorded as unavailable without
    /// running a capture (`private_root` or `not_git`); null runs normally.
    main_skip: ?capture_policy.Reason = null,
    /// Other worktree roots the turn's tools reached, each with a start
    /// capture taken before the first action that reached it (D98).
    reached: std.ArrayList(Reached) = .empty,
    /// Bumped whenever the turn's repositories are forgotten, so a reach
    /// that finishes after its turn ended never marks a later turn's entry.
    generation: u64 = 0,
    /// The capture seam for tests; null takes real captures. A default of
    /// `&record` would compile captures into builds that cannot take them.
    recorder: ?*const Recorder = null,

    /// Begins the turn's captures: takes the session's capture token. A
    /// steering message inside a turn still running (`fresh` false) adds
    /// nothing. A prompt that arrives once the current turn's end capture
    /// is taken, but before its commit, begins a new turn whether it is
    /// steering or fresh, as the app delivers a prompt sent while the answer
    /// is still drawn: the session keeps the ended turn's captures for its
    /// commit, which carries its own token from `end`, and drops an ended
    /// turn it kept before (`Session.beginCaptureTurnKeeping`). A fresh
    /// prompt after a turn that never took its end capture, one abandoned,
    /// drops that turn's captures. `token` never lends an ended turn's
    /// token to the next turn. The host saves the user's prompt after this
    /// and before `start`, so a kill during the start capture keeps the
    /// prompt.
    pub fn begin(self: *TurnCapture, context: Context, fresh: bool) void {
        if (comptime !supported) return;
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        if (!fresh and self.current != null and !self.ended) {
            self.mutex.unlock(io);
            return;
        }
        self.mutex.unlock(io);
        // A start capture still running belongs to a turn that never settled
        // it, such as one that ended before any tool or end capture.
        self.settle();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        const ended_turn = if (self.ended) self.current else null;
        self.forgetLocked();
        // The session keeps the ended turn's captures for its commit.
        self.current = context.session.beginCaptureTurnKeeping(ended_turn);
        self.ended = false;
        self.start_pending = true;
    }

    /// Starts the start capture of the turn `begin` began, once, as a
    /// `std.Io` task, and returns: the capture runs beside the turn's first
    /// request, and `settle` awaits it before the turn's first tool acts,
    /// before `reach` and `end`, and before the next turn. When no task can
    /// start, the capture runs here.
    pub fn start(self: *TurnCapture, context: Context, lock: *std.Io.Mutex) void {
        if (comptime !supported) return;
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        const turn = self.current orelse {
            self.mutex.unlock(io);
            return;
        };
        const pending = self.start_pending;
        self.start_pending = false;
        self.mutex.unlock(io);
        if (!pending) return;
        const main = inspectMainRoot(context.path, &.{ io_mod.getenv("HOME"), context.home });
        self.mutex.lockUncancelable(io);
        if (self.current == turn and self.main_root == null and self.main_skip == null) {
            self.main_root = main.root;
            self.main_skip = main.skip;
        } else if (main.root) |value| std.heap.c_allocator.free(value);
        self.mutex.unlock(io);
        if (main.skip == .private_root) debug_trace.logf("workspace", "event=workspace_capture_private session={s} reason=private_root", .{context.session.id()});
        const skip = main.skip;
        const job = StartJob.init(self, context, turn, lock, skip) orelse {
            traceStartInPlace(context, "OutOfMemory");
            return self.capture(context, turn, .start, lock, null, skip);
        };
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        self.start_task = io.concurrent(StartJob.run, .{job}) catch |err| {
            self.mutex.unlock(io);
            traceStartInPlace(context, @errorName(err));
            job.run();
            self.mutex.lockUncancelable(io);
            return;
        };
        self.start_running = true;
    }

    /// Waits until the turn's start capture is saved, when `start` left it
    /// running. Safe from any thread, and from several at once, such as tool
    /// calls running in parallel: one awaits the task and the others wait.
    pub fn settle(self: *TurnCapture) void {
        if (comptime !supported) return;
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (self.start_task) |task| {
            var running = task;
            self.start_task = null;
            self.mutex.unlock(io);
            running.await(io);
            self.mutex.lockUncancelable(io);
            self.start_running = false;
            self.settled.broadcast(io);
            return;
        }
        while (self.start_running) self.settled.waitUncancelable(io, &self.mutex);
    }

    /// A tool is about to act in `dir`: the first action of the turn in a
    /// repository other than the session's takes that repository's start
    /// capture first. `dir` is a command's working folder or the folder of
    /// a file a mutation writes; it may not exist yet. A parallel call that
    /// reaches the same repository waits until that capture is saved; calls
    /// that reach different repositories capture at once. A repository at
    /// the filesystem root, at the home folder, or above it is never
    /// captured (`isPrivateRoot`). The trace names every skip but the
    /// session's own repository and one already captured.
    pub fn reach(self: *TurnCapture, context: Context, dir: []const u8, tool: []const u8, lock: *std.Io.Mutex) void {
        if (comptime !supported) return;
        const io = io_mod.getIo();
        // The session's own start capture comes before any other
        // repository's.
        self.settle();
        const root = worktreeRoot(dir) orelse {
            traceReachSkipped(context, tool, "no_repository");
            return;
        };
        defer std.heap.c_allocator.free(root);
        const private = isPrivateRoot(root, &.{ io_mod.getenv("HOME"), context.home });
        self.mutex.lockUncancelable(io);
        const Claim = struct { turn: Session.CaptureTurn, generation: u64 };
        var skipped: ?[]const u8 = null;
        const claim: ?Claim = while (true) {
            const turn = self.current orelse {
                skipped = "no_turn";
                break null;
            };
            if (self.ended) {
                skipped = "turn_ended";
                break null;
            }
            if (self.main_root) |main| if (std.mem.eql(u8, main, root)) break null;
            if (self.findLocked(root)) |known| {
                if (!known.saving) break null;
                self.settled.waitUncancelable(io, &self.mutex);
                continue;
            }
            if (private) {
                skipped = "private_root";
                break null;
            }
            if (self.reached.items.len >= max_reached) {
                skipped = "limit";
                break null;
            }
            const owned = std.heap.c_allocator.dupe(u8, root) catch break null;
            self.reached.append(std.heap.c_allocator, .{ .root = owned, .saving = true }) catch {
                std.heap.c_allocator.free(owned);
                break null;
            };
            break .{ .turn = turn, .generation = self.generation };
        };
        self.mutex.unlock(io);
        if (skipped) |reason| traceReachSkipped(context, tool, reason);
        const claimed = claim orelse return;
        var reached_context = context;
        reached_context.path = root;
        self.capture(reached_context, claimed.turn, .start, lock, tool, null);
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (self.generation == claimed.generation) {
            if (self.findLocked(root)) |known| known.saving = false;
        }
        self.settled.broadcast(io);
    }

    /// Saves the end capture once per turn, held for the commit that uses
    /// the token, and returns that token: null when no turn began. Runs on
    /// the turn's thread: in the app, as the turn finishes and before its
    /// finished prompt reaches the UI, which carries the token so the UI's
    /// commit writes only this turn's captures. A retried commit's second
    /// call returns the same token without a second capture.
    pub fn end(self: *TurnCapture, context: Context, lock: *std.Io.Mutex) ?Session.CaptureTurn {
        if (comptime !supported) return null;
        const io = io_mod.getIo();
        // The start capture comes before the end.
        self.settle();
        self.mutex.lockUncancelable(io);
        const turn = self.current orelse {
            self.mutex.unlock(io);
            return null;
        };
        if (self.ended) {
            self.mutex.unlock(io);
            return turn;
        }
        // A reached repository's start capture comes before its end.
        while (self.anySavingLocked()) self.settled.waitUncancelable(io, &self.mutex);
        self.ended = true;
        const skip = self.main_skip;
        var roots: std.ArrayList([]u8) = .empty;
        defer {
            for (roots.items) |root| std.heap.c_allocator.free(root);
            roots.deinit(std.heap.c_allocator);
        }
        for (self.reached.items) |known| {
            const copy = std.heap.c_allocator.dupe(u8, known.root) catch continue;
            roots.append(std.heap.c_allocator, copy) catch std.heap.c_allocator.free(copy);
        }
        self.mutex.unlock(io);
        debug_trace.logf("workspace", "event=workspace_capture_end session={s} reached={d} thread={d}", .{ context.session.id(), roots.items.len, std.Thread.getCurrentId() });
        // The end follows the start: a skipped workspace stays uncaptured.
        self.capture(context, turn, .end, lock, null, skip);
        for (roots.items) |root| {
            var reached_context = context;
            reached_context.path = root;
            self.capture(reached_context, turn, .end, lock, null, null);
        }
        return turn;
    }

    /// The token of the current turn once its end capture is taken, for a
    /// host that commits on the turn's own thread right after `end`. Null
    /// when no turn began or it has not ended. The app's UI never asks: a
    /// turn there may commit after the next has begun, so it uses the token
    /// `end` returned, which rides on its finished prompt (D98).
    pub fn token(self: *TurnCapture) ?Session.CaptureTurn {
        if (comptime !supported) return null;
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        return if (self.ended) self.current else null;
    }

    /// The commit that used `used` landed: its captures are written. A
    /// commit that used no token, or the token of a turn no longer
    /// current, such as an ended turn a steering message replaced, changes
    /// nothing here.
    pub fn committed(self: *TurnCapture, used: ?Session.CaptureTurn) void {
        if (comptime !supported) return;
        const turn = used orelse return;
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (self.current != turn) return;
        self.current = null;
        self.ended = false;
        self.start_pending = false;
        self.forgetLocked();
    }

    /// Frees what the turn's repositories hold. The owner calls it once no
    /// thread uses the captures.
    pub fn deinit(self: *TurnCapture) void {
        if (comptime !supported) {
            self.* = .{};
            return;
        }
        self.settle();
        self.forgetLocked();
        self.reached.deinit(std.heap.c_allocator);
        self.* = .{};
    }

    fn capture(self: *const TurnCapture, context: Context, turn: Session.CaptureTurn, phase: capture_store.Phase, lock: *std.Io.Mutex, trigger_tool: ?[]const u8, skip: ?capture_policy.Reason) void {
        if (comptime !supported) return;
        (self.recorder orelse &record)(context, turn, phase, lock, trigger_tool, skip);
    }

    fn findLocked(self: *TurnCapture, root: []const u8) ?*Reached {
        for (self.reached.items) |*known| if (std.mem.eql(u8, known.root, root)) return known;
        return null;
    }

    fn anySavingLocked(self: *const TurnCapture) bool {
        for (self.reached.items) |known| if (known.saving) return true;
        return false;
    }

    fn forgetLocked(self: *TurnCapture) void {
        if (self.main_root) |root| std.heap.c_allocator.free(root);
        self.main_root = null;
        self.main_skip = null;
        for (self.reached.items) |known| std.heap.c_allocator.free(known.root);
        self.reached.clearRetainingCapacity();
        self.generation +%= 1;
        // A reach waiting on a forgotten repository looks again and finds
        // its turn over.
        self.settled.broadcast(io_mod.getIo());
    }
};

/// A turn's own start capture as its task (`TurnCapture.start`). It owns
/// copies of the context's paths, since the host's strings may change once
/// `start` returns; the session, lock and cancel flag outlive it because
/// every way past the turn settles it first.
const StartJob = struct {
    turn_capture: *const TurnCapture,
    context: Context,
    turn: Session.CaptureTurn,
    lock: *std.Io.Mutex,
    skip: ?capture_policy.Reason,

    /// Null when the paths cannot be copied; the caller captures in place.
    fn init(turn_capture: *const TurnCapture, context: Context, turn: Session.CaptureTurn, lock: *std.Io.Mutex, skip: ?capture_policy.Reason) ?StartJob {
        const home = std.heap.c_allocator.dupe(u8, context.home) catch return null;
        const path = std.heap.c_allocator.dupe(u8, context.path) catch {
            std.heap.c_allocator.free(home);
            return null;
        };
        var owned = context;
        owned.home = home;
        owned.path = path;
        return .{ .turn_capture = turn_capture, .context = owned, .turn = turn, .lock = lock, .skip = skip };
    }

    fn run(job: StartJob) void {
        defer std.heap.c_allocator.free(job.context.home);
        defer std.heap.c_allocator.free(job.context.path);
        test_controls.holdStartCapture();
        job.turn_capture.capture(job.context, job.turn, .start, job.lock, null, job.skip);
    }
};

/// The start capture runs on the turn's own thread, before the first
/// request, because no task could take it.
fn traceStartInPlace(context: Context, reason: []const u8) void {
    debug_trace.logf("workspace", "event=workspace_capture_start_in_place session={s} reason={s}", .{ context.session.id(), reason });
}

fn traceReachSkipped(context: Context, tool: []const u8, reason: []const u8) void {
    debug_trace.logf("workspace", "event=workspace_capture_reach_skipped session={s} tool={s} reason={s}", .{ context.session.id(), tool, reason });
}

/// Whether a repository at `root` is never captured, the session's own or
/// one a tool reaches, by the store's own rule (`capture_store.isPrivateRoot`).
/// Out of memory counts as private, so the capture is skipped.
fn isPrivateRoot(root: []const u8, homes: []const ?[]const u8) bool {
    var arena_state = std.heap.ArenaAllocator.init(std.heap.c_allocator);
    defer arena_state.deinit();
    return capture_store.isPrivateRoot(arena_state.allocator(), root, homes) catch true;
}

/// The session ids whose captures one fork copies, source first.
const ForkPair = struct { from: []const u8, to: []const u8 };

const ForkPlan = struct { profile_root: []const u8, pairs: []const ForkPair };

/// Which captures a fork copies, read from the fork's state on the caller's
/// thread, owned by `arena`; null, traced, when it cannot be read.
fn forkPlan(arena: Allocator, home: []const u8, source_id: []const u8, fork: *Session, copies: []const Session.ChildCopy) ?ForkPlan {
    const built = buildForkPlan(arena, home, source_id, fork, copies) catch |err| {
        debug_trace.logf("workspace", "event=workspace_capture_fork_refs_failed from={s} to={s} err={s}", .{ source_id, fork.id(), @errorName(err) });
        return null;
    };
    return built;
}

fn buildForkPlan(arena: Allocator, home: []const u8, source_id: []const u8, fork: *Session, copies: []const Session.ChildCopy) !ForkPlan {
    const profile_root = try profile_paths.rootDir(arena, home);
    var pairs: std.ArrayList(ForkPair) = .empty;
    try pairs.append(arena, .{ .from = try arena.dupe(u8, source_id), .to = try arena.dupe(u8, fork.id()) });
    if (copies.len > 0) {
        const forked = try fork.children(arena);
        for (copies) |copy| {
            for (forked) |child| if (std.mem.eql(u8, child.work_id, copy.work_id)) {
                try pairs.append(arena, .{ .from = try arena.dupe(u8, copy.id), .to = child.id });
                break;
            };
        }
    }
    return .{ .profile_root = profile_root, .pairs = pairs.items };
}

/// Gives a fork the source's workspace captures, so retention keeps them
/// while the fork's log refers to them (D98): the source session's under the
/// fork's id, and each copied subagent's under its copy's id. A failure is
/// traced and the fork stands without those captures. Runs as a `std.Io`
/// task, so a fork never waits on git or on a store lock another fx holds: each copy
/// may take up to `deadline_ms`. The owner keeps it until `done`, then
/// calls `finish`, or, at its own teardown, `leave`, which never waits for
/// the copy running. Only the plan is read on the caller's thread; the task
/// touches no session, so it can outlive its owner.
pub const ForkCopy = struct {
    arena: std.heap.ArenaAllocator,
    plan: ForkPlan,
    cancel: std.atomic.Value(bool) = .init(false),
    finished: std.atomic.Value(bool) = .init(false),
    test_done: if (builtin.is_test) std.Io.Event else void = if (builtin.is_test) .unset else {},
    future: std.Io.Future(void) = undefined,
    /// The next copy in `left_copies`, while this one is there.
    left_next: ?*ForkCopy = null,

    /// Tests only: holds each copy's task until it is set (`TestHold`).
    /// Atomic, since a copy's task reads it while its test sets it.
    var test_hold: std.atomic.Value(?*std.Io.Event) = .init(null);

    /// Tests only: a copy with nothing to copy, started as `start` starts one.
    pub fn startEmptyForTest() !*ForkCopy {
        if (comptime !builtin.is_test) @compileError("startEmptyForTest is for tests");
        const task = try std.heap.c_allocator.create(ForkCopy);
        task.* = .{ .arena = .init(std.heap.c_allocator), .plan = .{ .profile_root = "", .pairs = &.{} } };
        task.future = io_mod.getIo().concurrent(run, .{task}) catch |err| {
            task.arena.deinit();
            std.heap.c_allocator.destroy(task);
            return err;
        };
        return task;
    }

    /// Starts the copy for a fork just made; null, traced, when it cannot
    /// start. Owned by the caller until `finish`.
    pub fn start(home: []const u8, source_id: []const u8, fork: *Session, copies: []const Session.ChildCopy) ?*ForkCopy {
        if (comptime !supported) return null;
        freeLeftCopiesDone();
        const task = std.heap.c_allocator.create(ForkCopy) catch |err| {
            debug_trace.logf("workspace", "event=workspace_capture_fork_refs_failed from={s} to={s} err={s}", .{ source_id, fork.id(), @errorName(err) });
            return null;
        };
        task.* = .{ .arena = .init(std.heap.c_allocator), .plan = undefined };
        task.plan = forkPlan(task.arena.allocator(), home, source_id, fork, copies) orelse {
            task.arena.deinit();
            std.heap.c_allocator.destroy(task);
            return null;
        };
        task.future = io_mod.getIo().concurrent(run, .{task}) catch |err| {
            debug_trace.logf("workspace", "event=workspace_capture_fork_refs_failed from={s} to={s} err={s}", .{ source_id, fork.id(), @errorName(err) });
            task.arena.deinit();
            std.heap.c_allocator.destroy(task);
            return null;
        };
        return task;
    }

    fn run(self: *ForkCopy) void {
        defer {
            self.finished.store(true, .release);
            if (comptime builtin.is_test) self.test_done.set(io_mod.getIo());
        }
        if (builtin.is_test) if (test_hold.load(.acquire)) |hold| hold.waitUncancelable(io_mod.getIo());
        for (self.plan.pairs) |pair| {
            if (self.cancel.load(.acquire)) {
                debug_trace.logf("workspace", "event=workspace_capture_fork_refs_failed from={s} to={s} err=Canceled", .{ pair.from, pair.to });
                continue;
            }
            var scratch = std.heap.ArenaAllocator.init(std.heap.c_allocator);
            defer scratch.deinit();
            copyRefs(scratch.allocator(), self.plan.profile_root, pair.from, pair.to);
        }
    }

    /// Whether every copy has run, so `finish` returns at once.
    pub fn done(self: *const ForkCopy) bool {
        if (comptime !supported) return true;
        return self.finished.load(.acquire);
    }

    /// Skips the copies not begun, waits for the one running, and frees
    /// the task.
    pub fn finish(self: *ForkCopy) void {
        if (comptime !supported) return;
        self.cancel.store(true, .release);
        // A copy that has run returns at once, so on the input loop, where
        // the next fork frees it, this is a finished wait.
        const finished_wait = input_loop_guard.beginFinishedWait(self.finished.load(.acquire));
        self.future.await(io_mod.getIo());
        finished_wait.end();
        self.arena.deinit();
        std.heap.c_allocator.destroy(self);
    }

    /// The owner's teardown, which can run on the input loop, such as an
    /// agent's close: skips the copies not begun, and frees the task at once
    /// when it has run. A task still running joins `left_copies` instead of
    /// being waited for (RULES.md H3): the next fork's start frees it once
    /// it has run, and the process's end awaits it (`finishLeftForkCopies`).
    pub fn leave(self: *ForkCopy) void {
        if (comptime !supported) return;
        self.cancel.store(true, .release);
        if (self.done()) return self.finish();
        const io = io_mod.getIo();
        left_copies.mutex.lockUncancelable(io);
        defer left_copies.mutex.unlock(io);
        self.left_next = left_copies.first;
        left_copies.first = self;
    }
};

/// The fork copies whose owner went while they ran (`ForkCopy.leave`), owned
/// here until each is awaited.
var left_copies: struct {
    mutex: std.Io.Mutex = .init,
    first: ?*ForkCopy = null,
} = .{};

/// Frees each left copy that has run. Its await returns at once, so on the
/// input loop, where a fork starts, it is a finished wait (`ForkCopy.finish`).
fn freeLeftCopiesDone() void {
    const io = io_mod.getIo();
    var done: ?*ForkCopy = null;
    left_copies.mutex.lockUncancelable(io);
    var link = &left_copies.first;
    while (link.*) |copy| {
        if (copy.done()) {
            link.* = copy.left_next;
            copy.left_next = done;
            done = copy;
        } else link = &copy.left_next;
    }
    left_copies.mutex.unlock(io);
    while (done) |copy| {
        done = copy.left_next;
        copy.finish();
    }
}

/// Tests only: holds every fork copy's task until `release`, and lets it go at
/// the first wait the input loop guard reports, or after `bound_ms`, so a
/// teardown that waits for a held copy fails its test instead of hanging.
/// Its watcher points at the hold, so a test defers `release` right after
/// `begin`; a later `begin` fails while an earlier hold was never released.
pub const TestHold = struct {
    const bound_ms: i64 = 10_000;

    event: std.Io.Event = .unset,
    stop: std.atomic.Value(bool) = .init(false),
    reports: u32 = 0,
    watcher: ?std.Io.Future(void) = null,

    pub fn begin(self: *TestHold) !void {
        if (ForkCopy.test_hold.load(.acquire) != null) return error.TestHoldStillHeld;
        self.reports = input_loop_guard.reportCountForTest();
        ForkCopy.test_hold.store(&self.event, .release);
        errdefer ForkCopy.test_hold.store(null, .release);
        self.watcher = try io_mod.getIo().concurrent(watch, .{self});
    }

    fn watch(self: *TestHold) void {
        const until_ms = io_mod.awakeMilliTimestamp() + bound_ms;
        while (!self.stop.load(.acquire) and input_loop_guard.reportCountForTest() == self.reports and io_mod.awakeMilliTimestamp() < until_ms) std.atomic.spinLoopHint();
        self.event.set(io_mod.getIo());
    }

    /// Lets every held copy go. Call it off the input loop; a second call,
    /// or a call on a hold whose `begin` failed, does nothing.
    pub fn release(self: *TestHold) void {
        self.stop.store(true, .release);
        if (self.watcher) |*watcher| watcher.await(io_mod.getIo());
        self.watcher = null;
        _ = ForkCopy.test_hold.cmpxchgStrong(&self.event, null, .release, .monotonic);
    }
};

/// Tests only: how many fork copies wait in `left_copies`.
pub fn leftForkCopiesForTest() usize {
    if (comptime !builtin.is_test) @compileError("leftForkCopiesForTest is for tests");
    const io = io_mod.getIo();
    left_copies.mutex.lockUncancelable(io);
    defer left_copies.mutex.unlock(io);
    var count: usize = 0;
    var link = left_copies.first;
    while (link) |copy| : (link = copy.left_next) count += 1;
    return count;
}

/// The process's end, off the input loop: awaits each fork copy its owner
/// left, which ends within its own `deadline_ms`, and frees it.
pub fn finishLeftForkCopies() void {
    if (comptime !supported) return;
    const io = io_mod.getIo();
    left_copies.mutex.lockUncancelable(io);
    var left = left_copies.first;
    left_copies.first = null;
    left_copies.mutex.unlock(io);
    while (left) |copy| {
        left = copy.left_next;
        copy.finish();
    }
}

fn copyRefs(arena: Allocator, profile_root: []const u8, from: []const u8, to: []const u8) void {
    const copied = capture_store.copySessionRefs(arena, .{
        .profile_root = profile_root,
        .from_session_id = from,
        .to_session_id = to,
        .deadline = .fromNow(io_mod.getIo(), .{ .clock = .awake, .raw = .fromMilliseconds(deadline_ms) }),
    }) catch |err| {
        debug_trace.logf("workspace", "event=workspace_capture_fork_refs_failed from={s} to={s} err={s}", .{ from, to, @errorName(err) });
        return;
    };
    debug_trace.logf("workspace", "event=workspace_capture_fork_refs from={s} to={s} copied={d} existing={d} conflicting={d} failed_refs={d} failed_stores={d}", .{ from, to, copied.copied, copied.existing, copied.conflicting, copied.failed_refs, copied.failed_stores });
}

/// Captures, encodes and saves one phase. The capture runs without `lock`,
/// the host's session write lock, which only the save takes. One deadline
/// bounds the space check and the capture.
fn record(context: Context, turn: Session.CaptureTurn, phase: capture_store.Phase, lock: *std.Io.Mutex, trigger_tool: ?[]const u8, skip: ?capture_policy.Reason) void {
    const io = io_mod.getIo();
    var arena_state = std.heap.ArenaAllocator.init(context.alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const id = context.session.id();
    const profile_root = profile_paths.rootDir(arena, context.home) catch |err| {
        debug_trace.logf("workspace", "event=workspace_capture_skipped session={s} phase={s} err={s}", .{ id, @tagName(phase), @errorName(err) });
        return;
    };
    const deadline: std.Io.Clock.Timestamp = .fromNow(io, .{ .clock = .awake, .raw = .fromMilliseconds(deadline_ms) });
    // A skipped capture, a cancelled one, or one over the space budget
    // records why and writes nothing.
    const refused: ?capture_policy.Reason = skip orelse if (cancelRequested(context.cancel)) .cancelled else admitCapture(arena, &process_maintenance, .{
        .home = context.home,
        .profile_root = profile_root,
        .session_id = id,
        .deadline = deadline,
    });
    const outcome: capture_store.Outcome = if (refused) |reason| .{ .status = .unavailable, .reason = reason } else runCapture(arena, context.cancel, .{
        .profile_root = profile_root,
        .path = context.path,
        .session_id = id,
        .phase = phase,
        .unix_seconds = @divFloor(io_mod.milliTimestamp(), std.time.ms_per_s),
        .deadline = deadline,
        .scan_allocator = context.alloc,
    }, &capture_store.capture) catch |err| {
        debug_trace.logf("workspace", "event=workspace_capture_skipped session={s} phase={s} err={s}", .{ id, @tagName(phase), @errorName(err) });
        return;
    };
    debug_trace.logf("workspace", "event=workspace_capture session={s} phase={s} status={s} reason={s} commit={s}", .{
        id, @tagName(phase), @tagName(outcome.status), if (outcome.reason) |reason| @tagName(reason) else "none", outcome.commit orelse "none",
    });
    var triggered = outcome;
    triggered.trigger_tool = trigger_tool;
    const payload = capture_store.encodeRecord(arena, phase, triggered) catch |err| {
        debug_trace.logf("workspace", "event=workspace_capture_unsaved session={s} phase={s} err={s}", .{ id, @tagName(phase), @errorName(err) });
        return;
    };
    lock.lockUncancelable(io);
    defer lock.unlock(io);
    _ = context.session.saveWorkspaceCapture(turn, payload, switch (phase) {
        .start => .start,
        .end => .end,
    }) catch |err| {
        debug_trace.logf("workspace", "event=workspace_capture_unsaved session={s} phase={s} err={s}", .{ id, @tagName(phase), @errorName(err) });
    };
}

fn cancelRequested(cancel: ?*const std.atomic.Value(bool)) bool {
    const flag = cancel orelse return false;
    return flag.load(.acquire);
}

/// Takes one capture (`capture_store.capture` outside tests).
const Capturer = fn (arena: Allocator, request: capture_store.Request) Allocator.Error!capture_store.Outcome;

/// One capture running as a `std.Io` task; `done` is set as it returns.
const CaptureJob = struct {
    arena: Allocator,
    request: capture_store.Request,
    capturer: *const Capturer,
    done: std.Io.Event = .unset,

    fn run(job: *CaptureJob) Allocator.Error!capture_store.Outcome {
        defer job.done.set(io_mod.getIo());
        return job.capturer(job.arena, job.request);
    }
};

/// Takes the capture, ending it early once `cancel` is set. It runs as a
/// `std.Io` task while this thread waits, looking at `cancel` every
/// `cancel_poll_ms`; on cancel, the task is cancelled and awaited. The git
/// run in flight then stops at once (safe_git ends its process group and
/// passes the cancel on to the capture's next step), and the capture ends;
/// one that wrote no commit is recorded as unavailable with reason
/// `cancelled`. A cancel that reaches the capture outside a git run stops it
/// at its next one, or at the deadline. A cancel already set runs nothing.
/// `arena` belongs to the task until it returns. Without a cancel flag, or
/// when no task can start, the capture runs on this thread.
fn runCapture(arena: Allocator, cancel: ?*const std.atomic.Value(bool), request_in: capture_store.Request, capturer: *const Capturer) Allocator.Error!capture_store.Outcome {
    const flag = cancel orelse return capturer(arena, request_in);
    // The store also polls the flag inside each git run, so a cancel stops
    // a running git even when the task's own cancel was already spent.
    var request = request_in;
    request.cancel = flag;
    if (flag.load(.acquire)) return .{ .status = .unavailable, .reason = .cancelled };
    const io = io_mod.getIo();
    var job: CaptureJob = .{ .arena = arena, .request = request, .capturer = capturer };
    var future = io.concurrent(CaptureJob.run, .{&job}) catch return capturer(arena, request);
    var cancelled = false;
    while (!job.done.isSet()) {
        if (flag.load(.acquire)) {
            cancelled = true;
            break;
        }
        job.done.waitTimeout(io, .{ .duration = .{ .raw = .fromMilliseconds(cancel_poll_ms), .clock = .awake } }) catch |err| switch (err) {
            error.Timeout => {},
            // This thread's own task was cancelled: end the capture too,
            // and leave the cancel for this thread's next step.
            error.Canceled => {
                io.recancel();
                cancelled = true;
                break;
            },
        };
    }
    var outcome = try (if (cancelled) future.cancel(io) else future.await(io));
    if (cancelled and outcome.commit == null) {
        debug_trace.logf("workspace", "event=workspace_capture_cancelled session={s} phase={s} reason={s}", .{
            request.session_id, @tagName(request.phase), if (outcome.reason) |reason| @tagName(reason) else "none",
        });
        outcome.status = .unavailable;
        outcome.reason = .cancelled;
        outcome.tree = null;
    }
    return outcome;
}

const MainRoot = struct {
    /// Realpath of the unresolved worktree root, owned by `std.heap.c_allocator`.
    root: ?[]u8 = null,
    skip: ?capture_policy.Reason = null,
};

/// Inspects `dir` without running git. Returns `.skip = .not_git` only when
/// `dir` is an openable absolute folder with no `.git` entry along either its
/// unresolved or real path and no bare-repository ancestor; ambiguous or
/// invalid entries leave `.skip = null` so `capture_store` classifies them.
fn inspectMainRoot(dir: []const u8, homes: []const ?[]const u8) MainRoot {
    if (!std.Io.Dir.path.isAbsolute(dir)) return .{};
    const lookup = repo_root.findState(std.heap.c_allocator, dir) catch |err| {
        capture_store.keepCancel(io_mod.getIo(), err);
        return .{};
    };
    switch (lookup) {
        .found => |found| {
            defer std.heap.c_allocator.free(found.git_dir);
            const root = io_mod.realpathAlloc(std.heap.c_allocator, found.root) catch |err| {
                capture_store.keepCancel(io_mod.getIo(), err);
                return .{};
            };
            return .{
                .root = root,
                .skip = if (isPrivateRoot(root, homes)) .private_root else null,
            };
        },
        .invalid => return .{},
        .missing => return .{
            .skip = if (isDefinitelyOutsideGit(dir)) .not_git else null,
        },
    }
}

fn isDefinitelyOutsideGit(dir: []const u8) bool {
    const alloc = std.heap.c_allocator;
    const real = (io_mod.realFolderAlloc(alloc, dir) catch |err| {
        capture_store.keepCancel(io_mod.getIo(), err);
        return false;
    }) orelse return false;
    defer alloc.free(real);
    if (!std.mem.eql(u8, real, dir)) {
        const resolved = repo_root.findState(alloc, real) catch |err| {
            capture_store.keepCancel(io_mod.getIo(), err);
            return false;
        };
        switch (resolved) {
            .missing => {},
            .found => |found| {
                alloc.free(found.git_dir);
                return false;
            },
            .invalid => return false,
        }
    }
    return !hasBareGitAncestor(alloc, real);
}

const EntryKind = enum { missing, file, directory, sym_link, other, assume_present };

fn hasBareGitAncestor(alloc: Allocator, start: []const u8) bool {
    var candidate = start;
    while (true) {
        const head = statEntryKind(alloc, candidate, "HEAD");
        if (head == .assume_present) return true;
        if (head == .file or head == .sym_link) {
            const objects = statEntryKind(alloc, candidate, "objects");
            if (objects == .assume_present or objects == .directory or objects == .sym_link) return true;
            const commondir = statEntryKind(alloc, candidate, "commondir");
            if (commondir == .assume_present or commondir == .file or commondir == .sym_link) return true;
        }
        const parent = std.Io.Dir.path.dirname(candidate) orelse return false;
        if (std.mem.eql(u8, parent, candidate)) return false;
        candidate = parent;
    }
}

fn statEntryKind(alloc: Allocator, dir: []const u8, name: []const u8) EntryKind {
    const path = std.Io.Dir.path.join(alloc, &.{ dir, name }) catch return .assume_present;
    defer alloc.free(path);
    const stat = std.Io.Dir.cwd().statFile(io_mod.getIo(), path, .{ .follow_symlinks = false }) catch |err| {
        capture_store.keepCancel(io_mod.getIo(), err);
        return switch (err) {
            error.FileNotFound, error.NotDir => .missing,
            else => .assume_present,
        };
    };
    return switch (stat.kind) {
        .file => .file,
        .directory => .directory,
        .sym_link => .sym_link,
        else => .other,
    };
}

/// The worktree root holding `dir`, symlinks resolved, by `repo_root.zig`'s
/// rules. Reads names and small metadata files only and never runs git, so
/// a tool's every action can ask. Null outside a repository or for a
/// relative `dir`. Owned, `std.heap.c_allocator`.
fn worktreeRoot(dir: []const u8) ?[]u8 {
    if (!std.Io.Dir.path.isAbsolute(dir)) return null;
    const found = (repo_root.find(std.heap.c_allocator, dir) catch |err| {
        capture_store.keepCancel(io_mod.getIo(), err);
        return null;
    }) orelse return null;
    defer std.heap.c_allocator.free(found.git_dir);
    return io_mod.realpathAlloc(std.heap.c_allocator, found.root) catch |err| {
        capture_store.keepCancel(io_mod.getIo(), err);
        return null;
    };
}

/// What `admitCapture` checks for one capture.
const Admit = struct {
    home: []const u8,
    profile_root: []const u8,
    session_id: []const u8,
    /// The capture's own deadline; the check never waits past it.
    deadline: std.Io.Clock.Timestamp,
};

/// Why the profile's captures leave no room for this one, or null when they
/// do. Never runs maintenance: while `maintenance` runs, every capture is
/// refused without measuring, and when retention's `check` finds
/// maintenance due, it starts `maintenance` and refuses this capture. Any
/// failure here refuses the capture.
fn admitCapture(arena: Allocator, maintenance: *Maintenance, request: Admit) ?capture_policy.Reason {
    const id = request.session_id;
    if (maintenance.running()) {
        debug_trace.logf("workspace", "event=workspace_capture_budget session={s} admit=false refusal=maintenance_running", .{id});
        return .budget;
    }
    const key = capture_store.sessionKey(arena, id) catch return .budget;
    const admission = capture_retention.check(arena, .{
        .profile_root = request.profile_root,
        .current_key = key,
        .sessions = .unknown,
        .now_ms = io_mod.milliTimestamp(),
        .deadline = request.deadline,
        .budget = maintenance.budget,
        .target = maintenance.target,
    }) catch return .budget;
    if (admission.due) {
        const started = maintenance.start(request.home, request.profile_root, key);
        debug_trace.logf("workspace", "event=workspace_capture_maintenance session={s} maintenance={s} refusal={s} used={?d}", .{
            id, @tagName(started), if (admission.refusal) |why| @tagName(why) else "none", admission.used,
        });
    } else if (!admission.admit) {
        debug_trace.logf("workspace", "event=workspace_capture_budget session={s} admit=false refusal={s} used={?d}", .{
            id, if (admission.refusal) |why| @tagName(why) else "none", admission.used,
        });
    }
    if (admission.admit) return null;
    // The record keeps `budget` for everything over the budget; the trace
    // above has the precise refusal.
    return switch (admission.refusal orelse .over_budget) {
        .over_budget, .busy, .maintenance_failed => .budget,
        // A measure that ran out of time goes on in the background.
        .measure_failed => if (admission.due) .timeout else .io_error,
        .git_refused => .git_refused,
    };
}

/// What a request to start maintenance did.
const Started = enum { started, already_running, failed };

/// Retention's maintenance, run off the turn as a `std.Io` task, one at a
/// time (`process_maintenance`). The owner calls `finish` before the
/// process ends.
const Maintenance = struct {
    mutex: std.Io.Mutex = .init,
    task: ?*MaintenanceTask = null,
    /// The budget and target checks and maintenance use; tests lower them.
    budget: u64 = capture_retention.budget_bytes,
    target: u64 = capture_retention.target_bytes,
    /// Runs one maintenance (`capture_retention.admit` outside tests).
    work: *const fn (arena: Allocator, config: capture_retention.Config) Allocator.Error!capture_retention.Admission = &capture_retention.admit,

    /// Whether a maintenance this owner started is still running.
    fn running(self: *Maintenance) bool {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        const task = self.task orelse return false;
        return !task.finished.load(.acquire);
    }

    /// Starts maintenance of `profile_root` unless one is running. A
    /// finished one is reaped first.
    fn start(self: *Maintenance, home: []const u8, profile_root: []const u8, key: []const u8) Started {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (self.task) |task| {
            if (!task.finished.load(.acquire)) return .already_running;
            self.task = null;
            task.reap();
        }
        const task = MaintenanceTask.create(self, home, profile_root, key) catch return .failed;
        task.future = io.concurrent(MaintenanceTask.run, .{task}) catch |err| {
            debug_trace.logf("workspace", "event=workspace_capture_maintenance_failed reason=task err={s}", .{@errorName(err)});
            task.destroy();
            return .failed;
        };
        self.task = task;
        return .started;
    }

    /// Lets a running maintenance finish for up to `grace_ms`, then cancels
    /// it: it stops at its next step, and its git run in flight stops at
    /// once. Returns once it has ended and is freed.
    fn finish(self: *Maintenance, grace_ms: i64) void {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        const task = self.task orelse {
            self.mutex.unlock(io);
            return;
        };
        self.task = null;
        self.mutex.unlock(io);
        const until: std.Io.Clock.Timestamp = .fromNow(io, .{ .clock = .awake, .raw = .fromMilliseconds(grace_ms) });
        while (!task.finished.load(.acquire) and !capture_store.pastDeadline(io, until)) {
            task.done.waitTimeout(io, .{ .deadline = until }) catch |err| switch (err) {
                error.Timeout => {},
                error.Canceled => {
                    io.recancel();
                    break;
                },
            };
        }
        if (!task.finished.load(.acquire)) debug_trace.logf("workspace", "event=workspace_capture_maintenance_cancelled", .{});
        task.cancel.store(true, .release);
        task.future.cancel(io);
        task.destroy();
    }
};

/// The process's one maintenance owner.
var process_maintenance: Maintenance = .{};

/// Ends the process's maintenance, if one runs: it has `exit_grace_ms` to
/// finish, then is cancelled. Hosts call it once their turns have stopped,
/// as the process ends: `fx ask`, the app, and the ACP server.
pub fn finishMaintenance() void {
    if (comptime !supported) return;
    process_maintenance.finish(exit_grace_ms);
}

/// Tests only: the process's maintenance, started with a run that holds until
/// `end`, or until a finish cancels it.
pub const HeldMaintenanceForTest = struct {
    var release: std.atomic.Value(bool) = .init(false);
    var entered: std.atomic.Value(bool) = .init(false);

    /// Starts it for `home` and returns once its run holds.
    pub fn start(home: []const u8) !void {
        if (comptime !builtin.is_test) @compileError("HeldMaintenanceForTest is for tests");
        release.store(false, .release);
        entered.store(false, .release);
        process_maintenance.work = &hold;
        if (process_maintenance.start(home, home, "held") != .started) return error.TestUnexpectedResult;
        var spins: u64 = 0;
        while (!entered.load(.acquire) and running() and spins < 1 << 34) : (spins += 1) std.atomic.spinLoopHint();
        if (!entered.load(.acquire)) return error.TestUnexpectedResult;
    }

    pub fn running() bool {
        return process_maintenance.running();
    }

    /// Lets the run end, and finishes the maintenance off the input loop.
    pub fn end() void {
        release.store(true, .release);
        finishMaintenance();
        process_maintenance.work = &capture_retention.admit;
    }

    fn hold(_: Allocator, config: capture_retention.Config) Allocator.Error!capture_retention.Admission {
        entered.store(true, .release);
        while (!release.load(.acquire) and !config.cancel.?.load(.acquire)) std.atomic.spinLoopHint();
        return .{ .admit = true };
    }
};

/// One maintenance and what it needs, owned by its `Maintenance` until
/// reaped. It opens its own session store, so it touches no host's.
const MaintenanceTask = struct {
    arena: std.heap.ArenaAllocator,
    home: []const u8,
    profile_root: []const u8,
    key: []const u8,
    budget: u64,
    target: u64,
    work: *const fn (arena: Allocator, config: capture_retention.Config) Allocator.Error!capture_retention.Admission,
    cancel: std.atomic.Value(bool) = .init(false),
    finished: std.atomic.Value(bool) = .init(false),
    done: std.Io.Event = .unset,
    future: std.Io.Future(void) = undefined,

    fn create(owner: *const Maintenance, home: []const u8, profile_root: []const u8, key: []const u8) Allocator.Error!*MaintenanceTask {
        const task = try std.heap.c_allocator.create(MaintenanceTask);
        task.* = .{ .arena = .init(std.heap.c_allocator), .home = "", .profile_root = "", .key = "", .budget = owner.budget, .target = owner.target, .work = owner.work };
        errdefer task.destroy();
        const arena = task.arena.allocator();
        task.home = try arena.dupe(u8, home);
        task.profile_root = try arena.dupe(u8, profile_root);
        task.key = try arena.dupe(u8, key);
        return task;
    }

    fn destroy(task: *MaintenanceTask) void {
        task.arena.deinit();
        std.heap.c_allocator.destroy(task);
    }

    /// Frees a task that has finished.
    fn reap(task: *MaintenanceTask) void {
        task.future.await(io_mod.getIo());
        task.destroy();
    }

    fn run(task: *MaintenanceTask) void {
        const io = io_mod.getIo();
        defer {
            task.finished.store(true, .release);
            task.done.set(io);
        }
        const arena = task.arena.allocator();
        var store = session_adapter.Store.open(std.heap.c_allocator, task.home) catch |err| {
            debug_trace.logf("workspace", "event=workspace_capture_maintenance_failed reason=sessions err={s}", .{@errorName(err)});
            return;
        };
        defer store.deinit(std.heap.c_allocator);
        var lookup: SessionLookup = .{ .store = &store, .arena = arena };
        const admission = task.work(arena, .{
            .profile_root = task.profile_root,
            .current_key = task.key,
            .sessions = lookup.view(),
            .now_ms = io_mod.milliTimestamp(),
            .deadline = .fromNow(io, .{ .clock = .awake, .raw = .fromMilliseconds(maintenance_deadline_ms) }),
            .budget = task.budget,
            .target = task.target,
            .cancel = &task.cancel,
        }) catch |err| {
            debug_trace.logf("workspace", "event=workspace_capture_maintenance_failed reason=memory err={s}", .{@errorName(err)});
            return;
        };
        debug_trace.logf("workspace", "event=workspace_capture_maintenance_done admit={} refusal={s} used={?d} maintained={} evicted={d}", .{
            admission.admit, if (admission.refusal) |why| @tagName(why) else "none", admission.used, admission.maintained, admission.evicted.len,
        });
    }
};

/// The profile's sessions by capture key, listed only when maintenance asks.
const SessionLookup = struct {
    store: *session_adapter.Store,
    arena: Allocator,
    ids: collections.StringArrayMap([]const u8) = .empty,
    loaded: bool = false,
    /// Whether this lookup has already listed the catalog a second time for
    /// a key the first listing lacked.
    relisted: bool = false,
    /// The catalog could not be read: every session counts as present and
    /// open, so nothing is evicted.
    unknown: bool = false,

    fn view(self: *SessionLookup) capture_retention.Sessions {
        return .{ .ctx = self, .exists = exists, .busy = busy };
    }

    fn load(self: *SessionLookup) void {
        if (self.loaded) return;
        self.loaded = true;
        const ids = self.store.sessionIds(self.arena) orelse {
            self.unknown = true;
            return;
        };
        for (ids) |id| {
            const key = capture_store.sessionKey(self.arena, id) catch {
                self.unknown = true;
                return;
            };
            self.ids.put(self.arena, key, id) catch {
                self.unknown = true;
                return;
            };
        }
    }

    /// The session id for `key`. A key the listing lacks is looked up
    /// once more in a fresh listing, since another process may have
    /// made the session after this one listed the catalog.
    fn idFor(self: *SessionLookup, key: []const u8) ?[]const u8 {
        self.load();
        if (self.ids.get(key)) |id| return id;
        if (self.relisted) return null;
        self.relisted = true;
        self.loaded = false;
        self.load();
        return self.ids.get(key);
    }

    fn exists(ctx: *anyopaque, key: []const u8) bool {
        const self: *SessionLookup = @ptrCast(@alignCast(ctx));
        return self.unknown or self.idFor(key) != null;
    }

    fn busy(ctx: *anyopaque, key: []const u8) bool {
        const self: *SessionLookup = @ptrCast(@alignCast(ctx));
        const id = self.idFor(key) orelse return self.unknown;
        if (self.unknown) return true;
        return self.store.sessionBusy(id);
    }
};

/// A session in a temporary home, and repositories beside it, for the
/// tests below.
const TestSession = struct {
    tmp: std.testing.TmpDir,
    home: []u8,
    store: session_adapter.Store,
    session: *Session,
    model: [1]u8 = "m".*,

    fn init(t: *TestSession) !void {
        t.tmp = std.testing.tmpDir(.{ .iterate = true });
        errdefer t.tmp.cleanup();
        t.home = try io_mod.dirRealpathAlloc(std.testing.allocator, t.tmp.dir, ".");
        errdefer std.testing.allocator.free(t.home);
        t.store = try session_adapter.Store.open(std.testing.allocator, t.home);
        errdefer t.store.deinit(std.testing.allocator);
        t.model = "m".*;
        t.session = try Session.create(std.testing.allocator, &t.store, "/w", .ask, .{
            .preferences = .{ .model = &t.model, .effort = .auto, .fast_mode = false },
            .language = @import("../shared/types.zig").ConversationLanguage.default(),
            .permission_state = .{},
        });
    }

    fn deinit(t: *TestSession) void {
        t.session.close();
        t.store.deinit(std.testing.allocator);
        std.testing.allocator.free(t.home);
        t.tmp.cleanup();
    }

    /// Makes `<tmp>/<name>` a repository and returns a folder inside it.
    fn repository(t: *TestSession, name: []const u8) ![]u8 {
        var buf: [256]u8 = undefined;
        try t.tmp.dir.createDirPath(std.testing.io, try fmt_rt.bufPrint(&buf, "repos/{s}/.git", .{name}));
        try t.tmp.dir.createDirPath(std.testing.io, try fmt_rt.bufPrint(&buf, "repos/{s}/src", .{name}));
        return std.Io.Dir.path.join(std.testing.allocator, &.{ t.home, "repos", name, "src" });
    }

    /// A context whose home is not above the repositories, so reaching
    /// them is allowed.
    fn context(t: *TestSession) Context {
        return .{ .session = t.session, .home = "/nonexistent-fx-test-home", .path = t.home, .alloc = std.heap.c_allocator };
    }
};

/// What the fake recorder saw; the tests run one at a time.
const FakeRecorder = struct {
    var starts: std.atomic.Value(usize) = .init(0);
    var ends: std.atomic.Value(usize) = .init(0);
    var active: std.atomic.Value(usize) = .init(0);
    var max_active: std.atomic.Value(usize) = .init(0);
    var saved: std.atomic.Value(bool) = .init(false);
    var skipped: std.atomic.Value(usize) = .init(0);
    var last_skip: std.atomic.Value(u8) = .init(0);
    var started: std.Io.Event = .unset;
    var reached_wait: std.Io.Event = .unset;
    /// Each start capture waits until this many run at once, or 2 s.
    var wait_for: usize = 1;

    fn reset(concurrent: usize) void {
        starts.store(0, .seq_cst);
        ends.store(0, .seq_cst);
        active.store(0, .seq_cst);
        max_active.store(0, .seq_cst);
        saved.store(false, .seq_cst);
        skipped.store(0, .seq_cst);
        last_skip.store(0, .seq_cst);
        started = .unset;
        reached_wait = .unset;
        wait_for = concurrent;
    }

    fn lastSkip() ?capture_policy.Reason {
        const raw = last_skip.load(.seq_cst);
        if (raw == 0) return null;
        return @fromBackingInt(@intCast(raw - 1));
    }

    fn record(context: Context, turn: Session.CaptureTurn, phase: capture_store.Phase, lock: *std.Io.Mutex, trigger_tool: ?[]const u8, skip: ?capture_policy.Reason) void {
        _ = .{ context, turn, lock, trigger_tool };
        if (skip) |reason| {
            _ = skipped.fetchAdd(1, .seq_cst);
            last_skip.store(@as(u8, @backingInt(reason)) + 1, .seq_cst);
        } else {
            last_skip.store(0, .seq_cst);
        }
        if (phase == .end) {
            _ = ends.fetchAdd(1, .seq_cst);
            return;
        }
        _ = starts.fetchAdd(1, .seq_cst);
        started.set(io_mod.getIo());
        const now = active.fetchAdd(1, .seq_cst) + 1;
        _ = max_active.fetchMax(now, .seq_cst);
        if (wait_for > 1) {
            if (now >= wait_for) {
                reached_wait.set(io_mod.getIo());
            } else {
                _ = testing_event.setWithin(&reached_wait, 2000);
            }
        }
        saved.store(true, .seq_cst);
        _ = active.fetchSub(1, .seq_cst);
    }
};

/// Holds each start capture until a test opens the gate, and numbers the
/// start and end saves, and the settles the tests run, in the order they
/// land.
const GateRecorder = struct {
    var open: std.Io.Event = .unset;
    var started: std.Io.Event = .unset;
    /// Set just before the call under test, which must settle first.
    var calling: std.Io.Event = .unset;
    var order = std.atomic.Value(u32).init(0);
    var start_at = std.atomic.Value(u32).init(0);
    var end_at = std.atomic.Value(u32).init(0);

    fn reset() void {
        open = .unset;
        started = .unset;
        calling = .unset;
        order.store(0, .seq_cst);
        start_at.store(0, .seq_cst);
        end_at.store(0, .seq_cst);
    }

    fn record(context: Context, turn: Session.CaptureTurn, phase: capture_store.Phase, lock: *std.Io.Mutex, trigger_tool: ?[]const u8, skip: ?capture_policy.Reason) void {
        _ = .{ context, turn, lock, trigger_tool, skip };
        if (phase == .end) {
            end_at.store(next(), .seq_cst);
            return;
        }
        started.set(std.testing.io);
        open.waitUncancelable(std.testing.io);
        start_at.store(next(), .seq_cst);
    }

    fn next() u32 {
        return order.fetchAdd(1, .seq_cst) + 1;
    }

    fn waitStarted() void {
        started.waitUncancelable(std.testing.io);
    }

    /// Opens the gate; a test defers it so a failure never leaves the
    /// start capture's task waiting.
    fn release() void {
        open.set(std.testing.io);
    }
};

/// Three tool calls in parallel, each settling before it acts.
const Settlers = struct {
    var entering = std.atomic.Value(usize).init(0);
    var all_entering: std.Io.Event = .unset;
    var returned_at: [3]std.atomic.Value(u32) = @splat(.init(0));

    fn reset() void {
        entering.store(0, .seq_cst);
        all_entering = .unset;
        for (&returned_at) |*at| at.store(0, .seq_cst);
    }

    fn run(captures: *TurnCapture, index: usize) void {
        if (entering.fetchAdd(1, .seq_cst) + 1 == returned_at.len) all_entering.set(std.testing.io);
        captures.settle();
        returned_at[index].store(GateRecorder.next(), .seq_cst);
    }
};

fn endIn(captures: *TurnCapture, context: Context, lock: *std.Io.Mutex) void {
    GateRecorder.calling.set(std.testing.io);
    _ = captures.end(context, lock);
}

/// Opens the gate once the held capture began and the call under test is
/// about to run.
fn releaseOnceCalling() void {
    GateRecorder.waitStarted();
    GateRecorder.calling.waitUncancelable(std.testing.io);
    GateRecorder.release();
}

/// Runs the turn's start capture beside three settlers; `starter` starts them.
fn startCaptureBesideSettlers(starter: *testing_threads.Starter) !void {
    var t: TestSession = undefined;
    try t.init();
    defer t.deinit();
    GateRecorder.reset();
    Settlers.reset();
    var lock: std.Io.Mutex = .init;
    var captures: TurnCapture = .{ .recorder = &GateRecorder.record };
    defer captures.deinit();
    defer GateRecorder.release();
    const context = t.context();
    captures.begin(context, true);
    // `start` returns while the capture is held, so the first request goes
    // out beside it.
    captures.start(context, &lock);
    GateRecorder.waitStarted();
    try std.testing.expectEqual(@as(u32, 0), GateRecorder.start_at.load(.seq_cst));
    var threads: [Settlers.returned_at.len]std.Thread = undefined;
    // Every settler joins once when this block ends, so a failing step below
    // cannot join one twice.
    {
        var started: usize = 0;
        defer for (threads[0..started]) |thread| thread.join();
        // A settler waits in `settle` until the release, and the release runs
        // after this block, so a failed start must release it before the join.
        errdefer GateRecorder.release();
        for (&threads, 0..) |*thread, index| {
            thread.* = try starter.spawn(Settlers.run, .{ &captures, index });
            started += 1;
        }
        Settlers.all_entering.waitUncancelable(std.testing.io);
        GateRecorder.release();
    }
    // Every settle returned after the start capture was saved.
    const saved = GateRecorder.start_at.load(.seq_cst);
    try std.testing.expect(saved > 0);
    for (&Settlers.returned_at) |*at| try std.testing.expect(at.load(.seq_cst) > saved);
    try std.testing.expect(captures.start_task == null and !captures.start_running);
    // Settling again, as every later tool does, returns at once.
    captures.settle();
}

test "the start capture runs beside the turn, and each tool's settle waits until it is saved" {
    var starter: testing_threads.Starter = .{};
    try startCaptureBesideSettlers(&starter);
}

test "a settler that cannot start still ends the turn's start capture" {
    // Each settler waits in `settle` until the release, so a failed start must
    // release it before the join, or the join never returns.
    for ([_]usize{ 1, 2 }) |fail_at| {
        var starter: testing_threads.Starter = .{ .fail_at = fail_at };
        try std.testing.expectError(error.SystemResources, startCaptureBesideSettlers(&starter));
    }
}

test "the end capture of a turn that ran no tool waits for its start capture" {
    var t: TestSession = undefined;
    try t.init();
    defer t.deinit();
    GateRecorder.reset();
    var lock: std.Io.Mutex = .init;
    var captures: TurnCapture = .{ .recorder = &GateRecorder.record };
    defer captures.deinit();
    defer GateRecorder.release();
    const context = t.context();
    captures.begin(context, true);
    captures.start(context, &lock);
    GateRecorder.waitStarted();
    const ender = try std.Thread.spawn(.{}, endIn, .{ &captures, context, &lock });
    GateRecorder.calling.waitUncancelable(std.testing.io);
    GateRecorder.release();
    ender.join();
    try std.testing.expectEqual(@as(u32, 1), GateRecorder.start_at.load(.seq_cst));
    try std.testing.expectEqual(@as(u32, 2), GateRecorder.end_at.load(.seq_cst));
}

/// Runs the next turn and the host's teardown beside a start capture the turn
/// never settled; `starter` starts the openers.
fn nextTurnWaitsForUnsettledStart(starter: *testing_threads.Starter) !void {
    var t: TestSession = undefined;
    try t.init();
    defer t.deinit();
    var lock: std.Io.Mutex = .init;
    const context = t.context();
    {
        GateRecorder.reset();
        var captures: TurnCapture = .{ .recorder = &GateRecorder.record };
        defer captures.deinit();
        defer GateRecorder.release();
        captures.begin(context, true);
        captures.start(context, &lock);
        const opener = try starter.spawn(releaseOnceCalling, .{});
        defer opener.join();
        // A fresh prompt after a turn that ended without a tool or an end
        // capture: the old start lands before the new turn begins.
        GateRecorder.calling.set(std.testing.io);
        captures.begin(context, true);
        try std.testing.expectEqual(@as(u32, 1), GateRecorder.start_at.load(.seq_cst));
    }
    {
        GateRecorder.reset();
        var captures: TurnCapture = .{ .recorder = &GateRecorder.record };
        defer captures.deinit();
        defer GateRecorder.release();
        captures.begin(context, true);
        captures.start(context, &lock);
        const opener = try starter.spawn(releaseOnceCalling, .{});
        defer opener.join();
        // The host tearing down mid-turn leaves no task behind.
        GateRecorder.calling.set(std.testing.io);
        captures.deinit();
        try std.testing.expectEqual(@as(u32, 1), GateRecorder.start_at.load(.seq_cst));
    }
}

test "the next turn and teardown wait for a start capture a turn never settled" {
    var starter: testing_threads.Starter = .{};
    try nextTurnWaitsForUnsettledStart(&starter);
}

test "a teardown whose opener cannot start still deinits its capture" {
    // The second block's opener never runs, so the block's own deinit settles
    // its capture instead of leaving it to the allocator's leak check.
    var starter: testing_threads.Starter = .{ .fail_at = 1 };
    try std.testing.expectError(error.SystemResources, nextTurnWaitsForUnsettledStart(&starter));
}

/// A start capture that takes `SlowCapture`'s 10 s through `runCapture` and
/// the turn's cancel flag, the way `record` takes a real one.
const CancellableRecorder = struct {
    var began: std.Io.Event = .unset;
    var cancelled = std.atomic.Value(bool).init(false);

    fn reset() void {
        began = .unset;
        cancelled.store(false, .seq_cst);
        SlowCapture.saw_cancel.store(false, .seq_cst);
    }

    fn record(context: Context, turn: Session.CaptureTurn, phase: capture_store.Phase, lock: *std.Io.Mutex, trigger_tool: ?[]const u8, skip: ?capture_policy.Reason) void {
        _ = .{ turn, lock, trigger_tool, skip };
        var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena_state.deinit();
        // An allocation failure leaves `cancelled` false, which fails the test.
        const outcome = runCapture(arena_state.allocator(), context.cancel, .{
            .profile_root = "/p",
            .path = context.path,
            .session_id = "s",
            .phase = phase,
            .unix_seconds = 1,
            .deadline = .fromNow(std.testing.io, .{ .clock = .awake, .raw = .fromMilliseconds(deadline_ms) }),
            .scan_allocator = std.testing.allocator,
        }, &capture) catch return;
        cancelled.store(outcome.status == .unavailable and outcome.reason == .cancelled, .seq_cst);
    }

    fn capture(arena: Allocator, request: capture_store.Request) Allocator.Error!capture_store.Outcome {
        began.set(std.testing.io);
        return SlowCapture.capture(arena, request);
    }
};

test "a cancel ends a start capture still running beside the turn's first request" {
    if (!supported) return error.SkipZigTest;
    var t: TestSession = undefined;
    try t.init();
    defer t.deinit();
    CancellableRecorder.reset();
    var cancel: std.atomic.Value(bool) = .init(false);
    var context = t.context();
    context.cancel = &cancel;
    var lock: std.Io.Mutex = .init;
    var captures: TurnCapture = .{ .recorder = &CancellableRecorder.record };
    defer captures.deinit();
    captures.begin(context, true);
    // `start` returns while the capture runs, then the person cancels the
    // turn; a capture taken in place would still hold `start` here.
    captures.start(context, &lock);
    CancellableRecorder.began.waitUncancelable(std.testing.io);
    cancel.store(true, .seq_cst);
    captures.settle();
    try std.testing.expect(SlowCapture.saw_cancel.load(.seq_cst));
    try std.testing.expect(CancellableRecorder.cancelled.load(.seq_cst));
    try std.testing.expect(captures.start_task == null and !captures.start_running);
}

fn reachIn(captures: *TurnCapture, context: Context, dir: []const u8, lock: *std.Io.Mutex) void {
    captures.reach(context, dir, "write_file", lock);
}

test "the worktree root follows the shared finder and resolves symlinks" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, "repo/.git");
    try tmp.dir.createDirPath(std.testing.io, "repo/src");
    const base = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, ".");
    defer std.testing.allocator.free(base);
    const dir = try std.Io.Dir.path.join(std.testing.allocator, &.{ base, "repo/src/new" });
    defer std.testing.allocator.free(dir);
    const got = worktreeRoot(dir).?;
    defer std.heap.c_allocator.free(got);
    const want = try std.Io.Dir.path.join(std.testing.allocator, &.{ base, "repo" });
    defer std.testing.allocator.free(want);
    try std.testing.expectEqualStrings(want, got);
    try std.testing.expect(worktreeRoot("relative/path") == null);
}

test "a reached repository at the filesystem root, the home folder, or above it is private" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, "users/me/work");
    const base = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, ".");
    defer std.testing.allocator.free(base);
    const home = try std.Io.Dir.path.join(std.testing.allocator, &.{ base, "users/me" });
    defer std.testing.allocator.free(home);
    const users = try std.Io.Dir.path.join(std.testing.allocator, &.{ base, "users" });
    defer std.testing.allocator.free(users);
    const work = try std.Io.Dir.path.join(std.testing.allocator, &.{ base, "users/me/work" });
    defer std.testing.allocator.free(work);
    const sibling = try std.Io.Dir.path.join(std.testing.allocator, &.{ base, "users/meme" });
    defer std.testing.allocator.free(sibling);
    const homes = [_]?[]const u8{ null, home };
    try std.testing.expect(isPrivateRoot("/", &homes));
    try std.testing.expect(isPrivateRoot(home, &homes));
    try std.testing.expect(isPrivateRoot(users, &homes));
    try std.testing.expect(!isPrivateRoot(work, &homes));
    try std.testing.expect(!isPrivateRoot(sibling, &homes));
}

test "reach skips a repository at the home folder and captures one beside it" {
    var t: TestSession = undefined;
    try t.init();
    defer t.deinit();
    FakeRecorder.reset(1);
    var lock: std.Io.Mutex = .init;
    var captures: TurnCapture = .{ .recorder = &FakeRecorder.record };
    defer captures.deinit();
    var context = t.context();
    const home_dir = try t.repository("home");
    defer std.testing.allocator.free(home_dir);
    const other_dir = try t.repository("other");
    defer std.testing.allocator.free(other_dir);
    context.home = std.Io.Dir.path.dirname(home_dir).?;
    captures.begin(context, true);
    captures.reach(context, home_dir, "write_file", &lock);
    try std.testing.expectEqual(@as(usize, 0), FakeRecorder.starts.load(.seq_cst));
    captures.reach(context, other_dir, "write_file", &lock);
    try std.testing.expectEqual(@as(usize, 1), FakeRecorder.starts.load(.seq_cst));
}

test "parallel reaches of different repositories capture at once" {
    var t: TestSession = undefined;
    try t.init();
    defer t.deinit();
    FakeRecorder.reset(2);
    var lock: std.Io.Mutex = .init;
    var captures: TurnCapture = .{ .recorder = &FakeRecorder.record };
    defer captures.deinit();
    const context = t.context();
    const a = try t.repository("a");
    defer std.testing.allocator.free(a);
    const b = try t.repository("b");
    defer std.testing.allocator.free(b);
    captures.begin(context, true);
    // Both threads join once when this block ends, so a failing assertion below
    // cannot join one twice.
    {
        const first = try std.Thread.spawn(.{}, reachIn, .{ &captures, context, a, &lock });
        defer first.join();
        const second = try std.Thread.spawn(.{}, reachIn, .{ &captures, context, b, &lock });
        defer second.join();
    }
    // Serialized captures would each wait 2 s alone and never overlap.
    try std.testing.expectEqual(@as(usize, 2), FakeRecorder.max_active.load(.seq_cst));
    try std.testing.expectEqual(@as(usize, 2), FakeRecorder.starts.load(.seq_cst));
}

test "a parallel reach of the same repository waits for its one start capture" {
    var t: TestSession = undefined;
    try t.init();
    defer t.deinit();
    // Never two at once, so each start capture waits its full 2 s cap,
    // long enough for the second call to arrive while the first runs.
    FakeRecorder.reset(2);
    var lock: std.Io.Mutex = .init;
    var captures: TurnCapture = .{ .recorder = &FakeRecorder.record };
    defer captures.deinit();
    const context = t.context();
    const a = try t.repository("a");
    defer std.testing.allocator.free(a);
    captures.begin(context, true);
    // The reach thread joins once when this block ends, so a failing assertion
    // below cannot leave it running.
    var saved_when_returned = false;
    {
        const first = try std.Thread.spawn(.{}, reachIn, .{ &captures, context, a, &lock });
        defer first.join();
        try std.testing.expect(testing_event.setInTime(&FakeRecorder.started));
        captures.reach(context, a, "write_file", &lock);
        // Read before the first thread joins: an early return from the second
        // call would show here, while the first thread saves later.
        saved_when_returned = FakeRecorder.saved.load(.seq_cst);
    }
    // The second call returned only after the start capture was saved.
    try std.testing.expect(saved_when_returned);
    try std.testing.expectEqual(@as(usize, 1), FakeRecorder.starts.load(.seq_cst));
}

test "a reach racing the turn's commit leaves no repository behind" {
    var t: TestSession = undefined;
    try t.init();
    defer t.deinit();
    FakeRecorder.reset(2);
    var lock: std.Io.Mutex = .init;
    var captures: TurnCapture = .{ .recorder = &FakeRecorder.record };
    defer captures.deinit();
    const context = t.context();
    const a = try t.repository("a");
    defer std.testing.allocator.free(a);
    captures.begin(context, true);
    const turn = captures.current;
    const racer = try std.Thread.spawn(.{}, reachIn, .{ &captures, context, a, &lock });
    const did_start = testing_event.setInTime(&FakeRecorder.started);
    captures.committed(turn);
    racer.join();
    try std.testing.expect(did_start);
    try std.testing.expect(captures.current == null);
    try std.testing.expectEqual(@as(usize, 0), captures.reached.items.len);
    // A reach after the commit has no turn to capture for.
    captures.reach(context, a, "write_file", &lock);
    try std.testing.expectEqual(@as(usize, 1), FakeRecorder.starts.load(.seq_cst));
}

test "a turn captures at most max_reached other repositories, and its end captures each" {
    var t: TestSession = undefined;
    try t.init();
    defer t.deinit();
    FakeRecorder.reset(1);
    var lock: std.Io.Mutex = .init;
    var captures: TurnCapture = .{ .recorder = &FakeRecorder.record };
    defer captures.deinit();
    const context = t.context();
    captures.begin(context, true);
    var index: usize = 0;
    while (index < max_reached + 1) : (index += 1) {
        var buf: [16]u8 = undefined;
        const dir = try t.repository(try std.mem.print(&buf, "r{d}", .{index}));
        defer std.testing.allocator.free(dir);
        captures.reach(context, dir, "write_file", &lock);
    }
    try std.testing.expectEqual(@as(usize, max_reached), FakeRecorder.starts.load(.seq_cst));
    try std.testing.expectEqual(@as(usize, max_reached), captures.reached.items.len);
    try std.testing.expect(captures.token() == null);
    _ = captures.end(context, &lock);
    const turn = captures.token();
    try std.testing.expect(turn != null);
    // The session's own repository and each reached one.
    try std.testing.expectEqual(@as(usize, max_reached + 1), FakeRecorder.ends.load(.seq_cst));
    // A retried commit reuses the end capture.
    _ = captures.end(context, &lock);
    try std.testing.expectEqual(@as(usize, max_reached + 1), FakeRecorder.ends.load(.seq_cst));
    captures.committed(turn);
    try std.testing.expect(captures.token() == null);
}

test "a steering message after the turn ended begins a new capture turn, and each commit uses the token its end returned" {
    var t: TestSession = undefined;
    try t.init();
    defer t.deinit();
    FakeRecorder.reset(1);
    var lock: std.Io.Mutex = .init;
    var captures: TurnCapture = .{ .recorder = &FakeRecorder.record };
    defer captures.deinit();
    const context = t.context();
    captures.begin(context, true);
    captures.start(context, &lock);
    captures.settle();
    // Steering while the turn runs adds nothing.
    const first = captures.current.?;
    captures.begin(context, false);
    captures.start(context, &lock);
    captures.settle();
    try std.testing.expectEqual(first, captures.current.?);
    try std.testing.expectEqual(@as(usize, 1), FakeRecorder.starts.load(.seq_cst));
    try std.testing.expectEqual(first, captures.end(context, &lock).?);
    // A retried end returns the same token without a second capture.
    try std.testing.expectEqual(first, captures.end(context, &lock).?);
    try std.testing.expectEqual(@as(usize, 1), FakeRecorder.ends.load(.seq_cst));
    // The app's next prompt arrives as steering before the UI commits the
    // first turn: it takes its own start capture under a new token.
    captures.begin(context, false);
    captures.start(context, &lock);
    captures.settle();
    const second = captures.current.?;
    try std.testing.expect(second != first);
    try std.testing.expectEqual(@as(usize, 2), FakeRecorder.starts.load(.seq_cst));
    try std.testing.expectEqual(second, captures.end(context, &lock).?);
    // The UI's late commit of the first turn carries the first token and
    // leaves the second turn alone.
    captures.committed(first);
    try std.testing.expectEqual(second, captures.current.?);
    try std.testing.expectEqual(second, captures.token().?);
    captures.committed(second);
    try std.testing.expect(captures.token() == null);
    try std.testing.expect(captures.current == null);
}

/// Saves each capture as a real `workspace_capture` item named by `label`
/// and its phase, such as `A-start`, for tests that read the session's log.
const SavingRecorder = struct {
    var label: []const u8 = "";

    fn record(context: Context, turn: Session.CaptureTurn, phase: capture_store.Phase, lock: *std.Io.Mutex, trigger_tool: ?[]const u8, skip: ?capture_policy.Reason) void {
        _ = .{ trigger_tool, skip };
        var buf: [64]u8 = undefined;
        const payload = std.mem.print(&buf, "{{\"capture\":\"{s}-{t}\"}}", .{ label, phase }) catch return;
        lock.lockUncancelable(io_mod.getIo());
        defer lock.unlock(io_mod.getIo());
        _ = context.session.saveWorkspaceCapture(turn, payload, switch (phase) {
            .start => .start,
            .end => .end,
        }) catch {};
    }
};

/// Which committed turn, counted from 1 in the order written, holds the
/// capture of `name` and `phase` (`SavingRecorder`) in session `id`'s log under
/// `home`; 0 when none does. A turn closed by `turn_interrupted`, as a
/// superseded one is, holds nothing, since readers drop it whole.
fn committedTurnOf(home: []const u8, id: []const u8, name: []const u8, phase: capture_store.Phase) !usize {
    const path = try std.Io.Dir.path.join(std.testing.allocator, &.{ home, ".fx", "sessions", "v2", id, "log.jsonl" });
    defer std.testing.allocator.free(path);
    const bytes = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, path, std.testing.allocator, .limited(1 << 20));
    defer std.testing.allocator.free(bytes);
    var needle_buf: [64]u8 = undefined;
    const needle = try std.mem.print(&needle_buf, "\"{s}-{t}\"", .{ name, phase });
    var committed: usize = 0;
    var pending = false;
    var found: usize = 0;
    var lines = std.mem.splitScalar(u8, bytes, '\n');
    while (lines.next()) |line| {
        if (std.mem.find(u8, line, "turn_committed") != null) {
            committed += 1;
            if (pending) found = committed;
            pending = false;
        } else if (std.mem.find(u8, line, "turn_interrupted") != null) {
            pending = false;
        } else if (std.mem.find(u8, line, "workspace_capture") != null and std.mem.find(u8, line, needle) != null) {
            pending = true;
        }
    }
    return found;
}

test "two turns that end before the UI commits the first: each commit writes only its own turn's captures" {
    var t: TestSession = undefined;
    try t.init();
    defer t.deinit();
    var lock: std.Io.Mutex = .init;
    var captures: TurnCapture = .{ .recorder = &SavingRecorder.record };
    defer captures.deinit();
    const context = t.context();
    const language = @import("../shared/types.zig").ConversationLanguage.default();
    // Prompt A's answer is still drawn when B arrives as steering after A's
    // end capture, and C after B's, all before the UI commits A. Each
    // finished prompt carries the token its end returned.
    const prompts = [_][]const u8{ "A", "B", "C" };
    var tokens: [prompts.len]Session.CaptureTurn = undefined;
    for (prompts, &tokens, 0..) |name, *token, index| {
        captures.begin(context, index == 0);
        try t.session.appendProgressWithRecord(.{ .text = @constCast(name) }, .{}, null, .{}, .keep);
        SavingRecorder.label = name;
        captures.start(context, &lock);
        captures.settle();
        token.* = captures.end(context, &lock).?;
    }
    // The UI commits each finished prompt in order with its own token.
    for (prompts, tokens) |name, token| {
        lock.lockUncancelable(std.testing.io);
        defer lock.unlock(std.testing.io);
        try t.session.commitTurnWithCaptures(.{ .assistant = .{ .user = .{ .text = @constCast(name) }, .assistant = @constCast("ok") } }, language, token);
        captures.committed(token);
    }
    try std.testing.expect(captures.current == null);
    // The session holds one ended turn, so C's begin dropped A's captures:
    // A commits none, never B's, and B and C each commit their own.
    try std.testing.expectEqual(@as(usize, 0), try committedTurnOf(t.home, t.session.id(), "A", .start));
    try std.testing.expectEqual(@as(usize, 0), try committedTurnOf(t.home, t.session.id(), "A", .end));
    try std.testing.expectEqual(@as(usize, 2), try committedTurnOf(t.home, t.session.id(), "B", .start));
    try std.testing.expectEqual(@as(usize, 2), try committedTurnOf(t.home, t.session.id(), "B", .end));
    try std.testing.expectEqual(@as(usize, 3), try committedTurnOf(t.home, t.session.id(), "C", .start));
    try std.testing.expectEqual(@as(usize, 3), try committedTurnOf(t.home, t.session.id(), "C", .end));
}

test "an ordinary prompt after an ended, uncommitted turn keeps that turn's captures for its own commit, and one after an abandoned turn drops them" {
    var t: TestSession = undefined;
    try t.init();
    defer t.deinit();
    var lock: std.Io.Mutex = .init;
    var captures: TurnCapture = .{ .recorder = &SavingRecorder.record };
    defer captures.deinit();
    const context = t.context();
    const language = @import("../shared/types.zig").ConversationLanguage.default();
    // A ended and waits for the UI's late commit when B arrives as an
    // ordinary prompt, not as steering. C begins fresh after B began but
    // before B took its end capture: B is abandoned. D then runs alone.
    SavingRecorder.label = "A";
    captures.begin(context, true);
    try t.session.appendProgressWithRecord(.{ .text = @constCast("A") }, .{}, null, .{}, .keep);
    captures.start(context, &lock);
    captures.settle();
    const a = captures.end(context, &lock).?;
    SavingRecorder.label = "B";
    captures.begin(context, true);
    try t.session.appendProgressWithRecord(.{ .text = @constCast("B") }, .{}, null, .{}, .keep);
    captures.start(context, &lock);
    captures.settle();
    const b = captures.current.?;
    try std.testing.expect(b != a);
    // `token` never lends A's token to B's turn.
    try std.testing.expect(captures.token() == null);
    {
        lock.lockUncancelable(std.testing.io);
        defer lock.unlock(std.testing.io);
        try t.session.commitTurnWithCaptures(.{ .assistant = .{ .user = .{ .text = @constCast("A") }, .assistant = @constCast("ok") } }, language, a);
    }
    captures.committed(a);
    try std.testing.expectEqual(b, captures.current.?);
    SavingRecorder.label = "C";
    captures.begin(context, true);
    try t.session.appendProgressWithRecord(.{ .text = @constCast("C") }, .{}, null, .{}, .keep);
    captures.start(context, &lock);
    captures.settle();
    const c = captures.end(context, &lock).?;
    {
        lock.lockUncancelable(std.testing.io);
        defer lock.unlock(std.testing.io);
        // B's late commit, had it come, takes nothing.
        try t.session.commitTurnWithCaptures(.{ .assistant = .{ .user = .{ .text = @constCast("C") }, .assistant = @constCast("ok") } }, language, c);
    }
    captures.committed(c);
    try std.testing.expect(captures.current == null);
    // The abandoned B was never kept as an ended turn: the session holds
    // nothing of it, waiting for a commit that never comes.
    try std.testing.expectEqual(@as(usize, 0), t.session.captures.items.len);
    // A, committed after B began, keeps its own start and end; B's start
    // was dropped with it abandoned; C keeps its own.
    try std.testing.expectEqual(@as(usize, 1), try committedTurnOf(t.home, t.session.id(), "A", .start));
    try std.testing.expectEqual(@as(usize, 1), try committedTurnOf(t.home, t.session.id(), "A", .end));
    try std.testing.expectEqual(@as(usize, 0), try committedTurnOf(t.home, t.session.id(), "B", .start));
    try std.testing.expectEqual(@as(usize, 0), try committedTurnOf(t.home, t.session.id(), "B", .end));
    try std.testing.expectEqual(@as(usize, 2), try committedTurnOf(t.home, t.session.id(), "C", .start));
    try std.testing.expectEqual(@as(usize, 2), try committedTurnOf(t.home, t.session.id(), "C", .end));
}

test "a session whose folder lies in a private repository records its start and end without capturing" {
    var t: TestSession = undefined;
    try t.init();
    defer t.deinit();
    FakeRecorder.reset(1);
    var lock: std.Io.Mutex = .init;
    var captures: TurnCapture = .{ .recorder = &FakeRecorder.record };
    defer captures.deinit();
    var context = t.context();
    const work_dir = try t.repository("home");
    defer std.testing.allocator.free(work_dir);
    // The repository is the home folder; the session works in a folder
    // inside it.
    context.home = std.Io.Dir.path.dirname(work_dir).?;
    context.path = work_dir;
    captures.begin(context, true);
    captures.start(context, &lock);
    captures.settle();
    try std.testing.expectEqual(@as(usize, 1), FakeRecorder.skipped.load(.seq_cst));
    // A tool acting there captures nothing either.
    captures.reach(context, work_dir, "write_file", &lock);
    try std.testing.expectEqual(@as(usize, 1), FakeRecorder.starts.load(.seq_cst));
    _ = captures.end(context, &lock);
    try std.testing.expectEqual(@as(usize, 2), FakeRecorder.skipped.load(.seq_cst));
    try std.testing.expectEqual(@as(usize, 1), FakeRecorder.ends.load(.seq_cst));
    // A repository that is not private captures as before.
    FakeRecorder.reset(1);
    const other_dir = try t.repository("other");
    defer std.testing.allocator.free(other_dir);
    context.path = other_dir;
    captures.begin(context, true);
    captures.start(context, &lock);
    captures.settle();
    _ = captures.end(context, &lock);
    try std.testing.expectEqual(@as(usize, 0), FakeRecorder.skipped.load(.seq_cst));
}

test "a session outside a git repository skips capture with not_git while falling through for edge cases" {
    if (!supported) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var t: TestSession = undefined;
    try t.init();
    defer t.deinit();

    // Outside fx's own checkout, which holds std.testing.tmpDir().
    const base = try alloc.print("/tmp/fx-turn-capture-not-git-{d}", .{io_mod.nanoTimestamp()});
    defer alloc.free(base);
    try std.Io.Dir.cwd().createDirPath(io, base);
    // Best-effort cleanup of the temporary folder outside the checkout.
    defer std.Io.Dir.cwd().deleteTree(io, base) catch {};

    const plain = try std.Io.Dir.path.join(alloc, &.{ base, "plain" });
    defer alloc.free(plain);
    try std.Io.Dir.cwd().createDirPath(io, plain);

    const repo = try std.Io.Dir.path.join(alloc, &.{ base, "repo" });
    defer alloc.free(repo);
    const repo_git = try std.Io.Dir.path.join(alloc, &.{ repo, ".git" });
    defer alloc.free(repo_git);
    const repo_sub = try std.Io.Dir.path.join(alloc, &.{ repo, "sub" });
    defer alloc.free(repo_sub);
    try std.Io.Dir.cwd().createDirPath(io, repo_git);
    try std.Io.Dir.cwd().createDirPath(io, repo_sub);

    const sym_git_dir = try std.Io.Dir.path.join(alloc, &.{ base, "sym-git" });
    defer alloc.free(sym_git_dir);
    const sym_git = try std.Io.Dir.path.join(alloc, &.{ sym_git_dir, ".git" });
    defer alloc.free(sym_git);
    try std.Io.Dir.cwd().createDirPath(io, sym_git_dir);
    try std.Io.Dir.cwd().symLink(io, repo_git, sym_git, .{ .is_directory = true });

    const bad_git_dir = try std.Io.Dir.path.join(alloc, &.{ base, "bad-git" });
    defer alloc.free(bad_git_dir);
    const bad_git = try std.Io.Dir.path.join(alloc, &.{ bad_git_dir, ".git" });
    defer alloc.free(bad_git);
    try std.Io.Dir.cwd().createDirPath(io, bad_git_dir);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = bad_git, .data = "not a gitdir pointer\n" });

    const bare = try std.Io.Dir.path.join(alloc, &.{ base, "bare.git" });
    defer alloc.free(bare);
    const bare_objects = try std.Io.Dir.path.join(alloc, &.{ bare, "objects" });
    defer alloc.free(bare_objects);
    const bare_head = try std.Io.Dir.path.join(alloc, &.{ bare, "HEAD" });
    defer alloc.free(bare_head);
    try std.Io.Dir.cwd().createDirPath(io, bare_objects);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = bare_head, .data = "ref: refs/heads/main\n" });

    const sym_head_bare = try std.Io.Dir.path.join(alloc, &.{ base, "sym-head.git" });
    defer alloc.free(sym_head_bare);
    const sym_head_objects = try std.Io.Dir.path.join(alloc, &.{ sym_head_bare, "objects" });
    defer alloc.free(sym_head_objects);
    const sym_head = try std.Io.Dir.path.join(alloc, &.{ sym_head_bare, "HEAD" });
    defer alloc.free(sym_head);
    try std.Io.Dir.cwd().createDirPath(io, sym_head_objects);
    try std.Io.Dir.cwd().symLink(io, "refs/heads/main", sym_head, .{});

    const commondir_git = try std.Io.Dir.path.join(alloc, &.{ base, "wt-gitdir" });
    defer alloc.free(commondir_git);
    const commondir_head = try std.Io.Dir.path.join(alloc, &.{ commondir_git, "HEAD" });
    defer alloc.free(commondir_head);
    const commondir_file = try std.Io.Dir.path.join(alloc, &.{ commondir_git, "commondir" });
    defer alloc.free(commondir_file);
    try std.Io.Dir.cwd().createDirPath(io, commondir_git);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = commondir_head, .data = "ref: refs/heads/main\n" });
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = commondir_file, .data = "../bare.git\n" });

    const reg_file = try std.Io.Dir.path.join(alloc, &.{ base, "file.txt" });
    defer alloc.free(reg_file);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = reg_file, .data = "x" });

    const missing_dir = try std.Io.Dir.path.join(alloc, &.{ base, "does-not-exist" });
    defer alloc.free(missing_dir);

    const link_to_repo_sub = try std.Io.Dir.path.join(alloc, &.{ base, "link-to-repo-sub" });
    defer alloc.free(link_to_repo_sub);
    try std.Io.Dir.cwd().symLink(io, repo_sub, link_to_repo_sub, .{ .is_directory = true });

    const link_to_plain = try std.Io.Dir.path.join(alloc, &.{ repo, "link-to-plain" });
    defer alloc.free(link_to_plain);
    try std.Io.Dir.cwd().symLink(io, plain, link_to_plain, .{ .is_directory = true });

    var lock: std.Io.Mutex = .init;
    var captures: TurnCapture = .{ .recorder = &FakeRecorder.record };
    defer captures.deinit();

    // Plain folder outside any repository skips both start and end with .not_git.
    {
        FakeRecorder.reset(1);
        var context = t.context();
        context.path = plain;
        captures.begin(context, true);
        captures.start(context, &lock);
        captures.settle();
        try std.testing.expectEqual(@as(?capture_policy.Reason, .not_git), FakeRecorder.lastSkip());
        try std.testing.expectEqual(@as(usize, 1), FakeRecorder.skipped.load(.seq_cst));
        _ = captures.end(context, &lock);
        try std.testing.expectEqual(@as(?capture_policy.Reason, .not_git), FakeRecorder.lastSkip());
        try std.testing.expectEqual(@as(usize, 2), FakeRecorder.skipped.load(.seq_cst));
    }

    // Starting a fresh turn inside a real repo clears main_skip (and does not skip).
    {
        FakeRecorder.reset(1);
        var context = t.context();
        context.path = repo_sub;
        captures.begin(context, true);
        captures.start(context, &lock);
        captures.settle();
        _ = captures.end(context, &lock);
        try std.testing.expectEqual(@as(usize, 0), FakeRecorder.skipped.load(.seq_cst));
        try std.testing.expectEqual(@as(?capture_policy.Reason, null), FakeRecorder.lastSkip());
    }

    // Ambiguous, bare, invalid, non-directory, relative, and cross-boundary symlink paths fall through (skip == null).
    for ([_][]const u8{
        sym_git_dir,
        bad_git_dir,
        bare,
        bare_objects,
        sym_head_bare,
        commondir_git,
        reg_file,
        missing_dir,
        "relative/path",
        link_to_repo_sub,
        link_to_plain,
    }) |path| {
        FakeRecorder.reset(1);
        var context = t.context();
        context.path = path;
        captures.begin(context, true);
        captures.start(context, &lock);
        captures.settle();
        _ = captures.end(context, &lock);
        try std.testing.expectEqual(@as(usize, 1), FakeRecorder.starts.load(.seq_cst));
        try std.testing.expectEqual(@as(usize, 1), FakeRecorder.ends.load(.seq_cst));
        try std.testing.expectEqual(@as(usize, 0), FakeRecorder.skipped.load(.seq_cst));
        try std.testing.expectEqual(@as(?capture_policy.Reason, null), FakeRecorder.lastSkip());
    }

    // A symlink outside a repo into repo/sub must not poison main_root with the target repo.
    {
        var context = t.context();
        context.path = link_to_repo_sub;
        captures.begin(context, true);
        captures.start(context, &lock);
        captures.settle();
        try std.testing.expect(captures.main_root == null);
        _ = captures.end(context, &lock);
    }

    // Real record() with skip = .not_git saves the unavailable not_git record without touching captures/.
    {
        var context = t.context();
        context.home = plain;
        context.path = plain;
        var real_captures: TurnCapture = .{};
        defer real_captures.deinit();
        real_captures.begin(context, true);
        real_captures.start(context, &lock);
        real_captures.settle();
        _ = real_captures.end(context, &lock);
        try std.testing.expectEqual(@as(usize, 2), t.session.captures.items.len);
        for (t.session.captures.items) |saved| {
            try std.testing.expect(std.mem.find(u8, saved.data, "\"status\":\"unavailable\"") != null);
            try std.testing.expect(std.mem.find(u8, saved.data, "\"reason\":\"not_git\"") != null);
        }
        var arena_state = std.heap.ArenaAllocator.init(alloc);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const captures_dir = try std.Io.Dir.path.join(arena, &.{ try profile_paths.rootDir(arena, plain), "captures" });
        try std.testing.expect(!capture_store.exists(io, captures_dir));
    }
}

/// Plain git for the fork test's fixture, isolated from the user's config.
const TestGit = struct {
    arena: Allocator,
    env: *std.process.Environ.Map,

    fn init(arena: Allocator, home: []const u8) !TestGit {
        const env = try arena.create(std.process.Environ.Map);
        env.* = std.process.Environ.Map.init(arena);
        const config = try std.Io.Dir.path.join(arena, &.{ home, ".gitconfig" });
        try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = config, .data = "[init]\n\tdefaultBranch = main\n" });
        try env.put("HOME", home);
        try env.put("GIT_CONFIG_GLOBAL", config);
        try env.put("GIT_CONFIG_NOSYSTEM", "1");
        try env.put("PATH", "/usr/bin:/bin");
        return .{ .arena = arena, .env = env };
    }

    fn runGit(self: TestGit, cwd: []const u8, args: []const []const u8) ![]const u8 {
        var argv: std.ArrayList([]const u8) = .empty;
        try argv.appendSlice(self.arena, &.{ "/usr/bin/git", "-c", "user.name=fx", "-c", "user.email=fx@example.com", "-c", "commit.gpgsign=false" });
        try argv.appendSlice(self.arena, args);
        const result = try std.process.run(self.arena, std.testing.io, .{
            .argv = argv.items,
            .cwd = .{ .path = cwd },
            .environ_map = self.env,
        });
        switch (result.term) {
            .exited => |code| if (code == 0) return std.mem.trimEnd(u8, result.stdout, "\n"),
            else => {},
        }
        std.debug.print("fixture git failed: {s}\n", .{result.stderr});
        return error.FixtureGitFailed;
    }
};

test "a fork copy finished at once skips what it has not begun and leaves no task behind" {
    if (!supported) return error.SkipZigTest;
    var t: TestSession = undefined;
    try t.init();
    defer t.deinit();
    var model = "m".*;
    const fork = try Session.create(std.testing.allocator, &t.store, "/w", .ask, .{
        .preferences = .{ .model = &model, .effort = .auto, .fast_mode = false },
        .language = @import("../shared/types.zig").ConversationLanguage.default(),
        .permission_state = .{},
    });
    defer fork.close();
    // The app's teardown finishes a copy still running: `finish` cancels
    // the copies not begun, waits for the one running, and frees the task.
    // The source has no captures, so whatever ran copies nothing.
    const task = ForkCopy.start(t.home, t.session.id(), fork, &.{}) orelse return error.TestUnexpectedResult;
    task.finish();
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const profile_root = try profile_paths.rootDir(arena, t.home);
    const stores = try capture_store.listStoreDirs(arena, std.testing.io, try std.Io.Dir.path.join(arena, &.{ profile_root, "captures" }));
    try std.testing.expectEqual(@as(usize, 0), stores.len);
}

test "the next fork frees a fork copy that has run on the input loop as a finished wait" {
    if (!supported) return error.SkipZigTest;
    var t: TestSession = undefined;
    try t.init();
    defer t.deinit();
    var model = "m".*;
    const fork = try Session.create(std.testing.allocator, &t.store, "/w", .ask, .{
        .preferences = .{ .model = &model, .effort = .auto, .fast_mode = false },
        .language = @import("../shared/types.zig").ConversationLanguage.default(),
        .permission_state = .{},
    });
    defer fork.close();
    const task = ForkCopy.start(t.home, t.session.id(), fork, &.{}) orelse return error.TestUnexpectedResult;
    var spins: u64 = 0;
    while (!task.done() and spins < 1 << 31) : (spins += 1) std.atomic.spinLoopHint();
    try std.testing.expect(task.done());

    input_loop_guard.enter();
    const reports = input_loop_guard.reportCountForTest();
    task.finish();
    input_loop_guard.leave();
    try std.testing.expectEqual(reports, input_loop_guard.reportCountForTest());
}

test "an owner's teardown on the input loop leaves a fork copy still running, and the next fork frees it once it has run" {
    if (!supported) return error.SkipZigTest;
    var t: TestSession = undefined;
    try t.init();
    defer t.deinit();
    var model = "m".*;
    const fork = try Session.create(std.testing.allocator, &t.store, "/w", .ask, .{
        .preferences = .{ .model = &model, .effort = .auto, .fast_mode = false },
        .language = @import("../shared/types.zig").ConversationLanguage.default(),
        .permission_state = .{},
    });
    defer fork.close();
    var hold: TestHold = .{};
    try hold.begin();
    // The hold goes before the left copies are awaited, on every path.
    defer {
        hold.release();
        finishLeftForkCopies();
    }
    const task = ForkCopy.start(t.home, t.session.id(), fork, &.{}) orelse return error.TestUnexpectedResult;

    // An agent's close, on the input loop, while the copy still runs.
    input_loop_guard.enter();
    const reports = input_loop_guard.reportCountForTest();
    task.leave();
    const after = input_loop_guard.reportCountForTest();
    input_loop_guard.leave();
    hold.release();
    try std.testing.expectEqual(reports, after);

    // The copy runs on; once it has run, the next fork's start frees it.
    var spins: u64 = 0;
    while (!task.done() and spins < 1 << 31) : (spins += 1) std.atomic.spinLoopHint();
    try std.testing.expect(left_copies.first == task);
    const next = ForkCopy.start(t.home, t.session.id(), fork, &.{}) orelse return error.TestUnexpectedResult;
    try std.testing.expect(left_copies.first == null);
    next.finish();
}

test "a test hold begun while another still holds fails, so a test that left its hold is caught" {
    if (builtin.single_threaded) return error.SkipZigTest;
    var first: TestHold = .{};
    try first.begin();
    defer first.release();
    var second: TestHold = .{};
    try std.testing.expectError(error.TestHoldStillHeld, second.begin());
}

test "releasing a test hold whose begin failed keeps the hold that still holds" {
    if (builtin.single_threaded) return error.SkipZigTest;
    var first: TestHold = .{};
    try first.begin();
    defer first.release();
    var second: TestHold = .{};
    try std.testing.expectError(error.TestHoldStillHeld, second.begin());
    second.release();
    try std.testing.expect(ForkCopy.test_hold.load(.acquire) == &first.event);
}

test "a test hold whose watcher cannot start leaves no hold behind" {
    if (builtin.single_threaded) return error.SkipZigTest;
    const NoConcurrency = struct {
        var vtable: std.Io.VTable = undefined;
    };
    const base = io_mod.getIo();
    NoConcurrency.vtable = base.vtable.*;
    NoConcurrency.vtable.concurrent = std.Io.failingConcurrent;
    const previous = io_mod.replaceIoForTest(.{ .userdata = base.userdata, .vtable = &NoConcurrency.vtable });
    var hold: TestHold = .{};
    const began = hold.begin();
    io_mod.restoreIoForTest(previous);
    // A hold left behind would hold every later test's fork copies.
    defer ForkCopy.test_hold.store(null, .release);
    try std.testing.expectError(error.ConcurrencyUnavailable, began);
    try std.testing.expect(ForkCopy.test_hold.load(.acquire) == null);
}

test "the process's end awaits every fork copy an owner left" {
    if (builtin.single_threaded) return error.SkipZigTest;
    var hold: TestHold = .{};
    try hold.begin();
    // The hold goes before the left copies are awaited, on every path.
    defer {
        hold.release();
        finishLeftForkCopies();
    }
    const first = try ForkCopy.startEmptyForTest();
    const second = try ForkCopy.startEmptyForTest();
    // Owners' teardowns on the input loop leave both copies while they run.
    // A teardown that waited for one would be reported, which lets the held
    // copies go, so the test fails instead of hanging.
    input_loop_guard.enter();
    const reports = input_loop_guard.reportCountForTest();
    first.leave();
    second.leave();
    const reports_after = input_loop_guard.reportCountForTest();
    input_loop_guard.leave();
    // Read before the release, while both still run.
    const both_left = left_copies.first == second and second.left_next == first;
    hold.release();
    finishLeftForkCopies();
    try std.testing.expectEqual(reports, reports_after);
    try std.testing.expect(both_left);
    try std.testing.expect(left_copies.first == null);
}

test "a fork keeps the source's and a copied subagent's captures, even once the source's are evicted" {
    if (!supported) return error.SkipZigTest;
    var t: TestSession = undefined;
    try t.init();
    defer t.deinit();
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const git: TestGit = try .init(arena, t.home);
    const repo = try std.Io.Dir.path.join(arena, &.{ t.home, "repo" });
    try std.Io.Dir.cwd().createDirPath(std.testing.io, repo);
    _ = git.runGit(repo, &.{ "init", "-q" }) catch return error.SkipZigTest;
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = try std.Io.Dir.path.join(arena, &.{ repo, "a.txt" }), .data = "one\n" });
    _ = try git.runGit(repo, &.{ "add", "a.txt" });
    _ = try git.runGit(repo, &.{ "commit", "-q", "-m", "one" });

    const profile_root = try profile_paths.rootDir(arena, t.home);
    const source_child = "1786460757753-child";
    const fork_child = "1786460757754-copy";
    var commits: [2][]const u8 = undefined;
    for ([_][]const u8{ t.session.id(), source_child }, &commits) |id, *commit| {
        const outcome = try capture_store.capture(arena, .{
            .profile_root = profile_root,
            .path = repo,
            .session_id = id,
            .phase = .start,
            .unix_seconds = 1,
            .deadline = .fromNow(std.testing.io, .{ .clock = .awake, .raw = .fromMilliseconds(60_000) }),
            .scan_allocator = std.testing.allocator,
        });
        try std.testing.expectEqual(capture_store.Status.complete, outcome.status);
        commit.* = outcome.commit.?;
    }

    var model = "m".*;
    const fork = try Session.create(std.testing.allocator, &t.store, "/w", .ask, .{
        .preferences = .{ .model = &model, .effort = .auto, .fast_mode = false },
        .language = @import("../shared/types.zig").ConversationLanguage.default(),
        .permission_state = .{},
    });
    defer fork.close();
    // A fork holds the source's turns; its subagent copy is registered
    // after them.
    try fork.commitTurn(.{ .assistant = .{ .user = .{ .text = @constCast("delegate") }, .assistant = @constCast("ok") } }, @import("../shared/types.zig").ConversationLanguage.default());
    try fork.appendChildLines(&.{.{ .spawned = .{ .child = fork_child, .work_id = "w1" } }});
    // The app's fork copy: started as a task, finished once done.
    const task = ForkCopy.start(t.home, t.session.id(), fork, &.{.{ .id = source_child, .work_id = "w1", .outcome = .ok }}) orelse return error.TestUnexpectedResult;
    _ = testing_event.setWithin(&task.test_done, 60_000);
    try std.testing.expect(task.done());
    task.finish();

    const stores = try capture_store.listStoreDirs(arena, std.testing.io, try std.Io.Dir.path.join(arena, &.{ profile_root, "captures" }));
    try std.testing.expectEqual(@as(usize, 1), stores.len);
    const store = try capture_store.storeGitDir(arena, stores[0]);
    const prefix = struct {
        fn of(a: Allocator, id: []const u8) ![]const u8 {
            return a.print("refs/fx/sessions/{s}/", .{try capture_store.sessionKey(a, id)});
        }
    }.of;
    const pairs = [_]struct { []const u8, []const u8, []const u8 }{
        .{ t.session.id(), fork.id(), commits[0] },
        .{ source_child, fork_child, commits[1] },
    };
    for (pairs) |pair| {
        try std.testing.expectEqualStrings(pair[2], try git.runGit(t.home, &.{ "--git-dir", store, "for-each-ref", "--format=%(objectname)", try prefix(arena, pair[1]) }));
    }
    // Retention evicts the source's refs; the fork's commits still resolve.
    for (pairs) |pair| {
        const refs = try git.runGit(t.home, &.{ "--git-dir", store, "for-each-ref", "--format=%(refname)", try prefix(arena, pair[0]) });
        var lines = std.mem.splitScalar(u8, refs, '\n');
        while (lines.next()) |ref| if (ref.len > 0) {
            _ = try git.runGit(t.home, &.{ "--git-dir", store, "update-ref", "-d", ref });
        };
    }
    _ = try git.runGit(t.home, &.{ "--git-dir", store, "reflog", "expire", "--expire=now", "--all" });
    _ = try git.runGit(t.home, &.{ "--git-dir", store, "gc", "--quiet", "--prune=now" });
    for (pairs) |pair| {
        try std.testing.expectEqualStrings("", try git.runGit(t.home, &.{ "--git-dir", store, "for-each-ref", try prefix(arena, pair[0]) }));
        try std.testing.expectEqualStrings("commit", try git.runGit(t.home, &.{ "--git-dir", store, "cat-file", "-t", pair[2] }));
    }
}

test "retention finds a subagent's captures under a saved session, never as an orphan" {
    var t: TestSession = undefined;
    try t.init();
    defer t.deinit();
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try t.session.commitTurn(.{ .assistant = .{ .user = .{ .text = @constCast("delegate") }, .assistant = @constCast("ok") } }, @import("../shared/types.zig").ConversationLanguage.default());
    const child = "1786460757753-child";
    try t.session.appendChildLines(&.{.{ .spawned = .{ .child = child, .work_id = "w1" } }});
    var lookup: SessionLookup = .{ .store = &t.store, .arena = arena };
    const sessions = lookup.view();
    try std.testing.expect(sessions.exists(sessions.ctx, try capture_store.sessionKey(arena, t.session.id())));
    try std.testing.expect(sessions.exists(sessions.ctx, try capture_store.sessionKey(arena, child)));
    try std.testing.expect(!lookup.unknown);
    try std.testing.expect(!sessions.exists(sessions.ctx, try capture_store.sessionKey(arena, "1786460757755-gone")));
}

test "workspace capture maintenance finds a session made after its first catalog listing" {
    var t: TestSession = undefined;
    try t.init();
    defer t.deinit();
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var lookup: SessionLookup = .{ .store = &t.store, .arena = arena };
    const sessions = lookup.view();
    // The first question finds the session the fixture made, so it lists the
    // catalog without a miss and leaves the relist for later. A session
    // reaches the catalog at its first turn (D2), so the fixture runs one.
    try t.session.commitTurn(.{ .assistant = .{ .user = .{ .text = @constCast("first") }, .assistant = @constCast("ok") } }, @import("../shared/types.zig").ConversationLanguage.default());
    try std.testing.expect(!lookup.unknown);
    try std.testing.expect(sessions.exists(sessions.ctx, try capture_store.sessionKey(arena, t.session.id())));

    var model = "m".*;
    const later = try Session.create(std.testing.allocator, &t.store, "/w", .ask, .{
        .preferences = .{ .model = &model, .effort = .auto, .fast_mode = false },
        .language = @import("../shared/types.zig").ConversationLanguage.default(),
        .permission_state = .{},
    });
    defer later.close();
    // Another process made it, and its first turn put it in the catalog
    // after this one listed it, so only the relist can find it.
    try later.commitTurn(.{ .assistant = .{ .user = .{ .text = @constCast("later") }, .assistant = @constCast("ok") } }, @import("../shared/types.zig").ConversationLanguage.default());
    try std.testing.expect(sessions.exists(sessions.ctx, try capture_store.sessionKey(arena, later.id())));
    try std.testing.expect(lookup.relisted);
}

/// A maintenance for the tests below: it waits until `release` or until
/// cancelled, then removes `filler` and runs retention's own.
const TestMaintenance = struct {
    var runs: std.atomic.Value(usize) = .init(0);
    var entered_event: std.Io.Event = .unset;
    var release: std.Io.Event = .unset;
    var saw_cancel: std.atomic.Value(bool) = .init(false);

    fn reset() void {
        runs.store(0, .seq_cst);
        entered_event = .unset;
        release = .unset;
        saw_cancel.store(false, .seq_cst);
    }

    fn work(arena: Allocator, config: capture_retention.Config) Allocator.Error!capture_retention.Admission {
        const io = io_mod.getIo();
        _ = runs.fetchAdd(1, .seq_cst);
        entered_event.set(io);
        if (config.cancel.?.load(.acquire)) {
            saw_cancel.store(true, .seq_cst);
            return .{ .admit = false, .refusal = .over_budget, .maintained = true };
        }
        release.waitTimeout(io, .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(10) } }) catch |err| switch (err) {
            error.Canceled => {
                saw_cancel.store(true, .seq_cst);
                return .{ .admit = false, .refusal = .over_budget, .maintained = true };
            },
            error.Timeout => {},
        };
        const filler = try std.Io.Dir.path.join(arena, &.{ config.profile_root, "captures", "filler" });
        std.Io.Dir.deleteFileAbsolute(std.testing.io, filler) catch {};
        return capture_retention.admit(arena, config);
    }

    fn waitEntered() bool {
        return testing_event.setInTime(&entered_event);
    }

    fn waitStopped(maintenance: *Maintenance) bool {
        const io = io_mod.getIo();
        maintenance.mutex.lockUncancelable(io);
        const task = maintenance.task orelse {
            maintenance.mutex.unlock(io);
            return true;
        };
        maintenance.mutex.unlock(io);
        return testing_event.setInTime(&task.done);
    }
};

/// A profile whose captures folder holds 64 KiB beside the stores, over the
/// 16 KiB budget the tests below give their `Maintenance`.
fn overBudgetProfile(arena: Allocator, home: []const u8) ![]const u8 {
    const profile_root = try profile_paths.rootDir(arena, home);
    const captures = try std.Io.Dir.path.join(arena, &.{ profile_root, "captures" });
    try std.Io.Dir.cwd().createDirPath(std.testing.io, captures);
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = try std.Io.Dir.path.join(arena, &.{ captures, "filler" }), .data = &@as([64 * 1024]u8, @splat('x')) });
    return profile_root;
}

test "an over-budget capture is refused at once while one maintenance runs in the background, and admitted once it gets under" {
    if (!supported) return error.SkipZigTest;
    var t: TestSession = undefined;
    try t.init();
    defer t.deinit();
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const profile_root = try overBudgetProfile(arena, t.home);
    TestMaintenance.reset();
    var maintenance: Maintenance = .{ .budget = 16 * 1024, .target = 16 * 1024, .work = &TestMaintenance.work };
    defer maintenance.finish(0);
    const request: Admit = .{
        .home = t.home,
        .profile_root = profile_root,
        .session_id = t.session.id(),
        .deadline = .fromNow(std.testing.io, .{ .clock = .awake, .raw = .fromMilliseconds(deadline_ms) }),
    };

    // The capture does not wait for the maintenance it starts, which stays
    // running until released.
    const began = io_mod.milliTimestamp();
    try std.testing.expectEqual(@as(?capture_policy.Reason, .budget), admitCapture(arena, &maintenance, request));
    try std.testing.expect(io_mod.milliTimestamp() - began < 500);
    try std.testing.expect(TestMaintenance.waitEntered());
    // A capture while it runs is refused too, and starts no other.
    try std.testing.expectEqual(@as(?capture_policy.Reason, .budget), admitCapture(arena, &maintenance, request));
    try std.testing.expectEqual(maintenance.start(t.home, profile_root, "k"), .already_running);
    try std.testing.expectEqual(@as(usize, 1), TestMaintenance.runs.load(.seq_cst));

    // Once it brings the space under the target, the next capture is
    // admitted, and no maintenance runs again.
    TestMaintenance.release.set(io_mod.getIo());
    try std.testing.expect(TestMaintenance.waitStopped(&maintenance));
    try std.testing.expectEqual(@as(?capture_policy.Reason, null), admitCapture(arena, &maintenance, request));
    try std.testing.expectEqual(@as(usize, 1), TestMaintenance.runs.load(.seq_cst));
}

test "finishing maintenance at teardown cancels one still running and frees it" {
    if (!supported) return error.SkipZigTest;
    var t: TestSession = undefined;
    try t.init();
    defer t.deinit();
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const profile_root = try overBudgetProfile(arena, t.home);
    TestMaintenance.reset();
    var maintenance: Maintenance = .{ .budget = 16 * 1024, .target = 16 * 1024, .work = &TestMaintenance.work };
    try std.testing.expectEqual(Started.started, maintenance.start(t.home, profile_root, try capture_store.sessionKey(arena, t.session.id())));
    try std.testing.expect(TestMaintenance.waitEntered());
    const began = io_mod.milliTimestamp();
    maintenance.finish(50);
    try std.testing.expect(io_mod.milliTimestamp() - began < 1000);
    try std.testing.expect(TestMaintenance.saw_cancel.load(.seq_cst));
    try std.testing.expect(maintenance.task == null);
    // Nothing runs, so finishing again returns at once.
    maintenance.finish(exit_grace_ms);
}

test "a maintenance that finishes within the grace is awaited, not cancelled" {
    if (!supported) return error.SkipZigTest;
    var t: TestSession = undefined;
    try t.init();
    defer t.deinit();
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const profile_root = try overBudgetProfile(arena, t.home);
    TestMaintenance.reset();
    TestMaintenance.release.set(io_mod.getIo());
    var maintenance: Maintenance = .{ .budget = 16 * 1024, .target = 16 * 1024, .work = &TestMaintenance.work };
    try std.testing.expectEqual(Started.started, maintenance.start(t.home, profile_root, try capture_store.sessionKey(arena, t.session.id())));
    maintenance.finish(exit_grace_ms);
    try std.testing.expect(!TestMaintenance.saw_cancel.load(.seq_cst));
    // It ran to the end: the filler is gone and the space measured.
    const usage = try std.Io.Dir.path.join(arena, &.{ profile_root, "captures", "usage" });
    try std.Io.Dir.accessAbsolute(std.testing.io, usage, .{});
}

/// A capture that waits 10 s unless its task is cancelled, which it reports
/// as an I/O failure, as a git run a cancel stopped can.
const SlowCapture = struct {
    var saw_cancel: std.atomic.Value(bool) = .init(false);
    var calls: std.atomic.Value(usize) = .init(0);
    var started: std.Io.Event = .unset;

    fn capture(arena: Allocator, request: capture_store.Request) Allocator.Error!capture_store.Outcome {
        _ = .{ arena, request };
        const io = io_mod.getIo();
        _ = calls.fetchAdd(1, .seq_cst);
        started.set(io);
        var never: std.Io.Event = .unset;
        never.waitTimeout(io, .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(10) } }) catch |err| switch (err) {
            error.Canceled => {
                saw_cancel.store(true, .seq_cst);
                return .{ .status = .failed, .reason = .io_error };
            },
            error.Timeout => {},
        };
        return .{ .status = .complete, .commit = "0123456789abcdef0123456789abcdef01234567" };
    }

    fn cancelSoon(flag: *std.atomic.Value(bool)) void {
        _ = testing_event.setInTime(&started);
        flag.store(true, .seq_cst);
    }
};

test "a cancel ends a capture in flight, recorded as unavailable with reason cancelled" {
    if (!supported) return error.SkipZigTest;
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    SlowCapture.saw_cancel.store(false, .seq_cst);
    SlowCapture.started = .unset;
    var cancel: std.atomic.Value(bool) = .init(false);
    const thread = try std.Thread.spawn(.{}, SlowCapture.cancelSoon, .{&cancel});
    defer {
        SlowCapture.started.set(io_mod.getIo());
        thread.join();
    }
    const began = io_mod.milliTimestamp();
    const outcome = try runCapture(arena_state.allocator(), &cancel, .{
        .profile_root = "/p",
        .path = "/w",
        .session_id = "s",
        .phase = .start,
        .unix_seconds = 1,
        .deadline = .fromNow(std.testing.io, .{ .clock = .awake, .raw = .fromMilliseconds(deadline_ms) }),
        .scan_allocator = std.testing.allocator,
    }, &SlowCapture.capture);
    // The cancel reached the capture's task, well before its 10 s.
    try std.testing.expect(io_mod.milliTimestamp() - began < 1000);
    try std.testing.expect(SlowCapture.saw_cancel.load(.seq_cst));
    try std.testing.expectEqual(capture_store.Status.unavailable, outcome.status);
    try std.testing.expectEqual(@as(?capture_policy.Reason, .cancelled), outcome.reason);
}

/// A capture that signals `started` and waits for `acted` (plus a short poll
/// window) unless its task is cancelled, for a turn whose worker a test steers
/// or cancels meanwhile.
const BriefCapture = struct {
    var started: std.Io.Event = .unset;
    var acted: std.Io.Event = .unset;

    fn capture(arena: Allocator, request: capture_store.Request) Allocator.Error!capture_store.Outcome {
        _ = .{ arena, request };
        const io = io_mod.getIo();
        started.set(io);
        acted.waitTimeout(io, .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(5) } }) catch |err| switch (err) {
            error.Canceled, error.Timeout => return .{ .status = .failed, .reason = .io_error },
        };
        var hold: std.Io.Event = .unset;
        hold.waitTimeout(io, .{ .duration = .{ .clock = .awake, .raw = .fromMilliseconds(cancel_poll_ms * 3) } }) catch |err| switch (err) {
            error.Canceled => return .{ .status = .failed, .reason = .io_error },
            error.Timeout => {},
        };
        return .{ .status = .complete, .commit = "0123456789abcdef0123456789abcdef01234567" };
    }
};

test "a follow-up sent during a capture leaves it running, and the user's cancel still ends it" {
    if (!supported) return error.SkipZigTest;
    const worker_runtime = @import("../agent/worker_runtime.zig");
    const types = @import("../shared/types.zig");
    const Turn = struct {
        fn followUp(worker: *worker_runtime.WorkerRuntime) void {
            defer BriefCapture.acted.set(io_mod.getIo());
            _ = testing_event.setInTime(&BriefCapture.started);
            const alloc = std.testing.allocator;
            const history = alloc.alloc(types.HistoryTurn, 0) catch return;
            const grants = alloc.alloc(types.PermissionGrant, 0) catch return;
            worker.admitInteractivePrompt(alloc, .{
                .author = .user,
                .prompt = alloc.dupe(u8, "follow-up") catch return,
                .images = &.{},
                .model = alloc.dupe(u8, "model") catch return,
                .api_key = alloc.dupe(u8, "key") catch return,
                .permission_mode = .auto,
                .history = history,
                .grants = grants,
            }) catch return;
        }

        fn cancel(worker: *worker_runtime.WorkerRuntime) void {
            _ = testing_event.setInTime(&BriefCapture.started);
            worker.requestInteractiveCancel(.ask);
        }
    };
    inline for (.{ false, true }) |user_cancels| {
        var worker: worker_runtime.WorkerRuntime = .{};
        defer worker.deinit(std.testing.allocator);
        try std.testing.expect(worker.beginDirectProcessing(41));
        defer worker.finishProcessing();
        var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena_state.deinit();
        BriefCapture.started = .unset;
        BriefCapture.acted = .unset;
        const thread = try std.Thread.spawn(.{}, if (user_cancels) Turn.cancel else Turn.followUp, .{&worker});
        const outcome = runCapture(arena_state.allocator(), &worker.turn_cancel_requested, .{
            .profile_root = "/p",
            .path = "/w",
            .session_id = "s",
            .phase = .start,
            .unix_seconds = 1,
            .deadline = .fromNow(std.testing.io, .{ .clock = .awake, .raw = .fromMilliseconds(deadline_ms) }),
            .scan_allocator = std.testing.allocator,
        }, &BriefCapture.capture);
        BriefCapture.started.set(io_mod.getIo());
        thread.join();
        const finished = try outcome;
        // The follow-up did interrupt the model.
        try std.testing.expect(worker.isCancelRequested());
        if (user_cancels) {
            try std.testing.expectEqual(capture_store.Status.unavailable, finished.status);
            try std.testing.expectEqual(@as(?capture_policy.Reason, .cancelled), finished.reason);
        } else {
            try std.testing.expectEqual(capture_store.Status.complete, finished.status);
            try std.testing.expect(finished.commit != null);
        }
    }
}

test "a capture asked for after the cancel never runs" {
    if (!supported) return error.SkipZigTest;
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    SlowCapture.calls.store(0, .seq_cst);
    var cancel: std.atomic.Value(bool) = .init(true);
    const outcome = try runCapture(arena_state.allocator(), &cancel, .{
        .profile_root = "/p",
        .path = "/w",
        .session_id = "s",
        .phase = .end,
        .unix_seconds = 1,
        .deadline = .fromNow(std.testing.io, .{ .clock = .awake, .raw = .fromMilliseconds(deadline_ms) }),
        .scan_allocator = std.testing.allocator,
    }, &SlowCapture.capture);
    try std.testing.expectEqual(@as(usize, 0), SlowCapture.calls.load(.seq_cst));
    try std.testing.expectEqual(@as(?capture_policy.Reason, .cancelled), outcome.reason);
}

test "a capture begun after the turn's cancel saves cancelled without capturing" {
    if (!supported) return error.SkipZigTest;
    var t: TestSession = undefined;
    try t.init();
    defer t.deinit();
    var cancel: std.atomic.Value(bool) = .init(true);
    var context = t.context();
    context.cancel = &cancel;
    var lock: std.Io.Mutex = .init;
    var captures: TurnCapture = .{};
    defer captures.deinit();
    captures.begin(context, true);
    const turn = captures.current.?;
    record(context, turn, .start, &lock, null, null);
    try std.testing.expectEqual(@as(usize, 1), t.session.captures.items.len);
    const saved = t.session.captures.items[0].data;
    try std.testing.expect(std.mem.find(u8, saved, "\"reason\":\"cancelled\"") != null);
    try std.testing.expect(std.mem.find(u8, saved, "\"status\":\"unavailable\"") != null);
    // Nothing reached fx's store.
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const captures_dir = try std.Io.Dir.path.join(arena, &.{ try profile_paths.rootDir(arena, t.home), "captures" });
    try std.testing.expect(!capture_store.exists(std.testing.io, captures_dir));
}
