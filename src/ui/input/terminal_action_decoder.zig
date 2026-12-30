const std = @import("std");
const debug_trace = @import("../../core/shared/debug_trace.zig");
const input_action = @import("../../core/input/input_action.zig");
const shortcut_rules = @import("../../core/shortcuts/shortcuts.zig");
const escape_parser = @import("escape_parser.zig");
const shortcuts = @import("shortcuts.zig");
const paste_framing = @import("../../core/input/paste_framing.zig");

const mouse_report_escape_timeout_ms: i64 = 250;
/// Quiet-gap exit for an orphan control string on a decision/auth surface:
/// long enough (`>= 1 s`) to survive SSH stalls and fragmented OSC 5522 tails
/// across multiple reads while still letting a user who pressed Alt+] recover
/// after a short pause.
const orphan_control_string_idle_timeout_ms: i64 = 1_500;
/// How long a `LateMarker` window opened by a flushed sequence stays fresh.
/// While fresh (`now_ms < until_ms`), the first held suffix byte gets
/// `paste_stall_ms` so a normal split paste under this budget is unchanged.
/// A stale window holds its first suffix byte only `late_marker_short_hold_ms`,
/// so a human's lone `[` reaches the composer fast. The window never expires
/// while unheld; it closes on a non-matching byte or when held bytes go back
/// or are dropped. Active decision/auth surfaces have no quiet expiry
/// (`no_idle_timeout = true`).
const late_marker_fresh_window_ms: i64 = 6_000;
/// Hold for the first suffix byte of a stale `LateMarker` window: enough for a
/// rest arriving as one burst to enter bracketed paste on the marker's `~`,
/// while a lone `[` flushes as text within 30 ms.
const late_marker_short_hold_ms: i64 = 30;

pub fn pasteByteIngress(byte: u8) input_action.TerminalInputIngress {
    return .{ .event = .{ .paste_byte = byte } };
}

