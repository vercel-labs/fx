const std = @import("std");
const builtin = @import("builtin");
const clipboard_protocol = @import("clipboard_protocol.zig");
const debug_trace = @import("../../core/shared/debug_trace.zig");
const image_protocol = @import("image_protocol.zig");
const io_mod = @import("../../core/shared/io.zig");
const mode_rearm = @import("mode_rearm.zig");
const theme_protocol = @import("theme_protocol.zig");

// OSC 11 shares Escape's prefix: allow fragmented replies without imposing
// the cursor probe's full 100 ms delay on a standalone Escape key.
pub const response_idle_timeout_ms: i64 = 75;
/// How long a read waits for the terminal's answers to its fence and to its
/// background query. Every terminal answers the fence (DA1), and a read ends
/// at its answers, so this bounds a terminal that answers nothing or sits
/// behind a slow link (`tests/tla/theme/ThemeReads.tla` Deadline).
const background_response_timeout_ms: i64 = 1_000;
/// How long a guess waits for a color-scheme report while fx asks nothing,
/// because the terminal shows fx's background.
const report_timeout_ms: i64 = 200;
/// Shared cooldown between fallback `OSC 11` probes triggered by focus-in or
/// prompt submission, measured from when the previous `OSC 11` check ended.
const fallback_cooldown_ms: i64 = 2_000;
/// The WebAssembly hosts never ask the terminal for the clipboard, so their
/// monitor does not look for its replies.
const clipboard_replies = builtin.target.os.tag != .wasi;

const max_candidate_bytes = theme_protocol.max_fence_bytes;
const max_osc11_payload_bytes = theme_protocol.max_osc11_reply_bytes - "\x1b\\".len;
// Match `terminal_action_decoder.AltStringReplay.capacity` (256) so malformed
// terminated `OSC 11` bursts up to 256 bytes never leak more than the decoder.
const max_osc11_discard_bytes: u16 = 256;

const ThemeUpdate = struct {
    light: bool,
    rgb: ?theme_protocol.Rgb = null,
    /// True when this update settled from the interactive startup background
    /// probe rather than a later live terminal theme change.
    from_launch_probe: bool = false,
};

pub const ForwardBytes = struct {
    storage: [max_candidate_bytes + 1]u8 = undefined,
    len: u8 = 0,

    pub fn slice(self: *const ForwardBytes) []const u8 {
        return self.storage[0..self.len];
    }
};

pub const FeedResult = union(enum) {
    pending,
    consumed,
    forward: ForwardBytes,
    /// A clipboard reply packet starts (`clipboard_protocol`). Its body and
    /// terminator follow and belong to the clipboard reader.
    clipboard_packet,
    /// The terminal answered the clipboard protocol's mode query.
    clipboard_mode: clipboard_protocol.ModeSupport,
    /// The terminal answered the image query (`image_protocol.query`):
    /// true when it draws images.
    image_support: bool,
};

const Capability = enum {
    unknown,
    supported,
    unsupported,
};

const Config = struct {
    report_follows_background: bool = false,
    fallback_allowed: bool = false,
};

const FocusMode = enum {
    unchanged,
    enable,
    disable,
};

const PlanContext = struct {
    writes_held: bool = false,
};

/// Single-write theme probe emitted by `app_theme_runtime.executeAction`.
pub const WireProbe = enum {
    none,
    /// `DA1` only (`\x1b[c`): drain fence before a 2-step background read.
    /// Traced as `kind=response_fence`.
    fence,
    /// `2031h` plus optional `996n`, without `DA1`: periodic rearm and resume
    /// when color-scheme reports are already supported.
    rearm,
    /// `2031h` plus optional `996n` followed by `DA1`.
    scheme,
    /// `OSC 11;?` followed by `DA1`. Traced as `kind=background`.
    background,
    /// `2031h` plus optional `996n`, `OSC 11;?`, and `DA1` in one write.
    scheme_and_background,
};

/// Wire writes planned by `Monitor.plan` for the caller to execute in order:
/// first `focus_mode`, then `probe`.
pub const Action = struct {
    focus_mode: FocusMode = .unchanged,
    probe: WireProbe = .none,
    include_scheme_query: bool = false,
    sent_held_scheme: bool = false,
};

const FencedProbe = struct {
    started_ms: i64,
    deadline_ms: i64,
    expects_osc11: bool,
    expects_scheme: bool,
    from_launch_probe: bool = false,
    background_answered: bool = false,
    solicited_scheme_pending: bool = false,
    saw_osc11_drop: bool = false,
    saw_scheme_echo_drop: bool = false,
    had_held_scheme: bool = false,
    saw_paste_during_probe: bool = false,
    /// True when a `DA1` arrived after an `OSC 11` sample while the monotonic
    /// ledger lagged behind `da1_target`, so timeout settles the sample instead
    /// of dropping it when an earlier `DA1` was permanently lost.
    saw_unmatched_da1: bool = false,
    /// Monotonic `da1_sent` target stamped by `noteDa1Sent` once this probe's
    /// `DA1` write succeeds; earlier stale `DA1` replies do not close it.
    da1_target: ?u64 = null,
    background: ?ThemeUpdate = null,
};

const DrainFence = struct {
    deadline_ms: i64,
    saw_paste_during_probe: bool = false,
    saw_unmatched_da1: bool = false,
    da1_target: ?u64 = null,
};

const ProbeState = union(enum) {
    idle,
    awaiting_drain_fence: DrainFence,
    background_ready,
    awaiting_fence: FencedProbe,
    /// fx asks nothing, because the terminal shows its background, and a guess
    /// (`unanswered_light`) waits until this deadline for a report.
    awaiting_report: i64,
};

const PendingProbe = enum {
    none,
    fallback,
    give_back,
    notification,
    manual_refresh,
    resume_probe,
    pin_exit,

    fn rank(self: PendingProbe) u8 {
        return switch (self) {
            .none => 0,
            .fallback => 1,
            .give_back => 2,
            .notification => 3,
            .manual_refresh => 4,
            .resume_probe => 5,
            .pin_exit => 6,
        };
    }

    fn allowsWhenOsc11Unsupported(self: PendingProbe) bool {
        return switch (self) {
            // Only unsolicited fallback polling is suppressed when startup saw
            // no OSC 11 reply; explicit probes, color-scheme notifications, and
            // background releases still query so detached tmux sessions pick up
            // a later pane style or attached client, and bare DA1 closes in 1 RTT.
            .pin_exit, .resume_probe, .manual_refresh, .give_back, .notification => true,
            .none, .fallback => false,
        };
    }

    fn survivesFallbackSettle(self: PendingProbe) bool {
        return switch (self) {
            .pin_exit, .resume_probe, .manual_refresh => true,
            .none, .fallback, .give_back, .notification => false,
        };
    }
};

const PendingWork = struct {
    probe: PendingProbe = .none,
    scheme_request: bool = false,
    scheme_request_was_held: bool = false,
    read_owed_after_hold: bool = false,
};

const OscResync = union(enum) {
    none,
    discarding: struct { dropped: u16, deadline_ms: i64 },
    escape: struct { deadline_ms: i64, dropped: u16 },
};

const AbandonedControlString = enum { osc, st };

