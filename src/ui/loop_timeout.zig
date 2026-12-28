const std = @import("std");

pub const active_ms: i32 = 8;
const focused_ms: i32 = 1;
pub const idle_ms: i32 = 250;
pub const idle_wasm_ms: i32 = 16;

pub const Facts = struct {
    next_iteration_due: bool = false,
    first_frame_pending: bool = false,
    auth_refresh_active: bool = false,
    skills_refresh_active: bool = false,
    transcript_page_work_active: bool = false,
    file_listing_hold_pending: bool = false,
    pending_input_restore_active: bool = false,
    render_pending: bool = false,
    animation_visible: bool = false,
    pacer_pending: bool = false,
    agent_active: bool = false,
    herdr_pending: bool = false,
    /// Covers buffered terminal input across the action decoder (30 ms Esc flush),
    /// theme monitor (75 ms candidate buffer), cursor probe, native clear probe,
    /// and active bracketed paste.
    input_pending: bool = false,
    gesture_armed: bool = false,
    resize_pending: bool = false,
    open_ui_waiting: bool = false,
    /// Milliseconds until the wait row next changes (`waitRowWakeMs`), or
    /// null with no wait row. The loop sleeps no longer than this.
    wait_row_wake_ms: ?i32 = null,
    /// How long until the footer's status note goes, so the loop wakes to take it away (`status_note.zig`).
    status_note_wake_ms: ?i32 = null,
    /// How long until the box's unsent text is due to be written, so the loop
    /// wakes to write it (`draft_saver.zig`).
    draft_wake_ms: ?i32 = null,
    /// Milliseconds until a buffered escape sequence reaches its flush
    /// deadline (`terminal_action_decoder.zig`), so poll wakes on time without
    /// overshooting by an `active_ms` tick.
    input_wake_ms: ?i32 = null,
    /// Milliseconds until the next intercom debounce or watch-probe deadline
    /// (`IntercomAppRuntime.nextWakeMs`), or null when neither is active.
    intercom_wake_ms: ?i64 = null,

    fn focused(self: Facts) bool {
        return self.first_frame_pending or
            self.auth_refresh_active or
            self.skills_refresh_active or
            self.transcript_page_work_active or
            self.file_listing_hold_pending or
            self.pending_input_restore_active;
    }

    fn active(self: Facts) bool {
        return self.render_pending or
            self.animation_visible or
            self.pacer_pending or
            self.agent_active or
            self.herdr_pending or
            self.input_pending or
            self.gesture_armed or
            self.resize_pending or
            self.open_ui_waiting;
    }
};

/// Returns the native poll timeout in ms. An idle session waits up to
/// `idle_ms`; any background work not listed here waits at most that long and
/// never hangs.
pub fn timeoutMs(facts: Facts) i32 {
    if (facts.next_iteration_due) return 0;
    const base: i32 = if (facts.focused())
        @min(active_ms, focused_ms)
    else if (facts.active())
        active_ms
    else
        idle_ms;
    var timeout = base;
    if (facts.wait_row_wake_ms) |wake_ms| timeout = @min(timeout, @max(0, wake_ms));
    if (facts.status_note_wake_ms) |wake_ms| timeout = @min(timeout, @max(0, wake_ms));
    if (facts.draft_wake_ms) |wake_ms| timeout = @min(timeout, @max(0, wake_ms));
    if (facts.input_wake_ms) |wake_ms| timeout = @min(timeout, @max(0, wake_ms));
    if (facts.intercom_wake_ms) |wake_ms| {
        const clamped: i64 = @max(0, wake_ms);
        if (clamped < timeout) timeout = @intCast(clamped);
    }
    return timeout;
}

test "focused UI workers retain a bounded native poll timeout" {
    try std.testing.expectEqual(@as(i32, 250), timeoutMs(.{}));
    try std.testing.expectEqual(@as(i32, 1), timeoutMs(.{ .first_frame_pending = true }));
    try std.testing.expectEqual(@as(i32, 1), timeoutMs(.{ .auth_refresh_active = true }));
    try std.testing.expectEqual(@as(i32, 1), timeoutMs(.{ .skills_refresh_active = true }));
    try std.testing.expectEqual(@as(i32, 1), timeoutMs(.{ .transcript_page_work_active = true }));
    try std.testing.expectEqual(@as(i32, 1), timeoutMs(.{ .file_listing_hold_pending = true }));
    try std.testing.expectEqual(@as(i32, 1), timeoutMs(.{ .pending_input_restore_active = true }));
    try std.testing.expectEqual(@as(i32, 1), timeoutMs(.{
        .first_frame_pending = true,
        .auth_refresh_active = true,
        .skills_refresh_active = true,
        .transcript_page_work_active = true,
        .file_listing_hold_pending = true,
        .pending_input_restore_active = true,
        .render_pending = true,
    }));
    try std.testing.expectEqual(@as(i32, 0), timeoutMs(.{ .next_iteration_due = true }));
    try std.testing.expectEqual(@as(i32, 0), timeoutMs(.{
        .next_iteration_due = true,
        .first_frame_pending = true,
        .auth_refresh_active = true,
        .skills_refresh_active = true,
        .transcript_page_work_active = true,
        .file_listing_hold_pending = true,
        .pending_input_restore_active = true,
        .render_pending = true,
    }));
}

