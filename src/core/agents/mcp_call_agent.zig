//! The terminal app's side of an agent's `fx mcp call` capability
//! (`src/core/tool_bridge/capability.zig`). A command's call can come at
//! any moment, on a bridge thread, but the agent's state belongs to the app's
//! thread, which can change or free it between turns, such as on a model
//! switch. So a bridge thread asks here for the tool context of one request,
//! and the app builds it on its own thread, in the request's memory, at its
//! next pass (`src/core/app/app_agent_runtime.zig` `serviceMcpCallBuilds`).
const std = @import("std");
const io_mod = @import("../shared/io.zig");
const capability_mod = @import("../tool_bridge/tool_bridge.zig").capability;
const mcp_call_bridge = @import("../tool_bridge/tool_bridge.zig").bridge;

const Allocator = std.mem.Allocator;

/// Wakes the app's loop from any thread, so a build waits for one pass of the
/// loop and not for its idle poll. Set once by the app.
var wake_loop: ?*const fn () void = null;

pub fn setWake(wake: *const fn () void) void {
    wake_loop = wake;
}

/// One request's tool context, built by the app's thread.
pub const Build = struct {
    /// The request's memory, where the app builds the context.
    arena: Allocator,
    peer_tainted: bool = false,
    agent_peer_tainted: bool = false,
    /// What the app built, typed by its builder, or why it could not.
    result: ?*const anyopaque = null,
    failure: ?anyerror = null,
    done: bool = false,
    next: ?*Build = null,
};

pub const McpCallAgent = struct {
    mutex: std.Io.Mutex = .init,
    changed: std.Io.Condition = .init,
    /// From `capability_mod.nextAgentId`, given on first use.
    id: u32 = 0,
    /// Builds the app has not taken yet, oldest first.
    pending: ?*Build = null,
    /// The agent ended: no build waits, and none starts.
    ended: bool = false,

    /// This agent's id in the bridge, the same for its whole life.
    pub fn agentId(self: *McpCallAgent) u32 {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (self.id == 0) self.id = capability_mod.nextAgentId();
        return self.id;
    }

    /// On a bridge thread: queues `build` for the app's thread and waits until
    /// it is built, or until the agent ends.
    pub fn request(self: *McpCallAgent, build: *Build) error{AgentEnded}!void {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (self.ended) return error.AgentEnded;
        build.next = null;
        if (self.pending) |first| {
            var last = first;
            while (last.next) |next| last = next;
            last.next = build;
        } else self.pending = build;
        if (wake_loop) |wake| wake();
        while (!build.done and !self.ended) self.changed.waitUncancelable(io, &self.mutex);
        if (!build.done) {
            self.removeLocked(build);
            return error.AgentEnded;
        }
    }

    /// Whether a build waits for the app's thread. The app visits a hidden
    /// agent with no other work for it, so its commands' calls never wait for
    /// the agent's next turn.
    pub fn hasPending(self: *McpCallAgent) bool {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        return self.pending != null;
    }

    /// On the app's thread: takes the builds that wait, oldest first. The app
    /// builds each, then calls `finish` on it.
    pub fn take(self: *McpCallAgent) ?*Build {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        const first = self.pending orelse return null;
        self.pending = null;
        return first;
    }

    /// On the app's thread: hands `build` back to the bridge thread that waits
    /// for it. Its `next` is read first, since the waiter may free it.
    pub fn finish(self: *McpCallAgent, build: *Build) void {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        build.done = true;
        self.changed.broadcast(io);
    }

    /// At the agent's end, after its worker was told to stop and before its
    /// commands stop: every build that waits, and every later one, fails, so
    /// a request's check never waits on an app thread that is closing the
    /// agent. Then its commands' requests are let go and their checks stop,
    /// and this returns once none uses the agent, whose state the caller
    /// frees next (`mcp_call_bridge.agentEnded`).
    pub fn end(self: *McpCallAgent) void {
        const io = io_mod.getIo();
        const id = blk: {
            self.mutex.lockUncancelable(io);
            defer self.mutex.unlock(io);
            self.ended = true;
            self.changed.broadcast(io);
            break :blk self.id;
        };
        if (comptime mcp_call_bridge.supported) if (id != 0) mcp_call_bridge.agentEnded(id);
    }

    fn removeLocked(self: *McpCallAgent, build: *Build) void {
        var link = &self.pending;
        while (link.*) |item| {
            if (item == build) {
                link.* = item.next;
                return;
            }
            link = &item.next;
        }
    }
};

