//! A subagent's workspace captures (D98), which its host runs: the start
//! capture as the child's turn begins, one for each repository a tool
//! reaches, and the end capture before the child's turn is saved. The child's
//! turn context holds them only as its host hook
//! (`execution.TurnContext.WorkspaceCaptures`).
const std = @import("std");
const turn_capture = @import("../../core/workspace/turn_capture.zig");
const execution = @import("../../libfx/subagent/subagent.zig").execution;
const session_adapter = @import("../../libfx/session/session.zig").session_adapter;
const agent_runtime = @import("../../libfx/agent/agent.zig").agent_runtime;

const Allocator = std.mem.Allocator;
const TurnContext = execution.TurnContext;
const CaptureTurn = session_adapter.Session.CaptureTurn;

pub const ChildCapture = struct {
    alloc: Allocator,
    turn: *TurnContext,
    /// Where the child's captures go while `experimental.workspace_capture`
    /// is on; null when it is off for this run.
    target: ?turn_capture.Target = null,
    /// The run's cancel flag, which ends the child's capture in flight;
    /// borrowed for the run.
    cancel: ?*const std.atomic.Value(bool) = null,
    captures: turn_capture.TurnCapture = .{},
    /// Orders capture saves with each other; the child's commits run on the
    /// turn's own thread.
    lock: std.Io.Mutex = .init,

    /// Sets this run's target and cancel flag on `turn`'s captures, and where
    /// `turn` is now. The first
    /// run with a target creates them; `turn` frees them as it goes. A null
    /// target turns them off for the run and never allocates.
    pub fn attach(turn: *TurnContext, target: ?turn_capture.Target, cancel: ?*const std.atomic.Value(bool)) Allocator.Error!void {
        if (of(turn)) |self| {
            self.turn = turn;
            self.target = target;
            self.cancel = cancel;
            return;
        }
        if (target == null) return;
        const self = try turn.alloc.create(ChildCapture);
        self.* = .{ .alloc = turn.alloc, .turn = turn, .target = target, .cancel = cancel };
        turn.workspace_captures = .{
            .ctx = self,
            .end_fn = end,
            .token_fn = token,
            .committed_fn = committed,
            .deinit_fn = deinit,
        };
    }

    fn of(turn: *TurnContext) ?*ChildCapture {
        const hook = turn.workspace_captures orelse return null;
        return @ptrCast(@alignCast(hook.ctx));
    }

    fn context(self: *ChildCapture) ?turn_capture.Context {
        if (comptime !turn_capture.supported) return null;
        const target = self.target orelse return null;
        return target.context(self.turn.child orelse return null, self.cancel);
    }

    /// Whether the child's turns capture its workspace.
    pub fn capturesWorkspace(turn: *TurnContext) bool {
        const self = of(turn) orelse return false;
        return self.context() != null;
    }

    /// The child's turn starts: its start capture (D98).
    pub fn startWorkspaceCapture(turn: *TurnContext, fresh: bool, step: agent_runtime.AgentRuntimeDeps.WorkspaceCaptureStep) void {
        if (comptime !turn_capture.supported) return;
        const self = of(turn) orelse return;
        if (step == .settle) return self.captures.settle();
        const ctx = self.context() orelse return;
        switch (step) {
            .begin => self.captures.begin(ctx, fresh),
            .capture => self.captures.start(ctx, &self.lock),
            .settle => unreachable,
        }
    }

    /// A child's tool is about to act in `dir` (D98).
    pub fn reachWorkspace(turn: *TurnContext, dir: []const u8, tool_name: []const u8) void {
        if (comptime !turn_capture.supported) return;
        const self = of(turn) orelse return;
        const ctx = self.context() orelse return;
        self.captures.reach(ctx, dir, tool_name, &self.lock);
    }

    fn end(raw: *anyopaque) void {
        if (comptime !turn_capture.supported) return;
        const self: *ChildCapture = @ptrCast(@alignCast(raw));
        const ctx = self.context() orelse return;
        _ = self.captures.end(ctx, &self.lock);
    }

    fn token(raw: *anyopaque) ?CaptureTurn {
        const self: *ChildCapture = @ptrCast(@alignCast(raw));
        return self.captures.token();
    }

    fn committed(raw: *anyopaque, used: ?CaptureTurn) void {
        const self: *ChildCapture = @ptrCast(@alignCast(raw));
        self.captures.committed(used);
    }

    fn deinit(raw: *anyopaque) void {
        const self: *ChildCapture = @ptrCast(@alignCast(raw));
        self.captures.deinit();
        self.alloc.destroy(self);
    }
};

