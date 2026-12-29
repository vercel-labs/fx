//! One conversation's own state. The app that shows an agent owns the screen,
//! the terminal, and every shared service; an agent holds none of them.

const std = @import("std");
const builtin = @import("builtin");
const types = @import("../shared/types.zig");
const managed_execution = @import("../execution/managed_execution.zig");
const monitor = @import("../monitor/monitor.zig");
const change_tracker = @import("../workspace/change_tracker.zig");
const context_contract = @import("../workspace/context_contract.zig");
const diff = @import("../output/diff.zig");
const approval_prompt = @import("../permissions/approval_prompt.zig");
const question_prompt = @import("../agent/question_prompt.zig");
const wait_card = @import("../agent/wait_card.zig");
const submission_state = @import("../session/submission_state.zig");
const session_runtime = @import("../session/session.zig");
const session_persistence = @import("../session/session_persistence.zig");
const worker_runtime = @import("../agent/worker_runtime.zig");
const turn_marks = @import("../session/turn_marks.zig");
const child_run_mod = @import("child_run.zig");
const mcp_call_agent = @import("mcp_call_agent.zig");
const routed_model_mod = @import("routed_model.zig");
const profiles = @import("../profiles/profiles.zig");
const tool_set = @import("../tooling/tool_set.zig");
const diagnostics = @import("../workspace/diagnostics.zig");

/// How many history turns an agent's session keeps in memory.
pub const max_history_turns: usize = 8;

/// What an agent is to its host: a top-level fx instance, or a subagent an
/// instance or another subagent started.
pub const Role = enum { instance, subagent };

/// The turn a cancel notice names. A worker's turn id is never 0, and 0
/// means "no turn" there, so a notice cannot name it: a press that cancelled
/// no turn has no notice to settle (`tests/tla/turn_cancel/TurnCancel.tla`
/// HeldNoticesSettle).
pub const NoticeTurn = enum(u64) {
    _,

    /// The notice turn of worker turn `turn_id`, or null for 0, no turn.
    pub fn of(turn_id: u64) ?NoticeTurn {
        return if (turn_id == 0) null else @fromBackingInt(turn_id);
    }

    pub fn id(self: NoticeTurn) u64 {
        return @backingInt(self);
    }
};

/// A cancel whose "Cancelled" waits until the turn's durable cancel mark is
/// synced, or the turn's own end is saved (D108,
/// `tests/tla/recovery/Resume.tla` ShownCancelKept): the turn it cancelled,
/// and where its "Cancelling…" shows.
pub const CancelNotice = struct {
    turn: NoticeTurn,
    shown_on: enum {
        /// A line of its own, after the turn's text.
        line,
        /// The turn's running tools' rows.
        tool_rows,
        /// The question the turn waited on, as its resolution.
        question,
    },
    /// The line asks what fx can do differently. A cancel that stopped a
    /// request fx was retrying asks nothing.
    asks: bool = true,
    /// The pinned "Cancelling…" entry of a `line` or `question` notice,
    /// which the settle changes in place wherever later lines put it; 0
    /// when the notice has none.
    line: u32 = 0,
    /// The later turn whose begin moved this notice below it, or 0 while it
    /// has the slot. Once that turn ends, the notice releases its line's
    /// pin, so no later output waits behind it for longer than one turn.
    parked_after: u64 = 0,
};

test "a notice never names no turn" {
    try std.testing.expect(NoticeTurn.of(0) == null);
    try std.testing.expectEqual(@as(u64, 41), NoticeTurn.of(41).?.id());
}

