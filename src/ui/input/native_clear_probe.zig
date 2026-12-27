const std = @import("std");

const Allocator = std.mem.Allocator;

/// Minimum inter-frame output gap (ms) before an autonomous non-streaming paint
/// frame triggers an external-clear probe (`RULES.md` A4, RULES H3).
const min_paint_probe_gap_ms: i64 = 200;

/// Maximum measured CPR round-trip time (ms) that qualifies a terminal as local
/// for autonomous per-frame probes while streaming. Higher-RTT links (e.g. SSH)
/// automatically stop autonomous streaming probes while keeping event and
/// >=200 ms gap probes active (`RULES.md` A4, RULES H3).
const local_streaming_rtt_cap_ms: i64 = 25;

/// Exponential backoff bounds (ms) for autonomous probes after a probe timeout.
/// A transient or stop-spanning timeout backs off instead of disabling probing
/// permanently (`RULES.md` A4, RULES H3).
const timeout_backoff_base_ms: i64 = 2_000;
const timeout_backoff_cap_ms: i64 = 30_000;

pub const ProbeTarget = enum {
    primary,
    alt_full_transcript,
};

pub const ProbeTrigger = enum {
    input,
    focus,
    resize,
    alt_exit,
    paint,
};

const PendingProbe = struct {
    expected_row: u16,
    target: ProbeTarget = .primary,
    /// `shell.notebook.next_entry_id` (or active turn user-prompt entry ID while
    /// streaming) captured before the frame/input mutation so mismatch recovery
    /// hides only pre-clear entries and keeps post-clear submissions and the
    /// active streaming turn intact below the fresh welcome banner.
    entry_floor_id: u32 = 0,
    sent_at_ms: i64 = 0,
};

