//! A subagent's current run, carried by its agent: the admission that sets the
//! model, effort, and authority of its turns, and the parts of the message
//! those turns read. Main's agent never has one.

const std = @import("std");
const child_env = @import("../child_env/child_env.zig");
const subagent_domain = @import("../subagent/domain.zig");
const subagent_authority = @import("../subagent/authority.zig");
const credentials = @import("../auth/credentials.zig");
const subagent_execution = @import("../subagent/execution.zig");
const io_mod = @import("../shared/io.zig");
const types = @import("../shared/types.zig");

const Allocator = std.mem.Allocator;

/// Three-state atomic latch for `ChildRun` peer taint: keeps initial
/// `ChildRun.peer_tainted` immutable (avoiding data races) while letting a
/// clean user turn on a reused run clear it and a later taint re-latch it.
const PeerTaintLatch = struct {
    const initial: u8 = 0;
    const cleared: u8 = 1;
    const tainted: u8 = 2;

    state: std.atomic.Value(u8) = .init(initial),

    pub fn init(value: bool) PeerTaintLatch {
        return .{ .state = .init(if (value) tainted else initial) };
    }

    pub fn load(self: *const PeerTaintLatch, comptime order: std.lang.AtomicOrder) bool {
        return self.state.load(order) == tainted;
    }

    pub fn store(self: *PeerTaintLatch, value: bool, comptime order: std.lang.AtomicOrder) void {
        self.state.store(if (value) tainted else cleared, order);
    }

    pub fn swap(self: *PeerTaintLatch, value: bool, comptime order: std.lang.AtomicOrder) bool {
        return self.state.swap(if (value) tainted else cleared, order) == tainted;
    }
};