pub const Decoder = struct {
    mouse: escape_parser.MouseInput = .{},
    stage: u8 = 0,
    param: u16 = 0,
    param2: u16 = 0,
    started_ms: i64 = 0,
    /// Original wire arrival timestamp (ms) of the currently held bare Escape
    /// (`stage == 1`). Used for the 30 ms arrival-triggered non-introducer
    /// pairing cutoff independently of `started_ms` (which governs quiet-flush
    /// deadlines after an upstream reader handoff).
    escape_arrival_ms: i64 = 0,
    /// Absolute timestamp when the current control-string introducer arrived;
    /// never refreshed by payload bytes so continuous typing cannot extend a
    /// hold past `timeout_ms`.
    control_string_started_ms: i64 = 0,
    cancel_pending: bool = false,
    /// True if any byte accumulated in the currently pending escape/CSI/SS3/
    /// Kitty/mouse sequence carried untrusted replay provenance (`RULES.md` S1).
    pending_untrusted: bool = false,
    /// True if any byte in the currently pending escape sequence came directly
    /// from an upstream reply-hold replay (`context.from_reply_hold`), so a
    /// reply-held CSI resolving to `.ignore` on a decision surface latches the
    /// sticky dropped-input guard without false-latching normal terminal reports.
    pending_from_reply_hold: bool = false,
    /// Provenance bit of the second `0x1b` while in double bare Escape (`\x1b\x1b`).
    second_escape_untrusted: bool = false,
    /// Provenance bit of the trailing `0x1b` in `control_string_escape_stage`.
    control_string_escape_untrusted: bool = false,
    /// Latched while the pending sequence began or advanced on a decision/auth
    /// surface so a partial bracketed-paste start marker never quiet-expires.
    paste_marker_no_idle_timeout: bool = false,
    /// Set when an incomplete CSI (`ESC [` + optional params) was aborted by a
    /// fresh `0x1b` on a focused decision/auth surface (`RULES.md` S1): if
    /// the interrupting escape sequence resolves to `.ignore` or quiet-expires,
    /// transitions into timing-independent `orphan_csi` so following CPR tail
    /// bytes (`21;1R`) cannot act as trusted keys.
    aborted_csi_pending: bool = false,
    /// True once an incomplete CSI sequence has remained pending across a read
    /// delivery boundary or >= 30 ms quiet gap (`RULES.md` D9, RULES S1). If it
    /// later completes on a decision/auth surface into an unrecognized `.ignore`
    /// sequence (such as user `'n'` completing a stalled `ESC[?`), the decoder
    /// marks the discard so the sticky `decision_dropped_input_guard` latches.
    csi_held_across_gap: bool = false,
    /// Previous byte fed into the currently pending CSI sequence, used to
    /// distinguish DECRPM (`$y`) from a non-reply `'y'` completing a held CSI.
    csi_prev_byte: u8 = 0,
    /// Captures the bytes of an in-flight escape/CSI sequence (up to 32 bytes)
    /// so untrusted CSI completion on a focused decision surface can
    /// distinguish exact canonical replies (DA1/DECRPM/DEC-2031) from replies
    /// that could have absorbed a user key (`RULES.md` D9, RULES S1).
    csi_buf: [32]u8 = undefined,
    csi_len: u8 = 0,
    csi_overflow: bool = false,
    /// True while feeding bytes deferred from a timed-out private `cursor_probe`
    /// prefix so composer-side quiet expiry tracks provenance separately from an
    /// unrelated stalled private CSI (`RULES.md` S1).
    receiving_private_cursor_probe_deferred: bool = false,
    csi_from_private_cursor_probe: bool = false,
    late_marker: LateMarker = .{},
    alt_string_replay: AltStringReplay = .{},
    /// A legacy mouse report whose column or row byte was an Esc, which the
    /// next byte decides (`feedAfterX10Escape`).
    x10_escape: X10Escape = .none,
    x10_escape_untrusted: bool = false,
    /// Set when flushing a double bare Escape (`\x1b\x1b`) so the replayed
    /// second `0x1b` emits `.escape` immediately without waiting another timeout.
    pending_double_escape: bool = false,
    pending_double_escape_untrusted: bool = false,
    /// Optional byte to replay after the second `.escape` of a flushed double
    /// bare Escape (for example when a non-introducer byte arrives after expiry).
    pending_double_escape_then: ?u8 = null,
    pending_double_escape_then_untrusted: bool = false,
    /// Retains protocol ownership when a control-string introducer (`ESC ]`,
    /// `ESC P`, `ESC _`, `ESC ^`, `ESC X`) stalls on a decision/auth surface so
    /// fragmented tails cannot arrive as raw approval/answer keys (RULES S1).
    orphan_control_string: OrphanControlString = .{},
    /// Retains protocol ownership when an incomplete CSI (`ESC [` + optional
    /// parameter/intermediate bytes) expires on quiet timeout while a decision
    /// or auth surface is focused (`RULES.md` S1). Timing-independent: no
    /// idle timeout while the decision/auth surface remains focused.
    orphan_csi: OrphanCsi = .{},
    /// Remaining UTF-8 continuation bytes expected for an in-progress
    /// multi-byte character so valid UTF-8 continuations in `0x80..0x9F`
    /// (`国` = `E5 9B BD`, `😀` = `F0 9F 98 80`, `ě` = `C4 9B`) stay trusted
    /// while bare 8-bit C1 controls outside UTF-8 (`0x9B` CSI, `0x9D` OSC,
    /// etc.) are treated as untrusted terminal output (`RULES.md` S1, RULES D9).
    utf8_continuations_remaining: u8 = 0,

    const OrphanCsi = struct {
        active: bool = false,
        /// When entered from bare `ESC [` (stage 2), tracks exact match against
        /// `LateMarker.rest[1..]` (`"200~"`) so a split bracketed-paste start
        /// still emits `.paste_start`; null once any byte diverges or when
        /// entered after parameters already arrived.
        paste_next: ?u8 = null,
        dropped_bytes: u32 = 0,
        /// Set when `consumeOrphanCsiByte` exited on a non-CSI byte (`\r`, Ctrl+C)
        /// without observing a CSI final byte (`0x40..0x7E`), so closing the
        /// decision surface preserves unterminated private-CSI provenance for any
        /// later decision surface (`RULES.md` S1).
        ended_without_final: bool = false,
        ended_without_final_from_cursor_probe: bool = false,

        pub fn hasEndedWithoutFinal(self: OrphanCsi) bool {
            return self.ended_without_final or self.ended_without_final_from_cursor_probe;
        }
    };

    const OrphanControlString = struct {
        active: bool = false,
        allow_bel: bool = false,
        saw_escape: bool = false,
        /// When true (entered during a decision/auth surface's strict window or
        /// from an abandoned fx-query reply), orphan discard has NO quiet-timeout
        /// exit even after the DA1 fence reply clears the strict window (RULES S1).
        no_idle_timeout: bool = false,
        /// Saturating drop counter for trace logs only (no byte-cap release).
        dropped_bytes: u32 = 0,
        last_byte_ms: i64 = 0,
    };

    const X10Escape = enum { none, column, row };

    /// Buffers bytes after a control-string introducer (`ESC ]`, `ESC P`,
    /// `ESC _`, `ESC ^`, `ESC X`). A complete well-formed control string ending
    /// in `BEL` (OSC with a numeric code prefix) or `ESC \` (ST) is discarded
    /// cleanly; any unterminated sequence, overflow, or non-ST `ESC` replays
    /// the legacy Alt chord and every buffered byte so real typing is never lost.
    const AltStringReplay = struct {
        const capacity: usize = 256;
        alt_chord: ?shortcut_rules.Chord = null,
        /// One extra slot beyond `capacity` holds a trailing `0x1b` when a
        /// control string is interrupted in `control_string_escape_stage`.
        buf: [capacity + 1]u8 = undefined,
        /// Per-byte provenance for `buf`; every byte buffered in an unclosed
        /// control string replays as untrusted (`RULES.md` S1).
        buf_untrusted: [capacity + 1]bool = @splat(false),
        introducer_untrusted: bool = false,
        len: u16 = 0,
        active: bool = false,
        give_back: ?u16 = null,
        then: ?u8 = null,
        then_untrusted: bool = false,
    };

    /// The rest of a bracketed paste's start marker that comes after its
    /// start ended at its timeout. A slow link splits the marker at any byte,
    /// so a lone Esc, `ESC [`, `ESC [ 2`, `ESC [ 20`, or `ESC [ 200` that
    /// flushes opens a `LateMarker` for the remaining suffix (`[200~`, `200~`,
    /// `00~`, `0~`, or `~`). While unheld (`next == held_from`), it costs no
    /// timer wakeups and clears immediately on any non-matching byte. The
    /// first held byte waits `paste_stall_ms` while fresh (`now_ms < until_ms`)
    /// and `late_marker_short_hold_ms` once stale; matching suffix bytes emit
    /// `.paste_start`. A timed-out held suffix goes back as keys and reopens
    /// the window at the next index, stale. On decision/auth surfaces
    /// (`no_idle_timeout = true`), held bytes never quiet-expire and
    /// `Esc`/`Ctrl+C` discards them with a `debug_trace` log.
    const LateMarker = struct {
        const rest = "[200~";
        /// Index in `rest` of the next byte the marker needs, while a window
        /// is open.
        next: ?u8 = null,
        /// Index in `rest` of the first byte the window holds: 0 after a lone
        /// Esc, 1 after `ESC [`, 2 after `ESC [ 2`, 3 after `ESC [ 20`,
        /// 4 after `ESC [ 200`.
        held_from: u8 = 0,
        until_ms: i64 = 0,
        /// Per-byte provenance for each held byte in `rest[held_from..next]`.
        held_untrusted: [rest.len]bool = @splat(false),
        /// When true (decision/auth surface), held suffix bytes never quiet-expire
        /// and `Esc` or `Ctrl+C` discards them instead of replaying raw digits.
        no_idle_timeout: bool = false,
        /// True when opened from an untrusted bare `ESC` on a decision/auth
        /// surface (`RULES.md` S1): if `'['` matches and a non-paste CSI byte
        /// arrives (`[21;1R`), transitions into timing-independent `orphan_csi`
        /// so neither held digits nor trailing `;1R` bytes can become keys.
        origin_untrusted: bool = false,
        /// While held bytes go back as keys: index in `rest` of the next one.
        give_back: ?u8 = null,
        give_back_end: u8 = 0,
        /// The byte that broke the match, decoded after the held bytes.
        then: ?u8 = null,
        then_untrusted: bool = false,
        reopen_at: ?u8 = null,

        fn open(at: u8, now_ms: i64, no_idle_timeout: bool) LateMarker {
            return .{
                .next = at,
                .held_from = at,
                .until_ms = now_ms + late_marker_fresh_window_ms,
                .no_idle_timeout = no_idle_timeout,
            };
        }

        fn holds(self: *const LateMarker) bool {
            const next = self.next orelse return false;
            return next > self.held_from;
        }
    };

    pub fn reset(self: *Decoder) void {
        self.* = .{};
    }

    /// Marks any incomplete CSI still open at the end of a terminal read
    /// delivery as held across a read boundary (`RULES.md` D9, RULES S1).
    pub fn noteDeliveryEnd(self: *Decoder) void {
        if (escape_parser.isCsiStage(self.stage)) {
            self.csi_held_across_gap = true;
        }
    }

    /// Clears decision/auth no-idle-timeout protection once the surface closes,
    /// keeping any open `LateMarker` active with normal non-decision timeouts.
    pub fn clearPasteMarkerNoIdleTimeout(self: *Decoder) void {
        self.paste_marker_no_idle_timeout = false;
        self.late_marker.no_idle_timeout = false;
    }

    /// Keeps the unfinished sequence, and forgets that its Esc came while an
    /// operation ran: that operation was the closing session's, so the Esc
    /// goes on as one pressed with nothing running.
    pub fn forgetPendingCancel(self: *Decoder) void {
        self.cancel_pending = false;
    }

    pub fn hasPending(self: *const Decoder) bool {
        return self.stage != 0 or self.late_marker.holds() or self.alt_string_replay.give_back != null;
    }

    /// Whether the unfinished sequence is the start of a bracketed paste's
    /// start marker.
    pub fn pendingMayStartPaste(self: *const Decoder) bool {
        return escape_parser.startsPasteStartMarker(self.stage, self.param, self.param2);
    }

    /// Clears a stale ambiguous paste-start prefix (`ESC[`, `ESC[2`, `ESC[20`,
    /// `ESC[200`) once `cursor_probe` proves the bytes were a late split CPR
    /// reply (`RULES.md` A4, RULES D9).
    pub fn discardPendingPastePrefixForConsumedCpr(self: *Decoder) void {
        if (self.stage != 0 and self.pendingMayStartPaste()) {
            self.reset();
        }
        if (self.late_marker.next != null and !self.late_marker.holds()) {
            self.late_marker = .{};
        }
    }

    /// Decodes one byte the terminal sent. The result carries the chord the
    /// byte names, next to its unchanged event.
    pub fn feed(
        self: *Decoder,
        byte: u8,
        context: input_action.TerminalDecodeContext,
    ) input_action.TerminalInputIngress {
        return self.feedWith(byte, context, true);
    }

    /// Decodes a byte that core replays after routing a `remapped_byte`. The
    /// original report already named its chord, so the replay names none, and
    /// a personal shortcut cannot fire twice for one key press.
    pub fn feedReplay(
        self: *Decoder,
        byte: u8,
        context: input_action.TerminalDecodeContext,
    ) input_action.TerminalInputIngress {
        return self.feedWith(byte, context, false);
    }

    fn feedWith(
        self: *Decoder,
        byte: u8,
        context: input_action.TerminalDecodeContext,
        names_chord: bool,
    ) input_action.TerminalInputIngress {
        const untrusted = context.from_reply_hold;
        var ingress = input_action.TerminalInputIngress{
            .interrupts_pending_text = byte < 0x80 and !context.paste_active,
        };

        if (context.paste_active) {
            return pasteByteIngress(byte);
        }

        if (self.orphan_control_string.active) {
            if (self.orphan_control_string.saw_escape) {
                if (byte == '\\') {
                    const total = self.orphan_control_string.dropped_bytes +| 2;
                    debug_trace.logf("input", "orphan control string ended bytes={d} reason=st", .{total});
                    self.reset();
                    ingress.discarded = .all;
                    appendAction(&ingress, .ignore, false, null, false);
                    return ingress;
                }
                // VT500 model: ESC ended the orphan control string; clear
                // orphan state and fall through with `stage == 1` already set
                // so `ESC + byte` decodes normally (e.g. `ESC [ 200 ~`,
                // `ESC [ B`, Kitty CSI-u, or Alt chords).
                debug_trace.logf(
                    "input",
                    "orphan control string ended bytes={d} reason=escape_interrupt",
                    .{self.orphan_control_string.dropped_bytes},
                );
                self.orphan_control_string = .{};
            } else if (!self.orphan_control_string.no_idle_timeout and
                !context.orphan_control_string and
                context.now_ms - self.orphan_control_string.last_byte_ms >= orphan_control_string_idle_timeout_ms)
            {
                // Outside decision/auth surfaces only: recover typing after 1.5 s
                // quiet. While a decision or auth surface owns input, there is NO
                // quiet-timeout exit (RULES S1): orphan ends only on BEL (OSC), ST,
                // CAN/SUB, an ESC-prefixed key, or when the surface closes.
                debug_trace.logf(
                    "input",
                    "orphan control string ended bytes={d} reason=idle_timeout",
                    .{self.orphan_control_string.dropped_bytes},
                );
                self.orphan_control_string = .{};
            } else {
                self.consumeOrphanControlStringByte(byte, context.now_ms, context.cancel_pending, untrusted, &ingress);
                return ingress;
            }
        }

        if (self.orphan_csi.active) {
            if (self.consumeOrphanCsiByte(byte, &ingress)) return ingress;
        }

        if (self.late_marker.give_back) |at| {
            if (byte == LateMarker.rest[at]) {
                self.giveBackHeld(&ingress, context.now_ms);
                return ingress;
            }
            self.late_marker = .{};
        }
        if (self.pending_double_escape) {
            const double_untrusted = self.pending_double_escape_untrusted or untrusted;
            self.pending_double_escape = false;
            self.pending_double_escape_untrusted = false;
            const then = self.pending_double_escape_then;
            const then_untrusted = self.pending_double_escape_then_untrusted;
            self.pending_double_escape_then = null;
            self.pending_double_escape_then_untrusted = false;
            if (byte == 0x1b) {
                appendAction(&ingress, .escape, context.cancel_pending, null, double_untrusted);
                ingress.replay_byte_after_routing = then;
                ingress.replay_byte_untrusted = then_untrusted;
                return ingress;
            }
        }
        if (self.alt_string_replay.give_back) |at| {
            if (byte == self.alt_string_replay.buf[at]) {
                self.giveBackAltString(&ingress, context.now_ms);
                return ingress;
            }
            self.alt_string_replay = .{};
        }
        if (self.stage == 0 and self.late_marker.next != null) {
            const late_untrusted = untrusted or (context.cpr_fence_active and isCprPlainByte(byte));
            if (self.feedLateMarker(byte, context.now_ms, late_untrusted, context.paste_marker_no_idle_timeout, &ingress)) return ingress;
        }
        if (self.x10_escape != .none) {
            if (self.feedAfterX10Escape(byte, context, untrusted, &ingress)) return ingress;
        }

        if (byte == 0x1b and self.stage == 0) {
            self.utf8_continuations_remaining = 0;
            self.beginEscape(context.now_ms, context.cancel_pending, untrusted);
            if (context.escape_arrival_ms) |arrived_ms| self.escape_arrival_ms = arrived_ms;
            self.paste_marker_no_idle_timeout = context.paste_marker_no_idle_timeout;
            return ingress;
        }

        if (self.stage == 0) {
            if (self.utf8_continuations_remaining > 0) {
                if (byte >= 0x80 and byte <= 0xBF) {
                    self.utf8_continuations_remaining -= 1;
                } else {
                    self.utf8_continuations_remaining = 0;
                }
            } else if (byte >= 0x80 and byte <= 0x9F) {
                // fx never enables 8-bit S8C1T controls, so a bare `0x80..0x9F`
                // outside a UTF-8 lead byte is an 8-bit C1 terminal control.
                // On decision/auth surfaces, `0x9B` starts timing-independent
                // `orphan_csi`, C1 control-string introducers start
                // `orphan_control_string`, and any other bare C1 is dropped
                // (`RULES.md` S1).
                if (context.decision_surface_focused) {
                    if (byte == 0x9B) {
                        self.orphan_csi = .{ .active = true, .paste_next = null };
                        debug_trace.logf("input", "orphan csi entered c1=true", .{});
                    } else if (byte == 0x9D or byte == 0x90 or byte == 0x98 or byte == 0x9E or byte == 0x9F) {
                        self.enterOrphanForIntroducer(byte == 0x9D, context.now_ms);
                    } else {
                        debug_trace.logf("input", "dropped bare c1 control byte code=0x{x:0>2}", .{byte});
                    }
                    ingress.discarded = .all;
                    appendAction(&ingress, .ignore, false, null, true);
                    return ingress;
                }
                appendRaw(&ingress, byte, null, true);
                return ingress;
            }
            if (byte >= 0xC2 and byte <= 0xDF) {
                self.utf8_continuations_remaining = 1;
            } else if (byte >= 0xE0 and byte <= 0xEF) {
                self.utf8_continuations_remaining = 2;
            } else if (byte >= 0xF0 and byte <= 0xF4) {
                self.utf8_continuations_remaining = 3;
            }
        }

        if (escape_parser.isMouseReportDiscardStage(self.stage)) {
            const discard = escape_parser.consumeMouseReportDiscardByte(
                &self.stage,
                &self.param,
                &self.param2,
                &self.mouse,
                byte,
            );
            switch (discard) {
                .pending => {
                    self.started_ms = context.now_ms;
                    self.pending_untrusted = self.pending_untrusted or untrusted;
                },
                .report_end => {
                    debug_trace.logf("input", "discard pending mouse report reason=report_end", .{});
                    self.finishEscape();
                    ingress.discarded = .all;
                },
                .bound => {
                    debug_trace.logf("input", "discard pending mouse report reason=bound", .{});
                    self.finishEscape();
                    ingress.discarded = .all;
                },
                .restart => {
                    debug_trace.logf("input", "discard pending mouse report reason=restart", .{});
                    self.started_ms = context.now_ms;
                    self.cancel_pending = context.cancel_pending;
                    self.pending_untrusted = untrusted;
                    self.second_escape_untrusted = false;
                    ingress.discarded = .before_byte;
                },
            }
            return ingress;
        }

        // A legacy mouse report's button byte is 32 or more, so an Esc there
        // starts a new sequence, such as a paste's start marker. A column or
        // row of 251 wraps to 27, the Esc byte, so there the next byte
        // decides (`feedAfterX10Escape`).
        if (byte == 0x1b and escape_parser.isLegacyX10PayloadStage(self.stage)) {
            if (escape_parser.isLegacyX10ButtonStage(self.stage)) {
                debug_trace.logf("input", "discard pending mouse report reason=escape", .{});
                self.beginEscape(context.now_ms, context.cancel_pending, untrusted);
                ingress.discarded = .before_byte;
                return ingress;
            }
            if (escape_parser.isLegacyX10RowStage(self.stage)) {
                self.x10_escape = .row;
            } else {
                var no_chord: ?shortcut_rules.Chord = null;
                _ = escape_parser.consumeKeyReport(&self.stage, &self.param, &self.param2, &self.mouse, byte, &no_chord);
                self.x10_escape = .column;
            }
            self.x10_escape_untrusted = untrusted;
            self.started_ms = context.now_ms;
            return ingress;
        }

        if (self.stage != 0) {
            if (escape_parser.isBareEscapeStage(self.stage)) {
                if (!escape_parser.isEscapeSequenceIntroducerByte(byte)) {
                    const timed_out = if (context.escape_timeout_ms) |t| context.now_ms - self.escape_arrival_ms >= t else false;
                    const fenced = context.decision_surface_focused and
                        (self.pending_untrusted or self.second_escape_untrusted or untrusted or context.cpr_fence_active);
                    if (timed_out or (escape_parser.isDoubleBareEscapeStage(self.stage) and byte != 0x1b and !fenced)) {
                        self.expireBareEscape(
                            context.now_ms,
                            context.decision_surface_focused,
                            context.cpr_fence_active,
                            context.paste_marker_no_idle_timeout,
                            byte,
                            untrusted,
                            context.escape_arrival_ms,
                            &ingress,
                        );
                        return ingress;
                    }
                }
            }
            if (byte == 0x03 and escape_parser.isCsiStage(self.stage)) {
                if (escape_parser.startsPasteStartMarker(self.stage, self.param, self.param2)) {
                    debug_trace.logf("input", "discard pending paste start marker reason=ctrl_c", .{});
                } else {
                    debug_trace.logf("input", "discard pending control sequence reason=ctrl_c", .{});
                }
                self.reset();
                ingress.discarded = .before_byte;
                const control_chord = if (names_chord and !untrusted) shortcut_rules.fromControlByte(byte) else null;
                appendRaw(&ingress, byte, control_chord, untrusted);
                return ingress;
            }
            if (context.paste_marker_no_idle_timeout) self.paste_marker_no_idle_timeout = true;
            const prior_stage = self.stage;
            const prior_paste_marker = !escape_parser.isBareEscapeStage(self.stage) and
                escape_parser.startsPasteStartMarker(self.stage, self.param, self.param2);
            if (self.alt_string_replay.active and escape_parser.isControlStringStage(self.stage)) {
                if (escape_parser.isControlStringEscapeStage(self.stage)) {
                    if (byte == '\\') {
                        // Complete ST (`ESC \`) terminates the control string cleanly.
                        self.alt_string_replay = .{};
                    } else if (context.orphan_control_string) {
                        // VT500 model on decision/auth surfaces: discard the
                        // incomplete control string and decode `ESC + byte`
                        // normally (so `ESC [ 200 ~` or arrow/Kitty keys work).
                        const esc_untrusted = self.control_string_escape_untrusted;
                        debug_trace.logf(
                            "input",
                            "orphan control string ended bytes={d} reason=escape_interrupt",
                            .{self.alt_string_replay.len},
                        );
                        self.reset();
                        self.beginEscape(context.now_ms, context.cancel_pending, esc_untrusted);
                    } else {
                        // Non-ST `ESC` + `byte`: replay the Alt chord, buffered bytes, `ESC`, and `byte`.
                        self.alt_string_replay.buf[self.alt_string_replay.len] = 0x1b;
                        self.alt_string_replay.buf_untrusted[self.alt_string_replay.len] = true;
                        self.alt_string_replay.len += 1;
                        self.beginAltStringGiveBack(&ingress, byte, untrusted);
                        return ingress;
                    }
                } else if (escape_parser.isOscStringStage(self.stage) and byte == 0x07) {
                    if (hasOscNumericPrefix(self.alt_string_replay.buf[0..self.alt_string_replay.len])) {
                        // Complete BEL-terminated OSC sequence.
                        self.alt_string_replay = .{};
                    } else if (context.orphan_control_string) {
                        debug_trace.logf(
                            "input",
                            "orphan control string ended bytes={d} reason=bel",
                            .{@as(u32, self.alt_string_replay.len) +| 1},
                        );
                        self.reset();
                        ingress.discarded = .all;
                        appendAction(&ingress, .ignore, false, null, false);
                        return ingress;
                    } else {
                        self.beginAltStringGiveBack(&ingress, byte, untrusted);
                        return ingress;
                    }
                } else if ((byte == 0x18 or byte == 0x1a) and context.orphan_control_string) {
                    debug_trace.logf(
                        "input",
                        "orphan control string ended bytes={d} reason=cancel",
                        .{@as(u32, self.alt_string_replay.len) +| 1},
                    );
                    self.reset();
                    ingress.discarded = .all;
                    appendAction(&ingress, .ignore, false, null, false);
                    return ingress;
                } else if (byte == 0x1b) {
                    self.control_string_escape_untrusted = untrusted;
                } else {
                    if (self.alt_string_replay.len == AltStringReplay.capacity) {
                        if (context.orphan_control_string) {
                            self.enterOrphanControlString(context.now_ms, &ingress);
                            self.consumeOrphanControlStringByte(byte, context.now_ms, context.cancel_pending, untrusted, &ingress);
                            return ingress;
                        }
                        self.beginAltStringGiveBack(&ingress, byte, untrusted);
                        return ingress;
                    }
                    self.alt_string_replay.buf[self.alt_string_replay.len] = byte;
                    self.alt_string_replay.buf_untrusted[self.alt_string_replay.len] = true;
                    self.alt_string_replay.len += 1;
                }
            }
            const prev_csi_byte = self.csi_prev_byte;
            if (escape_parser.isCsiStage(self.stage) and context.now_ms - self.started_ms >= 30) {
                self.csi_held_across_gap = true;
            }
            var report_chord: ?shortcut_rules.Chord = null;
            const action = escape_parser.consumeKeyReport(
                &self.stage,
                &self.param,
                &self.param2,
                &self.mouse,
                byte,
                &report_chord,
            );
            const chord = if (names_chord) report_chord else null;

            if (!escape_parser.isControlStringStage(prior_stage) and escape_parser.isControlStringStage(self.stage)) {
                self.control_string_started_ms = context.now_ms;
                self.control_string_escape_untrusted = false;
                self.alt_string_replay = .{
                    .alt_chord = if (names_chord) escape_parser.controlStringAltChord(self.stage, byte) else null,
                    .introducer_untrusted = self.pending_untrusted or self.second_escape_untrusted or untrusted,
                    .active = true,
                };
            }

            if (byte == 0x1b and escape_parser.isBareEscapeStage(self.stage)) {
                if (prior_paste_marker) {
                    debug_trace.logf("input", "discard pending paste start marker reason=escape", .{});
                } else if (escape_parser.isCsiStage(prior_stage)) {
                    debug_trace.logf("input", "discard pending control sequence reason=escape", .{});
                    if (context.decision_surface_focused) {
                        ingress.discarded = .before_byte;
                    }
                }
                self.started_ms = context.now_ms;
                self.escape_arrival_ms = context.escape_arrival_ms orelse context.now_ms;
                if (escape_parser.isDoubleBareEscapeStage(prior_stage)) {
                    // Third (or later) consecutive raw ESC: emit the oldest ESC
                    // immediately while keeping `\x1b\x1b` pending for Option+arrow
                    // or double-Esc flush (F-T7224-01, RULES D9).
                    const was_cancel_pending = self.cancel_pending;
                    const oldest_untrusted = self.pending_untrusted;
                    self.cancel_pending = context.cancel_pending;
                    self.pending_untrusted = self.second_escape_untrusted;
                    self.second_escape_untrusted = untrusted;
                    appendAction(&ingress, .escape, was_cancel_pending, null, oldest_untrusted);
                    return ingress;
                }
                if (escape_parser.isDoubleBareEscapeStage(self.stage)) {
                    // Second consecutive raw ESC (`stage 1 -> double_bare_escape`):
                    // keep each ESC's provenance bit independently.
                    self.second_escape_untrusted = untrusted;
                    self.cancel_pending = context.cancel_pending;
                    ingress.discarded = .before_byte;
                    return ingress;
                }
                self.cancel_pending = context.cancel_pending;
                self.pending_untrusted = untrusted;
                self.pending_from_reply_hold = context.from_reply_hold;
                self.second_escape_untrusted = false;
                self.csi_held_across_gap = false;
                self.csi_prev_byte = 0;
                if (context.decision_surface_focused and escape_parser.isIncompleteCsiStage(prior_stage)) {
                    self.aborted_csi_pending = true;
                }
                ingress.discarded = .before_byte;
                return ingress;
            }

            const seq_untrusted = self.pending_untrusted or self.second_escape_untrusted or untrusted;
            const seq_from_reply_hold = self.pending_from_reply_hold or context.from_reply_hold;
            if (prior_stage == 0) {
                self.csi_len = 0;
                self.csi_overflow = false;
                self.csi_from_private_cursor_probe = self.receiving_private_cursor_probe_deferred;
            } else if (!self.receiving_private_cursor_probe_deferred) {
                self.csi_from_private_cursor_probe = false;
            }
            if (prior_stage != 0 or self.stage != 0) {
                if (self.csi_len < self.csi_buf.len) {
                    self.csi_buf[self.csi_len] = byte;
                    self.csi_len += 1;
                } else {
                    self.csi_overflow = true;
                }
            }
            if (self.stage != 0) {
                self.started_ms = context.now_ms;
                self.pending_untrusted = seq_untrusted;
                self.pending_from_reply_hold = seq_from_reply_hold;
                self.second_escape_untrusted = false;
                self.csi_prev_byte = byte;
            }

            if (escape_parser.isBareEscapeStage(prior_stage) and
                self.stage == 0 and
                context.decision_surface_focused and
                (seq_untrusted or context.cpr_fence_active) and
                byte != '[' and byte != 'O' and byte != 0x1b)
            {
                // An untrusted or probe-fenced `ESC` followed by a non-CSI/non-SS3
                // byte (such as `ESC 1`, `ESC 3`, or `ESC \r` during a pending
                // cursor probe) cannot be cleanly separated from a reply tail:
                // treat the whole sequence as untrusted and emit cancel-only
                // `.escape`, discarding the trailing byte so a following Enter
                // can never affirm the unchanged default (`RULES.md` S1, RULES D9).
                const was_cancel_pending = self.takeCancelPending();
                self.finishEscape();
                ingress.discarded = .all;
                appendAction(&ingress, .escape, was_cancel_pending, null, true);
                return ingress;
            }

            if (prior_stage == 1 and
                self.stage == 0 and
                (action == null or action.? == .ignore) and
                shouldReplayControlAfterBareEscape(byte))
            {
                const was_cancel_pending = self.takeCancelPending();
                const esc_untrusted = self.pending_untrusted;
                self.finishEscape();
                appendAction(&ingress, .escape, was_cancel_pending, null, esc_untrusted);
                ingress.replay_byte_after_routing = byte;
                ingress.replay_byte_untrusted = untrusted;
                return ingress;
            }

            if (action) |resolved| {
                const was_cancel_pending = self.takeCancelPending();
                const was_aborted_csi = self.aborted_csi_pending;
                const was_held_csi_gap = self.csi_held_across_gap;
                if (self.stage == 0) self.finishEscape();
                if (resolved != .ignore and self.late_marker.next != null and !self.late_marker.holds()) {
                    self.late_marker = .{};
                }
                if (was_aborted_csi and self.stage == 0 and context.decision_surface_focused and resolved == .ignore) {
                    self.orphan_csi = .{ .active = true, .paste_next = null };
                    debug_trace.logf("input", "orphan csi entered aborted_csi=true", .{});
                }
                const held_csi_non_reply = (was_held_csi_gap or byte < 0x20) and
                    self.stage == 0 and
                    context.decision_surface_focused and
                    resolved == .ignore and
                    escape_parser.isCsiStage(prior_stage) and
                    !isRecognizedTerminalCsiReplyFinal(byte, prev_csi_byte);
                const bare_esc_swallowed_key = (escape_parser.isBareEscapeStage(prior_stage) or
                    escape_parser.isDoubleBareEscapeStage(prior_stage)) and
                    self.stage == 0 and
                    context.decision_surface_focused and
                    resolved == .ignore and
                    byte >= 0x20 and byte < 0x7f;
                const csi_bytes: []const u8 = if (self.csi_overflow) "" else self.csi_buf[0..self.csi_len];
                const is_private_csi = !self.csi_overflow and
                    csi_bytes.len >= 3 and
                    std.mem.startsWith(u8, csi_bytes, "\x1b[?");
                const recognized_single_read_private_csi = is_private_csi and
                    !seq_untrusted and
                    !was_held_csi_gap and
                    isRecognizedPrivateCsiReply(csi_bytes, context.canonical_da1);
                const untrusted_or_malformed_csi_discard = self.stage == 0 and
                    context.decision_surface_focused and
                    resolved == .ignore and
                    escape_parser.isCsiStage(prior_stage) and
                    (was_held_csi_gap or
                        seq_untrusted or
                        (is_private_csi and !recognized_single_read_private_csi));
                const reply_hold_ignored_seq = seq_from_reply_hold and
                    self.stage == 0 and
                    context.decision_surface_focused and
                    resolved == .ignore and
                    prior_stage != 0;
                if (self.stage == 0) {
                    self.csi_len = 0;
                    self.csi_overflow = false;
                }
                if (held_csi_non_reply or bare_esc_swallowed_key or untrusted_or_malformed_csi_discard or reply_hold_ignored_seq) {
                    if (held_csi_non_reply) {
                        debug_trace.logf("input", "held csi completed by non-reply byte", .{});
                    } else if (bare_esc_swallowed_key) {
                        debug_trace.logf("input", "bare escape swallowed printable key on decision surface", .{});
                    } else if (untrusted_or_malformed_csi_discard) {
                        debug_trace.logf("input", "untrusted csi discarded on decision surface", .{});
                    }
                    ingress.discarded = .all;
                }
                appendAction(
                    &ingress,
                    resolved,
                    was_cancel_pending,
                    if (seq_untrusted) null else chord,
                    seq_untrusted or held_csi_non_reply or bare_esc_swallowed_key or reply_hold_ignored_seq,
                );
                return ingress;
            }

            if (self.stage != 0 or prior_stage != 0) {
                if (self.stage == 0) {
                    _ = self.takeCancelPending();
                    const was_aborted_csi = self.aborted_csi_pending;
                    const was_held_csi_gap = self.csi_held_across_gap;
                    self.finishEscape();
                    if (was_aborted_csi and context.decision_surface_focused) {
                        self.orphan_csi = .{ .active = true, .paste_next = null };
                        debug_trace.logf("input", "orphan csi entered aborted_csi=true", .{});
                    }
                    const held_csi_non_reply = (was_held_csi_gap or byte < 0x20) and
                        context.decision_surface_focused and
                        escape_parser.isCsiStage(prior_stage) and
                        !isRecognizedTerminalCsiReplyFinal(byte, prev_csi_byte);
                    const reply_hold_ignored_seq = seq_from_reply_hold and
                        context.decision_surface_focused and
                        prior_stage != 0;
                    if (held_csi_non_reply) {
                        debug_trace.logf("input", "held csi completed by non-reply byte", .{});
                        ingress.discarded = .all;
                    } else if (reply_hold_ignored_seq) {
                        ingress.discarded = .all;
                    }
                    appendAction(&ingress, .ignore, false, null, seq_untrusted or held_csi_non_reply or reply_hold_ignored_seq);
                }
                return ingress;
            }
        }

        const cpr_fence_untrusted = untrusted or (context.cpr_fence_active and isCprPlainByte(byte));
        const control_chord = if (names_chord and !cpr_fence_untrusted) shortcut_rules.fromControlByte(byte) else null;
        if (escape_parser.controlByteFeatureAction(byte)) |resolved| {
            appendAction(&ingress, resolved, false, control_chord, cpr_fence_untrusted);
        } else {
            appendRaw(&ingress, byte, control_chord, cpr_fence_untrusted);
        }
        return ingress;
    }

    fn isCprPlainByte(byte: u8) bool {
        return byte == '[' or byte == ';' or byte == '?' or byte == 'R' or (byte >= '0' and byte <= '9');
    }

    /// Whether the pending sequence is an incomplete CSI sequence (`ESC [`,
    /// `ESC [ 2...`, `ESC [ ?...`, `ESC [ >...`, etc.) whose quiet timeout is
    /// disabled on an active decision or auth surface so neither split
    /// bracketed-paste start markers nor fragmented terminal CSI replies
    /// (DECRPM, DA1, DA2, CPR) can expire into raw input (RULES S1).
    fn holdsNoIdleDecisionCsi(self: *const Decoder, surface_no_idle_timeout: bool) bool {
        if (!(self.paste_marker_no_idle_timeout or surface_no_idle_timeout)) return false;
        return escape_parser.isCsiStage(self.stage);
    }

    /// Milliseconds until `flushDueWithPolicy` becomes true for the currently pending
    /// sequence, or null when nothing is waiting on a flush deadline.
    pub fn nextFlushWakeMsWithPolicy(
        self: *const Decoder,
        now_ms: i64,
        timeout_ms: i64,
        paste_marker_no_idle_timeout: bool,
    ) ?i32 {
        if (self.stage == 0) {
            if (!self.late_marker.holds() or self.late_marker.no_idle_timeout or paste_marker_no_idle_timeout) return null;
            return clampWakeMs(self.late_marker.until_ms - now_ms);
        }
        if (self.holdsNoIdleDecisionCsi(paste_marker_no_idle_timeout)) return null;
        if (escape_parser.isControlStringStage(self.stage)) {
            return clampWakeMs(self.control_string_started_ms + timeout_ms - now_ms);
        }
        const effective_timeout_ms = if (escape_parser.isMouseReportPayloadStage(self.stage))
            @max(timeout_ms, mouse_report_escape_timeout_ms)
        else if (escape_parser.holdsPasteStartMarkerDigits(self.stage, self.param, self.param2))
            @max(timeout_ms, paste_framing.paste_stall_ms)
        else
            timeout_ms;
        return clampWakeMs(self.started_ms + effective_timeout_ms - now_ms);
    }

    fn clampWakeMs(remaining_ms: i64) i32 {
        if (remaining_ms <= 0) return 0;
        return @intCast(@min(remaining_ms, std.math.maxInt(i32)));
    }

    /// Whether a sequence has waited past its timeout, so a flush would act on it.
    pub fn flushDueWithPolicy(
        self: *const Decoder,
        now_ms: i64,
        timeout_ms: i64,
        paste_marker_no_idle_timeout: bool,
    ) bool {
        if (self.stage == 0) {
            if (!self.late_marker.holds() or self.late_marker.no_idle_timeout or paste_marker_no_idle_timeout) return false;
            return now_ms >= self.late_marker.until_ms;
        }
        if (self.holdsNoIdleDecisionCsi(paste_marker_no_idle_timeout)) return false;
        if (escape_parser.isControlStringStage(self.stage)) {
            return now_ms - self.control_string_started_ms >= timeout_ms;
        }
        // Digits of a paste's start marker wait a stall's time, as a paste's
        // next block does, before handing off to `LateMarker`. A lone Esc
        // or `ESC [` keeps its timeout on non-decision surfaces, and
        // `LateMarker` takes their rest.
        const effective_timeout_ms = if (escape_parser.isMouseReportPayloadStage(self.stage))
            @max(timeout_ms, mouse_report_escape_timeout_ms)
        else if (escape_parser.holdsPasteStartMarkerDigits(self.stage, self.param, self.param2))
            @max(timeout_ms, paste_framing.paste_stall_ms)
        else
            timeout_ms;
        return now_ms - self.started_ms >= effective_timeout_ms;
    }

    /// Immediately flushes an unclosed control-string candidate at the end of a
    /// read delivery when no terminal query that answers with a control string
    /// is outstanding, leaving bare Esc and CSI sequences untouched. When
    /// `enter_orphan` is true (decision/auth surface focused), retains protocol
    /// ownership in `orphan_control_string` instead of replaying an Alt key.
    pub fn flushPendingControlString(
        self: *Decoder,
        now_ms: i64,
        enter_orphan: bool,
    ) input_action.TerminalInputIngress {
        var ingress = input_action.TerminalInputIngress{};
        if (!escape_parser.isControlStringStage(self.stage)) return ingress;
        if (enter_orphan) {
            self.enterOrphanControlString(now_ms, &ingress);
            return ingress;
        }
        self.flushControlString(&ingress);
        return ingress;
    }

    /// Ends orphan control-string and orphan CSI discard immediately (for
    /// example, when the decision/auth surface closes). Returns true if either
    /// orphan state was active.
    pub fn clearOrphanControlString(self: *Decoder, reason: []const u8) bool {
        var cleared = false;
        if (self.orphan_control_string.active) {
            debug_trace.logf(
                "input",
                "orphan control string ended reason={s} dropped_bytes={d}",
                .{ reason, self.orphan_control_string.dropped_bytes },
            );
            self.orphan_control_string = .{};
            cleared = true;
        }
        if (self.orphan_csi.active) {
            debug_trace.logf(
                "input",
                "orphan csi ended reason={s} dropped_bytes={d}",
                .{ reason, self.orphan_csi.dropped_bytes },
            );
            self.orphan_csi = .{};
            cleared = true;
        }
        return cleared;
    }

    fn consumeOrphanCsiByte(
        self: *Decoder,
        byte: u8,
        ingress: *input_action.TerminalInputIngress,
    ) bool {
        if (byte == 0x1b) {
            debug_trace.logf(
                "input",
                "orphan csi ended bytes={d} reason=escape_interrupt",
                .{self.orphan_csi.dropped_bytes},
            );
            self.orphan_csi = .{};
            return false;
        }
        // CSI parameter bytes (`0x30..0x3F`: `0-9:;<=>?`) and intermediate
        // bytes (`0x20..0x2F`) belong to the abandoned CSI tail.
        if ((byte >= 0x30 and byte <= 0x3F) or (byte >= 0x20 and byte <= 0x2F)) {
            if (self.orphan_csi.paste_next) |next| {
                if (next < LateMarker.rest.len and byte == LateMarker.rest[next]) {
                    self.orphan_csi.paste_next = next + 1;
                } else {
                    self.orphan_csi.paste_next = null;
                }
            }
            self.orphan_csi.dropped_bytes = self.orphan_csi.dropped_bytes +| 1;
            debug_trace.logf("input", "orphan csi dropped byte total_bytes={d}", .{self.orphan_csi.dropped_bytes});
            ingress.discarded = .all;
            appendAction(ingress, .ignore, false, null, true);
            return true;
        }
        // One CSI final byte (`0x40..0x7E`, e.g. `R`, `c`, `y`, `~`) terminates
        // the abandoned CSI sequence.
        if (byte >= 0x40 and byte <= 0x7E) {
            if (self.orphan_csi.paste_next) |next| {
                if (next + 1 == LateMarker.rest.len and byte == LateMarker.rest[next]) {
                    debug_trace.logf("input", "paste start marker finished after orphan csi", .{});
                    self.orphan_csi = .{};
                    appendAction(ingress, .paste_start, false, null, false);
                    return true;
                }
            }
            self.orphan_csi.dropped_bytes = self.orphan_csi.dropped_bytes +| 1;
            debug_trace.logf("input", "orphan csi ended bytes={d} reason=final_byte", .{self.orphan_csi.dropped_bytes});
            self.orphan_csi = .{};
            ingress.discarded = .all;
            appendAction(ingress, .ignore, false, null, true);
            return true;
        }
        // Any byte outside CSI grammar (such as Enter or Ctrl-C) ends orphan
        // CSI immediately and decodes normally, while preserving that no CSI
        // final byte was seen yet.
        debug_trace.logf("input", "orphan csi ended bytes={d} reason=non_csi_byte", .{self.orphan_csi.dropped_bytes});
        self.orphan_csi = .{ .ended_without_final = true };
        return false;
    }

    /// True while orphan control-string or orphan-CSI discard has dropped at
    /// least one byte and is still active, so the UI shows a non-silent
    /// recovery hint (RULES D9, RULES S1).
    pub fn orphanDiscardHintActive(self: *const Decoder) bool {
        return (self.orphan_control_string.active and self.orphan_control_string.dropped_bytes > 0) or
            (self.orphan_csi.active and self.orphan_csi.dropped_bytes > 0);
    }

    /// Enters orphan control-string discard directly after an upstream monitor
    /// dropped or handed off a stalled control-string introducer so its late
    /// tail cannot become decision input (RULES S1).
    pub fn enterOrphanForIntroducer(self: *Decoder, allow_bel: bool, now_ms: i64) void {
        self.reset();
        self.orphan_control_string = .{
            .active = true,
            .allow_bel = allow_bel,
            .saw_escape = false,
            .no_idle_timeout = true,
            .dropped_bytes = 0,
            .last_byte_ms = now_ms,
        };
        debug_trace.logf("input", "orphan control string entered osc={} buffered_bytes=0", .{allow_bel});
    }

    /// If the decoder is currently mid control string when a decision/auth
    /// surface becomes visible, transitions immediately into orphan discard.
    pub fn enterOrphanIfInControlString(self: *Decoder, now_ms: i64) void {
        if (!escape_parser.isControlStringStage(self.stage)) return;
        var ignored = input_action.TerminalInputIngress{};
        self.enterOrphanControlString(now_ms, &ignored);
    }

    fn enterOrphanControlString(
        self: *Decoder,
        now_ms: i64,
        ingress: *input_action.TerminalInputIngress,
    ) void {
        const allow_bel = escape_parser.isOscStringStage(self.stage) or self.param == ']';
        const saw_escape = escape_parser.isControlStringEscapeStage(self.stage);
        const esc_untrusted = self.control_string_escape_untrusted;
        const was_cancel_pending = self.cancel_pending;
        const buffered: u32 = self.alt_string_replay.len;
        self.reset();
        self.orphan_control_string = .{
            .active = true,
            .allow_bel = allow_bel,
            .saw_escape = saw_escape,
            .no_idle_timeout = true,
            .dropped_bytes = buffered,
            .last_byte_ms = now_ms,
        };
        if (saw_escape) {
            // Preserve the trailing ESC across reads so `\` completes ST,
            // `[200~` starts paste, and a quiet timeout emits bare Esc.
            self.beginEscape(now_ms, was_cancel_pending, esc_untrusted);
        }
        debug_trace.logf(
            "input",
            "orphan control string entered osc={} buffered_bytes={d}",
            .{ allow_bel, buffered },
        );
        ingress.discarded = .all;
        if (!saw_escape) appendAction(ingress, .ignore, false, null, false);
    }

    fn consumeOrphanControlStringByte(
        self: *Decoder,
        byte: u8,
        now_ms: i64,
        cancel_pending: bool,
        untrusted: bool,
        ingress: *input_action.TerminalInputIngress,
    ) void {
        var orphan = &self.orphan_control_string;
        orphan.last_byte_ms = now_ms;
        if (byte == 0x1b) {
            // VT500 model: ESC always transitions out of the control-string
            // body; the next byte decides ST (`\`) vs a normal escape sequence
            // (`[200~`, arrows, Kitty CSI-u), or timeout emits bare Esc.
            orphan.saw_escape = true;
            self.beginEscape(now_ms, cancel_pending, untrusted);
            return;
        }
        ingress.discarded = .all;
        if (byte == 0x18 or byte == 0x1a) {
            orphan.dropped_bytes = orphan.dropped_bytes +| 1;
            debug_trace.logf("input", "orphan control string ended bytes={d} reason=cancel", .{orphan.dropped_bytes});
            self.orphan_control_string = .{};
            if (ingress.event == null) appendAction(ingress, .ignore, false, null, true);
            return;
        }
        if (orphan.allow_bel and byte == 0x07) {
            orphan.dropped_bytes = orphan.dropped_bytes +| 1;
            debug_trace.logf("input", "orphan control string ended bytes={d} reason=bel", .{orphan.dropped_bytes});
            self.orphan_control_string = .{};
            if (ingress.event == null) appendAction(ingress, .ignore, false, null, true);
            return;
        }
        orphan.dropped_bytes = orphan.dropped_bytes +| 1;
        debug_trace.logf("input", "orphan control string dropped byte total_bytes={d}", .{orphan.dropped_bytes});
        // While `orphan_control_string` stays active, `orphanDiscardHintActive()`
        // already shows the hint and blocks affirmative decisions (and `Enter`
        // itself is swallowed inside the string). Passing `from_replay = false`
        // here lets a clean terminal `ST` (`ESC \`) close a real OSC/DCS string
        // without stranding a subsequent explicit key, while abrupt `BEL`/`CAN`/
        // `SUB` exits above keep the persistent dropped-input guard latched.
        if (ingress.event == null) appendAction(ingress, .ignore, false, null, false);
    }

    fn flushControlString(self: *Decoder, ingress: *input_action.TerminalInputIngress) void {
        if (escape_parser.isControlStringEscapeStage(self.stage)) {
            self.alt_string_replay.buf[self.alt_string_replay.len] = 0x1b;
            self.alt_string_replay.buf_untrusted[self.alt_string_replay.len] = true;
            self.alt_string_replay.len += 1;
        }
        if (self.alt_string_replay.len > 0) {
            self.beginAltStringGiveBack(ingress, null, false);
            return;
        }
        const was_cancel_pending = self.cancel_pending;
        const introducer_untrusted = self.alt_string_replay.introducer_untrusted;
        const alt_chord = if (introducer_untrusted) null else self.alt_string_replay.alt_chord;
        self.reset();
        appendAction(ingress, .ignore, was_cancel_pending, alt_chord, introducer_untrusted);
    }

    pub fn flushWithOrphans(
        self: *Decoder,
        now_ms: i64,
        timeout_ms: i64,
        paste_active: bool,
        enter_orphan_control_string: bool,
        enter_orphan_csi: bool,
        cpr_fence_active: bool,
        paste_marker_no_idle_timeout: bool,
    ) input_action.TerminalInputIngress {
        var ingress = input_action.TerminalInputIngress{};
        if (!self.flushDueWithPolicy(now_ms, timeout_ms, paste_marker_no_idle_timeout)) return ingress;

        if (paste_active) {
            self.reset();
            return ingress;
        }

        if (self.stage == 0) {
            // The window ended with part of the marker's rest held: give it back and reopen stale.
            const lm = &self.late_marker;
            lm.give_back = lm.held_from;
            lm.give_back_end = lm.next.?;
            lm.then = null;
            lm.then_untrusted = false;
            lm.next = null;
            lm.reopen_at = lm.give_back_end;
            self.giveBackHeld(&ingress, now_ms);
            return ingress;
        }

        if (escape_parser.isControlSequenceDiscardStage(self.stage)) {
            debug_trace.logf("input", "discard pending control sequence reason=quiet_expiry", .{});
            const is_private_csi = !self.csi_overflow and self.csi_len >= 3 and
                std.mem.startsWith(u8, self.csi_buf[0..self.csi_len], "\x1b[?");
            const from_cursor_probe = self.csi_from_private_cursor_probe;
            self.reset();
            if (enter_orphan_csi) {
                self.orphan_csi = .{ .active = true, .paste_next = null };
                debug_trace.logf("input", "orphan csi entered introducer=false", .{});
            } else if (is_private_csi) {
                // Retain abandoned private-CSI provenance across composer-side
                // expiry so a later decision surface adopts fail-closed orphan
                // CSI before delayed status digits can select an option (RULES S1).
                if (from_cursor_probe) {
                    self.orphan_csi.ended_without_final_from_cursor_probe = true;
                } else {
                    self.orphan_csi.ended_without_final = true;
                }
            }
            ingress.discarded = .all;
            return ingress;
        }

        if (escape_parser.isControlStringStage(self.stage)) {
            if (enter_orphan_control_string) {
                self.enterOrphanControlString(now_ms, &ingress);
            } else {
                self.flushControlString(&ingress);
            }
            return ingress;
        }

        if (escape_parser.isMouseReportDiscardStage(self.stage)) {
            debug_trace.logf("input", "discard pending mouse report reason=quiet_expiry", .{});
            self.reset();
            ingress.discarded = .all;
            return ingress;
        }

        // An Esc as the row byte, with nothing after it: the report is whole.
        if (self.x10_escape == .row) {
            self.finishX10ReportWithEscapeRow(&ingress);
            return ingress;
        }
        self.x10_escape = .none;

        if (escape_parser.beginMouseReportDiscard(
            &self.stage,
            &self.param,
            &self.param2,
            &self.mouse,
        )) {
            self.cancel_pending = false;
            if (self.stage == 0) {
                debug_trace.logf("input", "discard pending mouse report reason=bound", .{});
                self.started_ms = 0;
                ingress.discarded = .all;
            } else {
                self.started_ms = now_ms;
            }
            return ingress;
        }

        if (!escape_parser.isBareEscapeStage(self.stage)) {
            debug_trace.logf("input", "discard pending control sequence reason=quiet_expiry", .{});
            const late_at = escape_parser.pasteStartMarkerNextIndex(self.stage, self.param, self.param2);
            const introducer = late_at != null and late_at.? == 1;
            const incomplete_csi = escape_parser.isIncompleteCsiStage(self.stage);
            const is_private_csi = !self.csi_overflow and self.csi_len >= 3 and
                std.mem.startsWith(u8, self.csi_buf[0..self.csi_len], "\x1b[?");
            const from_cursor_probe = self.csi_from_private_cursor_probe;
            const no_idle = self.paste_marker_no_idle_timeout or paste_marker_no_idle_timeout;
            self.reset();
            if (enter_orphan_csi and incomplete_csi) {
                self.orphan_csi = .{
                    .active = true,
                    .paste_next = if (introducer) 1 else null,
                };
                debug_trace.logf("input", "orphan csi entered introducer={}", .{introducer});
            } else if (incomplete_csi and is_private_csi) {
                // Retain abandoned private-CSI provenance across composer-side
                // expiry so a later decision surface adopts fail-closed orphan
                // CSI before delayed status digits can select an option (RULES S1).
                if (from_cursor_probe) {
                    self.orphan_csi.ended_without_final_from_cursor_probe = true;
                } else {
                    self.orphan_csi.ended_without_final = true;
                }
            } else if (late_at) |at| {
                self.late_marker = LateMarker.open(at, now_ms, no_idle);
            }
            ingress.discarded = .all;
            return ingress;
        }

        self.expireBareEscape(
            now_ms,
            enter_orphan_csi,
            cpr_fence_active,
            paste_marker_no_idle_timeout,
            null,
            false,
            null,
            &ingress,
        );
        return ingress;
    }

    fn expireBareEscape(
        self: *Decoder,
        now_ms: i64,
        enter_orphan_csi: bool,
        cpr_fence_active: bool,
        paste_marker_no_idle_timeout: bool,
        replay_after: ?u8,
        replay_after_untrusted: bool,
        replay_after_arrival_ms: ?i64,
        ingress: *input_action.TerminalInputIngress,
    ) void {
        const was_cancel_pending = self.cancel_pending;
        const was_double = escape_parser.isDoubleBareEscapeStage(self.stage);
        const was_aborted_csi = self.aborted_csi_pending;
        // Keep a trusted user bare `Esc` after an aborted partial CSI (such as
        // `ESC [ 2` + `Esc` on an approval card) trusted so it cancels/denies
        // the surface cleanly; only an untrusted `Esc` enters `orphan_csi`
        // (`RULES.md` S1).
        const first_untrusted = self.pending_untrusted or cpr_fence_active;
        const second_untrusted = self.second_escape_untrusted or cpr_fence_active;
        const no_idle = self.paste_marker_no_idle_timeout or paste_marker_no_idle_timeout;
        if (self.orphan_control_string.active and self.orphan_control_string.saw_escape) {
            debug_trace.logf(
                "input",
                "orphan control string ended bytes={d} reason=escape_timeout",
                .{self.orphan_control_string.dropped_bytes},
            );
        }
        self.reset();
        if (was_aborted_csi and enter_orphan_csi and first_untrusted) {
            self.orphan_csi = .{ .active = true, .paste_next = null };
            debug_trace.logf("input", "orphan csi entered aborted_csi=true", .{});
        }
        self.late_marker = LateMarker.open(0, now_ms, no_idle);
        self.late_marker.origin_untrusted = first_untrusted and no_idle;
        appendAction(ingress, .escape, was_cancel_pending, null, first_untrusted);
        if (was_double) {
            self.pending_double_escape = true;
            self.pending_double_escape_untrusted = second_untrusted;
            self.pending_double_escape_then = replay_after;
            self.pending_double_escape_then_untrusted = replay_after_untrusted;
            ingress.replay_byte_after_routing = 0x1b;
            ingress.replay_byte_untrusted = second_untrusted;
        } else if (replay_after) |next_byte| {
            ingress.replay_byte_after_routing = next_byte;
            ingress.replay_byte_untrusted = replay_after_untrusted;
            ingress.replay_byte_arrival_ms = replay_after_arrival_ms;
        }
    }

    /// Decides the Esc a legacy mouse report took as its column or row byte.
    /// Followed by `[`, it starts a new sequence, such as a paste's start
    /// marker, and the report ends. Otherwise it was the report's byte, for
    /// a column or row of 251: an Esc column takes `byte` as the row, and an
    /// Esc row ends the report and `byte` decodes as the next key. Returns
    /// whether it decoded `byte`; otherwise `byte` decodes as usual.
    fn feedAfterX10Escape(
        self: *Decoder,
        byte: u8,
        context: input_action.TerminalDecodeContext,
        untrusted: bool,
        ingress: *input_action.TerminalInputIngress,
    ) bool {
        const which = self.x10_escape;
        const esc_untrusted = self.x10_escape_untrusted;
        self.x10_escape = .none;
        self.x10_escape_untrusted = false;
        if (byte == '[') {
            debug_trace.logf("input", "discard pending mouse report reason=escape", .{});
            self.beginEscape(context.now_ms, context.cancel_pending, esc_untrusted);
            ingress.discarded = .before_byte;
            return false;
        }
        switch (which) {
            .none => unreachable,
            .column => {
                self.pending_untrusted = self.pending_untrusted or esc_untrusted;
                return false;
            },
            .row => {
                self.pending_untrusted = self.pending_untrusted or esc_untrusted;
                self.finishX10ReportWithEscapeRow(ingress);
                ingress.replay_byte_after_routing = byte;
                ingress.replay_byte_untrusted = untrusted;
                return true;
            },
        }
    }

    fn finishX10ReportWithEscapeRow(self: *Decoder, ingress: *input_action.TerminalInputIngress) void {
        const seq_untrusted = self.pending_untrusted or self.x10_escape_untrusted;
        self.x10_escape = .none;
        self.x10_escape_untrusted = false;
        var no_chord: ?shortcut_rules.Chord = null;
        const action = escape_parser.consumeKeyReport(&self.stage, &self.param, &self.param2, &self.mouse, 0x1b, &no_chord) orelse .ignore;
        self.finishEscape();
        appendAction(ingress, action, false, null, seq_untrusted);
    }

    /// Feeds `byte` to an open `LateMarker` window. Returns whether the
    /// window took it: held, the marker's end, or the first of the held bytes
    /// going back. Otherwise the window closed and `byte` decodes as usual.
    fn feedLateMarker(
        self: *Decoder,
        byte: u8,
        now_ms: i64,
        untrusted: bool,
        no_idle_timeout: bool,
        ingress: *input_action.TerminalInputIngress,
    ) bool {
        const lm = &self.late_marker;
        const next = lm.next.?;
        const keep_open = lm.no_idle_timeout or no_idle_timeout;
        if (keep_open) lm.no_idle_timeout = true;
        if (byte == LateMarker.rest[next]) {
            if (next + 1 == LateMarker.rest.len) {
                var any_untrusted = untrusted;
                for (lm.held_from..next) |idx| {
                    if (lm.held_untrusted[idx]) any_untrusted = true;
                }
                debug_trace.logf("input", "paste start marker finished after its start ended", .{});
                self.late_marker = .{};
                appendAction(ingress, .paste_start, false, null, any_untrusted);
                return true;
            }
            if (!lm.holds()) {
                const hold_ms: i64 = if (now_ms < lm.until_ms)
                    paste_framing.paste_stall_ms
                else
                    late_marker_short_hold_ms;
                lm.until_ms = now_ms + hold_ms;
            }
            lm.held_untrusted[next] = untrusted;
            lm.next = next + 1;
            return true;
        }
        if (!lm.holds()) {
            // An unheld `LateMarker(1..4)` (from `ESC[`, `ESC[2`, `ESC[20`,
            // `ESC[200`) survives an interleaved ignored terminal CSI reply
            // (such as a late CPR `\x1b[3;1R` arriving after the probe's late
            // window closed) instead of dropping bracketed-paste framing before
            // the delayed `00~` / `0~` / `~` suffix arrives (`RULES.md` D9, RULES S1).
            if (byte == 0x1b and lm.held_from >= 1) return false;
            self.late_marker = .{};
            return false;
        }
        if (keep_open and (byte == 0x1b or byte == 0x03)) {
            debug_trace.logf(
                "input",
                "late paste marker held bytes dropped bytes={d} reason={s}",
                .{ next - lm.held_from, if (byte == 0x1b) "escape" else "ctrl_c" },
            );
            self.late_marker = .{};
            ingress.discarded = .before_byte;
            return false;
        }
        if (lm.origin_untrusted and keep_open and lm.held_from == 0 and byte >= 0x20 and byte <= 0x7E) {
            // An untrusted `ESC` flushed on a focused decision/auth surface,
            // followed by `'['` (and optional `'2'`/`'0'`) and now a non-paste
            // CSI byte (e.g. `[21;1R`): absorb the rest of the orphaned CSI
            // without releasing held digits or trailing `;1R` as trusted keys
            // (`RULES.md` S1). Once the surface has closed (`!keep_open`),
            // `LateMarker` gives back non-paste bytes to `ComposerCprDrain` so
            // exact `[row;colR` tails within 400 ms are absorbed while normal
            // user typing like `[foo` stays intact (`RULES.md` D9).
            self.late_marker = .{};
            self.orphan_csi = .{ .active = true, .paste_next = null };
            debug_trace.logf("input", "orphan csi entered late_marker_origin_untrusted=true", .{});
            if (self.consumeOrphanCsiByte(byte, ingress)) return true;
            ingress.discarded = .before_byte;
            return false;
        }
        lm.give_back = lm.held_from;
        lm.give_back_end = next;
        lm.then = byte;
        lm.then_untrusted = untrusted;
        lm.next = null;
        self.giveBackHeld(ingress, now_ms);
        return true;
    }

    /// Gives back the next held byte as the key it was. The routing replays
    /// the byte after it, the next held byte or the one that broke the match,
    /// carrying each byte's own untrusted provenance bit (`RULES.md` S1).
    fn giveBackHeld(self: *Decoder, ingress: *input_action.TerminalInputIngress, now_ms: i64) void {
        const lm = &self.late_marker;
        const at = lm.give_back.?;
        appendRaw(ingress, LateMarker.rest[at], null, lm.held_untrusted[at]);
        if (at + 1 < lm.give_back_end) {
            lm.give_back = at + 1;
            ingress.replay_byte_after_routing = LateMarker.rest[at + 1];
            ingress.replay_byte_untrusted = lm.held_untrusted[at + 1];
        } else {
            ingress.replay_byte_after_routing = lm.then;
            ingress.replay_byte_untrusted = lm.then_untrusted;
            const reopen_at = lm.reopen_at;
            self.late_marker = if (reopen_at) |next_at| .{
                .next = next_at,
                .held_from = next_at,
                .until_ms = now_ms,
            } else .{};
        }
    }

    fn beginAltStringGiveBack(
        self: *Decoder,
        ingress: *input_action.TerminalInputIngress,
        trigger_byte: ?u8,
        trigger_untrusted: bool,
    ) void {
        const replay = self.alt_string_replay;
        const was_cancel_pending = self.cancel_pending;
        const alt_chord = if (replay.introducer_untrusted) null else replay.alt_chord;
        self.reset();
        appendAction(
            ingress,
            .ignore,
            was_cancel_pending,
            alt_chord,
            replay.introducer_untrusted,
        );
        if (replay.len == 0) {
            ingress.replay_byte_after_routing = trigger_byte;
            ingress.replay_byte_untrusted = trigger_untrusted;
            return;
        }
        self.alt_string_replay = .{
            .alt_chord = alt_chord,
            .buf = replay.buf,
            .buf_untrusted = replay.buf_untrusted,
            .introducer_untrusted = replay.introducer_untrusted,
            .len = replay.len,
            .give_back = 0,
            .then = trigger_byte,
            .then_untrusted = trigger_untrusted,
        };
        ingress.replay_byte_after_routing = self.alt_string_replay.buf[0];
        ingress.replay_byte_untrusted = true;
    }

    fn giveBackAltString(self: *Decoder, ingress: *input_action.TerminalInputIngress, now_ms: i64) void {
        const replay = &self.alt_string_replay;
        const at = replay.give_back.?;
        const byte = replay.buf[at];
        const byte_untrusted = true;
        if (byte == 0x1b) {
            self.beginEscape(now_ms, false, byte_untrusted);
        } else if (escape_parser.controlByteFeatureAction(byte)) |resolved| {
            appendAction(ingress, resolved, false, null, byte_untrusted);
        } else {
            appendRaw(ingress, byte, null, byte_untrusted);
        }
        if (at + 1 < replay.len) {
            replay.give_back = at + 1;
            ingress.replay_byte_after_routing = replay.buf[at + 1];
            ingress.replay_byte_untrusted = true;
        } else {
            ingress.replay_byte_after_routing = replay.then;
            ingress.replay_byte_untrusted = replay.then_untrusted;
            self.alt_string_replay = .{};
        }
    }

    fn beginEscape(self: *Decoder, now_ms: i64, cancel_pending: bool, untrusted: bool) void {
        self.stage = 1;
        self.param = 0;
        self.param2 = 0;
        self.csi_buf[0] = 0x1b;
        self.csi_len = 1;
        self.csi_overflow = false;
        self.csi_from_private_cursor_probe = self.receiving_private_cursor_probe_deferred;
        self.mouse.reset();
        self.started_ms = now_ms;
        self.escape_arrival_ms = now_ms;
        self.cancel_pending = cancel_pending;
        self.pending_untrusted = untrusted;
        self.second_escape_untrusted = false;
        self.control_string_escape_untrusted = false;
    }

    fn finishEscape(self: *Decoder) void {
        self.started_ms = 0;
        self.escape_arrival_ms = 0;
        self.cancel_pending = false;
        self.pending_untrusted = false;
        self.pending_from_reply_hold = false;
        self.second_escape_untrusted = false;
        self.control_string_escape_untrusted = false;
        self.paste_marker_no_idle_timeout = false;
        self.aborted_csi_pending = false;
        self.csi_held_across_gap = false;
        self.csi_from_private_cursor_probe = false;
        self.csi_prev_byte = 0;
    }

    fn takeCancelPending(self: *Decoder) bool {
        const pending = self.cancel_pending;
        self.cancel_pending = false;
        self.paste_marker_no_idle_timeout = false;
        return pending;
    }
};

