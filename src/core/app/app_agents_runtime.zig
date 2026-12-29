//! The interactive app's agents besides main, and how the main loop works for
//! each one. A subagent runs main's own code on its own conversation, so the
//! loop handles its events exactly like main's: in that agent's context, with
//! its transcript and paced text on the screen, swapped back before anything
//! paints.

const std = @import("std");
const fmt_rt = @import("../shared/fmt_rt.zig");
const experiment_build = @import("../config/experiment_build.zig");
const experiments = @import("../config/experiments.zig");
const host_target = @import("../hosts/target.zig");
const intercom = @import("../intercom/intercom.zig");
const agent_mentions = @import("../agent_mentions/agent_mentions.zig");
const mention_picker = @import("../input/mention_picker.zig");
const input_loop_guard = @import("../shared/input_loop_guard.zig");
const builtin = @import("builtin");
const agents = @import("../agents/agents.zig");
const monitor = @import("../monitor/monitor.zig");
const question_prompt = @import("../agent/question_prompt.zig");
const approval_prompt = @import("../permissions/approval_prompt.zig");
const wait_card = @import("../agent/wait_card.zig");
const composer_stash = @import("../input/composer_stash.zig");
const image_attachments = @import("../images/image_attachments.zig");
const transcript_runtime = @import("../../ui/transcript/runtime.zig");
const assistant_pacer = @import("../../ui/assistant/pacer.zig");
const app_permission_runtime = @import("app_permission_runtime.zig");
const app_session_runtime = @import("app_session_runtime.zig");
const app_lifecycle = @import("app_lifecycle.zig");
const app_commands = @import("app_commands.zig");
const DroppedPrompts = app_session_runtime.DroppedPrompts;
const app_agent_runtime = @import("app_agent_runtime.zig");
const ui_render = @import("../../ui/render.zig");
const render_input = @import("../../ui/footer/render_input.zig");
const approval_ui = @import("../../ui/footer/approval_ui.zig");
const program_status = @import("../../ui/terminal/program_status.zig");
const agents_menu_presentation = @import("../../ui/footer/agents_menu_presentation.zig");
const session_mod = @import("../session/session.zig");
const input_interrupt_runtime = @import("input_interrupt_runtime.zig");
const app_worker_runtime = @import("app_worker_runtime.zig");
const input_submit_runtime = @import("input_submit_runtime.zig");
const app_process_runtime = @import("app_process_runtime.zig");
const runtime_profile = @import("../hosts/runtime_profile.zig");
const continuation = @import("../continuation/continuation.zig");
const provider_runtime = @import("provider_runtime.zig");
const model_capabilities = @import("../config/model_capabilities.zig");
const profiles = @import("../profiles/profiles.zig");
const worker_status = @import("../output/worker_status.zig");
const subagent_execution = @import("../subagent/execution.zig");
const subagent_tool_host = @import("../subagent/tool_host.zig");
const subagent_authority = @import("../subagent/authority.zig");
const subagent_reports = @import("../subagent/reports.zig");
const subagent_delivery_test_controls = @import("../subagent/delivery_test_controls.zig");
const subagent_child_state = @import("../subagent/child_state.zig");
const worker_runtime = @import("../agent/worker_runtime.zig");
const loop_wake = @import("../agent/loop_wake.zig");
const permission_request = @import("../permissions/permission_request.zig");
const io_mod = @import("../shared/io.zig");
const cond_wait = @import("../shared/cond_wait.zig");
const testing_event = @import("../shared/testing_event.zig");
const testing_threads = @import("../shared/testing_threads.zig");
const activity_status = @import("../output/activity_status.zig");
const debug_trace = @import("../shared/debug_trace.zig");
const shared_theme = @import("../shared/theme.zig");
const sort_utils = @import("../shared/sort_utils.zig");
const ascii_case = @import("../shared/ascii_case.zig");
const types = @import("../shared/types.zig");
const tool_presentation = @import("../tooling/tool_presentation.zig");

const Allocator = std.mem.Allocator;
const TranscriptRuntime = transcript_runtime.TranscriptRuntime;
const AssistantPacer = assistant_pacer.AssistantPacer;

/// What the screen holds for an agent while another agent is on it: the
/// agent's transcript, the assistant text still waiting to be paced out, and
/// the composer's unsent draft. The agent on screen keeps an empty one.
pub const ScreenSlot = struct {
    transcript: transcript_runtime.TranscriptSlot = .{},
    pacer: AssistantPacer = .{},
    draft: composer_stash.State = .{},
    /// The agent's fast mode while it is out of context: `App.fast_mode`
    /// always holds the one of the agent in context, as in a second fx.
    fast_mode: bool = false,

    /// Initializes every field to its declared default in place so callers do
    /// not materialize the full `transcript` or `draft` payloads.
    pub fn initInto(self: *ScreenSlot) void {
        const slot_info = @typeInfo(ScreenSlot).@"struct";
        inline for (slot_info.field_names, slot_info.field_types, slot_info.field_attrs) |field_name, field_type, field_attrs| {
            if (comptime std.mem.eql(u8, field_name, "transcript") or
                std.mem.eql(u8, field_name, "draft")) continue;
            @field(self.*, field_name) = field_attrs.defaultValue(field_type).?;
        }
        TranscriptRuntime.initSlotInto(&self.transcript);
        self.draft.initInto();
    }

    pub fn deinit(self: *ScreenSlot, alloc: Allocator) void {
        TranscriptRuntime.deinitSlot(&self.transcript, alloc);
        self.pacer.deinit(alloc);
        self.draft.deinit(alloc);
        self.* = undefined;
    }
};

/// A subagent the app runs as a full agent. Heap-allocated, so its address
/// stays fixed for its worker thread and for the loop's context pointer.
pub const ChildAgent = struct {
    /// The child's session id. Owned; post-publish writes run on the main loop under `authority_mutex`.
    id: []u8,
    agent: agents.Agent = .{},
    screen: ScreenSlot = .{},
    /// Slot-thread turns bound to this agent's worker. The agent is freed
    /// only once none is left.
    bound: subagent_execution.HostedRelease = .{},
    /// Whether this process has built the agent's notebook from its saved
    /// conversation. Later turns append to it live.
    view_built: bool = false,
    /// Whether this agent holds its own session, opened on its first run in
    /// this process and kept until main's session ends.
    session_attached: bool = false,
    /// Last reply in a lazily restored child's saved history. Live turns use
    /// the agent's history; this cache avoids reading disk on every redraw.
    saved_reply_at_ms: i64 = 0,
    /// The host that started it: main's, or its parent subagent's own.
    /// Its session opens through it, and its own subagents'
    /// authority comes from that host's resolver. Written on the main loop
    /// and read by resolvers on other threads, both under main's authority
    /// lock. Borrowed: that host outlives it.
    parent_host: ?*subagent_tool_host.Runtime = null,
    /// The name its parent gave it, such as `reviewer`, from its first run.
    /// Empty for a one-off. Owned; post-publish writes run on the main loop under `authority_mutex`.
    name: []u8 = &.{},
    /// The profile it runs in, from its host's list. Empty until the list is
    /// read. Owned.
    profile: []u8 = &.{},
    /// What it is for, from its host's saved list: one line, set when its
    /// parent started it, which the agent list shows while it has no title
    /// and searches. Empty until the list syncs or its first run starts, and
    /// for a one-off. Owned.
    purpose: []u8 = &.{},
    /// Where its current approval and question come in the order its tree's
    /// prompts were asked (`App.prompt_order`), so the instance's screen
    /// shows the oldest first. Meaningful only while that prompt is active.
    /// Main loop only.
    approval_asked: u64 = 0,
    question_asked: u64 = 0,
    /// Where the wait only the person can continue comes in that same order
    /// (`App.prompt_order`), stamped once when the wait begins, so a view's
    /// copy of it can tell the wait it holds from a newer one. Main loop only.
    wait_asked: u64 = 0,
    /// The `approval_asked` stamp of the approval its parent was to answer
    /// that the person last heard waits on them, or 0
    /// (`announceUnansweredApprovals`). Main loop only.
    announced_approval: u64 = 0,
    /// How its last turn ended, which its row and its footer name once none
    /// is going (`LastEnd`). Main loop only.
    last_end: LastEnd = .done,
    /// Its own record in the terminal's program status. Main loop only.
    status_record: program_status.SubagentRecord = .{},
    /// Whether it may hold that record on this pass
    /// (`reportSubagentStatus`). Main loop only.
    status_slot: bool = false,
    /// Backs `footerLabel`.
    label_buf: [160]u8 = undefined,

    /// Initializes every field in place with owned `id`, delegating `agent` and
    /// `screen` to their `initInto` methods without copying `label_buf`.
    pub fn initInto(self: *ChildAgent, id: []u8) void {
        const child_info = @typeInfo(ChildAgent).@"struct";
        inline for (child_info.field_names, child_info.field_types, child_info.field_attrs) |field_name, field_type, field_attrs| {
            if (comptime std.mem.eql(u8, field_name, "id") or
                std.mem.eql(u8, field_name, "agent") or
                std.mem.eql(u8, field_name, "screen") or
                std.mem.eql(u8, field_name, "label_buf")) continue;
            @field(self.*, field_name) = field_attrs.defaultValue(field_type).?;
        }
        self.id = id;
        self.label_buf = undefined;
        self.agent.initInto();
        self.screen.initInto();
    }

    /// How fx names the agent to the user: its name, or its id without one.
    pub fn displayName(self: *const ChildAgent) []const u8 {
        return if (self.name.len > 0) self.name else self.id;
    }

    /// The footer's name for it on its own screen, marked with how its last
    /// turn ended while none of its turns is going: done, failed, or
    /// stopped, as its row says. Valid until the next call; only the main
    /// loop paints.
    fn footerLabel(self: *ChildAgent) []const u8 {
        if (self.workGoing()) return self.displayName();
        return std.mem.print(&self.label_buf, "{s} · {s}", .{ self.displayName(), @tagName(self.last_end) }) catch self.displayName();
    }

    /// Whether a turn of its is running, waiting to run, or finished with
    /// its events not yet applied: main's run, the user's, or steering left
    /// over from either. Its paced output is checked where its screen is;
    /// see `turnGoing`.
    fn workGoing(self: *ChildAgent) bool {
        if (self.agent.child_run) |*run| if (run.inFlight()) return true;
        return turnInFlight(&self.agent) or self.agent.worker.hasPendingEvents();
    }

    /// Whether it has events for the loop to handle or assistant text left to
    /// pace out in `pacer`, the pacer that holds its text (`pacerOf`).
    fn hasUnapplied(self: *ChildAgent, pacer: *AssistantPacer, worker: WorkerRead) bool {
        return worker.eventsPending(&self.agent) or pacer.hasPending() or pacer.hasTail();
    }
};

/// An agent in the switch list, such as the row Delete closes or the row
/// above a closed agent: a subagent, or an instance with null for the first.
const ListedAgent = struct { agent: ?*ChildAgent };

/// How a subagent's last turn ended, which its row and its footer name once
/// no turn is going. The tag names are the footer's words. A turn the user
/// typed on its screen counts, as it does in the report to its parent.
const LastEnd = enum {
    /// Its last turn completed, or it has not run.
    done,
    /// Its last turn failed, as the report to its parent says.
    failed,
    /// Its last turn was stopped or cancelled, by the user, by its parent,
    /// or by fx quitting: the report says it was cancelled or interrupted.
    stopped,

    /// What the host's record of a finished work leaves here. The record
    /// is what a restart keeps. A work that never reached the subagent,
    /// which its parent's report says fx stopped, reads as stopped.
    fn of(outcome: ?subagent_child_state.Outcome) LastEnd {
        return switch (outcome orelse return .done) {
            .completed => .done,
            .failed => .failed,
            .cancelled, .interrupted, .lost => .stopped,
        };
    }
};

/// How a turn that ended as `outcome` ends the work it ran for. This is the
/// one mapping behind the row's mark (`LastEnd`), the host's record of a turn
/// the user typed, and the outcome that ends a turn its parent started
/// (`endRun`), which is also how the report to the parent words it.
/// `handed_off` is whether the turn ended by handing off to the user's image
/// or `$skill`: the work is then done, not cancelled.
fn workOutcome(handed_off: bool, outcome: types.TurnPresentationOutcome) subagent_child_state.Outcome {
    return switch (outcome) {
        .completed => .completed,
        .failed => .failed,
        .interrupted => if (handed_off) .completed else .cancelled,
        .paused => .cancelled,
    };
}

/// What the slot thread of a run its parent started waits for, for a work
/// that ended as `outcome`. The record has five outcomes and the slot thread
/// three; `workOutcome` gives only the first three, so the last two arms stand
/// for a work that did not finish.
fn completionOf(outcome: subagent_child_state.Outcome) agents.ChildRunCompletion.Outcome {
    return switch (outcome) {
        .completed => .completed,
        .failed => .failed,
        .cancelled, .interrupted, .lost => .cancelled,
    };
}

/// What a session switch's stop of its subagents ended: how many had work running, and the prompts they dropped
/// before they started.
pub const SwitchStop = struct { working: usize = 0, dropped: DroppedPrompts = .{} };

/// A key that arms, and then closes, the highlighted row of the agent list
/// when the search is empty, and edits the search when it holds text:
/// Backspace, in any encoding of it, or forward Delete.
pub const CloseKey = enum { backspace, delete };

/// The agent list ↓, Ctrl+X, and `/agents` open. Its rows are every open
/// agent in switch order, built each time it is drawn so each shows what it
/// is doing now. It opens on the agent on screen, and its highlight is a
/// preview: moving it shows the agent it lands on, Enter keeps that agent,
/// and Esc or Ctrl+X go back to `origin`. Up on the first row closes it with
/// the agent shown kept (`tests/tla/agents_menu/spec/AgentsMenu.tla`).
pub const AgentsMenu = struct {
    open: bool = false,
    /// The highlighted agent's place in the switch list, from 0, as
    /// `switchList` last found `highlight` there.
    selected: usize = 0,
    window_start: usize = 0,
    /// The highlighted agent while `open`, which is the agent on screen
    /// unless a search hides that one. It stays on its agent while rows
    /// start, reorder, and close around it.
    highlight: Highlight = .on_screen,
    /// The agent the list opened on, which Esc, Ctrl+X, and Ctrl+C show
    /// again, while `open`. Once it closed they keep the agent shown:
    /// `dropHosted` puts it back on `.on_screen`, and a closed first
    /// instance is no longer listed.
    origin: Highlight = .on_screen,
    /// The agent whose close the first Delete armed, until the second
    /// closes it or another key disarms it. Compared by address only.
    close_armed: ?ListedAgent = null,
    /// The close key whose presses have edited the search since a key other
    /// than it was last pressed in the list. While it is set, that key does
    /// nothing on an empty search, so one held down to clear a search never
    /// goes on to arm and close an agent
    /// (`tests/tla/agents_menu/spec/AgentsMenu.tla` RunNeverCloses).
    edit_run: ?CloseKey = null,
    /// The draft of the agent on screen, set aside while the composer is
    /// the list's search box, and back in the composer once the list closes.
    draft: ?composer_stash.State = null,
    /// Backs the rows the last projection showed. Owned.
    rows: std.ArrayList(render_input.AgentsMenuRow) = .empty,
    /// Backs the instance names in `rows`, such as "fx 12". Owned.
    names: std.ArrayList(u8) = .empty,
    /// Backs each subagent row's state with the time its turn has run, such
    /// as "working 12s". Owned.
    activities: std.ArrayList(u8) = .empty,
    /// The originating top-level instance whose running monitors appear below
    /// the agent rows while `open`. Kept stable while arrowing previews other
    /// agents; closing that instance invalidates it to `.none` so a same-named
    /// monitor in another instance is never reused.
    monitor_owner: MonitorOwner = .none,
    /// Stable ID of the highlighted monitor row (such as "mon-1"), or null
    /// when an agent row is highlighted. Owned.
    selected_monitor_id: ?[]u8 = null,
    /// Backs the monitor row strings in `rows` from the last projection. Owned.
    monitor_rows: []monitor.menu.Row = &.{},
    /// Backs each monitor row's formatted summary, such as "every 5m · 4/100".
    /// Owned.
    monitor_summaries: std.ArrayList(u8) = .empty,
    /// Context kept while the monitor detail screen is open from this picker,
    /// so Esc returns to this picker and a second Esc restores `origin`. Owned.
    monitor_detail_return: ?MonitorDetailReturn = null,

    /// Initializes every field to its declared default in place without
    /// materializing the optional `draft` payload.
    pub fn initInto(self: *AgentsMenu) void {
        const menu_info = @typeInfo(AgentsMenu).@"struct";
        inline for (menu_info.field_names, menu_info.field_types, menu_info.field_attrs) |field_name, field_type, field_attrs| {
            if (comptime std.mem.eql(u8, field_name, "draft")) continue;
            @field(self.*, field_name) = field_attrs.defaultValue(field_type).?;
        }
        self.draft = null;
    }

    pub fn deinit(self: *AgentsMenu, alloc: Allocator) void {
        self.rows.deinit(alloc);
        self.names.deinit(alloc);
        self.activities.deinit(alloc);
        self.clearSelectedMonitor(alloc);
        self.replaceMonitorRows(alloc, &.{});
        self.monitor_summaries.deinit(alloc);
        self.clearMonitorDetailReturn(alloc);
        if (self.draft) |*draft| draft.deinit(alloc);
        self.initInto();
    }

    fn clearSelectedMonitor(self: *AgentsMenu, alloc: Allocator) void {
        if (self.selected_monitor_id) |id| alloc.free(id);
        self.selected_monitor_id = null;
    }

    fn setSelectedMonitor(self: *AgentsMenu, alloc: Allocator, id: []const u8) Allocator.Error!void {
        if (self.selected_monitor_id) |current| {
            if (std.mem.eql(u8, current, id)) return;
        }
        const copy = try alloc.dupe(u8, id);
        self.clearSelectedMonitor(alloc);
        self.selected_monitor_id = copy;
    }

    fn replaceMonitorRows(self: *AgentsMenu, alloc: Allocator, next: []monitor.menu.Row) void {
        if (comptime !monitor.supported) return;
        for (self.monitor_rows) |row| row.deinit(alloc);
        if (self.monitor_rows.len > 0) alloc.free(self.monitor_rows);
        self.monitor_rows = next;
    }

    fn clearMonitorDetailReturn(self: *AgentsMenu, alloc: Allocator) void {
        if (self.monitor_detail_return) |ret| alloc.free(ret.monitor_id);
        self.monitor_detail_return = null;
    }

    /// The originating top-level instance whose monitors this menu shows.
    /// Invalidated to `.none` when that instance closes, never rebound to a
    /// different instance.
    const MonitorOwner = union(enum) {
        none,
        first,
        instance: *ChildAgent,
    };

    const MonitorDetailReturn = struct {
        origin: Highlight,
        monitor_owner: MonitorOwner,
        monitor_id: []u8,
    };

    /// One agent the list keeps, null for the first instance, compared by
    /// address only; or the agent on screen, once that agent closed.
    /// `dropHosted` puts the highlight and the origin back on the agent on
    /// screen before it frees the agent, so neither names a freed agent or
    /// one that took its address.
    const Highlight = union(enum) {
        on_screen,
        agent: ?*ChildAgent,
    };
};

/// Room for an instance's formatted label, including a disambiguated session
/// handle (`adj-noun.ffff`, 22 bytes) and multi-instance position (` 64/64`).
pub const max_instance_label_bytes = agents.max_instance_label_bytes;
/// Room for a subagent row's state with the time its turn has run, such
/// as "working 59m59s".
const activity_bytes = 32;
/// Room for a monitor row's formatted summary, such as
/// "every 5m · until ^MAIN GREEN$ · 4/100".
const monitor_summary_bytes = 96;

/// What an instance is doing, as the instance list shows it, most urgent
/// first.
const InstanceState = enum {
    needs_approval,
    has_question,
    /// A request only the user can continue, such as one out of credits.
    needs_you,
    /// A wait the view on screen shows in its card, so the person acts on it
    /// there. It still needs the person, so it sorts with the waiting rows,
    /// and `busyAs` keeps `busiest` and herdr quiet for it.
    waiting,
    working,
    /// An idle instance that holds at least one active non-reminder monitor
    /// (stream or scheduled command).
    monitoring,
    finished,
    idle,
    /// A subagent that is not busy, whose last turn failed or was stopped
    /// (`LastEnd`). Listed after idle: it asks no more than idle does, so
    /// it sorts where idle does and never outranks it.
    failed,
    stopped,

    fn label(self: InstanceState) []const u8 {
        return switch (self) {
            .needs_approval => "needs approval",
            .has_question => "has a question",
            .needs_you => "needs you",
            .waiting => "waiting",
            .working => "working",
            .monitoring => "monitoring",
            .finished => "finished",
            .idle => "idle",
            .failed => "failed",
            .stopped => "stopped",
        };
    }

    /// Where the row sorts: a wait the view shows still needs the person, so
    /// it sorts first with the other rows that do, even though the footer
    /// and herdr stay quiet for it (`busyAs`).
    fn urgency(self: InstanceState) Urgency {
        return switch (self) {
            .needs_approval, .has_question, .needs_you, .waiting => .attention,
            .working, .monitoring => .working,
            .finished, .idle, .failed, .stopped => .idle,
        };
    }

    /// How bright the agent list draws it.
    fn tone(self: InstanceState) render_input.AgentStateTone {
        return switch (self) {
            .needs_approval, .has_question, .needs_you => .needs_user,
            .waiting, .working, .monitoring, .finished => .active,
            .idle, .failed, .stopped => .idle,
        };
    }
};

/// How soon an agent needs the user, which orders a fx's subagents in the
/// agent list: one waiting for the user first, then one working, then the rest.
const Urgency = enum(u2) {
    attention,
    working,
    idle,

    /// The more urgent of `self` and `other`.
    fn atLeast(self: Urgency, other: Urgency) Urgency {
        return if (@backingInt(other) < @backingInt(self)) other else self;
    }
};

/// What the busiest open agent is doing (`Runtime.busiest`), most urgent
/// first. A finished turn counts as idle.
pub const Busiest = enum { needs_approval, has_question, needs_you, working, idle };

/// An agent that restarting fx, as an upgrade does, would stop while it
/// waits for the user, and what it waits for (`Runtime.needsUserElsewhere`).
/// `doing` is never `.working` or `.idle`.
pub const BusyAgent = struct { name: []const u8, doing: Busiest };

/// One subagent as `/trace` shows it (`Runtime.traceRows`): what the agent
/// list says of it, and its status row. Every string but `status` borrows
/// from the app, so a row is read on the main loop before anything changes.
pub const TraceRow = struct {
    /// Its session ID, the name of its folder in the session store.
    id: []const u8,
    /// The name its parent gave it, or empty for a one-off.
    name: []const u8,
    profile: []const u8,
    title: []const u8,
    /// What it is doing, as the agent list says, such as `needs_you`, or
    /// `unavailable` in a crash report while its worker lock is busy.
    state: []const u8,
    model: []const u8,
    effort: []const u8,
    /// Its status row, such as a failed request that waits for the user, or
    /// empty. Owned by the allocator `traceRows` was given.
    status: []const u8,
    /// The host that started it, whose registry holds its work, or null
    /// before it is bound.
    host: ?*subagent_tool_host.Runtime,
    /// The chat of the instance whose tree it is in (`agents.traceChatOf`).
    chat: u64 = 0,
};

/// What an agent in `state` is doing for a state that stands for others,
/// or null when it is idle. A finished turn counts as idle.
fn busyAs(state: InstanceState) ?Busiest {
    return switch (state) {
        .needs_approval => .needs_approval,
        .has_question => .has_question,
        .needs_you => .needs_you,
        // The person is acting on it in the view they are on, so a pane that
        // stands for the whole process is not blocked by it.
        .waiting => .working,
        .working, .monitoring => .working,
        .finished, .idle, .failed, .stopped => null,
    };
}

/// What `state` waits for the user for, or null when it does not: what
/// `busyAs` says, without its working case.
fn waitsForUserAs(state: InstanceState) ?Busiest {
    const busy = busyAs(state) orelse return null;
    return if (busy == .working) null else busy;
}

/// The more urgent of `a` and `b`; `InstanceState` lists the most urgent
/// first.
fn moreUrgent(a: InstanceState, b: InstanceState) InstanceState {
    return if (@backingInt(a) <= @backingInt(b)) a else b;
}

/// `request_waits` is whether the agent's status row shows a request that
/// waits for the user. `last_end` is how a subagent's last turn ended, and
/// `.done` for an instance, whose states it never changes.
fn instanceStateWithMonitors(
    agent: *agents.Agent,
    request_waits: bool,
    last_end: LastEnd,
    worker: WorkerRead,
    monitors_enabled: bool,
) InstanceState {
    if (agent.approval_prompt.isActive() and !agent.approval_prompt.isPeerMessage()) return .needs_approval;
    if (agent.question_prompt.isActive()) return .has_question;
    if (request_waits) return .needs_you;
    if (worker.inFlight(agent)) return .working;
    if (monitor.supported and worker == .live and monitors_enabled and agent.monitors.activity().count > 0) return .monitoring;
    if (agent.finished_unseen) return .finished;
    return switch (last_end) {
        .done => .idle,
        .failed => .failed,
        .stopped => .stopped,
    };
}

/// Whether one of `agent`'s turns is going or queued.
fn turnInFlight(agent: *agents.Agent) bool {
    return agent.worker.isProcessing() or agent.worker.queuedPromptCount() > 0;
}

/// How an agent's state reads its worker. `live` takes the worker lock for
/// each read, and only for a read the state turns on. `snapshot` is what one
/// try of that lock read, for a crash report, which never waits on a worker
/// (`Runtime.traceRows`).
const WorkerRead = union(enum) {
    live,
    snapshot: *const worker_runtime.StateSnapshot,

    /// `turnInFlight`.
    fn inFlight(self: WorkerRead, agent: *agents.Agent) bool {
        return switch (self) {
            .live => turnInFlight(agent),
            .snapshot => |state| state.processing or state.queued_count > 0,
        };
    }

    /// Whether events wait for the main loop.
    fn eventsPending(self: WorkerRead, agent: *agents.Agent) bool {
        return switch (self) {
            .live => agent.worker.hasPendingEvents(),
            .snapshot => |state| state.pending_event_count > 0,
        };
    }
};

/// Whether a request that waits for `need` is one a subagent's parent may
/// send again: a refused one. A sign-in, credits, the content filter, or a
/// request too long is the user's.
fn parentMayResend(need: @FieldType(types.RouteRecoveryStatus, "need")) bool {
    return switch (need orelse return false) {
        .rejected => true,
        .sign_in, .quota, .daily_limit, .content_filter, .too_long => false,
    };
}

/// What the user reads when a subagent's message reaches an agent that stops
/// for fx's restart (`noteMessageDroppedForRestart`). The message is gone
/// either way, but a prompt or a second Ctrl+G can still put the restart off,
/// so it never says fx restarts.
const message_dropped_for_restart_notice = "a message from {s} came while fx waits to restart and was not delivered";

const FastModeFakeApp = struct {
    main_agent: agents.Agent = .{},
    main_screen: ScreenSlot = .{},
    fast_mode: bool = false,
    screen_owner: ?*agents.Agent = null,
    child_agents: struct { items: []const *ChildAgent = &.{} } = .{},
    instances: struct { first_open: bool = true } = .{},
};

test "a closed first instance reads no fast mode from the instance on show" {
    var shown: agents.Agent = .{};
    var app: FastModeFakeApp = .{
        .fast_mode = true,
        .main_screen = .{ .fast_mode = true },
        .screen_owner = &shown,
        .instances = .{ .first_open = false },
    };

    // The closed slot still holds an old mode, but nothing reads or writes it.
    try std.testing.expect(!Runtime(FastModeFakeApp).fastModeOf(&app, &app.main_agent));
    try std.testing.expect(Runtime(FastModeFakeApp).fastModeOf(&app, &shown));
    Runtime(FastModeFakeApp).setFastModeFor(&app, &app.main_agent, false);
    try std.testing.expect(app.main_screen.fast_mode);
    try std.testing.expect(app.fast_mode);
}

test "the notice for a message dropped while fx waits to restart never says fx restarts" {
    const NoticeApp = struct {
        alloc: std.mem.Allocator,
        main_agent: agents.Agent = .{},
        topic: std.ArrayList(u8) = .empty,
        body: std.ArrayList(u8) = .empty,
        count: usize = 0,

        pub fn agent(self: *@This()) *agents.Agent {
            return &self.main_agent;
        }

        pub fn writeDomainNotice(self: *@This(), notice: types.SemanticNotice, _: bool) !void {
            self.count += 1;
            try self.topic.appendSlice(self.alloc, notice.topic);
            try self.body.appendSlice(self.alloc, notice.body);
        }
    };
    var app = NoticeApp{ .alloc = std.testing.allocator };
    defer app.topic.deinit(std.testing.allocator);
    defer app.body.deinit(std.testing.allocator);

    try Runtime(NoticeApp).noteMessageDroppedForRestart(&app, &app.main_agent, "app", 12);
    try std.testing.expectEqual(@as(usize, 1), app.count);
    try std.testing.expectEqualStrings("update", app.topic.items);
    try std.testing.expectEqualStrings("a message from app came while fx waits to restart and was not delivered", app.body.items);
    try std.testing.expect(std.mem.find(u8, app.body.items, "restarts without") == null);
}

test "a subagent's parent may send again only a refused request" {
    try std.testing.expect(parentMayResend(.rejected));
    for ([_]@FieldType(types.RouteRecoveryStatus, "need"){ null, .sign_in, .quota, .daily_limit, .content_filter, .too_long }) |need| {
        try std.testing.expect(!parentMayResend(need));
    }
}

test "a subagent's last work reads as done, failed, or stopped, as its parent's report words it" {
    const Outcome = subagent_child_state.Outcome;
    try std.testing.expectEqual(LastEnd.done, LastEnd.of(null));
    try std.testing.expectEqual(LastEnd.done, LastEnd.of(Outcome.completed));
    try std.testing.expectEqual(LastEnd.failed, LastEnd.of(Outcome.failed));
    // Stopped by the user, stopped by its parent, or cut short by fx quitting
    // are cancelled; fx stopping mid-turn is interrupted; fx stopping before
    // the message arrived is lost. Its parent's report says fx or the user
    // stopped it each time.
    for ([_]Outcome{ .cancelled, .interrupted, .lost }) |outcome| {
        try std.testing.expectEqual(LastEnd.stopped, LastEnd.of(outcome));
    }
    // The footer's words are the tags.
    try std.testing.expectEqualStrings("done", @tagName(LastEnd.done));
    try std.testing.expectEqualStrings("failed", @tagName(LastEnd.failed));
    try std.testing.expectEqualStrings("stopped", @tagName(LastEnd.stopped));
}

test "a turn's end becomes its work's outcome in one place, which the row and the parent's work both take" {
    const Ended = types.TurnPresentationOutcome;
    const Outcome = subagent_child_state.Outcome;
    const Case = struct { ended: Ended, handed_off: bool, outcome: Outcome, mark: LastEnd };
    // Every end, with and without a hand-off. A hand-off turns only an
    // interrupted turn into a finished one.
    const cases = [_]Case{
        .{ .ended = .completed, .handed_off = false, .outcome = .completed, .mark = .done },
        .{ .ended = .completed, .handed_off = true, .outcome = .completed, .mark = .done },
        .{ .ended = .failed, .handed_off = false, .outcome = .failed, .mark = .failed },
        .{ .ended = .failed, .handed_off = true, .outcome = .failed, .mark = .failed },
        .{ .ended = .interrupted, .handed_off = false, .outcome = .cancelled, .mark = .stopped },
        .{ .ended = .interrupted, .handed_off = true, .outcome = .completed, .mark = .done },
        .{ .ended = .paused, .handed_off = false, .outcome = .cancelled, .mark = .stopped },
        .{ .ended = .paused, .handed_off = true, .outcome = .cancelled, .mark = .stopped },
    };
    for (cases) |case| {
        const outcome = workOutcome(case.handed_off, case.ended);
        try std.testing.expectEqual(case.outcome, outcome);
        // The row names the work's outcome.
        try std.testing.expectEqual(case.mark, LastEnd.of(outcome));
        // The parent's work ends as the record has it, by the same name.
        try std.testing.expectEqualStrings(@tagName(outcome), @tagName(completionOf(outcome)));
        // Only a failed turn fails its work, which is when `endRun` keeps the
        // failure for the parent.
        try std.testing.expectEqual(case.ended == .failed, outcome == .failed);
    }
    // Each end is in the table, so a new one must be added to it.
    try std.testing.expectEqual(std.enums.values(Ended).len * 2, cases.len);
    // Every outcome the record can hold converts, the two a turn never gives
    // among them.
    const Work = agents.ChildRunCompletion.Outcome;
    try std.testing.expectEqual(Work.completed, completionOf(.completed));
    try std.testing.expectEqual(Work.failed, completionOf(.failed));
    for ([_]Outcome{ .cancelled, .interrupted, .lost }) |outcome| {
        try std.testing.expectEqual(Work.cancelled, completionOf(outcome));
    }
}

test "a failed or stopped row asks no more of the user than an idle one and sorts with it" {
    try std.testing.expectEqualStrings("failed", InstanceState.failed.label());
    try std.testing.expectEqualStrings("stopped", InstanceState.stopped.label());
    for ([_]InstanceState{ .failed, .stopped }) |state| {
        try std.testing.expectEqual(InstanceState.idle.urgency(), state.urgency());
        try std.testing.expectEqual(InstanceState.idle.tone(), state.tone());
        try std.testing.expect(busyAs(state) == null);
        // Never more urgent than another state that is not busy, so it never
        // stands for the busiest agent.
        try std.testing.expectEqual(InstanceState.idle, moreUrgent(.idle, state));
        try std.testing.expectEqual(InstanceState.working, moreUrgent(state, .working));
    }
}

test "an agent's state says how its last turn ended only when nothing else claims the row" {
    var agent: agents.Agent = .{};
    try std.testing.expectEqual(InstanceState.idle, instanceStateWithMonitors(&agent, false, .done, .live, true));
    try std.testing.expectEqual(InstanceState.failed, instanceStateWithMonitors(&agent, false, .failed, .live, true));
    try std.testing.expectEqual(InstanceState.stopped, instanceStateWithMonitors(&agent, false, .stopped, .live, true));
    // A request only the user can continue outranks it.
    try std.testing.expectEqual(InstanceState.needs_you, instanceStateWithMonitors(&agent, true, .failed, .live, true));
    // So does a turn going: the next turn starts over.
    agent.worker.worker_processing = true;
    try std.testing.expectEqual(InstanceState.working, instanceStateWithMonitors(&agent, false, .failed, .live, true));
    try std.testing.expectEqual(InstanceState.working, instanceStateWithMonitors(&agent, false, .stopped, .live, true));
    agent.worker.worker_processing = false;
    try std.testing.expectEqual(InstanceState.failed, instanceStateWithMonitors(&agent, false, .failed, .live, true));
}

test "a subagent's footer name says how its last turn ended once no turn is going" {
    var id = "writer-id".*;
    var child: ChildAgent = .{ .id = &id };
    try std.testing.expectEqualStrings("writer-id · done", child.footerLabel());
    child.last_end = .failed;
    try std.testing.expectEqualStrings("writer-id · failed", child.footerLabel());
    child.last_end = .stopped;
    try std.testing.expectEqualStrings("writer-id · stopped", child.footerLabel());
    // While a turn goes, the name stands alone, whatever the last one did.
    child.agent.worker.worker_processing = true;
    try std.testing.expectEqualStrings("writer-id", child.footerLabel());
}

test "wait card: the note reason names the kind and never the item" {
    // Only the sources main cannot answer are noted; a plain agent question is
    // not, because it is the subagent's own business (rule RULES D9). A failed
    // request's picker is noted once, by its wait, with the wait's reason.
    try std.testing.expect(questionNoteReason(.agent_question, false) == null);
    try std.testing.expect(questionNoteReason(.route_recovery, false) == null);
    try std.testing.expect(questionNoteReason(.compaction, false) == null);
    try std.testing.expectEqualStrings("an MCP server asks for input", questionNoteReason(.mcp_elicitation, false).?);
    try std.testing.expectEqualStrings("an MCP server asks to sign in", questionNoteReason(.mcp_elicitation, true).?);
    // Each reason is a fixed sentence: no URL, field name or value can ride it.
    for ([_]worker_runtime.QuestionPromptSource{ .route_recovery, .mcp_elicitation }) |source| {
        for ([_]bool{ false, true }) |sign_in| {
            const reason = questionNoteReason(source, sign_in) orelse continue;
            for ([_][]const u8{ "http", "://", "=", "?" }) |carried| {
                try std.testing.expect(std.mem.find(u8, reason, carried) == null);
            }
        }
    }
}

test "wait card: a shown wait sorts first and leaves the busy state alone" {
    // The row of a wait the view shows still needs the person, so it sorts in
    // the attention group.
    try std.testing.expectEqual(Urgency.attention, InstanceState.waiting.urgency());
    try std.testing.expectEqual(InstanceState.needs_you, moreUrgent(.needs_you, .waiting));
    try std.testing.expectEqual(InstanceState.waiting, moreUrgent(.waiting, .working));
    try std.testing.expectEqualStrings("waiting", InstanceState.waiting.label());
    // But the person is acting on it in the view they are on, so a pane that
    // stands for the whole process is not blocked by it.
    try std.testing.expectEqual(Busiest.working, busyAs(.waiting).?);
}

/// Slot threads and the main loop both use the hand-off list.
const handoff_alloc = std.heap.c_allocator;

/// Hand-offs from the subagent host's slot threads to the main loop. A slot
/// thread posts and waits; only the main loop takes, once each pass.
pub const Handoffs = struct {
    mutex: std.Io.Mutex = .init,
    /// Set when the app shuts down: nothing more is posted or taken, and
    /// every slot thread waiting for a hand-off is released.
    closed: bool = false,
    posts: std.ArrayList(*Post) = .empty,
    /// Test builds only: signaled under `mutex` when a slot thread queues a
    /// post or withdraws one, for a test that waits for the list to change.
    changed: if (builtin.is_test) std.Io.Condition else void = if (builtin.is_test) .init else {},
    /// Children's reports for the agents that own their hosts, in the order
    /// they were posted.
    reports: std.ArrayList(*ReportPost) = .empty,
    /// A delivery or post was appended and the app loop has not looked since.
    /// Stored before `loop_wake.notify()` and consumed once per arm recheck
    /// (`takeDeliveryPosted`, `tests/tla/loop_wake/LoopWake.tla`
    /// EveryEventDrawn) so a held post never busy-spins the loop.
    delivery_posted: std.atomic.Value(bool) = .init(false),

    /// Whether a delivery or post arrived since the last call. Safe from any
    /// thread with any lock held.
    pub fn takeDeliveryPosted(self: *Handoffs) bool {
        return self.delivery_posted.swap(false, .seq_cst);
    }

    fn deinit(self: *Handoffs) void {
        self.posts.deinit(handoff_alloc);
        self.reports.deinit(handoff_alloc);
        self.* = .{};
    }
};

/// A host's delivery on its way to the main loop: a child's report for the
/// agent that owns `host`, or a subagent's message to its parent. It owns
/// copies of what it carries, so the poster never waits: a slot thread that
/// waited on the loop could deadlock with a `/close` that joins it.
const ReportPost = struct {
    host: *subagent_tool_host.Runtime,
    kind: enum { report, message },
    /// For a message: whether the host's owner sent it, so it goes to the
    /// owner's own parent.
    from_owner: bool = false,
    agent: []u8,
    child_id: []u8,
    work_id: []u8,
    outcome: subagent_child_state.Outcome = .completed,
    /// The report's output, or the message's text.
    text: []u8,
    /// A report's count of the parent's messages a user's stop dropped.
    dropped: usize = 0,
    /// Who started a report's work and why it was cancelled.
    end: subagent_child_state.EndFacts = .{},
    /// Whether a report's child is idle once it goes.
    idle: bool = false,
    /// True when the delivery originated from a peer-tainted subagent turn.
    peer_tainted: bool = false,
    /// A message's lines the user typed in the turn that sent it.
    typed_lines: [][]u8 = &.{},
    /// Who started the turn that sent a message, read while that turn ran
    /// (`messageStartedBy`).
    started_by: ?subagent_reports.StartedBy = null,

    fn create(host: *subagent_tool_host.Runtime, delivery: subagent_tool_host.Delivery, started_by: ?subagent_reports.StartedBy) !*ReportPost {
        const post = try handoff_alloc.create(ReportPost);
        errdefer handoff_alloc.destroy(post);
        const agent, const child_id, const work_id, const text = switch (delivery) {
            .report => |report| .{ report.agent, report.child_id, report.work_id, report.output },
            .message => |message| .{ message.agent, message.child_id, "", message.text },
        };
        const owned_agent = try handoff_alloc.dupe(u8, agent);
        errdefer handoff_alloc.free(owned_agent);
        const owned_child = try handoff_alloc.dupe(u8, child_id);
        errdefer handoff_alloc.free(owned_child);
        const owned_work = try handoff_alloc.dupe(u8, work_id);
        errdefer handoff_alloc.free(owned_work);
        post.* = .{
            .host = host,
            .kind = if (delivery == .report) .report else .message,
            .from_owner = delivery == .message and delivery.message.to == .owners_parent,
            .agent = owned_agent,
            .child_id = owned_child,
            .work_id = owned_work,
            .outcome = if (delivery == .report) delivery.report.outcome else .completed,
            .text = try handoff_alloc.dupe(u8, text),
            .dropped = if (delivery == .report) delivery.report.dropped else 0,
            .end = if (delivery == .report) delivery.report.end else .{},
            .idle = delivery == .report and delivery.report.idle,
            .peer_tainted = delivery.isPeerTainted(),
            .started_by = if (delivery == .message) started_by else null,
        };
        if (delivery == .message) {
            // The others are freed by their own errdefers above.
            errdefer handoff_alloc.free(post.text);
            const typed = delivery.message.user_typed;
            const lines = try handoff_alloc.alloc([]u8, typed.len);
            var copied: usize = 0;
            errdefer {
                for (lines[0..copied]) |line| handoff_alloc.free(line);
                handoff_alloc.free(lines);
            }
            for (typed) |line| {
                lines[copied] = try handoff_alloc.dupe(u8, line);
                copied += 1;
            }
            post.typed_lines = lines;
        }
        return post;
    }

    fn destroy(self: *ReportPost) void {
        handoff_alloc.free(self.agent);
        handoff_alloc.free(self.child_id);
        handoff_alloc.free(self.work_id);
        handoff_alloc.free(self.text);
        for (self.typed_lines) |line| handoff_alloc.free(line);
        handoff_alloc.free(self.typed_lines);
        handoff_alloc.destroy(self);
    }
};

test "a message's hand-off keeps its own copy of what the user typed, and who started its turn" {
    var host: subagent_tool_host.Runtime = undefined;
    var first = "tell main hi".*;
    var second = "and bye".*;
    const lines = [_][]const u8{ &first, &second };
    const post = try ReportPost.create(&host, .{ .message = .{ .to = .owner, .agent = "reviewer", .child_id = "c1", .text = "hi", .user_typed = &lines } }, .user);
    defer post.destroy();
    // The sender's buffers change once the post is made.
    @memset(&first, 'x');
    @memset(&second, 'x');
    try std.testing.expectEqual(@as(usize, 2), post.typed_lines.len);
    try std.testing.expectEqualStrings("tell main hi", post.typed_lines[0]);
    try std.testing.expectEqualStrings("and bye", post.typed_lines[1]);
    try std.testing.expectEqual(@as(?subagent_reports.StartedBy, .user), post.started_by);
}

test "a report's hand-off keeps the count a user's stop dropped, and who started and stopped its work" {
    // Only the host's address is kept, so any will do.
    var host: subagent_tool_host.Runtime = undefined;
    const end: subagent_child_state.EndFacts = .{ .started_by = .user, .cause = .user_stop };
    const post = try ReportPost.create(&host, .{ .report = .{ .agent = "reviewer", .child_id = "c1", .work_id = "w1", .outcome = .cancelled, .output = "", .dropped = 2, .end = end } }, .user);
    defer post.destroy();
    try std.testing.expectEqual(@as(usize, 2), post.dropped);
    try std.testing.expectEqual(subagent_child_state.Outcome.cancelled, post.outcome);
    try std.testing.expectEqual(end, post.end);
    try std.testing.expect(!post.idle);
    // Only a message carries who started its turn; a report has `end` for that.
    try std.testing.expect(post.started_by == null);
    const idle = try ReportPost.create(&host, .{ .report = .{ .agent = "reviewer", .child_id = "c1", .work_id = "w2", .outcome = .completed, .output = "done", .idle = true } }, null);
    defer idle.destroy();
    try std.testing.expect(idle.idle);
}

/// Queues a host's delivery for the main loop, without waiting.
/// `started_by` is who started the turn that sends a message, from
/// `messageStartedBy`; a report ignores it. `AgentGone` once the app is
/// shutting down; a report then stays owed.
pub fn postDelivery(handoffs: *Handoffs, host: *subagent_tool_host.Runtime, delivery: subagent_tool_host.Delivery, started_by: ?subagent_reports.StartedBy) subagent_tool_host.PostReportError!void {
    const post = try ReportPost.create(host, delivery, started_by);
    {
        handoffs.mutex.lockUncancelable(io_mod.getIo());
        defer handoffs.mutex.unlock(io_mod.getIo());
        if (handoffs.closed) {
            post.destroy();
            return error.AgentGone;
        }
        handoffs.reports.append(handoff_alloc, post) catch {
            post.destroy();
            return error.OutOfMemory;
        };
        // The mark before the wake, matching `WorkerRuntime.requestPermissionWhen`
        // (`tests/tla/loop_wake/LoopWake.tla` EveryEventDrawn).
        handoffs.delivery_posted.store(true, .seq_cst);
    }
    loop_wake.notify();
}

/// One hand-off, on the posting slot thread's stack until the loop takes it.
pub const Post = struct {
    /// The run's turn context. Its child id names the agent. Borrowed.
    turn: *subagent_execution.TurnContext,
    /// Null to bind `turn` to its child agent's worker; otherwise the run to
    /// start there, moved to the agent when the loop takes it.
    run: ?agents.ChildRun = null,
    /// The message, sent to the agent as if typed. Borrowed.
    message: []const u8 = "",
    /// Whether this run resumes a turn that yielded for an upgrade restart
    /// instead of sending a new message.
    continues_yielded: bool = false,
    state: std.atomic.Value(State) = .init(.posted),
    /// Set once the main loop holds the run back while a turn of its child's
    /// is going or a scrollback handoff is pending. Only the main loop reads
    /// or writes it.
    held: bool = false,

    /// Set when the main loop settles the post, to wake the slot thread.
    settled: std.Io.Event = .unset,

    /// `restarting`: the agent's worker refused the run's message, as it
    /// refuses another agent's message while fx waits to restart for an
    /// upgrade, so the run's start says that cause and not a failure.
    pub const State = enum(u8) { posted, taken, failed, restarting, closed };

    /// Settles the post. Wakes the slot thread before the store: once it
    /// sees the new state it may return and free the post, so nothing
    /// touches the post afterwards.
    fn settle(self: *Post, state: State) void {
        self.settled.set(io_mod.getIo());
        self.state.store(state, .release);
    }
};

const PostError = error{ OutOfMemory, Cancelled, Failed, ReceiverRestarting };

/// Posts `post` and waits until the main loop takes it. Fails with
/// `Cancelled` when `cancel` is set first or the app shuts down, and with
/// `ReceiverRestarting` when the agent's worker refused it for fx's restart.
pub fn postAndWait(handoffs: *Handoffs, post: *Post, cancel: *std.atomic.Value(bool)) PostError!void {
    {
        handoffs.mutex.lockUncancelable(io_mod.getIo());
        defer handoffs.mutex.unlock(io_mod.getIo());
        // A cancel that is already set never queues the post, so the main loop cannot take it.
        if (handoffs.closed or cancel.load(.seq_cst)) return error.Cancelled;
        try handoffs.posts.append(handoff_alloc, post);
        if (builtin.is_test) handoffs.changed.broadcast(io_mod.getIo());
        // The mark before the wake, after appending
        // (`tests/tla/loop_wake/LoopWake.tla` EveryEventDrawn).
        handoffs.delivery_posted.store(true, .seq_cst);
    }
    loop_wake.notify();
    while (true) {
        switch (post.state.load(.acquire)) {
            .taken => return,
            .failed => return error.Failed,
            .restarting => return error.ReceiverRestarting,
            .closed => return error.Cancelled,
            .posted => {},
        }
        if (cancel.load(.seq_cst) and withdraw(handoffs, post)) return error.Cancelled;
        // Settling wakes this at once; the timeout only rechecks `cancel`,
        // which its setter does not signal.
        post.settled.waitTimeout(io_mod.getIo(), wake_check) catch {};
    }
}

/// How long a slot thread sleeps before it rechecks a cancel no one signals.
const wake_check: std.Io.Timeout = .{ .duration = .{ .raw = .fromMilliseconds(50), .clock = .awake } };

/// How long the main loop waits for slot threads to let go of a child agent
/// before it gives up on freeing it.
const release_timeout_ms: i64 = 5_000;

/// Test builds only: a test sets it to reach the timeout path at once.
pub var test_release_timeout_ms: if (builtin.is_test) ?i64 else void = if (builtin.is_test) null else {};

fn releaseTimeoutMs() i64 {
    if (builtin.is_test) return test_release_timeout_ms orelse release_timeout_ms;
    return release_timeout_ms;
}

/// Takes `post` back if the loop has not taken it yet.
fn withdraw(handoffs: *Handoffs, post: *Post) bool {
    handoffs.mutex.lockUncancelable(io_mod.getIo());
    defer handoffs.mutex.unlock(io_mod.getIo());
    for (handoffs.posts.items, 0..) |item, index| if (item == post) {
        _ = handoffs.posts.orderedRemove(index);
        if (builtin.is_test) handoffs.changed.broadcast(io_mod.getIo());
        return true;
    };
    return false;
}

/// Waits until the main loop ends the run `completion` belongs to. A run
/// always ends: its turn finishes, or shutdown ends it after joining the
/// child's worker. The end wakes this at once. It cancels nothing: the
/// child's agent runs other turns beside the run's, and the work's stop
/// already reached the run's own turn, running or from its take
/// (`managed_owner.stopHostedTurn`, `tests/tla/subagent/TurnStop.tla`
/// StopOnlyItsTurn).
pub fn waitForCompletion(completion: *agents.ChildRunCompletion) agents.ChildRunCompletion.Outcome {
    while (true) {
        if (completion.result()) |outcome| return outcome;
        completion.done.waitTimeout(io_mod.getIo(), wake_check) catch {};
    }
}

/// Puts `children` in the order of `listing`, the registry's start order.
/// One the listing doesn't name keeps its relative place after them.
fn orderByListing(children: []*ChildAgent, listing: anytype) void {
    var next: usize = 0;
    for (listing) |entry| {
        for (children[next..], next..) |child, index| {
            if (!std.mem.eql(u8, child.id, entry.id)) continue;
            std.mem.rotate(*ChildAgent, children[next .. index + 1], index - next);
            next += 1;
            break;
        }
    }
}

/// The app `agent` belongs to. A subagent records its app when the app
/// creates it; main is the app's `main_agent` field, so it needs no record.
pub fn appOf(comptime App: type, agent: *@FieldType(App, "main_agent")) *App {
    if (comptime agents.hasAgentField(App, "app")) {
        if (agent.app) |owner| return @ptrCast(@alignCast(owner));
    }
    return @alignCast(@fieldParentPtr("main_agent", agent));
}

/// The "Waiting on ..." activity row for subagents and monitors and when its
/// clock started, 0 without one. The label borrows `App.instances` until the
/// next call.
pub const SubagentWait = struct {
    label: []const u8 = "",
    since_ms: i64 = 0,
    subagents: usize = 0,
    monitors: monitor.Registry.Activity = .{},
};

fn earliestPositive(a: i64, b: i64) i64 {
    if (a > 0 and b > 0) return @min(a, b);
    return if (a > 0) a else b;
}

/// One hosted agent as the switch order sees it: an instance, or a subagent
/// in the tree of instance `root`, where 0 is the first instance and k the
/// k-th later one in launch order.
const OrderEntry = struct {
    role: agents.Role,
    root: usize = 0,
    /// The switch position of the subagent that started this one; null when
    /// an instance did.
    parent: ?usize = null,
    /// Its own urgency, or its most urgent own subagent's (`raiseParents`),
    /// so an idle subagent whose child works sorts with the working ones.
    urgency: Urgency = .idle,
    reply_at_ms: i64 = 0,
};

/// Gives each subagent the urgency of its most urgent own subagent, so a
/// subagent whose child waits for the user moves up with it.
fn raiseParents(entries: []OrderEntry) void {
    for (entries) |entry| {
        var parent = entry.parent;
        while (parent) |position| : (parent = entries[position - 1].parent) {
            entries[position - 1].urgency = entries[position - 1].urgency.atLeast(entry.urgency);
        }
    }
}

/// The newest completed reply with a saved timestamp. Stops and failures do
/// not count as a new reply, nor does merely opening an agent's conversation.
fn latestReplyAt(history: []const types.HistoryTurn) i64 {
    var index = history.len;
    while (index > 0) {
        index -= 1;
        switch (history[index]) {
            .assistant => |entry| {
                if (entry.assistant.len == 0) continue;
                if (entry.execution.turn_summary) |summary| {
                    if (summary.completed_at_ms > 0) return summary.completed_at_ms;
                }
            },
            .interrupted, .compacted_summary => {},
        }
    }
    return 0;
}

/// When the agent's newest turn ended, from its saved turn summary, or 0
/// when that turn saved no end time, as a stopped or failed turn does. Unlike
/// `latestReplyAt`, it never falls back to an older turn, so a clock started
/// from it never counts time from before the newest turn.
fn newestTurnEndedAt(history: []const types.HistoryTurn) i64 {
    var index = history.len;
    while (index > 0) {
        index -= 1;
        const summary = types.historyTurnSummary(history[index]) orelse switch (history[index]) {
            .compacted_summary => continue,
            .assistant, .interrupted => return 0,
        };
        return summary.completed_at_ms;
    }
    return 0;
}

/// The switch order over the first instance and `entries`, written to
/// `out` as positions: 0 for the first instance, k + 1 for `entries[k]`. The
/// instances come in launch order, each followed by the subagents in its
/// tree in the order they started. `out.len` is `entries.len + 1`, and every
/// subagent's root is the first instance or one in `entries`.
fn switchOrder(entries: []const OrderEntry, out: []usize) void {
    std.debug.assert(out.len == entries.len + 1);
    var next: usize = 0;
    out[next] = 0;
    next += 1;
    appendGroup(entries, 0, out, &next);
    var ordinal: usize = 0;
    for (entries, 0..) |entry, index| {
        if (entry.role != .instance) continue;
        ordinal += 1;
        out[next] = index + 1;
        next += 1;
        appendGroup(entries, ordinal, out, &next);
    }
    std.debug.assert(next == out.len);
}

/// Sorts each instance's subagents in switch order `order`: those waiting for
/// the user first, then the working ones, both in start order, then the rest
/// by newest reply. Instances stay put.
fn sortSubagentGroups(entries: []const OrderEntry, order: []usize) void {
    const Context = struct {
        entries: []const OrderEntry,

        fn isSubagent(ctx: @This(), position: usize) bool {
            return position != 0 and ctx.entries[position - 1].role == .subagent;
        }

        fn lessThan(ctx: @This(), a: usize, b: usize) bool {
            const left = ctx.entries[a - 1];
            const right = ctx.entries[b - 1];
            if (left.urgency != right.urgency) return @backingInt(left.urgency) < @backingInt(right.urgency);
            return left.urgency == .idle and left.reply_at_ms > right.reply_at_ms;
        }
    };
    const ctx: Context = .{ .entries = entries };
    var start: usize = 0;
    while (start < order.len) {
        var end = start;
        while (end < order.len and ctx.isSubagent(order[end])) end += 1;
        if (end == start) {
            start += 1;
            continue;
        }
        sort_utils.sort(usize, order[start..end], ctx, Context.lessThan);
        start = end;
    }
}

/// Puts each subagent's own subagents right under it, in the order `order`
/// already has them, so the list draws a tree. `scratch` is as long as
/// `order`.
fn nestSubagents(entries: []const OrderEntry, order: []usize, scratch: []usize) void {
    @memcpy(scratch, order);
    var next: usize = 0;
    for (scratch) |position| {
        if (position != 0 and entries[position - 1].parent != null) continue;
        next = placeWithChildren(entries, scratch, position, order, next);
    }
    std.debug.assert(next == order.len);
}

fn placeWithChildren(entries: []const OrderEntry, flat: []const usize, position: usize, out: []usize, next: usize) usize {
    out[next] = position;
    var at = next + 1;
    for (flat) |child| {
        if (child == 0) continue;
        const parent = entries[child - 1].parent orelse continue;
        if (parent == position) at = placeWithChildren(entries, flat, child, out, at);
    }
    return at;
}

fn appendGroup(entries: []const OrderEntry, root: usize, out: []usize, next: *usize) void {
    for (entries, 0..) |entry, index| {
        if (entry.role != .subagent or entry.root != root) continue;
        out[next.*] = index + 1;
        next.* += 1;
    }
}

/// What subagent `target` is for. It is empty for the first instance (null),
/// for any other instance, and for a subagent that has none.
fn purposeOf(target: ?*const ChildAgent) []const u8 {
    const child = target orelse return "";
    return if (child.agent.role == .subagent) child.purpose else "";
}

/// Whether an agent's `name`, `title`, or `purpose` has `search` in it, case
/// aside. The list shows the purpose only where a title is missing, so a
/// match on it can come from text the row does not show.
fn matchesSearchText(name: []const u8, title: []const u8, purpose: []const u8, search: []const u8) bool {
    return ascii_case.containsIgnoreCase(name, search) or
        ascii_case.containsIgnoreCase(title, search) or
        ascii_case.containsIgnoreCase(purpose, search);
}

/// The fixed reason a subagent's question prompt gives its parent, or null
/// when the prompt needs no note of its own: a plain agent question, which
/// main must not hear of, and a failed request's picker, such as out of
/// credits or a daily limit, whose wait already told main with its own reason
/// (`noteChildWaiting`). The reason names the kind only: never the question, a
/// field value or a URL (`RULES S3`).
fn questionNoteReason(source: worker_runtime.QuestionPromptSource, sign_in: bool) ?[]const u8 {
    return switch (source) {
        .agent_question, .route_recovery, .compaction => null,
        .mcp_elicitation => if (sign_in) "an MCP server asks to sign in" else "an MCP server asks for input",
    };
}

const WorkerEventKind = std.meta.Tag(worker_runtime.WorkerEvent);

/// Room for the kinds a trace line of dropped worker events names.
const max_dropped_kinds_bytes = 256;

/// The names of `kinds` in declaration order, joined by commas, in `buf`.
/// A name that does not fit is left out, with every name after it.
fn joinEventKinds(buf: []u8, kinds: std.EnumSet(WorkerEventKind)) []const u8 {
    var len: usize = 0;
    var it = kinds.iterator();
    while (it.next()) |kind| {
        const name = @tagName(kind);
        const sep: []const u8 = if (len == 0) "" else ",";
        if (len + sep.len + name.len > buf.len) break;
        @memcpy(buf[len..][0..sep.len], sep);
        len += sep.len;
        @memcpy(buf[len..][0..name.len], name);
        len += name.len;
    }
    return buf[0..len];
}

test "the dropped event kinds join in declaration order and leave out a name that does not fit" {
    var kinds: std.EnumSet(WorkerEventKind) = .empty;
    kinds.insert(.prompt_given_back);
    kinds.insert(.append_agent_message);
    var buf: [max_dropped_kinds_bytes]u8 = undefined;
    try std.testing.expectEqualStrings("append_agent_message,prompt_given_back", joinEventKinds(&buf, kinds));
    var small: ["append_agent_message,".len + 4]u8 = undefined;
    try std.testing.expectEqualStrings("append_agent_message", joinEventKinds(&small, kinds));
    try std.testing.expectEqualStrings("", joinEventKinds(&buf, .empty));
}

pub fn Runtime(comptime App: type) type {
    return struct {
        const AppAgent = if (@hasField(App, "main_agent")) @FieldType(App, "main_agent") else struct {};
        /// Runs `body` in `child`'s context: the loop's agent in context is
        /// `child`, and its transcript and pacer are on the screen. Both are
        /// put back before this returns, so nothing paints in between.
        pub fn visit(
            app: *App,
            child: *ChildAgent,
            context: anytype,
            comptime body: fn (@TypeOf(context), *App, *agents.Agent) anyerror!void,
        ) !void {
            try visitScreen(app, &child.agent, &child.screen, context, body);
        }

        /// Runs `body` for a hidden agent, main or a subagent, with `agent` in
        /// context and `screen`'s transcript and pacer on the screen.
        fn visitScreen(
            app: *App,
            agent: *agents.Agent,
            screen: *ScreenSlot,
            context: anytype,
            comptime body: fn (@TypeOf(context), *App, *agents.Agent) anyerror!void,
        ) !void {
            const previous = app.screen_owner;
            app.screen_owner = agent;
            app.shell.swapSlot(&screen.transcript);
            std.mem.swap(AssistantPacer, &app.pacer, &screen.pacer);
            const saved_shimmer = .{ app.shell.shimmer_active, app.shell.shimmer_is_overlay };
            std.mem.swap(bool, &app.fast_mode, &screen.fast_mode);
            defer {
                std.mem.swap(bool, &app.fast_mode, &screen.fast_mode);
                std.mem.swap(AssistantPacer, &app.pacer, &screen.pacer);
                app.shell.swapSlot(&screen.transcript);
                app.shell.shimmer_active, app.shell.shimmer_is_overlay = saved_shimmer;
                app.screen_owner = previous;
            }
            try body(context, app, agent);
        }

        /// Whether work for main can run on main's own screen now
        /// (`onMainScreen`). A closed first instance's screen is reset, so it
        /// is never visited. While a scrollback handoff is pending, the work
        /// waits, as `tickChildren` does: the handoff's rows still own the
        /// transcript on the screen, and even with main on screen the work can
        /// visit another, such as a lent question's subagent
        /// (`answerLentQuestion`).
        pub fn mainReachable(app: *App) bool {
            return firstOpen(app) and !app.shell.sessionScrollbackHandoffPending();
        }

        /// Runs `body` with main in context and main's own transcript and
        /// pacer on the screen: at once while main is on screen, and in a
        /// visit while another agent is. Call it only while `mainReachable`.
        pub fn onMainScreen(
            app: *App,
            context: anytype,
            comptime body: fn (@TypeOf(context), *App, *agents.Agent) anyerror!void,
        ) !void {
            std.debug.assert(mainReachable(app));
            if (agents.screenAgentOf(app) == &app.main_agent) return body(context, app, &app.main_agent);
            try visitScreen(app, &app.main_agent, &app.main_screen, context, body);
        }

        /// Runs `body` with `agent` in context and where its draft lives:
        /// null for the composer while `agent` is on screen, or its stashed
        /// draft while it is hidden, with its transcript on the screen as
        /// `visitScreen` puts it. Returns false, running nothing, when no
        /// open agent is at `agent`, which is compared by address only.
        pub fn withAgentDraft(
            app: *App,
            agent: *const anyopaque,
            context: anytype,
            comptime body: fn (@TypeOf(context), *App, ?*composer_stash.State) anyerror!void,
        ) !bool {
            if (agent == @as(*const anyopaque, agents.screenAgentOf(app))) {
                try body(context, app, null);
                return true;
            }
            if (comptime !@hasField(App, "screen_owner")) return false;
            const Target = struct { agent: *agents.Agent, screen: *ScreenSlot };
            // A closed first instance keeps its address, so the address alone does not say it is open.
            const target: Target = if (agent == @as(*const anyopaque, &app.main_agent) and firstOpen(app))
                .{ .agent = &app.main_agent, .screen = &app.main_screen }
            else for (app.child_agents.items) |child| {
                if (agent == @as(*const anyopaque, &child.agent)) break .{ .agent = &child.agent, .screen = &child.screen };
            } else return false;
            const Visit = struct {
                context: @TypeOf(context),
                draft: *composer_stash.State,

                fn run(self: @This(), visited: *App, _: *agents.Agent) anyerror!void {
                    try body(self.context, visited, self.draft);
                }
            };
            try visitScreen(app, target.agent, target.screen, Visit{ .context = context, .draft = &target.screen.draft }, Visit.run);
            return true;
        }

        /// Writes a semantic domain notice to `agent`'s own transcript: directly
        /// when `agent` is on screen, or by swapping in its `ScreenSlot` via
        /// `visitScreen` when hidden. Returns without writing if `agent` is no
        /// longer open.
        pub fn writeNoticeForAgent(app: *App, agent: *AppAgent, notice: types.SemanticNotice, record: bool) !void {
            if (agent == agents.screenAgentOf(app)) {
                try app.writeDomainNotice(notice, record);
                return;
            }
            if (comptime !@hasField(App, "screen_owner")) return;
            const screen: *ScreenSlot = if (agent == &app.main_agent and firstOpen(app))
                &app.main_screen
            else for (app.child_agents.items) |child| {
                if (agent == &child.agent) break &child.screen;
            } else return;
            const Payload = struct {
                notice: types.SemanticNotice,
                record: bool,

                fn run(self: @This(), visited: *App, _: *agents.Agent) anyerror!void {
                    try visited.writeDomainNotice(self.notice, self.record);
                }
            };
            try visitScreen(app, agent, screen, Payload{ .notice = notice, .record = record }, Payload.run);
        }

        /// True when the hidden `child` has events for the loop to handle or
        /// assistant text left to pace out.
        fn hasPendingWork(child: *ChildAgent) bool {
            return child.hasUnapplied(&child.screen.pacer, .live);
        }

        /// The address of the hidden agent whose drain this loop pass
        /// guarantees (`app_worker_runtime.DrainPass`): a different one of
        /// those with queued events each pass, or null when none has any.
        pub fn guaranteedDrainKey(app: *App, pass_number: u64) ?usize {
            const main_waits = mainHidden(app) and app.main_agent.worker.hasPendingEvents();
            var waiting: usize = @intFromBool(main_waits);
            for (app.child_agents.items) |child| {
                if (child != app.agent_on_screen and child.agent.worker.hasPendingEvents()) waiting += 1;
            }
            var pick = app_worker_runtime.guaranteedDrainIndex(waiting, pass_number) orelse return null;
            if (main_waits) {
                if (pick == 0) return @intFromPtr(&app.main_agent);
                pick -= 1;
            }
            for (app.child_agents.items) |child| {
                if (child == app.agent_on_screen or !child.agent.worker.hasPendingEvents()) continue;
                if (pick == 0) return @intFromPtr(&child.agent);
                pick -= 1;
            }
            // Only this loop takes events, so the second scan meets every
            // agent the first one counted and returns above.
            return null;
        }

        fn mainHidden(app: *App) bool {
            return firstOpen(app) and app.agent_on_screen != null;
        }

        /// Handles the work of every hidden agent that has any, each in its
        /// own context, so it keeps working while another is on screen:
        /// main while a subagent is on screen, and every subagent but the one
        /// on screen. The agent on screen is handled in the loop's own context.
        /// While a scrollback handoff is pending, the hidden agents' work
        /// waits for a later pass: visiting swaps an agent's transcript onto
        /// the screen, which the handoff's rows still own. A closed first
        /// instance is never visited; the cues left in its queue are handed
        /// on (`handOnClosedFirstCues`).
        pub fn tickChildren(
            app: *App,
            context: anytype,
            comptime body: fn (@TypeOf(context), *App, *agents.Agent) anyerror!void,
        ) !void {
            const handoff_pending = app.shell.sessionScrollbackHandoffPending();
            var deferred: usize = 0;
            if (!firstOpen(app)) {
                handOnClosedFirstCues(app);
            } else if (app.agent_on_screen != null and
                (app.main_agent.worker.hasPendingEvents() or app.main_screen.pacer.hasPending() or
                    app.main_screen.pacer.hasTail() or approvalOutOfDate(&app.main_agent, null) or
                    mcpCallWaits(&app.main_agent)))
            {
                if (handoff_pending) deferred += 1 else try visitScreen(app, &app.main_agent, &app.main_screen, context, body);
            }
            for (app.child_agents.items) |child| {
                if (child == app.agent_on_screen) continue;
                const lent_to = if (app.approval_lender == child) subagentApproval(app, child) else null;
                if (!hasPendingWork(child) and !approvalOutOfDate(&child.agent, lent_to) and !mcpCallWaits(&child.agent)) continue;
                if (handoff_pending) {
                    deferred += 1;
                    continue;
                }
                try visit(app, child, context, body);
            }
            if (deferred > 0) debug_trace.eventf("host", "hidden_tick_deferred", .{}, "reason=scrollback_handoff_pending agents={d}", .{deferred});
        }

        /// Runs `body` for every hidden agent with a prompt waiting to start, each in its own context, so the
        /// prompt goes on while another agent is on screen. While a scrollback handoff is pending it waits for a
        /// later pass and says so, as `tickChildren` does. A closed first instance has no prompt.
        pub fn visitHiddenWaitingPrompts(
            app: *App,
            context: anytype,
            comptime body: fn (@TypeOf(context), *App, *agents.Agent) anyerror!void,
        ) !void {
            if (comptime !agents.hasAgentField(App, "submission")) return;
            const handoff_pending = app.shell.sessionScrollbackHandoffPending();
            var deferred: usize = 0;
            if (firstOpen(app) and app.agent_on_screen != null and app.main_agent.submission.pending != null) {
                if (handoff_pending) deferred += 1 else try visitScreen(app, &app.main_agent, &app.main_screen, context, body);
            }
            for (app.child_agents.items) |child| {
                if (child == app.agent_on_screen or child.agent.submission.pending == null) continue;
                if (handoff_pending) {
                    deferred += 1;
                    continue;
                }
                try visit(app, child, context, body);
            }
            if (deferred > 0) debug_trace.eventf("host", "hidden_tick_deferred", .{}, "reason=scrollback_handoff_pending agents={d}", .{deferred});
        }

        /// The first instance's worker queue outlives it: every instance's
        /// turn-end and attention cues go there
        /// (`builtins/hooks/notifications.zig` `enqueue`). Once the first
        /// instance has closed, this hands those cues to the notification
        /// queue with the agent on screen in context, so a turn-end cue
        /// waits for the reply on screen, as it does while the first
        /// instance is open. Nothing else reaches a closed first instance's
        /// queue; anything that does is dropped, and one trace line counts
        /// the events and names their kinds.
        fn handOnClosedFirstCues(app: *App) void {
            if (!app.main_agent.worker.hasPendingEvents()) return;
            // The queue's events are allocated as `enqueue` pushes them.
            const alloc = std.heap.c_allocator;
            var events = app.main_agent.worker.takeEvents();
            defer events.deinit(alloc);
            var dropped: usize = 0;
            var dropped_kinds: std.EnumSet(WorkerEventKind) = .empty;
            for (events.items) |event| {
                switch (event) {
                    .notification => |notification| if (comptime @hasDecl(App, "queueNotification")) app.queueNotification(notification),
                    else => {
                        dropped += 1;
                        dropped_kinds.insert(std.meta.activeTag(event));
                    },
                }
                worker_runtime.freeWorkerEvent(alloc, event);
            }
            if (dropped == 0) return;
            var kinds_buf: [max_dropped_kinds_bytes]u8 = undefined;
            debug_trace.eventf("host", "closed_first_event_dropped", .{}, "count={d} kinds={s} reason=first_instance_closed", .{
                dropped,
                joinEventKinds(&kinds_buf, dropped_kinds),
            });
        }

        /// Rewrites every hidden agent's transcript and paced text from the
        /// theme `from` to `to`, as the theme change does for the agent on
        /// screen, so a hidden agent shows the new colors when it comes on
        /// screen. An agent that fails keeps its old colors, and the others
        /// still change. While a scrollback handoff is pending no transcript
        /// may be swapped, so every hidden agent keeps its old colors.
        pub fn retintHiddenScreens(app: *App, from: shared_theme.Theme, to: shared_theme.Theme) void {
            if (app.shell.sessionScrollbackHandoffPending()) {
                debug_trace.logf("theme", "hidden_retint_skipped reason=scrollback_handoff_pending kept=old_colors", .{});
                return;
            }
            const Themes = struct {
                from: shared_theme.Theme,
                to: shared_theme.Theme,

                fn retint(themes: @This(), visited: *App, agent: *agents.Agent) anyerror!void {
                    _ = agent;
                    try visited.shell.retintEntriesForTheme(visited.alloc, themes.from, themes.to);
                    try visited.pacer.retintForTheme(visited.alloc, themes.from, themes.to);
                }
            };
            const themes = Themes{ .from = from, .to = to };
            // A closed first instance keeps its address and its slot, but its screen is never shown again.
            if (app.agent_on_screen != null and firstOpen(app)) {
                visitScreen(app, &app.main_agent, &app.main_screen, themes, Themes.retint) catch |err| {
                    debug_trace.logf("theme", "hidden_retint_failed agent=main err={t} kept=old_colors", .{err});
                };
            }
            for (app.child_agents.items) |child| {
                if (child == app.agent_on_screen) continue;
                visit(app, child, themes, Themes.retint) catch |err| {
                    debug_trace.logf("theme", "hidden_retint_failed agent={s} err={t} kept=old_colors", .{ child.id, err });
                };
            }
        }

        /// Draws each hidden agent's transcript again after a change to how
        /// entries draw, so the agent shows the change when it comes on
        /// screen. While a scrollback handoff is pending no transcript may be
        /// swapped, so hidden agents keep their cached rows.
        pub fn redrawHiddenTranscripts(app: *App) void {
            if (app.shell.sessionScrollbackHandoffPending()) {
                debug_trace.logf("theme", "hidden_redraw_skipped reason=scrollback_handoff_pending kept=cached_rows", .{});
                return;
            }
            const Mark = struct {
                fn mark(_: void, visited: *App, agent: *agents.Agent) anyerror!void {
                    _ = agent;
                    try visited.shell.redrawEntriesInActiveStyles(visited.alloc);
                    visited.shell.markTranscriptContentDirty();
                }
            };
            if (app.agent_on_screen != null and firstOpen(app)) {
                visitScreen(app, &app.main_agent, &app.main_screen, {}, Mark.mark) catch |err| {
                    debug_trace.logf("theme", "hidden_redraw_failed agent=main err={t} kept=cached_rows", .{err});
                };
            }
            for (app.child_agents.items) |child| {
                if (child == app.agent_on_screen) continue;
                visit(app, child, {}, Mark.mark) catch |err| {
                    debug_trace.logf("theme", "hidden_redraw_failed agent={s} err={t} kept=cached_rows", .{ child.id, err });
                };
            }
        }

        /// Whether a command's `fx mcp call` of `agent` waits for the app to
        /// build its context, which a visit does (`serviceMcpCallBuilds`). A
        /// hidden agent whose turns have ended has no other work, and the call
        /// comes whether or not one runs.
        fn mcpCallWaits(agent: *agents.Agent) bool {
            if (comptime !agents.hasAgentField(App, "mcp_call")) return false;
            return agent.mcp_call.hasPending();
        }

        /// Whether `agent`'s approval prompt no longer shows the request its
        /// worker waits on: the worker waits on one the prompt doesn't show,
        /// the prompt shows one the worker stopped waiting on, or a new
        /// request took the place of the one shown with no event between
        /// them. A waiting worker queues no event, so a hidden agent is
        /// visited for this too. `lent_to` is the prompt that holds its
        /// request while main's screen shows it; once answered there it is
        /// empty and must go back, so it is out of date whatever the worker
        /// waits on. A `/permissions remember` prompt isn't the worker's, so
        /// it doesn't count.
        fn approvalOutOfDate(agent: *agents.Agent, lent_to: ?*approval_prompt.ApprovalPrompt) bool {
            const awaited = agent.worker.awaitedPermissionRequestId();
            if (lent_to) |borrowed| {
                const lent = borrowed.request orelse return true;
                return awaited != lent.id;
            }
            const prompt = &agent.approval_prompt;
            const shown: ?u64 = if (prompt.rule_management != null or prompt.isPeerMessage()) null else if (prompt.request) |request| request.id else null;
            return awaited != shown;
        }

        /// Readies the subagent on screen for a turn the user starts there, as
        /// main always is: its worker running and its own session
        /// attached. While none of its turns is going it gets a run admitted
        /// for the user's turn, so its profile and main's live permissions
        /// limit that turn as they limit main's runs. While one is going, the
        /// text steers or follows it under that turn's run, as typing does on
        /// main. A subagent never runs a turn without a run. True when it
        /// admitted a run, whose work `openOwnTurnWork` opens once the text
        /// is queued.
        pub fn prepareOwnTurn(app: *App, agent: *AppAgent) !bool {
            const child = app.agent_on_screen orelse return false;
            // An instance takes its own turns as the first one does.
            if (child.agent.role == .instance) return false;
            if (child.agent.worker_thread == null) _ = try ensureChild(app, child.id);
            if (!child.session_attached) try attachSession(app, agent, child);
            const admitted = child.agent.child_run == null or !turnGoing(app, child);
            if (admitted) try admitOwnTurn(app, child);
            debug_trace.eventf("host", "input_routed", .{}, "agent={s}", .{child.id});
            return admitted;
        }

        /// Opens the work in the parent's log for the turn `prepareOwnTurn`
        /// admitted, once the user's text is queued for it as turn
        /// `prompt_turn_id`. A submit that queues nothing, such as an empty
        /// Enter or a refused image, opens none, so no work waits for a turn
        /// that never comes.
        pub fn openOwnTurnWork(app: *App, prompt_turn_id: ?u64) void {
            const child = app.agent_on_screen orelse return;
            const run = if (child.agent.child_run) |*value| value else return;
            if (run.inFlight() or run.turn_work_id.len > 0) return;
            const host = hostOf(app, child) orelse return;
            if (host.beginUserWork(app.alloc, child.id, &child.agent.worker, prompt_turn_id)) |work_id| {
                run.resetTurnState();
                run.turn_work_id = work_id;
                run.turn_work_turn_id = prompt_turn_id orelse 0;
            }
        }

        /// Installs a run admitted for a turn the user starts on `child`'s
        /// screen. None of `child`'s turns may be going: the new run replaces
        /// the one installed. Its turns are root turns: each builds its
        /// trusted context from the subagent's own history when it begins
        /// (`auto_classifier_context.forTurn`), so the run carries none.
        fn admitOwnTurn(app: *App, child: *ChildAgent) !void {
            const host = hostOf(app, child) orelse return error.SubagentHostUnavailable;
            var admitted = try host.admitUserTurn(app.alloc, child.id, app_permission_runtime.Runtime(App).livePermissionSnapshot(app, &child.agent).mode);
            defer admitted.deinit(app.alloc);
            var run = try app_agent_runtime.Runtime(App).prepareOwnTurnRun(app, child.id, host.authorityResolver(), admitted.instructions, admitted.admission);
            errdefer run.deinit(app.alloc);
            // A user turn the last run opened and never saw end ends now.
            if (child.agent.child_run) |*previous| endUserWork(app.alloc, host, previous, &child.agent.worker, .cancelled, "");
            try installChildRun(app, child, run);
            debug_trace.eventf("host", "own_turn_admitted", .{}, "agent={s} model={s} permission_mode={s}", .{
                child.id,
                child.agent.child_run.?.admission.model,
                @tagName(child.agent.child_run.?.admission.permission_mode),
            });
        }

        /// The instance on screen, the first or a launched one, which the
        /// subagents of its tree lend their prompts to. Null while a subagent
        /// is on screen.
        fn instanceOnScreen(app: *App) ?*AppAgent {
            const on_screen = app.agent_on_screen orelse return &app.main_agent;
            return if (on_screen.agent.role == .instance) &on_screen.agent else null;
        }

        pub const PromptKind = enum { approval, question, wait };

        /// Notes that subagent `agent`'s approval or question just showed,
        /// so its tree's prompts reach the instance's screen in the order
        /// they were asked.
        pub fn notePromptAsked(app: *App, agent: *const agents.Agent, kind: PromptKind) void {
            const child = for (app.child_agents.items) |child| {
                if (&child.agent == agent) break child;
            } else return;
            app.prompt_order += 1;
            switch (kind) {
                .approval => child.approval_asked = app.prompt_order,
                .question => child.question_asked = app.prompt_order,
                .wait => child.wait_asked = app.prompt_order,
            }
        }

        /// While an instance is on screen with nothing of its own showing,
        /// the oldest item waiting in its tree, an approval, a question or a
        /// wait only the person can continue, is lent to that view, so it
        /// shows on the instance's screen too. One is lent at a time, so the
        /// next shows once that one is answered or goes back
        /// (`tests/tla/subagent/ViewWaits.tla` OldestFirst, OneAtATime). A
        /// rule a subagent's `/permissions remember` would save is its own,
        /// so it isn't lent, and nothing is lent behind the alternate screen.
        pub fn lendPrompt(app: *App) void {
            if (app.approval_lender != null or app.question_lender != null or app.wait_card_lender != null) return;
            if (alternateScreenOwned(app)) return;
            const borrower = instanceOnScreen(app) orelse return;
            if (viewPickerHoldsItem(app)) return;
            if (viewSignInHoldsItem(app)) return;
            if (viewHookHoldsPick(app, borrower)) return;
            const borrower_has_peer_message = borrower.approval_prompt.isPeerMessage();
            if ((borrower.approval_prompt.isActive() and !borrower_has_peer_message) or borrower.question_prompt.isActive() or borrower.wait_card_prompt.isActive()) return;
            var oldest: ?struct { child: *ChildAgent, kind: PromptKind, asked: u64 } = null;
            for (app.child_agents.items) |child| {
                if (!lendsTo(app, child, borrower)) continue;
                const approval = &child.agent.approval_prompt;
                if (approval.isActive() and approval.rule_management == null and !approval.isPeerMessage() and !parentRoutedApproval(app, child)) {
                    if (oldest == null or child.approval_asked < oldest.?.asked) oldest = .{ .child = child, .kind = .approval, .asked = child.approval_asked };
                }
                if (child.agent.question_prompt.isActive()) {
                    if (oldest == null or child.question_asked < oldest.?.asked) oldest = .{ .child = child, .kind = .question, .asked = child.question_asked };
                }
                if (childWaitsForCard(app, child)) {
                    if (oldest == null or child.wait_asked < oldest.?.asked) oldest = .{ .child = child, .kind = .wait, .asked = child.wait_asked };
                }
            }
            const lent = oldest orelse return;
            if (borrower_has_peer_message) {
                if (comptime @hasDecl(App, "preemptPeerMessageApproval")) {
                    app.preemptPeerMessageApproval(borrower);
                } else {
                    return;
                }
            }
            switch (lent.kind) {
                .approval => lendApproval(app, borrower, lent.child),
                .question => lendQuestion(app, borrower, lent.child),
                .wait => lendWaitCard(app, borrower, lent.child),
            }
            app.shell.render_requests.request(.modal);
        }

        /// Lends `child`'s question to `borrower`'s prompt, named for the
        /// subagent. It goes back before anything but the input that edits
        /// it touches it.
        fn lendQuestion(app: *App, borrower: *AppAgent, child: *ChildAgent) void {
            std.mem.swap(question_prompt.QuestionPrompt, &borrower.question_prompt, &child.agent.question_prompt);
            borrower.question_prompt.asker = child.displayName();
            app.question_lender = child;
            debug_trace.eventf("host", "question_lent", .{}, "agent={s}", .{child.id});
        }

        /// Gives a lent question back to the subagent that asked it, and
        /// returns that subagent.
        pub fn returnQuestion(app: *App) ?*ChildAgent {
            const child = app.question_lender orelse return null;
            const borrower = rootInstance(app, child);
            borrower.question_prompt.asker = "";
            std.mem.swap(question_prompt.QuestionPrompt, &borrower.question_prompt, &child.agent.question_prompt);
            app.question_lender = null;
            app.shell.render_requests.request(.modal);
            return child;
        }

        /// Ends a lent question its subagent no longer waits on, for
        /// example because its turn was cancelled.
        pub fn settleLentQuestion(app: *App) void {
            const child = app.question_lender orelse return;
            if (child.agent.worker.hasPendingQuestionBatch()) return;
            _ = returnQuestion(app);
            child.agent.question_prompt.discard(app.alloc, "owner_cleared");
        }

        /// Runs `body`, an answer or a cancel, in the context of the subagent
        /// whose question `agent`'s prompt shows, so the answer reaches its
        /// worker and joins its conversation. False when the question is
        /// `agent`'s own, also while another instance shows a lent one.
        pub fn answerLentQuestion(app: *App, agent: *AppAgent, comptime body: fn (*App, *AppAgent) anyerror!void) !bool {
            const asker = app.question_lender orelse return false;
            if (agent != rootInstance(app, asker)) return false;
            const child = returnQuestion(app).?;
            const Answer = struct {
                fn run(_: void, a: *App, lender: *agents.Agent) anyerror!void {
                    try body(a, lender);
                }
            };
            try visit(app, child, {}, Answer.run);
            return true;
        }

        /// The view's name for `agent`, as the agent list and the waiting
        /// note give it (`noteName`): a subagent's own, an instance's place,
        /// "fx 2", or "main". `main_agent`, which the app does not host, is
        /// the first instance. May use `buf`.
        pub fn agentNameOf(app: *App, agent: *const AppAgent, buf: []u8) []const u8 {
            return noteName(app, hostedOf(app, agent), buf);
        }

        /// Whether `child` waits on something only the person can continue,
        /// with no prompt of its own to show for it, so its tree's view shows
        /// a card (`WaitCardPrompt`). A wait that shows a prompt, such as the
        /// out-of-credits picker or an MCP question, is the prompt's to show,
        /// and the model picker the view opens for the wait stands in the
        /// footer the same way, so the card waits behind it. The row alone
        /// outlives a cancelled turn, so the wait also needs the worker still
        /// in its turn (`tests/tla/subagent/ViewWaits.tla` NoStaleShown).
        fn childWaitsForCard(app: *App, child: *ChildAgent) bool {
            if (app.approval_lender == child or app.question_lender == child) return false;
            if (child.agent.question_prompt.isActive()) return false;
            if (!child.agent.worker.isProcessing()) return false;
            if (modelPickerOpenFor(app, child)) return false;
            // The picker the wait's own answer opened waits for the main loop:
            // the card is not lent in the pass before it, so it never flashes.
            if (child.agent.worker.hasPendingModelPicker()) return false;
            return requestWaitsForUser(app, child);
        }

        /// Whether the composer holds the `/model` picker.
        fn modelPickerHolds(app: *App) bool {
            if (comptime !@hasField(App, "input_runtime")) return false;
            const input = &app.input_runtime;
            return input.picker.activeModelCommand(&input.edit_state) != null;
        }

        /// Whether the view holds the `/model` picker for a subagent's wait.
        /// The picker is the view's one modal until it closes, so nothing else
        /// is lent beside it and the item it stands for stays the view's own
        /// (`tests/tla/subagent/ViewWaits.tla` OneAtATime, OldestFirst).
        fn viewPickerHoldsItem(app: *App) bool {
            if (comptime !@hasField(App, "model_choice_target")) return false;
            if (app.model_choice_target == null) return false;
            return modelPickerHolds(app);
        }

        /// Whether the view shows the sign-in it opened for a subagent's wait,
        /// with the team choice that follows it: the card's Sign in, or the
        /// subagent's expired login. It is the view's own prompt: nothing is
        /// lent over it, a lent card goes back, and the card comes back once
        /// it closes, so the person sees the sign-in's code
        /// (`tests/tla/subagent/ViewWaits.tla` OwnPrompt, OneAtATime). It
        /// shows over a turn that runs on screen, such as main's while it
        /// waits for that subagent (`signInPickerShowsDuringTurn`). A sign-in
        /// main opens for itself is not one: a card covers it.
        pub fn viewSignInHoldsItem(app: *const App) bool {
            if (comptime !@hasField(App, "sign_in_target")) return false;
            return app.sign_in_target != null and authPickerOpen(app);
        }

        /// The agent the open sign-in acts for: the subagent whose wait the
        /// view opened it for, while it shows, or else `screen_agent`. Its
        /// team choice and its completion are judged for that subagent's
        /// work, as the sign-in's start was, and not for the turn on screen.
        pub fn signInAgent(app: *App, screen_agent: *AppAgent) *AppAgent {
            if (comptime !@hasField(App, "sign_in_target")) return screen_agent;
            if (!viewSignInHoldsItem(app)) return screen_agent;
            return app.sign_in_target.?;
        }

        fn authPickerOpen(app: *const App) bool {
            if (comptime !@hasField(App, "auth")) return false;
            if (comptime !@hasField(@TypeOf(app.auth), "picker_active")) return false;
            return app.auth.picker_active;
        }

        /// Remembers the subagent a sign-in opens for, so the sign-in stands
        /// where its wait's card would (`viewSignInHoldsItem`). A sign-in for
        /// main, or an instance, remembers none.
        pub fn noteSignInTarget(app: *App, agent: *AppAgent) void {
            if (comptime !@hasField(App, "sign_in_target")) return;
            const subagent = if (comptime agents.hasAgentField(App, "role")) agent.role == .subagent else false;
            app.sign_in_target = if (subagent) agent else null;
        }

        /// `agent`'s wait waits for the sign-in already open, such as one
        /// main opened: a subagent takes it as the sign-in for its wait, as
        /// if it had opened it, so its card goes back and the sign-in shows
        /// (`viewSignInHoldsItem`). A sign-in that already serves a
        /// subagent's wait stays that subagent's, and main's or an
        /// instance's wait changes nothing.
        pub fn adoptSignInTarget(app: *App, agent: *AppAgent) void {
            if (comptime !@hasField(App, "sign_in_target")) return;
            if (app.sign_in_target != null) return;
            noteSignInTarget(app, agent);
        }

        /// Forgets the subagent once its sign-in has closed, so its card
        /// comes back and a later sign-in main opens is main's own.
        pub fn settleSignInTarget(app: *App) void {
            if (comptime !@hasField(App, "sign_in_target")) return;
            if (app.sign_in_target == null or authPickerOpen(app)) return;
            app.sign_in_target = null;
            debug_trace.eventf("host", "sign_in_target_cleared", .{}, "", .{});
        }

        /// Whether a hook check holds a pick the person submitted in this view:
        /// for the view's own agent, or for a subagent whose items it shows.
        /// The pick stands where its picker stood, so it is the view's one
        /// modal until the hooks decide: nothing is lent beside it, and Esc
        /// twice reaches the check (`tests/tla/subagent/ViewWaits.tla`
        /// OneAtATime, CardYieldsToHeldPick).
        fn viewHookHoldsPick(app: *App, borrower: *const AppAgent) bool {
            if (comptime !@hasField(App, "hook_gate")) return false;
            const key = app.hook_gate.heldPickAgent() orelse return false;
            const agent = openAgentAt(app, key) orelse return false;
            if (agent == borrower) return true;
            const child = hostedOf(app, agent) orelse return false;
            return lendsTo(app, child, borrower);
        }

        /// Whether the `/model` picker the view opened for `child`'s wait is
        /// still open. It stands where the card would, so the card is not
        /// lent over it, and the view keeps its wait as it does a card.
        fn modelPickerOpenFor(app: *App, child: *const ChildAgent) bool {
            if (comptime !@hasField(App, "model_choice_target")) return false;
            // An instance's own worker opens its picker too, but no view
            // lends an instance's items, so its waits stay its own (`viewShows`).
            if (child.agent.role != .subagent) return false;
            if (app.model_choice_target != &child.agent) return false;
            return modelPickerHolds(app);
        }

        /// The wait `child`'s own status row shows, while it is one the
        /// person must continue.
        fn waitStatusOf(app: *App, child: *ChildAgent) ?types.RouteRecoveryStatus {
            return switch (screenOf(app, child).transcript.notebook.worker_status) {
                .route_recovery => |status| if (status.status.kind == .need_user) status.status else null,
                else => null,
            };
        }

        /// Copies `child`'s wait into `borrower`'s card, named for the
        /// subagent. The copy takes the wait's stamp, so the view returns it
        /// when the subagent raises a newer wait.
        fn lendWaitCard(app: *App, borrower: *AppAgent, child: *ChildAgent) void {
            if (child.wait_asked == 0) return;
            const status = waitStatusOf(app, child) orelse return;
            _ = borrower.wait_card_prompt.sync(child.wait_asked, status, child.displayName());
            app.wait_card_lender = child;
            debug_trace.eventf("host", "wait_card_lent", .{}, "agent={s}", .{child.id});
        }

        /// Gives the card back to the view that holds it, and returns the
        /// subagent that waits.
        pub fn returnWaitCard(app: *App) ?*ChildAgent {
            const child = app.wait_card_lender orelse return null;
            rootInstance(app, child).wait_card_prompt.clear();
            app.wait_card_lender = null;
            app.shell.render_requests.request(.modal);
            return child;
        }

        /// Returns the card unless it still copies the subagent's current
        /// wait, and otherwise re-syncs the copy so the countdown moves. The
        /// copy goes back when the wait ended, the subagent raised a newer
        /// one, its wait now shows a prompt, the view has a prompt of its
        /// own, the person left the view, or the alternate screen took the
        /// terminal (`FooterQuietForShown`, `HeldUnderAltScreen`). A caller
        /// runs it in the same pass as `lendPrompt`, so nothing waits for the
        /// next frame.
        pub fn settleLentWaitCard(app: *App) void {
            const child = app.wait_card_lender orelse return;
            if (!viewKeepsWaitCard(app, child)) {
                _ = returnWaitCard(app);
                return;
            }
            const borrower = rootInstance(app, child);
            const status = waitStatusOf(app, child) orelse {
                _ = returnWaitCard(app);
                return;
            };
            if (borrower.wait_card_prompt.sync(child.wait_asked, status, child.displayName())) {
                app.shell.render_requests.request(.modal);
            }
        }

        fn viewKeepsWaitCard(app: *App, child: *ChildAgent) bool {
            if (alternateScreenOwned(app)) return false;
            // The picker takes the footer, and the card comes back after it
            // closes, oldest item first.
            if (viewPickerHoldsItem(app)) return false;
            if (viewSignInHoldsItem(app)) return false;
            const borrower = rootInstance(app, child);
            // So does a pick its hook check still holds.
            if (viewHookHoldsPick(app, borrower)) return false;
            if (instanceOnScreen(app) != borrower) return false;
            if (borrower.approval_prompt.isActive() or borrower.question_prompt.isActive()) return false;
            if (borrower.wait_card_prompt.asked != child.wait_asked) return false;
            return childWaitsForCard(app, child);
        }

        /// Clears the picker target once the view has left that picker,
        /// whether the choice applied or not, so its wait comes back as the
        /// card and the next `/model` starts from the agent on screen again.
        pub fn settleModelChoiceTarget(app: *App) void {
            if (comptime !@hasField(App, "model_choice_target")) return;
            if (app.model_choice_target == null) return;
            if (modelPickerHolds(app)) return;
            app.model_choice_target = null;
            // The person left the picker without a choice: the card comes
            // back, and so does the draft the picker borrowed the composer for.
            if (comptime @hasField(App, "input_runtime")) _ = app_commands.Handlers(App).giveBackModelPickerDraftOf(app, .agent_choice);
            debug_trace.eventf("host", "model_picker_target_cleared", .{}, "", .{});
        }

        /// Whether one view holds a subagent's item, so the footer, the agent
        /// list, `busiest` and herdr ask for it no more. Only a lent item
        /// counts, and the picker a view opened for a wait, since it stands
        /// where that wait's card would: a subagent's row on its own screen
        /// is that screen's.
        pub fn viewShows(app: *App, child: *const ChildAgent) bool {
            if (app.approval_lender == child or app.question_lender == child or app.wait_card_lender == child) return true;
            return modelPickerOpenFor(app, child);
        }

        /// The card `agent` draws, when it holds one and nothing else owns the
        /// footer. The alternate screen does, so the card waits for it to
        /// close (`tests/tla/subagent/ViewWaits.tla` HeldUnderAltScreen).
        pub fn waitCardFor(app: *const App, agent: *const AppAgent) ?*const wait_card.WaitCardPrompt {
            if (comptime agents.hasAgentField(App, "wait_card_prompt")) {
                if (alternateScreenOwned(app)) return null;
                if (!agent.wait_card_prompt.isActive()) return null;
                return &agent.wait_card_prompt;
            }
            return null;
        }

        /// Whether `agent`'s own status row waits for a sign-in: the screen's
        /// row for the agent on it, the slot's row for a hidden one. A view
        /// signs in for the subagent that waits, never for what the screen
        /// waits for.
        pub fn agentWaitsForSignIn(app: *App, agent: *AppAgent) bool {
            if (comptime @hasField(@TypeOf(agent.*), "worker")) {
                if (comptime @hasDecl(@TypeOf(agent.worker), "recoverySignInWaiting")) {
                    if (agent.worker.recoverySignInWaiting()) return true;
                }
            }
            if (agent == agents.screenAgentOf(app)) {
                if (comptime !@hasDecl(@TypeOf(app.shell), "worker_status_state")) return false;
                return app.shell.worker_status_state().waitsForSignIn();
            }
            const slot = hiddenSlotOf(app, agent) orelse return false;
            return slot.transcript.notebook.worker_status.waitsForSignIn();
        }

        /// Whether `agent`'s own status row waits for the person's answer to
        /// a failure other than an expired sign-in, read as
        /// `agentWaitsForSignIn` reads it.
        pub fn agentWaitsForAnswer(app: *App, agent: *const AppAgent) bool {
            if (agent == agents.screenAgentOf(app)) {
                if (comptime !@hasDecl(@TypeOf(app.shell), "worker_status_state")) return false;
                return app.shell.worker_status_state().waitsForAnswer();
            }
            const slot = hiddenSlotOf(app, agent) orelse return false;
            return slot.transcript.notebook.worker_status.waitsForAnswer();
        }

        /// `agent`'s fast mode: the app's for the agent in context, else the
        /// one its slot keeps while it is hidden.
        pub fn fastModeOf(app: *App, agent: *const AppAgent) bool {
            if (comptime !@hasField(App, "fast_mode")) return false;
            if (agent == agents.screenAgentOf(app)) return app.fast_mode;
            const slot = hiddenSlotOf(app, agent) orelse {
                // A closed first instance keeps no mode, and the instance on show's mode is not its.
                if (comptime @hasField(App, "main_screen")) {
                    if (agent == &app.main_agent) return false;
                }
                return app.fast_mode;
            };
            return slot.fast_mode;
        }

        pub fn setFastModeFor(app: *App, agent: *AppAgent, enabled: bool) void {
            if (comptime !@hasField(App, "fast_mode")) return;
            if (agent == agents.screenAgentOf(app)) {
                app.fast_mode = enabled;
                return;
            }
            if (hiddenSlotOf(app, agent)) |slot| slot.fast_mode = enabled;
        }

        /// The slot that keeps a hidden `agent`'s screen state: the first
        /// instance's own slot while another instance is on show, or a
        /// hosted child's. Null for a closed first instance, whose slot
        /// holds nothing, and for an agent the app does not host.
        fn hiddenSlotOf(app: *App, agent: *const AppAgent) ?*ScreenSlot {
            if (comptime @hasField(App, "main_screen")) {
                if (agent == &app.main_agent) return if (firstOpen(app)) &app.main_screen else null;
            }
            const child = hostedOf(app, agent) orelse return null;
            return screenOf(app, child);
        }

        /// Runs the choice the person pressed on a view's card in the context
        /// of the subagent that waits, as that subagent's own screen would.
        /// The answer arms the Enter guard, because the card hid the view's
        /// draft and the Enter beside it must not submit that draft. False
        /// when no card shows.
        pub fn answerWaitCard(app: *App, choice: wait_card.Choice) !bool {
            const child = returnWaitCard(app) orelse return false;
            if (comptime @hasField(App, "wait_card_enter_guard")) app.wait_card_enter_guard.arm(io_mod.milliTimestamp());
            debug_trace.eventf("host", "wait_card_answered", .{}, "agent={s} choice={t}", .{ child.id, choice });
            switch (choice) {
                .retry => try visit(app, child, {}, continueInContext),
                .cancel => try visit(app, child, {}, cancelInContext),
                .sign_in => {
                    if (comptime @hasDecl(App, "beginRecoverySignIn")) try app.beginRecoverySignIn(&child.agent);
                },
                .change_model => {
                    if (comptime @hasDecl(App, "openModelPickerFor")) try app.openModelPickerFor(&child.agent);
                },
                .open_screen => try show(app, child),
                .stop => try closeSubagent(app, child),
            }
            app.shell.render_requests.request(.modal);
            return true;
        }

        fn continueInContext(_: void, _: *App, agent: *AppAgent) anyerror!void {
            if (comptime @hasDecl(@TypeOf(agent.worker), "requestRecoveryContinue")) agent.worker.requestRecoveryContinue();
        }

        /// Cancels the waiting subagent's turn with the steps its own screen
        /// takes and none of the app-level ones: `cancelActiveOperation` also
        /// clears the screen's tool rows and its provider preparation, which
        /// belong to the view's agent (`RULES D6`). The subagent's status shows
        /// here, so its turn's saved end keeps the line its own screen's
        /// cancel would ask.
        fn cancelInContext(_: void, app: *App, agent: *AppAgent) anyerror!void {
            noteSubagentUserStop(app, agent);
            _ = agent.worker.cancelTurnOnScreen(agent.worker.activeTurnId(), .kept_in_log, input_interrupt_runtime.InterruptRuntime(App).cancelQuestion(app));
            app_worker_runtime.Runtime(App).clearPacer(app, "wait_card_cancel");
        }

        /// Whether the alternate screen holds the terminal, as the file
        /// approval review, the full transcript or a catalog menu does.
        fn alternateScreenOwned(app: anytype) bool {
            const State = @TypeOf(app.*);
            if (comptime !@hasField(State, "terminal")) return false;
            if (comptime !@hasField(@TypeOf(app.terminal), "alternate_screen_owner")) return false;
            return app.terminal.alternate_screen_owner != .none;
        }

        /// Lends `child`'s approval to `borrower`'s prompt. Its request comes
        /// from the subagent's own worker and stays labeled with its name.
        /// It goes back when the subagent is shown, the instance gets its
        /// own, or the subagent stops waiting (`keepLentApproval`). A request
        /// main answers is never lent: main's screen does not show it.
        fn lendApproval(app: *App, borrower: *AppAgent, child: *ChildAgent) void {
            if (parentRoutedApproval(app, child)) return;
            std.mem.swap(@TypeOf(child.agent.approval_prompt), &borrower.approval_prompt, &child.agent.approval_prompt);
            forgetShownApproval(app);
            app.approval_lender = child;
            debug_trace.eventf("host", "approval_lent", .{}, "agent={s}", .{child.id});
        }

        /// Gives a lent approval back to the subagent it came from, and
        /// returns that subagent.
        pub fn returnApproval(app: *App) ?*ChildAgent {
            const child = app.approval_lender orelse return null;
            const borrower = rootInstance(app, child);
            std.mem.swap(@TypeOf(child.agent.approval_prompt), &borrower.approval_prompt, &child.agent.approval_prompt);
            forgetShownApproval(app);
            app.approval_lender = null;
            app.shell.render_requests.request(.modal);
            return child;
        }

        /// The screen's approval changed owner: what a frame showed of the
        /// last one says nothing about this one, whose request id can be the
        /// same number from another agent's worker. A yes waits for a frame
        /// that shows it (`approval_readiness.screenCommitSupportsAffirmative`).
        fn forgetShownApproval(app: *App) void {
            if (comptime @hasField(App, "approval_screen")) app.approval_screen.clear();
        }

        /// Whether the agent in context keeps its approval prompt as it is
        /// this pass, because an approval is lent: the instance keeps the one
        /// it shows until its own request comes, and the subagent that lent
        /// it lets it be while its worker still asks the same thing.
        /// Otherwise the approval goes back first, and the caller syncs the
        /// prompt from the worker's `pending`. That includes an approval
        /// answered on the instance's screen, whose prompt is already
        /// cleared, so the next one of the tree can be lent.
        pub fn keepLentApproval(app: *App, agent: *AppAgent, pending: ?permission_request.PermissionRequest) bool {
            const lender = app.approval_lender orelse return false;
            const borrower = rootInstance(app, lender);
            if (agent == borrower) {
                if (pending == null) return true;
            } else if (agent == &lender.agent) {
                if (borrower.approval_prompt.request) |lent| {
                    if (pending) |request| if (request.id == lent.id) return true;
                }
            } else return false;
            _ = returnApproval(app);
            return false;
        }

        /// The subagent whose approval `agent`'s prompt shows, while that
        /// instance is in context: an answer there goes to that subagent's
        /// worker.
        pub fn lentApproval(app: *App, agent: *AppAgent) ?*ChildAgent {
            const lender = app.approval_lender orelse return null;
            if (agent != rootInstance(app, lender)) return null;
            return lender;
        }

        /// The worker that owns the approval `agent`'s prompt shows: the
        /// subagent's while its request is lent to that prompt, else `agent`'s
        /// own. Every answer, including a failed screen's deny, goes through
        /// it, so no answer reaches a worker that does not own the request
        /// (`tests/tla/subagent/TuiParentApproval.tla` NoAnswerToNonOwner).
        pub fn approvalWorker(app: *App, agent: *AppAgent) *@TypeOf(agent.worker) {
            const lender = lentApproval(app, agent) orelse return &agent.worker;
            return &lender.agent.worker;
        }

        /// Runs `body`, a cancel, in the context of the subagent whose
        /// approval the instance's screen shows, as its own screen would.
        /// False when the approval is the instance's own.
        pub fn answerLentApproval(app: *App, agent: *AppAgent, comptime body: fn (*App, *AppAgent) anyerror!void) !bool {
            if (lentApproval(app, agent) == null) return false;
            const child = returnApproval(app).?;
            const Answer = struct {
                fn run(_: void, a: *App, lender: *agents.Agent) anyerror!void {
                    try body(a, lender);
                }
            };
            try visit(app, child, {}, Answer.run);
            return true;
        }

        /// Whether the agent list has an agent to switch to besides the one on
        /// screen. Brings in the subagents main's session started before a
        /// restart first.
        fn hasAnotherAgent(app: *App) bool {
            listRestoredSubagents(app);
            return openAgentCount(app) > 1;
        }

        /// Whether the originating top-level instance for the current screen
        /// has any running monitors to inspect in the combined picker.
        fn hasActiveMonitors(app: *App) bool {
            if (comptime !monitor.supported or !@hasField(AppAgent, "monitors")) return false;
            const owner = monitorOwnerAgent(app, monitorOwnerOf(app, app.agent_on_screen)) orelse return false;
            return owner.monitors.totalCount() > 0;
        }

        /// Whether ↓ (on an idle composer) or Ctrl+X can open the combined
        /// agent and monitor picker: either another agent is open or the
        /// originating instance has active monitors.
        pub fn canOpenMenu(app: *App) bool {
            return hasAnotherAgent(app) or hasActiveMonitors(app);
        }

        /// Puts the subagents of every instance's session in the switch
        /// list, those started before a restart too (`syncChildList`).
        pub fn listRestoredSubagents(app: *App) void {
            syncChildList(app) catch |err| {
                debug_trace.logf("host", "child list sync failed err={t}", .{err});
            };
        }

        /// How many agents are open: the instances, the first one included,
        /// and every subagent the app hosts.
        fn openAgentCount(app: *App) usize {
            return @as(usize, if (firstOpen(app)) 1 else 0) + app.child_agents.items.len;
        }

        /// Puts every subagent in the subagent host's registry in the switch
        /// list, in the order they started, so a subagent from before a
        /// restart can be shown too. One added here starts its
        /// worker on its first run.
        fn syncChildList(app: *App) !void {
            // Every instance's tree, a restored one's too: the
            // first instance's host, then each later instance's own. Taken
            // first, since adding a child grows the list.
            var hosts: std.ArrayList(*subagent_tool_host.Runtime) = .empty;
            defer hosts.deinit(app.alloc);
            if (app_session_runtime.Runtime(App).subagentHost(app)) |host| try hosts.append(app.alloc, host);
            if (comptime agents.hasAgentField(App, "session_persistence")) {
                for (app.child_agents.items) |hosted| {
                    if (hosted.agent.role != .instance) continue;
                    if (hosted.agent.session_persistence.subagent_host) |host| try hosts.append(app.alloc, host);
                }
            }
            const Listed = struct { id: []const u8 };
            var order: std.ArrayList(Listed) = .empty;
            defer order.deinit(app.alloc);
            var listings: std.ArrayList([]subagent_tool_host.Runtime.ChildListing) = .empty;
            defer {
                for (listings.items) |listing| subagent_tool_host.Runtime.freeChildListing(app.alloc, listing);
                listings.deinit(app.alloc);
            }
            for (hosts.items) |host| {
                const listing = try host.listChildren(app.alloc);
                listings.append(app.alloc, listing) catch |err| {
                    subagent_tool_host.Runtime.freeChildListing(app.alloc, listing);
                    return err;
                };
                for (listing) |entry| {
                    const child = findChild(app, entry.id) orelse restored: {
                        const restored_child = try addChild(app, entry.id);
                        // How its last work ended, as the host saved it: a
                        // restart, `/resume`, and a fork's copy keep it.
                        restored_child.last_end = LastEnd.of(entry.last_outcome);
                        try showSavedTitle(app, host, restored_child);
                        const history = host.childHistory(app.alloc, entry.id) catch |err| {
                            debug_trace.logf("host", "saved reply time unavailable agent={s} err={t}", .{ entry.id, err });
                            break :restored restored_child;
                        };
                        defer types.freeHistoryTurnSlice(app.alloc, history);
                        restored_child.saved_reply_at_ms = latestReplyAt(history);
                        break :restored restored_child;
                    };
                    try setChildName(app, child, entry.name);
                    if (child.profile.len == 0) child.profile = try app.alloc.dupe(u8, entry.profile);
                    if (child.purpose.len == 0 and entry.purpose.len > 0) child.purpose = try app.alloc.dupe(u8, entry.purpose);
                    if (child.parent_host == null) setParentHost(app, child, host);
                    try order.append(app.alloc, .{ .id = entry.id });
                }
            }
            app.permission_state.authority_mutex.lockUncancelable(io_mod.getIo());
            orderByListing(app.child_agents.items, order.items);
            app.permission_state.authority_mutex.unlock(io_mod.getIo());
        }

        /// Gives a subagent restored from before a restart its saved title,
        /// so its row in the list names it before its conversation opens.
        fn showSavedTitle(app: *App, host: *subagent_tool_host.Runtime, child: *ChildAgent) !void {
            const title = host.childTitle(app.alloc, child.id) catch |err| {
                debug_trace.logf("host", "saved title unavailable agent={s} err={t}", .{ child.id, err });
                return;
            } orelse return;
            defer app.alloc.free(title);
            try app_session_runtime.Runtime(App).setCachedSessionTitle(app, &child.agent, title);
        }

        /// The switch order, with each instance's subagents sorted
        /// (`sortSubagentGroups`) and each subagent's own right under it
        /// (`nestSubagents`). While the agent list is open, only the agents
        /// its search matches, and the list's highlight is found among them.
        pub fn switchList(app: *App, out: *std.ArrayList(?*ChildAgent)) !void {
            const start = out.items.len;
            try filteredAgentList(app, out);
            if (!menuActive(app)) return;
            resolveAgentHighlight(app, out.items[start..]);
        }

        /// Switch order filtered by the open list's search, without mutating
        /// `menu.selected` or `menu.highlight`.
        fn filteredAgentList(app: *App, out: *std.ArrayList(?*ChildAgent)) !void {
            const start = out.items.len;
            try fullSwitchList(app, out);
            if (!menuActive(app)) return;
            const search = searchText(app);
            if (search.len > 0) {
                var kept = start;
                for (out.items[start..]) |target| {
                    if (!matchesSearch(app, target, search)) continue;
                    out.items[kept] = target;
                    kept += 1;
                }
                out.shrinkRetainingCapacity(kept);
            }
        }

        /// Activity can change while the menu is open. Keep the highlighted
        /// agent, not its previous row, for navigation, Enter, and Delete;
        /// once it left the rows, the highlight moves to the agent on screen.
        fn resolveAgentHighlight(app: *App, listed: []const ?*ChildAgent) void {
            const menu = &app.instances.agents_menu;
            const at = switch (menu.highlight) {
                .on_screen => null,
                .agent => |agent| positionIn(listed, agent),
            };
            if (at) |position| {
                menu.selected = position;
            } else if (positionIn(listed, app.agent_on_screen)) |position| {
                menu.highlight = .on_screen;
                menu.selected = position;
            } else {
                // A search hides the agent on screen too: the first match
                // takes the highlight and keeps it while the rows change.
                menu.highlight = if (listed.len > 0) .{ .agent = listed[0] } else .on_screen;
                menu.selected = 0;
            }
        }

        /// The top-level instance that owns monitors for `target` (the
        /// instance itself, or a subagent's `rootInstance`).
        fn monitorOwnerOf(app: *App, target: ?*ChildAgent) AgentsMenu.MonitorOwner {
            const owner_target: ?*ChildAgent = if (target) |child|
                (if (child.agent.role == .subagent) hostedOf(app, rootInstance(app, child)) else child)
            else
                null;
            if (owner_target) |child| return .{ .instance = child };
            return if (firstOpen(app)) .first else .none;
        }

        fn resolveMonitorOwnerTarget(app: *App, owner: AgentsMenu.MonitorOwner) ?ListedAgent {
            return switch (owner) {
                .none => null,
                .first => if (firstOpen(app)) .{ .agent = null } else null,
                .instance => |child| if (std.mem.findScalar(*ChildAgent, app.child_agents.items, child) != null)
                    .{ .agent = child }
                else
                    null,
            };
        }

        fn monitorOwnerAgent(app: *App, owner: AgentsMenu.MonitorOwner) ?*AppAgent {
            const resolved = resolveMonitorOwnerTarget(app, owner) orelse return null;
            return targetAgent(app, resolved.agent);
        }

        fn isAgentOpen(app: *App, target: ?*ChildAgent) bool {
            const child = target orelse return firstOpen(app);
            return std.mem.findScalar(*ChildAgent, app.child_agents.items, child) != null;
        }

        fn freeMonitorRows(alloc: Allocator, rows: []monitor.menu.Row) void {
            if (comptime !monitor.supported) return;
            for (rows) |row| row.deinit(alloc);
            if (rows.len > 0) alloc.free(rows);
        }

        /// Snapshots the originating instance's running monitors without
        /// hitting disk for log paths (RULES H3). Caller owns the slice and frees
        /// it with `freeMonitorRows`.
        fn snapshotOriginMonitors(app: *App, owner: AgentsMenu.MonitorOwner) Allocator.Error![]monitor.menu.Row {
            if (comptime !monitor.supported or !@hasField(AppAgent, "monitors")) return &.{};
            const agent = monitorOwnerAgent(app, owner) orelse return &.{};
            return agent.monitors.snapshotMenuRows(app.alloc, null, null);
        }

        fn findMonitorIndex(rows: []const monitor.menu.Row, id: []const u8) ?usize {
            for (rows, 0..) |row, idx| {
                if (std.mem.eql(u8, row.id, id)) return idx;
            }
            return null;
        }

        const SelectionStatus = enum {
            kept,
            /// A highlighted monitor row disappeared between the last paint
            /// and this action; submit/close must consume the key without
            /// acting on the fallback agent.
            monitor_gone,
        };

        /// Single owned snapshot of the open combined list: filtered agents,
        /// owned originating-instance monitors, filtered monitor slice, and
        /// resolved selection status.
        const CombinedList = struct {
            agents: std.ArrayList(?*ChildAgent) = .empty,
            monitors: []monitor.menu.Row = &.{},
            filtered_buf: [if (monitor.supported) monitor.max_monitors else 0]monitor.menu.Row = undefined,
            filtered_count: usize = 0,
            selection_status: SelectionStatus = .kept,

            fn deinit(self: *CombinedList, alloc: Allocator) void {
                self.agents.deinit(alloc);
                freeMonitorRows(alloc, self.monitors);
                self.monitors = &.{};
                self.filtered_count = 0;
            }

            fn filteredMonitors(self: *const CombinedList) []const monitor.menu.Row {
                if (comptime !monitor.supported) return &.{};
                return self.filtered_buf[0..self.filtered_count];
            }

            fn totalLen(self: *const CombinedList) usize {
                return self.agents.items.len + self.filteredMonitors().len;
            }

            /// Transfers ownership of `monitors` into `menu` so projection row
            /// slices stay backed without re-snapshotting.
            fn transferMonitorsToMenu(self: *CombinedList, alloc: Allocator, menu: *AgentsMenu) void {
                menu.replaceMonitorRows(alloc, self.monitors);
                self.monitors = &.{};
            }
        };

        /// Collects filtered agents and monitors once and resolves
        /// `menu.selected` against them. Caller owns `out` and calls
        /// `out.deinit(app.alloc)`.
        fn collectCombinedList(app: *App, out: *CombinedList) !void {
            if (comptime !monitor.supported) return switchList(app, &out.agents);
            const menu = &app.instances.agents_menu;
            try filteredAgentList(app, &out.agents);
            out.monitors = try snapshotOriginMonitors(app, menu.monitor_owner);
            out.filtered_count = monitor.menu.filterRows(out.monitors, searchText(app), &out.filtered_buf).len;
            out.selection_status = try resolveCombinedSelection(app, out.agents.items, out.filteredMonitors());
        }

        /// Resolves `menu.selected` across `agents_list` followed by
        /// `filtered_monitors`, keeping a monitor selection pinned by stable
        /// ID and reporting `.monitor_gone` if a previously selected monitor
        /// vanished.
        fn resolveCombinedSelection(
            app: *App,
            agents_list: []const ?*ChildAgent,
            filtered_monitors: []const monitor.menu.Row,
        ) Allocator.Error!SelectionStatus {
            const menu = &app.instances.agents_menu;
            var status: SelectionStatus = .kept;
            if (menu.selected_monitor_id) |id| {
                if (findMonitorIndex(filtered_monitors, id)) |mon_idx| {
                    menu.selected = agents_list.len + mon_idx;
                    return .kept;
                }
                menu.clearSelectedMonitor(app.alloc);
                status = .monitor_gone;
            }
            if (agents_list.len == 0 and filtered_monitors.len > 0) {
                try menu.setSelectedMonitor(app.alloc, filtered_monitors[0].id);
                menu.selected = 0;
                return status;
            }
            resolveAgentHighlight(app, agents_list);
            return status;
        }

        /// Every open agent in switch order, whatever the agent list's search.
        fn fullSwitchList(app: *App, out: *std.ArrayList(?*ChildAgent)) !void {
            const hosted = app.child_agents.items;
            const entries = try app.alloc.alloc(OrderEntry, hosted.len);
            defer app.alloc.free(entries);
            for (hosted, entries) |child, *entry| entry.* = .{
                .role = child.agent.role,
                .root = if (child.agent.role == .subagent) instanceOrdinal(app, rootInstance(app, child)) else 0,
                .parent = if (parentSubagent(app, child)) |parent| (if (std.mem.findScalar(*ChildAgent, hosted, parent)) |index| index + 1 else null) else null,
                .urgency = stateOf(app, child).urgency(),
                .reply_at_ms = @max(child.saved_reply_at_ms, latestReplyAt(child.agent.session.agent.history.items)),
            };
            raiseParents(entries);
            const order = try app.alloc.alloc(usize, 2 * (hosted.len + 1));
            defer app.alloc.free(order);
            const switch_order = order[0 .. hosted.len + 1];
            switchOrder(entries, switch_order);
            sortSubagentGroups(entries, switch_order);
            nestSubagents(entries, switch_order, order[hosted.len + 1 ..]);
            try out.ensureUnusedCapacity(app.alloc, switch_order.len);
            for (switch_order) |position| {
                if (position == 0 and !firstOpen(app)) continue;
                out.appendAssumeCapacity(if (position == 0) null else hosted[position - 1]);
            }
        }

        /// What the user typed in the composer to search the open list.
        fn searchText(app: *App) []const u8 {
            if (!menuActive(app)) return "";
            return app.input_runtime.edit_state.input.items;
        }

        /// The agent on the row just above `target`'s in the full switch
        /// order, which takes `target`'s place on screen when it closes. A
        /// subagent's own subagents are listed under it, so the row is above
        /// its whole branch, as it is above an instance's subagents. Null when
        /// `target` is the first row, or not listed.
        fn rowAbove(app: *App, target: ?*ChildAgent) !?ListedAgent {
            var order: std.ArrayList(?*ChildAgent) = .empty;
            defer order.deinit(app.alloc);
            try fullSwitchList(app, &order);
            const at = positionIn(order.items, target) orelse return null;
            if (at == 0) return null;
            return .{ .agent = order.items[at - 1] };
        }

        /// Whether agent `target`'s name, title, or purpose has `search` in
        /// it, case aside.
        fn matchesSearch(app: *App, target: ?*ChildAgent, search: []const u8) bool {
            var buf: [max_instance_label_bytes]u8 = undefined;
            return matchesSearchText(noteName(app, target, &buf), targetAgent(app, target).session_title.items, purposeOf(target), search);
        }

        inline fn walkieTalkieOn(app: *App) bool {
            if (comptime !experiment_build.native or !intercom.supported) return false;
            if (comptime !@hasField(App, "intercom")) return false;
            if (comptime @FieldType(App, "intercom") == void) return false;
            return app.intercom.enabled;
        }

        fn instanceHandle(app: *App, child: ?*ChildAgent, buf: []u8) ?[]const u8 {
            if (comptime !experiment_build.native or !intercom.supported) return null;
            if (!walkieTalkieOn(app)) return null;
            if (child) |value| if (value.agent.role == .subagent) return null;
            const agent = targetAgent(app, child);
            const id = app_session_runtime.Runtime(App).activeSessionId(agent) orelse return null;
            if (id.len == 0) return null;
            var collides = false;
            if (child != null and firstOpen(app)) {
                if (app_session_runtime.Runtime(App).activeSessionId(&app.main_agent)) |other_id| {
                    if (!std.mem.eql(u8, id, other_id) and intercom.sameBaseHandle(id, other_id)) collides = true;
                }
            }
            if (!collides) {
                for (app.child_agents.items) |other| {
                    if (other == child or other.agent.role != .instance) continue;
                    const other_id = app_session_runtime.Runtime(App).activeSessionId(&other.agent) orelse continue;
                    if (!std.mem.eql(u8, id, other_id) and intercom.sameBaseHandle(id, other_id)) {
                        collides = true;
                        break;
                    }
                }
            }
            return intercom.formatHandle(id, collides, buf);
        }

        /// How the waiting note names agent `child`, null for the first
        /// instance: an instance by its place, "fx 3", while several are
        /// open, else "main" (or its deterministic session handle when
        /// `experimental.walkie_talkie` is active); a subagent by its own name.
        /// May use `buf`.
        fn noteName(app: *App, child: ?*ChildAgent, buf: []u8) []const u8 {
            if (child) |value| if (value.agent.role == .subagent) return value.displayName();
            if (instanceHandle(app, child, buf)) |handle| return handle;
            if (openInstanceCount(app) <= 1) return "main";
            const number = instanceNumber(app, child) orelse return "fx";
            return std.mem.print(buf, "fx {d}", .{number}) catch "fx";
        }

        /// Instance `child`'s place among the open instances, from 1, as
        /// the footer counts them; null `child` is the first instance.
        fn instanceNumber(app: *App, child: ?*ChildAgent) ?usize {
            var number: usize = 0;
            if (firstOpen(app)) {
                number += 1;
                if (child == null) return number;
            }
            for (app.child_agents.items) |value| {
                if (value.agent.role != .instance) continue;
                number += 1;
                if (value == child) return number;
            }
            return null;
        }

        /// Where a notice on a subagent's screen sends the user back to: the
        /// instance whose tree holds it, by the name the waiting note uses,
        /// and the key that opens the agent list to pick it. Null off a
        /// subagent's screen.
        pub const Home = struct { name: []const u8, key: []const u8 };

        pub fn homeOfScreen(app: *App, name_buf: []u8) ?Home {
            const child = app.agent_on_screen orelse return null;
            if (child.agent.role != .subagent) return null;
            return .{ .name = noteName(app, screenInstance(app), name_buf), .key = switchKey(app) };
        }

        /// The instance on screen, or the one whose tree holds the subagent
        /// on screen; null for the first instance.
        fn screenInstance(app: *App) ?*ChildAgent {
            const child = app.agent_on_screen orelse return null;
            if (child.agent.role != .subagent) return child;
            const root = rootInstance(app, child);
            if (root == &app.main_agent) return null;
            for (app.child_agents.items) |entry| if (&entry.agent == root) return entry;
            return null;
        }

        /// The footer note for a hidden agent waiting on the user, such as
        /// "reviewer needs approval", or "3 agents require attention" for
        /// several, or else the finished note, or empty. It waits on an approval, a question, or a
        /// request only the user can continue, such as one out of credits.
        /// The footer follows it with the agent indicator, which names the
        /// key that opens the agent list. fx never switches on its own.
        /// `buf` backs the returned text.
        pub fn waitingNote(app: *App, buf: []u8) []const u8 {
            // The first waiting agent the note names, null for the first
            // instance, which `main_agent` holds.
            var first: ?*ChildAgent = null;
            var found = false;
            var state: InstanceState = .needs_approval;
            var count: usize = 0;
            if (app.agent_on_screen != null and firstOpen(app)) {
                // Main's own request, not a subagent's that main also shows, and
                // not a host-owned peer message hold (shown on-screen separately).
                const main_waiting = if (!app.main_agent.approval_prompt.isPeerMessage())
                    if (app.main_agent.approval_prompt.request) |request|
                        request.origin == .active_session
                    else
                        false
                else
                    false;
                const asks = app.main_agent.question_prompt.isActive();
                if (main_waiting or asks or requestWaitsForUser(app, null)) {
                    found = true;
                    state = if (main_waiting) .needs_approval else if (asks) .has_question else .needs_you;
                    count += 1;
                }
            }
            for (app.child_agents.items) |child| {
                if (child == app.agent_on_screen) continue;
                // What this view shows is not asked for again here.
                if (viewShows(app, child)) continue;
                // A request main answers is not a wait for the person: the
                // screen shows no prompt for it and the footer stays quiet.
                const approval = child.agent.approval_prompt.isActive() and !child.agent.approval_prompt.isPeerMessage() and !parentRoutedApproval(app, child);
                const asks = child.agent.question_prompt.isActive();
                if (!approval and !asks and !requestWaitsForUser(app, child)) continue;
                if (!found) {
                    first = child;
                    found = true;
                    state = if (approval) .needs_approval else if (asks) .has_question else .needs_you;
                }
                count += 1;
            }
            if (!found) return finishedNote(app, buf);
            if (count > 1) return std.mem.print(buf, "{d} agents require attention", .{count}) catch "";
            var name_buf: [max_instance_label_bytes]u8 = undefined;
            return std.mem.print(buf, "{s} {s}", .{ noteName(app, first, &name_buf), state.label() }) catch "";
        }

        /// The key that opens the agent list from the composer as it is now:
        /// ↓ while it is idle, else Ctrl+X.
        fn switchKey(app: *App) []const u8 {
            return if (composerIdle(app)) "↓" else "ctrl+x";
        }

        /// Whether ↓ in the composer opens the agent list: nothing typed,
        /// pasted, or attached, and no prompt recalled from history, where ↓
        /// moves forward through history instead.
        pub fn composerIdle(app: *App) bool {
            if (comptime !@hasField(App, "input_runtime")) return true;
            const input = &app.input_runtime;
            if (input.edit_state.input.items.len > 0) return false;
            if (input.entities.pasted_blocks.items.len > 0) return false;
            if (agents.screenAgentOf(app).pending_images.items.len > 0) return false;
            return input.composer_history.activeIndex() == null;
        }

        fn positionIn(order: []const ?*ChildAgent, agent: ?*ChildAgent) ?usize {
            for (order, 0..) |value, index| if (value == agent) return index;
            return null;
        }

        /// Whether any agent has a turn running or waiting: the main
        /// agent's or a hosted agent's. Every agent uses the same MCP
        /// servers, so a reload of them waits until none has.
        pub fn anyWorkGoing(app: *App) bool {
            if (app.main_agent.worker.isProcessing() or app.main_agent.worker.queuedPromptCount() > 0) return true;
            for (app.child_agents.items) |child| if (child.workGoing()) return true;
            return false;
        }

        /// What the busiest open agent, instance or subagent, is doing, for
        /// a state that stands for the whole process, such as herdr's pane.
        /// Main loop only: it reads every agent's prompts.
        pub fn busiest(app: *App) Busiest {
            var most: InstanceState = .idle;
            if (firstOpen(app)) most = moreUrgent(most, stateOf(app, null));
            for (app.child_agents.items) |child| {
                most = moreUrgent(most, stateOf(app, child));
            }
            return busyAs(most) orelse .idle;
        }

        /// Whether instance `target`, null for the first, is working or waits
        /// for the person, as the agent list says; false when it is idle or
        /// its turn finished. Main loop only.
        pub fn instanceBusy(app: *App, target: ?*ChildAgent) bool {
            return busyAs(stateOf(app, target)) != null;
        }

        /// Whether a turn of any agent `busiest` reads began or went on since
        /// the last call, which clears each (`WorkerRuntime.takeBeganWork`).
        /// Main loop only.
        pub fn takeBeganWork(app: *App) bool {
            var began = false;
            if (firstOpen(app)) began = app.main_agent.worker.takeBeganWork() or began;
            for (app.child_agents.items) |child| {
                began = child.agent.worker.takeBeganWork() or began;
            }
            return began;
        }

        /// The first open agent other than the one on screen that waits for
        /// the user: an approval or a question open, or a request only the
        /// user can continue. An upgrade's restart waits for a working agent
        /// to stop between steps, but not for the user. Null when none
        /// waits. Its name may use `buf`. Main loop only: it reads every
        /// agent's prompts.
        pub fn needsUserElsewhere(app: *App, buf: []u8) ?BusyAgent {
            if (app.agent_on_screen != null and firstOpen(app)) {
                if (waitsForUserAs(stateOf(app, null))) |doing| {
                    return .{ .name = noteName(app, null, buf), .doing = doing };
                }
            }
            for (app.child_agents.items) |child| {
                if (child == app.agent_on_screen) continue;
                if (waitsForUserAs(stateOf(app, child))) |doing| {
                    return .{ .name = noteName(app, child, buf), .doing = doing };
                }
            }
            return null;
        }

        /// The first open agent other than the one on screen whose queued
        /// work an upgrade's restart would drop: main, another instance, or a
        /// subagent, each of which holds its queue while it yields
        /// (`requestYields`). A subagent also counts when a message from its
        /// parent waits in a host for its next work: the subagent on screen
        /// too, since the upgrade's check of the screen's own queue does not
        /// read hosts, and one the app does not list yet, whose start has not
        /// reached `bindPost`. Every host is read, so Ctrl+G's check after it
        /// asks the turns to stop sees every message that waits
        /// (`tests/tla/recovery/RestartWait.tla` NoMailLostAtExit). Null when
        /// none holds any. Its name may use `buf`. Main loop only.
        pub fn queuedWorkElsewhere(app: *App, buf: []u8) ?[]const u8 {
            if (app.agent_on_screen != null and firstOpen(app) and app.main_agent.worker.queuedPromptCount() > 0) {
                return noteName(app, null, buf);
            }
            for (app.child_agents.items) |child| {
                if (child != app.agent_on_screen and child.agent.worker.queuedPromptCount() > 0) return noteName(app, child, buf);
                // A listed subagent goes by its own name, whatever its length.
                if (hostOf(app, child)) |host| if (host.hasWaitingMessage(child.id)) return noteName(app, child, buf);
            }
            // Then every host, for a subagent the app does not list yet:
            // main's, the one each listed subagent runs on, and each listed
            // agent's own.
            if (app_session_runtime.Runtime(App).subagentHost(app)) |host| if (host.waitingMessageAgent(buf)) |name| return name;
            for (app.child_agents.items) |child| {
                if (child.parent_host) |host| if (host.waitingMessageAgent(buf)) |name| return name;
                if (comptime agents.hasAgentField(App, "session_persistence")) {
                    if (child.agent.session_persistence.subagent_host) |host| if (host.waitingMessageAgent(buf)) |name| return name;
                }
            }
            return null;
        }

        /// Whether fx waits for its turns to stop for an upgrade's restart:
        /// the app's one restart phase, which Ctrl+G asks and a cancel takes
        /// back (`requestYields`, `cancelYields`), and which every agent's
        /// worker reads, one that comes to exist during the wait too. A
        /// restart that waits for idle does not ask, so a subagent takes
        /// messages then, and the idle exit waits for them
        /// (`queuedWorkElsewhere`). An atomic read, safe on the parent's
        /// thread.
        pub fn restartWaits(app: *App) bool {
            return app.restart_phase.waits();
        }

        /// Points `agent`'s worker at the app's one restart phase, when the
        /// agent comes to exist, so it reads Ctrl+G's ask from then on, an
        /// ask made before it too (`tests/tla/recovery/RestartWait.tla`
        /// EveryWorkerAsked).
        pub fn shareRestartPhase(app: *App, agent: *AppAgent) void {
            if (comptime !@hasField(App, "restart_phase")) return;
            agent.worker.restart_phase = &app.restart_phase;
        }

        /// Gives a new agent's worker the app's pulse, on a host whose waits
        /// run it (`App.installCooperativePulse`).
        fn installCooperativePulse(app: *App, agent: *AppAgent) void {
            if (comptime !@hasDecl(App, "installCooperativePulse")) return;
            app.installCooperativePulse(agent);
        }

        /// Asks the running turns of main, the other instances, and the
        /// subagents to stop at their next step boundary, and holds their
        /// queued work, for an upgrade's restart: the app's restart phase
        /// asks, and then each worker the app lists wakes to read it
        /// (`WorkerRuntime.noteRestartAsked`). An agent that comes to exist
        /// during the wait reads the ask from the phase. A turn on a provider
        /// that cannot stop there runs to its end, and the restart waits for
        /// it (`anyTurnRunning`), so an upgrade loses none of their work.
        pub fn requestYields(app: *App) void {
            app.restart_phase.ask();
            yieldStepOnRestartAgents(app, .request);
        }

        /// Lets the turns held for the restart return (`WorkerRuntime.releaseYield`).
        pub fn releaseYields(app: *App) void {
            yieldStepOnRestartAgents(app, .release);
        }

        /// Takes back `requestYields` when the restart is cancelled: the
        /// phase stops asking, and each listed worker wakes to read it
        /// (`WorkerRuntime.noteRestartCancelled`).
        pub fn cancelYields(app: *App) void {
            if (!app.restart_phase.takeBack()) return;
            yieldStepOnRestartAgents(app, .cancel);
        }

        const YieldStep = enum { request, release, cancel };

        /// Takes `step` on the workers an upgrade's restart stops between
        /// steps: main's, the other instances', and the subagents'.
        fn yieldStepOnRestartAgents(app: *App, comptime step: YieldStep) void {
            yieldStep(&app.main_agent.worker, step);
            for (app.child_agents.items) |child| yieldStep(&child.agent.worker, step);
        }

        fn yieldStep(worker: anytype, comptime step: YieldStep) void {
            switch (step) {
                .request => worker.noteRestartAsked(),
                .release => worker.releaseYield(),
                .cancel => worker.noteRestartCancelled(),
            }
        }

        /// Whether any agent's worker runs work now or holds events the main
        /// loop has not applied, such as a finished turn's history, a
        /// child's report or hand-off waits for the main loop to deliver it,
        /// or a subagent's start has not reached its worker
        /// (`anyStartInFlight`). Queued prompts do not count: every agent
        /// holds them while it yields. An upgrade's restart waits until none
        /// runs.
        pub fn anyTurnRunning(app: *App) bool {
            return anyTurnBusy(app, false);
        }

        /// Whether any agent's worker runs a turn now: main's, another
        /// instance's, or a subagent's. A closed window then ends fx by SIGHUP
        /// with every running request saved clean, so the next launch resumes
        /// main's and each instance's turn; a subagent's work ends interrupted,
        /// and its report goes to main. Unlike `anyTurnRunning` it leaves out
        /// events the main loop has not applied, since that exit skips the
        /// shutdown that commits an ended turn
        /// (`tests/tla/tui_close/HangupClose.tla` RunningResumes,
        /// IdleCloseIsGraceful).
        pub fn anyTurnProcessing(app: *App) bool {
            if (app.main_agent.worker.isProcessing()) return true;
            for (app.child_agents.items) |child| {
                if (child.agent.worker.isProcessing()) return true;
            }
            return false;
        }

        /// As `anyTurnRunning`, with a turn held at its step boundary for the
        /// restart counted as stopped: the restart lets the held turns return
        /// once this is false (`tests/tla/recovery/RestartWait.tla` Release).
        pub fn anyTurnUnheld(app: *App) bool {
            return anyTurnBusy(app, true);
        }

        fn anyTurnBusy(app: *App, comptime held_counts_as_stopped: bool) bool {
            if (workerBusy(&app.main_agent.worker, held_counts_as_stopped)) return true;
            for (app.child_agents.items) |child| {
                const worker = &child.agent.worker;
                if (workerBusy(worker, held_counts_as_stopped)) return true;
            }
            return deliveriesPending(app, null) or anyStartInFlight(app);
        }

        /// Whether a work some host started has not begun its turn on its
        /// subagent's worker and its end is not saved yet
        /// (`subagent_tool_host.Runtime.startInFlight`), in main's host or
        /// a listed agent's own, which every host is. Its subagent's worker
        /// runs nothing yet, so only this sees it: the restart waits until
        /// the start reaches the worker, which refuses it while the restart
        /// waits, and the parent hears that cause and not the quit's
        /// (`tests/tla/recovery/RestartWait.tla` NoStartLostAtExit).
        fn anyStartInFlight(app: *App) bool {
            if (app_session_runtime.Runtime(App).subagentHost(app)) |host| if (host.startInFlight()) return true;
            if (comptime agents.hasAgentField(App, "session_persistence")) {
                for (app.child_agents.items) |child| {
                    if (child.agent.session_persistence.subagent_host) |host| if (host.startInFlight()) return true;
                }
            }
            return false;
        }

        fn workerBusy(worker: anytype, comptime held_counts_as_stopped: bool) bool {
            const runs = if (held_counts_as_stopped) worker.turnActivity() == .running else worker.isProcessing();
            return runs or worker.hasPendingEvents();
        }

        /// Whether a child's report or a hand-off waits for the main loop to
        /// deliver it (`takePosts`): any report, or only `host`'s when given.
        /// A hand-off does not name its host, so every one counts.
        fn deliveriesPending(app: *App, host: ?*subagent_tool_host.Runtime) bool {
            app.child_handoffs.mutex.lockUncancelable(io_mod.getIo());
            defer app.child_handoffs.mutex.unlock(io_mod.getIo());
            if (app.child_handoffs.posts.items.len > 0) return true;
            const wanted = host orelse return app.child_handoffs.reports.items.len > 0;
            for (app.child_handoffs.reports.items) |report| {
                if (report.host == wanted) return true;
            }
            return false;
        }

        /// Logs the work each agent still holds as fx exits for an upgrade's
        /// restart. After the restart's checks only reports can be here:
        /// queued work makes it wait until idle (`queuedWorkElsewhere`), a
        /// prompt sent during the wait goes out and the restart waits until
        /// it has run
        /// (`restartWhenIdleForPrompt`), and a message is refused
        /// (`reserveMessagePlace`, `WorkerRuntime.postMailWith`). Each report
        /// stays owed in its parent's log and comes again after the restart.
        pub fn logHeldWork(app: *App) void {
            if (!debug_trace.isScopeEnabled("upgrade")) return;
            var name_buf: [max_instance_label_bytes]u8 = undefined;
            const main_queued = app.main_agent.worker.queuedPromptCount();
            if (firstOpen(app) and main_queued > 0) {
                debug_trace.logf("upgrade", "event=held_work_dropped agent={s} prompts={d} reason=upgrade_restart", .{ noteName(app, null, &name_buf), main_queued });
            }
            for (app.child_agents.items) |child| {
                const queued = child.agent.worker.queuedPromptCount();
                if (queued == 0) continue;
                debug_trace.logf("upgrade", "event=held_work_dropped agent={s} prompts={d} reason=upgrade_restart", .{ noteName(app, child, &name_buf), queued });
            }
        }

        fn targetAgent(app: *App, target: ?*ChildAgent) *AppAgent {
            return if (target) |child| &child.agent else &app.main_agent;
        }

        fn monitorsEnabled(app: *const App) bool {
            if (comptime !monitor.supported or !agents.hasAgentField(App, "monitors")) return false;
            if (comptime @hasField(App, "monitor_enabled")) return app.monitor_enabled;
            return true;
        }

        fn agentMonitorActivity(app: *App, agent: *AppAgent) monitor.Registry.Activity {
            if (comptime !monitor.supported) return .{};
            if (!monitorsEnabled(app)) return .{};
            return agent.monitors.activity();
        }

        /// Whether the run shown on screen has any active non-reminder monitor
        /// (stream or scheduled command) on its root instance.
        pub fn runMonitorsActive(app: *App) bool {
            return agentMonitorActivity(app, screenRunRoot(app)).count > 0;
        }

        /// Notes, after each tick, every instance one of whose turns ended
        /// while it wasn't on screen, until it is shown. Redraws the footer
        /// when one starts or ends a turn, for its note and the list.
        pub fn noteFinishedTurns(app: *App) void {
            var changed = false;
            if (firstOpen(app)) changed = noteFinished(app, &app.main_agent, app.agent_on_screen == null) or changed;
            for (app.child_agents.items) |child| {
                if (child.agent.role != .instance) continue;
                changed = noteFinished(app, &child.agent, child == app.agent_on_screen) or changed;
            }
            if (changed) app.shell.render_requests.request(.footer);
        }

        /// Updates `agent`'s marks; whether either changed.
        fn noteFinished(app: *App, agent: *AppAgent, on_screen: bool) bool {
            const going = turnInFlight(agent) or agentMonitorActivity(app, agent).count > 0;
            const finished = if (on_screen) false else agent.finished_unseen or (agent.was_working and !going);
            const changed = going != agent.was_working or finished != agent.finished_unseen;
            agent.was_working = going;
            agent.finished_unseen = finished;
            return changed;
        }

        /// How many hidden subagents work, which the footer counts so the
        /// agent on screen shows that work goes on elsewhere. One that waits
        /// for the user is in the waiting note, or on screen, instead.
        pub fn workingCount(app: *App) usize {
            var count: usize = 0;
            for (app.child_agents.items) |child| {
                if (child.agent.role != .subagent or child == app.agent_on_screen) continue;
                if (stateOf(app, child) == .working) count += 1;
            }
            return count;
        }

        /// How many of the agent on screen's own subagents have a turn going
        /// while its own turn is not on screen; 0 once the loop shows a turn
        /// of its own. A subagent whose turn has ended but is not applied
        /// yet counts too, as `stateOf` shows it working in the list.
        ///
        /// It reads the loop's stream, not the worker: a subagent's message
        /// starts main's worker before the loop applies the turn's start, and
        /// the waiting row keeps its place until the turn's own row takes it
        /// ("main's waiting row holds its place until the turn a subagent's
        /// message starts shows" in `src/main.zig`).
        pub fn subagentWaitCount(app: *App) usize {
            const screen = agents.screenAgentOf(app);
            if (screen.stream.active) return 0;
            var count: usize = 0;
            for (app.child_agents.items) |child| {
                if (ownSubagentWorking(app, screen, child)) count += 1;
            }
            return count;
        }

        fn ownSubagentWorking(app: *App, owner: @TypeOf(agents.screenAgentOf(app)), child: *ChildAgent) bool {
            return child.agent.role == .subagent and
                ownerOf(app, hostOf(app, child)) == owner and
                (turnInFlight(&child.agent) or resultPending(app, child));
        }

        /// The instance whose run the screen shows: the agent on screen, or,
        /// for a subagent on screen, the instance at the top of its tree.
        fn screenRunRoot(app: *App) *AppAgent {
            const screen = agents.screenAgentOf(app);
            for (app.child_agents.items) |child| {
                if (&child.agent == screen and child.agent.role == .subagent) return rootInstance(app, child);
            }
            return screen;
        }

        /// Whether the run on screen has work going besides the screen
        /// agent's own turn: the instance at the top of its tree runs, waits,
        /// has events the loop has not applied, or still paces its reply out,
        /// when another agent of the run is on screen; a subagent anywhere in
        /// that tree works or holds an unapplied result; or a host in the
        /// tree stays busy until its report is posted or handed over. The
        /// terminal's program status and the turn-end sound wait for all of
        /// it, whichever agent of the run is on screen. Main loop only.
        pub fn runWorkBesidesScreen(app: *App) bool {
            const screen = agents.screenAgentOf(app);
            const root = screenRunRoot(app);
            if (agentMonitorActivity(app, root).count > 0) return true;
            if (root != screen and (turnInFlight(root) or root.worker.hasPendingEvents() or pacerOf(app, root, screenOf(app, hostedOf(app, root))).hasPending())) return true;
            if (hostBusy(app, app_session_runtime.Runtime(App).ownSubagentHost(root))) return true;
            for (app.child_agents.items) |child| {
                // The cheap checks go first: the tree walk runs only for busy ones.
                const own_work = &child.agent != screen and (turnInFlight(&child.agent) or resultPending(app, child));
                const busy = own_work or hostBusy(app, app_session_runtime.Runtime(App).ownSubagentHost(&child.agent));
                if (busy and subagentBelow(app, root, child)) return true;
            }
            return false;
        }

        /// Reports each subagent in its own record of the terminal's program
        /// status, beside the root record that follows the agent on screen:
        /// working while a turn of its goes, blocked while it waits on the
        /// person, with the question or approval even when another agent's
        /// screen borrows it, and cleared once it does neither. Run after
        /// every agent's tick and after prompts are lent. Main loop only.
        /// At most `program_status.max_subagent_records` subagents have a
        /// record at once: those that wait on the person first, so a question
        /// still reaches the terminal when records run short, then working
        /// ones in list order. The rest have none until a record frees up.
        pub fn reportSubagentStatus(app: *App) void {
            if (comptime !@hasDecl(App, "writeProgramStatus")) return;
            var slots: usize = program_status.max_subagent_records;
            for (app.child_agents.items) |child| {
                child.status_slot = child.agent.role == .subagent and slots > 0 and subagentWaits(app, child);
                if (child.status_slot) slots -= 1;
            }
            for (app.child_agents.items) |child| {
                if (child.agent.role != .subagent or child.status_slot or slots == 0 or !subagentWorking(app, child)) continue;
                child.status_slot = true;
                slots -= 1;
            }
            var buffer: program_status.SubagentReportBuffer = undefined;
            // Clears go first, so the terminal never holds more than the cap.
            for (app.child_agents.items) |child| {
                if (child.agent.role != .subagent or child.status_slot) continue;
                const report = child.status_record.clear(&buffer, child.id) orelse continue;
                debug_trace.logf("program_status", "subagent report agent={s} activity=cleared", .{child.id});
                app.writeProgramStatus(report);
            }
            for (app.child_agents.items) |child| {
                if (!child.status_slot) continue;
                var message: program_status.MessageBuilder = .{};
                const activity = subagentActivity(app, child, &message);
                const report = child.status_record.update(&buffer, child.id, child.displayName(), activity) orelse continue;
                debug_trace.logf("program_status", "subagent report agent={s} activity={s}", .{ child.id, @tagName(activity) });
                app.writeProgramStatus(report);
            }
        }

        /// The terminal dropped every record, as when fx suspends, so each
        /// subagent's record is reported again.
        pub fn invalidateSubagentStatus(app: *App) void {
            for (app.child_agents.items) |child| child.status_record.invalidate();
        }

        /// A full reset (RIS) removed the terminal's records, so each record
        /// fx held is reported again, and still cleared when its subagent's
        /// work ends.
        pub fn resendSubagentStatus(app: *App) void {
            for (app.child_agents.items) |child| child.status_record.resend();
        }

        fn subagentActivity(app: *App, child: *ChildAgent, message: *program_status.MessageBuilder) program_status.Activity {
            if (subagentWaitsOnApproval(app, child)) {
                const request = subagentApproval(app, child).request.?.view();
                return .{ .blocked = .{ .kind = .permission, .message = approval_ui.programStatusMessage(request, message) } };
            }
            if (subagentQuestion(app, child).projection()) |projection| {
                return .{ .blocked = .{ .kind = .question, .message = program_status.questionMessage(projection, message) } };
            }
            return if (subagentWorking(app, child)) .working else .settled;
        }

        fn subagentWaits(app: *App, child: *ChildAgent) bool {
            return subagentWaitsOnApproval(app, child) or subagentQuestion(app, child).isActive();
        }

        /// An approval on a run its parent started is the parent's to answer,
        /// so the subagent still works rather than waiting on the person
        /// (`tests/tla/subagent/TuiParentApproval.tla` NoPersonPromptForParentRouted).
        fn subagentWaitsOnApproval(app: *App, child: *ChildAgent) bool {
            return subagentApproval(app, child).isActive() and !parentRoutedApproval(app, child);
        }

        fn subagentWorking(app: *App, child: *ChildAgent) bool {
            return child.workGoing() or resultPending(app, child);
        }

        // A lent prompt sits in the borrowing instance's prompt until it goes
        // back (`lendApproval`, `lendQuestion`).
        fn subagentApproval(app: *App, child: *ChildAgent) *approval_prompt.ApprovalPrompt {
            return if (app.approval_lender == child) &rootInstance(app, child).approval_prompt else &child.agent.approval_prompt;
        }

        fn subagentQuestion(app: *App, child: *ChildAgent) *question_prompt.QuestionPrompt {
            return if (app.question_lender == child) &rootInstance(app, child).question_prompt else &child.agent.question_prompt;
        }

        fn hostBusy(app: *App, host: ?*subagent_tool_host.Runtime) bool {
            const own = host orelse return false;
            return !own.quiet() or deliveriesPending(app, own);
        }

        /// Whether `child` is a subagent that `owner` started, or one that a
        /// subagent below `owner` started.
        fn subagentBelow(app: *App, owner: *const AppAgent, child: *ChildAgent) bool {
            var current = child;
            // Each step goes one parent up; more steps than agents would be a
            // loop in the hosts, which a parent never forms.
            for (0..app.child_agents.items.len) |_| {
                if (current.agent.role != .subagent) return false;
                const parent = ownerOf(app, hostOf(app, current)) orelse return false;
                if (parent == owner) return true;
                current = hostedOf(app, parent) orelse return false;
            }
            return false;
        }

        /// Whether the turn-end sound still waits: the run on screen works,
        /// or the agent on screen has events the loop has not applied, such
        /// as the end of a turn whose cue is still on its way. Main loop only.
        pub fn runWorkGoing(app: *App) bool {
            const screen = agents.screenAgentOf(app);
            return turnInFlight(screen) or screen.worker.hasPendingEvents() or runWorkBesidesScreen(app);
        }

        /// Whether the terminal's program status reports how `agent`'s turns
        /// end: it is on screen, or it is the instance at the top of the run
        /// of the subagent on screen. It reads `agent_on_screen`, so a visit
        /// to a hidden agent changes nothing.
        pub fn reportsRunResult(app: *App, agent: *const AppAgent) bool {
            const child = app.agent_on_screen orelse return agent == &app.main_agent;
            if (agent == &child.agent) return true;
            return child.agent.role == .subagent and rootInstance(app, child) == agent;
        }

        /// The activity row for an agent on screen whose turn ended while its
        /// own subagents or active non-reminder monitors still run, such as
        /// "• Waiting on 1 monitor (18m42s) · ↓ to view" or "• Waiting on 1
        /// subagent and 1 monitor (18m42s) · ↓ to view", so an idle parent does
        /// not look stopped. Monitor clocks count from the earliest live watch
        /// registration across turns; subagent-only clocks count from when the
        /// agent's newest turn ended (left out when that turn saved no end
        /// time). Empty label otherwise.
        pub fn subagentWaitStatus(app: *App) SubagentWait {
            const screen = agents.screenAgentOf(app);
            const monitor_act = agentMonitorActivity(app, screen);
            const background: SubagentWait = .{ .monitors = monitor_act };
            if (screen.stream.active) return background;
            const subagent_count = subagentWaitCount(app);
            if (subagent_count == 0 and monitor_act.count == 0) return background;
            const now_ms = io_mod.milliTimestamp();
            const subagent_since: i64 = if (subagent_count > 0) blk: {
                const ended_at = newestTurnEndedAt(screen.session.agent.history.items);
                break :blk if (ended_at > 0 and ended_at <= now_ms) ended_at else 0;
            } else 0;
            const monitor_since: i64 = if (monitor_act.count > 0 and monitor_act.earliest_started_at_ms > 0 and monitor_act.earliest_started_at_ms <= now_ms)
                monitor_act.earliest_started_at_ms
            else
                0;
            const since_ms = earliestPositive(subagent_since, monitor_since);
            var out: std.Io.Writer = .fixed(&app.instances.subagent_wait_buf);
            out.writeAll(activity_status.wait_status_prefix) catch return background;
            if (subagent_count > 0) {
                out.print("{d} subagent{s}", .{ subagent_count, if (subagent_count == 1) "" else "s" }) catch return background;
            }
            if (subagent_count > 0 and monitor_act.count > 0) {
                out.writeAll(" and ") catch return background;
            }
            if (monitor_act.count > 0) {
                out.print("{d} monitor{s}", .{ monitor_act.count, if (monitor_act.count == 1) "" else "s" }) catch return background;
            }
            if (since_ms > 0) {
                out.writeAll(" (") catch return background;
                activity_status.writeElapsed(&out, @divTrunc(now_ms - since_ms, activity_status.activity_clock_ms_per_second)) catch return background;
                out.writeByte(')') catch return background;
            }
            return .{ .label = out.buffered(), .since_ms = since_ms, .subagents = subagent_count, .monitors = monitor_act };
        }

        /// The footer note for hidden instances whose turns ended since they
        /// were last shown, such as "fx 7 finished", or empty. Only while
        /// several instances are open.
        pub fn finishedNote(app: *App, buf: []u8) []const u8 {
            if (openInstanceCount(app) <= 1) return "";
            var first: ?*ChildAgent = null;
            var found = false;
            var count: usize = 0;
            if (firstOpen(app) and app.agent_on_screen != null and app.main_agent.finished_unseen) {
                found = true;
                count += 1;
            }
            for (app.child_agents.items) |child| {
                if (child.agent.role != .instance or child == app.agent_on_screen or !child.agent.finished_unseen) continue;
                if (!found) first = child;
                found = true;
                count += 1;
            }
            if (!found) return "";
            var name_buf: [max_instance_label_bytes]u8 = undefined;
            const name = noteName(app, first, &name_buf);
            return if (count > 1)
                std.mem.print(buf, "{s} and {d} more finished", .{ name, count - 1 }) catch ""
            else
                std.mem.print(buf, "{s} finished", .{name}) catch "";
        }

        pub fn menuActive(app: *const App) bool {
            if (comptime !@hasField(App, "instances")) return false;
            return app.instances.agents_menu.open;
        }

        pub fn anyStashedDraft(app: *const App) bool {
            if (comptime @hasField(App, "instances")) {
                if (app.instances.agents_menu.draft) |*draft| {
                    if (draft.holdsInput()) return true;
                }
            }
            if (comptime @hasField(App, "main_screen")) {
                if (app.main_screen.draft.holdsInput()) return true;
            }
            if (comptime @hasField(App, "child_agents")) {
                for (app.child_agents.items) |child| {
                    if (comptime @hasField(@TypeOf(child.*), "screen")) {
                        if (child.screen.draft.holdsInput()) return true;
                    }
                }
            }
            return false;
        }

        /// Opens the agent list on the agent on screen, which Esc and Ctrl+X
        /// go back to.
        pub fn openMenu(app: *App) !void {
            if (comptime !@hasField(App, "instances")) return;
            listRestoredSubagents(app);
            var order: std.ArrayList(?*ChildAgent) = .empty;
            defer order.deinit(app.alloc);
            try filteredAgentList(app, &order);
            const menu = &app.instances.agents_menu;
            menu.selected = positionIn(order.items, app.agent_on_screen) orelse 0;
            menu.window_start = 0;
            menu.highlight = .{ .agent = app.agent_on_screen };
            menu.origin = .{ .agent = app.agent_on_screen };
            menu.monitor_owner = monitorOwnerOf(app, app.agent_on_screen);
            menu.clearSelectedMonitor(app.alloc);
            menu.clearMonitorDetailReturn(app.alloc);
            menu.close_armed = null;
            menu.edit_run = null;
            setDraftAside(app);
            menu.open = true;
            debug_trace.eventf("host", "agents_menu_opened", .{}, "agents={d} position={d} agent={s}", .{
                order.items.len,
                menu.selected + 1,
                nameOf(app.agent_on_screen),
            });
            app.shell.render_requests.request(.footer);
        }

        /// Closes the list, keeping on screen the agent it shows. A paste and
        /// another surface taking the footer close it this way.
        pub fn closeMenu(app: *App) bool {
            if (!menuActive(app)) return false;
            endMenu(app);
            debug_trace.eventf("host", "agents_menu_closed", .{}, "agent={s}", .{nameOf(app.agent_on_screen)});
            return true;
        }

        fn endMenu(app: *App) void {
            const menu = &app.instances.agents_menu;
            menu.open = false;
            menu.highlight = .on_screen;
            menu.origin = .on_screen;
            menu.monitor_owner = .none;
            menu.clearSelectedMonitor(app.alloc);
            menu.replaceMonitorRows(app.alloc, &.{});
            menu.monitor_summaries.clearRetainingCapacity();
            menu.clearMonitorDetailReturn(app.alloc);
            menu.close_armed = null;
            menu.edit_run = null;
            putDraftBack(app);
            if (comptime @hasDecl(App, "syncSkillListToDraft")) app.syncSkillListToDraft();
            // The list covered the screen's approval, so a yes waits for the
            // frame that shows it again (`render_request.reasonsAffectApproval`).
            const approval_waits = agents.screenAgentOf(app).approval_prompt.isActive();
            app.shell.render_requests.request(if (approval_waits) .modal else .footer);
        }

        /// Sets the on-screen agent's draft aside, so the composer is the
        /// open list's search box.
        fn setDraftAside(app: *App) void {
            const menu = &app.instances.agents_menu;
            if (menu.draft != null) return;
            menu.draft = composer_stash.State.capture(app.input_runtime.composerStashView());
        }

        /// Gives the composer its draft back, dropping the search typed in it.
        fn putDraftBack(app: *App) void {
            const menu = &app.instances.agents_menu;
            if (menu.draft) |*draft| {
                const search_bytes = app.input_runtime.edit_state.input.items.len;
                if (search_bytes > 0) debug_trace.logf("host", "agent list search dropped bytes={d}", .{search_bytes});
                app.input_runtime.inputResetState().clearCurrent(app.alloc);
                draft.restore(app.alloc, app.input_runtime.composerStashView());
                menu.draft = null;
            }
        }

        /// The composer's search changed, so rows came or went: the list
        /// scrolls back to its top, a close the first Delete armed lapses,
        /// and when the highlight moved to another row the list shows its
        /// agent, as a move does.
        pub fn searchChanged(app: *App) void {
            if (!menuActive(app)) return;
            const menu = &app.instances.agents_menu;
            menu.close_armed = null;
            menu.window_start = 0;
            previewHighlight(app) catch |err| {
                debug_trace.logf("host", "agent list search preview failed err={t}; keeping agent={s}", .{ err, nameOf(app.agent_on_screen) });
            };
            debug_trace.eventf("host", "agents_menu_search", .{}, "bytes={d} agent={s}", .{ searchText(app).len, nameOf(app.agent_on_screen) });
            app.shell.render_requests.request(.footer);
        }

        /// Shows the agent on the highlighted row when another is on screen,
        /// and keeps the highlight on it. After a search edit that is the
        /// agent on screen when it still matches, else the first match
        /// (`tests/tla/agents_menu/spec/AgentsMenu.tla` PreviewOnSearch).
        /// When a monitor row is highlighted or nothing matches, no agent is
        /// previewed and the agent shown stays.
        fn previewHighlight(app: *App) !void {
            const menu = &app.instances.agents_menu;
            var list: CombinedList = .{};
            defer list.deinit(app.alloc);
            try collectCombinedList(app, &list);
            if (menu.selected_monitor_id != null or list.agents.items.len == 0) return;
            const target = list.agents.items[@min(menu.selected, list.agents.items.len - 1)];
            menu.highlight = .{ .agent = target };
            if (target != app.agent_on_screen) try show(app, target);
        }

        fn restoreOrigin(app: *App, origin: AgentsMenu.Highlight) !void {
            switch (origin) {
                .agent => |agent| {
                    if (isAgentOpen(app, agent)) {
                        try show(app, agent);
                    } else {
                        debug_trace.logf("host", "agents menu origin closed; keeping agent={s}", .{nameOf(app.agent_on_screen)});
                    }
                },
                .on_screen => debug_trace.logf("host", "agents menu origin closed; keeping agent={s}", .{nameOf(app.agent_on_screen)}),
            }
        }

        /// Esc, Ctrl+X, and Ctrl+C: closes the list and shows again the agent
        /// it opened on. If that agent closed meanwhile, the one shown stays
        /// (`tests/tla/agents_menu/spec/AgentsMenu.tla` BackToOrigin).
        pub fn backMenu(app: *App) !bool {
            if (!menuActive(app)) return false;
            const origin = app.instances.agents_menu.origin;
            endMenu(app);
            try restoreOrigin(app, origin);
            debug_trace.eventf("host", "agents_menu_back", .{}, "agent={s}", .{nameOf(app.agent_on_screen)});
            return true;
        }

        /// Moves the list's highlight by `delta`, keeping it in view in
        /// `row_budget` rows. Landing on an agent row previews it by switching
        /// (`tests/tla/agents_menu/spec/AgentsMenu.tla` PreviewOnMove); landing
        /// on a monitor row selects it by stable ID without previewing any
        /// agent. Up on the first row closes the list and keeps the agent
        /// shown (UpOnTopCloses); Down on the last row stays there.
        pub fn moveMenu(app: *App, delta: i32, row_budget: u16) !bool {
            if (!menuActive(app)) return false;
            disarmClose(app);
            const menu = &app.instances.agents_menu;
            var list: CombinedList = .{};
            defer list.deinit(app.alloc);
            try collectCombinedList(app, &list);
            const total = list.totalLen();
            if (total == 0) return true;
            // The move starts from the rows the terminal draws, which differ
            // from `window_start` after it shrinks.
            menu.window_start = agents_menu_presentation.windowStartForCount(menu.window_start, total, menu.selected, row_budget);
            const current = @min(menu.selected, total - 1);
            if (delta < 0 and current == 0) {
                endMenu(app);
                debug_trace.eventf("host", "agents_menu_closed", .{}, "agent={s} reason=first_row", .{nameOf(app.agent_on_screen)});
                return true;
            }
            const last: i64 = @intCast(total - 1);
            menu.selected = @intCast(std.math.clamp(@as(i64, @intCast(current)) + delta, 0, last));
            if (!monitor.supported or menu.selected < list.agents.items.len) {
                menu.clearSelectedMonitor(app.alloc);
                const target = list.agents.items[menu.selected];
                menu.highlight = .{ .agent = target };
                if (target != app.agent_on_screen) try show(app, target);
                menu.window_start = agents_menu_presentation.windowStartForCount(menu.window_start, total, menu.selected, row_budget);
                app.shell.render_requests.request(.footer);
                debug_trace.eventf("host", "agents_menu_previewed", .{}, "position={d} agent={s}", .{ menu.selected + 1, nameOf(target) });
            } else {
                const mon_row = list.filteredMonitors()[menu.selected - list.agents.items.len];
                try menu.setSelectedMonitor(app.alloc, mon_row.id);
                menu.window_start = agents_menu_presentation.windowStartForCount(menu.window_start, total, menu.selected, row_budget);
                app.shell.render_requests.request(.footer);
                debug_trace.eventf("host", "agents_menu_monitor_highlighted", .{}, "position={d} monitor={s}", .{ menu.selected + 1, monitor.traceId(mon_row.id) });
            }
            return true;
        }

        /// Enter: for an agent row, closes the list and keeps the highlighted
        /// agent on screen; for a monitor row, hands off to that monitor's
        /// existing detail screen on its originating instance while keeping
        /// the original context and draft for Esc back. If a highlighted
        /// monitor disappeared before Enter, consumes the key without
        /// selecting another target.
        pub fn submitMenu(app: *App) !bool {
            if (!menuActive(app)) return false;
            const menu = &app.instances.agents_menu;
            var list: CombinedList = .{};
            defer list.deinit(app.alloc);
            try collectCombinedList(app, &list);

            if (monitor.supported and list.selection_status == .monitor_gone) {
                debug_trace.eventf("host", "agents_menu_submit_ignored", .{}, "reason=monitor_gone", .{});
                app.shell.render_requests.request(.footer);
                return true;
            }

            const selected_monitor: ?[]const u8 = if (monitor.supported) menu.selected_monitor_id else null;
            if (selected_monitor) |selected_id| {
                const owner_resolved = resolveMonitorOwnerTarget(app, menu.monitor_owner) orelse {
                    debug_trace.eventf("host", "agents_menu_submit_ignored", .{}, "reason=monitor_owner_closed", .{});
                    app.shell.render_requests.request(.footer);
                    return true;
                };
                if (findMonitorIndex(list.filteredMonitors(), selected_id) == null) {
                    app.shell.render_requests.request(.footer);
                    return true;
                }
                const origin = menu.origin;
                const monitor_owner = menu.monitor_owner;
                const id_copy = try app.alloc.dupe(u8, selected_id);
                errdefer app.alloc.free(id_copy);

                endMenu(app);
                if (owner_resolved.agent != app.agent_on_screen) try show(app, owner_resolved.agent);
                if (comptime @hasField(App, "input_runtime") and @hasDecl(@FieldType(App, "input_runtime"), "setDraftAsideForQueryMenu")) {
                    app.input_runtime.setDraftAsideForQueryMenu();
                }
                const opened = if (comptime @hasDecl(App, "openMonitorDetail"))
                    app.openMonitorDetail(id_copy) catch |err| {
                        _ = app_commands.Handlers(App).giveBackQueryMenuDraft(app, "monitor_detail_failed");
                        restoreOrigin(app, origin) catch |restore_err| {
                            debug_trace.logf("host", "monitor detail error restore origin failed err={t}", .{restore_err});
                        };
                        return err;
                    }
                else
                    false;
                if (opened) {
                    menu.clearMonitorDetailReturn(app.alloc);
                    menu.monitor_detail_return = .{
                        .origin = origin,
                        .monitor_owner = monitor_owner,
                        .monitor_id = id_copy,
                    };
                    debug_trace.eventf("host", "agents_menu_monitor_opened", .{}, "monitor={s}", .{monitor.traceId(id_copy)});
                    return true;
                }
                _ = app_commands.Handlers(App).giveBackQueryMenuDraft(app, "monitor_detail_not_opened");
                try restoreOrigin(app, origin);
                app.alloc.free(id_copy);
                return true;
            }

            const selected = menu.selected;
            endMenu(app);
            if (list.agents.items.len > 0) {
                const chosen = list.agents.items[@min(selected, list.agents.items.len - 1)];
                if (chosen != app.agent_on_screen) try show(app, chosen);
            }
            debug_trace.eventf("host", "agents_menu_chosen", .{}, "agent={s}", .{nameOf(app.agent_on_screen)});
            return true;
        }

        /// The combined agent and monitor list as the footer draws it now, or
        /// an inactive one.
        pub fn menuProjection(app: *App) render_input.AgentsMenuProjection {
            if (!menuActive(app)) return .{};
            const menu = &app.instances.agents_menu;
            var list: CombinedList = .{};
            defer list.deinit(app.alloc);
            collectCombinedList(app, &list) catch return .{};
            list.transferMonitorsToMenu(app.alloc, menu);
            const search = searchText(app);
            const filtered_monitors = list.filteredMonitors();

            const total = list.agents.items.len + filtered_monitors.len;
            menu.rows.clearRetainingCapacity();
            menu.rows.ensureTotalCapacity(app.alloc, total) catch return .{};
            menu.names.clearRetainingCapacity();
            menu.names.ensureTotalCapacity(app.alloc, list.agents.items.len * max_instance_label_bytes) catch return .{};
            menu.activities.clearRetainingCapacity();
            menu.activities.ensureTotalCapacity(app.alloc, list.agents.items.len * activity_bytes) catch return .{};
            menu.monitor_summaries.clearRetainingCapacity();
            menu.monitor_summaries.ensureTotalCapacity(app.alloc, filtered_monitors.len * monitor_summary_bytes) catch return .{};

            const now_ms = io_mod.milliTimestamp();
            for (list.agents.items) |target| {
                const agent = targetAgent(app, target);
                const subagent: ?*ChildAgent = if (target) |child| (if (child.agent.role == .subagent) child else null) else null;
                const model = provider_runtime.modelOf(app, agent);
                const state = stateOf(app, target);
                const name = noteName(app, target, menu.names.addManyAsArrayAssumeCapacity(max_instance_label_bytes));
                const activity_state = rowActivityState(subagent, state, now_ms, menu.activities.addManyAsArrayAssumeCapacity(activity_bytes));
                menu.rows.appendAssumeCapacity(.{
                    .kind = .agent,
                    .name = name,
                    .subagent = subagent != null,
                    // A search lists its matches flat, since their parents may not match.
                    .nested = if (subagent) |child| search.len == 0 and parentSubagent(app, child) != null else false,
                    .title = agent.session_title.items,
                    .purpose = purposeOf(target),
                    // A subagent's own agent never loads its profile; its
                    // host's list says which one it runs in.
                    .profile = listedProfile(if (subagent) |child| child.profile else agent.profile.profile.name),
                    .state = activity_state orelse state.label(),
                    .state_tone = state.tone(),
                    .model = model,
                    .effort = effortLabel(app, agent, model),
                });
            }
            if (comptime monitor.supported) for (filtered_monitors) |mon_row| {
                const summary = monitor.menu.formatSummary(
                    menu.monitor_summaries.addManyAsArrayAssumeCapacity(monitor_summary_bytes),
                    mon_row,
                );
                menu.rows.appendAssumeCapacity(.{
                    .kind = .monitor,
                    .name = mon_row.id,
                    .title = mon_row.label,
                    .purpose = mon_row.body,
                    .state = monitor.menu.kindLabel(mon_row.kind),
                    .state_tone = .active,
                    .monitor_summary = summary,
                });
            };
            if (menu.selected >= menu.rows.items.len) menu.selected = menu.rows.items.len -| 1;
            if (menu.rows.items.len == 0) return .{ .rows = menu.rows.items, .search = search };
            if (monitor.supported and (menu.selected_monitor_id != null or menu.selected >= list.agents.items.len)) {
                return .{
                    .rows = menu.rows.items,
                    .selected = menu.selected,
                    .window_start = menu.window_start,
                    .selected_closable = false,
                    .selected_instance = false,
                    .selected_monitor = true,
                    .close_armed = false,
                    .search = search,
                };
            }
            const chosen = list.agents.items[menu.selected];
            const closable = deleteCloses(app, chosen);
            return .{
                .rows = menu.rows.items,
                .selected = menu.selected,
                .window_start = menu.window_start,
                .selected_closable = closable,
                .selected_instance = isInstance(chosen),
                .selected_monitor = false,
                .close_armed = closable and armedFor(menu, chosen),
                .search = search,
            };
        }

        fn hasFullAgentsMenu() bool {
            if (!monitor.supported or !@hasField(App, "instances")) return false;
            const Instances = @FieldType(App, "instances");
            if (!@hasField(Instances, "agents_menu")) return false;
            return @FieldType(Instances, "agents_menu") == AgentsMenu;
        }

        /// Whether the currently open monitor detail view was entered from the
        /// combined picker and should return there on Esc.
        pub fn hasMonitorDetailReturn(app: *const App) bool {
            if (comptime !hasFullAgentsMenu()) return false;
            return app.instances.agents_menu.monitor_detail_return != null;
        }

        pub fn clearMonitorDetailReturn(app: *App) void {
            if (comptime !hasFullAgentsMenu()) return;
            app.instances.agents_menu.clearMonitorDetailReturn(app.alloc);
        }

        /// Returns from monitor detail opened via the combined picker: reopens
        /// the combined picker with the saved `origin`, `monitor_owner`, and
        /// stable monitor highlight when targets remain, else restores
        /// `origin`. Expects the caller to have closed `monitor_menu` and
        /// restored any stashed query-menu draft into the composer first.
        pub fn returnFromMonitorDetail(app: *App) void {
            if (comptime !hasFullAgentsMenu()) return;
            const menu = &app.instances.agents_menu;
            const ret = menu.monitor_detail_return orelse return;
            menu.monitor_detail_return = null;
            defer app.alloc.free(ret.monitor_id);

            const has_owner_monitors = blk: {
                if (comptime !@hasField(AppAgent, "monitors")) break :blk false;
                const owner = monitorOwnerAgent(app, ret.monitor_owner) orelse break :blk false;
                break :blk owner.monitors.totalCount() > 0;
            };
            if (!hasAnotherAgent(app) and !has_owner_monitors) {
                restoreOrigin(app, ret.origin) catch |err| {
                    debug_trace.logf("host", "monitor detail return restore origin failed err={t}", .{err});
                };
                app.shell.render_requests.request(.footer);
                return;
            }
            menu.window_start = 0;
            menu.highlight = .{ .agent = app.agent_on_screen };
            menu.origin = ret.origin;
            menu.monitor_owner = ret.monitor_owner;
            menu.close_armed = null;
            menu.edit_run = null;
            menu.setSelectedMonitor(app.alloc, ret.monitor_id) catch |err| {
                debug_trace.logf("host", "monitor detail return highlight failed err={t}", .{err});
                menu.clearSelectedMonitor(app.alloc);
            };
            setDraftAside(app);
            menu.open = true;
            _ = menuProjection(app);
            app.shell.render_requests.request(.footer);
        }

        /// Takes the saved origin from an open monitor detail view so Ctrl+C
        /// can restore the original agent after closing `monitor_menu`.
        pub fn takeMonitorDetailOrigin(app: *App) ?AgentsMenu.Highlight {
            if (comptime !hasFullAgentsMenu()) return null;
            const menu = &app.instances.agents_menu;
            const ret = menu.monitor_detail_return orelse return null;
            const origin = ret.origin;
            menu.clearMonitorDetailReturn(app.alloc);
            return origin;
        }

        pub fn restoreMonitorDetailOrigin(app: *App, origin: AgentsMenu.Highlight) void {
            if (comptime !hasFullAgentsMenu()) return;
            restoreOrigin(app, origin) catch |err| {
                debug_trace.logf("host", "monitor detail ctrl+c restore origin failed err={t}", .{err});
            };
        }

        /// The profile the agent list names: none for the main one.
        fn listedProfile(name: []const u8) []const u8 {
            return if (std.mem.eql(u8, name, profiles.main_name)) "" else name;
        }

        /// A key was pressed in the open list. A run of close key presses
        /// that edited the search goes on only through that key, so a key
        /// other than it ends the run; `pressed` is the close key it is, or
        /// null for any other key.
        pub fn noteKeyPress(app: *App, pressed: ?CloseKey) void {
            if (comptime !@hasField(App, "instances")) return;
            const menu = &app.instances.agents_menu;
            const run = menu.edit_run orelse return;
            if (pressed == run) return;
            menu.edit_run = null;
        }

        /// Close key `key` was pressed while the composer, the list's search
        /// box, holds text, so it edits the search: its run of presses starts
        /// or goes on, and none of them arms a close, even once the search is
        /// empty, until another key is pressed.
        pub fn noteSearchEditKey(app: *App, key: CloseKey) void {
            if (comptime !@hasField(App, "instances")) return;
            app.instances.agents_menu.edit_run = key;
        }

        /// Delete in the agent list: the first press on an agent row arms its
        /// close, and the second closes it: a subagent for good
        /// (`closeSubagent`), an instance as `/close` does
        /// (`closeInstanceFromMenu`). The last open instance stays, since
        /// closing it would end fx. Monitor rows (including one that
        /// disappeared between paint and Delete) never arm or close an agent.
        /// A press of `key` while its run is editing the search does nothing.
        pub fn pressCloseKey(app: *App, key: CloseKey) !bool {
            if (!menuActive(app)) return false;
            const menu = &app.instances.agents_menu;
            if (menu.edit_run == key) {
                debug_trace.eventf("host", "agents_menu_close_ignored", .{}, "key={s} reason=search_run", .{@tagName(key)});
                return true;
            }
            var list: CombinedList = .{};
            defer list.deinit(app.alloc);
            try collectCombinedList(app, &list);
            if (monitor.supported and list.selection_status == .monitor_gone) {
                menu.close_armed = null;
                debug_trace.eventf("host", "agents_menu_close_ignored", .{}, "key={s} reason=monitor_gone", .{@tagName(key)});
                app.shell.render_requests.request(.footer);
                return true;
            }
            if (monitor.supported and (menu.selected_monitor_id != null or menu.selected >= list.agents.items.len)) {
                menu.close_armed = null;
                debug_trace.eventf("host", "agents_menu_close_ignored", .{}, "key={s} reason=monitor_row", .{@tagName(key)});
                return true;
            }
            if (list.agents.items.len == 0) return true;
            const target = list.agents.items[menu.selected];
            if (!deleteCloses(app, target)) return true;
            if (!armedFor(menu, target)) {
                menu.close_armed = .{ .agent = target };
                debug_trace.eventf("host", "agents_menu_close_armed", .{}, "agent={s}", .{if (target) |child| child.id else "first"});
                // Its warning shows now, not at the next frame something else asks for.
                app.shell.render_requests.request(.footer);
                return true;
            }
            menu.close_armed = null;
            if (isInstance(target)) {
                try closeInstanceFromMenu(app, target);
            } else {
                try closeSubagent(app, target.?);
            }
            return true;
        }

        /// Whether `target`'s row is an instance's, null being the first.
        fn isInstance(target: ?*ChildAgent) bool {
            const child = target orelse return true;
            return child.agent.role != .subagent;
        }

        /// Whether Delete closes `target`'s row: any subagent, and an instance
        /// while another stays open.
        fn deleteCloses(app: *App, target: ?*ChildAgent) bool {
            return !isInstance(target) or openInstanceCount(app) > 1;
        }

        fn armedFor(menu: *const AgentsMenu, target: ?*ChildAgent) bool {
            const armed = menu.close_armed orelse return false;
            return armed.agent == target;
        }

        /// Closes instance `target`, null for the first, and every subagent in
        /// its tree, as `/close` does on its screen. When one of them is on
        /// screen, the row above it takes its place, or the next instance
        /// when it is the first row, and the list stays open with the agent
        /// on screen highlighted. Call only while another instance runs.
        fn closeInstanceFromMenu(app: *App, target: ?*ChildAgent) !void {
            const menu = &app.instances.agents_menu;
            if (target) |child| try closeInstance(app, child) else try closeFirstInstance(app);
            if (menuActive(app)) {
                // The highlight was on `target`, so it moves to the agent on
                // screen.
                var order: std.ArrayList(?*ChildAgent) = .empty;
                defer order.deinit(app.alloc);
                try switchList(app, &order);
                menu.window_start = @min(menu.window_start, menu.selected);
                app.shell.render_requests.request(.footer);
            }
        }

        /// Any key but Delete disarms a close the first Delete armed, and its warning
        /// goes at once.
        pub fn disarmClose(app: *App) void {
            if (comptime !@hasField(App, "instances")) return;
            const menu = &app.instances.agents_menu;
            if (menu.close_armed == null) return;
            menu.close_armed = null;
            debug_trace.eventf("host", "agents_menu_close_disarmed", .{}, "reason=key", .{});
            app.shell.render_requests.request(.footer);
        }

        /// Closes subagent `child` for good, as the user's close from the
        /// agent list: its host stops its work and writes the close, and its
        /// agent, with every subagent it started, leaves the list at once.
        fn closeSubagent(app: *App, child: *ChildAgent) !void {
            const host = hostOf(app, child) orelse {
                debug_trace.logf("host", "close dropped agent={s} reason=no_host", .{child.id});
                return;
            };
            const id = try app.alloc.dupe(u8, child.id);
            defer app.alloc.free(id);
            const closed = host.closeChild(id, .user) catch |err| switch (err) {
                // Its host keeps it listed, so its agent stays too.
                error.CloseNotSaved => {
                    debug_trace.logf("host", "close not saved agent={s}", .{id});
                    return;
                },
                else => return err,
            };
            if (closed == null) {
                debug_trace.logf("host", "close found no child agent={s}", .{id});
                return;
            }
            _ = try dropClosedSubagents(app);
        }

        /// Drops the agents of the subagents their hosts closed, by their
        /// parent's `close` or from the agent list, each with every subagent
        /// it started (`closeBranch`). Cheap when none is. Returns whether it
        /// dropped any.
        pub fn dropClosedSubagents(app: *App) !bool {
            // Dropping a branch swaps each agent's transcript in, and can put
            // another agent on screen, which a pending scrollback handoff does
            // not allow. The hosts keep the closed ones for a later pass.
            if (app.shell.sessionScrollbackHandoffPending()) {
                if (anyClosedWaiting(app)) debug_trace.eventf("host", "closed_drop_deferred", .{}, "reason=scrollback_handoff_pending", .{});
                return false;
            }
            var any_dropped = false;
            // One notice for every branch the hosts closed, said even when a later branch fails (RULES D9).
            var prompts: DroppedPrompts = .{};
            defer app_session_runtime.Runtime(App).noteDroppedPrompts(app, prompts);
            // Dropping a branch can free hosts, so each pass looks afresh.
            while (try takeAnyClosed(app)) |ids| {
                defer {
                    for (ids) |id| app.alloc.free(id);
                    app.alloc.free(ids);
                }
                for (ids) |id| if (findChild(app, id)) |child| {
                    try closeBranch(app, child, &prompts);
                    any_dropped = true;
                };
            }
            return any_dropped;
        }

        /// Whether some host closed a child since it was last asked.
        fn anyClosedWaiting(app: *App) bool {
            if (comptime !agents.hasAgentField(App, "session_persistence")) return false;
            if (firstOpen(app)) if (app.main_agent.session_persistence.subagent_host) |host| if (host.hasClosed()) return true;
            for (app.child_agents.items) |child| if (child.agent.session_persistence.subagent_host) |host| if (host.hasClosed()) return true;
            return false;
        }

        /// The children some host closed since it was last asked, or null.
        /// The caller owns them.
        fn takeAnyClosed(app: *App) !?[][]u8 {
            if (comptime !agents.hasAgentField(App, "session_persistence")) return null;
            if (firstOpen(app)) if (app.main_agent.session_persistence.subagent_host) |host| {
                const ids = try host.takeClosed(app.alloc);
                if (ids.len > 0) return ids;
            };
            for (app.child_agents.items) |child| if (child.agent.session_persistence.subagent_host) |host| {
                const ids = try host.takeClosed(app.alloc);
                if (ids.len > 0) return ids;
            };
            return null;
        }

        /// Whether subagent `entry` was started by `ancestor`, or by a
        /// subagent `ancestor` started.
        fn descendsFrom(app: *App, entry: *const ChildAgent, ancestor: *const ChildAgent) bool {
            var current = entry;
            while (current.agent.role == .subagent) {
                const owner = ownerOf(app, hostOf(app, current)) orelse return false;
                const hosted = hostedOf(app, owner) orelse return false;
                if (hosted == ancestor) return true;
                current = hosted;
            }
            return false;
        }

        fn inBranch(branch: []const *ChildAgent, value: ?*ChildAgent) bool {
            const wanted = value orelse return false;
            return std.mem.findScalar(*ChildAgent, branch, wanted) != null;
        }

        /// Drops subagent `child`, which its host closed, and every subagent
        /// it started, each before the agent that started it, as `/close`
        /// drops an instance's tree. When one of them is on screen, the agent
        /// on the row above `child` takes its place, as it does for a closed
        /// instance (`tests/tla/agents_menu/spec/AgentsMenu.tla`
        /// CloseShowsRowAbove); the agent that started `child` does when
        /// `child` is not listed.
        /// Adds the prompts the branch dropped before they started to `total`, for its caller's one notice, as
        /// soon as they are dropped, so a later failure does not lose them.
        fn closeBranch(app: *App, child: *ChildAgent, total: *DroppedPrompts) !void {
            var branch: std.ArrayList(*ChildAgent) = .empty;
            defer branch.deinit(app.alloc);
            try branch.append(app.alloc, child);
            for (app.child_agents.items) |entry| {
                if (entry != child and descendsFrom(app, entry, child)) try branch.append(app.alloc, entry);
            }
            const parent: ?*ChildAgent = if (ownerOf(app, hostOf(app, child))) |owner| hostedOf(app, owner) else null;
            if (inBranch(branch.items, app.agent_on_screen)) {
                const above = try rowAbove(app, child);
                try show(app, if (above) |row| row.agent else parent);
            }
            const menu = &app.instances.agents_menu;
            stopSet(app, branch.items, null);
            debug_trace.eventf("host", "subagent_closed", .{}, "agent={s} subagents={d}", .{ child.id, branch.items.len - 1 });
            total.add(dropSet(app, branch.items));
            // The list's highlight stays on its agent, not on whichever row
            // took the closed one's place, or moves to the agent on screen
            // when its agent closed.
            if (menuActive(app)) {
                var order: std.ArrayList(?*ChildAgent) = .empty;
                defer order.deinit(app.alloc);
                try switchList(app, &order);
                menu.window_start = @min(menu.window_start, menu.selected);
                app.shell.render_requests.request(.footer);
            }
        }

        /// Stops `set`, agents each listed after the agent that started
        /// them, as a close does: an armed close of one and their lent prompts
        /// go back, `first_host` and then their own hosts stop so no work the
        /// close ends owes a report into the set, and each turn ends
        /// cancelled. `dropSet` drops them after.
        fn stopSet(app: *App, set: []const *ChildAgent, first_host: ?*subagent_tool_host.Runtime) void {
            const menu = &app.instances.agents_menu;
            if (menu.close_armed) |armed| if (inBranch(set, armed.agent)) {
                menu.close_armed = null;
                debug_trace.eventf("host", "agents_menu_close_disarmed", .{}, "reason=closed", .{});
            };
            if (inBranch(set, app.approval_lender)) _ = returnApproval(app);
            if (inBranch(set, app.question_lender)) _ = returnQuestion(app);
            if (inBranch(set, app.wait_card_lender)) _ = returnWaitCard(app);
            for (set) |entry| letGoOfModelPickerFor(app, &entry.agent);
            if (comptime agents.hasAgentField(App, "session_persistence")) {
                if (first_host) |host| host.closeTree();
                for (set) |entry| if (entry.agent.session_persistence.subagent_host) |host| host.closeTree();
            }
            stopWorkersThenCommands(set, .cooperative);
            for (set) |entry| {
                if (entry.agent.worker_thread) |thread| {
                    const known = input_loop_guard.beginKnownWait(.close_agent_workers, &.{.thread_join});
                    defer known.end();
                    input_loop_guard.noteBlockingWork(.thread_join);
                    thread.join();
                }
                entry.agent.worker_thread = null;
                if (entry.agent.child_run) |*run| {
                    finishRun(run, .cancelled);
                    // A turn the user started ends with the close, owing nothing.
                    if (hostOf(app, entry)) |host| endUserWork(app.alloc, host, run, &entry.agent.worker, .cancelled, "");
                }
            }
        }

        /// A picker opened for `agent`, a view's or its worker's, must not
        /// keep pointing at it once its close frees it: it lets go and gives
        /// back the draft it set aside (`tests/tla/subagent/ViewWaits.tla`
        /// ActionReachesOwner).
        fn letGoOfModelPickerFor(app: *App, agent: *AppAgent) void {
            // The sign-in stays open for the next sign-in waiter; it is no
            // longer this agent's.
            if (comptime @hasField(App, "sign_in_target")) {
                if (app.sign_in_target == agent) app.sign_in_target = null;
            }
            if (comptime !@hasField(App, "model_choice_target")) return;
            if (app.model_choice_target != agent) return;
            app.model_choice_target = null;
            if (comptime @hasField(App, "input_runtime")) _ = app_commands.Handlers(App).giveBackModelPickerDraftOf(app, .agent_choice);
        }

        /// Drops every agent in `set`, stopped by `stopSet`, each after the subagents it started, and returns the
        /// prompts they dropped before they started.
        fn dropSet(app: *App, set: []const *ChildAgent) DroppedPrompts {
            var dropped: DroppedPrompts = .{};
            var index = set.len;
            while (index > 0) {
                index -= 1;
                dropped.add(dropHosted(app, set[index]));
            }
            return dropped;
        }

        /// The reasoning effort `model` runs at for `agent`, as the status
        /// line shows it: the level fitted to the saved effort when the model
        /// does not list it (`model_capabilities.effectiveEffort`), and empty
        /// for the provider's default. Borrows `agent`.
        fn effortLabel(app: *App, agent: *const AppAgent, model: []const u8) []const u8 {
            if (agent.effort.isDefault()) return "";
            const capabilities = model_capabilities.resolveForApp(App, app, model);
            return model_capabilities.effectiveEffortLabel(capabilities, &agent.effort);
        }

        /// Applies every agent's finished title generation, shown or not, so
        /// the agent list names a hidden agent by its title as soon as it
        /// has one. Returns whether a title changed.
        pub fn pollSessionTitles(app: *App) !bool {
            const SessionRuntime = app_session_runtime.Runtime(App);
            var changed = false;
            if (firstOpen(app)) changed = try SessionRuntime.pollSessionTitleGeneration(app, &app.main_agent);
            for (app.child_agents.items) |child| {
                if (try SessionRuntime.pollSessionTitleGeneration(app, &child.agent)) changed = true;
            }
            return changed;
        }

        /// Whether the first instance, kept in `main_agent`, still runs.
        pub fn firstOpen(app: anytype) bool {
            if (comptime !@hasField(App, "instances")) return true;
            return app.instances.first_open;
        }

        /// Cancels and advances the warming epoch on the first instance (when
        /// open) and every child agent (subagents and launched instances)
        /// without freeing any warmer (`RULES.md` A4, RULES H3).
        pub fn cancelAllCacheWarmers(app: *App, why: []const u8) void {
            if (comptime !agents.hasAgentField(App, "session")) return;
            if (comptime @hasField(App, "main_agent") and @hasDecl(@FieldType(@FieldType(App, "main_agent"), "session"), "invalidateCacheWarming")) {
                if (firstOpen(app)) app.main_agent.session.invalidateCacheWarming(why, true);
            }
            if (comptime @hasField(App, "child_agents")) {
                for (app.child_agents.items) |child| {
                    if (comptime @hasDecl(@FieldType(@TypeOf(child.agent), "session"), "invalidateCacheWarming")) {
                        child.agent.session.invalidateCacheWarming(why, true);
                    }
                }
            }
        }

        /// The first instance still open: `main_agent` until it closes, then
        /// the earliest launched one still running. Everything that
        /// means "the first instance" asks here. Null only once every
        /// instance has closed, while the host ends.
        pub fn firstInstance(app: anytype) ?*AppAgent {
            if (firstOpen(app)) return &app.main_agent;
            for (app.child_agents.items) |child| if (child.agent.role == .instance) return &child.agent;
            return null;
        }

        /// How many instances are open, the first one included.
        pub fn openInstanceCount(app: *App) usize {
            var count: usize = if (firstOpen(app)) 1 else 0;
            for (app.child_agents.items) |child| {
                if (child.agent.role == .instance) count += 1;
            }
            return count;
        }

        /// Instance `agent`'s place in launch order: 0 for the first.
        fn instanceOrdinal(app: *App, agent: *const AppAgent) usize {
            var ordinal: usize = 0;
            for (app.child_agents.items) |child| {
                if (child.agent.role != .instance) continue;
                ordinal += 1;
                if (&child.agent == agent) return ordinal;
            }
            return 0;
        }

        /// The footer's agent indicator, on its right: the agent on screen
        /// and the key that opens the agent list, such as "fx 2/3 ↓", or
        /// "fx 2/3 · ctrl+x" while the composer holds a draft. A subagent
        /// shows its own label. A single instance shows "main" when the
        /// picker offers subagents or monitors. Valid until the next call.
        pub fn footerIndicator(app: *App) []const u8 {
            const held_prefix = " · ";
            var held_buf: [40]u8 = undefined;
            const held_suffix = formatHeldPeerSuffix(instanceDeferredHeldPeerCount(app, app.agent_on_screen), &held_buf);
            if (openAgentCount(app) <= 1 and !hasActiveMonitors(app)) {
                var handle_buf: [max_instance_label_bytes]u8 = undefined;
                if (instanceHandle(app, app.agent_on_screen, &handle_buf)) |handle| {
                    const suffix = if (instancePeerMuted(app, app.agent_on_screen)) " · muted" else "";
                    return fmt_rt.bufPrint(&app.instances.label_buf, "@{s}{s}{s}", .{ handle, suffix, held_suffix }) catch "";
                }
                if (held_suffix.len > held_prefix.len) {
                    return fmt_rt.bufPrint(&app.instances.label_buf, "{s}", .{held_suffix[held_prefix.len..]}) catch "";
                }
                return "";
            }
            var name_buf: [max_instance_label_bytes]u8 = undefined;
            const name = footerName(app, &name_buf);
            const key = switchKey(app);
            const separator = if (composerIdle(app)) " " else " · ";
            return std.mem.print(&app.instances.label_buf, "{s}{s}{s}{s}", .{ name, held_suffix, separator, key }) catch key;
        }

        fn formatHeldPeerSuffix(count: usize, buf: *[40]u8) []const u8 {
            if (count == 0) return "";
            if (count == 1) return " · 1 held peer message";
            return fmt_rt.bufPrint(buf, " · {d} held peer messages", .{count}) catch "";
        }

        fn instanceDeferredHeldPeerCount(app: *App, child: ?*ChildAgent) usize {
            if (comptime !@hasDecl(App, "deferredHeldPeerCount")) return 0;
            if (child) |value| if (value.agent.role == .subagent) return 0;
            return app.deferredHeldPeerCount(targetAgent(app, child));
        }

        /// The agent on screen as the indicator names it: a subagent's own
        /// label, else the instance's place among the instances while
        /// there are several, else "main". May use `buf`.
        fn footerName(app: *App, buf: []u8) []const u8 {
            if (app.agent_on_screen) |child| if (child.agent.role == .subagent) return child.footerLabel();
            const total = openInstanceCount(app);
            var handle_buf: [intercom.max_handle_bytes]u8 = undefined;
            if (instanceHandle(app, app.agent_on_screen, &handle_buf)) |handle| {
                const suffix = if (instancePeerMuted(app, app.agent_on_screen)) " · muted" else "";
                if (total <= 1) return fmt_rt.bufPrint(buf, "{s}{s}", .{ handle, suffix }) catch "fx";
                const position = instanceNumber(app, app.agent_on_screen) orelse 1;
                return fmt_rt.bufPrint(buf, "{s} {d}/{d}{s}", .{ handle, position, total, suffix }) catch "fx";
            }
            if (total <= 1) return "main";
            const position = instanceNumber(app, app.agent_on_screen) orelse 1;
            return std.mem.print(buf, "fx {d}/{d}", .{ position, total }) catch "fx";
        }

        fn instancePeerMuted(app: *App, child: ?*ChildAgent) bool {
            if (comptime !@hasDecl(App, "isIntercomPeerMuted")) return false;
            if (child) |value| if (value.agent.role == .subagent) return false;
            return app.isIntercomPeerMuted(targetAgent(app, child));
        }

        /// The instance whose tree subagent `child` is in: the one that
        /// started it, or started the subagent that did.
        fn rootInstance(app: *App, child: *const ChildAgent) *AppAgent {
            var current = child;
            while (true) {
                const owner = ownerOf(app, hostOf(app, current)) orelse return &app.main_agent;
                if (owner == &app.main_agent) return owner;
                const hosted = hostedOf(app, owner) orelse return &app.main_agent;
                if (hosted.agent.role == .instance) return owner;
                current = hosted;
            }
        }

        /// The subagent that started subagent `child`; null when an instance
        /// did.
        fn parentSubagent(app: *App, child: *const ChildAgent) ?*ChildAgent {
            const owner = ownerOf(app, hostOf(app, child)) orelse return null;
            const hosted = hostedOf(app, owner) orelse return null;
            return if (hosted.agent.role == .subagent) hosted else null;
        }

        /// The agent whose own subagent host is `host`.
        fn ownerOf(app: *App, host: ?*subagent_tool_host.Runtime) ?*AppAgent {
            const wanted = host orelse return null;
            if (firstOpen(app) and app_session_runtime.Runtime(App).ownSubagentHost(&app.main_agent) == wanted) return &app.main_agent;
            for (app.child_agents.items) |child| {
                if (app_session_runtime.Runtime(App).ownSubagentHost(&child.agent) == wanted) return &child.agent;
            }
            return null;
        }

        /// The person answered a subagent's request on its own screen, so the
        /// registry binding goes with it. An agent that is not a hosted child
        /// does nothing.
        pub fn withdrawAnsweredApproval(app: *App, agent: *AppAgent, request_id: u64) void {
            const child = hostedOf(app, agent) orelse return;
            const host = hostOf(app, child) orelse return;
            _ = host.withdrawAnsweredApproval(child.id, request_id);
        }

        fn hostedOf(app: *App, agent: *const AppAgent) ?*ChildAgent {
            for (app.child_agents.items) |child| if (&child.agent == agent) return child;
            return null;
        }

        /// Whether `child`'s waiting approval came from a run main started. Main
        /// answers those, so no instance's screen lends one and the footer and
        /// the agent list never say the child needs the person
        /// (`tests/tla/subagent/TuiParentApproval.tla` NoPersonPromptForParentRouted).
        fn parentRoutedApproval(app: *App, child: *ChildAgent) bool {
            const run = if (child.agent.child_run) |*value| value else return false;
            // A command's `fx mcp call` asks the person on the subagent's
            // own worker, turn or not, and never main. Its prompt may be lent.
            if (subagentApproval(app, child).any_time) return false;
            return run.turn != null and run.startedByParent();
        }

        /// Whether `agent`'s approval waits on the person as it opens: an
        /// instance's always does, and a subagent's unless its parent is to
        /// answer it (`parentRoutedApproval`); `announceUnansweredApprovals`
        /// covers a parent that does not.
        pub fn approvalWaitsOnPerson(app: *App, agent: *const agents.Agent) bool {
            const child = hostedOf(app, agent) orelse return true;
            return !parentRoutedApproval(app, child);
        }

        /// Sends the attention signal, once, for each subagent approval its
        /// parent was to answer but no longer can: the parent was told of it
        /// and has not answered it, and has no turn going or waiting, no
        /// event left to apply, and no delivery on its way, so only the
        /// person can answer it now. Main loop only.
        pub fn announceUnansweredApprovals(app: *App) void {
            for (app.child_agents.items) |child| {
                const prompt = &child.agent.approval_prompt;
                if (!prompt.isActive() or prompt.rule_management != null or prompt.isPeerMessage()) continue;
                // Each approval has its own stamp, so one that opens right
                // after another closed is announced too.
                if (child.announced_approval == child.approval_asked) continue;
                if (!parentRoutedApproval(app, child)) continue;
                // The registry, since the prompt stays until the child's next
                // sync. The note is posted before the request counts as noted,
                // so once it does, `parentMayAnswer` sees its delivery; still
                // noted after, the parent did not answer it meanwhile.
                if (!approvalWaitsNoted(app, child)) continue;
                if (parentMayAnswer(app, child)) continue;
                if (!approvalWaitsNoted(app, child)) continue;
                child.announced_approval = child.approval_asked;
                if (comptime @hasDecl(App, "dispatchAttentionRequired")) {
                    app.dispatchAttentionRequired(&child.agent, child.agent.worker.activeTurnId(), .permission);
                }
            }
        }

        fn approvalWaitsNoted(app: *App, child: *ChildAgent) bool {
            const host = hostOf(app, child) orelse return false;
            const request = child.agent.approval_prompt.request orelse return false;
            return host.approvalWaitsNoted(child.id, request.id);
        }

        fn parentMayAnswer(app: *App, child: *ChildAgent) bool {
            const host = hostOf(app, child);
            const parent = ownerOf(app, host) orelse return false;
            return turnInFlight(parent) or parent.worker.hasPendingEvents() or deliveriesPending(app, host);
        }

        /// A subagent's approval or question is lent to an instance's screen
        /// only when that instance's tree holds it: an instance's are its
        /// own, and a subagent of another instance belongs to that one.
        fn lendsTo(app: *App, child: *const ChildAgent, borrower: *const AppAgent) bool {
            return child.agent.role == .subagent and rootInstance(app, child) == borrower;
        }

        /// Puts `target`, or main when null, on screen, then clears the
        /// terminal and redraws the arriving agent's conversation from the top.
        /// Neither agent's work stops.
        pub fn show(app: *App, target: ?*ChildAgent) !void {
            return showWith(app, target, .close);
        }

        /// Shows `target`, the instance a `/fork` opened while its source's
        /// turn waits for a sign-in, and keeps that sign-in open: it is the
        /// profile's, the person goes on with it on the fork's screen, and its
        /// completion continues the turn in its own session
        /// (`forkAtSelection` in `app_session_runtime.zig`).
        pub fn showKeepingSignIn(app: *App, target: *ChildAgent) !void {
            return showWith(app, target, .keep);
        }

        fn showWith(app: *App, target: ?*ChildAgent, sign_in: enum { close, keep }) !void {
            const from = app.agent_on_screen;
            if (from == target) return;
            // A hidden instance is never polled, so its picker closes and its
            // open is dropped before it leaves the screen, or that open would
            // hold theme updates for good (`tests/tla/session_picker/SessionOpen.tla`
            // SwitchAway, OpenFromCard, ThemeNotWedged). Help, `/effort`, and
            // `/usage` close too, with no key, so each gives its draft back to
            // the agent leaving and never shows over the next one's (RULES D9),
            // and so do `/status`, `/permissions`, `/statusline`, and
            // `/workspace`, which showed the screen that leaves.
            if (comptime @hasField(App, "terminal")) {
                // Safe to ignore: `leaveAlternateScreen` keeps `alternate_screen_owner` set on error for render drift recovery, and `attach` clears shell state below (RULES S6).
                _ = app_lifecycle.closeFullTranscriptIfActive(app.alloc, &app.terminal, &app.shell, &app.metrics) catch {};
            }
            if (comptime @hasDecl(App, "closeFooterMenusForSwitch")) app.closeFooterMenusForSwitch(if (from) |child| &child.agent else &app.main_agent);
            // The sign-in picker and its key field take every key on screen,
            // so they close before another agent's draft shows.
            if (comptime @hasDecl(App, "closeAuthForScreenChange")) {
                if (sign_in == .close) app.closeAuthForScreenChange();
            }
            // A `/model <name>` waiting for the catalog was for the agent
            // leaving; its notice goes on that agent's screen, still shown.
            // Only here: shutdown's own `attach` drops nothing.
            if (comptime @hasDecl(App, "dropHeldModelQueryForScreenChange")) app.dropHeldModelQueryForScreenChange();
            // So is a provider switch still preparing (RULES H3).
            if (comptime @hasDecl(App, "dropProviderPreparationForScreenChange")) app.dropProviderPreparationForScreenChange(if (from) |child| &child.agent else &app.main_agent);
            attach(app, target);
            if (target) |child| {
                // Attach the child's own saved session before rebuilding its
                // view so `rebuildChildView` sees `v2 != null`, as `startInContext` does.
                if (!child.session_attached) attachSession(app, agents.screenAgentOf(app), child) catch |err| {
                    debug_trace.logf("host", "session not opened on show agent={s} err={t}", .{ child.id, err });
                };
                if (!child.view_built) buildSavedView(app, agents.screenAgentOf(app), child);
            }
            debug_trace.eventf("host", "agent_switched", .{}, "agent={s} from={s}", .{ nameOf(target), nameOf(from) });
            // The tab names the agent on screen, as a second fx's would.
            app_session_runtime.Runtime(App).syncTerminalTitle(app, agents.screenAgentOf(app));
            try app.shell.requestTerminalReset(&app.metrics);
            app.shell.render_requests.request(.footer);
            debug_trace.eventf("host", "screen_reprinted", .{}, "agent={s} entries={d}", .{
                nameOf(target),
                app.shell.notebook.entries.items.len,
            });
        }

        /// Builds the view of a subagent shown before it has run in this
        /// process from its saved conversation. Runs with it on screen.
        /// The first view of the subagent in context, as a second fx would
        /// open it: its saved conversation, as on resume, or fx's welcome when
        /// it has none yet, as on a fresh start.
        fn buildView(app: *App, agent: *AppAgent, history: []const types.HistoryTurn) !void {
            if (history.len > 0) return app_session_runtime.Runtime(App).rebuildChildView(app, agent, history);
            const welcome = try ui_render.welcomeMessage(app.alloc);
            defer app.alloc.free(welcome);
            try app.writeTranscriptClassified(welcome, true, .welcome);
        }

        fn buildSavedView(app: *App, agent: *AppAgent, child: *ChildAgent) void {
            child.view_built = true;
            // An instance holds its own conversation, as the first one does,
            // so its first view comes from it. Only a subagent's is read from
            // the host that started it.
            if (child.agent.role == .instance) {
                const instance_history = child.agent.session.agent.history.items;
                buildView(app, agent, instance_history) catch |err| {
                    debug_trace.logf("host", "instance view failed agent={s} err={t}", .{ child.id, err });
                };
                // A fresh instance says after its welcome that its sessions are not saved, once: its view is built once.
                if (instance_history.len == 0) app_session_runtime.Runtime(App).writeSessionsUnsavedNotice(app, &child.agent) catch |err| {
                    debug_trace.logf("host", "instance unsaved notice failed agent={s} err={t}", .{ child.id, err });
                };
                return;
            }
            const host = hostOf(app, child) orelse return;
            const history = host.childHistory(app.alloc, child.id) catch |err| {
                debug_trace.logf("host", "saved view unavailable agent={s} err={t}", .{ child.id, err });
                return;
            };
            defer types.freeHistoryTurnSlice(app.alloc, history);
            buildView(app, agent, history) catch |err| {
                debug_trace.logf("host", "saved view failed agent={s} err={t}", .{ child.id, err });
                return;
            };
            debug_trace.eventf("host", "agent_view_rebuilt", .{}, "agent={s} turns={d}", .{ child.id, history.len });
        }

        /// Moves the composer's draft and the screen's transcript and paced
        /// text back to the agent leaving, takes the arriving agent's out of
        /// its slot, and makes it the loop's agent in context. Paints nothing.
        fn attach(app: *App, target: ?*ChildAgent) void {
            // A question, approval or wait card lent to a view goes back
            // first, to show on its own subagent's screen.
            _ = returnQuestion(app);
            _ = returnApproval(app);
            _ = returnWaitCard(app);
            const leaving = screenOf(app, app.agent_on_screen);
            const arriving = screenOf(app, target);
            if (leaving == arriving) return;
            forgetShownApproval(app);
            // A choice started on the agent that leaves, such as a key save that
            // would switch its provider, must not act on the one that comes.
            if (comptime @hasField(App, "provider_selection")) app.provider_selection.noteChoice();
            // Now, before another agent's check can choose another credential: a check that holds only on screen
            // goes with the switch, not with a later hidden tick (RULES S3).
            input_submit_runtime.SubmitRuntime(App).noteLeftScreen(app, agents.screenAgentOf(app));
            // The open list's search box lends the composer: each agent keeps
            // its own draft, and the arriving one's is set aside in turn. The
            // search typed in the box, with its cursor and selection, goes on
            // with the list, which shows each agent it highlights by switching
            // to it.
            const searching = menuActive(app);
            var search: composer_stash.State = if (searching) composer_stash.State.capture(app.input_runtime.composerStashView()) else undefined;
            if (searching) putDraftBack(app);
            leaving.draft = composer_stash.State.capture(app.input_runtime.composerStashView());
            app.shell.discardFullTranscriptForScreenChange();
            app.shell.swapSlot(&leaving.transcript);
            std.mem.swap(AssistantPacer, &app.pacer, &leaving.pacer);
            std.mem.swap(bool, &app.fast_mode, &leaving.fast_mode);
            app.shell.swapSlot(&arriving.transcript);
            std.mem.swap(AssistantPacer, &app.pacer, &arriving.pacer);
            std.mem.swap(bool, &app.fast_mode, &arriving.fast_mode);
            arriving.draft.restore(app.alloc, app.input_runtime.composerStashView());
            if (searching) {
                setDraftAside(app);
                search.restore(app.alloc, app.input_runtime.composerStashView());
            }
            app.agent_on_screen = target;
            app.screen_owner = if (target) |child| &child.agent else null;
            // A `$` list is open for the draft that left, so it follows the
            // one that came (`tui-host-switch.test.ts` S1c).
            if (comptime @hasDecl(App, "syncSkillListToDraft")) app.syncSkillListToDraft();
        }

        /// Whether a turn of `child`'s is going, its paced output included. A
        /// turn reads the run installed on the agent until its last event is
        /// applied, so nothing replaces that run before then.
        fn turnGoing(app: *App, child: *ChildAgent) bool {
            return child.workGoing() or pacerOf(app, &child.agent, &child.screen).hasPending();
        }

        /// Why a run handed to `child` waits for a later pass, or null when
        /// it can start now.
        fn runHoldReason(app: *App, child: *ChildAgent) ?[]const u8 {
            if (turnGoing(app, child)) return "turn_going";
            if (app.shell.sessionScrollbackHandoffPending()) return "scrollback_handoff_pending";
            return null;
        }

        /// The pacer that holds the assistant text of `agent`, whose own slot
        /// is `own`: the app's while `agent` is the screen agent, the visited
        /// agent's slot while a visit puts that slot on the screen and
        /// `agent` is on screen (`visitScreen`), and `own`'s otherwise.
        fn pacerOf(app: *App, agent: *AppAgent, own: *ScreenSlot) *AssistantPacer {
            const screen = agents.screenAgentOf(app);
            if (agent == screen) return &app.pacer;
            const on_screen: *AppAgent = if (app.agent_on_screen) |child| &child.agent else &app.main_agent;
            if (agent == on_screen) return &screenOf(app, hostedOf(app, screen)).pacer;
            return &own.pacer;
        }

        /// The app's subagents in the order they started, for `/trace` and a
        /// crash report. Main loop only. `alloc` owns each row's `status`.
        /// Neither waits on a subagent's worker.
        pub fn traceRows(app: *App, alloc: Allocator, out: *std.ArrayList(TraceRow)) !void {
            for (app.child_agents.items) |child| {
                const agent = &child.agent;
                if (agent.role != .subagent) continue;
                const model = provider_runtime.modelOf(app, agent);
                try out.append(alloc, .{
                    .id = child.id,
                    .name = child.name,
                    .profile = if (child.profile.len > 0) child.profile else profiles.main_name,
                    .title = agent.session_title.items,
                    .state = try traceState(app, child, alloc),
                    .model = model,
                    .effort = effortLabel(app, agent, model),
                    .status = try statusText(app, child, alloc),
                    .host = child.parent_host,
                    .chat = agents.traceChatOf(agent, &app.main_agent),
                });
            }
        }

        /// What `child`'s trace row says it is doing. It reads the worker in
        /// one try of the worker lock, and says `unavailable` while another
        /// thread holds it, so a trace never waits on a worker (`RULES.md`
        /// H3, RULES D10).
        fn traceState(app: *App, child: *ChildAgent, alloc: Allocator) ![]const u8 {
            const worker = (try child.agent.worker.trySnapshotState(alloc)) orelse return "unavailable";
            defer worker.deinit(alloc);
            return @tagName(stateRead(app, child, .{ .snapshot = &worker }));
        }

        /// A copy of the label on agent `target`'s status row, or empty.
        fn statusText(app: *App, target: ?*ChildAgent, alloc: Allocator) ![]const u8 {
            const state: *const worker_status.State = if (target == app.agent_on_screen) blk: {
                if (comptime !@hasDecl(@TypeOf(app.shell), "worker_status_state")) return "";
                break :blk app.shell.worker_status_state();
            } else &screenOf(app, target).transcript.notebook.worker_status;
            const projection = state.projection() orelse return "";
            return switch (projection) {
                .turn_thinking => |row| try alloc.dupe(u8, row.label),
                .none, .tool_slot => "",
            };
        }

        /// The draft `agent` keeps while another agent is on screen, or null
        /// for the agent on screen, whose draft is the live composer, and
        /// for a closed first instance, which keeps its address but no draft.
        pub fn hiddenDraftOf(app: *App, agent: *agents.Agent) ?*composer_stash.State {
            // `agent_on_screen`, not `screenAgentOf`: a visit puts a hidden
            // agent's transcript on the screen while it is handled.
            const on_screen: *agents.Agent = if (app.agent_on_screen) |child| &child.agent else &app.main_agent;
            if (agent == on_screen) return null;
            if (agent == &app.main_agent) return if (firstOpen(app)) &app.main_screen.draft else null;
            for (app.child_agents.items) |child| {
                if (&child.agent == agent) return &child.screen.draft;
            }
            return null;
        }

        /// Where `main_agent`'s own draft is now (`mainDraft`).
        const MainDraft = union(enum) {
            /// The composer, or a draft an input menu set aside in it.
            composer,
            /// The draft the agent list set aside when it opened on main.
            agent_list: *const composer_stash.State,
            /// Main's screen slot, while another agent is on screen.
            hidden_screen: *const composer_stash.State,
            /// The first instance closed, so main keeps no draft.
            closed,
        };

        /// Where `main_agent`'s own draft is now. The agent list's search
        /// box and another agent's screen use the composer meanwhile, and
        /// neither one's text is main's draft.
        pub fn mainDraft(app: *const App) MainDraft {
            if (comptime !@hasField(App, "instances") or !@hasField(App, "main_screen")) return .composer;
            if (!firstOpen(app)) return .closed;
            if (app.agent_on_screen != null) return .{ .hidden_screen = &app.main_screen.draft };
            if (app.instances.agents_menu.draft) |*draft| return .{ .agent_list = draft };
            return .composer;
        }

        fn screenOf(app: *App, child: ?*ChildAgent) *ScreenSlot {
            return if (child) |value| &value.screen else &app.main_screen;
        }

        /// A working subagent's state with the time its turn has run, such as
        /// "working 12m3s", written into `buf`. It reads the clock the
        /// subagent's own status row shows, which holds while the turn waits
        /// on the user. Null for any other row, and for a turn not timed yet.
        fn rowActivityState(subagent: ?*ChildAgent, state: InstanceState, now_ms: i64, buf: *[activity_bytes]u8) ?[]const u8 {
            if (state != .working) return null;
            const child = subagent orelse return null;
            const seconds = activity_status.turnSeconds(child.agent.stream, now_ms) orelse return null;
            var writer = std.Io.Writer.fixed(buf);
            writer.print("{s} ", .{state.label()}) catch return null;
            activity_status.writeElapsed(&writer, seconds) catch return null;
            return writer.buffered();
        }

        /// Whether the turn `child`'s worker has finished is still being
        /// applied: its events wait for the loop, or its pacer holds the
        /// finish while the reply is shown. Its reply reaches the history
        /// only after that.
        fn resultPending(app: *App, child: *ChildAgent) bool {
            return child.hasUnapplied(pacerOf(app, &child.agent, &child.screen), .live);
        }

        /// What agent `target`, null for the first instance, waits for or
        /// does. A subagent whose approval or question its instance's screen
        /// shows for it still waits on it. A subagent whose turn has ended
        /// but is not applied yet is still working: the list places it by the
        /// newest reply in its history, so its state and its place change
        /// together, as `tests/tla/agents_menu/spec/RowOrder.tla`
        /// PlaceChangesWithLabel requires. A subagent that is not busy
        /// says how its last turn ended: failed or stopped, else idle, and
        /// an instance stays idle (`LastEnd`).
        fn stateOf(app: *App, target: ?*ChildAgent) InstanceState {
            return stateRead(app, target, .live);
        }

        /// `stateOf`, reading the agent's worker as `worker` says.
        fn stateRead(app: *App, target: ?*ChildAgent, worker: WorkerRead) InstanceState {
            if (target) |child| {
                if (app.approval_lender == child) return .needs_approval;
                if (app.question_lender == child) return .has_question;
                // The view shows this wait in its card, so the row says it
                // waits and does not ask the person again
                // (`tests/tla/subagent/ViewWaits.tla` FooterQuietForShown).
                if (viewShows(app, child)) return .waiting;
                // A request main answers is main's work, not a wait for the
                // person, so the list says working, not "needs approval".
                if (parentRoutedApproval(app, child) and child.agent.approval_prompt.isActive()) return .working;
            }
            const last_end: LastEnd = if (target) |child| (if (child.agent.role == .subagent) child.last_end else .done) else .done;
            const state = instanceStateWithMonitors(targetAgent(app, target), requestWaitsForUser(app, target), last_end, worker, monitorsEnabled(app));
            const child = target orelse return state;
            if (child.agent.role != .subagent) return state;
            return switch (state) {
                .idle, .finished, .failed, .stopped => if (child.hasUnapplied(pacerOf(app, &child.agent, &child.screen), worker)) .working else state,
                .working, .monitoring, .waiting, .needs_approval, .has_question, .needs_you => state,
            };
        }

        /// Whether agent `target`'s status row, null for the first instance,
        /// shows a request that waits for the user: the screen's row for the
        /// agent on it, the one kept with its transcript for a hidden one.
        fn requestWaitsForUser(app: *App, target: ?*ChildAgent) bool {
            const agent = targetAgent(app, target);
            // A request whose model pick a hook check holds is being answered, not waiting for the person, until the
            // hooks decide: so no card is lent for it, the footer and the list do not ask for it, and the keys stay
            // with the composer and the check (`tests/tla/subagent/ViewWaits.tla` CardYieldsToHeldPick).
            if (comptime @hasField(App, "hook_gate")) {
                if (app.hook_gate.holdsPickFor(@intFromPtr(agent))) return false;
            }
            // The status row keeps the old wait until the worker's next status
            // drains; once the person answered it, no stale card is lent back.
            if (comptime agents.hasAgentField(App, "worker")) {
                if (comptime @hasDecl(@TypeOf(agent.worker), "recoveryAnswerUnread")) {
                    if (agent.worker.recoveryAnswerUnread()) return false;
                }
            }
            if (target == app.agent_on_screen) {
                if (comptime !@hasDecl(@TypeOf(app.shell), "worker_status_state")) return false;
                return app.shell.worker_status_state().waitsForUser();
            }
            return screenOf(app, target).transcript.notebook.worker_status.waitsForUser();
        }

        /// Whether `agent`'s request waits for the person right now, which is
        /// when a view's picker choice continues it (`tests/tla/subagent/
        /// ViewWaits.tla` ActionReachesOwner). Only a subagent's: a resend
        /// takes the model a view chose only for a subagent's request
        /// (`orchestrator.applyContinuedSelection`). An instance's wait is
        /// its own, as the first instance's is, so a pick for it is its next
        /// turn's model and never sends the waiting request again.
        pub fn agentRequestWaitsForUser(app: *App, agent: *AppAgent) bool {
            const child = hostedOf(app, agent) orelse return false;
            if (child.agent.role != .subagent) return false;
            return requestWaitsForUser(app, child);
        }

        fn nameOf(child: ?*ChildAgent) []const u8 {
            return if (child) |value| value.id else "main";
        }

        /// Drops the prompts each child agent, instance or subagent, waited to send, which no worker had, and
        /// returns how many, for the exit line that says they were not sent (RULES D9). Runs before
        /// `shutdownChildren`, whose teardown then finds none.
        pub fn discardChildSubmissions(app: *App) usize {
            var dropped: usize = 0;
            for (app.child_agents.items) |child| {
                dropped += input_submit_runtime.SubmitRuntime(App).discardSubmissions(app, &child.agent, "shutdown");
            }
            return dropped;
        }

        /// The person decided to exit: `/quit` or `/exit`, a second Ctrl+C, Ctrl+D, or `/close` of the last
        /// instance. Asks for the resume line on `agent`'s session, closes every agent's queue, so no turn takes a
        /// queued prompt before the exit counts them (`closeQueuesForExit`), and ends the loop.
        pub fn decideExit(app: *App, agent: *AppAgent) void {
            app_session_runtime.Runtime(App).requestResumeHandoff(agent);
            if (comptime agents.hasAgentField(App, "worker")) {
                if (comptime @hasDecl(@TypeOf(app.main_agent.worker), "closeQueueForExitDecision")) {
                    app.main_agent.worker.closeQueueForExitDecision();
                    if (comptime @hasField(App, "child_agents")) {
                        for (app.child_agents.items) |child| child.agent.worker.closeQueueForExitDecision();
                    }
                }
            }
            app.should_exit = true;
        }

        /// Closes every open agent's queue for the exit and counts the prompts the person typed that it held, in
        /// one step for each (`WorkerRuntime.closeQueueForExit`), by what becomes of them: a subagent's leave with
        /// it, and an instance's that its session log does not keep cannot come back. An instance's that the log
        /// keeps come back when its session is reopened, so the exit does not count them. Runs as the exit begins,
        /// with `discardChildSubmissions`, so a cut says them too (RULES D9).
        pub fn closeQueuesForExit(app: *App) app_lifecycle.ExitPrompts {
            var prompts: app_lifecycle.ExitPrompts = .{};
            if (firstOpen(app)) {
                const pending = app.main_agent.worker.closeQueueForExit();
                prompts.unsaved += pending.unrecorded;
                prompts.unconfirmed += pending.unconfirmed.unrecorded;
            }
            for (app.child_agents.items) |child| {
                const pending = child.agent.worker.closeQueueForExit();
                switch (child.agent.role) {
                    .subagent => {
                        prompts.subagent += pending.total();
                        prompts.subagent_unconfirmed += pending.unconfirmed.total();
                    },
                    .instance => {
                        prompts.unsaved += pending.unrecorded;
                        prompts.unconfirmed += pending.unconfirmed.unrecorded;
                    },
                }
            }
            return prompts;
        }

        /// Stops every child agent and closes its session, each in its own
        /// context: its worker stops and is joined, its last finished turns are
        /// saved, its session closes, and its state is freed. Runs before main's
        /// persistence closes, because a child borrows main's session store.
        /// The list is in start order, so walking it backwards closes each
        /// subagent's own subagents before it.
        pub fn shutdownChildren(app: *App) void {
            noteQuitting(app);
            releaseScreenForShutdown(app);
            attach(app, null);
            closeHandoffs(app);
            // A slot thread still reads its child's worker while it detaches,
            // so each worker is told to stop and each slot lets go before any
            // agent is freed, as `dropHosted` does for one. One whose slot
            // never lets go is closed but kept.
            stopWorkersThenCommands(app.child_agents.items, .cooperative);
            for (app.child_agents.items) |child| _ = child.bound.waitReleased(releaseTimeoutMs());
            var index = app.child_agents.items.len;
            while (index > 0) {
                index -= 1;
                const child = app.child_agents.items[index];
                const kept = child.bound.held();
                visit(app, child, {}, closeInContext) catch |err| app_session_runtime.Runtime(App).recordShutdownFailure(firstInstance(app) orelse &app.main_agent, err);
                if (kept) noteKept(child, "shutdown");
            }
            while (app.child_agents.items.len > 0) {
                app.permission_state.authority_mutex.lockUncancelable(io_mod.getIo());
                const child = app.child_agents.pop().?;
                app.permission_state.authority_mutex.unlock(io_mod.getIo());
                app_session_runtime.traceAuthority("child_unpublish");
                if (!child.bound.held()) destroyChild(app, child);
            }
        }

        /// Gives up a scrollback handoff that still has rows to write, as
        /// shutdown swaps each agent's transcript in to close it. A closed
        /// terminal fails the handoff's write and then ends the loop, so the
        /// handoff can still be pending here. Nothing is drawn after this.
        fn releaseScreenForShutdown(app: *App) void {
            app.shell.cancelSessionScrollbackHandoff("shutdown");
        }

        /// Logs `child`, kept allocated because a slot thread still holds its
        /// worker after `release_timeout_ms`: its finished turns are saved and
        /// its session is closed, but its agent and worker are not freed.
        fn noteKept(child: *const ChildAgent, at: []const u8) void {
            debug_trace.logf(
                "host",
                "child_release_timeout child={s} at={s} kept=agent,worker reason=slot_thread_holds_worker finished_prompts=settled session=closed",
                .{ child.id, at },
            );
        }

        /// Stops every child agent's worker and ends each run in flight. Runs
        /// before main's worker is joined, because main's worker can be
        /// waiting on a subagent call, which waits for its run to end. Each
        /// worker is joined before its run ends, so no worker still uses the
        /// run's turn context once the slot thread frees it.
        /// How each child's commands stop: as a cooperative host ends, or at
        /// the process's exit.
        const ChildStop = enum { cooperative, force };

        pub fn stopChildren(app: *App, comptime mode: ChildStop) void {
            requestChildrenStop(app, mode);
            for (app.child_agents.items) |child| {
                if (child.agent.worker_thread) |thread| thread.join();
                child.agent.worker_thread = null;
                if (child.agent.child_run) |*run| finishRun(run, .cancelled);
            }
        }

        /// `stopChildren(.force)` for the process's exit, with no join that
        /// can wait past the exit's handover (`closer.exitHandoverMs`, the
        /// awake clock's `deadline_ms`): each child's worker gets until then
        /// to end. Returns false when one still runs; its run stays in flight,
        /// and the close's save marks its turn (`tests/tla/tui_close/TuiClose.tla`
        /// ExitWithinBudget, SessionResumable).
        pub fn stopChildrenForExit(app: *App, deadline_ms: i64) bool {
            requestChildrenStop(app, .force);
            var ended = true;
            for (app.child_agents.items) |child| {
                if (!child.agent.waitWorkerEnded(io_mod.getIo(), deadline_ms)) {
                    debug_trace.logf("host", "child_worker_still_running child={s} reason=exit_deadline", .{child.id});
                    ended = false;
                    continue;
                }
                if (child.agent.child_run) |*run| finishRun(run, .cancelled);
            }
            return ended;
        }

        fn requestChildrenStop(app: *App, comptime mode: ChildStop) void {
            noteQuitting(app);
            releaseScreenForShutdown(app);
            // Main's own shutdown writes to its transcript, so it goes back on
            // screen first.
            attach(app, null);
            closeHandoffs(app);
            stopWorkersThenCommands(app.child_agents.items, mode);
        }

        /// Stops a set of agents that a close, a switch, or the end of fx counts and drops, in two passes, the
        /// one shape every such stop takes. First every worker stops, its cancel and its stop in one step, and its
        /// commands' requests stop waiting for it, so the stops below never wait on them. Only then are the
        /// agents' commands stopped and their threads joined, which can take seconds for a command that ignores
        /// its stop. A worker still running during one agent's join would start its queued prompt, which the
        /// count after misses (`tests/tla/submit_gate/SubmitGate.tla` NoSilentDrop, `mutant-join-before-stop`,
        /// `mutant-join-before-stop-all`, `mutant-cancel-then-stop`).
        fn stopWorkersThenCommands(set: []const *ChildAgent, comptime mode: ChildStop) void {
            stopWorkers(set);
            for (set) |child| stopCommands(&child.agent, mode);
        }

        /// Stops each agent's worker in `set`, its cancel and its stop in one step, and ends its commands'
        /// requests, so a later stop of its commands never waits on them.
        fn stopWorkers(set: []const *ChildAgent) void {
            for (set) |child| {
                child.agent.worker.requestShutdown();
                if (comptime agents.hasAgentField(App, "mcp_call")) child.agent.mcp_call.end();
            }
        }

        fn stopCommands(agent: *AppAgent, comptime mode: ChildStop) void {
            switch (mode) {
                .cooperative => agent.managed_executions.shutdown(),
                .force => agent.managed_executions.terminateForProcessExit(),
            }
        }

        /// Stops every child agent's worker, then main's commands, as fx's exit does after it stopped main's own
        /// worker: the same order as `stopWorkersThenCommands`. A main command that ignores its stop holds its
        /// join for seconds, and a child's worker still running then would start a queued prompt that the
        /// exit's count misses (RULES D9). The children's commands stop after, in `stopChildren` or
        /// `stopChildrenForExit`.
        pub fn stopWorkersThenMainCommands(app: *App, comptime mode: ChildStop) void {
            stopWorkers(app.child_agents.items);
            if (comptime agents.hasAgentField(App, "mcp_call")) app.main_agent.mcp_call.end();
            stopCommands(&app.main_agent, mode);
        }

        /// The subagents and parent `screen`'s composer can mention, in switch
        /// order: its own subagents, siblings on its parent's host, and its
        /// parent via `parent_mention_name`. Never `screen` itself and never
        /// another instance's subagents. Empty when `walkie_talkie` is off.
        /// Main loop only; slices borrow the agents' strings until modified.
        pub fn mentionRows(app: *App, screen: *AppAgent, out: *std.ArrayList(mention_picker.AgentRow)) !void {
            out.clearRetainingCapacity();
            if (comptime !experiment_build.native or !intercom.supported or host_target.is_wasm) return;
            if (!walkieTalkieOn(app) or !experiments.on(.walkie_talkie)) return;
            const own_host = app_session_runtime.Runtime(App).ownSubagentHost(screen);
            const screen_child = hostedOf(app, screen);
            const parent_host: ?*subagent_tool_host.Runtime = if (screen_child) |child| if (child.agent.role == .subagent) hostOf(app, child) else null else null;
            var order: std.ArrayList(?*ChildAgent) = .empty;
            defer order.deinit(app.alloc);
            try fullSwitchList(app, &order);
            for (order.items) |target| {
                const child = target orelse continue;
                if (child.agent.role != .subagent or &child.agent == screen) continue;
                const host = hostOf(app, child);
                const kind: mention_picker.Kind = if (own_host != null and host == own_host)
                    .child
                else if (parent_host != null and host == parent_host)
                    .sibling
                else
                    continue;
                try out.append(app.alloc, .{
                    .id = child.id,
                    .mention = child.displayName(),
                    .kind = kind,
                    .state = stateOf(app, child).label(),
                    .title = purposeOf(child),
                });
            }
            const host = parent_host orelse return;
            const owner = ownerOf(app, host) orelse return;
            try out.append(app.alloc, .{
                .id = host.root_id,
                .mention = agent_mentions.parent_mention_name,
                .kind = .parent,
                .state = stateOf(app, hostedOf(app, owner)).label(),
            });
        }

        /// Closes the hand-offs at shutdown, releasing every slot thread still
        /// waiting for a hand-off.
        fn closeHandoffs(app: *App) void {
            app.child_handoffs.mutex.lockUncancelable(io_mod.getIo());
            defer app.child_handoffs.mutex.unlock(io_mod.getIo());
            app.child_handoffs.closed = true;
            for (app.child_handoffs.posts.items) |post| post.settle(.closed);
            app.child_handoffs.posts.clearRetainingCapacity();
            for (app.child_handoffs.reports.items) |post| {
                debug_trace.eventf("host", "child_delivery_dropped", .{}, "child={s} work_id={s} reason=shutdown", .{ post.child_id, post.work_id });
                post.destroy();
            }
            app.child_handoffs.reports.clearRetainingCapacity();
        }

        /// Gives each posted delivery to its agent, in the order they were
        /// posted (`App.postAgentMessage`). A delivery stays in the list until
        /// its agent's worker has it, so mail is always in the list or in the
        /// worker's queue, and `handoffMailWaiting` never misses it. One whose
        /// agent is gone is dropped; a report stays owed in the log. A message
        /// to a hidden agent waits while a scrollback handoff is pending
        /// (`deliveryWaitsForHandoff`), and the deliveries after it wait too.
        fn deliverReports(app: *App) void {
            var batched: [16]*AppAgent = undefined;
            var batched_len: usize = 0;
            defer {
                for (batched[0..batched_len]) |target| target.worker.endBatch();
            }
            while (oldestReport(app)) |post| {
                if (subagent_delivery_test_controls.deferred(post.child_id)) return;
                if (deliveryWaitsForHandoff(app, post)) {
                    debug_trace.eventf("host", "child_delivery_deferred", .{}, "child={s} kind={s} reason=scrollback_handoff_pending", .{ post.child_id, @tagName(post.kind) });
                    return;
                }
                if (receiverOf(app, post.host, post.kind == .message and post.from_owner)) |target| {
                    var seen = false;
                    for (batched[0..batched_len]) |existing| {
                        if (existing == target) {
                            seen = true;
                            break;
                        }
                    }
                    if (!seen) {
                        if (batched_len == batched.len) {
                            for (batched[0..batched_len]) |existing| existing.worker.endBatch();
                            batched_len = 0;
                        }
                        target.worker.beginBatch();
                        batched[batched_len] = target;
                        batched_len += 1;
                    }
                }
                deliverReport(app, post) catch |err| {
                    debug_trace.eventf("host", "child_delivery_dropped", .{}, "child={s} work_id={s} kind={s} reason={t}", .{ post.child_id, post.work_id, @tagName(post.kind), err });
                };
                removeDelivered(app, post);
            }
        }

        /// The oldest delivery in the hand-off, which stays in the list. Only the
        /// main loop removes one, so it stays valid until `removeDelivered`.
        fn oldestReport(app: *App) ?*ReportPost {
            app.child_handoffs.mutex.lockUncancelable(io_mod.getIo());
            defer app.child_handoffs.mutex.unlock(io_mod.getIo());
            if (app.child_handoffs.closed or app.child_handoffs.reports.items.len == 0) return null;
            return app.child_handoffs.reports.items[0];
        }

        /// Takes `post`, the oldest delivery, out of the list once its agent's
        /// worker has it or it was dropped, and frees it.
        fn removeDelivered(app: *App, post: *ReportPost) void {
            app.child_handoffs.mutex.lockUncancelable(io_mod.getIo());
            defer app.child_handoffs.mutex.unlock(io_mod.getIo());
            std.debug.assert(app.child_handoffs.reports.items[0] == post);
            _ = app.child_handoffs.reports.orderedRemove(0);
            post.destroy();
        }

        /// Whether the hand-off holds a report or message that `deliverReport`
        /// will give `agent`, which its worker's queue does not have yet. Runs
        /// on the agent's worker thread with no lock held. It takes
        /// `child_handoffs.mutex` to copy what it needs, releases it, and only
        /// then takes `authority_mutex` to find the receivers, the way
        /// `reserveMessagePlace` does, so no lock is held while another is taken.
        pub fn handoffMailWaiting(app: *App, agent: *AppAgent) bool {
            const Waiting = struct { host: *subagent_tool_host.Runtime, from_owner: bool };
            var waiting: std.ArrayList(Waiting) = .empty;
            defer waiting.deinit(handoff_alloc);
            {
                app.child_handoffs.mutex.lockUncancelable(io_mod.getIo());
                defer app.child_handoffs.mutex.unlock(io_mod.getIo());
                if (app.child_handoffs.closed) return false;
                for (app.child_handoffs.reports.items) |post| {
                    waiting.append(handoff_alloc, .{ .host = post.host, .from_owner = post.from_owner }) catch return false;
                }
            }
            if (waiting.items.len == 0) return false;
            app.permission_state.authority_mutex.lockUncancelable(io_mod.getIo());
            defer app.permission_state.authority_mutex.unlock(io_mod.getIo());
            for (waiting.items) |entry| {
                if (receiverOf(app, entry.host, entry.from_owner) == agent) return true;
            }
            return false;
        }

        /// Whether the hand-off holds mail for the agent that owns `host`
        /// (`handoffMailWaiting`), so that agent's `wait` waits for it: the
        /// host's `ReportSink.mail_waiting_fn`, on that agent's thread.
        pub fn hostMailWaiting(app: *App, host: *subagent_tool_host.Runtime) bool {
            const owner = blk: {
                app.permission_state.authority_mutex.lockUncancelable(io_mod.getIo());
                defer app.permission_state.authority_mutex.unlock(io_mod.getIo());
                break :blk ownerOf(app, host) orelse return false;
            };
            return handoffMailWaiting(app, owner);
        }

        /// The agent a subagent's delivery from `host` goes to: the host's
        /// owner, or with `from_owner` that owner's own parent. Call with
        /// `authority_mutex` held, or on the main loop.
        fn receiverOf(app: *App, host: *subagent_tool_host.Runtime, from_owner: bool) ?*AppAgent {
            const owner = ownerOf(app, host) orelse return null;
            if (!from_owner) return owner;
            const child = hostedOf(app, owner) orelse return null;
            return ownerOf(app, hostOf(app, child));
        }

        /// Holds a place for a subagent's message in the queue it goes to,
        /// on the subagent's thread, so a full queue refuses it while its
        /// call waits. `deliverReport` uses the
        /// place; `releaseMessagePlace` gives it back.
        pub fn reserveMessagePlace(app: *App, host: *subagent_tool_host.Runtime, from_owner: bool) subagent_tool_host.PostReportError!void {
            const receiver = blk: {
                app.permission_state.authority_mutex.lockUncancelable(io_mod.getIo());
                defer app.permission_state.authority_mutex.unlock(io_mod.getIo());
                break :blk receiverOf(app, host, from_owner) orelse return error.AgentGone;
            };
            // An agent that stops its turn for fx's restart takes no message
            // before fx exits, and nothing saves one across it, so the
            // sender hears at once and puts it in its report, which is kept.
            if (receiver.worker.stopsForRestart()) return error.ReceiverRestarting;
            // The receiver outlives the sender's call: a tree closes its
            // subagents' threads before the agents that started them.
            switch (receiver.worker.tryReserveAgentMessage()) {
                .reserved => {},
                .closed => return error.AgentGone,
                .queue_full => return error.QueueFull,
            }
        }

        pub fn releaseMessagePlace(app: *App, host: *subagent_tool_host.Runtime, from_owner: bool) void {
            const receiver = blk: {
                app.permission_state.authority_mutex.lockUncancelable(io_mod.getIo());
                defer app.permission_state.authority_mutex.unlock(io_mod.getIo());
                break :blk receiverOf(app, host, from_owner) orelse return;
            };
            receiver.worker.releaseAgentMessage();
        }

        /// Who started the turn that sends a message from child `child_id`
        /// of `host`, or from `host`'s owner when `from_owner`, as the host
        /// that runs the sender knows it. Read on the sender's thread while
        /// that turn runs: once the main loop takes the post, the turn may
        /// have ended. A post made after a pass took its posts waits for the
        /// next pass, and the same pass can handle the turn's end first
        /// (`tests/e2e/tui-host-switch.test.ts` "a subagent's message says
        /// the user started its turn when that turn ends before the main loop
        /// delivers the message").
        pub fn messageStartedBy(app: *App, host: *subagent_tool_host.Runtime, from_owner: bool, child_id: []const u8) ?subagent_reports.StartedBy {
            if (!from_owner) return host.turnStartedBy(child_id);
            const sender_host, const sender = blk: {
                app.permission_state.authority_mutex.lockUncancelable(io_mod.getIo());
                defer app.permission_state.authority_mutex.unlock(io_mod.getIo());
                const owner = ownerOf(app, host) orelse return null;
                const child = hostedOf(app, owner) orelse return null;
                break :blk .{ hostOf(app, child) orelse return null, child };
            };
            // The sender is mid-call, so its agent and the host that runs it
            // outlive this read.
            return sender_host.turnStartedBy(sender.id);
        }

        fn deliverReport(app: *App, post: *ReportPost) !void {
            const message = post.kind == .message;
            const target = receiverOf(app, post.host, message and post.from_owner) orelse return error.AgentGone;
            // A message sent by the owner names the owner, its own subagent.
            const owner_child: ?*ChildAgent = if (message and post.from_owner) blk: {
                const owner = ownerOf(app, post.host) orelse return error.AgentGone;
                break :blk hostedOf(app, owner) orelse return error.AgentGone;
            } else null;
            const sender = if (owner_child) |child| (if (child.name.len > 0) child.name else child.id) else post.agent;
            const limit = target.worker.effectiveAgentTurnSettings().max_tool_result_bytes;
            const text = switch (post.kind) {
                .report => try subagent_reports.message(app.alloc, .{
                    .agent = sender,
                    .child_id = post.child_id,
                    .work_id = post.work_id,
                    .outcome = post.outcome,
                    .output = post.text,
                    .dropped = post.dropped,
                    .end = post.end,
                    .idle = post.idle,
                    .peer_tainted = post.peer_tainted,
                }, limit),
                .message => subagent_reports.messageTextWithTaint(app.alloc, sender, post.child_id, post.text, limit, post.started_by, post.typed_lines, post.peer_tainted) catch |err| {
                    target.worker.releaseAgentMessage();
                    return err;
                },
            };
            defer app.alloc.free(text);
            app.postAgentMessageWithTaint(target, text, .child, if (message) .message else .report, post.peer_tainted) catch |err| {
                // A message that came after its receiver began to stop for
                // fx's restart is not kept across it.
                if (err == error.ReceiverRestarting) try noteMessageDroppedForRestart(app, target, sender, text.len);
                return err;
            };
            debug_trace.eventf("host", "child_delivery_posted", .{}, "child={s} work_id={s} kind={s}", .{ post.child_id, post.work_id, @tagName(post.kind) });
        }

        /// Whether `post` waits for a pending scrollback handoff to end. A
        /// message can be dropped for fx's restart, and its notice goes to its
        /// receiver's own transcript (`noteMessageDroppedForRestart`), which
        /// for a hidden receiver cannot come on the screen until then.
        fn deliveryWaitsForHandoff(app: *App, post: *ReportPost) bool {
            if (post.kind != .message or !app.shell.sessionScrollbackHandoffPending()) return false;
            const receiver = receiverOf(app, post.host, post.from_owner) orelse return false;
            return receiver != agents.screenAgentOf(app);
        }

        /// Tells the user, on `receiver`'s own transcript, that a subagent's
        /// message came while fx waits to restart and was not delivered. The
        /// trace names its size, never its text.
        fn noteMessageDroppedForRestart(app: *App, receiver: *AppAgent, sender: []const u8, bytes: usize) !void {
            debug_trace.logf("upgrade", "event=held_work_dropped kind=message bytes={d} reason=upgrade_restart", .{bytes});
            if (comptime !@hasDecl(App, "writeDomainNotice")) return;
            const body = try app.alloc.print(message_dropped_for_restart_notice, .{sender});
            defer app.alloc.free(body);
            try writeNoticeForAgent(app, receiver, .{ .topic = "update", .tone = .neutral, .body = body }, true);
        }

        /// Takes every waiting hand-off. Runs on the main loop each pass,
        /// before the children's events are handled.
        pub fn takePosts(app: *App) void {
            startHeldContinues(app);
            deliverReports(app);
            var posts: std.ArrayList(*Post) = .empty;
            {
                app.child_handoffs.mutex.lockUncancelable(io_mod.getIo());
                defer app.child_handoffs.mutex.unlock(io_mod.getIo());
                if (app.child_handoffs.closed) return;
                std.mem.swap(std.ArrayList(*Post), &posts, &app.child_handoffs.posts);
            }
            defer posts.deinit(handoff_alloc);
            var held: std.ArrayList(*Post) = .empty;
            defer held.deinit(handoff_alloc);
            for (posts.items) |post| {
                // A run waits while a turn of its child's is going: the run
                // replaces the child's installed run, which that turn reads.
                // It also waits while a scrollback handoff is pending, since
                // starting it swaps the child's transcript onto the screen.
                if (post.run != null) if (findChild(app, post.turn.child_id orelse "")) |child| if (runHoldReason(app, child)) |reason| {
                    held.append(handoff_alloc, post) catch {
                        debug_trace.eventf("host", "child_handoff_failed", .{}, "agent={s} kind=run reason=OutOfMemory", .{child.id});
                        post.settle(.failed);
                        continue;
                    };
                    if (!post.held) debug_trace.eventf("host", "child_run_held", .{}, "agent={s} reason={s}", .{ child.id, reason });
                    post.held = true;
                    continue;
                };
                const kind = if (post.run == null) "bind" else "run";
                const taken = if (post.run == null) bindPost(app, post) else startPost(app, post);
                if (taken) |_| {
                    post.settle(.taken);
                } else |err| {
                    debug_trace.eventf("host", "child_handoff_failed", .{}, "agent={s} kind={s} reason={t}", .{ post.turn.child_id orelse "", kind, err });
                    post.settle(switch (err) {
                        error.Cancelled => .closed,
                        // The slot's report names this cause to the parent.
                        error.ReceiverRestarting => .restarting,
                        else => .failed,
                    });
                }
            }
            if (held.items.len == 0) return;
            // Back at the front, in order, to be offered again next pass.
            app.child_handoffs.mutex.lockUncancelable(io_mod.getIo());
            defer app.child_handoffs.mutex.unlock(io_mod.getIo());
            if (app.child_handoffs.closed) {
                for (held.items) |post| post.settle(.closed);
            } else app.child_handoffs.posts.insertSlice(handoff_alloc, 0, held.items) catch {
                for (held.items) |post| post.settle(.failed);
            };
        }

        /// Records the host that started `child`: an instance's, or its
        /// parent subagent's own, and the instance at the top of its tree.
        /// Resolvers on other threads read both under main's authority lock.
        fn setParentHost(app: *App, child: *ChildAgent, host: *subagent_tool_host.Runtime) void {
            app.permission_state.authority_mutex.lockUncancelable(io_mod.getIo());
            defer app.permission_state.authority_mutex.unlock(io_mod.getIo());
            child.parent_host = host;
            if (child.agent.root_instance == null) child.agent.root_instance = rootInstance(app, child);
        }

        fn setChildName(app: *App, child: *ChildAgent, name: []const u8) !void {
            if (child.name.len > 0 or name.len == 0) return;
            const owned = try app.alloc.dupe(u8, name);
            app.permission_state.authority_mutex.lockUncancelable(io_mod.getIo());
            child.name = owned;
            app.permission_state.authority_mutex.unlock(io_mod.getIo());
        }

        /// Starts the continuations each host saved when it opened
        /// (`subagent_tool_host.Runtime.startHeldContinues`). The main loop
        /// runs only once the app is at its final address, after `App.init`
        /// copies it, so a slot started here hands its turn to this app.
        fn startHeldContinues(app: *App) void {
            if (comptime !runtime_profile.allows(App, .auto_upgrade)) return;
            if (app_session_runtime.Runtime(App).subagentHost(app)) |host| host.startHeldContinues();
            for (app.child_agents.items) |child| {
                const host = child.agent.session_persistence.subagent_host orelse continue;
                host.startHeldContinues();
            }
        }

        /// Tells every subagent host that fx is quitting, before any child
        /// stops, so the works the quit cancels say so in their reports.
        fn noteQuitting(app: *App) void {
            if (app_session_runtime.Runtime(App).subagentHost(app)) |host| host.noteQuitting();
            for (app.child_agents.items) |child| {
                const host = child.agent.session_persistence.subagent_host orelse continue;
                host.noteQuitting();
            }
        }

        /// The host whose resolver is `resolver`: main's, or one of the
        /// subagents' own.
        fn hostWithResolver(app: *App, resolver: *subagent_authority.Resolver) ?*subagent_tool_host.Runtime {
            if (app_session_runtime.Runtime(App).subagentHost(app)) |host| if (host.authorityResolver() == resolver) return host;
            for (app.child_agents.items) |child| {
                const host = child.agent.session_persistence.subagent_host orelse continue;
                if (host.authorityResolver() == resolver) return host;
            }
            return null;
        }

        /// The host that started `child`, where its session and history
        /// are: main's unless a subagent of main's started it.
        fn hostOf(app: *App, child: *const ChildAgent) ?*subagent_tool_host.Runtime {
            return child.parent_host orelse app_session_runtime.Runtime(App).subagentHost(app);
        }

        /// Binds a run's turn to its child's agent, started on first use, so
        /// cancel, steering, and approvals reach that agent's worker.
        fn bindPost(app: *App, post: *Post) !void {
            const child = try ensureChild(app, post.turn.child_id orelse return error.ChildNotAttached);
            if (post.turn.live_authority) |resolver| if (hostWithResolver(app, resolver)) |host| setParentHost(app, child, host);
            child.bound.hold();
            post.turn.hosted_worker = &child.agent.worker;
            post.turn.hosted_release = &child.bound;
        }

        /// Starts a bound run on its child's agent: the agent takes the run,
        /// its conversation is restored from the child's log, and the message
        /// is sent as if typed.
        fn startPost(app: *App, post: *Post) !void {
            const child = findChild(app, post.turn.child_id orelse return error.ChildNotAttached) orelse
                return error.ChildNotAttached;
            if (child.agent.child_run) |*run| if (run.inFlight()) return error.ChildBusy;
            if (post.turn.child_name) |name| try setChildName(app, child, name);
            if (child.purpose.len == 0) if (post.turn.child_purpose) |purpose| {
                child.purpose = try app.alloc.dupe(u8, purpose);
            };
            // The owner counts the work's unread messages until the start
            // takes them, which is here. A stop that came first set the
            // cancel: the turn does not begin, and the run goes back to its
            // slot.
            if (!post.turn.hostedTurnBegins()) {
                debug_trace.logf("host", "child run refused agent={s} work_id={s}: its stop came first, so its turn does not begin and the stop counted its messages", .{ child.id, post.run.?.work_id });
                return error.Cancelled;
            }
            // On an error the run stays with the post, which settles as failed.
            try installChildRun(app, child, post.run.?);
            post.run = null;
            const start: Start = .{ .post = post, .child = child };
            // The slot learns the turn of the work's prompt as it is built,
            // before the child's worker can take it, so a stop of the work
            // stops that turn and no other (RULES D6).
            child.agent.prompt_turn_note = .{ .context = post.turn, .note_fn = notePromptNamed };
            defer child.agent.prompt_turn_note = null;
            visit(app, child, start, startInContext) catch |err| {
                finishRun(&child.agent.child_run.?, .failed);
                return err;
            };
            child.agent.child_run.?.prompt_turn_id = child.agent.last_prompt_turn_id;
            // Only now has the turn begun: a start that failed stays in
            // flight until its slot saves that end, so an upgrade's restart
            // cannot exit first and save it as the quit's
            // (`tests/tla/recovery/RestartWait.tla` NoStartLostAtExit).
            post.turn.hostedTurnTaken();
            debug_trace.eventf("host", "child_run_started", .{}, "agent={s} work_id={s}", .{ child.id, child.agent.child_run.?.work_id });
        }

        const Start = struct { post: *Post, child: *ChildAgent };

        fn notePromptNamed(raw: *anyopaque, prompt_turn_id: u64) void {
            const turn: *subagent_execution.TurnContext = @ptrCast(@alignCast(raw));
            turn.hostedPromptNamed(prompt_turn_id);
        }

        /// Opens the child's session, with the same recovery as a run's
        /// open, and attaches it to the child's agent in context, which saves
        /// every later turn through it as main does.
        fn attachSession(app: *App, agent: *AppAgent, child: *ChildAgent) !void {
            // A cooperative host starts no subagents (`startAgentWorkerThread`).
            if (comptime app_process_runtime.cooperativeHost(App)) return error.SubagentHostUnavailable;
            const host = hostOf(app, child) orelse return error.SubagentHostUnavailable;
            const session = try host.openChildSession(child.id);
            try app_session_runtime.Runtime(App).attachChildV2Session(app, agent, session);
            child.session_attached = true;
            debug_trace.eventf("host", "child_session_opened", .{}, "agent={s} turns={d}", .{ child.id, agent.session.agent.history.items.len });
        }

        /// Builds a subagent's first-run view from its saved conversation.
        pub fn buildFirstRunView(app: *App, agent: *agents.Agent, child: *ChildAgent) !void {
            const history = agent.session.agent.history.items;
            try buildView(app, agent, history);
            child.view_built = true;
            debug_trace.eventf("host", "agent_view_rebuilt", .{}, "agent={s} turns={d}", .{ child.id, history.len });
        }

        fn startInContext(start: Start, app: *App, agent: *agents.Agent) anyerror!void {
            const post = start.post;
            if (!start.child.session_attached) try attachSession(app, agent, start.child);
            // The child's own session holds its conversation. The first
            // run in this process shows it, after a restart too.
            if (!start.child.view_built) try buildFirstRunView(app, agent, start.child);
            // The worker writes the message's card when its turn begins. The
            // turn carries main's work id, so it is saved with it.
            agent.prompt_work_id = start.child.agent.child_run.?.work_id;
            defer agent.prompt_work_id = null;
            if (comptime runtime_profile.allows(App, .auto_upgrade)) {
                if (post.continues_yielded) {
                    try continueChildStoppedTurn(app, agent, start.child);
                    return;
                }
            }
            // Its parent wrote the message that starts the run.
            if (!try app.enqueueParentMessage(agent, post.message)) return error.PromptNotAdmitted;
        }

        /// Continues the child's turn that fx's restart or close stopped, as
        /// the root's turn goes on after either: after a close the model
        /// reads fx's resume notice once. A crashed turn does not go on here;
        /// its work stays interrupted and owes its report
        /// (`tests/tla/recovery/ChildResume.tla`).
        fn continueChildStoppedTurn(app: *App, agent: *agents.Agent, child: *ChildAgent) !void {
            const SessionRuntime = app_session_runtime.Runtime(App);
            const work_id = child.agent.child_run.?.work_id;
            const v2 = agent.session_persistence.v2 orelse {
                debug_trace.eventf("host", "child_continue_failed", .{}, "agent={s} work_id={s} reason=continue_failed", .{ child.id, work_id });
                return error.StoppedTurnMissing;
            };
            const found = (v2.interruptedRequest() catch |err| {
                debug_trace.eventf("host", "child_continue_failed", .{}, "agent={s} work_id={s} reason=continue_failed err={t}", .{ child.id, work_id, err });
                return err;
            }) orelse {
                debug_trace.eventf("host", "child_continue_failed", .{}, "agent={s} work_id={s} reason=continue_failed", .{ child.id, work_id });
                return error.StoppedTurnMissing;
            };
            const stop: continuation.Stop = if (found.yielded) .yielded else if (found.closed) .interrupted else {
                debug_trace.eventf("host", "child_continue_failed", .{}, "agent={s} work_id={s} reason=crashed", .{ child.id, work_id });
                return error.StoppedTurnMissing;
            };
            SessionRuntime.continueStoppedTurn(app, agent, .{ .record = found.record, .crashes = found.crashes }, stop) catch |err| {
                debug_trace.eventf("host", "child_continue_failed", .{}, "agent={s} work_id={s} reason=continue_failed err={t}", .{ child.id, work_id, err });
                return err;
            };
        }

        /// The agent for child session `id`, its worker started on first use.
        fn ensureChild(app: *App, id: []const u8) !*ChildAgent {
            const child = findChild(app, id) orelse try addChild(app, id);
            if (child.agent.worker_thread == null) {
                try app_process_runtime.Runtime(App).startAgentWorkerThread(app, &child.agent);
                debug_trace.eventf("host", "agent_started", .{}, "agent={s}", .{id});
            }
            return child;
        }

        /// The next agent's `screen_id`, never one an earlier agent had.
        fn takeScreenId(app: *App) u64 {
            if (comptime !@hasField(App, "next_screen_id")) return 0;
            const id = app.next_screen_id;
            app.next_screen_id += 1;
            return id;
        }

        /// Adds the agent for child session `id` to the end of the list,
        /// with no worker yet.
        fn addChild(app: *App, id: []const u8) !*ChildAgent {
            const child = try app.alloc.create(ChildAgent);
            errdefer app.alloc.destroy(child);
            const owned_id = try app.alloc.dupe(u8, id);
            errdefer app.alloc.free(owned_id);
            child.* = undefined;
            child.initInto(owned_id);
            child.agent.app = @ptrCast(app);
            child.agent.role = .subagent;
            child.agent.screen_id = takeScreenId(app);
            shareRestartPhase(app, &child.agent);
            installCooperativePulse(app, &child.agent);
            {
                // Resolvers on other threads read the list.
                app.permission_state.authority_mutex.lockUncancelable(io_mod.getIo());
                defer app.permission_state.authority_mutex.unlock(io_mod.getIo());
                try app.child_agents.append(app.alloc, child);
            }
            // Registered here, with main as its parent, rather than by its
            // worker's first event.
            debug_trace.eventf("host", "agent_registered", .{}, "agent={s} parent=main", .{child.id});
            child.agent.worker.trace_agent = child.id;
            child.agent.worker.trace_registered = true;
            child.agent.worker.hands_back_leftover_feedback = true;
            return child;
        }

        /// Adds a new top-level instance, last among the hosted agents, with a
        /// placeholder id until its session names it.
        pub fn addInstance(app: *App) !*ChildAgent {
            if (openInstanceCount(app) >= agents.max_instances) return error.TooManyInstances;
            const child = try app.alloc.create(ChildAgent);
            errdefer app.alloc.destroy(child);
            const owned_id = try app.alloc.dupe(u8, "instance");
            errdefer app.alloc.free(owned_id);
            child.* = undefined;
            child.initInto(owned_id);
            child.agent.app = @ptrCast(app);
            child.agent.role = .instance;
            child.agent.screen_id = takeScreenId(app);
            shareRestartPhase(app, &child.agent);
            installCooperativePulse(app, &child.agent);
            app_session_runtime.initPersistence(&child.agent.session_persistence);
            app.permission_state.authority_mutex.lockUncancelable(io_mod.getIo());
            const appended = app.child_agents.append(app.alloc, child);
            app.permission_state.authority_mutex.unlock(io_mod.getIo());
            try appended;
            app_session_runtime.traceAuthority("instance_publish");
            return child;
        }

        /// Names instance `child` by its session's id and registers it in the
        /// trace, with the host as its parent.
        pub fn nameInstance(app: *App, child: *ChildAgent, session_id: ?[]const u8) !void {
            const id = try app.alloc.dupe(u8, session_id orelse "instance");
            const old = child.id;
            app.permission_state.authority_mutex.lockUncancelable(io_mod.getIo());
            child.id = id;
            app.permission_state.authority_mutex.unlock(io_mod.getIo());
            app_session_runtime.traceAuthority("child_id_swap");
            app_session_runtime.traceAuthority("child_id_free");
            app.alloc.free(old);
            child.agent.worker.trace_agent = child.id;
            child.agent.worker.trace_registered = true;
            debug_trace.eventf("host", "agent_registered", .{}, "agent={s} parent=host", .{child.id});
        }

        /// Closes instance `child` and every subagent in its tree: their
        /// workers stop, a run in flight ends cancelled, and their sessions
        /// are saved and closed, each subagent's before the agent that started
        /// it. When one of them is on screen, the row above `child` is shown
        /// first, or the next instance when `child` is the first row. The
        /// rest of the host keeps running.
        pub fn closeInstance(app: *App, child: *ChildAgent) !void {
            var dropped = try closeTree(app, &child.agent, child, nextInstanceAfter(app, child), child.id);
            // Only once the close can no longer fail and leave it open.
            dropResumeHandoffOnClose(&child.agent, child.id);
            letGoOfModelPickerFor(app, &child.agent);
            dropped.add(dropHosted(app, child));
            app_session_runtime.Runtime(App).noteDroppedPrompts(app, dropped);
        }

        /// Closes the first instance and every subagent in its tree, as
        /// `closeInstance` closes a launched one. The next instance in launch
        /// order takes over, the host keeps running, and the first's slot
        /// stays closed. Call only while
        /// another instance runs.
        pub fn closeFirstInstance(app: *App) !void {
            const next = instanceAfterFirst(app) orelse return error.LastInstance;
            const first = &app.main_agent;
            const first_screen = first.screen_id;
            var dropped = try closeTree(app, first, null, next, "first");
            dropResumeHandoffOnClose(first, "first");
            letGoOfModelPickerFor(app, first);
            dropInterruptedTurnHintOnClose(first);
            // The close resets the first instance, so a launch prompt it still
            // held goes now, before that reset loses it (RULES D9, RULES D7).
            input_submit_runtime.SubmitRuntime(App).dropLaunchPromptOnFirstClose(app);
            first.worker.requestShutdown();
            dropped.add(dropPrompts(app, first));
            visitScreen(app, first, &app.main_screen, {}, closeInContext) catch |err| {
                app_session_runtime.Runtime(App).recordShutdownFailure(&next.agent, err);
            };
            app.main_screen.deinit(app.alloc);
            app.main_screen.initInto();
            app.permission_state.authority_mutex.lockUncancelable(io_mod.getIo());
            @atomicStore(bool, &app.instances.first_open, false, .release);
            app.permission_state.authority_mutex.unlock(io_mod.getIo());
            app_session_runtime.traceAuthority("first_instance_unpublish");
            visitScreen(app, first, &app.main_screen, {}, freeInContext) catch |err| app_session_runtime.Runtime(App).recordShutdownFailure(&next.agent, err);
            if (comptime hasFullAgentsMenu()) {
                const menu = &app.instances.agents_menu;
                if (menu.monitor_owner == .first) menu.monitor_owner = .none;
                if (menu.monitor_detail_return) |*ret| {
                    if (ret.monitor_owner == .first) ret.monitor_owner = .none;
                }
            }
            forgetAgent(app, first, first_screen);
            app_session_runtime.Runtime(App).noteDroppedPrompts(app, dropped);
        }

        /// An instance closed while fx keeps running is not the one to resume:
        /// a handoff it held, such as the one Ctrl+G asked for, would make
        /// the exit or the relaunch reopen the closed conversation and leave
        /// out the instances still open. The restart then asks the agent on
        /// screen instead (`app_upgrade_runtime` `handOffForIdleRestart`).
        fn dropResumeHandoffOnClose(agent: *AppAgent, name: []const u8) void {
            const intent = agent.session_persistence.resume_handoff_intent;
            if (intent == .none) return;
            debug_trace.logf("host", "resume_handoff_dropped reason=instance_closed instance={s} intent={s}", .{ name, @tagName(intent) });
            agent.session_persistence.resume_handoff_intent = .none;
        }

        /// The close resets the first instance, flag included, so the check
        /// after the first frame (`collectInterruptedTurnHint`) would never
        /// see a hint still waiting: the close drops it and says so
        /// (`RULES.md` D9).
        fn dropInterruptedTurnHintOnClose(first: *AppAgent) void {
            if (!first.session_persistence.interrupted_turn_hint_pending) return;
            first.session_persistence.interrupted_turn_hint_pending = false;
            debug_trace.logf("session", "event=interrupted_turn_hint_dropped reason=first_instance_closed", .{});
        }

        /// Moves a resume request made on a subagent's screen to the instance
        /// whose tree holds it, whose session is the one to resume. A request
        /// on an instance that has saved nothing, a plain one or the one an
        /// upgrade restart asked for, moves on to the first open instance
        /// that has, because resuming any session of the host brings its
        /// whole group back. An upgrade's request asks the instance on
        /// screen, which can be one that never saved a turn, such as the one
        /// shown after `/close`.
        pub fn liftResumeIntent(app: *App) void {
            for (app.child_agents.items) |child| {
                if (child.agent.role != .subagent) continue;
                const intent = child.agent.session_persistence.resume_handoff_intent;
                if (intent == .none) continue;
                child.agent.session_persistence.resume_handoff_intent = .none;
                rootInstance(app, child).session_persistence.resume_handoff_intent = intent;
            }
            var saved: ?*AppAgent = null;
            if (firstOpen(app)) noteSavedCandidate(&app.main_agent, &saved);
            for (app.child_agents.items) |child| {
                if (child.agent.role == .instance) noteSavedCandidate(&child.agent, &saved);
            }
            const from = resumeIntentHolder(app) orelse return;
            const to = saved orelse return;
            if (from == to or app_session_runtime.Runtime(App).savedSessionId(from) != null) return;
            const intent = from.session_persistence.resume_handoff_intent;
            from.session_persistence.resume_handoff_intent = .none;
            to.session_persistence.resume_handoff_intent = intent;
            debug_trace.logf("host", "resume_intent_moved reason=unsaved_instance intent={s}", .{@tagName(intent)});
        }

        /// The agent whose close names the session to resume: main when it
        /// holds the request, else the instance that holds it, the last
        /// first. The one rule for it: `liftResumeIntent` moves the request
        /// from it, the exit's own close keeps only its handoff
        /// (`finalizeInstancePersistence`), and a cut of the exit names its
        /// session. Null when none holds it.
        pub fn resumeIntentHolder(app: *App) ?*AppAgent {
            if (app.main_agent.session_persistence.resume_handoff_intent != .none) return &app.main_agent;
            var index = app.child_agents.items.len;
            while (index > 0) {
                index -= 1;
                const agent = &app.child_agents.items[index].agent;
                if (agent.role == .instance and agent.session_persistence.resume_handoff_intent != .none) return agent;
            }
            return null;
        }

        fn noteSavedCandidate(agent: *AppAgent, saved: *?*AppAgent) void {
            if (saved.* == null and app_session_runtime.Runtime(App).savedSessionId(agent) != null) saved.* = agent;
        }

        /// When instance `root`, which `hosted` holds or null for the first,
        /// or a subagent of its tree is on screen, shows the agent on the row
        /// above the instance's, as the agent list orders them, or `next`
        /// when it is the first row (`tests/tla/agents_menu/spec/AgentsMenu.tla`
        /// CloseShowsRowAbove). Then stops and drops every subagent in the
        /// tree, each before the agent that started it. The instance's own
        /// worker is stopped, so it starts no queued prompt; its teardown is the caller's. Returns the prompts the tree's subagents dropped before
        /// they started, which the caller counts in its one notice.
        fn closeTree(app: *App, root: *AppAgent, hosted: ?*ChildAgent, next: ?*ChildAgent, label: []const u8) !DroppedPrompts {
            var tree: std.ArrayList(*ChildAgent) = .empty;
            defer tree.deinit(app.alloc);
            for (app.child_agents.items) |entry| {
                if (entry.agent.role == .subagent and rootInstance(app, entry) == root) try tree.append(app.alloc, entry);
            }
            const on_screen = app.agent_on_screen;
            if (on_screen == hosted or inBranch(tree.items, on_screen)) {
                const above = try rowAbove(app, hosted);
                try show(app, if (above) |row| row.agent else next);
            }
            // The instance's own host stops first, so no work the close ends
            // owes a report into the tree.
            const root_host: ?*subagent_tool_host.Runtime = if (comptime agents.hasAgentField(App, "session_persistence")) root.session_persistence.subagent_host else null;
            if (root_host) |host| host.closeTree();
            // A stop, not only a cancel, and before `stopSet` joins the
            // subagents' threads, which can take seconds: a worker that is
            // not stopped goes on to its next queued prompt, which would
            // start before the close counts it (`dropPrompts`,
            // `tests/tla/submit_gate/SubmitGate.tla` NoSilentDrop,
            // `mutant-close-cancels-only`, `mutant-join-before-stop`).
            if (comptime @hasDecl(App, "withdrawIntercomSession")) {
                if (app_session_runtime.Runtime(App).activeSessionId(root)) |session_id| app.withdrawIntercomSession(session_id);
            }
            root.worker.requestShutdown();
            stopSet(app, tree.items, root_host);
            debug_trace.eventf("host", "instance_closed", .{}, "agent={s} subagents={d}", .{ label, tree.items.len });
            return dropSet(app, tree.items);
        }

        /// Stops and drops the subagents in `root`'s tree before a session
        /// switch closes `root`'s session, as `/close` stops an instance's
        /// tree, so the subagent host never joins a slot thread that waits
        /// for this loop (`tests/tla/session_manager/Wiring.tla` SwitchEnds,
        /// D97). Nothing is closed for good: the session's log keeps them,
        /// so its next open lists them again, and only the work they had
        /// running ends, as cancelled, owing no report. When one of them is
        /// on screen, `root` takes its place. Returns how many had work
        /// running and how many prompts they waited to send, which the switch
        /// counts with `root`'s own in the new session's notice.
        pub fn stopSubagentsForSwitch(app: *App, root: *AppAgent) !SwitchStop {
            var tree: std.ArrayList(*ChildAgent) = .empty;
            defer tree.deinit(app.alloc);
            var working: usize = 0;
            for (app.child_agents.items) |entry| {
                if (entry.agent.role != .subagent or rootInstance(app, entry) != root) continue;
                try tree.append(app.alloc, entry);
                if (entry.agent.child_run) |*run| {
                    if (run.inFlight()) working += 1;
                }
            }
            if (tree.items.len == 0) return .{};
            const hosted = hostedOf(app, root);
            if (inBranch(tree.items, app.agent_on_screen)) try show(app, hosted);
            // The root's host stops first, so no work the switch ends owes
            // a report into the tree.
            const root_host: ?*subagent_tool_host.Runtime = if (comptime agents.hasAgentField(App, "session_persistence")) root.session_persistence.subagent_host else null;
            stopSet(app, tree.items, root_host);
            debug_trace.eventf("host", "switch_stopped_subagents", .{}, "subagents={d} working={d}", .{ tree.items.len, working });
            return .{ .working = working, .dropped = dropSet(app, tree.items) };
        }

        /// Holds every subagent in `root`'s tree while a session switch of `root` waits for `root`'s own turn
        /// to end, which can take seconds for a command that ignores its stop: none starts a turn, and a
        /// running turn takes no steering (`WorkerRuntime.holdForParentSwitch`). Otherwise a subagent whose
        /// command ends in that wait sends its queued prompt, which the switch, counting later, misses
        /// (`tests/tla/submit_gate/SubmitGate.tla` NoSilentDrop, `mutant-switch-waits-before-hold`). A hold, not
        /// a stop: a deferred switch can still be cancelled, and then the subagents go on in the session.
        /// `stopSubagentsForSwitch` stops them while they are held, and `releaseSubagentsForSwitch` lets go of
        /// any the switch kept.
        pub fn holdSubagentsForSwitch(app: *App, root: *AppAgent) void {
            var held: usize = 0;
            for (app.child_agents.items) |entry| {
                if (entry.agent.role != .subagent or rootInstance(app, entry) != root) continue;
                if (entry.agent.worker.holdForParentSwitch()) held += 1;
            }
            // Only a hold that changed, so the line marks each real hold once.
            if (held > 0) debug_trace.eventf("host", "switch_subagents_held", .{}, "subagents={d}", .{held});
        }

        /// Lets go of the hold `holdSubagentsForSwitch` put on the subagents still in `root`'s tree.
        pub fn releaseSubagentsForSwitch(app: *App, root: *AppAgent) void {
            var released: usize = 0;
            for (app.child_agents.items) |entry| {
                if (entry.agent.role != .subagent or rootInstance(app, entry) != root) continue;
                if (entry.agent.worker.releaseParentSwitchHold()) released += 1;
            }
            // Every frame lets go of a hold that may not be there; only a release that changed one is written.
            if (released > 0) debug_trace.eventf("host", "switch_subagents_released", .{}, "subagents={d}", .{released});
        }

        /// The open instance after `child` in launch order, wrapping to the
        /// first open one; null is the first instance in `main_agent`.
        fn nextInstanceAfter(app: *App, child: *const ChildAgent) ?*ChildAgent {
            var seen = false;
            for (app.child_agents.items) |entry| {
                if (entry.agent.role != .instance) continue;
                if (seen) return entry;
                if (entry == child) seen = true;
            }
            if (firstOpen(app)) return null;
            for (app.child_agents.items) |entry| {
                if (entry.agent.role == .instance and entry != child) return entry;
            }
            return null;
        }

        /// The open instance after the first one in `main_agent`.
        fn instanceAfterFirst(app: *App) ?*ChildAgent {
            for (app.child_agents.items) |entry| if (entry.agent.role == .instance) return entry;
            return null;
        }

        /// Drops the prompts `agent` waited to send, which its worker never had, and counts what the person typed
        /// that its worker still held, which leaves with it: the prompts it had queued and not started and the
        /// steering a cancelled turn took that no request carried, whether its session log kept them or not, and
        /// the steering a request carried with no response byte back, as the exit counts it
        /// (`closeQueuesForExit`). Call once its worker was told to stop. The count closes its queue in the same
        /// step (`WorkerRuntime.closeQueueForExit`), so no prompt or steer it counts is sent after. The close or the
        /// switch that drops it says so once, for every agent it drops (RULES D9). At exit,
        /// `discardChildSubmissions` counts the first kind for the exit line instead.
        fn dropPrompts(app: *App, agent: *AppAgent) DroppedPrompts {
            const unsent = input_submit_runtime.SubmitRuntime(App).discardSubmissions(app, agent, "agent_closed");
            const held = agent.worker.closeQueueForExit();
            return switch (agent.role) {
                .subagent => .{ .unsent = unsent, .queued = held.total(), .subagent_unconfirmed = held.unconfirmed.total() },
                .instance => .{ .unsent = unsent, .queued = held.total(), .unconfirmed = held.unconfirmed.unrecorded },
            };
        }

        /// What an agent that leaves takes with it, in the one step both
        /// closes run (`dropHosted`, `closeFirstInstance`), before a new agent
        /// can take its address: a clipboard read it started finishes without
        /// it, and a hook check it started stops, so its answer is dropped and
        /// no view waits on it any more (`tests/tla/subagent/ViewWaits.tla`
        /// HeldOnlyWhileOpen).
        /// `screen_id` is the agent's own, taken before its teardown reset it.
        fn forgetAgent(app: *App, agent: *AppAgent, screen_id: u64) void {
            if (comptime @hasField(App, "clipboard_read")) app.clipboard_read.forget(agent);
            if (comptime @hasField(App, "hook_gate")) app.hook_gate.forgetAgent(@intFromPtr(agent));
            // Its transcript closed with it, so no frame can show the notices it still owed, and its session keeps no
            // such notice: they stay owed for the exit alone (`app_lifecycle.OwedNotices.closed`).
            if (comptime @hasField(App, "owed_notices")) app.owed_notices.closed(screen_id);
        }

        /// The open agent at address `key`: the first instance's while it is
        /// open, or a subagent's or another instance's in the list. Null once
        /// it closed. The one lookup of the agent a hook check belongs to
        /// (`app_agent_runtime.gatedTarget`, `viewHookHoldsPick`).
        pub fn openAgentAt(app: *App, key: usize) ?*AppAgent {
            if (firstOpen(app) and key == @intFromPtr(&app.main_agent)) return &app.main_agent;
            for (app.child_agents.items) |child| {
                if (@intFromPtr(&child.agent) == key) return &child.agent;
            }
            return null;
        }

        /// Tears down hosted agent `child`, which no one else holds once its
        /// run's slot thread lets go, and drops it from the list. The slot
        /// thread still reads the agent's worker while it detaches from it, so
        /// the worker is told to stop, the slot lets go, and only then is the
        /// agent freed. Its session closes either way. Returns the prompts it
        /// dropped before they started, for its caller's one notice.
        pub fn dropHosted(app: *App, child: *ChildAgent) DroppedPrompts {
            // Its teardown below resets the agent, its screen with it.
            const screen_id = child.agent.screen_id;
            child.agent.worker.requestShutdown();
            // Its commands' requests stop waiting for this thread first, so the stop below never waits on them.
            if (comptime agents.hasAgentField(App, "mcp_call")) child.agent.mcp_call.end();
            child.agent.managed_executions.shutdown();
            // A slot thread that never lets go leaves the agent allocated and
            // its worker whole, so it reads no freed memory, rather than
            // freezing the screen.
            const released = child.bound.waitReleased(releaseTimeoutMs());
            const dropped = dropPrompts(app, &child.agent);
            visit(app, child, {}, closeInContext) catch |err| app_session_runtime.Runtime(App).recordShutdownFailure(firstInstance(app) orelse &app.main_agent, err);
            if (!released) noteKept(child, "drop");
            if (comptime @hasDecl(App, "writeProgramStatus")) {
                var buffer: program_status.SubagentReportBuffer = undefined;
                if (child.status_record.clear(&buffer, child.id)) |report| app.writeProgramStatus(report);
            }
            var removed = false;
            {
                app.permission_state.authority_mutex.lockUncancelable(io_mod.getIo());
                defer app.permission_state.authority_mutex.unlock(io_mod.getIo());
                for (app.child_agents.items, 0..) |entry, index| if (entry == child) {
                    _ = app.child_agents.orderedRemove(index);
                    removed = true;
                    break;
                };
            }
            if (removed) app_session_runtime.traceAuthority("child_unpublish");
            if (comptime @hasField(App, "instances")) {
                const menu = &app.instances.agents_menu;
                if (menu.highlight == .agent and menu.highlight.agent == child) menu.highlight = .on_screen;
                if (menu.origin == .agent and menu.origin.agent == child) menu.origin = .on_screen;
                if (menu.monitor_owner == .instance and menu.monitor_owner.instance == child) menu.monitor_owner = .none;
                if (menu.monitor_detail_return) |*ret| {
                    if (ret.origin == .agent and ret.origin.agent == child) ret.origin = .on_screen;
                    if (ret.monitor_owner == .instance and ret.monitor_owner.instance == child) ret.monitor_owner = .none;
                }
            }
            forgetAgent(app, &child.agent, screen_id);
            if (released) destroyChild(app, child);
            return dropped;
        }

        pub fn findChild(app: *App, id: []const u8) ?*ChildAgent {
            for (app.child_agents.items) |child| if (std.mem.eql(u8, child.id, id)) return child;
            return null;
        }

        /// The run in flight on `agent`, when it is a child's.
        fn runInFlight(app: *App, agent: *AppAgent) ?*agents.ChildRun {
            if (comptime !@hasField(App, "screen_owner")) return null;
            if (agent == &app.main_agent) return null;
            const run = if (agent.child_run) |*value| value else return null;
            return if (run.inFlight()) run else null;
        }

        /// Ends the run once its turn is saved. The child's own agent saves
        /// every turn to its own session, as main does, so this runs
        /// after the save, on the main loop in the child's context. Only the
        /// turn carrying the run's work id ends it: the parent finds its
        /// answer by that id, and a turn the user started carries none.
        pub fn commitChildTurn(app: *App, agent: *AppAgent, finished: types.FinishedPrompt) void {
            if (comptime !@hasField(App, "screen_owner")) return;
            if (agent.role != .subagent) return;
            // A subagent never runs a turn without a run installed.
            const run = if (agent.child_run) |*value| value else return;
            const saved_work = session_mod.historyTurnWorkId(finished.turn);
            debug_trace.eventf("host", "child_turn_saved", .{}, "agent={s} work_id={s}", .{ run.child_id, saved_work orelse "none" });
            if (saved_work == null and run.turn_work_id.len > 0) {
                const host = hostOf(app, hostedOf(app, agent) orelse return) orelse return;
                const reply = switch (finished.turn) {
                    .assistant => |value| value.assistant,
                    .interrupted => |value| value.assistant orelse "",
                    .compacted_summary => "",
                };
                endAndFollowUserWork(app.alloc, host, run, &agent.worker, workOutcome(run.handed_off, finished.terminal_outcome orelse .completed), reply);
                return;
            }
            if (!run.inFlight()) return;
            if (!std.mem.eql(u8, saved_work orelse return, run.work_id)) return;
            const outcome = finished.terminal_outcome orelse .completed;
            debug_trace.eventf("host", "child_turn_committed", .{}, "agent={s} work_id={s} outcome={s}", .{ run.child_id, run.work_id, @tagName(outcome) });
            endRun(app, agent, run, outcome);
        }

        /// The user stops a turn on its screen (Esc, cancelling its approval
        /// or question, or a subagent card's cancel); the caller's cancel of
        /// that turn keeps the cancel in its own log, main's or a subagent's
        /// (D108, `WorkerRuntime.cancelRunningTurn`). For a subagent's
        /// turn while it works for its parent, the other agents' messages
        /// waiting in its queue are dropped, and its parent's host drops
        /// those waiting there (`subagent_tool_host.Runtime.userStopped`). A
        /// turn the user started there has no parent's messages behind it.
        pub fn noteUserStop(app: *App, agent: *AppAgent) void {
            if (comptime @hasDecl(App, "noteIntercomUserStop")) _ = app.noteIntercomUserStop(agent);
            noteSubagentUserStop(app, agent);
        }

        fn noteSubagentUserStop(app: *App, agent: *AppAgent) void {
            const run = runInFlight(app, agent) orelse userWorkRun(app, agent) orelse return;
            const child = hostedOf(app, agent) orelse return;
            const host = hostOf(app, child) orelse return;
            const drop = agent.worker.dropAgentMessages(std.heap.c_allocator);
            host.userStopped(run.child_id, drop.from_parent);
        }

        /// Opens the work for a turn `agent`'s worker began on a subagent with
        /// none going for it: the user's prompt it
        /// took after a hand-off, or a report from the subagent's own child.
        /// The parent's messages and the user's turns started on an idle
        /// subagent open theirs where they are admitted.
        pub fn noteChildTurnBegun(app: *App, agent: *AppAgent, author: types.MessageAuthor) void {
            if (runInFlight(app, agent) != null) return;
            if (userWorkRun(app, agent)) |open_run| {
                const ended = open_run.ended_as orelse return;
                const open_child = hostedOf(app, agent) orelse {
                    open_run.resetTurnState();
                    return;
                };
                const open_host = hostOf(app, open_child) orelse {
                    open_run.resetTurnState();
                    return;
                };
                // Settle the prior turn (e.g. a failed turn with no
                // `.finish_prompt` while this queued turn was already pending)
                // before opening the new turn's work on the same `ChildRun`.
                endUserWork(app.alloc, open_host, open_run, &open_child.agent.worker, workOutcome(open_run.handed_off, ended), "");
            }
            const child = hostedOf(app, agent) orelse return;
            if (child.agent.role != .subagent) return;
            const run = if (child.agent.child_run) |*value| value else return;
            const started_by: subagent_reports.StartedBy = switch (author) {
                .user => .user,
                .child => .child,
                else => return,
            };
            const host = hostOf(app, child) orelse return;
            // The turn that began, so the parent's stop names it. The worker
            // begins no next turn before the loop saves this one's end, so the
            // turn that runs now is this one, or none once it ended.
            const turn_id = child.agent.worker.activeTurnId();
            const initial_tainted = begunTurnPeerTainted(&child.agent.worker, turn_id);
            const cleared_prior_taint = started_by == .user and clearPriorTurnTaint(run, initial_tainted);
            // Re-check after `swap(false, .seq_cst)`: the worker updates turn taint
            // under `worker_mutex` before setting `acquired_peer_taint`, so any taint
            // cleared by `swap` is observed here and never lost.
            const turn_tainted = initial_tainted or (cleared_prior_taint and begunTurnPeerTainted(&child.agent.worker, turn_id));
            const inherited_tainted = started_by != .user and run.isPeerTainted();
            const peer_tainted = inherited_tainted or turn_tainted;
            if (peer_tainted) run.markPeerTainted();
            if (host.beginTurnWork(app.alloc, child.id, started_by, &child.agent.worker, if (turn_id != 0) turn_id else null, peer_tainted, .ask)) |work_id| {
                run.resetTurnState();
                run.turn_work_id = work_id;
                run.turn_work_turn_id = turn_id;
                if (peer_tainted or run.acquired_peer_taint.load(.acquire) or begunTurnPeerTainted(&child.agent.worker, turn_id)) {
                    run.markPeerTainted();
                    _ = host.promotePeerTaint(child.id, work_id);
                }
            } else if (cleared_prior_taint) {
                run.markPeerTainted();
            }
        }

        fn begunTurnPeerTainted(worker: *worker_runtime.WorkerRuntime, turn_id: u64) bool {
            return if (turn_id != 0) worker.turnWasPeerTainted(turn_id) else worker.lastTurnIsPeerTainted();
        }

        fn nextTurnPeerTainted(worker: *worker_runtime.WorkerRuntime, next_turn_id: u64, prev_turn_id: u64) bool {
            if (next_turn_id != 0) return worker.turnWasPeerTainted(next_turn_id);
            if (worker.activeTurnIsPeerTainted()) return true;
            if (prev_turn_id == 0) return worker.lastTurnIsPeerTainted();
            return worker.lastBegunTurn() != prev_turn_id and worker.lastTurnIsPeerTainted();
        }

        fn clearPriorTurnTaint(run: *agents.ChildRun, already_tainted: bool) bool {
            if (already_tainted) return false;
            const was_tainted = run.isPeerTainted();
            return run.acquired_peer_taint.swap(false, .seq_cst) or was_tainted;
        }

        /// Promotes peer taint acquired during `agent`'s active turn into both
        /// its `ChildRun` and its parent host's active or waiting work.
        pub fn promoteChildPeerTaint(app: *App, agent: *AppAgent) void {
            if (comptime !@hasField(App, "child_agents")) return;
            const run = runInFlight(app, agent) orelse userWorkRun(app, agent) orelse return;
            run.markPeerTainted();
            const child = hostedOf(app, agent) orelse return;
            const host = hostOf(app, child) orelse return;
            const work_id = if (run.inFlight()) run.work_id else run.turn_work_id;
            _ = host.promotePeerTaint(child.id, if (work_id.len > 0) work_id else null);
        }

        /// Records how a child's turn ended. The finished turn can still be
        /// on its way, held by the pacer or not yet drained, so the run ends
        /// when it is saved, or in `settleChildRuns` once nothing is left.
        pub fn noteChildTurnFinished(app: *App, agent: *AppAgent, finished: types.TurnFinished) void {
            noteLastEnd(app, agent, finished);
            const run = runInFlight(app, agent) orelse userWorkRun(app, agent) orelse return;
            if (agent.worker.turnWasPeerTainted(finished.turn_id)) {
                promoteChildPeerTaint(app, agent);
            }
            run.ended_as = finished.outcome;
            // The parent hears why, such as a reply cut off at the output
            // limit, in place of `agent_turn_failed`. A provider's own error
            // the worker kept stays first.
            if (run.failure == null) run.failure = types.turnFailureFor(finished);
            if (finished.outcome == .completed and finished.recovered_from_retry) {
                run.recovered_from_retry = true;
            }
            if (finished.outcome == .interrupted and agent.worker.handedOff(finished.turn_id)) {
                run.handed_off = true;
                debug_trace.eventf("host", "child_turn_handed_off", .{}, "agent={s} work_id={s} turn_id={d}", .{ run.child_id, run.work_id, finished.turn_id });
            }
        }

        /// Ends each child's run whose turn has finished and left nothing to
        /// save: its worker is idle, with no events left and nothing held by
        /// its pacer. A turn cancelled before it said anything ends here.
        /// Runs on the main loop each pass, after the children's events.
        pub fn settleChildRuns(app: *App) void {
            var settled = false;
            for (app.child_agents.items) |child| {
                const run = if (child.agent.child_run) |*value| value else continue;
                const outcome = run.ended_as orelse continue;
                if (hasPendingWork(child) or child.agent.worker.isProcessing()) continue;
                if (run.turn_work_id.len > 0) {
                    const host = hostOf(app, child) orelse continue;
                    endAndFollowUserWork(app.alloc, host, run, &child.agent.worker, workOutcome(run.handed_off, outcome), "");
                    settled = true;
                    continue;
                }
                if (!run.inFlight()) continue;
                endRun(app, &child.agent, run, outcome);
                settled = true;
            }
            if (settled) app.shell.render_requests.request(.footer);
        }

        /// The run of a turn the parent didn't start, while the work it
        /// opened in the parent's log is open.
        fn userWorkRun(app: *App, agent: *AppAgent) ?*agents.ChildRun {
            if (agent == &app.main_agent) return null;
            const run = if (agent.child_run) |*value| value else return null;
            return if (run.turn_work_id.len > 0) run else null;
        }

        /// Remembers how a subagent's turn ended, for its row and its
        /// footer. Every turn of its counts, the parent's work, the user's
        /// on its own screen, and a wake by its own child, and the newest
        /// wins, so a later turn that completes clears a failure. The turn
        /// is mapped by `workOutcome`, as `endRun` and a turn the user typed
        /// map it, so the row and the report to the parent agree
        /// (`tests/tla/agents_menu/spec/RowOrder.tla` EndIsOfAppliedTurn).
        fn noteLastEnd(app: *App, agent: *AppAgent, finished: types.TurnFinished) void {
            if (agent.role != .subagent) return;
            const child = hostedOf(app, agent) orelse return;
            const handed_off = finished.outcome == .interrupted and agent.worker.handedOff(finished.turn_id);
            child.last_end = LastEnd.of(workOutcome(handed_off, finished.outcome));
        }

        /// Ends a user's turn's work. When the turn handed off to the user's
        /// image or `$skill`, that prompt runs next as the user's own turn,
        /// so it opens the next work.
        fn endAndFollowUserWork(alloc: std.mem.Allocator, host: *subagent_tool_host.Runtime, run: *agents.ChildRun, worker: *worker_runtime.WorkerRuntime, outcome: subagent_child_state.Outcome, reply: []const u8) void {
            const handed_off = run.handed_off;
            const prev_turn_id = run.turn_work_turn_id;
            endUserWork(alloc, host, run, worker, outcome, reply);
            if (!handed_off) return;
            const next_turn_id = worker.handOffPromptTurnId();
            const initial_tainted = nextTurnPeerTainted(worker, next_turn_id, prev_turn_id);
            const cleared_prior_taint = clearPriorTurnTaint(run, initial_tainted);
            const pre_tainted = initial_tainted or (cleared_prior_taint and nextTurnPeerTainted(worker, next_turn_id, prev_turn_id));
            if (pre_tainted) run.markPeerTainted();
            if (host.beginUserWork(alloc, run.child_id, worker, if (next_turn_id != 0) next_turn_id else null)) |work_id| {
                run.turn_work_id = work_id;
                run.turn_work_turn_id = next_turn_id;
                if (pre_tainted or run.acquired_peer_taint.load(.acquire) or nextTurnPeerTainted(worker, next_turn_id, prev_turn_id)) {
                    run.markPeerTainted();
                    _ = host.promotePeerTaint(run.child_id, work_id);
                }
            } else if (cleared_prior_taint) {
                run.markPeerTainted();
            }
        }

        /// Ends the work a user's turn opened, once.
        fn endUserWork(alloc: std.mem.Allocator, host: *subagent_tool_host.Runtime, run: *agents.ChildRun, worker: *worker_runtime.WorkerRuntime, outcome: subagent_child_state.Outcome, reply: []const u8) void {
            if (run.turn_work_id.len == 0) return;
            const work_id = run.turn_work_id;
            const turn_id = run.turn_work_turn_id;
            const peer_tainted = run.acquired_peer_taint.load(.acquire) or
                (if (turn_id != 0) worker.turnWasPeerTainted(turn_id) else (run.ended_as != null and worker.lastTurnIsPeerTainted()));
            const failure = if (outcome == .failed) run.failure else null;
            const recovered_from_retry = outcome == .completed and run.recovered_from_retry;
            run.turn_work_id = &.{};
            run.turn_work_turn_id = 0;
            run.resetTurnState();
            defer alloc.free(work_id);
            debug_trace.eventf("host", "user_work_ended", .{}, "agent={s} work_id={s} outcome={s}", .{ run.child_id, work_id, @tagName(outcome) });
            host.endUserWorkWithDetails(run.child_id, work_id, outcome, reply, failure, recovered_from_retry, peer_tainted);
        }

        /// A subagent's request that starts waiting for the user waits for
        /// its parent too: the parent hears of it, and its message sends the
        /// request again (`noteChildWaiting`).
        pub fn noteChildWaiting(app: *App, agent: *AppAgent, status: types.RouteRecoveryStatus) void {
            if (agent.role != .subagent) return;
            const child = hostedOf(app, agent) orelse return;
            // The view's copy is ordered by this stamp, so a newer wait can
            // never take an older one's place.
            notePromptAsked(app, agent, .wait);
            const host = hostOf(app, child) orelse return;
            const first = if (agent.child_run) |*run| first: {
                run.waits +|= 1;
                break :first run.waits == 1;
            } else false;
            const resend = first and parentMayResend(status.need);
            agent.worker.parent_may_continue.store(resend, .seq_cst);
            // The part the parent can use, without the keys for the user.
            const text = status.text.slice();
            host.noteChildWaiting(child.id, child.displayName(), if (std.mem.find(u8, text, " \u{b7} ")) |at| text[0..at] else text, resend);
        }

        /// Posts one note for a subagent's question prompt that only the
        /// person can answer, so main hears of it and can tell the person
        /// (`RULES D9`).
        pub fn noteChildQuestionPrompt(app: *App, agent: *AppAgent, source: worker_runtime.QuestionPromptSource) void {
            if (agent.role != .subagent) return;
            const child = hostedOf(app, agent) orelse return;
            const host = hostOf(app, child) orelse return;
            const reason = questionNoteReason(source, agentWaitsForSignIn(app, agent)) orelse return;
            host.noteChildNeedsUser(child.id, child.displayName(), reason);
        }

        /// A hosted subagent's tool events reach the app instead of its
        /// turn: its current call goes to its host, for status, and a shell
        /// command that crossed the quiet limit is relayed to its parent
        /// (`noteChildQuiet`, `tests/tla/subagent/QuietRelay.tla`).
        pub fn noteChildToolLifecycle(app: *App, agent: *AppAgent, lifecycle: types.ToolLifecycleEvent) void {
            if (agent.role != .subagent) return;
            const child = hostedOf(app, agent) orelse return;
            const host = hostOf(app, child) orelse return;
            switch (lifecycle) {
                .authoritative_started => |started| {
                    if (runInFlight(app, agent) == null) return;
                    var arena_state = std.heap.ArenaAllocator.init(app.alloc);
                    defer arena_state.deinit();
                    const arena = arena_state.allocator();
                    // The start carries the names of the MCP tool it runs,
                    // so the label names it in words as the child's rows do.
                    const call: types.ToolCall = .{
                        .id = started.id.call_id,
                        .name = started.tool_name,
                        .arguments_json = started.arguments_json orelse "{}",
                        .mcp_tool = started.mcp_tool,
                        .toolbox_entry = started.toolbox_entry,
                        .mcp_server_hint = started.mcp_server_hint,
                    };
                    // The plain label, as fx ask names the call; the screen's
                    // own rows are styled.
                    const label = if (comptime @hasDecl(App, "toolRegistry") and @hasDecl(App, "resolveToolActionDisplayTarget")) label: {
                        const target = app.resolveToolActionDisplayTarget(agent, arena, call) catch null;
                        break :label tool_presentation.formatPlainAction(arena, .{
                            .tool_registry = app.toolRegistry(agent),
                            .call = call,
                            .display_target = target,
                        }) catch started.tool_name;
                    } else started.tool_name;
                    host.noteChildCall(child.id, started.id.call_id, label);
                },
                .terminal => |terminal| {
                    if (runInFlight(app, agent) != null) host.noteChildCall(child.id, terminal.id.call_id, null);
                    const memory = terminal.result_memory orelse return;
                    const crossing = memory.quiet_crossing orelse return;
                    host.noteChildQuiet(child.id, child.displayName(), crossing);
                },
                .provisional, .progress, .command_status, .turn_finished => {},
            }
        }

        /// Records a hosted subagent's latest turn phase on its host, for status.
        pub fn noteChildTurnPhase(app: *App, agent: *AppAgent, update: types.TurnPhaseUpdate) void {
            if (agent.role != .subagent) return;
            if (runInFlight(app, agent) == null) return;
            const child = hostedOf(app, agent) orelse return;
            const host = hostOf(app, child) orelse return;
            host.noteChildPhase(child.id, update.step_id, update.phase);
        }

        /// Keeps a child's terminal provider error for the parent.
        pub fn noteChildFailure(app: *App, agent: *AppAgent, status: types.RouteRecoveryStatus) void {
            if (status.kind != .terminal_provider_error) return;
            const run = runInFlight(app, agent) orelse userWorkRun(app, agent) orelse return;
            const diagnostic = status.diagnostic orelse return;
            if (run.failure == null) run.failure = diagnostic;
        }

        /// Keeps a hosted subagent's terminal HTTP error when its worker ran
        /// without a slot `turn` pointer (user- or child-initiated turn).
        pub fn noteChildHttpFailure(app: *App, agent: *AppAgent, diagnostic: types.ModelFailureDiagnostic) void {
            const run = runInFlight(app, agent) orelse userWorkRun(app, agent) orelse return;
            if (run.failure == null) run.failure = diagnostic;
        }

        /// Ends `run` and releases its slot thread, tracing how it ended.
        fn finishRun(run: *agents.ChildRun, outcome: agents.ChildRunCompletion.Outcome) void {
            if (!run.inFlight()) return;
            debug_trace.eventf("host", "child_run_ended", .{}, "agent={s} work_id={s} outcome={s}", .{ run.child_id, run.work_id, @tagName(outcome) });
            run.finish(outcome);
        }

        fn endRun(app: *App, agent: *AppAgent, run: *agents.ChildRun, outcome: types.TurnPresentationOutcome) void {
            const turn_tainted = if (run.prompt_turn_id != 0)
                agent.worker.turnWasPeerTainted(run.prompt_turn_id)
            else
                agent.worker.lastTurnIsPeerTainted();
            if (run.isPeerTainted() or turn_tainted) {
                promoteChildPeerTaint(app, agent);
            }
            const ended = workOutcome(run.handed_off, outcome);
            if (run.turn) |turn| {
                // Keeps the provider's own error when the worker set one.
                if (ended == .failed and turn.failureDiagnostic() == null) {
                    turn.failure_diagnostic = run.failure orelse
                        types.ModelFailureDiagnostic.init("agent_turn_failed");
                }
                if (ended == .completed and run.recovered_from_retry) {
                    turn.recovered_from_retry = true;
                }
            }
            finishRun(run, completionOf(ended));
        }

        /// Gives a child agent its next run, replacing the last one, and takes
        /// ownership of `run`, which `app.alloc` owns. The child's turns take
        /// their effort from the admission and use ultrafast only when both main
        /// and the admission have it; every other setting follows main's. Call
        /// on the main loop while the child is idle. On an error the child is
        /// unchanged and the caller still owns `run`.
        pub fn installChildRun(app: *App, child: *ChildAgent, run: agents.ChildRun) !void {
            const capabilities = model_capabilities.resolveForApp(App, app, run.admission.model);
            const ultrafast_allowed = run.admission.ultrafast_mode and
                !(capabilities.catalog_listed and !model_capabilities.ultrafastSupported(capabilities, run.admission.provider, run.admission.model));
            // Worker-owned memory uses the C allocator, matching worker deinit.
            const settings = try (firstInstance(app) orelse &app.main_agent).worker.childTurnSettings(
                std.heap.c_allocator,
                .{
                    .effort = run.admission.effort,
                    .fast_mode = child.agent.worker.fastMode(),
                    .ultrafast_allowed = ultrafast_allowed,
                },
            );
            child.agent.worker.adoptTurnSettings(std.heap.c_allocator, settings);
            if (child.agent.child_run) |*previous| previous.deinit(app.alloc);
            var owned = run;
            // Its tool calls and hooks name it, as a subagent turn's do.
            if (owned.subagent_id == 0) owned.subagent_id = debug_trace.nextSubagentId();
            setProgramIdentity(app, child, &owned);
            child.agent.child_run = owned;
        }

        /// Gives `run` what the programs its tools start get (`child_env`):
        /// the chat at the top of `child`'s tree and `child`'s names below it.
        fn setProgramIdentity(app: *App, child: *const ChildAgent, run: *agents.ChildRun) void {
            const chat = app_session_runtime.Runtime(App).activeSessionId(rootInstance(app, child)) orelse "";
            const chat_copy = app.alloc.dupe(u8, chat) catch {
                debug_trace.logf("host", "subagent run without program identity agent={s} err=OutOfMemory: its programs name no chat", .{child.id});
                return;
            };
            const path = agentPath(app, child) catch {
                app.alloc.free(chat_copy);
                debug_trace.logf("host", "subagent run without program identity agent={s} err=OutOfMemory: its programs name no chat", .{child.id});
                return;
            } orelse blk: {
                debug_trace.logf("host", "subagent run without agent path agent={s}: a subagent in its tree has no name, so its programs name only the chat", .{child.id});
                break :blk @as([]u8, &.{});
            };
            app.alloc.free(run.program_chat_id);
            app.alloc.free(run.program_agent_path);
            run.program_chat_id = chat_copy;
            run.program_agent_path = path;
        }

        /// `child`'s names below the instance at the top of its tree, joined
        /// by `/` as `fx session <id>/<names>` takes them: `reviewer/helper`
        /// for the subagent that `reviewer` started. Null when one of them
        /// has no name. The caller owns the result.
        fn agentPath(app: *App, child: *const ChildAgent) Allocator.Error!?[]u8 {
            var names: std.ArrayList([]const u8) = .empty;
            defer names.deinit(app.alloc);
            var current: ?*const ChildAgent = child;
            while (current) |agent| : (current = parentSubagent(app, agent)) {
                if (agent.name.len == 0) return null;
                try names.append(app.alloc, agent.name);
            }
            std.mem.reverse([]const u8, names.items);
            return try std.mem.join(app.alloc, "/", names.items);
        }

        /// Saves and closes `agent`'s session. When it is the instance that
        /// holds the resume request (`resumeIntentHolder`), keeps the resume
        /// command it makes for the exit to print.
        fn finalizeInstancePersistence(app: *App, agent: *agents.Agent) void {
            const Session = app_session_runtime.Runtime(App);
            if (comptime @hasField(App, "instances")) {
                if (agent.role == .instance and resumeIntentHolder(app) == agent) {
                    const handoff = Session.finalizePersistenceWithResumeHandoff(app, agent);
                    if (app.instances.exit_handoff == null) {
                        app.instances.exit_handoff = handoff;
                    } else if (handoff) |value| {
                        var owned = value;
                        owned.deinit(app.alloc);
                    }
                    return;
                }
            }
            Session.finalizePersistence(app, agent);
        }

        fn destroyChild(app: *App, child: *ChildAgent) void {
            visit(app, child, {}, freeInContext) catch |err| app_session_runtime.Runtime(App).recordShutdownFailure(firstInstance(app) orelse &app.main_agent, err);
            child.screen.deinit(app.alloc);
            if (child.name.len > 0) app.alloc.free(child.name);
            if (child.profile.len > 0) app.alloc.free(child.profile);
            if (child.purpose.len > 0) app.alloc.free(child.purpose);
            app.alloc.free(child.id);
            app.alloc.destroy(child);
        }

        /// Stops `agent` and closes its session: its worker stops and is
        /// joined, its cache warming stops, its finished turns are saved, and
        /// its session closes. It frees nothing a slot thread may still read,
        /// so it also runs for an agent whose slot thread has not let go.
        fn closeInContext(_: void, app: *App, agent: *agents.Agent) anyerror!void {
            app_lifecycle.CloseTrace.begin("child_worker_stop");
            agent.worker.requestShutdown();
            // Its commands' requests stop waiting for this thread first, so the stop below never waits on them.
            if (comptime agents.hasAgentField(App, "mcp_call")) agent.mcp_call.end();
            agent.managed_executions.shutdown();
            if (agent.worker_thread) |thread| {
                const known = input_loop_guard.beginKnownWait(.close_instance_worker, &.{.thread_join});
                defer known.end();
                input_loop_guard.noteBlockingWork(.thread_join);
                thread.join();
            }
            agent.worker_thread = null;
            // Only the agent's own worker arms the warmer, and it is joined, so
            // no ping goes out for a closed agent. Its task is left, not
            // awaited here: it ends once its cancelled ping returns, and fx's
            // end awaits it before the providers its pings use go
            // (`cache_warmer.finishLeftForExit`). A slot thread that has not
            // let go reads the worker, never the warmer.
            agent.session.leaveCacheWarmer();
            app_lifecycle.CloseTrace.begin("finish_prompt");
            app_worker_runtime.Runtime(App).settleFinishedPromptsForShutdown(app, agent) catch |err| {
                app_session_runtime.Runtime(App).recordShutdownFailure(agent, err);
            };
            finalizeInstancePersistence(app, agent);
        }

        /// Frees `agent`'s state, once `closeInContext` closed it and no slot
        /// thread holds its worker.
        fn freeInContext(_: void, app: *App, agent: *agents.Agent) anyerror!void {
            app_lifecycle.CloseTrace.begin("worker_cleanup");
            app_session_runtime.traceAuthority("agent_free_begin");
            agent.managed_executions.deinit();
            if (comptime monitor.supported and agents.hasAgentField(App, "monitors")) agent.monitors.deinit();
            // Its waiting prompt and the ones held behind it never reached its worker. Their image snapshot
            // files go with them, unless Up history names them (RULES D7).
            _ = input_submit_runtime.SubmitRuntime(App).discardSubmissions(app, agent, "agent_closed");
            agent.worker.deinit(std.heap.c_allocator);
            // Only `agent`'s own images. The composer's image tokens are the
            // draft of the agent on screen, never this one's: a close shows
            // another agent first. `app.clearPendingImages` would clear them.
            image_attachments.discardImageSnapshots(app.alloc, agent.pending_images.items);
            for (agent.pending_images.items) |image| types.freeImageAttachment(app.alloc, image);
            agent.pending_images.deinit(app.alloc);
            agent.session_title.deinit(app.alloc);
            app_session_runtime.Runtime(App).deinitPersistence(app, agent);
            agent.session.deinit(app.alloc);
            agent.approval_prompt.deinit(app.alloc);
            agent.question_prompt.deinit(app.alloc);
            app_permission_runtime.Runtime(App).deinitSessionGrants(app, agent);
            agent.change_tracker.deinit(std.heap.c_allocator);
            for (agent.diff_entries.items) |*entry| entry.deinit(std.heap.c_allocator);
            agent.diff_entries.deinit(std.heap.c_allocator);
            agent.context_snapshot.deinit(app.alloc);
            if (agent.child_run) |*run| run.deinit(app.alloc);
            agent.profile.deinit();
            agent.initInto();
        }

        /// Frees every child agent's screen and storage. Call `shutdownChildren`
        /// first. A child whose slot thread still holds its worker stays
        /// allocated, as `shutdownChildren` kept it.
        pub fn deinitChildren(app: *App) void {
            // A lent prompt is swapped into the view that shows it, so it
            // must be back with the child that owns its bytes before that
            // child's screen is freed.
            _ = returnWaitCard(app);
            _ = returnQuestion(app);
            _ = returnApproval(app);
            for (app.child_agents.items) |child| {
                if (child.bound.held()) {
                    debug_trace.logf("host", "child_kept child={s} at=deinit reason=slot_thread_holds_worker", .{child.id});
                    continue;
                }
                child.screen.deinit(app.alloc);
                if (child.name.len > 0) app.alloc.free(child.name);
                if (child.profile.len > 0) app.alloc.free(child.profile);
                if (child.purpose.len > 0) app.alloc.free(child.purpose);
                app.alloc.free(child.id);
                app.alloc.destroy(child);
            }
            app.child_agents.deinit(app.alloc);
            app.child_agents = .empty;
            app.main_screen.deinit(app.alloc);
            app.main_screen.initInto();
            app.child_handoffs.deinit();
        }
    };
}

test "a slot thread's hand-off returns once the main loop takes it" {
    var handoffs: Handoffs = .{};
    defer handoffs.deinit();
    var cancel = std.atomic.Value(bool).init(false);
    // The loop side never runs here, so the turn is never read.
    var post = Post{ .turn = undefined };
    var stopping = std.atomic.Value(bool).init(false);
    const Loop = struct {
        box: *Handoffs,
        stop: *const std.atomic.Value(bool),

        pub fn done(self: @This()) bool {
            return self.stop.load(.acquire) or self.box.posts.items.len > 0;
        }

        /// Takes the post once `postAndWait` queues it, which broadcasts
        /// `changed`. A post that never shows cancels the hand-off, so the
        /// test fails instead of waiting forever.
        fn take(box: *Handoffs, stop: *const std.atomic.Value(bool), give_up: *std.atomic.Value(bool)) void {
            const io = io_mod.getIo();
            box.mutex.lockUncancelable(io);
            defer box.mutex.unlock(io);
            const posted = cond_wait.waitUntil(io, &box.changed, &box.mutex, subagent_tool_host.test_wait_limit, @This(){ .box = box, .stop = stop }) catch false;
            if (posted) if (box.posts.pop()) |taken| return taken.settle(.taken);
            give_up.store(true, .seq_cst);
        }
    };
    // The post goes in only once the loop waits, so the loop takes it only
    // through the broadcast `postAndWait` sends with it.
    var loop_waits: cond_wait.TestWaker = .{ .condition = &handoffs.changed, .mutex = &handoffs.mutex };
    loop_waits.watch();
    defer loop_waits.unwatch();
    // The loop thread joins once when this block ends, so a failing step below
    // cannot leave it running: a failed step sets `stopping` and wakes the
    // loop's wait before the join.
    {
        const thread = try std.Thread.spawn(.{}, Loop.take, .{ &handoffs, &stopping, &cancel });
        defer thread.join();
        errdefer {
            handoffs.mutex.lockUncancelable(io_mod.getIo());
            stopping.store(true, .release);
            handoffs.changed.broadcast(io_mod.getIo());
            handoffs.mutex.unlock(io_mod.getIo());
        }
        loop_waits.waiting.waitTimeout(io_mod.getIo(), subagent_tool_host.test_wait_limit) catch return error.LoopNeverWaited;
        try postAndWait(&handoffs, &post, &cancel);
    }
    try std.testing.expectEqual(Post.State.taken, post.state.load(.acquire));
}

test "a hand-off withdrawn on cancel, or posted after shutdown, never reaches the main loop" {
    var handoffs: Handoffs = .{};
    defer handoffs.deinit();
    var cancel = std.atomic.Value(bool).init(true);
    var post = Post{ .turn = undefined };
    try std.testing.expectError(error.Cancelled, postAndWait(&handoffs, &post, &cancel));
    try std.testing.expectEqual(@as(usize, 0), handoffs.posts.items.len);

    handoffs.closed = true;
    cancel.store(false, .seq_cst);
    try std.testing.expectError(error.Cancelled, postAndWait(&handoffs, &post, &cancel));
    try std.testing.expectEqual(@as(usize, 0), handoffs.posts.items.len);
}

test "a run the agent's worker refused for fx's restart hears that cause, not a failure" {
    var handoffs: Handoffs = .{};
    defer handoffs.deinit();
    var cancel = std.atomic.Value(bool).init(false);
    var post = Post{ .turn = undefined };
    // The main loop settled it as `takePosts` does for the refusal.
    post.settle(.restarting);
    try std.testing.expectError(error.ReceiverRestarting, postAndWait(&handoffs, &post, &cancel));
}

test "a hand-off whose cancel is already set is never queued for the main loop" {
    // The list allocates on its first append, so capacity 0 shows that no post was ever queued.
    var handoffs: Handoffs = .{};
    defer handoffs.deinit();
    var cancel = std.atomic.Value(bool).init(true);
    var post = Post{ .turn = undefined };
    try std.testing.expectError(error.Cancelled, postAndWait(&handoffs, &post, &cancel));
    try std.testing.expectEqual(@as(usize, 0), handoffs.posts.items.len);
    try std.testing.expectEqual(@as(usize, 0), handoffs.posts.capacity);
}

/// The two sides of a run whose turn asks a question: the asker, and the
/// slot thread that waits for the run (`waitForCompletion`).
const RunQuestionSide = struct {
    fn ask(
        runtime: *worker_runtime.WorkerRuntime,
        batch: []const types.QuestionBatchEntry,
        answered: *std.atomic.Value(bool),
        returned: *std.Io.Event,
    ) void {
        defer returned.set(io_mod.getIo());
        const answers = (runtime.requestQuestionBatchAnswerBlocking(std.testing.allocator, batch) catch return) orelse return;
        for (answers) |answer| std.testing.allocator.free(answer);
        std.testing.allocator.free(answers);
        answered.store(true, .release);
    }

    fn wait(done: *agents.ChildRunCompletion, outcome: *agents.ChildRunCompletion.Outcome) void {
        outcome.* = waitForCompletion(done);
    }

    /// Whether the question opens within a bounded time. Nothing signals it, so
    /// it is polled; the end of the wait is waited for on an event.
    fn questionOpens(runtime: *worker_runtime.WorkerRuntime) bool {
        for (0..2000) |_| {
            var snapshot = runtime.snapshotPendingQuestionBatch(std.testing.allocator) catch return false;
            if (snapshot) |*batch| {
                batch.deinit(std.testing.allocator);
                return true;
            }
            io_mod.sleep(1 * std.time.ns_per_ms);
        }
        return false;
    }
};

/// Runs a question beside the stop of the run whose turn asks it; `starter`
/// starts the asker and the waiter.
fn cancelBesideQuestion(starter: *testing_threads.Starter) !void {
    const alloc = std.testing.allocator;
    var worker = worker_runtime.WorkerRuntime{};
    defer worker.deinit(alloc);
    // The run's own turn asks the question.
    try std.testing.expect(worker.beginDirectProcessing(11));
    defer worker.finishProcessing();
    var completion: agents.ChildRunCompletion = .{};
    const options = [_]types.QuestionOption{.{ .label = "Yes", .description = null }};
    const entries = [_]types.QuestionBatchEntry{.{ .question = "Continue?", .options = &options }};

    var answered = std.atomic.Value(bool).init(false);
    var returned: std.Io.Event = .unset;
    var outcome: agents.ChildRunCompletion.Outcome = .completed;
    var opened = false;
    var ended = false;
    // Both threads join once when this block ends, so a failing assertion below
    // cannot join one twice.
    {
        const asker = try starter.spawn(RunQuestionSide.ask, .{ &worker, &entries, &answered, &returned });
        defer asker.join();
        // The asker waits until an answer or a stop, so a failed waiter start
        // must stop it before its join.
        errdefer worker.requestStop();
        const waiter = try starter.spawn(RunQuestionSide.wait, .{ &completion, &outcome });
        defer waiter.join();
        opened = RunQuestionSide.questionOpens(&worker);
        // The work's stop names the run's turn (`managed_owner.stopHostedTurn`).
        worker.stopTurn(11, .kept_in_log);
        ended = opened and testing_event.setInTime(&returned);
        // A question that stayed open is released, so the test fails instead of hanging.
        if (!ended) worker.requestStop();
        completion.finish(.cancelled);
    }
    try std.testing.expect(opened);
    try std.testing.expect(ended);
    try std.testing.expect(!answered.load(.acquire));
    try std.testing.expectEqual(agents.ChildRunCompletion.Outcome.cancelled, outcome);
}

test "a stopped run's wait leaves alone the question of a turn the run does not own (RULES D6)" {
    // `tests/tla/subagent/TurnStop.tla` StopOnlyItsTurn: the person's own turn
    // runs on the child's agent and asks a question, while the stopped run's
    // prompt waits behind it.
    const alloc = std.testing.allocator;
    var worker = worker_runtime.WorkerRuntime{};
    defer worker.deinit(alloc);
    try std.testing.expect(worker.beginDirectProcessing(10));
    var completion: agents.ChildRunCompletion = .{};
    const options = [_]types.QuestionOption{.{ .label = "Yes", .description = null }};
    const entries = [_]types.QuestionBatchEntry{.{ .question = "Continue?", .options = &options }};
    var answered = std.atomic.Value(bool).init(false);
    var returned: std.Io.Event = .unset;
    var outcome: agents.ChildRunCompletion.Outcome = .completed;
    var opened = false;
    var ended = false;
    {
        var starter: testing_threads.Starter = .{};
        const asker = try starter.spawn(RunQuestionSide.ask, .{ &worker, &entries, &answered, &returned });
        defer asker.join();
        errdefer worker.requestStop();
        opened = RunQuestionSide.questionOpens(&worker);
        // The parent stops the run, whose turn 11 has not begun.
        worker.stopTurn(11, .kept_in_log);
        const waiter = try starter.spawn(RunQuestionSide.wait, .{ &completion, &outcome });
        defer waiter.join();
        // A wait that cancels the turn ends the question at once.
        ended = testing_event.setWithin(&returned, 200);
        completion.finish(.cancelled);
        if (!ended) worker.requestStop();
    }
    worker.finishProcessing();
    try std.testing.expect(opened);
    try std.testing.expect(!ended);
}

test "the stop of a run's turn ends the question that turn waits on" {
    var starter: testing_threads.Starter = .{};
    try cancelBesideQuestion(&starter);
}

test "a waiter that cannot start still ends the asker's question" {
    // The asker blocks until an answer or a stop, so the failed waiter start
    // must stop it, or the asker's join never returns.
    var starter: testing_threads.Starter = .{ .fail_at = 1 };
    try std.testing.expectError(error.SystemResources, cancelBesideQuestion(&starter));
}

test "the switch list follows the registry's start order, with an unlisted agent kept after it" {
    const ids = [_][]u8{ @constCast("new"), @constCast("second"), @constCast("first"), @constCast("stray") };
    var agents_storage: [4]ChildAgent = undefined;
    var children: [4]*ChildAgent = undefined;
    for (&agents_storage, &children, ids) |*agent, *slot, id| {
        agent.* = .{ .id = id };
        slot.* = agent;
    }
    // "new" started in this process; "first" and "second" before a restart.
    const Entry = struct { id: []const u8 };
    const listing = [_]Entry{ .{ .id = "first" }, .{ .id = "second" }, .{ .id = "new" } };
    orderByListing(&children, &listing);
    var order: [4][]const u8 = undefined;
    for (children, &order) |child, *name| name.* = child.id;
    try std.testing.expectEqualDeep([4][]const u8{ "first", "second", "new", "stray" }, order);
}

/// Checks the switch order `order` over `entries`: every agent once, the
/// first instance first, the instances in
/// launch order, and each subagent in its own instance's group, after the
/// ones of that group that started before it.
fn expectSwitchOrder(entries: []const OrderEntry, order: []const usize) !void {
    try std.testing.expectEqual(entries.len + 1, order.len);
    var seen = try std.testing.allocator.alloc(bool, order.len);
    defer std.testing.allocator.free(seen);
    @memset(seen, false);
    for (order) |position| {
        try std.testing.expect(position < order.len);
        try std.testing.expect(!seen[position]);
        seen[position] = true;
    }
    try std.testing.expectEqual(@as(usize, 0), order[0]);
    var group: usize = 0;
    var last_instance: ?usize = null;
    var last_in_group: ?usize = null;
    for (order[1..]) |position| {
        const index = position - 1;
        switch (entries[index].role) {
            .instance => {
                if (last_instance) |previous| try std.testing.expect(previous < index);
                last_instance = index;
                group += 1;
                last_in_group = null;
            },
            .subagent => {
                try std.testing.expectEqual(group, entries[index].root);
                if (last_in_group) |previous| try std.testing.expect(previous < index);
                last_in_group = index;
            },
        }
    }
}

/// A host built from random choices: each new agent is an instance or a
/// subagent of the first instance or one launched before it.
fn randomEntries(random: std.Random, buf: []OrderEntry) []OrderEntry {
    const len = random.uintAtMost(usize, buf.len);
    var instances: usize = 0;
    for (buf[0..len]) |*entry| {
        if (random.boolean()) {
            entry.* = .{ .role = .instance };
            instances += 1;
        } else entry.* = .{ .role = .subagent, .root = random.uintAtMost(usize, instances) };
    }
    return buf[0..len];
}

test "the switch order lists instances in launch order, each with its own subagents" {
    // In start order: A (the first's), fx 2, B (fx 2's), C (the first's),
    // fx 3, D (fx 3's).
    const entries = [_]OrderEntry{
        .{ .role = .subagent, .root = 0 },
        .{ .role = .instance },
        .{ .role = .subagent, .root = 1 },
        .{ .role = .subagent, .root = 0 },
        .{ .role = .instance },
        .{ .role = .subagent, .root = 2 },
    };
    var order: [entries.len + 1]usize = undefined;
    switchOrder(&entries, &order);
    // The first, A, C, fx 2, B, fx 3, D.
    try std.testing.expectEqualSlices(usize, &.{ 0, 1, 4, 2, 3, 5, 6 }, &order);
    try expectSwitchOrder(&entries, &order);
}

test "the switch order holds for random hosts" {
    var prng = std.Random.DefaultPrng.init(0x5eed_4057);
    var buf: [24]OrderEntry = undefined;
    var order: [buf.len + 1]usize = undefined;
    for (0..10_000) |_| {
        const entries = randomEntries(prng.random(), &buf);
        switchOrder(entries, order[0 .. entries.len + 1]);
        try expectSwitchOrder(entries, order[0 .. entries.len + 1]);
    }
}

test "the switch order holds for fuzzed hosts" {
    try std.testing.fuzz({}, fuzzSwitchOrder, .{
        .corpus = &(.{""} ++ @import("fuzz_corpus").switch_order.*),
    });
}

fn fuzzSwitchOrder(_: void, smith: *std.testing.Smith) !void {
    var buf: [24]OrderEntry = undefined;
    var len: usize = 0;
    var instances: usize = 0;
    while (len < buf.len and !smith.eos()) : (len += 1) {
        if (smith.boolWeighted(1, 1)) {
            buf[len] = .{ .role = .instance };
            instances += 1;
        } else buf[len] = .{ .role = .subagent, .root = smith.valueRangeAtMost(u8, 0, @intCast(instances)) };
    }
    var order: [buf.len + 1]usize = undefined;
    switchOrder(buf[0..len], order[0 .. len + 1]);
    try expectSwitchOrder(buf[0..len], order[0 .. len + 1]);
}

test "an instance's subagents waiting for the user come first, then the working ones, in the order they started, and the instance stays above them" {
    const entries = [_]OrderEntry{
        .{ .role = .subagent },
        .{ .role = .instance, .urgency = .working },
        .{ .role = .subagent, .root = 1, .urgency = .working },
        .{ .role = .subagent, .urgency = .working },
        .{ .role = .subagent, .urgency = .attention },
    };
    var order: [entries.len + 1]usize = undefined;
    switchOrder(&entries, &order);
    // Start order: main, its three subagents, fx 2, its subagent.
    try std.testing.expectEqualSlices(usize, &.{ 0, 1, 4, 5, 2, 3 }, &order);
    sortSubagentGroups(&entries, &order);
    try std.testing.expectEqualSlices(usize, &.{ 0, 5, 4, 1, 2, 3 }, &order);
}

test "a subagent whose own subagent waits for the user moves up with it, above working and idle ones" {
    // Main started tester, then lead; lead started helper, which waits.
    var entries = [_]OrderEntry{
        .{ .role = .subagent, .urgency = .working },
        .{ .role = .subagent, .reply_at_ms = 5 },
        .{ .role = .subagent, .parent = 2, .urgency = .attention },
    };
    raiseParents(&entries);
    try std.testing.expectEqual(Urgency.attention, entries[1].urgency);
    var order: [entries.len + 1]usize = undefined;
    var scratch: [entries.len + 1]usize = undefined;
    switchOrder(&entries, &order);
    sortSubagentGroups(&entries, &order);
    nestSubagents(&entries, &order, &scratch);
    // Main, lead, helper, tester.
    try std.testing.expectEqualSlices(usize, &.{ 0, 2, 3, 1 }, &order);
}

test "an instance's other subagents sort by latest reply, ties keep their order, and each instance sorts its own" {
    const entries = [_]OrderEntry{
        .{ .role = .subagent, .reply_at_ms = 100 },
        .{ .role = .subagent, .urgency = .working, .reply_at_ms = 1 },
        .{ .role = .subagent, .reply_at_ms = 300 },
        .{ .role = .subagent, .urgency = .working, .reply_at_ms = 900 },
        .{ .role = .subagent, .reply_at_ms = 300 },
        .{ .role = .subagent },
        // fx 2 replied last of all and stays below main's subagents.
        .{ .role = .instance, .reply_at_ms = 999 },
        .{ .role = .subagent, .root = 1, .reply_at_ms = 50 },
        .{ .role = .subagent, .root = 1, .urgency = .working },
    };
    var order: [entries.len + 1]usize = undefined;
    switchOrder(&entries, &order);
    sortSubagentGroups(&entries, &order);
    try std.testing.expectEqualSlices(usize, &.{ 0, 2, 4, 3, 5, 1, 6, 7, 9, 8 }, &order);
}

test "sorting subagents keeps every instance in place and every subagent under its own instance" {
    var prng = std.Random.DefaultPrng.init(0x5eed_50f7);
    const random = prng.random();
    var buf: [24]OrderEntry = undefined;
    var order: [buf.len + 1]usize = undefined;
    var sorted: [buf.len + 1]usize = undefined;
    for (0..10_000) |_| {
        const entries = randomEntries(random, &buf);
        for (entries) |*entry| {
            entry.urgency = random.enumValue(Urgency);
            entry.reply_at_ms = random.uintAtMost(u8, 3);
        }
        const len = entries.len + 1;
        switchOrder(entries, order[0..len]);
        @memcpy(sorted[0..len], order[0..len]);
        sortSubagentGroups(entries, sorted[0..len]);
        var group_start: usize = 0;
        for (order[0..len], sorted[0..len], 0..) |before, after, index| {
            const instance = before == 0 or entries[before - 1].role == .instance;
            if (instance) {
                try std.testing.expectEqual(before, after);
                group_start = index + 1;
                continue;
            }
            try std.testing.expectEqual(entries[before - 1].root, entries[after - 1].root);
            try std.testing.expect(std.mem.findScalar(usize, sorted[group_start..len], before) != null);
            if (index == group_start) continue;
            const above = entries[sorted[index - 1] - 1];
            const here = entries[after - 1];
            try std.testing.expect(@backingInt(above.urgency) <= @backingInt(here.urgency));
            if (above.urgency == .idle) try std.testing.expect(above.reply_at_ms >= here.reply_at_ms);
        }
    }
}

test "a subagent's own subagents come right under it, in their sorted order" {
    // Main's lead works and started helper and checker; tester replied last.
    const entries = [_]OrderEntry{
        .{ .role = .subagent, .urgency = .working },
        .{ .role = .subagent, .parent = 1, .reply_at_ms = 5 },
        .{ .role = .subagent, .reply_at_ms = 9 },
        .{ .role = .subagent, .parent = 1, .urgency = .working },
    };
    var order: [entries.len + 1]usize = undefined;
    var scratch: [entries.len + 1]usize = undefined;
    switchOrder(&entries, &order);
    sortSubagentGroups(&entries, &order);
    try std.testing.expectEqualSlices(usize, &.{ 0, 1, 4, 3, 2 }, &order);
    nestSubagents(&entries, &order, &scratch);
    // Main, lead, checker, helper, tester.
    try std.testing.expectEqualSlices(usize, &.{ 0, 1, 4, 2, 3 }, &order);
}

test "nesting keeps every agent and instance in place, and puts each subagent's own right under it, for random hosts" {
    var prng = std.Random.DefaultPrng.init(0x5eed_7e57);
    const random = prng.random();
    var buf: [24]OrderEntry = undefined;
    var sorted: [buf.len + 1]usize = undefined;
    var order: [buf.len + 1]usize = undefined;
    var scratch: [buf.len + 1]usize = undefined;
    for (0..10_000) |_| {
        const entries = randomEntries(random, &buf);
        for (entries, 0..) |*entry, index| {
            entry.urgency = random.enumValue(Urgency);
            entry.reply_at_ms = random.uintAtMost(u8, 3);
            if (entry.role != .subagent or index == 0 or random.boolean()) continue;
            // Two levels: a parent is one of the same tree's subagents that
            // an instance started.
            const candidate = random.uintLessThan(usize, index);
            const parent = entries[candidate];
            if (parent.role == .subagent and parent.root == entry.root and parent.parent == null) entry.parent = candidate + 1;
        }
        const len = entries.len + 1;
        switchOrder(entries, sorted[0..len]);
        sortSubagentGroups(entries, sorted[0..len]);
        @memcpy(order[0..len], sorted[0..len]);
        nestSubagents(entries, order[0..len], scratch[0..len]);
        for (sorted[0..len], order[0..len]) |before, after| {
            try std.testing.expect(std.mem.findScalar(usize, order[0..len], before) != null);
            if (before == 0 or entries[before - 1].role == .instance) try std.testing.expectEqual(before, after);
        }
        for (order[0..len], 0..) |position, at| {
            if (position == 0) continue;
            const parent = entries[position - 1].parent orelse continue;
            var back = at - 1;
            while (order[back] != parent) : (back -= 1) {
                try std.testing.expectEqual(@as(?usize, parent), entries[order[back] - 1].parent);
            }
        }
    }
}

test "latest reply timestamp ignores interrupted turns and empty or untimed replies" {
    const user: types.UserTurn = .{ .text = @constCast("task") };
    const history = [_]types.HistoryTurn{
        .{ .assistant = .{ .user = user, .assistant = @constCast("older"), .execution = .{ .turn_summary = .{ .completed_at_ms = 100 } } } },
        .{ .assistant = .{ .user = user, .assistant = @constCast("newest reply"), .execution = .{ .turn_summary = .{ .completed_at_ms = 200 } } } },
        .{ .interrupted = .{ .user = user, .assistant = @constCast("stopped"), .execution = .{ .turn_summary = .{ .completed_at_ms = 900 } } } },
        .{ .assistant = .{ .user = user, .assistant = @constCast(""), .execution = .{ .turn_summary = .{ .completed_at_ms = 1000 } } } },
        .{ .assistant = .{ .user = user, .assistant = @constCast("no timestamp") } },
    };
    try std.testing.expectEqual(@as(i64, 200), latestReplyAt(&history));
    try std.testing.expectEqual(@as(i64, 0), latestReplyAt(&.{}));
    try std.testing.expectEqual(@as(i64, 0), latestReplyAt(history[2..]));
}

test "the newest turn's end time never falls back to an older turn" {
    const user: types.UserTurn = .{ .text = @constCast("task") };
    const compacted: types.HistoryTurn = .{ .compacted_summary = .{ .summary = @constCast("earlier"), .removed_turn_count = 1, .compaction_count = 1 } };
    const replied: types.HistoryTurn = .{ .assistant = .{ .user = user, .assistant = @constCast("reply"), .execution = .{ .turn_summary = .{ .completed_at_ms = 200 } } } };
    const tool_only: types.HistoryTurn = .{ .assistant = .{ .user = user, .assistant = @constCast(""), .execution = .{ .turn_summary = .{ .completed_at_ms = 300 } } } };
    const stopped: types.HistoryTurn = .{ .interrupted = .{ .user = user } };
    const failed: types.HistoryTurn = .{ .interrupted = .{ .user = user, .terminal_reason = .failed } };
    const untimed: types.HistoryTurn = .{ .assistant = .{ .user = user, .assistant = @constCast("old session") } };

    try std.testing.expectEqual(@as(i64, 200), newestTurnEndedAt(&.{replied}));
    // A completed turn counts even when it ended without reply text.
    try std.testing.expectEqual(@as(i64, 300), newestTurnEndedAt(&.{ replied, tool_only }));
    // Compaction is not a turn: the turn before it still ended then.
    try std.testing.expectEqual(@as(i64, 200), newestTurnEndedAt(&.{ replied, compacted }));
    // A stopped or failed turn saves no end time, so there is no clock,
    // rather than one counting from the reply before it.
    try std.testing.expectEqual(@as(i64, 0), newestTurnEndedAt(&.{ replied, stopped }));
    try std.testing.expectEqual(@as(i64, 0), newestTurnEndedAt(&.{ replied, failed }));
    try std.testing.expectEqual(@as(i64, 0), newestTurnEndedAt(&.{ replied, untimed }));
    try std.testing.expectEqual(@as(i64, 0), newestTurnEndedAt(&.{compacted}));
    try std.testing.expectEqual(@as(i64, 0), newestTurnEndedAt(&.{}));
}

test "only a subagent has a purpose to show, and the list's search reads it with the name and the title" {
    var id = "sub".*;
    var purpose = "You audit the zebra crossing logic.".*;
    var subagent: ChildAgent = .{ .id = &id, .agent = .{ .role = .subagent }, .purpose = &purpose };
    var instance: ChildAgent = .{ .id = &id, .agent = .{ .role = .instance }, .purpose = &purpose };
    try std.testing.expectEqualStrings(&purpose, purposeOf(&subagent));
    // The first instance, an instance, and a subagent with none have no purpose.
    try std.testing.expectEqualStrings("", purposeOf(null));
    try std.testing.expectEqualStrings("", purposeOf(&instance));
    subagent.purpose = &.{};
    try std.testing.expectEqualStrings("", purposeOf(&subagent));

    const text = "You audit the zebra crossing logic.";
    // Only the purpose holds the word, in any case, whether or not there is a title.
    try std.testing.expect(matchesSearchText("auditor", "", text, "zebra"));
    try std.testing.expect(matchesSearchText("auditor", "", text, "ZEBRA"));
    try std.testing.expect(matchesSearchText("auditor", "Review the parser", text, "zebra"));
    // The name and the title still match, and a word none holds does not.
    try std.testing.expect(matchesSearchText("auditor", "Review the parser", text, "AUDITOR"));
    try std.testing.expect(matchesSearchText("auditor", "Review the parser", text, "parser"));
    try std.testing.expect(!matchesSearchText("auditor", "Review the parser", text, "giraffe"));
    try std.testing.expect(!matchesSearchText("auditor", "", "", "zebra"));
}

/// Main with one subagent on a real subagent host and its approval registry,
/// for whether the person hears of the subagent's approval: as it opens
/// (`approvalWaitsOnPerson`) or once main can no longer answer it
/// (`announceUnansweredApprovals`).
const ApprovalAttentionTest = struct {
    const App = struct {
        alloc: Allocator = std.testing.allocator,
        main_agent: agents.Agent = .{},
        child_agents: std.ArrayList(*ChildAgent) = .empty,
        child_handoffs: Handoffs = .{},
        approval_lender: ?*ChildAgent = null,
        attention_count: usize = 0,

        pub fn dispatchAttentionRequired(self: *App, _: *agents.Agent, _: u64, _: @import("../hooks/hooks.zig").AttentionKind) void {
            self.attention_count += 1;
        }
    };
    const Agents = Runtime(App);
    const work_id = "work-1";

    parent: subagent_child_state.TestParent,
    host: *subagent_tool_host.Runtime,
    app: App,
    child: ChildAgent,
    child_id: [7]u8,
    /// Only its address is read: a run in flight has a turn.
    turn: subagent_execution.TurnContext,

    fn init(self: *ApprovalAttentionTest, started_by: subagent_reports.StartedBy) !void {
        const alloc = std.testing.allocator;
        try self.parent.init(alloc);
        errdefer self.parent.deinit();
        self.host = try subagent_tool_host.Runtime.create(alloc, &self.parent.children, .{ .resolve_fn = noAuthority }, .{});
        errdefer self.host.deinit();
        self.app = .{};
        self.app.main_agent.session_persistence.subagent_host = self.host;
        self.child_id = "child-1".*;
        self.child = .{ .id = &self.child_id, .agent = .{ .role = .subagent } };
        self.child.agent.child_run = .{
            .child_id = &self.child_id,
            .admission = undefined,
            .authority_resolver = self.host.authorityResolver(),
            .work_id = if (started_by == .parent) @constCast(work_id) else &.{},
            .turn = &self.turn,
        };
        try self.app.child_agents.append(alloc, &self.child);
    }

    fn deinit(self: *ApprovalAttentionTest) void {
        const alloc = std.testing.allocator;
        self.app.child_agents.deinit(alloc);
        self.child.agent.approval_prompt.deinit(alloc);
        self.app.main_agent.session_persistence.subagent_host = null;
        self.host.deinit();
        self.parent.deinit();
    }

    fn noAuthority(_: ?*anyopaque, _: Allocator, _: []const u8) subagent_authority.HostResolveError!subagent_authority.HostAuthority {
        return error.HostAuthorityUnavailable;
    }

    /// Opens approval `id` on the child's prompt, as its worker's sync does,
    /// stamped as the tree's next prompt.
    fn ask(self: *ApprovalAttentionTest, id: u64) !void {
        _ = try self.child.agent.approval_prompt.syncRequest(std.testing.allocator, .{ .id = id, .label = "run ls" });
        self.child.approval_asked = id;
    }

    /// Registers approval `id` for main to answer, as the child's observer
    /// does before it posts the note; `markNoted` then counts the note.
    fn register(self: *ApprovalAttentionTest, id: u64) !void {
        var key: [32]u8 = undefined;
        try self.host.approvals.registerTool(
            try keyOf(&key, id),
            self.child.id,
            self.host.root_id,
            work_id,
            .{ .id = id, .label = "run ls" },
            .{ .id = "call-1", .name = "shell", .arguments_json = "{}" },
            &.{},
            .{ .context = self, .submit_fn = takeAnswer, .cancel_fn = noop, .pin_fn = pinned, .release_fn = noop },
            0,
        );
    }

    fn markNoted(self: *ApprovalAttentionTest, id: u64) !void {
        var key: [32]u8 = undefined;
        self.host.approvals.markNoted(try keyOf(&key, id));
    }

    /// Main answers approval `id` on its own worker: the binding goes, and the
    /// child's prompt still shows it until the child's next sync.
    fn mainDenies(self: *ApprovalAttentionTest, id: u64) !void {
        var key: [32]u8 = undefined;
        _ = try self.host.approvals.resolve(try keyOf(&key, id), self.child.id, .deny, null, 0);
    }

    fn announce(self: *ApprovalAttentionTest) usize {
        Agents.announceUnansweredApprovals(&self.app);
        return self.app.attention_count;
    }

    fn keyOf(buffer: *[32]u8, id: u64) ![]const u8 {
        return std.mem.print(buffer, "approval-{d}", .{id});
    }

    fn takeAnswer(
        _: *anyopaque,
        _: u64,
        response: permission_request.OwnedPermissionResponse,
        _: ?worker_runtime.WorkerRuntime.PermissionCommit,
    ) worker_runtime.WorkerRuntime.PermissionCommitError!worker_runtime.PermissionSubmissionResult {
        var owned = response;
        owned.deinit();
        return .accepted;
    }

    fn pinned(_: *anyopaque) bool {
        return true;
    }

    fn noop(_: *anyopaque) void {}
};

test "an approval main is to answer signals the person only after its note is posted and main can no longer answer it" {
    var t: ApprovalAttentionTest = undefined;
    try t.init(.parent);
    defer t.deinit();

    // The child's worker publishes the request before its observer posts
    // the note, so main does not know of it yet.
    try t.register(1);
    try t.ask(1);
    try std.testing.expectEqual(@as(usize, 0), t.announce());

    // Main runs: it may still answer.
    try t.markNoted(1);
    try std.testing.expect(t.app.main_agent.worker.beginDirectProcessing(5));
    try std.testing.expectEqual(@as(usize, 0), t.announce());

    // Main ends its work with the approval left open: the person hears once.
    t.app.main_agent.worker.finishProcessing();
    try std.testing.expectEqual(@as(usize, 1), t.announce());
    try std.testing.expectEqual(@as(usize, 1), t.announce());
}

test "an approval whose note was never posted gives no signal" {
    var t: ApprovalAttentionTest = undefined;
    try t.init(.parent);
    defer t.deinit();

    // The note failed, so the observer withdrew the request and refuses it,
    // while the child's prompt still shows it until its next sync.
    try t.ask(1);
    try std.testing.expectEqual(@as(usize, 0), t.announce());
}

test "an approval main answered gives no signal while the child's prompt still shows it" {
    var t: ApprovalAttentionTest = undefined;
    try t.init(.parent);
    defer t.deinit();

    try t.register(1);
    try t.markNoted(1);
    try t.ask(1);
    try t.mainDenies(1);
    try std.testing.expectEqual(@as(usize, 0), t.announce());

    // The next approval main leaves open is announced on its own.
    try t.register(2);
    try t.markNoted(2);
    try t.ask(2);
    try std.testing.expectEqual(@as(usize, 1), t.announce());
}

test "the confirmation of /permissions remember on a subagent's screen gives no signal" {
    var t: ApprovalAttentionTest = undefined;
    try t.init(.parent);
    defer t.deinit();

    // Main answered an earlier approval, which left its stamp unannounced.
    try t.register(1);
    try t.markNoted(1);
    try t.ask(1);
    try t.mainDenies(1);
    _ = try t.child.agent.approval_prompt.syncRequest(std.testing.allocator, null);
    try std.testing.expectEqual(@as(usize, 0), t.announce());

    try t.child.agent.approval_prompt.syncRuleManagement(
        std.testing.allocator,
        .{ .id = 2, .label = "Remember allow for this saved session", .confirmation_only = true },
        .{ .revoke = .{ .id = .{ .value = 1 }, .expected_generation = 1 } },
    );
    try std.testing.expectEqual(@as(usize, 0), t.announce());
}

test "only an approval main is to answer waits for main before the person hears of it" {
    // A turn the person typed on the subagent's screen.
    {
        var t: ApprovalAttentionTest = undefined;
        try t.init(.user);
        defer t.deinit();
        try t.register(1);
        try t.markNoted(1);
        try t.ask(1);
        try std.testing.expect(ApprovalAttentionTest.Agents.approvalWaitsOnPerson(&t.app, &t.child.agent));
        try std.testing.expectEqual(@as(usize, 0), t.announce());
    }
    // A command's `fx mcp call` in a run main started.
    {
        var t: ApprovalAttentionTest = undefined;
        try t.init(.parent);
        defer t.deinit();
        try t.ask(1);
        t.child.agent.approval_prompt.any_time = true;
        try std.testing.expect(ApprovalAttentionTest.Agents.approvalWaitsOnPerson(&t.app, &t.child.agent));
        try std.testing.expectEqual(@as(usize, 0), t.announce());
    }
    // An approval main is to answer, and main's own.
    {
        var t: ApprovalAttentionTest = undefined;
        try t.init(.parent);
        defer t.deinit();
        try t.ask(1);
        try std.testing.expect(!ApprovalAttentionTest.Agents.approvalWaitsOnPerson(&t.app, &t.child.agent));
        try std.testing.expect(ApprovalAttentionTest.Agents.approvalWaitsOnPerson(&t.app, &t.app.main_agent));
    }
}

test "monitor activity: instanceState reports monitoring with lower priority than working and user waits, and excludes reminders" {
    const alloc = std.testing.allocator;
    var agent: agents.Agent = .{ .monitors = .{ .alloc = alloc } };
    defer agent.monitors.deinit();
    defer agent.approval_prompt.deinit(alloc);

    try std.testing.expectEqualStrings("monitoring", InstanceState.monitoring.label());
    try std.testing.expectEqual(Urgency.working, InstanceState.monitoring.urgency());
    try std.testing.expectEqual(render_input.AgentStateTone.active, InstanceState.monitoring.tone());
    try std.testing.expectEqual(Busiest.working, busyAs(.monitoring).?);
    try std.testing.expect(waitsForUserAs(.monitoring) == null);
    try std.testing.expectEqual(InstanceState.working, moreUrgent(.working, .monitoring));
    try std.testing.expectEqual(InstanceState.monitoring, moreUrgent(.monitoring, .finished));
    try std.testing.expectEqual(InstanceState.monitoring, moreUrgent(.monitoring, .idle));

    // Reminder alone stays idle.
    const rem_id = try agent.monitors.start(alloc, .{ .label = "daily", .prompt = "Check CI", .every = "1d" }, .{ .reminder = "" }, 999_000 - 86_400_000);
    defer alloc.free(rem_id);
    try std.testing.expectEqual(InstanceState.idle, instanceStateWithMonitors(&agent, false, .done, .live, true));

    // Active stream watch reports monitoring and outranks unseen finished.
    const mon_id = try agent.monitors.start(alloc, .{ .label = "poll", .command = "sleep 60", .until = null }, .{ .stream = "shell-1" }, 0);
    defer alloc.free(mon_id);
    agent.finished_unseen = true;
    try std.testing.expectEqual(InstanceState.monitoring, instanceStateWithMonitors(&agent, false, .done, .live, true));
    // Snapshot reads (crash reports) do not take the monitor lock.
    const snap: worker_runtime.StateSnapshot = .{};
    try std.testing.expectEqual(InstanceState.finished, instanceStateWithMonitors(&agent, false, .done, .{ .snapshot = &snap }, true));

    // Foreground turn, user recovery wait, and approval all outrank monitoring.
    agent.worker.worker_processing = true;
    try std.testing.expectEqual(InstanceState.working, instanceStateWithMonitors(&agent, false, .done, .live, true));
    agent.worker.worker_processing = false;

    try std.testing.expectEqual(InstanceState.needs_you, instanceStateWithMonitors(&agent, true, .done, .live, true));
    try std.testing.expect(try agent.approval_prompt.syncRequest(alloc, .{ .label = "shell.run echo hi" }));
    try std.testing.expectEqual(InstanceState.needs_approval, instanceStateWithMonitors(&agent, false, .done, .live, true));
    agent.approval_prompt.clear(alloc);

    try std.testing.expect(agent.monitors.remove(mon_id));
    agent.finished_unseen = false;
    try std.testing.expectEqual(InstanceState.idle, instanceStateWithMonitors(&agent, false, .done, .live, true));
}

test "agentWaitsForSignIn sees a hidden worker's sign-in wait before its status event drains" {
    const FakeApp = struct {
        main_agent: agents.Agent = .{},
        other_agent: agents.Agent = .{},
        child_agents: std.ArrayList(*ChildAgent) = .empty,
        main_screen: ScreenSlot = .{},
        screen_owner: ?*agents.Agent = null,
        shell: struct {} = .{},
    };
    var app: FakeApp = .{};
    app.screen_owner = &app.other_agent;
    defer app.main_agent.worker.deinit(std.testing.allocator);
    defer app.other_agent.worker.deinit(std.testing.allocator);

    try std.testing.expect(!Runtime(FakeApp).agentWaitsForSignIn(&app, &app.main_agent));
    app.main_agent.worker.setRecoverySignInWaiting(true);
    try std.testing.expect(Runtime(FakeApp).agentWaitsForSignIn(&app, &app.main_agent));
    app.main_agent.worker.requestRecoveryContinue();
    try std.testing.expect(!Runtime(FakeApp).agentWaitsForSignIn(&app, &app.main_agent));
}

test "postDelivery and postAndWait set delivery_posted before waking and consume the mark once" {
    const Wake = struct {
        var count: std.atomic.Value(u32) = .init(0);
        var mark_seen: std.atomic.Value(bool) = .init(false);
        var target_handoffs: std.atomic.Value(?*Handoffs) = .init(null);
        var settle_post: std.atomic.Value(?*Post) = .init(null);

        fn onWake() void {
            if (target_handoffs.load(.acquire)) |h| {
                mark_seen.store(h.delivery_posted.load(.seq_cst), .release);
            }
            _ = count.fetchAdd(1, .acq_rel);
            if (settle_post.swap(null, .acq_rel)) |post| post.settle(.taken);
        }
    };
    defer loop_wake.disarm();
    defer Wake.target_handoffs.store(null, .release);
    defer Wake.settle_post.store(null, .release);

    var handoffs: Handoffs = .{};
    defer {
        for (handoffs.reports.items) |post| post.destroy();
        handoffs.deinit();
    }
    var host: subagent_tool_host.Runtime = undefined;
    Wake.target_handoffs.store(&handoffs, .release);

    // 1. postDelivery sets the mark before notify and wakes an armed loop once.
    Wake.count.store(0, .release);
    Wake.mark_seen.store(false, .release);
    loop_wake.arm(Wake.onWake);
    try postDelivery(&handoffs, &host, .{ .report = .{ .agent = "reviewer", .child_id = "c1", .work_id = "w1", .outcome = .completed, .output = "done" } }, null);
    try std.testing.expectEqual(@as(u32, 1), Wake.count.load(.acquire));
    try std.testing.expect(Wake.mark_seen.load(.acquire));
    try std.testing.expect(handoffs.takeDeliveryPosted());
    // Consumed: polling again while the report stays queued does not re-trigger.
    try std.testing.expect(!handoffs.takeDeliveryPosted());

    // 2. postAndWait sets the mark before notify and wakes an armed loop once.
    var turn: subagent_execution.TurnContext = undefined;
    var post: Post = .{ .turn = &turn };
    var cancel: std.atomic.Value(bool) = .init(false);
    Wake.count.store(0, .release);
    Wake.mark_seen.store(false, .release);
    Wake.settle_post.store(&post, .release);
    loop_wake.arm(Wake.onWake);
    try postAndWait(&handoffs, &post, &cancel);
    try std.testing.expectEqual(@as(u32, 1), Wake.count.load(.acquire));
    try std.testing.expect(Wake.mark_seen.load(.acquire));
    try std.testing.expect(handoffs.takeDeliveryPosted());
    try std.testing.expect(!handoffs.takeDeliveryPosted());

    // 3. Closed hand-offs neither mark nor wake.
    handoffs.closed = true;
    Wake.count.store(0, .release);
    loop_wake.arm(Wake.onWake);
    try std.testing.expectError(error.AgentGone, postDelivery(&handoffs, &host, .{ .report = .{ .agent = "reviewer", .child_id = "c1", .work_id = "w2", .outcome = .completed, .output = "late" } }, null));
    try std.testing.expectError(error.Cancelled, postAndWait(&handoffs, &post, &cancel));
    try std.testing.expectEqual(@as(u32, 0), Wake.count.load(.acquire));
    try std.testing.expect(!handoffs.takeDeliveryPosted());
}

test "cache warming stop: cancelAllCacheWarmers visits open main, subagents, and launched instances" {
    const alloc = std.testing.allocator;
    const FakeApp = struct {
        main_agent: agents.Agent = .{},
        child_agents: std.ArrayList(*ChildAgent) = .empty,
        instances: struct { first_open: bool = true } = .{},
    };
    var app: FakeApp = .{};
    defer app.main_agent.session.deinit(alloc);
    defer app.child_agents.deinit(alloc);

    const sub = try alloc.create(ChildAgent);
    defer {
        sub.agent.session.deinit(alloc);
        alloc.destroy(sub);
    }
    sub.* = .{ .id = @constCast("sub-1"), .agent = .{ .role = .subagent } };

    const inst = try alloc.create(ChildAgent);
    defer {
        inst.agent.session.deinit(alloc);
        alloc.destroy(inst);
    }
    inst.* = .{ .id = @constCast("inst-1"), .agent = .{ .role = .instance } };

    try app.child_agents.append(alloc, sub);
    try app.child_agents.append(alloc, inst);

    Runtime(FakeApp).cancelAllCacheWarmers(&app, "logout");
    try std.testing.expectEqual(@as(u64, 1), app.main_agent.session.warmingEpoch());
    try std.testing.expectEqual(@as(u64, 1), sub.agent.session.warmingEpoch());
    try std.testing.expectEqual(@as(u64, 1), inst.agent.session.warmingEpoch());

    // Once the first instance closes, cancelAllCacheWarmers skips main_agent.
    app.instances.first_open = false;
    Runtime(FakeApp).cancelAllCacheWarmers(&app, "logout");
    try std.testing.expectEqual(@as(u64, 1), app.main_agent.session.warmingEpoch());
    try std.testing.expectEqual(@as(u64, 2), sub.agent.session.warmingEpoch());
    try std.testing.expectEqual(@as(u64, 2), inst.agent.session.warmingEpoch());
}

test "full transcript screen isolation: attach clears while visitScreen preserves without guard reports" {
    const alloc = std.testing.allocator;
    const View = composer_stash.State.ComposerView;
    const WindowTask = std.meta.Child(std.meta.Child(@FieldType(@FieldType(TranscriptRuntime, "full_transcript_window_load"), "task")));
    const FakeInput = struct {
        edit: std.meta.Child(@FieldType(View, "edit")) = .{},
        entities: std.meta.Child(@FieldType(View, "entities")) = .{},
        edit_history: std.meta.Child(@FieldType(View, "edit_history")) = .{},
        vertical_navigation: std.meta.Child(@FieldType(View, "vertical_navigation")) = .{},
        composer_history: std.meta.Child(@FieldType(View, "composer_history")) = .{},
        picker: std.meta.Child(@FieldType(View, "picker")) = .{},
        edit_state: struct { input: struct { items: []const u8 = "" } = .{} } = .{},
        fn composerStashView(self: *@This()) View {
            return .{
                .edit = &self.edit,
                .entities = &self.entities,
                .edit_history = &self.edit_history,
                .vertical_navigation = &self.vertical_navigation,
                .composer_history = &self.composer_history,
                .picker = &self.picker,
            };
        }
        fn inputResetState(_: *@This()) struct {
            fn clearCurrent(_: @This(), _: Allocator) void {}
        } {
            return .{};
        }
    };
    const FakeApp = struct {
        alloc: Allocator,
        main_agent: agents.Agent = .{},
        main_screen: ScreenSlot = .{},
        child_agents: std.ArrayList(*ChildAgent) = .empty,
        agent_on_screen: ?*ChildAgent = null,
        screen_owner: ?*agents.Agent = null,
        question_lender: ?*ChildAgent = null,
        approval_lender: ?*ChildAgent = null,
        wait_card_lender: ?*ChildAgent = null,
        instances: struct {
            agents_menu: struct { open: bool = false, draft: ?composer_stash.State = null } = .{},
            first_open: bool = true,
        } = .{},
        shell: TranscriptRuntime,
        pacer: AssistantPacer = .{},
        fast_mode: bool = false,
        input_runtime: FakeInput = .{},
    };
    const Agents = Runtime(FakeApp);
    const Noop = struct {
        fn run(_: void, _: *FakeApp, _: *agents.Agent) anyerror!void {}
    };

    var sink = try std.Io.Dir.openFileAbsolute(std.testing.io, "/dev/null", .{ .mode = .write_only });
    defer sink.close(io_mod.getIo());
    var child_id = "inst-2".*;
    var child: ChildAgent = .{
        .id = &child_id,
        .agent = .{ .role = .instance },
        .view_built = true,
        .session_attached = true,
    };
    defer child.screen.deinit(alloc);
    defer child.agent.worker.deinit(alloc);

    var app: FakeApp = .{
        .alloc = alloc,
        .shell = .{
            .stdout_file = sink,
            .layout = .{ .rows = 24, .cols = 80, .content_bottom = 20, .divider_top_row = 21, .input_row = 22 },
        },
    };
    defer app.main_screen.deinit(alloc);
    defer app.main_agent.worker.deinit(alloc);
    defer app.shell.deinit(alloc);
    defer app.pacer.deinit(alloc);
    defer app.child_agents.deinit(alloc);
    try app.child_agents.append(alloc, &child);

    app.shell.full_transcript.depth = .full;
    app.shell.full_transcript_installed_page = .{
        .source = .{ .request = .{ .content_revision = 0, .cols = 80, .anchor = .tail }, .range = .{ .start = 0, .end = 0 } },
        .projection = .{ .styles = .{} },
    };

    try Agents.visitScreen(&app, &child.agent, &child.screen, {}, Noop.run);
    try std.testing.expect(app.shell.full_transcript_installed_page != null);
    try std.testing.expectEqual(@TypeOf(app.shell.full_transcript.depth).full, app.shell.full_transcript.depth);

    const reports_before = input_loop_guard.reportCountForTest();
    input_loop_guard.enter();
    defer input_loop_guard.leave();

    Agents.attach(&app, &child);
    try std.testing.expect(app.shell.full_transcript_installed_page == null);
    try std.testing.expectEqual(@TypeOf(app.shell.full_transcript.depth).inline_mode, app.shell.full_transcript.depth);
    try std.testing.expectEqual(reports_before, input_loop_guard.reportCountForTest());

    app.shell.full_transcript_installed_page = .{
        .source = .{ .request = .{ .content_revision = 0, .cols = 80, .anchor = .tail }, .range = .{ .start = 0, .end = 0 } },
        .projection = .{ .styles = .{} },
    };
    const task = try std.heap.c_allocator.create(WindowTask);
    task.* = .{
        .request = .{
            .page_request = app.shell.full_transcript_installed_page.?.source.request,
            .target_offset = 0,
            .start_row = 0,
            .row_count = 4,
        },
        .projection = &app.shell.full_transcript_installed_page.?.projection,
        .capability = null,
    };
    app.shell.full_transcript_window_load.task = task;

    Agents.attach(&app, null);
    try std.testing.expect(app.shell.full_transcript_installed_page != null);
    try std.testing.expect(app.shell.full_transcript_installed_page_retired);
    try std.testing.expect(task.cancel_requested.load(.acquire));
    try std.testing.expectEqual(reports_before, input_loop_guard.reportCountForTest());
}

test "noteChildTurnBegun and endAndFollowUserWork clear stale taint without dropping concurrent peer steering" {
    const alloc = std.testing.allocator;
    const subagent_domain = @import("../subagent/domain.zig");
    const TestApp = struct {
        alloc: Allocator,
        main_agent: agents.Agent = .{},
        child_agents: std.ArrayList(*ChildAgent) = .empty,
        screen_owner: ?*agents.Agent = null,
    };
    const Helpers = struct {
        fn noAuthority(_: ?*anyopaque, _: Allocator, _: []const u8) subagent_authority.HostResolveError!subagent_authority.HostAuthority {
            return error.HostAuthorityUnavailable;
        }

        fn makePrompt(a: Allocator, text: []const u8, author: types.MessageAuthor, peer_tainted: bool) !worker_runtime.QueuedPrompt {
            return .{
                .author = author,
                .peer_tainted = peer_tainted,
                .prompt = try a.dupe(u8, text),
                .images = &.{},
                .model = try a.dupe(u8, "test-model"),
                .api_key = try a.dupe(u8, "test-key"),
                .permission_mode = .auto,
                .history = try a.alloc(types.HistoryTurn, 0),
                .grants = try a.alloc(types.PermissionGrant, 0),
            };
        }

        fn activeWorkInfo(parent: *subagent_child_state.TestParent, a: Allocator, child_id: []const u8) !struct { peer_tainted: bool, mode: types.PermissionMode } {
            var lock = parent.stateStore().acquireLock();
            defer lock.release();
            var reg = try parent.stateStore().load(a);
            defer reg.deinit(a);
            const active = reg.findById(child_id).?.active.?;
            return .{ .peer_tainted = active.peer_tainted, .mode = active.permission_mode };
        }
    };

    var parent: subagent_child_state.TestParent = undefined;
    try parent.init(alloc);
    defer parent.deinit();
    var registry = try subagent_child_state.Registry.init(alloc, parent.parent.id());
    defer registry.deinit(alloc);
    var init_work: subagent_child_state.ActiveWork = .{
        .id = try alloc.dupe(u8, "work-0"),
        .message = try alloc.dupe(u8, "init"),
        .permission_mode = .auto,
        .created_at_ms = 1,
    };
    defer init_work.deinit(alloc);
    try registry.appendPersistent(alloc, "child-1", "worker", "", init_work);
    try parent.stateStore().save(alloc, registry);
    try registry.finish(alloc, "child-1", "work-0", .completed, null);
    try parent.stateStore().save(alloc, registry);

    const host = try subagent_tool_host.Runtime.create(alloc, &parent.children, .{ .resolve_fn = Helpers.noAuthority }, .{});
    defer host.deinit();

    var app: TestApp = .{ .alloc = alloc };
    defer app.child_agents.deinit(alloc);
    defer app.main_agent.worker.deinit(alloc);
    app.main_agent.session_persistence.subagent_host = host;

    var child_id = "child-1".*;
    var child: ChildAgent = .{ .id = &child_id, .agent = .{ .role = .subagent } };
    defer child.agent.worker.deinit(alloc);
    const admission = try subagent_domain.captureAdmission(alloc, .{
        .parent_id = parent.parent.id(),
        .source_id = parent.parent.id(),
        .model = "test-model",
        .effort = .auto,
        .permission_mode = .yolo,
        .rules = .{},
    });
    child.agent.child_run = .{
        .child_id = try alloc.dupe(u8, "child-1"),
        .admission = admission,
        .authority_resolver = host.authorityResolver(),
    };
    defer if (child.agent.child_run) |*run| {
        if (run.turn_work_id.len > 0) Runtime(TestApp).endUserWork(alloc, host, run, &child.agent.worker, .completed, "");
        run.deinit(alloc);
        child.agent.child_run = null;
    };
    try app.child_agents.append(alloc, &child);
    const run = &child.agent.child_run.?;

    // A clean user turn clears stale `acquired_peer_taint` and records `.ask` fallback mode.
    {
        run.markPeerTainted();
        try child.agent.worker.enqueuePrompt(alloc, try Helpers.makePrompt(alloc, "clean", .user, false));
        const work = (try child.agent.worker.tryTakeNextWork(alloc)) orelse return error.TestUnexpectedResult;
        defer worker_runtime.freeWorkItem(alloc, work);
        defer child.agent.worker.finishProcessing();

        Runtime(TestApp).noteChildTurnBegun(&app, &child.agent, .user);
        try std.testing.expect(run.turn_work_id.len > 0);
        try std.testing.expect(!run.acquired_peer_taint.load(.acquire));
        const info = try Helpers.activeWorkInfo(&parent, alloc, "child-1");
        try std.testing.expect(!info.peer_tainted);
        try std.testing.expectEqual(types.PermissionMode.ask, info.mode);
        Runtime(TestApp).endUserWork(alloc, host, run, &child.agent.worker, .completed, "");
    }

    // A user turn that already absorbed peer-tainted steering stays tainted and promotes the host work,
    // while keeping `.ask` fallback mode even when the prior admission was `.yolo`.
    {
        try child.agent.worker.enqueuePrompt(alloc, try Helpers.makePrompt(alloc, "clean-start", .user, false));
        const work = (try child.agent.worker.tryTakeNextWork(alloc)) orelse return error.TestUnexpectedResult;
        defer worker_runtime.freeWorkItem(alloc, work);
        defer child.agent.worker.finishProcessing();
        try child.agent.worker.postMail(alloc, try Helpers.makePrompt(alloc, "peer steer", .peer, true));
        switch (try child.agent.worker.takeSteeringBoundary(alloc, work.prompt.turn_id, .model)) {
            .continue_turn => |msgs| worker_runtime.freeSteeringMessages(alloc, msgs),
            else => return error.TestUnexpectedResult,
        }
        run.markPeerTainted();

        Runtime(TestApp).noteChildTurnBegun(&app, &child.agent, .user);
        try std.testing.expect(run.turn_work_id.len > 0);
        try std.testing.expect(run.acquired_peer_taint.load(.acquire));
        const info = try Helpers.activeWorkInfo(&parent, alloc, "child-1");
        try std.testing.expect(info.peer_tainted);
        try std.testing.expectEqual(types.PermissionMode.ask, info.mode);

        // `endAndFollowUserWork` hands off to a clean turn and clears stale taint.
        run.handed_off = true;
        child.agent.worker.hand_off_prompt_turn_id = work.prompt.turn_id + 100;
        Runtime(TestApp).endAndFollowUserWork(alloc, host, run, &child.agent.worker, .completed, "");
        try std.testing.expect(run.turn_work_id.len > 0);
        try std.testing.expect(!run.acquired_peer_taint.load(.acquire));
        const clean_next = try Helpers.activeWorkInfo(&parent, alloc, "child-1");
        try std.testing.expect(!clean_next.peer_tainted);
        Runtime(TestApp).endUserWork(alloc, host, run, &child.agent.worker, .completed, "");
    }

    // `endAndFollowUserWork` handing off to an already-tainted turn keeps `acquired_peer_taint`
    // and promotes taint on the newly opened user work.
    {
        try child.agent.worker.enqueuePrompt(alloc, try Helpers.makePrompt(alloc, "next-tainted", .user, true));
        const work = (try child.agent.worker.tryTakeNextWork(alloc)) orelse return error.TestUnexpectedResult;
        defer worker_runtime.freeWorkItem(alloc, work);
        defer child.agent.worker.finishProcessing();
        run.handed_off = true;
        child.agent.worker.hand_off_prompt_turn_id = work.prompt.turn_id;
        Runtime(TestApp).endAndFollowUserWork(alloc, host, run, &child.agent.worker, .completed, "");
        try std.testing.expect(run.turn_work_id.len > 0);
        try std.testing.expect(run.acquired_peer_taint.load(.acquire));
        const tainted_next = try Helpers.activeWorkInfo(&parent, alloc, "child-1");
        try std.testing.expect(tainted_next.peer_tainted);
        Runtime(TestApp).endUserWork(alloc, host, run, &child.agent.worker, .completed, "");
    }

    // Failing to open turn work restores prior taint instead of clearing it.
    {
        var missing_id = "missing-child".*;
        child.id = &missing_id;
        defer child.id = &child_id;
        run.markPeerTainted();
        try child.agent.worker.enqueuePrompt(alloc, try Helpers.makePrompt(alloc, "clean-missing", .user, false));
        const work = (try child.agent.worker.tryTakeNextWork(alloc)) orelse return error.TestUnexpectedResult;
        defer worker_runtime.freeWorkItem(alloc, work);
        defer child.agent.worker.finishProcessing();

        Runtime(TestApp).noteChildTurnBegun(&app, &child.agent, .user);
        try std.testing.expectEqual(@as(usize, 0), run.turn_work_id.len);
        try std.testing.expect(run.acquired_peer_taint.load(.acquire));
    }

    // Concurrent peer steering arriving while `beginTurnWork` is blocked on the
    // state store lock is neither overwritten back to false nor missed on the host work.
    if (comptime !builtin.single_threaded) {
        run.markPeerTainted();
        try child.agent.worker.enqueuePrompt(alloc, try Helpers.makePrompt(alloc, "raced", .user, false));
        const work = (try child.agent.worker.tryTakeNextWork(alloc)) orelse return error.TestUnexpectedResult;
        defer worker_runtime.freeWorkItem(alloc, work);
        defer child.agent.worker.finishProcessing();

        var store_lock = parent.stateStore().acquireLock();
        var released = false;
        defer if (!released) store_lock.release();

        const Runner = struct {
            fn call(a: *TestApp, agent: *agents.Agent) void {
                Runtime(TestApp).noteChildTurnBegun(a, agent, .user);
            }
        };
        const thread = try std.Thread.spawn(.{}, Runner.call, .{ &app, &child.agent });
        var joined = false;
        defer {
            if (!released) {
                store_lock.release();
                released = true;
            }
            if (!joined) thread.join();
        }

        const deadline = io_mod.awakeMilliTimestamp() + 5_000;
        while (run.acquired_peer_taint.load(.acquire)) {
            if (io_mod.awakeMilliTimestamp() >= deadline) return error.TestUnexpectedResult;
            std.Thread.yield() catch {};
        }

        try child.agent.worker.postMail(alloc, try Helpers.makePrompt(alloc, "late peer steer", .peer, true));
        switch (try child.agent.worker.takeSteeringBoundary(alloc, work.prompt.turn_id, .model)) {
            .continue_turn => |msgs| worker_runtime.freeSteeringMessages(alloc, msgs),
            else => return error.TestUnexpectedResult,
        }
        run.markPeerTainted();

        store_lock.release();
        released = true;
        thread.join();
        joined = true;

        try std.testing.expect(run.turn_work_id.len > 0);
        try std.testing.expect(run.acquired_peer_taint.load(.acquire));
        const info = try Helpers.activeWorkInfo(&parent, alloc, "child-1");
        try std.testing.expect(info.peer_tainted);
        Runtime(TestApp).endUserWork(alloc, host, run, &child.agent.worker, .completed, "");
    }
}
