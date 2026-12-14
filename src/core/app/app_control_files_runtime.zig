//! The control-file guard's check between tool steps in the terminal. While a process of fx's agent still runs, such as
//! a background shell job, a write it makes to a control file is put back soon after, not only at the agent's next
//! step. The check reads and may write files, so it runs as one `std.Io` task off the UI thread (`RULES.md` R2.1), as
//! `/trust` runs its step (app_folder_trust_runtime.zig): at most one at a time, and the tick shows what it found. The
//! App owns the state, and `deinit` awaits a running check on exit (R3.9).

const std = @import("std");
const builtin = @import("builtin");
const io_mod = @import("../shared/io.zig");
const input_loop_guard = @import("../shared/input_loop_guard.zig");
const debug_trace = @import("../shared/debug_trace.zig");
const process_group = @import("../shared/process_group.zig");
const control_files = @import("../control_files/control_files.zig");

/// The least time between the starts of two checks, so a long background job costs a few file reads a second, not
/// one check per frame.
const check_interval_ms: i64 = 1000;

/// One check off the UI thread. Its notices live in its arena until the tick shows them.
const Job = struct {
    arena: std.heap.ArenaAllocator,
    outcome: control_files.Outcome = .{},
    /// Set by the task when it returns. The UI thread reads `outcome` only after this is set.
    done: std.atomic.Value(bool) = .init(false),
    /// The task that runs the check. `finish` awaits it.
    future: ?std.Io.Future(void) = null,

    fn create() !*Job {
        const job = try std.heap.c_allocator.create(Job);
        job.* = .{ .arena = .init(std.heap.c_allocator) };
        return job;
    }

    fn run(self: *Job) void {
        defer self.done.store(true, .release);
        self.outcome = control_files.check(self.arena.allocator(), .idle_tick);
    }

    fn destroy(self: *Job) void {
        self.arena.deinit();
        std.heap.c_allocator.destroy(self);
    }
};

pub const State = struct {
    /// The running or finished check, or null. Only the UI thread sets it.
    job: ?*Job = null,
    last_start_ms: i64 = 0,
    /// What a guard decision on the agent's thread asks the UI thread to derive again: bits 0-7 are the
    /// `control_files.Applied` set, bits 8-15 what of it the person's own "keep" changed, and bit 16 says the launch's
    /// `--permission-mode` pins the mode for the session. One machine word with no padding, because the app's check
    /// reads every word of it (main.zig `checkNoPointerIntoInitLocal`), and wasm32 has no 64-bit atomics.
    reapply: std.atomic.Value(usize) = .init(0),

    const kept_shift = 8;
    const pinned_bit: usize = 1 << 16;

    pub fn pinMode(self: *State) void {
        _ = self.reapply.fetchOr(pinned_bit, .acq_rel);
    }

    /// From the agent's thread: the tick derives `reapply` again.
    pub fn requestReapply(self: *State, reapply: control_files.AppliedSet, person_kept: control_files.AppliedSet) void {
        _ = self.reapply.fetchOr(@as(usize, reapply.bits.mask) | (@as(usize, person_kept.bits.mask) << kept_shift), .acq_rel);
    }

    fn takeReapply(self: *State) ?struct { reapply: control_files.AppliedSet, person_kept: control_files.AppliedSet, mode_pinned: bool } {
        const old = self.reapply.fetchAnd(pinned_bit, .acq_rel);
        if (old & 0xff == 0) return null;
        return .{
            .reapply = appliedSet(@truncate(old)),
            .person_kept = appliedSet(@truncate(old >> kept_shift)),
            .mode_pinned = old & pinned_bit != 0,
        };
    }

    /// Exit: awaits a running check, which reads a few small files, then frees it.
    pub fn deinit(self: *State) void {
        if (self.job) |job| self.finish(job);
    }

    fn start(self: *State) !void {
        if (comptime builtin.single_threaded) return error.ThreadsUnsupported;
        const job = try Job.create();
        job.future = io_mod.getIo().concurrent(Job.run, .{job}) catch |err| {
            job.destroy();
            return err;
        };
        self.job = job;
    }

    fn finished(self: *const State) ?*Job {
        const job = self.job orelse return null;
        if (!job.done.load(.acquire)) return null;
        return job;
    }

    fn finish(self: *State, job: *Job) void {
        if (job.future) |*future| {
            // The tick finishes only a job that set `done` as its last step, so this wait returns at once on the input
            // loop (`RULES.md` R2.1); the exit's wait on a check that still runs is reported as any other.
            const finished_wait = input_loop_guard.beginFinishedWait(job.done.load(.acquire));
            defer finished_wait.end();
            future.await(io_mod.getIo());
        }
        self.job = null;
        job.destroy();
    }
};