/// Earlier turns' cancels that still say "Cancelling…" once a later turn
/// began, oldest first. Each says "Cancelled" below the later turns' lines
/// once its turn is final (`tests/tla/turn_cancel/TurnCancel.tla`
/// NoticeKept). They are at most as many turns as the turn marks' ring
/// holds, the ring that tells the screen a turn is final; `park` refuses one
/// more, which then keeps saying "Cancelling…".
const ClosingCancelNotices = struct {
    items: [turn_marks.capacity]CancelNotice = undefined,
    len: usize = 0,

    pub fn slice(self: *const ClosingCancelNotices) []const CancelNotice {
        return self.items[0..self.len];
    }

    /// Keeps `notice`, or replaces the one of its turn. False when full.
    pub fn park(self: *ClosingCancelNotices, notice: CancelNotice) bool {
        for (self.items[0..self.len]) |*held| if (held.turn == notice.turn) {
            held.* = notice;
            return true;
        };
        if (self.len == self.items.len) return false;
        self.items[self.len] = notice;
        self.len += 1;
        return true;
    }

    /// Removes the notice at `index`, keeping the others in order.
    pub fn remove(self: *ClosingCancelNotices, index: usize) void {
        @memmove(self.items[index .. self.len - 1], self.items[index + 1 .. self.len]);
        self.len -= 1;
    }
};

/// Who is told the turn of the next prompt built for an agent's worker
/// (`Agent.prompt_turn_note`).
/// What a resumed session held before this process opened it. The trace's
/// records begin in this process, so they do not cover it.
pub const TraceRestored = struct {
    /// The saved turns the resume loaded.
    turns: usize,
    /// When the session was last saved before the resume, in Unix milliseconds.
    saved_at_ms: i64,
};

const PromptTurnNote = struct {
    context: *anyopaque,
    note_fn: *const fn (*anyopaque, u64) void,
};