/// Set when a build is queued: the app's wake, as a test sees it.
const TestWake = struct {
    var queued: std.Io.Event = .unset;

    fn signal() void {
        queued.set(io_mod.getIo());
    }
};

test "a build waits for the app's thread, and the agent's end fails it and every later one" {
    const io = io_mod.getIo();
    var agent: McpCallAgent = .{};
    try std.testing.expect(agent.agentId() != 0);
    try std.testing.expectEqual(agent.agentId(), agent.agentId());
    const previous_wake = wake_loop;
    setWake(TestWake.signal);
    defer wake_loop = previous_wake;

    const Requester = struct {
        fn run(target: *McpCallAgent, build: *Build, outcome: *?error{AgentEnded}) void {
            target.request(build) catch |err| {
                outcome.* = err;
                return;
            };
        }
    };
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var built: u32 = 7;
    var first: Build = .{ .arena = arena_state.allocator() };
    var first_outcome: ?error{AgentEnded} = null;
    TestWake.queued.reset();
    try std.testing.expect(!agent.hasPending());
    const thread = try std.Thread.spawn(.{}, Requester.run, .{ &agent, &first, &first_outcome });
    TestWake.queued.waitUncancelable(io);
    // The app sees it waits, so it visits the agent even when it is hidden
    // and has no other work.
    try std.testing.expect(agent.hasPending());
    const taken = agent.take();
    try std.testing.expect(!agent.hasPending());
    try std.testing.expectEqual(@as(?*Build, &first), taken);
    first.result = &built;
    agent.finish(&first);
    thread.join();
    try std.testing.expectEqual(@as(?error{AgentEnded}, null), first_outcome);
    try std.testing.expectEqual(@as(u32, 7), @as(*const u32, @ptrCast(@alignCast(first.result.?))).*);

    var second: Build = .{ .arena = arena_state.allocator() };
    var second_outcome: ?error{AgentEnded} = null;
    TestWake.queued.reset();
    const waiting = try std.Thread.spawn(.{}, Requester.run, .{ &agent, &second, &second_outcome });
    TestWake.queued.waitUncancelable(io);
    agent.end();
    waiting.join();
    try std.testing.expectEqual(@as(?error{AgentEnded}, error.AgentEnded), second_outcome);
    try std.testing.expectEqual(@as(?*Build, null), agent.take());
    var late: Build = .{ .arena = arena_state.allocator() };
    try std.testing.expectError(error.AgentEnded, agent.request(&late));
}

test "an agent's close on the input loop whose running command is the bridge's last stops the bridge off the input loop" {
    if (comptime !mcp_call_bridge.supported) return error.SkipZigTest;
    const input_loop_guard = @import("../shared/input_loop_guard.zig");
    const io = io_mod.getIo();
    var agent: McpCallAgent = .{};
    const NoRequests = struct {
        fn open(_: *anyopaque, _: Allocator, _: capability_mod.Opening) anyerror!capability_mod.Capability {
            return error.TestUnexpectedRequest;
        }
    };
    const registration = try mcp_call_bridge.registerForBuild(true, .{ .context = &agent, .id = agent.agentId(), .open_fn = NoRequests.open }, null, "", .{});
    var socket_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const socket = registration.environment(.{ .identity = false })[0].value;
    const socket_path = socket_buffer[0..socket.len];
    @memcpy(socket_path, socket);
    // The shell call returned while its command still runs, as a background
    // terminal's does, so the agent's close ends the bridge's last
    // registration. A close of agents runs on the terminal's input loop
    // (`app_agents_runtime` `closeInContext`), which must not wait for the
    // bridge's accept loop or its connections.
    mcp_call_bridge.unfollow(registration);

    input_loop_guard.enter();
    const reports = input_loop_guard.reportCountForTest();
    agent.end();
    const after = input_loop_guard.reportCountForTest();
    input_loop_guard.leave();
    try std.testing.expectEqual(reports, after);
    // The bridge's own task stops it and removes the socket.
    try std.testing.expect(mcp_call_bridge.leaveStopForExit(io_mod.awakeMilliTimestamp() + mcp_call_bridge.clean_end_stop_ms));
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().access(io, socket_path, .{}));
}