fn isRecognizedPrivateCsiReply(bytes: []const u8, canonical_da1: []const u8) bool {
    if (bytes.len < 4 or !std.mem.startsWith(u8, bytes, "\x1b[?")) return false;
    if (std.mem.eql(u8, bytes, "\x1b[?997;1n") or
        std.mem.eql(u8, bytes, "\x1b[?997;2n") or
        std.mem.eql(u8, bytes, "\x1b[?996n"))
    {
        return true;
    }
    // DECRPM (`\x1b[?<digits>;<0-4>$y`)
    if (bytes.len >= 8 and std.mem.endsWith(u8, bytes, "$y")) {
        const semi = std.mem.findScalarPos(u8, bytes, 3, ';') orelse return false;
        if (semi == 3 or semi + 4 != bytes.len) return false;
        for (bytes[3..semi]) |b| if (b < '0' or b > '9') return false;
        return bytes[semi + 1] >= '0' and bytes[semi + 1] <= '4';
    }
    // DA1 (`\x1b[?<digits/semicolons>c`): only trusted in a single read when
    // byte-identical to the session's canonical DA1 learned outside decision surfaces.
    if (bytes[bytes.len - 1] == 'c' and bytes.len >= 5) {
        return canonical_da1.len > 0 and std.mem.eql(u8, bytes, canonical_da1);
    }
    // Kitty keyboard query reply (`\x1b[?<0-31>u`)
    if (bytes[bytes.len - 1] == 'u' and bytes.len >= 5 and bytes.len <= 6) {
        const num = std.fmt.parseUnsigned(u8, bytes[3 .. bytes.len - 1], 10) catch return false;
        return num <= 31;
    }
    return false;
}

fn isRecognizedTerminalCsiReplyFinal(byte: u8, prev_byte: u8) bool {
    return switch (byte) {
        'R', 'c', 'u', 't', 'm', 'M', 'I', 'O' => true,
        'y' => prev_byte == '$',
        else => false,
    };
}

fn appendRaw(
    ingress: *input_action.TerminalInputIngress,
    byte: u8,
    chord: ?shortcut_rules.Chord,
    from_replay: bool,
) void {
    ingress.setEvent(.{ .raw = .{
        .byte = byte,
        .composer_shortcut = shortcuts.fromControlByte(byte),
        .from_control_string_replay = from_replay,
    } });
    ingress.chord = if (from_replay) null else chord;
}

fn appendAction(
    ingress: *input_action.TerminalInputIngress,
    action: input_action.Action,
    cancel_pending: bool,
    chord: ?shortcut_rules.Chord,
    from_replay: bool,
) void {
    ingress.setEvent(.{ .action = .{
        .action = action,
        .composer_shortcut = shortcuts.fromEscapeAction(action),
        .cancel_pending = cancel_pending,
        .from_control_string_replay = from_replay,
    } });
    ingress.chord = if (from_replay) null else chord;
}

fn hasOscNumericPrefix(bytes: []const u8) bool {
    var digits: usize = 0;
    while (digits < bytes.len and bytes[digits] >= '0' and bytes[digits] <= '9') : (digits += 1) {}
    return digits > 0 and digits < bytes.len and bytes[digits] == ';';
}

fn shouldReplayControlAfterBareEscape(byte: u8) bool {
    if (shortcuts.fromControlByte(byte) != null) return true;
    return switch (byte) {
        3, 7, 12, 15, 16, 20, 22, 24 => true,
        else => false,
    };
}

fn feedSequence(
    decoder: *Decoder,
    bytes: []const u8,
    context: input_action.TerminalDecodeContext,
) input_action.TerminalInputIngress {
    var ingress = input_action.TerminalInputIngress{};
    for (bytes) |byte| ingress = decoder.feed(byte, context);
    return ingress;
}

fn expectChord(text: []const u8, actual: ?shortcut_rules.Chord) !void {
    const expected = shortcut_rules.Chord.parse(text) orelse return error.TestBadChordText;
    try std.testing.expect(actual != null);
    try std.testing.expect(actual.?.eql(expected));
}

test "plain byte carries composer fallback without consuming product routing" {
    var decoder = Decoder{};
    const ingress = decoder.feed(11, .{
        .now_ms = 1,
        .paste_active = false,
        .cancel_pending = false,
    });

    try std.testing.expectEqual(@as(u8, 11), ingress.event.?.raw.byte);
    try std.testing.expectEqual(
        input_action.ShortcutAction.delete_to_line_end,
        ingress.event.?.raw.composer_shortcut.?,
    );
}

test "bare Escape control replay preserves event order" {
    var decoder = Decoder{};
    _ = decoder.feed(0x1b, .{
        .now_ms = 1,
        .paste_active = false,
        .cancel_pending = true,
    });
    const ingress = decoder.feed(3, .{
        .now_ms = 2,
        .paste_active = false,
        .cancel_pending = true,
    });

    try std.testing.expectEqual(input_action.Action.escape, ingress.event.?.action.action);
    try std.testing.expect(ingress.event.?.action.cancel_pending);
    try std.testing.expectEqual(@as(?u8, 3), ingress.replay_byte_after_routing);
}

test "escape timeout emits one semantic action" {
    var decoder = Decoder{};
    _ = decoder.feed(0x1b, .{
        .now_ms = 1,
        .paste_active = false,
        .cancel_pending = true,
    });
    const ingress = decoder.flushWithOrphans(31, 30, false, false, false, false, false);

    try std.testing.expectEqual(input_action.Action.escape, ingress.event.?.action.action);
    try std.testing.expect(ingress.event.?.action.cancel_pending);
    try std.testing.expect(!decoder.hasPending());
}

test "an Esc whose cancel is forgotten stays pending and times out as an Esc with nothing to cancel" {
    var decoder = Decoder{};
    _ = decoder.feed(0x1b, .{
        .now_ms = 1,
        .paste_active = false,
        .cancel_pending = true,
    });
    decoder.forgetPendingCancel();
    try std.testing.expect(decoder.hasPending());
    const ingress = decoder.flushWithOrphans(31, 30, false, false, false, false, false);

    try std.testing.expectEqual(input_action.Action.escape, ingress.event.?.action.action);
    try std.testing.expect(!ingress.event.?.action.cancel_pending);
}

test "active paste bypasses decoding and preserves pending text ownership" {
    var decoder = Decoder{};
    const ingress = decoder.feed(0x1b, .{
        .now_ms = 1,
        .paste_active = true,
        .cancel_pending = true,
    });

    try std.testing.expectEqual(@as(u8, 0x1b), ingress.event.?.paste_byte);
    try std.testing.expect(!ingress.interrupts_pending_text);
    try std.testing.expect(!decoder.hasPending());
    try std.testing.expect(ingress.chord == null);
}

test "unknown escape resolves to ignore instead of Escape" {
    var decoder = Decoder{};
    _ = decoder.feed(0x1b, .{
        .now_ms = 1,
        .paste_active = false,
        .cancel_pending = true,
    });
    const ingress = decoder.feed('x', .{
        .now_ms = 2,
        .paste_active = false,
        .cancel_pending = false,
    });

    try std.testing.expectEqual(input_action.Action.ignore, ingress.event.?.action.action);
    try std.testing.expect(ingress.event.?.action.cancel_pending);
    try std.testing.expect(!decoder.hasPending());
}

test "unknown complete CSI stays pending until its final byte and resolves to ignore" {
    var decoder = Decoder{};
    const context: input_action.TerminalDecodeContext = .{
        .now_ms = 1,
        .paste_active = false,
        .cancel_pending = true,
    };

    _ = decoder.feed(0x1b, context);
    for ("[>0") |byte| {
        const ingress = decoder.feed(byte, context);
        try std.testing.expect(ingress.event == null);
        try std.testing.expect(decoder.hasPending());
    }
    const ingress = decoder.feed('q', context);
    try std.testing.expectEqual(input_action.Action.ignore, ingress.event.?.action.action);
    try std.testing.expect(ingress.event.?.action.cancel_pending);
    try std.testing.expect(!decoder.hasPending());
}

test "incomplete CSI expires without producing Escape" {
    var decoder = Decoder{};
    const context: input_action.TerminalDecodeContext = .{
        .now_ms = 1,
        .paste_active = false,
        .cancel_pending = true,
    };

    _ = decoder.feed(0x1b, context);
    _ = decoder.feed('[', context);
    const ingress = decoder.flushWithOrphans(31, 30, false, false, false, false, false);
    try std.testing.expect(ingress.event == null);
    try std.testing.expect(!decoder.hasPending());
}

test "the decoder says which bytes it dropped with no event, so a caller can count them" {
    var decoder = Decoder{};
    const context: input_action.TerminalDecodeContext = .{
        .now_ms = 1,
        .paste_active = false,
        .cancel_pending = false,
    };

    // A second Esc drops the first and starts a new sequence.
    try std.testing.expectEqual(input_action.TerminalInputIngress.Discarded.none, decoder.feed(0x1b, context).discarded);
    const restarted = decoder.feed(0x1b, context);
    try std.testing.expect(restarted.event == null);
    try std.testing.expectEqual(input_action.TerminalInputIngress.Discarded.before_byte, restarted.discarded);
    try std.testing.expect(decoder.hasPending());

    // A sequence its timeout cut short is dropped whole.
    for ("[12") |byte| try std.testing.expectEqual(input_action.TerminalInputIngress.Discarded.none, decoder.feed(byte, context).discarded);
    const expired = decoder.flushWithOrphans(31, 30, false, false, false, false, false);
    try std.testing.expect(expired.event == null);
    try std.testing.expectEqual(input_action.TerminalInputIngress.Discarded.all, expired.discarded);

    // An Esc the timeout ends is a key, not a drop.
    _ = decoder.feed(0x1b, context);
    const escape = decoder.flushWithOrphans(31, 30, false, false, false, false, false);
    try std.testing.expectEqual(input_action.Action.escape, escape.event.?.action.action);
    try std.testing.expectEqual(input_action.TerminalInputIngress.Discarded.none, escape.discarded);
}

test "the decoder says when its unfinished sequence is the start of a paste's start marker, and only then" {
    const context: input_action.TerminalDecodeContext = .{
        .now_ms = 1,
        .paste_active = false,
        .cancel_pending = false,
    };
    var decoder = Decoder{};
    try std.testing.expect(!decoder.pendingMayStartPaste());
    // An Esc right before the marker makes it meta-prefixed, and the decoder
    // still decodes it as the start marker, so its start is one too.
    for ([_][]const u8{ "\x1b[200", "\x1b\x1b[200" }) |prefix| {
        errdefer std.log.err("prefix={f}", .{std.ascii.hexEscape(prefix, .lower)});
        decoder.reset();
        for (prefix) |byte| {
            _ = decoder.feed(byte, context);
            try std.testing.expect(decoder.pendingMayStartPaste());
        }
        try std.testing.expectEqual(input_action.Action.paste_start, decoder.feed('~', context).event.?.action.action);
        try std.testing.expect(!decoder.pendingMayStartPaste());
    }

    // Other sequences, finished or not, start no start marker.
    for ([_][]const u8{ "\x1b[201", "\x1b[3", "\x1b[02", "\x1b[2000", "\x1b[20;", "\x1bO", "\x1b[<", "\x1b\x1b[201", "\x1b\x1bO" }) |bytes| {
        errdefer std.log.err("bytes={f}", .{std.ascii.hexEscape(bytes, .lower)});
        decoder.reset();
        for (bytes) |byte| _ = decoder.feed(byte, context);
        try std.testing.expect(decoder.hasPending());
        try std.testing.expect(!decoder.pendingMayStartPaste());
    }
}

test "legacy Alt+m is the Alt chord with its unchanged ignored event, and a doubled Escape replays m with no chord" {
    var decoder = Decoder{};
    const context: input_action.TerminalDecodeContext = .{
        .now_ms = 1,
        .paste_active = false,
        .cancel_pending = false,
    };

    _ = decoder.feed(0x1b, context);
    const ingress = decoder.feed('m', context);
    try std.testing.expectEqual(input_action.Action.ignore, ingress.event.?.action.action);
    try std.testing.expectEqual(@as(?input_action.ShortcutAction, null), ingress.event.?.action.composer_shortcut);
    try expectChord("alt+m", ingress.chord);
    try std.testing.expect(!decoder.hasPending());

    // A non-introducer after double bare Escape emits both Escapes and replays the byte raw with no chord.
    _ = decoder.feed(0x1b, context);
    _ = decoder.feed(0x1b, context);
    const doubled = decoder.feed('m', context);
    try std.testing.expectEqual(input_action.Action.escape, doubled.event.?.action.action);
    try std.testing.expectEqual(@as(?u8, 0x1b), doubled.replay_byte_after_routing);
    try std.testing.expect(doubled.chord == null);

    const second_esc = decoder.feedReplay(0x1b, context);
    try std.testing.expectEqual(input_action.Action.escape, second_esc.event.?.action.action);
    try std.testing.expectEqual(@as(?u8, 'm'), second_esc.replay_byte_after_routing);
    try std.testing.expect(second_esc.chord == null);

    const replayed_m = decoder.feedReplay('m', context);
    try std.testing.expectEqual(@as(u8, 'm'), replayed_m.event.?.raw.byte);
    try std.testing.expect(replayed_m.replay_byte_after_routing == null);
    try std.testing.expect(replayed_m.chord == null);
    try std.testing.expect(!decoder.hasPending());
}

test "raw Ctrl+F names Ctrl+F and its event stays the cursor motion" {
    var decoder = Decoder{};
    const context: input_action.TerminalDecodeContext = .{
        .now_ms = 1,
        .paste_active = false,
        .cancel_pending = false,
    };
    const ingress = decoder.feed(6, context);
    try std.testing.expectEqual(@as(u8, 6), ingress.event.?.raw.byte);
    try std.testing.expectEqual(input_action.ShortcutAction{ .move = .{ .kind = .character_right } }, ingress.event.?.raw.composer_shortcut.?);
    try expectChord("ctrl+f", ingress.chord);

    const replayed = decoder.feedReplay(6, context);
    try std.testing.expectEqual(@as(u8, 6), replayed.event.?.raw.byte);
    try std.testing.expect(replayed.chord == null);
}

test "exact CSI u and modifyOtherKeys Ctrl+F name Ctrl+F and keep remapped_byte 6" {
    var decoder = Decoder{};
    const context: input_action.TerminalDecodeContext = .{
        .now_ms = 1,
        .paste_active = false,
        .cancel_pending = false,
    };
    const csi_u = feedSequence(&decoder, "\x1b[102;5u", context);
    try std.testing.expectEqual(input_action.Action{ .remapped_byte = 6 }, csi_u.event.?.action.action);
    try expectChord("ctrl+f", csi_u.chord);

    const modify_other = feedSequence(&decoder, "\x1b[27;5;102~", context);
    try std.testing.expectEqual(input_action.Action{ .remapped_byte = 6 }, modify_other.event.?.action.action);
    try expectChord("ctrl+f", modify_other.chord);
}

test "near misses of Ctrl+F keep their event and name their own chord" {
    var decoder = Decoder{};
    const context: input_action.TerminalDecodeContext = .{
        .now_ms = 1,
        .paste_active = false,
        .cancel_pending = false,
    };
    const super_ctrl = feedSequence(&decoder, "\x1b[102;13u", context);
    try std.testing.expectEqual(input_action.Action{ .remapped_byte = 6 }, super_ctrl.event.?.action.action);
    try expectChord("ctrl+super+f", super_ctrl.chord);

    const shifted = feedSequence(&decoder, "\x1b[102;6u", context);
    try expectChord("ctrl+shift+f", shifted.chord);

    const meta = feedSequence(&decoder, "\x1b\x1b[102;5u", context);
    try std.testing.expect(meta.chord == null);

    const release = feedSequence(&decoder, "\x1b[102;5:3u", context);
    try std.testing.expectEqual(input_action.Action.ignore, release.event.?.action.action);
    try std.testing.expect(release.chord == null);
}

