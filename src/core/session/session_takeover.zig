//! Pure eligibility and bounded-wait planner for taking over a session open in
//! another standalone `fx` TUI (`RULES.md` R1.5, R3.6). Performs no I/O, reads
//! no clock, and never allocates.
const std = @import("std");
const process_identity = @import("../execution/process_identity.zig");
const session_catalog = @import("session_catalog.zig");

/// How long a takeover waits for the signaled `fx` process to exit and release
/// its exclusive `flock` before giving up (`RULES.md` R2.3).
pub const takeover_wait_ms: u64 = 5_000;

/// Interval between lock-release polls while waiting for takeover so Esc
/// cancellation is responsive (`RULES.md` R2.3).
pub const takeover_poll_ms: u64 = 25;

pub const OwnerInfo = struct {
    pid: i64,
    is_app_host: bool,
    has_known_host: bool,
    token: ?[]const u8 = null,
};

pub const LockState = union(enum) {
    free,
    busy: ?OwnerInfo,
};

pub const Target = struct {
    pid: i64,
    token: process_identity.ProcessInstanceToken,
};

pub const Refusal = enum {
    same_process,
    non_app_host,
    unverified_owner,
    unsupported,
};

pub const Eligibility = union(enum) {
    already_free,
    eligible: Target,
    refused: Refusal,
};

pub const WaitStep = union(enum) {
    give_up,
    sleep_ms: u64,
};

/// Decides whether the current process may send SIGTERM to take over a session
/// whose lock reports `state`. Only another standalone `app` (interactive TUI)
/// process with a valid `ProcessInstanceToken` is eligible, so ACP servers,
/// libfx hosts, `fx ask` runs, this process itself, and unverified/legacy lock
/// owners are never signaled.
pub fn planEligibility(
    self_pid: i64,
    state: LockState,
    can_signal: bool,
) Eligibility {
    const maybe_owner = switch (state) {
        .free => return .already_free,
        .busy => |owner| owner,
    };
    if (!can_signal) return .{ .refused = .unsupported };
    const owner = maybe_owner orelse return .{ .refused = .unverified_owner };
    if (owner.pid <= 0) return .{ .refused = .unverified_owner };
    if (owner.pid == self_pid) return .{ .refused = .same_process };
    if (!owner.has_known_host) return .{ .refused = .unverified_owner };
    if (!owner.is_app_host) return .{ .refused = .non_app_host };
    const token_text = owner.token orelse return .{ .refused = .unverified_owner };
    const token = process_identity.ProcessInstanceToken.parse(token_text) catch {
        return .{ .refused = .unverified_owner };
    };
    return .{ .eligible = .{ .pid = owner.pid, .token = token } };
}

/// Next step after a lock poll while waiting for a signaled `fx` to exit.
pub fn planWait(cancelled: bool, elapsed_ms: u64, budget_ms: u64) WaitStep {
    if (cancelled or elapsed_ms >= budget_ms) return .give_up;
    const remaining = budget_ms - elapsed_ms;
    return .{ .sleep_ms = @min(takeover_poll_ms, remaining) };
}

/// Maps a busy session's takeover eligibility and open-turn state to the
/// picker's failure message.
pub fn classifyBusyFailure(
    eligibility: Eligibility,
    turn_open: bool,
) session_catalog.ResumeFailure {
    return switch (eligibility) {
        .eligible => if (turn_open) .running_elsewhere_takeover else .open_elsewhere_takeover,
        .refused => |reason| switch (reason) {
            .same_process => .open_in_same_fx,
            .non_app_host, .unverified_owner, .unsupported => .open_elsewhere,
        },
        .already_free => .open_elsewhere,
    };
}

test "planEligibility allows only another app process with a valid process token" {
    const valid_token = "macos:00112233445566778899aabbccddeeff:1700000000:123456";
    const app_owner: OwnerInfo = .{
        .pid = 200,
        .is_app_host = true,
        .has_known_host = true,
        .token = valid_token,
    };

    switch (planEligibility(100, .{ .busy = app_owner }, true)) {
        .eligible => |target| {
            try std.testing.expectEqual(@as(i64, 200), target.pid);
            try std.testing.expectEqualStrings(valid_token, target.token.view());
        },
        else => return error.TestUnexpectedResult,
    }
    try std.testing.expectEqual(Eligibility.already_free, planEligibility(100, .free, true));
    try std.testing.expectEqual(Eligibility{ .refused = .unsupported }, planEligibility(100, .{ .busy = app_owner }, false));
    try std.testing.expectEqual(Eligibility{ .refused = .same_process }, planEligibility(200, .{ .busy = app_owner }, true));
    try std.testing.expectEqual(Eligibility{ .refused = .non_app_host }, planEligibility(100, .{ .busy = .{
        .pid = 200,
        .is_app_host = false,
        .has_known_host = true,
        .token = valid_token,
    } }, true));
    try std.testing.expectEqual(Eligibility{ .refused = .unverified_owner }, planEligibility(100, .{ .busy = null }, true));
    try std.testing.expectEqual(Eligibility{ .refused = .unverified_owner }, planEligibility(100, .{ .busy = .{
        .pid = 200,
        .is_app_host = false,
        .has_known_host = false,
        .token = null,
    } }, true));
    try std.testing.expectEqual(Eligibility{ .refused = .unverified_owner }, planEligibility(100, .{ .busy = .{
        .pid = 200,
        .is_app_host = true,
        .has_known_host = true,
        .token = null,
    } }, true));
    try std.testing.expectEqual(Eligibility{ .refused = .unverified_owner }, planEligibility(100, .{ .busy = .{
        .pid = 200,
        .is_app_host = true,
        .has_known_host = true,
        .token = "not-a-valid-token",
    } }, true));
}

test "planWait stops on cancellation or budget exhaustion and caps sleeps" {
    try std.testing.expectEqual(WaitStep{ .sleep_ms = takeover_poll_ms }, planWait(false, 0, 5_000));
    try std.testing.expectEqual(WaitStep{ .sleep_ms = 10 }, planWait(false, 4_990, 5_000));
    try std.testing.expectEqual(WaitStep.give_up, planWait(false, 5_000, 5_000));
    try std.testing.expectEqual(WaitStep.give_up, planWait(true, 0, 5_000));
}

test "classifyBusyFailure distinguishes idle, running, same-process, and non-takeover locks" {
    const valid_token = "linux:00112233445566778899aabbccddeeff:42";
    const eligible = planEligibility(100, .{ .busy = .{
        .pid = 200,
        .is_app_host = true,
        .has_known_host = true,
        .token = valid_token,
    } }, true);
    try std.testing.expectEqual(session_catalog.ResumeFailure.open_elsewhere_takeover, classifyBusyFailure(eligible, false));
    try std.testing.expectEqual(session_catalog.ResumeFailure.running_elsewhere_takeover, classifyBusyFailure(eligible, true));
    try std.testing.expectEqual(session_catalog.ResumeFailure.open_in_same_fx, classifyBusyFailure(.{ .refused = .same_process }, false));
    try std.testing.expectEqual(session_catalog.ResumeFailure.open_elsewhere, classifyBusyFailure(.{ .refused = .non_app_host }, true));
    try std.testing.expectEqual(session_catalog.ResumeFailure.open_elsewhere, classifyBusyFailure(.{ .refused = .unverified_owner }, false));
    try std.testing.expectEqual(session_catalog.ResumeFailure.open_elsewhere, classifyBusyFailure(.{ .refused = .unsupported }, false));
}