/// Single-slot (FIFO 0 — no probe queue) non-blocking external-clear probe
/// policy and state owner (`RULES.md` A4, RULES H3, RULES D8).
pub const Runtime = struct {
    pending: ?PendingProbe = null,
    probed_before_frame: bool = false,
    event_probe_owed: bool = false,
    cleared_while_on_alt: bool = false,
    last_frame_commit_ms: ?i64 = null,
    last_probe_sent_ms: ?i64 = null,
    last_rtt_ms: ?i64 = null,
    backoff_until_ms: ?i64 = null,
    consecutive_timeouts: u8 = 0,
    focus_in_stage: u8 = 0,
    is_disabled: bool = false,
    late_response_pending: bool = false,
    job_control_suspended: bool = false,
    suspend_drain_timed_out: bool = false,

    pub fn deinit(_: *Runtime, _: Allocator) void {}

    pub fn active(self: Runtime) bool {
        return self.pending != null;
    }

    pub fn disabled(self: Runtime) bool {
        return self.is_disabled;
    }

    pub fn pendingCount(self: Runtime) usize {
        return if (self.pending != null) 1 else 0;
    }

    pub fn lastRttMs(self: Runtime) ?i64 {
        return self.last_rtt_ms;
    }

    /// FIFO 0 (no probe queue): at most one probe may be in flight at a time,
    /// no new probe overlaps a late-response discard window, disabled terminals
    /// stop asking, and multiple triggers before one frame coalesce into one
    /// pre-frame probe.
    pub fn canQueue(self: Runtime) bool {
        return !self.is_disabled and
            !self.job_control_suspended and
            !self.late_response_pending and
            self.pending == null and
            !self.probed_before_frame;
    }

    /// Variant 3 trigger policy:
    /// - Discrete events (`input`, `focus`, `resize`, `alt_exit`) probe whenever
    ///   no probe is in flight and none has run for the current frame.
    /// - Paint frames probe when an event probe is owed, when the output gap is
    ///   >= `min_paint_probe_gap_ms` (200 ms), or during streaming on local
    ///   terminals (`last_rtt_ms == null or last_rtt_ms < 25 ms`).
    /// - After a probe timeout, autonomous `.paint` probes back off
    ///   exponentially instead of permanently disabling detection; explicit
    ///   events (`focus`, `resize`, `alt_exit`) and the first post-timeout
    ///   `input` re-arm probing as soon as the late-response window closes.
    pub fn shouldProbe(
        self: Runtime,
        trigger: ProbeTrigger,
        is_streaming: bool,
        now_ms: i64,
    ) bool {
        if (!self.canQueue()) return false;
        const backed_off = if (self.backoff_until_ms) |until| now_ms < until else false;
        return switch (trigger) {
            .focus, .resize, .alt_exit => true,
            .input => !backed_off or self.consecutive_timeouts <= 1,
            .paint => blk: {
                if (backed_off) break :blk false;
                if (self.event_probe_owed) break :blk true;
                if (self.last_frame_commit_ms) |last_ms| {
                    if (now_ms - last_ms >= min_paint_probe_gap_ms) break :blk true;
                } else {
                    break :blk true;
                }
                if (is_streaming) {
                    const rtt = self.last_rtt_ms orelse break :blk true;
                    break :blk rtt < local_streaming_rtt_cap_ms;
                }
                break :blk false;
            },
        };
    }

    pub fn begin(self: *Runtime, probe: PendingProbe) void {
        std.debug.assert(self.pending == null);
        std.debug.assert(probe.expected_row > 0);
        self.pending = probe;
        self.probed_before_frame = true;
        self.event_probe_owed = false;
        self.last_probe_sent_ms = probe.sent_at_ms;
        self.late_response_pending = false;
    }

    pub fn takePending(self: *Runtime, now_ms: i64) PendingProbe {
        std.debug.assert(self.pending != null);
        const p = self.pending.?;
        self.pending = null;
        self.probed_before_frame = false;
        self.last_rtt_ms = @max(@as(i64, 0), now_ms - p.sent_at_ms);
        self.backoff_until_ms = null;
        self.consecutive_timeouts = 0;
        return p;
    }

    pub fn noteFrameCommitted(self: *Runtime, now_ms: i64) void {
        self.probed_before_frame = false;
        self.last_frame_commit_ms = now_ms;
    }

    pub fn noteEventOwed(self: *Runtime) void {
        if (!self.is_disabled) self.event_probe_owed = true;
    }

    pub fn noteClearedOnAlt(self: *Runtime) void {
        self.cleared_while_on_alt = true;
    }

    pub fn takeClearedOnAlt(self: *Runtime) bool {
        const was = self.cleared_while_on_alt;
        self.cleared_while_on_alt = false;
        return was;
    }

    /// Lightweight non-intrusive watcher for DEC focus-in (`\x1b[I`, enabled via
    /// `\x1b[?1004h`). Returns true on the final `'I'` byte without altering
    /// input decoding.
    pub fn observeFocusInByte(self: *Runtime, byte: u8) bool {
        switch (self.focus_in_stage) {
            0 => if (byte == 0x1b) {
                self.focus_in_stage = 1;
            },
            1 => if (byte == '[') {
                self.focus_in_stage = 2;
            } else if (byte == 0x1b) {
                self.focus_in_stage = 1;
            } else {
                self.focus_in_stage = 0;
            },
            else => {
                self.focus_in_stage = if (byte == 0x1b) 1 else 0;
                if (byte == 'I') {
                    self.noteEventOwed();
                    return true;
                }
            },
        }
        return false;
    }

    pub fn settle(self: *Runtime) void {
        self.pending = null;
        self.probed_before_frame = false;
        self.event_probe_owed = false;
        self.focus_in_stage = 0;
    }

    /// Settles any in-flight probe before job-control suspend (`SIGTSTP`)
    /// without counting a failure or timeout, while preserving the late-reply
    /// discard guard so any unread pre-suspend CPR bytes never leak into input.
    pub fn suspendForJobControl(self: *Runtime) bool {
        const had_pending = self.pending != null;
        self.job_control_suspended = true;
        self.suspend_drain_timed_out = false;
        self.pending = null;
        self.probed_before_frame = false;
        self.event_probe_owed = false;
        self.focus_in_stage = 0;
        if (had_pending) self.late_response_pending = true;
        return had_pending;
    }

    /// Records that draining an in-flight probe during job-control suspend
    /// timed out without a reply, so post-`fg` resume keeps exponential backoff
    /// active instead of re-blocking every subsequent `Ctrl+Z` (`RULES.md` H3).
    pub fn noteSuspendDrainTimeout(self: *Runtime, now_ms: i64) void {
        self.noteTimeout(now_ms);
        if (self.consecutive_timeouts < 2) self.consecutive_timeouts = 2;
        self.suspend_drain_timed_out = true;
    }

    /// Re-arms probing after job-control resume (`SIGCONT` / `fg`) by clearing
    /// any prior timeout backoff and marking a post-resume check owed once any
    /// late-response discard window settles. When the pre-suspend drain itself
    /// timed out on a silent terminal, preserve backoff across `fg`.
    pub fn resumeAfterJobControl(self: *Runtime) void {
        self.job_control_suspended = false;
        self.pending = null;
        self.probed_before_frame = false;
        self.focus_in_stage = 0;
        if (self.suspend_drain_timed_out) {
            self.suspend_drain_timed_out = false;
            return;
        }
        self.backoff_until_ms = null;
        self.consecutive_timeouts = 0;
        self.noteEventOwed();
    }

    /// Records a probe timeout by entering the late-response discard window and
    /// backing off autonomous probes exponentially instead of permanently
    /// disabling native-clear detection (`RULES.md` A4, RULES H3).
    pub fn noteTimeout(self: *Runtime, now_ms: i64) void {
        self.pending = null;
        self.probed_before_frame = false;
        self.event_probe_owed = false;
        self.cleared_while_on_alt = false;
        self.focus_in_stage = 0;
        self.late_response_pending = true;
        const shift: u6 = @intCast(@min(self.consecutive_timeouts, 4));
        const delay_ms = @min(timeout_backoff_cap_ms, timeout_backoff_base_ms << shift);
        self.consecutive_timeouts +|= 1;
        self.backoff_until_ms = now_ms + delay_ms;
    }

    pub fn disable(self: *Runtime, await_late_response: bool) void {
        self.pending = null;
        self.probed_before_frame = false;
        self.event_probe_owed = false;
        self.cleared_while_on_alt = false;
        self.focus_in_stage = 0;
        self.is_disabled = true;
        self.late_response_pending = await_late_response;
    }

    pub fn awaitingLateResponse(self: Runtime) bool {
        return self.late_response_pending;
    }

    /// Single predicate for whether a native-clear probe CPR reply is still
    /// expected — either actively pending or inside the post-timeout /
    /// post-suspend late-response discard window (`RULES.md` A4, RULES H3).
    pub fn expectsReply(self: Runtime) bool {
        return self.pending != null or self.late_response_pending;
    }

    pub fn finishLateResponse(self: *Runtime) void {
        self.late_response_pending = false;
    }
};

