//! The MCP config's reload off the terminal's thread (`RULES.md` H3). A reload reads the config files and pins the
//! installed mods, and a pin that another fx's mod command holds waits up to `pins.default_lock_deadline_ms`. Only then
//! does it hand the config to the host's owner thread. The reload runs as one `std.Io` task, so neither the terminal's
//! thread nor the owner thread, which runs the servers' calls, waits on the files or the pins. One reload runs at a
//! time. `app_mcp_runtime.State` owns it: it starts it, lets it change the host, takes its outcome on a later pass of
//! the loop, and cancels and awaits it at exit (RULES D7). The model is `tests/tla/mcp_host/ConfigEdit.tla` (`Reload`).

const std = @import("std");
const builtin = @import("builtin");
const io_mod = @import("../shared/io.zig");
const debug_trace = @import("../shared/debug_trace.zig");
const mcp_host = @import("../mcp_host/host.zig");
const tool_dispatch = @import("../tooling/tool_dispatch.zig");

/// When a reload may change the host, once it has read the config.
pub const Changes = enum {
    /// At once, as for a `/mcp` command or the menu.
    now,
    /// Only while no turn runs: a reload a prompt started waits at its hook while one does, so a turn keeps the
    /// servers it started with. The terminal's thread opens and closes the gate (`State.gate`).
    between_turns,
};

