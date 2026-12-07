//! What an agent's prompt submission is waiting on: the prompt the composer
//! handed over and how far it got. The agents folder holds one per agent, so
//! this file imports nothing from the screen;
//! `src/core/app/input_submit_runtime.zig` runs it.

const std = @import("std");
const types = @import("../shared/types.zig");
const worker_runtime = @import("../agent/worker_runtime.zig");
const compaction_activity = @import("../output/compaction_activity.zig");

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

pub const PendingPromptDraft = struct {
    turn_id: u64,
    prompt: []u8,
    images: []types.ImageAttachment,
    skill_display_spans: []worker_runtime.SkillDisplaySpan,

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
    skill_refresh_generation: ?u64 = null,
    /// When the prompt began to wait for its skill refresh, on the awake
    /// clock; null until it waits.
    skill_refresh_wait_started_ms: ?i64 = null,

    pub fn init(draft: PendingPromptDraft) PendingSubmission {
        std.debug.assert(draft.turn_id != 0);
        return .{ .draft = draft };
    }

    pub fn deinit(self: *PendingSubmission, alloc: std.mem.Allocator) void {
        self.draft.deinit(alloc);
        self.* = undefined;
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

/// What Enter does while a prompt waits to start.
pub const PendingEnter = enum {
    /// A command that starts no turn runs at once, whatever the prompt waits for (R2.1).
    run_local_command,
    /// An empty Enter on a prompt held for a sign-in tries the sign-in again.
    retry_sign_in,
    /// Anything else stays in the composer until the prompt starts.
    keep_waiting,
};

pub fn pendingEnter(phase: PendingPhase, local_command: bool, composer_empty: bool) PendingEnter {
    if (local_command) return .run_local_command;
    if (phase == .awaiting_auth and composer_empty) return .retry_sign_in;
    return .keep_waiting;
}

test "a local command runs in every phase of a waiting prompt" {
    for (std.enums.values(PendingPhase)) |phase| {
        try std.testing.expectEqual(PendingEnter.run_local_command, pendingEnter(phase, true, false));
        const empty_enter: PendingEnter = if (phase == .awaiting_auth) .retry_sign_in else .keep_waiting;
        try std.testing.expectEqual(empty_enter, pendingEnter(phase, false, true));
        try std.testing.expectEqual(PendingEnter.keep_waiting, pendingEnter(phase, false, false));
    }
}

pub const State = struct {
    pending: ?PendingSubmission = null,
    /// The prompt from `fx "<prompt>"`, sent once the first frame is on
    /// screen. Owned by the app allocator.
    launch_prompt: ?[]u8 = null,
    retry_after_auth: bool = false,
    compaction_pending: bool = false,
    /// Identity only; auth retains its existing pending execution flag.
    compaction_operation: ?compaction_activity.OperationId = null,
};
