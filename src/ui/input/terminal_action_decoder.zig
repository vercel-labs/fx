const std = @import("std");
const debug_trace = @import("../../core/shared/debug_trace.zig");
const input_action = @import("../../core/input/input_action.zig");
const shortcut_rules = @import("../../core/shortcuts/shortcuts.zig");
const escape_parser = @import("escape_parser.zig");
const shortcuts = @import("shortcuts.zig");
const paste_framing = @import("../../core/input/paste_framing.zig");

const mouse_report_escape_timeout_ms: i64 = 250;
/// Maximum inter-byte gap inside a control-string (`OSC`/`DCS`/`APC`/`PM`/`SOS`)
/// or CSI discard burst. Terminal replies arrive as a burst; bytes arriving
/// after this gap are parsed as user input so typing is never silently lost.
const control_sequence_burst_timeout_ms: i64 = 4;

pub fn pasteByteIngress(byte: u8) input_action.TerminalInputIngress {
    return .{ .event = .{ .paste_byte = byte } };
}

pub const Decoder = struct {
    mouse: escape_parser.MouseInput = .{},
    stage: u8 = 0,
    param: u16 = 0,
    param2: u16 = 0,
    started_ms: i64 = 0,
    cancel_pending: bool = false,
    late_marker: LateMarker = .{},
    alt_string_replay: AltStringReplay = .{},
    /// A legacy mouse report whose column or row byte was an Esc, which the
    /// next byte decides (`feedAfterX10Escape`).
    x10_escape: X10Escape = .none,

    const X10Escape = enum { none, column, row };

    /// Holds bytes immediately following a legacy Alt+introducer (`ESC P`,
    /// `ESC _`, `ESC ^`, `ESC X`) when the first byte does not look like an
    /// unterminated terminal reply. If `ESC \` arrives within the burst, the
    /// whole control string is discarded; otherwise the Alt chord and held
    /// bytes replay as user input so fast typing after the chord is never lost.
    const AltStringReplay = struct {
        const capacity = 64;
        introducer: u8 = 0,
        buf: [capacity]u8 = undefined,
        len: u8 = 0,
        active: bool = false,
        give_back: ?u8 = null,
        then: ?u8 = null,
    };

    /// The rest of a bracketed paste's start marker that comes after its
    /// start ended at the escape timeout. A slow link splits the marker at
    /// any byte, so a lone Esc or `ESC [` that ends at its timeout opens a
    /// window of a stall's time (`paste_framing.paste_stall_ms`). In it, the
    /// bytes that match the marker's rest are held, and a whole match starts
    /// the paste, so its body never arrives as keys. The first byte that does
    /// not match gives the held bytes back as the keys they were, and so does
    /// the window's end. The Esc's own action has run by then; it goes in the
    /// safe direction.
    const LateMarker = struct {
        const rest = "[200~";
        /// Index in `rest` of the next byte the marker needs, while a window
        /// is open.
        next: ?u8 = null,
        /// Index in `rest` of the first byte the window holds: 0 after a lone
        /// Esc, 1 after `ESC [`.
        held_from: u8 = 0,
        until_ms: i64 = 0,
        /// While held bytes go back as keys: index in `rest` of the next one.
        give_back: ?u8 = null,
        give_back_end: u8 = 0,
        /// The byte that broke the match, decoded after the held bytes.
        then: ?u8 = null,

        fn open(at: u8, now_ms: i64) LateMarker {
            return .{ .next = at, .held_from = at, .until_ms = now_ms + paste_framing.paste_stall_ms };
        }

        fn holds(self: *const LateMarker) bool {
            const next = self.next orelse return false;
            return next > self.held_from;
        }
    };

    pub fn reset(self: *Decoder) void {
        self.* = .{};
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
        var ingress = input_action.TerminalInputIngress{
            .interrupts_pending_text = byte < 0x80 and !context.paste_active,
        };

        if (context.paste_active) {
            return pasteByteIngress(byte);
        }

        if (self.late_marker.give_back) |at| {
            if (byte == LateMarker.rest[at]) {
                self.giveBackHeld(&ingress);
                return ingress;
            }
            self.late_marker = .{};
        }
        if (self.alt_string_replay.give_back) |at| {
            if (byte == self.alt_string_replay.buf[at]) {
                self.giveBackAltString(&ingress);
                return ingress;
            }
            self.alt_string_replay = .{};
        }
        if (self.stage == 0 and self.late_marker.next != null) {
            if (self.feedLateMarker(byte, context.now_ms, &ingress)) return ingress;
        }
        if (self.x10_escape != .none) {
            if (self.feedAfterX10Escape(byte, context, &ingress)) return ingress;
        }

        // Abandon any stalled control-string or CSI-discard burst whose
        // inter-byte gap has expired before feeding `byte`, even if `flush` has
        // not run yet, so typing after a cut reply is never swallowed.
        if (self.stage != 0 and
            escape_parser.isControlStringBurstStage(self.stage) and
            context.now_ms - self.started_ms >= control_sequence_burst_timeout_ms)
        {
            if (self.alt_string_replay.active and self.alt_string_replay.len > 0) {
                self.beginAltStringGiveBack(&ingress, byte, names_chord);
                return ingress;
            }
            if (escape_parser.controlStringIntroducerAltChord(self.stage, self.param, self.param2)) |alt_chord| {
                const was_cancel_pending = self.cancel_pending;
                self.reset();
                appendAction(&ingress, .ignore, was_cancel_pending, if (names_chord) alt_chord else null);
                ingress.replay_byte_after_routing = byte;
                return ingress;
            }
            debug_trace.logf("input", "discard pending control sequence reason=inter_byte_gap", .{});
            self.reset();
            ingress.discarded = .before_byte;
        }

        // A non-digit before `;` in `ESC ] ...` cannot be an OSC sequence:
        // bare `ESC ]` followed by a letter is legacy `Alt+]`, and digits
        // followed by a non-`;` letter is a cut OSC prefix before user typing.
        if (self.stage != 0 and escape_parser.breaksOscCode(self.stage, byte)) {
            if (escape_parser.controlStringIntroducerAltChord(self.stage, self.param, self.param2)) |alt_chord| {
                const was_cancel_pending = self.cancel_pending;
                self.reset();
                appendAction(&ingress, .ignore, was_cancel_pending, if (names_chord) alt_chord else null);
                ingress.replay_byte_after_routing = byte;
                return ingress;
            }
            debug_trace.logf("input", "discard pending control string reason=invalid_osc_code", .{});
            self.reset();
            ingress.discarded = .before_byte;
        }

        if (byte == 0x1b and self.stage == 0) {
            self.beginEscape(context.now_ms, context.cancel_pending);
            return ingress;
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
                .pending => self.started_ms = context.now_ms,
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
                self.beginEscape(context.now_ms, context.cancel_pending);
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
            self.started_ms = context.now_ms;
            return ingress;
        }

        if (self.stage != 0) {
            const prior_stage = self.stage;
            if (escape_parser.shouldBufferAltStringReplay(self.stage, self.param, self.param2, byte)) {
                self.alt_string_replay = .{
                    .introducer = @intCast(self.param),
                    .active = true,
                };
                self.alt_string_replay.buf[0] = byte;
                self.alt_string_replay.len = 1;
            } else if (self.alt_string_replay.active) {
                if (byte == 0x1b or byte == 0x18 or byte == 0x1a or
                    self.alt_string_replay.len == AltStringReplay.capacity)
                {
                    self.alt_string_replay = .{};
                } else {
                    self.alt_string_replay.buf[self.alt_string_replay.len] = byte;
                    self.alt_string_replay.len += 1;
                }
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

            if (byte == 0x1b and escape_parser.isBareEscapeStage(self.stage)) {
                self.started_ms = context.now_ms;
                self.cancel_pending = context.cancel_pending;
                ingress.discarded = .before_byte;
                return ingress;
            }
            if (escape_parser.isControlStringEscapeStage(prior_stage) and byte != '\\') {
                ingress.discarded = .before_byte;
            }

            if (self.stage != 0) self.started_ms = context.now_ms;

            if (prior_stage == 1 and
                self.stage == 0 and
                (action == null or action.? == .ignore) and
                shouldReplayControlAfterBareEscape(byte))
            {
                const was_cancel_pending = self.takeCancelPending();
                appendAction(&ingress, .escape, was_cancel_pending, null);
                ingress.replay_byte_after_routing = byte;
                return ingress;
            }

            if (action) |resolved| {
                const was_cancel_pending = self.takeCancelPending();
                appendAction(&ingress, resolved, was_cancel_pending, chord);
                return ingress;
            }

            if (self.stage != 0 or prior_stage != 0) {
                if (self.stage == 0) {
                    _ = self.takeCancelPending();
                    appendAction(&ingress, .ignore, false, null);
                }
                return ingress;
            }
        }

        const control_chord = if (names_chord) shortcut_rules.fromControlByte(byte) else null;
        if (escape_parser.controlByteFeatureAction(byte)) |resolved| {
            appendAction(&ingress, resolved, false, control_chord);
        } else {
            appendRaw(&ingress, byte, control_chord);
        }
        return ingress;
    }

    /// Whether a sequence has waited past its timeout, so `flush` would act on it.
    pub fn flushDue(self: *const Decoder, now_ms: i64, timeout_ms: i64) bool {
        if (self.stage == 0) return self.late_marker.holds() and now_ms >= self.late_marker.until_ms;
        // Digits of a paste's start marker wait a stall's time, as a paste's
        // next block does, so a split marker never ends as keys. A lone Esc
        // or `ESC [` keeps its timeout, and `LateMarker` takes their rest.
        const effective_timeout_ms = if (escape_parser.isMouseReportPayloadStage(self.stage))
            @max(timeout_ms, mouse_report_escape_timeout_ms)
        else if (escape_parser.isControlStringBurstStage(self.stage))
            @min(timeout_ms, control_sequence_burst_timeout_ms)
        else if (escape_parser.holdsPasteStartMarkerDigits(self.stage, self.param, self.param2))
            @max(timeout_ms, paste_framing.paste_stall_ms)
        else
            timeout_ms;
        return now_ms - self.started_ms >= effective_timeout_ms;
    }

    pub fn flush(
        self: *Decoder,
        now_ms: i64,
        timeout_ms: i64,
        paste_active: bool,
    ) input_action.TerminalInputIngress {
        var ingress = input_action.TerminalInputIngress{};
        if (!self.flushDue(now_ms, timeout_ms)) return ingress;

        if (paste_active) {
            self.reset();
            return ingress;
        }

        if (self.stage == 0) {
            // The window ended with part of the marker's rest held.
            const lm = &self.late_marker;
            lm.give_back = lm.held_from;
            lm.give_back_end = lm.next.?;
            lm.then = null;
            lm.next = null;
            self.giveBackHeld(&ingress);
            return ingress;
        }

        if (escape_parser.isControlSequenceDiscardStage(self.stage)) {
            debug_trace.logf("input", "discard pending control sequence reason=quiet_expiry", .{});
            self.reset();
            ingress.discarded = .all;
            return ingress;
        }

        if (escape_parser.isControlStringStage(self.stage)) {
            if (self.alt_string_replay.active and self.alt_string_replay.len > 0) {
                self.beginAltStringGiveBack(&ingress, null, true);
                return ingress;
            }
            if (escape_parser.controlStringIntroducerAltChord(self.stage, self.param, self.param2)) |alt_chord| {
                const was_cancel_pending = self.cancel_pending;
                self.reset();
                appendAction(&ingress, .ignore, was_cancel_pending, alt_chord);
                return ingress;
            }
            debug_trace.logf("input", "discard pending control string reason=quiet_expiry", .{});
            self.reset();
            ingress.discarded = .all;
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
            const introducer = escape_parser.isControlSequenceIntroducerStage(self.stage);
            self.reset();
            if (introducer) self.late_marker = LateMarker.open(1, now_ms);
            ingress.discarded = .all;
            return ingress;
        }

        const was_cancel_pending = self.cancel_pending;
        self.reset();
        self.late_marker = LateMarker.open(0, now_ms);
        appendAction(&ingress, .escape, was_cancel_pending, null);
        return ingress;
    }

    /// Decides the Esc a legacy mouse report took as its column or row byte.
    /// Followed by `[`, it starts a new sequence, such as a paste's start
    /// marker, and the report ends. Otherwise it was the report's byte, for
    /// a column or row of 251: an Esc column takes `byte` as the row, and an
    /// Esc row ends the report and `byte` decodes as the next key. Returns
    /// whether it decoded `byte`; otherwise `byte` decodes as usual.
    fn feedAfterX10Escape(self: *Decoder, byte: u8, context: input_action.TerminalDecodeContext, ingress: *input_action.TerminalInputIngress) bool {
        const which = self.x10_escape;
        self.x10_escape = .none;
        if (byte == '[') {
            debug_trace.logf("input", "discard pending mouse report reason=escape", .{});
            self.beginEscape(context.now_ms, context.cancel_pending);
            ingress.discarded = .before_byte;
            return false;
        }
        switch (which) {
            .none => unreachable,
            .column => return false,
            .row => {
                self.finishX10ReportWithEscapeRow(ingress);
                ingress.replay_byte_after_routing = byte;
                return true;
            },
        }
    }

    fn finishX10ReportWithEscapeRow(self: *Decoder, ingress: *input_action.TerminalInputIngress) void {
        self.x10_escape = .none;
        var no_chord: ?shortcut_rules.Chord = null;
        const action = escape_parser.consumeKeyReport(&self.stage, &self.param, &self.param2, &self.mouse, 0x1b, &no_chord) orelse .ignore;
        self.finishEscape();
        appendAction(ingress, action, false, null);
    }

    /// Feeds `byte` to an open `LateMarker` window. Returns whether the
    /// window took it: held, the marker's end, or the first of the held bytes
    /// going back. Otherwise the window closed and `byte` decodes as usual.
    fn feedLateMarker(self: *Decoder, byte: u8, now_ms: i64, ingress: *input_action.TerminalInputIngress) bool {
        const lm = &self.late_marker;
        const next = lm.next.?;
        if (!lm.holds() and now_ms >= lm.until_ms) {
            self.late_marker = .{};
            return false;
        }
        if (byte == LateMarker.rest[next]) {
            if (next + 1 == LateMarker.rest.len) {
                debug_trace.logf("input", "paste start marker finished after its start ended", .{});
                self.late_marker = .{};
                appendAction(ingress, .paste_start, false, null);
                return true;
            }
            lm.next = next + 1;
            return true;
        }
        if (!lm.holds()) {
            self.late_marker = .{};
            return false;
        }
        lm.give_back = lm.held_from;
        lm.give_back_end = next;
        lm.then = byte;
        lm.next = null;
        self.giveBackHeld(ingress);
        return true;
    }

    /// Gives back the next held byte as the key it was. The routing replays
    /// the byte after it, the next held byte or the one that broke the match.
    fn giveBackHeld(self: *Decoder, ingress: *input_action.TerminalInputIngress) void {
        const lm = &self.late_marker;
        const at = lm.give_back.?;
        appendRaw(ingress, LateMarker.rest[at], null);
        if (at + 1 < lm.give_back_end) {
            lm.give_back = at + 1;
            ingress.replay_byte_after_routing = LateMarker.rest[at + 1];
        } else {
            ingress.replay_byte_after_routing = lm.then;
            self.late_marker = .{};
        }
    }

    fn beginAltStringGiveBack(
        self: *Decoder,
        ingress: *input_action.TerminalInputIngress,
        trigger_byte: ?u8,
        names_chord: bool,
    ) void {
        const replay = self.alt_string_replay;
        const was_cancel_pending = self.cancel_pending;
        const alt_chord = if (names_chord) shortcut_rules.fromLegacyAlt(replay.introducer) else null;
        self.reset();
        self.alt_string_replay = .{
            .introducer = replay.introducer,
            .buf = replay.buf,
            .len = replay.len,
            .give_back = 0,
            .then = trigger_byte,
        };
        appendAction(ingress, .ignore, was_cancel_pending, alt_chord);
        ingress.replay_byte_after_routing = self.alt_string_replay.buf[0];
    }

    fn giveBackAltString(self: *Decoder, ingress: *input_action.TerminalInputIngress) void {
        const replay = &self.alt_string_replay;
        const at = replay.give_back.?;
        const byte = replay.buf[at];
        if (escape_parser.controlByteFeatureAction(byte)) |resolved| {
            appendAction(ingress, resolved, false, null);
        } else {
            appendRaw(ingress, byte, null);
        }
        if (at + 1 < replay.len) {
            replay.give_back = at + 1;
            ingress.replay_byte_after_routing = replay.buf[at + 1];
        } else {
            ingress.replay_byte_after_routing = replay.then;
            self.alt_string_replay = .{};
        }
    }

    fn beginEscape(self: *Decoder, now_ms: i64, cancel_pending: bool) void {
        self.stage = 1;
        self.param = 0;
        self.param2 = 0;
        self.mouse.reset();
        self.started_ms = now_ms;
        self.cancel_pending = cancel_pending;
    }

    fn finishEscape(self: *Decoder) void {
        self.started_ms = 0;
        self.cancel_pending = false;
    }

    fn takeCancelPending(self: *Decoder) bool {
        const pending = self.cancel_pending;
        self.cancel_pending = false;
        return pending;
    }
};

fn appendRaw(
    ingress: *input_action.TerminalInputIngress,
    byte: u8,
    chord: ?shortcut_rules.Chord,
) void {
    ingress.setEvent(.{ .raw = .{
        .byte = byte,
        .composer_shortcut = shortcuts.fromControlByte(byte),
    } });
    ingress.chord = chord;
}

fn appendAction(
    ingress: *input_action.TerminalInputIngress,
    action: input_action.Action,
    cancel_pending: bool,
    chord: ?shortcut_rules.Chord,
) void {
    ingress.setEvent(.{ .action = .{
        .action = action,
        .composer_shortcut = shortcuts.fromEscapeAction(action),
        .cancel_pending = cancel_pending,
    } });
    ingress.chord = chord;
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
    const ingress = decoder.flush(31, 30, false);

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
    const ingress = decoder.flush(31, 30, false);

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
    const ingress = decoder.flush(31, 30, false);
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
    const expired = decoder.flush(31, 30, false);
    try std.testing.expect(expired.event == null);
    try std.testing.expectEqual(input_action.TerminalInputIngress.Discarded.all, expired.discarded);

    // An Esc the timeout ends is a key, not a drop.
    _ = decoder.feed(0x1b, context);
    const escape = decoder.flush(31, 30, false);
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

test "legacy Alt+m is the Alt chord with its unchanged ignored event, and a doubled Escape names none" {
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

    _ = decoder.feed(0x1b, context);
    _ = decoder.feed(0x1b, context);
    const doubled = decoder.feed('m', context);
    try std.testing.expectEqual(input_action.Action.ignore, doubled.event.?.action.action);
    try std.testing.expect(doubled.chord == null);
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
    for (chunks) |chunk| {
        if (chunk.delay_ms > 0) {
            // Advance in small ticks so intermediate timeouts fire just like the event loop.
            var remaining = chunk.delay_ms;
            while (remaining > 0) {
                const step = @min(remaining, 15);
                now_ms += step;
                remaining -= step;
                const flushed = decoder.flush(now_ms, 30, false);
                if (flushed.event) |ev| switch (ev) {
                    .raw => |raw| {
                        raw_out[len] = raw.byte;
                        len += 1;
                    },
                    .action => |act| {
                        if (act.action != .ignore) shortcut_fired.* = true;
                    },
                    .paste_byte => {},
                };
            }
        }
        for (chunk.bytes) |byte| {
            var ingress = decoder.feed(byte, .{
                .now_ms = now_ms,
                .paste_active = false,
                .cancel_pending = false,
            });
            while (true) {
                if (ingress.event) |ev| switch (ev) {
                    .raw => |raw| {
                        raw_out[len] = raw.byte;
                        len += 1;
                    },
                    .action => |act| {
                        if (act.action != .ignore) shortcut_fired.* = true;
                    },
                    .paste_byte => {},
                };
                const replay = ingress.replay_byte_after_routing orelse break;
                ingress = decoder.feedReplay(replay, .{
                    .now_ms = now_ms,
                    .paste_active = false,
                    .cancel_pending = false,
                });
            }
        }
    }
    return raw_out[0..len];
}

test "terminal replies and cut or invalid escape sequences never insert text or fire shortcuts" {
    const Case = struct {
        name: []const u8,
        seq: []const u8,
        delay_before_tail_ms: i64 = 400,
    };
    const cases = [_]Case{
        .{ .name = "osc-unterminated", .seq = "\x1b]52;c;Zm9v" },
        .{ .name = "dcs-unterminated", .seq = "\x1bPqABCD" },
        .{ .name = "csi-40-bytes", .seq = "\x1b[1;1;1;1;1;1;1;1;1;1;1;1;1;1;1;1;1;1;1;1;x" },
        .{ .name = "osc-bel", .seq = "\x1b]777;notify;title\x07" },
        .{ .name = "osc-11-st", .seq = "\x1b]11;rgb:bbbb/cccc/dddd\x1b\\" },
        .{ .name = "osc-10-bel", .seq = "\x1b]10;rgb:ffff/ffff/ffff\x07" },
        .{ .name = "osc-52-st", .seq = "\x1b]52;c;dGV4dA==\x1b\\" },
        .{ .name = "osc-5522-st", .seq = "\x1b]5522;type=read:status=OK\x1b\\" },
        .{ .name = "apc-kitty-graphics", .seq = "\x1b_Gi=31;OK\x1b\\" },
        .{ .name = "dcs-xtversion", .seq = "\x1bP>|tmux 3.6\x1b\\" },
        .{ .name = "pm-string", .seq = "\x1b^private\x1b\\" },
        .{ .name = "sos-string", .seq = "\x1bXstring\x1b\\" },
        .{ .name = "da1-long", .seq = "\x1b[?62;1;2;4;6;7;8;9;15;16;17;18;21;22;28;29;52c" },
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
            .{ .bytes = " END", .delay_ms = case.delay_before_tail_ms },
        }, &raw_buf, &shortcut_fired);
        try std.testing.expectEqualStrings(" END", raw);
        try std.testing.expect(!shortcut_fired);
    }

    // Split terminal replies within the burst window (2 ms) still parse cleanly without leaking.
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
            .{ .bytes = case.tail, .delay_ms = 2 },
            .{ .bytes = " END", .delay_ms = 0 },
        }, &raw_buf, &shortcut_fired);
        try std.testing.expectEqualStrings(" END", raw);
        try std.testing.expect(!shortcut_fired);
    }

    // Real user input preservation (R3.8): plain text, UTF-8, arrows, Kitty keys,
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

        // Unterminated OSC immediately followed by Up arrow recovers on ESC and decodes Up arrow.
        for ("\x1b]52;c;Zm9v\x1b[") |byte| _ = decoder.feed(byte, ctx);
        const up = decoder.feed('A', ctx);
        try std.testing.expectEqual(input_action.Action.cursor_up, up.event.?.action.action);

        // Standalone legacy Alt+] and Alt+_ still resolve their chord after the escape timeout.
        _ = decoder.feed(0x1b, ctx);
        _ = decoder.feed(']', ctx);
        const alt_rbracket = decoder.flush(31, 30, false);
        try std.testing.expectEqual(input_action.Action.ignore, alt_rbracket.event.?.action.action);
        try expectChord("alt+]", alt_rbracket.chord);

        _ = decoder.feed(0x1b, ctx);
        _ = decoder.feed('_', ctx);
        const alt_underscore = decoder.flush(31, 30, false);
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
    // plain input without ESC verbatim (R3.2, R3.8).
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
            const flushed = decoder.flush(now_ms, 30, false);
            try drainDecoderIngress(&decoder, flushed, now_ms, &raw_out, &raw_len, &action_fired);
            now_ms += paste_framing.paste_stall_ms + mouse_report_escape_timeout_ms + 100;
        }
        try std.testing.expect(!decoder.hasPending());
        try std.testing.expectEqual(@as(u8, 0), decoder.stage);
        try std.testing.expectEqual(Decoder.X10Escape.none, decoder.x10_escape);
        if (!has_esc) {
            try std.testing.expectEqualSlices(u8, expected_raw[0..expected_raw_len], raw_out[0..raw_len]);
        }

        // Invariant: printable bytes fed after a gap longer than the timeout are never dropped (R3.8).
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
                const flushed = decoder.flush(now_ms, 30, false);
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
            const flushed = decoder.flush(now_ms, 30, false);
            try drainDecoderIngress(&decoder, flushed, now_ms, &raw_out, &raw_len, &action_fired);
            now_ms += paste_framing.paste_stall_ms + mouse_report_escape_timeout_ms + 100;
        }
        try std.testing.expect(!decoder.hasPending());
        try std.testing.expectEqual(@as(u8, 0), decoder.stage);
    }

    // 3. Fuzzed payload inside OSC (BEL and ST), DCS, APC, PM, SOS, split within
    // the burst window (10 ms), and unterminated followed by a gap past the burst
    // timeout: never leaks bytes or drops subsequent printable typing (R3.8).
    if (bytes.len > 0) {
        var payload_buf: [input_escape_parser_buffer_bytes]u8 = undefined;
        const payload = sanitizeControlStringPayload(bytes, &payload_buf);
        const split = @as(usize, bytes[0]) % (payload.len + 1);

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
                .{ .bytes = payload[0..split], .delay_ms = 0 },
                .{ .bytes = payload[split..], .delay_ms = if (split > 0) 2 else 0 },
                .{ .bytes = form.end, .delay_ms = 0 },
                .{ .bytes = "END", .delay_ms = 0 },
            }, &raw_buf, &action_fired);
            try std.testing.expectEqualStrings("END", raw);
            try std.testing.expect(!action_fired);
        }

        // Unterminated OSC, DCS, and APC followed by a gap longer than the burst
        // timeout (without even flushing first) never drop subsequent printable bytes.
        const typed_after = "hello/exit 123";
        for ([_][]const u8{ "\x1b]52;c;", "\x1bPq", "\x1b_G" }) |prefix| {
            var decoder = Decoder{};
            var raw_buf: [32]u8 = undefined;
            var raw_len: usize = 0;
            var action_fired = false;
            const t0: i64 = 100;
            for (prefix) |byte| {
                const ing = decoder.feed(byte, .{ .now_ms = t0, .paste_active = false, .cancel_pending = false });
                try drainDecoderIngress(&decoder, ing, t0, &raw_buf, &raw_len, &action_fired);
            }
            for (payload) |byte| {
                const ing = decoder.feed(byte, .{ .now_ms = t0, .paste_active = false, .cancel_pending = false });
                try drainDecoderIngress(&decoder, ing, t0, &raw_buf, &raw_len, &action_fired);
            }
            const t_after = t0 + control_sequence_burst_timeout_ms + 1;
            for (typed_after) |byte| {
                const ing = decoder.feed(byte, .{ .now_ms = t_after, .paste_active = false, .cancel_pending = false });
                try drainDecoderIngress(&decoder, ing, t_after, &raw_buf, &raw_len, &action_fired);
            }
            try std.testing.expectEqualStrings(typed_after, raw_buf[0..raw_len]);
            try std.testing.expect(!action_fired);
        }

        // Arbitrary-length private CSI reply (parameter/intermediate bytes 0x20..0x3f)
        // never leaks within the burst window, and when unterminated never drops
        // printable typing fed after a gap longer than the burst timeout.
        var csi_params: [input_escape_parser_buffer_bytes]u8 = undefined;
        for (bytes, 0..) |b, i| csi_params[i] = 0x20 + (b & 0x1F);
        {
            var decoder = Decoder{};
            var raw_buf: [32]u8 = undefined;
            var action_fired = false;
            const raw = collectDecodedRawText(&decoder, &.{
                .{ .bytes = "\x1b[?", .delay_ms = 0 },
                .{ .bytes = csi_params[0..split], .delay_ms = 0 },
                .{ .bytes = csi_params[split..bytes.len], .delay_ms = 2 },
                .{ .bytes = "cEND", .delay_ms = 0 },
            }, &raw_buf, &action_fired);
            try std.testing.expectEqualStrings("END", raw);
            try std.testing.expect(!action_fired);
        }
        {
            var decoder = Decoder{};
            var raw_buf: [32]u8 = undefined;
            var raw_len: usize = 0;
            var action_fired = false;
            const t0: i64 = 100;
            for ("\x1b[?") |byte| {
                const ing = decoder.feed(byte, .{ .now_ms = t0, .paste_active = false, .cancel_pending = false });
                try drainDecoderIngress(&decoder, ing, t0, &raw_buf, &raw_len, &action_fired);
            }
            for (csi_params[0..bytes.len]) |byte| {
                const ing = decoder.feed(byte, .{ .now_ms = t0, .paste_active = false, .cancel_pending = false });
                try drainDecoderIngress(&decoder, ing, t0, &raw_buf, &raw_len, &action_fired);
            }
            const t_after = t0 + control_sequence_burst_timeout_ms + 1;
            for (typed_after) |byte| {
                const ing = decoder.feed(byte, .{ .now_ms = t_after, .paste_active = false, .cancel_pending = false });
                try drainDecoderIngress(&decoder, ing, t_after, &raw_buf, &raw_len, &action_fired);
            }
            try std.testing.expectEqualStrings(typed_after, raw_buf[0..raw_len]);
            try std.testing.expect(!action_fired);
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
            "\x1b_Gi=31;OK\x1b\\",
            "\x1b[99;5;117~",
            "\x1b[<0;999999;999999999M",
            "\x1b[?62;22;52c\x1b[>0;276;0c\x1b[24;80R\x1b[?31u\x1b[I\x1b[O",
            "\x1b]11;rgb:\x00\x00bbbb/cccc/dddd\x07END",
            "\x1b[27;5;117~\x1b[27;1:1u\x1b[27;4097:1u",
        }) ++ @import("fuzz_corpus").input_escape_parser.*),
    });
}

