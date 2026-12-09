//! The MCP config's reload off the terminal's thread (`RULES.md` R2.1). A reload reads the config files and pins the
//! installed mods, and a pin that another fx's mod command holds waits up to `pins.default_lock_deadline_ms`. Only then
//! does it hand the config to the host's owner thread. The reload runs as one `std.Io` task, so neither the terminal's
//! thread nor the owner thread, which runs the servers' calls, waits on the files or the pins. One reload runs at a
//! time. `app_mcp_runtime.State` owns it: it starts it, takes its outcome on a later pass of the loop, and cancels and
//! awaits it at exit (R3.9).

const std = @import("std");
const builtin = @import("builtin");
const io_mod = @import("../shared/io.zig");
const debug_trace = @import("../shared/debug_trace.zig");
const mcp_host = @import("../mcp_host/host.zig");
const tool_dispatch = @import("../tooling/tool_dispatch.zig");

/// What a reload loads with: the host's load function and its arguments. The caller keeps `extras.reuse` leased until
/// it takes the outcome.
pub const Request = struct {
    load: mcp_host.LoadFn,
    workspace_root: []const u8,
    registry: tool_dispatch.Registry,
    extras: mcp_host.Extras,
};

/// How a reload ended.
pub const Outcome = union(enum) {
    /// The host that serves the new config: `extras.reuse` itself when it took the config in place, another host, or
    /// null when no server is left.
    loaded: ?*mcp_host.Host,
    /// The config could not be loaded, and the current servers stay.
    failed: anyerror,
    /// A cancel came before the reload changed any host.
    cancelled,
};

const Job = struct {
    alloc: std.mem.Allocator,
    /// Its `workspace_root` is the job's own copy.
    request: Request,
    /// Set by `State.cancel`. The load reads it after it read the config, before it changes a host.
    cancel: std.atomic.Value(bool) = .init(false),
    /// Set by the job's task when it returns. The terminal's thread reads `outcome` only after this is set.
    done: std.atomic.Value(bool) = .init(false),
    outcome: Outcome = .cancelled,
    future: ?std.Io.Future(void) = null,

    fn run(self: *Job) void {
        defer self.done.store(true, .release);
        self.outcome = self.load();
    }

    fn load(self: *Job) Outcome {
        if (self.cancel.load(.acquire)) return .cancelled;
        var extras = self.request.extras;
        extras.cancel = &self.cancel;
        const next = self.request.load(self.alloc, self.request.workspace_root, self.request.registry, extras) catch |err| {
            if (err == error.Canceled) return .cancelled;
            return .{ .failed = err };
        };
        return .{ .loaded = next };
    }

    fn destroy(self: *Job) void {
        self.alloc.free(self.request.workspace_root);
        self.alloc.destroy(self);
    }
};

pub const State = struct {
    /// The running or finished reload, or null. Only the terminal's thread sets it.
    job: ?*Job = null,

    /// Starts a reload as an `std.Io` task. One runs at a time: the caller waits for `finished` before it starts
    /// another. `alloc` must be thread-safe; the load builds a new host with it.
    pub fn start(self: *State, alloc: std.mem.Allocator, request: Request) !void {
        std.debug.assert(self.job == null);
        const job = try alloc.create(Job);
        errdefer alloc.destroy(job);
        job.* = .{ .alloc = alloc, .request = request };
        job.request.workspace_root = try alloc.dupe(u8, request.workspace_root);
        errdefer alloc.free(job.request.workspace_root);
        if (comptime builtin.single_threaded) {
            // No thread to run it on: the reload runs here.
            job.run();
        } else {
            job.future = try io_mod.getIo().concurrent(Job.run, .{job});
        }
        self.job = job;
    }

    /// Whether a reload runs, or has an outcome the loop has not taken yet.
    pub fn running(self: *const State) bool {
        return self.job != null;
    }

    /// The finished reload's outcome, or null while it runs. Valid until `finish`.
    pub fn finished(self: *const State) ?Outcome {
        const job = self.job orelse return null;
        if (!job.done.load(.acquire)) return null;
        return job.outcome;
    }

    /// Test only: waits until the running reload has ended, so `finished` has its outcome.
    pub fn awaitForTest(self: *State) void {
        const job = self.job orelse return;
        if (job.future) |*future| future.await(io_mod.getIo());
        job.future = null;
    }

    /// Awaits the reload and frees it, after its outcome was taken.
    pub fn finish(self: *State) void {
        const job = self.job orelse return;
        if (job.future) |*future| future.await(io_mod.getIo());
        self.job = null;
        job.destroy();
    }

    /// Asks a running reload to stop, without waiting for it: once it has read the config, it changes no host.
    /// `cancelAndAwait` ends a wait for a busy pin and awaits it.
    pub fn cancel(self: *State) void {
        const job = self.job orelse return;
        if (job.cancel.swap(true, .acq_rel) or job.done.load(.acquire)) return;
        debug_trace.logf("shutdown", "event=mcp_reload_cancel", .{});
    }

    /// At exit: cancels the reload and awaits it. The task's cancel ends a wait for a busy pin at once
    /// (`pins.acquireSharedWithDeadline`), so exit waits for no pin. Returns how it ended, or null when none ran,
    /// so the caller can stop a host it built that nobody took.
    pub fn cancelAndAwait(self: *State) ?Outcome {
        const job = self.job orelse return null;
        self.cancel();
        if (job.future) |*future| future.cancel(io_mod.getIo());
        job.future = null;
        const outcome = job.outcome;
        self.job = null;
        job.destroy();
        return outcome;
    }
};