test "Ctrl+digit and key reports with arrows, Shift, and function keys name their chords" {
    var decoder = Decoder{};
    const context: input_action.TerminalDecodeContext = .{
        .now_ms = 1,
        .paste_active = false,
        .cancel_pending = false,
    };
    const ctrl_one = feedSequence(&decoder, "\x1b[49;5u", context);
    try std.testing.expectEqual(input_action.Action.ignore, ctrl_one.event.?.action.action);
    try expectChord("ctrl+1", ctrl_one.chord);

    const shift_left = feedSequence(&decoder, "\x1b[1;2D", context);
    try expectChord("shift+left", shift_left.chord);

    const ctrl_right = feedSequence(&decoder, "\x1b[1;5C", context);
    try expectChord("ctrl+right", ctrl_right.chord);

    const ctrl_delete = feedSequence(&decoder, "\x1b[3;5~", context);
    try expectChord("ctrl+delete", ctrl_delete.chord);

    const ss3_f1 = feedSequence(&decoder, "\x1bOP", context);
    try expectChord("f1", ss3_f1.chord);
    try std.testing.expectEqual(input_action.Action.ignore, ss3_f1.event.?.action.action);

    const csi_f5 = feedSequence(&decoder, "\x1b[15~", context);
    try expectChord("f5", csi_f5.chord);
}

test "plain typing and Enter name no chord" {
    var decoder = Decoder{};
    const context: input_action.TerminalDecodeContext = .{
        .now_ms = 1,
        .paste_active = false,
        .cancel_pending = false,
    };
    try std.testing.expect(decoder.feed('f', context).chord == null);
    try std.testing.expect(decoder.feed(13, context).chord == null);
    try std.testing.expect(decoder.feed(9, context).chord == null);
}

fn collectDecodedRawText(
    decoder: *Decoder,
    chunks: []const struct { bytes: []const u8, delay_ms: i64 },
    raw_out: []u8,
    shortcut_fired: *bool,
) []const u8 {
    var len: usize = 0;
    var now_ms: i64 = 1;
    const drain = struct {
        fn run(dec: *Decoder, first: input_action.TerminalInputIngress, t_ms: i64, out: []u8, out_len: *usize, fired: *bool) void {
            var ingress = first;
            while (true) {
                if (ingress.event) |ev| switch (ev) {
                    .raw => |raw| {
                        out[out_len.*] = raw.byte;
                        out_len.* += 1;
                    },
                    .action => |act| {
                        if (act.action != .ignore) fired.* = true;
                    },
                    .paste_byte => {},
                };
                const replay = ingress.replay_byte_after_routing orelse return;
                ingress = dec.feedReplay(replay, .{
                    .now_ms = t_ms,
                    .paste_active = false,
                    .cancel_pending = false,
                });
            }
        }
    }.run;
    for (chunks) |chunk| {
        if (chunk.delay_ms > 0) {
            // Advance in small ticks so intermediate timeouts fire just like the event loop.
            var remaining = chunk.delay_ms;
            while (remaining > 0) {
                const step = @min(remaining, 15);
                now_ms += step;
                remaining -= step;
                drain(decoder, decoder.flushWithOrphans(now_ms, 30, false, false, false, false, false), now_ms, raw_out, &len, shortcut_fired);
            }
        }
        for (chunk.bytes) |byte| {
            const ingress = decoder.feed(byte, .{
                .now_ms = now_ms,
                .paste_active = false,
                .cancel_pending = false,
            });
            drain(decoder, ingress, now_ms, raw_out, &len, shortcut_fired);
        }
    }
    return raw_out[0..len];
}

test "complete terminal replies never insert text or fire shortcuts" {
    const Case = struct {
        name: []const u8,
        seq: []const u8,
    };
    const cases = [_]Case{
        .{ .name = "osc-bel", .seq = "\x1b]777;notify;title\x07" },
        .{ .name = "osc-11-st", .seq = "\x1b]11;rgb:bbbb/cccc/dddd\x1b\\" },
        .{ .name = "osc-10-bel", .seq = "\x1b]10;rgb:ffff/ffff/ffff\x07" },
        .{ .name = "osc-52-st", .seq = "\x1b]52;c;dGV4dA==\x1b\\" },
        .{ .name = "osc-52-bel", .seq = "\x1b]52;c;dGV4dA==\x07" },
        .{ .name = "osc-5522-st", .seq = "\x1b]5522;type=read:status=OK\x1b\\" },
        .{ .name = "apc-kitty-graphics", .seq = "\x1b_Gi=31;OK\x1b\\" },
        .{ .name = "dcs-xtversion", .seq = "\x1bP>|tmux 3.6\x1b\\" },
        .{ .name = "pm-string", .seq = "\x1b^private\x1b\\" },
        .{ .name = "sos-string", .seq = "\x1bXstring\x1b\\" },
        .{ .name = "da1", .seq = "\x1b[?62;22;52c" },
        .{ .name = "da2", .seq = "\x1b[>0;276;0c" },
        .{ .name = "da3", .seq = "\x1b[=0c" },
        .{ .name = "dsr", .seq = "\x1b[0n" },
        .{ .name = "cpr", .seq = "\x1b[24;80R" },
        .{ .name = "decxcpr", .seq = "\x1b[?24;80;1R" },
        .{ .name = "color-scheme", .seq = "\x1b[?997;1n" },
        .{ .name = "decrpm", .seq = "\x1b[?5522;2$y" },
        .{ .name = "kitty-keyboard-query", .seq = "\x1b[?31u" },
        .{ .name = "kitty-key-release", .seq = "\x1b[27;1:3u" },
        .{ .name = "focus-in", .seq = "\x1b[I" },
        .{ .name = "focus-out", .seq = "\x1b[O" },
        .{ .name = "sgr-mouse-overlong", .seq = "\x1b[<0;999999;999999999M" },
        .{ .name = "sgr-mouse-extra-param", .seq = "\x1b[<0;1;2;3M" },
        .{ .name = "non-modifyotherkeys-tilde", .seq = "\x1b[99;5;117~" },
        .{ .name = "kitty-overflow-modifiers", .seq = "\x1b[27;4097:1u" },
    };

    for (cases) |case| {
        errdefer std.log.err("case={s}", .{case.name});
        var decoder = Decoder{};
        var raw_buf: [256]u8 = undefined;
        var shortcut_fired = false;
        const raw = collectDecodedRawText(&decoder, &.{
            .{ .bytes = case.seq, .delay_ms = 0 },
            .{ .bytes = " END", .delay_ms = 50 },
        }, &raw_buf, &shortcut_fired);
        try std.testing.expectEqualStrings(" END", raw);
        try std.testing.expect(!shortcut_fired);
    }

    // Complete terminal replies split within the escape timeout (10 ms) still parse cleanly without leaking.
    const SplitCase = struct { name: []const u8, head: []const u8, tail: []const u8 };
    const split_cases = [_]SplitCase{
        .{ .name = "osc-11-split", .head = "\x1b]11;rgb:", .tail = "bbbb/cccc/dddd\x1b\\" },
        .{ .name = "osc-52-split", .head = "\x1b]52;c;", .tail = "dGV4dA==\x07" },
        .{ .name = "apc-split", .head = "\x1b_Gi=31;", .tail = "OK\x1b\\" },
        .{ .name = "dcs-split", .head = "\x1bP>|tmux", .tail = " 3.6\x1b\\" },
        .{ .name = "da1-split", .head = "\x1b[?62;22;", .tail = "52c" },
        .{ .name = "cpr-split", .head = "\x1b[24;", .tail = "80R" },
    };
    for (split_cases) |case| {
        errdefer std.log.err("split case={s}", .{case.name});
        var decoder = Decoder{};
        var raw_buf: [256]u8 = undefined;
        var shortcut_fired = false;
        const raw = collectDecodedRawText(&decoder, &.{
            .{ .bytes = case.head, .delay_ms = 0 },
            .{ .bytes = case.tail, .delay_ms = 10 },
            .{ .bytes = " END", .delay_ms = 0 },
        }, &raw_buf, &shortcut_fired);
        try std.testing.expectEqualStrings(" END", raw);
        try std.testing.expect(!shortcut_fired);
    }

    // Real user input preservation (RULES D9): plain text, UTF-8, arrows, Kitty keys,
    // modifyOtherKeys, standalone Alt+], Alt+_, and an arrow key right after an
    // unterminated OSC sequence all still work.
    {
        var decoder = Decoder{};
        var raw_buf: [64]u8 = undefined;
        var shortcut_fired = false;
        const utf8 = "hello 世界!";
        const raw = collectDecodedRawText(&decoder, &.{
            .{ .bytes = utf8, .delay_ms = 0 },
        }, &raw_buf, &shortcut_fired);
        try std.testing.expectEqualStrings(utf8, raw);
        try std.testing.expect(!shortcut_fired);
    }
    {
        var decoder = Decoder{};
        const ctx: input_action.TerminalDecodeContext = .{
            .now_ms = 1,
            .paste_active = false,
            .cancel_pending = false,
        };
        const mod_ctrl_u = feedSequence(&decoder, "\x1b[27;5;117~", ctx);
        try std.testing.expectEqual(input_action.Action{ .remapped_byte = 21 }, mod_ctrl_u.event.?.action.action);
        try expectChord("ctrl+u", mod_ctrl_u.chord);

        // Unterminated OSC immediately followed by Up arrow replays buffered bytes and still decodes Up arrow.
        var raw_buf: [32]u8 = undefined;
        var raw_len: usize = 0;
        var saw_up = false;
        for ("\x1b]52;c;Zm9v\x1b[A") |byte| {
            var ing = decoder.feed(byte, ctx);
            while (true) {
                if (ing.event) |ev| switch (ev) {
                    .raw => |r| {
                        raw_buf[raw_len] = r.byte;
                        raw_len += 1;
                    },
                    .action => |a| if (a.action == .cursor_up) {
                        saw_up = true;
                    },
                    .paste_byte => {},
                };
                const replay = ing.replay_byte_after_routing orelse break;
                ing = decoder.feedReplay(replay, ctx);
            }
        }
        try std.testing.expect(saw_up);

        // Standalone legacy Alt+] and Alt+_ still resolve their chord after the escape timeout.
        _ = decoder.feed(0x1b, ctx);
        _ = decoder.feed(']', ctx);
        const alt_rbracket = decoder.flushWithOrphans(31, 30, false, false, false, false, false);
        try std.testing.expectEqual(input_action.Action.ignore, alt_rbracket.event.?.action.action);
        try expectChord("alt+]", alt_rbracket.chord);

        _ = decoder.feed(0x1b, ctx);
        _ = decoder.feed('_', ctx);
        const alt_underscore = decoder.flushWithOrphans(31, 30, false, false, false, false, false);
        try std.testing.expectEqual(input_action.Action.ignore, alt_underscore.event.?.action.action);
        try expectChord("alt+_", alt_underscore.chord);
    }
}

/// Maximum bytes read by `fuzzInputEscapeParser`.
const input_escape_parser_buffer_bytes = 512;

fn drainDecoderIngress(
    decoder: *Decoder,
    first: input_action.TerminalInputIngress,
    now_ms: i64,
    raw_out: []u8,
    raw_len: *usize,
    action_fired: *bool,
) !void {
    var ingress = first;
    var replays: usize = 0;
    while (true) {
        if (decoder.alt_string_replay.give_back) |at| {
            try std.testing.expect(at < decoder.alt_string_replay.len);
        }
        if (ingress.event) |ev| switch (ev) {
            .raw => |raw| {
                // ESC must never leak as a raw composer byte.
                try std.testing.expect(raw.byte != 0x1b);
                if (raw_len.* < raw_out.len) {
                    raw_out[raw_len.*] = raw.byte;
                    raw_len.* += 1;
                }
            },
            .action => |act| {
                if (act.action != .ignore) action_fired.* = true;
            },
            .paste_byte => {},
        };
        const replay = ingress.replay_byte_after_routing orelse return;
        replays += 1;
        try std.testing.expect(replays <= Decoder.AltStringReplay.capacity + 8);
        ingress = decoder.feedReplay(replay, .{
            .now_ms = now_ms,
            .paste_active = false,
            .cancel_pending = false,
        });
    }
}

fn sanitizeControlStringPayload(src: []const u8, dst: []u8) []const u8 {
    for (src, 0..) |byte, i| {
        dst[i] = switch (byte) {
            0x07, 0x18, 0x1a, 0x1b => 'a',
            else => byte,
        };
    }
    return dst[0..src.len];
}

fn fuzzInputEscapeParser(_: void, smith: *std.testing.Smith) !void {
    var input: [input_escape_parser_buffer_bytes]u8 = undefined;
    const len: usize = smith.slice(&input);
    const bytes = input[0..len];

    // 1. Arbitrary raw stream: never crashes, never loops on replay, never
    // leaks ESC as raw, settles cleanly after quiet expiry, and preserves
    // plain input without ESC verbatim (RULES H8, RULES D9).
    {
        var decoder = Decoder{};
        var raw_out: [input_escape_parser_buffer_bytes + 32]u8 = undefined;
        var raw_len: usize = 0;
        var expected_raw: [input_escape_parser_buffer_bytes]u8 = undefined;
        var expected_raw_len: usize = 0;
        var action_fired = false;
        var now_ms: i64 = 1;
        const has_esc = std.mem.findScalar(u8, bytes, 0x1b) != null;

        for (bytes) |byte| {
            if (!has_esc and escape_parser.controlByteFeatureAction(byte) == null) {
                expected_raw[expected_raw_len] = byte;
                expected_raw_len += 1;
            }
            const ingress = decoder.feed(byte, .{
                .now_ms = now_ms,
                .paste_active = false,
                .cancel_pending = false,
            });
            try drainDecoderIngress(&decoder, ingress, now_ms, &raw_out, &raw_len, &action_fired);
            now_ms += 1;
        }
        // Flush past every timeout so no state stays stuck.
        now_ms += paste_framing.paste_stall_ms + mouse_report_escape_timeout_ms + 100;
        for (0..3) |_| {
            const flushed = decoder.flushWithOrphans(now_ms, 30, false, false, false, false, false);
            try drainDecoderIngress(&decoder, flushed, now_ms, &raw_out, &raw_len, &action_fired);
            now_ms += paste_framing.paste_stall_ms + mouse_report_escape_timeout_ms + 100;
        }
        try std.testing.expect(!decoder.hasPending());
        try std.testing.expectEqual(@as(u8, 0), decoder.stage);
        try std.testing.expectEqual(Decoder.X10Escape.none, decoder.x10_escape);
        if (!has_esc) {
            try std.testing.expectEqualSlices(u8, expected_raw[0..expected_raw_len], raw_out[0..raw_len]);
        }

        // Invariant: printable bytes fed after a gap longer than the timeout are never dropped (RULES D9).
        const probe = "hello/exit 123";
        var probe_out: [probe.len + 8]u8 = undefined;
        var probe_len: usize = 0;
        for (probe) |byte| {
            const ingress = decoder.feed(byte, .{
                .now_ms = now_ms,
                .paste_active = false,
                .cancel_pending = false,
            });
            try drainDecoderIngress(&decoder, ingress, now_ms, &probe_out, &probe_len, &action_fired);
        }
        try std.testing.expectEqualStrings(probe, probe_out[0..probe_len]);
    }

    // 2. Arbitrary stream with simulated inter-read pauses (NUL = +40 ms,
    // repeated NUL = +300 ms): exercises every timeout and resync transition.
    {
        var decoder = Decoder{};
        var raw_out: [input_escape_parser_buffer_bytes + 32]u8 = undefined;
        var raw_len: usize = 0;
        var action_fired = false;
        var now_ms: i64 = 1;
        for (bytes, 0..) |byte, idx| {
            if (byte == 0) {
                const gap: i64 = if (idx > 0 and bytes[idx - 1] == 0) 300 else 40;
                now_ms += gap;
                const flushed = decoder.flushWithOrphans(now_ms, 30, false, false, false, false, false);
                try drainDecoderIngress(&decoder, flushed, now_ms, &raw_out, &raw_len, &action_fired);
                continue;
            }
            const ingress = decoder.feed(byte, .{
                .now_ms = now_ms,
                .paste_active = false,
                .cancel_pending = false,
            });
            try drainDecoderIngress(&decoder, ingress, now_ms, &raw_out, &raw_len, &action_fired);
            now_ms += 1;
        }
        now_ms += paste_framing.paste_stall_ms + mouse_report_escape_timeout_ms + 100;
        for (0..3) |_| {
            const flushed = decoder.flushWithOrphans(now_ms, 30, false, false, false, false, false);
            try drainDecoderIngress(&decoder, flushed, now_ms, &raw_out, &raw_len, &action_fired);
            now_ms += paste_framing.paste_stall_ms + mouse_report_escape_timeout_ms + 100;
        }
        try std.testing.expect(!decoder.hasPending());
        try std.testing.expectEqual(@as(u8, 0), decoder.stage);
    }

    // 3. Complete well-formed control strings (OSC BEL/ST, DCS, APC, PM, SOS)
    // within buffer capacity never leak bytes or fire shortcuts, while
    // unterminated control strings replay every buffered byte without dropping
    // user input (RULES D9).
    if (bytes.len > 0) {
        var payload_buf: [input_escape_parser_buffer_bytes]u8 = undefined;
        const payload = sanitizeControlStringPayload(bytes, &payload_buf);
        const bounded_len = @min(payload.len, Decoder.AltStringReplay.capacity - 8);
        const bounded = payload[0..bounded_len];
        const split = @as(usize, bytes[0]) % (bounded.len + 1);

        const Intro = struct { prefix: []const u8, end: []const u8 };
        const complete_forms = [_]Intro{
            .{ .prefix = "\x1b]777;", .end = "\x07" },
            .{ .prefix = "\x1b]777;", .end = "\x1b\\" },
            .{ .prefix = "\x1bP", .end = "\x1b\\" },
            .{ .prefix = "\x1b_", .end = "\x1b\\" },
            .{ .prefix = "\x1b^", .end = "\x1b\\" },
            .{ .prefix = "\x1bX", .end = "\x1b\\" },
        };
        for (complete_forms) |form| {
            var decoder = Decoder{};
            var raw_buf: [32]u8 = undefined;
            var action_fired = false;
            const raw = collectDecodedRawText(&decoder, &.{
                .{ .bytes = form.prefix, .delay_ms = 0 },
                .{ .bytes = bounded[0..split], .delay_ms = 0 },
                .{ .bytes = bounded[split..], .delay_ms = if (split > 0) 10 else 0 },
                .{ .bytes = form.end, .delay_ms = 0 },
                .{ .bytes = "END", .delay_ms = 0 },
            }, &raw_buf, &action_fired);
            try std.testing.expectEqualStrings("END", raw);
            try std.testing.expect(!action_fired);
        }

        // Unterminated control strings with printable ASCII bytes (including bursts
        // longer than AltStringReplay.capacity) never drop any typed byte.
        var printable: [input_escape_parser_buffer_bytes]u8 = undefined;
        for (bytes, 0..) |b, i| printable[i] = 'a' + (b % 26);
        const printable_slice = printable[0..bytes.len];
        for ([_][]const u8{ "\x1b]", "\x1bP", "\x1b_", "\x1b^", "\x1bX" }) |prefix| {
            var decoder = Decoder{};
            var raw_buf: [input_escape_parser_buffer_bytes + 32]u8 = undefined;
            var action_fired = false;
            const raw = collectDecodedRawText(&decoder, &.{
                .{ .bytes = prefix, .delay_ms = 0 },
                .{ .bytes = printable_slice, .delay_ms = 0 },
                .{ .bytes = "", .delay_ms = 45 },
            }, &raw_buf, &action_fired);
            try std.testing.expectEqualStrings(printable_slice, raw);
            try std.testing.expect(!action_fired);
        }

        // Complete private CSI replies within the 32-byte discard cap never leak
        // regardless of split within the escape timeout.
        const csi_len = @min(bytes.len, 30);
        const csi_split = @as(usize, bytes[0]) % (csi_len + 1);
        var csi_params: [30]u8 = undefined;
        for (bytes[0..csi_len], 0..) |b, i| csi_params[i] = 0x20 + (b & 0x1F);
        {
            var decoder = Decoder{};
            var raw_buf: [32]u8 = undefined;
            var action_fired = false;
            const raw = collectDecodedRawText(&decoder, &.{
                .{ .bytes = "\x1b[?", .delay_ms = 0 },
                .{ .bytes = csi_params[0..csi_split], .delay_ms = 0 },
                .{ .bytes = csi_params[csi_split..csi_len], .delay_ms = 10 },
                .{ .bytes = "cEND", .delay_ms = 0 },
            }, &raw_buf, &action_fired);
            try std.testing.expectEqualStrings("END", raw);
            try std.testing.expect(!action_fired);
        }

        // On decision/auth surfaces, private CSI replies split at any byte across a
        // 500 ms stall (> 30 ms escape timeout) never leak reply digits or fire actions.
        {
            var decoder = Decoder{};
            var raw_out: [32]u8 = undefined;
            var raw_len: usize = 0;
            var action_fired = false;
            var now_ms: i64 = 100;
            const dec_ctx = struct {
                fn at(ts: i64) input_action.TerminalDecodeContext {
                    return .{
                        .now_ms = ts,
                        .paste_active = false,
                        .cancel_pending = false,
                        .paste_marker_no_idle_timeout = true,
                    };
                }
            }.at;
            for ("\x1b[?") |byte| {
                const ing = decoder.feed(byte, dec_ctx(now_ms));
                try drainDecoderIngress(&decoder, ing, now_ms, &raw_out, &raw_len, &action_fired);
            }
            for (csi_params[0..csi_split]) |byte| {
                const ing = decoder.feed(byte, dec_ctx(now_ms));
                try drainDecoderIngress(&decoder, ing, now_ms, &raw_out, &raw_len, &action_fired);
            }
            now_ms += 500;
            try std.testing.expect(!decoder.flushDueWithPolicy(now_ms, 30, true));
            for (csi_params[csi_split..csi_len]) |byte| {
                const ing = decoder.feed(byte, dec_ctx(now_ms));
                try drainDecoderIngress(&decoder, ing, now_ms, &raw_out, &raw_len, &action_fired);
            }
            for ("cEND") |byte| {
                const ing = decoder.feed(byte, dec_ctx(now_ms));
                try drainDecoderIngress(&decoder, ing, now_ms, &raw_out, &raw_len, &action_fired);
            }
            try std.testing.expectEqualStrings("END", raw_out[0..raw_len]);
            try std.testing.expect(!action_fired);
            try std.testing.expect(!decoder.hasPending());
        }
    }
}

test "the input escape parser never leaks control strings or long CSI and settles on fuzzed bytes" {
    try std.testing.fuzz({}, fuzzInputEscapeParser, .{
        .corpus = &(@import("fuzz_seed").slices(.{
            "",
            "hello world",
            "\x1b]11;rgb:bbbb/cccc/dddd\x1b\\",
            "\x1b]52;c;Zm9v",
            "\x1bPqABCD",
            "\x1b[1;1;1;1;1;1;1;1;1;1;1;1;1;1;1;1;1;1;1;1;x",
            "\x1b]777;notify;title\x07",
            "\x1b]\x07",
            "\x1b_Gi=31;OK\x1b\\",
            "\x1b[99;5;117~",
            "\x1b[<0;999999;999999999M",
            "\x1b[?62;22;52c\x1b[>0;276;0c\x1b[24;80R\x1b[?31u\x1b[I\x1b[O",
            "\x1b]11;rgb:\x00\x00bbbb/cccc/dddd\x07END",
            "\x1b[27;5;117~\x1b[27;1:1u\x1b[27;4097:1u",
            "\x1b\x1b\x15",
            "\x1b\x1b\x03",
            "\x1b\x1bx",
            "\x1b\x1bb",
            "\x1b\x1b\r",
            "\x1b\x1b\x1b[D",
            "\x1b\x1b[200~a\x1b[201~",
        }) ++ @import("fuzz_corpus").input_escape_parser.*),
    });
}

test "every saved input of the input_escape_parser fuzz target starts with the length of the bytes it holds, within its buffer" {
    try @import("fuzz_seed").expectSavedSlicesWithin(@import("fuzz_corpus").input_escape_parser, input_escape_parser_buffer_bytes);
}