pub const Monitor = struct {
    enabled: bool = false,
    pinned: bool = false,
    candidate: [max_candidate_bytes]u8 = undefined,
    candidate_len: u8 = 0,
    candidate_deadline_ms: i64 = 0,
    /// Invariant: `osc_resync == .none or candidate_len == 0`.
    osc_resync: OscResync = .none,
    deferred: [max_candidate_bytes]u8 = undefined,
    deferred_start: u8 = 0,
    deferred_len: u8 = 0,
    deferred_input_in_flight: bool = false,
    probe: ProbeState = .idle,
    pending: PendingWork = .{},
    scheme_reports: Capability = .unknown,
    osc11_support: Capability = .unknown,
    fallback_allowed: bool = false,
    focused: bool = true,
    focus_reporting_enabled: bool = false,
    last_check_end_ms: ?i64 = null,
    notification_light: ?bool = null,
    /// The mode a pin exit settles when the terminal answers neither its query
    /// nor with a color-scheme report.
    unanswered_light: ?bool = null,
    settled_update: ?ThemeUpdate = null,
    /// The settled update waits, and the trace said so once.
    settled_hold_traced: bool = false,
    /// When fx next turns theme notifications (DEC mode 2031) on again.
    rearm: mode_rearm.Schedule = .{},
    /// `poll` dropped the start of a clipboard reply that stalled; the
    /// clipboard reader must drop its rest (`takeDroppedClipboardStart`).
    dropped_clipboard_start: ?clipboard_protocol.DroppedStart = null,
    /// Set whenever the monitor abandons an unterminated control-string
    /// candidate (`osc11_idle_timeout`, `osc11_truncated`, non-ST `ESC` or
    /// idle timeout or cap overflow in `OscResync`, or
    /// `dropBrokenClipboardStart`) so a focused decision/auth surface can
    /// transition the decoder into orphan discard after any interrupting
    /// complete sequence finishes (R1.8, R4.1).
    abandoned_control_string: ?AbandonedControlString = null,
    /// Monotonic process-wide DA1 (`CSI c`) ledger (single owner, R1.8, R4.1).
    /// `da1_sent` increments only after a write containing a DA1 query succeeds
    /// and is NEVER decremented on query timeouts. `da1_received` increments on
    /// each consumed DA1 reply while `da1_received < da1_sent` (stale replies
    /// arriving at ledger 0 never underflow).
    da1_sent: u64 = 0,
    da1_received: u64 = 0,
    /// Set if any write containing a DA1 query failed or was partial/cut so the
    /// exact number of terminal-received DA1 queries is unknown (fail closed).
    da1_ledger_unknown: bool = false,
    /// Target `da1_sent` position for the active decision/auth surface's fence,
    /// or null when no decision fence is pending.
    decision_fence_target: ?u64 = null,
    /// True when the immediately preceding reply before the fence DA1 was a
    /// DECRPM for mode 5522 reporting reset (`Ps=2`) or unrecognized (`Ps=0`),
    /// tagging our fence reply against stale external DA1 replies (R4.1).
    decision_fence_decrpm_confirmed: bool = false,
    /// A clipboard request is open, so more reply starts are held
    /// (`clipboard_protocol.holdsReplyStart`). The input loop sets it before
    /// each byte (`expectClipboardReply`).
    clipboard_reply_expected: bool = false,
    /// The image query waits for its answer (`expectImageReply`). A
    /// terminal that does not draw images never answers, so this can stay
    /// set; it only makes Alt+_ wait out the reply's idle timeout.
    image_reply_expected: bool = false,
    /// The candidate is a clipboard reply start that `poll` drops, not types,
    /// when it stalls.
    candidate_holds_clipboard: bool = false,
    /// The terminal has the background fx gave it, so an OSC 11 query would
    /// read fx's own color back (`noteOwnBackground`).
    own_background: bool = false,
    /// The terminal derives its color-scheme report from the background it
    /// shows, fx's own included, as tmux does for its pane.
    report_follows_background: bool = false,
    /// A frame kept the terminal's background for a read
    /// (`noteBackgroundKept`), so the theme's still owes the terminal.
    background_kept: bool = false,
    /// A complete primary device attributes fence was consumed since the last
    /// `takeResponseFence` call.
    saw_response_fence: bool = false,

    pub fn start(self: *Monitor) void {
        self.enabled = true;
    }

    pub fn configure(self: *Monitor, config: Config) void {
        self.report_follows_background = config.report_follows_background;
        self.fallback_allowed = config.fallback_allowed;
    }

    /// Records whether the active theme pins the light or dark variant. On pin
    /// entry, pending probe work and settled updates are cleared while keeping
    /// any previously held scheme request for a bounded retry after a brief pin.
    pub fn notePinned(self: *Monitor, pinned: bool) void {
        self.pinned = pinned;
        if (!pinned) return;
        self.settled_update = null;
        self.settled_hold_traced = false;
        self.pending.probe = .none;
        if (self.rearm.next_ms == std.math.minInt(i64)) {
            self.rearm.next_ms = null;
        }
    }

    /// Records that interactive startup already wrote
    /// `theme_background_query_with_fence` before the event loop began, so the
    /// monitor owns its OSC 11 reply and DA1 fence without writing a second
    /// query or blocking the first frame (`RULES.md` R2.1).
    pub fn noteLaunchBackgroundQuerySent(self: *Monitor, unanswered: ?bool, now_ms: i64) void {
        self.noteDa1Sent();
        if (!self.enabled) return;
        self.unanswered_light = unanswered;
        self.probe = .{ .awaiting_fence = .{
            .started_ms = now_ms,
            .deadline_ms = io_mod.addMillis(now_ms, background_response_timeout_ms),
            .expects_osc11 = true,
            .expects_scheme = false,
            .from_launch_probe = true,
            .da1_target = self.da1_sent,
        } };
    }

    /// Notes that startup or a switch held its notifications and color-scheme
    /// request while fx could not write. `plan` sends them once no in-flight
    /// launch probe or write hold remains active
    /// (`tests/tla/theme/ThemeReads.tla` GuessLast).
    pub fn holdSchemeRequest(self: *Monitor) void {
        self.pending.scheme_request = true;
        self.pending.scheme_request_was_held = true;
    }

    /// Returns true once after a complete DA1 response fence was consumed.
    pub fn takeResponseFence(self: *Monitor) bool {
        const saw = self.saw_response_fence;
        self.saw_response_fence = false;
        return saw;
    }

    /// Leaves a pinned theme, discarding stale mode state accumulated while
    /// pinned and queuing a pin-exit probe. When `writes_held` is true, marks
    /// the scheme request and read as held for a single bounded retry on write
    /// failure; when false, preserves any prior held-scheme flag.
    pub fn notePinExit(self: *Monitor, unanswered: ?bool, writes_held: bool) void {
        self.pinned = false;
        self.notification_light = null;
        self.settled_update = null;
        self.settled_hold_traced = false;
        self.pending.probe = .none;
        if (self.rearm.next_ms == std.math.minInt(i64)) {
            self.rearm.next_ms = null;
        }
        self.unanswered_light = unanswered;
        self.pending.scheme_request = true;
        self.mergePendingProbe(.pin_exit);
        if (writes_held) {
            self.pending.scheme_request_was_held = true;
            self.pending.read_owed_after_hold = true;
        }
    }

    /// Records a return from job-control suspend. Resets focus tracking and,
    /// when unpinned, schedules re-enabling mode 2031 plus a background probe
    /// whenever either capability is not yet known supported.
    pub fn noteResume(self: *Monitor) void {
        self.focused = true;
        self.focus_reporting_enabled = false;
        if (self.pinned) return;
        self.pending.scheme_request = true;
        if (self.scheme_reports != .supported or self.osc11_support != .supported) {
            self.mergePendingProbe(.resume_probe);
        }
    }

    /// Records whether the terminal holds the background fx gave it, as the
    /// committed shadow says (`tests/tla/theme/TerminalColors.tla` NoOwnEcho,
    /// Follows).
    pub fn noteOwnBackground(self: *Monitor, owned: bool) void {
        if (self.own_background and !owned) {
            if (!self.pinned) self.mergePendingProbe(.give_back);
            if (self.probe == .awaiting_report) self.probe = .idle;
        }
        self.own_background = owned;
    }

    /// Queues a one-shot manual `OSC 11` refresh (for example `/theme <current>`).
    /// Ignored while disabled, pinned, or displaying fx's own background.
    pub fn requestManualRefresh(self: *Monitor) void {
        if (!self.enabled or self.pinned or self.own_background) return;
        debug_trace.logf("theme", "theme_probe_requested reason=manual_refresh", .{});
        self.mergePendingProbe(.manual_refresh);
    }

    /// Queues a fallback `OSC 11` check when a non-empty prompt is submitted
    /// while fallback polling is active, idle, and past cooldown.
    pub fn notePromptSubmitted(self: *Monitor, now_ms: i64) void {
        if (!self.wantsFallbackActive()) return;
        if (self.probe != .idle) return;
        if (!self.fallbackCooldownElapsed(now_ms)) return;
        debug_trace.logf("theme", "theme_fallback_triggered reason=prompt_submit", .{});
        self.mergePendingProbe(.fallback);
    }

    /// Whether DEC mode 1004 focus reporting should be enabled for `pinned`.
    /// Stays true across temporary own-background previews so hovering does not
    /// toggle focus reporting on and off; `CSI I` is ignored while `own_background`.
    pub fn wantsFocusReporting(self: *const Monitor, pinned: bool) bool {
        return self.enabled and
            self.fallback_allowed and
            !pinned and
            self.scheme_reports == .unsupported and
            self.osc11_support == .supported;
    }

    /// Records that `\x1b[?1004h` or `\x1b[?1004l` was written successfully.
    pub fn noteFocusModeWritten(self: *Monitor, enabled: bool) void {
        self.focus_reporting_enabled = enabled;
    }

    /// Advances the monitor and returns the next wire writes to perform.
    /// Emits zero bytes while disabled or `ctx.writes_held`. While pinned, only
    /// emits a deferred focus-reporting disable if one is still active.
    pub fn plan(self: *Monitor, now_ms: i64, ctx: PlanContext) Action {
        if (!self.enabled or ctx.writes_held) return .{};

        var action: Action = .{};
        const want_focus = self.wantsFocusReporting(self.pinned);
        if (want_focus != self.focus_reporting_enabled) {
            action.focus_mode = if (want_focus) .enable else .disable;
        }
        if (self.pinned) return action;

        switch (self.probe) {
            .awaiting_drain_fence, .awaiting_fence => return action,
            .idle, .background_ready, .awaiting_report => {},
        }

        // Drop unsolicited fallback probes when OSC 11 is known unsupported so
        // `keepsTerminalBackground` can never stay true indefinitely.
        if (self.osc11_support == .unsupported and
            self.pending.probe != .none and
            !self.pending.probe.allowsWhenOsc11Unsupported())
        {
            self.pending.probe = .none;
        }

        const include_996 = !self.reportIsOwnEcho();
        switch (self.probe) {
            .awaiting_drain_fence, .awaiting_fence => unreachable,
            .background_ready => {
                if (self.own_background) {
                    self.probe = .idle;
                } else if (self.pending.scheme_request) {
                    const had_held = self.pending.scheme_request_was_held;
                    self.pending.scheme_request = false;
                    self.pending.scheme_request_was_held = false;
                    self.pending.probe = .none;
                    self.pending.read_owed_after_hold = false;
                    self.rearm.schedule(now_ms);
                    self.probe = .{ .awaiting_fence = .{
                        .started_ms = now_ms,
                        .deadline_ms = io_mod.addMillis(now_ms, background_response_timeout_ms),
                        .expects_osc11 = true,
                        .expects_scheme = include_996,
                        .solicited_scheme_pending = include_996,
                        .had_held_scheme = had_held,
                    } };
                    action.probe = .scheme_and_background;
                    action.include_scheme_query = include_996;
                    action.sent_held_scheme = had_held;
                    return action;
                } else {
                    self.pending.probe = .none;
                    self.pending.read_owed_after_hold = false;
                    self.probe = .{ .awaiting_fence = .{
                        .started_ms = now_ms,
                        .deadline_ms = io_mod.addMillis(now_ms, background_response_timeout_ms),
                        .expects_osc11 = true,
                        .expects_scheme = false,
                        .solicited_scheme_pending = false,
                    } };
                    action.probe = .background;
                    return action;
                }
            },
            .awaiting_report => {
                if (!self.pending.scheme_request and self.pending.probe == .none) return action;
            },
            .idle => {},
        }

        const wants_read = self.pending.probe != .none or self.pending.read_owed_after_hold;
        if (self.pending.scheme_request) {
            const had_held = self.pending.scheme_request_was_held;
            const had_probe = self.pending.probe != .none;
            const can_ask_osc11 = wants_read and !self.own_background and
                (self.osc11_support != .unsupported or self.pending.probe.allowsWhenOsc11Unsupported() or self.pending.read_owed_after_hold);
            self.pending.scheme_request = false;
            self.pending.scheme_request_was_held = false;
            self.pending.read_owed_after_hold = false;
            self.pending.probe = .none;
            self.rearm.schedule(now_ms);
            if (can_ask_osc11) {
                self.probe = .{ .awaiting_fence = .{
                    .started_ms = now_ms,
                    .deadline_ms = io_mod.addMillis(now_ms, background_response_timeout_ms),
                    .expects_osc11 = true,
                    .expects_scheme = include_996,
                    .solicited_scheme_pending = include_996,
                    .had_held_scheme = had_held,
                } };
                action.probe = .scheme_and_background;
                action.include_scheme_query = include_996;
                action.sent_held_scheme = had_held;
                return action;
            }
            const rearm_only = self.notification_light == null and self.unanswered_light == null and
                (self.scheme_reports == .supported or !include_996 or
                    (!had_probe and !wants_read and (self.osc11_support == .unsupported or !self.fallback_allowed)));
            if (rearm_only) {
                self.probe = .idle;
                action.probe = .rearm;
                action.include_scheme_query = include_996;
                action.sent_held_scheme = had_held;
                return action;
            }
            self.probe = .{ .awaiting_fence = .{
                .started_ms = now_ms,
                .deadline_ms = io_mod.addMillis(now_ms, background_response_timeout_ms),
                .expects_osc11 = false,
                .expects_scheme = include_996,
                .solicited_scheme_pending = false,
                .had_held_scheme = had_held,
            } };
            action.probe = .scheme;
            action.include_scheme_query = include_996;
            action.sent_held_scheme = had_held;
            return action;
        }

        if (wants_read) {
            if (self.settleWithoutAsking(now_ms)) return action;
            const reason = self.pending.probe;
            if (reason == .notification or reason == .give_back) {
                self.pending.read_owed_after_hold = false;
                self.probe = .{ .awaiting_drain_fence = .{
                    .deadline_ms = io_mod.addMillis(now_ms, background_response_timeout_ms),
                } };
                action.probe = .fence;
                return action;
            }
            self.pending.probe = .none;
            self.pending.read_owed_after_hold = false;
            self.probe = .{ .awaiting_fence = .{
                .started_ms = now_ms,
                .deadline_ms = io_mod.addMillis(now_ms, background_response_timeout_ms),
                .expects_osc11 = true,
                .expects_scheme = false,
                .solicited_scheme_pending = false,
            } };
            action.probe = .background;
            return action;
        }

        // Periodic rearm or fallback check (30 s cadence).
        if (self.wantsFallbackActive()) {
            if (!self.focused) return action;
            const last = self.last_check_end_ms orelse {
                self.last_check_end_ms = now_ms;
                return action;
            };
            if (now_ms -| last >= mode_rearm.interval_ms) {
                self.rearm.schedule(now_ms);
                self.probe = .{ .awaiting_fence = .{
                    .started_ms = now_ms,
                    .deadline_ms = io_mod.addMillis(now_ms, background_response_timeout_ms),
                    .expects_osc11 = true,
                    .expects_scheme = false,
                    .solicited_scheme_pending = false,
                } };
                action.probe = .background;
                debug_trace.logf("theme", "theme_fallback_triggered reason=periodic", .{});
            }
            return action;
        }

        if (self.reportIsOwnEcho() or self.scheme_reports == .unsupported) return action;
        if (!self.rearm.due(now_ms)) return action;
        self.rearm.schedule(now_ms);
        if (self.scheme_reports == .supported or self.osc11_support == .unsupported or !self.fallback_allowed) {
            action.probe = .rearm;
            action.include_scheme_query = true;
        } else {
            self.probe = .{ .awaiting_fence = .{
                .started_ms = now_ms,
                .deadline_ms = io_mod.addMillis(now_ms, background_response_timeout_ms),
                .expects_osc11 = false,
                .expects_scheme = true,
                .solicited_scheme_pending = false,
            } };
            action.probe = .scheme;
            action.include_scheme_query = true;
        }
        return action;
    }

    /// Whether a frame must keep the background the terminal has, not give it
    /// the theme's, because an unpinned read of the terminal's own background
    /// is owed and its query is not out yet (`tests/tla/theme/ThemeReads.tla`
    /// FrameBg, ReadsTerminal).
    pub fn keepsTerminalBackground(self: *const Monitor) bool {
        if (!self.enabled or self.pinned or self.own_background) return false;
        return switch (self.probe) {
            .idle, .awaiting_fence => self.pending.probe != .none or self.pending.read_owed_after_hold,
            .awaiting_drain_fence, .background_ready => true,
            .awaiting_report => false,
        };
    }

    /// Notes that a frame kept the terminal's background, for a read
    /// (`keepsTerminalBackground`) or while a hold keeps theme writes
    /// (`app_render_runtime.zig` `themeWritesHeld`).
    pub fn noteBackgroundKept(self: *Monitor) void {
        self.background_kept = true;
    }

    /// Whether a frame kept the terminal's background for a read that no
    /// longer needs it, so fx owes the terminal a frame with the theme's
    /// background.
    pub fn takeBackgroundRelease(self: *Monitor) bool {
        if (!self.background_kept or self.keepsTerminalBackground()) return false;
        self.background_kept = false;
        return true;
    }

    pub fn hasPendingInput(self: *const Monitor) bool {
        return self.candidate_len > 0 or
            self.osc_resync == .escape or
            self.deferred_start < self.deferred_len or
            self.deferred_input_in_flight;
    }

    /// Whether a `DA1` fence reply is currently outstanding (either for an
    /// active theme probe or an earlier unmatched ledger write). Used after a
    /// bracketed paste end marker so coalesced `OSC 11`/`DA1` suffix replies
    /// are consumed instead of dropped into the paste suffix (`R1.8`, `R4.1`).
    pub fn hasOutstandingFence(self: *const Monitor) bool {
        return switch (self.probe) {
            .awaiting_fence, .awaiting_drain_fence => true,
            else => self.da1_received < self.da1_sent,
        };
    }

    /// Notes that a byte inside an active paste body bypassed the monitor.
    /// If the active fenced probe later times out without its `DA1`, the
    /// ledger marks itself uncertain because the terminal may have interleaved
    /// `DA1` inside the paste body (`R4.1`).
    pub fn notePasteBodyByte(self: *Monitor) void {
        switch (self.probe) {
            .awaiting_fence => |*p| p.saw_paste_during_probe = true,
            .awaiting_drain_fence => |*d| d.saw_paste_during_probe = true,
            .idle, .background_ready, .awaiting_report => {},
        }
    }

    /// Whether an OSC 11 background query is currently in flight whose reply
    /// arrives as a control string (`ESC ] 11 ; ...`). Stays true for a
    /// non-blocking launch OSC 11 query until its reply, DA1 fence, or deadline
    /// arrives, and false once OSC 11 has already been answered.
    pub fn expectsControlStringReply(self: *const Monitor) bool {
        if (!self.enabled) return false;
        return switch (self.probe) {
            .awaiting_fence => |p| p.expects_osc11 and !p.background_answered,
            else => false,
        };
    }

    /// Deadline for holding a lone `0x1b` candidate: while an OSC 11 background
    /// query is outstanding, anchor the hold absolutely from when the query was
    /// sent (never extended per Escape byte) so stale queries cannot impose a
    /// fresh 75 ms hold on user Esc presses.
    fn loneEscapeCandidateDeadlineMs(self: *const Monitor, now_ms: i64) i64 {
        const relative = io_mod.addMillis(now_ms, response_idle_timeout_ms);
        return switch (self.probe) {
            .awaiting_fence => |p| if (p.expects_osc11)
                @min(relative, io_mod.addMillis(p.started_ms, response_idle_timeout_ms))
            else
                relative,
            else => relative,
        };
    }

    /// The image query went out (`image_protocol.query`): its answer is
    /// taken until it comes.
    pub fn expectImageReply(self: *Monitor) void {
        self.image_reply_expected = true;
    }

    pub fn expectClipboardReply(self: *Monitor, expected: bool) void {
        self.clipboard_reply_expected = expected;
    }

    /// Records that a write containing a DA1 (`CSI c`) query succeeded in this
    /// process. Never forgotten on query timeout (R1.8, R4.1). Stamps any
    /// newly planned fenced probe waiting for its `DA1` target.
    pub fn noteDa1Sent(self: *Monitor) void {
        self.da1_sent += 1;
        switch (self.probe) {
            .awaiting_fence => |*p| if (p.da1_target == null) {
                p.da1_target = self.da1_sent;
            },
            .awaiting_drain_fence => |*d| if (d.da1_target == null) {
                d.da1_target = self.da1_sent;
            },
            .idle, .background_ready, .awaiting_report => {},
        }
    }

    /// Records that a write containing a DA1 query failed or was partial/cut,
    /// making the process DA1 ledger unknown so decision surfaces fail closed.
    pub fn noteDa1WriteUncertain(self: *Monitor) void {
        self.da1_ledger_unknown = true;
        debug_trace.logf("theme", "da1_ledger_unknown", .{});
    }

    /// Marks that a decision/auth surface committed `\x1b[?5522l\x1b[?5522$p\x1b[c`.
    /// Records the exact monotonic ledger position so earlier unconsumed DA1
    /// queries (including timed-out theme queries, startup DA1, or prior
    /// decision surfaces) cannot prematurely clear this fence (R1.8, R4.1).
    pub fn beginDecisionFence(self: *Monitor) void {
        self.da1_sent += 1;
        self.decision_fence_target = self.da1_sent;
        self.decision_fence_decrpm_confirmed = false;
        debug_trace.logf(
            "theme",
            "decision_fence_started target={d} received={d} unknown={}",
            .{ self.da1_sent, self.da1_received, self.da1_ledger_unknown },
        );
    }

    /// Clears the active decision-surface fence target when the surface closes.
    /// Does NOT alter `da1_sent` or `da1_received`, so any still-unconsumed DA1
    /// from this surface remains accounted for by future surfaces.
    pub fn clearDecisionFence(self: *Monitor) void {
        self.decision_fence_target = null;
        self.decision_fence_decrpm_confirmed = false;
    }

    pub fn decisionFencePending(self: *const Monitor) bool {
        return self.decision_fence_target != null;
    }

    pub fn feed(self: *Monitor, byte: u8, now_ms: i64) FeedResult {
        if (!self.enabled) return forwardByte(byte);
        if (self.osc_resync != .none) return self.feedOscResync(byte, now_ms);
        if (self.candidate_len == 0 and byte != 0x1b) {
            self.decision_fence_decrpm_confirmed = false;
            return forwardByte(byte);
        }
        if (self.candidate_len == 1 and byte == 0x1b) {
            self.decision_fence_decrpm_confirmed = false;
            self.candidate_deadline_ms = self.loneEscapeCandidateDeadlineMs(now_ms);
            return forwardByte(byte);
        }
        if (self.candidate_len == self.candidate.len) {
            self.decision_fence_decrpm_confirmed = false;
            return self.forwardCandidateWith(byte);
        }

        const clipboard_start = clipboard_replies and
            clipboard_protocol.replyStartIsCertain(self.candidate[0..self.candidate_len]);
        self.candidate[self.candidate_len] = byte;
        self.candidate_len += 1;
        const candidate = self.candidate[0..self.candidate_len];
        // The rest of a reply comes before any later key, so a held clipboard
        // reply start waits through a stall instead of being typed.
        self.candidate_holds_clipboard = clipboard_replies and
            clipboard_protocol.holdsReplyStart(candidate, self.clipboard_reply_expected);
        self.candidate_deadline_ms = if (self.candidate_holds_clipboard)
            io_mod.addMillis(now_ms, clipboard_protocol.packet_idle_timeout_ms)
        else if (self.candidate_len == 1 and byte == 0x1b)
            self.loneEscapeCandidateDeadlineMs(now_ms)
        else
            io_mod.addMillis(now_ms, response_idle_timeout_ms);
        if (std.mem.eql(u8, candidate, dark_response)) {
            self.resetCandidate();
            self.decision_fence_decrpm_confirmed = false;
            self.queueRefresh(false);
            return .consumed;
        }
        if (std.mem.eql(u8, candidate, light_response)) {
            self.resetCandidate();
            self.decision_fence_decrpm_confirmed = false;
            self.queueRefresh(true);
            return .consumed;
        }
        if (std.mem.eql(u8, candidate, focus_in_response)) {
            self.resetCandidate();
            self.decision_fence_decrpm_confirmed = false;
            self.handleFocusIn(now_ms);
            return .consumed;
        }
        if (std.mem.eql(u8, candidate, focus_out_response)) {
            self.resetCandidate();
            self.decision_fence_decrpm_confirmed = false;
            self.focused = false;
            return .consumed;
        }
        if (std.mem.startsWith(u8, dark_response, candidate) or
            std.mem.startsWith(u8, light_response, candidate))
        {
            return .pending;
        }

        // Clipboard replies share the ESC prefix with every other terminal
        // reply, so the monitor that sees replies first hands them off.
        if (comptime clipboard_replies) {
            switch (clipboard_protocol.classifyReplyStart(candidate)) {
                .none => if (clipboard_start) return self.dropBrokenClipboardStart(byte, now_ms),
                .pending => return .pending,
                .packet => {
                    self.resetCandidate();
                    self.decision_fence_decrpm_confirmed = false;
                    return .clipboard_packet;
                },
                .mode => |support| {
                    const report = clipboard_protocol.classifyModeReport(candidate);
                    self.resetCandidate();
                    if (self.decision_fence_target != null) {
                        self.decision_fence_decrpm_confirmed = if (report) |r| r.confirmsDisabled() else false;
                    }
                    return .{ .clipboard_mode = support };
                },
            }
        }

        // While the image query waits for its answer, a graphics reply is
        // the terminal's, never a key. Otherwise Alt+_ stays a key at once.
        if (self.image_reply_expected) switch (image_protocol.classifyReply(candidate)) {
            .none => {},
            .pending => return .pending,
            .other => {
                self.resetCandidate();
                self.decision_fence_decrpm_confirmed = false;
                return .consumed;
            },
            .supported, .unsupported => |reply| {
                self.resetCandidate();
                self.decision_fence_decrpm_confirmed = false;
                self.image_reply_expected = false;
                return .{ .image_support = reply == .supported };
            },
        };

        switch (theme_protocol.classifyPrimaryDeviceAttributes(candidate)) {
            .pending => return .pending,
            .complete => {
                self.resetCandidate();
                const decrpm_ok = self.decision_fence_decrpm_confirmed;
                self.decision_fence_decrpm_confirmed = false;
                self.saw_response_fence = true;
                if (self.da1_received < self.da1_sent) {
                    self.da1_received += 1;
                }
                self.finishResponseFence(now_ms);
                if (self.decision_fence_target) |target| {
                    if (!self.da1_ledger_unknown and self.da1_received >= target and decrpm_ok) {
                        self.decision_fence_target = null;
                        debug_trace.logf(
                            "theme",
                            "decision_fence_cleared received={d} target={d}",
                            .{ self.da1_received, target },
                        );
                    }
                }
                return .consumed;
            },
            .invalid => {},
        }

        // Once a candidate crosses the OSC 11 certainty prefix, keep valid
        // prefixes and route malformed or overlong bursts into bounded discard
        // instead of forwarding payload bytes.
        if (self.isCertainOsc11Prefix(candidate)) {
            const len = candidate.len;
            const prev = candidate[len - 2];
            if (byte == 0x07 or (prev == 0x1b and byte == '\\')) {
                self.decision_fence_decrpm_confirmed = false;
                if (theme_protocol.parseOsc11Response(candidate)) |background| {
                    self.setOsc11Support(.supported);
                    if (self.last_check_end_ms == null) self.last_check_end_ms = now_ms;
                    switch (self.probe) {
                        .awaiting_fence => |*p| {
                            if (p.expects_osc11) {
                                p.solicited_scheme_pending = false;
                                p.background_answered = true;
                                if (p.from_launch_probe) {
                                    // Startup sent one OSC 11 query: apply a real
                                    // answer at once without waiting for DA1, so
                                    // terminals that answer OSC 11 without DA1 still
                                    // get the right theme. Keep the probe open only to
                                    // consume a trailing DA1 fence and release the
                                    // held color-scheme request.
                                    p.background = null;
                                    const is_explicit_reread = switch (self.pending.probe) {
                                        .give_back, .manual_refresh, .resume_probe => true,
                                        else => false,
                                    };
                                    if (!(self.pending.probe != .none and (is_explicit_reread or self.notification_light != background.light))) {
                                        self.pending.probe = .none;
                                        self.pending.read_owed_after_hold = false;
                                        self.notification_light = null;
                                        self.unanswered_light = null;
                                        self.settled_update = .{
                                            .light = background.light,
                                            .rgb = background.rgb,
                                            .from_launch_probe = true,
                                        };
                                        self.settled_hold_traced = false;
                                    }
                                } else {
                                    p.background = .{
                                        .light = background.light,
                                        .rgb = background.rgb,
                                    };
                                }
                            }
                        },
                        else => {},
                    }
                } else {
                    debug_trace.logf(
                        "theme",
                        "theme osc11 candidate dropped bytes={d} reason=osc11_malformed",
                        .{len},
                    );
                    self.noteOsc11Dropped();
                }
                self.resetCandidate();
                return .consumed;
            }
            if (byte == 0x18 or byte == 0x1a) {
                debug_trace.logf(
                    "theme",
                    "theme osc11 candidate dropped bytes={d} reason=osc11_cancelled",
                    .{len},
                );
                self.decision_fence_decrpm_confirmed = false;
                self.noteOsc11Dropped();
                self.resetCandidate();
                return .consumed;
            }
            if (prev == 0x1b) {
                debug_trace.logf(
                    "theme",
                    "theme osc11 candidate dropped bytes={d} reason=osc11_truncated",
                    .{len - 2},
                );
                self.decision_fence_decrpm_confirmed = false;
                self.noteAbandonedControlString(candidate[0 .. len - 2]);
                self.noteOsc11Dropped();
                self.candidate[0] = 0x1b;
                self.candidate_len = 1;
                self.candidate_holds_clipboard = false;
                self.candidate_deadline_ms = self.loneEscapeCandidateDeadlineMs(now_ms);
                return self.feed(byte, now_ms);
            }
            if (byte == 0x1b) return .pending;
            if (len > max_osc11_payload_bytes or !theme_protocol.isValidOsc11RgbPrefix(candidate)) {
                debug_trace.logf(
                    "theme",
                    "theme osc11 candidate dropped bytes={d} reason=osc11_malformed",
                    .{len - 1},
                );
                self.decision_fence_decrpm_confirmed = false;
                self.noteOsc11Dropped();
                self.resetCandidate();
                self.osc_resync = .{ .discarding = .{
                    .dropped = 0,
                    .deadline_ms = io_mod.addMillis(now_ms, response_idle_timeout_ms),
                } };
                return self.feedOscResync(byte, now_ms);
            }
            return .pending;
        }
        if (std.mem.startsWith(u8, theme_protocol.osc11_rgb_prefix, candidate)) return .pending;
        self.decision_fence_decrpm_confirmed = false;
        return self.forwardCandidate();
    }

    fn feedOscResync(self: *Monitor, byte: u8, now_ms: i64) FeedResult {
        std.debug.assert(self.candidate_len == 0);
        self.decision_fence_decrpm_confirmed = false;
        switch (self.osc_resync) {
            .none => unreachable,
            .discarding => |state| {
                if (now_ms >= state.deadline_ms) {
                    debug_trace.logf("theme", "theme osc11 resync ended bytes={d} reason=idle_timeout", .{state.dropped});
                    self.osc_resync = .none;
                    self.abandoned_control_string = .osc;
                    return self.feed(byte, now_ms);
                }
                if (byte == 0x07 or byte == 0x18 or byte == 0x1a) {
                    debug_trace.logf("theme", "theme osc11 resync ended bytes={d} reason=terminated", .{state.dropped + 1});
                    self.osc_resync = .none;
                    return .consumed;
                }
                if (byte == 0x1b) {
                    self.osc_resync = .{ .escape = .{
                        .deadline_ms = io_mod.addMillis(now_ms, response_idle_timeout_ms),
                        .dropped = state.dropped,
                    } };
                    return .pending;
                }
                if (state.dropped + 1 >= max_osc11_discard_bytes) {
                    debug_trace.logf("theme", "theme osc11 resync ended bytes={d} reason=cap_reached", .{state.dropped + 1});
                    self.osc_resync = .none;
                    self.abandoned_control_string = .osc;
                    return .consumed;
                }
                self.osc_resync = .{ .discarding = .{
                    .dropped = state.dropped + 1,
                    .deadline_ms = io_mod.addMillis(now_ms, response_idle_timeout_ms),
                } };
                return .consumed;
            },
            .escape => |esc| {
                self.osc_resync = .none;
                if (byte == '\\') {
                    debug_trace.logf("theme", "theme osc11 resync ended bytes={d} reason=st_terminated", .{esc.dropped});
                    return .consumed;
                }
                self.abandoned_control_string = .osc;
                self.candidate[0] = 0x1b;
                self.candidate_len = 1;
                self.candidate_holds_clipboard = false;
                self.candidate_deadline_ms = self.loneEscapeCandidateDeadlineMs(now_ms);
                return self.feed(byte, now_ms);
            },
        }
    }

    /// Whether `poll` acts at `now_ms`: a held reply start, an OSC 11 resync
    /// window, or an active query has reached its deadline.
    pub fn due(self: *const Monitor, now_ms: i64) bool {
        if (self.candidate_len > 0 and now_ms >= self.candidate_deadline_ms) return true;
        switch (self.osc_resync) {
            .discarding => |state| if (now_ms >= state.deadline_ms) return true,
            .escape => |esc| if (now_ms >= esc.deadline_ms) return true,
            .none => {},
        }
        return switch (self.probe) {
            .awaiting_drain_fence => |d| now_ms >= d.deadline_ms,
            .awaiting_report => |deadline_ms| now_ms >= deadline_ms,
            .awaiting_fence => |p| now_ms >= p.deadline_ms,
            .idle, .background_ready => false,
        };
    }

    pub fn poll(self: *Monitor, now_ms: i64) void {
        if (!self.due(now_ms)) return;
        switch (self.osc_resync) {
            .discarding => |state| if (now_ms >= state.deadline_ms) {
                debug_trace.logf("theme", "theme osc11 resync ended bytes={d} reason=idle_timeout", .{state.dropped});
                self.osc_resync = .none;
                self.abandoned_control_string = .osc;
                self.decision_fence_decrpm_confirmed = false;
            },
            .escape => |esc| if (now_ms >= esc.deadline_ms) {
                debug_trace.logf("theme", "theme osc11 resync ended bytes={d} reason=escape_timeout", .{esc.dropped});
                self.osc_resync = .none;
                self.abandoned_control_string = .osc;
                self.decision_fence_decrpm_confirmed = false;
                self.deferByte(0x1b);
            },
            .none => {},
        }
        if (self.candidate_len > 0 and now_ms >= self.candidate_deadline_ms) {
            const candidate = self.candidate[0..self.candidate_len];
            if (self.isCertainOsc11Prefix(candidate)) {
                const trailing_esc = candidate[candidate.len - 1] == 0x1b;
                const dropped_len = if (trailing_esc) candidate.len - 1 else candidate.len;
                debug_trace.logf(
                    "theme",
                    "theme osc11 candidate dropped bytes={d} reason=osc11_idle_timeout",
                    .{dropped_len},
                );
                self.noteAbandonedControlString(candidate[0..dropped_len]);
                self.noteOsc11Dropped();
                self.decision_fence_decrpm_confirmed = false;
                self.resetCandidate();
                if (trailing_esc) self.deferByte(0x1b);
            } else if (self.candidate_holds_clipboard) {
                // The clipboard reader drops the rest when it comes.
                debug_trace.logf(
                    "theme",
                    "theme clipboard reply start dropped bytes={d} reason=idle_timeout",
                    .{self.candidate_len},
                );
                self.dropped_clipboard_start = clipboard_protocol.droppedStartKind(candidate);
                self.decision_fence_decrpm_confirmed = false;
                self.resetCandidate();
            } else {
                self.decision_fence_decrpm_confirmed = false;
                self.deferCandidate();
            }
        }
        const query_deadline: i64 = switch (self.probe) {
            .awaiting_drain_fence => |d| d.deadline_ms,
            .awaiting_report => |deadline_ms| deadline_ms,
            .awaiting_fence => |p| p.deadline_ms,
            .idle, .background_ready => return,
        };
        if (now_ms >= query_deadline) {
            debug_trace.logf("theme", "theme_query_timeout phase={s}", .{@tagName(self.probe)});
            switch (self.probe) {
                .awaiting_fence => |p| {
                    if (p.expects_osc11) self.last_check_end_ms = now_ms;
                    if (p.saw_paste_during_probe) self.noteDa1WriteUncertain();
                    if (!p.from_launch_probe and p.saw_unmatched_da1) {
                        if (p.background) |update| {
                            self.settleBackgroundSample(update);
                            return;
                        }
                    }
                },
                .awaiting_drain_fence => |d| {
                    if (d.saw_paste_during_probe) self.noteDa1WriteUncertain();
                    if (d.saw_unmatched_da1) {
                        self.probe = .background_ready;
                        return;
                    }
                },
                else => {},
            }
            self.settleNotificationFallback();
        }
    }

    pub fn failQuery(self: *Monitor, now_ms: i64) void {
        switch (self.probe) {
            .idle => return,
            .background_ready, .awaiting_drain_fence, .awaiting_report => {
                self.settleNotificationFallback();
            },
            .awaiting_fence => |p| {
                if (p.expects_osc11) self.last_check_end_ms = now_ms;
                if (p.had_held_scheme) {
                    self.pending.read_owed_after_hold = true;
                    self.pending.scheme_request = true;
                    self.mergePendingProbe(.pin_exit);
                    self.pending.scheme_request_was_held = false;
                }
                self.settleNotificationFallback();
            },
        }
    }

    /// The start of a clipboard reply that `poll` dropped since the last
    /// call, if any. The caller then calls
    /// `clipboard_protocol.Reader.dropReplyStart` before it reads more input.
    pub fn takeDroppedClipboardStart(self: *Monitor) ?clipboard_protocol.DroppedStart {
        const dropped = self.dropped_clipboard_start;
        self.dropped_clipboard_start = null;
        return dropped;
    }

    /// Returns any abandoned unterminated control-string candidate once no
    /// interrupting candidate or deferred bytes remain in flight in the monitor.
    pub fn takeAbandonedControlString(self: *Monitor) ?AbandonedControlString {
        if (self.hasPendingInput()) return null;
        const kind = self.abandoned_control_string;
        self.abandoned_control_string = null;
        return kind;
    }

    fn noteAbandonedControlString(self: *Monitor, candidate: []const u8) void {
        if (candidate.len < 2 or candidate[0] != 0x1b) return;
        switch (candidate[1]) {
            ']' => self.abandoned_control_string = .osc,
            'P', '_', '^', 'X' => self.abandoned_control_string = .st,
            else => {},
        }
    }

    /// If the monitor currently buffers a non-certain control-string introducer
    /// (`ESC ]`, `ESC ] 5`, `ESC _`, etc.) when a decision/auth surface becomes
    /// visible, transfers ownership out of the monitor so the decoder can enter
    /// orphan control-string discard immediately (`true` = OSC / allows BEL,
    /// `false` = ST-only). Leaves lone `ESC`, `ESC [`, OSC 11, and certain
    /// clipboard starts (`ESC ] 55...`) untouched.
    pub fn takeInFlightControlStringIntroducer(self: *Monitor) ?bool {
        if (!self.enabled or self.candidate_len < 2 or self.candidate[0] != 0x1b) return null;
        const candidate = self.candidate[0..self.candidate_len];
        if (self.isCertainOsc11Prefix(candidate)) return null;
        if (clipboard_replies and clipboard_protocol.replyStartIsCertain(candidate)) return null;
        const is_osc = switch (candidate[1]) {
            ']' => true,
            'P', '_', '^', 'X' => false,
            else => return null,
        };
        self.resetCandidate();
        self.decision_fence_decrpm_confirmed = false;
        return is_osc;
    }

    pub fn takeSettledUpdate(self: *Monitor) ?ThemeUpdate {
        const update = self.settled_update;
        self.settled_update = null;
        self.settled_hold_traced = false;
        return update;
    }

    /// Leaves a settled update for a later `takeSettledUpdate`, and traces
    /// the first time it waits.
    pub fn holdSettledUpdate(self: *Monitor, reason: []const u8) void {
        if (self.settled_update == null or self.settled_hold_traced) return;
        self.settled_hold_traced = true;
        debug_trace.logf("theme", "theme_update_held reason={s}", .{reason});
    }

    pub fn takeDeferredByte(self: *Monitor) ?u8 {
        std.debug.assert(!self.deferred_input_in_flight);
        if (self.deferred_start >= self.deferred_len) return null;
        const byte = self.deferred[self.deferred_start];
        self.deferred_start += 1;
        if (self.deferred_start == self.deferred_len) {
            self.deferred_start = 0;
            self.deferred_len = 0;
        }
        self.deferred_input_in_flight = true;
        return byte;
    }

    pub fn consumeDeferredInputDispatch(self: *Monitor) bool {
        const in_flight = self.deferred_input_in_flight;
        self.deferred_input_in_flight = false;
        return in_flight;
    }

    /// Takes a color-scheme report. One that is fx's own echo changes
    /// nothing (`tests/tla/theme/TerminalColors.tla` NoOwnEcho).
    fn queueRefresh(self: *Monitor, light: bool) void {
        if (self.reportIsOwnEcho()) {
            switch (self.probe) {
                .awaiting_fence => |*p| if (p.expects_scheme) {
                    p.saw_scheme_echo_drop = true;
                },
                else => {},
            }
            debug_trace.logf("theme", "theme_report_dropped reason=own_background", .{});
            return;
        }
        self.setSchemeReports(.supported);
        if (self.pinned) return;
        switch (self.probe) {
            .awaiting_fence => |*p| {
                if (p.solicited_scheme_pending) {
                    p.solicited_scheme_pending = false;
                    self.notification_light = light;
                    return;
                }
            },
            else => {},
        }
        if (self.settled_update) |update| {
            // The report says what the reply said, so the reply's update
            // stays: a report that waits can still be dropped as fx's echo
            // once fx holds its background, and the answer would be lost.
            if (update.light == light) return;
            debug_trace.logf("theme", "theme_update_dropped reason=newer_notification", .{});
            self.settled_update = null;
            self.settled_hold_traced = false;
        }
        self.notification_light = light;
        self.mergePendingProbe(.notification);
        // A guess that waited for a report takes it at once.
        if (self.probe == .awaiting_report) self.settleNotificationFallback();
    }

    fn fenceMatchesLedger(self: *const Monitor, target: ?u64) bool {
        if (self.da1_ledger_unknown) return false;
        if (target) |t| return self.da1_received >= t;
        return true;
    }

    fn settleBackgroundSample(self: *Monitor, update: ThemeUpdate) void {
        self.probe = .idle;
        // A newer notification of the opposite mode, or a reread queued while
        // this probe was out, wins over the reply.
        const is_explicit_reread = switch (self.pending.probe) {
            .give_back, .manual_refresh, .resume_probe => true,
            // `.pin_exit` is excluded so a same-mode report plus OSC 11 reply
            // still ends a held pin-exit read (`ThemeReads.tla` ReadDone).
            else => false,
        };
        if (self.pending.probe != .none and (is_explicit_reread or self.notification_light != update.light)) {
            debug_trace.logf("theme", "theme_sample_dropped reason={s}", .{
                if (!is_explicit_reread and self.notification_light != null) "newer_notification" else "reread_owed",
            });
            return;
        }
        self.pending.probe = .none;
        self.pending.read_owed_after_hold = false;
        self.notification_light = null;
        self.unanswered_light = null;
        self.settled_update = update;
        self.settled_hold_traced = false;
    }

    fn finishResponseFence(self: *Monitor, now_ms: i64) void {
        switch (self.probe) {
            .awaiting_drain_fence => |*d| {
                if (self.fenceMatchesLedger(d.da1_target) or self.da1_ledger_unknown) {
                    self.probe = .background_ready;
                } else {
                    d.saw_unmatched_da1 = true;
                }
            },
            .awaiting_fence => |*p_ptr| {
                const p = p_ptr.*;
                if (!self.fenceMatchesLedger(p.da1_target)) {
                    // Never mark capabilities `.unsupported` or close a bare-DA1
                    // probe while the ledger lags or is unknown, but preserve
                    // liveness for answered probes so a lost/uncertain DA1 cannot
                    // permanently halt `OSC 11` updates.
                    if (p.expects_osc11 and p.from_launch_probe and p.background_answered) {
                        self.last_check_end_ms = now_ms;
                        self.probe = .idle;
                        if (self.pending.probe == .none and !self.pending.read_owed_after_hold) {
                            self.unanswered_light = null;
                        }
                        return;
                    }
                    if (p.expects_osc11) {
                        if (p.background) |update| {
                            if (self.da1_ledger_unknown) {
                                self.last_check_end_ms = now_ms;
                                self.settleBackgroundSample(update);
                            } else {
                                p_ptr.saw_unmatched_da1 = true;
                            }
                        }
                    }
                    return;
                }
                if (p.expects_osc11) {
                    self.last_check_end_ms = now_ms;
                    if (p.expects_scheme and self.scheme_reports == .unknown and !p.saw_scheme_echo_drop and !self.reportIsOwnEcho()) {
                        self.setSchemeReports(.unsupported);
                    }
                    if (p.from_launch_probe) {
                        if (!p.background_answered and !p.saw_osc11_drop and self.osc11_support != .supported) {
                            self.setOsc11Support(.unsupported);
                        }
                        self.probe = .idle;
                        if (self.pending.probe == .none and !self.pending.read_owed_after_hold) {
                            self.unanswered_light = null;
                        }
                        return;
                    }
                    if (p.background) |update| {
                        self.settleBackgroundSample(update);
                        return;
                    }
                    if (!p.saw_osc11_drop and self.osc11_support != .unsupported) {
                        self.setOsc11Support(.unsupported);
                    }
                    self.settleNotificationFallback();
                    return;
                }
                self.probe = .idle;
                if (p.expects_scheme and self.scheme_reports == .unknown and !p.saw_scheme_echo_drop and !self.reportIsOwnEcho()) {
                    self.setSchemeReports(.unsupported);
                }
                if (!self.own_background and
                    (self.osc11_support != .unsupported or self.pending.probe.allowsWhenOsc11Unsupported()) and
                    (self.pending.probe != .none or self.pending.read_owed_after_hold))
                {
                    return;
                }
                self.settleNotificationFallback();
            },
            .idle, .background_ready, .awaiting_report => {},
        }
    }

    /// Ends the query and settles the waiting report or fallback guess
    /// (`tests/tla/theme/TerminalColors.tla` FxGiveUp, NoOwnEcho).
    fn settleNotificationFallback(self: *Monitor) void {
        const from_launch_probe = switch (self.probe) {
            .awaiting_fence => |p| p.from_launch_probe,
            else => false,
        };
        self.probe = .idle;
        const keep_pending_probe = self.pending.read_owed_after_hold or self.pending.probe.survivesFallbackSettle();
        if (!keep_pending_probe) {
            self.pending.probe = .none;
        } else if (self.pending.probe == .none) {
            self.pending.probe = .pin_exit;
        }
        const unanswered = self.unanswered_light;
        self.unanswered_light = null;
        const light = self.notification_light orelse {
            if (unanswered) |guess| {
                if (self.pending.scheme_request or self.pending.read_owed_after_hold) {
                    debug_trace.logf("theme", "theme_guess_held reason={s}", .{
                        if (self.pending.scheme_request) "scheme_request_held" else "read_held",
                    });
                    self.unanswered_light = guess;
                    return;
                }
                debug_trace.logf("theme", "theme_read_unanswered settled=environment light={s}", .{if (guess) "true" else "false"});
                self.settled_update = .{ .light = guess, .from_launch_probe = from_launch_probe };
                self.settled_hold_traced = false;
            }
            return;
        };
        self.notification_light = null;
        if (self.reportIsOwnEcho()) {
            debug_trace.logf("theme", "theme_report_dropped reason=own_background", .{});
            return;
        }
        self.settled_update = .{ .light = light, .from_launch_probe = from_launch_probe };
        self.settled_hold_traced = false;
    }

    /// While the terminal has fx's background, settles a waiting report
    /// without an OSC 11 query. A guess with no report waits until the report
    /// deadline for one.
    fn settleWithoutAsking(self: *Monitor, now_ms: i64) bool {
        if (!self.own_background) return false;
        self.pending.read_owed_after_hold = false;
        if (self.notification_light == null and self.unanswered_light != null) {
            self.pending.probe = .none;
            self.probe = .{ .awaiting_report = io_mod.addMillis(now_ms, report_timeout_ms) };
            return true;
        }
        self.pending.probe = .none;
        self.settleNotificationFallback();
        return true;
    }

    fn setSchemeReports(self: *Monitor, next: Capability) void {
        if (self.scheme_reports == next) return;
        const prev = self.scheme_reports;
        self.scheme_reports = next;
        if (next == .supported) {
            if (self.pending.probe == .fallback) self.pending.probe = .none;
        }
        debug_trace.logf("theme", "theme_capability_changed capability=scheme_reports from={s} to={s}", .{
            @tagName(prev),
            @tagName(next),
        });
    }

    fn setOsc11Support(self: *Monitor, next: Capability) void {
        if (self.osc11_support == next) return;
        const prev = self.osc11_support;
        self.osc11_support = next;
        if (next == .unsupported and self.pending.probe == .fallback) {
            self.pending.probe = .none;
        }
        debug_trace.logf("theme", "theme_capability_changed capability=osc11_support from={s} to={s}", .{
            @tagName(prev),
            @tagName(next),
        });
    }

    fn mergePendingProbe(self: *Monitor, next: PendingProbe) void {
        if (next.rank() > self.pending.probe.rank()) {
            self.pending.probe = next;
        }
    }

    fn wantsFallbackActive(self: *const Monitor) bool {
        return self.enabled and
            self.fallback_allowed and
            !self.pinned and
            !self.own_background and
            self.scheme_reports == .unsupported and
            self.osc11_support == .supported;
    }

    fn fallbackCooldownElapsed(self: *const Monitor, now_ms: i64) bool {
        return if (self.last_check_end_ms) |last| now_ms -| last >= fallback_cooldown_ms else true;
    }

    fn reportIsOwnEcho(self: *const Monitor) bool {
        return self.own_background and self.report_follows_background;
    }

    fn isAwaitingOsc11(self: *const Monitor) bool {
        return switch (self.probe) {
            .awaiting_fence => |p| p.expects_osc11 and !p.background_answered,
            else => false,
        };
    }

    fn isCertainOsc11Prefix(self: *const Monitor, bytes: []const u8) bool {
        if (std.mem.startsWith(u8, bytes, theme_protocol.osc11_certain_prefix)) return true;
        return self.isAwaitingOsc11() and std.mem.startsWith(u8, bytes, theme_protocol.osc11_in_flight_prefix);
    }

    fn noteOsc11Dropped(self: *Monitor) void {
        switch (self.probe) {
            .awaiting_fence => |*p| {
                if (p.expects_osc11) p.saw_osc11_drop = true;
            },
            else => {},
        }
    }

    fn handleFocusIn(self: *Monitor, now_ms: i64) void {
        self.focused = true;
        if (!self.wantsFallbackActive()) return;
        if (self.probe != .idle) return;
        if (!self.fallbackCooldownElapsed(now_ms)) return;
        debug_trace.logf("theme", "theme_fallback_triggered reason=focus_in", .{});
        self.mergePendingProbe(.fallback);
    }

    fn resetCandidate(self: *Monitor) void {
        self.candidate_len = 0;
        self.candidate_deadline_ms = 0;
        self.candidate_holds_clipboard = false;
    }

    /// A clipboard reply start that stops matching is a broken reply, not
    /// keys: its bytes are dropped, and `byte`, which broke it, is read on
    /// its own.
    fn dropBrokenClipboardStart(self: *Monitor, byte: u8, now_ms: i64) FeedResult {
        debug_trace.logf(
            "theme",
            "theme clipboard reply start dropped bytes={d} reason=broken_reply",
            .{self.candidate_len - 1},
        );
        self.noteAbandonedControlString(self.candidate[0 .. self.candidate_len - 1]);
        self.decision_fence_decrpm_confirmed = false;
        self.resetCandidate();
        return self.feed(byte, now_ms);
    }

    fn deferByte(self: *Monitor, byte: u8) void {
        std.debug.assert(self.deferred_start == self.deferred_len);
        self.deferred[0] = byte;
        self.deferred_start = 0;
        self.deferred_len = 1;
    }

    fn deferCandidate(self: *Monitor) void {
        if (self.candidate_len == 0) return;
        std.debug.assert(self.deferred_start == self.deferred_len);
        @memcpy(self.deferred[0..self.candidate_len], self.candidate[0..self.candidate_len]);
        self.deferred_start = 0;
        self.deferred_len = self.candidate_len;
        self.resetCandidate();
    }

    fn forwardCandidate(self: *Monitor) FeedResult {
        var forwarded = ForwardBytes{};
        @memcpy(forwarded.storage[0..self.candidate_len], self.candidate[0..self.candidate_len]);
        forwarded.len = self.candidate_len;
        self.resetCandidate();
        return .{ .forward = forwarded };
    }

    fn forwardCandidateWith(self: *Monitor, byte: u8) FeedResult {
        var forwarded = self.forwardCandidate().forward;
        forwarded.storage[forwarded.len] = byte;
        forwarded.len += 1;
        return .{ .forward = forwarded };
    }
};

