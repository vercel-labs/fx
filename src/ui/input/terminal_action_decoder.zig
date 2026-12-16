const std = @import("std");
const debug_trace = @import("../../core/shared/debug_trace.zig");
const input_action = @import("../../core/input/input_action.zig");
const shortcut_rules = @import("../../core/shortcuts/shortcuts.zig");
const escape_parser = @import("escape_parser.zig");
const shortcuts = @import("shortcuts.zig");
const paste_framing = @import("../../core/input/paste_framing.zig");

const mouse_report_escape_timeout_ms: i64 = 250;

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
    /// A legacy mouse report whose column or row byte was an Esc, which the
    /// next byte decides (`feedAfterX10Escape`).
    x10_escape: X10Escape = .none,

    const X10Escape = enum { none, column, row };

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
        return self.stage != 0 or self.late_marker.holds();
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
        if (self.stage == 0 and self.late_marker.next != null) {
            if (self.feedLateMarker(byte, context.now_ms, &ingress)) return ingress;
        }
        if (self.x10_escape != .none) {
            if (self.feedAfterX10Escape(byte, context, &ingress)) return ingress;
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

            if (byte == 0x1b) {
                self.started_ms = context.now_ms;
                self.cancel_pending = context.cancel_pending;
                ingress.discarded = .before_byte;
                return ingress;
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