test "unterminated replies and Alt introducer follow-ups never drop user typing" {
    // b-01: unterminated OSC 52, DCS, or malformed non-private CSI followed immediately (0..25 ms)
    // by "hello" always preserves "hello".
    for ([_][]const u8{ "\x1b]52;c;Zm9v", "\x1bPqABCD", "\x1b[1;1;1;1;1;1;1;1;1;1;1;1;1;1;1;1;1;1;1;1;" }) |prefix| {
        for ([_]i64{ 0, 1, 2, 3, 4, 10, 25 }) |gap_ms| {
            var decoder = Decoder{};
            var raw_buf: [128]u8 = undefined;
            var shortcut_fired = false;
            const raw = collectDecodedRawText(&decoder, &.{
                .{ .bytes = prefix, .delay_ms = 0 },
                .{ .bytes = "hello", .delay_ms = gap_ms },
                .{ .bytes = "", .delay_ms = 45 },
            }, &raw_buf, &shortcut_fired);
            try std.testing.expect(std.mem.endsWith(u8, raw, "hello"));
            try std.testing.expect(!shortcut_fired);
        }
    }

    // b-02: 20-char key-repeat burst at 0 ms and 1 ms intervals after unterminated OSC 52 / DCS
    // preserves all 20 repeated characters.
    for ([_][]const u8{ "\x1b]52;c;Zm9v", "\x1bPqABCD" }) |prefix| {
        var decoder = Decoder{};
        var raw_buf: [128]u8 = undefined;
        var raw_len: usize = 0;
        var action_fired = false;
        var now_ms: i64 = 1;
        for (prefix) |byte| {
            try drainDecoderIngress(&decoder, decoder.feed(byte, .{ .now_ms = now_ms, .paste_active = false, .cancel_pending = false }), now_ms, &raw_buf, &raw_len, &action_fired);
        }
        for (0..20) |_| {
            now_ms += 1;
            try drainDecoderIngress(&decoder, decoder.feed('a', .{ .now_ms = now_ms, .paste_active = false, .cancel_pending = false }), now_ms, &raw_buf, &raw_len, &action_fired);
        }
        now_ms += 45;
        try drainDecoderIngress(&decoder, decoder.flushWithOrphans(now_ms, 30, false, false, false, false, false), now_ms, &raw_buf, &raw_len, &action_fired);
        try std.testing.expect(std.mem.endsWith(u8, raw_buf[0..raw_len], "aaaaaaaaaaaaaaaaaaaa"));
    }

    // b-04: every legacy Alt+introducer edge class (P+qbc/' abc'/1abc, _+Gbc/Go, ]+123/1abc,
    // X+70 chars, and >256-char overflow burst) fires the Alt chord and preserves every byte.
    const AltEdge = struct { intro: []const u8, chord: []const u8, follow: []const u8 };
    const alt_edges = [_]AltEdge{
        .{ .intro = "\x1bP", .chord = "alt+shift+p", .follow = "qbc" },
        .{ .intro = "\x1bP", .chord = "alt+shift+p", .follow = " abc" },
        .{ .intro = "\x1bP", .chord = "alt+shift+p", .follow = "1abc" },
        .{ .intro = "\x1b_", .chord = "alt+_", .follow = "Gbc" },
        .{ .intro = "\x1b_", .chord = "alt+_", .follow = "Go" },
        .{ .intro = "\x1b]", .chord = "alt+]", .follow = "123" },
        .{ .intro = "\x1b]", .chord = "alt+]", .follow = "1abc" },
        .{ .intro = "\x1bX", .chord = "alt+shift+x", .follow = "abcdefghij" ++ "abcdefghij" ++ "abcdefghij" ++ "abcdefghij" ++ "abcdefghij" ++ "abcdefghij" ++ "abcdefghij" },
        .{ .intro = "\x1bX", .chord = "alt+shift+x", .follow = ("abcdefghij" ++ "abcdefghij" ++ "abcdefghij" ++ "abcdefghij" ++ "abcdefghij") ++
            ("abcdefghij" ++ "abcdefghij" ++ "abcdefghij" ++ "abcdefghij" ++ "abcdefghij") ++
            ("abcdefghij" ++ "abcdefghij" ++ "abcdefghij" ++ "abcdefghij" ++ "abcdefghij") ++
            ("abcdefghij" ++ "abcdefghij" ++ "abcdefghij" ++ "abcdefghij" ++ "abcdefghij") ++
            ("abcdefghij" ++ "abcdefghij" ++ "abcdefghij" ++ "abcdefghij" ++ "abcdefghij") ++
            ("abcdefghij" ++ "abcdefghij" ++ "abcdefghij" ++ "abcdefghij" ++ "abcdefghij") },
        .{ .intro = "\x1b^", .chord = "alt+^", .follow = "abc" },
    };
    for (alt_edges) |edge| {
        errdefer std.log.err("alt_edge={s} len={d}", .{ edge.chord, edge.follow.len });
        for ([_]i64{ 0, 10, 40 }) |gap_ms| {
            var decoder = Decoder{};
            var now_ms: i64 = 1;
            var saw_chord = false;
            var raw_buf: [512]u8 = undefined;
            var raw_len: usize = 0;

            const stepEvent = struct {
                fn run(
                    dec: *Decoder,
                    first: input_action.TerminalInputIngress,
                    t_ms: i64,
                    expected_chord: []const u8,
                    got_chord: *bool,
                    out: []u8,
                    out_len: *usize,
                ) !void {
                    var ing = first;
                    var replays: usize = 0;
                    while (true) {
                        if (ing.chord) |ch| {
                            const want = shortcut_rules.Chord.parse(expected_chord).?;
                            if (ch.eql(want)) got_chord.* = true;
                        }
                        if (ing.event) |ev| switch (ev) {
                            .raw => |raw| {
                                out[out_len.*] = raw.byte;
                                out_len.* += 1;
                            },
                            else => {},
                        };
                        const replay = ing.replay_byte_after_routing orelse return;
                        replays += 1;
                        try std.testing.expect(replays <= Decoder.AltStringReplay.capacity + 8);
                        ing = dec.feedReplay(replay, .{ .now_ms = t_ms, .paste_active = false, .cancel_pending = false });
                    }
                }
            }.run;

            for (edge.intro) |byte| {
                try stepEvent(&decoder, decoder.feed(byte, .{ .now_ms = now_ms, .paste_active = false, .cancel_pending = false }), now_ms, edge.chord, &saw_chord, &raw_buf, &raw_len);
            }
            if (gap_ms > 0) {
                now_ms += gap_ms;
                try stepEvent(&decoder, decoder.flushWithOrphans(now_ms, 30, false, false, false, false, false), now_ms, edge.chord, &saw_chord, &raw_buf, &raw_len);
            }
            for (edge.follow) |byte| {
                try stepEvent(&decoder, decoder.feed(byte, .{ .now_ms = now_ms, .paste_active = false, .cancel_pending = false }), now_ms, edge.chord, &saw_chord, &raw_buf, &raw_len);
            }
            now_ms += 40;
            try stepEvent(&decoder, decoder.flushWithOrphans(now_ms, 30, false, false, false, false, false), now_ms, edge.chord, &saw_chord, &raw_buf, &raw_len);

            try std.testing.expect(saw_chord);
            try std.testing.expectEqualStrings(edge.follow, raw_buf[0..raw_len]);
        }
    }

    // F-T7176c-01: unterminated private CSI (`ESC[?`, `ESC[>`, `ESC[=`) over 32 bytes
    // must match main's 32-byte cap and never drop the first typed letter ('h').
    for ([_][]const u8{ "\x1b[?", "\x1b[>", "\x1b[=" }) |lead| {
        for ([_]usize{ 43, 63, 103, 129 }) |total_len| {
            var seq_buf: [140]u8 = undefined;
            @memcpy(seq_buf[0..lead.len], lead);
            for (lead.len..total_len) |i| seq_buf[i] = if ((i - lead.len) % 2 == 0) '1' else ';';
            const seq = seq_buf[0..total_len];
            for ([_]i64{ 0, 10, 50, 100 }) |gap_ms| {
                var decoder = Decoder{};
                var raw_buf: [256]u8 = undefined;
                var shortcut_fired = false;
                const raw = collectDecodedRawText(&decoder, &.{
                    .{ .bytes = seq, .delay_ms = 0 },
                    .{ .bytes = "hello", .delay_ms = gap_ms },
                    .{ .bytes = "", .delay_ms = 45 },
                }, &raw_buf, &shortcut_fired);
                try std.testing.expect(std.mem.endsWith(u8, raw, "hello"));
                try std.testing.expect(!shortcut_fired);
            }
        }
    }

    // F-T7176c-02: delivery-end flush settles unclosed control strings with zero delay,
    // and even without delivery-end flush (active query), the deadline is absolute from
    // the introducer and never resets per typed byte.
    for ([_][]const u8{ "\x1b]", "\x1bP", "\x1b_" }) |intro| {
        var decoder = Decoder{};
        var raw_buf: [32]u8 = undefined;
        var raw_len: usize = 0;
        var action_fired = false;
        const t0: i64 = 100;
        for (intro) |byte| {
            try drainDecoderIngress(&decoder, decoder.feed(byte, .{ .now_ms = t0, .paste_active = false, .cancel_pending = false }), t0, &raw_buf, &raw_len, &action_fired);
        }
        for ("hello") |byte| {
            try drainDecoderIngress(&decoder, decoder.feed(byte, .{ .now_ms = t0, .paste_active = false, .cancel_pending = false }), t0, &raw_buf, &raw_len, &action_fired);
        }
        // Immediate delivery-end flush emits "hello" at t0 (0 ms added delay).
        try drainDecoderIngress(&decoder, decoder.flushPendingControlString(t0, false), t0, &raw_buf, &raw_len, &action_fired);
        try std.testing.expectEqualStrings("hello", raw_buf[0..raw_len]);
        try std.testing.expect(!decoder.hasPending());
    }
    {
        // Absolute non-resetting deadline: typing at 20 ms intervals after `ESC P`
        // must become flushDue at t0 + 30 ms, not t0 + 110 ms.
        var decoder = Decoder{};
        const t0: i64 = 100;
        for ("\x1bPh") |byte| _ = decoder.feed(byte, .{ .now_ms = t0, .paste_active = false, .cancel_pending = false });
        _ = decoder.feed('e', .{ .now_ms = t0 + 20, .paste_active = false, .cancel_pending = false });
        try std.testing.expect(!decoder.flushDueWithPolicy(t0 + 29, 30, false));
        try std.testing.expect(decoder.flushDueWithPolicy(t0 + 30, 30, false));
    }
}

test "bare Escape reports exact wake deadline, keeps 30 ms timeout for split chords, and emits both Escapes on rapid double-Esc" {
    var decoder = Decoder{};
    try std.testing.expect(!escape_parser.isBareEscapeStage(decoder.stage));
    try std.testing.expect(decoder.nextFlushWakeMsWithPolicy(100, 30, false) == null);

    // Lone ESC reports bare-escape state and exact remaining ms until timeout.
    _ = decoder.feed(0x1b, .{ .now_ms = 100, .paste_active = false, .cancel_pending = false });
    try std.testing.expect(escape_parser.isBareEscapeStage(decoder.stage));
    try std.testing.expectEqual(@as(?i32, 30), decoder.nextFlushWakeMsWithPolicy(100, 30, false));
    try std.testing.expectEqual(@as(?i32, 4), decoder.nextFlushWakeMsWithPolicy(126, 30, false));
    try std.testing.expectEqual(@as(?i32, 0), decoder.nextFlushWakeMsWithPolicy(130, 30, false));

    // A split arrow sequence (`ESC`, then `[A` 25 ms later) still decodes cleanly as Up.
    const bracket = decoder.feed('[', .{ .now_ms = 125, .paste_active = false, .cancel_pending = false });
    try std.testing.expect(bracket.event == null);
    try std.testing.expect(!escape_parser.isBareEscapeStage(decoder.stage));
    try std.testing.expectEqual(@as(?i32, 30), decoder.nextFlushWakeMsWithPolicy(125, 30, false));
    const up = decoder.feed('A', .{ .now_ms = 125, .paste_active = false, .cancel_pending = false });
    try std.testing.expect(up.event != null);
    try std.testing.expectEqual(input_action.Action.cursor_up, up.event.?.action.action);
    try std.testing.expect(decoder.nextFlushWakeMsWithPolicy(125, 30, false) == null);

    // F-T7224-01: rapid double-Esc (`\x1b\x1b`) emits BOTH Escape actions on flush
    // while `\x1b\x1b[D` still decodes as Option+Left (word_left).
    decoder.reset();
    _ = decoder.feed(0x1b, .{ .now_ms = 300, .paste_active = false, .cancel_pending = false });
    _ = decoder.feed(0x1b, .{ .now_ms = 302, .paste_active = false, .cancel_pending = false });
    const first_esc = decoder.flushWithOrphans(332, 30, false, false, false, false, false);
    try std.testing.expectEqual(input_action.Action.escape, first_esc.event.?.action.action);
    try std.testing.expectEqual(@as(?u8, 0x1b), first_esc.replay_byte_after_routing);
    const second_esc = decoder.feedReplay(0x1b, .{ .now_ms = 332, .paste_active = false, .cancel_pending = false });
    try std.testing.expectEqual(input_action.Action.escape, second_esc.event.?.action.action);
    try std.testing.expect(second_esc.replay_byte_after_routing == null);

    // Triple rapid ESC emits on the 3rd byte and emits two more on flush.
    decoder.reset();
    _ = decoder.feed(0x1b, .{ .now_ms = 400, .paste_active = false, .cancel_pending = false });
    _ = decoder.feed(0x1b, .{ .now_ms = 401, .paste_active = false, .cancel_pending = false });
    const third_emit = decoder.feed(0x1b, .{ .now_ms = 402, .paste_active = false, .cancel_pending = false });
    try std.testing.expectEqual(input_action.Action.escape, third_emit.event.?.action.action);

    // `\x1b\x1b[D` still decodes as Option+Left (word_left move shortcut).
    decoder.reset();
    _ = decoder.feed(0x1b, .{ .now_ms = 500, .paste_active = false, .cancel_pending = false });
    _ = decoder.feed(0x1b, .{ .now_ms = 500, .paste_active = false, .cancel_pending = false });
    _ = decoder.feed('[', .{ .now_ms = 500, .paste_active = false, .cancel_pending = false });
    const opt_left = decoder.feed('D', .{ .now_ms = 500, .paste_active = false, .cancel_pending = false });
    try std.testing.expectEqual(input_action.Action.composer_shortcut, std.meta.activeTag(opt_left.event.?.action.action));
    try std.testing.expectEqual(input_action.MoveKind.word_left, opt_left.event.?.action.action.composer_shortcut.move.kind);
}

test "orphan control string follows VT500 model: ST/BEL/CAN/SUB/ESC/idle, no 4 KiB cap release, preserves paste and keys" {
    const idle_gap = orphan_control_string_idle_timeout_ms;
    const orphan_ctx = struct {
        fn at(now_ms: i64) input_action.TerminalDecodeContext {
            return .{ .now_ms = now_ms, .paste_active = false, .cancel_pending = false, .orphan_control_string = true };
        }
    }.at;

    // 1. Slow-split OSC 5522 after `ESC ]` at 80 ms, 200 ms, 900 ms, and split mid-header.
    for ([_]i64{ 80, 200, 900 }) |gap_ms| {
        var decoder = Decoder{};
        _ = decoder.feed(0x1b, orphan_ctx(100));
        _ = decoder.feed(']', orphan_ctx(105));
        const entered = decoder.flushPendingControlString(180, true);
        try std.testing.expectEqual(input_action.Action.ignore, entered.event.?.action.action);
        try std.testing.expect(entered.chord == null);

        var now_ms: i64 = 180 + gap_ms;
        for ([_][]const u8{ "5522;", "type=read", ":pw=abc" }) |chunk| {
            for (chunk) |byte| {
                const res = decoder.feed(byte, orphan_ctx(now_ms));
                try std.testing.expectEqual(input_action.Action.ignore, res.event.?.action.action);
            }
            now_ms += 400;
        }
        // ST (`ESC \`) terminates cleanly (ESC pending, `\` finishes ST with .ignore).
        const st_esc = decoder.feed(0x1b, orphan_ctx(now_ms));
        try std.testing.expect(st_esc.event == null);
        const st_end = decoder.feed('\\', orphan_ctx(now_ms));
        try std.testing.expectEqual(input_action.Action.ignore, st_end.event.?.action.action);
        try std.testing.expect(!decoder.hasPending());

        // Real key immediately after ST works normally.
        const after = decoder.feed('2', orphan_ctx(now_ms));
        try std.testing.expectEqual(@as(u8, '2'), after.event.?.raw.byte);
    }

    // 2. DCS (`ESC P`) and APC (`ESC _`) / PM / SOS: BEL does NOT terminate; ST does.
    for ([_]u8{ 'P', '_', '^', 'X' }) |intro| {
        var decoder = Decoder{};
        _ = decoder.feed(0x1b, orphan_ctx(100));
        _ = decoder.feed(intro, orphan_ctx(100));
        _ = decoder.flushPendingControlString(100, true);

        for ("5522\x072;still-payload") |byte| {
            const res = decoder.feed(byte, orphan_ctx(300));
            try std.testing.expectEqual(input_action.Action.ignore, res.event.?.action.action);
        }
        try std.testing.expect(decoder.feed(0x1b, orphan_ctx(300)).event == null);
        try std.testing.expectEqual(input_action.Action.ignore, decoder.feed('\\', orphan_ctx(300)).event.?.action.action);

        const after = decoder.feed('1', orphan_ctx(305));
        try std.testing.expectEqual(@as(u8, '1'), after.event.?.raw.byte);
    }

    // 3. CAN (0x18) and SUB (0x1a) end orphan state and are dropped.
    for ([_]u8{ 0x18, 0x1a }) |cancel_byte| {
        var decoder = Decoder{};
        _ = decoder.feed(0x1b, orphan_ctx(100));
        _ = decoder.feed(']', orphan_ctx(100));
        _ = decoder.flushPendingControlString(100, true);
        try std.testing.expectEqual(input_action.Action.ignore, decoder.feed(cancel_byte, orphan_ctx(110)).event.?.action.action);
        const after = decoder.feed('3', orphan_ctx(110));
        try std.testing.expectEqual(@as(u8, '3'), after.event.?.raw.byte);
    }

    // 4. While a decision/auth surface owns input (`orphan_control_string = true`),
    //    there is NO quiet-timeout exit even after 2 s or 10 s stalls; hint is
    //    active once bytes are dropped and clears on arrow key or surface close.
    //    Outside decision/auth surfaces (`orphan_control_string = false`), the
    //    1.5 s quiet recovery remains unchanged.
    for ([_]i64{ 2_000, 10_000 }) |stall_ms| {
        var decoder = Decoder{};
        decoder.enterOrphanForIntroducer(true, 100);
        try std.testing.expect(!decoder.orphanDiscardHintActive());
        for ("5522;type=read:pw=abc") |byte| {
            const res = decoder.feed(byte, orphan_ctx(100 + stall_ms));
            try std.testing.expectEqual(input_action.Action.ignore, res.event.?.action.action);
        }
        try std.testing.expect(decoder.orphanDiscardHintActive());
        // Arrow key ends orphan state and clears hint.
        try std.testing.expect(decoder.feed(0x1b, orphan_ctx(100 + stall_ms)).event == null);
        try std.testing.expect(decoder.feed('[', orphan_ctx(100 + stall_ms)).event == null);
        const down = decoder.feed('B', orphan_ctx(100 + stall_ms));
        try std.testing.expectEqual(input_action.Action.cursor_down, down.event.?.action.action);
        try std.testing.expect(!decoder.orphanDiscardHintActive());
    }
    {
        var decoder = Decoder{};
        decoder.enterOrphanForIntroducer(true, 100);
        _ = decoder.feed('5', orphan_ctx(110));
        try std.testing.expect(decoder.orphanDiscardHintActive());
        try std.testing.expect(decoder.clearOrphanControlString("surface_closed"));
        try std.testing.expect(!decoder.orphanDiscardHintActive());
        try std.testing.expectEqual(@as(u8, 'a'), decoder.feed('a', orphan_ctx(120)).event.?.raw.byte);
    }
    {
        // An active orphan entered during the strict window keeps no-idle-timeout
        // even after the strict window closes (`orphan_control_string = false`).
        var decoder = Decoder{};
        decoder.enterOrphanForIntroducer(true, 100);
        const still_discarded = decoder.feed('2', .{
            .now_ms = 100 + 10_000,
            .paste_active = false,
            .cancel_pending = false,
            .orphan_control_string = false,
        });
        try std.testing.expectEqual(input_action.Action.ignore, still_discarded.event.?.action.action);
        // Outside-decision orphan (`no_idle_timeout = false`) keeps 1.5 s quiet recovery.
        decoder.orphan_control_string.no_idle_timeout = false;
        const non_decision_after_pause = decoder.feed('2', .{
            .now_ms = 100 + 10_000 + idle_gap,
            .paste_active = false,
            .cancel_pending = false,
            .orphan_control_string = false,
        });
        try std.testing.expectEqual(@as(u8, '2'), non_decision_after_pause.event.?.raw.byte);
    }

    // 5. No 4 KiB cap release: >64 KiB payload stays discarded until ST.
    {
        var decoder = Decoder{};
        _ = decoder.feed(0x1b, orphan_ctx(100));
        _ = decoder.feed(']', orphan_ctx(100));
        _ = decoder.flushPendingControlString(100, true);
        for (0..70_000) |_| {
            const res = decoder.feed('2', orphan_ctx(100));
            try std.testing.expectEqual(input_action.Action.ignore, res.event.?.action.action);
        }
        try std.testing.expect(decoder.feed(0x1b, orphan_ctx(100)).event == null);
        try std.testing.expectEqual(input_action.Action.ignore, decoder.feed('\\', orphan_ctx(100)).event.?.action.action);
        try std.testing.expectEqual(@as(u8, '3'), decoder.feed('3', orphan_ctx(100)).event.?.raw.byte);
    }

    // 6. VT500 ESC recovery from orphan state: bracketed paste start (`\x1b[200~`),
    //    split `ESC | [200~`, split mid-marker `\x1b[20 | 0~`, Down arrow, Kitty CSI-u,
    //    and bare Esc (30 ms timeout).
    for ([_][]const []const u8{
        &.{"\x1b[200~"},
        &.{ "\x1b", "[200~" },
        &.{ "\x1b[20", "0~" },
    }) |marker_chunks| {
        var decoder = Decoder{};
        _ = decoder.feed(0x1b, orphan_ctx(100));
        _ = decoder.feed(']', orphan_ctx(100));
        _ = decoder.flushPendingControlString(100, true);
        _ = decoder.feed('5', orphan_ctx(120));

        var saw_paste_start = false;
        var now_ms: i64 = 130;
        for (marker_chunks) |chunk| {
            for (chunk) |byte| {
                const res = decoder.feed(byte, orphan_ctx(now_ms));
                if (res.event) |ev| {
                    if (ev == .action and ev.action.action == .paste_start) saw_paste_start = true;
                }
            }
            now_ms += 5;
        }
        try std.testing.expect(saw_paste_start);
    }
    {
        var decoder = Decoder{};
        _ = decoder.feed(0x1b, orphan_ctx(100));
        _ = decoder.feed(']', orphan_ctx(100));
        _ = decoder.flushPendingControlString(100, true);
        // Orphan -> Down arrow -> Kitty CSI-u Esc -> bare Esc
        var down_ok = false;
        for ("\x1b[B") |byte| {
            if (decoder.feed(byte, orphan_ctx(120)).event) |ev| {
                if (ev == .action and ev.action.action == .cursor_down) down_ok = true;
            }
        }
        try std.testing.expect(down_ok);

        _ = decoder.feed(0x1b, orphan_ctx(200));
        _ = decoder.feed(']', orphan_ctx(200));
        _ = decoder.flushPendingControlString(200, true);
        var kitty_esc_ok = false;
        for ("\x1b[27u") |byte| {
            if (decoder.feed(byte, orphan_ctx(220)).event) |ev| {
                if (ev == .action and ev.action.action == .escape) kitty_esc_ok = true;
            }
        }
        try std.testing.expect(kitty_esc_ok);

        _ = decoder.feed(0x1b, orphan_ctx(300));
        _ = decoder.feed(']', orphan_ctx(300));
        _ = decoder.flushPendingControlString(300, true);
        try std.testing.expect(decoder.feed(0x1b, orphan_ctx(320)).event == null);
        const bare_esc = decoder.flushWithOrphans(350, 30, false, true, true, false, false);
        try std.testing.expectEqual(input_action.Action.escape, bare_esc.event.?.action.action);
    }
}

test "split paste start marker matrix across all split points, surfaces, pause lengths, and follow-ups" {
    const marker = "\x1b[200~";
    const pauses = [_]i64{ 0, 999, 1_001, 5_000 };
    const timeout_ms: i64 = 30;

    const drainInto = struct {
        fn run(
            decoder: *Decoder,
            first: input_action.TerminalInputIngress,
            ctx: input_action.TerminalDecodeContext,
            saw_paste_start: *bool,
            saw_escape: *bool,
            saw_ctrl_c: *bool,
            raw_out: []u8,
            raw_len: *usize,
        ) void {
            var ing = first;
            var guard: usize = 0;
            while (guard < 16) : (guard += 1) {
                if (ing.event) |ev| switch (ev) {
                    .action => |a| {
                        if (a.action == .paste_start) saw_paste_start.* = true;
                        if (a.action == .escape) saw_escape.* = true;
                    },
                    .raw => |r| {
                        if (r.byte == 0x03) saw_ctrl_c.* = true;
                        if (raw_len.* < raw_out.len) {
                            raw_out[raw_len.*] = r.byte;
                            raw_len.* += 1;
                        }
                    },
                    .paste_byte => {},
                };
                const replay = ing.replay_byte_after_routing orelse return;
                ing = decoder.feedReplay(replay, ctx);
            }
            unreachable;
        }
    }.run;

    for ([_]bool{ false, true }) |decision_surface| {
        for (1..marker.len) |split| {
            const head = marker[0..split];
            const tail = marker[split..];
            for (pauses) |pause_ms| {
                errdefer std.log.err("decision={} split={d} pause_ms={d}", .{ decision_surface, split, pause_ms });

                // 1. Rest of marker arrives after pause -> opens bracketed paste, never leaks raw digits.
                {
                    var decoder = Decoder{};
                    var now_ms: i64 = 100;
                    var saw_paste = false;
                    var saw_esc = false;
                    var saw_cc = false;
                    var raw_buf: [32]u8 = undefined;
                    var raw_len: usize = 0;
                    const start_ctx: input_action.TerminalDecodeContext = .{
                        .now_ms = now_ms,
                        .paste_active = false,
                        .cancel_pending = false,
                        .paste_marker_no_idle_timeout = decision_surface,
                    };
                    for (head) |b| drainInto(&decoder, decoder.feed(b, start_ctx), start_ctx, &saw_paste, &saw_esc, &saw_cc, &raw_buf, &raw_len);

                    if (pause_ms > 0) {
                        var stepped: i64 = 0;
                        const checkpoints = [_]i64{ 30, 999, 1_000, pause_ms };
                        for (checkpoints) |cp| {
                            if (cp <= stepped or cp > pause_ms) continue;
                            stepped = cp;
                            const t = now_ms + stepped;
                            const flush_ctx: input_action.TerminalDecodeContext = .{
                                .now_ms = t,
                                .paste_active = false,
                                .cancel_pending = false,
                                .paste_marker_no_idle_timeout = decision_surface,
                            };
                            if (decision_surface and split >= 2) {
                                try std.testing.expect(!decoder.flushDueWithPolicy(t, timeout_ms, false));
                                try std.testing.expectEqual(@as(?i32, null), decoder.nextFlushWakeMsWithPolicy(t, timeout_ms, false));
                            }
                            drainInto(&decoder, decoder.flushWithOrphans(t, timeout_ms, false, false, false, false, false), flush_ctx, &saw_paste, &saw_esc, &saw_cc, &raw_buf, &raw_len);
                        }
                        now_ms += pause_ms;
                    }

                    const tail_ctx: input_action.TerminalDecodeContext = .{
                        .now_ms = now_ms,
                        .paste_active = false,
                        .cancel_pending = false,
                        .paste_marker_no_idle_timeout = decision_surface,
                    };
                    for (tail) |b| drainInto(&decoder, decoder.feed(b, tail_ctx), tail_ctx, &saw_paste, &saw_esc, &saw_cc, &raw_buf, &raw_len);
                    try std.testing.expect(saw_paste);
                    try std.testing.expectEqual(@as(usize, 0), raw_len);
                }

                // 2. Unrelated key ('x') after pause -> ends partial marker cleanly; subsequent 'z' decodes as raw 'z'.
                {
                    var decoder = Decoder{};
                    var now_ms: i64 = 100;
                    var saw_paste = false;
                    var saw_esc = false;
                    var saw_cc = false;
                    var raw_buf: [32]u8 = undefined;
                    var raw_len: usize = 0;
                    const start_ctx: input_action.TerminalDecodeContext = .{
                        .now_ms = now_ms,
                        .paste_active = false,
                        .cancel_pending = false,
                        .paste_marker_no_idle_timeout = decision_surface,
                    };
                    for (head) |b| drainInto(&decoder, decoder.feed(b, start_ctx), start_ctx, &saw_paste, &saw_esc, &saw_cc, &raw_buf, &raw_len);
                    now_ms += pause_ms;
                    const after_ctx: input_action.TerminalDecodeContext = .{
                        .now_ms = now_ms,
                        .paste_active = false,
                        .cancel_pending = false,
                        .paste_marker_no_idle_timeout = decision_surface,
                    };
                    if (pause_ms > 0) drainInto(&decoder, decoder.flushWithOrphans(now_ms, timeout_ms, false, false, false, false, false), after_ctx, &saw_paste, &saw_esc, &saw_cc, &raw_buf, &raw_len);
                    drainInto(&decoder, decoder.feed('x', after_ctx), after_ctx, &saw_paste, &saw_esc, &saw_cc, &raw_buf, &raw_len);
                    drainInto(&decoder, decoder.feed('z', after_ctx), after_ctx, &saw_paste, &saw_esc, &saw_cc, &raw_buf, &raw_len);
                    try std.testing.expect(!saw_paste);
                    try std.testing.expect(std.mem.endsWith(u8, raw_buf[0..raw_len], "z"));
                    if (!decision_surface and ((split == 1 and pause_ms >= 30) or (split == 2 and pause_ms >= 30) or (split >= 3 and pause_ms >= 1_000))) {
                        try std.testing.expectEqualStrings("xz", raw_buf[0..raw_len]);
                    }
                }

                // 3. Esc (0x1b) after pause -> ends partial marker, emits .escape on flush, leaks no raw digits.
                {
                    var decoder = Decoder{};
                    var now_ms: i64 = 100;
                    var saw_paste = false;
                    var saw_esc = false;
                    var saw_cc = false;
                    var raw_buf: [32]u8 = undefined;
                    var raw_len: usize = 0;
                    const start_ctx: input_action.TerminalDecodeContext = .{
                        .now_ms = now_ms,
                        .paste_active = false,
                        .cancel_pending = false,
                        .paste_marker_no_idle_timeout = decision_surface,
                    };
                    for (head) |b| drainInto(&decoder, decoder.feed(b, start_ctx), start_ctx, &saw_paste, &saw_esc, &saw_cc, &raw_buf, &raw_len);
                    now_ms += pause_ms;
                    const after_ctx: input_action.TerminalDecodeContext = .{
                        .now_ms = now_ms,
                        .paste_active = false,
                        .cancel_pending = false,
                        .paste_marker_no_idle_timeout = decision_surface,
                    };
                    if (pause_ms > 0) drainInto(&decoder, decoder.flushWithOrphans(now_ms, timeout_ms, false, false, false, false, false), after_ctx, &saw_paste, &saw_esc, &saw_cc, &raw_buf, &raw_len);
                    saw_esc = false;
                    drainInto(&decoder, decoder.feed(0x1b, after_ctx), after_ctx, &saw_paste, &saw_esc, &saw_cc, &raw_buf, &raw_len);
                    now_ms += timeout_ms;
                    const esc_flush_ctx: input_action.TerminalDecodeContext = .{
                        .now_ms = now_ms,
                        .paste_active = false,
                        .cancel_pending = false,
                        .paste_marker_no_idle_timeout = decision_surface,
                    };
                    drainInto(&decoder, decoder.flushWithOrphans(now_ms, timeout_ms, false, false, false, false, false), esc_flush_ctx, &saw_paste, &saw_esc, &saw_cc, &raw_buf, &raw_len);
                    try std.testing.expect(!saw_paste);
                    try std.testing.expect(saw_esc);
                    try std.testing.expectEqual(@as(usize, 0), raw_len);
                }

                // 4. Ctrl+C (0x03) after pause -> ends partial marker and delivers Ctrl+C immediately, leaks no digits.
                {
                    var decoder = Decoder{};
                    var now_ms: i64 = 100;
                    var saw_paste = false;
                    var saw_esc = false;
                    var saw_cc = false;
                    var raw_buf: [32]u8 = undefined;
                    var raw_len: usize = 0;
                    const start_ctx: input_action.TerminalDecodeContext = .{
                        .now_ms = now_ms,
                        .paste_active = false,
                        .cancel_pending = false,
                        .paste_marker_no_idle_timeout = decision_surface,
                    };
                    for (head) |b| drainInto(&decoder, decoder.feed(b, start_ctx), start_ctx, &saw_paste, &saw_esc, &saw_cc, &raw_buf, &raw_len);
                    now_ms += pause_ms;
                    const after_ctx: input_action.TerminalDecodeContext = .{
                        .now_ms = now_ms,
                        .paste_active = false,
                        .cancel_pending = false,
                        .paste_marker_no_idle_timeout = decision_surface,
                    };
                    if (pause_ms > 0) drainInto(&decoder, decoder.flushWithOrphans(now_ms, timeout_ms, false, false, false, false, false), after_ctx, &saw_paste, &saw_esc, &saw_cc, &raw_buf, &raw_len);
                    drainInto(&decoder, decoder.feed(0x03, after_ctx), after_ctx, &saw_paste, &saw_esc, &saw_cc, &raw_buf, &raw_len);
                    try std.testing.expect(!saw_paste);
                    try std.testing.expect(saw_cc);
                    try std.testing.expectEqualSlices(u8, &.{0x03}, raw_buf[0..raw_len]);
                }
            }
        }
    }

    // Plain typing, Esc alone (30 ms timeout), Alt+m, and arrow keys behave identically on decision surfaces.
    for ([_]bool{ false, true }) |decision_surface| {
        var decoder = Decoder{};
        const ctx: input_action.TerminalDecodeContext = .{
            .now_ms = 100,
            .paste_active = false,
            .cancel_pending = false,
            .paste_marker_no_idle_timeout = decision_surface,
        };
        _ = decoder.feed(0x1b, ctx);
        try std.testing.expect(!decoder.flushDueWithPolicy(129, timeout_ms, false));
        try std.testing.expect(decoder.flushDueWithPolicy(130, timeout_ms, false));
        const esc_ing = decoder.flushWithOrphans(130, timeout_ms, false, false, false, false, false);
        try std.testing.expectEqual(input_action.Action.escape, esc_ing.event.?.action.action);
        const up = feedSequence(&decoder, "\x1b[A", .{
            .now_ms = 135,
            .paste_active = false,
            .cancel_pending = false,
            .paste_marker_no_idle_timeout = decision_surface,
        });
        try std.testing.expectEqual(input_action.Action.cursor_up, up.event.?.action.action);
        const alt_m = feedSequence(&decoder, "\x1bm", .{
            .now_ms = 140,
            .paste_active = false,
            .cancel_pending = false,
            .paste_marker_no_idle_timeout = decision_surface,
        });
        try expectChord("alt+m", alt_m.chord);
        _ = feedSequence(&decoder, "\x1b[3", .{
            .now_ms = 200,
            .paste_active = false,
            .cancel_pending = false,
            .paste_marker_no_idle_timeout = decision_surface,
        });
        try std.testing.expect(!decoder.flushDueWithPolicy(229, timeout_ms, false));
        try std.testing.expectEqual(!decision_surface, decoder.flushDueWithPolicy(230, timeout_ms, false));
        if (decision_surface) {
            decoder.clearPasteMarkerNoIdleTimeout();
            try std.testing.expect(decoder.flushDueWithPolicy(230, timeout_ms, false));
        }
    }
}

