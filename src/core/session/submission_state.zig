//! What an agent's prompt submission is waiting on: the prompt the composer
//! handed over and how far it got. The agents folder holds one per agent, so
//! this file imports nothing from the screen;
//! `src/core/app/input_submit_runtime.zig` runs it.

const std = @import("std");
const types = @import("../shared/types.zig");
const worker_runtime = @import("../agent/worker_runtime.zig");
const compaction_activity = @import("../output/compaction_activity.zig");
const turn_clock = @import("../output/turn_clock.zig");
const Wait = @import("../wait/wait.zig").Wait;

pub const PendingPhase = enum {
    awaiting_frame,
    awaiting_adoption,
    adopted,
    awaiting_auth,
    /// The prompt is adopted and waits for a setting change's ConfigChange check to finish (R2.1). Nothing starts
    /// until the check is applied, and the turn-start hold stays with the prompt.
    awaiting_hook_check,
    queued,
};

pub const PendingPhaseError = error{InvalidPendingPhase};

/// Where the agent of a waiting prompt is: on screen, or hidden behind another agent.
pub const PromptView = enum { on_screen, off_screen };

pub const PendingPromptDraft = struct {
    turn_id: u64,
    prompt: []u8,
    images: []types.ImageAttachment,
    skill_display_spans: []worker_runtime.SkillDisplaySpan,
    /// The id of the prompt's `input_accepted` line in the session log, written when the prompt left the composer
    /// (`WorkerRuntime.acceptUserInput`), or null when the session keeps no log. The draft holds it until the
    /// worker takes the prompt with it, and withdraws it if the prompt leaves first.
    input_id: ?u64 = null,

    pub fn deinit(self: PendingPromptDraft, alloc: std.mem.Allocator) void {
        alloc.free(self.prompt);
        types.freeImageAttachmentSlice(alloc, self.images);
        worker_runtime.freeSkillDisplaySpans(alloc, self.skill_display_spans);
    }
};