const dark_response = "\x1b[?997;1n";
const light_response = "\x1b[?997;2n";
const focus_in_response = "\x1b[I";
const focus_out_response = "\x1b[O";
const response_fence = "\x1b[?1;2c";
const osc11_prefix = theme_protocol.osc11_rgb_prefix;

fn forwardByte(byte: u8) FeedResult {
    var forwarded = ForwardBytes{};
    forwarded.storage[0] = byte;
    forwarded.len = 1;
    return .{ .forward = forwarded };
}

fn beginBackgroundSampleForTest(monitor: *Monitor, now_ms: i64) !void {
    try std.testing.expectEqual(WireProbe.fence, monitor.plan(now_ms, .{}).probe);
    for (response_fence) |byte| _ = monitor.feed(byte, now_ms + 1);
    try std.testing.expectEqual(WireProbe.background, monitor.plan(now_ms + 2, .{}).probe);
}

test "theme monitor is due when a held reply start reaches its deadline" {
    var monitor = Monitor{};
    monitor.start();
    try std.testing.expect(!monitor.due(std.math.maxInt(i64)));
    _ = monitor.feed(0x1b, 0);
    try std.testing.expect(!monitor.due(response_idle_timeout_ms - 1));
    monitor.poll(response_idle_timeout_ms - 1);
    try std.testing.expectEqual(@as(usize, 1), monitor.candidate_len);
    try std.testing.expect(monitor.due(response_idle_timeout_ms));
    monitor.poll(response_idle_timeout_ms);
    try std.testing.expectEqual(@as(usize, 0), monitor.candidate_len);
}

test "theme monitor queues a fenced background sample for a theme notification" {
    var monitor = Monitor{};
    monitor.start();

    for (dark_response) |byte| {
        _ = monitor.feed(byte, 0);
    }

    try std.testing.expectEqual(WireProbe.fence, monitor.plan(0, .{}).probe);
    try std.testing.expectEqual(WireProbe.none, monitor.plan(0, .{}).probe);
    for (response_fence) |byte| _ = monitor.feed(byte, 1);
    try std.testing.expectEqual(WireProbe.background, monitor.plan(2, .{}).probe);
    try std.testing.expectEqual(WireProbe.none, monitor.plan(2, .{}).probe);
}

test "while the terminal has fx's background, a flip settles from the color-scheme report and asks nothing" {
    var monitor = Monitor{};
    monitor.start();
    monitor.noteOwnBackground(true);
    // A dark theme's background, and the terminal turns light.
    for (light_response) |byte| _ = monitor.feed(byte, 0);
    try std.testing.expectEqual(WireProbe.none, monitor.plan(0, .{}).probe);
    const update = monitor.takeSettledUpdate().?;
    try std.testing.expect(update.light);
    try std.testing.expect(update.rgb == null);
    // A rearm's answer settles the same way.
    for (dark_response) |byte| _ = monitor.feed(byte, 1);
    try std.testing.expectEqual(WireProbe.none, monitor.plan(1, .{}).probe);
    try std.testing.expect(!monitor.takeSettledUpdate().?.light);
}

test "inside tmux, a report while the pane shows fx's background is fx's own echo, so it is dropped and fx does not rearm" {
    var monitor = Monitor{};
    monitor.start();
    monitor.noteOwnBackground(true);
    monitor.report_follows_background = true;
    // tmux derives the report from the pane, which fx's dark color now fills.
    for (dark_response) |byte| _ = monitor.feed(byte, 0);
    try std.testing.expectEqual(WireProbe.none, monitor.plan(0, .{}).probe);
    try std.testing.expect(monitor.takeSettledUpdate() == null);
    try std.testing.expectEqual(WireProbe.none, monitor.plan(mode_rearm.interval_ms * 2, .{}).probe);
    try std.testing.expectEqual(Capability.unknown, monitor.scheme_reports);
}

test "when fx gives its background back it reads the terminal's own mode again" {
    var monitor = Monitor{};
    monitor.start();
    monitor.noteOwnBackground(true);
    try std.testing.expectEqual(WireProbe.none, monitor.plan(0, .{}).probe);
    monitor.noteOwnBackground(false);
    try std.testing.expectEqual(WireProbe.fence, monitor.plan(1, .{}).probe);
    for (response_fence) |byte| _ = monitor.feed(byte, 2);
    try std.testing.expectEqual(WireProbe.background, monitor.plan(3, .{}).probe);
    for ("\x1b]11;rgb:ffff/ffff/ffff\x1b\\") |byte| _ = monitor.feed(byte, 4);
    for (response_fence) |byte| _ = monitor.feed(byte, 5);
    try std.testing.expect(monitor.takeSettledUpdate().?.light);
    // Holding it again, or never having held it, asks nothing.
    monitor.noteOwnBackground(false);
    try std.testing.expectEqual(WireProbe.none, monitor.plan(6, .{}).probe);
}

test "a pin exit writes a combined probe, nothing before start, and only a scheme probe while fx holds its background" {
    // Before start the monitor reads no replies, so a query would type its
    // reply into the composer.
    var stopped = Monitor{};
    stopped.notePinExit(true, false);
    try std.testing.expectEqual(WireProbe.none, stopped.plan(0, .{}).probe);

    // While the terminal shows fx's background, a query would read fx's color,
    // so fx sends only the scheme probe with a fence and waits for a report or
    // the fence before settling the guess.
    var owned = Monitor{};
    owned.start();
    owned.noteOwnBackground(true);
    owned.notePinExit(null, false);
    const owned_action = owned.plan(0, .{});
    try std.testing.expectEqual(WireProbe.scheme, owned_action.probe);
    try std.testing.expect(owned_action.include_scheme_query);
    try std.testing.expectEqual(WireProbe.none, owned.plan(0, .{}).probe);
    owned.poll(background_response_timeout_ms);
    try std.testing.expect(owned.takeSettledUpdate() == null);
    owned.notePinExit(true, false);
    try std.testing.expectEqual(WireProbe.scheme, owned.plan(10 + background_response_timeout_ms, .{}).probe);
    owned.poll(10 + 2 * background_response_timeout_ms - 1);
    try std.testing.expect(owned.takeSettledUpdate() == null);
    owned.poll(10 + 2 * background_response_timeout_ms);
    try std.testing.expect(owned.takeSettledUpdate().?.light);
    // A report that comes before the fence settles on the fence immediately.
    owned.notePinExit(true, false);
    try std.testing.expectEqual(WireProbe.scheme, owned.plan(5_000, .{}).probe);
    for (dark_response ++ response_fence) |byte| _ = owned.feed(byte, 5_001);
    try std.testing.expect(!owned.takeSettledUpdate().?.light);

    var monitor = Monitor{};
    monitor.start();
    monitor.notePinExit(null, false);
    const action = monitor.plan(1, .{});
    try std.testing.expectEqual(WireProbe.scheme_and_background, action.probe);
    try std.testing.expect(action.include_scheme_query);
    try std.testing.expect(!action.sent_held_scheme);
    try std.testing.expectEqual(WireProbe.none, monitor.plan(1, .{}).probe);
    // fx's background, set after the query went out, leaves the reply the
    // terminal's own.
    monitor.noteOwnBackground(true);
    for ("\x1b]11;rgb:ffff/ffff/ffff\x1b\\" ++ response_fence) |byte| _ = monitor.feed(byte, 4);
    try std.testing.expect(monitor.takeSettledUpdate().?.light);

    // A terminal that never answers leaves no update at the deadline and keeps
    // both capabilities unknown.
    var silent = Monitor{};
    silent.start();
    silent.notePinExit(null, false);
    try std.testing.expectEqual(WireProbe.scheme_and_background, silent.plan(5, .{}).probe);
    silent.poll(5 + background_response_timeout_ms);
    try std.testing.expect(silent.takeSettledUpdate() == null);
    try std.testing.expectEqual(Capability.unknown, silent.scheme_reports);
    try std.testing.expectEqual(Capability.unknown, silent.osc11_support);

    // During a write hold, pin exit emits nothing until the hold clears.
    var paste = Monitor{};
    paste.start();
    paste.notePinExit(true, true);
    try std.testing.expectEqual(WireProbe.none, paste.plan(0, .{ .writes_held = true }).probe);
    const released = paste.plan(1, .{});
    try std.testing.expectEqual(WireProbe.scheme_and_background, released.probe);
    try std.testing.expect(released.sent_held_scheme);

    // A read already out queues the second pin exit and keeps its guess.
    var twice = Monitor{};
    twice.start();
    twice.notePinExit(null, false);
    try std.testing.expectEqual(WireProbe.scheme_and_background, twice.plan(0, .{}).probe);
    twice.notePinExit(false, false);
    try std.testing.expectEqual(WireProbe.none, twice.plan(1, .{}).probe);
    twice.poll(background_response_timeout_ms);
    // Guess waits until the queued second pin exit finishes.
    try std.testing.expect(twice.takeSettledUpdate() == null);
    try std.testing.expectEqual(WireProbe.scheme_and_background, twice.plan(background_response_timeout_ms + 1, .{}).probe);
    twice.poll(2 * background_response_timeout_ms + 1);
    try std.testing.expect(!twice.takeSettledUpdate().?.light);
}

