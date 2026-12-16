//! Front door for agents: the per-conversation state the app runs. Code
//! outside `src/core/agents/` imports only this file.

const std = @import("std");
const builtin = @import("builtin");
const wait = @import("../wait/wait.zig");

pub const Agent = @import("agent.zig").Agent;
/// One request's tool context for a command's `fx mcp call`, which the app
/// builds on its own thread (`Agent.mcp_call`).
pub const McpCallBuild = @import("mcp_call_agent.zig").Build;
pub const setMcpCallWake = @import("mcp_call_agent.zig").setWake;
pub const Role = @import("agent.zig").Role;
pub const TraceRestored = @import("agent.zig").TraceRestored;
pub const CancelNotice = @import("agent.zig").CancelNotice;
pub const NoticeTurn = @import("agent.zig").NoticeTurn;
pub const ClosingCancelNotices = @import("agent.zig").ClosingCancelNotices;
pub const max_history_turns = @import("agent.zig").max_history_turns;
pub const ChildRun = @import("child_run.zig").ChildRun;
pub const ChildRunCompletion = @import("child_run.zig").Completion;
pub const RoutedModel = @import("routed_model.zig").RoutedModel;

/// True when `Host` keeps its conversation state in a `main_agent` field that
/// has `name`. Hosts that carry no agent state answer false. Inline, so the
/// answer is comptime-known at every call site and an untaken branch is never
/// analyzed, exactly like `@hasField`.
pub inline fn hasAgentField(comptime Host: type, comptime name: []const u8) bool {
    if (!@hasField(Host, "main_agent")) return false;
    return @hasField(@FieldType(Host, "main_agent"), name);
}

threadlocal var on_loop_thread: bool = false;
var loop_started = std.atomic.Value(bool).init(false);

/// Marks the calling thread as the main loop's. Called once, when the
/// interactive app starts.
pub fn markLoopThread() void {
    on_loop_thread = true;
    loop_started.store(true, .release);
}

/// An agent's token and search totals are written by its worker during a
/// turn and read by the main loop at any time, so every access that can
/// overlap a running turn goes through these. A single-threaded build has
/// no such overlap, and its targets may lack 64-bit atomics.
pub fn storeTotal(total: *u64, value: u64) void {
    if (comptime builtin.single_threaded) {
        total.* = value;
        return;
    }
    @atomicStore(u64, total, value, .monotonic);
}

/// Adds to a total, saturating as `+|=` does.
pub fn addTotal(total: *u64, value: u64) void {
    if (comptime builtin.single_threaded) {
        total.* +|= value;
        return;
    }
    var current = @atomicLoad(u64, total, .monotonic);
    while (@cmpxchgWeak(u64, total, current, current +| value, .monotonic, .monotonic)) |seen| current = seen;
}

pub fn loadTotal(total: *const u64) u64 {
    if (comptime builtin.single_threaded) return total.*;
    return @atomicLoad(u64, total, .monotonic);
}

/// What an agent waits for, one slot for each owner: its waiting prompt's
/// wait, then its worker's (`WorkerRuntime.turnWait`). `wait.shown` picks
/// the one the activity row names.
pub const Waits = [2]?wait.Wait;

/// The waits `agent` publishes now. A queued prompt can wait behind a turn
/// the worker started first, and that turn shows its own row, so the
/// prompt's wait counts only while no turn runs, and the worker's only
/// while its turn is on screen.
pub fn waitsOf(agent: anytype) Waits {
    const AgentType = @TypeOf(agent.*);
    var waits: Waits = .{ null, null };
    const turn_runs = if (comptime @hasField(AgentType, "stream")) agent.stream.active else false;
    if (comptime @hasField(AgentType, "submission")) {
        if (!turn_runs) waits[0] = agent.submission.wait();
    }
    if (comptime @hasField(AgentType, "worker") and @hasDecl(@FieldType(AgentType, "worker"), "turnWait")) {
        if (turn_runs) waits[1] = agent.worker.turnWait();
    }
    return waits;
}