test "decision surface retains ownership of incomplete CSI sequences across stalls without leaking reply digits" {
    const timeout_ms: i64 = 30;
    const replies = [_][]const u8{
        "\x1b[?5522;2$y",
        "\x1b[?62;22c",
        "\x1b[?2026;2$y",
        "\x1b[>0;276;0c",
        "\x1b[?55;1R",
        "\x1b[62;22c",
        "\x1b[2$y",
        "\x1b[27;5;49~",
    };

    for (replies) |reply| {
        for (2..reply.len) |split| {
            var decoder = Decoder{};
            var raw_out: [32]u8 = undefined;
            var raw_len: usize = 0;
            var action_fired = false;
            var now_ms: i64 = 100;

            for (reply[0..split]) |byte| {
                const ing = decoder.feed(byte, .{
                    .now_ms = now_ms,
                    .paste_active = false,
                    .cancel_pending = false,
                    .paste_marker_no_idle_timeout = true,
                });
                try drainDecoderIngress(&decoder, ing, now_ms, &raw_out, &raw_len, &action_fired);
            }

            // Pause 7 seconds (> 30 ms escape timeout and > 1 s stall timeout): must stay held.
            now_ms += 7_000;
            try std.testing.expect(!decoder.flushDueWithPolicy(now_ms, timeout_ms, true));
            try std.testing.expectEqual(@as(?i32, null), decoder.nextFlushWakeMsWithPolicy(now_ms, timeout_ms, true));
            const flushed = decoder.flushWithOrphans(now_ms, timeout_ms, false, true, true, false, true);
            try drainDecoderIngress(&decoder, flushed, now_ms, &raw_out, &raw_len, &action_fired);

            for (reply[split..]) |byte| {
                const ing = decoder.feed(byte, .{
                    .now_ms = now_ms,
                    .paste_active = false,
                    .cancel_pending = false,
                    .paste_marker_no_idle_timeout = true,
                });
                try drainDecoderIngress(&decoder, ing, now_ms, &raw_out, &raw_len, &action_fired);
            }

            try std.testing.expectEqual(@as(usize, 0), raw_len);
            try std.testing.expect(!decoder.hasPending());

            // Normal arrow key still decodes immediately afterwards.
            const down = feedSequence(&decoder, "\x1b[B", .{
                .now_ms = now_ms + 1,
                .paste_active = false,
                .cancel_pending = false,
                .paste_marker_no_idle_timeout = true,
            });
            try std.testing.expectEqual(input_action.Action.cursor_down, down.event.?.action.action);
        }
    }

    // Esc and Ctrl+C interrupt a stalled non-paste CSI sequence with debug_trace,
    // and closing the decision surface lets it quiet-expire cleanly.
    const alloc = std.testing.allocator;
    const io_mod = @import("../../core/shared/io.zig");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const trace_path = try std.Io.Dir.path.join(alloc, &.{ root, "csi-drop.log" });
    defer alloc.free(trace_path);

    debug_trace.resetForTest();
    defer debug_trace.resetForTest();
    try debug_trace.configureForTestWithScopes(alloc, trace_path, "input");

    const decision_ctx: input_action.TerminalDecodeContext = .{
        .now_ms = 100,
        .paste_active = false,
        .cancel_pending = false,
        .paste_marker_no_idle_timeout = true,
    };

    // 1. Esc interrupts stalled ESC[?62; and decodes fresh Esc.
    {
        var decoder = Decoder{};
        _ = feedSequence(&decoder, "\x1b[?62;", decision_ctx);
        _ = decoder.feed(0x1b, .{ .now_ms = 500, .paste_active = false, .cancel_pending = false, .paste_marker_no_idle_timeout = true });
        try std.testing.expect(decoder.flushDueWithPolicy(530, timeout_ms, true));
        const esc = decoder.flushWithOrphans(530, timeout_ms, false, false, false, false, true);
        try std.testing.expectEqual(input_action.Action.escape, esc.event.?.action.action);
    }

    // 2. Ctrl+C interrupts stalled ESC[?5522; and delivers 0x03 immediately.
    {
        var decoder = Decoder{};
        _ = feedSequence(&decoder, "\x1b[?5522;", decision_ctx);
        const cc = decoder.feed(0x03, .{ .now_ms = 500, .paste_active = false, .cancel_pending = false, .paste_marker_no_idle_timeout = true });
        try std.testing.expectEqual(@as(u8, 0x03), cc.event.?.raw.byte);
        try std.testing.expect(!decoder.hasPending());
    }

    // 3. Closing decision surface releases stalled ESC[? so normal quiet expiry clears it.
    {
        var decoder = Decoder{};
        _ = feedSequence(&decoder, "\x1b[?", decision_ctx);
        try std.testing.expect(!decoder.flushDueWithPolicy(500, timeout_ms, true));
        decoder.clearPasteMarkerNoIdleTimeout();
        try std.testing.expect(decoder.flushDueWithPolicy(500, timeout_ms, false));
        _ = decoder.flushWithOrphans(500, timeout_ms, false, false, false, false, false);
        try std.testing.expect(!decoder.hasPending());
    }

    debug_trace.shutdown();
    var file = try std.Io.Dir.openFileAbsolute(std.testing.io, trace_path, .{});
    defer file.close(std.testing.io);
    const trace = try io_mod.readFileToEnd(alloc, &file, 64 * 1024);
    defer alloc.free(trace);
    try std.testing.expect(std.mem.find(u8, trace, "discard pending control sequence reason=escape") != null);
    try std.testing.expect(std.mem.find(u8, trace, "discard pending control sequence reason=ctrl_c") != null);
    try std.testing.expect(std.mem.find(u8, trace, "discard pending control sequence reason=quiet_expiry") != null);
}

test "late marker window never expires while unheld and holds a stale lone '[' for the short hold" {
    const timeout_ms: i64 = 30;
    const fresh_window_ms: i64 = late_marker_fresh_window_ms;
    const composer_ctx = struct {
        fn at(now_ms: i64) input_action.TerminalDecodeContext {
            return .{
                .now_ms = now_ms,
                .paste_active = false,
                .cancel_pending = false,
                .paste_marker_no_idle_timeout = false,
            };
        }
    }.at;
    const decision_ctx = struct {
        fn at(now_ms: i64) input_action.TerminalDecodeContext {
            return .{
                .now_ms = now_ms,
                .paste_active = false,
                .cancel_pending = false,
                .paste_marker_no_idle_timeout = true,
            };
        }
    }.at;

    // 1. Composer: bare Esc -> wait past the fresh window -> lone '[' is held
    //    only the short hold, then goes back as text.
    {
        var decoder = Decoder{};
        _ = decoder.feed(0x1b, composer_ctx(100));
        const esc = decoder.flushWithOrphans(130, timeout_ms, false, false, false, false, false);
        try std.testing.expectEqual(input_action.Action.escape, esc.event.?.action.action);

        const t_bracket = 130 + fresh_window_ms;
        const bracket = decoder.feed('[', composer_ctx(t_bracket));
        try std.testing.expect(bracket.event == null);
        try std.testing.expect(!decoder.flushDueWithPolicy(t_bracket + late_marker_short_hold_ms - 1, timeout_ms, false));
        try std.testing.expect(decoder.flushDueWithPolicy(t_bracket + late_marker_short_hold_ms, timeout_ms, false));
        const flushed = decoder.flushWithOrphans(t_bracket + late_marker_short_hold_ms, timeout_ms, false, false, false, false, false);
        try std.testing.expectEqual(@as(u8, '['), flushed.event.?.raw.byte);
    }

    // 2. Composer: bare Esc -> wait past the fresh window -> the rest of a split
    //    paste start marker still opens bracketed paste and its body is paste bytes.
    {
        var decoder = Decoder{};
        _ = decoder.feed(0x1b, composer_ctx(100));
        _ = decoder.flushWithOrphans(130, timeout_ms, false, false, false, false, false);
        const t_rest = 130 + fresh_window_ms;
        var saw_paste = false;
        for ("[200~") |byte| {
            const ing = decoder.feed(byte, composer_ctx(t_rest));
            if (ing.event) |ev| {
                if (ev == .action and ev.action.action == .paste_start) saw_paste = true;
            }
        }
        try std.testing.expect(saw_paste);
        for ("hello") |byte| {
            const ing = decoder.feed(byte, .{
                .now_ms = t_rest,
                .paste_active = true,
                .cancel_pending = false,
            });
            try std.testing.expectEqual(@as(u8, byte), ing.event.?.paste_byte);
        }
    }

    // 3. Composer: bare Esc -> wait 5 s (fresh window) -> "[200~" STILL opens bracketed paste.
    {
        var decoder = Decoder{};
        _ = decoder.feed(0x1b, composer_ctx(100));
        _ = decoder.flushWithOrphans(130, timeout_ms, false, false, false, false, false);
        var saw_paste = false;
        for ("[200~") |byte| {
            const ing = decoder.feed(byte, composer_ctx(130 + 5_000));
            if (ing.event) |ev| {
                if (ev == .action and ev.action.action == .paste_start) saw_paste = true;
            }
        }
        try std.testing.expect(saw_paste);
    }

    // 4. Decision card closed by bare Esc -> clearPasteMarkerNoIdleTimeout:
    //    (a) late split=1 "[200~" burst at 30 s still enters paste without submitting;
    //    (b) lone '[' typed at >= 6 s flushes in 30 ms (not 1000 ms).
    {
        var decoder = Decoder{};
        _ = decoder.feed(0x1b, decision_ctx(100));
        _ = decoder.flushWithOrphans(130, timeout_ms, false, false, false, false, true);
        decoder.clearPasteMarkerNoIdleTimeout();

        var saw_paste = false;
        for ("[200~") |byte| {
            const ing = decoder.feed(byte, composer_ctx(130 + 30_000));
            if (ing.event) |ev| {
                if (ev == .action and ev.action.action == .paste_start) saw_paste = true;
            }
        }
        try std.testing.expect(saw_paste);
    }
    {
        var decoder = Decoder{};
        _ = decoder.feed(0x1b, decision_ctx(100));
        _ = decoder.flushWithOrphans(130, timeout_ms, false, false, false, false, true);
        decoder.clearPasteMarkerNoIdleTimeout();

        const t_bracket = 130 + fresh_window_ms;
        const bracket = decoder.feed('[', composer_ctx(t_bracket));
        try std.testing.expect(bracket.event == null);
        try std.testing.expect(!decoder.flushDueWithPolicy(t_bracket + late_marker_short_hold_ms - 1, timeout_ms, false));
        try std.testing.expect(decoder.flushDueWithPolicy(t_bracket + late_marker_short_hold_ms, timeout_ms, false));
        const flushed = decoder.flushWithOrphans(t_bracket + late_marker_short_hold_ms, timeout_ms, false, false, false, false, false);
        try std.testing.expectEqual(@as(u8, '['), flushed.event.?.raw.byte);
    }

    // 5. Composer: a flushed prefix of the start marker (`ESC[`, `ESC[2`,
    //    `ESC[20`, `ESC[200`) stays open across 7 s / 30 s pauses without submitting.
    const marker = "\x1b[200~";
    for (2..marker.len) |split| {
        var decoder = Decoder{};
        for (marker[0..split]) |byte| _ = decoder.feed(byte, composer_ctx(100));
        const flush_t: i64 = if (split == 2) 130 else 100 + paste_framing.paste_stall_ms;
        _ = decoder.flushWithOrphans(flush_t, timeout_ms, false, false, false, false, false);
        var saw_paste = false;
        for (marker[split..]) |byte| {
            const ing = decoder.feed(byte, composer_ctx(flush_t + 30_000));
            if (ing.event) |ev| {
                if (ev == .action and ev.action.action == .paste_start) saw_paste = true;
            }
        }
        try std.testing.expect(saw_paste);
    }

    // 6. Active decision surface: unheld LateMarker still has NO expiry even after 60 s.
    {
        var decoder = Decoder{};
        _ = decoder.feed(0x1b, decision_ctx(100));
        _ = decoder.flushWithOrphans(130, timeout_ms, false, false, false, false, true);
        var saw_paste = false;
        for ("[200~") |byte| {
            const ing = decoder.feed(byte, decision_ctx(130 + 60_000));
            if (ing.event) |ev| {
                if (ev == .action and ev.action.action == .paste_start) saw_paste = true;
            }
        }
        try std.testing.expect(saw_paste);
    }
}

test "dropping held LateMarker or partial paste start marker bytes on Esc or Ctrl+C logs debug_trace" {
    const alloc = std.testing.allocator;
    const io_mod = @import("../../core/shared/io.zig");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const trace_path = try std.Io.Dir.path.join(alloc, &.{ root, "late-marker-drop.log" });
    defer alloc.free(trace_path);

    debug_trace.resetForTest();
    defer debug_trace.resetForTest();
    try debug_trace.configureForTestWithScopes(alloc, trace_path, "input");

    const decision_ctx = input_action.TerminalDecodeContext{
        .now_ms = 200,
        .paste_active = false,
        .cancel_pending = false,
        .paste_marker_no_idle_timeout = true,
    };

    // 1. Held LateMarker bytes ("[" + "2") dropped on Esc.
    {
        var decoder = Decoder{};
        _ = decoder.feed(0x1b, decision_ctx);
        _ = decoder.flushWithOrphans(230, 30, false, false, false, false, true);
        _ = decoder.feed('[', decision_ctx);
        _ = decoder.feed('2', decision_ctx);
        _ = decoder.feed(0x1b, decision_ctx);
    }

    // 2. Held LateMarker bytes ("[" + "2") dropped on Ctrl+C.
    {
        var decoder = Decoder{};
        _ = decoder.feed(0x1b, decision_ctx);
        _ = decoder.flushWithOrphans(230, 30, false, false, false, false, true);
        _ = decoder.feed('[', decision_ctx);
        _ = decoder.feed('2', decision_ctx);
        _ = decoder.feed(0x03, decision_ctx);
    }

    // 3. Pending partial paste start marker ("ESC [ 2") dropped on Ctrl+C.
    {
        var decoder = Decoder{};
        _ = decoder.feed(0x1b, decision_ctx);
        _ = decoder.feed('[', decision_ctx);
        _ = decoder.feed('2', decision_ctx);
        _ = decoder.feed(0x03, decision_ctx);
    }

    // 4. Pending partial paste start marker ("ESC [ 2") dropped on Esc.
    {
        var decoder = Decoder{};
        _ = decoder.feed(0x1b, decision_ctx);
        _ = decoder.feed('[', decision_ctx);
        _ = decoder.feed('2', decision_ctx);
        _ = decoder.feed(0x1b, decision_ctx);
    }

    debug_trace.shutdown();
    var file = try std.Io.Dir.openFileAbsolute(std.testing.io, trace_path, .{});
    defer file.close(std.testing.io);
    const trace = try io_mod.readFileToEnd(alloc, &file, 64 * 1024);
    defer alloc.free(trace);
    try std.testing.expect(std.mem.find(u8, trace, "late paste marker held bytes dropped bytes=2 reason=escape") != null);
    try std.testing.expect(std.mem.find(u8, trace, "late paste marker held bytes dropped bytes=2 reason=ctrl_c") != null);
    try std.testing.expect(std.mem.find(u8, trace, "discard pending paste start marker reason=ctrl_c") != null);
    try std.testing.expect(std.mem.find(u8, trace, "discard pending paste start marker reason=escape") != null);
}

test "bare Escape expires by timestamp on non-introducer bytes while keeping split protocol introducers intact" {
    // 1. Within timeout (29 ms): ESC + '/' pairs as Meta-/ (.ignore).
    {
        var decoder = Decoder{};
        _ = decoder.feed(0x1b, .{ .now_ms = 1_000, .paste_active = false, .cancel_pending = false, .escape_timeout_ms = 30 });
        const meta = decoder.feed('/', .{ .now_ms = 1_029, .paste_active = false, .cancel_pending = false, .escape_timeout_ms = 30 });
        try std.testing.expectEqual(input_action.Action.ignore, meta.event.?.action.action);
        try std.testing.expect(meta.replay_byte_after_routing == null);
    }

    // 2. At or past timeout (30 ms and 500 ms stall): ESC expires as .escape and replays '/'.
    for ([_]i64{ 30, 35, 500 }) |gap_ms| {
        var decoder = Decoder{};
        _ = decoder.feed(0x1b, .{ .now_ms = 1_000, .paste_active = false, .cancel_pending = true, .escape_timeout_ms = 30 });
        const expired = decoder.feed('/', .{ .now_ms = 1_000 + gap_ms, .paste_active = false, .cancel_pending = false, .escape_timeout_ms = 30 });
        try std.testing.expectEqual(input_action.Action.escape, expired.event.?.action.action);
        try std.testing.expect(expired.event.?.action.cancel_pending);
        try std.testing.expectEqual(@as(?u8, '/'), expired.replay_byte_after_routing);
        const replayed = decoder.feedReplay('/', .{ .now_ms = 1_000 + gap_ms, .paste_active = false, .cancel_pending = false, .escape_timeout_ms = 30 });
        try std.testing.expectEqual(@as(u8, '/'), replayed.event.?.raw.byte);
    }

    // 3. Double bare Escape (`\x1b\x1b`) followed by '/' after a stall emits two Escapes then '/'.
    {
        var decoder = Decoder{};
        _ = decoder.feed(0x1b, .{ .now_ms = 2_000, .paste_active = false, .cancel_pending = false, .escape_timeout_ms = 30 });
        _ = decoder.feed(0x1b, .{ .now_ms = 2_005, .paste_active = false, .cancel_pending = false, .escape_timeout_ms = 30 });
        const first = decoder.feed('/', .{ .now_ms = 2_505, .paste_active = false, .cancel_pending = false, .escape_timeout_ms = 30 });
        try std.testing.expectEqual(input_action.Action.escape, first.event.?.action.action);
        try std.testing.expectEqual(@as(?u8, 0x1b), first.replay_byte_after_routing);
        const second = decoder.feedReplay(0x1b, .{ .now_ms = 2_505, .paste_active = false, .cancel_pending = false, .escape_timeout_ms = 30 });
        try std.testing.expectEqual(input_action.Action.escape, second.event.?.action.action);
        try std.testing.expectEqual(@as(?u8, '/'), second.replay_byte_after_routing);
        const slash = decoder.feedReplay('/', .{ .now_ms = 2_505, .paste_active = false, .cancel_pending = false, .escape_timeout_ms = 30 });
        try std.testing.expectEqual(@as(u8, '/'), slash.event.?.raw.byte);
    }

    // 4. Split bracketed-paste start (`\x1b` + 500 ms stall + `[200~`) still enters paste without spurious .escape.
    {
        var decoder = Decoder{};
        _ = decoder.feed(0x1b, .{ .now_ms = 3_000, .paste_active = false, .cancel_pending = false, .paste_marker_no_idle_timeout = true, .escape_timeout_ms = 30 });
        var paste_started = false;
        for ("[200~") |byte| {
            const ing = decoder.feed(byte, .{ .now_ms = 3_500, .paste_active = false, .cancel_pending = false, .paste_marker_no_idle_timeout = true, .escape_timeout_ms = 30 });
            if (ing.event) |ev| {
                try std.testing.expect(ev == .action);
                try std.testing.expect(ev.action.action != .escape);
                if (ev.action.action == .paste_start) paste_started = true;
            }
        }
        try std.testing.expect(paste_started);
    }

    // 5. Split arrow key (`\x1b` + 500 ms + `[A`) and split DECRPM (`\x1b` + 500 ms + `[?5522;2$y`) stay CSI.
    {
        var decoder = Decoder{};
        _ = decoder.feed(0x1b, .{ .now_ms = 4_000, .paste_active = false, .cancel_pending = false, .escape_timeout_ms = 30 });
        try std.testing.expect(decoder.feed('[', .{ .now_ms = 4_500, .paste_active = false, .cancel_pending = false, .escape_timeout_ms = 30 }).event == null);
        const up = decoder.feed('A', .{ .now_ms = 4_500, .paste_active = false, .cancel_pending = false, .escape_timeout_ms = 30 });
        try std.testing.expectEqual(input_action.Action.cursor_up, up.event.?.action.action);
    }
    {
        var decoder = Decoder{};
        _ = decoder.feed(0x1b, .{ .now_ms = 5_000, .paste_active = false, .cancel_pending = false, .paste_marker_no_idle_timeout = true, .escape_timeout_ms = 30 });
        for ("[?5522;2$y") |byte| {
            const ing = decoder.feed(byte, .{ .now_ms = 5_500, .paste_active = false, .cancel_pending = false, .paste_marker_no_idle_timeout = true, .escape_timeout_ms = 30 });
            if (ing.event) |ev| try std.testing.expectEqual(input_action.Action.ignore, ev.action.action);
        }
    }

    // 6. Split OSC on a decision surface (`\x1b` + 500 ms + `]5522;...`) enters control string, never raw keys.
    {
        var decoder = Decoder{};
        const decision_ctx = input_action.TerminalDecodeContext{
            .now_ms = 6_500,
            .paste_active = false,
            .cancel_pending = false,
            .orphan_control_string = true,
            .paste_marker_no_idle_timeout = true,
            .escape_timeout_ms = 30,
        };
        _ = decoder.feed(0x1b, .{
            .now_ms = 6_000,
            .paste_active = false,
            .cancel_pending = false,
            .orphan_control_string = true,
            .paste_marker_no_idle_timeout = true,
            .escape_timeout_ms = 30,
        });
        for ("]5522;a") |byte| {
            const ing = decoder.feed(byte, decision_ctx);
            try std.testing.expect(ing.event == null);
        }
    }

    // 7. Deferred handoff from theme_monitor after 75 ms (`now_ms = 7_075`,
    //    `escape_arrival_ms = 7_000`): quiet flush keeps the full 30 ms decoder
    //    window (until 7_105) so a 100 ms split arrow still pairs, while a
    //    non-introducer `/` at 7_080 expires immediately by `escape_arrival_ms`.
    {
        var decoder = Decoder{};
        _ = decoder.feed(0x1b, .{
            .now_ms = 7_075,
            .escape_arrival_ms = 7_000,
            .paste_active = false,
            .cancel_pending = false,
            .escape_timeout_ms = 30,
        });
        try std.testing.expect(!decoder.flushDueWithPolicy(7_075, 30, false));
        try std.testing.expect(!decoder.flushDueWithPolicy(7_100, 30, false));
        try std.testing.expect(decoder.flushDueWithPolicy(7_105, 30, false));
        try std.testing.expect(decoder.feed('[', .{
            .now_ms = 7_100,
            .paste_active = false,
            .cancel_pending = false,
            .escape_timeout_ms = 30,
        }).event == null);
        const left = decoder.feed('D', .{
            .now_ms = 7_100,
            .paste_active = false,
            .cancel_pending = false,
            .escape_timeout_ms = 30,
        });
        try std.testing.expectEqual(input_action.Action.cursor_left, left.event.?.action.action);
    }
    {
        var decoder = Decoder{};
        _ = decoder.feed(0x1b, .{
            .now_ms = 7_075,
            .escape_arrival_ms = 7_000,
            .paste_active = false,
            .cancel_pending = false,
            .escape_timeout_ms = 30,
        });
        const expired = decoder.feed('/', .{
            .now_ms = 7_080,
            .paste_active = false,
            .cancel_pending = false,
            .escape_timeout_ms = 30,
        });
        try std.testing.expectEqual(input_action.Action.escape, expired.event.?.action.action);
        try std.testing.expectEqual(@as(?u8, '/'), expired.replay_byte_after_routing);
    }
}

const LateMarkerCollector = struct {
    saw_paste_start: bool = false,
    saw_escape: bool = false,
    saw_raw_cr: bool = false,
    raw: [96]u8 = undefined,
    raw_len: usize = 0,
    paste: [96]u8 = undefined,
    paste_len: usize = 0,

    fn pushRaw(self: *LateMarkerCollector, byte: u8) void {
        if (byte == '\r') self.saw_raw_cr = true;
        if (self.raw_len < self.raw.len) {
            self.raw[self.raw_len] = byte;
            self.raw_len += 1;
        }
    }

    fn drain(
        self: *LateMarkerCollector,
        decoder: *Decoder,
        first: input_action.TerminalInputIngress,
        now_ms: i64,
        paste_active: bool,
    ) !void {
        var ingress = first;
        var guard: usize = 0;
        while (true) {
            if (ingress.event) |event| switch (event) {
                .raw => |raw| self.pushRaw(raw.byte),
                .action => |act| {
                    if (act.action == .paste_start) self.saw_paste_start = true;
                    if (act.action == .escape) self.saw_escape = true;
                },
                .paste_byte => |byte| {
                    if (self.paste_len < self.paste.len) {
                        self.paste[self.paste_len] = byte;
                        self.paste_len += 1;
                    }
                },
            };
            const replay = ingress.replay_byte_after_routing orelse return;
            guard += 1;
            try std.testing.expect(guard <= 32);
            ingress = decoder.feedReplay(replay, .{
                .now_ms = now_ms,
                .paste_active = paste_active,
                .cancel_pending = false,
            });
        }
    }
};

