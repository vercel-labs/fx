//! The sign-in that `/mcp add` starts for the server it added, off the terminal's thread (`RULES.md` H3). Starting a
//! login hands a request to the MCP host's owner thread and waits until the owner has run it, which checks the
//! credential store and opens the browser's listener, so the terminal's thread would wait on another thread. The
//! start runs as one `std.Io` task. `app_mcp_runtime.State` owns it: it starts it from a pass of the loop, takes its
//! result on a later pass, and cancels and awaits it at exit (RULES D7). What the login then does, signed in, a browser to
//! open, or failed, still reaches the transcript through the host's notices.

const std = @import("std");
const builtin = @import("builtin");
const io_mod = @import("../shared/io.zig");
const mcp_host = @import("../mcp_host/host.zig");

pub const Job = struct {
    /// Owns the job and `name`.
    alloc: std.mem.Allocator,
    /// The host the login starts on, leased by the caller until it takes the result.
    host: *mcp_host.Host,
    /// The server, owned by `alloc`.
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

    /// Starts the login. Takes `name`, which `alloc` owns, only when it returns the job.
    pub fn start(alloc: std.mem.Allocator, host: *mcp_host.Host, name: []u8, open_browser: bool, landed: u32, wake: ?*const fn () void) !*Job {
        const job = try alloc.create(Job);
        errdefer alloc.destroy(job);
        job.* = .{ .alloc = alloc, .host = host, .name = name, .open_browser = open_browser, .landed = landed, .wake = wake };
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
        const alloc = job.alloc;
        alloc.free(job.name);
        alloc.destroy(job);
    }

    /// At exit: a login still queued at the owner ends without starting, and one the owner runs ends with its step.
    pub fn cancelAndFinish(job: *Job) void {
        job.cancel.store(true, .release);
        job.finish();
    }
};

const fake_server = @import("../mcp_host/fake_server.zig");
const testing_allocator = @import("../shared/testing_allocator.zig");

test "an MCP sign-in job allocates from the allocator it is given and frees its name with it" {
    var f: fake_server.Fixture = undefined;
    try f.init();
    defer f.deinit();
    const host = try mcp_host.Host.create(std.testing.allocator, std.testing.io, &.{}, &f.inherited, f.options(), .{});
    defer host.destroy();

    // The name is the first allocation, so the job's own is the one that fails.
    var failing = std.testing.FailingAllocator.init(testing_allocator.no_resize, .{ .fail_index = 1 });
    const unstarted_name = try failing.allocator().dupe(u8, "web");
    try std.testing.expectError(error.OutOfMemory, Job.start(failing.allocator(), host, unstarted_name, false, 0, null));
    failing.allocator().free(unstarted_name);
    try std.testing.expectEqual(failing.allocated_bytes, failing.freed_bytes);

    const name = try std.testing.allocator.dupe(u8, "web");
    const job = try Job.start(std.testing.allocator, host, name, false, 0, null);
    job.finish();
}
