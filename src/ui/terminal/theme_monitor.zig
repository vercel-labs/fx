const std = @import("std");
const builtin = @import("builtin");
const clipboard_protocol = @import("clipboard_protocol.zig");
const cursor_probe = @import("cursor_probe.zig");
const debug_trace = @import("../../core/shared/debug_trace.zig");
const image_protocol = @import("image_protocol.zig");
const io_mod = @import("../../core/shared/io.zig");
const mode_rearm = @import("mode_rearm.zig");
const theme_protocol = @import("theme_protocol.zig");

// OSC 11 shares Escape's prefix: allow fragmented replies without imposing
// the cursor probe's full 100 ms delay on a standalone Escape key.
const response_idle_timeout_ms: i64 = 75;
/// How long a read waits for the terminal's answers to its fence and to its
/// background query. Every terminal answers the fence (DA1), and a read
/// ends at its answers, so this bounds a terminal that answers nothing, or
/// one whose link is slow: it must be long next to a slow link's round
/// trip, as the theme reads model takes it to be
/// (`tests/tla/theme/ThemeReads.tla` Deadline). A terminal that ignores the
/// query waits it out, as the report its scheme request asks for comes
/// after the fence.
const background_response_timeout_ms: i64 = 1_000;
/// Hard absolute cap on progress-extended expected-reply holds from the time a
/// query is sent (`RULES.md` A4, RULES D9). 15 s provides 1.5x headroom over a
/// worst-case all-split launch (2-byte chunks at 500 ms gaps across CPR1,
/// CPR2, OSC 11, and DA1 ≈ 10.0 s) while guaranteeing a broken terminal cannot
/// hold input indefinitely.
const max_expected_reply_hold_ms: i64 = 15_000;
/// Window after a lone `ESC` timed out while an OSC 11 query remains
/// unanswered during which a following `]` may be byte 2 of a 1-byte dribbled
/// OSC 11 reply (`ESC` ... `]` `1` `1` `;`). Strictly <= 1 s so normal user
/// `Esc` followed >1 s later by `]` is never delayed.
const osc11_post_lone_esc_window_ms: i64 = 1_000;
/// Short hold on a post-lone-`ESC` `]` or post-introducer `'1'`/`'11'` waiting
/// for the next OSC 11 header byte (`1`, `1`, `;`) to prove or disprove a
/// dribbled OSC 11 reply (`d1_900` = 900 ms, `d2_1500` = 1500 ms).
const osc11_synthetic_header_hold_ms: i64 = 1_650;
/// Bounded window after an OSC 11 hold hits its 15 s hard cap to absorb only
/// the final trailing OSC 11 payload/ST bytes (`0000\x1b\\`) without letting
/// them cancel a decision prompt or leak into the composer.
const osc11_post_cap_tail_window_ms: i64 = 10_000;
/// How long a guess waits for a color-scheme report while fx asks nothing,
/// as the terminal shows fx's background. Only a terminal with DEC mode
/// 2031 sends one, so most terminals never answer, and this wait delays
/// the guess.
const report_timeout_ms: i64 = 200;
/// The WebAssembly hosts never ask the terminal for the clipboard, so their
/// monitor does not look for its replies.
const clipboard_replies = builtin.target.os.tag != .wasi;
const da1_probe_snapshot_capacity: u8 = 32;