test "a report of the reply's mode keeps the reply, in either order, when fx then sets its background in tmux" {
    const light_reply = "\x1b]11;rgb:ffff/ffff/ffff\x1b\\";
    const light_report = "\x1b[?997;2n";
    for ([_]bool{ true, false }) |reply_first| {
        errdefer std.debug.print("reply first {}\n", .{reply_first});
        var monitor = Monitor{};
        monitor.start();
        monitor.report_follows_background = true;
        monitor.notePinExit(null, false);
        try std.testing.expectEqual(WireProbe.scheme_and_background, monitor.plan(0, .{}).probe);
        if (reply_first) {
            for (light_reply ++ response_fence ++ light_report) |byte| _ = monitor.feed(byte, 1);
        } else {
            for (light_report ++ light_reply ++ response_fence) |byte| _ = monitor.feed(byte, 1);
        }
        try std.testing.expectEqual(WireProbe.none, monitor.plan(2, .{}).probe);
        monitor.noteOwnBackground(true);
        try std.testing.expectEqual(WireProbe.none, monitor.plan(2, .{}).probe);
        monitor.poll(2 + background_response_timeout_ms);
        const update = monitor.takeSettledUpdate() orelse return error.TestUnexpectedResult;
        try std.testing.expect(update.light);
        try std.testing.expect(update.rgb != null);
    }

    // A report of the other mode is newer than the reply and still wins.
    var flip = Monitor{};
    flip.start();
    flip.notePinExit(null, false);
    try std.testing.expectEqual(WireProbe.scheme_and_background, flip.plan(0, .{}).probe);
    for (light_reply ++ response_fence ++ dark_response) |byte| _ = flip.feed(byte, 1);
    flip.noteOwnBackground(true);
    try std.testing.expectEqual(WireProbe.none, flip.plan(2, .{}).probe);
    try std.testing.expect(!flip.takeSettledUpdate().?.light);
}

test "a report of the reply's mode that comes before the reply leaves one query and an idle monitor" {
    var monitor = Monitor{};
    monitor.start();
    monitor.notePinExit(null, false);
    try std.testing.expectEqual(WireProbe.scheme_and_background, monitor.plan(0, .{}).probe);
    for ("\x1b[?997;2n" ++ "\x1b]11;rgb:ffff/ffff/ffff\x1b\\" ++ response_fence) |byte| _ = monitor.feed(byte, 1);
    const update = monitor.takeSettledUpdate().?;
    try std.testing.expect(update.light);
    try std.testing.expect(update.rgb != null);
    try std.testing.expectEqual(WireProbe.none, monitor.plan(2, .{}).probe);
    try std.testing.expect(monitor.probe == .idle);
    try std.testing.expectEqual(PendingProbe.none, monitor.pending.probe);
}

test "a reply that a report of its mode came before also ends the read a paste left to the loop" {
    var monitor = Monitor{};
    monitor.start();
    monitor.notePinExit(null, false);
    try std.testing.expectEqual(WireProbe.scheme_and_background, monitor.plan(0, .{}).probe);
    monitor.notePinExit(null, true);
    try std.testing.expectEqual(WireProbe.none, monitor.plan(1, .{ .writes_held = true }).probe);
    // Solicited report clears solicited_scheme_pending; reply matches its mode and settles.
    for (light_response ++ "\x1b]11;rgb:ffff/ffff/ffff\x1b\\" ++ response_fence) |byte| _ = monitor.feed(byte, 2);
    const update = monitor.takeSettledUpdate().?;
    try std.testing.expect(update.light);
    try std.testing.expect(update.rgb != null);
    try std.testing.expect(monitor.probe == .idle);
    try std.testing.expectEqual(PendingProbe.none, monitor.pending.probe);
    try std.testing.expect(!monitor.pending.read_owed_after_hold);
}

test "a report of the other mode that comes while a read waits wins over the read's reply" {
    var monitor = Monitor{};
    monitor.start();
    for (dark_response) |byte| _ = monitor.feed(byte, 0);
    try beginBackgroundSampleForTest(&monitor, 0);
    for (light_response) |byte| _ = monitor.feed(byte, 3);
    for ("\x1b]11;rgb:0000/0000/0000\x1b\\" ++ response_fence) |byte| _ = monitor.feed(byte, 4);
    try std.testing.expect(monitor.takeSettledUpdate() == null);
    try beginBackgroundSampleForTest(&monitor, 5);
    for ("\x1b]11;rgb:ffff/ffff/ffff\x1b\\" ++ response_fence) |byte| _ = monitor.feed(byte, 8);
    try std.testing.expect(monitor.takeSettledUpdate().?.light);
}

test "a read that starts while a fence is out waits for it, so a reply from before the fence never settles" {
    var monitor = Monitor{};
    monitor.start();
    for (dark_response) |byte| _ = monitor.feed(byte, 0);
    try std.testing.expectEqual(WireProbe.fence, monitor.plan(0, .{}).probe);
    monitor.notePinExit(null, false);
    try std.testing.expectEqual(WireProbe.none, monitor.plan(1, .{}).probe);
    for ("\x1b]11;rgb:ffff/ffff/ffff\x1b\\" ++ response_fence) |byte| _ = monitor.feed(byte, 2);
    try std.testing.expect(monitor.takeSettledUpdate() == null);
    try std.testing.expectEqual(WireProbe.scheme_and_background, monitor.plan(3, .{}).probe);
    for ("\x1b]11;rgb:0000/0000/0000\x1b\\" ++ response_fence) |byte| _ = monitor.feed(byte, 4);
    try std.testing.expect(!monitor.takeSettledUpdate().?.light);
}

test "a read's deadline during a paste keeps a switch's guess until the scheme request it held goes out" {
    // From the theme reads model (`tests/tla/theme/ThemeReads.tla`
    // GuessLast): a read was out to a terminal that answers no OSC 11, a
    // switch during a paste held its scheme request, and the read's deadline
    // in the paste must not settle COLORFGBG's guess before the report answers.
    var monitor = Monitor{};
    monitor.start();
    monitor.notePinExit(null, false);
    try std.testing.expectEqual(WireProbe.scheme_and_background, monitor.plan(0, .{}).probe);
    monitor.notePinExit(true, true);
    try std.testing.expectEqual(WireProbe.none, monitor.plan(1, .{ .writes_held = true }).probe);
    monitor.poll(background_response_timeout_ms);
    try std.testing.expect(monitor.takeSettledUpdate() == null);
    // The paste ends: the loop sends the held combined probe.
    const action = monitor.plan(background_response_timeout_ms + 1, .{});
    try std.testing.expectEqual(WireProbe.scheme_and_background, action.probe);
    try std.testing.expect(action.sent_held_scheme);
    for (dark_response ++ response_fence) |byte| _ = monitor.feed(byte, background_response_timeout_ms + 2);
    // Bare DA1 closes immediately and settles the color-scheme report.
    try std.testing.expect(!monitor.takeSettledUpdate().?.light);
    try std.testing.expectEqual(Capability.unsupported, monitor.osc11_support);
}

test "a read's deadline during a paste leaves a held switch's read to the loop, also with no guess" {
    var monitor = Monitor{};
    monitor.start();
    monitor.notePinExit(null, false);
    try std.testing.expectEqual(WireProbe.scheme_and_background, monitor.plan(0, .{}).probe);
    monitor.notePinExit(null, true);
    monitor.poll(background_response_timeout_ms);
    try std.testing.expect(monitor.takeSettledUpdate() == null);
    const action = monitor.plan(background_response_timeout_ms + 1, .{});
    try std.testing.expectEqual(WireProbe.scheme_and_background, action.probe);
    try std.testing.expect(action.sent_held_scheme);
    for ("\x1b]11;rgb:ffff/ffff/ffff\x1b\\" ++ response_fence) |byte| _ = monitor.feed(byte, background_response_timeout_ms + 2);
    try std.testing.expect(monitor.takeSettledUpdate().?.light);
}

test "a read's deadline after a held switch still leaves that switch's read to the loop" {
    var monitor = Monitor{};
    monitor.start();
    monitor.notePinExit(null, false);
    try std.testing.expectEqual(WireProbe.scheme_and_background, monitor.plan(0, .{}).probe);
    monitor.notePinExit(null, true);
    try std.testing.expectEqual(WireProbe.none, monitor.plan(2, .{}).probe);
    monitor.poll(background_response_timeout_ms);
    try std.testing.expectEqual(WireProbe.scheme_and_background, monitor.plan(background_response_timeout_ms + 1, .{}).probe);
}

test "a read's deadline after a held switch keeps the switch's guess until that read ends" {
    for ([_]bool{ true, false }) |terminal_answers| {
        errdefer std.debug.print("terminal answers: {}\n", .{terminal_answers});
        var monitor = Monitor{};
        monitor.start();
        monitor.notePinExit(null, false);
        try std.testing.expectEqual(WireProbe.scheme_and_background, monitor.plan(0, .{}).probe);
        monitor.notePinExit(false, true);
        try std.testing.expectEqual(WireProbe.none, monitor.plan(2, .{}).probe);
        monitor.poll(background_response_timeout_ms);
        try std.testing.expectEqual(@as(?ThemeUpdate, null), monitor.takeSettledUpdate());
        const read_ms = background_response_timeout_ms + 1;
        try std.testing.expectEqual(WireProbe.scheme_and_background, monitor.plan(read_ms, .{}).probe);
        try std.testing.expectEqual(@as(?ThemeUpdate, null), monitor.takeSettledUpdate());
        if (terminal_answers) {
            for ("\x1b]11;rgb:ffff/ffff/ffff\x1b\\" ++ response_fence) |byte| _ = monitor.feed(byte, read_ms);
            try std.testing.expect(monitor.takeSettledUpdate().?.light);
        } else {
            monitor.poll(read_ms + background_response_timeout_ms);
            try std.testing.expect(!monitor.takeSettledUpdate().?.light);
        }
    }
}

test "a monitor that is not started asks nothing when fx gives its background back" {
    var stopped = Monitor{};
    stopped.noteOwnBackground(true);
    stopped.noteOwnBackground(false);
    try std.testing.expectEqual(WireProbe.none, stopped.plan(0, .{}).probe);
}

test "a terminal that answers a held read late is still read" {
    const late_ms: i64 = 800;
    var monitor = Monitor{};
    monitor.start();
    monitor.notePinExit(false, true);
    const action = monitor.plan(1, .{});
    try std.testing.expectEqual(WireProbe.scheme_and_background, action.probe);
    try std.testing.expect(action.sent_held_scheme);
    monitor.poll(1 + late_ms);
    try std.testing.expectEqual(@as(?ThemeUpdate, null), monitor.takeSettledUpdate());
    for ("\x1b]11;rgb:ffff/ffff/ffff\x1b\\" ++ response_fence) |byte| _ = monitor.feed(byte, 2 + late_ms);
    try std.testing.expect(monitor.takeSettledUpdate().?.light);
}

test "a guess that waits for a report reads the terminal once fx gives its background back" {
    var monitor = Monitor{};
    monitor.start();
    monitor.noteOwnBackground(true);
    monitor.notePinExit(true, false);
    try std.testing.expectEqual(WireProbe.scheme, monitor.plan(0, .{}).probe);
    monitor.noteOwnBackground(false);
    // DA1 ends the scheme probe; because a give-back read is queued, the guess
    // stays held until the 2-step background read completes.
    for (response_fence) |byte| _ = monitor.feed(byte, 1);
    try std.testing.expect(monitor.takeSettledUpdate() == null);
    try std.testing.expectEqual(WireProbe.fence, monitor.plan(2, .{}).probe);
    for (response_fence) |byte| _ = monitor.feed(byte, 3);
    try std.testing.expectEqual(WireProbe.background, monitor.plan(4, .{}).probe);
    for ("\x1b]11;rgb:0000/0000/0000\x1b\\" ++ response_fence) |byte| _ = monitor.feed(byte, 5);
    try std.testing.expect(!monitor.takeSettledUpdate().?.light);
    monitor.poll(4 + background_response_timeout_ms);
    try std.testing.expect(monitor.takeSettledUpdate() == null);

    // A terminal that answers nothing settles the guess at the deadline.
    var silent = Monitor{};
    silent.start();
    silent.noteOwnBackground(true);
    silent.notePinExit(true, false);
    try std.testing.expectEqual(WireProbe.scheme, silent.plan(0, .{}).probe);
    silent.noteOwnBackground(false);
    for (response_fence) |byte| _ = silent.feed(byte, 1);
    try std.testing.expectEqual(WireProbe.fence, silent.plan(2, .{}).probe);
    silent.poll(background_response_timeout_ms);
    try std.testing.expect(silent.takeSettledUpdate() == null);
    silent.poll(2 + background_response_timeout_ms);
    try std.testing.expect(silent.takeSettledUpdate().?.light);
}

test "frames keep the terminal's background until a held read's query is out, then owe one frame" {
    var monitor = Monitor{};
    try std.testing.expect(!monitor.keepsTerminalBackground());
    monitor.start();
    try std.testing.expect(!monitor.keepsTerminalBackground());

    monitor.notePinExit(true, true);
    try std.testing.expect(monitor.keepsTerminalBackground());
    monitor.noteBackgroundKept();
    try std.testing.expect(!monitor.takeBackgroundRelease());
    // While held, `plan` emits nothing and the background stays kept.
    try std.testing.expectEqual(WireProbe.none, monitor.plan(0, .{ .writes_held = true }).probe);
    try std.testing.expect(monitor.keepsTerminalBackground());
    // Once released, the combined probe goes out in one step and clears the hold.
    const action = monitor.plan(1, .{});
    try std.testing.expectEqual(WireProbe.scheme_and_background, action.probe);
    try std.testing.expect(action.sent_held_scheme);
    try std.testing.expect(!monitor.keepsTerminalBackground());
    try std.testing.expect(monitor.takeBackgroundRelease());
    try std.testing.expect(!monitor.takeBackgroundRelease());
    for ("\x1b]11;rgb:ffff/ffff/ffff\x1b\\" ++ response_fence) |byte| _ = monitor.feed(byte, 4);
    try std.testing.expect(monitor.takeSettledUpdate().?.light);
    try std.testing.expect(!monitor.keepsTerminalBackground());

    // While the terminal shows fx's background, a read asks nothing, so no
    // frame keeps the terminal's.
    monitor.noteOwnBackground(true);
    monitor.notePinExit(true, true);
    try std.testing.expect(!monitor.keepsTerminalBackground());
    // While pinned, `keepsTerminalBackground` is also false.
    monitor.noteOwnBackground(false);
    try std.testing.expect(monitor.keepsTerminalBackground());
    monitor.notePinned(true);
    try std.testing.expect(!monitor.keepsTerminalBackground());
}

test "a read owed again while a query is out keeps the terminal's background until the loop asks again" {
    const frame = struct {
        fn run(monitor: *Monitor) void {
            if (monitor.keepsTerminalBackground()) monitor.noteBackgroundKept() else monitor.noteOwnBackground(true);
        }
    }.run;
    const own_light_reply = "\x1b]11;rgb:ffff/ffff/ffff\x1b\\";
    for ([_]enum { give_back, held_switch }{ .give_back, .held_switch }) |mark| {
        errdefer std.debug.print("mark {t}\n", .{mark});
        var monitor = Monitor{};
        monitor.start();
        monitor.notePinExit(null, false);
        try std.testing.expectEqual(WireProbe.scheme_and_background, monitor.plan(0, .{}).probe);
        switch (mark) {
            .give_back => {
                frame(&monitor);
                try std.testing.expect(monitor.own_background);
                monitor.noteOwnBackground(false);
            },
            .held_switch => monitor.notePinExit(null, true),
        }
        try std.testing.expect(monitor.keepsTerminalBackground());
        frame(&monitor);
        try std.testing.expect(!monitor.own_background);

        for (own_light_reply ++ response_fence) |byte| _ = monitor.feed(byte, 2);
        try std.testing.expect(monitor.takeSettledUpdate() == null);
        try std.testing.expect(monitor.keepsTerminalBackground());
        try std.testing.expect(!monitor.takeBackgroundRelease());
        switch (mark) {
            .give_back => {
                try std.testing.expectEqual(WireProbe.fence, monitor.plan(3, .{}).probe);
                for (response_fence) |byte| _ = monitor.feed(byte, 4);
                try std.testing.expectEqual(WireProbe.background, monitor.plan(5, .{}).probe);
            },
            .held_switch => {
                try std.testing.expectEqual(WireProbe.scheme_and_background, monitor.plan(3, .{}).probe);
            },
        }
        try std.testing.expect(!monitor.keepsTerminalBackground());
        try std.testing.expect(monitor.takeBackgroundRelease());
        for (own_light_reply ++ response_fence) |byte| _ = monitor.feed(byte, 6);
        try std.testing.expect(monitor.takeSettledUpdate().?.light);
    }
}

test "a background read settles its guess only when the terminal answers neither its query nor with a report" {
    const dark_reply = "\x1b]11;rgb:0000/0000/0000\x1b\\";
    const Case = struct { name: []const u8, replies: []const u8, report: ?[]const u8, light: ?bool, immediate: bool };
    for ([_]Case{
        .{ .name = "reply", .replies = dark_reply ++ response_fence, .report = null, .light = false, .immediate = true },
        .{ .name = "report", .replies = response_fence, .report = dark_response, .light = false, .immediate = true },
        // Bare DA1 closes immediately and settles the guess without waiting for timeout.
        .{ .name = "fence only", .replies = response_fence, .report = null, .light = true, .immediate = true },
    }) |case| {
        errdefer std.debug.print("case {s}\n", .{case.name});
        var monitor = Monitor{};
        monitor.start();
        monitor.notePinExit(true, false);
        try std.testing.expectEqual(WireProbe.scheme_and_background, monitor.plan(0, .{}).probe);
        if (case.report) |report| {
            for (report) |byte| _ = monitor.feed(byte, 1);
        }
        for (case.replies) |byte| _ = monitor.feed(byte, 3);
        if (case.immediate) {
            const settled = monitor.takeSettledUpdate();
            try std.testing.expectEqual(case.light, if (settled) |update| update.light else null);
        }
        monitor.poll(10 * background_response_timeout_ms);
        try std.testing.expect(monitor.takeSettledUpdate() == null);
    }

    // No answer at all, not even the fence: the guess at the deadline.
    var silent = Monitor{};
    silent.start();
    silent.notePinExit(false, false);
    try std.testing.expectEqual(WireProbe.scheme_and_background, silent.plan(0, .{}).probe);
    silent.poll(background_response_timeout_ms - 1);
    try std.testing.expect(silent.takeSettledUpdate() == null);
    silent.poll(background_response_timeout_ms);
    try std.testing.expect(!silent.takeSettledUpdate().?.light);
}

test "a fence answered after fx set its own background sends no OSC 11 query" {
    var monitor = Monitor{};
    monitor.start();
    for (light_response) |byte| _ = monitor.feed(byte, 0);
    try std.testing.expectEqual(WireProbe.fence, monitor.plan(0, .{}).probe);
    monitor.noteOwnBackground(true);
    for (response_fence) |byte| _ = monitor.feed(byte, 1);
    try std.testing.expectEqual(WireProbe.none, monitor.plan(2, .{}).probe);
    try std.testing.expect(monitor.takeSettledUpdate().?.light);
}

test "the reply to an OSC 11 query sent before fx set its own background is the terminal's" {
    var monitor = Monitor{};
    monitor.start();
    for (light_response) |byte| _ = monitor.feed(byte, 0);
    try beginBackgroundSampleForTest(&monitor, 0);
    // fx sets its own after the query went out; the terminal answered in order.
    monitor.noteOwnBackground(true);
    for ("\x1b]11;rgb:ffff/ffff/ffff\x1b\\") |byte| _ = monitor.feed(byte, 3);
    for (response_fence) |byte| _ = monitor.feed(byte, 4);
    const update = monitor.takeSettledUpdate().?;
    try std.testing.expect(update.light);
    try std.testing.expectEqual(@as(u8, 0xff), update.rgb.?.r);
}

/// fx asks for the terminal's background, then sets its own dark one, and
/// tmux reports the mode its pane now derives from that color while the query
/// waits.
fn feedTmuxEchoDuringQueryForTest(monitor: *Monitor) !void {
    monitor.report_follows_background = true;
    for (light_response) |byte| _ = monitor.feed(byte, 0);
    try beginBackgroundSampleForTest(monitor, 0);
    monitor.noteOwnBackground(true);
    for (dark_response) |byte| _ = monitor.feed(byte, 3);
}

test "inside tmux, fx's own echo during a query from before its background leaves the terminal's reply to settle" {
    var monitor = Monitor{};
    monitor.start();
    try feedTmuxEchoDuringQueryForTest(&monitor);
    for ("\x1b]11;rgb:ffff/ffff/ffff\x1b\\") |byte| _ = monitor.feed(byte, 4);
    for (response_fence) |byte| _ = monitor.feed(byte, 5);
    const update = monitor.takeSettledUpdate() orelse return error.TestExpectedTerminalReply;
    try std.testing.expect(update.light);
    try std.testing.expectEqual(@as(u8, 0xff), update.rgb.?.r);
    try std.testing.expectEqual(WireProbe.none, monitor.plan(6, .{}).probe);
}

test "inside tmux, a query from before fx's background that times out settles no mode from fx's own echo" {
    var monitor = Monitor{};
    monitor.start();
    try feedTmuxEchoDuringQueryForTest(&monitor);
    monitor.poll(background_response_timeout_ms + 2);
    try std.testing.expect(monitor.takeSettledUpdate() == null);
    try std.testing.expectEqual(WireProbe.none, monitor.plan(background_response_timeout_ms + 3, .{}).probe);
}

test "inside tmux, fx's own echo leaves an update that waits for the screen" {
    var monitor = Monitor{};
    monitor.start();
    monitor.report_follows_background = true;
    for (light_response) |byte| _ = monitor.feed(byte, 0);
    try beginBackgroundSampleForTest(&monitor, 0);
    for ("\x1b]11;rgb:ffff/ffff/ffff\x1b\\") |byte| _ = monitor.feed(byte, 3);
    for (response_fence) |byte| _ = monitor.feed(byte, 4);
    monitor.holdSettledUpdate("session_picker_open");
    monitor.noteOwnBackground(true);
    for (dark_response) |byte| _ = monitor.feed(byte, 5);
    const update = monitor.takeSettledUpdate() orelse return error.TestExpectedHeldUpdate;
    try std.testing.expect(update.light);
}

test "theme monitor settles a strict OSC 11 response" {
    var monitor = Monitor{};
    monitor.start();
    for (light_response) |byte| _ = monitor.feed(byte, 0);
    try beginBackgroundSampleForTest(&monitor, 0);

    for ("\x1b]11;rgb:ffff/ffff/ffff\x1b\\") |byte| _ = monitor.feed(byte, 3);
    for (response_fence) |byte| _ = monitor.feed(byte, 4);

    const update = monitor.takeSettledUpdate().?;
    try std.testing.expect(update.light);
    try std.testing.expectEqual(@as(u8, 0xff), update.rgb.?.r);
}