pub const PendingSubmission = struct {
    draft: PendingPromptDraft,
    phase: PendingPhase = .awaiting_frame,
    credential_admitted: bool = false,
    /// Borrowed static `@tagName(source)` for the credential admitted on this submission.
    admitted_source_name: ?[]const u8 = null,
    /// Owned account ID for the credential admitted on this submission.
    admitted_account_id: ?[]u8 = null,
    /// Owned team ID for the credential admitted on this submission.
    admitted_team_id: ?[]u8 = null,
    skill_refresh_generation: ?u64 = null,
    /// When the prompt began to wait for its skill refresh, on the awake
    /// clock; null until it waits.
    skill_refresh_wait_started_ms: ?i64 = null,
    /// When the prompt began to wait for an MCP config reload, on the awake
    /// clock, or for its skill refresh before it, since the two waits share
    /// one limit; null until it waits.
    mcp_reload_wait_started_ms: ?i64 = null,
    /// The setup step the prompt waits for now. Cleared when it leaves a
    /// state that shows itself, so its next wait starts then. The activity
    /// row names no step: it says Working on `clock`.
    wait: ?Wait = null,
    /// The activity row's clock, from the prompt's Enter (`startClock`).
    clock: ?turn_clock.PromptClock = null,

    pub fn init(draft: PendingPromptDraft) PendingSubmission {
        std.debug.assert(draft.turn_id != 0);
        return .{ .draft = draft };
    }

    pub fn deinit(self: *PendingSubmission, alloc: std.mem.Allocator) void {
        self.clearAdmittedCredential(alloc);
        self.draft.deinit(alloc);
        self.* = undefined;
    }

    /// Records the credential admitted for this submission. `source_name` is a
    /// borrowed static tag name; `account_id` and `team_id` are copied and
    /// owned by this submission. Leaves prior fields intact on allocation failure.
    pub fn setAdmittedCredential(
        self: *PendingSubmission,
        alloc: std.mem.Allocator,
        source_name: ?[]const u8,
        account_id: ?[]const u8,
        team_id: ?[]const u8,
    ) std.mem.Allocator.Error!void {
        const owned_account = if (account_id) |id| try alloc.dupe(u8, id) else null;
        errdefer if (owned_account) |id| alloc.free(id);
        const owned_team = if (team_id) |id| try alloc.dupe(u8, id) else null;
        if (self.admitted_account_id) |old| alloc.free(old);
        if (self.admitted_team_id) |old| alloc.free(old);
        self.admitted_source_name = source_name;
        self.admitted_account_id = owned_account;
        self.admitted_team_id = owned_team;
    }

    pub fn clearAdmittedCredential(self: *PendingSubmission, alloc: std.mem.Allocator) void {
        if (self.admitted_account_id) |id| alloc.free(id);
        if (self.admitted_team_id) |id| alloc.free(id);
        self.admitted_source_name = null;
        self.admitted_account_id = null;
        self.admitted_team_id = null;
    }

    /// Whether the prompt waits in a state that shows itself: a sign-in, or
    /// the hook check's working line.
    pub fn showsOwnState(self: PendingSubmission) bool {
        return self.phase == .awaiting_auth or self.phase == .awaiting_hook_check;
    }

    /// Whether the person signs in for the prompt, the one wait on the person
    /// that holds its clock still. A hook check is fx's own work and counts.
    pub fn waitsOnPerson(self: PendingSubmission) bool {
        return self.phase == .awaiting_auth;
    }

    /// Starts the activity row's clock at the prompt's Enter, or when a held
    /// prompt takes the waiting place.
    pub fn startClock(self: *PendingSubmission, now_ms: i64) void {
        self.clock = .start(self.draft.turn_id, now_ms);
    }

    /// Holds the clock still while the person signs in, and lets it go on
    /// from where it stopped after. Call whenever the phase may have changed.
    pub fn syncClock(self: *PendingSubmission, now_ms: i64) void {
        const clock = self.clock orelse return;
        self.clock = clock.synced(self.waitsOnPerson(), now_ms);
    }

    pub fn ownsTurnStartHold(self: PendingSubmission) bool {
        return self.phase != .queued;
    }

    pub fn markFrameCommitted(self: *PendingSubmission) bool {
        if (self.phase != .awaiting_frame) return false;
        self.phase = .awaiting_adoption;
        return true;
    }

    pub fn markAdopted(self: *PendingSubmission) PendingPhaseError!void {
        if (self.phase != .awaiting_adoption) return error.InvalidPendingPhase;
        self.phase = .adopted;
    }

    pub fn markQueued(self: *PendingSubmission) bool {
        if (self.phase != .adopted) return false;
        self.phase = .queued;
        return true;
    }
};

pub const PendingSkillRefresh = enum {
    pending,
    current,
};

/// Whether a reload of a changed MCP config still runs before a waiting
/// prompt's turn.
pub const PendingMcpReload = enum {
    pending,
    current,
};

/// How long a prompt waits for the skill refresh it asked for. A prompt
/// holds the turn start while it waits, so a refresh that never finishes
/// would hold every turn behind it (R2.3).
pub const skill_refresh_wait_ms: i64 = 5_000;

/// Whether a prompt that began to wait for its skill refresh at `started_ms`
/// still waits at `now_ms`. After that it goes with the catalog fx already
/// has.
pub fn waitsForSkillRefresh(started_ms: i64, now_ms: i64) bool {
    return now_ms - started_ms < skill_refresh_wait_ms;
}

test "a prompt waits for its skill refresh only until the limit" {
    try std.testing.expect(waitsForSkillRefresh(1_000, 1_000));
    try std.testing.expect(waitsForSkillRefresh(1_000, 1_000 + skill_refresh_wait_ms - 1));
    try std.testing.expect(!waitsForSkillRefresh(1_000, 1_000 + skill_refresh_wait_ms));
    // A clock that moved back counts as no wait yet.
    try std.testing.expect(waitsForSkillRefresh(1_000, 500));
}

/// How long a prompt waits for the reload of a changed MCP config, as long
/// as it waits for a skill refresh, and counted from the start of that wait
/// when there was one, so a prompt waits no longer for both. The reload
/// reads the config off the terminal's thread and waits on each mod pin
/// another fx holds, so a busy pin would otherwise hold the turn too (R2.3).
pub const mcp_reload_wait_ms: i64 = skill_refresh_wait_ms;

/// Whether a prompt that began to wait for an MCP reload at `started_ms`
/// still waits at `now_ms`. After that it goes with the servers fx has.
pub fn waitsForMcpReload(started_ms: i64, now_ms: i64) bool {
    return now_ms - started_ms < mcp_reload_wait_ms;
}