pub const Agent = struct {
    /// The app that owns this agent, opaque because this folder never
    /// imports the app. Set when the app creates the agent; null for the
    /// first instance, which the app finds as its `main_agent` field.
    app: ?*anyopaque = null,
    session: session_runtime.SessionRuntime = session_runtime.SessionRuntime.init(max_history_turns),
    session_persistence: session_persistence.Persistence = .{},
    worker_thread: ?std.Thread = null,
    /// Set when the worker thread's loop returned, so the process's exit
    /// waits for it with a deadline (`waitWorkerEnded`), never by a join
    /// that can wait longer.
    worker_ended: std.Io.Event = .unset,
    worker: worker_runtime.WorkerRuntime = .{},
    /// Set when the work the worker runs showed the text that ends its turn
    /// on an error (`AgentRuntimeDeps.pushTurnFailureNotice`), so the worker
    /// adds no line of its own that only repeats it. Worker thread only.
    turn_failure_told: bool = false,
    stream: types.StreamState = .{},
    /// The cancel whose transcript still says "Cancelling…", or null.
    cancel_notice: ?CancelNotice = null,
    /// True while draining committed assistant events released from the
    /// response-language hold at user cancel (`assistant_presentation.Event.cancelled_held_begin`).
    releasing_cancelled_held_assistant: bool = false,
    /// Entry id of the active cancel notice line ("Cancelling…" or "Cancelled")
    /// so held prose released at cancel inserts ahead of it even after settle.
    cancel_line_entry_id: u32 = 0,
    /// Earlier turns' cancels that still say "Cancelling…" once a later
    /// turn began: a later turn's first write closes such a turn's log turn,
    /// and then it says "Cancelled" (`turn_marks.closed_by_another_turn_is_final`).
    closing_cancel_notices: ClosingCancelNotices = .{},
    approval_prompt: approval_prompt.ApprovalPrompt = .{},
    question_prompt: question_prompt.QuestionPrompt = .{},
    /// The card a view shows for a wait only the person can continue, while
    /// the view holds it; empty on the subagent that waits.
    wait_card_prompt: wait_card.WaitCardPrompt = .{},
    /// The work id the next prompt queued for this agent carries: main's
    /// message to a subagent, so its saved turn can be found. Set only
    /// while that prompt is queued. Borrowed.
    prompt_work_id: ?[]const u8 = null,
    /// The turn of the last prompt the main loop built for this agent's
    /// worker (`App.snapshotPrompt`), 0 before the first, so a work whose
    /// prompt it was can name the turn a stop of it stops. Main loop only.
    last_prompt_turn_id: u64 = 0,
    /// Told the turn of the next prompt the main loop builds for this
    /// agent's worker, before the worker can take it, while a hosted work's
    /// start queues its prompt, so a stop of that work from then on stops
    /// that turn and no other. Main loop only.
    prompt_turn_note: ?PromptTurnNote = null,
    /// This agent's own permission mode. An instance's is always set: at
    /// startup or launch, then from its screen. A subagent's is null
    /// until chosen on its screen. Written under the app's permission
    /// authority lock, which its readers on other threads take.
    permission_mode: ?types.PermissionMode = null,
    /// Whether the person chose this instance's mode in this run, with
    /// `/permissions` or its key, rather than startup or a profile setting
    /// it. The folder restart names only a chosen mode (D112). Written
    /// under the same lock as `permission_mode`.
    permission_mode_chosen: bool = false,
    /// An instance's session approvals: what "always" allowed in its current
    /// session. A subagent records none; its go to the instance at the
    /// top of its tree (`root_instance`). Each entry owns its strings,
    /// allocated with the app's allocator. Guarded by the app's permission
    /// authority lock: every agent's worker adds to it, so every write and every
    /// read holds the lock, and a reader that keeps what it reads takes a copy
    /// (`copyGrants`). Only freeing it, after the instance's tree has stopped,
    /// takes no lock.
    session_grants: std.ArrayList(types.PermissionGrant) = .empty,
    submission: submission_state.State = .{},
    pending_images: std.ArrayList(types.ImageAttachment) = .empty,
    next_image_id: usize = 1,
    managed_executions: managed_execution.Runtime = managed_execution.Runtime.init(std.heap.c_allocator),
    /// Commands this agent started as monitors; they run in `managed_executions`.
    monitors: if (monitor.supported) monitor.Registry else void = if (monitor.supported) .{} else {},
    /// What its commands' `fx mcp call` asks of this agent, which the app builds
    /// on its own thread. Ended before `managed_executions` stops.
    mcp_call: mcp_call_agent.McpCallAgent = .{},
    change_tracker: change_tracker.ChangeTracker = .{},
    context_snapshot: context_contract.GatheredContextSnapshot = .{},
    effort: types.ReasoningEffort = .auto,
    diff_entries: std.ArrayList(diff.DiffEntry) = .empty,
    next_diff_id: u32 = 1,
    /// Resolved display title for this agent's session. The agent owns these
    /// bytes; empty means no title has been derived or restored yet.
    session_title: std.ArrayList(u8) = .empty,
    /// True only when `session_title` came from `/rename` or title generation
    /// rather than a verbatim first-prompt fallback or unknown-origin resume.
    session_title_shareable: bool = false,
    total_input_tokens: u64 = 0,
    total_output_tokens: u64 = 0,
    total_web_search_requests: u64 = 0,
    routed_model: routed_model_mod.RoutedModel = .{},
    /// A top-level instance, every one alike, or a subagent.
    role: Role = .instance,
    /// Names this agent's screen for the app's whole run. Unlike the agent's
    /// address, which an agent created after this one closes can take, no
    /// later agent gets it again. 0 for the first instance; the app gives
    /// every other agent the next number when it creates it.
    screen_id: u64 = 0,
    /// Whether one of its turns was going when the host last looked, so the
    /// host can tell when one ends. Main loop only.
    was_working: bool = false,
    /// One of its turns ended while it wasn't on screen, and it hasn't been
    /// shown since. Main loop only.
    finished_unseen: bool = false,
    /// For a subagent, the instance at the top of its tree, whose provider,
    /// approvals, and authority its tree starts from. Set once on the main
    /// loop, under the app's permission authority lock, before the
    /// subagent's first turn runs, and never changed. Null for an instance,
    /// and for a subagent not yet bound to the host that started it, which
    /// falls back to the first instance. Borrowed: an instance outlives
    /// every subagent in its tree.
    root_instance: ?*Agent = null,
    /// A subagent's current run, which sets its turns' model, effort, and
    /// authority. Null for an instance. Owned.
    child_run: ?child_run_mod.ChildRun = null,
    /// The profile this agent runs in, `main` until one is loaded.
    profile: profiles.Held = .{},
    /// fx's tools narrowed to `profile`, in its arena, or null for all of them.
    profile_tools: ?tool_set.ToolSet = null,
    /// An instance's chat number for `/trace` (`diagnostics.openChat`), or 0
    /// before its first use. Any thread reads it, so a threaded build reaches
    /// it only atomically; a single-threaded build may lack 64-bit atomics. A
    /// subagent's work belongs to its instance's chat.
    trace_chat: u64 = 0,
    /// What this instance's session held when this process resumed it, or
    /// null for a session that started here. Main loop only.
    trace_restored: ?TraceRestored = null,

    /// Initializes every field to its declared default in place so callers do
    /// not materialize a full `Agent` aggregate or its large nested runtimes.
    pub fn initInto(self: *Agent) void {
        @setEvalBranchQuota(10_000);
        const agent_info = @typeInfo(Agent).@"struct";
        inline for (agent_info.field_names, agent_info.field_types, agent_info.field_attrs) |field_name, field_type, field_attrs| {
            if (comptime std.mem.eql(u8, field_name, "session") or
                std.mem.eql(u8, field_name, "session_persistence") or
                std.mem.eql(u8, field_name, "worker")) continue;
            if (comptime field_type == void) {
                @field(self.*, field_name) = {};
                continue;
            }
            @field(self.*, field_name) = field_attrs.defaultValue(field_type).?;
        }
        self.session.initInto(max_history_turns);
        self.session_persistence.initInto();
        self.worker.initInto();
    }

    /// This instance's chat number, opened on its first use.
    pub fn traceChat(self: *Agent) u64 {
        if (comptime builtin.single_threaded) {
            if (self.trace_chat == 0) self.trace_chat = diagnostics.openChat();
            return self.trace_chat;
        }
        const chat = @atomicLoad(u64, &self.trace_chat, .acquire);
        if (chat != 0) return chat;
        const opened = diagnostics.openChat();
        const raced = @cmpxchgStrong(u64, &self.trace_chat, 0, opened, .acq_rel, .acquire) orelse return opened;
        diagnostics.closeChat(opened);
        return raced;
    }

    /// Closes this instance's chat, as its session ends; its next use opens
    /// a new one, so the next session's trace never counts this one's work.
    pub fn closeTraceChat(self: *Agent) void {
        const chat = if (comptime builtin.single_threaded) taken: {
            defer self.trace_chat = 0;
            break :taken self.trace_chat;
        } else @atomicRmw(u64, &self.trace_chat, .Xchg, 0, .acq_rel);
        if (chat != 0) diagnostics.closeChat(chat);
    }

    /// Waits until this agent's worker thread ended, or until the awake-clock
    /// time `deadline_ms` passed. Returns whether it ended, and then joins it,
    /// which returns at once. An agent with no worker thread has ended.
    pub fn waitWorkerEnded(self: *Agent, io: std.Io, deadline_ms: i64) bool {
        const thread = self.worker_thread orelse return true;
        while (!self.worker_ended.isSet()) {
            const left_ms = deadline_ms - std.Io.Clock.awake.now(io).toMilliseconds();
            if (left_ms <= 0) return false;
            const deadline = std.Io.Clock.Timestamp.fromNow(io, .{ .raw = .fromMilliseconds(left_ms), .clock = .awake });
            // A spurious wakeup also reports a timeout, so the event decides.
            self.worker_ended.waitTimeout(io, .{ .deadline = deadline }) catch |err| switch (err) {
                error.Timeout => {},
                error.Canceled => return false,
            };
        }
        thread.join();
        self.worker_thread = null;
        return true;
    }
};

test "an agent's worker that ended is joined at once, and one that runs past the deadline is left running" {
    const io = std.testing.io;
    const Worker = struct {
        fn run(agent: *Agent, go: *std.Io.Event) void {
            go.waitUncancelable(std.testing.io);
            agent.worker_ended.set(std.testing.io);
        }
    };
    var agent: Agent = .{};
    var go: std.Io.Event = .unset;
    agent.worker_thread = try std.Thread.spawn(.{}, Worker.run, .{ &agent, &go });
    const now = std.Io.Clock.awake.now(io).toMilliseconds();
    try std.testing.expect(!agent.waitWorkerEnded(io, now + 10));
    try std.testing.expect(agent.worker_thread != null);
    go.set(io);
    try std.testing.expect(agent.waitWorkerEnded(io, now + 60_000));
    try std.testing.expectEqual(@as(?std.Thread, null), agent.worker_thread);
}