test "theme monitor trusts terminal background over OS preference" {
    var monitor = Monitor{};
    monitor.start();
    for (light_response) |byte| _ = monitor.feed(byte, 0);
    try beginBackgroundSampleForTest(&monitor, 0);

    for ("\x1b]11;rgb:1c1c/1c1c/1c1c\x1b\\") |byte| _ = monitor.feed(byte, 3);
    for (response_fence) |byte| _ = monitor.feed(byte, 4);

    const update = monitor.takeSettledUpdate().?;
    try std.testing.expect(!update.light);
    try std.testing.expectEqual(@as(u8, 0x1c), update.rgb.?.r);
}

test "theme monitor uses the last background before the response fence" {
    var monitor = Monitor{};
    monitor.start();
    for (light_response) |byte| _ = monitor.feed(byte, 0);
    try beginBackgroundSampleForTest(&monitor, 0);

    for ("\x1b]11;rgb:1c1c/1c1c/1c1c\x1b\\") |byte| _ = monitor.feed(byte, 3);
    for ("\x1b]11;rgb:ffff/ffff/ffff\x1b\\") |byte| _ = monitor.feed(byte, 4);
    for (response_fence) |byte| _ = monitor.feed(byte, 5);

    const update = monitor.takeSettledUpdate().?;
    try std.testing.expect(update.light);
    try std.testing.expectEqual(@as(u8, 0xff), update.rgb.?.r);
}

test "theme monitor drains stale backgrounds before sampling and closes on bare DA1" {
    var monitor = Monitor{};
    monitor.start();
    for (light_response) |byte| _ = monitor.feed(byte, 0);
    try std.testing.expectEqual(WireProbe.fence, monitor.plan(0, .{}).probe);

    for ("\x1b]11;rgb:1c1c/1c1c/1c1c\x1b\\") |byte| _ = monitor.feed(byte, 1);
    for (response_fence) |byte| _ = monitor.feed(byte, 2);
    try std.testing.expect(monitor.takeSettledUpdate() == null);

    try std.testing.expectEqual(WireProbe.background, monitor.plan(3, .{}).probe);
    for ("\x1b]11;rgb:ffff/ffff/ffff\x1b\\") |byte| _ = monitor.feed(byte, 4);
    for (response_fence) |byte| _ = monitor.feed(byte, 5);

    const update = monitor.takeSettledUpdate().?;
    try std.testing.expect(update.light);
    try std.testing.expectEqual(@as(u8, 0xff), update.rgb.?.r);

    // A bare DA1 after a background probe closes immediately and marks OSC 11 unsupported.
    var no_osc11 = Monitor{};
    no_osc11.start();
    for (light_response) |byte| _ = no_osc11.feed(byte, 0);
    try beginBackgroundSampleForTest(&no_osc11, 0);
    for (response_fence) |byte| _ = no_osc11.feed(byte, 3);
    try std.testing.expect(no_osc11.probe == .idle);
    try std.testing.expectEqual(Capability.unsupported, no_osc11.osc11_support);
    const fallback = no_osc11.takeSettledUpdate().?;
    try std.testing.expect(fallback.light);
    try std.testing.expect(fallback.rgb == null);
}

test "theme monitor settles the notification after a background query timeout" {
    var monitor = Monitor{};
    monitor.start();
    for (light_response) |byte| _ = monitor.feed(byte, 0);
    try beginBackgroundSampleForTest(&monitor, 0);

    const timed_out_ms = background_response_timeout_ms + 2;
    monitor.poll(timed_out_ms);
    const fallback = monitor.takeSettledUpdate().?;
    try std.testing.expect(fallback.light);
    try std.testing.expect(fallback.rgb == null);

    for ("\x1b]11;rgb:ffff/ffff/ffff\x1b\\") |byte| {
        try std.testing.expect(switch (monitor.feed(byte, background_response_timeout_ms + 1)) {
            .pending, .consumed => true,
            .forward, .clipboard_packet, .clipboard_mode, .image_support => false,
        });
    }
    try std.testing.expect(monitor.takeSettledUpdate() == null);
    try std.testing.expectEqual(WireProbe.none, monitor.plan(timed_out_ms, .{}).probe);
    try std.testing.expectEqual(WireProbe.none, monitor.plan(timed_out_ms + 10_000, .{}).probe);
}

test "theme monitor settles the notification after a query write failure" {
    var monitor = Monitor{};
    monitor.start();
    for (light_response) |byte| _ = monitor.feed(byte, 0);
    try std.testing.expectEqual(WireProbe.fence, monitor.plan(0, .{}).probe);

    monitor.failQuery(1);
    const fallback = monitor.takeSettledUpdate().?;
    try std.testing.expect(fallback.light);
    try std.testing.expect(fallback.rgb == null);
    try std.testing.expectEqual(WireProbe.none, monitor.plan(10_000, .{}).probe);
}

test "theme monitor consumes OSC 11 long after query timeout without forwarding" {
    var monitor = Monitor{};
    monitor.start();
    for (dark_response) |byte| _ = monitor.feed(byte, 0);
    try beginBackgroundSampleForTest(&monitor, 0);

    monitor.poll(background_response_timeout_ms + 2);
    try std.testing.expect(!monitor.takeSettledUpdate().?.light);

    // Far past any former late-ownership window; still must not forward.
    const late_ms = background_response_timeout_ms * 5;
    for ("\x1b]11;rgb:0000/0000/0000\x07") |byte| {
        try std.testing.expect(switch (monitor.feed(byte, late_ms)) {
            .pending, .consumed => true,
            .forward, .clipboard_packet, .clipboard_mode, .image_support => false,
        });
    }
    try std.testing.expect(monitor.takeSettledUpdate() == null);
}

test "theme monitor forwards a timed out partial candidate exactly once" {
    var monitor = Monitor{};
    monitor.start();
    for ("\x1b[") |byte| _ = monitor.feed(byte, 0);
    try std.testing.expect(monitor.hasPendingInput());

    monitor.poll(response_idle_timeout_ms);
    var forwarded: [2]u8 = undefined;
    for (&forwarded) |*byte| {
        byte.* = monitor.takeDeferredByte().?;
        try std.testing.expect(monitor.hasPendingInput());
        try std.testing.expect(monitor.consumeDeferredInputDispatch());
    }
    try std.testing.expectEqualStrings("\x1b[", &forwarded);
    try std.testing.expect(monitor.takeDeferredByte() == null);
    try std.testing.expect(!monitor.hasPendingInput());
}

test "theme monitor separates user escape from an adjacent terminal response" {
    var monitor = Monitor{};
    monitor.start();
    for (dark_response) |byte| _ = monitor.feed(byte, 0);
    try std.testing.expectEqual(WireProbe.fence, monitor.plan(0, .{}).probe);

    try std.testing.expect(monitor.feed(0x1b, 1) == .pending);
    const forwarded = monitor.feed(response_fence[0], 1).forward;
    try std.testing.expectEqualStrings("\x1b", forwarded.slice());
    for (response_fence[1..]) |byte| _ = monitor.feed(byte, 1);

    try std.testing.expectEqual(WireProbe.background, monitor.plan(2, .{}).probe);
}

test "theme monitor forwards malformed primary device attributes" {
    var monitor = Monitor{};
    monitor.start();

    var forwarded: [5]u8 = undefined;
    var forwarded_len: usize = 0;
    for ("\x1b[?;c") |byte| switch (monitor.feed(byte, 0)) {
        .forward => |bytes| {
            @memcpy(forwarded[forwarded_len..][0..bytes.len], bytes.slice());
            forwarded_len += bytes.len;
        },
        .pending => {},
        .consumed, .clipboard_packet, .clipboard_mode, .image_support => return error.TestExpectedForward,
    };

    try std.testing.expectEqualStrings("\x1b[?;c", forwarded[0..forwarded_len]);
}

test "theme monitor discards incomplete OSC 11 on idle timeout with one trace" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const trace_path = try std.Io.Dir.path.join(alloc, &.{ root, "theme-osc11-idle.log" });
    defer alloc.free(trace_path);

    debug_trace.resetForTest();
    defer debug_trace.resetForTest();
    try debug_trace.configureForTestWithScopes(alloc, trace_path, "theme");

    var monitor = Monitor{};
    monitor.start();
    const incomplete = "\x1b]11;rgb:ffff";
    for (incomplete) |byte| _ = monitor.feed(byte, 0);

    monitor.poll(response_idle_timeout_ms);
    try std.testing.expect(monitor.takeDeferredByte() == null);
    try std.testing.expectEqual(@as(u8, 0), monitor.candidate_len);

    debug_trace.shutdown();
    const trace = try readTraceFileForTest(alloc, trace_path);
    defer alloc.free(trace);
    const needle = try alloc.print(
        "theme osc11 candidate dropped bytes={d} reason=osc11_idle_timeout",
        .{incomplete.len},
    );
    defer alloc.free(needle);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, trace, needle));
    try std.testing.expect(std.mem.find(u8, trace, "ffff") == null);
}

test "theme monitor idle discard does not swallow CSI partials" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const trace_path = try std.Io.Dir.path.join(alloc, &.{ root, "theme-csi-idle.log" });
    defer alloc.free(trace_path);

    debug_trace.resetForTest();
    defer debug_trace.resetForTest();
    try debug_trace.configureForTestWithScopes(alloc, trace_path, "theme");

    var monitor = Monitor{};
    monitor.start();
    for ("\x1b[") |byte| _ = monitor.feed(byte, 0);
    monitor.poll(response_idle_timeout_ms);

    try std.testing.expect(monitor.takeDeferredByte() != null);
    _ = monitor.consumeDeferredInputDispatch();
    try std.testing.expect(monitor.takeDeferredByte() != null);
    _ = monitor.consumeDeferredInputDispatch();

    debug_trace.shutdown();
    const trace = try readTraceFileForTest(alloc, trace_path);
    defer alloc.free(trace);
    try std.testing.expect(std.mem.find(u8, trace, "osc11_idle_timeout") == null);
}

fn readTraceFileForTest(alloc: std.mem.Allocator, path: []const u8) ![]u8 {
    var file = try std.Io.Dir.openFileAbsolute(io_mod.getIo(), path, .{});
    defer file.close(io_mod.getIo());
    return try io_mod.readFileToEnd(alloc, &file, 8192);
}

test "theme monitor coalesces a notification during a background sample" {
    var monitor = Monitor{};
    monitor.start();
    for (dark_response) |byte| _ = monitor.feed(byte, 0);
    try beginBackgroundSampleForTest(&monitor, 0);

    for (light_response) |byte| _ = monitor.feed(byte, 3);
    try std.testing.expectEqual(WireProbe.none, monitor.plan(3, .{}).probe);

    for ("\x1b]11;rgb:0000/0000/0000\x07") |byte| _ = monitor.feed(byte, 4);
    for (response_fence) |byte| _ = monitor.feed(byte, 5);
    try std.testing.expect(monitor.takeSettledUpdate() == null);

    try beginBackgroundSampleForTest(&monitor, 6);
    for ("\x1b]11;rgb:ffff/ffff/ffff\x07") |byte| _ = monitor.feed(byte, 9);
    for (response_fence) |byte| _ = monitor.feed(byte, 10);
    try std.testing.expect(monitor.takeSettledUpdate().?.light);
}

test "theme monitor remains idle before the rearm interval without a notification" {
    var monitor = Monitor{};
    monitor.start();

    try std.testing.expectEqual(WireProbe.none, monitor.plan(0, .{}).probe);
    try std.testing.expectEqual(WireProbe.none, monitor.plan(1_000, .{}).probe);
    try std.testing.expectEqual(WireProbe.none, monitor.plan(mode_rearm.interval_ms - 1, .{}).probe);
}

test "theme monitor discards malformed OSC 11 payload up to the 256-byte resync cap" {
    var monitor = Monitor{};
    monitor.start();
    for (osc11_prefix) |byte| {
        try std.testing.expectEqual(.pending, monitor.feed(byte, 1));
    }
    // Exactly `max_osc11_discard_bytes` invalid printable bytes (including the first) are discarded.
    for (0..max_osc11_discard_bytes) |_| {
        try std.testing.expectEqual(.consumed, monitor.feed('x', 1));
    }
    // The next byte is forwarded once the resync cap ends.
    const forwarded = switch (monitor.feed('y', 1)) {
        .forward => |bytes| bytes,
        else => return error.TestExpectedForward,
    };
    try std.testing.expectEqualStrings("y", forwarded.slice());

    // Non-terminator C0/DEL bytes inside terminated OSC 11 (both after malformed
    // and valid prefixes) stay discarded until BEL/ST, without forwarding `\r` or
    // trailing body bytes.
    _ = monitor.takeAbandonedControlString();
    for ([_][]const u8{
        "\x1b]11;rgba:xxxx\rINJECTED\r\x07",
        "\x1b]11;rgba:xxxx\r\x1b\\",
        "\x1b]11;rgb:0000\r\x07",
        "\x1b]11;rgba:\x00\x03\x04\x08\x09\x0a\x0d\x15\x17\x7ftail\x07",
    }) |seq| {
        for (seq) |byte| {
            const res = monitor.feed(byte, 10);
            try std.testing.expect(res == .pending or res == .consumed);
        }
        try std.testing.expect(monitor.osc_resync == .none);
        try std.testing.expectEqual(@as(?AbandonedControlString, null), monitor.takeAbandonedControlString());
    }
    // After the burst idle timeout (75 ms), Ctrl+C is forwarded normally.
    for ("\x1b]11;rgba:stall") |byte| _ = monitor.feed(byte, 20);
    const ctrl_c = switch (monitor.feed(0x03, 20 + response_idle_timeout_ms)) {
        .forward => |bytes| bytes,
        else => return error.TestExpectedForward,
    };
    try std.testing.expectEqualStrings("\x03", ctrl_c.slice());
}

test "theme monitor rearms notifications once per interval after startup" {
    var stopped = Monitor{};
    try std.testing.expectEqual(WireProbe.none, stopped.plan(0, .{}).probe);

    // Unknown scheme capability with fallback allowed emits `.scheme` (with DA1) at 30 s.
    var unknown = Monitor{};
    unknown.start();
    unknown.configure(.{ .fallback_allowed = true });
    try std.testing.expectEqual(WireProbe.none, unknown.plan(1_000, .{}).probe);
    try std.testing.expectEqual(WireProbe.none, unknown.plan(1_000 + mode_rearm.interval_ms - 1, .{}).probe);
    const scheme_action = unknown.plan(1_000 + mode_rearm.interval_ms, .{});
    try std.testing.expectEqual(WireProbe.scheme, scheme_action.probe);
    try std.testing.expect(scheme_action.include_scheme_query);
    try std.testing.expectEqual(WireProbe.none, unknown.plan(1_000 + mode_rearm.interval_ms + 1, .{}).probe);

    // Supported scheme capability emits `.rearm` (no DA1) at 30 s.
    var supported = Monitor{};
    supported.start();
    supported.scheme_reports = .supported;
    try std.testing.expectEqual(WireProbe.none, supported.plan(1_000, .{}).probe);
    const rearm_action = supported.plan(1_000 + mode_rearm.interval_ms, .{});
    try std.testing.expectEqual(WireProbe.rearm, rearm_action.probe);
    try std.testing.expect(rearm_action.include_scheme_query);
    try std.testing.expect(supported.probe == .idle);
    try std.testing.expectEqual(WireProbe.none, supported.plan(1_000 + mode_rearm.interval_ms + 1, .{}).probe);
}

test "theme monitor rearms at once on resume without OSC 11 when both capabilities are supported" {
    var monitor = Monitor{};
    monitor.start();
    monitor.scheme_reports = .supported;
    monitor.osc11_support = .supported;
    try std.testing.expectEqual(WireProbe.none, monitor.plan(0, .{}).probe);

    monitor.noteResume();
    const action = monitor.plan(1, .{});
    try std.testing.expectEqual(WireProbe.rearm, action.probe);
    try std.testing.expect(action.include_scheme_query);
    try std.testing.expect(monitor.probe == .idle);
    try std.testing.expectEqual(WireProbe.none, monitor.plan(2, .{}).probe);
    try std.testing.expectEqual(WireProbe.rearm, monitor.plan(1 + mode_rearm.interval_ms, .{}).probe);
}

test "theme monitor waits for a running theme refresh before it rearms" {
    var monitor = Monitor{};
    monitor.start();
    monitor.scheme_reports = .supported;
    monitor.osc11_support = .supported;

    for (light_response) |byte| _ = monitor.feed(byte, 0);
    try std.testing.expectEqual(WireProbe.fence, monitor.plan(0, .{}).probe);
    monitor.noteResume();
    try std.testing.expectEqual(WireProbe.none, monitor.plan(1, .{}).probe);

    monitor.poll(background_response_timeout_ms);
    try std.testing.expect(monitor.takeSettledUpdate().?.light);
    try std.testing.expectEqual(WireProbe.rearm, monitor.plan(background_response_timeout_ms, .{}).probe);
}

test "theme monitor settles a rearm answer for an unchanged theme" {
    var monitor = Monitor{};
    monitor.start();
    monitor.scheme_reports = .supported;
    monitor.osc11_support = .supported;
    monitor.noteResume();
    try std.testing.expectEqual(WireProbe.rearm, monitor.plan(0, .{}).probe);

    for (dark_response) |byte| _ = monitor.feed(byte, 1);
    try beginBackgroundSampleForTest(&monitor, 1);
    for ("\x1b]11;rgb:1c1c/1c1c/1c1c\x1b\\") |byte| _ = monitor.feed(byte, 4);
    for (response_fence) |byte| _ = monitor.feed(byte, 5);

    const update = monitor.takeSettledUpdate().?;
    try std.testing.expect(!update.light);
    try std.testing.expectEqual(@as(u8, 0x1c), update.rgb.?.r);
    try std.testing.expectEqual(WireProbe.none, monitor.plan(6, .{}).probe);
}

test "theme monitor takes the terminal's image reply, so none of it is typed" {
    var monitor = Monitor{};
    monitor.start();
    // Before the query, Alt+_ is a key at once.
    try std.testing.expect(monitor.feed(0x1b, 0) == .pending);
    switch (monitor.feed('_', 0)) {
        .forward => |forwarded| try std.testing.expectEqualStrings("\x1b_", forwarded.slice()),
        else => return error.TestExpectedForward,
    }
    monitor.expectImageReply();

    const ok = "\x1b_Gi=31;OK\x1b\\";
    for (ok[0 .. ok.len - 1]) |byte| try std.testing.expect(monitor.feed(byte, 0) == .pending);
    try std.testing.expectEqual(FeedResult{ .image_support = true }, monitor.feed(ok[ok.len - 1], 0));
    try std.testing.expect(!monitor.hasPendingInput());

    // The answer came: Alt+_ is a key at once again.
    try std.testing.expect(monitor.feed(0x1b, 1) == .pending);
    try std.testing.expect(monitor.feed('_', 1) == .forward);

    // While a query waits, an error answer and a reply to something else
    // are taken too, and Alt+_ followed by a key is still typed.
    monitor.expectImageReply();
    const other = "\x1b_Gi=9;OK\x1b\\";
    for (other[0 .. other.len - 1]) |byte| try std.testing.expect(monitor.feed(byte, 2) == .pending);
    try std.testing.expect(monitor.feed(other[other.len - 1], 2) == .consumed);
    try std.testing.expect(monitor.feed(0x1b, 3) == .pending);
    try std.testing.expect(monitor.feed('_', 3) == .pending);
    switch (monitor.feed('x', 3)) {
        .forward => |forwarded| try std.testing.expectEqualStrings("\x1b_x", forwarded.slice()),
        else => return error.TestExpectedForward,
    }
    const refused = "\x1b_Gi=31;ENOTSUPPORTED:no\x1b\\";
    for (refused[0 .. refused.len - 1]) |byte| try std.testing.expect(monitor.feed(byte, 4) == .pending);
    try std.testing.expectEqual(FeedResult{ .image_support = false }, monitor.feed(refused[refused.len - 1], 4));
}

test "the theme monitor takes an image answer only whole, and holds no byte past a pause, on fuzzed terminal input" {
    try std.testing.fuzz({}, fuzzImageReplies, .{
        .corpus = &(@import("fuzz_seed").slices(.{
            "",
            "\x1b_Gi=31;OK\x1b\\hello",
            "\x1b_Gi=31;EINVAL:bad\x1b\\",
            "\x1b_Gi=9;OK\x1b\\\x1b_Gi=31;OK\x1b\\",
            "\x1b_\x00x\x1b_Gi=3\x001;OK\x1b\\",
            "\x1b_Gi=31;OK\x1b\x1b\\\x1b[?62;22c\x1b]11;rgb:0000/0000/0000\x1b\\",
            "abc\x1b_Gi=31,p=1;OK\x1b\\def",
        }) ++ @import("fuzz_corpus").terminal_image_reply.*),
    });
}

test "every saved input of the terminal_image_reply fuzz target starts with the length of the bytes it holds, within its buffer" {
    try @import("fuzz_seed").expectSavedSlicesWithin(@import("fuzz_corpus").terminal_image_reply, terminal_image_reply_buffer_bytes);
}

/// The most bytes of an input that `fuzzImageReplies` reads.
const terminal_image_reply_buffer_bytes = 1024;

/// Terminal input while the image query waits for its answer, routed as the
/// input loop routes it: each byte the monitor defers is handed on before
/// the next. A NUL stands for a pause past every reply's idle timeout.
fn fuzzImageReplies(_: void, smith: *std.testing.Smith) !void {
    var input: [terminal_image_reply_buffer_bytes]u8 = undefined;
    const len: usize = smith.slice(&input);
    var monitor = Monitor{};
    monitor.start();
    monitor.expectImageReply();
    var handed: [terminal_image_reply_buffer_bytes + max_candidate_bytes + 1]u8 = undefined;
    var handed_len: usize = 0;
    var fed: [terminal_image_reply_buffer_bytes]u8 = undefined;
    var fed_len: usize = 0;
    var now_ms: i64 = 0;
    for (input[0..len]) |byte| {
        if (byte == 0) {
            now_ms += response_idle_timeout_ms + 1;
            monitor.poll(now_ms);
            while (monitor.takeDeferredByte()) |deferred| {
                _ = monitor.consumeDeferredInputDispatch();
                handed[handed_len] = deferred;
                handed_len += 1;
            }
            continue;
        }
        now_ms += 1;
        fed[fed_len] = byte;
        fed_len += 1;
        switch (monitor.feed(byte, now_ms)) {
            .forward => |forwarded| {
                @memcpy(handed[handed_len..][0..forwarded.len], forwarded.slice());
                handed_len += forwarded.len;
            },
            // An answer comes only at the end of a whole graphics reply.
            .image_support => {
                const so_far = fed[0..fed_len];
                try std.testing.expect(std.mem.endsWith(u8, so_far, "\x1b\\"));
                const start = std.mem.findLast(u8, so_far[0 .. so_far.len - 2], "\x1b_G").?;
                try std.testing.expect(std.mem.find(u8, so_far[start + 3 .. so_far.len - 2], "\x1b") == null);
            },
            .pending, .consumed, .clipboard_packet, .clipboard_mode => {},
        }
    }
    // A long pause leaves no byte held.
    now_ms += background_response_timeout_ms + response_idle_timeout_ms + 1;
    monitor.poll(now_ms);
    while (monitor.takeDeferredByte()) |deferred| {
        _ = monitor.consumeDeferredInputDispatch();
        handed[handed_len] = deferred;
        handed_len += 1;
    }
    try std.testing.expectEqual(@as(u8, 0), monitor.candidate_len);
    // Text with no escape is typed as it came.
    if (std.mem.findScalar(u8, fed[0..fed_len], 0x1b) == null) {
        try std.testing.expectEqualSlices(u8, fed[0..fed_len], handed[0..handed_len]);
    }
}