test "a prompt waits for an MCP reload only until the limit, as long as for a skill refresh" {
    try std.testing.expectEqual(skill_refresh_wait_ms, mcp_reload_wait_ms);
    try std.testing.expect(waitsForMcpReload(1_000, 1_000));
    try std.testing.expect(waitsForMcpReload(1_000, 1_000 + mcp_reload_wait_ms - 1));
    try std.testing.expect(!waitsForMcpReload(1_000, 1_000 + mcp_reload_wait_ms));
    try std.testing.expect(waitsForMcpReload(1_000, 500));
}

/// What the launch prompt does on a loop turn after the first frame. Pure.
const LaunchPromptStep = enum {
    submit,
    /// A menu holds the composer as its search box, such as the picker that
    /// asks where the launch's session works (D112), or a menu the person
    /// opened over it: the prompt waits until no menu does.
    wait,
    /// The picker closed and opened none, or opened another session: the
    /// prompt goes to the composer, unsent, so nothing runs that the person
    /// did not choose.
    to_composer,
};

pub fn launchPromptStep(waits_for_pick: bool, menu_holds_composer: bool) LaunchPromptStep {
    if (menu_holds_composer) return .wait;
    return if (waits_for_pick) .to_composer else .submit;
}

test "a launch prompt waits while a menu holds the composer, and goes to the composer when the picker opened none (D112)" {
    try std.testing.expectEqual(LaunchPromptStep.submit, launchPromptStep(false, false));
    // A menu's search is the composer, so no prompt is typed into it or sent from it.
    try std.testing.expectEqual(LaunchPromptStep.wait, launchPromptStep(false, true));
    try std.testing.expectEqual(LaunchPromptStep.wait, launchPromptStep(true, true));
    try std.testing.expectEqual(LaunchPromptStep.to_composer, launchPromptStep(true, false));
}

/// A session id the launch prompt is for, kept without an allocation.
const LaunchSession = struct {
    const max_bytes = 256;
    buf: [max_bytes]u8 = undefined,
    len: usize = 0,

    /// Keeps `id`; false, keeping none, when it is too long for an id.
    pub fn set(self: *LaunchSession, id: []const u8) bool {
        if (id.len == 0 or id.len > max_bytes) {
            self.len = 0;
            return false;
        }
        @memcpy(self.buf[0..id.len], id);
        self.len = id.len;
        return true;
    }

    /// Whether the prompt is for session `id`.
    pub fn is(self: *const LaunchSession, id: []const u8) bool {
        return self.len > 0 and std.mem.eql(u8, self.buf[0..self.len], id);
    }
};

test "a launch prompt is only for the session the launch named (D112)" {
    var session: LaunchSession = .{};
    try std.testing.expect(!session.is("abc"));
    try std.testing.expect(session.set("abc"));
    try std.testing.expect(session.is("abc"));
    try std.testing.expect(!session.is("abd"));
    try std.testing.expect(!session.is(""));
    const long: [LaunchSession.max_bytes + 1]u8 = @splat('a');
    try std.testing.expect(!session.set(&long));
    try std.testing.expect(!session.is("abc"));
}

/// What the composer sends when Enter is pressed.
pub const Composer = enum {
    /// No text but blanks. Each image the composer shows is a placeholder
    /// in its text, so an image staged without one does not count.
    empty,
    /// A known slash command that needs no prompt credential, so it starts no turn.
    local_command,
    /// A known slash command that needs a prompt credential, such as `/credits`.
    credential_command,
    /// Text, or images alone, which show as their placeholders.
    prompt,
};

/// What Enter does while a prompt waits to start.
const PendingEnter = enum {
    /// A command that starts no turn runs at once, whatever the prompt waits for (R2.1).
    run_local_command,
    /// An empty Enter on a prompt held for a sign-in tries the sign-in again.
    retry_sign_in,
    /// The worker does not have the waiting prompt yet, so the new prompt waits behind it in `State.held` (R3.8).
    hold_behind,
    /// The worker has the waiting prompt, so the new prompt queues behind it there, as during a running turn.
    queue_behind,
    /// Anything else stays in the composer until the prompt starts.
    keep_waiting,
};