// --- tests ---

const testing = std.testing;

/// A load that waits until the test lets it go or the reload is cancelled, as a busy pin does.
const HeldLoad = struct {
    var release: std.atomic.Value(u32) = .init(0);
    var started: std.atomic.Value(u32) = .init(0);
    var fails: bool = false;
    var saw_cancel: std.atomic.Value(bool) = .init(false);

    fn reset() void {
        release.store(0, .release);
        started.store(0, .release);
        fails = false;
        saw_cancel.store(false, .release);
    }

    fn load(_: std.mem.Allocator, _: []const u8, _: tool_dispatch.Registry, extras: mcp_host.Extras) anyerror!?*mcp_host.Host {
        started.store(1, .release);
        io_mod.getIo().futexWake(u32, &started.raw, 1);
        while (release.load(.acquire) == 0) {
            io_mod.getIo().futexWait(u32, &release.raw, 0) catch |err| switch (err) {
                // As a busy pin's wait ends on the task's cancel, then reads the flag.
                error.Canceled => break,
            };
        }
        if (extras.cancel) |flag| if (flag.load(.acquire)) {
            saw_cancel.store(true, .release);
            return error.Canceled;
        };
        if (fails) return error.FileNotFound;
        return null;
    }

    fn waitStarted() !void {
        while (started.load(.acquire) == 0) try io_mod.getIo().futexWait(u32, &started.raw, 0);
    }

    fn letGo() void {
        release.store(1, .release);
        io_mod.getIo().futexWake(u32, &release.raw, 1);
    }
};

fn heldRequest() Request {
    return .{ .load = HeldLoad.load, .workspace_root = "/w", .registry = .{}, .extras = .{} };
}

test "a reload runs as a task: nothing waits for it, and its outcome is there once it ends" {
    HeldLoad.reset();
    var state: State = .{};
    try state.start(testing.allocator, heldRequest());
    try HeldLoad.waitStarted();
    // The load waits, and the caller goes on.
    try testing.expect(state.running());
    try testing.expectEqual(@as(?Outcome, null), state.finished());
    HeldLoad.letGo();
    if (state.job.?.future) |*future| future.await(io_mod.getIo());
    state.job.?.future = null;
    try testing.expect(state.finished().? == .loaded);
    state.finish();
    try testing.expect(!state.running());
}

test "a reload that fails to load says why, and changes no host" {
    HeldLoad.reset();
    HeldLoad.fails = true;
    HeldLoad.letGo();
    var state: State = .{};
    try state.start(testing.allocator, heldRequest());
    if (state.job.?.future) |*future| future.await(io_mod.getIo());
    state.job.?.future = null;
    const outcome = state.finished().?;
    try testing.expect(outcome == .failed);
    try testing.expectEqual(error.FileNotFound, outcome.failed);
    state.finish();
}

test "at exit, a reload that waits is cancelled and awaited at once, and applies nothing" {
    HeldLoad.reset();
    var state: State = .{};
    try state.start(testing.allocator, heldRequest());
    try HeldLoad.waitStarted();
    // Nothing lets the load go: only the cancel ends its wait.
    const outcome = state.cancelAndAwait().?;
    try testing.expect(outcome == .cancelled);
    try testing.expect(HeldLoad.saw_cancel.load(.acquire));
    try testing.expect(!state.running());
    try testing.expectEqual(@as(?Outcome, null), state.cancelAndAwait());
}
