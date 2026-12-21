const std = @import("std");
const input_action = @import("../../core/input/input_action.zig");
const shortcut_rules = @import("../../core/shortcuts/shortcuts.zig");

const InputEscapeAction = input_action.Action;
const MousePointerKind = input_action.MousePointerKind;

pub const MouseInput = struct {
    button: u16 = 0,
    column: u16 = 0,
    row: u16 = 0,
    sgr_bytes: u8 = 0,
    discard_remaining: u8 = 0,

    pub fn reset(self: *MouseInput) void {
        self.* = .{};
    }
};

fn appendCsiDigitSaturating(param: *u16, byte: u8) void {
    const digit: u16 = byte - '0';
    const multiplied = std.math.mul(u16, param.*, 10) catch std.math.maxInt(u16);
    param.* = std.math.add(u16, multiplied, digit) catch std.math.maxInt(u16);
}

const escape_meta_mask: u8 = 0x80;
const sgr_mouse_stage: u8 = 7;
const sgr_mouse_column_stage: u8 = 8;
const sgr_mouse_row_stage: u8 = 9;
const legacy_x10_button_stage: u8 = 10;
const legacy_x10_column_stage: u8 = 11;
const legacy_x10_row_stage: u8 = 12;
const discarded_sgr_mouse_stage: u8 = 13;
const discarded_x10_mouse_stage: u8 = 14;
const control_sequence_discard_stage: u8 = 15;
const kitty_escape_event_type_stage: u8 = 16;
const osc_code_stage: u8 = 17;
const control_string_escape_stage: u8 = 18;
const st_string_stage: u8 = 19;
const osc_payload_stage: u8 = 20;
const sgr_mouse_max_bytes: u8 = 18;
const kitty_up_key: u16 = 57352;
const kitty_down_key: u16 = 57353;
// Kitty reports every keypad key as its own function code. KP_SEPARATOR (57416),
// KP_INSERT (57425), and KP_BEGIN (57427) have no main-row equivalent fx can
// act on and stay unmapped.
const kp_0: u16 = 57399;
const kp_9: u16 = 57408;
const kp_decimal: u16 = 57409;
const kp_divide: u16 = 57410;
const kp_multiply: u16 = 57411;
const kp_subtract: u16 = 57412;
const kp_add: u16 = 57413;
const kp_enter: u16 = 57414;
const kp_equal: u16 = 57415;
const kp_left: u16 = 57417;
const kp_right: u16 = 57418;
const kp_up: u16 = 57419;
const kp_down: u16 = 57420;
const kp_page_up: u16 = 57421;
const kp_page_down: u16 = 57422;
const kp_home: u16 = 57423;
const kp_end: u16 = 57424;
const kp_delete: u16 = 57426;
const shift_modifier: u16 = 0x01;
const alt_modifier: u16 = 0x02;
const ctrl_modifier: u16 = 0x04;
const super_modifier: u16 = 0x08;

fn composerMove(kind: input_action.MoveKind, modifiers: u16) InputEscapeAction {
    return .{ .composer_shortcut = .{ .move = .{
        .kind = kind,
        .extend_selection = (modifiers & shift_modifier) != 0,
    } } };
}

fn modifiedArrowAction(byte: u8, modifiers: u16, meta_prefixed: bool) ?InputEscapeAction {
    if ((modifiers & super_modifier) != 0) return switch (byte) {
        'A' => composerMove(.draft_start, modifiers),
        'B' => composerMove(.draft_end, modifiers),
        'C' => composerMove(.line_end, modifiers),
        'D' => composerMove(.line_start, modifiers),
        'H' => composerMove(.draft_start, modifiers),
        'F' => composerMove(.draft_end, modifiers),
        else => null,
    };
    if (meta_prefixed or (modifiers & alt_modifier) != 0) return switch (byte) {
        'A' => composerMove(.paragraph_up, modifiers),
        'B' => composerMove(.paragraph_down, modifiers),
        'C' => composerMove(.word_right, modifiers),
        'D' => composerMove(.word_left, modifiers),
        else => null,
    };
    if ((modifiers & ctrl_modifier) != 0) return switch (byte) {
        'C' => composerMove(.word_right, modifiers),
        'D' => composerMove(.word_left, modifiers),
        'A' => composerMove(.visual_up, modifiers),
        'B' => composerMove(.visual_down, modifiers),
        'H' => composerMove(.draft_start, modifiers),
        'F' => composerMove(.draft_end, modifiers),
        else => null,
    };
    if ((modifiers & shift_modifier) != 0) return switch (byte) {
        'A' => composerMove(.visual_up, modifiers),
        'B' => composerMove(.visual_down, modifiers),
        'C' => composerMove(.character_right, modifiers),
        'D' => composerMove(.character_left, modifiers),
        'H' => composerMove(.line_start, modifiers),
        'F' => composerMove(.line_end, modifiers),
        else => null,
    };
    return null;
}

fn ctrlOKeyAction(meta_prefixed: bool, modifiers: u16) InputEscapeAction {
    if (!meta_prefixed and modifiers == 0x04) return .toggle_full_transcript;
    return .ignore;
}

// A keypad key must behave as its non-keypad equivalent, so each keypad code is
// translated to the main-row character or navigation letter and resolved with
// the same logic the main row uses.
const keypad_supported_modifiers: u16 = shift_modifier | alt_modifier | ctrl_modifier | super_modifier;