test "split paste start marker rest split again at any delay frames the paste and leaks no raw CR" {
    const marker = "\x1b[200~";
    const delays = [_]i64{ 1_000, 7_000, 60_000 };
    const gaps = [_]i64{ 40, 1_500, 7_000 };

    const runCase = struct {
        fn run(
            head: []const u8,
            pieces: []const []const u8,
            piece_gaps: []const i64,
            delay: i64,
            closed_decision: bool,
        ) !void {
            const expected_body = "hello\rworld";
            var decoder = Decoder{};
            var collector = LateMarkerCollector{};
            var now_ms: i64 = 100;
            const timeout_ms: i64 = 30;
            const start_ctx: input_action.TerminalDecodeContext = .{
                .now_ms = now_ms,
                .paste_active = false,
                .cancel_pending = false,
                .paste_marker_no_idle_timeout = closed_decision,
            };
            for (head) |byte| {
                try collector.drain(&decoder, decoder.feed(byte, start_ctx), now_ms, false);
            }
            const digits = head.len >= 3;
            if (closed_decision) {
                if (head.len == 1) {
                    now_ms += timeout_ms;
                    try collector.drain(
                        &decoder,
                        decoder.flushWithOrphans(now_ms, timeout_ms, false, false, false, false, true),
                        now_ms,
                        false,
                    );
                    decoder.clearPasteMarkerNoIdleTimeout();
                } else {
                    decoder.clearPasteMarkerNoIdleTimeout();
                    now_ms += if (digits) paste_framing.paste_stall_ms else timeout_ms;
                    try collector.drain(&decoder, decoder.flushWithOrphans(now_ms, timeout_ms, false, false, false, false, false), now_ms, false);
                }
            } else {
                now_ms += if (digits) paste_framing.paste_stall_ms else timeout_ms;
                try collector.drain(&decoder, decoder.flushWithOrphans(now_ms, timeout_ms, false, false, false, false, false), now_ms, false);
            }
            try std.testing.expect(decoder.late_marker.next != null);
            now_ms += delay;
            for (pieces, 0..) |piece, index| {
                if (index > 0) {
                    now_ms += piece_gaps[index - 1];
                    try collector.drain(&decoder, decoder.flushWithOrphans(now_ms, timeout_ms, false, false, false, false, false), now_ms, false);
                }
                for (piece) |byte| {
                    try collector.drain(
                        &decoder,
                        decoder.feed(byte, .{
                            .now_ms = now_ms,
                            .paste_active = false,
                            .cancel_pending = false,
                        }),
                        now_ms,
                        false,
                    );
                }
            }
            try std.testing.expect(collector.saw_paste_start);
            try std.testing.expect(!decoder.hasPending());
            const no_stray = pieces.len == 1 or (pieces.len == 2 and delay == 1_000 and piece_gaps[0] == 40);
            if (no_stray) try std.testing.expectEqual(@as(usize, 0), collector.raw_len);
            const paste_now = collector.saw_paste_start;
            for (expected_body) |byte| {
                try collector.drain(
                    &decoder,
                    decoder.feed(byte, .{
                        .now_ms = now_ms,
                        .paste_active = paste_now,
                        .cancel_pending = false,
                    }),
                    now_ms,
                    paste_now,
                );
            }
            try std.testing.expect(!collector.saw_raw_cr);
            try std.testing.expectEqualStrings(expected_body, collector.paste[0..collector.paste_len]);
        }
    }.run;

    for ([_]bool{ false, true }) |closed_decision| {
        for (1..marker.len) |split| {
            const head = marker[0..split];
            const rest = marker[split..];
            for (delays) |delay| {
                errdefer std.log.err("closed={} split={d} delay={d}", .{ closed_decision, split, delay });
                const single = [_][]const u8{rest};
                try runCase(head, &single, &.{}, delay, closed_decision);
                for (1..rest.len) |first_cut| {
                    const pair = [_][]const u8{ rest[0..first_cut], rest[first_cut..] };
                    for (gaps) |gap| {
                        const one_gap = [_]i64{gap};
                        errdefer std.log.err(
                            "closed={} split={d} delay={d} cut={d} gap={d}",
                            .{ closed_decision, split, delay, first_cut, gap },
                        );
                        try runCase(head, &pair, &one_gap, delay, closed_decision);
                    }
                    for (first_cut + 1..rest.len) |second_cut| {
                        const triple = [_][]const u8{
                            rest[0..first_cut],
                            rest[first_cut..second_cut],
                            rest[second_cut..],
                        };
                        for (gaps) |first_gap| {
                            for (gaps) |second_gap| {
                                const two_gaps = [_]i64{ first_gap, second_gap };
                                errdefer std.log.err(
                                    "closed={} split={d} delay={d} cuts={d},{d} gaps={d},{d}",
                                    .{ closed_decision, split, delay, first_cut, second_cut, first_gap, second_gap },
                                );
                                try runCase(head, &triple, &two_gaps, delay, closed_decision);
                            }
                        }
                    }
                }
            }
        }
    }
}

test "a bare Esc then a typed '[' after seven seconds shows within the short hold" {
    for ([_]bool{ false, true }) |closed_decision| {
        errdefer std.log.err("closed={}", .{closed_decision});
        var decoder = Decoder{};
        var collector = LateMarkerCollector{};
        const timeout_ms: i64 = 30;
        var now_ms: i64 = 100;
        try collector.drain(
            &decoder,
            decoder.feed(0x1b, .{
                .now_ms = now_ms,
                .paste_active = false,
                .cancel_pending = false,
                .paste_marker_no_idle_timeout = closed_decision,
            }),
            now_ms,
            false,
        );
        now_ms += timeout_ms;
        try collector.drain(
            &decoder,
            if (closed_decision)
                decoder.flushWithOrphans(now_ms, timeout_ms, false, false, false, false, true)
            else
                decoder.flushWithOrphans(now_ms, timeout_ms, false, false, false, false, false),
            now_ms,
            false,
        );
        if (closed_decision) decoder.clearPasteMarkerNoIdleTimeout();
        try std.testing.expect(collector.saw_escape);

        now_ms += 7_000;
        const bracket = decoder.feed('[', .{
            .now_ms = now_ms,
            .paste_active = false,
            .cancel_pending = false,
        });
        try std.testing.expect(bracket.event == null);
        try std.testing.expect(decoder.late_marker.holds());
        try std.testing.expect(!decoder.flushDueWithPolicy(now_ms + 30 - 1, timeout_ms, false));
        try std.testing.expect(decoder.flushDueWithPolicy(now_ms + 30, timeout_ms, false));
        now_ms += 30;
        try collector.drain(&decoder, decoder.flushWithOrphans(now_ms, timeout_ms, false, false, false, false, false), now_ms, false);
        try std.testing.expectEqualStrings("[", collector.raw[0..collector.raw_len]);
        try std.testing.expect(!decoder.hasPending());
    }
}

test "Esc, '[' with a pause, then typing after the short hold keeps every key" {
    for ([_]bool{ false, true }) |closed_decision| {
        errdefer std.log.err("closed={}", .{closed_decision});
        var decoder = Decoder{};
        var collector = LateMarkerCollector{};
        const timeout_ms: i64 = 30;
        var now_ms: i64 = 100;
        try collector.drain(
            &decoder,
            decoder.feed(0x1b, .{
                .now_ms = now_ms,
                .paste_active = false,
                .cancel_pending = false,
                .paste_marker_no_idle_timeout = closed_decision,
            }),
            now_ms,
            false,
        );
        now_ms += timeout_ms;
        try collector.drain(
            &decoder,
            if (closed_decision)
                decoder.flushWithOrphans(now_ms, timeout_ms, false, false, false, false, true)
            else
                decoder.flushWithOrphans(now_ms, timeout_ms, false, false, false, false, false),
            now_ms,
            false,
        );
        if (closed_decision) decoder.clearPasteMarkerNoIdleTimeout();

        now_ms += 7_000;
        try collector.drain(
            &decoder,
            decoder.feed('[', .{
                .now_ms = now_ms,
                .paste_active = false,
                .cancel_pending = false,
            }),
            now_ms,
            false,
        );
        now_ms += 40;
        try collector.drain(&decoder, decoder.flushWithOrphans(now_ms, timeout_ms, false, false, false, false, false), now_ms, false);
        try std.testing.expectEqualStrings("[", collector.raw[0..collector.raw_len]);
        for ("abc") |byte| {
            try collector.drain(
                &decoder,
                decoder.feed(byte, .{
                    .now_ms = now_ms,
                    .paste_active = false,
                    .cancel_pending = false,
                }),
                now_ms,
                false,
            );
        }
        try std.testing.expectEqualStrings("[abc", collector.raw[0..collector.raw_len]);
        try std.testing.expect(decoder.late_marker.next == null);
        try std.testing.expect(!decoder.hasPending());
    }
}

test "Esc, timed-out '[', then 200~ frames a paste, and arrows, Alt+[, Esc Esc still work" {
    const timeout_ms: i64 = 30;
    const reopenAfterBracket = struct {
        fn run(decoder: *Decoder) !i64 {
            var collector = LateMarkerCollector{};
            var now_ms: i64 = 100;
            try collector.drain(
                decoder,
                decoder.feed(0x1b, .{
                    .now_ms = now_ms,
                    .paste_active = false,
                    .cancel_pending = false,
                }),
                now_ms,
                false,
            );
            now_ms += timeout_ms;
            try collector.drain(decoder, decoder.flushWithOrphans(now_ms, timeout_ms, false, false, false, false, false), now_ms, false);
            now_ms += 7_000;
            try collector.drain(
                decoder,
                decoder.feed('[', .{
                    .now_ms = now_ms,
                    .paste_active = false,
                    .cancel_pending = false,
                }),
                now_ms,
                false,
            );
            now_ms += 40;
            try collector.drain(decoder, decoder.flushWithOrphans(now_ms, timeout_ms, false, false, false, false, false), now_ms, false);
            try std.testing.expectEqualStrings("[", collector.raw[0..collector.raw_len]);
            return now_ms;
        }
    }.run;

    {
        var decoder = Decoder{};
        const now_ms = try reopenAfterBracket(&decoder);
        var collector = LateMarkerCollector{};
        for ("200~") |byte| {
            try collector.drain(
                &decoder,
                decoder.feed(byte, .{
                    .now_ms = now_ms,
                    .paste_active = false,
                    .cancel_pending = false,
                }),
                now_ms,
                false,
            );
        }
        try std.testing.expect(collector.saw_paste_start);
    }
    {
        var decoder = Decoder{};
        const now_ms = try reopenAfterBracket(&decoder);
        const down = feedSequence(&decoder, "\x1b[B", .{
            .now_ms = now_ms,
            .paste_active = false,
            .cancel_pending = false,
        });
        try std.testing.expectEqual(input_action.Action.cursor_down, down.event.?.action.action);
    }
    {
        var decoder = Decoder{};
        const now_ms = try reopenAfterBracket(&decoder);
        const alt_bracket = feedSequence(&decoder, "\x1b[91;3u", .{
            .now_ms = now_ms,
            .paste_active = false,
            .cancel_pending = false,
        });
        try expectChord("alt+[", alt_bracket.chord);
    }
    {
        var decoder = Decoder{};
        const now_ms = try reopenAfterBracket(&decoder);
        var collector = LateMarkerCollector{};
        const ctx: input_action.TerminalDecodeContext = .{
            .now_ms = now_ms,
            .paste_active = false,
            .cancel_pending = false,
        };
        try collector.drain(&decoder, decoder.feed(0x1b, ctx), now_ms, false);
        try collector.drain(&decoder, decoder.feed(0x1b, ctx), now_ms, false);
        try collector.drain(&decoder, decoder.flushWithOrphans(now_ms + timeout_ms, timeout_ms, false, false, false, false, false), now_ms + timeout_ms, false);
        try std.testing.expect(collector.saw_escape);
    }
}

test "empty BEL-terminated OSC replays only BEL without reading uninitialized buffer" {
    for ([_]bool{ false, true }) |from_reply_hold| {
        var decoder = Decoder{};
        const ctx: input_action.TerminalDecodeContext = .{
            .now_ms = 10,
            .paste_active = false,
            .cancel_pending = false,
            .from_reply_hold = from_reply_hold,
        };
        _ = decoder.feed(0x1b, ctx);
        _ = decoder.feed(']', ctx);
        const ingress = decoder.feed(0x07, ctx);
        try std.testing.expectEqual(@as(?u8, 0x07), ingress.replay_byte_after_routing);
        try std.testing.expectEqual(from_reply_hold, ingress.replay_byte_untrusted);
        try std.testing.expect(!decoder.hasPending());
        if (from_reply_hold) {
            try std.testing.expect(ingress.chord == null);
        } else {
            try expectChord("alt+]", ingress.chord);
        }

        const replayed = decoder.feedReplay(0x07, .{
            .now_ms = 10,
            .paste_active = false,
            .cancel_pending = false,
            .from_reply_hold = ingress.replay_byte_untrusted,
        });
        try std.testing.expect(replayed.replay_byte_after_routing == null);
        try std.testing.expect(!decoder.hasPending());
    }
    // Non-empty non-numeric BEL-terminated OSC still replays its buffered byte then BEL.
    var decoder = Decoder{};
    const ctx: input_action.TerminalDecodeContext = .{ .now_ms = 10, .paste_active = false, .cancel_pending = false };
    _ = decoder.feed(0x1b, ctx);
    _ = decoder.feed(']', ctx);
    _ = decoder.feed('x', ctx);
    const first = decoder.feed(0x07, ctx);
    try std.testing.expectEqual(@as(?u8, 'x'), first.replay_byte_after_routing);
    try std.testing.expect(first.replay_byte_untrusted);
    const second = decoder.feedReplay('x', .{ .now_ms = 10, .paste_active = false, .cancel_pending = false, .from_reply_hold = true });
    try std.testing.expectEqual(@as(?u8, 0x07), second.replay_byte_after_routing);
    try std.testing.expect(!second.replay_byte_untrusted);
}

test "random interleaved OSC sequences with empty BEL termination never emit stray bytes" {
    var prng = std.Random.DefaultPrng.init(0x5eed_1601);
    const rand = prng.random();
    const tokens = [_][]const u8{
        "\x1b]\x07",
        "\x1b]11;rgb:1111/2222/3333\x1b\\",
        "\x1b]0;title\x07",
        "\x1b]ab\x07",
        "\x1b]Z\x1b\\",
        "\x1b[?1;1R",
        "ok",
    };
    for (0..128) |_| {
        var decoder = Decoder{};
        var raw_out: [256]u8 = undefined;
        var raw_len: usize = 0;
        var action_fired = false;
        var now_ms: i64 = 1;
        const n = rand.uintLessThan(usize, 6) + 1;
        for (0..n) |_| {
            const tok = if (rand.uintLessThan(u8, 4) == 0) "\x1b]\x07" else tokens[rand.uintLessThan(usize, tokens.len)];
            for (tok) |b| {
                const ing = decoder.feed(b, .{ .now_ms = now_ms, .paste_active = false, .cancel_pending = false });
                try drainDecoderIngress(&decoder, ing, now_ms, &raw_out, &raw_len, &action_fired);
                if (rand.boolean()) now_ms += 1;
            }
            if (rand.boolean()) {
                now_ms += 40;
                const fl = decoder.flushWithOrphans(now_ms, 30, false, false, false, false, false);
                try drainDecoderIngress(&decoder, fl, now_ms, &raw_out, &raw_len, &action_fired);
            }
        }
        try std.testing.expect(std.mem.findScalar(u8, raw_out[0..raw_len], 0xaa) == null);
    }
}

test "double-Esc replays all 22 bare-escape controls and unmapped controls in order" {
    const H = struct {
        fn check(byte: u8, escape_timeout_ms: ?i64, gap_ms: i64) !void {
            errdefer std.log.err("byte=0x{x:0>2} timeout={any} gap={d}", .{ byte, escape_timeout_ms, gap_ms });
            var decoder = Decoder{};
            _ = decoder.feed(0x1b, .{ .now_ms = 100, .paste_active = false, .cancel_pending = false, .escape_timeout_ms = escape_timeout_ms });
            _ = decoder.feed(0x1b, .{ .now_ms = 105, .paste_active = false, .cancel_pending = false, .escape_timeout_ms = escape_timeout_ms });
            const ctx: input_action.TerminalDecodeContext = .{
                .now_ms = 105 + gap_ms,
                .paste_active = false,
                .cancel_pending = false,
                .escape_timeout_ms = escape_timeout_ms,
            };
            const first = decoder.feed(byte, ctx);
            try std.testing.expectEqual(input_action.Action.escape, first.event.?.action.action);
            try std.testing.expectEqual(@as(?u8, 0x1b), first.replay_byte_after_routing);
            try std.testing.expect(first.chord == null);

            const second = decoder.feedReplay(0x1b, ctx);
            try std.testing.expectEqual(input_action.Action.escape, second.event.?.action.action);
            try std.testing.expectEqual(@as(?u8, byte), second.replay_byte_after_routing);
            try std.testing.expect(second.chord == null);

            const third = decoder.feedReplay(byte, ctx);
            try std.testing.expect(third.replay_byte_after_routing == null);
            try std.testing.expect(third.chord == null);
            if (escape_parser.controlByteFeatureAction(byte)) |feature| {
                try std.testing.expectEqual(feature, third.event.?.action.action);
            } else {
                try std.testing.expectEqual(byte, third.event.?.raw.byte);
            }
            try std.testing.expect(!decoder.hasPending());
            try std.testing.expectEqual(@as(u8, 0), decoder.stage);
            try std.testing.expect(!decoder.pending_double_escape);
            try std.testing.expect(decoder.pending_double_escape_then == null);
        }
    };

    var count: usize = 0;
    for (0..256) |raw| {
        const byte: u8 = @intCast(raw);
        if (!shouldReplayControlAfterBareEscape(byte)) continue;
        count += 1;
        try H.check(byte, 30, 29);
        try H.check(byte, null, 1);
    }
    try std.testing.expectEqual(@as(usize, 22), count);

    for ([_]u8{ 0x00, 0x09, 0x0d, 0x12, 0x1a }) |byte| {
        try std.testing.expect(!shouldReplayControlAfterBareEscape(byte));
        try H.check(byte, 30, 29);
        try H.check(byte, null, 1);
    }
}

test "double-Esc replays unbound printables, UTF-8 sequences, and handles C1 bytes safely" {
    for ([_]?i64{ 30, null }) |timeout_ms| {
        const t3: i64 = if (timeout_ms != null) 134 else 106;
        const c1: input_action.TerminalDecodeContext = .{ .now_ms = 100, .paste_active = false, .cancel_pending = false, .escape_timeout_ms = timeout_ms };
        const c2: input_action.TerminalDecodeContext = .{ .now_ms = 105, .paste_active = false, .cancel_pending = false, .escape_timeout_ms = timeout_ms };
        const c3: input_action.TerminalDecodeContext = .{ .now_ms = t3, .paste_active = false, .cancel_pending = false, .escape_timeout_ms = timeout_ms };

        for ([_]u8{ 'x', '/', 'a', '1' }) |byte| {
            var decoder = Decoder{};
            _ = decoder.feed(0x1b, c1);
            _ = decoder.feed(0x1b, c2);
            const first = decoder.feed(byte, c3);
            try std.testing.expectEqual(input_action.Action.escape, first.event.?.action.action);
            try std.testing.expectEqual(@as(?u8, 0x1b), first.replay_byte_after_routing);
            const second = decoder.feedReplay(0x1b, c3);
            try std.testing.expectEqual(input_action.Action.escape, second.event.?.action.action);
            try std.testing.expectEqual(@as(?u8, byte), second.replay_byte_after_routing);
            const third = decoder.feedReplay(byte, c3);
            try std.testing.expectEqual(byte, third.event.?.raw.byte);
            try std.testing.expect(!third.event.?.raw.from_control_string_replay);
            try std.testing.expect(third.chord == null);
            try std.testing.expect(!decoder.hasPending());
        }

        // UTF-8 "é" (0xc3 0xa9): lead replays trusted and keeps continuation tracking intact.
        {
            var decoder = Decoder{};
            _ = decoder.feed(0x1b, c1);
            _ = decoder.feed(0x1b, c2);
            const first = decoder.feed(0xc3, c3);
            try std.testing.expectEqual(input_action.Action.escape, first.event.?.action.action);
            try std.testing.expectEqual(@as(?u8, 0x1b), first.replay_byte_after_routing);
            const second = decoder.feedReplay(0x1b, c3);
            try std.testing.expectEqual(input_action.Action.escape, second.event.?.action.action);
            try std.testing.expectEqual(@as(?u8, 0xc3), second.replay_byte_after_routing);
            const lead = decoder.feedReplay(0xc3, c3);
            try std.testing.expectEqual(@as(u8, 0xc3), lead.event.?.raw.byte);
            try std.testing.expect(!lead.event.?.raw.from_control_string_replay);
            try std.testing.expectEqual(@as(u8, 1), decoder.utf8_continuations_remaining);
            const cont = decoder.feed(0xa9, c3);
            try std.testing.expectEqual(@as(u8, 0xa9), cont.event.?.raw.byte);
            try std.testing.expect(!cont.event.?.raw.from_control_string_replay);
            try std.testing.expectEqual(@as(u8, 0), decoder.utf8_continuations_remaining);
        }

        // Bare C1 bytes (0x80, 0x9b, 0x9f): two trusted Escapes, then C1 replays untrusted (and is discarded on decision surface).
        for ([_]u8{ 0x80, 0x9b, 0x9f }) |byte| {
            var decoder = Decoder{};
            _ = decoder.feed(0x1b, c1);
            _ = decoder.feed(0x1b, c2);
            const first = decoder.feed(byte, c3);
            try std.testing.expectEqual(input_action.Action.escape, first.event.?.action.action);
            const second = decoder.feedReplay(0x1b, c3);
            try std.testing.expectEqual(input_action.Action.escape, second.event.?.action.action);
            const third = decoder.feedReplay(byte, c3);
            try std.testing.expectEqual(byte, third.event.?.raw.byte);
            try std.testing.expect(third.event.?.raw.from_control_string_replay);
            try std.testing.expect(third.chord == null);

            var ds_decoder = Decoder{};
            var dc1 = c1;
            var dc2 = c2;
            var dc3 = c3;
            dc1.decision_surface_focused = true;
            dc2.decision_surface_focused = true;
            dc3.decision_surface_focused = true;
            _ = ds_decoder.feed(0x1b, dc1);
            _ = ds_decoder.feed(0x1b, dc2);
            const df = ds_decoder.feed(byte, dc3);
            try std.testing.expectEqual(input_action.Action.escape, df.event.?.action.action);
            const ds = ds_decoder.feedReplay(0x1b, dc3);
            try std.testing.expectEqual(input_action.Action.escape, ds.event.?.action.action);
            const dt = ds_decoder.feedReplay(byte, dc3);
            try std.testing.expectEqual(input_action.Action.ignore, dt.event.?.action.action);
            try std.testing.expect(dt.event.?.action.from_control_string_replay);
            try std.testing.expectEqual(input_action.TerminalInputIngress.Discarded.all, dt.discarded);
        }
    }
}

test "double-Esc replays all 8 legacy Alt-mapped bytes raw without Alt mutation" {
    const Case = struct { byte: u8, single_action: input_action.Action };
    const cases = [_]Case{
        .{ .byte = 'b', .single_action = .word_left },
        .{ .byte = 'f', .single_action = .word_right },
        .{ .byte = 'd', .single_action = .{ .composer_shortcut = .delete_word_right } },
        .{ .byte = 'o', .single_action = .ignore },
        .{ .byte = '\r', .single_action = .insert_newline },
        .{ .byte = '\n', .single_action = .insert_newline },
        .{ .byte = 0x7f, .single_action = .delete_word_left },
        .{ .byte = 0x08, .single_action = .delete_word_left },
    };

    for (cases) |c| {
        // Single Esc keeps its legacy Alt mapping within timeout.
        var single = Decoder{};
        _ = single.feed(0x1b, .{ .now_ms = 10, .paste_active = false, .cancel_pending = false, .escape_timeout_ms = 30 });
        const single_ev = single.feed(c.byte, .{ .now_ms = 39, .paste_active = false, .cancel_pending = false, .escape_timeout_ms = 30 });
        try std.testing.expectEqual(c.single_action, single_ev.event.?.action.action);
        try std.testing.expect(single_ev.replay_byte_after_routing == null);

        // Double Esc emits two Escapes then replays the raw byte without Alt mutation.
        for ([_]?i64{ 30, null }) |timeout_ms| {
            const t3: i64 = if (timeout_ms != null) 39 else 11;
            var decoder = Decoder{};
            _ = decoder.feed(0x1b, .{ .now_ms = 5, .paste_active = false, .cancel_pending = false, .escape_timeout_ms = timeout_ms });
            _ = decoder.feed(0x1b, .{ .now_ms = 10, .paste_active = false, .cancel_pending = false, .escape_timeout_ms = timeout_ms });
            const ctx: input_action.TerminalDecodeContext = .{ .now_ms = t3, .paste_active = false, .cancel_pending = false, .escape_timeout_ms = timeout_ms };
            const first = decoder.feed(c.byte, ctx);
            try std.testing.expectEqual(input_action.Action.escape, first.event.?.action.action);
            try std.testing.expectEqual(@as(?u8, 0x1b), first.replay_byte_after_routing);
            const second = decoder.feedReplay(0x1b, ctx);
            try std.testing.expectEqual(input_action.Action.escape, second.event.?.action.action);
            try std.testing.expectEqual(@as(?u8, c.byte), second.replay_byte_after_routing);
            const third = decoder.feedReplay(c.byte, ctx);
            try std.testing.expect(third.event.? == .raw);
            try std.testing.expectEqual(c.byte, third.event.?.raw.byte);
            try std.testing.expect(third.chord == null);
            try std.testing.expect(!decoder.hasPending());
        }
    }
}

test "double-Esc keeps all 7 escape-sequence introducers and sequences intact" {
    const introducers = [_]u8{ '[', 'O', ']', 'P', '_', '^', 'X' };
    var count: usize = 0;
    for (0..256) |raw| {
        if (escape_parser.isEscapeSequenceIntroducerByte(@intCast(raw))) count += 1;
    }
    try std.testing.expectEqual(introducers.len, count);

    for (introducers) |intro| {
        try std.testing.expect(escape_parser.isEscapeSequenceIntroducerByte(intro));
        for ([_]struct { timeout: ?i64, gap: i64 }{
            .{ .timeout = 30, .gap = 10 },
            .{ .timeout = 30, .gap = 100 },
            .{ .timeout = null, .gap = 1 },
        }) |cfg| {
            var decoder = Decoder{};
            _ = decoder.feed(0x1b, .{ .now_ms = 100, .paste_active = false, .cancel_pending = false, .escape_timeout_ms = cfg.timeout });
            _ = decoder.feed(0x1b, .{ .now_ms = 105, .paste_active = false, .cancel_pending = false, .escape_timeout_ms = cfg.timeout });
            const ing = decoder.feed(intro, .{ .now_ms = 105 + cfg.gap, .paste_active = false, .cancel_pending = false, .escape_timeout_ms = cfg.timeout });
            try std.testing.expect(ing.event == null);
            try std.testing.expect(ing.replay_byte_after_routing == null);
            try std.testing.expect(!decoder.pending_double_escape);
            try std.testing.expect(decoder.hasPending());
        }
    }

    const H = struct {
        fn runNoEscape(bytes: []const u8) !?input_action.Action {
            var decoder = Decoder{};
            var last: ?input_action.Action = null;
            const ctx: input_action.TerminalDecodeContext = .{ .now_ms = 10, .paste_active = false, .cancel_pending = false, .escape_timeout_ms = 30 };
            for (bytes) |b| {
                const ing = decoder.feed(b, ctx);
                try std.testing.expect(ing.replay_byte_after_routing == null);
                if (ing.event) |ev| {
                    try std.testing.expect(ev == .action);
                    try std.testing.expect(ev.action.action != .escape);
                    last = ev.action.action;
                }
            }
            try std.testing.expect(!decoder.hasPending());
            return last;
        }
    };

    const opt_left = (try H.runNoEscape("\x1b\x1b[D")).?;
    try std.testing.expectEqual(input_action.MoveKind.word_left, opt_left.composer_shortcut.move.kind);
    const opt_right = (try H.runNoEscape("\x1b\x1b[C")).?;
    try std.testing.expectEqual(input_action.MoveKind.word_right, opt_right.composer_shortcut.move.kind);
    const ss3_left = (try H.runNoEscape("\x1b\x1bOD")).?;
    try std.testing.expectEqual(input_action.MoveKind.word_left, ss3_left.composer_shortcut.move.kind);
    try std.testing.expectEqual(input_action.Action.paste_start, (try H.runNoEscape("\x1b\x1b[200~")).?);

    {
        var decoder = Decoder{};
        const ctx: input_action.TerminalDecodeContext = .{ .now_ms = 10, .paste_active = false, .cancel_pending = false, .escape_timeout_ms = 30 };
        const ing = feedSequence(&decoder, "\x1b\x1b[102;5u", ctx);
        try std.testing.expect(ing.event.? == .action);
        try std.testing.expect(ing.event.?.action.action != .escape);
        try std.testing.expect(ing.chord == null);
        try std.testing.expect(!decoder.hasPending());
    }

    for ([_][]const u8{
        "\x1b\x1b]0;title\x07",
        "\x1b\x1bPqdata\x1b\\",
        "\x1b\x1b_Gi=1;OK\x1b\\",
        "\x1b\x1b^pm\x1b\\",
        "\x1b\x1bXsos\x1b\\",
    }) |seq| {
        const last = try H.runNoEscape(seq);
        if (last) |act| try std.testing.expectEqual(input_action.Action.ignore, act);
    }
}