/// What a reload loads with: the host's load function and its arguments. The caller keeps `extras.reuse` leased until
/// it takes the outcome.
pub const Request = struct {
    load: mcp_host.LoadFn,
    workspace_root: []const u8,
    registry: tool_dispatch.Registry,
    extras: mcp_host.Extras,
    changes: Changes = .now,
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

/// The values of `Job.gate`. One word holds the go-ahead, the cancel, and whether the load went on, so a wake is never
/// lost, and a close of the gate never comes after the load began to change the host.
const gate_wait: u32 = 0;
const gate_go: u32 = 1;
const gate_cancelled: u32 = 2;
const gate_passed: u32 = 3;

const Job = struct {
    alloc: std.mem.Allocator,
    /// Its `workspace_root` is the job's own copy.
    request: Request,
    /// Whether the load may change the host (`gate_go`), waits (`gate_wait`), must stop (`gate_cancelled`), or went on
    /// to change it (`gate_passed`). The terminal's thread sets the first three; the load reads it after it read the
    /// config, and sets `gate_passed` as it goes on.
    gate: std.atomic.Value(u32),
    /// Set by the job's task when it returns. The terminal's thread reads `outcome` only after this is set.
    done: std.atomic.Value(bool) = .init(false),
    outcome: Outcome = .cancelled,
    /// The stamp the load wrote of the config it read (`Extras.read_stamp`), or null when it did not read it.
    read_stamp: ?u64 = null,
    future: ?std.Io.Future(void) = null,
    /// `State.wake` when the job started.
    wake: ?*const fn () void = null,

    fn run(self: *Job) void {
        self.outcome = self.load();
        self.done.store(true, .release);
        if (self.wake) |wake| wake();
    }

    fn load(self: *Job) Outcome {
        if (self.gate.load(.acquire) == gate_cancelled) return .cancelled;
        var extras = self.request.extras;
        extras.before_change = .{ .context = self, .wait = beforeChange };
        // The load stamps the bytes it read, also when it then fails on them, so a config that does not load warns
        // once for these bytes, not at every check.
        extras.read_stamp = &self.read_stamp;
        const next = self.request.load(self.alloc, self.request.workspace_root, self.request.registry, extras) catch |err| {
            if (err == error.Canceled) return .cancelled;
            return .{ .failed = err };
        };
        return .{ .loaded = next };
    }

    /// The load's hook: waits until the host may change, and fails once fx closes. The task's cancel also ends the
    /// wait.
    fn beforeChange(context: *anyopaque) error{Canceled}!void {
        const self: *Job = @ptrCast(@alignCast(context));
        if (self.gate.load(.acquire) == gate_wait) debug_trace.logf("mcp", "MCP config reload read; it changes the host once no turn runs", .{});
        while (true) switch (self.gate.load(.acquire)) {
            gate_go => if (self.gate.cmpxchgStrong(gate_go, gate_passed, .acq_rel, .acquire) == null) return,
            gate_cancelled => return error.Canceled,
            gate_passed => return,
            else => io_mod.getIo().futexWait(u32, &self.gate.raw, gate_wait) catch return error.Canceled,
        };
    }

    fn destroy(self: *Job) void {
        self.alloc.free(self.request.workspace_root);
        self.alloc.destroy(self);
    }
};

pub const State = struct {
    /// The running or finished reload, or null. Only the terminal's thread sets it.
    job: ?*Job = null,
    /// Set by the first `cancel`: fx closes, and no reload starts from then on.
    stopped: bool = false,
    /// The running reload changes the host at once: it was started so, or a person asked for MCP since.
    now: bool = false,
    /// Wakes the terminal's loop once a reload ends, so its next pass takes the outcome at once, not at its next
    /// idle poll. Called on the reload's task.
    wake: ?*const fn () void = null,

    /// Starts a reload as an `std.Io` task. One runs at a time: the caller waits for `finished` before it starts
    /// another. `alloc` must be thread-safe; the load builds a new host with it. After `cancel`, it starts none and
    /// returns `error.Canceled`.
    pub fn start(self: *State, alloc: std.mem.Allocator, request: Request) !void {
        std.debug.assert(self.job == null);
        if (self.stopped) return error.Canceled;
        const job = try alloc.create(Job);
        errdefer alloc.destroy(job);
        // Without a thread the load runs here, so it must not wait for a go-ahead only this thread can give.
        const go = request.changes == .now or builtin.single_threaded;
        job.* = .{ .alloc = alloc, .request = request, .gate = .init(if (go) gate_go else gate_wait), .wake = self.wake };
        job.request.workspace_root = try alloc.dupe(u8, request.workspace_root);
        errdefer alloc.free(job.request.workspace_root);
        self.now = go;
        if (comptime builtin.single_threaded) {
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

    /// Each pass of the loop: a reload a prompt started may change the host only while no turn runs. The gate opens when none runs and closes when one does, unless the load already went on or a
    /// person asked for MCP (`changeNow`).
    pub fn gate(self: *State, no_turn: bool) void {
        const job = self.job orelse return;
        if (no_turn) {
            if (job.gate.cmpxchgStrong(gate_wait, gate_go, .acq_rel, .acquire) == null) io_mod.getIo().futexWake(u32, &job.gate.raw, 1);
        } else if (!self.now) {
            _ = job.gate.cmpxchgStrong(gate_go, gate_wait, .acq_rel, .acquire);
        }
    }

    /// Right before a prompt's turn starts while the reload still runs: closes the gate, so a reload that waits for
    /// no turn changes the host only after the turn. False while the load is changing the host, since it passed the
    /// gate: the prompt waits for it, so no turn starts on servers that change under it.
    pub fn closeForTurn(self: *State) bool {
        const job = self.job orelse return true;
        if (self.now) return job.gate.load(.acquire) != gate_passed;
        const seen = job.gate.cmpxchgStrong(gate_go, gate_wait, .acq_rel, .acquire) orelse return true;
        return seen != gate_passed;
    }

    /// A person asked for MCP, such as with `/mcp`: the running reload changes the host at once, even while a turn runs.
    pub fn changeNow(self: *State) void {
        if (self.job == null) return;
        self.now = true;
        self.gate(true);
    }

    /// The finished reload's outcome, or null while it runs. Valid until `finish`.
    pub fn finished(self: *const State) ?Outcome {
        const job = self.job orelse return null;
        if (!job.done.load(.acquire)) return null;
        return job.outcome;
    }

    /// The stamp the finished reload's load wrote of the config it read, or null when it did not read it. Valid
    /// until `finish`.
    pub fn readStamp(self: *const State) ?u64 {
        const job = self.job orelse return null;
        if (!job.done.load(.acquire)) return null;
        return job.read_stamp;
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

    /// At the start of exit: no reload starts from now on, and a running one changes no host once it has read the
    /// config. It does not wait; `cancelAndAwait` ends a wait for a busy pin and awaits the reload.
    pub fn cancel(self: *State) void {
        self.stopped = true;
        const job = self.job orelse return;
        if (job.gate.swap(gate_cancelled, .acq_rel) == gate_cancelled or job.done.load(.acquire)) return;
        io_mod.getIo().futexWake(u32, &job.gate.raw, 1);
        debug_trace.logf("shutdown", "event=mcp_reload_cancel", .{});
    }

    /// At exit: cancels the reload and awaits it. The task's cancel ends a wait for a busy pin at once
    /// (`pins.acquireSharedWithDeadline`), so exit waits for no pin. Returns how it ended, or null when none ran,
    /// so the caller can stop a host it built that nobody took.
    pub fn cancelAndAwait(self: *State) ?Outcome {
        self.cancel();
        const job = self.job orelse return null;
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

/// A load that waits until the test lets it go or the reload is cancelled, as a busy pin does, then waits at the
/// hook as `builtins/mcp.zig` `loadHost` does before it changes a host.
const HeldLoad = struct {
    var release: std.atomic.Value(u32) = .init(0);
    var started: std.atomic.Value(u32) = .init(0);
    var read: std.atomic.Value(u32) = .init(0);
    var fails: bool = false;
    var saw_cancel: std.atomic.Value(bool) = .init(false);
    /// The stamp the load writes of what it read.
    const read_stamp: u64 = 0x5eed;

    fn reset() void {
        release.store(0, .release);
        started.store(0, .release);
        read.store(0, .release);
        fails = false;
        saw_cancel.store(false, .release);
    }

    fn load(_: std.mem.Allocator, _: []const u8, _: tool_dispatch.Registry, extras: mcp_host.Extras) anyerror!?*mcp_host.Host {
        started.store(1, .release);
        io_mod.getIo().futexWake(u32, &started.raw, 1);
        while (release.load(.acquire) == 0) {
            io_mod.getIo().futexWait(u32, &release.raw, 0) catch |err| switch (err) {
                // As a busy pin's wait ends on the task's cancel.
                error.Canceled => break,
            };
        }
        if (fails) return error.FileNotFound;
        if (extras.read_stamp) |out| out.* = read_stamp;
        read.store(1, .release);
        io_mod.getIo().futexWake(u32, &read.raw, 1);
        const hook = extras.before_change.?;
        hook.wait(hook.context) catch |err| {
            saw_cancel.store(true, .release);
            return err;
        };
        return null;
    }

    fn waitStarted() !void {
        while (started.load(.acquire) == 0) try io_mod.getIo().futexWait(u32, &started.raw, 0);
    }

    fn waitRead() !void {
        while (read.load(.acquire) == 0) try io_mod.getIo().futexWait(u32, &read.raw, 0);
    }

    fn letGo() void {
        release.store(1, .release);
        io_mod.getIo().futexWake(u32, &release.raw, 1);
    }
};

fn heldRequest(changes: Changes) Request {
    return .{ .load = HeldLoad.load, .workspace_root = "/w", .registry = .{}, .extras = .{}, .changes = changes };
}

test "a reload runs as a task: nothing waits for it, and its outcome is there once it ends" {
    HeldLoad.reset();
    var state: State = .{};
    try state.start(testing.allocator, heldRequest(.now));
    // The load waits, and the caller goes on.
    try testing.expect(state.running());
    try testing.expectEqual(@as(?Outcome, null), state.finished());
    HeldLoad.letGo();
    state.awaitForTest();
    try testing.expect(state.finished().? == .loaded);
    state.finish();
    try testing.expect(!state.running());
}

/// Counts the loop's wakes.
const Woken = struct {
    var count: std.atomic.Value(u32) = .init(0);

    fn wake() void {
        _ = count.fetchAdd(1, .acq_rel);
        io_mod.getIo().futexWake(u32, &count.raw, 1);
    }
};

test "a reload that ends wakes the terminal's loop, and its outcome is there by then" {
    HeldLoad.reset();
    Woken.count.store(0, .release);
    var state: State = .{ .wake = Woken.wake };
    try state.start(testing.allocator, heldRequest(.now));
    try HeldLoad.waitStarted();
    try testing.expectEqual(@as(u32, 0), Woken.count.load(.acquire));
    HeldLoad.letGo();
    // Only the wake is waited for, at most 10 seconds, so a reload that ends without one fails here, not hangs.
    var waits: usize = 0;
    while (Woken.count.load(.acquire) == 0 and waits < 1000) : (waits += 1) {
        // A timeout or a cancel only goes back to the check.
        io_mod.getIo().futexWaitTimeout(u32, &Woken.count.raw, 0, .{ .duration = .{ .raw = .fromMilliseconds(10), .clock = .awake } }) catch {};
    }
    try testing.expectEqual(@as(u32, 1), Woken.count.load(.acquire));
    try testing.expect(state.finished().? == .loaded);
    state.finish();
}

test "a reload a prompt started reads the config at once, and changes the host only once the gate opens" {
    HeldLoad.reset();
    HeldLoad.letGo();
    var state: State = .{};
    try state.start(testing.allocator, heldRequest(.between_turns));
    try HeldLoad.waitRead();
    // It has read the config and waits at the hook: no outcome yet, so no host changed.
    try testing.expectEqual(@as(?Outcome, null), state.finished());
    state.gate(true);
    state.awaitForTest();
    try testing.expect(state.finished().? == .loaded);
    try testing.expect(!HeldLoad.saw_cancel.load(.acquire));
    state.finish();
}

test "a gate opened while the reload waits on a pin closes again when a turn starts, unless a person asked for MCP" {
    HeldLoad.reset();
    var state: State = .{};
    try state.start(testing.allocator, heldRequest(.between_turns));
    try HeldLoad.waitStarted();
    // A pass with no turn opens the gate while the load still waits on a pin; then a prompt starts a turn.
    state.gate(true);
    state.gate(false);
    HeldLoad.letGo();
    try HeldLoad.waitRead();
    try testing.expectEqual(@as(?Outcome, null), state.finished());
    // During the turn a person opens /mcp, and the reload goes on; a later turn's pass leaves it so.
    state.changeNow();
    state.gate(false);
    state.awaitForTest();
    try testing.expect(state.finished().? == .loaded);
    try testing.expectEqual(gate_passed, state.job.?.gate.load(.acquire));
    state.finish();
}

test "a prompt that stops waiting closes the gate for its turn, but waits while the load is changing the host" {
    HeldLoad.reset();
    var state: State = .{};
    try state.start(testing.allocator, heldRequest(.between_turns));
    try HeldLoad.waitStarted();
    // The prompt waits with no turn, so a pass opens the gate; then the prompt passes its limit, still on a pin.
    state.gate(true);
    try testing.expect(state.closeForTurn());
    try testing.expectEqual(gate_wait, state.job.?.gate.load(.acquire));
    // Its turn runs: the load reads the config and waits; the pass after the turn lets it change the host.
    HeldLoad.letGo();
    try HeldLoad.waitRead();
    try testing.expectEqual(@as(?Outcome, null), state.finished());
    state.gate(true);
    state.awaitForTest();
    try testing.expect(state.finished().? == .loaded);
    // The load went on to change the host and the loop has not taken it: the next prompt waits for that.
    try testing.expect(!state.closeForTurn());
    state.finish();
    try testing.expect(state.closeForTurn());

    // A person asked for MCP: the load changes the host at once, so the gate stays open for the turn.
    HeldLoad.reset();
    try state.start(testing.allocator, heldRequest(.now));
    try HeldLoad.waitStarted();
    try testing.expect(state.closeForTurn());
    try testing.expectEqual(gate_go, state.job.?.gate.load(.acquire));
    HeldLoad.letGo();
    state.awaitForTest();
    try testing.expect(!state.closeForTurn());
    state.finish();
}

test "a reload keeps the stamp its load wrote of what it read, and none for a load that read nothing" {
    HeldLoad.reset();
    HeldLoad.letGo();
    var state: State = .{};
    try state.start(testing.allocator, heldRequest(.now));
    state.awaitForTest();
    try testing.expect(state.finished().? == .loaded);
    try testing.expectEqual(@as(?u64, HeldLoad.read_stamp), state.readStamp());
    state.finish();

    // It failed before it read the config: the stamp the check took stays.
    HeldLoad.reset();
    HeldLoad.fails = true;
    HeldLoad.letGo();
    try state.start(testing.allocator, heldRequest(.now));
    state.awaitForTest();
    try testing.expect(state.finished().? == .failed);
    try testing.expectEqual(@as(?u64, null), state.readStamp());
    state.finish();
}

test "a reload that fails to load says why, and changes no host" {
    HeldLoad.reset();
    HeldLoad.fails = true;
    HeldLoad.letGo();
    var state: State = .{};
    try state.start(testing.allocator, heldRequest(.now));
    state.awaitForTest();
    const outcome = state.finished().?;
    try testing.expect(outcome == .failed);
    try testing.expectEqual(error.FileNotFound, outcome.failed);
    state.finish();
}

test "at exit, a reload that waits on a pin is cancelled and awaited at once, applies nothing, and none starts after" {
    HeldLoad.reset();
    var state: State = .{};
    try state.start(testing.allocator, heldRequest(.now));
    try HeldLoad.waitStarted();
    // Nothing lets the load go: only the cancel ends its wait.
    const outcome = state.cancelAndAwait().?;
    try testing.expect(outcome == .cancelled);
    try testing.expect(HeldLoad.saw_cancel.load(.acquire));
    try testing.expect(!state.running());
    try testing.expectEqual(@as(?Outcome, null), state.cancelAndAwait());
    try testing.expectError(error.Canceled, state.start(testing.allocator, heldRequest(.now)));
    try testing.expect(!state.running());
}

test "at exit, a reload a prompt started that waits for the turn to end is cancelled at once and applies nothing" {
    HeldLoad.reset();
    HeldLoad.letGo();
    var state: State = .{};
    try state.start(testing.allocator, heldRequest(.between_turns));
    try HeldLoad.waitRead();
    // The first cancel, at the start of exit, ends the hook's wait; the one in the MCP stop awaits the task.
    state.cancel();
    const outcome = state.cancelAndAwait().?;
    try testing.expect(outcome == .cancelled);
    try testing.expect(HeldLoad.saw_cancel.load(.acquire));
}