pub const ChildRun = struct {
    /// The child's session id. Owned.
    child_id: []u8,
    /// The subagent's number in its parent, for lifecycle hooks.
    subagent_id: u64 = 0,
    /// The run's admission: model, provider, effort, permission mode, rules,
    /// grants, tools, and integrations. Owned.
    admission: subagent_domain.AdmissionSnapshot,
    /// Resolves the child's live tool authority on every tool call. Borrowed
    /// from the subagent host, which outlives every child agent.
    authority_resolver: *subagent_authority.Resolver,
    /// The child's profile-resolved base system prompt, or empty to use the
    /// app's own. Owned.
    system_prompt: []u8 = &.{},
    /// The child's `<subagent_role>` and optional `<subagent_instructions>`
    /// overlay, placed after breakpoint 2. Owned.
    subagent_context: []u8 = &.{},
    /// The credential for the admission's provider when main's credential
    /// does not authorize it. Prepared off the main loop before the run is
    /// handed over. Owned.
    credential: ?credentials.Credential = null,
    /// The root user's request, for the permission reviewer. Owned.
    root_user_intent_context: []u8 = &.{},
    root_user_messages: [][]u8 = &.{},
    root_user_evidence_complete: bool = false,
    /// Whether the run started peer-tainted. Immutable after initialization;
    /// `acquired_peer_taint` tracks mid-turn latches and clean user-turn resets
    /// atomically without racing on this field.
    peer_tainted: bool = false,
    /// Atomic latch set when the active turn acquires peer taint mid-turn (such
    /// as delayed tainted steering), and cleared when a reused run starts a
    /// clean user turn, so both worker and main loop observe it without racing.
    acquired_peer_taint: PeerTaintLatch = .{},
    /// The worker turn id queued for this managed run's prompt, or 0 when not
    /// yet named.
    prompt_turn_id: u64 = 0,
    /// The run's work id, stamped on its turn in the child's log, where the
    /// parent finds the answer. Owned.
    work_id: []u8 = &.{},
    /// The slot thread's turn context while the run is in flight: it commits
    /// the finished turn and routes approvals to main's approval registry.
    /// Borrowed until `finish`.
    turn: ?*subagent_execution.TurnContext = null,
    /// Where the slot thread waits for the run to end. Borrowed until `finish`.
    completion: ?*Completion = null,
    /// The provider's last terminal error in this run, reported to the parent
    /// when the run fails.
    failure: ?types.ModelFailureDiagnostic = null,
    /// How the run's turn ended, when that is known before the turn is
    /// saved. The run ends once nothing of the turn is left to save.
    ended_as: ?types.TurnPresentationOutcome = null,
    /// Its turn was interrupted only to hand off to the user's image or
    /// `$skill`, so the work ends done rather than cancelled.
    handed_off: bool = false,
    /// True when the run's completed turn recovered from an automatic retry.
    recovered_from_retry: bool = false,
    /// How often the run's request waited for the user. Only the first
    /// wait lets the parent's message send it again, so a request that
    /// fails the same way can't go back and forth between them.
    waits: u8 = 0,
    /// The work a turn the parent didn't start opened in the parent's log,
    /// until that turn ends: the user's, or one the child's own child's
    /// report woke. Never `work_id`, which only the parent's works fill.
    /// Owned.
    turn_work_id: []u8 = &.{},
    /// The worker turn id associated with `turn_work_id`, or 0 when unnamed.
    turn_work_turn_id: u64 = 0,
    /// The chat at the top of the subagent's tree when the run was installed,
    /// for the programs its tools start (`programIdentity`). Empty when that
    /// instance has no session. Owned.
    program_chat_id: []u8 = &.{},
    /// The subagent's names below the chat, such as `reviewer/helper`.
    /// Empty when one of them has no name. Owned.
    program_agent_path: []u8 = &.{},

    /// What the programs the run's tools start get (`child_env`). Borrows
    /// from the run.
    pub fn programIdentity(self: *const ChildRun) child_env.Identity {
        return .{
            .session_id = if (self.program_chat_id.len > 0) self.program_chat_id else null,
            .agent = if (self.program_agent_path.len > 0) self.program_agent_path else null,
        };
    }

    /// True when the run started peer-tainted (and was not cleared for a later
    /// clean user turn) or acquired taint mid-turn.
    pub fn isPeerTainted(self: *const ChildRun) bool {
        return switch (self.acquired_peer_taint.state.load(.acquire)) {
            PeerTaintLatch.initial => self.peer_tainted,
            PeerTaintLatch.cleared => false,
            else => true,
        };
    }

    /// Latches peer taint acquired during the active turn.
    pub fn markPeerTainted(self: *ChildRun) void {
        self.acquired_peer_taint.state.store(PeerTaintLatch.tainted, .seq_cst);
    }

    /// Resets initial and acquired peer taint for a new user turn on a reused
    /// run. Callers must order this with `markPeerTainted` (for example on the
    /// worker at turn start, or before checking worker taint with a re-check).
    pub fn resetPeerTaint(self: *ChildRun, is_tainted: bool) void {
        self.acquired_peer_taint.store(is_tainted, .seq_cst);
    }

    /// True while the run's turn is in flight on the child agent.
    pub fn inFlight(self: *const ChildRun) bool {
        return self.completion != null;
    }

    /// Ends the run in flight and releases its slot thread. Neither borrowed
    /// pointer is used after this.
    /// Whether the parent agent started this run, as work it waits on, rather
    /// than the user from the subagent's own screen. Its turns are the
    /// parent's subagent turns: steering in them is the parent's feedback,
    /// never new user authority.
    pub fn startedByParent(self: *const ChildRun) bool {
        return self.work_id.len > 0;
    }

    /// Clears per-turn state before or after a turn so stale values cannot
    /// leak when the same `ChildRun` handles a subsequent turn.
    pub fn resetTurnState(self: *ChildRun) void {
        self.ended_as = null;
        self.handed_off = false;
        self.failure = null;
        self.recovered_from_retry = false;
    }

    pub fn finish(self: *ChildRun, outcome: Completion.Outcome) void {
        const completion = self.completion orelse return;
        self.turn = null;
        self.completion = null;
        self.resetTurnState();
        completion.finish(outcome);
    }

    pub fn deinit(self: *ChildRun, alloc: Allocator) void {
        self.finish(.cancelled);
        alloc.free(self.child_id);
        alloc.free(self.work_id);
        alloc.free(self.turn_work_id);
        alloc.free(self.program_chat_id);
        alloc.free(self.program_agent_path);
        self.admission.deinit(alloc);
        alloc.free(self.system_prompt);
        alloc.free(self.subagent_context);
        if (self.credential) |*credential| credential.deinit(alloc);
        alloc.free(self.root_user_intent_context);
        for (self.root_user_messages) |message| alloc.free(message);
        alloc.free(self.root_user_messages);
        self.* = undefined;
    }
};