test "timeoutMs returns active 8 ms timeout for each active fact" {
    const active_cases = [_]Facts{
        .{ .render_pending = true },
        .{ .animation_visible = true },
        .{ .pacer_pending = true },
        .{ .agent_active = true },
        .{ .herdr_pending = true },
        .{ .input_pending = true },
        .{ .gesture_armed = true },
        .{ .resize_pending = true },
        .{ .open_ui_waiting = true },
    };
    for (active_cases) |facts| {
        try std.testing.expectEqual(@as(i32, 8), timeoutMs(facts));
    }
}

test "a wait row wakes the loop at its next change, and never later than the loop would wake anyway" {
    // An idle loop waits only until the wait row's next blink or second.
    try std.testing.expectEqual(@as(i32, 120), timeoutMs(.{ .wait_row_wake_ms = 120 }));
    try std.testing.expectEqual(@as(i32, 0), timeoutMs(.{ .wait_row_wake_ms = 0 }));
    try std.testing.expectEqual(idle_ms, timeoutMs(.{ .wait_row_wake_ms = 400 }));
    // A wait row is not an animation, so on its own it never keeps the loop at the active rate.
    try std.testing.expectEqual(active_ms, timeoutMs(.{ .agent_active = true, .wait_row_wake_ms = 400 }));
    try std.testing.expectEqual(focused_ms, timeoutMs(.{ .skills_refresh_active = true, .wait_row_wake_ms = 400 }));
}

test "the loop wakes when the footer's status note goes, and never later than its other waits" {
    try std.testing.expectEqual(@as(i32, 100), timeoutMs(.{ .status_note_wake_ms = 100 }));
    try std.testing.expectEqual(@as(i32, 60), timeoutMs(.{ .wait_row_wake_ms = 120, .status_note_wake_ms = 60 }));
    try std.testing.expectEqual(@as(i32, 60), timeoutMs(.{ .wait_row_wake_ms = 60, .status_note_wake_ms = 120 }));
    try std.testing.expectEqual(@as(i32, 0), timeoutMs(.{ .status_note_wake_ms = -5 }));
    try std.testing.expectEqual(idle_ms, timeoutMs(.{ .status_note_wake_ms = idle_ms + 1 }));
}

test "the loop wakes when the box's unsent text is due to be written" {
    try std.testing.expectEqual(@as(i32, 50), timeoutMs(.{ .draft_wake_ms = 50 }));
    try std.testing.expectEqual(@as(i32, 0), timeoutMs(.{ .draft_wake_ms = -1 }));
    try std.testing.expectEqual(idle_ms, timeoutMs(.{ .draft_wake_ms = 300 }));
    try std.testing.expectEqual(active_ms, timeoutMs(.{ .agent_active = true, .draft_wake_ms = 50 }));
    try std.testing.expectEqual(@as(i32, 30), timeoutMs(.{ .status_note_wake_ms = 60, .draft_wake_ms = 30 }));
}

test "intercom_wake_ms preserves baseline when null, tightens when set, and yields 0 past deadline" {
    try std.testing.expectEqual(idle_ms, timeoutMs(.{ .intercom_wake_ms = null }));
    try std.testing.expectEqual(active_ms, timeoutMs(.{ .agent_active = true, .intercom_wake_ms = null }));
    try std.testing.expectEqual(@as(i32, 80), timeoutMs(.{ .intercom_wake_ms = 80 }));
    try std.testing.expectEqual(idle_ms, timeoutMs(.{ .intercom_wake_ms = 500 }));
    try std.testing.expectEqual(active_ms, timeoutMs(.{ .agent_active = true, .intercom_wake_ms = 80 }));
    try std.testing.expectEqual(@as(i32, 0), timeoutMs(.{ .intercom_wake_ms = 0 }));
    try std.testing.expectEqual(@as(i32, 0), timeoutMs(.{ .intercom_wake_ms = -50 }));
    try std.testing.expectEqual(idle_ms, timeoutMs(.{ .intercom_wake_ms = std.math.maxInt(i64) }));
    try std.testing.expectEqual(@as(i32, 0), timeoutMs(.{ .intercom_wake_ms = std.math.minInt(i64) }));
}