/// Asserts, in debug and test builds, that the main loop's own thread is
/// calling once the loop runs: whose transcript the screen holds is the
/// loop's to know, never a worker's. fx builds keep no frame pointers
/// or unwind tables, so the panic names this file's anchor and the reader's
/// return address `caller`, which a driver symbolizes.
pub fn assertLoopThread(caller: usize) void {
    if (comptime !(builtin.is_test or builtin.optimize == .debug)) return;
    if (!loop_started.load(.acquire) or on_loop_thread) return;
    std.debug.panic("screen read off the loop thread: anchor=0x{x} ret=0x{x}", .{ @intFromPtr(&markLoopThread), caller });
}

/// The agent the person sees on the screen, even while the loop works in a
/// hidden agent's context, which `screenAgentOf` names then. Main-loop code
/// only.
pub fn onScreenAgentOf(app: anytype) @TypeOf(&app.main_agent) {
    if (comptime !@hasField(@TypeOf(app.*), "agent_on_screen")) return screenAgentOf(app);
    assertLoopThread(@returnAddress());
    return if (app.agent_on_screen) |child| &child.agent else &app.main_agent;
}

/// The agent whose transcript `app`'s screen holds, for main-loop screen
/// code only. A test app that has no screen answers with its own agent.
/// The instance whose chat `agent`'s work belongs to for `/trace`: an
/// instance itself, a subagent's instance, or `unbound` for a subagent not
/// yet bound to one, which runs for the first instance.
pub fn traceInstanceOf(agent: *Agent, unbound: *Agent) *Agent {
    return switch (agent.role) {
        .instance => agent,
        .subagent => agent.root_instance orelse unbound,
    };
}

/// The chat `agent`'s work belongs to for `/trace` (`traceInstanceOf`).
pub fn traceChatOf(agent: *Agent, unbound: *Agent) u64 {
    return traceInstanceOf(agent, unbound).traceChat();
}

pub fn screenAgentOf(app: anytype) @TypeOf(&app.main_agent) {
    if (comptime !@hasField(@TypeOf(app.*), "screen_owner")) return app.agent();
    assertLoopThread(@returnAddress());
    return app.screen_owner orelse &app.main_agent;
}

test {
    _ = @import("agent.zig");
    _ = @import("child_run.zig");
}

test "an agent's waits are its waiting prompt's and its worker's" {
    const submission_state = @import("../session/submission_state.zig");
    const FakeAgent = struct {
        submission: submission_state.State = .{},
        stream: struct { active: bool = false } = .{},
        worker: struct {
            published: ?wait.Wait = null,
            pub fn turnWait(self: *const @This()) ?wait.Wait {
                return self.published;
            }
        } = .{},
    };
    var agent: FakeAgent = .{};
    try std.testing.expectEqual(Waits{ null, null }, waitsOf(&agent));

    agent.submission.pending = .{
        .draft = .{ .turn_id = 1, .prompt = &.{}, .images = &.{}, .skill_display_spans = &.{} },
        .wait = .{ .name = .loading_skills, .started_ms = 4_000 },
    };
    try std.testing.expectEqual(Waits{ .{ .name = .loading_skills, .started_ms = 4_000 }, null }, waitsOf(&agent));

    // A queued prompt behind a turn the worker started first: the turn shows its own row.
    agent.stream.active = true;
    try std.testing.expectEqual(Waits{ null, null }, waitsOf(&agent));

    // The worker's wait, such as its start before the first request, counts while its turn runs.
    agent.worker.published = .{ .name = .starting_turn, .started_ms = 5_000 };
    try std.testing.expectEqual(Waits{ null, .{ .name = .starting_turn, .started_ms = 5_000 } }, waitsOf(&agent));
    // Once the turn leaves the screen, as a cancel ends it there, its wait no longer counts.
    agent.stream.active = false;
    try std.testing.expectEqual(Waits{ .{ .name = .loading_skills, .started_ms = 4_000 }, null }, waitsOf(&agent));
    agent.submission.pending = null;
    try std.testing.expectEqual(Waits{ null, null }, waitsOf(&agent));
}

test "an agent's totals are stored, loaded, and added to saturating" {
    var total: u64 = 0;
    storeTotal(&total, 41);
    addTotal(&total, 1);
    try std.testing.expectEqual(@as(u64, 42), loadTotal(&total));
    storeTotal(&total, std.math.maxInt(u64) - 1);
    addTotal(&total, 5);
    try std.testing.expectEqual(std.math.maxInt(u64), loadTotal(&total));
}