/// Saves each capture as an item named by its phase, so the test reads the
/// order from the child's log.
const PhaseRecorder = struct {
    fn record(context: turn_capture.Context, turn: CaptureTurn, phase: @import("../../core/workspace/capture_store.zig").Phase, lock: *std.Io.Mutex, trigger_tool: ?[]const u8, skip: ?@import("../../core/workspace/workspace_capture.zig").Reason) void {
        _ = .{ trigger_tool, skip };
        var buf: [64]u8 = undefined;
        const payload = std.mem.print(&buf, "{{\"capture\":\"child-{t}\"}}", .{phase}) catch return;
        lock.lockUncancelable(@import("shared").io.getIo());
        defer lock.unlock(@import("shared").io.getIo());
        // The test reads the log: a capture that fails to save fails it there.
        _ = context.session.saveWorkspaceCapture(turn, payload, switch (phase) {
            .start => .start,
            .end => .end,
        }) catch {};
    }
};

test "a child's turn takes its start capture, then its end capture, then commits with the end's token (D98)" {
    if (comptime !turn_capture.supported) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    const child_state = @import("../../libfx/subagent/subagent.zig").child_state;
    var parent: child_state.TestParent = undefined;
    try parent.init(alloc);
    defer parent.deinit();
    const child = try parent.openChild("child-capture", &.{});
    defer child.close();
    var turn = try TurnContext.init(alloc, child, 0);
    defer turn.deinit();

    try ChildCapture.attach(&turn, .{ .home = "/nonexistent-fx-test-home", .path = parent.home }, null);
    try std.testing.expect(ChildCapture.capturesWorkspace(&turn));
    ChildCapture.of(&turn).?.captures.recorder = &PhaseRecorder.record;
    try turn.beginTurn();
    // The order the engine sends the socket's steps in as the turn runs.
    ChildCapture.startWorkspaceCapture(&turn, true, .begin);
    ChildCapture.startWorkspaceCapture(&turn, true, .capture);
    ChildCapture.startWorkspaceCapture(&turn, true, .settle);
    try turn.commit("work-capture", .{ .assistant = .{
        .user = .{ .text = @constCast("child request"), .work_id = @constCast("work-capture") },
        .assistant = @constCast("child done"),
    } });
    try std.testing.expect(turn.committed);

    const log_path = try std.Io.Dir.path.join(alloc, &.{ child.store.home, ".fx", "sessions", "v2", child.id(), "log.jsonl" });
    defer alloc.free(log_path);
    const bytes = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, log_path, alloc, .limited(1 << 20));
    defer alloc.free(bytes);
    const start_at = std.mem.find(u8, bytes, "child-start") orelse return error.TestUnexpectedResult;
    const end_at = std.mem.find(u8, bytes, "child-end") orelse return error.TestUnexpectedResult;
    const commit_at = std.mem.find(u8, bytes, "turn_committed") orelse return error.TestUnexpectedResult;
    try std.testing.expect(start_at < end_at);
    try std.testing.expect(end_at < commit_at);
    // The commit wrote the turn's captures, so nothing is left waiting.
    try std.testing.expect(ChildCapture.of(&turn).?.captures.token() == null);
}