test "theme monitor hands clipboard replies to the clipboard reader" {
    var monitor = Monitor{};
    monitor.start();

    const packet_prefix = "\x1b]5522;";
    for (packet_prefix[0 .. packet_prefix.len - 1]) |byte| {
        try std.testing.expect(monitor.feed(byte, 0) == .pending);
    }
    try std.testing.expect(monitor.feed(packet_prefix[packet_prefix.len - 1], 0) == .clipboard_packet);
    try std.testing.expect(!monitor.hasPendingInput());

    const mode_report = "\x1b[?5522;2$y";
    for (mode_report[0 .. mode_report.len - 1]) |byte| {
        try std.testing.expect(monitor.feed(byte, 1) == .pending);
    }
    try std.testing.expectEqual(
        FeedResult{ .clipboard_mode = .supported },
        monitor.feed(mode_report[mode_report.len - 1], 1),
    );
    try std.testing.expect(!monitor.hasPendingInput());
}

test "theme monitor keeps forwarding OSC 52 and fencing beside clipboard replies" {
    var monitor = Monitor{};
    monitor.start();
    for (dark_response) |byte| _ = monitor.feed(byte, 0);
    try std.testing.expectEqual(WireProbe.fence, monitor.plan(0, .{}).probe);

    for ("\x1b[?5522;0$y") |byte| _ = monitor.feed(byte, 1);
    for (response_fence) |byte| _ = monitor.feed(byte, 2);
    try std.testing.expectEqual(WireProbe.background, monitor.plan(3, .{}).probe);

    const osc52 = "\x1b]52;c;dGV4dA==\x07";
    var forwarded: [osc52.len]u8 = undefined;
    var forwarded_len: usize = 0;
    for (osc52) |byte| switch (monitor.feed(byte, 4)) {
        .forward => |bytes| {
            @memcpy(forwarded[forwarded_len..][0..bytes.len], bytes.slice());
            forwarded_len += bytes.len;
        },
        .pending => {},
        .consumed, .clipboard_packet, .clipboard_mode, .image_support => return error.TestExpectedForward,
    };
    try std.testing.expectEqualStrings(osc52, forwarded[0..forwarded_len]);
}

test "theme monitor holds a stalled clipboard reply start, then drops it" {
    var monitor = Monitor{};
    monitor.start();

    // Past the short reply timeout the start is still held, not typed, and
    // its late rest completes the packet.
    for ("\x1b]55") |byte| try std.testing.expect(monitor.feed(byte, 0) == .pending);
    monitor.poll(response_idle_timeout_ms + 1);
    try std.testing.expect(monitor.hasPendingInput());
    try std.testing.expect(monitor.takeDeferredByte() == null);
    for ("22") |byte| try std.testing.expect(monitor.feed(byte, 500) == .pending);
    try std.testing.expect(monitor.feed(';', 500) == .clipboard_packet);
    try std.testing.expect(monitor.takeDroppedClipboardStart() == null);

    // A start that stalls for the whole packet timeout is dropped, not typed.
    for ("\x1b[?55") |byte| try std.testing.expect(monitor.feed(byte, 1000) == .pending);
    monitor.poll(1000 + clipboard_protocol.packet_idle_timeout_ms - 1);
    try std.testing.expect(monitor.hasPendingInput());
    monitor.poll(1000 + clipboard_protocol.packet_idle_timeout_ms);
    try std.testing.expect(!monitor.hasPendingInput());
    try std.testing.expect(monitor.takeDeferredByte() == null);
    try std.testing.expectEqual(clipboard_protocol.DroppedStart.control_sequence, monitor.takeDroppedClipboardStart().?);
    try std.testing.expect(monitor.takeDroppedClipboardStart() == null);

    // A packet's stalled start is dropped with its rest read as packet text.
    for ("\x1b]55") |byte| try std.testing.expect(monitor.feed(byte, 3000) == .pending);
    monitor.poll(3000 + clipboard_protocol.packet_idle_timeout_ms);
    try std.testing.expectEqual(clipboard_protocol.DroppedStart.packet, monitor.takeDroppedClipboardStart().?);
}

test "theme monitor drops a broken clipboard reply start and reads the next byte" {
    var monitor = Monitor{};
    monitor.start();
    for ("\x1b]55") |byte| try std.testing.expect(monitor.feed(byte, 0) == .pending);
    const forwarded = switch (monitor.feed('a', 1)) {
        .forward => |bytes| bytes,
        .pending, .consumed, .clipboard_packet, .clipboard_mode, .image_support => return error.TestExpectedForward,
    };
    try std.testing.expectEqualStrings("a", forwarded.slice());
    try std.testing.expect(!monitor.hasPendingInput());

    for ("\x1b[?5522;2$") |byte| try std.testing.expect(monitor.feed(byte, 2) == .pending);
    try std.testing.expect(monitor.feed(0x1b, 3) == .pending);
    try std.testing.expectEqual(@as(u8, 1), monitor.candidate_len);
}

test "theme monitor forwards a cursor position report whose row starts like a clipboard mode report" {
    // `CSI ? row ; column ; page R`: rows 55, 552, and 5522 share the mode
    // report's first bytes.
    const reports = [_][]const u8{
        "\x1b[?55;1;1R",
        "\x1b[?55;2R",
        "\x1b[?552;1;1R",
        "\x1b[?5522;1;1R",
        "\x1b[?5522;2R",
    };
    for ([_]bool{ false, true }) |request_open| {
        for (reports) |report| {
            var monitor = Monitor{};
            monitor.start();
            monitor.expectClipboardReply(request_open);
            for (report[0 .. report.len - 1]) |byte| {
                try std.testing.expect(monitor.feed(byte, 0) == .pending);
            }
            const forwarded = switch (monitor.feed(report[report.len - 1], 0)) {
                .forward => |bytes| bytes,
                .pending, .consumed, .clipboard_packet, .clipboard_mode, .image_support => return error.TestExpectedForward,
            };
            try std.testing.expectEqualStrings(report, forwarded.slice());
            try std.testing.expect(!monitor.hasPendingInput());
        }
    }
}

test "theme monitor types a short start that may be a key when no clipboard request is open" {
    const starts = [_][]const u8{ "\x1b", "\x1b]", "\x1b]5", "\x1b[?", "\x1b[?5" };
    for (starts) |start| {
        var monitor = Monitor{};
        monitor.start();
        for (start) |byte| try std.testing.expect(monitor.feed(byte, 0) == .pending);
        monitor.poll(response_idle_timeout_ms);
        try std.testing.expect(monitor.takeDroppedClipboardStart() == null);
        var typed: usize = 0;
        while (monitor.takeDeferredByte()) |_| {
            typed += 1;
            try std.testing.expect(monitor.consumeDeferredInputDispatch());
        }
        try std.testing.expectEqual(start.len, typed);
    }
}

test "theme monitor passes an Escape key right before a clipboard reply on once" {
    var monitor = Monitor{};
    monitor.start();
    try std.testing.expect(monitor.feed(0x1b, 0) == .pending);
    // The reply's ESC comes before the key's timeout: one ESC goes on as the
    // key, and the other starts the reply.
    const forwarded = switch (monitor.feed(0x1b, 10)) {
        .forward => |bytes| bytes,
        .pending, .consumed, .clipboard_packet, .clipboard_mode, .image_support => return error.TestExpectedForward,
    };
    try std.testing.expectEqualStrings("\x1b", forwarded.slice());
    for ("]5522") |byte| try std.testing.expect(monitor.feed(byte, 10) == .pending);
    try std.testing.expect(monitor.feed(';', 10) == .clipboard_packet);
}

test "theme monitor holds clipboard reply starts but ESC and ESC [ while a request is open" {
    const held = [_][]const u8{ "\x1b]", "\x1b]5", "\x1b[?", "\x1b[?5" };
    for (held) |start| {
        var monitor = Monitor{};
        monitor.start();
        monitor.expectClipboardReply(true);
        for (start) |byte| try std.testing.expect(monitor.feed(byte, 0) == .pending);
        monitor.poll(response_idle_timeout_ms + 1);
        try std.testing.expect(monitor.hasPendingInput());
        monitor.poll(clipboard_protocol.packet_idle_timeout_ms);
        try std.testing.expect(!monitor.hasPendingInput());
        try std.testing.expect(monitor.takeDeferredByte() == null);
        try std.testing.expectEqual(clipboard_protocol.droppedStartKind(start), monitor.takeDroppedClipboardStart().?);
    }

    // These start the Escape and arrow keys, so they are typed as before.
    const keys = [_][]const u8{ "\x1b", "\x1b[" };
    for (keys) |start| {
        var monitor = Monitor{};
        monitor.start();
        monitor.expectClipboardReply(true);
        for (start) |byte| try std.testing.expect(monitor.feed(byte, 0) == .pending);
        monitor.poll(response_idle_timeout_ms);
        try std.testing.expect(monitor.takeDroppedClipboardStart() == null);
        var typed: usize = 0;
        while (monitor.takeDeferredByte()) |_| {
            typed += 1;
            try std.testing.expect(monitor.consumeDeferredInputDispatch());
        }
        try std.testing.expectEqual(start.len, typed);
    }
}

test "theme monitor still reads device attributes while a clipboard request is open" {
    var monitor = Monitor{};
    monitor.start();
    monitor.expectClipboardReply(true);
    for ("\x1b[?") |byte| try std.testing.expect(monitor.feed(byte, 0) == .pending);
    monitor.poll(500);
    try std.testing.expect(monitor.hasPendingInput());
    const rest = "62;22;52c";
    for (rest[0 .. rest.len - 1]) |byte| try std.testing.expect(monitor.feed(byte, 500) == .pending);
    try std.testing.expect(monitor.feed(rest[rest.len - 1], 500) == .consumed);
    try std.testing.expect(monitor.takeDroppedClipboardStart() == null);
}

test "capability discovery classifies bare DA1 as unsupported and keeps tmux own-bg scheme unknown" {
    // Bare DA1 on combined pin-exit probe marks both unsupported immediately.
    var neither = Monitor{};
    neither.start();
    neither.configure(.{ .fallback_allowed = true });
    neither.notePinExit(null, false);
    const action = neither.plan(0, .{});
    try std.testing.expectEqual(WireProbe.scheme_and_background, action.probe);
    for (response_fence) |byte| _ = neither.feed(byte, 5);
    try std.testing.expectEqual(Capability.unsupported, neither.scheme_reports);
    try std.testing.expectEqual(Capability.unsupported, neither.osc11_support);
    try std.testing.expectEqual(FocusMode.unchanged, neither.plan(6, .{}).focus_mode);
    // Neither focus-in, prompt submit, nor 30 s periodic check emits probes.
    for (focus_in_response) |byte| _ = neither.feed(byte, 5_000);
    neither.notePromptSubmitted(10_000);
    try std.testing.expectEqual(WireProbe.none, neither.plan(10_000, .{}).probe);
    try std.testing.expectEqual(WireProbe.none, neither.plan(60_000, .{}).probe);

    // Inside tmux with own background, pin exit omits 996n and uses `.rearm` (no dead DA1),
    // keeping `scheme_reports` unknown.
    var tmux = Monitor{};
    tmux.start();
    tmux.configure(.{ .report_follows_background = true, .fallback_allowed = true });
    tmux.noteOwnBackground(true);
    tmux.notePinExit(null, false);
    const tmux_action = tmux.plan(0, .{});
    try std.testing.expectEqual(WireProbe.rearm, tmux_action.probe);
    try std.testing.expect(!tmux_action.include_scheme_query);
    try std.testing.expectEqual(Capability.unknown, tmux.scheme_reports);
}

test "solicited opposite-mode 997 settles OSC 11 while async 997 after OSC 11 wins" {
    // Solicited 997;2n (light) before dark OSC 11 in the same probe settles dark.
    var solicited = Monitor{};
    solicited.start();
    solicited.notePinExit(true, false);
    try std.testing.expectEqual(WireProbe.scheme_and_background, solicited.plan(0, .{}).probe);
    for (light_response) |byte| _ = solicited.feed(byte, 1);
    try std.testing.expectEqual(Capability.supported, solicited.scheme_reports);
    try std.testing.expectEqual(PendingProbe.none, solicited.pending.probe);
    for ("\x1b]11;rgb:1010/1010/1010\x1b\\" ++ response_fence) |byte| _ = solicited.feed(byte, 2);
    const dark = solicited.takeSettledUpdate().?;
    try std.testing.expect(!dark.light);
    try std.testing.expectEqual(@as(u8, 0x10), dark.rgb.?.r);

    // Solicited 997;1n followed by timeout falls back to 997;1n, not the stale light guess.
    var timed_out = Monitor{};
    timed_out.start();
    timed_out.notePinExit(true, false);
    try std.testing.expectEqual(WireProbe.scheme_and_background, timed_out.plan(0, .{}).probe);
    for (dark_response) |byte| _ = timed_out.feed(byte, 1);
    timed_out.poll(background_response_timeout_ms);
    const fallback = timed_out.takeSettledUpdate().?;
    try std.testing.expect(!fallback.light);
    try std.testing.expect(fallback.rgb == null);

    // Dark OSC 11 clears solicited_scheme_pending so a later async 997;2n overrides it.
    var async_flip = Monitor{};
    async_flip.start();
    async_flip.notePinExit(null, false);
    try std.testing.expectEqual(WireProbe.scheme_and_background, async_flip.plan(0, .{}).probe);
    for ("\x1b]11;rgb:1010/1010/1010\x1b\\" ++ light_response ++ response_fence) |byte| _ = async_flip.feed(byte, 2);
    try std.testing.expect(async_flip.takeSettledUpdate() == null);
    try std.testing.expectEqual(PendingProbe.notification, async_flip.pending.probe);
}

test "startup phase 2 scheme probe with opposite-mode 997 still queries OSC 11 before settling" {
    var monitor = Monitor{};
    monitor.start();
    monitor.configure(.{ .fallback_allowed = true });
    monitor.noteLaunchBackgroundQuerySent(null, 100);
    monitor.holdSchemeRequest();
    for ("\x1b]11;rgb:1010/1010/1010\x1b\\" ++ response_fence) |byte| _ = monitor.feed(byte, 102);
    _ = monitor.takeSettledUpdate();
    const scheme = monitor.plan(105, .{});
    try std.testing.expectEqual(WireProbe.scheme, scheme.probe);
    try std.testing.expect(scheme.include_scheme_query);

    // Single-theme dark terminal emits light 997 before DA1.
    for (light_response) |byte| _ = monitor.feed(byte, 110);
    try std.testing.expectEqual(Capability.supported, monitor.scheme_reports);
    try std.testing.expectEqual(PendingProbe.notification, monitor.pending.probe);
    for (response_fence) |byte| _ = monitor.feed(byte, 111);
    // Must not settle light without querying OSC 11 first.
    try std.testing.expect(monitor.takeSettledUpdate() == null);
    try std.testing.expect(monitor.probe == .idle);
    try std.testing.expectEqual(WireProbe.fence, monitor.plan(112, .{}).probe);
    for (response_fence) |byte| _ = monitor.feed(byte, 113);
    try std.testing.expectEqual(WireProbe.background, monitor.plan(114, .{}).probe);
    for ("\x1b]11;rgb:1010/1010/1010\x1b\\" ++ response_fence) |byte| _ = monitor.feed(byte, 115);
    const settled = monitor.takeSettledUpdate().?;
    try std.testing.expect(!settled.light);
    try std.testing.expectEqual(@as(u8, 0x10), settled.rgb.?.r);
}

test "late 997 promotes scheme_reports, disables focus reporting across holds, and never downgrades" {
    var monitor = Monitor{};
    monitor.start();
    monitor.configure(.{ .fallback_allowed = true });
    monitor.scheme_reports = .unsupported;
    monitor.osc11_support = .supported;
    monitor.last_check_end_ms = 0;

    const enable = monitor.plan(1, .{});
    try std.testing.expectEqual(FocusMode.enable, enable.focus_mode);
    monitor.noteFocusModeWritten(true);

    // Late unsolicited 997 cancels a queued fallback probe and promotes permanently.
    for (focus_in_response) |byte| _ = monitor.feed(byte, 5_000);
    try std.testing.expectEqual(PendingProbe.fallback, monitor.pending.probe);
    for (dark_response) |byte| _ = monitor.feed(byte, 5_001);
    try std.testing.expectEqual(Capability.supported, monitor.scheme_reports);
    try std.testing.expectEqual(PendingProbe.notification, monitor.pending.probe);
    try std.testing.expectEqual(FocusMode.unchanged, monitor.plan(5_002, .{ .writes_held = true }).focus_mode);
    const disable = monitor.plan(5_003, .{});
    try std.testing.expectEqual(FocusMode.disable, disable.focus_mode);
    monitor.noteFocusModeWritten(false);

    // Bare DA1 after promotion never downgrades scheme_reports back to unsupported.
    monitor.probe = .{ .awaiting_fence = .{
        .started_ms = 5_003,
        .deadline_ms = 10_000,
        .expects_osc11 = false,
        .expects_scheme = true,
    } };
    for (response_fence) |byte| _ = monitor.feed(byte, 5_010);
    try std.testing.expectEqual(Capability.supported, monitor.scheme_reports);
}

test "unsupported OSC 11 suppresses only fallback polling while explicit probes, notifications, and give_back still query" {
    var monitor = Monitor{};
    monitor.start();
    monitor.scheme_reports = .supported;
    monitor.osc11_support = .unsupported;

    // A notification still runs the 2-step OSC 11 read so detached tmux picks up a later pane style,
    // and settles on bare DA1 when OSC 11 remains unanswered.
    for (light_response) |byte| _ = monitor.feed(byte, 10);
    try std.testing.expectEqual(WireProbe.fence, monitor.plan(11, .{}).probe);
    for (response_fence) |byte| _ = monitor.feed(byte, 11);
    try std.testing.expectEqual(WireProbe.background, monitor.plan(12, .{}).probe);
    for (response_fence) |byte| _ = monitor.feed(byte, 12);
    try std.testing.expect(monitor.takeSettledUpdate().?.light);
    try std.testing.expect(!monitor.keepsTerminalBackground());

    // Manual refresh is ignored while own_background; give-back runs 2-step OSC 11.
    monitor.noteOwnBackground(true);
    monitor.requestManualRefresh();
    try std.testing.expectEqual(WireProbe.none, monitor.plan(13, .{}).probe);
    monitor.noteOwnBackground(false);
    try std.testing.expectEqual(WireProbe.fence, monitor.plan(14, .{}).probe);
    for (response_fence) |byte| _ = monitor.feed(byte, 14);
    try std.testing.expectEqual(WireProbe.background, monitor.plan(15, .{}).probe);
    for (response_fence) |byte| _ = monitor.feed(byte, 15);
    try std.testing.expect(!monitor.keepsTerminalBackground());

    monitor.requestManualRefresh();
    try std.testing.expectEqual(WireProbe.background, monitor.plan(16, .{}).probe);
    for (response_fence) |byte| _ = monitor.feed(byte, 17);
    try std.testing.expectEqual(Capability.unsupported, monitor.osc11_support);

    // Resume and pin exit bypass unsupported OSC 11.
    monitor.noteResume();
    try std.testing.expectEqual(WireProbe.scheme_and_background, monitor.plan(16, .{}).probe);
    for (response_fence) |byte| _ = monitor.feed(byte, 17);

    monitor.notePinExit(null, false);
    try std.testing.expectEqual(WireProbe.scheme_and_background, monitor.plan(18, .{}).probe);
    for ("\x1b]11;rgb:ffff/ffff/ffff\x07" ++ response_fence) |byte| _ = monitor.feed(byte, 19);
    try std.testing.expectEqual(Capability.supported, monitor.osc11_support);
    try std.testing.expect(monitor.takeSettledUpdate().?.light);
}

test "fallback focus reporting, shared cooldown, focus-out pause, periodic timer, and pin drain" {
    var monitor = Monitor{};
    monitor.start();
    // Default fallback_allowed is false: stays silent.
    monitor.scheme_reports = .unsupported;
    monitor.osc11_support = .supported;
    try std.testing.expectEqual(FocusMode.unchanged, monitor.plan(0, .{}).focus_mode);

    monitor.configure(.{ .fallback_allowed = true });
    monitor.last_check_end_ms = 0;
    try std.testing.expectEqual(FocusMode.enable, monitor.plan(100, .{}).focus_mode);
    monitor.noteFocusModeWritten(true);

    // Temporary own background keeps 1004h armed while ignoring CSI I.
    monitor.noteOwnBackground(true);
    try std.testing.expectEqual(FocusMode.unchanged, monitor.plan(5_000, .{}).focus_mode);
    for (focus_in_response[0 .. focus_in_response.len - 1]) |byte| try std.testing.expectEqual(.pending, monitor.feed(byte, 5_001));
    try std.testing.expectEqual(.consumed, monitor.feed(focus_in_response[focus_in_response.len - 1], 5_001));
    try std.testing.expectEqual(WireProbe.none, monitor.plan(5_002, .{}).probe);
    monitor.noteOwnBackground(false);
    try beginBackgroundSampleForTest(&monitor, 5_003);
    for ("\x1b]11;rgb:0000/0000/0000\x07" ++ response_fence) |byte| _ = monitor.feed(byte, 5_010);
    _ = monitor.takeSettledUpdate();

    // Shared 2 s cooldown blocks prompt submit and focus-in until 5_010 + 2_000.
    monitor.notePromptSubmitted(6_500);
    for (focus_in_response) |byte| _ = monitor.feed(byte, 7_009);
    try std.testing.expectEqual(WireProbe.none, monitor.plan(7_009, .{}).probe);
    monitor.notePromptSubmitted(7_010);
    try std.testing.expectEqual(WireProbe.background, monitor.plan(7_010, .{}).probe);
    // Focus-in coalesces while a probe is in flight.
    for (focus_in_response) |byte| _ = monitor.feed(byte, 7_011);
    try std.testing.expectEqual(PendingProbe.none, monitor.pending.probe);
    for ("\x1b]11;rgb:0000/0000/0000\x07" ++ response_fence) |byte| _ = monitor.feed(byte, 7_020);
    _ = monitor.takeSettledUpdate();

    // Focus-out pauses the 30 s periodic check; focus-in at 50 s fires one probe.
    for (focus_out_response[0 .. focus_out_response.len - 1]) |byte| try std.testing.expectEqual(.pending, monitor.feed(byte, 10_000));
    try std.testing.expectEqual(.consumed, monitor.feed(focus_out_response[focus_out_response.len - 1], 10_000));
    try std.testing.expectEqual(WireProbe.none, monitor.plan(50_000, .{}).probe);
    for (focus_in_response) |byte| _ = monitor.feed(byte, 50_000);
    try std.testing.expectEqual(WireProbe.background, monitor.plan(50_000, .{}).probe);
    for ("\x1b]11;rgb:0000/0000/0000\x07" ++ response_fence) |byte| _ = monitor.feed(byte, 50_010);
    _ = monitor.takeSettledUpdate();
    try std.testing.expectEqual(WireProbe.none, monitor.plan(50_011, .{}).probe);

    // Focused periodic check fires at 50_010 + 30_000; timeout resets last_check_end_ms.
    try std.testing.expectEqual(WireProbe.none, monitor.plan(50_010 + mode_rearm.interval_ms - 1, .{}).probe);
    try std.testing.expectEqual(WireProbe.background, monitor.plan(50_010 + mode_rearm.interval_ms, .{}).probe);
    monitor.poll(50_010 + mode_rearm.interval_ms + background_response_timeout_ms);
    try std.testing.expectEqual(@as(?i64, 50_010 + mode_rearm.interval_ms + background_response_timeout_ms), monitor.last_check_end_ms);
    try std.testing.expectEqual(WireProbe.none, monitor.plan(50_010 + mode_rearm.interval_ms + background_response_timeout_ms + 1, .{}).probe);

    // Arrow key CSI A still forwards immediately with zero delay.
    try std.testing.expectEqual(.pending, monitor.feed(0x1b, 90_000));
    try std.testing.expectEqual(.pending, monitor.feed('[', 90_000));
    const arrow = switch (monitor.feed('A', 90_000)) {
        .forward => |bytes| bytes,
        else => return error.TestExpectedForward,
    };
    try std.testing.expectEqualStrings("\x1b[A", arrow.slice());

    // Deferred 1004l drains while pinned once the write hold clears.
    monitor.notePinned(true);
    try std.testing.expectEqual(Action{}, monitor.plan(90_001, .{ .writes_held = true }));
    const drain = monitor.plan(90_002, .{});
    try std.testing.expectEqual(FocusMode.disable, drain.focus_mode);
    try std.testing.expectEqual(WireProbe.none, drain.probe);
    monitor.noteFocusModeWritten(false);

    // Becoming unsupported also emits 1004l.
    monitor.notePinned(false);
    monitor.noteFocusModeWritten(true);
    monitor.setOsc11Support(.unsupported);
    try std.testing.expectEqual(FocusMode.disable, monitor.plan(90_003, .{}).focus_mode);
}