pub fn pendingEnter(phase: PendingPhase, composer: Composer) PendingEnter {
    return switch (composer) {
        .local_command => .run_local_command,
        .empty => if (phase == .awaiting_auth) .retry_sign_in else .keep_waiting,
        .credential_command => .keep_waiting,
        .prompt => if (phase == .queued) .queue_behind else .hold_behind,
    };
}

test "a local command runs in every phase of a waiting prompt" {
    for (std.enums.values(PendingPhase)) |phase| {
        try std.testing.expectEqual(PendingEnter.run_local_command, pendingEnter(phase, .local_command));
        const empty_enter: PendingEnter = if (phase == .awaiting_auth) .retry_sign_in else .keep_waiting;
        try std.testing.expectEqual(empty_enter, pendingEnter(phase, .empty));
        try std.testing.expectEqual(PendingEnter.keep_waiting, pendingEnter(phase, .credential_command));
    }
}

test "a prompt sent while another waits is held behind it until the worker has that one" {
    for (std.enums.values(PendingPhase)) |phase| {
        const expected: PendingEnter = if (phase == .queued) .queue_behind else .hold_behind;
        try std.testing.expectEqual(expected, pendingEnter(phase, .prompt));
    }
}

/// How many prompts can wait behind a prompt that has not started. One past it stays in the composer (R3.7).
pub const held_prompt_cap: usize = 64;

pub const State = struct {
    pending: ?PendingSubmission = null,
    /// Prompts sent while `pending` waits and the worker does not have it yet, in the order the person sent them.
    /// Non-empty only then: the flush that queues `pending` sends them after it, so none goes ahead of it
    /// (`tests/tla/submit_gate/SubmitGate.tla` InOrder). Owned by the app allocator.
    held: std.ArrayList(PendingPromptDraft) = .empty,
    /// The prompt from `fx "<prompt>"`, sent once the first frame is on
    /// screen. Owned by the app allocator.
    launch_prompt: ?[]u8 = null,
    /// The prompt waits (D112): for the picker while it shows, then in the
    /// composer, unsent, of a session the launch did not name.
    launch_prompt_waits: bool = false,
    /// The session the waiting launch prompt is for. Only that session
    /// gets it; another the person opens gets it in its composer, unsent.
    launch_prompt_session: LaunchSession = .{},
    /// Whether the launch prompt has a session of its own: the new one a
    /// plain launch opens, or the one the launch names. A bare `fx --resume`
    /// names none (D112). Set once at launch; a picker never changes it.
    launch_prompt_has_session: bool = true,
    retry_after_auth: bool = false,
    compaction_pending: bool = false,
    /// Identity only; auth retains its existing pending execution flag.
    compaction_operation: ?compaction_activity.OperationId = null,

    /// What the waiting prompt waits for, or null when no prompt waits or it
    /// waits in a state that shows itself.
    pub fn wait(self: *const State) ?Wait {
        const pending = self.pending orelse return null;
        if (pending.showsOwnState()) return null;
        return pending.wait;
    }

    /// What the activity row shows for the waiting prompt while no turn runs:
    /// nothing with no prompt, nothing of its own while the prompt shows its
    /// own state (a sign-in, a hook check), or Working on the prompt's clock.
    pub fn row(self: *const State) PromptRow {
        const pending = self.pending orelse return .none;
        if (pending.showsOwnState()) return .own_state;
        const clock = pending.clock orelse return .own_state;
        return .{ .clock = clock.marks };
    }

    /// Frees the held prompts' memory and leaves their image snapshot files; the caller decides who owns those.
    pub fn freeHeld(self: *State, alloc: std.mem.Allocator) void {
        for (self.held.items) |draft| draft.deinit(alloc);
        self.held.deinit(alloc);
        self.held = .empty;
    }

    /// Adds the held prompts to the worker's steering snapshot, after its own messages and in the order they
    /// will go. They wait for the prompt in front of them, so they show as waiting `┋` rows, as steering that
    /// waits for a tool does.
    pub fn addHeldToSteering(
        self: *const State,
        alloc: std.mem.Allocator,
        snapshot: *worker_runtime.SteeringPresentationSnapshot,
    ) !void {
        if (self.held.items.len == 0) return;
        const first_held = snapshot.messages.len;
        const messages = try alloc.alloc([]u8, first_held + self.held.items.len);
        var copied: usize = 0;
        errdefer {
            for (messages[first_held..][0..copied]) |message| alloc.free(message);
            alloc.free(messages);
        }
        for (self.held.items) |draft| {
            messages[first_held + copied] = try alloc.dupe(u8, draft.prompt);
            copied += 1;
        }
        @memcpy(messages[0..first_held], snapshot.messages);
        if (first_held > 0) alloc.free(snapshot.messages);
        snapshot.messages = messages;
        snapshot.waits_for_boundary = true;
    }
};

