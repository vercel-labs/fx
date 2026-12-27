const std = @import("std");
const shortcut_rules = @import("../shortcuts/shortcuts.zig");
const question_prompt = @import("../agent/question_prompt.zig");
const approval_decision = @import("../permissions/approval_decision.zig");

/// Describes a mouse-wheel direction after terminal input has been decoded by UI.
pub const MouseWheel = enum {
    up,
    down,
};

pub const MousePointerKind = enum {
    press,
    drag,
    release,
};

pub const MousePointer = struct {
    kind: MousePointerKind,
    column: u16,
    row: u16,
    shift: bool = false,
    alt: bool = false,
    ctrl: bool = false,
};

pub const MoveKind = enum {
    character_left,
    character_right,
    word_left,
    word_right,
    line_start,
    line_end,
    draft_start,
    draft_end,
    paragraph_up,
    paragraph_down,
    visual_up,
    visual_down,
    page_up,
    page_down,
};

pub const MoveIntent = struct {
    kind: MoveKind,
    extend_selection: bool = false,
};

/// Layout-independent edit intent after UI translates a control sequence.
pub const ShortcutAction = union(enum) {
    move: MoveIntent,
    select_all,
    copy_selection,
    cut_selection,
    undo,
    redo,
    history_next,
    delete_backward,
    delete_forward,
    delete_word_left,
    delete_whitespace_word_left,
    delete_word_right,
    delete_to_line_start,
    delete_to_line_end,
    yank,
    redraw,
    insert_newline,
};

/// Typed result of UI-owned terminal escape decoding.
pub const Action = union(enum) {
    cursor_up,
    cursor_down,
    cursor_left,
    cursor_right,
    word_left,
    word_right,
    home,
    end,
    page_up,
    page_down,
    mouse_wheel: MouseWheel,
    mouse_pointer: MousePointer,
    delete_next,
    delete_word_left,
    delete_word_right,
    delete_to_line_start,
    delete_to_line_end,
    toggle_full_transcript,
    toggle_permission_mode,
    open_all_sessions,
    open_model_catalog,
    /// Ctrl+T: moves the current model to its next reasoning effort: from
    /// `default` through each level it lists, then back to `default`.
    cycle_effort,
    /// Ctrl+X: opens the agent list whatever the composer holds, or goes
    /// back from it while it is open.
    open_agent_list,
    insert_newline,
    paste_start,
    paste_end,
    composer_shortcut: ShortcutAction,
    remapped_byte: u8,
    escape,
    ignore,
};

/// Raw terminal input after UI has attached its layout-independent composer
/// fallback. Core still routes the byte through higher-priority product
/// surfaces before using the fallback.
pub const RawTerminalInput = struct {
    byte: u8,
    composer_shortcut: ?ShortcutAction = null,
    approval_action: ?approval_decision.Action = null,
    question_action: ?question_prompt.Action = null,
    /// True when this byte was replayed from an unclosed/malformed control
    /// string (`OSC`/`DCS`/`APC`/`PM`/`SOS`) or an untrusted upstream probe
    /// give-back rather than a direct user keystroke. Decision prompts, auth
    /// pickers, and question prompts must ignore it (RULES S1).
    from_control_string_replay: bool = false,
};

/// A decoded terminal action plus the state captured when its leading Escape
/// byte arrived. Core uses that state to preserve cancellation semantics.
const DecodedTerminalAction = struct {
    action: Action,
    composer_shortcut: ?ShortcutAction = null,
    approval_focused_edit: ?approval_decision.DraftAction = null,
    question_action: ?question_prompt.Action = null,
    cancel_pending: bool = false,
    /// True when any byte that contributed to this action carried untrusted
    /// replay provenance (unclosed control string or cursor-probe give-back).
    /// Decision and auth surfaces drop untrusted actions except safe escape
    /// and bracketed-paste framing (`RULES.md` S1).
    from_control_string_replay: bool = false,
};

/// The typed UI-to-Core terminal input boundary.
pub const TerminalInputEvent = union(enum) {
    paste_byte: u8,
    raw: RawTerminalInput,
    action: DecodedTerminalAction,
};

/// Quiet wait before a standalone bare Escape (`0x1b`) flushes as `.escape`
/// instead of pairing with a following byte as a legacy Alt/Meta key (RULES A4).
pub const escape_timeout_ms: i64 = 30;