test "failQuery retries a held pin-exit probe once and preserves held flag across a brief pin" {
    var monitor = Monitor{};
    monitor.start();
    // Held pin exit, then brief pin, then unheld pin exit preserves scheme_request_was_held.
    monitor.notePinExit(true, true);
    monitor.notePinned(true);
    monitor.notePinExit(true, false);
    const first = monitor.plan(100, .{});
    try std.testing.expectEqual(WireProbe.scheme_and_background, first.probe);
    try std.testing.expect(first.sent_held_scheme);

    // First write failure restores the read once and keeps the guess held.
    monitor.failQuery(101);
    try std.testing.expectEqual(@as(?i64, 101), monitor.last_check_end_ms);
    try std.testing.expect(monitor.takeSettledUpdate() == null);
    try std.testing.expect(monitor.keepsTerminalBackground());

    const retry = monitor.plan(102, .{});
    try std.testing.expectEqual(WireProbe.scheme_and_background, retry.probe);
    try std.testing.expect(!retry.sent_held_scheme);
    // Second write failure settles the guess immediately (bounded one retry).
    monitor.failQuery(103);
    try std.testing.expect(monitor.takeSettledUpdate().?.light);
    try std.testing.expectEqual(WireProbe.none, monitor.plan(104, .{}).probe);
}

test "pinned state blocks give-back, manual refresh, and resume and clears stale state on exit" {
    var monitor = Monitor{};
    monitor.start();
    monitor.configure(.{ .fallback_allowed = true });
    monitor.scheme_reports = .unsupported;
    monitor.osc11_support = .supported;
    monitor.noteOwnBackground(true);
    monitor.notePinned(true);

    monitor.noteOwnBackground(false);
    monitor.requestManualRefresh();
    monitor.noteResume();
    try std.testing.expectEqual(PendingProbe.none, monitor.pending.probe);
    try std.testing.expect(!monitor.pending.scheme_request);
    try std.testing.expect(monitor.focused);
    try std.testing.expect(!monitor.focus_reporting_enabled);
    try std.testing.expectEqual(WireProbe.none, monitor.plan(100, .{}).probe);

    // Stale notification_light and settled_update clear on pin exit.
    monitor.notification_light = true;
    monitor.settled_update = .{ .light = true };
    monitor.notePinExit(null, false);
    try std.testing.expect(monitor.notification_light == null);
    try std.testing.expect(monitor.takeSettledUpdate() == null);
    monitor.pending = .{};

    // Own-background resume uses `.rearm` when scheme_reports is supported with
    // no waiting guess, and `.scheme` when an unanswered guess waits.
    monitor.scheme_reports = .supported;
    monitor.noteOwnBackground(true);
    monitor.notePinned(false);
    monitor.noteResume();
    try std.testing.expectEqual(WireProbe.rearm, monitor.plan(200, .{}).probe);
    monitor.notePinExit(true, false);
    try std.testing.expectEqual(WireProbe.scheme, monitor.plan(201, .{}).probe);
}

test "async launch probe holds scheme request until DA1, settles OSC 11 immediately, and selects rearm or scheme" {
    var monitor = Monitor{};
    monitor.start();
    monitor.configure(.{ .fallback_allowed = true });
    monitor.noteLaunchBackgroundQuerySent(null, 210);
    monitor.holdSchemeRequest();
    try std.testing.expectEqual(@as(u64, 1), monitor.da1_sent);
    try std.testing.expect(!monitor.keepsTerminalBackground());
    try std.testing.expectEqual(WireProbe.none, monitor.plan(215, .{}).probe);

    try std.testing.expect(!monitor.due(1_209));
    try std.testing.expect(monitor.due(1_210));
    // Late 350 ms OSC 11 settles immediately with from_launch_probe = true; scheme stays held until DA1.
    for ("\x1b]11;rgb:ffff/ffff/ffff\x07") |byte| _ = monitor.feed(byte, 350);
    const launch_update = monitor.takeSettledUpdate().?;
    try std.testing.expect(launch_update.light);
    try std.testing.expect(launch_update.from_launch_probe);
    try std.testing.expectEqual(Capability.supported, monitor.osc11_support);
    try std.testing.expectEqual(Capability.unknown, monitor.scheme_reports);
    try std.testing.expectEqual(WireProbe.none, monitor.plan(350, .{}).probe);

    // DA1 closes the launch probe; next plan sends `.scheme` to probe 2031/996 support.
    for (response_fence) |byte| _ = monitor.feed(byte, 351);
    try std.testing.expect(monitor.takeResponseFence());
    const scheme = monitor.plan(352, .{});
    try std.testing.expectEqual(WireProbe.scheme, scheme.probe);
    try std.testing.expect(scheme.include_scheme_query);
    try std.testing.expect(scheme.sent_held_scheme);
    for (response_fence) |byte| _ = monitor.feed(byte, 360);
    try std.testing.expectEqual(Capability.unsupported, monitor.scheme_reports);
    try std.testing.expectEqual(FocusMode.enable, monitor.plan(361, .{}).focus_mode);

    // Bare DA1 on launch probe marks osc11_support unsupported and drains held scheme as `.rearm` (no DA1).
    var no_osc11 = Monitor{};
    no_osc11.start();
    no_osc11.configure(.{ .fallback_allowed = true });
    no_osc11.noteLaunchBackgroundQuerySent(null, 0);
    no_osc11.holdSchemeRequest();
    for (response_fence) |byte| _ = no_osc11.feed(byte, 10);
    try std.testing.expectEqual(Capability.unsupported, no_osc11.osc11_support);
    try std.testing.expectEqual(Capability.unknown, no_osc11.scheme_reports);
    const rearm = no_osc11.plan(11, .{});
    try std.testing.expectEqual(WireProbe.rearm, rearm.probe);
    try std.testing.expect(rearm.include_scheme_query);
    try std.testing.expect(rearm.sent_held_scheme);
    try std.testing.expectEqual(FocusMode.unchanged, rearm.focus_mode);

    // When fallback is disabled, draining the held scheme request also emits `.rearm` (no DA1).
    var no_fallback = Monitor{};
    no_fallback.start();
    no_fallback.noteLaunchBackgroundQuerySent(null, 0);
    no_fallback.holdSchemeRequest();
    for ("\x1b]11;rgb:0000/0000/0000\x07" ++ response_fence) |byte| _ = no_fallback.feed(byte, 10);
    const quiet = no_fallback.plan(11, .{});
    try std.testing.expectEqual(WireProbe.rearm, quiet.probe);
    try std.testing.expect(quiet.include_scheme_query);
    try std.testing.expect(quiet.sent_held_scheme);

    // Timing out without DA1 keeps osc11_support unknown and tags fallback settlement as from_launch_probe.
    var slow = Monitor{};
    slow.start();
    slow.noteLaunchBackgroundQuerySent(true, 200);
    slow.poll(1_200);
    try std.testing.expectEqual(Capability.unknown, slow.osc11_support);
    const fallback = slow.takeSettledUpdate().?;
    try std.testing.expect(fallback.light);
    try std.testing.expect(fallback.from_launch_probe);
}

test "OSC 11 accepts 25-byte ST reply, respects clipboard hold, and resyncs without losing lone ESC or flagging unsupported" {
    var monitor = Monitor{};
    monitor.start();
    monitor.notePinExit(null, false);
    try std.testing.expectEqual(WireProbe.scheme_and_background, monitor.plan(0, .{}).probe);

    // Exact 25-byte ST reply (ESC at byte 24, backslash at byte 25).
    const st25 = "\x1b]11;rgb:ffff/ffff/ffff\x1b\\";
    try std.testing.expectEqual(@as(usize, 25), st25.len);
    for (st25[0 .. st25.len - 1]) |byte| try std.testing.expectEqual(.pending, monitor.feed(byte, 1));
    try std.testing.expectEqual(.consumed, monitor.feed(st25[st25.len - 1], 1));
    for (response_fence) |byte| _ = monitor.feed(byte, 2);
    try std.testing.expect(monitor.takeSettledUpdate().?.light);

    // 1 s clipboard hold on ESC ] drops back to 75 ms once '1' arrives.
    monitor.expectClipboardReply(true);
    try std.testing.expectEqual(.pending, monitor.feed(0x1b, 100));
    try std.testing.expectEqual(.pending, monitor.feed(']', 100));
    monitor.poll(100 + response_idle_timeout_ms + 1);
    try std.testing.expectEqual(@as(u8, 2), monitor.candidate_len);
    try std.testing.expectEqual(.pending, monitor.feed('1', 200));
    try std.testing.expect(!monitor.candidate_holds_clipboard);
    monitor.poll(200 + response_idle_timeout_ms);
    try std.testing.expectEqual(@as(u8, 0), monitor.candidate_len);
    var alt_len: usize = 0;
    while (monitor.takeDeferredByte()) |_| {
        _ = monitor.consumeDeferredInputDispatch();
        alt_len += 1;
    }
    try std.testing.expectEqual(@as(usize, 3), alt_len);
    monitor.expectClipboardReply(false);

    // Alt+] (ESC ]) still forwards at 75 ms while awaiting OSC 11.
    monitor.notePinExit(null, false);
    try std.testing.expectEqual(WireProbe.scheme_and_background, monitor.plan(1_000, .{}).probe);
    try std.testing.expectEqual(.pending, monitor.feed(0x1b, 1_001));
    try std.testing.expectEqual(.pending, monitor.feed(']', 1_001));
    monitor.poll(1_001 + response_idle_timeout_ms);
    try std.testing.expectEqual(@as(?u8, 0x1b), monitor.takeDeferredByte());
    _ = monitor.consumeDeferredInputDispatch();
    try std.testing.expectEqual(@as(?u8, ']'), monitor.takeDeferredByte());
    _ = monitor.consumeDeferredInputDispatch();

    // While awaiting OSC 11, ESC ] 1 is a certain prefix: on idle timeout it drops
    // directly to .none (recording abandoned .osc) without swallowing later typing.
    for ("\x1b]1") |byte| try std.testing.expectEqual(.pending, monitor.feed(byte, 1_080));
    monitor.poll(1_080 + response_idle_timeout_ms);
    try std.testing.expect(monitor.takeDeferredByte() == null);
    try std.testing.expect(monitor.osc_resync == .none);
    try std.testing.expectEqual(@as(?AbandonedControlString, .osc), monitor.takeAbandonedControlString());
    const after_stall = switch (monitor.feed('k', 1_160)) {
        .forward => |bytes| bytes,
        else => return error.TestExpectedForward,
    };
    try std.testing.expectEqualStrings("k", after_stall.slice());

    // Malformed OSC 11 enters .discarding, and lone ESC in .escape resync triggers due() and poll() defers 0x1b.
    for ("\x1b]11;rgba") |byte| _ = monitor.feed(byte, 1_161);
    try std.testing.expect(!monitor.hasPendingInput());
    try std.testing.expect(monitor.osc_resync == .discarding);
    try std.testing.expectEqual(.pending, monitor.feed(0x1b, 1_162));
    try std.testing.expect(monitor.hasPendingInput());
    try std.testing.expect(!monitor.due(1_162 + response_idle_timeout_ms - 1));
    try std.testing.expect(monitor.due(1_162 + response_idle_timeout_ms));
    monitor.poll(1_162 + response_idle_timeout_ms);
    try std.testing.expectEqual(@as(?u8, 0x1b), monitor.takeDeferredByte());
    _ = monitor.consumeDeferredInputDispatch();
    try std.testing.expectEqual(@as(?AbandonedControlString, .osc), monitor.takeAbandonedControlString());

    // Bare DA1 after a dropped OSC 11 does not downgrade osc11_support to unsupported.
    for (response_fence) |byte| _ = monitor.feed(byte, 1_260);
    try std.testing.expectEqual(Capability.supported, monitor.osc11_support);

    // Same for unknown osc11_support when a stalled partial OSC 11 drops before DA1.
    var stalled = Monitor{};
    stalled.start();
    stalled.noteLaunchBackgroundQuerySent(null, 210);
    for ("\x1b]11;rgb:ff") |byte| _ = stalled.feed(byte, 210);
    stalled.poll(210 + response_idle_timeout_ms);
    try std.testing.expect(stalled.osc_resync == .none);
    try std.testing.expectEqual(@as(?AbandonedControlString, .osc), stalled.takeAbandonedControlString());
    for (response_fence) |byte| _ = stalled.feed(byte, 350);
    try std.testing.expectEqual(Capability.unknown, stalled.osc11_support);

    // Truncated OSC 11 followed immediately by a clipboard packet re-feeds ESC ].
    for ("\x1b]11;rgb:ff\x1b]5522") |byte| _ = stalled.feed(byte, 400);
    try std.testing.expectEqual(.clipboard_packet, stalled.feed(';', 400));

    // Trailing ESC on an idle OSC 11 candidate is deferred instead of lost.
    for ("\x1b]11;rgb:ffff/ffff/ffff\x1b") |byte| _ = stalled.feed(byte, 500);
    stalled.poll(500 + response_idle_timeout_ms);
    try std.testing.expectEqual(@as(?u8, 0x1b), stalled.takeDeferredByte());
    _ = stalled.consumeDeferredInputDispatch();
    try std.testing.expect(stalled.osc_resync == .none);

    // CAN (0x18) and SUB (0x1a) terminate cleanly; non-terminator C0 bytes (like
    // 0x03) inside a burst stay discarded until BEL/ST or the 75 ms idle timeout.
    for ("\x1b]11;rgb:ff\x18") |byte| _ = stalled.feed(byte, 600);
    try std.testing.expect(stalled.osc_resync == .none);
    for ("\x1b]11;rgb:ff\x1a") |byte| _ = stalled.feed(byte, 601);
    try std.testing.expect(stalled.osc_resync == .none);
    for ("\x1b]11;rgb:ff") |byte| _ = stalled.feed(byte, 602);
    try std.testing.expectEqual(.consumed, stalled.feed(0x03, 602));
    try std.testing.expect(stalled.osc_resync == .discarding);
    const ctrl_c = switch (stalled.feed(0x03, 602 + response_idle_timeout_ms)) {
        .forward => |bytes| bytes,
        else => return error.TestExpectedForward,
    };
    try std.testing.expectEqualStrings("\x03", ctrl_c.slice());

    // Overlong byte 24 enters resync instead of accepting.
    for ("\x1b]11;rgb:ffff/ffff/ffff") |byte| try std.testing.expectEqual(.pending, stalled.feed(byte, 700));
    try std.testing.expectEqual(.consumed, stalled.feed('a', 700));
    try std.testing.expect(stalled.osc_resync == .discarding);
    try std.testing.expectEqual(.consumed, stalled.feed(0x07, 701));
    try std.testing.expect(stalled.osc_resync == .none);
}

test "theme monitor consumes a 192-byte DA1 fence and forwards a 193-byte sequence without overflow" {
    var monitor = Monitor{};
    monitor.start();
    monitor.notePinExit(null, false);
    try std.testing.expectEqual(WireProbe.scheme_and_background, monitor.plan(0, .{}).probe);

    var da1: [theme_protocol.max_fence_bytes]u8 = undefined;
    da1[0] = 0x1b;
    da1[1] = '[';
    da1[2] = '?';
    var i: usize = 3;
    while (i + 3 < da1.len) : (i += 2) {
        da1[i] = '1';
        da1[i + 1] = ';';
    }
    while (i + 1 < da1.len) : (i += 1) da1[i] = '1';
    da1[da1.len - 1] = 'c';
    for (da1[0 .. da1.len - 1]) |byte| try std.testing.expectEqual(.pending, monitor.feed(byte, 1));
    try std.testing.expectEqual(.consumed, monitor.feed(da1[da1.len - 1], 1));
    try std.testing.expect(monitor.probe == .idle);

    // 193rd byte overflows the candidate buffer and forwards all 193 bytes.
    for (da1[0 .. da1.len - 1]) |byte| try std.testing.expectEqual(.pending, monitor.feed(byte, 2));
    try std.testing.expectEqual(.pending, monitor.feed('1', 2));
    const forwarded = switch (monitor.feed('c', 2)) {
        .forward => |bytes| bytes,
        else => return error.TestExpectedForward,
    };
    try std.testing.expectEqual(@as(usize, theme_protocol.max_fence_bytes + 1), forwarded.slice().len);
    try std.testing.expectEqual(@as(u8, 'c'), forwarded.slice()[theme_protocol.max_fence_bytes]);
}

test "the theme monitor stays bounded across OSC 11, 997, DA1, and focus replies on fuzzed terminal input" {
    try std.testing.fuzz({}, fuzzThemeProtocolMonitor, .{
        .corpus = &(@import("fuzz_seed").slices(.{
            "",
            "\x1b]11;rgb:ffff/ffff/ffff\x1b\\\x1b[?1;2c",
            "\x1b]11;rgba:ffff/ffff/ffff/ffff\x07\x1b[?1;2c",
            "\x1b]11;rgb:ff\x00\x00ff/ffff/ffff\x07",
            "\x1b]11;rgb:ff\x1b]5522;hello\x1b\\",
            "\x1b[?997;2n\x1b]11;rgb:0000/0000/0000\x07\x1b[?62;22c",
            "\x1b[O\x00\x01\x1b[I\x1b[A",
            "\x00\x02\x1b]11;#ffffff\x1b\x00\x00",
            "\x00\x03\x00\x04\x1b]11;rgb:1234/5678/9abc\x18\x1b[?997;1n",
        }) ++ @import("fuzz_corpus").theme_protocol_monitor.*),
    });
}

test "every saved input of the theme_protocol_monitor fuzz target starts with the length of the bytes it holds, within its buffer" {
    try @import("fuzz_seed").expectSavedSlicesWithin(@import("fuzz_corpus").theme_protocol_monitor, theme_protocol_monitor_buffer_bytes);
}

const theme_protocol_monitor_buffer_bytes = 2048;

fn fuzzThemeProtocolMonitor(_: void, smith: *std.testing.Smith) !void {
    var input: [theme_protocol_monitor_buffer_bytes]u8 = undefined;
    const len: usize = smith.slice(&input);
    var monitor = Monitor{};
    monitor.start();
    monitor.configure(.{ .fallback_allowed = true });
    monitor.noteLaunchBackgroundQuerySent(null, 0);
    monitor.holdSchemeRequest();

    var saw_scheme_supported = false;
    var now_ms: i64 = 0;
    var i: usize = 0;
    while (i < len) : (i += 1) {
        const byte = input[i];
        if (byte == 0 and i + 1 < len) {
            i += 1;
            const cmd = input[i];
            const flags = cmd / 12;
            switch (cmd % 12) {
                0 => now_ms = io_mod.addMillis(now_ms, response_idle_timeout_ms + 1),
                1 => now_ms = io_mod.addMillis(now_ms, mode_rearm.interval_ms + 1),
                2 => monitor.notePinExit((flags & 1) != 0, (flags & 2) != 0),
                3 => monitor.notePinned(!monitor.pinned),
                4 => monitor.noteOwnBackground(!monitor.own_background),
                5 => monitor.noteResume(),
                6 => monitor.requestManualRefresh(),
                7 => monitor.notePromptSubmitted(now_ms),
                8 => monitor.failQuery(now_ms),
                9 => {
                    const action = monitor.plan(now_ms, .{ .writes_held = (flags & 1) != 0 });
                    switch (action.focus_mode) {
                        .unchanged => {},
                        .enable => monitor.noteFocusModeWritten(true),
                        .disable => monitor.noteFocusModeWritten(false),
                    }
                    _ = monitor.takeSettledUpdate();
                },
                10 => monitor.expectClipboardReply(!monitor.clipboard_reply_expected),
                11 => monitor.report_follows_background = !monitor.report_follows_background,
                else => unreachable,
            }
            monitor.poll(now_ms);
            while (monitor.takeDeferredByte()) |_| _ = monitor.consumeDeferredInputDispatch();
            if (monitor.scheme_reports == .supported) saw_scheme_supported = true;
            try std.testing.expect(!saw_scheme_supported or monitor.scheme_reports == .supported);
            try std.testing.expect(monitor.osc_resync == .none or monitor.candidate_len == 0);
            try std.testing.expect(monitor.candidate_len <= max_candidate_bytes);
            continue;
        }
        now_ms = io_mod.addMillis(now_ms, 1);
        _ = monitor.feed(byte, now_ms);
        const action = monitor.plan(now_ms, .{});
        switch (action.focus_mode) {
            .unchanged => {},
            .enable => monitor.noteFocusModeWritten(true),
            .disable => monitor.noteFocusModeWritten(false),
        }
        monitor.poll(now_ms);
        while (monitor.takeDeferredByte()) |_| _ = monitor.consumeDeferredInputDispatch();
        if (monitor.scheme_reports == .supported) saw_scheme_supported = true;
        try std.testing.expect(!saw_scheme_supported or monitor.scheme_reports == .supported);
        try std.testing.expect(monitor.osc_resync == .none or monitor.candidate_len == 0);
        try std.testing.expect(monitor.candidate_len <= max_candidate_bytes);
    }
    now_ms = io_mod.addMillis(now_ms, background_response_timeout_ms + response_idle_timeout_ms + 1);
    monitor.poll(now_ms);
    while (monitor.takeDeferredByte()) |_| _ = monitor.consumeDeferredInputDispatch();
    try std.testing.expectEqual(@as(u8, 0), monitor.candidate_len);
    try std.testing.expect(monitor.osc_resync == .none);
    try std.testing.expect(!monitor.hasPendingInput());
}