/// How a run handed to a child agent ended. The main loop writes it once; the
/// slot thread that handed the run over polls it.
pub const Completion = struct {
    mutex: std.Io.Mutex = .init,
    outcome: ?Outcome = null,
    /// Set with the outcome, so the slot thread waits without polling.
    done: std.Io.Event = .unset,

    pub const Outcome = enum { completed, failed, cancelled };

    /// Sets the outcome under the lock: the slot thread reads it under the
    /// same lock and may free this once it has, so nothing here outlives it.
    pub fn finish(self: *Completion, outcome: Outcome) void {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        if (self.outcome == null) self.outcome = outcome;
        self.done.set(io_mod.getIo());
    }

    pub fn result(self: *Completion) ?Outcome {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        return self.outcome;
    }
};

fn testRun(alloc: Allocator, completion: *Completion) !ChildRun {
    return .{
        .child_id = try alloc.dupe(u8, "child"),
        .admission = try subagent_domain.captureAdmission(alloc, .{
            .parent_id = "parent",
            .source_id = "parent",
            .model = "test-model",
            .effort = .auto,
        }),
        .authority_resolver = undefined,
        .completion = completion,
    };
}

test "ending a child's run releases its slot thread once, with the first outcome" {
    const alloc = std.testing.allocator;
    var completion: Completion = .{};
    var run = try testRun(alloc, &completion);
    defer run.deinit(alloc);
    try std.testing.expect(run.inFlight());
    try std.testing.expectEqual(@as(?Completion.Outcome, null), completion.result());

    run.finish(.completed);
    try std.testing.expect(!run.inFlight());
    try std.testing.expectEqual(@as(?Completion.Outcome, .completed), completion.result());
    // A later end, such as shutdown freeing the run, changes nothing.
    run.finish(.failed);
    completion.finish(.cancelled);
    try std.testing.expectEqual(@as(?Completion.Outcome, .completed), completion.result());
}

test "freeing a child's run still in flight ends it as cancelled" {
    const alloc = std.testing.allocator;
    var completion: Completion = .{};
    var run = try testRun(alloc, &completion);
    run.deinit(alloc);
    try std.testing.expectEqual(@as(?Completion.Outcome, .cancelled), completion.result());
}

test "freeing a child's run frees its owned subagent_context" {
    const alloc = std.testing.allocator;
    var completion: Completion = .{};
    var run = try testRun(alloc, &completion);
    run.system_prompt = try alloc.dupe(u8, "base");
    run.subagent_context = try alloc.dupe(u8, "<subagent_role>worker</subagent_role>");
    run.deinit(alloc);
}

test "ChildRun resetTurnState clears per-turn failure and recovery flags" {
    const alloc = std.testing.allocator;
    var completion: Completion = .{};
    var run = try testRun(alloc, &completion);
    defer run.deinit(alloc);
    run.ended_as = .failed;
    run.handed_off = true;
    run.failure = types.ModelFailureDiagnostic.init("HTTP 401");
    run.recovered_from_retry = true;
    run.finish(.failed);
    try std.testing.expect(run.ended_as == null);
    try std.testing.expect(!run.handed_off);
    try std.testing.expect(run.failure == null);
    try std.testing.expect(!run.recovered_from_retry);
}

test "clearing acquired_peer_taint resets initial peer_tainted for a reused run and allows re-latching" {
    const alloc = std.testing.allocator;
    var completion: Completion = .{};
    var run = try testRun(alloc, &completion);
    defer run.deinit(alloc);
    run.peer_tainted = true;

    try std.testing.expect(run.isPeerTainted());
    try std.testing.expect(!run.acquired_peer_taint.load(.acquire));

    run.acquired_peer_taint.store(false, .release);
    try std.testing.expect(!run.isPeerTainted());
    try std.testing.expect(!run.acquired_peer_taint.load(.acquire));
    try std.testing.expect(run.peer_tainted);

    run.markPeerTainted();
    try std.testing.expect(run.isPeerTainted());
    try std.testing.expect(run.acquired_peer_taint.load(.acquire));

    run.resetPeerTaint(false);
    try std.testing.expect(!run.isPeerTainted());
    run.resetPeerTaint(true);
    try std.testing.expect(run.isPeerTainted());
}