test "double-Esc handles three or more consecutive Esc bytes across bursts and timeout" {
    // 1. `\x1b\x1b\x1b` emits oldest .escape and keeps 2 pending.
    {
        var decoder = Decoder{};
        const ctx: input_action.TerminalDecodeContext = .{ .now_ms = 100, .paste_active = false, .cancel_pending = false, .escape_timeout_ms = 30 };
        try std.testing.expect(decoder.feed(0x1b, ctx).event == null);
        try std.testing.expect(decoder.feed(0x1b, ctx).event == null);
        const third = decoder.feed(0x1b, ctx);
        try std.testing.expectEqual(input_action.Action.escape, third.event.?.action.action);
        try std.testing.expect(third.replay_byte_after_routing == null);
        try std.testing.expect(escape_parser.isDoubleBareEscapeStage(decoder.stage));
        try std.testing.expect(decoder.hasPending());
    }

    // 2. `\x1b\x1b\x1b[D` -> .escape + Option+Left.
    {
        var decoder = Decoder{};
        const ctx: input_action.TerminalDecodeContext = .{ .now_ms = 100, .paste_active = false, .cancel_pending = false, .escape_timeout_ms = 30 };
        _ = decoder.feed(0x1b, ctx);
        _ = decoder.feed(0x1b, ctx);
        try std.testing.expectEqual(input_action.Action.escape, decoder.feed(0x1b, ctx).event.?.action.action);
        try std.testing.expect(decoder.feed('[', ctx).event == null);
        const arrow = decoder.feed('D', ctx);
        try std.testing.expectEqual(input_action.MoveKind.word_left, arrow.event.?.action.action.composer_shortcut.move.kind);
        try std.testing.expect(!decoder.hasPending());
    }

    // 3. `\x1b\x1b\x1b` + 'x' -> 3 .escapes + raw 'x' (preserving per-Esc provenance).
    {
        var decoder = Decoder{};
        const base: input_action.TerminalDecodeContext = .{ .now_ms = 100, .paste_active = false, .cancel_pending = false, .escape_timeout_ms = 30 };
        var u_ctx = base;
        u_ctx.from_reply_hold = true;
        _ = decoder.feed(0x1b, u_ctx); // esc1 untrusted
        _ = decoder.feed(0x1b, base); // esc2 trusted
        const e1 = decoder.feed(0x1b, u_ctx); // esc3 untrusted -> emits esc1
        try std.testing.expectEqual(input_action.Action.escape, e1.event.?.action.action);
        try std.testing.expect(e1.event.?.action.from_control_string_replay);

        const e2 = decoder.feed('x', base);
        try std.testing.expectEqual(input_action.Action.escape, e2.event.?.action.action);
        try std.testing.expect(!e2.event.?.action.from_control_string_replay);
        try std.testing.expectEqual(@as(?u8, 0x1b), e2.replay_byte_after_routing);
        try std.testing.expect(e2.replay_byte_untrusted);

        const e3 = decoder.feedReplay(0x1b, u_ctx);
        try std.testing.expectEqual(input_action.Action.escape, e3.event.?.action.action);
        try std.testing.expect(e3.event.?.action.from_control_string_replay);
        try std.testing.expectEqual(@as(?u8, 'x'), e3.replay_byte_after_routing);
        try std.testing.expect(!e3.replay_byte_untrusted);

        const x = decoder.feedReplay('x', base);
        try std.testing.expectEqual(@as(u8, 'x'), x.event.?.raw.byte);
        try std.testing.expect(!x.event.?.raw.from_control_string_replay);
        try std.testing.expect(!decoder.hasPending());
    }

    // 4. `\x1b\x1b` + 30 ms + `0x1b` -> 2 .escapes + 3rd `0x1b` pending (single bare Esc).
    {
        var decoder = Decoder{};
        _ = decoder.feed(0x1b, .{ .now_ms = 100, .paste_active = false, .cancel_pending = false, .escape_timeout_ms = 30 });
        _ = decoder.feed(0x1b, .{ .now_ms = 105, .paste_active = false, .cancel_pending = false, .escape_timeout_ms = 30 });
        const late_ctx: input_action.TerminalDecodeContext = .{ .now_ms = 135, .paste_active = false, .cancel_pending = false, .escape_timeout_ms = 30 };
        const e1 = decoder.feed(0x1b, late_ctx);
        try std.testing.expectEqual(input_action.Action.escape, e1.event.?.action.action);
        try std.testing.expectEqual(@as(?u8, 0x1b), e1.replay_byte_after_routing);
        const e2 = decoder.feedReplay(0x1b, late_ctx);
        try std.testing.expectEqual(input_action.Action.escape, e2.event.?.action.action);
        try std.testing.expectEqual(@as(?u8, 0x1b), e2.replay_byte_after_routing);
        const p3 = decoder.feedReplay(0x1b, late_ctx);
        try std.testing.expect(p3.event == null);
        try std.testing.expect(p3.replay_byte_after_routing == null);
        try std.testing.expectEqual(@as(u8, 1), decoder.stage);
        try std.testing.expect(!escape_parser.isDoubleBareEscapeStage(decoder.stage));
        try std.testing.expect(decoder.hasPending());
    }
}

test "double-Esc timeout boundary: single Esc pairs at 29 ms while double Esc always replays" {
    // Single Esc at 29 ms pairs '/' as .ignore; at 30 ms expires and replays '/'.
    {
        var d29 = Decoder{};
        _ = d29.feed(0x1b, .{ .now_ms = 1_000, .paste_active = false, .cancel_pending = false, .escape_timeout_ms = 30 });
        const paired = d29.feed('/', .{ .now_ms = 1_029, .paste_active = false, .cancel_pending = false, .escape_timeout_ms = 30 });
        try std.testing.expectEqual(input_action.Action.ignore, paired.event.?.action.action);
        try std.testing.expect(paired.replay_byte_after_routing == null);

        var d30 = Decoder{};
        _ = d30.feed(0x1b, .{ .now_ms = 1_000, .paste_active = false, .cancel_pending = false, .escape_timeout_ms = 30 });
        const exp = d30.feed('/', .{ .now_ms = 1_030, .paste_active = false, .cancel_pending = false, .escape_timeout_ms = 30 });
        try std.testing.expectEqual(input_action.Action.escape, exp.event.?.action.action);
        try std.testing.expectEqual(@as(?u8, '/'), exp.replay_byte_after_routing);
        const slash = d30.feedReplay('/', .{ .now_ms = 1_030, .paste_active = false, .cancel_pending = false, .escape_timeout_ms = 30 });
        try std.testing.expectEqual(@as(u8, '/'), slash.event.?.raw.byte);
    }

    // Double Esc at 0 ms, 29 ms, 30 ms, and escape_timeout_ms == null all emit 2 .escapes + replay '/'.
    for ([_]struct { timeout: ?i64, gap: i64 }{
        .{ .timeout = 30, .gap = 0 },
        .{ .timeout = 30, .gap = 29 },
        .{ .timeout = 30, .gap = 30 },
        .{ .timeout = null, .gap = 0 },
        .{ .timeout = null, .gap = 5_000 },
    }) |cfg| {
        var decoder = Decoder{};
        _ = decoder.feed(0x1b, .{ .now_ms = 1_000, .paste_active = false, .cancel_pending = false, .escape_timeout_ms = cfg.timeout });
        _ = decoder.feed(0x1b, .{ .now_ms = 1_005, .paste_active = false, .cancel_pending = false, .escape_timeout_ms = cfg.timeout });
        const ctx: input_action.TerminalDecodeContext = .{ .now_ms = 1_005 + cfg.gap, .paste_active = false, .cancel_pending = false, .escape_timeout_ms = cfg.timeout };
        const e1 = decoder.feed('/', ctx);
        try std.testing.expectEqual(input_action.Action.escape, e1.event.?.action.action);
        try std.testing.expectEqual(@as(?u8, 0x1b), e1.replay_byte_after_routing);
        const e2 = decoder.feedReplay(0x1b, ctx);
        try std.testing.expectEqual(input_action.Action.escape, e2.event.?.action.action);
        try std.testing.expectEqual(@as(?u8, '/'), e2.replay_byte_after_routing);
        const slash = decoder.feedReplay('/', ctx);
        try std.testing.expectEqual(@as(u8, '/'), slash.event.?.raw.byte);
        try std.testing.expect(!decoder.hasPending());
    }
}

test "double-Esc second replayed Escape reflects context cancel_pending" {
    for ([_]bool{ false, true }) |initial_cancel| {
        for ([_]bool{ false, true }) |replay_cancel| {
            var decoder = Decoder{};
            _ = decoder.feed(0x1b, .{ .now_ms = 10, .paste_active = false, .cancel_pending = initial_cancel, .escape_timeout_ms = 30 });
            _ = decoder.feed(0x1b, .{ .now_ms = 11, .paste_active = false, .cancel_pending = initial_cancel, .escape_timeout_ms = 30 });
            const e1 = decoder.feed(0x15, .{ .now_ms = 12, .paste_active = false, .cancel_pending = initial_cancel, .escape_timeout_ms = 30 });
            try std.testing.expectEqual(input_action.Action.escape, e1.event.?.action.action);
            try std.testing.expectEqual(initial_cancel, e1.event.?.action.cancel_pending);
            try std.testing.expectEqual(@as(?u8, 0x1b), e1.replay_byte_after_routing);

            const e2 = decoder.feedReplay(0x1b, .{ .now_ms = 12, .paste_active = false, .cancel_pending = replay_cancel, .escape_timeout_ms = 30 });
            try std.testing.expectEqual(input_action.Action.escape, e2.event.?.action.action);
            try std.testing.expectEqual(replay_cancel, e2.event.?.action.cancel_pending);
            try std.testing.expectEqual(@as(?u8, 0x15), e2.replay_byte_after_routing);

            const ctrl_u = decoder.feedReplay(0x15, .{ .now_ms = 12, .paste_active = false, .cancel_pending = false, .escape_timeout_ms = 30 });
            try std.testing.expectEqual(@as(u8, 0x15), ctrl_u.event.?.raw.byte);
        }
    }
}

test "double-Esc decision surface fence drops trailing key across all provenance bits and preserves per-byte provenance elsewhere" {
    const keys = [_]u8{ '\r', '1', 'y', 'x', 0x15, 0x03, 0x09 };
    for ([_]?i64{ 30, null }) |timeout_ms| {
        const t3: i64 = if (timeout_ms != null) 134 else 106;
        for (keys) |key| {
            for (0..8) |mask| {
                const esc1_untrusted = (mask & 1) != 0;
                const esc2_untrusted = (mask & 2) != 0;
                const key_untrusted = (mask & 4) != 0;

                // Decision surface: fenced whenever any byte is untrusted or cpr_fence_active is true.
                for ([_]bool{ false, true }) |cpr| {
                    errdefer std.log.err("ds key=0x{x:0>2} mask={d} cpr={} timeout={any}", .{ key, mask, cpr, timeout_ms });
                    const fenced = esc1_untrusted or esc2_untrusted or key_untrusted or cpr;
                    var decoder = Decoder{};
                    _ = decoder.feed(0x1b, .{ .now_ms = 100, .paste_active = false, .cancel_pending = true, .decision_surface_focused = true, .cpr_fence_active = cpr, .from_reply_hold = esc1_untrusted, .escape_timeout_ms = timeout_ms });
                    _ = decoder.feed(0x1b, .{ .now_ms = 105, .paste_active = false, .cancel_pending = true, .decision_surface_focused = true, .cpr_fence_active = cpr, .from_reply_hold = esc2_untrusted, .escape_timeout_ms = timeout_ms });
                    const first = decoder.feed(key, .{ .now_ms = t3, .paste_active = false, .cancel_pending = true, .decision_surface_focused = true, .cpr_fence_active = cpr, .from_reply_hold = key_untrusted, .escape_timeout_ms = timeout_ms });

                    if (fenced) {
                        try std.testing.expectEqual(input_action.Action.escape, first.event.?.action.action);
                        try std.testing.expect(first.event.?.action.from_control_string_replay);
                        try std.testing.expectEqual(input_action.TerminalInputIngress.Discarded.all, first.discarded);
                        try std.testing.expect(first.replay_byte_after_routing == null);
                        try std.testing.expect(first.chord == null);
                    } else {
                        try std.testing.expectEqual(input_action.Action.escape, first.event.?.action.action);
                        try std.testing.expect(!first.event.?.action.from_control_string_replay);
                        try std.testing.expectEqual(@as(?u8, 0x1b), first.replay_byte_after_routing);
                        try std.testing.expect(!first.replay_byte_untrusted);
                        const second = decoder.feedReplay(0x1b, .{ .now_ms = t3, .paste_active = false, .cancel_pending = false, .decision_surface_focused = true, .from_reply_hold = false, .escape_timeout_ms = timeout_ms });
                        try std.testing.expectEqual(input_action.Action.escape, second.event.?.action.action);
                        try std.testing.expect(!second.event.?.action.from_control_string_replay);
                        try std.testing.expectEqual(@as(?u8, key), second.replay_byte_after_routing);
                        try std.testing.expect(!second.replay_byte_untrusted);
                        const third = decoder.feedReplay(key, .{ .now_ms = t3, .paste_active = false, .cancel_pending = false, .decision_surface_focused = true, .from_reply_hold = false, .escape_timeout_ms = timeout_ms });
                        try std.testing.expectEqual(key, third.event.?.raw.byte);
                        try std.testing.expect(!third.event.?.raw.from_control_string_replay);
                    }
                    try std.testing.expect(!decoder.hasPending());
                    try std.testing.expectEqual(@as(u8, 0), decoder.stage);
                    try std.testing.expect(!decoder.pending_double_escape);
                    try std.testing.expect(decoder.pending_double_escape_then == null);
                }

                // Non-decision surface: per-byte provenance is preserved across all 8 combinations.
                {
                    errdefer std.log.err("plain key=0x{x:0>2} mask={d} timeout={any}", .{ key, mask, timeout_ms });
                    var decoder = Decoder{};
                    _ = decoder.feed(0x1b, .{ .now_ms = 100, .paste_active = false, .cancel_pending = false, .from_reply_hold = esc1_untrusted, .escape_timeout_ms = timeout_ms });
                    _ = decoder.feed(0x1b, .{ .now_ms = 105, .paste_active = false, .cancel_pending = false, .from_reply_hold = esc2_untrusted, .escape_timeout_ms = timeout_ms });
                    const first = decoder.feed(key, .{ .now_ms = t3, .paste_active = false, .cancel_pending = false, .from_reply_hold = key_untrusted, .escape_timeout_ms = timeout_ms });
                    try std.testing.expectEqual(input_action.Action.escape, first.event.?.action.action);
                    try std.testing.expectEqual(esc1_untrusted, first.event.?.action.from_control_string_replay);
                    try std.testing.expectEqual(@as(?u8, 0x1b), first.replay_byte_after_routing);
                    try std.testing.expectEqual(esc2_untrusted, first.replay_byte_untrusted);

                    const second = decoder.feedReplay(0x1b, .{ .now_ms = t3, .paste_active = false, .cancel_pending = false, .from_reply_hold = first.replay_byte_untrusted, .escape_timeout_ms = timeout_ms });
                    try std.testing.expectEqual(input_action.Action.escape, second.event.?.action.action);
                    try std.testing.expectEqual(esc2_untrusted, second.event.?.action.from_control_string_replay);
                    try std.testing.expectEqual(@as(?u8, key), second.replay_byte_after_routing);
                    try std.testing.expectEqual(key_untrusted, second.replay_byte_untrusted);

                    const third = decoder.feedReplay(key, .{ .now_ms = t3, .paste_active = false, .cancel_pending = false, .from_reply_hold = second.replay_byte_untrusted, .escape_timeout_ms = timeout_ms });
                    try std.testing.expectEqual(key, third.event.?.raw.byte);
                    try std.testing.expectEqual(key_untrusted, third.event.?.raw.from_control_string_replay);
                    try std.testing.expect(!decoder.hasPending());
                }
            }
        }
    }
}

test "double-Esc seeded PRNG fuzz preserves replay bounds, provenance, fencing, and clean settle" {
    const H = struct {
        fn checkEvent(ev: input_action.TerminalInputEvent, all_untrusted: bool) !void {
            switch (ev) {
                .raw => |raw| {
                    try std.testing.expect(raw.byte != 0x1b);
                    if (all_untrusted) try std.testing.expect(raw.from_control_string_replay);
                },
                .action => |act| {
                    if (all_untrusted and act.action != .ignore) {
                        try std.testing.expect(act.from_control_string_replay);
                    }
                },
                .paste_byte => {},
            }
        }

        fn drain(
            decoder: *Decoder,
            first: input_action.TerminalInputIngress,
            base_ctx: input_action.TerminalDecodeContext,
            all_untrusted: bool,
        ) !void {
            var ingress = first;
            var replays: usize = 0;
            while (true) {
                if (ingress.event) |ev| try checkEvent(ev, all_untrusted);
                const replay = ingress.replay_byte_after_routing orelse return;
                replays += 1;
                try std.testing.expect(replays <= Decoder.AltStringReplay.capacity + 8);
                var rctx = base_ctx;
                rctx.from_reply_hold = ingress.replay_byte_untrusted;
                ingress = decoder.feedReplay(replay, rctx);
            }
        }
    };

    const chunks = [_][]const u8{
        "\x1b",
        "\x1b\x1b",
        "\x1b\x1b\x1b",
        "\x1b[",
        "\x1bO",
        "\x1b]",
        "\x1bP",
        "\x1b_",
        "\x1b^",
        "\x1bX",
        "\x1b[200~",
        "\x1b[201~",
        "\x1b[D",
        "\x1b\\",
        "\x07",
        "\x15",
        "\x03",
        "\r",
    };

    var prng = std.Random.DefaultPrng.init(0x5eed_d0eb);
    const rand = prng.random();

    for (0..2000) |trial| {
        errdefer std.log.err("trial={d}", .{trial});
        var decoder = Decoder{};
        var now_ms: i64 = 100;
        const all_untrusted = (trial % 4) == 0;
        const steps = rand.uintLessThan(usize, 24) + 4;

        for (0..steps) |_| {
            var single_buf: [1]u8 = undefined;
            const chunk: []const u8 = if (rand.uintLessThan(u8, 3) == 0) blk: {
                single_buf[0] = rand.int(u8);
                break :blk &single_buf;
            } else chunks[rand.uintLessThan(usize, chunks.len)];

            const timeout_ms: ?i64 = if (rand.boolean()) 30 else null;
            const ds = rand.boolean();
            const cpr = rand.boolean();
            const cancel = rand.boolean();

            for (chunk) |byte| {
                const untrusted = all_untrusted or rand.boolean();
                const ctx: input_action.TerminalDecodeContext = .{
                    .now_ms = now_ms,
                    .paste_active = false,
                    .cancel_pending = cancel,
                    .decision_surface_focused = ds,
                    .cpr_fence_active = cpr,
                    .from_reply_hold = untrusted,
                    .escape_timeout_ms = timeout_ms,
                };
                const pre_double = escape_parser.isDoubleBareEscapeStage(decoder.stage) and
                    !decoder.orphan_control_string.active and
                    !decoder.orphan_csi.active and
                    decoder.late_marker.give_back == null and
                    !decoder.pending_double_escape and
                    decoder.alt_string_replay.give_back == null and
                    decoder.x10_escape == .none;
                const pre_u1 = decoder.pending_untrusted;
                const pre_u2 = decoder.second_escape_untrusted;
                const pre_timed_out = if (timeout_ms) |t| now_ms - decoder.escape_arrival_ms >= t else false;
                const pre_fenced = ds and (pre_u1 or pre_u2 or untrusted or cpr);
                const pre_idle = decoder.stage == 0 and
                    !decoder.orphan_control_string.active and
                    !decoder.orphan_csi.active and
                    decoder.late_marker.next == null and
                    decoder.late_marker.give_back == null and
                    !decoder.pending_double_escape and
                    decoder.alt_string_replay.give_back == null and
                    decoder.x10_escape == .none;

                const ingress = decoder.feed(byte, ctx);

                if (pre_idle and untrusted) {
                    if (ingress.event) |ev| {
                        switch (ev) {
                            .raw => |raw| try std.testing.expect(raw.from_control_string_replay),
                            .action => |act| try std.testing.expect(act.from_control_string_replay),
                            .paste_byte => {},
                        }
                    }
                }
                if (pre_double and !escape_parser.isEscapeSequenceIntroducerByte(byte) and byte != 0x1b) {
                    if (pre_fenced and !pre_timed_out) {
                        try std.testing.expectEqual(input_action.Action.escape, ingress.event.?.action.action);
                        try std.testing.expect(ingress.event.?.action.from_control_string_replay);
                        try std.testing.expectEqual(input_action.TerminalInputIngress.Discarded.all, ingress.discarded);
                        try std.testing.expect(ingress.replay_byte_after_routing == null);
                    } else if (pre_u1) {
                        try std.testing.expect(ingress.event.?.action.from_control_string_replay);
                    }
                    if (!pre_fenced or pre_timed_out) {
                        if (pre_u2) try std.testing.expect(ingress.replay_byte_untrusted);
                    }
                }

                try H.drain(&decoder, ingress, ctx, all_untrusted);
                if (rand.boolean()) now_ms += @as(i64, rand.uintLessThan(u8, 41));
            }
            now_ms += @as(i64, rand.uintLessThan(u8, 41));
        }

        const step_ms: i64 = paste_framing.paste_stall_ms + mouse_report_escape_timeout_ms + orphan_control_string_idle_timeout_ms + 100;
        for (0..4) |_| {
            now_ms += step_ms;
            const flushed = decoder.flushWithOrphans(now_ms, 30, false, false, false, false, false);
            try H.drain(&decoder, flushed, .{
                .now_ms = now_ms,
                .paste_active = false,
                .cancel_pending = false,
                .from_reply_hold = all_untrusted,
            }, all_untrusted);
        }
        try std.testing.expect(!decoder.hasPending());
        try std.testing.expectEqual(@as(u8, 0), decoder.stage);
        try std.testing.expect(!decoder.pending_double_escape);
        try std.testing.expect(decoder.pending_double_escape_then == null);
    }
}

test "double-Esc immediate replay resets aborted_csi_pending so a later trusted CSI does not latch orphan_csi" {
    const ctx: input_action.TerminalDecodeContext = .{
        .now_ms = 10,
        .paste_active = false,
        .cancel_pending = true,
        .decision_surface_focused = true,
        .escape_timeout_ms = 30,
    };
    var decoder = Decoder{};
    for ("\x1b[2") |b| _ = decoder.feed(b, ctx);
    _ = decoder.feed(0x1b, ctx);
    try std.testing.expect(decoder.aborted_csi_pending);
    _ = decoder.feed(0x1b, ctx);
    try std.testing.expect(decoder.aborted_csi_pending);

    const e1 = decoder.feed('x', ctx);
    try std.testing.expectEqual(input_action.Action.escape, e1.event.?.action.action);
    try std.testing.expectEqual(@as(?u8, 0x1b), e1.replay_byte_after_routing);
    const e2 = decoder.feedReplay(0x1b, ctx);
    try std.testing.expectEqual(input_action.Action.escape, e2.event.?.action.action);
    try std.testing.expectEqual(@as(?u8, 'x'), e2.replay_byte_after_routing);
    const rx = decoder.feedReplay('x', ctx);
    try std.testing.expectEqual(@as(u8, 'x'), rx.event.?.raw.byte);
    try std.testing.expect(rx.replay_byte_after_routing == null);
    try std.testing.expect(!decoder.aborted_csi_pending);
    try std.testing.expect(!decoder.orphan_csi.active);

    for ("\x1b[I") |b| _ = decoder.feed(b, ctx);
    try std.testing.expect(!decoder.orphan_csi.active);
    const after = decoder.feed('a', ctx);
    try std.testing.expectEqual(@as(u8, 'a'), after.event.?.raw.byte);
}

test "double-Esc second replayed Escape preserves cancel_pending on decision surface, flushWithOrphans, and untrusted replay" {
    for ([_]bool{ false, true }) |replay_cancel| {
        // Decision surface focused (trusted, unfenced): immediate replay after trailing key.
        {
            var decoder = Decoder{};
            const ctx: input_action.TerminalDecodeContext = .{
                .now_ms = 10,
                .paste_active = false,
                .cancel_pending = true,
                .decision_surface_focused = true,
                .escape_timeout_ms = 30,
            };
            _ = decoder.feed(0x1b, ctx);
            _ = decoder.feed(0x1b, ctx);
            const e1 = decoder.feed('x', ctx);
            try std.testing.expectEqual(input_action.Action.escape, e1.event.?.action.action);
            try std.testing.expectEqual(@as(?u8, 0x1b), e1.replay_byte_after_routing);
            const e2 = decoder.feedReplay(0x1b, .{
                .now_ms = 10,
                .paste_active = false,
                .cancel_pending = replay_cancel,
                .decision_surface_focused = true,
                .escape_timeout_ms = 30,
            });
            try std.testing.expectEqual(input_action.Action.escape, e2.event.?.action.action);
            try std.testing.expectEqual(replay_cancel, e2.event.?.action.cancel_pending);
            try std.testing.expectEqual(@as(?u8, 'x'), e2.replay_byte_after_routing);
            const rx = decoder.feedReplay('x', .{
                .now_ms = 10,
                .paste_active = false,
                .cancel_pending = false,
                .decision_surface_focused = true,
                .escape_timeout_ms = 30,
            });
            try std.testing.expectEqual(@as(u8, 'x'), rx.event.?.raw.byte);
        }

        // Timeout flush via flushWithOrphans (pending_double_escape_then == null).
        {
            var decoder = Decoder{};
            _ = decoder.feed(0x1b, .{ .now_ms = 10, .paste_active = false, .cancel_pending = true, .escape_timeout_ms = 30 });
            _ = decoder.feed(0x1b, .{ .now_ms = 11, .paste_active = false, .cancel_pending = true, .escape_timeout_ms = 30 });
            const e1 = decoder.flushWithOrphans(41, 30, false, false, false, false, false);
            try std.testing.expectEqual(input_action.Action.escape, e1.event.?.action.action);
            try std.testing.expectEqual(@as(?u8, 0x1b), e1.replay_byte_after_routing);
            try std.testing.expect(decoder.pending_double_escape_then == null);
            const e2 = decoder.feedReplay(0x1b, .{
                .now_ms = 41,
                .paste_active = false,
                .cancel_pending = replay_cancel,
                .escape_timeout_ms = 30,
            });
            try std.testing.expectEqual(input_action.Action.escape, e2.event.?.action.action);
            try std.testing.expectEqual(replay_cancel, e2.event.?.action.cancel_pending);
            try std.testing.expect(e2.replay_byte_after_routing == null);
            try std.testing.expect(!decoder.hasPending());
        }

        // Untrusted 2nd Escape (double_untrusted == true) on non-decision surface.
        {
            var decoder = Decoder{};
            _ = decoder.feed(0x1b, .{ .now_ms = 10, .paste_active = false, .cancel_pending = true, .from_reply_hold = false, .escape_timeout_ms = 30 });
            _ = decoder.feed(0x1b, .{ .now_ms = 11, .paste_active = false, .cancel_pending = true, .from_reply_hold = true, .escape_timeout_ms = 30 });
            const e1 = decoder.feed('x', .{ .now_ms = 12, .paste_active = false, .cancel_pending = true, .from_reply_hold = false, .escape_timeout_ms = 30 });
            try std.testing.expectEqual(input_action.Action.escape, e1.event.?.action.action);
            try std.testing.expect(!e1.event.?.action.from_control_string_replay);
            try std.testing.expectEqual(@as(?u8, 0x1b), e1.replay_byte_after_routing);
            try std.testing.expect(e1.replay_byte_untrusted);
            const e2 = decoder.feedReplay(0x1b, .{
                .now_ms = 12,
                .paste_active = false,
                .cancel_pending = replay_cancel,
                .from_reply_hold = e1.replay_byte_untrusted,
                .escape_timeout_ms = 30,
            });
            try std.testing.expectEqual(input_action.Action.escape, e2.event.?.action.action);
            try std.testing.expect(e2.event.?.action.from_control_string_replay);
            try std.testing.expectEqual(replay_cancel, e2.event.?.action.cancel_pending);
            try std.testing.expectEqual(@as(?u8, 'x'), e2.replay_byte_after_routing);
            const rx = decoder.feedReplay('x', .{
                .now_ms = 12,
                .paste_active = false,
                .cancel_pending = false,
                .from_reply_hold = e2.replay_byte_untrusted,
                .escape_timeout_ms = 30,
            });
            try std.testing.expectEqual(@as(u8, 'x'), rx.event.?.raw.byte);
            try std.testing.expect(!rx.event.?.raw.from_control_string_replay);
        }
    }
}