test "tmux echo drop during expects_scheme probe keeps scheme_reports unknown and focus off" {
    // Scheme-only startup probe (`expects_osc11 = false`) with own_background painted mid-flight.
    var startup = Monitor{};
    startup.start();
    startup.configure(.{ .report_follows_background = true, .fallback_allowed = true });
    startup.noteLaunchBackgroundQuerySent(null, 0);
    startup.holdSchemeRequest();
    for ("\x1b]11;rgb:0000/0000/0000\x07" ++ response_fence) |byte| _ = startup.feed(byte, 1);
    _ = startup.takeSettledUpdate();
    try std.testing.expectEqual(WireProbe.scheme, startup.plan(2, .{}).probe);
    startup.noteOwnBackground(true);
    for (dark_response) |byte| _ = startup.feed(byte, 5);
    // Even if own_background flips back to false before DA1, the dropped echo must not mark unsupported.
    startup.noteOwnBackground(false);
    for (response_fence) |byte| _ = startup.feed(byte, 10);
    try std.testing.expectEqual(Capability.unknown, startup.scheme_reports);
    try std.testing.expectEqual(FocusMode.unchanged, startup.plan(11, .{}).focus_mode);

    // Combined pin-exit probe (`expects_osc11 = true`) with own_background painted mid-flight.
    var combined = Monitor{};
    combined.start();
    combined.configure(.{ .report_follows_background = true, .fallback_allowed = true });
    combined.notePinExit(null, false);
    try std.testing.expectEqual(WireProbe.scheme_and_background, combined.plan(100, .{}).probe);
    combined.noteOwnBackground(true);
    for (dark_response) |byte| _ = combined.feed(byte, 105);
    for ("\x1b]11;rgb:0000/0000/0000\x07") |byte| _ = combined.feed(byte, 106);
    combined.noteOwnBackground(false);
    for (response_fence) |byte| _ = combined.feed(byte, 110);
    try std.testing.expectEqual(Capability.unknown, combined.scheme_reports);
    try std.testing.expectEqual(FocusMode.unchanged, combined.plan(111, .{}).focus_mode);
}

test "same-mode solicited 997 does not drop a queued give_back or manual_refresh reread" {
    for ([_]bool{ true, false }) |is_give_back| {
        var monitor = Monitor{};
        monitor.start();
        monitor.notePinExit(null, false);
        try std.testing.expectEqual(WireProbe.scheme_and_background, monitor.plan(0, .{}).probe);
        // Solicited dark 997 followed by matching dark OSC 11.
        for (dark_response) |byte| _ = monitor.feed(byte, 1);
        for ("\x1b]11;rgb:0000/0000/0000\x07") |byte| _ = monitor.feed(byte, 2);
        // Explicit reread queued before DA1 arrives.
        if (is_give_back) {
            monitor.noteOwnBackground(true);
            monitor.noteOwnBackground(false);
        } else {
            monitor.requestManualRefresh();
        }
        for (response_fence) |byte| _ = monitor.feed(byte, 3);
        try std.testing.expect(monitor.takeSettledUpdate() == null);
        const expected: WireProbe = if (is_give_back) .fence else .background;
        try std.testing.expectEqual(expected, monitor.plan(4, .{}).probe);
    }
}

test "notifications and give_back still probe OSC 11 after startup saw no OSC 11 reply" {
    var monitor = Monitor{};
    monitor.start();
    monitor.configure(.{ .fallback_allowed = true });
    monitor.noteLaunchBackgroundQuerySent(null, 0);
    monitor.holdSchemeRequest();
    for (response_fence) |byte| _ = monitor.feed(byte, 1);
    try std.testing.expectEqual(Capability.unsupported, monitor.osc11_support);
    const initial = monitor.plan(2, .{});
    try std.testing.expectEqual(WireProbe.rearm, initial.probe);
    try std.testing.expectEqual(FocusMode.unchanged, initial.focus_mode);

    // Unsolicited fallback does not emit probes.
    monitor.notePromptSubmitted(5_000);
    try std.testing.expectEqual(WireProbe.none, monitor.plan(5_000, .{}).probe);

    // Periodic rearm omits DA1 when OSC 11 is unsupported.
    const rearm = monitor.plan(40_000, .{});
    try std.testing.expectEqual(WireProbe.rearm, rearm.probe);

    // A 997 notification (e.g. detached tmux after pane style change) still runs 2-step OSC 11.
    for (light_response) |byte| _ = monitor.feed(byte, 40_001);
    try std.testing.expectEqual(WireProbe.fence, monitor.plan(40_002, .{}).probe);
    for (response_fence) |byte| _ = monitor.feed(byte, 40_003);
    try std.testing.expectEqual(WireProbe.background, monitor.plan(40_004, .{}).probe);
    for ("\x1b]11;rgb:ffff/ffff/ffff\x07") |byte| _ = monitor.feed(byte, 40_005);
    for (response_fence) |byte| _ = monitor.feed(byte, 40_006);
    const settled = monitor.takeSettledUpdate().?;
    try std.testing.expect(settled.light);
    try std.testing.expect(settled.rgb != null);
}

test "theme monitor settles launch background probe asynchronously and releases held scheme request on DA1" {
    // Terminal answers OSC 11 + DA1.
    var answered = Monitor{};
    answered.start();
    try std.testing.expect(!answered.expectsControlStringReply());
    answered.noteLaunchBackgroundQuerySent(null, 1_000);
    try std.testing.expect(answered.expectsControlStringReply());
    answered.holdSchemeRequest();
    try std.testing.expectEqual(WireProbe.none, answered.plan(1_005, .{}).probe);
    for ("\x1b]11;rgb:ffff/ffff/ffff\x1b\\") |byte| {
        _ = answered.feed(byte, 1_010);
    }
    try std.testing.expect(!answered.expectsControlStringReply());
    for ("\x1b[?62;22c") |byte| {
        _ = answered.feed(byte, 1_010);
    }
    try std.testing.expect(answered.takeResponseFence());
    try std.testing.expect(!answered.takeResponseFence());
    try std.testing.expect(!answered.expectsControlStringReply());
    const update = answered.takeSettledUpdate().?;
    try std.testing.expect(update.light);
    try std.testing.expect(update.from_launch_probe);
    const released = answered.plan(1_011, .{});
    try std.testing.expect(released.sent_held_scheme);
    try std.testing.expectEqual(WireProbe.rearm, released.probe);
    try std.testing.expect(released.include_scheme_query);

    // Terminal answers only DA1 (no OSC 11): probe closes immediately on DA1.
    var fence_only = Monitor{};
    fence_only.start();
    fence_only.noteLaunchBackgroundQuerySent(null, 2_000);
    try std.testing.expect(fence_only.expectsControlStringReply());
    fence_only.holdSchemeRequest();
    for ("\x1b[?62;22c") |byte| {
        _ = fence_only.feed(byte, 2_010);
    }
    try std.testing.expect(fence_only.takeResponseFence());
    try std.testing.expect(!fence_only.hasPendingInput());
    try std.testing.expect(!fence_only.expectsControlStringReply());
    try std.testing.expect(fence_only.takeSettledUpdate() == null);
    const fence_released = fence_only.plan(2_011, .{});
    try std.testing.expect(fence_released.sent_held_scheme);
    try std.testing.expectEqual(WireProbe.rearm, fence_released.probe);
}

test "theme monitor settles a launch OSC 11 reply even when the terminal never answers DA1" {
    var monitor = Monitor{};
    monitor.start();
    monitor.noteLaunchBackgroundQuerySent(null, 1_000);
    try std.testing.expect(monitor.expectsControlStringReply());
    monitor.holdSchemeRequest();

    // Terminal replies with light OSC 11 at 50 ms and never sends DA1.
    for ("\x1b]11;rgb:ffff/ffff/ffff\x1b\\") |byte| {
        try std.testing.expect(monitor.feed(byte, 1_050) != .forward);
    }
    try std.testing.expect(!monitor.expectsControlStringReply());
    const update = monitor.takeSettledUpdate() orelse return error.TestExpectedLightUpdate;
    try std.testing.expect(update.light);
    try std.testing.expect(update.from_launch_probe);
    try std.testing.expectEqual(@as(u8, 0xff), update.rgb.?.r);

    // Timeout releases the held scheme request without clobbering the settled theme.
    monitor.poll(1_000 + background_response_timeout_ms);
    try std.testing.expect(!monitor.hasPendingInput());
    try std.testing.expect(!monitor.expectsControlStringReply());
    const released = monitor.plan(1_000 + background_response_timeout_ms + 1, .{});
    try std.testing.expect(released.sent_held_scheme);
    try std.testing.expectEqual(WireProbe.rearm, released.probe);
    try std.testing.expect(monitor.takeSettledUpdate() == null);
}

test "theme monitor recovers an arrow key immediately after a cut OSC 11 reply" {
    var monitor = Monitor{};
    monitor.start();
    for ("\x1b]11;rgb:1234\x1b") |byte| try std.testing.expect(monitor.feed(byte, 0) == .pending);
    try std.testing.expect(monitor.feed('[', 1) == .pending);
    const forwarded = switch (monitor.feed('A', 1)) {
        .forward => |bytes| bytes,
        else => return error.TestExpectedForward,
    };
    try std.testing.expectEqualStrings("\x1b[A", forwarded.slice());
}

test "theme monitor never eats user typing at 100ms or later after an unterminated OSC 11" {
    for ([_]i64{ 100, 200, 600 }) |wait_ms| {
        for ([_][]const u8{ "hello", "abc", "/exit", "deadline 123: ok", "Z" }) |typed| {
            errdefer std.log.err("wait_ms={d} typed={s}", .{ wait_ms, typed });
            var monitor = Monitor{};
            monitor.start();
            for ("\x1b]11;rgb:1234") |byte| try std.testing.expect(monitor.feed(byte, 0) == .pending);
            monitor.poll(wait_ms);
            try std.testing.expect(monitor.takeDeferredByte() == null);
            try std.testing.expect(!monitor.hasPendingInput());

            var out: [32]u8 = undefined;
            var out_len: usize = 0;
            for (typed) |byte| {
                switch (monitor.feed(byte, wait_ms + 10)) {
                    .forward => |forwarded| {
                        @memcpy(out[out_len..][0..forwarded.len], forwarded.slice());
                        out_len += forwarded.len;
                    },
                    else => return error.TestExpectedForward,
                }
            }
            try std.testing.expectEqualStrings(typed, out[0..out_len]);
        }
    }
}

test "theme monitor retains lone Escape across split OSC 5522 packets and anchors background query hold" {
    var monitor = Monitor{};
    monitor.start();

    // A lone ESC is retained across adjacent reads so a fragmented unsolicited
    // OSC 5522 paste event (`\x1b` then `]5522;`) hands off to the clipboard reader.
    try std.testing.expect(monitor.feed(0x1b, 100) == .pending);
    try std.testing.expect(monitor.hasPendingInput());
    for ("]5522") |byte| try std.testing.expect(monitor.feed(byte, 105) == .pending);
    try std.testing.expectEqual(FeedResult.clipboard_packet, monitor.feed(';', 105));
    try std.testing.expect(!monitor.hasPendingInput());

    // Active OSC 11 background query anchors lone-ESC hold absolutely from query start.
    for (dark_response) |byte| _ = monitor.feed(byte, 400);
    try std.testing.expectEqual(WireProbe.fence, monitor.plan(400, .{}).probe);
    for (response_fence) |byte| _ = monitor.feed(byte, 405);
    try std.testing.expectEqual(WireProbe.background, monitor.plan(410, .{}).probe);
    try std.testing.expect(monitor.feed(0x1b, 460) == .pending);
    try std.testing.expect(!monitor.due(410 + response_idle_timeout_ms - 1));
    try std.testing.expect(monitor.due(410 + response_idle_timeout_ms));
}

test "theme monitor tracks DA1 ledger, DECRPM reset on intervening replies, and OscResync abandonment" {
    // DA1 ledger and DECRPM reset on focus-in/out and OscResync.
    var monitor = Monitor{};
    monitor.start();
    monitor.beginDecisionFence();
    try std.testing.expectEqual(@as(u64, 1), monitor.da1_sent);
    try std.testing.expectEqual(@as(?u64, 1), monitor.decision_fence_target);
    try std.testing.expect(monitor.decisionFencePending());

    for ("\x1b[?5522;2$y") |b| _ = monitor.feed(b, 1);
    try std.testing.expect(monitor.decision_fence_decrpm_confirmed);
    for (focus_in_response) |b| _ = monitor.feed(b, 2);
    try std.testing.expect(!monitor.decision_fence_decrpm_confirmed);

    for ("\x1b[?5522;2$y") |b| _ = monitor.feed(b, 3);
    try std.testing.expect(monitor.decision_fence_decrpm_confirmed);
    for (focus_out_response) |b| _ = monitor.feed(b, 4);
    try std.testing.expect(!monitor.decision_fence_decrpm_confirmed);

    for ("\x1b[?5522;2$y") |b| _ = monitor.feed(b, 5);
    try std.testing.expect(monitor.decision_fence_decrpm_confirmed);
    for ("\x1b]11;rgba\x07") |b| _ = monitor.feed(b, 6);
    try std.testing.expect(!monitor.decision_fence_decrpm_confirmed);
    // Clean BEL termination of malformed OSC 11 does not mark abandoned_control_string.
    try std.testing.expectEqual(@as(?AbandonedControlString, null), monitor.takeAbandonedControlString());

    // Bare DA1 without immediately preceding DECRPM does not clear the fence.
    for (response_fence) |b| _ = monitor.feed(b, 7);
    try std.testing.expectEqual(@as(u64, 1), monitor.da1_received);
    try std.testing.expect(monitor.decisionFencePending());

    // Confirmed DECRPM + DA1 clears the fence when target is reached.
    monitor.beginDecisionFence();
    for ("\x1b[?5522;2$y" ++ response_fence) |b| _ = monitor.feed(b, 8);
    try std.testing.expectEqual(@as(u64, 2), monitor.da1_received);
    try std.testing.expect(!monitor.decisionFencePending());

    // Clean ST, CAN, and SUB termination of OscResync leave abandoned_control_string null.
    for ([_][]const u8{ "\x1b\\", "\x18", "\x1a" }) |term| {
        for ("\x1b]11;rgba") |b| _ = monitor.feed(b, 20);
        for (term) |b| _ = monitor.feed(b, 21);
        try std.testing.expect(monitor.osc_resync == .none);
        try std.testing.expectEqual(@as(?AbandonedControlString, null), monitor.takeAbandonedControlString());
    }

    // Stalled malformed burst in OscResync.discarding expires at 75 ms, marks abandoned .osc, and forwards typing.
    for ("\x1b]11;rgba") |b| _ = monitor.feed(b, 100);
    try std.testing.expect(monitor.osc_resync == .discarding);
    try std.testing.expect(!monitor.due(100 + response_idle_timeout_ms - 1));
    try std.testing.expect(monitor.due(100 + response_idle_timeout_ms));
    monitor.poll(100 + response_idle_timeout_ms);
    try std.testing.expect(monitor.osc_resync == .none);
    try std.testing.expectEqual(@as(?AbandonedControlString, .osc), monitor.takeAbandonedControlString());
    const after_resync = switch (monitor.feed('z', 100 + response_idle_timeout_ms + 1)) {
        .forward => |bytes| bytes,
        else => return error.TestExpectedForward,
    };
    try std.testing.expectEqualStrings("z", after_resync.slice());

    // Non-ST ESC inside OscResync marks abandoned .osc and re-feeds the interrupting sequence.
    for ("\x1b]11;rgba\x1b[") |b| _ = monitor.feed(b, 200);
    const arrow = switch (monitor.feed('A', 200)) {
        .forward => |bytes| bytes,
        else => return error.TestExpectedForward,
    };
    try std.testing.expectEqualStrings("\x1b[A", arrow.slice());
    try std.testing.expectEqual(@as(?AbandonedControlString, .osc), monitor.takeAbandonedControlString());

    // 256-byte cap overflow marks abandoned .osc.
    for (osc11_prefix) |b| _ = monitor.feed(b, 300);
    for (0..max_osc11_discard_bytes) |_| _ = monitor.feed('x', 300);
    try std.testing.expect(monitor.osc_resync == .none);
    try std.testing.expectEqual(@as(?AbandonedControlString, .osc), monitor.takeAbandonedControlString());

    // takeInFlightControlStringIntroducer takes ESC ] and leaves ESC [ and OSC 11 untouched.
    for ("\x1b[") |b| _ = monitor.feed(b, 400);
    try std.testing.expectEqual(@as(?bool, null), monitor.takeInFlightControlStringIntroducer());
    monitor.resetCandidate();
    for ("\x1b]11;") |b| _ = monitor.feed(b, 400);
    try std.testing.expectEqual(@as(?bool, null), monitor.takeInFlightControlStringIntroducer());
    monitor.resetCandidate();
    for ("\x1b]") |b| _ = monitor.feed(b, 400);
    monitor.beginDecisionFence();
    monitor.decision_fence_decrpm_confirmed = true;
    try std.testing.expectEqual(@as(?bool, true), monitor.takeInFlightControlStringIntroducer());
    try std.testing.expect(!monitor.hasPendingInput());
    try std.testing.expect(!monitor.decision_fence_decrpm_confirmed);
}

test "stale DA1 does not close a newer fenced probe or mark capabilities unsupported" {
    var monitor = Monitor{};
    monitor.start();
    monitor.configure(.{ .fallback_allowed = true });

    // Dismissed decision fence leaves DA1 #1 in flight.
    monitor.beginDecisionFence();
    monitor.clearDecisionFence();
    try std.testing.expectEqual(@as(u64, 1), monitor.da1_sent);
    try std.testing.expectEqual(@as(u64, 0), monitor.da1_received);

    // Next theme probe sends DA1 #2.
    monitor.holdSchemeRequest();
    monitor.requestManualRefresh();
    const act = monitor.plan(10, .{});
    try std.testing.expectEqual(WireProbe.scheme_and_background, act.probe);
    monitor.noteDa1Sent();
    try std.testing.expectEqual(@as(u64, 2), monitor.da1_sent);

    // Stale DA1 #1 increments da1_received to 1 but must NOT close probe #2 or mark unsupported.
    for (response_fence) |b| _ = monitor.feed(b, 15);
    try std.testing.expectEqual(@as(u64, 1), monitor.da1_received);
    try std.testing.expect(monitor.probe == .awaiting_fence);
    try std.testing.expectEqual(Capability.unknown, monitor.scheme_reports);
    try std.testing.expectEqual(Capability.unknown, monitor.osc11_support);

    // Real OSC 11 and DA1 #2 settle cleanly.
    for ("\x1b]11;rgb:ffff/ffff/ffff\x07") |b| _ = monitor.feed(b, 16);
    for (response_fence) |b| _ = monitor.feed(b, 17);
    try std.testing.expectEqual(@as(u64, 2), monitor.da1_received);
    try std.testing.expect(monitor.probe == .idle);
    try std.testing.expectEqual(Capability.supported, monitor.osc11_support);
    try std.testing.expectEqual(Capability.unsupported, monitor.scheme_reports);
    try std.testing.expect(monitor.takeSettledUpdate().?.light);

    // Paste body during an active probe that times out marks the ledger unknown (fail closed).
    monitor.requestManualRefresh();
    try std.testing.expectEqual(WireProbe.background, monitor.plan(100, .{}).probe);
    monitor.noteDa1Sent();
    monitor.notePasteBodyByte();
    monitor.poll(100 + background_response_timeout_ms);
    try std.testing.expect(monitor.da1_ledger_unknown);

    // While ledger is unknown, DA1 does not prematurely close a probe or mark unsupported.
    monitor.requestManualRefresh();
    try std.testing.expectEqual(WireProbe.background, monitor.plan(2_000, .{}).probe);
    monitor.noteDa1Sent();
    for (response_fence) |b| _ = monitor.feed(b, 2_005);
    try std.testing.expect(monitor.probe == .awaiting_fence);
    try std.testing.expectEqual(Capability.supported, monitor.osc11_support);
}

test "no-DA1 periodic rearm without fallback, tmux own-bg rearm, and manual refresh under own_background" {
    // Periodic rearm stays DA1-free when fallback is disabled.
    var m1 = Monitor{};
    m1.start();
    m1.configure(.{ .fallback_allowed = false });
    m1.rearm.schedule(0);
    const rearm1 = m1.plan(mode_rearm.interval_ms, .{});
    try std.testing.expectEqual(WireProbe.rearm, rearm1.probe);
    try std.testing.expect(m1.probe == .idle);

    // Held scheme request under tmux own_background (include_996 == false) emits rearm without DA1.
    var m2 = Monitor{};
    m2.start();
    m2.configure(.{ .report_follows_background = true, .fallback_allowed = true });
    m2.noteOwnBackground(true);
    m2.holdSchemeRequest();
    const rearm2 = m2.plan(10, .{});
    try std.testing.expectEqual(WireProbe.rearm, rearm2.probe);
    try std.testing.expect(!rearm2.include_scheme_query);

    // Manual refresh queued while own_background is false settles without leaving
    // pending.probe stuck once own_background turns true before plan() runs.
    m2.noteOwnBackground(false);
    m2.requestManualRefresh();
    try std.testing.expectEqual(PendingProbe.manual_refresh, m2.pending.probe);
    m2.noteOwnBackground(true);
    try std.testing.expectEqual(WireProbe.none, m2.plan(20, .{}).probe);
    try std.testing.expectEqual(PendingProbe.none, m2.pending.probe);

    // When da1_ledger_unknown is true, answered OSC 11 and 2-step drain fences still
    // make progress on DA1 while bare DA1 never marks capabilities unsupported.
    var m3 = Monitor{};
    m3.start();
    m3.configure(.{ .fallback_allowed = true });
    m3.osc11_support = .supported;
    m3.scheme_reports = .supported;
    m3.noteDa1WriteUncertain();
    for (light_response) |b| _ = m3.feed(b, 10);
    try std.testing.expectEqual(WireProbe.fence, m3.plan(11, .{}).probe);
    m3.noteDa1Sent();
    for (response_fence) |b| _ = m3.feed(b, 12);
    try std.testing.expectEqual(WireProbe.background, m3.plan(13, .{}).probe);
    m3.noteDa1Sent();
    for ("\x1b]11;rgb:ffff/ffff/ffff\x07" ++ response_fence) |b| _ = m3.feed(b, 14);
    try std.testing.expect(m3.takeSettledUpdate().?.light);

    // Permanent DA1 lag settles an answered probe at timeout once an unmatched DA1 was seen.
    var m4 = Monitor{};
    m4.start();
    m4.configure(.{ .fallback_allowed = true });
    m4.osc11_support = .supported;
    m4.noteDa1Sent(); // Permanently lost earlier DA1 #1.
    m4.requestManualRefresh();
    try std.testing.expectEqual(WireProbe.background, m4.plan(50, .{}).probe);
    m4.noteDa1Sent(); // DA1 #2 (target = 2).
    for ("\x1b]11;rgb:0000/0000/0000\x07" ++ response_fence) |b| _ = m4.feed(b, 55);
    try std.testing.expectEqual(@as(?ThemeUpdate, null), m4.takeSettledUpdate());
    m4.poll(50 + background_response_timeout_ms);
    try std.testing.expect(!m4.takeSettledUpdate().?.light);
}