fn keypadCharacterKey(keycode: u16) ?u8 {
    if (keycode >= kp_0 and keycode <= kp_9) return @intCast('0' + (keycode - kp_0));
    return switch (keycode) {
        kp_decimal => '.',
        kp_divide => '/',
        kp_multiply => '*',
        kp_subtract => '-',
        kp_add => '+',
        kp_equal => '=',
        else => null,
    };
}

fn keypadNavigationKey(keycode: u16) ?u8 {
    return switch (keycode) {
        kp_up => 'A',
        kp_down => 'B',
        kp_right => 'C',
        kp_left => 'D',
        kp_home => 'H',
        kp_end => 'F',
        else => null,
    };
}

// The plain navigation mapping. Every encoding that reports navigation keys
// resolves through this one table: CSI finals, application-keypad SS3 bytes,
// and kitty keypad codes.
fn plainNavigationAction(letter: u8) InputEscapeAction {
    return switch (letter) {
        'A' => .cursor_up,
        'B' => .cursor_down,
        'C' => .cursor_right,
        'D' => .cursor_left,
        'H' => .home,
        'F' => .end,
        else => unreachable,
    };
}

// Reuse the main-row arrow mapping so Shift extends the selection and
// Ctrl/Alt/Super keep their word, paragraph, and draft jumps.
fn navigationKeyAction(letter: u8, modifiers: u16, meta_prefixed: bool) InputEscapeAction {
    const plain = plainNavigationAction(letter);
    if (!meta_prefixed and modifiers == 0) return plain;
    return modifiedArrowAction(letter, modifiers, meta_prefixed) orelse plain;
}

fn pageKeyAction(keycode: u16, modifiers: u16) InputEscapeAction {
    const kind: input_action.MoveKind = if (keycode == kp_page_up) .page_up else .page_down;
    if (modifiers != 0) return composerMove(kind, modifiers);
    return if (keycode == kp_page_up) .page_up else .page_down;
}

// Strip Caps Lock (bit 6) and Num Lock (bit 7): lock states, not modifiers.
const modifier_mask_without_locks: u16 = 0x3F;

fn stripLockModifiers(modifiers: u16) u16 {
    return modifiers & modifier_mask_without_locks;
}

// Keypad Delete mirrors the main-row `ESC[3~` family.
fn forwardDeleteKeyAction(modifiers: u16) InputEscapeAction {
    if ((modifiers & super_modifier) != 0) return .delete_to_line_end;
    if ((modifiers & (alt_modifier | ctrl_modifier)) != 0) return .delete_word_right;
    return if (modifiers == 0) .delete_next else .ignore;
}

fn tildeKeyAction(keycode: u16, modifiers: u16) InputEscapeAction {
    const mods = stripLockModifiers(modifiers);
    if (keycode == 3) return forwardDeleteKeyAction(mods);
    if (mods != 0) return switch (keycode) {
        1, 7 => composerMove(
            if ((mods & ctrl_modifier) != 0) .draft_start else .line_start,
            mods,
        ),
        4, 8 => composerMove(
            if ((mods & ctrl_modifier) != 0) .draft_end else .line_end,
            mods,
        ),
        5 => composerMove(.page_up, mods),
        6 => composerMove(.page_down, mods),
        else => .ignore,
    };
    return switch (keycode) {
        1, 7 => .home,
        4, 8 => .end,
        5 => .page_up,
        6 => .page_down,
        else => .ignore,
    };
}

fn navigationFinalKeyAction(byte: u8, modifiers: u16, meta_prefixed: bool) ?InputEscapeAction {
    const mods = stripLockModifiers(modifiers);
    if (byte == 'Z' and mods != 0) return .toggle_permission_mode;
    if (modifiedArrowAction(byte, mods, meta_prefixed)) |action| return action;
    return switch (byte) {
        'A', 'B', 'C', 'D', 'H', 'F' => plainNavigationAction(byte),
        else => null,
    };
}