test "native clear probe enforces FIFO 0 single-slot policy and measures RTT" {
    var runtime = Runtime{};
    defer runtime.deinit(std.testing.allocator);

    try std.testing.expect(runtime.canQueue());
    try std.testing.expect(runtime.shouldProbe(.input, false, 1000));
    runtime.begin(.{ .expected_row = 17, .target = .primary, .entry_floor_id = 4, .sent_at_ms = 1000 });
    try std.testing.expect(runtime.active());
    try std.testing.expectEqual(@as(usize, 1), runtime.pendingCount());

    // FIFO 0: even after a frame commits, a second probe cannot queue while one is in flight.
    runtime.noteFrameCommitted(1005);
    try std.testing.expect(!runtime.canQueue());
    try std.testing.expect(!runtime.shouldProbe(.input, false, 1005));
    try std.testing.expect(!runtime.shouldProbe(.paint, true, 1300));

    // Completing the single pending probe records RTT and immediately re-enables probing.
    const taken = runtime.takePending(1006);
    try std.testing.expectEqual(@as(u16, 17), taken.expected_row);
    try std.testing.expectEqual(ProbeTarget.primary, taken.target);
    try std.testing.expectEqual(@as(u32, 4), taken.entry_floor_id);
    try std.testing.expectEqual(@as(?i64, 6), runtime.lastRttMs());
    try std.testing.expect(!runtime.active());
    try std.testing.expect(runtime.canQueue());
}

test "native clear probe Variant 3 enforces 200 ms paint gap and 25 ms local streaming RTT gate" {
    var runtime = Runtime{};
    defer runtime.deinit(std.testing.allocator);

    // Local terminal (RTT = 4 ms < 25 ms): autonomous streaming frames probe even with 15 ms gap.
    runtime.begin(.{ .expected_row = 22, .sent_at_ms = 1000 });
    _ = runtime.takePending(1004);
    runtime.noteFrameCommitted(1005);
    try std.testing.expect(!runtime.shouldProbe(.paint, false, 1020)); // non-streaming, gap 15 ms < 200 ms
    try std.testing.expect(runtime.shouldProbe(.paint, true, 1020)); // streaming + local RTT 4 ms < 25 ms
    try std.testing.expect(runtime.shouldProbe(.paint, false, 1205)); // non-streaming, gap 200 ms >= 200 ms

    // High-RTT terminal (SSH, RTT = 120 ms >= 25 ms): autonomous streaming probes stop when gap < 200 ms,
    // while >= 200 ms pauses and discrete events still probe.
    runtime.begin(.{ .expected_row = 22, .sent_at_ms = 2000 });
    _ = runtime.takePending(2120);
    runtime.noteFrameCommitted(2125);
    try std.testing.expect(!runtime.shouldProbe(.paint, true, 2140)); // streaming + SSH RTT 120 ms >= 25 ms
    try std.testing.expect(!runtime.shouldProbe(.paint, false, 2324)); // gap 199 ms < 200 ms
    try std.testing.expect(runtime.shouldProbe(.paint, true, 2325)); // gap 200 ms >= 200 ms
    try std.testing.expect(runtime.shouldProbe(.input, true, 2140)); // discrete input event still probes
    try std.testing.expect(runtime.shouldProbe(.focus, true, 2140)); // discrete focus event still probes
    try std.testing.expect(runtime.shouldProbe(.alt_exit, false, 2140)); // alt-exit event still probes
}