test "every saved input of the input_escape_parser fuzz target starts with the length of the bytes it holds, within its buffer" {
    try @import("fuzz_seed").expectSavedSlicesWithin(@import("fuzz_corpus").input_escape_parser, input_escape_parser_buffer_bytes);
}

test "unterminated control strings and CSI abandon after a short inter-byte gap without dropping user input" {
    // F-T7176-01: unterminated OSC 52 followed by typing after a short gap keeps all typed characters.
    {
        var decoder = Decoder{};
        var raw_buf: [64]u8 = undefined;
        var shortcut_fired = false;
        const raw = collectDecodedRawText(&decoder, &.{
            .{ .bytes = "\x1b]52;c;Zm9v", .delay_ms = 0 },
            .{ .bytes = "h", .delay_ms = 20 },
            .{ .bytes = "e", .delay_ms = 40 },
            .{ .bytes = "l", .delay_ms = 40 },
            .{ .bytes = "l", .delay_ms = 40 },
            .{ .bytes = "o", .delay_ms = 40 },
        }, &raw_buf, &shortcut_fired);
        try std.testing.expectEqualStrings("hello", raw);
        try std.testing.expect(!shortcut_fired);
    }

    // F-T7176-01 / feed-without-flush: even when the next key arrives before poll/flush runs,
    // an inter-byte gap past the burst timeout abandons the stale OSC and keeps the key.
    {
        var decoder = Decoder{};
        const t0: input_action.TerminalDecodeContext = .{ .now_ms = 100, .paste_active = false, .cancel_pending = false };
        for ("\x1b]52;c;Zm9v") |byte| _ = decoder.feed(byte, t0);
        const h = decoder.feed('h', .{ .now_ms = 120, .paste_active = false, .cancel_pending = false });
        try std.testing.expectEqual(@as(u8, 'h'), h.event.?.raw.byte);
    }

    // F-T7176-03: legacy Alt+Shift+X/P, Alt+_, Alt+], Alt+^ followed immediately by "abc"
    // fires the Alt chord and preserves "abc" without losing the shortcut or the text.
    const AltCase = struct { intro: []const u8, chord: []const u8 };
    const alt_cases = [_]AltCase{
        .{ .intro = "\x1bX", .chord = "alt+shift+x" },
        .{ .intro = "\x1bP", .chord = "alt+shift+p" },
        .{ .intro = "\x1b_", .chord = "alt+_" },
        .{ .intro = "\x1b]", .chord = "alt+]" },
        .{ .intro = "\x1b^", .chord = "alt+^" },
    };
    for (alt_cases) |case| {
        errdefer std.log.err("alt_case={s}", .{case.chord});
        for ([_]i64{ 0, 10, 30, 50, 200 }) |gap_ms| {
            errdefer std.log.err("gap_ms={d}", .{gap_ms});
            var decoder = Decoder{};
            var now_ms: i64 = 1;
            var saw_chord = false;
            var raw_buf: [32]u8 = undefined;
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
                        try std.testing.expect(replays <= 64);
                        ing = dec.feedReplay(replay, .{ .now_ms = t_ms, .paste_active = false, .cancel_pending = false });
                    }
                }
            }.run;

            for (case.intro) |byte| {
                const ing = decoder.feed(byte, .{ .now_ms = now_ms, .paste_active = false, .cancel_pending = false });
                try stepEvent(&decoder, ing, now_ms, case.chord, &saw_chord, &raw_buf, &raw_len);
            }
            if (gap_ms > 0) {
                now_ms += gap_ms;
                const fl = decoder.flush(now_ms, 30, false);
                try stepEvent(&decoder, fl, now_ms, case.chord, &saw_chord, &raw_buf, &raw_len);
            }
            for ("abc") |byte| {
                const ing = decoder.feed(byte, .{ .now_ms = now_ms, .paste_active = false, .cancel_pending = false });
                try stepEvent(&decoder, ing, now_ms, case.chord, &saw_chord, &raw_buf, &raw_len);
            }
            now_ms += 40;
            const fl = decoder.flush(now_ms, 30, false);
            try stepEvent(&decoder, fl, now_ms, case.chord, &saw_chord, &raw_buf, &raw_len);

            try std.testing.expect(saw_chord);
            try std.testing.expectEqualStrings("abc", raw_buf[0..raw_len]);
        }
    }

    // F-T7176-04: unterminated long CSI followed by typing after a short gap keeps the first letter ('h').
    {
        var decoder = Decoder{};
        const t0: input_action.TerminalDecodeContext = .{ .now_ms = 100, .paste_active = false, .cancel_pending = false };
        for ("\x1b[1;1;1;1;1;1;1;1;1;1;1;1;1;1;1;1;1;1;1;1;") |byte| _ = decoder.feed(byte, t0);
        var raw_buf: [16]u8 = undefined;
        var raw_len: usize = 0;
        for ("hello") |byte| {
            const ing = decoder.feed(byte, .{ .now_ms = 120, .paste_active = false, .cancel_pending = false });
            if (ing.event) |ev| switch (ev) {
                .raw => |r| {
                    raw_buf[raw_len] = r.byte;
                    raw_len += 1;
                },
                else => {},
            };
        }
        try std.testing.expectEqualStrings("hello", raw_buf[0..raw_len]);
    }

    // F-T7176-05: a user key typed inside the gap of a slow split OSC 52 / DCS / APC reply is kept.
    {
        var decoder = Decoder{};
        const t0: input_action.TerminalDecodeContext = .{ .now_ms = 100, .paste_active = false, .cancel_pending = false };
        for ("\x1b]52;c;") |byte| _ = decoder.feed(byte, t0);
        const z = decoder.feed('Z', .{ .now_ms = 130, .paste_active = false, .cancel_pending = false });
        try std.testing.expectEqual(@as(u8, 'Z'), z.event.?.raw.byte);
    }
    {
        // Bare DCS/APC introducer followed by 'Z' after 15 ms fires Alt chord and replays 'Z'.
        for ([_][]const u8{ "\x1bP", "\x1b_" }) |intro| {
            var decoder = Decoder{};
            const t0: input_action.TerminalDecodeContext = .{ .now_ms = 100, .paste_active = false, .cancel_pending = false };
            for (intro) |byte| _ = decoder.feed(byte, t0);
            const first = decoder.feed('Z', .{ .now_ms = 115, .paste_active = false, .cancel_pending = false });
            const replay = first.replay_byte_after_routing orelse return error.TestUnexpectedResult;
            try std.testing.expectEqual(@as(u8, 'Z'), replay);
            const z = decoder.feedReplay(replay, .{ .now_ms = 115, .paste_active = false, .cancel_pending = false });
            try std.testing.expectEqual(@as(u8, 'Z'), z.event.?.raw.byte);
        }
    }
    {
        // Invalid byte before `;` in OSC code (e.g. forwarded `\x1b]11Z`) preserves `'Z'`.
        var decoder = Decoder{};
        var raw_buf: [16]u8 = undefined;
        var shortcut_fired = false;
        const raw = collectDecodedRawText(&decoder, &.{
            .{ .bytes = "\x1b]11Z", .delay_ms = 0 },
        }, &raw_buf, &shortcut_fired);
        try std.testing.expectEqualStrings("Z", raw);
    }
}