// Resolve a Kitty CSI u report (`ESC[<keycode>;<mod>u`). Shared by the
// single-parameter and modifier stages, and never returns null so the leading
// ESC's pending-cancel is always cleared.
fn kittyUnicodeKeyAction(keycode: u16, modifiers: u16, meta_prefixed: bool) InputEscapeAction {
    const mods = stripLockModifiers(modifiers);
    if (keycode == 27 and mods == 0) return .escape;
    // Hyper and Meta survive the lock-state mask, so a keypad key held with one
    // of them keeps today's behavior instead of typing text or moving the caret.
    if ((mods & ~keypad_supported_modifiers) == 0) {
        if (keypadCharacterKey(keycode)) |byte| {
            // Only a bare or Shift-modified keypad press types text, matching
            // the main row where modified digits and operators are not text.
            if (!meta_prefixed and (mods & ~shift_modifier) == 0) return .{ .remapped_byte = byte };
        } else if (keypadNavigationKey(keycode)) |letter| {
            return navigationKeyAction(letter, mods, meta_prefixed);
        } else if (keycode == kp_page_up or keycode == kp_page_down) {
            return pageKeyAction(keycode, mods);
        } else if (keycode == kp_enter) {
            // Reuse the main-row Enter branch: Ctrl submits, Shift and Alt
            // insert a newline, and a bare press submits.
            return kittyUnicodeKeyAction(13, modifiers, meta_prefixed);
        } else if (keycode == kp_delete) {
            return forwardDeleteKeyAction(mods);
        }
    }
    if (keycode == kitty_up_key or keycode == kitty_down_key) {
        if (meta_prefixed or mods != 0) {
            return modifiedArrowAction(
                if (keycode == kitty_up_key) 'A' else 'B',
                mods,
                meta_prefixed,
            ) orelse .ignore;
        }
        return if (keycode == kitty_up_key) .cursor_up else .cursor_down;
    }
    if (keycode == 13 and mods == ctrl_modifier and !meta_prefixed) return .{ .remapped_byte = '\r' };
    if (keycode == 13 and (mods & (shift_modifier | alt_modifier)) != 0) {
        return .insert_newline;
    }
    if (keycode == ' ' and mods == shift_modifier and !meta_prefixed) return .{ .remapped_byte = ' ' };
    if ((keycode == 'a' or keycode == 'A') and (mods & super_modifier) != 0) {
        return .{ .composer_shortcut = .select_all };
    }
    if ((keycode == 'c' or keycode == 'C') and (mods & super_modifier) != 0) {
        return .{ .composer_shortcut = .copy_selection };
    }
    if ((keycode == 'x' or keycode == 'X') and (mods & super_modifier) != 0) {
        return .{ .composer_shortcut = .cut_selection };
    }
    if ((keycode == 'z' or keycode == 'Z') and (mods & super_modifier) != 0) {
        return .{ .composer_shortcut = if ((mods & shift_modifier) != 0) .redo else .undo };
    }
    if ((mods & (shift_modifier | ctrl_modifier)) ==
        (shift_modifier | ctrl_modifier))
    {
        if (keycode == 'a' or keycode == 'A') return composerMove(.line_start, mods);
        if (keycode == 'b' or keycode == 'B') return composerMove(.character_left, mods);
        if (keycode == 'e' or keycode == 'E') return composerMove(.line_end, mods);
        if (keycode == 'f' or keycode == 'F') return composerMove(.character_right, mods);
    }
    if (keycode == 'b' and (mods & alt_modifier) != 0) {
        if ((mods & shift_modifier) != 0) return composerMove(.word_left, mods);
        return .word_left;
    }
    if (keycode == 'f' and (mods & alt_modifier) != 0) {
        if ((mods & shift_modifier) != 0) return composerMove(.word_right, mods);
        return .word_right;
    }
    if ((keycode == 'd' or keycode == 'D') and (meta_prefixed or (mods & 0x02) != 0)) return .delete_word_right;
    if (keycode == 'o' or keycode == 'O') return ctrlOKeyAction(meta_prefixed, mods);
    if ((keycode == 'r' or keycode == 'R') and (mods & 0x08) != 0) return .open_all_sessions;
    if (keycode == 9 and (mods & 0x01) != 0) return .toggle_permission_mode;
    if ((mods & 0x04) != 0) {
        if (keycode == '_') return .{ .remapped_byte = 31 };
        if (keycode >= 'a' and keycode <= 'z') return .{ .remapped_byte = @intCast(keycode - 96) };
        if (keycode >= 'A' and keycode <= 'Z') return .{ .remapped_byte = @intCast(keycode - 64) };
    }
    if (keycode == 127 and (mods & super_modifier) != 0) return .delete_to_line_start;
    if (keycode == 127 and (mods & (alt_modifier | ctrl_modifier)) != 0) return .delete_word_left;
    if (keycode == 13) return .{ .remapped_byte = '\r' };
    if (keycode == 9) return .{ .remapped_byte = '\t' };
    if (keycode == 127) return .{ .remapped_byte = 127 };
    return .ignore;
}

pub fn controlByteFeatureAction(byte: u8) ?InputEscapeAction {
    return switch (byte) {
        15 => .toggle_full_transcript,
        16 => .open_model_catalog,
        20 => .cycle_effort,
        24 => .open_agent_list,
        else => null,
    };
}

pub const MouseReportDiscardResult = enum {
    pending,
    report_end,
    bound,
    restart,
};

fn baseEscapeStage(stage: u8) u8 {
    return stage & ~escape_meta_mask;
}

fn hasMetaPrefix(stage: u8) bool {
    return (stage & escape_meta_mask) != 0;
}

fn setBaseEscapeStage(stage: *u8, base: u8) void {
    stage.* = (stage.* & escape_meta_mask) | base;
}

/// Whether a legacy (X10) mouse report waits for its button byte.
pub fn isLegacyX10ButtonStage(stage: u8) bool {
    return baseEscapeStage(stage) == legacy_x10_button_stage;
}

/// Whether a legacy (X10) mouse report waits for its row byte, its last.
pub fn isLegacyX10RowStage(stage: u8) bool {
    return baseEscapeStage(stage) == legacy_x10_row_stage;
}

pub fn isLegacyX10PayloadStage(stage: u8) bool {
    return switch (baseEscapeStage(stage)) {
        legacy_x10_button_stage,
        legacy_x10_column_stage,
        legacy_x10_row_stage,
        => true,
        else => false,
    };
}

pub fn isMouseReportPayloadStage(stage: u8) bool {
    return switch (baseEscapeStage(stage)) {
        sgr_mouse_stage,
        sgr_mouse_column_stage,
        sgr_mouse_row_stage,
        legacy_x10_button_stage,
        legacy_x10_column_stage,
        legacy_x10_row_stage,
        => true,
        else => false,
    };
}

