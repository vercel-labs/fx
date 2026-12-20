//! `/skills install` off the terminal's thread (`RULES.md` H3). The command starts one job: an `std.Io` task that
//! clones the source when it is not a folder, then copies its skills into the skills folder. The tick shows the result
//! when it ends (`collectSkillsInstallFacts`). The job owns copies of all it reads. The clone has a time limit
//! (`clone_budget_ms`) and stops through the process door. Esc twice or Ctrl-C stops the running job, which then
//! says so (input_interrupt_runtime.zig `cancelActiveOperation`); a newer
//! install retires it instead, and a retired job's result is dropped once it ended. The App owns every job: the exit
//! cancels them and waits for them until its deadline, and the App's end cancels and awaits them (RULES D7).

const std = @import("std");
const builtin = @import("builtin");
const io_mod = @import("../shared/io.zig");
const debug_trace = @import("../shared/debug_trace.zig");
const input_loop_guard = @import("../shared/input_loop_guard.zig");
const skill_commands = @import("../skills/skill_commands.zig");

/// How long a job's clone may run before it is stopped.
const clone_budget_ms: i64 = 120_000;

/// How a job ended: the install's result, or the error that stopped it before it had one.
pub const Outcome = union(enum) {
    running,
    done: skill_commands.CommandResult,
    failed: anyerror,
};

const Job = struct {
    alloc: std.mem.Allocator,
    skills_dir: []u8,
    source: []u8,
    filter: ?[]u8,
    install_fn: skill_commands.InstallFn,
    /// On the awake clock.
    deadline_ms: i64,
    /// Set by Esc, a newer install, the exit, or the App's end.
    cancel: std.atomic.Value(bool) = .init(false),
    /// Set by the job's task when it returns. The terminal's thread reads `outcome` only after this is set.
    done: std.atomic.Value(bool) = .init(false),
    /// Set with `done`, for a wait with a deadline: a task's await has none, so the exit waits on this until its
    /// handover deadline.
    ended: std.Io.Event = .unset,
    outcome: Outcome = .running,
    future: ?std.Io.Future(void) = null,
    /// The next job on `State.retired`.
    next: ?*Job = null,

    fn create(alloc: std.mem.Allocator, install_fn: skill_commands.InstallFn, skills_dir: []const u8, install: skill_commands.InstallCommand) !*Job {
        const owned_dir = try alloc.dupe(u8, skills_dir);
        errdefer alloc.free(owned_dir);
        const source = try alloc.dupe(u8, install.source);
        errdefer alloc.free(source);
        const filter = if (install.filter) |value| try alloc.dupe(u8, value) else null;
        errdefer if (filter) |value| alloc.free(value);
        const job = try alloc.create(Job);
        job.* = .{
            .alloc = alloc,
            .skills_dir = owned_dir,
            .source = source,
            .filter = filter,
            .install_fn = install_fn,
            .deadline_ms = io_mod.awakeMilliTimestamp() + clone_budget_ms,
        };
        return job;
    }

    /// The job's task: the install writes `outcome`, then `done` tells the terminal's thread it may read it.
    fn run(self: *Job, copy_mutex: *std.Io.Mutex) void {
        defer {
            self.done.store(true, .release);
            self.ended.set(io_mod.getIo());
        }
        const result = self.install_fn(self.alloc, self.skills_dir, .{ .source = self.source, .filter = self.filter }, .{
            .cancel = &self.cancel,
            .deadline_ms = self.deadline_ms,
            .copy_mutex = copy_mutex,
        });
        self.outcome = if (result) |value| .{ .done = value } else |err| .{ .failed = err };
    }

    /// Awaits the ended task, as a finished wait.
    fn awaitEnded(self: *Job) void {
        const future = &(self.future orelse return);
        const finished_wait = input_loop_guard.beginFinishedWait(self.done.load(.acquire));
        future.await(io_mod.getIo());
        finished_wait.end();
        self.future = null;
    }

    fn destroy(self: *Job) void {
        switch (self.outcome) {
            .done => |*result| result.deinit(self.alloc),
            .running, .failed => {},
        }
        self.alloc.free(self.skills_dir);
        self.alloc.free(self.source);
        if (self.filter) |value| self.alloc.free(value);
        self.alloc.destroy(self);
    }
};