test "native clear probe detects DEC focus-in and alt-screen clear handoff" {
    var runtime = Runtime{};
    defer runtime.deinit(std.testing.allocator);

    runtime.noteFrameCommitted(1000);
    try std.testing.expect(!runtime.shouldProbe(.paint, false, 1010));
    try std.testing.expect(!runtime.observeFocusInByte(0x1b));
    try std.testing.expect(!runtime.observeFocusInByte('['));
    try std.testing.expect(runtime.observeFocusInByte('I'));
    // Focus-in marked an owed event probe so even a paint frame at +10 ms probes.
    try std.testing.expect(runtime.shouldProbe(.paint, false, 1010));

    // Alt-screen clear handoff flag consumes once on Ctrl+O exit.
    try std.testing.expect(!runtime.takeClearedOnAlt());
    runtime.noteClearedOnAlt();
    try std.testing.expect(runtime.takeClearedOnAlt());
    try std.testing.expect(!runtime.takeClearedOnAlt());
}

test "native clear probe records disabled late-response window" {
    var runtime = Runtime{};

    try std.testing.expect(!runtime.disabled());
    try std.testing.expect(!runtime.awaitingLateResponse());

    runtime.begin(.{ .expected_row = 17, .sent_at_ms = 500 });
    runtime.disable(true);
    try std.testing.expect(!runtime.active());
    try std.testing.expect(!runtime.canQueue());
    try std.testing.expect(runtime.disabled());
    try std.testing.expect(runtime.awaitingLateResponse());

    runtime.finishLateResponse();
    try std.testing.expect(!runtime.awaitingLateResponse());
}

test "native clear probe backs off exponentially on timeouts and settles across job control" {
    var runtime = Runtime{};
    defer runtime.deinit(std.testing.allocator);

    // 1. Job-control suspend settles an in-flight probe without counting a timeout or backoff.
    runtime.begin(.{ .expected_row = 19, .sent_at_ms = 1000 });
    try std.testing.expect(runtime.suspendForJobControl());
    try std.testing.expect(!runtime.active());
    try std.testing.expect(!runtime.disabled());
    try std.testing.expect(runtime.awaitingLateResponse());
    try std.testing.expect(!runtime.canQueue());

    runtime.resumeAfterJobControl();
    try std.testing.expect(!runtime.disabled());
    // Still holds off new probes while awaiting any late pre-suspend reply.
    try std.testing.expect(!runtime.canQueue());
    runtime.finishLateResponse();
    // Immediately re-armed after the late-reply window closes (including paint via owed event).
    try std.testing.expect(runtime.shouldProbe(.paint, true, 1700));
    try std.testing.expect(runtime.shouldProbe(.focus, false, 1700));
    try std.testing.expect(runtime.shouldProbe(.input, false, 1700));

    // 2. First timeout (e.g. external SIGSTOP/SIGCONT): backs off paint probes (2 s),
    //    never permanently disables, and re-arms on focus/input once the late window closes.
    runtime.begin(.{ .expected_row = 19, .sent_at_ms = 2000 });
    runtime.noteTimeout(2400);
    try std.testing.expect(!runtime.active());
    try std.testing.expect(!runtime.disabled());
    try std.testing.expect(runtime.awaitingLateResponse());
    try std.testing.expect(!runtime.canQueue());

    runtime.finishLateResponse();
    try std.testing.expect(!runtime.shouldProbe(.paint, true, 2800));
    try std.testing.expect(runtime.shouldProbe(.focus, false, 2800));
    try std.testing.expect(runtime.shouldProbe(.input, false, 2800));
    try std.testing.expect(runtime.shouldProbe(.paint, false, 4400));

    // 3. Second consecutive timeout (silent terminal): backs off both paint and input (4 s),
    //    while explicit focus/resize still allow re-probe once late window closes.
    runtime.begin(.{ .expected_row = 19, .sent_at_ms = 2800 });
    runtime.noteTimeout(3200);
    runtime.finishLateResponse();
    try std.testing.expect(!runtime.shouldProbe(.paint, true, 3600));
    try std.testing.expect(!runtime.shouldProbe(.input, false, 3600));
    try std.testing.expect(runtime.shouldProbe(.focus, false, 3600));
    try std.testing.expect(runtime.shouldProbe(.input, false, 7200));

    // 4. A successful reply clears backoff immediately.
    runtime.begin(.{ .expected_row = 19, .sent_at_ms = 3600 });
    _ = runtime.takePending(3603);
    try std.testing.expect(runtime.shouldProbe(.paint, true, 3605));
    try std.testing.expect(runtime.shouldProbe(.input, false, 3605));
}