/// What the activity row shows for an agent's waiting prompt (`State.row`).
pub const PromptRow = union(enum) {
    /// No prompt waits.
    none,
    /// Something shows its own state in the row's place: the prompt's
    /// sign-in or hook check, or a running turn (`agents.waitingRowOf`).
    own_state,
    /// Working, on the prompt's clock from Enter.
    clock: turn_clock.Marks,

    /// The waiting row's clock: the prompt's, or, with no prompt at all, the
    /// clock of a provider or team switch the person started that still
    /// prepares (`switch_started_ms`), so the switch's time never joins a
    /// later prompt's. A prompt that shows its own state gets no row.
    pub fn clockOr(self: PromptRow, switch_started_ms: ?i64) ?turn_clock.Marks {
        return switch (self) {
            .clock => |marks| marks,
            .own_state => null,
            .none => if (switch_started_ms) |started| .{ .started_ms = started } else null,
        };
    }
};

test "a waiting prompt's clock runs from Enter through fx's own setup and holds still only while the person signs in" {
    var state: State = .{ .pending = PendingSubmission.init(.{ .turn_id = 4, .prompt = &.{}, .images = &.{}, .skill_display_spans = &.{} }) };
    try std.testing.expectEqual(PromptRow.own_state, state.row());
    state.pending.?.startClock(1_000);
    try std.testing.expectEqual(PromptRow{ .clock = .{ .started_ms = 1_000 } }, state.row());

    // A hook check shows its own line, and its time still counts.
    state.pending.?.phase = .awaiting_hook_check;
    state.pending.?.syncClock(2_000);
    try std.testing.expectEqual(PromptRow.own_state, state.row());
    state.pending.?.phase = .adopted;
    state.pending.?.syncClock(4_000);
    try std.testing.expectEqual(PromptRow{ .clock = .{ .started_ms = 1_000 } }, state.row());

    // The person signs in from 4 s to 9 s: that time is left out.
    state.pending.?.phase = .awaiting_auth;
    state.pending.?.syncClock(4_000);
    try std.testing.expectEqual(PromptRow.own_state, state.row());
    state.pending.?.syncClock(7_000);
    state.pending.?.phase = .adopted;
    state.pending.?.syncClock(9_000);
    try std.testing.expectEqual(PromptRow{ .clock = .{ .started_ms = 6_000 } }, state.row());
    try std.testing.expectEqual(@as(u64, 4), state.pending.?.clock.?.turn_id);

    state.pending = null;
    try std.testing.expectEqual(PromptRow.none, state.row());
}

test "a switch's own clock shows only while no prompt waits, so its time never joins a prompt's" {
    const prompt: PromptRow = .{ .clock = .{ .started_ms = 9_000 } };
    const none: PromptRow = .none;
    const own_state: PromptRow = .own_state;
    try std.testing.expectEqual(@as(?turn_clock.Marks, .{ .started_ms = 9_000 }), prompt.clockOr(2_000));
    try std.testing.expectEqual(@as(?turn_clock.Marks, .{ .started_ms = 2_000 }), none.clockOr(2_000));
    try std.testing.expectEqual(@as(?turn_clock.Marks, null), none.clockOr(null));
    // A prompt that shows its sign-in keeps the row for that, with no switch clock under it.
    try std.testing.expectEqual(@as(?turn_clock.Marks, null), own_state.clockOr(2_000));
}