pub const State = struct {
    /// The job whose result the tick shows, running or ended. Only the terminal's thread sets it.
    job: ?*Job = null,
    /// Jobs a newer install stopped, which may still run. Each is freed once it ended (`reapRetired`), and its
    /// result is dropped.
    retired: ?*Job = null,
    /// One install at a time copies into the skills folder.
    copy_mutex: std.Io.Mutex = .init,

    /// Starts a job that installs `install` into `skills_dir` with `install_fn`, as an `std.Io` task. A job that
    /// runs already is stopped and retired: only the newest install's result shows. The job copies what it reads.
    pub fn start(
        self: *State,
        alloc: std.mem.Allocator,
        install_fn: skill_commands.InstallFn,
        skills_dir: []const u8,
        install: skill_commands.InstallCommand,
    ) !void {
        self.reapRetired();
        const job = try Job.create(alloc, install_fn, skills_dir, install);
        if (comptime builtin.single_threaded) {
            // No thread to run it on: the install runs here. Such a build starts no child process.
            job.run(&self.copy_mutex);
        } else {
            job.future = io_mod.getIo().concurrent(Job.run, .{ job, &self.copy_mutex }) catch |err| {
                job.destroy();
                return err;
            };
        }
        if (self.job) |older| self.retire(older);
        self.job = job;
    }

    fn retire(self: *State, job: *Job) void {
        job.cancel.store(true, .release);
        debug_trace.logf("skills", "skill install retired reason=newer_install", .{});
        job.next = self.retired;
        self.retired = job;
    }

    /// Whether a job runs, or has a result the tick has not shown yet.
    pub fn running(self: *const State) bool {
        return self.job != null;
    }

    /// The ended job's outcome, or null while it runs. Valid until `finish`.
    pub fn finished(self: *const State) ?*const Outcome {
        const job = self.job orelse return null;
        if (!job.done.load(.acquire)) return null;
        return &job.outcome;
    }

    /// Frees the ended job. Call it after its result has been shown.
    pub fn finish(self: *State) void {
        const job = self.job orelse return;
        job.awaitEnded();
        self.job = null;
        job.destroy();
    }

    /// Frees each retired job that ended, and drops its result.
    pub fn reapRetired(self: *State) void {
        var link = &self.retired;
        while (link.*) |job| {
            if (!job.done.load(.acquire)) {
                link = &job.next;
                continue;
            }
            link.* = job.next;
            job.awaitEnded();
            debug_trace.logf("skills", "skill install result dropped reason=retired", .{});
            job.destroy();
        }
    }

    /// Whether a job runs that `cancel` can stop, so Esc and Ctrl-C count it as active work.
    pub fn cancelable(self: *const State) bool {
        const job = self.job orelse return false;
        return !job.done.load(.acquire) and !job.cancel.load(.acquire);
    }

    /// Esc twice or Ctrl-C: asks the running job to stop, without waiting for it. It stops its clone, copies
    /// nothing from then on, and its result says it stopped. Returns whether a job was running.
    pub fn cancel(self: *State) bool {
        const job = self.job orelse return false;
        if (job.done.load(.acquire)) return false;
        if (job.cancel.swap(true, .acq_rel)) return false;
        debug_trace.logf("skills", "skill install cancelled reason=interrupt", .{});
        return true;
    }

    fn cancelAll(self: *State) void {
        if (self.job) |job| job.cancel.store(true, .release);
        var retired = self.retired;
        while (retired) |job| : (retired = job.next) job.cancel.store(true, .release);
    }

    /// The process's exit: cancels every job, waits for each until `deadline_ms` on the awake clock, and frees
    /// nothing, since the process ends next. A job that ended by then is joined. One that has not is left to the
    /// exit: its clone stops with every other child (`process_group.stopEvery`), and the close latch holds its copy,
    /// so it changes no skill (RULES D7, `tests/tla/tui_close/TuiClose.tla` ExitWithinBudget).
    pub fn leaveForExit(self: *State, deadline_ms: i64) void {
        self.cancelAll();
        if (self.job) |job| leaveJobForExit(job, deadline_ms);
        var retired = self.retired;
        while (retired) |job| : (retired = job.next) leaveJobForExit(job, deadline_ms);
    }

    fn leaveJobForExit(job: *Job, deadline_ms: i64) void {
        const io = io_mod.getIo();
        while (!job.done.load(.acquire)) {
            const remaining_ms = deadline_ms - io_mod.awakeMilliTimestamp();
            if (remaining_ms <= 0) {
                debug_trace.logf("shutdown", "event=skills_install_left reason=exit_deadline", .{});
                return;
            }
            job.ended.waitTimeout(io, .{ .duration = .{ .raw = .fromMilliseconds(remaining_ms), .clock = .awake } }) catch |err| switch (err) {
                error.Timeout => {},
                error.Canceled => {
                    io.recancel();
                    debug_trace.logf("shutdown", "event=skills_install_left reason=exit_canceled", .{});
                    return;
                },
            };
        }
        job.awaitEnded();
    }

    /// The App's end, off the input loop: cancels every job and awaits it. A cancelled clone stops within its next
    /// look at the cancel.
    pub fn deinit(self: *State) void {
        self.cancelAll();
        if (self.job) |job| {
            if (job.future) |*future| future.await(io_mod.getIo());
            job.future = null;
            job.destroy();
            self.job = null;
        }
        while (self.retired) |job| {
            self.retired = job.next;
            if (job.future) |*future| future.await(io_mod.getIo());
            job.future = null;
            job.destroy();
        }
    }
};