pub fn isMouseReportDiscardStage(stage: u8) bool {
    return switch (baseEscapeStage(stage)) {
        discarded_sgr_mouse_stage,
        discarded_x10_mouse_stage,
        => true,
        else => false,
    };
}

pub fn isBareEscapeStage(stage: u8) bool {
    return baseEscapeStage(stage) == 1;
}

pub fn isControlSequenceDiscardStage(stage: u8) bool {
    return baseEscapeStage(stage) == control_sequence_discard_stage;
}

pub fn isControlStringStage(stage: u8) bool {
    return switch (baseEscapeStage(stage)) {
        osc_code_stage,
        osc_payload_stage,
        control_string_escape_stage,
        st_string_stage,
        => true,
        else => false,
    };
}

pub fn isControlStringEscapeStage(stage: u8) bool {
    return baseEscapeStage(stage) == control_string_escape_stage;
}

/// Whether the decoder is inside a control string or CSI discard burst that
/// abandons on a short inter-byte gap so typing after a cut reply is never lost.
pub fn isControlStringBurstStage(stage: u8) bool {
    return isControlSequenceDiscardStage(stage) or isControlStringStage(stage);
}

/// Whether `byte` breaks an in-progress OSC numeric code before `;`
/// (`ESC ] <digits> ; ...`), such as `ESC ] a` (Alt+]) or `ESC ] 11 Z`.
pub fn breaksOscCode(stage: u8, byte: u8) bool {
    if (baseEscapeStage(stage) != osc_code_stage) return false;
    return switch (byte) {
        '0'...'9', ';', 0x07, 0x18, 0x1a, 0x1b => false,
        else => true,
    };
}

/// Whether the first byte after an ST control-string introducer (`ESC P`,
/// `ESC _`, `ESC ^`, `ESC X`) should be buffered for Alt-chord replay if no
/// `ESC \` arrives within the burst timeout.
pub fn shouldBufferAltStringReplay(stage: u8, introducer: u16, payload_len: u16, byte: u8) bool {
    if (baseEscapeStage(stage) != st_string_stage or payload_len != 0 or hasMetaPrefix(stage) or introducer > 0xFF) return false;
    if (byte == 0x1b or byte == 0x18 or byte == 0x1a) return false;
    return switch (@as(u8, @intCast(introducer))) {
        '_' => byte != 'G',
        'P' => !((byte >= 0x20 and byte <= 0x3f) or byte == 'q'),
        '^', 'X' => true,
        else => false,
    };
}

/// If a control-string introducer (`ESC ]`, `ESC P`, `ESC _`, `ESC ^`, `ESC X`)
/// ended with zero payload bytes, return its legacy Alt chord so a user
/// shortcut bound to that key still works without leaking text.
pub fn controlStringIntroducerAltChord(stage: u8, introducer: u16, payload_len: u16) ?shortcut_rules.Chord {
    if (payload_len != 0 or hasMetaPrefix(stage) or introducer > 0xFF) return null;
    return switch (baseEscapeStage(stage)) {
        osc_code_stage, st_string_stage => shortcut_rules.fromLegacyAlt(@intCast(introducer)),
        else => null,
    };
}

/// Whether an unfinished sequence, as `stage` and its parameters hold it, is
/// the start of a bracketed paste's start marker, `ESC [ 200 ~`. In the CSI
/// parameter stage, `digit_count` counts the digits that `param` holds. An
/// Esc right before it makes it meta-prefixed, and `consumeKeyReport` still
/// decodes it as the start marker, so its start is one too.
/// Whether the unfinished sequence holds digits of a bracketed paste's start
/// marker: `ESC [ 2`, `ESC [ 20`, or `ESC [ 200`.
pub fn holdsPasteStartMarkerDigits(stage: u8, param: u16, digit_count: u16) bool {
    return baseEscapeStage(stage) == 3 and startsPasteStartMarker(stage, param, digit_count);
}

/// Whether the unfinished sequence is `ESC [` with nothing after it.
pub fn isControlSequenceIntroducerStage(stage: u8) bool {
    return baseEscapeStage(stage) == 2;
}

pub fn startsPasteStartMarker(stage: u8, param: u16, digit_count: u16) bool {
    return switch (baseEscapeStage(stage)) {
        1, 2 => true,
        3 => (digit_count == 1 and param == 2) or
            (digit_count == 2 and param == 20) or
            (digit_count == 3 and param == 200),
        else => false,
    };
}

fn resetMouseEscapeDecode(stage: *u8, param: *u16, param2: *u16, mouse: *MouseInput) void {
    stage.* = 0;
    param.* = 0;
    param2.* = 0;
    mouse.reset();
}

fn beginControlSequenceDiscard(
    stage: *u8,
    param: *u16,
    param2: *u16,
    mouse: *MouseInput,
    byte: u8,
) ?InputEscapeAction {
    if (byte >= 0x40 and byte <= 0x7e) {
        resetMouseEscapeDecode(stage, param, param2, mouse);
        return .ignore;
    }
    if (byte >= 0x20 and byte <= 0x3f) {
        setBaseEscapeStage(stage, control_sequence_discard_stage);
        param.* = 1;
        param2.* = 0;
        mouse.reset();
        return null;
    }
    resetMouseEscapeDecode(stage, param, param2, mouse);
    return .ignore;
}