/// The tick: shows the notices of a finished check, then starts the next one while the guard runs and a process of
/// the agent's lives. Returns whether it showed a notice, so the caller draws again.
pub fn tick(app: anytype, state: *State) !bool {
    var shown = try collect(app, state);
    if (state.takeReapply()) |taken| {
        if (comptime @hasDecl(@TypeOf(app.*), "reapplyControlFiles")) app.reapplyControlFiles(taken.reapply, taken.person_kept, taken.mode_pinned);
        shown = true;
    }
    if (state.job != null) return shown;
    if (!control_files.running() or process_group.liveAgentChildren() == 0) return shown;
    const now_ms = io_mod.milliTimestamp();
    if (now_ms - state.last_start_ms < check_interval_ms) return shown;
    state.last_start_ms = now_ms;
    state.start() catch |err| {
        debug_trace.logf("control_files", "idle check not started err={s}", .{@errorName(err)});
    };
    return shown;
}

fn appliedSet(mask: u8) control_files.AppliedSet {
    var set: control_files.AppliedSet = .empty;
    set.bits.mask = @truncate(mask);
    return set;
}

fn collect(app: anytype, state: *State) !bool {
    const job = state.finished() orelse return false;
    defer state.finish(job);
    // A process of the agent's lived for this check, so the guard puts a change back and asks nothing. The tick has no
    // prompt to show a question in, so one is only traced.
    if (job.outcome.questions.len > 0) {
        debug_trace.logf("control_files", "idle check questions left for the turn start count={d}", .{job.outcome.questions.len});
    }
    for (job.outcome.notices) |notice| {
        // No topic label: the text names the file.
        try app.writeDomainNotice(.{ .topic = "", .tone = .warning, .body = notice.text }, true);
    }
    return job.outcome.notices.len > 0;
}

const testing = std.testing;

const TestApp = struct {
    notices: usize = 0,
    reapplied: control_files.AppliedSet = .empty,
    kept: control_files.AppliedSet = .empty,
    pinned: bool = false,

    pub fn writeDomainNotice(self: *TestApp, _: anytype, _: bool) !void {
        self.notices += 1;
    }

    pub fn reapplyControlFiles(self: *TestApp, reapply: control_files.AppliedSet, person_kept: control_files.AppliedSet, mode_pinned: bool) void {
        self.reapplied.setUnion(reapply);
        self.kept.setUnion(person_kept);
        self.pinned = mode_pinned;
    }
};

test "what a guard decision on the agent's thread asks for is derived again on the next tick, once" {
    var app: TestApp = .{};
    var state: State = .{};
    defer state.deinit();
    state.pinMode();
    state.requestReapply(.initOne(.permission_mode), .initOne(.permission_mode));
    state.requestReapply(.initOne(.mcp_servers), .empty);
    try testing.expect(try tick(&app, &state));
    try testing.expect(app.reapplied.contains(.permission_mode) and app.reapplied.contains(.mcp_servers));
    try testing.expect(app.kept.contains(.permission_mode) and !app.kept.contains(.mcp_servers));
    try testing.expect(app.pinned);
    app.reapplied = .empty;
    _ = try tick(&app, &state);
    try testing.expectEqual(@as(usize, 0), app.reapplied.count());
}

test "the idle check starts nothing without a guard or an agent process, and exit frees nothing" {
    var app: TestApp = .{};
    var state: State = .{};
    defer state.deinit();
    try testing.expect(!try tick(&app, &state));
    try testing.expect(state.job == null);
    try testing.expectEqual(@as(usize, 0), app.notices);
}