/// Core-owned facts sampled before UI advances its terminal decoder.
pub const TerminalDecodeContext = struct {
    now_ms: i64,
    paste_active: bool,
    cancel_pending: bool,
    question_freeform_selected: bool = false,
    /// When true (decision or auth surface focused), an unclosed control-string
    /// introducer (`ESC ]`, `ESC P`, `ESC _`, `ESC ^`, `ESC X`) transitions to
    /// orphan-control-string discard instead of flushing as an Alt key and
    /// exposing stalled protocol tails as raw input (RULES S1).
    orphan_control_string: bool = false,
    /// True whenever any decision or auth surface is focused (independent of
    /// the DA1 fence window): bare 8-bit C1 controls outside UTF-8 (`0x9B`
    /// CSI, C1 control-string introducers, etc.) enter orphan discard instead
    /// of exposing raw digits as approval/question shortcuts (`RULES.md` S1).
    decision_surface_focused: bool = false,
    /// Session's canonical DA1 reply learned outside decision/auth surfaces
    /// (e.g. `\x1b[?62;22c`), used to reject noncanonical single-read DA1
    /// replies on focused decision surfaces (`RULES.md` D9, RULES S1).
    canonical_da1: []const u8 = "",
    /// Protocol-bound CPR drain fence: true on a focused decision/auth surface
    /// while earlier cursor probes could still have unread replies in flight
    /// (DA1 fence frame pending, DA1 reply not yet at ledger target, or ledger
    /// unknown). Any raw byte that can belong to a CPR (`[`, `0-9`, `;`, `?`,
    /// `R`, bare `0x9B`) or a timed-out bare `ESC` is marked untrusted until
    /// the fence clears, regardless of dribble timing (`RULES.md` S1).
    cpr_fence_active: bool = false,
    /// Per-byte provenance bit: true when this byte was released from an
    /// expected-reply hold (`theme_monitor`, `cursor_probe`) or an internal
    /// decoder give-back buffer rather than received directly as trusted user
    /// input (`RULES.md` A4, RULES S1).
    from_reply_hold: bool = false,
    /// When true (decision or auth surface focused), a partial bracketed-paste
    /// start marker (`ESC [`, `ESC [ 2`, `ESC [ 20`, `ESC [ 200`, or a `LateMarker`
    /// after `ESC`) never quiet-expires into raw typing; it ends only on a
    /// non-matching byte, Esc, or Ctrl+C (RULES S1).
    paste_marker_no_idle_timeout: bool = false,
    /// Bare-Escape expiry timeout in ms when evaluating an incoming byte against
    /// a held lone `0x1b` (`stage == 1`). When null, incoming bytes do not expire
    /// `stage == 1` by timestamp.
    escape_timeout_ms: ?i64 = null,
    /// Original wire arrival timestamp (ms) for a buffered Escape handed off
    /// from an upstream terminal reader (`theme_monitor`). When set, the
    /// arrival-triggered non-introducer cutoff measures age from this timestamp
    /// while `now_ms` stays the current clock for quiet-flush deadlines.
    escape_arrival_ms: ?i64 = null,
};

/// One terminal byte produces at most one event. When a decoded action must be
/// followed by the current byte, replay waits until Core routes that action so
/// admission and cancellation context are captured at the original boundary.
pub const TerminalInputIngress = struct {
    event: ?TerminalInputEvent = null,
    /// The chord this report names, set only with the event it came with. The
    /// event itself is unchanged, so an unassigned chord behaves as before.
    chord: ?shortcut_rules.Chord = null,
    interrupts_pending_text: bool = false,
    replay_byte_after_routing: ?u8 = null,
    /// Provenance bit for `replay_byte_after_routing`: true when that queued
    /// byte carried untrusted replay provenance and must keep it on recursive
    /// decode (`RULES.md` S1).
    replay_byte_untrusted: bool = false,
    /// Original wire arrival timestamp (ms) for `replay_byte_after_routing`,
    /// preserved when a buffered second Escape is replayed after the first expires.
    replay_byte_arrival_ms: ?i64 = null,
    /// Bytes the decoder dropped with no event, such as an escape sequence
    /// that its timeout cut short. A caller that counts dropped input counts
    /// them too (RULES D9).
    discarded: Discarded = .none,

    pub const Discarded = enum {
        none,
        /// Every byte since the last event.
        all,
        /// Every byte since the last event but the one just decoded, which
        /// starts a new sequence.
        before_byte,
    };

    pub fn setEvent(self: *TerminalInputIngress, event: TerminalInputEvent) void {
        std.debug.assert(self.event == null);
        self.event = event;
    }

    pub fn has_routing_work(self: TerminalInputIngress) bool {
        return self.event != null or
            self.interrupts_pending_text or
            self.replay_byte_after_routing != null;
    }
};

test "TerminalInputIngress reports only effectful routing work" {
    try std.testing.expect(!(TerminalInputIngress{}).has_routing_work());
    try std.testing.expect((TerminalInputIngress{
        .event = .{ .paste_byte = 'x' },
    }).has_routing_work());
    try std.testing.expect((TerminalInputIngress{
        .interrupts_pending_text = true,
    }).has_routing_work());
    try std.testing.expect((TerminalInputIngress{
        .replay_byte_after_routing = 0x1b,
    }).has_routing_work());
}