fn consumeControlSequenceDiscardByte(
    stage: *u8,
    param: *u16,
    param2: *u16,
    mouse: *MouseInput,
    byte: u8,
) ?InputEscapeAction {
    if (byte >= 0x40 and byte <= 0x7e) {
        resetMouseEscapeDecode(stage, param, param2, mouse);
        return .ignore;
    }
    if (byte < 0x20 or byte > 0x3f) {
        resetMouseEscapeDecode(stage, param, param2, mouse);
        return .ignore;
    }

    return null;
}

pub fn beginMouseReportDiscard(stage: *u8, param: *u16, param2: *u16, mouse: *MouseInput) bool {
    const remaining = switch (baseEscapeStage(stage.*)) {
        sgr_mouse_stage,
        sgr_mouse_column_stage,
        sgr_mouse_row_stage,
        => sgr_mouse_max_bytes -| mouse.sgr_bytes,
        legacy_x10_button_stage => 3,
        legacy_x10_column_stage => 2,
        legacy_x10_row_stage => 1,
        else => return false,
    };
    if (remaining == 0) {
        resetMouseEscapeDecode(stage, param, param2, mouse);
        return true;
    }

    mouse.discard_remaining = remaining;
    param.* = 0;
    param2.* = 0;
    if (isLegacyX10PayloadStage(stage.*)) {
        setBaseEscapeStage(stage, discarded_x10_mouse_stage);
    } else {
        setBaseEscapeStage(stage, discarded_sgr_mouse_stage);
    }
    return true;
}

pub fn consumeMouseReportDiscardByte(
    stage: *u8,
    param: *u16,
    param2: *u16,
    mouse: *MouseInput,
    byte: u8,
) MouseReportDiscardResult {
    std.debug.assert(isMouseReportDiscardStage(stage.*));
    if (byte == 0x1b) {
        resetMouseEscapeDecode(stage, param, param2, mouse);
        stage.* = 1;
        return .restart;
    }

    if (baseEscapeStage(stage.*) == discarded_sgr_mouse_stage and (byte == 'M' or byte == 'm')) {
        resetMouseEscapeDecode(stage, param, param2, mouse);
        return .report_end;
    }

    std.debug.assert(mouse.discard_remaining > 0);
    mouse.discard_remaining -= 1;
    if (mouse.discard_remaining != 0) return .pending;

    resetMouseEscapeDecode(stage, param, param2, mouse);
    return .bound;
}

fn noteSgrMouseByte(mouse: *MouseInput) bool {
    if (mouse.sgr_bytes == sgr_mouse_max_bytes) return false;
    mouse.sgr_bytes += 1;
    return true;
}

fn sgrMouseAction(button: u16, column: u16, row: u16, terminator: u8) InputEscapeAction {
    if (column == 0 or row == 0) return .ignore;
    if ((button & 64) != 0) {
        if (terminator != 'M') return .ignore;
        return switch (button & 0b11) {
            0 => .{ .mouse_wheel = .up },
            1 => .{ .mouse_wheel = .down },
            else => .ignore,
        };
    }
    if ((button & 0b11) != 0) return .ignore;

    const kind: MousePointerKind = if (terminator == 'm')
        .release
    else if (terminator == 'M' and (button & 32) != 0)
        .drag
    else if (terminator == 'M')
        .press
    else
        return .ignore;
    return .{ .mouse_pointer = .{
        .kind = kind,
        .column = column,
        .row = row,
        .shift = (button & 4) != 0,
        .alt = (button & 8) != 0,
        .ctrl = (button & 16) != 0,
    } };
}

pub fn consumeInputEscapeByte(stage: *u8, param: *u16, param2: *u16, byte: u8) ?InputEscapeAction {
    var mouse = MouseInput{};
    return consumeInputEscapeByteWithMouse(stage, param, param2, &mouse, byte);
}

pub fn consumeInputEscapeByteWithMouse(
    stage: *u8,
    param: *u16,
    param2: *u16,
    mouse: *MouseInput,
    byte: u8,
) ?InputEscapeAction {
    var chord: ?shortcut_rules.Chord = null;
    return consumeKeyReport(stage, param, param2, mouse, byte, &chord);
}