const max_candidate_bytes = 64;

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
    /// Number of leading bytes in `storage` that were held in `candidate` from
    /// an earlier read (`buffered_started_ms`), before the current incoming byte.
    buffered_len: u8 = 0,
    buffered_started_ms: i64 = 0,
    /// Number of leading bytes in `storage[0..len]` that were held across a
    /// read boundary or >= 30 ms gap before a rejecting byte triggered
    /// forwarding (`RULES.md` D9, RULES S1).
    held_prefix_len: u8 = 0,
    held_across_gap: bool = false,
    /// Number of leading bytes in `slice()` that were released from an
    /// expected-reply hold (`theme_monitor`). Callers pass `from_reply_hold =
    /// index < replay_prefix_len` into `handleTerminalInputByteWithReplay` so
    /// released fragments carry untrusted provenance while any fresh disproving
    /// user byte at `index >= replay_prefix_len` stays trusted (`RULES.md` A4, RULES S1).
    replay_prefix_len: u8 = 0,

    pub fn slice(self: *const ForwardBytes) []const u8 {
        return self.storage[0..self.len];
    }

    pub fn arrivalMsAt(self: *const ForwardBytes, index: usize, now_ms: i64) i64 {
        return if (index < self.buffered_len) self.buffered_started_ms else now_ms;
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

pub const QueryRequest = enum {
    response_fence,
    background,
};

const BackgroundQuery = struct {
    started_ms: i64,
    deadline_ms: i64,
    background: ?ThemeUpdate = null,
    from_launch_probe: bool = false,
    background_answered: bool = false,
};

const QueryState = union(enum) {
    idle,
    awaiting_response_fence: i64,
    background_ready,
    awaiting_background: BackgroundQuery,
    /// fx asks nothing, as the terminal shows its background, and a guess
    /// (`unanswered_light`) waits until this deadline for a report.
    awaiting_report: i64,
};

/// What `startBackgroundRead` asks of the caller.
const BackgroundRead = enum {
    /// The monitor is not started: nothing reads the terminal.
    not_started,
    /// Write the background query now (`theme_background_query_with_fence`).
    write_query,
    /// A read already waits; nothing to write.
    waiting,
};

const AbandonedControlString = enum { osc, st };

pub const Monitor = struct {
    enabled: bool = false,
    candidate: [max_candidate_bytes]u8 = undefined,
    candidate_len: u8 = 0,
    candidate_started_ms: i64 = 0,
    candidate_deadline_ms: i64 = 0,
    candidate_held_across_gap: bool = false,
    deferred: [max_candidate_bytes]u8 = undefined,
    deferred_start: u8 = 0,
    deferred_len: u8 = 0,
    deferred_started_ms: i64 = 0,
    deferred_input_in_flight: bool = false,
    deferred_from_reply_hold: bool = false,
    deferred_in_flight_from_reply_hold: bool = false,
    /// Sliding progress deadline and hard cap for an outstanding or late
    /// OSC 11 background query (`RULES.md` A4, RULES S1). `osc11_unanswered`
    /// clears only when OSC 11 itself answers or the cap expires — never early
    /// on DA1 alone.
    expected_osc11_deadline_ms: i64 = 0,
    expected_osc11_cap_ms: i64 = 0,
    osc11_unanswered: bool = false,
    /// Timestamp when a lone `ESC` timed out while `osc11_unanswered` was true,
    /// allowing a 1-byte dribbled `]` within `osc11_post_lone_esc_window_ms` to
    /// rejoin OSC 11 detection without delaying normal user `Esc` latency.
    osc11_lone_esc_at_ms: ?i64 = null,
    /// True once an `ESC ]` introducer (or post-lone-`ESC` `]`) was seen while
    /// `osc11_unanswered` remained true, so concurrent user input between
    /// `ESC ]` and `11;rgb:...` cannot blind the monitor to the arriving `11;`.
    osc11_introducer_seen: bool = false,
    /// Number of leading bytes in `candidate` (`0`, `1` for `\x1b`, or `2` for
    /// `\x1b]`) that were synthesized to rejoin a dribbled OSC 11 reply after
    /// earlier bytes flushed (so any release forwards only `candidate[prefix..]`,
    /// never duplicating bytes).
    candidate_synthetic_prefix_len: u8 = 0,
    /// True while the currently buffered candidate was held for an expected
    /// reply window so any release carries untrusted replay provenance.
    candidate_held_for_expected_reply: bool = false,
    /// Sliding progress deadline and hard cap for an outstanding DA1 / DECRPM /
    /// color-scheme query (`RULES.md` A4).
    expected_da1_deadline_ms: i64 = 0,
    expected_da1_cap_ms: i64 = 0,
    expected_report_deadline_ms: i64 = 0,
    /// Bounded tail-discard window after a confirmed OSC 11 reply hits its 15 s
    /// hard cap so trailing payload/ST bytes (`0000\x1b\\`) are absorbed
    /// without blocking non-OSC11 user keys (`z`, arrows, etc.).
    osc11_tail_discard_until_ms: i64 = 0,
    osc11_tail_saw_esc: bool = false,
    /// Tracks `0x1b` while an abandoned control string is awaiting BEL/ST on
    /// the composer so a real ST terminator clears provenance cleanly.
    abandoned_saw_esc: bool = false,
    /// True after a private CSI reply prefix (`\x1b[?...` such as DA1/DECRPM)
    /// timed out without its final byte (`0x40..0x7E`), persisting across
    /// composer-to-decision transitions so a late `";22c"` tail enters
    /// fail-closed `orphan_csi` instead of approving a later prompt (`RULES.md` S1).
    abandoned_private_csi: bool = false,
    /// Same fail-closed provenance as `abandoned_private_csi`, scoped strictly
    /// to a tagged private DECXCPR prefix deferred while `cursor_probe` was
    /// waiting so completing that reply later clears only its own marker without
    /// discarding an unrelated stalled DA1/DECRPM/DEC-2031 prefix (`RULES.md` S1).
    abandoned_private_csi_from_cursor_probe: bool = false,
    /// Latched while an expected OSC 11 reply (`\x1b]1...`) or post-cap tail is
    /// actively holding bytes so a focused decision/auth surface blocks
    /// affirmative submits until the reply completes cleanly (uncorrupted
    /// equal-channel RGB) or the user navigates with an arrow key (`RULES.md` D9, RULES S1).
    osc11_filter_held_byte: bool = false,
    /// Latched when a sticky drop occurs in `theme_monitor` (malformed/aborted
    /// OSC 11 or non-clean post-cap tail) so the host permanently latches
    /// `decision_dropped_input_guard` until trusted arrow navigation or surface
    /// closure.
    osc11_filter_sticky_drop: bool = false,
    /// Latched when a complete, uncorrupted equal-channel OSC 11 reply
    /// (`rgb:R/G/B` with `r.len == g.len == b.len`) finished without dropping
    /// user input, allowing the transient `osc11_active_decision_guard` to
    /// clear cleanly while keeping any sticky `decision_dropped_input_guard`.
    osc11_clean_reply_completed: bool = false,
    /// True after forwarding `ESC [` out of an active OSC 11 dribble so the
    /// remaining CSI bytes (e.g. `B` of Down arrow `ESC [ B`, which is also
    /// hex) pass straight through until the CSI final byte `0x40..0x7E`.
    osc11_passthrough_csi: bool = false,
    query_state: QueryState = .idle,
    theme_dirty: bool = false,
    notification_light: ?bool = null,
    /// The mode a `startBackgroundRead` settles when the terminal answers
    /// neither its query nor with a report.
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
    /// candidate (`osc11_idle_timeout`, `escape_inside_reply`, or
    /// `dropBrokenClipboardStart`) so a focused decision/auth surface can
    /// transition the decoder into orphan discard after any interrupting
    /// complete sequence finishes (RULES A4, RULES S1).
    abandoned_control_string: ?AbandonedControlString = null,
    /// A clipboard request is open, so more reply starts are held
    /// (`clipboard_protocol.holdsReplyStart`). The input loop sets it before
    /// each byte (`expectClipboardReply`).
    /// Set whenever `holdsDecisionFenceCsiCandidate()` drops an incomplete CSI
    /// prefix because a fresh `0x1b` arrived (such as DECRPM/DA1 interrupting
    /// a held `ESC [ ?...` while a decision fence is pending, `RULES.md` D9,
    /// RULES S1). Consumed by `adoptAbandonedControlString` to latch the sticky
    /// `decision_dropped_input_guard`.
    dropped_decision_fence_csi: bool = false,
    /// Monotonic process-wide DA1 (`CSI c`) ledger (single owner, RULES A4, RULES S1).
    /// `da1_sent` increments only after a write containing a DA1 query succeeds
    /// and is NEVER decremented on query timeouts. `da1_received` increments on
    /// each consumed DA1 reply while `da1_received < da1_sent` (stale replies
    /// arriving at ledger 0 never underflow).
    da1_sent: u64 = 0,
    da1_received: u64 = 0,
    /// Session's canonical DA1 reply learned from a single-read, whole-read,
    /// grammar-valid DA1 reply up to `max_candidate_bytes` (e.g. `\x1b[?62;22c` at
    /// launch). Once learned, it is never overwritten for the session. On a
    /// focused decision/auth surface, any DA1 that spans a read boundary/gap OR
    /// deviates from this baseline (or arrives before a baseline is known)
    /// latches the sticky guard (`RULES.md` D9, RULES S1).
    canonical_da1: [max_candidate_bytes]u8 = undefined,
    canonical_da1_len: u8 = 0,
    /// Candidate baseline captured within the current read delivery; promoted
    /// to `canonical_da1` at `noteDeliveryEnd()` only if the entire read
    /// contained zero forwarded (non-reply/user) bytes.
    pending_canonical_da1: [max_candidate_bytes]u8 = undefined,
    pending_canonical_da1_len: u8 = 0,
    read_had_forwarded_byte: bool = false,
    da1_trusted_pending_on_decision: bool = false,
    /// True once non-decision (composer) user input has been forwarded in this
    /// session, distinguishing a launch-resumed decision surface (`fx -c` /
    /// `--resume`, where no composer input preceded frame 1) from an approval
    /// opened after user typing when launch DA1 was suppressed (`RULES.md` S1).
    saw_composer_input: bool = false,
    /// Wall-clock expiry timestamp recorded by `recordDa1SentWithProbeSnapshot`
    /// (for callers like `beginDecisionFenceWithProbes` that do not take an injected
    /// `now_ms`) so `hasOutstandingDa1` stays accurate without polluting
    /// injected-clock `expected_da1_deadline_ms` (`RULES.md` A4, RULES D9).
    da1_wall_deadline_ms: i64 = 0,
    /// Set if any write containing a DA1 query failed or was partial/cut so the
    /// exact number of terminal-received DA1 queries is unknown (fail closed).
    da1_ledger_unknown: bool = false,
    /// Target `da1_sent` position for the active decision/auth surface's
    /// mode-5522 fence (requires DECRPM confirmation + DA1), or null when none
    /// is pending.
    decision_fence_target: ?u64 = null,
    /// Target `da1_sent` position for the active decision/auth surface's CPR
    /// drain fence (armed only when a cursor probe ran since the last cleared
    /// fence, and cleared by the DA1 ledger alone, `RULES.md` S1).
    cpr_fence_target: ?u64 = null,
    /// Target `da1_sent` position carried over to the composer when an untrusted
    /// `Esc` cancels a decision surface while `cpr_fence_target` is still
    /// unanswered, so late CPR tail fragments (`21;1R`, `[21;1R`) are absorbed
    /// instead of leaking into the composer draft (`RULES.md` S1, RULES D9).
    composer_cpr_drain_target: ?u64 = null,
    /// True once a CPR drain fence was armed for the active decision surface
    /// (so an uncertain DA1 write fails closed only when a probe actually ran).
    cpr_fence_armed: bool = false,
    /// FIFO ring buffer of `cursor_probe.probes_started` snapshots recorded
    /// when each in-flight DA1 (`CSI c`) was written. Receiving DA1 `k`
    /// advances `fenced_cursor_probes` strictly to `snapshot_k`, never to the
    /// live `probes_started`, so an older startup/theme DA1 reply can never
    /// mark a later cursor probe as drained (`RULES.md` A4, RULES S1).
    da1_probe_snapshots: [da1_probe_snapshot_capacity]u64 = @splat(0),
    da1_probe_snapshot_head: u8 = 0,
    da1_probe_snapshot_len: u8 = 0,
    /// Highest `cursor_probe.probes_started` snapshot proven drained by a DA1
    /// reply whose query was written after those probes.
    fenced_cursor_probes: u64 = 0,
    /// True when the immediately preceding reply before the fence DA1 was a
    /// DECRPM for mode 5522 reporting reset (`Ps=2`) or unrecognized (`Ps=0`),
    /// tagging our fence reply against stale external DA1 replies (RULES S1).
    decision_fence_decrpm_confirmed: bool = false,
    clipboard_reply_expected: bool = false,
    private_cursor_reply_expected: bool = false,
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
    /// A switch out of a pin during a paste or the native clear probe held
    /// its notifications and color-scheme request (`holdSchemeRequest`).
    scheme_request_held: bool = false,
    /// A switch during a hold left its read to the loop, which has not
    /// started it, so the mark stays when an earlier read ends
    /// (`tests/tla/theme/ThemeReads.tla` ReadDone).
    read_held: bool = false,
    /// A frame kept the terminal's background for a read
    /// (`noteBackgroundKept`), so the theme's still owes the terminal.
    background_kept: bool = false,
    /// A complete primary device attributes fence was consumed since the last
    /// `takeResponseFence` call.
    saw_response_fence: bool = false,
    /// True once a DEC mode 2031 color-scheme report (`CSI ? 997 n`) arrived,
    /// so the macOS Terminal.app appearance watcher is unnecessary.
    saw_color_scheme_report: bool = false,
    /// Lazily loaded CoreFoundation observer for `Apple_Terminal` on macOS.
    appearance_watcher: MacosAppearanceWatcher = .{},

    pub fn deinit(self: *Monitor) void {
        self.appearance_watcher.deinit();
    }

    pub fn start(self: *Monitor) void {
        self.enabled = true;
    }

    /// Polls macOS `AppleInterfaceThemeChangedNotification` (for local
    /// `Apple_Terminal` windows, which ignore DEC mode 2031) and queues an
    /// `OSC 11` refresh when it fires.
    pub fn pollSystemAppearance(self: *Monitor) void {
        if (!self.enabled) return;
        if (self.saw_color_scheme_report) {
            self.appearance_watcher.disable();
            return;
        }
        if (!self.appearance_watcher.isActive() and self.query_state != .idle) return;
        if (self.appearance_watcher.poll()) {
            debug_trace.logf("theme", "theme_system_appearance_changed", .{});
            self.noteSystemAppearanceChanged();
        }
    }

    fn noteSystemAppearanceChanged(self: *Monitor) void {
        if (!self.enabled or self.own_background) return;
        self.theme_dirty = true;
    }

    /// Makes the next `takeRearmRequest` due at once, such as after a
    /// job-control resume, whose terminal restore turned mode 2031 off.
    pub fn requestRearm(self: *Monitor) void {
        self.rearm.requestNow();
    }

    /// Notes that a switch held its notifications and color-scheme request
    /// while fx could not write. The loop sends them before the read the
    /// switch left to it, and a guess waits until then, so it never settles
    /// before their report (`tests/tla/theme/ThemeReads.tla` GuessLast).
    pub fn holdSchemeRequest(self: *Monitor) void {
        self.scheme_request_held = true;
    }

    /// Whether the loop should now send the notifications and the
    /// color-scheme request a switch held, once.
    pub fn takeHeldSchemeRequest(self: *Monitor) bool {
        if (!self.enabled) return false;
        switch (self.query_state) {
            .awaiting_background => |query| if (query.from_launch_probe) return false,
            else => {},
        }
        const held = self.scheme_request_held;
        self.scheme_request_held = false;
        return held;
    }

    /// Returns true when fx should turn theme notifications on again and ask
    /// for the color scheme. A theme change fx missed while the mode was off
    /// then settles; when nothing changed, the answer settles to the current
    /// theme and fx redraws nothing. It waits while a theme query is in flight
    /// or a notification still waits for its query, because that refresh
    /// already reads the current theme.
    pub fn takeRearmRequest(self: *Monitor, now_ms: i64) bool {
        if (!self.enabled) return false;
        if (self.reportIsOwnEcho()) return false;
        if (!self.rearm.due(now_ms)) return false;
        if (self.theme_dirty or self.query_state != .idle) return false;
        self.rearm.schedule(now_ms);
        self.expected_report_deadline_ms = io_mod.addMillis(now_ms, background_response_timeout_ms);
        return true;
    }

    /// Records whether the terminal holds the background fx gave it, as the
    /// committed shadow says. While it does, fx asks the terminal nothing and
    /// takes a light or dark flip from the color-scheme report alone, or,
    /// when the report follows the background, drops it. A query sent before
    /// fx set its own reads the terminal's own background, since the
    /// terminal answers in order, so its reply still counts. Once fx gives
    /// the background back, it reads the terminal's own again
    /// (`tests/tla/theme/TerminalColors.tla` NoOwnEcho, Follows).
    pub fn noteOwnBackground(self: *Monitor, owned: bool) void {
        if (self.own_background and !owned) {
            self.theme_dirty = true;
            // A guess waited for a report only because fx could not ask.
            if (self.query_state == .awaiting_report) self.query_state = .idle;
        }
        self.own_background = owned;
    }

    /// Reads the terminal's background now, as a switch out of a pinned
    /// theme does (`app_render_runtime.zig` `watchTerminalMode`). The caller
    /// writes the query at once, before a frame can give the terminal fx's
    /// own background, so the terminal answers with its own: it answers in
    /// order (`tests/tla/theme/TerminalColors.tla` ReadOnSwitch). The reply
    /// settles as an update, and so does a color-scheme report. When the
    /// read ends at its deadline with neither, `unanswered` settles instead,
    /// as startup takes `COLORFGBG` when its probe gets no answer; null
    /// leaves no update. While the terminal already shows fx's background fx
    /// asks nothing, and `unanswered` waits the same deadline for a report.
    /// When the caller may not write now (`may_ask` false), as during a
    /// paste, whose bytes a reply would split, the read waits for the loop's
    /// next query (`takeQueryRequest`).
    pub fn startBackgroundRead(self: *Monitor, unanswered: ?bool, may_ask: bool, now_ms: i64) BackgroundRead {
        if (!self.enabled) return .not_started;
        self.unanswered_light = unanswered;
        if (!may_ask) {
            self.theme_dirty = true;
            self.read_held = true;
            return .waiting;
        }
        // A read that is out answers this one too. Its fence still flushes
        // the replies ahead of it, and a report that came while it waits is
        // newer than its reply (`finishResponseFence`), so the mark stays.
        switch (self.query_state) {
            .awaiting_background, .awaiting_response_fence => return .waiting,
            .idle, .background_ready, .awaiting_report => {},
        }
        // A waiting report takes this read's answer, as it takes any read's,
        // and so does a read a hold left to the loop.
        self.theme_dirty = false;
        self.read_held = false;
        if (self.own_background) {
            self.query_state = .{ .awaiting_report = io_mod.addMillis(now_ms, report_timeout_ms) };
            return .waiting;
        }
        const deadline_ms = io_mod.addMillis(now_ms, background_response_timeout_ms);
        self.armExpectedOsc11AndDa1(now_ms);
        self.query_state = .{ .awaiting_background = .{
            .started_ms = now_ms,
            .deadline_ms = deadline_ms,
        } };
        return .write_query;
    }

    /// Records that interactive startup already wrote
    /// `theme_background_query_with_fence` before the event loop began, so the
    /// monitor owns its OSC 11 reply and DA1 fence without writing a second
    /// query or blocking the first frame (`RULES.md` H3).
    pub fn noteLaunchBackgroundQuerySent(self: *Monitor, unanswered: ?bool, now_ms: i64) void {
        self.noteDa1Sent();
        if (!self.enabled) return;
        self.armExpectedOsc11AndDa1(now_ms);
        self.unanswered_light = unanswered;
        const deadline_ms = io_mod.addMillis(now_ms, background_response_timeout_ms);
        self.query_state = .{ .awaiting_background = .{
            .started_ms = now_ms,
            .deadline_ms = deadline_ms,
            .from_launch_probe = true,
        } };
    }

    /// Records that interactive startup sent a standalone launch DA1 query
    /// (for example when a pinned theme skips the OSC 11 background probe).
    pub fn noteLaunchDa1Sent(self: *Monitor, now_ms: i64) void {
        self.noteDa1Sent();
        if (self.enabled) self.armExpectedDa1(now_ms);
    }

    fn armExpectedOsc11AndDa1(self: *Monitor, now_ms: i64) void {
        const deadline_ms = io_mod.addMillis(now_ms, background_response_timeout_ms);
        const cap_ms = io_mod.addMillis(now_ms, max_expected_reply_hold_ms);
        self.expected_osc11_deadline_ms = @max(self.expected_osc11_deadline_ms, deadline_ms);
        self.expected_osc11_cap_ms = @max(self.expected_osc11_cap_ms, cap_ms);
        self.osc11_unanswered = true;
        self.osc11_lone_esc_at_ms = null;
        self.osc11_introducer_seen = false;
        self.osc11_tail_discard_until_ms = 0;
        self.osc11_tail_saw_esc = false;
        self.armExpectedDa1(now_ms);
    }

    fn armExpectedDa1(self: *Monitor, now_ms: i64) void {
        const deadline_ms = io_mod.addMillis(now_ms, background_response_timeout_ms);
        const cap_ms = io_mod.addMillis(now_ms, max_expected_reply_hold_ms);
        self.expected_da1_deadline_ms = @max(self.expected_da1_deadline_ms, deadline_ms);
        self.expected_da1_cap_ms = @max(self.expected_da1_cap_ms, cap_ms);
    }

    /// Records forward progress on the terminal's reply stream (an earlier
    /// reply in wire order such as a launch/resize CPR, or a continuing chunk
    /// of an expected theme/fence reply). Extends active expected-reply hold
    /// windows from `now_ms`, strictly bounded by each query's 15 s hard cap
    /// (`RULES.md` A4, RULES D9).
    pub fn noteReplyStreamProgress(self: *Monitor, now_ms: i64) void {
        if (!self.enabled) return;
        const next = io_mod.addMillis(now_ms, background_response_timeout_ms);
        if (self.osc11_unanswered and now_ms < self.expected_osc11_deadline_ms and now_ms < self.expected_osc11_cap_ms) {
            self.expected_osc11_deadline_ms = @min(
                self.expected_osc11_cap_ms,
                @max(self.expected_osc11_deadline_ms, next),
            );
        }
        if (self.expected_da1_deadline_ms > 0 and now_ms < self.expected_da1_deadline_ms and now_ms < self.expected_da1_cap_ms) {
            if (self.da1_received < self.da1_sent or self.query_state == .awaiting_response_fence or self.query_state == .awaiting_background) {
                self.expected_da1_deadline_ms = @min(
                    self.expected_da1_cap_ms,
                    @max(self.expected_da1_deadline_ms, next),
                );
            }
        }
    }

    /// Returns true once after a complete DA1 response fence was consumed.
    pub fn takeResponseFence(self: *Monitor) bool {
        const saw = self.saw_response_fence;
        self.saw_response_fence = false;
        return saw;
    }

    /// Whether a frame must keep the background the terminal has, not give
    /// it the theme's: a read of the terminal's own background is owed, and
    /// its query is not out yet, as while a paste or the native clear probe
    /// holds a switch's read and then its fence. The terminal answers in
    /// order, so once the query is out a frame may give it fx's background
    /// (`tests/tla/theme/ThemeReads.tla` FrameBg, ReadsTerminal). A mark
    /// set while the query is out, as when fx gives its background back or
    /// a held switch comes, owes a second read: `finishResponseFence` can
    /// drop the reply, and the loop asks again. While the terminal already
    /// shows fx's background, fx asks it nothing.
    pub fn keepsTerminalBackground(self: *const Monitor) bool {
        if (!self.enabled or self.own_background) return false;
        return switch (self.query_state) {
            .idle, .awaiting_background => self.theme_dirty,
            .awaiting_response_fence, .background_ready => true,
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
    /// longer needs it, its query out or the read over, so fx owes the
    /// terminal a frame with the theme's background. True once for each
    /// time a frame kept it: a read whose answer changes nothing redraws
    /// nothing on its own. The caller asks only once no hold keeps theme
    /// writes.
    pub fn takeBackgroundRelease(self: *Monitor) bool {
        if (!self.background_kept or self.keepsTerminalBackground()) return false;
        self.background_kept = false;
        return true;
    }

    fn reportIsOwnEcho(self: *const Monitor) bool {
        return self.own_background and self.report_follows_background;
    }

    /// While the terminal has fx's background, settles a waiting report
    /// without an OSC 11 query. A guess with no report waits until the
    /// read's deadline for one, since the report may still answer. False
    /// when fx may ask.
    fn settleWithoutAsking(self: *Monitor, now_ms: i64) bool {
        if (!self.own_background) return false;
        self.read_held = false;
        if (self.notification_light == null and self.unanswered_light != null) {
            self.theme_dirty = false;
            self.query_state = .{ .awaiting_report = io_mod.addMillis(now_ms, report_timeout_ms) };
            return true;
        }
        self.settleNotificationFallback();
        return true;
    }

    pub fn hasPendingInput(self: *const Monitor) bool {
        return self.candidate_len > 0 or
            self.deferred_start < self.deferred_len or
            self.deferred_input_in_flight;
    }

    pub fn ownsInput(self: *const Monitor) bool {
        if (!self.enabled) return false;
        if (self.hasPendingInput()) return true;
        return switch (self.query_state) {
            .awaiting_response_fence, .awaiting_background => true,
            .idle, .background_ready, .awaiting_report => false,
        };
    }

    pub fn noteComposerUserInput(self: *Monitor) void {
        self.saw_composer_input = true;
    }

    /// Marks that the current read delivery contained at least one byte that
    /// passed upstream reply owners (`theme_monitor`, `launch_cursor`,
    /// `cursor_probe`) into `terminal_action_decoder`, so any DA1 seen in the
    /// same read cannot establish the session DA1 baseline (`RULES.md` S1).
    pub fn noteReadHadNonReplyByte(self: *Monitor) void {
        self.read_had_forwarded_byte = true;
        self.pending_canonical_da1_len = 0;
        if (self.da1_trusted_pending_on_decision) {
            self.osc11_filter_sticky_drop = true;
            self.da1_trusted_pending_on_decision = false;
        }
    }

    pub fn canonicalDa1(self: *const Monitor) []const u8 {
        return self.canonical_da1[0..self.canonical_da1_len];
    }

    /// Whether an unanswered OSC 11 background query is still within its
    /// response window (`RULES.md` A4, RULES D9). Shares one source of truth
    /// (`osc11_unanswered` + `expected_osc11_deadline_ms`) with split-reply holding.
    pub fn hasOutstandingOsc11(self: *const Monitor, now_ms: i64) bool {
        return self.enabled and
            self.osc11_unanswered and
            self.expected_osc11_deadline_ms != 0 and
            now_ms < self.expected_osc11_deadline_ms;
    }

    /// Whether at least one unanswered DA1 query is still within its response
    /// window (`RULES.md` A4, RULES D9). Shares one source of truth
    /// (`da1_received < da1_sent` + `expected_da1_deadline_ms`) with split-reply holding.
    pub fn hasOutstandingDa1(self: *const Monitor, now_ms: i64) bool {
        const deadline = @max(self.expected_da1_deadline_ms, self.da1_wall_deadline_ms);
        return self.enabled and
            self.da1_received < self.da1_sent and
            deadline != 0 and
            now_ms < deadline;
    }

    /// Whether a DEC-2031 color-scheme report is currently awaited and within
    /// its deadline (`RULES.md` A4, RULES D9).
    pub fn hasOutstandingColorSchemeReport(self: *const Monitor, now_ms: i64) bool {
        if (!self.enabled) return false;
        return switch (self.query_state) {
            .awaiting_report => |deadline_ms| now_ms < deadline_ms,
            else => false,
        };
    }

    /// Records that a late OSC 11 reply arriving mid-paste satisfied the
    /// outstanding OSC 11 query so subsequent pasted bytes stay untouched.
    pub fn noteLateOsc11Consumed(self: *Monitor) void {
        self.expected_osc11_deadline_ms = 0;
        self.expected_osc11_cap_ms = 0;
        self.osc11_unanswered = false;
        self.osc11_lone_esc_at_ms = null;
        self.osc11_introducer_seen = false;
        self.abandoned_control_string = null;
        self.abandoned_saw_esc = false;
        self.clearOsc11TailState();
    }

    /// Records that a late DA1 reply arriving mid-paste satisfied one
    /// outstanding DA1 query in the monotonic ledger.
    pub fn noteLateDa1Consumed(self: *Monitor) void {
        if (self.da1_received < self.da1_sent) {
            self.da1_received += 1;
            if (self.da1_probe_snapshot_len > 0) {
                const snapshot = self.da1_probe_snapshots[self.da1_probe_snapshot_head];
                self.da1_probe_snapshot_head = @intCast((@as(usize, self.da1_probe_snapshot_head) + 1) % da1_probe_snapshot_capacity);
                self.da1_probe_snapshot_len -= 1;
                if (!self.da1_ledger_unknown) {
                    self.fenced_cursor_probes = @max(self.fenced_cursor_probes, snapshot);
                }
            }
        }
        if (self.da1_received >= self.da1_sent) {
            self.expected_da1_deadline_ms = 0;
            self.expected_da1_cap_ms = 0;
            self.da1_wall_deadline_ms = 0;
        }
    }

    /// Records that a late DEC-2031 color-scheme report arriving mid-paste
    /// satisfied `.awaiting_report`.
    pub fn noteLateColorSchemeReportConsumed(self: *Monitor) void {
        if (self.query_state == .awaiting_report) {
            self.settleNotificationFallback();
        }
    }

    /// Whether an OSC 11 background query is currently in flight whose reply
    /// arrives as a control string (`ESC ] 11 ; ...`). Stays true for a
    /// non-blocking launch OSC 11 query until its reply, DA1 fence, or deadline
    /// arrives, and false once OSC 11 has already been answered.
    pub fn expectsControlStringReply(self: *const Monitor) bool {
        if (!self.enabled) return false;
        return switch (self.query_state) {
            .awaiting_background => |query| !query.background_answered,
            else => false,
        };
    }

    /// Deadline for holding a lone `0x1b` candidate: keeps `response_idle_timeout_ms`
    /// (75 ms) so fragmented mouse, arrow, function, DA1/DECRPM/CPR, and OSC 11
    /// introducers pair cleanly, while an active OSC 11 background query still
    /// anchors the hold absolutely from when the query was sent so stale queries
    /// cannot extend a user Esc press. Original arrival timestamps are preserved
    /// across handoffs so `terminal_action_decoder` enforces the 30 ms
    /// non-introducer pairing cutoff independently of this quiet hold (RULES A4).
    fn loneEscapeCandidateDeadlineMs(self: *const Monitor, now_ms: i64) i64 {
        const relative = io_mod.addMillis(now_ms, response_idle_timeout_ms);
        return switch (self.query_state) {
            .awaiting_background => |query| @min(
                relative,
                io_mod.addMillis(query.started_ms, response_idle_timeout_ms),
            ),
            else => relative,
        };
    }

    /// Milliseconds until buffered candidate/deferred bytes need the input loop
    /// to wake and poll, or null when no timed candidate hold is active.
    pub fn nextInputWakeMs(self: *const Monitor, now_ms: i64) ?i32 {
        if (self.deferred_start < self.deferred_len) return 0;
        if (self.candidate_len == 0 or self.holdsDecisionFenceCsiCandidate()) return null;
        const remaining = self.candidate_deadline_ms - now_ms;
        if (remaining <= 0) return 0;
        return @intCast(@min(remaining, std.math.maxInt(i32)));
    }

    /// Original arrival timestamp of the bytes currently queued in `deferred`.
    pub fn deferredArrivalMs(self: *const Monitor) i64 {
        return self.deferred_started_ms;
    }

    /// The image query went out (`image_protocol.query`): its answer is
    /// taken until it comes.
    pub fn expectImageReply(self: *Monitor) void {
        self.image_reply_expected = true;
    }

    pub fn expectClipboardReply(self: *Monitor, expected: bool) void {
        self.clipboard_reply_expected = expected;
    }

    pub fn expectPrivateCursorReply(self: *Monitor, expected: bool) void {
        self.private_cursor_reply_expected = expected;
    }

    pub fn clearCursorProbeAbandonedPrivateCsi(self: *Monitor) void {
        self.abandoned_private_csi_from_cursor_probe = false;
    }

    /// Records that a write containing a DA1 (`CSI c`) query succeeded in this
    /// process. Never forgotten on query timeout (RULES A4, RULES S1). Uses snapshot 0
    /// so non-probe-aware DA1 sends conservatively never claim to drain probes.
    pub fn noteDa1Sent(self: *Monitor) void {
        self.recordDa1SentWithProbeSnapshot(0);
    }

    /// Records a DA1 (`CSI c`) send together with the exact `probes_started`
    /// watermark written before this DA1 on the wire (`RULES.md` S1).
    pub fn noteDa1SentWithProbes(self: *Monitor, probes_started: u64) void {
        self.recordDa1SentWithProbeSnapshot(probes_started);
    }

    fn recordDa1SentWithProbeSnapshot(self: *Monitor, probes_started: u64) void {
        self.da1_sent += 1;
        self.da1_wall_deadline_ms = io_mod.addMillis(io_mod.milliTimestamp(), background_response_timeout_ms);
        if (self.da1_ledger_unknown) return;
        if (self.da1_probe_snapshot_len < da1_probe_snapshot_capacity) {
            const slot: usize = (@as(usize, self.da1_probe_snapshot_head) + @as(usize, self.da1_probe_snapshot_len)) % da1_probe_snapshot_capacity;
            self.da1_probe_snapshots[slot] = probes_started;
            self.da1_probe_snapshot_len += 1;
        } else {
            self.da1_ledger_unknown = true;
            debug_trace.logf("theme", "da1_ledger_unknown reason=snapshot_overflow", .{});
        }
    }

    /// Records that a write containing a DA1 query failed or was partial/cut,
    /// making the process DA1 ledger unknown so decision surfaces fail closed.
    pub fn noteDa1WriteUncertain(self: *Monitor) void {
        self.da1_ledger_unknown = true;
        debug_trace.logf("theme", "da1_ledger_unknown", .{});
    }

    /// Marks that a decision/auth surface committed `\x1b[?5522l\x1b[?5522$p\x1b[c]`.
    /// Records the exact monotonic ledger position so earlier unconsumed DA1
    /// queries (including timed-out theme queries, startup DA1, or prior
    /// decision surfaces) cannot prematurely clear this fence (RULES A4, RULES S1).
    pub fn beginDecisionFenceWithProbes(self: *Monitor, probes_started: u64) void {
        self.composer_cpr_drain_target = null;
        self.recordDa1SentWithProbeSnapshot(probes_started);
        self.decision_fence_target = self.da1_sent;
        self.decision_fence_decrpm_confirmed = false;
        debug_trace.logf(
            "theme",
            "decision_fence_started target={d} received={d} unknown={}",
            .{ self.da1_sent, self.da1_received, self.da1_ledger_unknown },
        );
    }

    /// Arms the CPR drain fence at the DA1 query just recorded by
    /// `beginDecisionFenceWithProbes`. Callers invoke this only when at least
    /// one cursor probe remains unfenced (`RULES.md` S1).
    pub fn armCprFenceAtCurrentDa1(self: *Monitor) void {
        self.composer_cpr_drain_target = null;
        self.cpr_fence_target = self.da1_sent;
        self.cpr_fence_armed = true;
        debug_trace.logf(
            "theme",
            "cpr_fence_started target={d} received={d} unknown={}",
            .{ self.da1_sent, self.da1_received, self.da1_ledger_unknown },
        );
    }

    /// Arms the CPR drain fence at the active decision surface's in-flight DA1
    /// target when the launch cursor probe ends at an earlier DA1 reply while a
    /// decision/auth surface is already focused (`RULES.md` S1). Because the
    /// terminal just answered a DA1 query, silent non-DA1 direct PTYs never hit
    /// this path.
    pub fn armCprFenceIfDecisionPending(self: *Monitor) void {
        const target = self.decision_fence_target orelse return;
        if (!self.da1_ledger_unknown and self.da1_received >= target) return;
        self.cpr_fence_target = target;
        self.cpr_fence_armed = true;
        debug_trace.logf(
            "theme",
            "cpr_fence_started target={d} received={d} unknown={} source=launch_fence",
            .{ target, self.da1_received, self.da1_ledger_unknown },
        );
    }

    /// Marks that a decision/auth surface committed a standalone DA1 (`CSI c`)
    /// CPR drain fence (used under tmux or when DEC mode 5522 is not enabled
    /// and a cursor probe was issued prior to the decision surface, RULES S1).
    pub fn beginCprOnlyDecisionFenceWithProbes(self: *Monitor, probes_started: u64) void {
        self.composer_cpr_drain_target = null;
        self.recordDa1SentWithProbeSnapshot(probes_started);
        self.cpr_fence_target = self.da1_sent;
        self.cpr_fence_armed = true;
        debug_trace.logf(
            "theme",
            "cpr_fence_started target={d} received={d} unknown={}",
            .{ self.da1_sent, self.da1_received, self.da1_ledger_unknown },
        );
    }

    /// Whether any cursor probe started so far has not yet been proven drained
    /// by a DA1 query written *after* it. Returns false when zero probes ever
    /// ran; fails closed when the DA1 ledger is unknown and probes ran (RULES S1).
    pub fn hasUnfencedCursorProbes(self: *const Monitor, probes_started: u64) bool {
        if (probes_started == 0) return false;
        if (self.da1_ledger_unknown) return true;
        return probes_started > self.fenced_cursor_probes;
    }

    /// Clears the active decision-surface fence targets when the surface closes.
    /// Does NOT alter `da1_sent` or `da1_received`, so any still-unconsumed DA1
    /// from this surface remains accounted for by future surfaces. Drops any
    /// held decision-fence CSI candidate cleanly so composer typing resumes
    /// without leaking partial reply bytes (RULES S1, RULES D9).
    /// Clears the pending decision-fence hold when the decision/auth surface
    /// closes, dropping any held private CSI reply prefix (`ESC [ ?...`) that
    /// cannot start a bracketed paste while preserving bare `ESC [`
    /// (`candidate_len == 2`) so the normal handoff to `terminal_action_decoder`
    /// keeps split `\x1b[200~` pastes intact.
    pub fn clearDecisionFence(self: *Monitor) void {
        if (self.holdsDecisionFenceCsiCandidate() and self.candidate_len >= 3) {
            debug_trace.logf(
                "theme",
                "decision_fence_csi_candidate_dropped bytes={d} reason=surface_closed",
                .{self.candidate_len},
            );
            if (std.mem.startsWith(u8, self.candidate[0..self.candidate_len], "\x1b[?")) {
                self.abandoned_private_csi = true;
            }
            self.clearCandidate();
        }
        self.decision_fence_target = null;
        self.cpr_fence_target = null;
        self.cpr_fence_armed = false;
        self.decision_fence_decrpm_confirmed = false;
        self.dropped_decision_fence_csi = false;
    }

    pub fn decisionFencePending(self: *const Monitor) bool {
        return self.decision_fence_target != null;
    }

    /// True while a decision/auth surface's CPR drain fence was armed and has
    /// not yet been satisfied by its matching DA1 reply (or the process DA1
    /// ledger became unknown after a cut/failed write, failing closed per RULES S1).
    /// Transfers a still-pending decision CPR fence to a composer-side drain
    /// fence when an untrusted `Esc` cancels and closes a decision surface
    /// before DA1 proves earlier CPR bytes have drained (`RULES.md` S1, RULES D9).
    pub fn armComposerCprDrainFromPendingFence(self: *Monitor) void {
        if (self.cpr_fence_target) |target| {
            if (!self.da1_ledger_unknown and self.da1_received < target) {
                self.composer_cpr_drain_target = target;
                debug_trace.logf(
                    "theme",
                    "composer_cpr_drain_started target={d} received={d}",
                    .{ target, self.da1_received },
                );
            }
        }
    }

    pub fn composerCprDrainPending(self: *const Monitor) bool {
        return self.composer_cpr_drain_target != null;
    }

    pub fn clearComposerCprDrain(self: *Monitor) void {
        self.composer_cpr_drain_target = null;
    }

    pub fn cprFencePending(self: *const Monitor) bool {
        return self.cpr_fence_target != null or (self.cpr_fence_armed and self.da1_ledger_unknown);
    }

    pub fn takeDroppedDecisionFenceCsi(self: *Monitor) bool {
        const dropped = self.dropped_decision_fence_csi;
        self.dropped_decision_fence_csi = false;
        return dropped;
    }

    /// Whether `candidate` holds an incomplete CSI reply prefix (`ESC [`,
    /// `ESC [ ?`, `ESC [ ? 5522 ; ...`, `ESC [ ? 62 ; ...`, etc.) while a
    /// decision-surface fence is pending. Retaining ownership prevents 75 ms /
    /// 1 s expiry from forwarding or dropping the prefix so fragmented DECRPM
    /// and DA1 replies complete cleanly and never leak digits onto a decision
    /// surface (RULES S1, RULES D9).
    fn holdsDecisionFenceCsiCandidate(self: *const Monitor) bool {
        return self.decisionFencePending() and
            self.candidate_len >= 2 and
            self.candidate[0] == 0x1b and
            self.candidate[1] == '[';
    }

    /// Marks any incomplete candidate held at the end of a terminal read
    /// delivery as held across a read boundary so downstream decoders preserve
    /// gap provenance when the candidate is later forwarded, and promotes a
    /// clean whole-read DA1 baseline captured during that delivery (`RULES.md`
    /// D9, RULES S1).
    pub fn noteDeliveryEnd(self: *Monitor) void {
        if (self.candidate_len > 0) {
            self.candidate_held_across_gap = true;
        }
        if (self.canonical_da1_len == 0 and
            self.pending_canonical_da1_len > 0 and
            !self.read_had_forwarded_byte)
        {
            const n = self.pending_canonical_da1_len;
            @memcpy(self.canonical_da1[0..n], self.pending_canonical_da1[0..n]);
            self.canonical_da1_len = n;
        }
        self.pending_canonical_da1_len = 0;
        self.read_had_forwarded_byte = false;
        self.da1_trusted_pending_on_decision = false;
    }

    pub fn feed(self: *Monitor, byte: u8, now_ms: i64) FeedResult {
        return self.feedWithSurface(byte, now_ms, false);
    }

    pub fn feedWithSurface(self: *Monitor, byte: u8, now_ms: i64, decision_surface_focused: bool) FeedResult {
        return self.feedWithSurfaceInner(byte, now_ms, decision_surface_focused);
    }

    fn feedWithSurfaceInner(self: *Monitor, byte: u8, now_ms: i64, decision_surface_focused: bool) FeedResult {
        if (!self.enabled) return forwardByte(byte);
        // If an abandoned control string is persisting while composer has focus,
        // clear it only when an actual BEL/ST terminator arrives on the wire.
        if (!decision_surface_focused and self.abandoned_control_string != null) {
            if (self.abandoned_saw_esc) {
                self.abandoned_saw_esc = false;
                if (byte == '\\') {
                    self.abandoned_control_string = null;
                }
            } else if (byte == 0x1b) {
                self.abandoned_saw_esc = true;
            } else if (byte == 0x07 and self.abandoned_control_string.? == .osc) {
                self.abandoned_control_string = null;
            }
        }
        // Note: ordinary printable letters ('c', 'n', 'y') typed in the composer
        // (such as "run shell") must never clear `abandoned_private_csi`; only
        // a complete private CSI reply or adoption into `orphan_csi` clears it.
        if (self.osc11_passthrough_csi) {
            if ((byte >= 0x40 and byte <= 0x7e) or byte == 0x1b or byte < 0x20) {
                self.osc11_passthrough_csi = false;
            }
            return forwardByte(byte);
        }
        if (self.osc11_unanswered and now_ms >= self.expected_osc11_cap_ms and
            self.candidate_len == 0 and self.osc11_tail_discard_until_ms == 0)
        {
            if (self.osc11_introducer_seen) {
                self.abandoned_saw_esc = false;
                self.noteAbandonedControlString(osc11_confirmed_prefix);
            }
            const keep_lone_esc = if (self.osc11_lone_esc_at_ms) |esc_ms|
                now_ms - esc_ms <= osc11_post_lone_esc_window_ms
            else
                false;
            if (!keep_lone_esc) {
                self.osc11_unanswered = false;
                self.osc11_lone_esc_at_ms = null;
                self.osc11_introducer_seen = false;
            }
        }
        // Absorb any trailing bytes of a confirmed OSC 11 reply that hit its
        // 15 s hard cap (up to BEL/ST/window). On composer, non-OSC11 user keys
        // pass through; on decision/auth surfaces, only CSI arrow recovery passes
        // through while Enter/other keys stay gated by `osc11_active_decision_guard`.
        if (self.osc11_tail_discard_until_ms > 0) {
            if (now_ms >= self.osc11_tail_discard_until_ms) {
                self.expireOsc11TailDiscard();
            } else if (self.osc11_tail_saw_esc) {
                self.osc11_tail_saw_esc = false;
                if (byte == '\\') {
                    self.clearOsc11TailState();
                    if (decision_surface_focused) {
                        // A post-cap OSC 11 tail spanned the 15 s cap and read
                        // boundaries, so ST completion must latch the sticky
                        // guard regardless of syntactic validity (`RULES.md` D9, RULES S1).
                        self.osc11_filter_sticky_drop = true;
                    } else {
                        self.osc11_filter_held_byte = false;
                        self.osc11_clean_reply_completed = true;
                    }
                    return .consumed;
                }
                // User sent `ESC + [` (arrow key `ESC [ B`) while tail discard was active:
                // forward `ESC [` cleanly as trusted CSI recovery.
                if (byte == '[') {
                    self.osc11_passthrough_csi = true;
                    var fwd = ForwardBytes{};
                    fwd.storage[0] = 0x1b;
                    fwd.storage[1] = byte;
                    fwd.len = 2;
                    return .{ .forward = fwd };
                }
                if (!decision_surface_focused) {
                    var fwd = ForwardBytes{};
                    fwd.storage[0] = 0x1b;
                    fwd.storage[1] = byte;
                    fwd.len = 2;
                    return .{ .forward = fwd };
                }
                // On a decision surface, a stray non-ST byte after ESC latches
                // the sticky guard so a following Enter can never approve.
                self.osc11_filter_sticky_drop = true;
                return forwardByte(byte);
            } else if (byte == 0x07) {
                self.clearOsc11TailState();
                if (decision_surface_focused) {
                    // A post-cap OSC 11 tail spanned the 15 s cap and read
                    // boundaries, so BEL completion must latch the sticky guard
                    // regardless of syntactic validity (`RULES.md` D9, RULES S1).
                    self.osc11_filter_sticky_drop = true;
                } else {
                    self.osc11_filter_held_byte = false;
                    self.osc11_clean_reply_completed = true;
                }
                return .consumed;
            } else if (byte == 0x1b) {
                self.osc11_tail_saw_esc = true;
                self.osc11_filter_held_byte = true;
                return .pending;
            } else if (isOsc11BodyByte(byte)) {
                self.osc11_filter_held_byte = true;
                return .consumed;
            } else {
                if (decision_surface_focused) {
                    self.osc11_filter_sticky_drop = true;
                }
                return forwardByte(byte);
            }
        }
        // A 1-byte dribbled OSC 11 reply sends `ESC` (flushed at 75 ms to keep
        // Esc latency low), then `]` within 1 s, followed by `11;rgb:...`.
        if (self.candidate_len == 0 and byte == ']' and self.osc11_unanswered) {
            if (self.osc11_lone_esc_at_ms) |esc_ms| {
                if (now_ms - esc_ms <= osc11_post_lone_esc_window_ms) {
                    self.osc11_lone_esc_at_ms = null;
                    self.osc11_introducer_seen = true;
                    self.candidate[0] = 0x1b;
                    self.candidate[1] = ']';
                    self.candidate_len = 2;
                    self.candidate_synthetic_prefix_len = 1;
                    self.candidate_held_for_expected_reply = true;
                    self.candidate_holds_clipboard = false;
                    self.osc11_filter_held_byte = true;
                    self.candidate_deadline_ms = io_mod.addMillis(now_ms, osc11_synthetic_header_hold_ms);
                    return .pending;
                }
                self.osc11_lone_esc_at_ms = null;
            }
        }
        // If `ESC ]` already arrived while OSC 11 is still unanswered and
        // concurrent user typing flushed the `ESC ]` candidate, a subsequent
        // `'1'` may be byte 3 of `ESC ] 11;rgb:...`: probe `11;` without
        // duplicating `ESC ]`.
        if (self.candidate_len == 0 and byte == '1' and
            self.osc11_introducer_seen and self.osc11_unanswered and now_ms < self.expected_osc11_cap_ms)
        {
            self.candidate[0] = 0x1b;
            self.candidate[1] = ']';
            self.candidate[2] = '1';
            self.candidate_len = 3;
            self.candidate_synthetic_prefix_len = 2;
            self.candidate_held_for_expected_reply = true;
            self.candidate_holds_clipboard = false;
            self.osc11_filter_held_byte = true;
            self.candidate_deadline_ms = @min(
                self.expected_osc11_cap_ms,
                io_mod.addMillis(now_ms, osc11_synthetic_header_hold_ms),
            );
            return .pending;
        }
        if (self.candidate_len == 0 and byte != 0x1b) {
            self.decision_fence_decrpm_confirmed = false;
            return forwardByte(byte);
        }
        if (self.candidate_len == 1 and byte == 0x1b) {
            self.decision_fence_decrpm_confirmed = false;
            const prior_started_ms = self.candidate_started_ms;
            self.candidate_started_ms = now_ms;
            self.candidate_held_across_gap = false;
            self.candidate_deadline_ms = self.loneEscapeCandidateDeadlineMs(now_ms);
            return forwardBufferedByte(byte, prior_started_ms);
        }
        // While an expected/late OSC 11 reply (`\x1b]1...` through `\x1b]11;rgb:...`)
        // is split across reads:
        // - On the composer (`!decision_surface_focused`), pass non-matching user
        //   keys straight through without flushing the buffered OSC 11 prefix.
        // - On decision/auth surfaces, allow only CSI arrow recovery (`ESC [`),
        //   latching the sticky guard on any other non-OSC11 byte so a swallowed
        //   Deny digit followed by Enter can never approve default (`RULES.md` S1).
        if (self.osc11_unanswered and now_ms < self.expected_osc11_cap_ms and self.candidate_len >= 3) {
            const cur = self.candidate[0..self.candidate_len];
            if (cur.len < osc11_prefix.len and std.mem.startsWith(u8, osc11_prefix, cur)) {
                if (byte != osc11_prefix[cur.len]) {
                    if (decision_surface_focused) self.osc11_filter_sticky_drop = true;
                    return forwardByte(byte);
                }
            } else if (cur.len >= osc11_confirmed_prefix.len and std.mem.startsWith(u8, cur, osc11_confirmed_prefix)) {
                if (cur[cur.len - 1] == 0x1b) {
                    if (byte == '[') {
                        self.candidate_len -= 1;
                        self.osc11_passthrough_csi = true;
                        var fwd = ForwardBytes{};
                        fwd.storage[0] = 0x1b;
                        fwd.storage[1] = byte;
                        fwd.len = 2;
                        return .{ .forward = fwd };
                    } else if (byte != '\\') {
                        if (decision_surface_focused) self.osc11_filter_sticky_drop = true;
                        return forwardByte(byte);
                    }
                } else if (byte != 0x07 and byte != 0x1b and !isOsc11BodyByte(byte)) {
                    if (decision_surface_focused) self.osc11_filter_sticky_drop = true;
                    return forwardByte(byte);
                }
            }
        }
        if (self.holdsDecisionFenceCsiCandidate() and (byte == 0x1b or byte == 0x03)) {
            debug_trace.logf(
                "theme",
                "decision_fence_csi_candidate_dropped bytes={d} reason={s}",
                .{ self.candidate_len, if (byte == 0x1b) "escape" else "ctrl_c" },
            );
            if (byte == 0x1b) self.dropped_decision_fence_csi = true;
            if (self.candidate_len >= 3 and std.mem.startsWith(u8, self.candidate[0..self.candidate_len], "\x1b[?")) {
                self.abandoned_private_csi = true;
            }
            self.decision_fence_decrpm_confirmed = false;
            self.clearCandidate();
            return self.feedWithSurface(byte, now_ms, decision_surface_focused);
        }
        if (self.candidate_len == self.candidate.len) {
            self.decision_fence_decrpm_confirmed = false;
            return self.forwardCandidateWith(byte);
        }

        const clipboard_start = clipboard_replies and
            clipboard_protocol.replyStartIsCertain(self.candidate[0..self.candidate_len]);
        if (self.candidate_len == 0) {
            self.candidate_started_ms = now_ms;
            self.candidate_held_across_gap = false;
        } else if (now_ms - self.candidate_started_ms >= 30) {
            self.candidate_held_across_gap = true;
        }
        self.candidate[self.candidate_len] = byte;
        self.candidate_len += 1;
        const candidate = self.candidate[0..self.candidate_len];
        // The rest of a reply comes before any later key, so a held clipboard
        // reply start waits through a stall instead of being typed.
        self.candidate_holds_clipboard = clipboard_replies and
            clipboard_protocol.holdsReplyStart(candidate, self.clipboard_reply_expected);
        if (self.candidate_holds_clipboard) {
            self.candidate_deadline_ms = io_mod.addMillis(now_ms, clipboard_protocol.packet_idle_timeout_ms);
        } else if (self.candidate_len == 1 and byte == 0x1b) {
            self.candidate_held_for_expected_reply = false;
            self.candidate_synthetic_prefix_len = 0;
            self.candidate_deadline_ms = self.loneEscapeCandidateDeadlineMs(now_ms);
        } else if (self.expectedCandidateDeadlineMs(candidate, now_ms)) |expected_deadline| {
            // Only mark a candidate as held-for-expected-reply when it is a
            // reply-specific prefix (`\x1b]`, `\x1b[?`, etc.) — never bare
            // 2-byte `\x1b[` so instantaneous user arrow keys (`\x1b[A/B/C/D`)
            // while a DA1 query is in flight stay trusted.
            if (candidate.len >= 3 or (candidate.len == 2 and candidate[1] == ']')) {
                self.candidate_held_for_expected_reply = true;
            }
            if (self.osc11_unanswered and candidate.len >= 2 and candidate[0] == 0x1b and candidate[1] == ']') {
                self.osc11_introducer_seen = true;
                // Only latch the OSC 11 decision guard once byte 3 proves OSC 11
                // (`\x1b]1...`), never on bare `\x1b]` which also introduces
                // legitimate Kitty clipboard paste events (`\x1b]5522;...`).
                if (candidate.len >= 3) {
                    self.osc11_filter_held_byte = true;
                }
            }
            self.noteReplyStreamProgress(now_ms);
            self.candidate_deadline_ms = expected_deadline;
        } else {
            self.candidate_deadline_ms = io_mod.addMillis(now_ms, response_idle_timeout_ms);
        }
        if (std.mem.eql(u8, candidate, dark_response)) {
            if (decision_surface_focused and self.candidate_held_across_gap) {
                self.osc11_filter_sticky_drop = true;
            }
            self.clearCandidate();
            self.decision_fence_decrpm_confirmed = false;
            self.noteReplyStreamProgress(now_ms);
            self.queueRefresh(false);
            return .consumed;
        }
        if (std.mem.eql(u8, candidate, light_response)) {
            if (decision_surface_focused and self.candidate_held_across_gap) {
                self.osc11_filter_sticky_drop = true;
            }
            self.clearCandidate();
            self.decision_fence_decrpm_confirmed = false;
            self.noteReplyStreamProgress(now_ms);
            self.queueRefresh(true);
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
                    self.clearCandidate();
                    self.decision_fence_decrpm_confirmed = false;
                    return .clipboard_packet;
                },
                .mode => |support| {
                    const report = clipboard_protocol.classifyModeReport(candidate);
                    if (decision_surface_focused and self.candidate_held_across_gap) {
                        self.osc11_filter_sticky_drop = true;
                    }
                    self.clearCandidate();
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
                if (decision_surface_focused and self.candidate_held_across_gap) {
                    self.osc11_filter_sticky_drop = true;
                }
                self.clearCandidate();
                self.decision_fence_decrpm_confirmed = false;
                return .consumed;
            },
            .supported, .unsupported => |reply| {
                if (decision_surface_focused and self.candidate_held_across_gap) {
                    self.osc11_filter_sticky_drop = true;
                }
                self.clearCandidate();
                self.decision_fence_decrpm_confirmed = false;
                self.image_reply_expected = false;
                return .{ .image_support = reply == .supported };
            },
        };

        switch (theme_protocol.classifyPrimaryDeviceAttributes(candidate)) {
            .pending => return .pending,
            .complete => {
                // Learn the session's canonical DA1 baseline ONLY from a reply
                // that (a) arrived in one read (`!candidate_held_across_gap`),
                // (b) was part of a read with zero forwarded/user bytes
                // (promoted at `noteDeliveryEnd()`), (c) arrived outside any
                // decision/auth surface OR answered startup's `from_launch_probe`
                // on a launch-resumed decision surface (`da1_received == 0`),
                // and (d) passes `isValidCanonicalDa1` (known conformance class
                // and attribute codes). Once learned, never overwrite it.
                const valid_grammar = isValidCanonicalDa1(candidate);
                const is_launch_probe_first_da1 = self.da1_received == 0 and !self.saw_composer_input and switch (self.query_state) {
                    .awaiting_background => |query| query.from_launch_probe,
                    else => false,
                };
                if (self.canonical_da1_len == 0 and
                    self.pending_canonical_da1_len == 0 and
                    !self.candidate_held_across_gap and
                    !self.read_had_forwarded_byte and
                    valid_grammar and
                    candidate.len <= self.pending_canonical_da1.len and
                    (!decision_surface_focused or is_launch_probe_first_da1))
                {
                    @memcpy(self.pending_canonical_da1[0..candidate.len], candidate);
                    self.pending_canonical_da1_len = @intCast(candidate.len);
                    if (decision_surface_focused) self.da1_trusted_pending_on_decision = true;
                } else if (decision_surface_focused) {
                    const matches_committed = self.canonical_da1_len > 0 and
                        std.mem.eql(u8, candidate, self.canonical_da1[0..self.canonical_da1_len]);
                    const matches_pending = !matches_committed and
                        self.pending_canonical_da1_len > 0 and
                        !self.read_had_forwarded_byte and
                        std.mem.eql(u8, candidate, self.pending_canonical_da1[0..self.pending_canonical_da1_len]);
                    if (matches_pending) self.da1_trusted_pending_on_decision = true;
                    const matches_baseline = valid_grammar and (matches_committed or matches_pending);
                    if (self.candidate_held_across_gap or !matches_baseline) {
                        self.osc11_filter_sticky_drop = true;
                        self.pending_canonical_da1_len = 0;
                    }
                }
                self.clearCandidate();
                self.noteReplyStreamProgress(now_ms);
                const decrpm_ok = self.decision_fence_decrpm_confirmed;
                self.decision_fence_decrpm_confirmed = false;
                self.saw_response_fence = true;
                self.finishResponseFence();
                if (self.da1_received < self.da1_sent) {
                    self.da1_received += 1;
                    if (self.da1_probe_snapshot_len > 0) {
                        const snapshot = self.da1_probe_snapshots[self.da1_probe_snapshot_head];
                        self.da1_probe_snapshot_head = @intCast((@as(usize, self.da1_probe_snapshot_head) + 1) % da1_probe_snapshot_capacity);
                        self.da1_probe_snapshot_len -= 1;
                        if (!self.da1_ledger_unknown) {
                            self.fenced_cursor_probes = @max(self.fenced_cursor_probes, snapshot);
                        }
                    }
                }
                if (self.da1_received >= self.da1_sent) {
                    self.expected_da1_deadline_ms = 0;
                    self.expected_da1_cap_ms = 0;
                    self.da1_wall_deadline_ms = 0;
                }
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
                if (self.cpr_fence_target) |target| {
                    if (!self.da1_ledger_unknown and self.da1_received >= target) {
                        self.cpr_fence_target = null;
                        self.cpr_fence_armed = false;
                        debug_trace.logf(
                            "theme",
                            "cpr_fence_cleared received={d} target={d}",
                            .{ self.da1_received, target },
                        );
                    }
                }
                if (self.composer_cpr_drain_target) |target| {
                    if (!self.da1_ledger_unknown and self.da1_received >= target) {
                        self.composer_cpr_drain_target = null;
                        debug_trace.logf(
                            "theme",
                            "composer_cpr_drain_cleared received={d} target={d}",
                            .{ self.da1_received, target },
                        );
                    }
                }
                return .consumed;
            },
            .invalid => {},
        }
        // Hold a single `$` intermediate byte in a private CSI (e.g. non-5522
        // DECRPM `CSI ? 2004 ; 1 $ y`) so its final byte reaches `forwardCandidate`.
        if (byte == '$' and candidate.len >= 4 and theme_protocol.classifyPrimaryDeviceAttributes(candidate[0 .. candidate.len - 1]) == .pending) return .pending;

        // While enabled, own complete parseable OSC 11 replies. Retain only
        // samples bracketed by response fences; discard every other reply.
        if (std.mem.startsWith(u8, osc11_prefix, candidate)) return .pending;
        if (std.mem.startsWith(u8, candidate, osc11_prefix)) {
            if (candidate.len >= osc11_prefix.len + 2 and
                candidate[candidate.len - 2] == 0x1b and
                byte != '\\')
            {
                debug_trace.logf(
                    "theme",
                    "theme osc11 candidate dropped bytes={d} reason=escape_inside_reply",
                    .{candidate.len - 2},
                );
                self.noteAbandonedControlString(candidate[0 .. candidate.len - 2]);
                self.candidate[0] = 0x1b;
                self.candidate_len = 1;
                self.candidate_started_ms = now_ms;
                self.candidate_deadline_ms = self.loneEscapeCandidateDeadlineMs(now_ms);
                return self.feed(byte, now_ms);
            }
            if (!std.mem.endsWith(u8, candidate, "\x07") and
                !std.mem.endsWith(u8, candidate, "\x1b\\"))
            {
                return .pending;
            }
            if (theme_protocol.parseOsc11Response(candidate)) |background| {
                const clean_channels = osc11ReplyHasCleanEqualChannels(candidate);
                const spanned_gap = self.candidate_held_across_gap or self.candidate_synthetic_prefix_len > 0;
                self.clearCandidate();
                self.expected_osc11_deadline_ms = 0;
                self.expected_osc11_cap_ms = 0;
                self.osc11_unanswered = false;
                self.osc11_lone_esc_at_ms = null;
                self.osc11_introducer_seen = false;
                self.abandoned_control_string = null;
                self.abandoned_saw_esc = false;
                self.clearOsc11TailState();
                if (decision_surface_focused and (spanned_gap or !clean_channels)) {
                    // Any OSC 11 reply that spanned a read boundary/gap or had
                    // unequal channel widths on a focused decision/auth surface
                    // could have absorbed a user key (e.g. `rgb:123` + '3' +
                    // `/1234/1234`): latch the sticky guard (`RULES.md` D9, RULES S1).
                    self.osc11_filter_sticky_drop = true;
                } else if (clean_channels) {
                    self.osc11_filter_held_byte = false;
                    self.osc11_clean_reply_completed = true;
                } else {
                    self.osc11_filter_sticky_drop = true;
                }
                self.noteReplyStreamProgress(now_ms);
                self.decision_fence_decrpm_confirmed = false;
                switch (self.query_state) {
                    .awaiting_background => |*query| {
                        query.background_answered = true;
                        if (query.from_launch_probe) {
                            // Startup sent one OSC 11 query: apply a real
                            // answer at once without waiting for DA1, so
                            // terminals that answer OSC 11 without DA1 still
                            // get the right theme. Keep the probe open only to
                            // consume a trailing DA1 fence and release the
                            // held color-scheme request.
                            query.background = null;
                            self.unanswered_light = null;
                            if (!(self.theme_dirty and self.notification_light != background.light)) {
                                self.theme_dirty = false;
                                self.read_held = false;
                                self.notification_light = null;
                                self.settled_update = .{
                                    .light = background.light,
                                    .rgb = background.rgb,
                                    .from_launch_probe = true,
                                };
                            }
                        } else {
                            query.background = .{
                                .light = background.light,
                                .rgb = background.rgb,
                            };
                        }
                    },
                    else => {},
                }
                return .consumed;
            }
            // Terminated OSC 11 that failed `parseOsc11Response` (e.g. a stray
            // user digit corrupted a channel) must latch the sticky guard and
            // drop cleanly rather than forwarding malformed bytes.
            if (self.osc11_unanswered) self.osc11_filter_sticky_drop = true;
            self.clearCandidate();
            return .consumed;
        }
        self.decision_fence_decrpm_confirmed = false;
        if (self.candidate_len >= 2 and byte == 0x1b) {
            return self.forwardCandidateRetainingEscape(now_ms);
        }
        return self.forwardCandidate();
    }

    /// Whether `poll` acts at `now_ms`: a held reply start or a query has
    /// reached its deadline.
    pub fn due(self: *const Monitor, now_ms: i64) bool {
        if (self.osc11_tail_discard_until_ms > 0 and now_ms >= self.osc11_tail_discard_until_ms) return true;
        if (self.candidate_len > 0 and !self.holdsDecisionFenceCsiCandidate() and now_ms >= self.candidate_deadline_ms) return true;
        return switch (self.query_state) {
            .awaiting_response_fence, .awaiting_report => |deadline_ms| now_ms >= deadline_ms,
            .awaiting_background => |query| now_ms >= query.deadline_ms,
            .idle, .background_ready => false,
        };
    }

    pub fn takeAbandonedPrivateCsi(self: *Monitor) bool {
        const abandoned = self.abandoned_private_csi or self.abandoned_private_csi_from_cursor_probe;
        self.abandoned_private_csi = false;
        self.abandoned_private_csi_from_cursor_probe = false;
        return abandoned;
    }

    pub fn takeOsc11FilterHeldByte(self: *Monitor) bool {
        const held = self.osc11_filter_held_byte;
        self.osc11_filter_held_byte = false;
        return held;
    }

    pub fn takeOsc11FilterStickyDrop(self: *Monitor) bool {
        const dropped = self.osc11_filter_sticky_drop;
        self.osc11_filter_sticky_drop = false;
        return dropped;
    }

    pub fn takeOsc11CleanReplyCompleted(self: *Monitor) bool {
        const completed = self.osc11_clean_reply_completed;
        self.osc11_clean_reply_completed = false;
        return completed;
    }

    fn clearOsc11TailState(self: *Monitor) void {
        self.osc11_tail_discard_until_ms = 0;
        self.osc11_tail_saw_esc = false;
        self.osc11_unanswered = false;
        self.osc11_introducer_seen = false;
    }

    fn expireOsc11TailDiscard(self: *Monitor) void {
        debug_trace.logf(
            "theme",
            "theme osc11 tail discard expired reason=tail_window_timeout",
            .{},
        );
        self.clearOsc11TailState();
        self.osc11_filter_sticky_drop = true;
        self.abandoned_saw_esc = false;
        // Transfer the unterminated OSC 11 introducer to fail-closed orphan
        // control-string discard so late RGB digits cannot reach a focused
        // decision or auth surface — now or when one opens later (`RULES.md` S1).
        self.noteAbandonedControlString(osc11_confirmed_prefix);
    }

    pub fn poll(self: *Monitor, now_ms: i64) void {
        if (!self.due(now_ms)) return;
        if (self.osc11_tail_discard_until_ms > 0 and now_ms >= self.osc11_tail_discard_until_ms) {
            self.expireOsc11TailDiscard();
        }
        if (self.candidate_len > 0 and !self.holdsDecisionFenceCsiCandidate() and now_ms >= self.candidate_deadline_ms) {
            const candidate = self.candidate[0..self.candidate_len];
            if (std.mem.startsWith(u8, candidate, osc11_confirmed_prefix)) {
                debug_trace.logf(
                    "theme",
                    "theme osc11 candidate dropped bytes={d} reason=osc11_idle_timeout",
                    .{self.candidate_len},
                );
                if (self.osc11_unanswered and now_ms >= self.expected_osc11_cap_ms) {
                    // Preserve the confirmed prefix across the bounded post-cap
                    // tail window so clean equal-channel ST/BEL completion
                    // Discard remaining tail bytes up to BEL/ST/window. On a
                    // focused decision surface, completion (BEL or ST) latches
                    // the sticky guard unconditionally, while window expiry
                    // transfers to persistent fail-closed orphan discard.
                    self.osc11_tail_discard_until_ms = io_mod.addMillis(now_ms, osc11_post_cap_tail_window_ms);
                    self.osc11_tail_saw_esc = candidate[candidate.len - 1] == 0x1b;
                } else {
                    self.abandoned_saw_esc = false;
                    self.noteAbandonedControlString(candidate);
                }
                self.clearCandidate();
            } else if (self.candidate_holds_clipboard) {
                // The clipboard reader drops the rest when it comes.
                debug_trace.logf(
                    "theme",
                    "theme clipboard reply start dropped bytes={d} reason=idle_timeout",
                    .{self.candidate_len},
                );
                if (candidate.len >= 3 and std.mem.startsWith(u8, candidate, "\x1b[?")) {
                    self.abandoned_private_csi = true;
                }
                self.osc11_filter_sticky_drop = true;
                self.dropped_clipboard_start = clipboard_protocol.droppedStartKind(candidate);
                self.clearCandidate();
            } else {
                if (self.candidate_len == 1 and candidate[0] == 0x1b and
                    self.osc11_unanswered and self.candidate_started_ms < self.expected_osc11_cap_ms)
                {
                    self.osc11_lone_esc_at_ms = now_ms;
                }
                if (candidate.len >= 3 and std.mem.startsWith(u8, candidate, "\x1b[?")) {
                    if (self.private_cursor_reply_expected and cursor_probe.isTaggedPrivateResponsePrefix(candidate)) {
                        self.abandoned_private_csi_from_cursor_probe = true;
                    } else {
                        self.abandoned_private_csi = true;
                    }
                } else if (candidate.len == 2 and std.mem.eql(u8, candidate, "\x1b[") and self.da1_received < self.da1_sent) {
                    self.abandoned_private_csi = true;
                }
                if ((candidate.len >= 3 or (candidate.len == 2 and self.osc11_unanswered)) and
                    std.mem.startsWith(u8, candidate, "\x1b]"))
                {
                    self.abandoned_saw_esc = false;
                    self.noteAbandonedControlString(candidate);
                }
                self.deferCandidate();
            }
        }
        const query_deadline = switch (self.query_state) {
            .awaiting_response_fence, .awaiting_report => |deadline_ms| deadline_ms,
            .awaiting_background => |query| query.deadline_ms,
            .idle, .background_ready => return,
        };
        if (now_ms >= query_deadline) {
            debug_trace.logf("theme", "theme_query_timeout phase={s}", .{@tagName(self.query_state)});
            self.settleNotificationFallback();
        }
    }

    pub fn takeQueryRequest(self: *Monitor, now_ms: i64) ?QueryRequest {
        // Nothing reads the replies of a monitor that is not started.
        if (!self.enabled) return null;
        switch (self.query_state) {
            .idle => {
                if (!self.theme_dirty) return null;
                if (self.settleWithoutAsking(now_ms)) return null;
                self.read_held = false;
                self.armExpectedDa1(now_ms);
                self.query_state = .{
                    .awaiting_response_fence = io_mod.addMillis(now_ms, background_response_timeout_ms),
                };
                return .response_fence;
            },
            .background_ready => {
                if (self.settleWithoutAsking(now_ms)) return null;
                // The query reads the terminal now, also for a read a hold
                // left to the loop since the fence went out.
                self.theme_dirty = false;
                self.read_held = false;
                const deadline_ms = io_mod.addMillis(now_ms, background_response_timeout_ms);
                self.armExpectedOsc11AndDa1(now_ms);
                self.query_state = .{ .awaiting_background = .{
                    .started_ms = now_ms,
                    .deadline_ms = deadline_ms,
                } };
                return .background;
            },
            .awaiting_response_fence, .awaiting_background, .awaiting_report => return null,
        }
    }

    pub fn failQuery(self: *Monitor, now_ms: i64) void {
        _ = now_ms;
        self.expected_osc11_deadline_ms = 0;
        self.expected_osc11_cap_ms = 0;
        self.osc11_unanswered = false;
        self.osc11_lone_esc_at_ms = null;
        self.osc11_introducer_seen = false;
        if (self.query_state == .idle) return;
        self.settleNotificationFallback();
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

    pub fn noteAbandonedControlString(self: *Monitor, candidate: []const u8) void {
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
        if (std.mem.startsWith(u8, candidate, osc11_prefix)) return null;
        if (self.osc11_unanswered and self.candidate_held_for_expected_reply and
            (std.mem.startsWith(u8, osc11_prefix, candidate) or
                std.mem.startsWith(u8, candidate, osc11_confirmed_prefix)))
        {
            return null;
        }
        if (clipboard_replies and clipboard_protocol.replyStartIsCertain(candidate)) return null;
        const is_osc = switch (candidate[1]) {
            ']' => true,
            'P', '_', '^', 'X' => false,
            else => return null,
        };
        self.candidate_len = 0;
        self.candidate_deadline_ms = 0;
        self.candidate_holds_clipboard = false;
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
        const from_hold = self.deferred_from_reply_hold;
        self.deferred_start += 1;
        if (self.deferred_start == self.deferred_len) {
            self.deferred_start = 0;
            self.deferred_len = 0;
            self.deferred_from_reply_hold = false;
        }
        self.deferred_input_in_flight = true;
        self.deferred_in_flight_from_reply_hold = from_hold;
        return byte;
    }

    pub fn deferredInputFromReplyHold(self: *const Monitor) bool {
        return self.deferred_in_flight_from_reply_hold;
    }

    pub fn consumeDeferredInputDispatch(self: *Monitor) bool {
        const in_flight = self.deferred_input_in_flight;
        self.deferred_input_in_flight = false;
        self.deferred_in_flight_from_reply_hold = false;
        return in_flight;
    }

    /// Takes a color-scheme report. One that is fx's own echo changes
    /// nothing: not an update that waits, not a query in flight, and not the
    /// mode that waits for it (`tests/tla/theme/TerminalColors.tla` NoOwnEcho).
    fn queueRefresh(self: *Monitor, light: bool) void {
        self.expected_report_deadline_ms = 0;
        self.saw_color_scheme_report = true;
        if (self.reportIsOwnEcho()) {
            debug_trace.logf("theme", "theme_report_dropped reason=own_background", .{});
            return;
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
        self.theme_dirty = true;
        // A guess that waited for a report takes it at once.
        if (self.query_state == .awaiting_report) self.settleNotificationFallback();
    }

    fn finishResponseFence(self: *Monitor) void {
        switch (self.query_state) {
            .awaiting_response_fence => self.query_state = .background_ready,
            .awaiting_background => |query| {
                var update = query.background orelse {
                    if (query.from_launch_probe) {
                        self.query_state = .idle;
                        self.unanswered_light = null;
                    }
                    return;
                };
                update.from_launch_probe = query.from_launch_probe;
                self.query_state = .idle;
                // A report of the same mode that came first leaves the
                // reply, with its color, to settle.
                if (self.theme_dirty and self.notification_light != update.light) {
                    debug_trace.logf("theme", "theme_sample_dropped reason=newer_notification", .{});
                    return;
                }
                self.theme_dirty = false;
                // The reply reads the terminal's own background, so it also
                // ends a read a switch during a hold left to the loop.
                self.read_held = false;
                self.notification_light = null;
                self.unanswered_light = null;
                self.settled_update = update;
            },
            .idle, .background_ready, .awaiting_report => {},
        }
    }

    /// Ends the query, and settles the mode of the report that waited for
    /// it. While a report is fx's own echo, fx cannot tell the waiting one
    /// from an echo of a color it set before, so it drops it as it drops a
    /// report that comes now (`tests/tla/theme/TerminalColors.tla` FxGiveUp,
    /// NoOwnEcho).
    fn settleNotificationFallback(self: *Monitor) void {
        const from_launch_probe = switch (self.query_state) {
            .awaiting_background => |query| query.from_launch_probe,
            else => false,
        };
        self.query_state = .idle;
        // A switch during a hold left its read to the loop, which has not
        // started it, so the mark stays whatever settles now
        // (`tests/tla/theme/ThemeReads.tla` ReadDone).
        self.theme_dirty = self.read_held;
        const unanswered = self.unanswered_light;
        self.unanswered_light = null;
        const light = self.notification_light orelse {
            if (unanswered) |guess| {
                if (self.scheme_request_held or self.read_held) {
                    // The report the held request asks for can still answer,
                    // and so can the read a held switch left to the loop, so
                    // the guess waits for that read: the loop does it once it
                    // sends the request, also when it sent it before this
                    // deadline (`tests/tla/theme/ThemeReads.tla` GuessLast).
                    // The mark owes the read also when a later switch took
                    // over the held one's read and could not write its query
                    // (`ThemeReads.tla` Deadline).
                    debug_trace.logf("theme", "theme_guess_held reason={s}", .{if (self.scheme_request_held) "scheme_request_held" else "read_held"});
                    self.theme_dirty = true;
                    self.unanswered_light = guess;
                    return;
                }
                debug_trace.logf("theme", "theme_read_unanswered settled=environment light={s}", .{if (guess) "true" else "false"});
                self.settled_update = .{ .light = guess, .from_launch_probe = from_launch_probe };
            }
            return;
        };
        self.notification_light = null;
        if (self.reportIsOwnEcho()) {
            debug_trace.logf("theme", "theme_report_dropped reason=own_background", .{});
            return;
        }
        self.settled_update = .{ .light = light, .from_launch_probe = from_launch_probe };
    }

    /// A clipboard reply start that stops matching is a broken reply, not
    /// keys: its bytes are dropped, and `byte`, which broke it, is read on
    /// its own.
    fn dropBrokenClipboardStart(self: *Monitor, byte: u8, now_ms: i64) FeedResult {
        const dropped = self.candidate[0 .. self.candidate_len - 1];
        debug_trace.logf(
            "theme",
            "theme clipboard reply start dropped bytes={d} reason=broken_reply",
            .{dropped.len},
        );
        self.noteAbandonedControlString(dropped);
        if (dropped.len >= 3 and std.mem.startsWith(u8, dropped, "\x1b[?")) {
            self.abandoned_private_csi = true;
        }
        self.osc11_filter_sticky_drop = true;
        self.clearCandidate();
        return self.feed(byte, now_ms);
    }

    fn clearCandidate(self: *Monitor) void {
        self.candidate_len = 0;
        self.candidate_deadline_ms = 0;
        self.candidate_started_ms = 0;
        self.candidate_held_across_gap = false;
        self.candidate_holds_clipboard = false;
        self.candidate_synthetic_prefix_len = 0;
        self.candidate_held_for_expected_reply = false;
    }

    fn expectsDa1Reply(self: *const Monitor, now_ms: i64) bool {
        if (self.expected_da1_deadline_ms == 0 or now_ms >= self.expected_da1_deadline_ms or now_ms >= self.expected_da1_cap_ms) return false;
        return self.da1_received < self.da1_sent or
            self.query_state == .awaiting_response_fence or
            self.query_state == .awaiting_background;
    }

    fn expectedCandidateDeadlineMs(self: *const Monitor, candidate: []const u8, now_ms: i64) ?i64 {
        if (candidate.len < 2 or candidate[0] != 0x1b) return null;
        if (self.osc11_unanswered and now_ms < self.expected_osc11_cap_ms) {
            if (std.mem.startsWith(u8, osc11_prefix, candidate) or
                std.mem.startsWith(u8, candidate, osc11_confirmed_prefix))
            {
                if (self.candidate_synthetic_prefix_len > 0 and !std.mem.startsWith(u8, candidate, osc11_confirmed_prefix)) {
                    return @min(self.expected_osc11_cap_ms, io_mod.addMillis(now_ms, osc11_synthetic_header_hold_ms));
                }
                return self.expected_osc11_cap_ms;
            }
        }
        if (self.expectsDa1Reply(now_ms)) {
            const matches_da1 = theme_protocol.classifyPrimaryDeviceAttributes(candidate) == .pending;
            const matches_report = std.mem.startsWith(u8, dark_response, candidate) or
                std.mem.startsWith(u8, light_response, candidate);
            const matches_decrpm = clipboard_replies and
                (std.mem.startsWith(u8, "\x1b[?5522;", candidate) or
                    std.mem.startsWith(u8, candidate, "\x1b[?5522;"));
            if (matches_da1 or matches_report or matches_decrpm) {
                const cap_ms = if (self.expected_da1_cap_ms > 0)
                    self.expected_da1_cap_ms
                else
                    io_mod.addMillis(now_ms, max_expected_reply_hold_ms);
                return @min(cap_ms, io_mod.addMillis(now_ms, background_response_timeout_ms));
            }
        }
        const report_deadline = if (self.query_state == .awaiting_report) @max(self.query_state.awaiting_report, self.expected_report_deadline_ms) else self.expected_report_deadline_ms;
        if (report_deadline != 0 and report_deadline > now_ms and (std.mem.startsWith(u8, dark_response, candidate) or std.mem.startsWith(u8, light_response, candidate))) return report_deadline;
        return null;
    }

    fn deferCandidate(self: *Monitor) void {
        if (self.candidate_len == 0) return;
        std.debug.assert(self.deferred_start == self.deferred_len);
        const begin: u8 = @min(self.candidate_synthetic_prefix_len, self.candidate_len);
        const len = self.candidate_len - begin;
        if (len > 0) {
            @memcpy(self.deferred[0..len], self.candidate[begin..self.candidate_len]);
            self.deferred_start = 0;
            self.deferred_len = len;
            self.deferred_started_ms = self.candidate_started_ms;
            // Any reply-shaped candidate (`candidate_len >= 3`, e.g. `\x1b[?`,
            // `\x1b]1`) that timed out in `theme_monitor` was held as a
            // potential reply prefix (except a synthetic post-lone-ESC `]` at
            // `synthetic_prefix_len == 1`); bare 2-byte `\x1b[` and lone user
            // `ESC` (`candidate_len == 1`) remain trusted.
            self.deferred_from_reply_hold = (self.candidate_len >= 3 or self.candidate_held_for_expected_reply) and
                self.candidate_synthetic_prefix_len != 1;
        }
        self.clearCandidate();
    }

    fn forwardCandidate(self: *Monitor) FeedResult {
        var forwarded = ForwardBytes{};
        const begin: u8 = @min(self.candidate_synthetic_prefix_len, self.candidate_len);
        const len = self.candidate_len - begin;
        @memcpy(forwarded.storage[0..len], self.candidate[begin..self.candidate_len]);
        forwarded.len = len;
        forwarded.buffered_len = len -| 1;
        forwarded.buffered_started_ms = self.candidate_started_ms;
        forwarded.held_prefix_len = if (len > 1) len - 1 else 0;
        forwarded.held_across_gap = self.candidate_held_across_gap;
        // Bytes before the disproving final byte (`len - 1`) are untrusted
        // whenever they formed a reply-specific private CSI (`\x1b[?...`) or
        // OSC/DCS control-string prefix regardless of read boundary (so a
        // coalesced malformed reply absorbing a Deny digit still latches the
        // sticky guard), or any held prefix across a read boundary / expected
        // reply. Bare 2-byte `\x1b[` + arrow (`candidate_len == 3`) and
        // single-read non-private CSI (`\x1b[200~`, `\x1b[I`/`\x1b[O`, CSI-u)
        // stay trusted (`RULES.md` D9, RULES S1).
        const candidate = self.candidate[begin..self.candidate_len];
        const is_expected_private_cpr = self.private_cursor_reply_expected and
            self.candidate_synthetic_prefix_len == 0 and
            cursor_probe.isTaggedPrivateResponse(candidate);
        const is_private_csi_or_control_prefix = self.candidate_len >= 4 and self.candidate[0] == 0x1b and
            ((self.candidate[1] == '[' and self.candidate[2] == '?') or
                self.candidate[1] == ']' or
                self.candidate[1] == 'P');
        const was_reply_prefix = (!is_expected_private_cpr and
            (self.candidate_held_for_expected_reply or is_private_csi_or_control_prefix)) or
            (self.candidate_held_across_gap and self.candidate_len >= 4 and self.candidate[0] == 0x1b);
        forwarded.replay_prefix_len = if (was_reply_prefix and self.candidate_synthetic_prefix_len == 0 and len > 0)
            len - 1
        else
            0;
        if (self.candidate_len == 2 and self.candidate[0] == 0x1b and
            self.osc11_unanswered and self.candidate_started_ms < self.expected_osc11_cap_ms)
        {
            self.osc11_lone_esc_at_ms = self.candidate_started_ms;
        }
        if (self.candidate_len >= 4 and !is_expected_private_cpr) {
            const prefix = self.candidate[0 .. self.candidate_len - 1];
            if (std.mem.startsWith(u8, prefix, "\x1b[?")) {
                if (self.candidate_held_across_gap or (std.mem.findScalar(u8, "RnutmMIO", self.candidate[self.candidate_len - 1]) == null and !(self.candidate[self.candidate_len - 1] == 'y' and prefix[prefix.len - 1] == '$'))) self.abandoned_private_csi = true;
            } else if (std.mem.startsWith(u8, prefix, "\x1b]")) {
                self.abandoned_saw_esc = false;
                self.noteAbandonedControlString(prefix);
            }
        }
        self.clearCandidate();
        return .{ .forward = forwarded };
    }

    /// Forwards an invalid candidate prefix while keeping its trailing `0x1b`
    /// as the start of the next escape sequence so a truncated prefix (such as
    /// `ESC [` from a split CPR) cannot blind the monitor to a following DA1
    /// or OSC 11 reply (`RULES.md` S1).
    fn forwardCandidateRetainingEscape(self: *Monitor, now_ms: i64) FeedResult {
        const begin: u8 = @min(self.candidate_synthetic_prefix_len, self.candidate_len - 1);
        const prefix_len = (self.candidate_len - 1) - begin;
        var forwarded = ForwardBytes{};
        @memcpy(forwarded.storage[0..prefix_len], self.candidate[begin .. self.candidate_len - 1]);
        forwarded.len = prefix_len;
        forwarded.buffered_len = prefix_len;
        forwarded.buffered_started_ms = self.candidate_started_ms;
        forwarded.held_prefix_len = prefix_len;
        forwarded.held_across_gap = true;
        const was_reply_prefix = self.candidate_held_for_expected_reply or
            (self.candidate_len >= 4 and self.candidate[0] == 0x1b);
        forwarded.replay_prefix_len = if (was_reply_prefix and self.candidate_synthetic_prefix_len == 0)
            prefix_len
        else
            0;
        if (self.candidate_len >= 3) {
            const prefix = self.candidate[0 .. self.candidate_len - 1];
            if ((prefix.len >= 3 and std.mem.startsWith(u8, prefix, "\x1b[?")) or
                (prefix.len == 2 and std.mem.eql(u8, prefix, "\x1b[") and self.da1_received < self.da1_sent))
            {
                self.abandoned_private_csi = true;
            } else if (prefix.len >= 3 and std.mem.startsWith(u8, prefix, "\x1b]")) {
                self.abandoned_saw_esc = false;
                self.noteAbandonedControlString(prefix);
            }
        }
        self.candidate[0] = 0x1b;
        self.candidate_len = 1;
        self.candidate_holds_clipboard = false;
        self.candidate_synthetic_prefix_len = 0;
        self.candidate_held_for_expected_reply = false;
        self.candidate_started_ms = now_ms;
        self.candidate_held_across_gap = false;
        self.candidate_deadline_ms = self.loneEscapeCandidateDeadlineMs(now_ms);
        return .{ .forward = forwarded };
    }

    fn forwardCandidateWith(self: *Monitor, byte: u8) FeedResult {
        const begin: u8 = @min(self.candidate_synthetic_prefix_len, self.candidate_len);
        const held_len = self.candidate_len - begin;
        const was_held = (self.candidate_held_for_expected_reply or self.candidate_len >= 3) and
            self.candidate_synthetic_prefix_len == 0;
        var forwarded = ForwardBytes{};
        @memcpy(forwarded.storage[0..held_len], self.candidate[begin..self.candidate_len]);
        forwarded.storage[held_len] = byte;
        forwarded.len = held_len + 1;
        forwarded.buffered_len = held_len;
        forwarded.buffered_started_ms = self.candidate_started_ms;
        forwarded.held_prefix_len = held_len;
        forwarded.held_across_gap = self.candidate_held_across_gap;
        forwarded.replay_prefix_len = if (was_held) held_len else 0;
        self.clearCandidate();
        return .{ .forward = forwarded };
    }
};

const dark_response = "\x1b[?997;1n";
const light_response = "\x1b[?997;2n";
const osc11_confirmed_prefix = "\x1b]11;";
const osc11_prefix = "\x1b]11;rgb:";

fn isOsc11BodyByte(byte: u8) bool {
    return switch (byte) {
        '0'...'9', 'a'...'f', 'A'...'F', 'r', 'g', ':', '/', ';', ' ', '#' => true,
        else => false,
    };
}

/// Validates that a DA1 reply (`\x1b[?Ps;...c`) has a known VT/xterm
/// conformance class (`1, 4, 6, 7, 12, 60..65`) and only known DEC/xterm
/// attribute codes (`0..29, 32, 38, 42, 44, 45, 46, 52, 314`) so corrupted
/// replies that absorbed user digits (e.g. `232`, `322`, `632`) can never
/// poison the session DA1 baseline (`RULES.md` D9, RULES S1).
fn isValidCanonicalDa1(candidate: []const u8) bool {
    if (candidate.len < 5 or !std.mem.startsWith(u8, candidate, "\x1b[?") or candidate[candidate.len - 1] != 'c') {
        return false;
    }
    const body = candidate[3 .. candidate.len - 1];
    if (body.len == 0) return false;
    var iter = std.mem.splitScalar(u8, body, ';');
    var first = true;
    while (iter.next()) |part| {
        if (part.len == 0) {
            if (first) return false;
            continue;
        }
        const val = std.fmt.parseUnsigned(u16, part, 10) catch return false;
        if (first) {
            first = false;
            const valid_class = switch (val) {
                1, 4, 6, 7, 12, 60...65 => true,
                else => false,
            };
            if (!valid_class) return false;
        } else {
            const valid_attr = switch (val) {
                0...29, 32, 38, 42, 44, 45, 46, 52, 314 => true,
                else => false,
            };
            if (!valid_attr) return false;
        }
    }
    return !first;
}

/// Returns true only when `candidate` is a well-formed `\x1b]11;rgb:R/G/B`
/// reply with equal hex channel widths (`1..4` hex digits each, e.g. `RR/GG/BB`
/// or `RRRR/GGGG/BBBB`), proving no stray user digit corrupted the payload.
fn osc11ReplyHasCleanEqualChannels(candidate: []const u8) bool {
    if (!std.mem.startsWith(u8, candidate, osc11_prefix)) return false;
    const term_len: usize = if (std.mem.endsWith(u8, candidate, "\x1b\\"))
        2
    else if (std.mem.endsWith(u8, candidate, "\x07"))
        1
    else
        return false;
    const body = candidate[osc11_prefix.len .. candidate.len - term_len];
    var it = std.mem.splitScalar(u8, body, '/');
    const r = it.next() orelse return false;
    const g = it.next() orelse return false;
    const b = it.next() orelse return false;
    if (it.next() != null) return false;
    if (r.len == 0 or r.len > 4 or r.len != g.len or g.len != b.len) return false;
    for ([_][]const u8{ r, g, b }) |chan| {
        for (chan) |ch| {
            if (!std.ascii.isHex(ch)) return false;
        }
    }
    return true;
}

fn shouldWatchMacosAppearance(
    term_program: ?[]const u8,
    tmux: ?[]const u8,
    ssh_connection: ?[]const u8,
) bool {
    const program = term_program orelse return false;
    return std.mem.eql(u8, program, "Apple_Terminal") and tmux == null and ssh_connection == null;
}

var macos_appearance_changed = std.atomic.Value(bool).init(false);
var macos_appearance_token: u8 = 0;
var macos_appearance_observers: usize = 0;

/// Watches `AppleInterfaceThemeChangedNotification` on macOS using `dlopen`
/// (matching `native_keychain.zig`, avoiding `linkFramework` so Linux
/// cross-builds stay self-contained). Never spawned on a thread; drained
/// non-blockingly from the main event loop.
const MacosAppearanceWatcher = if (builtin.target.os.tag == .macos and !builtin.is_test) struct {
    const cf_path = "/System/Library/Frameworks/CoreFoundation.framework/CoreFoundation";
    const notif_name = "AppleInterfaceThemeChangedNotification";
    const utf8_encoding: u32 = 0x08000100;
    const deliver_immediately: isize = 4;

    const Callback = *const fn (?*anyopaque, ?*anyopaque, ?*const anyopaque, ?*const anyopaque, ?*const anyopaque) callconv(.c) void;
    const GetCenterFn = *const fn () callconv(.c) ?*anyopaque;
    const AddObserverFn = *const fn (*anyopaque, *const anyopaque, Callback, *const anyopaque, ?*const anyopaque, isize) callconv(.c) void;
    const RemoveObserverFn = *const fn (*anyopaque, *const anyopaque, ?*const anyopaque, ?*const anyopaque) callconv(.c) void;
    const CreateStringFn = *const fn (?*anyopaque, [*:0]const u8, u32) callconv(.c) ?*const anyopaque;
    const ReleaseFn = *const fn (*const anyopaque) callconv(.c) void;
    const RunInModeFn = *const fn (*const anyopaque, f64, u8) callconv(.c) i32;

    const Active = struct {
        lib: std.DynLib,
        center: *anyopaque,
        name: *const anyopaque,
        default_mode: *const anyopaque,
        remove_observer: RemoveObserverFn,
        release: ReleaseFn,
        run_in_mode: RunInModeFn,
    };

    state: union(enum) { uninitialized, disabled, active: Active } = .uninitialized,

    fn onNotification(_: ?*anyopaque, _: ?*anyopaque, _: ?*const anyopaque, _: ?*const anyopaque, _: ?*const anyopaque) callconv(.c) void {
        macos_appearance_changed.store(true, .release);
    }

    fn isActive(self: *const @This()) bool {
        return self.state == .active;
    }

    fn disable(self: *@This()) void {
        self.deinit();
        self.state = .disabled;
    }

    fn deinit(self: *@This()) void {
        switch (self.state) {
            .active => |*a| {
                if (macos_appearance_observers > 0) macos_appearance_observers -= 1;
                if (macos_appearance_observers == 0) {
                    a.remove_observer(a.center, &macos_appearance_token, a.name, null);
                }
                a.release(a.name);
                a.lib.close();
                self.state = .uninitialized;
            },
            .uninitialized, .disabled => {},
        }
    }

    fn poll(self: *@This()) bool {
        if (self.state == .uninitialized) self.init();
        const active = switch (self.state) {
            .active => |a| a,
            .uninitialized, .disabled => return false,
        };
        _ = active.run_in_mode(active.default_mode, 0.0, 0);
        return macos_appearance_changed.swap(false, .acq_rel);
    }

    fn init(self: *@This()) void {
        if (!shouldWatchMacosAppearance(
            io_mod.getenv("TERM_PROGRAM"),
            io_mod.getenv("TMUX"),
            io_mod.getenv("SSH_CONNECTION"),
        )) {
            self.state = .disabled;
            return;
        }
        var lib = std.DynLib.open(cf_path) catch |err| {
            debug_trace.logf("theme", "theme_appearance_watcher_unavailable step=open err={t}", .{err});
            self.state = .disabled;
            return;
        };
        const get_center = lib.lookup(GetCenterFn, "CFNotificationCenterGetDistributedCenter") orelse {
            lib.close();
            self.state = .disabled;
            return;
        };
        const add_observer = lib.lookup(AddObserverFn, "CFNotificationCenterAddObserver") orelse {
            lib.close();
            self.state = .disabled;
            return;
        };
        const remove_observer = lib.lookup(RemoveObserverFn, "CFNotificationCenterRemoveObserver") orelse {
            lib.close();
            self.state = .disabled;
            return;
        };
        const create_string = lib.lookup(CreateStringFn, "CFStringCreateWithCString") orelse {
            lib.close();
            self.state = .disabled;
            return;
        };
        const release = lib.lookup(ReleaseFn, "CFRelease") orelse {
            lib.close();
            self.state = .disabled;
            return;
        };
        const run_in_mode = lib.lookup(RunInModeFn, "CFRunLoopRunInMode") orelse {
            lib.close();
            self.state = .disabled;
            return;
        };
        const mode_ptr = lib.lookup(*const *const anyopaque, "kCFRunLoopDefaultMode") orelse {
            lib.close();
            self.state = .disabled;
            return;
        };
        const center = get_center() orelse {
            lib.close();
            self.state = .disabled;
            return;
        };
        const name = create_string(null, notif_name, utf8_encoding) orelse {
            lib.close();
            self.state = .disabled;
            return;
        };
        macos_appearance_changed.store(false, .release);
        if (macos_appearance_observers == 0) {
            add_observer(center, &macos_appearance_token, onNotification, name, null, deliver_immediately);
        }
        macos_appearance_observers += 1;
        self.state = .{ .active = .{
            .lib = lib,
            .center = center,
            .name = name,
            .default_mode = mode_ptr.*,
            .remove_observer = remove_observer,
            .release = release,
            .run_in_mode = run_in_mode,
        } };
        debug_trace.logf("theme", "theme_appearance_watcher_started", .{});
    }
} else struct {
    fn isActive(_: *const @This()) bool {
        return false;
    }
    fn disable(_: *@This()) void {}
    fn deinit(_: *@This()) void {}
    fn poll(_: *@This()) bool {
        return false;
    }
};

fn forwardByte(byte: u8) FeedResult {
    var forwarded = ForwardBytes{};
    forwarded.storage[0] = byte;
    forwarded.len = 1;
    return .{ .forward = forwarded };
}

fn forwardBufferedByte(byte: u8, started_ms: i64) FeedResult {
    var forwarded = ForwardBytes{};
    forwarded.storage[0] = byte;
    forwarded.len = 1;
    forwarded.buffered_len = 1;
    forwarded.buffered_started_ms = started_ms;
    return .{ .forward = forwarded };
}

const response_fence = "\x1b[?1;2c";

fn beginBackgroundSampleForTest(monitor: *Monitor, now_ms: i64) !void {
    try std.testing.expectEqual(QueryRequest.response_fence, monitor.takeQueryRequest(now_ms).?);
    for (response_fence) |byte| _ = monitor.feed(byte, now_ms + 1);
    try std.testing.expectEqual(QueryRequest.background, monitor.takeQueryRequest(now_ms + 2).?);
}

test "theme monitor is due when a held reply start reaches its deadline" {
    var monitor = Monitor{};
    monitor.start();
    try std.testing.expect(!monitor.due(std.math.maxInt(i64)));
    try std.testing.expectEqual(@as(?i32, null), monitor.nextInputWakeMs(0));

    // A lone `0x1b` keeps `response_idle_timeout_ms` (75 ms) so split CSI/SS3/mouse/reply
    // introducers still pair, while preserving its original arrival timestamp for handoff.
    _ = monitor.feed(0x1b, 0);
    try std.testing.expectEqual(@as(?i32, @intCast(response_idle_timeout_ms)), monitor.nextInputWakeMs(0));
    try std.testing.expectEqual(@as(?i32, 1), monitor.nextInputWakeMs(response_idle_timeout_ms - 1));
    try std.testing.expect(!monitor.due(response_idle_timeout_ms - 1));
    monitor.poll(response_idle_timeout_ms - 1);
    try std.testing.expectEqual(@as(usize, 1), monitor.candidate_len);
    try std.testing.expectEqual(@as(?i32, 0), monitor.nextInputWakeMs(response_idle_timeout_ms));
    try std.testing.expect(monitor.due(response_idle_timeout_ms));
    monitor.poll(response_idle_timeout_ms);
    try std.testing.expectEqual(@as(usize, 0), monitor.candidate_len);
    try std.testing.expectEqual(@as(i64, 0), monitor.deferredArrivalMs());
    try std.testing.expectEqual(@as(?i32, 0), monitor.nextInputWakeMs(response_idle_timeout_ms));
    try std.testing.expectEqual(@as(?u8, 0x1b), monitor.takeDeferredByte());
    try std.testing.expect(monitor.consumeDeferredInputDispatch());

    // A multi-byte reply prefix (`ESC [`) also keeps `response_idle_timeout_ms` (75 ms).
    try std.testing.expectEqual(FeedResult.pending, monitor.feed(0x1b, 100));
    try std.testing.expectEqual(FeedResult.pending, monitor.feed('[', 100));
    try std.testing.expect(!monitor.due(100 + response_idle_timeout_ms - 1));
    try std.testing.expect(monitor.due(100 + response_idle_timeout_ms));
    monitor.poll(100 + response_idle_timeout_ms);
    try std.testing.expectEqual(@as(usize, 0), monitor.candidate_len);
    try std.testing.expectEqual(@as(i64, 100), monitor.deferredArrivalMs());
}

test "theme monitor preserves buffered Escape arrival timestamp across forward and double-Esc" {
    var monitor = Monitor{};
    monitor.start();

    // Lone Esc at t=1_000 followed by '/' at t=1_035: forwarded batch keeps
    // 1_000 for the buffered 0x1b and 1_035 for the incoming '/'.
    try std.testing.expectEqual(FeedResult.pending, monitor.feed(0x1b, 1_000));
    const slash = monitor.feed('/', 1_035);
    try std.testing.expect(slash == .forward);
    try std.testing.expectEqualStrings("\x1b/", slash.forward.slice());
    try std.testing.expectEqual(@as(i64, 1_000), slash.forward.arrivalMsAt(0, 1_035));
    try std.testing.expectEqual(@as(i64, 1_035), slash.forward.arrivalMsAt(1, 1_035));

    // Double Esc: first Esc arrived at t=2_000, second at t=2_040 -> forwarded
    // first Esc preserves 2_000 while candidate holds the second Esc at 2_040.
    try std.testing.expectEqual(FeedResult.pending, monitor.feed(0x1b, 2_000));
    const second = monitor.feed(0x1b, 2_040);
    try std.testing.expect(second == .forward);
    try std.testing.expectEqualStrings("\x1b", second.forward.slice());
    try std.testing.expectEqual(@as(i64, 2_000), second.forward.arrivalMsAt(0, 2_040));
    try std.testing.expectEqual(@as(i64, 2_040), monitor.candidate_started_ms);
}

test "theme monitor queues a fenced background sample for a theme notification" {
    var monitor = Monitor{};
    monitor.start();

    for (dark_response) |byte| {
        _ = monitor.feed(byte, 0);
    }

    try std.testing.expectEqual(QueryRequest.response_fence, monitor.takeQueryRequest(0).?);
    try std.testing.expect(monitor.takeQueryRequest(0) == null);
    for (response_fence) |byte| _ = monitor.feed(byte, 1);
    try std.testing.expectEqual(QueryRequest.background, monitor.takeQueryRequest(2).?);
    try std.testing.expect(monitor.takeQueryRequest(2) == null);
}

test "while the terminal has fx's background, a flip settles from the color-scheme report and asks nothing" {
    var monitor = Monitor{};
    monitor.start();
    monitor.noteOwnBackground(true);
    // A dark theme's background, and the terminal turns light.
    for (light_response) |byte| _ = monitor.feed(byte, 0);
    try std.testing.expect(monitor.takeQueryRequest(0) == null);
    const update = monitor.takeSettledUpdate().?;
    try std.testing.expect(update.light);
    try std.testing.expect(update.rgb == null);
    // A rearm's answer settles the same way.
    for (dark_response) |byte| _ = monitor.feed(byte, 1);
    try std.testing.expect(monitor.takeQueryRequest(1) == null);
    try std.testing.expect(!monitor.takeSettledUpdate().?.light);
}

test "inside tmux, a report while the pane shows fx's background is fx's own echo, so it is dropped and fx does not rearm" {
    var monitor = Monitor{};
    monitor.start();
    monitor.noteOwnBackground(true);
    monitor.report_follows_background = true;
    // tmux derives the report from the pane, which fx's dark color now fills.
    for (dark_response) |byte| _ = monitor.feed(byte, 0);
    try std.testing.expect(monitor.takeQueryRequest(0) == null);
    try std.testing.expect(monitor.takeSettledUpdate() == null);
    try std.testing.expect(!monitor.takeRearmRequest(mode_rearm.interval_ms * 2));
}

test "when fx gives its background back it reads the terminal's own mode again" {
    var monitor = Monitor{};
    monitor.start();
    monitor.noteOwnBackground(true);
    try std.testing.expect(monitor.takeQueryRequest(0) == null);
    monitor.noteOwnBackground(false);
    try std.testing.expectEqual(QueryRequest.response_fence, monitor.takeQueryRequest(1).?);
    for (response_fence) |byte| _ = monitor.feed(byte, 2);
    try std.testing.expectEqual(QueryRequest.background, monitor.takeQueryRequest(3).?);
    for ("\x1b]11;rgb:ffff/ffff/ffff\x1b\\") |byte| _ = monitor.feed(byte, 4);
    for (response_fence) |byte| _ = monitor.feed(byte, 5);
    try std.testing.expect(monitor.takeSettledUpdate().?.light);
    // Holding it again, or never having held it, asks nothing.
    monitor.noteOwnBackground(false);
    try std.testing.expect(monitor.takeQueryRequest(6) == null);
}

test "a background read is written at once, nothing before start, and waits for a report while fx holds its background" {
    // Before start the monitor reads no replies, so a query would type its
    // reply into the composer.
    var stopped = Monitor{};
    try std.testing.expectEqual(BackgroundRead.not_started, stopped.startBackgroundRead(true, true, 0));
    try std.testing.expect(stopped.takeQueryRequest(0) == null);

    // While the terminal shows fx's background,
    // a query would read fx's color, so fx asks nothing, and the guess
    // waits the read's deadline for a report instead of settling at once.
    var owned = Monitor{};
    owned.start();
    owned.noteOwnBackground(true);
    try std.testing.expectEqual(BackgroundRead.waiting, owned.startBackgroundRead(null, true, 0));
    try std.testing.expect(owned.takeQueryRequest(0) == null);
    owned.poll(report_timeout_ms);
    try std.testing.expect(owned.takeSettledUpdate() == null);
    try std.testing.expectEqual(BackgroundRead.waiting, owned.startBackgroundRead(true, true, 10));
    try std.testing.expect(owned.takeQueryRequest(11) == null);
    owned.poll(10 + report_timeout_ms - 1);
    try std.testing.expect(owned.takeSettledUpdate() == null);
    owned.poll(10 + report_timeout_ms);
    try std.testing.expect(owned.takeSettledUpdate().?.light);
    // A report that comes while the guess waits settles at once.
    try std.testing.expectEqual(BackgroundRead.waiting, owned.startBackgroundRead(true, true, 1000));
    for (dark_response) |byte| _ = owned.feed(byte, 1001);
    try std.testing.expect(!owned.takeSettledUpdate().?.light);
    owned.poll(1000 + report_timeout_ms);
    try std.testing.expect(owned.takeSettledUpdate() == null);

    var monitor = Monitor{};
    monitor.start();
    try std.testing.expectEqual(BackgroundRead.write_query, monitor.startBackgroundRead(null, true, 1));
    try std.testing.expect(monitor.takeQueryRequest(1) == null);
    // fx's background, set after the query went out, leaves the reply the
    // terminal's own.
    monitor.noteOwnBackground(true);
    for ("\x1b]11;rgb:ffff/ffff/ffff\x1b\\" ++ response_fence) |byte| _ = monitor.feed(byte, 4);
    try std.testing.expect(monitor.takeSettledUpdate().?.light);

    // A terminal that never answers leaves no update at the deadline.
    var silent = Monitor{};
    silent.start();
    try std.testing.expectEqual(BackgroundRead.write_query, silent.startBackgroundRead(null, true, 5));
    silent.poll(5 + background_response_timeout_ms);
    try std.testing.expect(silent.takeSettledUpdate() == null);

    // During a paste the read waits for the loop's next query.
    var paste = Monitor{};
    paste.start();
    try std.testing.expectEqual(BackgroundRead.waiting, paste.startBackgroundRead(true, false, 0));
    try std.testing.expectEqual(QueryRequest.response_fence, paste.takeQueryRequest(1).?);

    // A read already out takes the new guess instead of a second query.
    var twice = Monitor{};
    twice.start();
    try std.testing.expectEqual(BackgroundRead.write_query, twice.startBackgroundRead(null, true, 0));
    try std.testing.expectEqual(BackgroundRead.waiting, twice.startBackgroundRead(false, true, 1));
    twice.poll(background_response_timeout_ms);
    try std.testing.expect(!twice.takeSettledUpdate().?.light);
}

test "a report of the reply's mode keeps the reply, in either order, when fx then sets its background in tmux" {
    // In a light tmux pane, `/theme holly-dark` out of a pin gets the light
    // reply and tmux's light report. The report must not replace the reply:
    // once the frame sets holly's background, the report would settle as
    // fx's own echo and be dropped, so holly would stay dark.
    const light_reply = "\x1b]11;rgb:ffff/ffff/ffff\x1b\\";
    const light_report = "\x1b[?997;2n";
    for ([_]bool{ true, false }) |reply_first| {
        errdefer std.debug.print("reply first {}\n", .{reply_first});
        var monitor = Monitor{};
        monitor.start();
        monitor.report_follows_background = true;
        try std.testing.expectEqual(BackgroundRead.write_query, monitor.startBackgroundRead(null, true, 0));
        if (reply_first) {
            for (light_reply ++ response_fence ++ light_report) |byte| _ = monitor.feed(byte, 1);
        } else {
            for (light_report ++ light_reply ++ response_fence) |byte| _ = monitor.feed(byte, 1);
        }
        // The read is done in either order, so the
        // monitor asks nothing more, before fx sets its background as after.
        try std.testing.expect(monitor.takeQueryRequest(2) == null);
        monitor.noteOwnBackground(true);
        try std.testing.expect(monitor.takeQueryRequest(2) == null);
        monitor.poll(2 + background_response_timeout_ms);
        const update = monitor.takeSettledUpdate() orelse return error.TestUnexpectedResult;
        try std.testing.expect(update.light);
        try std.testing.expect(update.rgb != null);
    }

    // A report of the other mode is newer than the reply and still wins.
    var flip = Monitor{};
    flip.start();
    try std.testing.expectEqual(BackgroundRead.write_query, flip.startBackgroundRead(null, true, 0));
    for (light_reply ++ response_fence ++ dark_response) |byte| _ = flip.feed(byte, 1);
    flip.noteOwnBackground(true);
    try std.testing.expect(flip.takeQueryRequest(2) == null);
    try std.testing.expect(!flip.takeSettledUpdate().?.light);
}

test "a report of the reply's mode that comes before the reply leaves one query and an idle monitor" {
    // The reply that settles clears the mark the report set on the read, so
    // a theme without its own background sends no second fence and OSC 11
    // query.
    var monitor = Monitor{};
    monitor.start();
    try std.testing.expectEqual(BackgroundRead.write_query, monitor.startBackgroundRead(null, true, 0));
    for ("\x1b[?997;2n" ++ "\x1b]11;rgb:ffff/ffff/ffff\x1b\\" ++ response_fence) |byte| _ = monitor.feed(byte, 1);
    const update = monitor.takeSettledUpdate().?;
    try std.testing.expect(update.light);
    try std.testing.expect(update.rgb != null);
    try std.testing.expect(monitor.takeQueryRequest(2) == null);
    try std.testing.expect(monitor.query_state == .idle);
    try std.testing.expect(!monitor.theme_dirty);
}

test "a reply that a report of its mode came before also ends the read a paste left to the loop" {
    // A read is out when a switch during a paste leaves its read to the
    // loop, and a report of the reply's mode comes first. The reply settles
    // and clears the mark, and the switch's read must not stay owed with
    // nothing left to start it.
    var monitor = Monitor{};
    monitor.start();
    try std.testing.expectEqual(BackgroundRead.write_query, monitor.startBackgroundRead(null, true, 0));
    try std.testing.expectEqual(BackgroundRead.waiting, monitor.startBackgroundRead(null, false, 1));
    for (light_response ++ "\x1b]11;rgb:ffff/ffff/ffff\x1b\\" ++ response_fence) |byte| _ = monitor.feed(byte, 2);
    const update = monitor.takeSettledUpdate().?;
    try std.testing.expect(update.light);
    try std.testing.expect(update.rgb != null);
    try std.testing.expect(monitor.takeQueryRequest(3) == null);
    try std.testing.expect(monitor.query_state == .idle);
    try std.testing.expect(!monitor.theme_dirty);
    try std.testing.expect(!monitor.read_held);
}

test "a report of the other mode that comes while a read waits wins over the read's reply" {
    // A second switch out of a pin, while the first read waits, keeps the
    // report's mark, so the read's stale reply never settles over the newer
    // report (`tests/tla/theme/TerminalColors.tla`
    // Follows).
    var monitor = Monitor{};
    monitor.start();
    try std.testing.expectEqual(BackgroundRead.write_query, monitor.startBackgroundRead(null, true, 0));
    for (light_response) |byte| _ = monitor.feed(byte, 1);
    try std.testing.expectEqual(BackgroundRead.waiting, monitor.startBackgroundRead(null, true, 2));
    for ("\x1b]11;rgb:0000/0000/0000\x1b\\" ++ response_fence) |byte| _ = monitor.feed(byte, 3);
    try std.testing.expect(monitor.takeSettledUpdate() == null);
    // The loop reads the background again, and its reply settles.
    try beginBackgroundSampleForTest(&monitor, 4);
    for ("\x1b]11;rgb:ffff/ffff/ffff\x1b\\" ++ response_fence) |byte| _ = monitor.feed(byte, 7);
    try std.testing.expect(monitor.takeSettledUpdate().?.light);
}

test "a read that starts while a fence is out waits for it, so a reply from before the fence never settles" {
    // A switch's read never replaces the fence that is out, so an old OSC 11
    // reply still on the wire before that fence never takes the read's place.
    var monitor = Monitor{};
    monitor.start();
    for (dark_response) |byte| _ = monitor.feed(byte, 0);
    try std.testing.expectEqual(QueryRequest.response_fence, monitor.takeQueryRequest(0).?);
    try std.testing.expectEqual(BackgroundRead.waiting, monitor.startBackgroundRead(null, true, 1));
    for ("\x1b]11;rgb:ffff/ffff/ffff\x1b\\" ++ response_fence) |byte| _ = monitor.feed(byte, 2);
    try std.testing.expect(monitor.takeSettledUpdate() == null);
    try std.testing.expectEqual(QueryRequest.background, monitor.takeQueryRequest(3).?);
    for ("\x1b]11;rgb:0000/0000/0000\x1b\\" ++ response_fence) |byte| _ = monitor.feed(byte, 4);
    try std.testing.expect(!monitor.takeSettledUpdate().?.light);
}

test "a read's deadline during a paste keeps a switch's guess until the scheme request it held goes out" {
    // From the theme reads model (`tests/tla/theme/ThemeReads.tla`
    // GuessLast): a read was out to a terminal that answers no OSC 11, a
    // switch during a paste held its scheme request, and the read's deadline
    // in the paste settled COLORFGBG's guess before the report could answer.
    var monitor = Monitor{};
    monitor.start();
    try std.testing.expectEqual(BackgroundRead.write_query, monitor.startBackgroundRead(null, true, 0));
    try std.testing.expectEqual(BackgroundRead.waiting, monitor.startBackgroundRead(true, false, 1));
    monitor.holdSchemeRequest();
    monitor.poll(background_response_timeout_ms);
    try std.testing.expect(monitor.takeSettledUpdate() == null);
    // The paste ends: the loop sends the held request, then reads again.
    try std.testing.expect(monitor.takeHeldSchemeRequest());
    try std.testing.expectEqual(QueryRequest.response_fence, monitor.takeQueryRequest(2).?);
    for (dark_response ++ response_fence) |byte| _ = monitor.feed(byte, 3);
    try std.testing.expectEqual(QueryRequest.background, monitor.takeQueryRequest(4).?);
    for (response_fence) |byte| _ = monitor.feed(byte, 5);
    monitor.poll(4 + background_response_timeout_ms);
    try std.testing.expect(!monitor.takeSettledUpdate().?.light);
}

test "a read's deadline during a paste leaves a held switch's read to the loop, also with no guess" {
    // With no COLORFGBG, or a mode fx already learned, the read's deadline in
    // the paste keeps the mark, so a terminal that sends no report is still
    // read after the paste.
    var monitor = Monitor{};
    monitor.start();
    try std.testing.expectEqual(BackgroundRead.write_query, monitor.startBackgroundRead(null, true, 0));
    try std.testing.expectEqual(BackgroundRead.waiting, monitor.startBackgroundRead(null, false, 1));
    monitor.holdSchemeRequest();
    monitor.poll(background_response_timeout_ms);
    try std.testing.expect(monitor.takeSettledUpdate() == null);
    try std.testing.expect(monitor.takeHeldSchemeRequest());
    try std.testing.expectEqual(@as(?QueryRequest, .response_fence), monitor.takeQueryRequest(2));
    for (response_fence) |byte| _ = monitor.feed(byte, 3);
    try std.testing.expectEqual(QueryRequest.background, monitor.takeQueryRequest(4).?);
    for ("\x1b]11;rgb:ffff/ffff/ffff\x1b\\" ++ response_fence) |byte| _ = monitor.feed(byte, 5);
    try std.testing.expect(monitor.takeSettledUpdate().?.light);
}

test "a read's deadline after the loop sent a held switch's request still leaves that switch's read to the loop" {
    // From the theme reads model (`tests/tla/theme/ThemeReads.tla`
    // ReadDone): the paste ended and the loop sent the held request while
    // an earlier read was still out, so its deadline came after the request
    // and cleared the mark of the switch's read.
    var monitor = Monitor{};
    monitor.start();
    try std.testing.expectEqual(BackgroundRead.write_query, monitor.startBackgroundRead(null, true, 0));
    try std.testing.expectEqual(BackgroundRead.waiting, monitor.startBackgroundRead(null, false, 1));
    monitor.holdSchemeRequest();
    try std.testing.expect(monitor.takeHeldSchemeRequest());
    try std.testing.expectEqual(@as(?QueryRequest, null), monitor.takeQueryRequest(2));
    monitor.poll(background_response_timeout_ms);
    try std.testing.expectEqual(@as(?QueryRequest, .response_fence), monitor.takeQueryRequest(background_response_timeout_ms + 1));
}

test "a read's deadline after the loop sent a held switch's request keeps the switch's guess until that read ends" {
    // The earlier read's deadline comes after the loop sent the held
    // request, while the switch's read is still owed to the loop, and must
    // not settle COLORFGBG's dark guess before that read can find a light
    // terminal.
    for ([_]bool{ true, false }) |terminal_answers| {
        errdefer std.debug.print("terminal answers: {}\n", .{terminal_answers});
        var monitor = Monitor{};
        monitor.start();
        try std.testing.expectEqual(BackgroundRead.write_query, monitor.startBackgroundRead(null, true, 0));
        try std.testing.expectEqual(BackgroundRead.waiting, monitor.startBackgroundRead(false, false, 1));
        monitor.holdSchemeRequest();
        try std.testing.expect(monitor.takeHeldSchemeRequest());
        try std.testing.expectEqual(@as(?QueryRequest, null), monitor.takeQueryRequest(2));
        monitor.poll(background_response_timeout_ms);
        try std.testing.expectEqual(@as(?ThemeUpdate, null), monitor.takeSettledUpdate());
        // The loop reads for the held switch.
        const read_ms = background_response_timeout_ms + 1;
        try std.testing.expectEqual(@as(?QueryRequest, .response_fence), monitor.takeQueryRequest(read_ms));
        for (response_fence) |byte| _ = monitor.feed(byte, read_ms);
        try std.testing.expectEqual(QueryRequest.background, monitor.takeQueryRequest(read_ms).?);
        try std.testing.expectEqual(@as(?ThemeUpdate, null), monitor.takeSettledUpdate());
        if (terminal_answers) {
            for ("\x1b]11;rgb:ffff/ffff/ffff\x1b\\" ++ response_fence) |byte| _ = monitor.feed(byte, read_ms);
            try std.testing.expect(monitor.takeSettledUpdate().?.light);
        } else {
            // With no answer, the guess settles at that read's own deadline.
            monitor.poll(read_ms + background_response_timeout_ms);
            try std.testing.expect(!monitor.takeSettledUpdate().?.light);
        }
    }
}

test "a monitor that is not started asks nothing when fx gives its background back" {
    // Giving the background back marks the read, and a stopped monitor must
    // not write a fence whose reply nothing reads.
    var stopped = Monitor{};
    stopped.noteOwnBackground(true);
    stopped.noteOwnBackground(false);
    try std.testing.expectEqual(@as(?QueryRequest, null), stopped.takeQueryRequest(0));
}

test "a terminal that answers a held read's fence and query late is still read" {
    // The fence's reply comes 800 ms late, after the read's 200 ms deadline,
    // and a light terminal must not settle on COLORFGBG's dark guess.
    const late_ms: i64 = 800;
    var monitor = Monitor{};
    monitor.start();
    try std.testing.expectEqual(BackgroundRead.waiting, monitor.startBackgroundRead(false, false, 0));
    monitor.holdSchemeRequest();
    try std.testing.expect(monitor.takeHeldSchemeRequest());
    try std.testing.expectEqual(QueryRequest.response_fence, monitor.takeQueryRequest(1).?);
    monitor.poll(1 + late_ms);
    try std.testing.expectEqual(@as(?ThemeUpdate, null), monitor.takeSettledUpdate());
    for (response_fence) |byte| _ = monitor.feed(byte, 1 + late_ms);
    try std.testing.expectEqual(QueryRequest.background, monitor.takeQueryRequest(2 + late_ms).?);
    monitor.poll(2 + 2 * late_ms);
    try std.testing.expect(monitor.takeSettledUpdate() == null);
    for ("\x1b]11;rgb:ffff/ffff/ffff\x1b\\" ++ response_fence) |byte| _ = monitor.feed(byte, 2 + 2 * late_ms);
    try std.testing.expect(monitor.takeSettledUpdate().?.light);
}

test "a guess that waits for a report reads the terminal once fx gives its background back" {
    // Before, the deadline settled the guess and dropped the read that the
    // release asked for, so a stale guess stayed in a terminal, such as
    // tmux, that sends no report for the release.
    var monitor = Monitor{};
    monitor.start();
    monitor.noteOwnBackground(true);
    try std.testing.expectEqual(BackgroundRead.waiting, monitor.startBackgroundRead(true, true, 0));
    monitor.noteOwnBackground(false);
    try std.testing.expectEqual(QueryRequest.response_fence, monitor.takeQueryRequest(1).?);
    for (response_fence) |byte| _ = monitor.feed(byte, 2);
    try std.testing.expectEqual(QueryRequest.background, monitor.takeQueryRequest(3).?);
    for ("\x1b]11;rgb:0000/0000/0000\x1b\\" ++ response_fence) |byte| _ = monitor.feed(byte, 4);
    try std.testing.expect(!monitor.takeSettledUpdate().?.light);
    // The guess went with the answer.
    monitor.poll(3 + background_response_timeout_ms);
    try std.testing.expect(monitor.takeSettledUpdate() == null);

    // A terminal that answers nothing: the guess at the new query's deadline.
    var silent = Monitor{};
    silent.start();
    silent.noteOwnBackground(true);
    _ = silent.startBackgroundRead(true, true, 0);
    silent.noteOwnBackground(false);
    try std.testing.expectEqual(QueryRequest.response_fence, silent.takeQueryRequest(1).?);
    silent.poll(background_response_timeout_ms);
    try std.testing.expect(silent.takeSettledUpdate() == null);
    silent.poll(1 + background_response_timeout_ms);
    try std.testing.expect(silent.takeSettledUpdate().?.light);
}

test "frames keep the terminal's background until a held read's query is out, then owe one frame" {
    // The frames of a switch held by a paste keep the terminal's background,
    // so the read after the paste still asks and does not settle on the guess
    // (`tests/tla/theme/ThemeReads.tla` FrameBg,
    // ReadsTerminal).
    var monitor = Monitor{};
    try std.testing.expect(!monitor.keepsTerminalBackground());
    monitor.start();
    try std.testing.expect(!monitor.keepsTerminalBackground());

    try std.testing.expectEqual(BackgroundRead.waiting, monitor.startBackgroundRead(true, false, 0));
    monitor.holdSchemeRequest();
    try std.testing.expect(monitor.keepsTerminalBackground());
    monitor.noteBackgroundKept();
    try std.testing.expect(!monitor.takeBackgroundRelease());
    try std.testing.expect(monitor.takeHeldSchemeRequest());
    try std.testing.expectEqual(QueryRequest.response_fence, monitor.takeQueryRequest(1).?);
    try std.testing.expect(monitor.keepsTerminalBackground());
    for (response_fence) |byte| _ = monitor.feed(byte, 2);
    try std.testing.expect(monitor.keepsTerminalBackground());
    try std.testing.expect(!monitor.takeBackgroundRelease());
    // The query is out, and the terminal answers it before it reads a later
    // background.
    try std.testing.expectEqual(QueryRequest.background, monitor.takeQueryRequest(3).?);
    try std.testing.expect(!monitor.keepsTerminalBackground());
    try std.testing.expect(monitor.takeBackgroundRelease());
    try std.testing.expect(!monitor.takeBackgroundRelease());
    for ("\x1b]11;rgb:ffff/ffff/ffff\x1b\\" ++ response_fence) |byte| _ = monitor.feed(byte, 4);
    try std.testing.expect(monitor.takeSettledUpdate().?.light);
    try std.testing.expect(!monitor.keepsTerminalBackground());

    // While the terminal shows fx's background, a read asks nothing, so no
    // frame keeps the terminal's.
    monitor.noteOwnBackground(true);
    try std.testing.expectEqual(BackgroundRead.waiting, monitor.startBackgroundRead(true, false, 5));
    try std.testing.expect(!monitor.keepsTerminalBackground());
    // Once fx gives it back, the read it owes keeps it until its query.
    monitor.noteOwnBackground(false);
    try std.testing.expect(monitor.keepsTerminalBackground());
}

test "a read owed again while a query is out keeps the terminal's background until the loop asks again" {
    // fx gives its background back, or a switch comes during a paste, while a
    // read's query is out. The monitor drops that query's reply for the read
    // owed since, so no frame may give the terminal fx's background first:
    // the read would ask nothing and the switch would keep a theme of the
    // wrong mode (`tests/tla/theme/ThemeReads.tla`
    // FrameBg, ReadsTerminal).
    const frame = struct {
        /// What the app's frame does: keep the terminal's background for a
        /// read, or give it fx's.
        fn run(monitor: *Monitor) void {
            if (monitor.keepsTerminalBackground()) monitor.noteBackgroundKept() else monitor.noteOwnBackground(true);
        }
    }.run;
    const own_light_reply = "\x1b]11;rgb:ffff/ffff/ffff\x1b\\";
    for ([_]enum { give_back, held_switch }{ .give_back, .held_switch }) |mark| {
        errdefer std.debug.print("mark {t}\n", .{mark});
        var monitor = Monitor{};
        monitor.start();
        try std.testing.expectEqual(BackgroundRead.write_query, monitor.startBackgroundRead(null, true, 0));
        switch (mark) {
            .give_back => {
                // The query is out, so a frame gives the terminal fx's
                // background, and then fx gives it back.
                frame(&monitor);
                try std.testing.expect(monitor.own_background);
                monitor.noteOwnBackground(false);
            },
            .held_switch => try std.testing.expectEqual(BackgroundRead.waiting, monitor.startBackgroundRead(null, false, 1)),
        }
        try std.testing.expect(monitor.keepsTerminalBackground());
        frame(&monitor);
        try std.testing.expect(!monitor.own_background);

        // The terminal answers in order, with its own color, and the read
        // owed since drops the reply.
        for (own_light_reply ++ response_fence) |byte| _ = monitor.feed(byte, 2);
        try std.testing.expect(monitor.takeSettledUpdate() == null);
        try std.testing.expect(monitor.keepsTerminalBackground());
        try std.testing.expect(!monitor.takeBackgroundRelease());
        // The loop asks again, and only then may a frame give the terminal
        // fx's background.
        try std.testing.expectEqual(QueryRequest.response_fence, monitor.takeQueryRequest(3).?);
        for (response_fence) |byte| _ = monitor.feed(byte, 4);
        try std.testing.expectEqual(QueryRequest.background, monitor.takeQueryRequest(5).?);
        try std.testing.expect(!monitor.keepsTerminalBackground());
        try std.testing.expect(monitor.takeBackgroundRelease());
        for (own_light_reply ++ response_fence) |byte| _ = monitor.feed(byte, 6);
        try std.testing.expect(monitor.takeSettledUpdate().?.light);
    }
}

test "a background read settles its guess only when the terminal answers neither its query nor with a report" {
    // A switch out of a pinned theme waits for the terminal's answer before
    // it takes COLORFGBG's mode, so a stale COLORFGBG never draws a theme
    // that the terminal's reply then changes.
    const dark_reply = "\x1b]11;rgb:0000/0000/0000\x1b\\";
    const Case = struct { name: []const u8, replies: []const u8, report: ?[]const u8, light: ?bool };
    for ([_]Case{
        // The background reply wins over the guess.
        .{ .name = "reply", .replies = dark_reply ++ response_fence, .report = null, .light = false },
        // A color-scheme report wins over it too.
        .{ .name = "report", .replies = response_fence, .report = dark_response, .light = false },
        // Only the fence comes back: the guess, at the query's deadline.
        .{ .name = "fence only", .replies = response_fence, .report = null, .light = true },
    }) |case| {
        errdefer std.debug.print("case {s}\n", .{case.name});
        var monitor = Monitor{};
        monitor.start();
        try std.testing.expectEqual(BackgroundRead.write_query, monitor.startBackgroundRead(true, true, 0));
        if (case.report) |report| {
            for (report) |byte| _ = monitor.feed(byte, 1);
        }
        for (case.replies) |byte| _ = monitor.feed(byte, 3);
        monitor.poll(background_response_timeout_ms);
        const settled = monitor.takeSettledUpdate();
        try std.testing.expectEqual(case.light, if (settled) |update| update.light else null);
        // Nothing more settles later.
        monitor.poll(10 * background_response_timeout_ms);
        try std.testing.expect(monitor.takeSettledUpdate() == null);
    }

    // No answer at all, not even the fence: the guess at the deadline.
    var silent = Monitor{};
    silent.start();
    try std.testing.expectEqual(BackgroundRead.write_query, silent.startBackgroundRead(false, true, 0));
    silent.poll(background_response_timeout_ms - 1);
    try std.testing.expect(silent.takeSettledUpdate() == null);
    silent.poll(background_response_timeout_ms);
    try std.testing.expect(!silent.takeSettledUpdate().?.light);
}

test "a fence answered after fx set its own background sends no OSC 11 query" {
    var monitor = Monitor{};
    monitor.start();
    for (light_response) |byte| _ = monitor.feed(byte, 0);
    try std.testing.expectEqual(QueryRequest.response_fence, monitor.takeQueryRequest(0).?);
    monitor.noteOwnBackground(true);
    for (response_fence) |byte| _ = monitor.feed(byte, 1);
    try std.testing.expect(monitor.takeQueryRequest(2) == null);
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
    try std.testing.expect(monitor.takeQueryRequest(6) == null);
}

test "inside tmux, a query from before fx's background that times out settles no mode from fx's own echo" {
    var monitor = Monitor{};
    monitor.start();
    try feedTmuxEchoDuringQueryForTest(&monitor);
    monitor.poll(background_response_timeout_ms + 2);
    try std.testing.expect(monitor.takeSettledUpdate() == null);
    try std.testing.expect(monitor.takeQueryRequest(background_response_timeout_ms + 3) == null);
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

test "theme monitor drains stale backgrounds before sampling" {
    var monitor = Monitor{};
    monitor.start();
    for (light_response) |byte| _ = monitor.feed(byte, 0);
    try std.testing.expectEqual(QueryRequest.response_fence, monitor.takeQueryRequest(0).?);

    for ("\x1b]11;rgb:1c1c/1c1c/1c1c\x1b\\") |byte| _ = monitor.feed(byte, 1);
    for (response_fence) |byte| _ = monitor.feed(byte, 2);
    try std.testing.expect(monitor.takeSettledUpdate() == null);

    try std.testing.expectEqual(QueryRequest.background, monitor.takeQueryRequest(3).?);
    for (response_fence) |byte| _ = monitor.feed(byte, 4);
    try std.testing.expect(monitor.takeSettledUpdate() == null);
    for ("\x1b]11;rgb:ffff/ffff/ffff\x1b\\") |byte| _ = monitor.feed(byte, 4);
    for (response_fence) |byte| _ = monitor.feed(byte, 5);

    const update = monitor.takeSettledUpdate().?;
    try std.testing.expect(update.light);
    try std.testing.expectEqual(@as(u8, 0xff), update.rgb.?.r);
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
    try std.testing.expect(monitor.takeQueryRequest(timed_out_ms) == null);
    try std.testing.expect(monitor.takeQueryRequest(timed_out_ms + 10_000) == null);
}

test "theme monitor settles the notification after a query write failure" {
    var monitor = Monitor{};
    monitor.start();
    for (light_response) |byte| _ = monitor.feed(byte, 0);
    _ = monitor.takeQueryRequest(0).?;

    monitor.failQuery(1);
    const fallback = monitor.takeSettledUpdate().?;
    try std.testing.expect(fallback.light);
    try std.testing.expect(fallback.rgb == null);
    try std.testing.expect(monitor.takeQueryRequest(10_000) == null);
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
    try std.testing.expectEqual(QueryRequest.response_fence, monitor.takeQueryRequest(0).?);

    try std.testing.expect(monitor.feed(0x1b, 1) == .pending);
    const forwarded = monitor.feed(response_fence[0], 1).forward;
    try std.testing.expectEqualStrings("\x1b", forwarded.slice());
    for (response_fence[1..]) |byte| _ = monitor.feed(byte, 1);

    try std.testing.expectEqual(QueryRequest.background, monitor.takeQueryRequest(2).?);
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
    try std.testing.expect(monitor.takeQueryRequest(3) == null);

    for ("\x1b]11;rgb:0000/0000/0000\x07") |byte| _ = monitor.feed(byte, 4);
    for (response_fence) |byte| _ = monitor.feed(byte, 5);
    try std.testing.expect(monitor.takeSettledUpdate() == null);

    try beginBackgroundSampleForTest(&monitor, 6);
    for ("\x1b]11;rgb:ffff/ffff/ffff\x07") |byte| _ = monitor.feed(byte, 9);
    for (response_fence) |byte| _ = monitor.feed(byte, 10);
    try std.testing.expect(monitor.takeSettledUpdate().?.light);
}

test "theme monitor remains idle without a theme notification" {
    var monitor = Monitor{};
    monitor.start();

    try std.testing.expect(monitor.takeQueryRequest(0) == null);
    try std.testing.expect(monitor.takeQueryRequest(1000) == null);
    try std.testing.expect(monitor.takeQueryRequest(60_000) == null);
}

test "theme monitor forwards a full malformed OSC candidate without dropping its next byte" {
    var monitor = Monitor{};
    monitor.start();
    for (dark_response) |byte| _ = monitor.feed(byte, 0);
    try std.testing.expectEqual(QueryRequest.response_fence, monitor.takeQueryRequest(0).?);

    var candidate: [max_candidate_bytes]u8 = undefined;
    @memcpy(candidate[0..osc11_prefix.len], osc11_prefix);
    @memset(candidate[osc11_prefix.len..], 'x');
    for (candidate) |byte| {
        try std.testing.expect(switch (monitor.feed(byte, 1)) {
            .pending => true,
            .consumed, .forward, .clipboard_packet, .clipboard_mode, .image_support => false,
        });
    }

    const forwarded = switch (monitor.feed('y', 1)) {
        .forward => |bytes| bytes,
        .pending, .consumed, .clipboard_packet, .clipboard_mode, .image_support => return error.TestExpectedForward,
    };
    try std.testing.expectEqual(@as(usize, max_candidate_bytes + 1), forwarded.slice().len);
    try std.testing.expectEqual(@as(u8, 'y'), forwarded.slice()[max_candidate_bytes]);
}

test "theme monitor rearms notifications once per interval after startup" {
    var monitor = Monitor{};
    try std.testing.expect(!monitor.takeRearmRequest(0));

    monitor.start();
    // Startup has just turned notifications on, so the first check only
    // schedules the next rearm.
    try std.testing.expect(!monitor.takeRearmRequest(1_000));
    try std.testing.expect(!monitor.takeRearmRequest(1_000 + mode_rearm.interval_ms - 1));
    try std.testing.expect(monitor.takeRearmRequest(1_000 + mode_rearm.interval_ms));
    try std.testing.expect(!monitor.takeRearmRequest(1_000 + mode_rearm.interval_ms + 1));
}

test "theme monitor rearms at once on request" {
    var monitor = Monitor{};
    monitor.start();
    try std.testing.expect(!monitor.takeRearmRequest(0));

    monitor.requestRearm();
    try std.testing.expect(monitor.takeRearmRequest(1));
    try std.testing.expect(!monitor.takeRearmRequest(2));
    try std.testing.expect(monitor.takeRearmRequest(1 + mode_rearm.interval_ms));
}

test "theme monitor waits for a running theme refresh before it rearms" {
    var monitor = Monitor{};
    monitor.start();
    monitor.requestRearm();

    for (light_response) |byte| _ = monitor.feed(byte, 0);
    try std.testing.expect(!monitor.takeRearmRequest(0));
    try std.testing.expectEqual(QueryRequest.response_fence, monitor.takeQueryRequest(0).?);
    try std.testing.expect(!monitor.takeRearmRequest(1));

    monitor.poll(background_response_timeout_ms);
    try std.testing.expect(monitor.takeSettledUpdate().?.light);
    try std.testing.expect(monitor.takeRearmRequest(background_response_timeout_ms));
}

test "theme monitor settles a rearm answer for an unchanged theme" {
    var monitor = Monitor{};
    monitor.start();
    monitor.requestRearm();
    try std.testing.expect(monitor.takeRearmRequest(0));

    // The color scheme answer starts the same fenced background sample as a
    // notification, and settles to the terminal's current colors.
    for (dark_response) |byte| _ = monitor.feed(byte, 1);
    try beginBackgroundSampleForTest(&monitor, 1);
    for ("\x1b]11;rgb:1c1c/1c1c/1c1c\x1b\\") |byte| _ = monitor.feed(byte, 4);
    for (response_fence) |byte| _ = monitor.feed(byte, 5);

    const update = monitor.takeSettledUpdate().?;
    try std.testing.expect(!update.light);
    try std.testing.expectEqual(@as(u8, 0x1c), update.rgb.?.r);
    try std.testing.expect(monitor.takeQueryRequest(6) == null);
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
    try std.testing.expectEqual(QueryRequest.response_fence, monitor.takeQueryRequest(0).?);

    for ("\x1b[?5522;0$y") |byte| _ = monitor.feed(byte, 1);
    for (response_fence) |byte| _ = monitor.feed(byte, 2);
    try std.testing.expectEqual(QueryRequest.background, monitor.takeQueryRequest(3).?);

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

test "theme monitor settles launch background probe asynchronously and releases held scheme request on DA1" {
    // Terminal answers OSC 11 + DA1.
    var answered = Monitor{};
    answered.start();
    try std.testing.expect(!answered.expectsControlStringReply());
    answered.noteLaunchBackgroundQuerySent(null, 1_000);
    try std.testing.expect(answered.expectsControlStringReply());
    answered.holdSchemeRequest();
    try std.testing.expect(!answered.takeHeldSchemeRequest());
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
    try std.testing.expect(answered.takeHeldSchemeRequest());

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
    try std.testing.expect(!fence_only.ownsInput());
    try std.testing.expect(!fence_only.expectsControlStringReply());
    try std.testing.expect(fence_only.takeSettledUpdate() == null);
    try std.testing.expect(fence_only.takeHeldSchemeRequest());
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
    try std.testing.expect(!monitor.ownsInput());
    try std.testing.expect(!monitor.expectsControlStringReply());
    try std.testing.expect(monitor.takeHeldSchemeRequest());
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
    try std.testing.expectEqual(QueryRequest.response_fence, monitor.takeQueryRequest(400).?);
    for (response_fence) |byte| _ = monitor.feed(byte, 405);
    try std.testing.expectEqual(QueryRequest.background, monitor.takeQueryRequest(410).?);
    try std.testing.expect(monitor.feed(0x1b, 460) == .pending);
    try std.testing.expect(!monitor.due(410 + response_idle_timeout_ms - 1));
    try std.testing.expect(monitor.due(410 + response_idle_timeout_ms));
}

test "decision fence retains ownership of incomplete CSI reply prefixes across stalls and clears fence on completion" {
    const decrpm = "\x1b[?5522;2$y";
    const da1 = "\x1b[?62;22c";

    // Every split point from the bare CSI introducer (`ESC [`) through the penultimate
    // byte of DECRPM and DA1 stays owned by theme_monitor past 75 ms and 1000 ms stalls.
    for (2..decrpm.len) |decrpm_split| {
        for (2..da1.len) |da1_split| {
            var monitor = Monitor{};
            monitor.start();
            monitor.beginDecisionFenceWithProbes(0);

            var now_ms: i64 = 1_000;
            for (decrpm[0..decrpm_split]) |byte| {
                try std.testing.expectEqual(FeedResult.pending, monitor.feed(byte, now_ms));
            }
            now_ms += 2_000;
            try std.testing.expect(!monitor.due(now_ms));
            monitor.poll(now_ms);
            try std.testing.expectEqual(@as(?u8, null), monitor.takeDeferredByte());
            try std.testing.expectEqual(@as(?clipboard_protocol.DroppedStart, null), monitor.takeDroppedClipboardStart());

            for (decrpm[decrpm_split .. decrpm.len - 1]) |byte| {
                try std.testing.expectEqual(FeedResult.pending, monitor.feed(byte, now_ms));
            }
            const decrpm_res = monitor.feed(decrpm[decrpm.len - 1], now_ms);
            try std.testing.expect(decrpm_res == .clipboard_mode);
            try std.testing.expect(monitor.decisionFencePending());

            for (da1[0..da1_split]) |byte| {
                try std.testing.expectEqual(FeedResult.pending, monitor.feed(byte, now_ms));
            }
            now_ms += 2_000;
            try std.testing.expect(!monitor.due(now_ms));
            monitor.poll(now_ms);
            try std.testing.expectEqual(@as(?u8, null), monitor.takeDeferredByte());

            for (da1[da1_split .. da1.len - 1]) |byte| {
                try std.testing.expectEqual(FeedResult.pending, monitor.feed(byte, now_ms));
            }
            try std.testing.expectEqual(FeedResult.consumed, monitor.feed(da1[da1.len - 1], now_ms));
            try std.testing.expect(!monitor.decisionFencePending());
            try std.testing.expect(!monitor.hasPendingInput());
        }
    }

    // Normal keys still forward immediately while a decision fence is pending:
    // arrow keys, Shift+Tab, Kitty CSI-u, plain keys, and bare Esc (75 ms).
    var monitor = Monitor{};
    monitor.start();
    monitor.beginDecisionFenceWithProbes(0);
    for ([_][]const u8{ "\x1b[A", "\x1b[B", "\x1b[Z", "\x1b[13u" }) |seq| {
        var out: [16]u8 = undefined;
        var out_len: usize = 0;
        for (seq) |byte| {
            switch (monitor.feed(byte, 5_000)) {
                .pending => {},
                .forward => |forwarded| {
                    @memcpy(out[out_len..][0..forwarded.len], forwarded.slice());
                    out_len += forwarded.len;
                },
                else => return error.TestExpectedForward,
            }
        }
        try std.testing.expectEqualStrings(seq, out[0..out_len]);
    }
    try std.testing.expectEqual(FeedResult.pending, monitor.feed(0x1b, 6_000));
    try std.testing.expect(monitor.due(6_000 + response_idle_timeout_ms));
    monitor.poll(6_000 + response_idle_timeout_ms);
    try std.testing.expectEqual(@as(?u8, 0x1b), monitor.takeDeferredByte());
    try std.testing.expect(monitor.consumeDeferredInputDispatch());
}

test "decision fence CSI candidate drops cleanly with debug_trace on Escape, Ctrl+C, and surface close" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const trace_path = try std.Io.Dir.path.join(alloc, &.{ root, "theme-fence-drop.log" });
    defer alloc.free(trace_path);

    debug_trace.resetForTest();
    defer debug_trace.resetForTest();
    try debug_trace.configureForTestWithScopes(alloc, trace_path, "theme");

    // 1. Escape interrupts a stalled CSI candidate and allows a fresh arrow key.
    {
        var monitor = Monitor{};
        monitor.start();
        monitor.beginDecisionFenceWithProbes(0);
        for ("\x1b[?62;") |byte| try std.testing.expectEqual(FeedResult.pending, monitor.feed(byte, 100));
        try std.testing.expectEqual(FeedResult.pending, monitor.feed(0x1b, 400));
        try std.testing.expectEqual(FeedResult.pending, monitor.feed('[', 400));
        const res = monitor.feed('B', 400);
        try std.testing.expect(res == .forward);
        try std.testing.expectEqualStrings("\x1b[B", res.forward.slice());
    }

    // 2. Ctrl+C drops a stalled CSI candidate and forwards 0x03 immediately.
    {
        var monitor = Monitor{};
        monitor.start();
        monitor.beginDecisionFenceWithProbes(0);
        for ("\x1b[?5522;") |byte| try std.testing.expectEqual(FeedResult.pending, monitor.feed(byte, 100));
        const res = monitor.feed(0x03, 400);
        try std.testing.expect(res == .forward);
        try std.testing.expectEqualSlices(u8, &.{0x03}, res.forward.slice());
    }

    // 3. Closing the decision surface drops held CSI bytes cleanly so composer input resumes.
    {
        var monitor = Monitor{};
        monitor.start();
        monitor.beginDecisionFenceWithProbes(0);
        for ("\x1b[?") |byte| try std.testing.expectEqual(FeedResult.pending, monitor.feed(byte, 100));
        monitor.clearDecisionFence();
        try std.testing.expect(!monitor.hasPendingInput());
        const res = monitor.feed('a', 400);
        try std.testing.expect(res == .forward);
        try std.testing.expectEqualSlices(u8, "a", res.forward.slice());
    }

    debug_trace.shutdown();
    var file = try std.Io.Dir.openFileAbsolute(std.testing.io, trace_path, .{});
    defer file.close(std.testing.io);
    const trace = try io_mod.readFileToEnd(alloc, &file, 64 * 1024);
    defer alloc.free(trace);
    try std.testing.expect(std.mem.find(u8, trace, "decision_fence_csi_candidate_dropped bytes=6 reason=escape") != null);
    try std.testing.expect(std.mem.find(u8, trace, "decision_fence_csi_candidate_dropped bytes=8 reason=ctrl_c") != null);
    try std.testing.expect(std.mem.find(u8, trace, "decision_fence_csi_candidate_dropped bytes=3 reason=surface_closed") != null);
}

test "clearDecisionFence preserves bare CSI introducer for paste handoff while dropping private CSI prefixes" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const trace_path = try std.Io.Dir.path.join(alloc, &.{ root, "theme-fence-bare-csi.log" });
    defer alloc.free(trace_path);

    debug_trace.resetForTest();
    defer debug_trace.resetForTest();
    try debug_trace.configureForTestWithScopes(alloc, trace_path, "theme");

    // 1. Bare `ESC [` held on a pending decision fence survives `clearDecisionFence`
    //    so a following `'2'` (from `\x1b[200~`) forwards `ESC [ 2` intact.
    {
        var monitor = Monitor{};
        monitor.start();
        monitor.beginDecisionFenceWithProbes(0);
        for ("\x1b[") |byte| try std.testing.expectEqual(FeedResult.pending, monitor.feed(byte, 100));
        try std.testing.expect(!monitor.due(500));
        monitor.clearDecisionFence();
        try std.testing.expect(!monitor.decisionFencePending());
        try std.testing.expect(monitor.hasPendingInput());
        const res = monitor.feed('2', 500);
        try std.testing.expect(res == .forward);
        try std.testing.expectEqualStrings("\x1b[2", res.forward.slice());
    }

    // 2. Bare `ESC [` preserved across `clearDecisionFence` hands off via `poll`
    //    (`deferCandidate` -> `takeDeferredByte`) when no byte arrives immediately.
    {
        var monitor = Monitor{};
        monitor.start();
        monitor.beginDecisionFenceWithProbes(0);
        for ("\x1b[") |byte| try std.testing.expectEqual(FeedResult.pending, monitor.feed(byte, 100));
        monitor.clearDecisionFence();
        try std.testing.expect(monitor.due(100 + response_idle_timeout_ms));
        monitor.poll(100 + response_idle_timeout_ms);
        try std.testing.expectEqual(@as(?u8, 0x1b), monitor.takeDeferredByte());
        try std.testing.expect(monitor.consumeDeferredInputDispatch());
        try std.testing.expectEqual(@as(?u8, '['), monitor.takeDeferredByte());
        try std.testing.expect(monitor.consumeDeferredInputDispatch());
        try std.testing.expectEqual(@as(?u8, null), monitor.takeDeferredByte());
    }

    // 3. `ESC [ ?` (`candidate_len >= 3`, already distinguishable from `\x1b[200~`)
    //    is still dropped cleanly on `clearDecisionFence` with `debug_trace`.
    {
        var monitor = Monitor{};
        monitor.start();
        monitor.beginDecisionFenceWithProbes(0);
        for ("\x1b[?") |byte| try std.testing.expectEqual(FeedResult.pending, monitor.feed(byte, 100));
        monitor.clearDecisionFence();
        try std.testing.expect(!monitor.hasPendingInput());
        const res = monitor.feed('a', 500);
        try std.testing.expect(res == .forward);
        try std.testing.expectEqualSlices(u8, "a", res.forward.slice());
    }

    debug_trace.shutdown();
    var file = try std.Io.Dir.openFileAbsolute(std.testing.io, trace_path, .{});
    defer file.close(std.testing.io);
    const trace = try io_mod.readFileToEnd(alloc, &file, 64 * 1024);
    defer alloc.free(trace);
    try std.testing.expect(std.mem.find(u8, trace, "decision_fence_csi_candidate_dropped bytes=2") == null);
    try std.testing.expect(std.mem.find(u8, trace, "decision_fence_csi_candidate_dropped bytes=3 reason=surface_closed") != null);
}

test "theme monitor propagates held_across_gap provenance for private CSI across 40/50/60 ms gaps" {
    for ([_][]const u8{ "\x1b[?", "\x1b[?1;2" }) |prefix| {
        for ([_]i64{ 40, 50, 60 }) |gap_ms| {
            var monitor = Monitor{};
            defer monitor.deinit();
            monitor.start();

            for (prefix) |byte| {
                try std.testing.expectEqual(FeedResult.pending, monitor.feed(byte, 1000));
            }
            const res = monitor.feed('n', 1000 + gap_ms);
            try std.testing.expect(res == .forward);
            try std.testing.expect(res.forward.held_across_gap);
            try std.testing.expectEqual(@as(u8, @intCast(prefix.len)), res.forward.held_prefix_len);
            try std.testing.expectEqual(@as(usize, prefix.len + 1), res.forward.slice().len);
        }
    }

    // Whole unknown private CSI arriving in one read at 0 ms gap never sets held_across_gap.
    {
        var monitor = Monitor{};
        defer monitor.deinit();
        monitor.start();
        for ("\x1b[?99") |byte| {
            try std.testing.expectEqual(FeedResult.pending, monitor.feed(byte, 2000));
        }
        const res = monitor.feed('n', 2000);
        try std.testing.expect(res == .forward);
        try std.testing.expect(!res.forward.held_across_gap);
    }
}

test "macos appearance watcher gate and refresh request" {
    try std.testing.expect(shouldWatchMacosAppearance("Apple_Terminal", null, null));
    try std.testing.expect(!shouldWatchMacosAppearance("ghostty", null, null));
    try std.testing.expect(!shouldWatchMacosAppearance("rex", null, null));
    try std.testing.expect(!shouldWatchMacosAppearance(null, null, null));
    try std.testing.expect(!shouldWatchMacosAppearance("Apple_Terminal", "/tmp/tmux-501/default,1,0", null));
    try std.testing.expect(!shouldWatchMacosAppearance("Apple_Terminal", null, "1.2.3.4 1234 5.6.7.8 22"));

    var monitor = Monitor{};
    defer monitor.deinit();
    monitor.noteSystemAppearanceChanged();
    try std.testing.expectEqual(@as(?QueryRequest, null), monitor.takeQueryRequest(0));

    monitor.start();
    monitor.noteOwnBackground(true);
    monitor.noteSystemAppearanceChanged();
    try std.testing.expectEqual(@as(?QueryRequest, null), monitor.takeQueryRequest(0));

    monitor.noteOwnBackground(false);
    // Clear the give-back refresh queued by noteOwnBackground(false).
    monitor.theme_dirty = false;
    monitor.noteSystemAppearanceChanged();
    try std.testing.expectEqual(QueryRequest.response_fence, monitor.takeQueryRequest(10).?);
    for (response_fence) |byte| _ = monitor.feed(byte, 11);
    try std.testing.expectEqual(QueryRequest.background, monitor.takeQueryRequest(12).?);
    for ("\x1b]11;rgb:1e1e/1e1e/1e1e\x07" ++ response_fence) |byte| _ = monitor.feed(byte, 13);
    const update = monitor.takeSettledUpdate().?;
    try std.testing.expect(!update.light);
    try std.testing.expectEqual(@as(u8, 0x1e), update.rgb.?.r);

    // Receiving a mode 2031 report records saw_color_scheme_report.
    try std.testing.expect(!monitor.saw_color_scheme_report);
    for (light_response) |byte| _ = monitor.feed(byte, 20);
    try std.testing.expect(monitor.saw_color_scheme_report);
}

test "expected launch OSC 11 and DA1 replies hold across 500ms gaps and CPR progress up to the 15s cap" {
    var monitor = Monitor{};
    monitor.start();
    monitor.noteLaunchBackgroundQuerySent(false, 0);

    // Earlier launch CPR chunks advance the reply-stream progress window past
    // the initial 1 s query timeout without exceeding the 15 s cap.
    monitor.noteReplyStreamProgress(600);
    monitor.noteReplyStreamProgress(1_200);
    monitor.noteReplyStreamProgress(1_800);

    const osc11 = "\x1b]11;rgb:0000/0000/0000\x1b\\";
    const da1 = "\x1b[?62;22c";
    var now_ms: i64 = 2_000;
    var i: usize = 0;
    while (i < osc11.len) : (i += 2) {
        const end = @min(i + 2, osc11.len);
        for (osc11[i..end]) |b| {
            const res = monitor.feed(b, now_ms);
            try std.testing.expect(res == .pending or res == .consumed);
        }
        now_ms += 500;
        monitor.poll(now_ms);
        try std.testing.expectEqual(@as(?u8, null), monitor.takeDeferredByte());
    }
    i = 0;
    while (i < da1.len) : (i += 2) {
        const end = @min(i + 2, da1.len);
        for (da1[i..end]) |b| {
            const res = monitor.feed(b, now_ms);
            try std.testing.expect(res == .pending or res == .consumed);
        }
        now_ms += 500;
        monitor.poll(now_ms);
        try std.testing.expectEqual(@as(?u8, null), monitor.takeDeferredByte());
    }
    const update = monitor.takeSettledUpdate() orelse return error.TestUnexpectedResult;
    try std.testing.expect(!update.light);
    try std.testing.expect(!monitor.osc11_unanswered);
    try std.testing.expectEqual(@as(u64, 1), monitor.da1_received);
    try std.testing.expect(!monitor.hasPendingInput());
}

test "dribbled OSC 11 reply absorbs 1-byte and 2-byte chunks across concurrent keys and 15s cap without stealing introducer" {
    // 1. 1-byte dribble at 900 ms with concurrent typing and post-15 s cap tail + arrow key pass-through.
    {
        var monitor = Monitor{};
        monitor.start();
        monitor.noteLaunchBackgroundQuerySent(false, 0);

        const osc11 = "\x1b]11;rgb:0000/0000/0000\x1b\\";
        var now_ms: i64 = 0;
        for (osc11, 0..) |b, idx| {
            const res = monitor.feed(b, now_ms);
            if (idx == 0) {
                // Lone ESC flushes at 75 ms as trusted so Esc latency is unchanged.
                try std.testing.expectEqual(FeedResult.pending, res);
                monitor.poll(now_ms + response_idle_timeout_ms);
                try std.testing.expectEqual(@as(?u8, 0x1b), monitor.takeDeferredByte());
                try std.testing.expect(!monitor.deferredInputFromReplyHold());
                try std.testing.expect(monitor.consumeDeferredInputDispatch());

                // Concurrent user typing before `]` passes straight through.
                const typed = monitor.feed('x', now_ms + 250);
                try std.testing.expect(typed == .forward);
                try std.testing.expectEqualStrings("x", typed.forward.slice());
                try std.testing.expectEqual(@as(u8, 0), typed.forward.held_prefix_len);
            } else {
                // Expected OSC 11 prefix must never be stolen by decision-surface orphan handoff.
                try std.testing.expectEqual(@as(?bool, null), monitor.takeInFlightControlStringIntroducer());
                try std.testing.expect(res == .pending or res == .consumed);
            }
            if (idx == 1) {
                // Concurrent user `'x'` between `]` and `'1'` forwards cleanly and keeps `osc11_introducer_seen`.
                const mid = monitor.feed('x', now_ms + 700);
                try std.testing.expect(mid == .forward);
            }
            now_ms += 900;
            monitor.poll(now_ms);
            try std.testing.expectEqual(@as(?u8, null), monitor.takeDeferredByte());
            if (idx == 18) {
                // Past the 15 s cap, non-OSC11 keys (`z` and Down arrow `ESC [ B`) still pass straight through.
                const z = monitor.feed('z', now_ms + 10);
                try std.testing.expect(z == .forward);
                try std.testing.expectEqualStrings("z", z.forward.slice());
                try std.testing.expectEqual(FeedResult.pending, monitor.feed(0x1b, now_ms + 20));
                const esc_br = monitor.feed('[', now_ms + 20);
                try std.testing.expect(esc_br == .forward);
                try std.testing.expectEqualStrings("\x1b[", esc_br.forward.slice());
                const down_final = monitor.feed('B', now_ms + 20);
                try std.testing.expect(down_final == .forward);
                try std.testing.expectEqualStrings("B", down_final.forward.slice());
            }
        }
        // After ST completes, subsequent `'1'` is trusted normal input (not held).
        const one = monitor.feed('1', now_ms + 100);
        try std.testing.expect(one == .forward);
        try std.testing.expectEqualStrings("1", one.forward.slice());
        try std.testing.expectEqual(@as(u8, 0), one.forward.held_prefix_len);
    }

    // 2. Disproving byte marks only the previously held prefix untrusted and keeps the fresh byte trusted.
    {
        var monitor = Monitor{};
        monitor.start();
        monitor.noteLaunchBackgroundQuerySent(false, 0);
        try std.testing.expectEqual(FeedResult.pending, monitor.feed(0x1b, 10));
        try std.testing.expectEqual(FeedResult.pending, monitor.feed(']', 10));
        const res = monitor.feed('a', 30);
        try std.testing.expect(res == .forward);
        try std.testing.expectEqualStrings("\x1b]a", res.forward.slice());
        try std.testing.expectEqual(@as(u8, 2), res.forward.held_prefix_len);
    }

    // 3. `Esc` followed >1 s later by `]` never delays `]`.
    {
        var monitor = Monitor{};
        monitor.start();
        monitor.noteLaunchBackgroundQuerySent(false, 0);
        try std.testing.expectEqual(FeedResult.pending, monitor.feed(0x1b, 0));
        monitor.poll(response_idle_timeout_ms);
        try std.testing.expectEqual(@as(?u8, 0x1b), monitor.takeDeferredByte());
        try std.testing.expect(monitor.consumeDeferredInputDispatch());
        const br = monitor.feed(']', 1_120);
        try std.testing.expect(br == .forward);
        try std.testing.expectEqualStrings("]", br.forward.slice());
    }
}

test "expected DECXCPR forward preserves provenance for unsolicited, split, and non-tagged CSI" {
    const feedAll = struct {
        fn run(monitor: *Monitor, bytes: []const u8, now_ms: i64) ?ForwardBytes {
            var last: ?ForwardBytes = null;
            for (bytes) |b| {
                switch (monitor.feedWithSurface(b, now_ms, true)) {
                    .pending => {},
                    .forward => |fwd| last = fwd,
                    else => unreachable,
                }
            }
            return last;
        }
    }.run;

    // 1. Expected single-read tagged DECXCPR (even while DA1 is expected) stays trusted and clean.
    {
        var monitor = Monitor{};
        monitor.start();
        monitor.noteLaunchBackgroundQuerySent(false, 0);
        monitor.expectPrivateCursorReply(true);
        const fwd = feedAll(&monitor, "\x1b[?3;1R", 10).?;
        try std.testing.expectEqualStrings("\x1b[?3;1R", fwd.slice());
        try std.testing.expectEqual(@as(u8, 0), fwd.replay_prefix_len);
        try std.testing.expect(!monitor.takeAbandonedPrivateCsi());
    }

    // 2. Unsolicited tagged DECXCPR stays untrusted without latching abandoned_private_csi.
    {
        var monitor = Monitor{};
        monitor.start();
        monitor.expectPrivateCursorReply(false);
        const fwd = feedAll(&monitor, "\x1b[?3;1R", 10).?;
        try std.testing.expectEqual(@as(u8, 6), fwd.replay_prefix_len);
        // Single-read private CSI ends in recognized final byte `R`, so not abandoned (theme_monitor.zig:189-193).
        try std.testing.expect(!monitor.takeAbandonedPrivateCsi());
    }

    // 3. Non-tagged private CSI stays untrusted even while expecting DECXCPR.
    for ([_][]const u8{ "\x1b[?3;3R", "\x1b[?3;21R", "\x1b[?997;31n" }) |seq| {
        var monitor = Monitor{};
        monitor.start();
        monitor.expectPrivateCursorReply(true);
        const fwd = feedAll(&monitor, seq, 10).?;
        try std.testing.expectEqual(@as(u8, @intCast(seq.len - 1)), fwd.replay_prefix_len);
        // Single-read private CSI ends in a recognized final byte, so not abandoned (theme_monitor.zig:189-193).
        try std.testing.expect(!monitor.takeAbandonedPrivateCsi());
    }

    // 4. Split expected DECXCPR (< 75 ms) keeps replay_prefix_len across the gap but does not set abandoned.
    {
        var monitor = Monitor{};
        monitor.start();
        monitor.expectPrivateCursorReply(true);
        try std.testing.expect(feedAll(&monitor, "\x1b[?3;", 10) == null);
        monitor.noteDeliveryEnd();
        const fwd = feedAll(&monitor, "1R", 35).?;
        try std.testing.expectEqual(@as(u8, 6), fwd.replay_prefix_len);
        try std.testing.expect(!monitor.takeAbandonedPrivateCsi());
    }

    // 5. Timed-out expected DECXCPR prefix stays fail-closed until cleared, without clearing unrelated abandoned CSI.
    {
        var monitor = Monitor{};
        monitor.start();
        monitor.expectPrivateCursorReply(true);
        try std.testing.expect(feedAll(&monitor, "\x1b[?3;", 10) == null);
        monitor.poll(10 + response_idle_timeout_ms);
        try std.testing.expect(monitor.abandoned_private_csi_from_cursor_probe);
        try std.testing.expect(!monitor.abandoned_private_csi);
        monitor.clearCursorProbeAbandonedPrivateCsi();
        try std.testing.expect(!monitor.takeAbandonedPrivateCsi());

        // Without clear, takeAbandonedPrivateCsi returns true (fail-closed).
        while (monitor.takeDeferredByte()) |_| _ = monitor.consumeDeferredInputDispatch();
        try std.testing.expect(feedAll(&monitor, "\x1b[?3;", 200) == null);
        monitor.poll(200 + response_idle_timeout_ms);
        try std.testing.expect(monitor.takeAbandonedPrivateCsi());

        // Unrelated stalled DEC-2031 survives clearCursorProbeAbandonedPrivateCsi.
        while (monitor.takeDeferredByte()) |_| _ = monitor.consumeDeferredInputDispatch();
        monitor.expectPrivateCursorReply(false);
        try std.testing.expect(feedAll(&monitor, "\x1b[?997;", 400) == null);
        monitor.poll(400 + response_idle_timeout_ms);
        monitor.clearCursorProbeAbandonedPrivateCsi();
        try std.testing.expect(monitor.takeAbandonedPrivateCsi());
    }
}

test "ssh_fence: completed late private CSI does not latch abandoned_private_csi" {
    const feedSlice = struct {
        fn run(monitor: *Monitor, bytes: []const u8, now_ms: i64, focused: bool) void {
            for (bytes) |byte| {
                _ = monitor.feedWithSurface(byte, now_ms, focused);
            }
            monitor.noteDeliveryEnd();
        }
    }.run;

    // Intact single-read private CSIs with recognized reply final bytes arriving
    // with private_cursor_reply_expected = false must not latch abandoned_private_csi.
    for ([_][]const u8{
        "\x1b[?16;1R",
        "\x1b[?16;1;1R",
        "\x1b[?0u",
        "\x1b[?2004;1$y",
        "\x1b[?997;31n",
    }) |seq| {
        for ([_]bool{ false, true }) |focused| {
            var monitor = Monitor{};
            monitor.start();
            monitor.expectPrivateCursorReply(false);
            feedSlice(&monitor, seq, 100, focused);
            try std.testing.expect(!monitor.abandoned_private_csi);
        }
    }

    // Single-read private CSIs with unrecognized final bytes (or `y` without `$`)
    // and cross-gap completions must latch abandoned_private_csi.
    for ([_][]const u8{ "\x1b[?62;s", "\x1b[?2004;1y" }) |seq| {
        var monitor = Monitor{};
        monitor.start();
        monitor.expectPrivateCursorReply(false);
        feedSlice(&monitor, seq, 100, false);
        try std.testing.expect(monitor.abandoned_private_csi);
    }
    for ([_]u8{ 's', 'R' }) |final_byte| {
        var monitor = Monitor{};
        monitor.start();
        monitor.expectPrivateCursorReply(false);
        feedSlice(&monitor, "\x1b[?62;", 100, false);
        feedSlice(&monitor, &.{final_byte}, 110, false);
        try std.testing.expect(monitor.abandoned_private_csi);
    }

    // Truncated / non-final private CSIs must still latch abandoned_private_csi.
    for ([_][]const u8{
        "\x1b[?16;1\r",
        "\x1b[?16;1 ",
    }) |seq| {
        var monitor = Monitor{};
        monitor.start();
        monitor.expectPrivateCursorReply(false);
        feedSlice(&monitor, seq, 100, false);
        try std.testing.expect(monitor.abandoned_private_csi);
    }

    // A private CSI prefix that times out without its final byte must also latch.
    {
        var monitor = Monitor{};
        monitor.start();
        monitor.expectPrivateCursorReply(false);
        feedSlice(&monitor, "\x1b[?16;1", 100, false);
        monitor.poll(200);
        try std.testing.expect(monitor.abandoned_private_csi);
    }

    // A non-5522 DECRPM with `$` followed by a non-final byte, duplicate `$`, or timeout must latch.
    for ([_][]const u8{ "\x1b[?2004;1$1", "\x1b[?2004;1$$" }) |seq| {
        var monitor = Monitor{};
        monitor.start();
        monitor.expectPrivateCursorReply(false);
        feedSlice(&monitor, seq, 100, false);
        try std.testing.expect(monitor.abandoned_private_csi);
    }
    {
        var monitor = Monitor{};
        monitor.start();
        monitor.expectPrivateCursorReply(false);
        feedSlice(&monitor, "\x1b[?2004;1$", 100, false);
        monitor.poll(200);
        try std.testing.expect(monitor.abandoned_private_csi);
    }
}

test "ssh_fence: noteLaunchDa1Sent learns baseline only on composer, never on decision surface" {
    const feedRead = struct {
        fn run(monitor: *Monitor, bytes: []const u8, now_ms: i64, focused: bool) void {
            for (bytes) |byte| {
                switch (monitor.feedWithSurface(byte, now_ms, focused)) {
                    .forward => monitor.noteReadHadNonReplyByte(),
                    else => {},
                }
            }
            monitor.noteDeliveryEnd();
        }
    }.run;

    // (a1) Composer DA1 within 1_000 ms learns baseline and advances da1_received.
    {
        var monitor = Monitor{};
        monitor.start();
        monitor.noteLaunchDa1Sent(100);
        try std.testing.expect(monitor.hasOutstandingDa1(150));
        feedRead(&monitor, "\x1b[?62;22c", 150, false);
        try std.testing.expectEqual(@as(u64, 1), monitor.da1_received);
        try std.testing.expectEqualStrings("\x1b[?62;22c", monitor.canonicalDa1());
        try std.testing.expect(!monitor.takeOsc11FilterStickyDrop());
        feedRead(&monitor, "\x1b[?62;4c", 250, true);
        try std.testing.expect(monitor.takeOsc11FilterStickyDrop());
        try std.testing.expectEqualStrings("\x1b[?62;22c", monitor.canonicalDa1());
    }

    // (a2) Composer DA1 after 1_000 ms still learns baseline cleanly.
    {
        var monitor = Monitor{};
        monitor.start();
        const base_ms = io_mod.milliTimestamp();
        monitor.noteLaunchDa1Sent(base_ms);
        const late_ms = base_ms + 5_000;
        try std.testing.expect(!monitor.hasOutstandingDa1(late_ms));
        feedRead(&monitor, "\x1b[?62;22c", late_ms, false);
        try std.testing.expectEqual(@as(u64, 1), monitor.da1_received);
        try std.testing.expectEqualStrings("\x1b[?62;22c", monitor.canonicalDa1());
        try std.testing.expect(!monitor.takeOsc11FilterStickyDrop());
    }

    // (a3) Disabled monitor records da1_sent without arming expected DA1 deadlines.
    {
        var monitor = Monitor{};
        monitor.noteLaunchDa1Sent(100);
        try std.testing.expectEqual(@as(u64, 1), monitor.da1_sent);
        try std.testing.expectEqual(@as(i64, 0), monitor.expected_da1_deadline_ms);
        try std.testing.expect(!monitor.hasOutstandingDa1(150));
    }

    // (b) Decision-surface DA1 after noteLaunchDa1Sent does not establish canonical_da1
    //     and latches sticky drop, even within 1_000 ms and for valid grammar.
    for ([_][]const u8{ "\x1b[?62;22c", "\x1b[?62;13c" }) |reply| {
        var monitor = Monitor{};
        monitor.start();
        monitor.noteLaunchDa1Sent(100);
        feedRead(&monitor, reply, 200, true);
        try std.testing.expectEqual(@as(u64, 1), monitor.da1_received);
        try std.testing.expectEqual(@as(usize, 0), monitor.canonicalDa1().len);
        try std.testing.expect(monitor.takeOsc11FilterStickyDrop());
    }

    // (c1) Decision-surface DA1 after composer input latches sticky drop.
    {
        var monitor = Monitor{};
        monitor.start();
        monitor.noteLaunchDa1Sent(100);
        monitor.noteComposerUserInput();
        feedRead(&monitor, "\x1b[?62;22c", 200, true);
        try std.testing.expect(monitor.takeOsc11FilterStickyDrop());
        try std.testing.expectEqual(@as(usize, 0), monitor.canonicalDa1().len);
    }

    // (c2) Decision-surface DA1 past 1_000 ms latches sticky drop.
    {
        var monitor = Monitor{};
        monitor.start();
        monitor.noteLaunchDa1Sent(100);
        feedRead(&monitor, "\x1b[?62;22c", 1_100, true);
        try std.testing.expect(monitor.takeOsc11FilterStickyDrop());
        try std.testing.expectEqual(@as(usize, 0), monitor.canonicalDa1().len);
    }

    // (c3) Decision-surface DA1 split across reads latches sticky drop.
    {
        var monitor = Monitor{};
        monitor.start();
        monitor.noteLaunchDa1Sent(100);
        feedRead(&monitor, "\x1b[?62;", 150, true);
        feedRead(&monitor, "22c", 160, true);
        try std.testing.expect(monitor.takeOsc11FilterStickyDrop());
        try std.testing.expectEqual(@as(usize, 0), monitor.canonicalDa1().len);
    }

    // (c4) Decision-surface DA1 followed by a user byte in the same read latches sticky drop.
    {
        var monitor = Monitor{};
        monitor.start();
        monitor.noteLaunchDa1Sent(100);
        feedRead(&monitor, "\x1b[?62;22c\r", 150, true);
        try std.testing.expect(monitor.takeOsc11FilterStickyDrop());
        try std.testing.expectEqual(@as(usize, 0), monitor.canonicalDa1().len);
    }

    // (c5) Decision-surface DA1 with unknown attribute/class latches sticky drop.
    for ([_][]const u8{ "\x1b[?62;322c", "\x1b[?632;22c", "\x1b[?62;232c", "\x1b[?62;999c" }) |bad| {
        var monitor = Monitor{};
        monitor.start();
        monitor.noteLaunchDa1Sent(100);
        feedRead(&monitor, bad, 150, true);
        try std.testing.expect(monitor.takeOsc11FilterStickyDrop());
        try std.testing.expectEqual(@as(usize, 0), monitor.canonicalDa1().len);
    }

    // (c6) noteReplyStreamProgress does not allow a decision-surface DA1 to learn baseline.
    {
        var monitor = Monitor{};
        monitor.start();
        monitor.noteLaunchDa1Sent(0);
        monitor.noteReplyStreamProgress(900);
        monitor.poll(1_100);
        try std.testing.expect(monitor.expected_da1_deadline_ms > 1_100);
        feedRead(&monitor, "\x1b[?62;22c", 1_100, true);
        try std.testing.expect(monitor.takeOsc11FilterStickyDrop());
        try std.testing.expectEqual(@as(usize, 0), monitor.canonicalDa1().len);
    }

    // (c7) Later armExpectedDa1 / takeQueryRequest does not allow a decision-surface DA1 to learn baseline.
    {
        var monitor = Monitor{};
        monitor.start();
        monitor.noteLaunchDa1Sent(0);
        monitor.poll(1_100);
        monitor.theme_dirty = true;
        try std.testing.expectEqual(QueryRequest.response_fence, monitor.takeQueryRequest(60_000).?);
        monitor.armExpectedDa1(60_000);
        try std.testing.expectEqual(@as(u64, 0), monitor.da1_received);
        try std.testing.expect(!monitor.saw_composer_input);
        feedRead(&monitor, "\x1b[?62;22c", 60_050, true);
        try std.testing.expect(monitor.takeOsc11FilterStickyDrop());
        try std.testing.expectEqual(@as(usize, 0), monitor.canonicalDa1().len);
    }

    // (c8) Conflicting twin DA1s in one read on a decision surface clear pending baseline
    //      and latch sticky drop for both standalone and launch-background probes.
    for ([_]bool{ false, true }) |use_bg| {
        var monitor = Monitor{};
        monitor.start();
        if (use_bg) monitor.noteLaunchBackgroundQuerySent(false, 0) else monitor.noteLaunchDa1Sent(0);
        feedRead(&monitor, "\x1b[?62;22c\x1b[?62;4c", 50, true);
        try std.testing.expect(monitor.takeOsc11FilterStickyDrop());
        try std.testing.expectEqual(@as(usize, 0), monitor.canonicalDa1().len);
    }
}

test "ssh_fence: unanswered DA1 past deadline still preserves bare ESC [ abandonment" {
    // 1. With da1_received < da1_sent past expected_da1_deadline_ms (!hasOutstandingDa1),
    //    bare ESC [ timing out at 75 ms still records abandonment.
    {
        var monitor = Monitor{};
        monitor.start();
        const base_ms = io_mod.milliTimestamp();
        monitor.noteDa1Sent();
        const stale_ms = base_ms + 5_000;
        try std.testing.expect(monitor.da1_received < monitor.da1_sent);
        try std.testing.expect(!monitor.hasOutstandingDa1(stale_ms));
        try std.testing.expect(!monitor.hasOutstandingDa1(stale_ms + 100));

        try std.testing.expect(monitor.feed(0x1b, stale_ms) == .pending);
        try std.testing.expect(monitor.feed('[', stale_ms) == .pending);
        monitor.poll(stale_ms + 100);
        try std.testing.expectEqual(@as(u8, 0), monitor.candidate_len);
        try std.testing.expect(monitor.takeAbandonedPrivateCsi());
    }

    // 2. With da1_received < da1_sent past expected_da1_deadline_ms, bare ESC [
    //    interrupted by 0x1b (forwardCandidateRetainingEscape) still records abandonment.
    {
        var monitor = Monitor{};
        monitor.start();
        const base_ms = io_mod.milliTimestamp();
        monitor.noteDa1Sent();
        const stale_ms = base_ms + 5_000;
        try std.testing.expect(monitor.da1_received < monitor.da1_sent);
        try std.testing.expect(!monitor.hasOutstandingDa1(stale_ms));

        try std.testing.expect(monitor.feed(0x1b, stale_ms) == .pending);
        try std.testing.expect(monitor.feed('[', stale_ms) == .pending);
        const res = monitor.feed(0x1b, stale_ms + 10);
        try std.testing.expect(res == .forward);
        try std.testing.expectEqualStrings("\x1b[", res.forward.slice());
        try std.testing.expect(monitor.takeAbandonedPrivateCsi());
    }

    // 3. Contrast: once da1_received == da1_sent, neither idle timeout nor 0x1b
    //    interruption of bare ESC [ records abandonment.
    {
        var monitor = Monitor{};
        monitor.start();
        const base_ms = io_mod.milliTimestamp();
        monitor.noteDa1Sent();
        for ("\x1b[?62;22c") |byte| {
            _ = monitor.feed(byte, base_ms + 10);
        }
        monitor.noteDeliveryEnd();
        try std.testing.expectEqual(monitor.da1_sent, monitor.da1_received);
        try std.testing.expect(!monitor.takeAbandonedPrivateCsi());

        const later_ms = base_ms + 5_000;
        try std.testing.expect(monitor.feed(0x1b, later_ms) == .pending);
        try std.testing.expect(monitor.feed('[', later_ms) == .pending);
        monitor.poll(later_ms + 100);
        try std.testing.expectEqual(@as(u8, 0), monitor.candidate_len);
        try std.testing.expect(!monitor.takeAbandonedPrivateCsi());

        try std.testing.expect(monitor.feed(0x1b, later_ms + 200) == .pending);
        try std.testing.expect(monitor.feed('[', later_ms + 200) == .pending);
        const res = monitor.feed(0x1b, later_ms + 210);
        try std.testing.expect(res == .forward);
        try std.testing.expectEqualStrings("\x1b[", res.forward.slice());
        try std.testing.expect(!monitor.takeAbandonedPrivateCsi());
    }

    // 4. Contrast: with an active launch background query, bare ESC [ stays held
    //    across 100 ms (within the 1 s expected-DA1 window) rather than timing out.
    {
        var monitor = Monitor{};
        monitor.start();
        const base_ms = io_mod.milliTimestamp() + 5_000;
        monitor.noteLaunchBackgroundQuerySent(false, base_ms);
        try std.testing.expect(monitor.hasOutstandingDa1(base_ms + 50));
        try std.testing.expect(monitor.feed(0x1b, base_ms + 50) == .pending);
        try std.testing.expect(monitor.feed('[', base_ms + 50) == .pending);
        monitor.poll(base_ms + 150);
        try std.testing.expect(monitor.candidate_len == 2);
        try std.testing.expect(!monitor.takeAbandonedPrivateCsi());
    }
}

test "ssh_fence: periodic color scheme rearm holds split report across slow SSH RTT" {
    // 1. Rearm extends the split DEC-2031 candidate window across 400 ms and 800 ms,
    //    then consumes cleanly when the suffix arrives at +810 ms.
    {
        var monitor = Monitor{};
        monitor.start();
        try std.testing.expect(!monitor.takeRearmRequest(0));
        const now: i64 = mode_rearm.interval_ms + 1_000;
        try std.testing.expect(monitor.takeRearmRequest(now));

        for ("\x1b[?997;") |byte| {
            try std.testing.expect(monitor.feed(byte, now + 10) == .pending);
        }
        monitor.noteDeliveryEnd();

        monitor.poll(now + 400);
        try std.testing.expect(monitor.candidate_len > 0);
        try std.testing.expect(!monitor.abandoned_private_csi);

        monitor.poll(now + 800);
        try std.testing.expect(monitor.candidate_len > 0);
        try std.testing.expect(!monitor.abandoned_private_csi);

        try std.testing.expect(monitor.feed('1', now + 810) == .pending);
        try std.testing.expect(monitor.feed('n', now + 810) == .consumed);
        monitor.noteDeliveryEnd();
        try std.testing.expectEqual(@as(u8, 0), monitor.candidate_len);
        try std.testing.expect(!monitor.abandoned_private_csi);
    }

    // 2. Past 1_000 ms without the completion bytes, the rearm window expires and
    //    latches abandoned_private_csi.
    {
        var monitor = Monitor{};
        monitor.start();
        try std.testing.expect(!monitor.takeRearmRequest(0));
        const now: i64 = mode_rearm.interval_ms + 1_000;
        try std.testing.expect(monitor.takeRearmRequest(now));

        for ("\x1b[?997;") |byte| {
            try std.testing.expect(monitor.feed(byte, now + 10) == .pending);
        }
        monitor.noteDeliveryEnd();

        monitor.poll(now + 1_050);
        try std.testing.expectEqual(@as(u8, 0), monitor.candidate_len);
        try std.testing.expect(monitor.abandoned_private_csi);
    }

    // 3. When query_state is .awaiting_report with an earlier deadline than expected_report_deadline_ms,
    //    the longer deadline stays active so a rearmed split report is not dropped early.
    {
        var monitor = Monitor{};
        monitor.start();
        const now: i64 = 1_000;
        monitor.query_state = .{ .awaiting_report = now + 100 };
        monitor.expected_report_deadline_ms = now + background_response_timeout_ms;
        for ("\x1b[?997;") |byte| {
            try std.testing.expect(monitor.feed(byte, now + 10) == .pending);
        }
        monitor.noteDeliveryEnd();
        monitor.poll(now + 500);
        try std.testing.expect(monitor.candidate_len > 0);
        try std.testing.expect(!monitor.abandoned_private_csi);
    }
}

test "ssh_fence: fuzz late replies split at every byte never poison completed CSI or bypass orphan" {
    const replies = [_][]const u8{
        "\x1b]11;rgb:1234/1234/1234\x1b\\",
        "\x1b]11;rgb:1111/2222/3333\x07",
        "\x1b[?12;1R",
        "\x1b[?62;1;2c",
        "\x1b[?2004;1$y",
        "\x1b[?997;1n",
        "\x1bP>|123\x1b\\",
        "\x1b[12;1R",
    };
    const intact_private_csis = [_][]const u8{
        "\x1b[?12;1R",
        "\x1b[?62;1;2c",
        "\x1b[?2004;1$y",
        "\x1b[?997;1n",
    };

    var prng = std.Random.DefaultPrng.init(0x7c4e_91b3);
    const rand = prng.random();

    // 1. Intact single-read completed private CSIs must never latch abandoned_private_csi.
    for (intact_private_csis) |seq| {
        for ([_]bool{ false, true }) |focused| {
            var monitor = Monitor{};
            monitor.start();
            monitor.expectPrivateCursorReply(false);
            for (seq) |byte| _ = monitor.feedWithSurface(byte, 50, focused);
            monitor.noteDeliveryEnd();
            try std.testing.expect(!monitor.abandoned_private_csi);
        }
    }

    // 2. Deterministic sweep over every single byte offset of every reply across
    //    both surfaces with random gaps 0..1500 ms.
    for (replies) |reply| {
        for (1..reply.len) |split_at| {
            for ([_]bool{ false, true }) |focused| {
                const gap_ms: i64 = @intCast(rand.uintLessThan(u32, 1_501));
                var monitor = Monitor{};
                monitor.start();
                monitor.expectPrivateCursorReply(false);

                for (reply[0..split_at]) |byte| {
                    _ = monitor.feedWithSurface(byte, 100, focused);
                }
                monitor.noteDeliveryEnd();

                const held_len = monitor.candidate_len;
                monitor.poll(100 + gap_ms);
                if (held_len >= 3 and monitor.candidate_len == 0) {
                    const has_provenance = monitor.abandoned_private_csi or
                        monitor.abandoned_control_string != null or
                        monitor.deferredInputFromReplyHold() or
                        monitor.osc11_tail_discard_until_ms > 0;
                    try std.testing.expect(has_provenance);
                }
                while (monitor.takeDeferredByte()) |_| _ = monitor.consumeDeferredInputDispatch();
                for (reply[split_at..]) |byte| {
                    _ = monitor.feedWithSurface(byte, 100 + gap_ms, focused);
                }
                monitor.noteDeliveryEnd();
            }
        }
    }

    // 3. 1_000 seeded iterations pairing random replies, split offsets, gaps 0..1500 ms,
    //    and surface focus (including with an active launch probe on half of runs).
    for (0..1_000) |_| {
        const reply = replies[rand.uintLessThan(usize, replies.len)];
        const split_at = 1 + rand.uintLessThan(usize, reply.len - 1);
        const gap_ms: i64 = @intCast(rand.uintLessThan(u32, 1_501));
        const focused = rand.boolean();
        const with_launch_probe = rand.boolean();

        var monitor = Monitor{};
        monitor.start();
        monitor.expectPrivateCursorReply(false);
        const t0: i64 = io_mod.milliTimestamp() + 2_000;
        if (with_launch_probe) monitor.noteLaunchBackgroundQuerySent(false, t0);

        for (reply[0..split_at]) |byte| {
            _ = monitor.feedWithSurface(byte, t0 + 10, focused);
        }
        monitor.noteDeliveryEnd();

        const held_len = monitor.candidate_len;
        const t1 = t0 + 10 + gap_ms;
        monitor.poll(t1);
        if (held_len >= 3 and monitor.candidate_len == 0) {
            const has_provenance = monitor.abandoned_private_csi or
                monitor.abandoned_control_string != null or
                monitor.deferredInputFromReplyHold() or
                monitor.osc11_tail_discard_until_ms > 0;
            try std.testing.expect(has_provenance);
        }
        while (monitor.takeDeferredByte()) |_| _ = monitor.consumeDeferredInputDispatch();
        for (reply[split_at..]) |byte| {
            _ = monitor.feedWithSurface(byte, t1, focused);
        }
        monitor.noteDeliveryEnd();
    }
}

test "ssh_fence: DA1 table accepts real terminals up to 64 bytes and rejects malformed, unknown, and over-limit" {
    const synth_33 = "\x1b[?65;1;2;3;4;5;6;7;8;9;10;11;12c";
    const synth_64 = "\x1b[?65;1;1;1;1;1;1;1;1;1;1;1;1;1;1;1;1;1;1;1;1;1;1;1;1;1;1;1;1;1c";
    const synth_65 = "\x1b[?65;1;1;1;1;1;1;1;1;1;1;1;1;1;1;1;1;1;1;1;1;1;1;1;1;1;1;1;1;12c";
    const makeSynth = struct {
        fn build(comptime n: usize) [n]u8 {
            var buf: [n]u8 = undefined;
            @memcpy(buf[0..6], "\x1b[?65;");
            var i: usize = 6;
            while (i + 2 < n) : (i += 2) {
                buf[i] = '1';
                buf[i + 1] = ';';
            }
            if (i + 1 == n - 1) buf[i] = '1';
            buf[n - 1] = 'c';
            return buf;
        }
    }.build;
    const synth_128_arr = comptime makeSynth(128);
    const synth_300_arr = comptime makeSynth(300);
    const synth_128: []const u8 = &synth_128_arr;
    const synth_300: []const u8 = &synth_300_arr;
    try std.testing.expectEqual(@as(usize, 33), synth_33.len);
    try std.testing.expectEqual(@as(usize, 64), synth_64.len);
    try std.testing.expectEqual(@as(usize, 65), synth_65.len);
    try std.testing.expectEqual(@as(usize, 128), synth_128.len);
    try std.testing.expectEqual(@as(usize, 300), synth_300.len);

    const accepted = [_][]const u8{
        "\x1b[?6c",
        "\x1b[?1;2c",
        "\x1b[?62;c",
        "\x1b[?62;52;c",
        "\x1b[?1;2;4c",
        "\x1b[?62;1;4c",
        "\x1b[?61;1;21;22;28c",
        "\x1b[?65;1;4;9c",
        "\x1b[?62;22;52c",
        "\x1b[?65;4;6;18;22c",
        "\x1b[?65;4;6;18;22;52c",
        "\x1b[?62;4;22;28;52c",
        "\x1b[?62;4;22;28;29;52c",
        "\x1b[?64;1;2;38c",
        "\x1b[?64;1;2;4;6;17;18;21;22;52c",
        "\x1b[?64;1;2;6;9;15;17;18;21;22;28c",
        "\x1b[?64;1;2;6;9;15;16;17;18;21;22;28c",
        "\x1b[?64;1;2;4;6;9;11;15;21;22;28;29c",
        "\x1b[?61;6;7;14;21;22;23;24;28;32;42c",
        "\x1b[?61;4;6;7;14;21;22;23;24;28;32;42c",
        "\x1b[?61;1;6;7;21;22;23;24;28;32;42;52c",
        "\x1b[?61;4;6;7;14;21;22;23;24;28;32;42;52c",
        "\x1b[?65;1;3;4;7;9;18;21;22;29;52;314c",
        "\x1b[?65;1;2;4;6;8;9;15;18;21;22;28;29;314c",
        "\x1b[?65;1;2;3;4;6;9;11;15;21;22;28;29;52c",
        "\x1b[?64;1;2;3;4;6;9;15;16;17;18;21;22;28;29c",
        "\x1b[?65;1;2;6;7;8;9;12;15;18;19;21;22;23;24;42;44;45;46c",
        synth_33,
        synth_64,
    };
    for (accepted) |seq| {
        try std.testing.expectEqual(@as(@TypeOf(theme_protocol.classifyPrimaryDeviceAttributes(seq)), .complete), theme_protocol.classifyPrimaryDeviceAttributes(seq));
        try std.testing.expect(isValidCanonicalDa1(seq));
        var monitor = Monitor{};
        monitor.start();
        monitor.noteLaunchDa1Sent(0);
        for (seq) |b| try std.testing.expect(monitor.feedWithSurface(b, 10, false) != .forward);
        monitor.noteDeliveryEnd();
        try std.testing.expectEqualStrings(seq, monitor.canonicalDa1());
        try std.testing.expect(!monitor.takeOsc11FilterStickyDrop());

        // Identical single-read DA1 on decision surface stays clean.
        for (seq) |b| try std.testing.expect(monitor.feedWithSurface(b, 20, true) != .forward);
        monitor.noteDeliveryEnd();
        try std.testing.expect(!monitor.takeOsc11FilterStickyDrop());

        // Single-byte mutation on decision surface latches sticky drop.
        var mutated: [max_candidate_bytes]u8 = undefined;
        @memcpy(mutated[0..seq.len], seq);
        mutated[3] = if (mutated[3] == '6') '5' else '6';
        for (mutated[0..seq.len]) |b| _ = monitor.feedWithSurface(b, 30, true);
        monitor.noteDeliveryEnd();
        try std.testing.expect(monitor.takeOsc11FilterStickyDrop());
        try std.testing.expectEqualStrings(seq, monitor.canonicalDa1());
    }

    // Malformed lookalikes must never learn canonical_da1 or clear a DA1 fence.
    const malformed = [_][]const u8{
        "\x1b[62;1c",
        "\x1b[?62;abc",
        "\x1b[?62;22x",
        "\x1b[?c",
        "\x1b[?;c",
        "\x1b[?62;22",
        "\x1b[?62;22R",
        "\x1b[>1;10;0c",
        "\x1b[23;1R",
        "\x1b[?5522;2$y",
    };
    for (malformed) |seq| {
        try std.testing.expect(!isValidCanonicalDa1(seq));
        var monitor = Monitor{};
        monitor.start();
        monitor.noteLaunchDa1Sent(0);
        for (seq) |b| {
            switch (monitor.feedWithSurface(b, 10, true)) {
                .forward => monitor.noteReadHadNonReplyByte(),
                else => {},
            }
        }
        monitor.noteDeliveryEnd();
        try std.testing.expectEqual(@as(u8, 0), monitor.canonical_da1_len);
        try std.testing.expectEqual(@as(u64, 0), monitor.da1_received);
    }

    // Unknown conformance classes/attributes fail isValidCanonicalDa1 and never populate canonical_da1.
    for ([_][]const u8{ "\x1b[?62;322c", "\x1b[?632;22c", "\x1b[?62;232c", "\x1b[?62;999c" }) |unknown| {
        try std.testing.expect(!isValidCanonicalDa1(unknown));
        var monitor = Monitor{};
        monitor.start();
        monitor.noteLaunchDa1Sent(0);
        for (unknown) |b| _ = monitor.feedWithSurface(b, 10, false);
        monitor.noteDeliveryEnd();
        try std.testing.expectEqual(@as(u8, 0), monitor.canonical_da1_len);
    }

    // Over-limit DA1 replies (65 B, 128 B, 300 B) must fail closed and never populate canonical_da1 or clear fence.
    for ([_][]const u8{ synth_65, synth_128, synth_300 }) |too_long| {
        var monitor = Monitor{};
        monitor.start();
        monitor.noteLaunchDa1Sent(0);
        var saw_overflow_forward = false;
        for (too_long) |b| {
            switch (monitor.feedWithSurface(b, 10, false)) {
                .forward => |fwd| {
                    if (fwd.len == max_candidate_bytes + 1 and fwd.replay_prefix_len == max_candidate_bytes) {
                        saw_overflow_forward = true;
                    }
                    monitor.noteReadHadNonReplyByte();
                },
                else => {},
            }
        }
        monitor.noteDeliveryEnd();
        try std.testing.expect(saw_overflow_forward);
        try std.testing.expectEqual(@as(u8, 0), monitor.canonical_da1_len);
        try std.testing.expectEqual(@as(u64, 0), monitor.da1_received);
    }
}
