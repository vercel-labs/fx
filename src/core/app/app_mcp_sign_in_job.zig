//! The sign-in that `/mcp add` starts for the server it added, off the terminal's thread (`RULES.md` R2.1). Starting a
//! login hands a request to the MCP host's owner thread and waits until the owner has run it, which checks the
//! credential store and opens the browser's listener, so the terminal's thread would wait on another thread. The
//! start runs as one `std.Io` task. `app_mcp_runtime.State` owns it: it starts it from a pass of the loop, takes its
//! result on a later pass, and cancels and awaits it at exit (R3.9). What the login then does, signed in, a browser to
//! open, or failed, still reaches the transcript through the host's notices.

const std = @import("std");
const builtin = @import("builtin");
const io_mod = @import("../shared/io.zig");
const mcp_host = @import("../mcp_host/host.zig");

pub const Job = struct {
    /// The host the login starts on, leased by the caller until it takes the result.
    host: *mcp_host.Host,
    /// The server, owned by `std.heap.c_allocator`.
    name: []u8,
    open_browser: bool,
    /// How many reloads had landed when the job started; a later one makes its result stale.
    landed: u32,
    /// Set at exit: a login still queued at the owner ends without starting.
    cancel: std.atomic.Value(bool) = .init(false),
    /// Set by the job's task when it returns. The terminal's thread reads `result` only after this is set.
    done: std.atomic.Value(bool) = .init(false),
    result: anyerror!void = {},
    future: ?std.Io.Future(void) = null,
    /// Wakes the terminal's loop when the job ends, so its next pass takes the result at once.
    wake: ?*const fn () void = null,

    fn run(job: *Job) void {
        job.result = job.host.runtime.login(job.name, job.open_browser, &job.cancel);
        job.done.store(true, .release);
        if (job.wake) |wake| wake();
    }

    /// Starts the login. Takes `name` only when it returns the job.
    pub fn start(host: *mcp_host.Host, name: []u8, open_browser: bool, landed: u32, wake: ?*const fn () void) !*Job {
        const job = try std.heap.c_allocator.create(Job);
        errdefer std.heap.c_allocator.destroy(job);
        job.* = .{ .host = host, .name = name, .open_browser = open_browser, .landed = landed, .wake = wake };
        if (comptime builtin.single_threaded) {
            job.run();
        } else {
            job.future = try io_mod.getIo().concurrent(run, .{job});
        }
        return job;
    }

    pub fn finished(job: *const Job) bool {
        return job.done.load(.acquire);
    }

    /// Awaits the task and frees the job, but not the lease on `host`. Once it returns, the task has ended.
    pub fn finish(job: *Job) void {
        if (job.future) |*future| future.await(io_mod.getIo());
        std.heap.c_allocator.free(job.name);
        std.heap.c_allocator.destroy(job);
    }

    /// At exit: a login still queued at the owner ends without starting, and one the owner runs ends with its step.
    pub fn cancelAndFinish(job: *Job) void {
        job.cancel.store(true, .release);
        job.finish();
    }
};