pub fn consumeKeyReport(
    stage: *u8,
    param: *u16,
    param2: *u16,
    mouse: *MouseInput,
    byte: u8,
    chord: *?shortcut_rules.Chord,
) ?InputEscapeAction {
    chord.* = null;
    const base_stage = baseEscapeStage(stage.*);
    if (base_stage == 0) return null;
    if (byte == 0x1b and base_stage != 1 and !isLegacyX10PayloadStage(stage.*) and !isControlStringStage(stage.*)) {
        stage.* = 1;
        param.* = 0;
        param2.* = 0;
        mouse.reset();
        return null;
    }

    switch (base_stage) {
        1 => {
            chord.* = if (hasMetaPrefix(stage.*)) null else shortcut_rules.fromLegacyAlt(byte);
            if (byte == '[') {
                setBaseEscapeStage(stage, 2);
                param.* = 0;
                param2.* = 0;
                mouse.reset();
                return null;
            }
            if (byte == 'O') {
                setBaseEscapeStage(stage, 4);
                param.* = 0;
                param2.* = 0;
                return null;
            }
            if (byte == ']') {
                chord.* = null;
                setBaseEscapeStage(stage, osc_code_stage);
                param.* = byte;
                param2.* = 0;
                mouse.reset();
                return null;
            }
            if (byte == 'P' or byte == '_' or byte == '^' or byte == 'X') {
                chord.* = null;
                setBaseEscapeStage(stage, st_string_stage);
                param.* = byte;
                param2.* = 0;
                mouse.reset();
                return null;
            }
            if (byte == '\r' or byte == '\n') {
                stage.* = 0;
                param.* = 0;
                param2.* = 0;
                return .insert_newline;
            }
            if (byte == 'o') {
                stage.* = 0;
                param.* = 0;
                param2.* = 0;
                // ESC o is Meta-O, not a Ctrl-O terminal report.
                return .ignore;
            }
            if (byte == 'b') {
                stage.* = 0;
                param.* = 0;
                param2.* = 0;
                return .word_left;
            }
            if (byte == 'f') {
                stage.* = 0;
                param.* = 0;
                param2.* = 0;
                return .word_right;
            }
            if (byte == 'd') {
                stage.* = 0;
                param.* = 0;
                param2.* = 0;
                return .{ .composer_shortcut = .delete_word_right };
            }
            if (byte == 0x7f or byte == 0x08) {
                stage.* = 0;
                param.* = 0;
                param2.* = 0;
                return .delete_word_left;
            }
            if (byte == 0x1b) {
                stage.* = escape_meta_mask | 1;
                return null;
            }
            stage.* = 0;
            param.* = 0;
            param2.* = 0;
            return .ignore;
        },
        2 => {
            chord.* = shortcut_rules.fromNavigationFinal(byte, 0, hasMetaPrefix(stage.*));
            const meta_prefixed = hasMetaPrefix(stage.*);
            const action: ?InputEscapeAction = switch (byte) {
                'A', 'B', 'C', 'D' => if (meta_prefixed)
                    modifiedArrowAction(byte, 0, true)
                else
                    plainNavigationAction(byte),
                'H', 'F' => plainNavigationAction(byte),
                'Z' => .toggle_permission_mode,
                '<' => {
                    mouse.reset();
                    setBaseEscapeStage(stage, sgr_mouse_stage);
                    return null;
                },
                'M' => {
                    mouse.reset();
                    setBaseEscapeStage(stage, legacy_x10_button_stage);
                    return null;
                },
                '?' => {
                    return beginControlSequenceDiscard(stage, param, param2, mouse, byte);
                },
                '0'...'9' => {
                    param.* = byte - '0';
                    param2.* = 1;
                    setBaseEscapeStage(stage, 3);
                    return null;
                },
                else => return beginControlSequenceDiscard(stage, param, param2, mouse, byte),
            };
            stage.* = 0;
            param.* = 0;
            param2.* = 0;
            return action;
        },
        control_sequence_discard_stage => {
            return consumeControlSequenceDiscardByte(stage, param, param2, mouse, byte);
        },
        3 => {
            if (byte >= '0' and byte <= '9') {
                appendCsiDigitSaturating(param, byte);
                if (param2.* < std.math.maxInt(u16)) param2.* += 1;
                return null;
            }

            if (byte == ';') {
                param2.* = param.*;
                param.* = 0;
                setBaseEscapeStage(stage, 5);
                return null;
            }

            if (byte == 'u') {
                const meta_prefixed = hasMetaPrefix(stage.*);
                const value = param.*;
                resetMouseEscapeDecode(stage, param, param2, mouse);
                // Single-parameter CSI u: no `;`, so modifiers == 0.
                return kittyUnicodeKeyAction(value, 0, meta_prefixed);
            }
            if (byte != '~') return beginControlSequenceDiscard(stage, param, param2, mouse, byte);

            const value = param.*;
            const digit_count = param2.*;
            chord.* = shortcut_rules.fromTildeCode(value, 0, hasMetaPrefix(stage.*));
            resetMouseEscapeDecode(stage, param, param2, mouse);
            if (digit_count == 3 and value == 200) return .paste_start;
            if (digit_count == 3 and value == 201) return .paste_end;

            return switch (value) {
                1, 7 => .home,
                3 => .delete_next,
                4, 8 => .end,
                5 => .page_up,
                6 => .page_down,
                else => .ignore,
            };
        },
        4 => {
            chord.* = shortcut_rules.fromSs3Final(byte, hasMetaPrefix(stage.*));
            const meta_prefixed = hasMetaPrefix(stage.*);
            const action: InputEscapeAction = switch (byte) {
                'A', 'B', 'C', 'D' => if (meta_prefixed)
                    modifiedArrowAction(byte, 0, true) orelse .ignore
                else
                    plainNavigationAction(byte),
                'H', 'F' => plainNavigationAction(byte),
                // A terminal left in keypad application mode reports `ESC O`
                // followed by these bytes, which must decode exactly like the
                // kitty keypad codes.
                'p'...'y' => .{ .remapped_byte = @intCast('0' + (byte - 'p')) },
                'l' => .{ .remapped_byte = ',' },
                'n' => .{ .remapped_byte = '.' },
                'j' => .{ .remapped_byte = '*' },
                'k' => .{ .remapped_byte = '+' },
                'm' => .{ .remapped_byte = '-' },
                'o' => .{ .remapped_byte = '/' },
                'M' => .{ .remapped_byte = '\r' },
                'X' => .{ .remapped_byte = '=' },
                else => return beginControlSequenceDiscard(stage, param, param2, mouse, byte),
            };
            resetMouseEscapeDecode(stage, param, param2, mouse);
            return action;
        },
        5 => {
            if (byte >= '0' and byte <= '9') {
                appendCsiDigitSaturating(param, byte);
                return null;
            }

            if (byte == ';') {
                // Only `ESC[27;modifier;keycode~` is xterm modifyOtherKeys;
                // other three-parameter CSI sequences (such as `ESC[99;5;117~`)
                // must be discarded rather than decoded as a shortcut.
                if (param2.* != 27) {
                    return beginControlSequenceDiscard(stage, param, param2, mouse, byte);
                }
                param2.* = param.*;
                param.* = 0;
                setBaseEscapeStage(stage, 6);
                return null;
            }

            // Kitty reports key event types as a colon-qualified modifier, e.g.
            // `ESC[27;1:1u` for an Escape key press. The keycode stays in
            // param2 and the modifiers move into param with the event type.
            if (byte == ':') {
                const raw_modifiers = if (param.* > 0) param.* - 1 else 0;
                if (raw_modifiers > 0xFF) {
                    return beginControlSequenceDiscard(stage, param, param2, mouse, byte);
                }
                param.* = raw_modifiers << 4;
                setBaseEscapeStage(stage, kitty_escape_event_type_stage);
                return null;
            }

            if (byte == 'u') {
                const meta_prefixed = hasMetaPrefix(stage.*);
                const keycode = param2.*;
                const modifiers = if (param.* > 0) param.* - 1 else 0;
                chord.* = shortcut_rules.fromKitty(keycode, modifiers, meta_prefixed);
                resetMouseEscapeDecode(stage, param, param2, mouse);
                return kittyUnicodeKeyAction(keycode, modifiers, meta_prefixed);
            }

            if (byte == '~') {
                const keycode = param2.*;
                const modifiers = if (param.* > 0) param.* - 1 else 0;
                chord.* = shortcut_rules.fromTildeCode(keycode, modifiers, hasMetaPrefix(stage.*));
                resetMouseEscapeDecode(stage, param, param2, mouse);
                return tildeKeyAction(keycode, modifiers);
            }

            const meta_prefixed = hasMetaPrefix(stage.*);
            const modifiers = if (param.* > 0) param.* - 1 else 0;
            chord.* = shortcut_rules.fromNavigationFinal(byte, modifiers, meta_prefixed);
            const action = navigationFinalKeyAction(byte, modifiers, meta_prefixed) orelse
                return beginControlSequenceDiscard(stage, param, param2, mouse, byte);
            resetMouseEscapeDecode(stage, param, param2, mouse);
            return action;
        },
        // Stage 6: third parameter (e.g. modifyOtherKeys: ESC[27;modifier;keycode~)
        6 => {
            if (byte >= '0' and byte <= '9') {
                appendCsiDigitSaturating(param, byte);
                return null;
            }

            if (byte == '~') {
                const meta_prefixed = hasMetaPrefix(stage.*);
                const keycode = param.*;
                const modifiers = if (param2.* > 0) param2.* - 1 else 0;
                chord.* = shortcut_rules.fromKitty(keycode, modifiers, meta_prefixed);
                resetMouseEscapeDecode(stage, param, param2, mouse);
                return kittyUnicodeKeyAction(keycode, modifiers, meta_prefixed);
            }

            return beginControlSequenceDiscard(stage, param, param2, mouse, byte);
        },
        // Kitty key reports with an event type: `ESC[<keycode>;modifier:event-type (u|~|nav)`.
        // Only press (1) and repeat (2) are actionable; release (3) must not
        // close a panel or move the caret.
        kitty_escape_event_type_stage => {
            if (byte >= '0' and byte <= '9') {
                // The low nibble holds the event type while the high bits hold
                // the modifiers. Accumulate instead of overwriting so a
                // multi-digit event type stays out of the actionable range.
                const event_digits = (param.* & 0x0F) * 10 + (byte - '0');
                param.* = (param.* & 0xFFF0) | @min(event_digits, 0x0F);
                return null;
            }
            const meta_prefixed = hasMetaPrefix(stage.*);
            const keycode = param2.*;
            const modifiers = param.* >> 4;
            const event_type = param.* & 0x0F;
            const actionable = event_type == 1 or event_type == 2;
            if (byte == 'u') {
                resetMouseEscapeDecode(stage, param, param2, mouse);
                if (!actionable) return .ignore;
                chord.* = shortcut_rules.fromKitty(keycode, modifiers, meta_prefixed);
                return kittyUnicodeKeyAction(keycode, modifiers, meta_prefixed);
            }
            if (byte == '~') {
                resetMouseEscapeDecode(stage, param, param2, mouse);
                if (!actionable) return .ignore;
                chord.* = shortcut_rules.fromTildeCode(keycode, modifiers, meta_prefixed);
                return tildeKeyAction(keycode, modifiers);
            }
            if (navigationFinalKeyAction(byte, modifiers, meta_prefixed)) |action| {
                resetMouseEscapeDecode(stage, param, param2, mouse);
                if (!actionable) return .ignore;
                chord.* = shortcut_rules.fromNavigationFinal(byte, modifiers, meta_prefixed);
                return action;
            }
            return beginControlSequenceDiscard(stage, param, param2, mouse, byte);
        },
        // SGR mouse: ESC [ < button ; column ; row M/m.
        sgr_mouse_stage => {
            if (!noteSgrMouseByte(mouse) or mouse.sgr_bytes == sgr_mouse_max_bytes) {
                return beginControlSequenceDiscard(stage, param, param2, mouse, byte);
            }
            if (byte >= '0' and byte <= '9') {
                appendCsiDigitSaturating(&mouse.button, byte);
                return null;
            }
            if (byte == ';') {
                setBaseEscapeStage(stage, sgr_mouse_column_stage);
                return null;
            }
            return beginControlSequenceDiscard(stage, param, param2, mouse, byte);
        },
        sgr_mouse_column_stage => {
            if (!noteSgrMouseByte(mouse) or mouse.sgr_bytes == sgr_mouse_max_bytes) {
                return beginControlSequenceDiscard(stage, param, param2, mouse, byte);
            }
            if (byte >= '0' and byte <= '9') {
                appendCsiDigitSaturating(&mouse.column, byte);
                return null;
            }
            if (byte == ';') {
                setBaseEscapeStage(stage, sgr_mouse_row_stage);
                return null;
            }
            return beginControlSequenceDiscard(stage, param, param2, mouse, byte);
        },
        sgr_mouse_row_stage => {
            if (!noteSgrMouseByte(mouse)) {
                return beginControlSequenceDiscard(stage, param, param2, mouse, byte);
            }
            if (byte >= '0' and byte <= '9') {
                if (mouse.sgr_bytes == sgr_mouse_max_bytes) {
                    return beginControlSequenceDiscard(stage, param, param2, mouse, byte);
                }
                appendCsiDigitSaturating(&mouse.row, byte);
                return null;
            }
            if (byte == 'M' or byte == 'm') {
                const button = mouse.button;
                const column = mouse.column;
                const row = mouse.row;
                resetMouseEscapeDecode(stage, param, param2, mouse);
                return sgrMouseAction(button, column, row, byte);
            }
            return beginControlSequenceDiscard(stage, param, param2, mouse, byte);
        },
        // OSC numeric code before `;`: `ESC ] <digits> ; ...`.
        osc_code_stage => {
            if (byte == 0x07 or byte == 0x18 or byte == 0x1a) {
                resetMouseEscapeDecode(stage, param, param2, mouse);
                return .ignore;
            }
            if (byte == 0x1b) {
                setBaseEscapeStage(stage, control_string_escape_stage);
                return null;
            }
            if (byte == ';') {
                setBaseEscapeStage(stage, osc_payload_stage);
                if (param2.* < std.math.maxInt(u16)) param2.* += 1;
                return null;
            }
            if (byte >= '0' and byte <= '9') {
                if (param2.* < std.math.maxInt(u16)) param2.* += 1;
                return null;
            }
            resetMouseEscapeDecode(stage, param, param2, mouse);
            return .ignore;
        },
        // OSC payload after `;`: `ESC ] <digits> ; ... (BEL | ESC \)`.
        osc_payload_stage => {
            if (byte == 0x07 or byte == 0x18 or byte == 0x1a) {
                resetMouseEscapeDecode(stage, param, param2, mouse);
                return .ignore;
            }
            if (byte == 0x1b) {
                setBaseEscapeStage(stage, control_string_escape_stage);
                return null;
            }
            if (param2.* < std.math.maxInt(u16)) param2.* += 1;
            return null;
        },
        // DCS / APC / PM / SOS string: `ESC (P|_|^|X) ... ESC \`.
        st_string_stage => {
            if (byte == 0x18 or byte == 0x1a) {
                resetMouseEscapeDecode(stage, param, param2, mouse);
                return .ignore;
            }
            if (byte == 0x1b) {
                setBaseEscapeStage(stage, control_string_escape_stage);
                return null;
            }
            if (param2.* < std.math.maxInt(u16)) param2.* += 1;
            return null;
        },
        // ESC inside a control string: `\` finishes ST; anything else aborts
        // the string and starts a fresh `ESC` sequence with `byte`.
        control_string_escape_stage => {
            if (byte == '\\') {
                resetMouseEscapeDecode(stage, param, param2, mouse);
                return .ignore;
            }
            resetMouseEscapeDecode(stage, param, param2, mouse);
            stage.* = 1;
            if (byte == 0x1b) return null;
            return consumeKeyReport(stage, param, param2, mouse, byte, chord);
        },
        legacy_x10_button_stage => {
            mouse.button = byte;
            setBaseEscapeStage(stage, legacy_x10_column_stage);
            return null;
        },
        legacy_x10_column_stage => {
            mouse.column = byte;
            setBaseEscapeStage(stage, legacy_x10_row_stage);
            return null;
        },
        legacy_x10_row_stage => {
            const button = mouse.button;
            stage.* = 0;
            param.* = 0;
            param2.* = 0;
            mouse.reset();
            if (button < 32) return .ignore;
            const normalized_button = button - 32;
            if ((normalized_button & 64) == 0) return .ignore;
            return switch (normalized_button & 0b11) {
                0 => .{ .mouse_wheel = .up },
                1 => .{ .mouse_wheel = .down },
                else => .ignore,
            };
        },
        else => {
            stage.* = 0;
            param.* = 0;
            param2.* = 0;
            return null;
        },
    }
}