test "a prompt that waits for a sign-in or a hook check publishes no wait, since those show their own state" {
    var state: State = .{ .pending = PendingSubmission.init(.{ .turn_id = 1, .prompt = &.{}, .images = &.{}, .skill_display_spans = &.{} }) };
    const switching: Wait = .{ .name = .switching_provider, .started_ms = 1_000 };
    state.pending.?.phase = .adopted;
    state.pending.?.wait = switching;
    try std.testing.expectEqual(@as(?Wait, switching), state.wait());
    for ([_]PendingPhase{ .awaiting_auth, .awaiting_hook_check }) |phase| {
        state.pending.?.phase = phase;
        try std.testing.expectEqual(@as(?Wait, null), state.wait());
    }
    state.pending = null;
    try std.testing.expectEqual(@as(?Wait, null), state.wait());
}

test "held prompts show after the worker's steering, as waiting rows" {
    const alloc = std.testing.allocator;
    var state: State = .{};
    defer state.freeHeld(alloc);
    try state.held.append(alloc, .{ .turn_id = 2, .prompt = try alloc.dupe(u8, "second"), .images = &.{}, .skill_display_spans = &.{} });
    try state.held.append(alloc, .{ .turn_id = 3, .prompt = try alloc.dupe(u8, "third"), .images = &.{}, .skill_display_spans = &.{} });

    var snapshot: worker_runtime.SteeringPresentationSnapshot = .{};
    defer snapshot.deinit(alloc);
    snapshot.messages = try alloc.alloc([]u8, 1);
    snapshot.messages[0] = try alloc.dupe(u8, "from the worker");
    try state.addHeldToSteering(alloc, &snapshot);

    try std.testing.expect(snapshot.waits_for_boundary);
    try std.testing.expectEqual(@as(usize, 3), snapshot.messages.len);
    try std.testing.expectEqualStrings("from the worker", snapshot.messages[0]);
    try std.testing.expectEqualStrings("second", snapshot.messages[1]);
    try std.testing.expectEqualStrings("third", snapshot.messages[2]);
}

test "PendingSubmission copies, replaces, clears, and frees admitted credentials atomically" {
    const alloc = std.testing.allocator;
    const prompt = try alloc.dupe(u8, "hello");
    var pending = PendingSubmission.init(.{
        .turn_id = 7,
        .prompt = prompt,
        .images = &.{},
        .skill_display_spans = &.{},
    });
    defer pending.deinit(alloc);

    try std.testing.expect(pending.admitted_source_name == null);
    try std.testing.expect(pending.admitted_account_id == null);
    try std.testing.expect(pending.admitted_team_id == null);

    var acct_buf = "acct_1".*;
    var team_buf = "team_1".*;
    try pending.setAdmittedCredential(alloc, "fx_login", &acct_buf, &team_buf);
    acct_buf[0] = 'X';
    team_buf[0] = 'Y';
    try std.testing.expectEqualStrings("fx_login", pending.admitted_source_name.?);
    try std.testing.expectEqualStrings("acct_1", pending.admitted_account_id.?);
    try std.testing.expectEqualStrings("team_1", pending.admitted_team_id.?);

    // Self-aliasing and partial null replacement preserve or drop cleanly.
    try pending.setAdmittedCredential(alloc, "fx_login", pending.admitted_account_id, null);
    try std.testing.expectEqualStrings("acct_1", pending.admitted_account_id.?);
    try std.testing.expect(pending.admitted_team_id == null);

    // OOM on the second allocation leaves prior state intact and leaks nothing.
    var failing = std.testing.FailingAllocator.init(alloc, .{ .fail_index = 1 });
    try std.testing.expectError(
        error.OutOfMemory,
        pending.setAdmittedCredential(failing.allocator(), "google_subscription", "acct_2", "team_2"),
    );
    try std.testing.expectEqualStrings("fx_login", pending.admitted_source_name.?);
    try std.testing.expectEqualStrings("acct_1", pending.admitted_account_id.?);
    try std.testing.expect(pending.admitted_team_id == null);

    pending.clearAdmittedCredential(alloc);
    pending.clearAdmittedCredential(alloc);
    try std.testing.expect(pending.admitted_source_name == null);
    try std.testing.expect(pending.admitted_account_id == null);
    try std.testing.expect(pending.admitted_team_id == null);

    // Repopulate so defer deinit proves cleanup frees owned copies.
    try pending.setAdmittedCredential(alloc, "stored_key", null, "team_final");
    try std.testing.expectEqualStrings("team_final", pending.admitted_team_id.?);
}
