const std = @import("std");
const builtin = @import("builtin");
const testing_allocator = @import("../../core/shared/testing_allocator.zig");
const question_prompt = @import("../../core/agent/question_prompt.zig");
const approval_decision = @import("../../core/permissions/approval_decision.zig");
const paste_blocks = @import("../../core/input/pasted_blocks.zig");
const paste_framing = @import("../../core/input/paste_framing.zig");
const core_input_runtime = @import("../../core/input/runtime.zig");
const native_clear_probe_runtime = @import("native_clear_probe.zig");
const image_attachments = @import("../../core/images/image_attachments.zig");
const debug_trace = @import("../../core/shared/debug_trace.zig");
const io_mod = @import("../../core/shared/io.zig");
const types = @import("../../core/shared/types.zig");
const clipboard_protocol = @import("../terminal/clipboard_protocol.zig");
const cursor_probe = @import("../terminal/cursor_probe.zig");
const launch_cursor = @import("../terminal/launch_cursor.zig");
const owed_replies = @import("../terminal/owed_replies.zig");
const mode_rearm = @import("../terminal/mode_rearm.zig");
const ui_terminal = @import("../terminal/terminal.zig");
const theme_monitor = @import("../terminal/theme_monitor.zig");
const gesture_state = @import("../../core/input/gesture_state.zig");
const horizontal_navigation = @import("../../core/input/horizontal_navigation.zig");
const picker_state = @import("../../core/input/picker_state.zig");
const picker_columns = @import("../../core/input/picker_columns.zig");
const composer_history = @import("../../core/input/composer_history.zig");
const composer_insertion = @import("../../core/input/composer_insertion.zig");
const kill_ring = @import("../../core/input/kill_ring.zig");
const entity_spans = @import("../../core/shared/entity_spans.zig");
const input_action = @import("../../core/input/input_action.zig");
const visual_layout = @import("visual_layout.zig");
const escape_parser = @import("escape_parser.zig");
const shortcuts = @import("shortcuts.zig");
const terminal_action_decoder = @import("terminal_action_decoder.zig");
const text_utils = @import("../../core/shared/text_utils.zig");

const ImageBlocks = kill_ring.ImageBlocks;
const InputRuntime = core_input_runtime.Runtime;

const Allocator = std.mem.Allocator;
const InsertResult = composer_insertion.InsertResult;

const DeferredTerminalInputSource = enum {
    theme_monitor,
    cursor_probe,
    launch_cursor,
};

const TerminalInputOwner = enum {
    theme_monitor,
    paste,
    fx_input,
};

pub fn terminalInputOwner(
    monitor: *const theme_monitor.Monitor,
    paste_active: bool,
) TerminalInputOwner {
    if (monitor.ownsInput()) return .theme_monitor;
    if (paste_active) return .paste;
    if (monitor.enabled) return .theme_monitor;
    return .fx_input;
}

const InputEscapeAction = input_action.Action;
const MouseInput = escape_parser.MouseInput;

pub const shortcutFromControlByte = shortcuts.fromControlByte;

pub fn approvalActionFromByte(byte: u8) ?approval_decision.Action {
    return switch (byte) {
        3 => .deny,
        // Enter is 0x0d in the raw terminal. 0x0a is Ctrl+J (raw, and Kitty's
        // remapped to it), an edit key that decides nothing.
        '\r' => .submit,
        '\t' => .tab,
        0x7F, 0x08 => .backspace,
        '1'...'3' => .{ .number = byte - '1' },
        else => if (byte >= 0x20 and byte <= 0x7E)
            .{ .insert_ascii = byte }
        else
            null,
    };
}

fn approvalDraftActionFromShortcut(
    action: input_action.ShortcutAction,
) ?approval_decision.DraftAction {
    return switch (action) {
        .move => |intent| switch (intent.kind) {
            .character_left => .cursor_left,
            .character_right => .cursor_right,
            .line_start, .draft_start => .cursor_home,
            .line_end, .draft_end => .cursor_end,
            .word_left => .cursor_word_left,
            .word_right => .cursor_word_right,
            else => null,
        },
        .delete_forward => .delete_next,
        .delete_word_left => .delete_word_left,
        .delete_whitespace_word_left => .delete_whitespace_word_left,
        .delete_word_right => .delete_word_right,
        .delete_to_line_start => .delete_to_line_start,
        .delete_to_line_end => .delete_to_line_end,
        else => null,
    };
}

fn approvalDraftActionFromControlByte(byte: u8) ?approval_decision.DraftAction {
    const action = shortcuts.fromFocusedEditorControlByte(byte) orelse return null;
    return approvalDraftActionFromShortcut(action);
}

fn approvalActionFromRawByte(byte: u8) ?approval_decision.Action {
    if (approvalDraftActionFromControlByte(byte)) |edit| {
        return .{ .edit_draft = edit };
    }
    return approvalActionFromByte(byte);
}

fn withTerminalInputEnrichment(
    ingress: input_action.TerminalInputIngress,
    context: input_action.TerminalDecodeContext,
) input_action.TerminalInputIngress {
    return withQuestionInput(withApprovalInput(ingress), context.question_freeform_selected);
}

fn withApprovalInput(
    ingress: input_action.TerminalInputIngress,
) input_action.TerminalInputIngress {
    var typed = ingress;
    const event = typed.event orelse return typed;
    typed.event = switch (event) {
        .raw => |raw| input_action.TerminalInputEvent{ .raw = .{
            .byte = raw.byte,
            .composer_shortcut = raw.composer_shortcut,
            .approval_action = if (raw.from_control_string_replay) null else approvalActionFromRawByte(raw.byte),
            .from_control_string_replay = raw.from_control_string_replay,
        } },
        .action => |decoded| input_action.TerminalInputEvent{ .action = .{
            .action = decoded.action,
            .composer_shortcut = decoded.composer_shortcut,
            .approval_focused_edit = if (decoded.from_control_string_replay)
                null
            else if (decoded.composer_shortcut) |shortcut|
                approvalDraftActionFromShortcut(shortcut)
            else
                null,
            .cancel_pending = decoded.cancel_pending,
            .from_control_string_replay = decoded.from_control_string_replay,
        } },
        .paste_byte => event,
    };
    return typed;
}

fn questionActionFromByte(
    byte: u8,
    freeform_selected: bool,
) ?question_prompt.Action {
    return switch (byte) {
        3 => .cancel,
        // Only Enter (0x0d) submits; Ctrl+J (0x0a) answers nothing.
        '\r' => .submit,
        '\t' => .next_entry,
        0x7F, 0x08 => if (freeform_selected) .backspace else null,
        '1'...'9' => if (freeform_selected)
            .{ .insert_ascii = byte }
        else
            .{ .select_ordinal = byte - '1' },
        else => if (freeform_selected and byte >= 0x20 and byte <= 0x7E)
            .{ .insert_ascii = byte }
        else
            null,
    };
}

fn questionFreeformActionFromShortcut(
    action: input_action.ShortcutAction,
) ?question_prompt.FreeformAction {
    return switch (action) {
        .move => |intent| switch (intent.kind) {
            .character_left => .cursor_left,
            .character_right => .cursor_right,
            .line_start, .draft_start => .cursor_home,
            .line_end, .draft_end => .cursor_end,
            .word_left => .cursor_word_left,
            .word_right => .cursor_word_right,
            else => null,
        },
        .delete_forward => .delete_next,
        .delete_word_left => .delete_word_left,
        .delete_whitespace_word_left => .delete_whitespace_word_left,
        .delete_word_right => .delete_word_right,
        .delete_to_line_start => .delete_to_line_start,
        .delete_to_line_end => .delete_to_line_end,
        else => null,
    };
}

fn questionActionFromShortcut(
    action: input_action.ShortcutAction,
    freeform_selected: bool,
) ?question_prompt.Action {
    switch (action) {
        .move => |intent| {
            if (intent.extend_selection) {
                switch (intent.kind) {
                    .visual_up => return .{ .move_choice = .previous },
                    .visual_down => return .{ .move_choice = .next },
                    else => {},
                }
            }
        },
        else => {},
    }
    if (!freeform_selected) return null;
    const edit = questionFreeformActionFromShortcut(action) orelse return null;
    return .{ .edit_freeform = edit };
}

fn questionActionFromRawByte(
    byte: u8,
    freeform_selected: bool,
) ?question_prompt.Action {
    if (freeform_selected) {
        if (shortcuts.fromFocusedEditorControlByte(byte)) |shortcut| {
            return questionActionFromShortcut(shortcut, true);
        }
    }
    return questionActionFromByte(byte, freeform_selected);
}

fn questionActionFromDecoded(
    action: input_action.Action,
    shortcut: ?input_action.ShortcutAction,
    freeform_selected: bool,
) ?question_prompt.Action {
    switch (action) {
        .remapped_byte => |byte| return questionActionFromRawByte(
            byte,
            freeform_selected,
        ),
        else => {},
    }
    return questionActionFromShortcut(
        shortcut orelse return null,
        freeform_selected,
    );
}

fn withQuestionInput(
    ingress: input_action.TerminalInputIngress,
    freeform_selected: bool,
) input_action.TerminalInputIngress {
    var typed = ingress;
    const event = typed.event orelse return typed;
    typed.event = switch (event) {
        .raw => |raw| input_action.TerminalInputEvent{ .raw = .{
            .byte = raw.byte,
            .composer_shortcut = raw.composer_shortcut,
            .approval_action = raw.approval_action,
            .question_action = if (raw.from_control_string_replay) null else questionActionFromRawByte(
                raw.byte,
                freeform_selected,
            ),
            .from_control_string_replay = raw.from_control_string_replay,
        } },
        .action => |decoded| input_action.TerminalInputEvent{ .action = .{
            .action = decoded.action,
            .composer_shortcut = decoded.composer_shortcut,
            .approval_focused_edit = decoded.approval_focused_edit,
            .question_action = if (decoded.from_control_string_replay)
                null
            else
                questionActionFromDecoded(
                    decoded.action,
                    decoded.composer_shortcut,
                    freeform_selected,
                ),
            .cancel_pending = decoded.cancel_pending,
            .from_control_string_replay = decoded.from_control_string_replay,
        } },
        .paste_byte => event,
    };
    return typed;
}

test "question bytes translate to typed prompt actions" {
    try std.testing.expectEqual(
        question_prompt.Action.cancel,
        questionActionFromByte(3, false).?,
    );
    try std.testing.expectEqual(
        question_prompt.Action.submit,
        questionActionFromByte('\r', false).?,
    );
    // Only Enter submits: Ctrl+J (raw 0x0a, and Kitty's, which arrives as
    // the same byte) is no Enter, so it answers nothing.
    try std.testing.expectEqual(@as(?question_prompt.Action, null), questionActionFromByte('\n', false));
    try std.testing.expectEqual(@as(?question_prompt.Action, null), questionActionFromByte('\n', true));
    try std.testing.expectEqual(
        question_prompt.Action.next_entry,
        questionActionFromByte('\t', false).?,
    );
    try std.testing.expectEqual(
        question_prompt.Action{ .select_ordinal = 2 },
        questionActionFromByte('3', false).?,
    );
    try std.testing.expectEqual(
        question_prompt.Action{ .insert_ascii = '3' },
        questionActionFromByte('3', true).?,
    );
    try std.testing.expectEqual(
        question_prompt.Action.backspace,
        questionActionFromByte(0x7F, true).?,
    );
    try std.testing.expect(questionActionFromByte('x', false) == null);
    try std.testing.expect(questionActionFromByte(0x7F, false) == null);
    try std.testing.expect(questionActionFromByte(0x80, true) == null);
}

test "terminal input carries typed question decisions and focused edits" {
    var runtime = Runtime{};
    defer runtime.deinit(std.testing.allocator);

    const choice_context: input_action.TerminalDecodeContext = .{
        .now_ms = 1,
        .paste_active = false,
        .cancel_pending = false,
        .question_freeform_selected = false,
    };
    const choice = runtime.decodeTerminalByte('3', choice_context);
    try std.testing.expectEqual(
        question_prompt.Action{ .select_ordinal = 2 },
        choice.event.?.raw.question_action.?,
    );

    const freeform_context: input_action.TerminalDecodeContext = .{
        .now_ms = 2,
        .paste_active = false,
        .cancel_pending = false,
        .question_freeform_selected = true,
    };
    const digit = runtime.decodeTerminalByte('3', freeform_context);
    try std.testing.expectEqual(
        question_prompt.Action{ .insert_ascii = '3' },
        digit.event.?.raw.question_action.?,
    );
    const focused_control = runtime.decodeTerminalByte(1, freeform_context);
    try std.testing.expectEqual(
        question_prompt.Action{ .edit_freeform = .cursor_home },
        focused_control.event.?.raw.question_action.?,
    );

    var focused_escape = input_action.TerminalInputIngress{};
    for ("\x1bd") |byte| {
        focused_escape = runtime.decodeTerminalByte(byte, freeform_context);
    }
    try std.testing.expectEqual(
        question_prompt.Action{ .edit_freeform = .delete_word_right },
        focused_escape.event.?.action.question_action.?,
    );

    var shifted_option = input_action.TerminalInputIngress{};
    for ("\x1b[1;2A") |byte| {
        shifted_option = runtime.decodeTerminalByte(byte, freeform_context);
    }
    try std.testing.expectEqual(
        question_prompt.Action{ .move_choice = .previous },
        shifted_option.event.?.action.question_action.?,
    );

    var remapped_cancel = input_action.TerminalInputIngress{};
    for ("\x1b[99;5u") |byte| {
        remapped_cancel = runtime.decodeTerminalByte(byte, choice_context);
    }
    try std.testing.expectEqual(
        question_prompt.Action.cancel,
        remapped_cancel.event.?.action.question_action.?,
    );
}

test "terminal reply ownership precedes active paste transport" {
    var monitor = theme_monitor.Monitor{};
    monitor.start();

    try std.testing.expect(monitor.takeQueryRequest(0) == null);
    for ("\x1b[?997;1n") |byte| _ = monitor.feed(byte, 1);
    try std.testing.expectEqual(
        theme_monitor.QueryRequest.response_fence,
        monitor.takeQueryRequest(1000).?,
    );
    try std.testing.expectEqual(
        TerminalInputOwner.theme_monitor,
        terminalInputOwner(&monitor, true),
    );

    for ("\x1b[?1;2;4c") |byte| {
        try std.testing.expect(monitor.feed(byte, 1001) != .forward);
    }
    try std.testing.expectEqual(
        TerminalInputOwner.paste,
        terminalInputOwner(&monitor, true),
    );
}

test "approval bytes translate to typed decision actions" {
    try std.testing.expectEqual(approval_decision.Action.deny, approvalActionFromByte(3).?);
    try std.testing.expectEqual(approval_decision.Action.submit, approvalActionFromByte('\r').?);
    // Ctrl+J is no Enter, so it decides nothing.
    try std.testing.expectEqual(@as(?approval_decision.Action, null), approvalActionFromByte('\n'));
    try std.testing.expectEqual(approval_decision.Action.tab, approvalActionFromByte('\t').?);
    try std.testing.expectEqual(approval_decision.Action.backspace, approvalActionFromByte(0x7F).?);
    try std.testing.expectEqual(
        approval_decision.Action{ .number = 2 },
        approvalActionFromByte('3').?,
    );
    try std.testing.expectEqual(
        approval_decision.Action{ .insert_ascii = 'x' },
        approvalActionFromByte('x').?,
    );
    try std.testing.expect(approvalActionFromByte(0x80) == null);
}

test "terminal input carries typed approval decisions and focused edits" {
    var runtime = Runtime{};
    defer runtime.deinit(std.testing.allocator);
    const context: input_action.TerminalDecodeContext = .{
        .now_ms = 1,
        .paste_active = false,
        .cancel_pending = false,
    };

    const decision = runtime.decodeTerminalByte('3', context);
    try std.testing.expectEqual(
        approval_decision.Action{ .number = 2 },
        decision.event.?.raw.approval_action.?,
    );

    const focused_control = runtime.decodeTerminalByte(1, context);
    try std.testing.expectEqual(
        approval_decision.Action{ .edit_draft = .cursor_home },
        focused_control.event.?.raw.approval_action.?,
    );

    _ = runtime.decodeTerminalByte(0x1b, context);
    const focused_escape = runtime.decodeTerminalByte('d', context);
    try std.testing.expectEqual(
        approval_decision.DraftAction.delete_word_right,
        focused_escape.event.?.action.approval_focused_edit.?,
    );
}

test "backspace and forward delete remove input selection first" {
    const alloc = std.testing.allocator;

    var backward = InputRuntime{};
    defer backward.deinit(alloc);
    try backward.textReplacementState().replace(alloc, "abcdef");
    _ = backward.selectionState().begin(2);
    _ = backward.selectionState().extend(5);
    try std.testing.expect(backward.deletionState(null).delete(
        alloc,
        .character_left,
    ));
    try std.testing.expectEqualStrings("abf", backward.edit_state.input.items);
    try std.testing.expectEqual(@as(usize, 2), backward.edit_state.cursor);

    var forward = InputRuntime{};
    defer forward.deinit(alloc);
    try forward.textReplacementState().replace(alloc, "abcdef");
    _ = forward.selectionState().begin(2);
    _ = forward.selectionState().extend(5);
    try std.testing.expect(forward.deletionState(null).delete(
        alloc,
        .character_right,
    ));
    try std.testing.expectEqualStrings("abf", forward.edit_state.input.items);
    try std.testing.expectEqual(@as(usize, 2), forward.edit_state.cursor);
}

test "word and line deletion families remove forward and reverse selections first" {
    const DeleteKind = enum {
        word_left,
        whitespace_word_left,
        word_right,
        line_start,
        line_end,
    };
    const alloc = std.testing.allocator;

    for ([_]bool{ false, true }) |reverse| {
        for (std.enums.values(DeleteKind)) |kind| {
            var runtime: InputRuntime = .{};
            defer runtime.deinit(alloc);
            try runtime.textReplacementState().replace(alloc, "alpha beta");
            if (reverse) {
                _ = runtime.selectionState().begin(8);
                _ = runtime.selectionState().extend(2);
            } else {
                _ = runtime.selectionState().begin(2);
                _ = runtime.selectionState().extend(8);
            }

            const changed = switch (kind) {
                .word_left => runtime.deletionState(null).delete(
                    alloc,
                    .word_left,
                ),
                .whitespace_word_left => try runtime.killRingState(null).delete(
                    alloc,
                    .whitespace_word_left,
                ),
                .word_right => runtime.deletionState(null).delete(
                    alloc,
                    .word_right,
                ),
                .line_start => try runtime.killRingState(null).delete(alloc, .line_start),
                .line_end => try runtime.killRingState(null).delete(alloc, .line_end),
            };

            try std.testing.expect(changed);
            try std.testing.expectEqualStrings("alta", runtime.edit_state.input.items);
            try std.testing.expectEqual(@as(usize, 2), runtime.edit_state.cursor);
            try std.testing.expect(runtime.edit_state.selectionRange() == null);
            try std.testing.expect(try runtime.undoState().undo(alloc));
            try std.testing.expectEqualStrings("alpha beta", runtime.edit_state.input.items);
        }
    }
}

test "history allocation failure preserves deletion and replacement edits" {
    const alloc = testing_allocator.no_resize;
    var runtime: InputRuntime = .{};
    defer runtime.deinit(alloc);

    try runtime.textReplacementState().replace(alloc, "ab");
    _ = runtime.edit_state.setCursor(0);
    var delete_failing = std.testing.FailingAllocator.init(
        alloc,
        .{ .fail_index = 0 },
    );
    try std.testing.expect(runtime.deletionState(null).delete(
        delete_failing.allocator(),
        .character_right,
    ));
    try std.testing.expectEqualStrings("b", runtime.edit_state.input.items);

    try runtime.textReplacementState().replace(alloc, "replace");
    _ = runtime.selectionState().begin(0);
    _ = runtime.selectionState().extend(runtime.edit_state.input.items.len);
    var replace_failing = std.testing.FailingAllocator.init(
        alloc,
        .{ .fail_index = 0 },
    );
    try std.testing.expectEqual(
        InsertResult.inserted,
        try runtime.replacementState(null).replaceSelectionBounded(
            replace_failing.allocator(),
            "new",
            7,
        ),
    );
    try std.testing.expectEqualStrings("new", runtime.edit_state.input.items);
    try std.testing.expect(!(try runtime.undoState().undo(alloc)));
}

test "selection bytes are available to bounded replacement input" {
    const alloc = std.testing.allocator;
    var runtime: InputRuntime = .{};
    defer runtime.deinit(alloc);
    try runtime.textReplacementState().replace(alloc, "abcde");

    try std.testing.expectEqual(
        @as(usize, 0),
        runtime.replacementState(null).availableBytesForSelectionOrInsertion(5),
    );
    _ = runtime.selectionState().begin(1);
    _ = runtime.selectionState().extend(4);
    try std.testing.expectEqual(
        @as(usize, 3),
        runtime.replacementState(null).availableBytesForSelectionOrInsertion(5),
    );
}

test "text edits undo and redo without snapshotting structured state" {
    const alloc = std.testing.allocator;
    var runtime: InputRuntime = .{};
    defer runtime.deinit(alloc);

    try runtime.insertionState().insertByte(alloc, 'a');
    try runtime.insertionState().insertByte(alloc, 'b');
    try std.testing.expect(try runtime.undoState().undo(alloc));
    try std.testing.expectEqualStrings("a", runtime.edit_state.input.items);
    try std.testing.expect(try runtime.undoState().redo(alloc));
    try std.testing.expectEqualStrings("ab", runtime.edit_state.input.items);

    _ = runtime.selectionState().begin(0);
    _ = runtime.selectionState().extend(2);
    try std.testing.expect(runtime.selectionState().delete(alloc, null));
    try std.testing.expect(try runtime.undoState().undo(alloc));
    try std.testing.expectEqualStrings("ab", runtime.edit_state.input.items);
}

const DeferredSessionInput = union(enum) {
    byte: u8,
    delivery_epoch,
};

const PendingClipboardTextTarget = struct {
    owner: paste_framing.Owner,
    buffer_limit: usize,
    max_input_len: usize,
};

pub const PendingClipboardRead = union(enum) {
    none,
    ctrl_v_image,
    paste_event_image,
    paste_event_text: PendingClipboardTextTarget,
};

const ComposerCprDrain = struct {
    pub const max_bytes = 16;

    pub const Replay = struct {
        storage: [max_bytes]u8 = undefined,
        len: u8 = 0,

        pub fn slice(self: *const Replay) []const u8 {
            return self.storage[0..self.len];
        }
    };

    pub const FeedResult = union(enum) {
        pass,
        pending,
        consumed,
        replay: Replay,
    };

    const State = enum {
        expect_bracket,
        after_bracket,
        row_digits_first,
        row_digits,
        col_digits_first,
        col_digits,
    };

    active: bool = false,
    deadline_ms: i64 = 0,
    buf: [max_bytes]u8 = undefined,
    len: u8 = 0,
    state: State = .expect_bracket,
    digits: u8 = 0,

    pub fn arm(self: *ComposerCprDrain, now_ms: i64) void {
        self.* = .{
            .active = true,
            .deadline_ms = io_mod.addMillis(now_ms, cursor_probe.native_clear_idle_timeout_ms),
        };
    }

    pub fn clear(self: *ComposerCprDrain) void {
        self.* = .{};
    }

    pub fn hasBufferedBytes(self: *const ComposerCprDrain) bool {
        return self.active and self.len > 0;
    }

    pub fn flushDue(self: *const ComposerCprDrain, now_ms: i64) bool {
        return self.active and now_ms >= self.deadline_ms;
    }

    pub fn flushExpired(self: *ComposerCprDrain, now_ms: i64) ?Replay {
        if (!self.flushDue(now_ms)) return null;
        if (self.len == 0) {
            self.clear();
            return null;
        }
        const out = self.takeReplay();
        self.clear();
        return out;
    }

    /// Absorbs ONLY a complete orphaned CPR tail starting with `[` (`[row;colR`
    /// or `[?row;colR`) within the <= 400 ms post-cancel window (`RULES.md`
    /// D9, RULES S1). Any byte that does not continue that exact grammar (such as
    /// a bare digit `3`, a letter, or Enter) ends the drain immediately and
    /// replays any held prefix so real user typing is never swallowed.
    pub fn feed(self: *ComposerCprDrain, byte: u8, now_ms: i64) FeedResult {
        if (!self.active) return .pass;
        if (now_ms >= self.deadline_ms) {
            if (self.len > 0) {
                const out = self.takeReplay();
                self.clear();
                return .{ .replay = out };
            }
            self.clear();
            return .pass;
        }

        switch (self.state) {
            .expect_bracket => {
                if (byte == '[') {
                    self.push(byte);
                    self.state = .after_bracket;
                    return .pending;
                }
                self.clear();
                return .pass;
            },
            .after_bracket => {
                if (byte == '?') {
                    self.push(byte);
                    self.state = .row_digits_first;
                    return .pending;
                }
                if (byte >= '0' and byte <= '9') {
                    self.push(byte);
                    self.state = .row_digits;
                    self.digits = 1;
                    return .pending;
                }
                return self.abortAndReplay();
            },
            .row_digits_first => {
                if (byte >= '0' and byte <= '9') {
                    self.push(byte);
                    self.state = .row_digits;
                    self.digits = 1;
                    return .pending;
                }
                return self.abortAndReplay();
            },
            .row_digits => {
                if (byte >= '0' and byte <= '9' and self.digits < 5 and self.len < max_bytes) {
                    self.push(byte);
                    self.digits += 1;
                    return .pending;
                }
                if (byte == ';' and self.len < max_bytes) {
                    self.push(byte);
                    self.state = .col_digits_first;
                    self.digits = 0;
                    return .pending;
                }
                return self.abortAndReplay();
            },
            .col_digits_first => {
                if (byte >= '0' and byte <= '9' and self.len < max_bytes) {
                    self.push(byte);
                    self.state = .col_digits;
                    self.digits = 1;
                    return .pending;
                }
                return self.abortAndReplay();
            },
            .col_digits => {
                if (byte >= '0' and byte <= '9' and self.digits < 5 and self.len < max_bytes) {
                    self.push(byte);
                    self.digits += 1;
                    return .pending;
                }
                if (byte == 'R') {
                    self.clear();
                    return .consumed;
                }
                return self.abortAndReplay();
            },
        }
    }

    fn push(self: *ComposerCprDrain, byte: u8) void {
        std.debug.assert(self.len < max_bytes);
        self.buf[self.len] = byte;
        self.len += 1;
    }

    fn takeReplay(self: *const ComposerCprDrain) Replay {
        var out = Replay{};
        @memcpy(out.storage[0..self.len], self.buf[0..self.len]);
        out.len = self.len;
        return out;
    }

    fn abortAndReplay(self: *ComposerCprDrain) FeedResult {
        const out = self.takeReplay();
        self.clear();
        return .{ .replay = out };
    }
};

pub const Runtime = struct {
    pub fn isCprPlainByte(byte: u8) bool {
        return terminal_action_decoder.Decoder.isCprPlainByte(byte);
    }
    terminal_cursor_probe: cursor_probe.Parser = .{},
    /// The launch cursor answer, and the bytes read at launch that were not
    /// part of it (`launch_cursor.zig`).
    terminal_launch_cursor: launch_cursor.LaunchCursor = .{},
    /// Strips late/unsolicited terminal protocol replies arriving mid-paste.
    paste_reply_filter: owed_replies.PasteReplyFilter = .{},
    terminal_theme_monitor: theme_monitor.Monitor = .{},
    /// When fx next turns bracketed paste (DEC mode 2004) on again. Without
    /// it, the terminal sends a paste as typed keys, and each line break in
    /// the paste presses Enter.
    bracketed_paste_rearm: mode_rearm.Schedule = .{},
    /// Session-scoped toggle for kitty paste events (DEC mode 5522). Turned
    /// off if the terminal denies clipboard access (`EPERM`) for a paste event.
    paste_events_enabled: bool = true,
    /// Temporary suppression of DEC mode 5522 committed to the terminal while a
    /// decision or auth surface is visible (RULES S1, RULES A4).
    paste_events_suppressed_for_decision: bool = false,
    /// Desired DEC mode 5522 suppression state for the next committed frame.
    decision_paste_events_desired_suppressed: bool = false,
    /// True while the footer shows the orphan control-string recovery hint on a
    /// decision or auth surface so bytes are never dropped silently (RULES D9).
    orphan_discard_hint_shown: bool = false,
    /// True once the currently visible decision/auth surface has committed its
    /// frame-attached DA1 fence (either via `.disable` or `.fence_only`).
    decision_cpr_fence_committed: bool = false,
    /// True after a CPR byte was dropped by the active CPR drain fence on a
    /// decision/auth surface; cleared on arrow key, DA1 fence completion, or
    /// surface close (`RULES.md` D9, RULES S1).
    cpr_fence_hint_active: bool = false,
    /// Sticky dropped-input guard set when a decision surface discards a byte
    /// via orphan CSI, abrupt orphan control string (`BEL`/`CAN`/`SUB`), bare
    /// C1, or non-fence replay give-back (`RULES.md` D9, RULES S1). Blocks
    /// affirmative submissions and displays the recovery hint; cleared ONLY on
    /// explicit trusted arrow navigation or decision-surface closure, never on
    /// DA1 response-fence completion or orphan exit.
    decision_dropped_input_guard: bool = false,
    /// Transient affirmative guard while an expected OSC 11 reply is actively
    /// holding bytes on a focused decision/auth surface. Clears cleanly if a
    /// complete, uncorrupted equal-channel OSC 11 reply finishes with zero
    /// blocked user actions; promotes permanently to `decision_dropped_input_guard`
    /// if any affirmative submit is blocked or the reply stalls/corrupts.
    osc11_active_decision_guard: bool = false,
    /// Bounded exact-grammar (`[row;colR`) composer drain armed after an
    /// untrusted `Esc` cancels a decision surface while a probe/fence reply is
    /// outstanding (`RULES.md` D9, RULES S1).
    composer_cpr_drain: ComposerCprDrain = .{},
    /// Set once the terminal has sent a paste-event listing, which proves it
    /// has mode 5522 on. Ctrl+V on a local Linux session asks the terminal
    /// for an image only after this is set.
    paste_events_seen: bool = false,
    /// Origin and target of the open OSC 5522 read, owned with the reader.
    pending_clipboard_read: PendingClipboardRead = .none,
    /// How many key fields had opened when fx asked for the open read, so
    /// its reply can learn that one opened since
    /// (`provider_picker_runtime.Runtime.lateComposerWrite`).
    pending_clipboard_key_entries: u32 = 0,
    /// Reads a clipboard image from the terminal when fx cannot read the
    /// clipboard itself, such as over SSH.
    terminal_clipboard_reader: clipboard_protocol.Reader = .{},
    deferred_terminal_input_source: ?DeferredTerminalInputSource = null,
    deferred_session_input: std.ArrayList(DeferredSessionInput) = .empty,
    deferred_session_input_index: usize = 0,
    deferred_session_completed_end: usize = 0,
    native_clear_probe: native_clear_probe_runtime.Runtime = .{},
    /// Set while dispatching bytes released from an expected-reply hold
    /// (`cursor_probe`, `theme_monitor`) so `decodeTerminalByte` /
    /// `decodeReplayedTerminalByte` mark `context.from_reply_hold = true`
    /// and released bytes can never authorize a decision or auth surface
    /// (`RULES.md` A4, RULES S1).
    reply_hold_replay_active: bool = false,
    terminal_action_decoder: terminal_action_decoder.Decoder = .{},
    /// One-shot flag set when a quiet escape timeout flushes a user action
    /// inside `collect_facts`, so `loopPollTimeoutMs` paints the resulting
    /// frame immediately (`0 ms`) instead of sleeping another `active_ms` tick.
    quiet_input_frame_due: bool = false,

    /// True while the terminal has shown paste-event support and fx has not
    /// turned paste events off after a denial.
    pub fn pasteEventsProven(self: *const Runtime) bool {
        return self.paste_events_seen and self.paste_events_enabled;
    }

    /// True when DEC mode 5522 should currently be active on the terminal:
    /// enabled for the session and not suppressed for a visible decision/auth
    /// surface (RULES A4).
    pub fn pasteEventsActiveOnTerminal(self: *const Runtime) bool {
        return self.paste_events_enabled and !self.decision_paste_events_desired_suppressed;
    }

    pub fn cursorProbePendingSinceFence(self: *const Runtime) bool {
        return self.terminal_theme_monitor.hasUnfencedCursorProbes(self.terminal_cursor_probe.probes_started);
    }

    pub fn syncAfterResponseFence(self: *Runtime) void {
        if (!self.terminal_theme_monitor.cprFencePending()) {
            self.cpr_fence_hint_active = false;
            if (!self.terminal_theme_monitor.composerCprDrainPending()) {
                self.composer_cpr_drain.clear();
                self.terminal_action_decoder.late_marker.origin_untrusted = false;
            }
        }
    }

    /// Computes the frame-attached DEC mode 5522 / DA1 decision-fence
    /// transition needed to reconcile the terminal's committed state with the
    /// desired decision/auth suppression state (RULES A4, RULES S1).
    pub fn pendingPasteEventsTransition(
        self: *const Runtime,
        tmux: ?[]const u8,
    ) ui_terminal.PasteEventsTransition {
        if (comptime builtin.target.os.tag == .wasi) return .none;
        if (tmux == null and self.paste_events_enabled) {
            if (self.decision_paste_events_desired_suppressed and !self.paste_events_suppressed_for_decision) {
                return .disable;
            }
            if (!self.decision_paste_events_desired_suppressed and self.paste_events_suppressed_for_decision) {
                return .enable;
            }
            return .none;
        }
        // Under tmux or when DEC mode 5522 is not enabled, attach a lightweight
        // standalone DA1 (`CSI c`) CPR drain fence to the decision surface's
        // first frame whenever a cursor probe was issued (`RULES.md` S1).
        if (self.decision_paste_events_desired_suppressed and
            !self.decision_cpr_fence_committed and
            self.cursorProbePendingSinceFence())
        {
            return .fence_only;
        }
        return .none;
    }

    /// Records that the frame carrying `transition` committed on the wire.
    pub fn commitPasteEventsTransition(
        self: *Runtime,
        transition: ui_terminal.PasteEventsTransition,
    ) void {
        switch (transition) {
            .none => {},
            .disable => {
                self.paste_events_suppressed_for_decision = true;
                self.decision_cpr_fence_committed = true;
                const probes = self.terminal_cursor_probe.probes_started;
                const needs_cpr_fence = self.cursorProbePendingSinceFence();
                self.terminal_theme_monitor.beginDecisionFenceWithProbes(probes);
                if (needs_cpr_fence) {
                    self.terminal_theme_monitor.armCprFenceAtCurrentDa1();
                }
                debug_trace.logf("clipboard", "decision_paste_events_suppressed active=true", .{});
            },
            .fence_only => {
                self.decision_cpr_fence_committed = true;
                self.terminal_theme_monitor.beginCprOnlyDecisionFenceWithProbes(self.terminal_cursor_probe.probes_started);
            },
            .enable => {
                self.paste_events_suppressed_for_decision = false;
                self.decision_cpr_fence_committed = false;
                self.cpr_fence_hint_active = false;
                self.decision_dropped_input_guard = false;
                self.terminal_theme_monitor.clearDecisionFence();
                debug_trace.logf("clipboard", "decision_paste_events_suppressed active=false", .{});
            },
        }
    }

    pub fn deinit(self: *Runtime, alloc: Allocator) void {
        const dropped = self.discardDeferredSessionInput();
        if (dropped > 0) debug_trace.logf("input", "deferred session input dropped bytes={d} reason=shutdown", .{dropped});
        self.deferred_session_input.deinit(alloc);
        self.native_clear_probe.deinit(alloc);
        self.terminal_clipboard_reader.deinit(alloc);
        self.terminal_theme_monitor.deinit();
    }

    pub fn hasDeferredSessionInput(self: *const Runtime) bool {
        return self.deferred_session_input_index < self.deferred_session_input.items.len;
    }

    pub fn deferSessionInputByte(self: *Runtime, alloc: Allocator, byte: u8, limit: usize) !bool {
        if (self.deferred_session_input.items.len - self.deferred_session_input_index >= limit) return false;
        if (self.deferred_session_input_index > 0) {
            const remaining = self.deferred_session_input.items[self.deferred_session_input_index..];
            @memmove(self.deferred_session_input.items[0..remaining.len], remaining);
            self.deferred_session_input.items.len = remaining.len;
            self.deferred_session_completed_end -|= self.deferred_session_input_index;
            self.deferred_session_input_index = 0;
        }
        try self.deferred_session_input.append(alloc, .{ .byte = byte });
        return true;
    }

    pub fn markDeferredSessionDeliveryEpoch(self: *Runtime, alloc: Allocator) !void {
        if (!self.hasDeferredSessionInput() or self.deferred_session_input.items[self.deferred_session_input.items.len - 1] == .delivery_epoch) return;
        try self.deferred_session_input.append(alloc, .delivery_epoch);
        self.deferred_session_completed_end = self.deferred_session_input.items.len;
    }

    pub fn allowCurrentDeferredSessionInputForReplay(self: *Runtime) void {
        self.deferred_session_completed_end = self.deferred_session_input.items.len;
    }

    pub fn takeDeferredSessionInput(self: *Runtime) ?DeferredSessionInput {
        if (self.deferred_session_input_index == self.deferred_session_input.items.len) {
            self.deferred_session_input.clearRetainingCapacity();
            self.deferred_session_input_index = 0;
            self.deferred_session_completed_end = 0;
            return null;
        }
        if (self.deferred_session_input_index >= self.deferred_session_completed_end) return null;
        const item = self.deferred_session_input.items[self.deferred_session_input_index];
        self.deferred_session_input_index += 1;
        return item;
    }

    pub fn discardDeferredSessionInput(self: *Runtime) usize {
        var dropped: usize = 0;
        for (self.deferred_session_input.items[self.deferred_session_input_index..]) |item| {
            if (item == .byte) dropped += 1;
        }
        self.deferred_session_input.clearRetainingCapacity();
        self.deferred_session_input_index = 0;
        self.deferred_session_completed_end = 0;
        return dropped;
    }

    pub fn resetEscapeDecoder(self: *Runtime) void {
        self.terminal_action_decoder.reset();
    }

    pub fn forgetPendingEscapeCancel(self: *Runtime) void {
        self.terminal_action_decoder.forgetPendingCancel();
    }

    pub fn hasPendingTerminalAction(self: *const Runtime) bool {
        return self.terminal_action_decoder.hasPending();
    }

    /// Whether the unfinished sequence is the start of a bracketed paste's
    /// start marker.
    pub fn pendingTerminalActionMayStartPaste(self: *const Runtime) bool {
        return self.terminal_action_decoder.pendingMayStartPaste();
    }

    pub fn hasPendingTerminalInput(self: *const Runtime) bool {
        return self.hasPendingTerminalAction() or
            self.terminal_theme_monitor.hasPendingInput() or
            self.terminal_cursor_probe.hasPendingInput() or
            self.terminal_launch_cursor.hasPendingCandidate();
    }

    pub fn decodeTerminalByte(
        self: *Runtime,
        byte: u8,
        context: input_action.TerminalDecodeContext,
    ) input_action.TerminalInputIngress {
        if (context.paste_active) return terminal_action_decoder.pasteByteIngress(byte);
        var effective_context = context;
        if (self.reply_hold_replay_active) effective_context.from_reply_hold = true;
        return withTerminalInputEnrichment(
            self.terminal_action_decoder.feed(byte, effective_context),
            effective_context,
        );
    }

    /// Decodes a byte that core replays after routing a `remapped_byte`. It takes
    /// the same approval and question enrichment as `decodeTerminalByte`, and it
    /// names no chord, because the report that produced the byte already did.
    /// Callers pass each replayed byte's own `context.from_reply_hold` bit so
    /// per-byte provenance is preserved without tainting earlier trusted bytes.
    pub fn decodeReplayedTerminalByte(
        self: *Runtime,
        byte: u8,
        context: input_action.TerminalDecodeContext,
    ) input_action.TerminalInputIngress {
        if (context.paste_active) return terminal_action_decoder.pasteByteIngress(byte);
        return withTerminalInputEnrichment(
            self.terminal_action_decoder.feedReplay(byte, context),
            context,
        );
    }

    pub fn nextTerminalActionWakeMs(
        self: *const Runtime,
        now_ms: i64,
        timeout_ms: i64,
        paste_marker_no_idle_timeout: bool,
    ) ?i32 {
        const decoder_wake = self.terminal_action_decoder.nextFlushWakeMsWithPolicy(
            now_ms,
            timeout_ms,
            paste_marker_no_idle_timeout,
        );
        const theme_wake = self.terminal_theme_monitor.nextInputWakeMs(now_ms);
        var wake: ?i32 = if (decoder_wake) |dw|
            if (theme_wake) |tw| @min(dw, tw) else dw
        else
            theme_wake;
        if (self.composer_cpr_drain.hasBufferedBytes()) {
            const drain_remaining = @max(@as(i64, 0), self.composer_cpr_drain.deadline_ms - now_ms);
            const drain_wake: i32 = @intCast(@min(drain_remaining, std.math.maxInt(i32)));
            wake = if (wake) |w| @min(w, drain_wake) else drain_wake;
        }
        return wake;
    }

    pub fn terminalActionFlushDue(
        self: *const Runtime,
        now_ms: i64,
        timeout_ms: i64,
        paste_marker_no_idle_timeout: bool,
    ) bool {
        return self.terminal_action_decoder.flushDueWithPolicy(now_ms, timeout_ms, paste_marker_no_idle_timeout);
    }

    pub fn clearPasteMarkerNoIdleTimeout(self: *Runtime) void {
        self.terminal_action_decoder.clearPasteMarkerNoIdleTimeout();
    }

    pub fn noteQuietInputFlushed(self: *Runtime) void {
        self.quiet_input_frame_due = true;
    }

    pub fn takeQuietInputFrameDue(self: *Runtime) bool {
        const due = self.quiet_input_frame_due;
        self.quiet_input_frame_due = false;
        return due;
    }

    pub fn flushTerminalAction(
        self: *Runtime,
        now_ms: i64,
        timeout_ms: i64,
        paste_active: bool,
        enter_orphan_control_string: bool,
        paste_marker_no_idle_timeout: bool,
    ) input_action.TerminalInputIngress {
        return self.terminal_action_decoder.flushWithPolicy(
            now_ms,
            timeout_ms,
            paste_active,
            enter_orphan_control_string,
            paste_marker_no_idle_timeout,
        );
    }

    pub fn flushTerminalActionWithOrphanCsi(
        self: *Runtime,
        now_ms: i64,
        timeout_ms: i64,
        paste_active: bool,
        enter_orphan_control_string: bool,
        enter_orphan_csi: bool,
        cpr_fence_active: bool,
        paste_marker_no_idle_timeout: bool,
    ) input_action.TerminalInputIngress {
        return self.terminal_action_decoder.flushWithOrphans(
            now_ms,
            timeout_ms,
            paste_active,
            enter_orphan_control_string,
            enter_orphan_csi,
            cpr_fence_active,
            paste_marker_no_idle_timeout,
        );
    }

    /// Whether fx has an outstanding terminal query whose reply arrives as a
    /// control string (an active OSC 11 background query or OSC 5522 clipboard
    /// read). When false, unclosed control strings settle at read end with no
    /// hold so Alt+introducer typing has zero added latency.
    pub fn expectsControlStringReply(self: *const Runtime) bool {
        return self.terminal_theme_monitor.expectsControlStringReply() or
            self.terminal_clipboard_reader.pending();
    }

    pub fn enterOrphanForIntroducer(self: *Runtime, allow_bel: bool, now_ms: i64) void {
        self.terminal_action_decoder.enterOrphanForIntroducer(allow_bel, now_ms);
    }

    pub fn enterOrphanIfInControlString(self: *Runtime, now_ms: i64) void {
        self.terminal_action_decoder.enterOrphanIfInControlString(now_ms);
    }

    /// One-line recovery hints shown on a decision or auth surface so input is
    /// never dropped silently (`RULES.md` A4, RULES D9). Distinguishes active
    /// orphan terminal-sequence discard from the sticky dropped-input guard so
    /// the footer does not blame "terminal data" when a user key was ignored
    /// while terminal input was settling.
    const orphan_control_string_hint = "Ignoring terminal data. Press an arrow key to continue.";
    const dropped_input_guard_hint = "Input ignored while settling. Press an arrow key to continue.";

    pub fn orphanDiscardHintText(self: *const Runtime) []const u8 {
        if (self.terminal_action_decoder.orphanDiscardHintActive()) return orphan_control_string_hint;
        if (self.cpr_fence_hint_active or self.decision_dropped_input_guard) return dropped_input_guard_hint;
        return "";
    }

    pub fn clearOrphanControlString(self: *Runtime, reason: []const u8) bool {
        return self.terminal_action_decoder.clearOrphanControlString(reason);
    }

    pub fn orphanDiscardHintActive(self: *const Runtime) bool {
        return self.terminal_action_decoder.orphanDiscardHintActive() or
            self.cpr_fence_hint_active or
            self.decision_dropped_input_guard;
    }

    /// Sticky affirmative-submission gate for decision surfaces (`RULES.md`
    /// S1). Intentionally excludes the DA1-clearable `cpr_fence_hint_active`:
    /// any dropped byte on a decision surface (CPR fence, orphan CSI, abrupt
    /// orphan control string, bare C1, or replay give-back) latches
    /// `decision_dropped_input_guard`, which clears ONLY on explicit trusted
    /// arrow navigation or decision-surface closure. Also blocks affirmative
    /// submission while an expected OSC 11 reply is actively holding bytes
    /// (`osc11_active_decision_guard`).
    pub fn decisionAffirmativeInputBlocked(self: *const Runtime) bool {
        return self.terminal_action_decoder.orphanDiscardHintActive() or
            self.decision_dropped_input_guard or
            self.osc11_active_decision_guard;
    }

    pub fn flushPendingControlString(
        self: *Runtime,
        now_ms: i64,
        question_freeform_selected: bool,
        enter_orphan_control_string: bool,
    ) input_action.TerminalInputIngress {
        return withTerminalInputEnrichment(
            self.terminal_action_decoder.flushPendingControlString(now_ms, enter_orphan_control_string),
            .{
                .now_ms = now_ms,
                .paste_active = false,
                .cancel_pending = false,
                .question_freeform_selected = question_freeform_selected,
                .orphan_control_string = enter_orphan_control_string,
            },
        );
    }

    pub fn takeDeferredTerminalInputByte(self: *Runtime) ?u8 {
        if (self.takeDeferredThemeMonitorByte()) |byte| return byte;
        if (self.terminal_cursor_probe.takeDeferredByte()) |byte| {
            self.deferred_terminal_input_source = .cursor_probe;
            return byte;
        }
        // A byte held from a launch read always arrived before any partial
        // candidate still sitting in the launch probe; drain it first so wire
        // order (including split bracketed-paste markers) is never inverted.
        if (self.terminal_launch_cursor.takeHeldByte()) |byte| return byte;
        if (self.terminal_launch_cursor.takeDeferredEventLoopByte()) |byte| {
            self.deferred_terminal_input_source = .launch_cursor;
            return byte;
        }
        return null;
    }

    /// Whether the byte `takeDeferredTerminalInputByte` gave last was a
    /// launch byte that ended a delivery, once: the input loop then settles
    /// that delivery before the next byte, as after a read.
    pub fn takeLaunchDeliveryEnd(self: *Runtime) bool {
        return self.terminal_launch_cursor.takeDeliveryEnd();
    }

    /// The input loop settled a delivery. Once it read every byte held at
    /// launch, the delivery that a full launch hold left open is over, so no
    /// reply that the terminal owed fx's launch queries can follow a paste's
    /// end in it any more (`owed_replies.zig`).
    pub fn noteDeliverySettled(self: *Runtime) void {
        if (self.terminal_launch_cursor.heldBytes().len == 0) self.terminal_launch_cursor.owed.end();
        self.terminal_theme_monitor.noteDeliveryEnd();
        self.terminal_launch_cursor.noteDeliveryEnd();
        self.terminal_cursor_probe.noteDeliveryEnd();
        self.terminal_action_decoder.noteDeliveryEnd();
    }

    pub fn takeDeferredThemeMonitorByte(self: *Runtime) ?u8 {
        std.debug.assert(self.deferred_terminal_input_source == null);
        if (self.terminal_theme_monitor.takeDeferredByte()) |byte| {
            self.deferred_terminal_input_source = .theme_monitor;
            return byte;
        }
        return null;
    }

    pub fn hasDeferredTerminalInputDispatch(self: *const Runtime) bool {
        return self.deferred_terminal_input_source != null;
    }

    pub fn consumeDeferredTerminalInputDispatch(self: *Runtime) ?DeferredTerminalInputSource {
        const source = self.deferred_terminal_input_source;
        self.deferred_terminal_input_source = null;
        return switch (source orelse return null) {
            .theme_monitor => blk: {
                std.debug.assert(self.terminal_theme_monitor.consumeDeferredInputDispatch());
                break :blk .theme_monitor;
            },
            .cursor_probe => blk: {
                std.debug.assert(self.terminal_cursor_probe.consumeDeferredInputDispatch());
                break :blk .cursor_probe;
            },
            .launch_cursor => blk: {
                std.debug.assert(self.terminal_launch_cursor.consumeDeferredEventLoopDispatch());
                break :blk .launch_cursor;
            },
        };
    }
};

fn feedRuntimeSequence(
    runtime: *Runtime,
    bytes: []const u8,
    context: input_action.TerminalDecodeContext,
) input_action.TerminalInputIngress {
    var ingress = input_action.TerminalInputIngress{};
    for (bytes) |byte| ingress = runtime.decodeTerminalByte(byte, context);
    return ingress;
}

test "replayed bytes keep live enrichment and event, and name no chord" {
    var runtime: Runtime = .{};
    defer runtime.deinit(std.testing.allocator);
    const context: input_action.TerminalDecodeContext = .{
        .now_ms = 1,
        .paste_active = false,
        .cancel_pending = false,
        .question_freeform_selected = true,
    };

    // Fallback: bytes with no chord, and printable bytes in a freeform answer.
    for ([_]u8{ '\r', 0x7f, 'x', '1' }) |byte| {
        const live = runtime.decodeTerminalByte(byte, context);
        const replay = runtime.decodeReplayedTerminalByte(byte, context);
        try std.testing.expectEqualDeep(live.event, replay.event);
        try std.testing.expect(replay.chord == null);
    }

    // Fallback: control bytes name their chord live, and the replay keeps the same event.
    for ([_]u8{ 3, 6, 11 }) |byte| {
        const live = runtime.decodeTerminalByte(byte, context);
        const replay = runtime.decodeReplayedTerminalByte(byte, context);
        try std.testing.expectEqualDeep(live.event, replay.event);
        try std.testing.expect(live.chord != null);
        try std.testing.expect(replay.chord == null);
    }

    // Near miss: Ctrl+Super+F reports remapped_byte 6. Core replays that byte as
    // a plain byte 6, which keeps the cursor motion and names no chord.
    const near_miss = feedRuntimeSequence(&runtime, "\x1b[102;13u", context);
    try std.testing.expectEqual(input_action.Action{ .remapped_byte = 6 }, near_miss.event.?.action.action);
    const near_chord = near_miss.chord.?;
    try std.testing.expect(near_chord.ctrl and near_chord.super);
    try std.testing.expectEqual(@as(u8, 'f'), near_chord.key.char);
    const direct = runtime.decodeTerminalByte(6, context);
    const replayed = runtime.decodeReplayedTerminalByte(6, context);
    try std.testing.expectEqualDeep(direct.event, replayed.event);
    try std.testing.expect(direct.chord != null);
    try std.testing.expect(replayed.chord == null);
}

test "the replies the terminal owed fx's launch queries end with the first delivery settled after the held bytes" {
    var runtime: Runtime = .{};
    defer runtime.deinit(std.testing.allocator);
    const launch = &runtime.terminal_launch_cursor;
    launch.noteAsked(0);
    launch.feed('k');
    launch.giveUp(.hold_full);
    launch.continuesInTerminal();
    // A delivery that settles while a held byte waits is not the one the hold left open.
    runtime.noteDeliverySettled();
    try std.testing.expect(launch.owed.answer);
    try std.testing.expectEqual(@as(?u8, 'k'), runtime.takeDeferredTerminalInputByte());
    try std.testing.expect(!runtime.takeLaunchDeliveryEnd());
    try std.testing.expect(launch.owed.answer);
    runtime.noteDeliverySettled();
    try std.testing.expect(!launch.owed.any());
}

test "deferred session input preserves delivery epochs and enforces a byte limit" {
    var runtime: Runtime = .{};
    defer runtime.deinit(std.testing.allocator);
    try std.testing.expect(try runtime.deferSessionInputByte(std.testing.allocator, 'a', 2));
    try std.testing.expect(try runtime.deferSessionInputByte(std.testing.allocator, 'b', 2));
    try std.testing.expect(!(try runtime.deferSessionInputByte(std.testing.allocator, 'c', 2)));
    try std.testing.expect(runtime.takeDeferredSessionInput() == null);
    try runtime.markDeferredSessionDeliveryEpoch(std.testing.allocator);
    try std.testing.expectEqual(@as(u8, 'a'), runtime.takeDeferredSessionInput().?.byte);
    try std.testing.expectEqual(@as(u8, 'b'), runtime.takeDeferredSessionInput().?.byte);
    try std.testing.expect(runtime.takeDeferredSessionInput().? == .delivery_epoch);
    try std.testing.expect(runtime.takeDeferredSessionInput() == null);
    try std.testing.expect(try runtime.deferSessionInputByte(std.testing.allocator, 'c', 2));
    try runtime.markDeferredSessionDeliveryEpoch(std.testing.allocator);
    try std.testing.expectEqual(@as(u8, 'c'), runtime.takeDeferredSessionInput().?.byte);
    try std.testing.expect(runtime.takeDeferredSessionInput().? == .delivery_epoch);
    try std.testing.expect(runtime.takeDeferredSessionInput() == null);
}

pub fn scanInputCursorVertical(
    input: *const InputRuntime,
    direction: visual_layout.Direction,
    terminal_cols: u16,
    pending_images: []const types.ImageAttachment,
) visual_layout.VerticalScan {
    return visual_layout.scanAdjacentRow(.{
        .input = input.edit_state.input.items,
        .cursor = input.edit_state.cursor,
        .terminal_cols = terminal_cols,
        .images = pending_images,
        .pasted_blocks = input.entities.pasted_blocks.items,
        .image_tokens = input.entities.image_tokens.items,
        .skill_tokens = input.entities.skill_tokens.items,
    }, direction, input.vertical_navigation.preferredColumn());
}

pub fn scanInputCursorRows(
    input: *const InputRuntime,
    direction: visual_layout.Direction,
    row_count: usize,
    terminal_cols: u16,
    pending_images: []const types.ImageAttachment,
) visual_layout.VerticalScan {
    return visual_layout.scanRowDelta(.{
        .input = input.edit_state.input.items,
        .cursor = input.edit_state.cursor,
        .terminal_cols = terminal_cols,
        .images = pending_images,
        .pasted_blocks = input.entities.pasted_blocks.items,
        .image_tokens = input.entities.image_tokens.items,
        .skill_tokens = input.entities.skill_tokens.items,
    }, direction, row_count, input.vertical_navigation.preferredColumn());
}

fn applyVerticalTargetForTest(
    runtime: *InputRuntime,
    scan: visual_layout.VerticalScan,
) bool {
    return runtime.vertical_navigation.applyTarget(
        &runtime.edit_state,
        &runtime.entities,
        if (scan.target) |target| target.raw_offset else null,
        scan.preferred_column,
    );
}

fn moveVerticalForTest(
    runtime: *InputRuntime,
    direction: visual_layout.Direction,
    terminal_cols: u16,
    pending_images: []const types.ImageAttachment,
) bool {
    return applyVerticalTargetForTest(
        runtime,
        scanInputCursorVertical(
            runtime,
            direction,
            terminal_cols,
            pending_images,
        ),
    );
}

fn moveHorizontalForTest(
    runtime: *InputRuntime,
    motion: input_action.MoveKind,
) bool {
    return horizontal_navigation.move(
        motion,
        &runtime.edit_state,
        &runtime.entities,
        &runtime.vertical_navigation,
    );
}

fn navigateComposerHistoryWithEntitiesForTest(
    runtime: *InputRuntime,
    alloc: Allocator,
    delta: i32,
    active_images: ?*ImageBlocks,
    first_image_id: usize,
    max_len: usize,
) !composer_history.NavigationResult {
    return runtime.composer_history.navigate(
        alloc,
        delta,
        .{
            .edit = &runtime.edit_state,
            .entities = &runtime.entities,
            .picker = &runtime.picker,
            .vertical_navigation = &runtime.vertical_navigation,
            .input_limit_rejection = &runtime.input_limit_rejection,
            .images = active_images,
        },
        first_image_id,
        max_len,
    );
}

fn navigateComposerHistoryForTest(
    runtime: *InputRuntime,
    alloc: Allocator,
    delta: i32,
) !void {
    const result = try navigateComposerHistoryWithEntitiesForTest(
        runtime,
        alloc,
        delta,
        null,
        1,
        std.math.maxInt(usize),
    );
    switch (result) {
        .unchanged, .limit_exceeded => {},
        .moved => |image_count| std.debug.assert(image_count == 0),
    }
}

fn primeComposerHistoryDraftForTest(
    runtime: *InputRuntime,
    alloc: Allocator,
    draft_text: []const u8,
) !void {
    try runtime.composer_history.record(
        alloc,
        1,
        "history entry",
        &.{},
        &.{},
        &.{},
        &.{},
    );
    try runtime.edit_state.setText(alloc, draft_text);
    try navigateComposerHistoryForTest(runtime, alloc, -1);
}

pub const MouseReportDiscardResult = escape_parser.MouseReportDiscardResult;
pub const isLegacyX10PayloadStage = escape_parser.isLegacyX10PayloadStage;
pub const isMouseReportPayloadStage = escape_parser.isMouseReportPayloadStage;
pub const isMouseReportDiscardStage = escape_parser.isMouseReportDiscardStage;
pub const isControlSequenceDiscardStage = escape_parser.isControlSequenceDiscardStage;
pub const beginMouseReportDiscard = escape_parser.beginMouseReportDiscard;
pub const consumeMouseReportDiscardByte = escape_parser.consumeMouseReportDiscardByte;
pub const consumeInputEscapeByte = escape_parser.consumeInputEscapeByte;
pub const consumeInputEscapeByteWithMouse = escape_parser.consumeInputEscapeByteWithMouse;
pub const controlByteFeatureAction = escape_parser.controlByteFeatureAction;

test "an edit keeps the model picker highlights until the text is no longer the command" {
    var runtime = InputRuntime{};
    defer runtime.deinit(std.testing.allocator);

    runtime.picker.draft.effort_highlight = .auto;
    runtime.picker.draft.speed_highlight = "fast";
    try runtime.edit_state.input.appendSlice(std.testing.allocator, "/model ");
    runtime.edit_state.cursor = runtime.edit_state.input.items.len;

    try runtime.insertionState().insertByte(std.testing.allocator, 'x');
    try std.testing.expect(runtime.picker.draft.effort_highlight != null);
    try std.testing.expect(runtime.picker.draft.speed_highlight != null);

    _ = runtime.edit_state.setCursor(0);
    try runtime.insertionState().insertByte(std.testing.allocator, 'x');
    try std.testing.expect(runtime.picker.draft.effort_highlight == null);
    try std.testing.expect(runtime.picker.draft.speed_highlight == null);
}

/// The column of the `/model` command in `runtime`, for a catalog that names
/// every model and level, so only the words decide.
fn modelPlaceForTest(runtime: *const InputRuntime) picker_columns.ModelPlace {
    const command = runtime.picker.activeModelCommand(&runtime.edit_state).?;
    var words: [picker_columns.model_word_count]picker_columns.Word = undefined;
    const count = picker_columns.leadingWords(runtime.edit_state.input.items, command.args_start, &words);
    return picker_columns.modelPlace(command.args_start, words[0..count], .{
        .model_known = true,
        .has_effort = true,
        .has_speed = true,
        .effort_known = true,
    });
}

test "typing after a picked model stays in the effort column" {
    var runtime = InputRuntime{};
    defer runtime.deinit(std.testing.allocator);

    try runtime.edit_state.input.appendSlice(std.testing.allocator, "/model openai/gpt-5 ");
    runtime.edit_state.cursor = runtime.edit_state.input.items.len;

    try runtime.insertionState().insertByte(std.testing.allocator, 'h');

    const place = modelPlaceForTest(&runtime);
    try std.testing.expectEqual(picker_state.ModelPickerStage.effort, place.stage);
    try std.testing.expectEqualStrings("h", runtime.edit_state.input.items[place.query_start..]);
}

test "model picker speed column starts after the picked level" {
    var runtime = InputRuntime{};
    defer runtime.deinit(std.testing.allocator);

    try runtime.edit_state.input.appendSlice(std.testing.allocator, "/model anthropic/claude-opus-4.6 high f");
    runtime.edit_state.cursor = runtime.edit_state.input.items.len;

    const place = modelPlaceForTest(&runtime);
    try std.testing.expectEqual(picker_state.ModelPickerStage.fast, place.stage);
    try std.testing.expectEqualStrings("f", runtime.edit_state.input.items[place.query_start..]);
    try std.testing.expectEqual("/model anthropic/claude-opus-4.6 high ".len, place.query_start);
}

test "bare model command at cursor is detected before submission" {
    var runtime = InputRuntime{};
    defer runtime.deinit(std.testing.allocator);

    try runtime.edit_state.input.appendSlice(std.testing.allocator, "  /model");
    runtime.edit_state.cursor = runtime.edit_state.input.items.len;

    try std.testing.expect(picker_state.isBareModelCommandAtCursor(&runtime.edit_state));
}

test "bare model command predicate ignores query text and mid-line cursor" {
    var runtime = InputRuntime{};
    defer runtime.deinit(std.testing.allocator);

    try runtime.edit_state.input.appendSlice(std.testing.allocator, "/model claude");
    runtime.edit_state.cursor = runtime.edit_state.input.items.len;
    try std.testing.expect(!picker_state.isBareModelCommandAtCursor(&runtime.edit_state));

    try runtime.textReplacementState().replace(std.testing.allocator, "/model");
    runtime.edit_state.cursor = 3;
    try std.testing.expect(!picker_state.isBareModelCommandAtCursor(&runtime.edit_state));
}

test "model command with trailing picker space is not bare" {
    var runtime = InputRuntime{};
    defer runtime.deinit(std.testing.allocator);

    try runtime.edit_state.input.appendSlice(std.testing.allocator, "/model ");
    runtime.edit_state.cursor = runtime.edit_state.input.items.len;

    try std.testing.expect(!picker_state.isBareModelCommandAtCursor(&runtime.edit_state));
    try std.testing.expect(runtime.picker.activeModelCommand(&runtime.edit_state) != null);
    try std.testing.expect(runtime.picker.isModelShapedInput(&runtime.edit_state));
}

test "model-shaped input covers bare command and active query" {
    var runtime = InputRuntime{};
    defer runtime.deinit(std.testing.allocator);

    try runtime.textReplacementState().replace(std.testing.allocator, "/model");
    try std.testing.expect(runtime.picker.isModelShapedInput(&runtime.edit_state));

    try runtime.textReplacementState().replace(std.testing.allocator, "/mo");
    try std.testing.expect(!runtime.picker.isModelShapedInput(&runtime.edit_state));
}

test "active file picker query opens at start of input" {
    var runtime = InputRuntime{};
    defer runtime.deinit(std.testing.allocator);

    try runtime.edit_state.input.appendSlice(std.testing.allocator, "@sr");
    runtime.edit_state.cursor = runtime.edit_state.input.items.len;

    const query = runtime.picker.activeFilePickerQuery(&runtime.edit_state).?;
    try std.testing.expectEqualStrings("sr", query.query);
    try std.testing.expectEqual(@as(usize, 0), query.at_offset);
    try std.testing.expectEqual(@as(usize, 1), query.token_start);
}

test "active file picker query opens after whitespace" {
    var runtime = InputRuntime{};
    defer runtime.deinit(std.testing.allocator);

    try runtime.edit_state.input.appendSlice(std.testing.allocator, "look at @src/main");
    runtime.edit_state.cursor = runtime.edit_state.input.items.len;

    const query = runtime.picker.activeFilePickerQuery(&runtime.edit_state).?;
    try std.testing.expectEqualStrings("src/main", query.query);
    try std.testing.expectEqual("look at ".len, query.at_offset);
    try std.testing.expectEqual("look at @".len, query.token_start);
}

test "active file picker query opens after delimiters and quotes" {
    const cases = [_][]const u8{
        "look at (@src/main",
        "look at [@src/main",
        "look at {@src/main",
        "look at <@src/main",
        "look at '@src/main",
        "look at \"@src/main",
        "look at `@src/main",
    };

    for (cases) |input| {
        var runtime = InputRuntime{};
        defer runtime.deinit(std.testing.allocator);
        try runtime.edit_state.input.appendSlice(std.testing.allocator, input);
        runtime.edit_state.cursor = runtime.edit_state.input.items.len;

        const query = runtime.picker.activeFilePickerQuery(&runtime.edit_state).?;
        try std.testing.expectEqualStrings("src/main", query.query);
    }
}

test "active file picker query ignores @ after a non-boundary byte" {
    var runtime = InputRuntime{};
    defer runtime.deinit(std.testing.allocator);

    try runtime.edit_state.input.appendSlice(std.testing.allocator, "user@host");
    runtime.edit_state.cursor = runtime.edit_state.input.items.len;

    try std.testing.expectEqual(@as(?picker_state.FilePickerQuery, null), runtime.picker.activeFilePickerQuery(&runtime.edit_state));
}

test "active file picker query preserves @ inside a path component" {
    var runtime = InputRuntime{};
    defer runtime.deinit(std.testing.allocator);

    try runtime.edit_state.input.appendSlice(std.testing.allocator, "@./node_modules/@types/pkg");
    runtime.edit_state.cursor = runtime.edit_state.input.items.len;

    const query = runtime.picker.activeFilePickerQuery(&runtime.edit_state).?;
    try std.testing.expectEqualStrings("./node_modules/@types/pkg", query.query);
}

test "active file picker query preserves punctuation inside the path query" {
    var runtime = InputRuntime{};
    defer runtime.deinit(std.testing.allocator);

    try runtime.edit_state.input.appendSlice(std.testing.allocator, "look at (@dir/file(name");
    runtime.edit_state.cursor = runtime.edit_state.input.items.len;

    const query = runtime.picker.activeFilePickerQuery(&runtime.edit_state).?;
    try std.testing.expectEqualStrings("dir/file(name", query.query);
}

test "active file picker query closes once a space is typed" {
    var runtime = InputRuntime{};
    defer runtime.deinit(std.testing.allocator);

    try runtime.edit_state.input.appendSlice(std.testing.allocator, "@src/main.zig ");
    runtime.edit_state.cursor = runtime.edit_state.input.items.len;

    try std.testing.expectEqual(@as(?picker_state.FilePickerQuery, null), runtime.picker.activeFilePickerQuery(&runtime.edit_state));
}

test "active file picker query keeps a quoted path open across spaces" {
    var runtime = InputRuntime{};
    defer runtime.deinit(std.testing.allocator);

    try runtime.edit_state.input.appendSlice(std.testing.allocator, "review @\"space dir/fi");
    runtime.edit_state.cursor = runtime.edit_state.input.items.len;

    const query = runtime.picker.activeFilePickerQuery(&runtime.edit_state).?;
    try std.testing.expectEqualStrings("space dir/fi", query.query);
    try std.testing.expect(query.quoted);
    try std.testing.expectEqual("review ".len, query.at_offset);
    try std.testing.expectEqual("review @\"".len, query.token_start);

    try runtime.textReplacementState().replace(std.testing.allocator, "review @\"space dir/file.txt\"");
    try std.testing.expectEqual(@as(?picker_state.FilePickerQuery, null), runtime.picker.activeFilePickerQuery(&runtime.edit_state));
}

test "active file picker query allows empty query right after @" {
    var runtime = InputRuntime{};
    defer runtime.deinit(std.testing.allocator);

    try runtime.edit_state.input.appendSlice(std.testing.allocator, "@");
    runtime.edit_state.cursor = runtime.edit_state.input.items.len;

    const query = runtime.picker.activeFilePickerQuery(&runtime.edit_state).?;
    try std.testing.expectEqualStrings("", query.query);
    try std.testing.expectEqual(@as(usize, 0), query.at_offset);
    try std.testing.expectEqual(@as(usize, 1), query.token_start);
}

test "active file picker query defers to model picker when active" {
    var runtime = InputRuntime{};
    defer runtime.deinit(std.testing.allocator);

    try runtime.edit_state.input.appendSlice(std.testing.allocator, "/model @foo");
    runtime.edit_state.cursor = runtime.edit_state.input.items.len;

    try std.testing.expect(runtime.picker.activeModelCommand(&runtime.edit_state) != null);
    try std.testing.expectEqual(@as(?picker_state.FilePickerQuery, null), runtime.picker.activeFilePickerQuery(&runtime.edit_state));
}

test "active inline skill query recognizes a later whitespace-delimited prefix" {
    var runtime = InputRuntime{};
    defer runtime.deinit(std.testing.allocator);

    try runtime.textReplacementState().replace(std.testing.allocator, "explain $man");

    const query = runtime.picker.activeInlineSkillQuery(&runtime.edit_state).?;
    try std.testing.expectEqualStrings("man", query.query);
    try std.testing.expectEqual("explain ".len, query.dollar_offset);
    try std.testing.expectEqual("explain $".len, query.token_start);
    try std.testing.expectEqual(picker_state.InlinePickerKind.skill, runtime.picker.inlinePickerTriggerKind(&runtime.edit_state).?);
}

test "active inline skill query accepts root empty and embedded tokens" {
    const accepted = [_][]const u8{
        "$man",
        "explain $",
        "explain$man",
        "explain one$two$man",
    };
    for (accepted) |input| {
        var runtime = InputRuntime{};
        defer runtime.deinit(std.testing.allocator);
        try runtime.textReplacementState().replace(std.testing.allocator, input);
        try std.testing.expect(runtime.picker.activeInlineSkillQuery(&runtime.edit_state) != null);
    }

    var terminated = InputRuntime{};
    defer terminated.deinit(std.testing.allocator);
    try terminated.textReplacementState().replace(std.testing.allocator, "explain $man ");
    try std.testing.expectEqual(@as(?picker_state.InlineSkillQuery, null), terminated.picker.activeInlineSkillQuery(&terminated.edit_state));
}

test "active inline skill query reads the $ word at the cursor, as the @ query does" {
    const Case = struct { text: []const u8, cursor: usize, query: []const u8, dollar_offset: usize };
    const cases = [_]Case{
        .{ .text = "$z fix this", .cursor = "$z".len, .query = "z", .dollar_offset = 0 },
        .{ .text = "$ fix this", .cursor = "$".len, .query = "", .dollar_offset = 0 },
        .{ .text = "explain $managed later", .cursor = "explain $man".len, .query = "man", .dollar_offset = "explain ".len },
        .{ .text = "a $one b $two", .cursor = "a $one".len, .query = "one", .dollar_offset = "a ".len },
    };
    for (cases) |case| {
        var runtime = InputRuntime{};
        defer runtime.deinit(std.testing.allocator);
        try runtime.textReplacementState().replace(std.testing.allocator, case.text);
        runtime.edit_state.cursor = case.cursor;
        const query = runtime.picker.activeInlineSkillQuery(&runtime.edit_state) orelse return error.TestExpectedSkillQuery;
        try std.testing.expectEqualStrings(case.query, query.query);
        try std.testing.expectEqual(case.dollar_offset, query.dollar_offset);
        try std.testing.expectEqual(picker_state.InlinePickerKind.skill, runtime.picker.inlinePickerTriggerKind(&runtime.edit_state).?);
    }

    // The cursor after the word's space, or before its `$`, is not in it.
    const outside = [_]Case{
        .{ .text = "$zig fix", .cursor = "$zig ".len, .query = "", .dollar_offset = 0 },
        .{ .text = "fix $zig", .cursor = "fix ".len, .query = "", .dollar_offset = 0 },
        .{ .text = "@src/$x later", .cursor = "@src/$x".len, .query = "", .dollar_offset = 0 },
    };
    for (outside) |case| {
        var runtime = InputRuntime{};
        defer runtime.deinit(std.testing.allocator);
        try runtime.textReplacementState().replace(std.testing.allocator, case.text);
        runtime.edit_state.cursor = case.cursor;
        try std.testing.expectEqual(@as(?picker_state.InlineSkillQuery, null), runtime.picker.activeInlineSkillQuery(&runtime.edit_state));
    }
}

test "active inline slash query recognizes a later whitespace-delimited prefix" {
    var runtime = InputRuntime{};
    defer runtime.deinit(std.testing.allocator);

    try runtime.textReplacementState().replace(std.testing.allocator, "explain /he");

    const query = runtime.picker.activeInlineSlashQuery(&runtime.edit_state).?;
    try std.testing.expectEqualStrings("/he", query.prefix);
    try std.testing.expectEqual(picker_state.InlinePickerKind.slash, runtime.picker.inlinePickerTriggerKind(&runtime.edit_state).?);
}

test "slash picker trigger recognizes a root query after multiline whitespace" {
    var runtime = InputRuntime{};
    defer runtime.deinit(std.testing.allocator);

    try runtime.textReplacementState().replace(std.testing.allocator, "\n   /");

    try std.testing.expectEqual(picker_state.InlinePickerKind.slash, runtime.picker.inlinePickerTriggerKind(&runtime.edit_state).?);
}

test "active inline slash query preserves leading menu and rejects incomplete tokens" {
    const cases = [_][]const u8{
        "/he",
        "  /he",
        "explain /",
        "explain/he",
        "explain /help ",
    };
    for (cases) |input| {
        var runtime = InputRuntime{};
        defer runtime.deinit(std.testing.allocator);
        try runtime.textReplacementState().replace(std.testing.allocator, input);
        try std.testing.expectEqual(@as(?picker_state.InlineSlashQuery, null), runtime.picker.activeInlineSlashQuery(&runtime.edit_state));
    }

    var mid_cursor = InputRuntime{};
    defer mid_cursor.deinit(std.testing.allocator);
    try mid_cursor.textReplacementState().replace(std.testing.allocator, "explain /help later");
    mid_cursor.edit_state.cursor = "explain /he".len;
    try std.testing.expectEqual(@as(?picker_state.InlineSlashQuery, null), mid_cursor.picker.activeInlineSlashQuery(&mid_cursor.edit_state));
}

test "an inline skill list that Esc hid shows again on the next edit of its word" {
    var runtime = InputRuntime{};
    defer runtime.deinit(std.testing.allocator);
    try runtime.textReplacementState().replace(std.testing.allocator, "explain $man");

    runtime.picker.dismissInlinePicker(&runtime.edit_state, .skill);
    try std.testing.expect(runtime.picker.isInlinePickerDismissed(&runtime.edit_state));
    try std.testing.expectEqual(@as(?picker_state.InlineSkillQuery, null), runtime.picker.activeInlineSkillQuery(&runtime.edit_state));

    try runtime.insertionState().insertByte(std.testing.allocator, 'a');
    try std.testing.expect(!runtime.picker.isInlinePickerDismissed(&runtime.edit_state));
    try std.testing.expectEqualStrings("mana", runtime.picker.activeInlineSkillQuery(&runtime.edit_state).?.query);
}

test "filter completion labels matches query case-insensitively" {
    const options = [_][]const u8{ "auto", "low", "medium", "high", "max" };
    var out: [5][]const u8 = undefined;

    const count = picker_state.filterCompletionLabels("H", &options, &out);

    try std.testing.expectEqual(@as(usize, 1), count);
    try std.testing.expectEqualStrings("high", out[0]);
}

test "filter completion labels ignores surrounding whitespace" {
    const options = [_][]const u8{ "auto", "low", "medium", "high", "max" };
    var out: [5][]const u8 = undefined;

    const count = picker_state.filterCompletionLabels(" max ", &options, &out);

    try std.testing.expectEqual(@as(usize, 1), count);
    try std.testing.expectEqualStrings("max", out[0]);
}

test "prompt history recalls previous inputs with up and down" {
    var runtime = InputRuntime{};
    defer runtime.deinit(std.testing.allocator);

    try runtime.composer_history.record(std.testing.allocator, 100, "first prompt", &.{}, &.{}, &.{}, &.{});
    try runtime.composer_history.record(std.testing.allocator, 100, "second prompt", &.{}, &.{}, &.{}, &.{});
    try runtime.edit_state.input.appendSlice(std.testing.allocator, "draft");

    try navigateComposerHistoryForTest(&runtime, std.testing.allocator, -1);
    try std.testing.expectEqualStrings("second prompt", runtime.edit_state.input.items);

    try navigateComposerHistoryForTest(&runtime, std.testing.allocator, -1);
    try std.testing.expectEqualStrings("first prompt", runtime.edit_state.input.items);

    try navigateComposerHistoryForTest(&runtime, std.testing.allocator, 1);
    try std.testing.expectEqualStrings("second prompt", runtime.edit_state.input.items);

    try navigateComposerHistoryForTest(&runtime, std.testing.allocator, 1);
    try std.testing.expectEqualStrings("draft", runtime.edit_state.input.items);
}

test "prompt history recall restores compact paste backing" {
    const alloc = std.testing.allocator;
    const placeholder = "[Pasted text #1, 1 line]";
    const backing = text_utils.repeat("x", paste_blocks.large_paste_char_threshold + 1);
    var runtime = InputRuntime{};
    defer runtime.deinit(alloc);

    try runtime.edit_state.input.appendSlice(alloc, placeholder);
    try appendPastedBlockForTest(&runtime, alloc, 1, backing);
    try runtime.composer_history.record(
        alloc,
        100,
        placeholder,
        runtime.entities.pasted_blocks.items,
        &.{},
        &.{},
        &.{},
    );
    runtime.inputResetState().clearCurrent(alloc);
    paste_blocks.clearBlocks(alloc, &runtime.entities.pasted_blocks);

    try navigateComposerHistoryForTest(&runtime, alloc, -1);

    try std.testing.expectEqualStrings(placeholder, runtime.edit_state.input.items);
    try std.testing.expectEqual(@as(usize, 1), runtime.entities.pasted_blocks.items.len);
    try std.testing.expectEqualStrings(backing, runtime.entities.pasted_blocks.items[0].text);
}

test "prompt history recall restores image snapshots with fresh ids and exact skills" {
    const alloc = std.testing.allocator;
    const original_bytes = "\x89PNG\r\n\x1a\nhistory";
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    {
        var source = try tmp.dir.createFile(std.testing.io, "history.png", .{});
        defer source.close(std.testing.io);
        try source.writeStreamingAll(std.testing.io, original_bytes);
    }
    const source_path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "history.png");
    defer alloc.free(source_path);
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const snapshot_dir = try std.Io.Dir.path.join(alloc, &.{ root, "snapshots" });
    defer alloc.free(snapshot_dir);

    var runtime = InputRuntime{};
    defer runtime.deinit(alloc);
    var images: ImageBlocks = .empty;
    defer deinitImageBlocksForTest(&images, alloc);

    const input = "see [Image #8] $review";
    try runtime.edit_state.input.appendSlice(alloc, input);
    try appendCapturedImageBlockForTest(
        &runtime,
        &images,
        alloc,
        source_path,
        snapshot_dir,
        8,
    );
    const skill_start = "see [Image #8] ".len;
    try runtime.entities.skill_tokens.append(alloc, .{
        .raw_start = skill_start,
        .raw_end = skill_start + "$review".len,
        .name = try alloc.dupe(u8, "review"),
        .path = try alloc.dupe(u8, "/tmp/exact/review/SKILL.md"),
    });
    try runtime.composer_history.record(
        alloc,
        100,
        runtime.edit_state.input.items,
        runtime.entities.pasted_blocks.items,
        images.items,
        runtime.entities.image_tokens.items,
        runtime.entities.skill_tokens.items,
    );
    {
        var source = try tmp.dir.createFile(
            std.testing.io,
            "history.png",
            .{ .truncate = true },
        );
        defer source.close(std.testing.io);
        try source.writeStreamingAll(
            std.testing.io,
            "\x89PNG\r\n\x1a\nhistory-replaced",
        );
    }
    var replacement_images: ImageBlocks = .empty;
    defer deinitImageBlocksForTest(&replacement_images, alloc);
    var replacement = try image_attachments.loadImageAttachment(
        alloc,
        source_path,
    );
    var replacement_owned = true;
    errdefer if (replacement_owned) {
        image_attachments.discardImageAttachment(alloc, replacement);
    };
    replacement.id = 8;
    try image_attachments.captureImageSnapshot(
        alloc,
        &replacement,
        snapshot_dir,
    );
    try replacement_images.append(alloc, replacement);
    replacement_owned = false;
    try runtime.composer_history.record(
        alloc,
        100,
        runtime.edit_state.input.items,
        runtime.entities.pasted_blocks.items,
        replacement_images.items,
        runtime.entities.image_tokens.items,
        runtime.entities.skill_tokens.items,
    );
    try std.testing.expectEqual(@as(usize, 2), runtime.composer_history.count());
    try std.testing.expect(!std.mem.eql(
        u8,
        runtime.composer_history.viewEntry(0).?.images[0].snapshot_sha256.?,
        runtime.composer_history.viewEntry(1).?.images[0].snapshot_sha256.?,
    ));

    for (images.items) |image| types.freeImageAttachment(alloc, image);
    images.clearRetainingCapacity();
    runtime.inputResetState().clearCurrent(alloc);

    try std.testing.expectEqual(
        composer_history.NavigationResult{ .moved = 1 },
        try navigateComposerHistoryWithEntitiesForTest(
            &runtime,
            alloc,
            -1,
            &images,
            100,
            4096,
        ),
    );
    try std.testing.expectEqualStrings("see [Image #100] $review", runtime.edit_state.input.items);
    try std.testing.expectEqual(@as(usize, 1), images.items.len);
    try std.testing.expectEqual(@as(usize, 100), images.items[0].id);
    try std.testing.expectEqual(@as(usize, 1), runtime.entities.image_tokens.items.len);
    try std.testing.expectEqual(@as(usize, 100), runtime.entities.image_tokens.items[0].id);
    try std.testing.expectEqual(@as(usize, 1), runtime.entities.skill_tokens.items.len);
    try std.testing.expectEqualStrings(
        "/tmp/exact/review/SKILL.md",
        runtime.entities.skill_tokens.items[0].path,
    );
    try std.testing.expect(runtime.entities.isValidSkillToken(
        runtime.edit_state.input.items,
        runtime.entities.skill_tokens.items[0],
    ));
}

test "prompt history semantic dedupe distinguishes paste and skill provenance" {
    const alloc = std.testing.allocator;
    const text = "$review check";
    const codex = [_]visual_layout.SkillTokenSpan{.{
        .raw_start = 0,
        .raw_end = "$review".len,
        .name = "review",
        .path = "/tmp/codex/review/SKILL.md",
    }};
    const claude = [_]visual_layout.SkillTokenSpan{.{
        .raw_start = 0,
        .raw_end = "$review".len,
        .name = "review",
        .path = "/tmp/claude/review/SKILL.md",
    }};
    var runtime = InputRuntime{};
    defer runtime.deinit(alloc);

    try runtime.composer_history.record(alloc, 100, text, &.{}, &.{}, &.{}, &codex);
    try runtime.composer_history.record(alloc, 100, text, &.{}, &.{}, &.{}, &codex);
    try runtime.composer_history.record(alloc, 100, text, &.{}, &.{}, &.{}, &claude);

    try std.testing.expectEqual(@as(usize, 2), runtime.composer_history.count());
    try std.testing.expectEqualStrings(
        "/tmp/codex/review/SKILL.md",
        runtime.composer_history.viewEntry(0).?.skill_tokens[0].path,
    );
    try std.testing.expectEqualStrings(
        "/tmp/claude/review/SKILL.md",
        runtime.composer_history.viewEntry(1).?.skill_tokens[0].path,
    );

    const placeholder = "[Pasted text #4, 1 line]";
    const first_paste = [_]paste_blocks.PastedBlock{.{
        .id = 4,
        .text = @constCast("first backing"),
        .line_count = 1,
        .span = .{ .raw_start = 0, .raw_end = placeholder.len },
    }};
    const second_paste = [_]paste_blocks.PastedBlock{.{
        .id = 4,
        .text = @constCast("second backing"),
        .line_count = 1,
        .span = .{ .raw_start = 0, .raw_end = placeholder.len },
    }};
    var paste_runtime_owner = InputRuntime{};
    defer paste_runtime_owner.deinit(alloc);
    try paste_runtime_owner.composer_history.record(
        alloc,
        100,
        placeholder,
        &first_paste,
        &.{},
        &.{},
        &.{},
    );
    try paste_runtime_owner.composer_history.record(
        alloc,
        100,
        placeholder,
        &second_paste,
        &.{},
        &.{},
        &.{},
    );
    try std.testing.expectEqual(
        @as(usize, 2),
        paste_runtime_owner.composer_history.count(),
    );
}

test "prompt history capture releases partial semantic entries across allocation failures" {
    const backing = testing_allocator.no_resize;
    const text = "[Pasted text #4, 1 line] $review";
    const blocks = [_]paste_blocks.PastedBlock{.{
        .id = 4,
        .text = @constCast("paste backing"),
        .line_count = 1,
        .span = .{ .raw_start = 0, .raw_end = "[Pasted text #4, 1 line]".len },
    }};
    const skills = [_]visual_layout.SkillTokenSpan{.{
        .raw_start = "[Pasted text #4, 1 line] ".len,
        .raw_end = text.len,
        .name = "review",
        .path = "/tmp/exact/review/SKILL.md",
    }};

    var probe = std.testing.FailingAllocator.init(backing, .{});
    {
        var runtime = InputRuntime{};
        try runtime.composer_history.record(
            probe.allocator(),
            100,
            text,
            &blocks,
            &.{},
            &.{},
            &skills,
        );
        runtime.deinit(probe.allocator());
    }
    try std.testing.expectEqual(probe.allocated_bytes, probe.freed_bytes);

    for (0..probe.alloc_index) |fail_index| {
        var failing = std.testing.FailingAllocator.init(
            backing,
            .{ .fail_index = fail_index },
        );
        var runtime = InputRuntime{};
        if (runtime.composer_history.record(
            failing.allocator(),
            100,
            text,
            &blocks,
            &.{},
            &.{},
            &skills,
        )) {
            return error.TestExpectedError;
        } else |err| {
            try std.testing.expectEqual(error.OutOfMemory, err);
        }
        try std.testing.expectEqual(@as(usize, 0), runtime.composer_history.count());
        runtime.deinit(failing.allocator());
        try std.testing.expect(failing.has_induced_failure);
        try std.testing.expectEqual(failing.allocated_bytes, failing.freed_bytes);
    }
}

test "prompt history replacement preserves the draft across allocation failures" {
    const Fixture = struct {
        const history_text = "[Pasted text #4, 1 line] $review";
        const history_blocks = [_]paste_blocks.PastedBlock{.{
            .id = 4,
            .text = @constCast("paste backing"),
            .line_count = 1,
            .span = .{
                .raw_start = 0,
                .raw_end = "[Pasted text #4, 1 line]".len,
            },
        }};
        const history_skills = [_]visual_layout.SkillTokenSpan{.{
            .raw_start = "[Pasted text #4, 1 line] ".len,
            .raw_end = history_text.len,
            .name = "review",
            .path = "/tmp/exact/review/SKILL.md",
        }};

        fn init(runtime: *InputRuntime, alloc: Allocator) !void {
            try runtime.composer_history.record(
                alloc,
                100,
                history_text,
                &history_blocks,
                &.{},
                &.{},
                &history_skills,
            );
            try runtime.edit_state.input.appendSlice(alloc, "unsent draft");
            runtime.edit_state.cursor = runtime.edit_state.input.items.len;
        }
    };
    const backing = testing_allocator.no_resize;

    var probe = std.testing.FailingAllocator.init(backing, .{});
    var replacement_allocations: usize = undefined;
    {
        var runtime = InputRuntime{};
        try Fixture.init(&runtime, probe.allocator());
        const first_replacement_allocation = probe.alloc_index;
        _ = try navigateComposerHistoryWithEntitiesForTest(
            &runtime,
            probe.allocator(),
            -1,
            null,
            1,
            4096,
        );
        replacement_allocations = probe.alloc_index - first_replacement_allocation;
        runtime.deinit(probe.allocator());
    }
    try std.testing.expectEqual(probe.allocated_bytes, probe.freed_bytes);

    for (0..replacement_allocations) |replacement_fail_index| {
        var failing = std.testing.FailingAllocator.init(backing, .{});
        var runtime = InputRuntime{};
        try Fixture.init(&runtime, failing.allocator());
        failing.fail_index = failing.alloc_index + replacement_fail_index;

        if (navigateComposerHistoryWithEntitiesForTest(
            &runtime,
            failing.allocator(),
            -1,
            null,
            1,
            4096,
        )) |_| {
            return error.TestExpectedError;
        } else |err| {
            try std.testing.expectEqual(error.OutOfMemory, err);
        }
        try std.testing.expectEqualStrings("unsent draft", runtime.edit_state.input.items);
        try std.testing.expectEqual(
            @as(usize, "unsent draft".len),
            runtime.edit_state.cursor,
        );
        try std.testing.expectEqual(@as(?usize, null), runtime.composer_history.activeIndex());
        try std.testing.expect(runtime.composer_history.draftView() == null);
        try std.testing.expectEqual(@as(usize, 0), runtime.entities.pasted_blocks.items.len);
        try std.testing.expectEqual(@as(usize, 0), runtime.entities.skill_tokens.items.len);

        runtime.deinit(failing.allocator());
        try std.testing.expect(failing.has_induced_failure);
        try std.testing.expectEqual(failing.allocated_bytes, failing.freed_bytes);
    }
}

test "prompt history restores the saved draft after editing a recalled entry" {
    const alloc = std.testing.allocator;
    var runtime = InputRuntime{};
    defer runtime.deinit(alloc);

    try runtime.composer_history.record(alloc, 100, "historical prompt", &.{}, &.{}, &.{}, &.{});
    try runtime.edit_state.input.appendSlice(alloc, "unsent draft");

    try navigateComposerHistoryForTest(&runtime, alloc, -1);
    try runtime.insertionState().insertSlice(alloc, "_edited");
    try std.testing.expectEqualStrings("historical prompt_edited", runtime.edit_state.input.items);
    try std.testing.expectEqual(@as(?usize, 0), runtime.composer_history.activeIndex());
    try std.testing.expectEqualStrings("unsent draft", runtime.composer_history.draftText().?);

    try navigateComposerHistoryForTest(&runtime, alloc, 1);
    try std.testing.expectEqualStrings("unsent draft", runtime.edit_state.input.items);
    try std.testing.expectEqual(@as(?usize, null), runtime.composer_history.activeIndex());
    try std.testing.expect(runtime.composer_history.draftView() == null);
}

test "prompt history restores the complete saved semantic draft" {
    const alloc = std.testing.allocator;
    const original_bytes = "\x89PNG\r\n\x1a\nsaved-draft";
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    {
        var source = try tmp.dir.createFile(std.testing.io, "draft.png", .{});
        defer source.close(std.testing.io);
        try source.writeStreamingAll(std.testing.io, original_bytes);
    }
    const source_path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "draft.png");
    defer alloc.free(source_path);
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const snapshot_dir = try std.Io.Dir.path.join(alloc, &.{ root, "snapshots" });
    defer alloc.free(snapshot_dir);

    var runtime = InputRuntime{};
    defer runtime.deinit(alloc);
    var images: ImageBlocks = .empty;
    defer deinitImageBlocksForTest(&images, alloc);

    try runtime.composer_history.record(
        alloc,
        100,
        "historical prompt",
        &.{},
        &.{},
        &.{},
        &.{},
    );
    const draft = "[Pasted text #4, 1 line] [Image #8] $review";
    try runtime.edit_state.input.appendSlice(alloc, draft);
    try appendPastedBlockForTest(&runtime, alloc, 4, "saved paste backing");
    try appendCapturedImageBlockForTest(
        &runtime,
        &images,
        alloc,
        source_path,
        snapshot_dir,
        8,
    );
    const skill_start = draft.len - "$review".len;
    try runtime.entities.skill_tokens.append(alloc, .{
        .raw_start = skill_start,
        .raw_end = draft.len,
        .name = try alloc.dupe(u8, "review"),
        .path = try alloc.dupe(u8, "/tmp/exact/review/SKILL.md"),
    });
    runtime.edit_state.cursor = 5;

    try std.testing.expectEqual(
        composer_history.NavigationResult{ .moved = 0 },
        try navigateComposerHistoryWithEntitiesForTest(
            &runtime,
            alloc,
            -1,
            &images,
            100,
            4096,
        ),
    );
    try std.testing.expectEqualStrings("historical prompt", runtime.edit_state.input.items);
    try std.testing.expectEqual(@as(usize, 0), images.items.len);

    try std.testing.expectEqual(
        composer_history.NavigationResult{ .moved = 0 },
        try navigateComposerHistoryWithEntitiesForTest(
            &runtime,
            alloc,
            1,
            &images,
            100,
            4096,
        ),
    );
    try std.testing.expectEqualStrings(draft, runtime.edit_state.input.items);
    try std.testing.expectEqual(draft.len, runtime.edit_state.cursor);
    try std.testing.expectEqual(@as(usize, 1), runtime.entities.pasted_blocks.items.len);
    try std.testing.expectEqualStrings(
        "saved paste backing",
        runtime.entities.pasted_blocks.items[0].text,
    );
    try std.testing.expectEqual(@as(usize, 1), images.items.len);
    try std.testing.expectEqual(@as(usize, 8), images.items[0].id);
    try std.testing.expectEqual(@as(usize, 1), runtime.entities.image_tokens.items.len);
    try std.testing.expectEqual(@as(usize, 8), runtime.entities.image_tokens.items[0].id);
    try std.testing.expectEqual(@as(usize, 1), runtime.entities.skill_tokens.items.len);
    try std.testing.expectEqualStrings(
        "/tmp/exact/review/SKILL.md",
        runtime.entities.skill_tokens.items[0].path,
    );
    try std.testing.expectEqual(@as(?usize, null), runtime.composer_history.activeIndex());
    try std.testing.expect(runtime.composer_history.draftView() == null);
}

test "prompt history limit rejection preserves active and saved drafts" {
    const alloc = std.testing.allocator;
    var runtime = InputRuntime{};
    defer runtime.deinit(alloc);

    try runtime.composer_history.record(
        alloc,
        100,
        "oversized",
        &.{},
        &.{},
        &.{},
        &.{},
    );
    try runtime.composer_history.record(alloc, 100, "new", &.{}, &.{}, &.{}, &.{});
    try runtime.edit_state.input.appendSlice(alloc, "unsent draft");

    try std.testing.expectEqual(
        composer_history.NavigationResult{ .moved = 0 },
        try navigateComposerHistoryWithEntitiesForTest(
            &runtime,
            alloc,
            -1,
            null,
            1,
            4096,
        ),
    );
    try std.testing.expectEqualStrings("new", runtime.edit_state.input.items);
    try std.testing.expectEqual(@as(?usize, 1), runtime.composer_history.activeIndex());
    try std.testing.expectEqualStrings(
        "unsent draft",
        runtime.composer_history.draftText().?,
    );

    runtime.vertical_navigation.preferred_column = 7;
    try std.testing.expectEqual(
        composer_history.NavigationResult{ .limit_exceeded = "oversized".len },
        try navigateComposerHistoryWithEntitiesForTest(
            &runtime,
            alloc,
            -1,
            null,
            1,
            4,
        ),
    );
    try std.testing.expectEqualStrings("new", runtime.edit_state.input.items);
    try std.testing.expectEqual(@as(?usize, 1), runtime.composer_history.activeIndex());
    try std.testing.expectEqualStrings(
        "unsent draft",
        runtime.composer_history.draftText().?,
    );
    try std.testing.expectEqual(@as(?usize, 7), runtime.vertical_navigation.preferredColumn());
}

test "prompt history limit counts registered paste backing text" {
    const alloc = std.testing.allocator;
    const placeholder = "[Pasted text #1, 1 line]";
    const backing = text_utils.repeat("x", paste_blocks.large_paste_char_threshold + 1);
    const blocks = [_]paste_blocks.PastedBlock{.{
        .id = 1,
        .text = @constCast(backing),
        .line_count = 1,
        .span = .{ .raw_start = 0, .raw_end = placeholder.len },
    }};
    var runtime = InputRuntime{};
    defer runtime.deinit(alloc);

    try runtime.composer_history.record(
        alloc,
        100,
        placeholder,
        &blocks,
        &.{},
        &.{},
        &.{},
    );
    try runtime.edit_state.input.appendSlice(alloc, "draft");

    try std.testing.expectEqual(
        composer_history.NavigationResult{ .limit_exceeded = backing.len },
        try navigateComposerHistoryWithEntitiesForTest(
            &runtime,
            alloc,
            -1,
            null,
            1,
            backing.len - 1,
        ),
    );
    try std.testing.expectEqualStrings("draft", runtime.edit_state.input.items);
    try std.testing.expectEqual(@as(?usize, null), runtime.composer_history.activeIndex());
}

test "prompt history corrupt image rejection preserves the active draft" {
    const alloc = std.testing.allocator;
    const original_bytes = "\x89PNG\r\n\x1a\nhistory";
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    {
        var source = try tmp.dir.createFile(std.testing.io, "history.png", .{});
        defer source.close(std.testing.io);
        try source.writeStreamingAll(std.testing.io, original_bytes);
    }
    const source_path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "history.png");
    defer alloc.free(source_path);
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const snapshot_dir = try std.Io.Dir.path.join(alloc, &.{ root, "snapshots" });
    defer alloc.free(snapshot_dir);

    var runtime = InputRuntime{};
    defer runtime.deinit(alloc);
    var images: ImageBlocks = .empty;
    defer deinitImageBlocksForTest(&images, alloc);

    try runtime.edit_state.input.appendSlice(alloc, "[Image #8]");
    try appendCapturedImageBlockForTest(
        &runtime,
        &images,
        alloc,
        source_path,
        snapshot_dir,
        8,
    );
    try runtime.composer_history.record(
        alloc,
        100,
        runtime.edit_state.input.items,
        &.{},
        images.items,
        runtime.entities.image_tokens.items,
        &.{},
    );
    const snapshot_path = runtime.composer_history.viewEntry(0).?.images[0].snapshot_path.?;
    {
        var snapshot = try std.Io.Dir.createFileAbsolute(
            std.testing.io,
            snapshot_path,
            .{ .truncate = true },
        );
        defer snapshot.close(std.testing.io);
        try snapshot.writeStreamingAll(std.testing.io, "corrupt");
    }
    for (images.items) |image| types.freeImageAttachment(alloc, image);
    images.clearRetainingCapacity();
    runtime.inputResetState().clearCurrent(alloc);
    try runtime.edit_state.input.appendSlice(alloc, "unsent draft");
    runtime.edit_state.cursor = runtime.edit_state.input.items.len;
    runtime.vertical_navigation.preferred_column = 3;

    try std.testing.expectError(
        error.ImageSnapshotCorrupt,
        navigateComposerHistoryWithEntitiesForTest(
            &runtime,
            alloc,
            -1,
            &images,
            100,
            4096,
        ),
    );
    try std.testing.expectEqualStrings("unsent draft", runtime.edit_state.input.items);
    try std.testing.expectEqual(@as(usize, "unsent draft".len), runtime.edit_state.cursor);
    try std.testing.expectEqual(@as(?usize, null), runtime.composer_history.activeIndex());
    try std.testing.expect(runtime.composer_history.draftView() == null);
    try std.testing.expectEqual(@as(usize, 0), images.items.len);
    try std.testing.expectEqual(@as(?usize, 3), runtime.vertical_navigation.preferredColumn());
}

test "backspace removes full utf8 rune from input" {
    var runtime = InputRuntime{};
    defer runtime.deinit(std.testing.allocator);

    try runtime.edit_state.input.appendSlice(std.testing.allocator, "a😀");
    runtime.edit_state.cursor = runtime.edit_state.input.items.len;

    try std.testing.expect(runtime.deletionState(null).delete(
        std.testing.allocator,
        .character_left,
    ));
    try std.testing.expectEqualStrings("a", runtime.edit_state.input.items);
}

test "composer movement and deletion keep terminal characters atomic" {
    const alloc = std.testing.allocator;

    {
        var runtime = InputRuntime{};
        defer runtime.deinit(alloc);
        try runtime.insertionState().insertSlice(alloc, "Ae\u{301}B");
        _ = moveHorizontalForTest(&runtime, .character_left);
        _ = moveHorizontalForTest(&runtime, .character_left);
        try std.testing.expectEqual(@as(usize, 1), runtime.edit_state.cursor);
        try runtime.insertionState().insertSlice(alloc, "X");
        try std.testing.expectEqualStrings("AXe\u{301}B", runtime.edit_state.input.items);
    }

    for ([_][]const u8{ "🇺🇸", "👍🏽", "👨‍👩‍👧‍👦" }) |character| {
        var runtime = InputRuntime{};
        defer runtime.deinit(alloc);
        try runtime.insertionState().insertSlice(alloc, "A");
        try runtime.insertionState().insertSlice(alloc, character);
        try runtime.insertionState().insertSlice(alloc, "B");
        _ = moveHorizontalForTest(&runtime, .character_left);
        try std.testing.expect(runtime.deletionState(null).delete(
            alloc,
            .character_left,
        ));
        try std.testing.expectEqualStrings("AB", runtime.edit_state.input.items);
        try std.testing.expectEqual(@as(usize, 1), runtime.edit_state.cursor);
    }

    {
        var runtime = InputRuntime{};
        defer runtime.deinit(alloc);
        try runtime.insertionState().insertSlice(alloc, "A👨‍👩‍👧‍👦B");
        runtime.edit_state.cursor = 1;
        try std.testing.expect(runtime.deletionState(null).delete(
            alloc,
            .character_right,
        ));
        try std.testing.expectEqualStrings("AB", runtime.edit_state.input.items);
        try std.testing.expectEqual(@as(usize, 1), runtime.edit_state.cursor);
    }
}

test "backspace removes image placeholder atomically and frees its attachment" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    {
        var snapshot = try tmp.dir.createFile(std.testing.io, "snapshot.bin", .{});
        defer snapshot.close(std.testing.io);
        try snapshot.writeStreamingAll(std.testing.io, "snapshot");
    }
    const snapshot_path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "snapshot.bin");
    defer alloc.free(snapshot_path);
    var runtime = InputRuntime{};
    defer runtime.deinit(alloc);

    var blocks: ImageBlocks = .empty;
    defer {
        for (blocks.items) |img| {
            alloc.free(img.path);
            alloc.free(img.media_type);
        }
        blocks.deinit(alloc);
    }

    try runtime.edit_state.input.appendSlice(alloc, "ab[Image #7]cd");
    runtime.edit_state.cursor = "ab[Image #7]".len;
    try runtime.entities.image_tokens.append(alloc, .{
        .id = 7,
        .span = .{ .raw_start = "ab".len, .raw_end = "ab[Image #7]".len },
    });
    try blocks.append(alloc, .{
        .id = 7,
        .path = try alloc.dupe(u8, "/tmp/x.png"),
        .media_type = try alloc.dupe(u8, "image/png"),
        .snapshot_path = try alloc.dupe(u8, snapshot_path),
        .snapshot_sha256 = try alloc.dupe(u8, "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"),
    });

    try std.testing.expect(runtime.deletionState(&blocks).delete(
        alloc,
        .character_left,
    ));
    try std.testing.expectEqualStrings("abcd", runtime.edit_state.input.items);
    try std.testing.expectEqual(@as(usize, 2), runtime.edit_state.cursor);
    try std.testing.expectEqual(@as(usize, 0), blocks.items.len);
    try std.testing.expectError(
        error.FileNotFound,
        std.Io.Dir.openFileAbsolute(std.testing.io, snapshot_path, .{}),
    );
}

test "backspace image placeholder removal preserves sorted attachment ids" {
    const alloc = std.testing.allocator;
    var runtime = InputRuntime{};
    defer runtime.deinit(alloc);

    var blocks: ImageBlocks = .empty;
    defer {
        for (blocks.items) |img| {
            alloc.free(img.path);
            alloc.free(img.media_type);
        }
        blocks.deinit(alloc);
    }

    try runtime.edit_state.input.appendSlice(alloc, "[Image #1][Image #2][Image #3]");
    runtime.edit_state.cursor = "[Image #1][Image #2]".len;
    var token_start: usize = 0;
    inline for (.{ 1, 2, 3 }) |id| {
        var token_buf: [32]u8 = undefined;
        const token = try std.mem.print(&token_buf, "[Image #{d}]", .{id});
        try runtime.entities.image_tokens.append(alloc, .{
            .id = id,
            .span = .{ .raw_start = token_start, .raw_end = token_start + token.len },
        });
        token_start += token.len;
        try blocks.append(alloc, .{
            .id = id,
            .path = try alloc.print("/tmp/{d}.png", .{id}),
            .media_type = try alloc.dupe(u8, "image/png"),
        });
    }

    try std.testing.expect(runtime.deletionState(&blocks).delete(
        alloc,
        .character_left,
    ));
    try std.testing.expectEqual(@as(usize, 2), blocks.items.len);
    try std.testing.expect(image_attachments.imageAttachmentsSortedById(blocks.items));
    try std.testing.expectEqual(@as(usize, 1), blocks.items[0].id);
    try std.testing.expectEqual(@as(usize, 3), blocks.items[1].id);
}

test "clear prompt history removes previous prompts" {
    var runtime = InputRuntime{};
    defer runtime.deinit(std.testing.allocator);

    try runtime.composer_history.record(std.testing.allocator, 100, "one", &.{}, &.{}, &.{}, &.{});
    try runtime.composer_history.record(std.testing.allocator, 100, "two", &.{}, &.{}, &.{}, &.{});
    runtime.composer_history.clear(std.testing.allocator);

    try std.testing.expectEqual(@as(usize, 0), runtime.composer_history.count());
    try std.testing.expect(runtime.composer_history.activeIndex() == null);
}

test "prompt history bulk install preserves chronological bytes and replaces prior entries" {
    const alloc = std.testing.allocator;
    var runtime = InputRuntime{};
    defer runtime.deinit(alloc);
    try runtime.composer_history.record(alloc, 100, "old", &.{}, &.{}, &.{}, &.{});
    const invalid = [_]u8{ 0xff, 0x00, 0xfe };

    try runtime.composer_history.installTextEntries(alloc, &.{ "first", &invalid, "third" });

    try std.testing.expectEqual(@as(usize, 3), runtime.composer_history.count());
    try std.testing.expectEqualStrings("first", runtime.composer_history.entryText(0).?);
    try std.testing.expectEqualSlices(u8, &invalid, runtime.composer_history.entryText(1).?);
    try std.testing.expectEqualStrings("third", runtime.composer_history.entryText(2).?);
    try std.testing.expectEqual(@as(?usize, null), runtime.composer_history.activeIndex());
}

test "input escape parser separates plain up down from history arrows" {
    try expectEscapeAction("[A", .cursor_up);
    try expectEscapeAction("[B", .cursor_down);
    try expectEscapeAction("OA", .cursor_up);
    try expectEscapeAction("OB", .cursor_down);
    try expectEscapeAction("[1;1A", .cursor_up);
    try expectEscapeAction("[1;1B", .cursor_down);
    try expectEscapeAction("[57352;1u", .cursor_up);
    try expectEscapeAction("[57353;1u", .cursor_down);
    try expectEscapeAction("[57352u", .cursor_up);
    try expectEscapeAction("[57353u", .cursor_down);
}

test "input escape parser recognizes unmodified kitty Escape" {
    try expectEscapeAction("[27u", .escape);
    try expectEscapeAction("[27;1u", .escape);
    try expectEscapeAction("[27;1:1u", .escape);
    try expectEscapeAction("[27;1:2u", .escape);
    try expectEscapeAction("[27;1:3u", .ignore);
    // Ghostty with Num Lock active sends modifier 128 (bit 7).
    try expectEscapeAction("[27;129u", .escape);
    try expectEscapeAction("[27;129:1u", .escape);
    // Caps Lock (bit 6) should also be ignored.
    try expectEscapeAction("[27;65u", .escape);
    try expectEscapeAction("[27;65:1u", .escape);
}

test "input escape parser resolves unmodified kitty Backspace to a delete byte" {
    // Plain Backspace under the Kitty protocol is single-parameter ESC[127u.
    try expectEscapeAction("[127u", .{ .remapped_byte = 127 });
    // Modifier param is bitmask+1: ;1 = none, ;3 = Alt, ;9 = Super.
    try expectEscapeAction("[127;1u", .{ .remapped_byte = 127 });
    try expectEscapeAction("[127;3u", .delete_word_left);
    try expectEscapeAction("[127;9u", .delete_to_line_start);
    try expectEscapeAction("[13u", .{ .remapped_byte = '\r' });
    try expectEscapeAction("[13;1u", .{ .remapped_byte = '\r' });
    try expectEscapeAction("[9u", .{ .remapped_byte = '\t' });
    try expectEscapeAction("[9;1u", .{ .remapped_byte = '\t' });
}

test "input escape parser maps Ctrl+Backspace to word deletion" {
    const reports = [_][]const u8{
        "[127;5u",
        "[127;6u",
        "[127;69u",
        "[127;133u",
        "[127;5:1u",
        "[127;5:2u",
        "[27;5;127~",
    };
    for (reports) |report| {
        try expectEscapeAction(report, .delete_word_left);
    }
    try expectEscapeAction("[127;5:3u", .ignore);
    try expectEscapeAction("[127;13u", .delete_to_line_start);
}

test "input escape parser resolves unmapped single-parameter CSI u to ignore" {
    // A null result would leave the leading ESC's pending-cancel armed.
    try expectEscapeAction("[49u", .ignore);
    try expectEscapeAction("[111u", .ignore);
}

test "input escape parser preserves modified arrow intent" {
    try expectEscapeAction("[57352;2u", moveEscape(.visual_up, true));
    try expectEscapeAction("[57352;3u", moveEscape(.paragraph_up, false));
    try expectEscapeAction("[57353;5u", moveEscape(.visual_down, false));
    try expectEscapeAction("[57353;9u", moveEscape(.draft_end, false));
    try expectEscapeAction("[1;4D", moveEscape(.word_left, true));
}

test "input escape parser maps kitty keypad keys to their main-row characters" {
    // Kitty reports keypad keys as dedicated codes: KP_0..KP_9 = 57399-57408.
    try expectEscapeAction("[57399u", .{ .remapped_byte = '0' });
    try expectEscapeAction("[57408u", .{ .remapped_byte = '9' });
    try expectEscapeAction("[57400;1u", .{ .remapped_byte = '1' });
    // Num Lock (bit 7) is a lock state, not a modifier.
    try expectEscapeAction("[57400;129u", .{ .remapped_byte = '1' });
    try expectEscapeAction("[57409u", .{ .remapped_byte = '.' });
    try expectEscapeAction("[57410u", .{ .remapped_byte = '/' });
    try expectEscapeAction("[57411u", .{ .remapped_byte = '*' });
    try expectEscapeAction("[57412u", .{ .remapped_byte = '-' });
    try expectEscapeAction("[57413u", .{ .remapped_byte = '+' });
    try expectEscapeAction("[57415u", .{ .remapped_byte = '=' });
    // Shift keeps the character; the main row has no text for the other
    // modifiers, and Hyper/Meta must not start typing digits either.
    try expectEscapeAction("[57412;2u", .{ .remapped_byte = '-' });
    try expectEscapeAction("[57410;3u", .ignore);
    try expectEscapeAction("[57410;5u", .ignore);
    try expectEscapeAction("[57412;9u", .ignore);
    try expectEscapeAction("[57412;17u", .ignore);
    try expectEscapeAction("[57412;33u", .ignore);
    try expectEscapeAction("\x1b[57412u", .ignore);
    try expectEscapeAction("\x1b[57412;2u", .ignore);
}

test "input escape parser keeps keypad Enter, navigation, and Delete contracts" {
    try expectEscapeAction("[57414u", .{ .remapped_byte = '\r' });
    try expectEscapeAction("[57414;1u", .{ .remapped_byte = '\r' });
    try expectEscapeAction("[57414;5u", .{ .remapped_byte = '\r' });
    try expectEscapeAction("[57414;2u", .insert_newline);
    try expectEscapeAction("[57414;3u", .insert_newline);
    try expectEscapeAction("[57419;1u", .cursor_up);
    try expectEscapeAction("[57420;1u", .cursor_down);
    try expectEscapeAction("[57417;1u", .cursor_left);
    try expectEscapeAction("[57418;1u", .cursor_right);
    try expectEscapeAction("[57423;1u", .home);
    try expectEscapeAction("[57424;1u", .end);
    try expectEscapeAction("[57419;2u", moveEscape(.visual_up, true));
    try expectEscapeAction("[57417;5u", moveEscape(.word_left, false));
    try expectEscapeAction("[57421u", .page_up);
    try expectEscapeAction("[57422u", .page_down);
    try expectEscapeAction("[57426u", .delete_next);
    try expectEscapeAction("[3;1~", .delete_next);
    try expectEscapeAction("[57426;2u", .ignore);
    try expectEscapeAction("[3;2~", .ignore);
    try expectEscapeAction("[57426;3u", .delete_word_right);
    try expectEscapeAction("[3;3~", .delete_word_right);
    try expectEscapeAction("[57426;5u", .delete_word_right);
    try expectEscapeAction("[3;5~", .delete_word_right);
    try expectEscapeAction("[57426;9u", .delete_to_line_end);
    try expectEscapeAction("[3;9~", .delete_to_line_end);
    // Keypad keys with no main-row equivalent stay unmapped.
    try expectEscapeAction("[57416u", .ignore);
    try expectEscapeAction("[57425u", .ignore);
    try expectEscapeAction("[57427u", .ignore);
}

test "input escape parser ignores Caps Lock and Num Lock bits on tilde and navigation keys" {
    // Delete (ESC[3;...~) with Caps Lock (64 -> 65), Num Lock (128 -> 129), and both (192 -> 193).
    try expectEscapeAction("[3;65~", .delete_next);
    try expectEscapeAction("[3;129~", .delete_next);
    try expectEscapeAction("[3;193~", .delete_next);
    try expectEscapeAction("[3;129:1~", .delete_next);
    try expectEscapeAction("[3;129:2~", .delete_next);
    try expectEscapeAction("[3;129:3~", .ignore);
    try expectEscapeAction("[3;131~", .delete_word_right);
    try expectEscapeAction("[3;133~", .delete_word_right);
    try expectEscapeAction("[3;137~", .delete_to_line_end);
    try expectEscapeAction("[3;2~", .ignore);
    try expectEscapeAction("[3;130~", .ignore);

    // PgUp / PgDn with lock bits and event types.
    try expectEscapeAction("[5;65~", .page_up);
    try expectEscapeAction("[5;129~", .page_up);
    try expectEscapeAction("[5;193~", .page_up);
    try expectEscapeAction("[5;129:1~", .page_up);
    try expectEscapeAction("[5;129:3~", .ignore);
    try expectEscapeAction("[57421;129u", .page_up);
    try expectEscapeAction("[6;65~", .page_down);
    try expectEscapeAction("[6;129~", .page_down);
    try expectEscapeAction("[6;193~", .page_down);
    try expectEscapeAction("[6;129:1~", .page_down);
    try expectEscapeAction("[6;129:3~", .ignore);
    try expectEscapeAction("[57422;129u", .page_down);
    // Real modifiers still produce composer selection/movement shortcuts.
    try expectEscapeAction("[5;2~", moveEscape(.page_up, true));
    try expectEscapeAction("[5;130~", moveEscape(.page_up, true));
    try expectEscapeAction("[6;2~", moveEscape(.page_down, true));

    // Home / End across CSI, SS3, tilde, Kitty lock-bit, keypad, and event-type encodings.
    const home_seqs = [_][]const u8{
        "[H",        "OH",        "[1~",        "[7~",
        "[1;1H",     "[1;65H",    "[1;129H",    "[1;193H",
        "[1;1~",     "[1;65~",    "[1;129~",    "[1;193~",
        "[7;1~",     "[7;65~",    "[7;129~",    "[7;193~",
        "[1;129:1H", "[1;129:1~", "[57423;65u", "[57423;129u",
    };
    for (home_seqs) |seq| try expectEscapeAction(seq, .home);
    try expectEscapeAction("[1;129:3H", .ignore);
    try expectEscapeAction("[1;129:3~", .ignore);
    try expectEscapeAction("[1;5~", moveEscape(.draft_start, false));

    const end_seqs = [_][]const u8{
        "[F",        "OF",        "[4~",        "[8~",
        "[1;1F",     "[1;65F",    "[1;129F",    "[1;193F",
        "[4;1~",     "[4;65~",    "[4;129~",    "[4;193~",
        "[8;1~",     "[8;65~",    "[8;129~",    "[8;193~",
        "[1;129:1F", "[4;129:1~", "[57424;65u", "[57424;129u",
    };
    for (end_seqs) |seq| try expectEscapeAction(seq, .end);
    try expectEscapeAction("[1;129:3F", .ignore);
    try expectEscapeAction("[4;129:3~", .ignore);
    try expectEscapeAction("[4;5~", moveEscape(.draft_end, false));

    // Up / Down with lock bits and event types.
    try expectEscapeAction("[1;65A", .cursor_up);
    try expectEscapeAction("[1;129A", .cursor_up);
    try expectEscapeAction("[1;193A", .cursor_up);
    try expectEscapeAction("[1;129:1A", .cursor_up);
    try expectEscapeAction("[1;129:3A", .ignore);
    try expectEscapeAction("[1;65B", .cursor_down);
    try expectEscapeAction("[1;129B", .cursor_down);
    try expectEscapeAction("[1;193B", .cursor_down);
    try expectEscapeAction("[1;129:1B", .cursor_down);
    try expectEscapeAction("[1;129:3B", .ignore);

    // Ctrl+O with lock bits.
    try expectEscapeAction("[111;69u", .toggle_full_transcript);
    try expectEscapeAction("[111;133u", .toggle_full_transcript);
    try expectEscapeAction("[111;197u", .toggle_full_transcript);
    try expectEscapeAction("[27;69;111~", .toggle_full_transcript);
    try expectEscapeAction("[27;133;111~", .toggle_full_transcript);
}

test "input escape parser resolves keypad keys reported with an event type" {
    // Ghostty can append the Kitty event type as a colon-qualified modifier.
    try expectEscapeAction("[57412;1:1u", .{ .remapped_byte = '-' });
    try expectEscapeAction("[57412;1:2u", .{ .remapped_byte = '-' });
    try expectEscapeAction("[57412;1:3u", .ignore);
    // A multi-digit event type stays non-actionable instead of collapsing to
    // its last digit.
    try expectEscapeAction("[57412;1:12u", .ignore);
    // A colon-qualified report with no event type is not a press.
    try expectEscapeAction("[57412;1:0u", .ignore);
    try expectEscapeAction("[57414;1:0u", .ignore);
    try expectEscapeAction("[57410;1:1u", .{ .remapped_byte = '/' });
    try expectEscapeAction("[57414;1:1u", .{ .remapped_byte = '\r' });
    try expectEscapeAction("[57419;1:1u", .cursor_up);
}

test "input escape parser decodes application-keypad SS3 keys" {
    // A terminal left in keypad application mode reports `ESC O <byte>`.
    try expectEscapeAction("Op", .{ .remapped_byte = '0' });
    try expectEscapeAction("Oq", .{ .remapped_byte = '1' });
    try expectEscapeAction("Ox", .{ .remapped_byte = '8' });
    try expectEscapeAction("Oy", .{ .remapped_byte = '9' });
    try expectEscapeAction("Ol", .{ .remapped_byte = ',' });
    try expectEscapeAction("On", .{ .remapped_byte = '.' });
    try expectEscapeAction("Oj", .{ .remapped_byte = '*' });
    try expectEscapeAction("Ok", .{ .remapped_byte = '+' });
    try expectEscapeAction("Om", .{ .remapped_byte = '-' });
    try expectEscapeAction("Oo", .{ .remapped_byte = '/' });
    try expectEscapeAction("OM", .{ .remapped_byte = '\r' });
    try expectEscapeAction("OX", .{ .remapped_byte = '=' });
    // Arrows, Home, and End keep their existing SS3 mapping.
    try expectEscapeAction("OA", .cursor_up);
    try expectEscapeAction("OB", .cursor_down);
    try expectEscapeAction("OC", .cursor_right);
    try expectEscapeAction("OD", .cursor_left);
    try expectEscapeAction("OH", .home);
    try expectEscapeAction("OF", .end);
    // F1-F4 and the keypad bytes with no main-row equivalent stay unmapped.
    try expectEscapeAction("OP", .ignore);
    try expectEscapeAction("OQ", .ignore);
    try expectEscapeAction("OR", .ignore);
    try expectEscapeAction("OS", .ignore);
    try expectEscapeAction("OE", .ignore);
    try expectEscapeAction("OI", .ignore);
}

test "input escape parser preserves double escape meta behavior" {
    try expectEscapeAction("\x1b[A", moveEscape(.paragraph_up, false));
    try expectEscapeAction("\x1b[B", moveEscape(.paragraph_down, false));
    try expectEscapeAction("\x1bOA", moveEscape(.paragraph_up, false));
    try expectEscapeAction("\x1bOB", moveEscape(.paragraph_down, false));
    try expectEscapeAction("\x1b[D", moveEscape(.word_left, false));
    try expectEscapeAction("\x1b[C", moveEscape(.word_right, false));
    try expectEscapeAction("\x1bb", .word_left);
    try expectEscapeAction("\x1bd", .{ .composer_shortcut = .delete_word_right });

    var stage: u8 = 1;
    var param: u16 = 0;
    var param2: u16 = 0;
    try std.testing.expectEqual(@as(?InputEscapeAction, null), consumeInputEscapeByte(&stage, &param, &param2, 0x1b));
    stage = 0; // timeout/reset between escape sequences clears Meta intent
    stage = 1;
    try std.testing.expectEqual(@as(?InputEscapeAction, null), consumeInputEscapeByte(&stage, &param, &param2, '['));
    try std.testing.expectEqual(@as(?InputEscapeAction, .cursor_up), consumeInputEscapeByte(&stage, &param, &param2, 'A'));
}

test "input escape parser handles alt+d as delete_word_right" {
    try expectEscapeAction("d", .{ .composer_shortcut = .delete_word_right });
    try expectEscapeAction("[100;3u", .delete_word_right);
    try expectEscapeAction("[27;3;100~", .delete_word_right);
}

test "input escape parser keeps Alt+m and Ctrl+digit events unchanged; their chords are named by the decoder" {
    try expectEscapeAction("m", .ignore);
    try expectEscapeAction("[109;3u", .ignore);
    try expectEscapeAction("[27;3;109~", .ignore);
    inline for (1..10) |slot| {
        const digit = '0' + slot;
        try expectEscapeAction(std.fmt.comptimePrint("[{d};5u", .{digit}), .ignore);
        try expectEscapeAction(std.fmt.comptimePrint("[27;5;{d}~", .{digit}), .ignore);
    }
    try expectEscapeAction("[57400;5u", .ignore);
}

test "input escape parser keeps near-miss and ambiguous Alt+m and Ctrl+digit unassigned" {
    try expectEscapeAction("\x1bm", .ignore);
    try expectEscapeAction("[109;4u", .ignore);
    try expectEscapeAction("[109;7u", .{ .remapped_byte = 13 });
    try expectEscapeAction("[48;5u", .ignore);
    try expectEscapeAction("[49;6u", .ignore);
    try expectEscapeAction("[109;3:3u", .ignore);
    try expectEscapeAction("[49;5:3u", .ignore);
    try expectEscapeAction("\x1b[49;5u", .ignore);
    try expectEscapeAction("\x1b[27;5;49~", .ignore);
    try expectEscapeAction("\x1b[109;3u", .ignore);
}

test "input escape parser handles kitty alt+b and alt+f as word navigation" {
    try expectEscapeAction("[98;3u", .word_left);
    try expectEscapeAction("[102;3u", .word_right);
}

test "input escape parser preserves shift on enhanced control and alt movement aliases" {
    try expectEscapeAction("[97;6u", moveEscape(.line_start, true));
    try expectEscapeAction("[27;6;97~", moveEscape(.line_start, true));
    try expectEscapeAction("[98;6u", moveEscape(.character_left, true));
    try expectEscapeAction("[27;6;98~", moveEscape(.character_left, true));
    try expectEscapeAction("[101;6u", moveEscape(.line_end, true));
    try expectEscapeAction("[27;6;101~", moveEscape(.line_end, true));
    try expectEscapeAction("[102;6u", moveEscape(.character_right, true));
    try expectEscapeAction("[27;6;102~", moveEscape(.character_right, true));
    try expectEscapeAction("[98;4u", moveEscape(.word_left, true));
    try expectEscapeAction("[27;4;98~", moveEscape(.word_left, true));
    try expectEscapeAction("[102;4u", moveEscape(.word_right, true));
    try expectEscapeAction("[27;4;102~", moveEscape(.word_right, true));
}

test "vertical movement scans hard newline rows and preserves preferred column" {
    const alloc = std.testing.allocator;
    var runtime = InputRuntime{};
    defer runtime.deinit(alloc);
    try runtime.edit_state.input.appendSlice(alloc, "abcdef\nxy\nabcdef");
    runtime.edit_state.cursor = runtime.edit_state.input.items.len;

    try expectScanMatchesLayout(runtime, .up, 80, &.{});
    try std.testing.expect(moveVerticalForTest(&runtime, .up, 80, &.{}));
    try std.testing.expectEqual(@as(usize, "abcdef\nxy".len), runtime.edit_state.cursor);
    try std.testing.expectEqual(@as(?usize, 6), runtime.vertical_navigation.preferredColumn());

    try std.testing.expect(moveVerticalForTest(&runtime, .up, 80, &.{}));
    try std.testing.expectEqual(@as(usize, "abcdef".len), runtime.edit_state.cursor);
    try std.testing.expectEqual(@as(?usize, 6), runtime.vertical_navigation.preferredColumn());
}

test "vertical movement scans soft wraps and boundary-owned rows" {
    const alloc = std.testing.allocator;
    var runtime = InputRuntime{};
    defer runtime.deinit(alloc);
    try runtime.edit_state.input.appendSlice(alloc, "abcdefgh");
    runtime.edit_state.cursor = 4;

    const scan = scanInputCursorVertical(&runtime, .up, 6, &.{});
    try std.testing.expect(scan.target != null);
    try std.testing.expectEqual(@as(usize, 2), scan.total_rows);
    try std.testing.expectEqual(@as(usize, 1), scan.cursor_row);
    try std.testing.expectEqual(visual_layout.scanAdjacentRow(.{ .input = runtime.edit_state.input.items, .cursor = runtime.edit_state.cursor, .terminal_cols = 6 }, .up, null).target.?.raw_offset, scan.target.?.raw_offset);
}

test "vertical movement targets visual units exactly" {
    const alloc = std.testing.allocator;
    const images = [_]types.ImageAttachment{
        .{ .id = 5, .path = @constCast("/tmp/five.png"), .media_type = @constCast("image/png") },
    };
    const cases = [_]struct {
        input: []const u8,
        cursor: usize,
        cols: u16,
        images: []const types.ImageAttachment = &.{},
    }{
        .{ .input = "界\nab", .cursor = "界\nab".len, .cols = 80 },
        .{ .input = "a\xcc\x81\nb", .cursor = "a\xcc\x81\nb".len, .cols = 80 },
        .{ .input = "\xffx\ny", .cursor = "\xffx\ny".len, .cols = 80 },
        .{ .input = "\tX\nz", .cursor = "\tX\nz".len, .cols = 10 },
        .{ .input = "[Image #5]\nz", .cursor = 3, .cols = 80, .images = &images },
        .{ .input = "[Image #6]\nz", .cursor = "[Image #6]\nz".len, .cols = 80 },
        .{ .input = "[Image #999999999999999999999999999999999999]\nz", .cursor = "[Image #999999999999999999999999999999999999]\nz".len, .cols = 80 },
        .{ .input = "😀\nz", .cursor = 1, .cols = 80 },
    };

    for (cases) |case| {
        var runtime = InputRuntime{};
        defer runtime.deinit(alloc);
        try runtime.edit_state.input.appendSlice(alloc, case.input);
        runtime.edit_state.cursor = case.cursor;
        try expectScanMatchesLayout(runtime, .down, case.cols, case.images);
    }
}

test "vertical movement never targets inside a registered paste" {
    const alloc = std.testing.allocator;
    var runtime = InputRuntime{};
    defer runtime.deinit(alloc);

    const placeholder = "[Pasted text #7, 1 line]";
    const input = "x\n" ++ placeholder;
    try runtime.edit_state.input.appendSlice(alloc, input);
    try runtime.entities.pasted_blocks.append(alloc, .{
        .id = 7,
        .text = try alloc.dupe(u8, text_utils.repeat("P", 1001)),
        .line_count = 1,
        .span = .{
            .raw_start = "x\n".len,
            .raw_end = input.len,
        },
    });
    runtime.edit_state.cursor = input.len;

    try std.testing.expect(moveVerticalForTest(&runtime, .up, 80, &.{}));
    _ = moveHorizontalForTest(&runtime, .character_left);
    _ = moveHorizontalForTest(&runtime, .character_right);
    const down = scanInputCursorVertical(&runtime, .down, 80, &.{});
    try std.testing.expect(down.target != null);
    try std.testing.expectEqual(@as(usize, "x\n".len), down.target.?.raw_offset);
    try std.testing.expect(!runtime.entities.pasted_blocks.items[0].span.contains(
        down.target.?.raw_offset,
    ));

    const cursor_before_defensive_rejection = runtime.edit_state.cursor;
    try std.testing.expect(!applyVerticalTargetForTest(&runtime, .{
        .target = .{
            .raw_offset = runtime.entities.pasted_blocks.items[0].span.raw_start + 1,
            .row_index = 1,
            .content_column = 1,
        },
        .preferred_column = 1,
        .total_rows = 2,
        .cursor_row = 0,
    }));
    try std.testing.expectEqual(
        cursor_before_defensive_rejection,
        runtime.edit_state.cursor,
    );
}

test "vertical scan reports null target facts at visual edges" {
    const alloc = std.testing.allocator;
    var runtime = InputRuntime{};
    defer runtime.deinit(alloc);
    try runtime.edit_state.input.appendSlice(alloc, "abc");
    runtime.edit_state.cursor = 0;

    const scan = scanInputCursorVertical(&runtime, .up, 80, &.{});
    try std.testing.expect(scan.target == null);
    try std.testing.expectEqual(@as(usize, 1), scan.total_rows);
    try std.testing.expectEqual(@as(usize, 0), scan.cursor_row);
    try std.testing.expect(!applyVerticalTargetForTest(&runtime, scan));
    try std.testing.expect(runtime.vertical_navigation.preferredColumn() == null);
}

test "vertical intent resets before nonvertical no-op cursor movement" {
    const alloc = std.testing.allocator;
    var top = InputRuntime{};
    defer top.deinit(alloc);
    try top.edit_state.input.appendSlice(alloc, "abc\n");
    top.edit_state.cursor = top.edit_state.input.items.len;
    try std.testing.expect(moveVerticalForTest(&top, .up, 80, &.{}));
    try std.testing.expectEqual(@as(usize, 0), top.edit_state.cursor);
    try std.testing.expect(top.vertical_navigation.preferredColumn() != null);
    _ = moveHorizontalForTest(&top, .character_left);
    try std.testing.expect(top.vertical_navigation.preferredColumn() == null);
    _ = moveHorizontalForTest(&top, .draft_start);
    try std.testing.expect(top.vertical_navigation.preferredColumn() == null);
    const down = scanInputCursorVertical(&top, .down, 80, &.{});
    try std.testing.expectEqual(@as(usize, 0), down.preferred_column);

    var end = InputRuntime{};
    defer end.deinit(alloc);
    try end.edit_state.input.appendSlice(alloc, "abc\n");
    end.edit_state.cursor = 0;
    try std.testing.expect(moveVerticalForTest(&end, .down, 80, &.{}));
    try std.testing.expectEqual(end.edit_state.input.items.len, end.edit_state.cursor);
    try std.testing.expect(end.vertical_navigation.preferredColumn() != null);
    _ = moveHorizontalForTest(&end, .character_right);
    try std.testing.expect(end.vertical_navigation.preferredColumn() == null);
    _ = moveHorizontalForTest(&end, .draft_end);
    try std.testing.expect(end.vertical_navigation.preferredColumn() == null);
    const up = scanInputCursorVertical(&end, .up, 80, &.{});
    try std.testing.expectEqual(@as(usize, 0), up.preferred_column);
}

test "line boundary cursor movement stays on the current logical line" {
    const alloc = std.testing.allocator;
    var runtime = InputRuntime{};
    defer runtime.deinit(alloc);
    try runtime.edit_state.input.appendSlice(alloc, "FIRST\nSECOND\n\nTHIRD");

    runtime.edit_state.cursor = "FIRST\nSEC".len;
    runtime.vertical_navigation.preferred_column = 3;
    _ = moveHorizontalForTest(&runtime, .line_start);
    try std.testing.expectEqual(@as(usize, "FIRST\n".len), runtime.edit_state.cursor);
    try std.testing.expect(runtime.vertical_navigation.preferredColumn() == null);

    runtime.edit_state.cursor = "FIRST\nSEC".len;
    _ = moveHorizontalForTest(&runtime, .line_end);
    try std.testing.expectEqual(@as(usize, "FIRST\nSECOND".len), runtime.edit_state.cursor);

    runtime.edit_state.cursor = "FIRST\nSECOND\n".len;
    _ = moveHorizontalForTest(&runtime, .line_start);
    try std.testing.expectEqual(@as(usize, "FIRST\nSECOND\n".len), runtime.edit_state.cursor);
    _ = moveHorizontalForTest(&runtime, .line_end);
    try std.testing.expectEqual(@as(usize, "FIRST\nSECOND\n".len), runtime.edit_state.cursor);
}

fn expectEscapeAction(bytes: []const u8, expected: InputEscapeAction) !void {
    var stage: u8 = 1;
    var param: u16 = 0;
    var param2: u16 = 0;
    var action: ?InputEscapeAction = null;
    for (bytes) |byte| {
        action = consumeInputEscapeByte(&stage, &param, &param2, byte);
    }
    try std.testing.expectEqual(@as(?InputEscapeAction, expected), action);
    try std.testing.expectEqual(@as(u8, 0), stage);
}

fn moveEscape(kind: input_action.MoveKind, extend_selection: bool) InputEscapeAction {
    return .{ .composer_shortcut = .{ .move = .{
        .kind = kind,
        .extend_selection = extend_selection,
    } } };
}

fn expectScanMatchesLayout(runtime: InputRuntime, direction: visual_layout.Direction, cols: u16, images: []const types.ImageAttachment) !void {
    const actual = scanInputCursorVertical(&runtime, direction, cols, images);
    const expected = visual_layout.scanAdjacentRow(.{
        .input = runtime.edit_state.input.items,
        .cursor = runtime.edit_state.cursor,
        .terminal_cols = cols,
        .images = images,
        .pasted_blocks = runtime.entities.pasted_blocks.items,
        .image_tokens = runtime.entities.image_tokens.items,
        .skill_tokens = runtime.entities.skill_tokens.items,
    }, direction, null);
    try std.testing.expectEqual(expected.total_rows, actual.total_rows);
    try std.testing.expectEqual(expected.cursor_row, actual.cursor_row);
    try std.testing.expectEqual(expected.preferred_column, actual.preferred_column);
    if (expected.target) |target| {
        try std.testing.expect(actual.target != null);
        try std.testing.expectEqual(target.raw_offset, actual.target.?.raw_offset);
        try std.testing.expectEqual(target.row_index, actual.target.?.row_index);
        try std.testing.expectEqual(target.content_column, actual.target.?.content_column);
    } else {
        try std.testing.expect(actual.target == null);
    }
}

test "input escape parser handles plain csi cursor arrows" {
    var stage: u8 = 1;
    var param: u16 = 0;
    var param2: u16 = 0;
    try std.testing.expectEqual(@as(?InputEscapeAction, null), consumeInputEscapeByte(&stage, &param, &param2, '['));
    try std.testing.expectEqual(@as(u8, 2), stage);
    try std.testing.expectEqual(@as(?InputEscapeAction, .cursor_up), consumeInputEscapeByte(&stage, &param, &param2, 'A'));

    stage = 1;
    param = 0;
    try std.testing.expectEqual(@as(?InputEscapeAction, null), consumeInputEscapeByte(&stage, &param, &param2, '['));
    try std.testing.expectEqual(@as(?InputEscapeAction, .cursor_down), consumeInputEscapeByte(&stage, &param, &param2, 'B'));
}

test "input escape parser handles plain ss3 cursor arrows" {
    var stage: u8 = 1;
    var param: u16 = 0;
    var param2: u16 = 0;
    try std.testing.expectEqual(@as(?InputEscapeAction, null), consumeInputEscapeByte(&stage, &param, &param2, 'O'));
    try std.testing.expectEqual(@as(u8, 4), stage);
    try std.testing.expectEqual(@as(?InputEscapeAction, .cursor_up), consumeInputEscapeByte(&stage, &param, &param2, 'A'));

    stage = 1;
    param = 0;
    try std.testing.expectEqual(@as(?InputEscapeAction, null), consumeInputEscapeByte(&stage, &param, &param2, 'O'));
    try std.testing.expectEqual(@as(?InputEscapeAction, .cursor_down), consumeInputEscapeByte(&stage, &param, &param2, 'B'));
}

test "input escape parser handles cursor movement and delete" {
    var stage: u8 = 1;
    var param: u16 = 0;
    var param2: u16 = 0;
    try std.testing.expectEqual(@as(?InputEscapeAction, null), consumeInputEscapeByte(&stage, &param, &param2, '['));
    try std.testing.expectEqual(@as(?InputEscapeAction, .cursor_left), consumeInputEscapeByte(&stage, &param, &param2, 'D'));

    stage = 1;
    param = 0;
    try std.testing.expectEqual(@as(?InputEscapeAction, null), consumeInputEscapeByte(&stage, &param, &param2, '['));
    try std.testing.expectEqual(@as(?InputEscapeAction, .cursor_right), consumeInputEscapeByte(&stage, &param, &param2, 'C'));

    stage = 1;
    param = 0;
    try std.testing.expectEqual(@as(?InputEscapeAction, null), consumeInputEscapeByte(&stage, &param, &param2, '['));
    try std.testing.expectEqual(@as(?InputEscapeAction, .home), consumeInputEscapeByte(&stage, &param, &param2, 'H'));

    stage = 1;
    param = 0;
    try std.testing.expectEqual(@as(?InputEscapeAction, null), consumeInputEscapeByte(&stage, &param, &param2, '['));
    try std.testing.expectEqual(@as(?InputEscapeAction, null), consumeInputEscapeByte(&stage, &param, &param2, '3'));
    try std.testing.expectEqual(@as(?InputEscapeAction, .delete_next), consumeInputEscapeByte(&stage, &param, &param2, '~'));
}

test "input escape parser handles page navigation" {
    var stage: u8 = 1;
    var param: u16 = 0;
    var param2: u16 = 0;
    try std.testing.expectEqual(@as(?InputEscapeAction, null), consumeInputEscapeByte(&stage, &param, &param2, '['));
    try std.testing.expectEqual(@as(?InputEscapeAction, null), consumeInputEscapeByte(&stage, &param, &param2, '5'));
    try std.testing.expectEqual(@as(?InputEscapeAction, .page_up), consumeInputEscapeByte(&stage, &param, &param2, '~'));

    stage = 1;
    param = 0;
    param2 = 0;
    try std.testing.expectEqual(@as(?InputEscapeAction, null), consumeInputEscapeByte(&stage, &param, &param2, '['));
    try std.testing.expectEqual(@as(?InputEscapeAction, null), consumeInputEscapeByte(&stage, &param, &param2, '6'));
    try std.testing.expectEqual(@as(?InputEscapeAction, .page_down), consumeInputEscapeByte(&stage, &param, &param2, '~'));
}

test "input escape parser handles SGR mouse wheel events" {
    var stage: u8 = 1;
    var param: u16 = 0;
    var param2: u16 = 0;
    var mouse = MouseInput{};
    const up = "\x1b[<64;12;7M";
    for (up[1..up.len], 0..) |byte, index| {
        const action = consumeInputEscapeByteWithMouse(
            &stage,
            &param,
            &param2,
            &mouse,
            byte,
        );
        if (index + 1 == up.len - 1) {
            try std.testing.expectEqual(
                @as(?InputEscapeAction, .{ .mouse_wheel = .up }),
                action,
            );
        } else {
            try std.testing.expectEqual(@as(?InputEscapeAction, null), action);
        }
    }
    try std.testing.expectEqual(@as(u8, 0), stage);

    stage = 1;
    const down = "\x1b[<65;12;7M";
    for (down[1..down.len], 0..) |byte, index| {
        const action = consumeInputEscapeByteWithMouse(
            &stage,
            &param,
            &param2,
            &mouse,
            byte,
        );
        if (index + 1 == down.len - 1) {
            try std.testing.expectEqual(
                @as(?InputEscapeAction, .{ .mouse_wheel = .down }),
                action,
            );
        } else {
            try std.testing.expectEqual(@as(?InputEscapeAction, null), action);
        }
    }
    try std.testing.expectEqual(@as(u8, 0), stage);
}

test "input escape parser preserves SGR left pointer actions" {
    const Case = struct {
        sequence: []const u8,
        expected: InputEscapeAction,
    };
    const cases = [_]Case{
        .{
            .sequence = "\x1b[<0;12;7M",
            .expected = .{ .mouse_pointer = .{
                .kind = .press,
                .column = 12,
                .row = 7,
            } },
        },
        .{
            .sequence = "\x1b[<32;15;8M",
            .expected = .{ .mouse_pointer = .{
                .kind = .drag,
                .column = 15,
                .row = 8,
            } },
        },
        .{
            .sequence = "\x1b[<0;15;8m",
            .expected = .{ .mouse_pointer = .{
                .kind = .release,
                .column = 15,
                .row = 8,
            } },
        },
    };

    for (cases) |case| {
        var stage: u8 = 1;
        var param: u16 = 0;
        var param2: u16 = 0;
        var mouse = MouseInput{};
        var action: ?InputEscapeAction = null;
        for (case.sequence[1..]) |byte| {
            action = consumeInputEscapeByteWithMouse(
                &stage,
                &param,
                &param2,
                &mouse,
                byte,
            );
        }
        try std.testing.expectEqual(@as(?InputEscapeAction, case.expected), action);
        try std.testing.expectEqual(@as(u8, 0), stage);
    }
}

test "input escape parser handles legacy X10 mouse reports" {
    const cases = [_]struct {
        bytes: []const u8,
        expected: InputEscapeAction,
    }{
        .{ .bytes = "[M\x60\x2a\x25", .expected = .{ .mouse_wheel = .up } },
        .{ .bytes = "[M\x61\x2a\x25", .expected = .{ .mouse_wheel = .down } },
        .{ .bytes = "[M\x20\x2a\x25", .expected = .ignore },
        .{ .bytes = "[M\x1b\x2a\x25", .expected = .ignore },
    };

    for (cases) |case| {
        var stage: u8 = 1;
        var param: u16 = 0;
        var param2: u16 = 0;
        var mouse = MouseInput{};
        for (case.bytes, 0..) |byte, index| {
            const action = consumeInputEscapeByteWithMouse(
                &stage,
                &param,
                &param2,
                &mouse,
                byte,
            );
            if (index + 1 == case.bytes.len) {
                try std.testing.expectEqual(@as(?InputEscapeAction, case.expected), action);
            } else {
                try std.testing.expectEqual(@as(?InputEscapeAction, null), action);
            }
        }
        try std.testing.expectEqual(@as(u8, 0), stage);
    }
}

test "input escape parser bounds expired SGR and X10 mouse report tails" {
    var stage: u8 = 1;
    var param: u16 = 0;
    var param2: u16 = 0;
    var mouse = MouseInput{};

    for ("[<64;79") |byte| {
        try std.testing.expectEqual(
            @as(?InputEscapeAction, null),
            consumeInputEscapeByteWithMouse(&stage, &param, &param2, &mouse, byte),
        );
    }
    try std.testing.expect(beginMouseReportDiscard(&stage, &param, &param2, &mouse));
    try std.testing.expect(isMouseReportDiscardStage(stage));
    for (";12", 0..) |byte, index| {
        _ = index;
        try std.testing.expectEqual(
            MouseReportDiscardResult.pending,
            consumeMouseReportDiscardByte(&stage, &param, &param2, &mouse, byte),
        );
    }
    try std.testing.expectEqual(
        MouseReportDiscardResult.report_end,
        consumeMouseReportDiscardByte(&stage, &param, &param2, &mouse, 'M'),
    );
    try std.testing.expectEqual(@as(u8, 0), stage);

    stage = 1;
    param = 0;
    param2 = 0;
    mouse.reset();
    for ("[<") |byte| {
        try std.testing.expectEqual(
            @as(?InputEscapeAction, null),
            consumeInputEscapeByteWithMouse(&stage, &param, &param2, &mouse, byte),
        );
    }
    try std.testing.expect(beginMouseReportDiscard(&stage, &param, &param2, &mouse));
    const max_sgr_mouse_report_tail_bytes: usize = 18;
    for (0..max_sgr_mouse_report_tail_bytes) |index| {
        const expected: MouseReportDiscardResult = if (index + 1 == max_sgr_mouse_report_tail_bytes)
            .bound
        else
            .pending;
        try std.testing.expectEqual(
            expected,
            consumeMouseReportDiscardByte(&stage, &param, &param2, &mouse, 'x'),
        );
    }
    try std.testing.expectEqual(@as(u8, 0), stage);

    stage = 1;
    param = 0;
    param2 = 0;
    mouse.reset();
    for ("[M") |byte| {
        try std.testing.expectEqual(
            @as(?InputEscapeAction, null),
            consumeInputEscapeByteWithMouse(&stage, &param, &param2, &mouse, byte),
        );
    }
    try std.testing.expect(beginMouseReportDiscard(&stage, &param, &param2, &mouse));
    for ("\x60\x2a", 0..) |byte, index| {
        _ = index;
        try std.testing.expectEqual(
            MouseReportDiscardResult.pending,
            consumeMouseReportDiscardByte(&stage, &param, &param2, &mouse, byte),
        );
    }
    try std.testing.expectEqual(
        MouseReportDiscardResult.bound,
        consumeMouseReportDiscardByte(&stage, &param, &param2, &mouse, '\x25'),
    );
    try std.testing.expectEqual(@as(u8, 0), stage);
}

test "input escape parser keeps private CSI digits in the escape sequence" {
    var stage: u8 = 1;
    var param: u16 = 0;
    var param2: u16 = 0;
    for ("[?12") |byte| {
        try std.testing.expectEqual(@as(?InputEscapeAction, null), consumeInputEscapeByte(&stage, &param, &param2, byte));
    }
    try std.testing.expect(isControlSequenceDiscardStage(stage));
    try std.testing.expectEqual(@as(?InputEscapeAction, .ignore), consumeInputEscapeByte(&stage, &param, &param2, 'h'));
    try std.testing.expectEqual(@as(u8, 0), stage);
}

test "input escape parser ignores complete unknown CSI and SS3 sequences" {
    try expectEscapeAction("[I", .ignore);
    try expectEscapeAction("[1;2R", .ignore);
    try expectEscapeAction("[>0q", .ignore);
    try expectEscapeAction("O1;2P", .ignore);
}

test "input escape parser keeps an unknown control sequence pending until its final byte" {
    var stage: u8 = 1;
    var param: u16 = 0;
    var param2: u16 = 0;
    for ("[>0") |byte| {
        try std.testing.expectEqual(
            @as(?InputEscapeAction, null),
            consumeInputEscapeByte(&stage, &param, &param2, byte),
        );
    }
    try std.testing.expect(isControlSequenceDiscardStage(stage));
    try std.testing.expectEqual(
        @as(?InputEscapeAction, .ignore),
        consumeInputEscapeByte(&stage, &param, &param2, 'q'),
    );
    try std.testing.expectEqual(@as(u8, 0), stage);
}

test "input escape parser restarts from an expired mouse report on Escape" {
    var stage: u8 = 1;
    var param: u16 = 0;
    var param2: u16 = 0;
    var mouse = MouseInput{};

    for ("[<64") |byte| {
        try std.testing.expectEqual(
            @as(?InputEscapeAction, null),
            consumeInputEscapeByteWithMouse(&stage, &param, &param2, &mouse, byte),
        );
    }
    try std.testing.expect(beginMouseReportDiscard(&stage, &param, &param2, &mouse));
    try std.testing.expectEqual(
        MouseReportDiscardResult.restart,
        consumeMouseReportDiscardByte(&stage, &param, &param2, &mouse, 0x1b),
    );
    try std.testing.expectEqual(@as(u8, 1), stage);
    try std.testing.expectEqual(@as(u16, 0), param);
    try std.testing.expectEqual(@as(u16, 0), param2);
}

test "input escape parser handles alt+enter as insert_newline" {
    var stage: u8 = 1;
    var param: u16 = 0;
    var param2: u16 = 0;
    try std.testing.expectEqual(@as(?InputEscapeAction, .insert_newline), consumeInputEscapeByte(&stage, &param, &param2, '\r'));
    try std.testing.expectEqual(@as(u8, 0), stage);
}

test "input escape parser handles enhanced alt+enter as insert_newline" {
    try expectEscapeAction("[13;3u", .insert_newline);
    try expectEscapeAction("[27;3;13~", .insert_newline);
}

test "input escape parser handles shift+enter csi u sequence" {
    var stage: u8 = 1;
    var param: u16 = 0;
    var param2: u16 = 0;
    try std.testing.expectEqual(@as(?InputEscapeAction, null), consumeInputEscapeByte(&stage, &param, &param2, '['));
    try std.testing.expectEqual(@as(?InputEscapeAction, null), consumeInputEscapeByte(&stage, &param, &param2, '1'));
    try std.testing.expectEqual(@as(?InputEscapeAction, null), consumeInputEscapeByte(&stage, &param, &param2, '3'));
    try std.testing.expectEqual(@as(?InputEscapeAction, null), consumeInputEscapeByte(&stage, &param, &param2, ';'));
    try std.testing.expectEqual(@as(?InputEscapeAction, null), consumeInputEscapeByte(&stage, &param, &param2, '2'));
    try std.testing.expectEqual(@as(?InputEscapeAction, .insert_newline), consumeInputEscapeByte(&stage, &param, &param2, 'u'));
    try std.testing.expectEqual(@as(u8, 0), stage);
}

test "input escape parser preserves encoded shift+space as text" {
    try expectEscapeAction("[32;2u", .{ .remapped_byte = ' ' });
    try expectEscapeAction("[27;2;32~", .{ .remapped_byte = ' ' });
}

test "input escape parser handles shift+tab sequences" {
    const Parser = struct {
        fn expectSequence(sequence: []const u8) !void {
            var stage: u8 = 1;
            var param: u16 = 0;
            var param2: u16 = 0;
            for (sequence[0 .. sequence.len - 1]) |byte| {
                try std.testing.expectEqual(
                    @as(?InputEscapeAction, null),
                    consumeInputEscapeByte(&stage, &param, &param2, byte),
                );
            }
            try std.testing.expectEqual(
                @as(?InputEscapeAction, .toggle_permission_mode),
                consumeInputEscapeByte(&stage, &param, &param2, sequence[sequence.len - 1]),
            );
            try std.testing.expectEqual(@as(u8, 0), stage);
        }
    };

    try Parser.expectSequence("[Z");
    try Parser.expectSequence("[1;2Z");
    try Parser.expectSequence("[9;2u");
    try Parser.expectSequence("[27;2;9~");
}

test "input escape parser handles modifyOtherKeys shift+enter sequence" {
    // ESC[27;2;13~ — modifyOtherKeys format for Shift+Enter
    var stage: u8 = 1;
    var param: u16 = 0;
    var param2: u16 = 0;
    try std.testing.expectEqual(@as(?InputEscapeAction, null), consumeInputEscapeByte(&stage, &param, &param2, '['));
    try std.testing.expectEqual(@as(?InputEscapeAction, null), consumeInputEscapeByte(&stage, &param, &param2, '2'));
    try std.testing.expectEqual(@as(?InputEscapeAction, null), consumeInputEscapeByte(&stage, &param, &param2, '7'));
    try std.testing.expectEqual(@as(?InputEscapeAction, null), consumeInputEscapeByte(&stage, &param, &param2, ';'));
    try std.testing.expectEqual(@as(?InputEscapeAction, null), consumeInputEscapeByte(&stage, &param, &param2, '2'));
    try std.testing.expectEqual(@as(?InputEscapeAction, null), consumeInputEscapeByte(&stage, &param, &param2, ';'));
    try std.testing.expectEqual(@as(?InputEscapeAction, null), consumeInputEscapeByte(&stage, &param, &param2, '1'));
    try std.testing.expectEqual(@as(?InputEscapeAction, null), consumeInputEscapeByte(&stage, &param, &param2, '3'));
    try std.testing.expectEqual(@as(?InputEscapeAction, .insert_newline), consumeInputEscapeByte(&stage, &param, &param2, '~'));
    try std.testing.expectEqual(@as(u8, 0), stage);
}

test "input escape parser handles delivered command editing shortcuts" {
    try expectEscapeAction("[97;9u", .{ .composer_shortcut = .select_all });
    try expectEscapeAction("[99;9u", .{ .composer_shortcut = .copy_selection });
    try expectEscapeAction("[120;9u", .{ .composer_shortcut = .cut_selection });
    try expectEscapeAction("[122;9u", .{ .composer_shortcut = .undo });
    try expectEscapeAction("[122;10u", .{ .composer_shortcut = .redo });
    try expectEscapeAction("[95;5u", .{ .remapped_byte = 31 });

    try expectEscapeAction("[27;9;97~", .{ .composer_shortcut = .select_all });
    try expectEscapeAction("[27;9;99~", .{ .composer_shortcut = .copy_selection });
    try expectEscapeAction("[27;9;120~", .{ .composer_shortcut = .cut_selection });
    try expectEscapeAction("[27;9;122~", .{ .composer_shortcut = .undo });
    try expectEscapeAction("[27;10;122~", .{ .composer_shortcut = .redo });
    try expectEscapeAction("[27;5;95~", .{ .remapped_byte = 31 });
}

test "input escape parser decodes bracketed paste start ESC[200~" {
    var stage: u8 = 1;
    var param: u16 = 0;
    var param2: u16 = 0;
    try std.testing.expectEqual(@as(?InputEscapeAction, null), consumeInputEscapeByte(&stage, &param, &param2, '['));
    try std.testing.expectEqual(@as(?InputEscapeAction, null), consumeInputEscapeByte(&stage, &param, &param2, '2'));
    try std.testing.expectEqual(@as(?InputEscapeAction, null), consumeInputEscapeByte(&stage, &param, &param2, '0'));
    try std.testing.expectEqual(@as(?InputEscapeAction, null), consumeInputEscapeByte(&stage, &param, &param2, '0'));
    try std.testing.expectEqual(@as(?InputEscapeAction, .paste_start), consumeInputEscapeByte(&stage, &param, &param2, '~'));
    try std.testing.expectEqual(@as(u8, 0), stage);
}

test "input escape parser decodes bracketed paste end ESC[201~" {
    var stage: u8 = 1;
    var param: u16 = 0;
    var param2: u16 = 0;
    try std.testing.expectEqual(@as(?InputEscapeAction, null), consumeInputEscapeByte(&stage, &param, &param2, '['));
    try std.testing.expectEqual(@as(?InputEscapeAction, null), consumeInputEscapeByte(&stage, &param, &param2, '2'));
    try std.testing.expectEqual(@as(?InputEscapeAction, null), consumeInputEscapeByte(&stage, &param, &param2, '0'));
    try std.testing.expectEqual(@as(?InputEscapeAction, null), consumeInputEscapeByte(&stage, &param, &param2, '1'));
    try std.testing.expectEqual(@as(?InputEscapeAction, .paste_end), consumeInputEscapeByte(&stage, &param, &param2, '~'));
    try std.testing.expectEqual(@as(u8, 0), stage);
}

const EscapeParseResult = struct {
    action: ?InputEscapeAction,
    stage: u8,
    param: u16,
    param2: u16,
};

fn parseEscapeForTest(bytes: []const u8) EscapeParseResult {
    var stage: u8 = 1;
    var param: u16 = 0;
    var param2: u16 = 0;
    var action: ?InputEscapeAction = null;
    for (bytes) |byte| {
        action = consumeInputEscapeByte(&stage, &param, &param2, byte);
    }
    return .{
        .action = action,
        .stage = stage,
        .param = param,
        .param2 = param2,
    };
}

test "input escape parser only accepts canonical paste markers" {
    const cases = [_]struct {
        bytes: []const u8,
        expected: InputEscapeAction,
    }{
        .{ .bytes = "[200~", .expected = .paste_start },
        .{ .bytes = "[201~", .expected = .paste_end },
        .{ .bytes = "[0200~", .expected = .ignore },
        .{ .bytes = "[00200~", .expected = .ignore },
        .{ .bytes = "[0201~", .expected = .ignore },
        .{ .bytes = "[200;1~", .expected = .ignore },
        .{ .bytes = "[201;1~", .expected = .ignore },
    };

    for (cases) |case| {
        const result = parseEscapeForTest(case.bytes);
        try std.testing.expectEqual(@as(?InputEscapeAction, case.expected), result.action);
        try std.testing.expectEqual(@as(u8, 0), result.stage);
        try std.testing.expectEqual(@as(u16, 0), result.param);
        try std.testing.expectEqual(@as(u16, 0), result.param2);
    }
}

test "input escape parser ignores long leading-zero paste marker without overflowing digit count" {
    var stage: u8 = 1;
    var param: u16 = 0;
    var param2: u16 = 0;

    try std.testing.expectEqual(@as(?InputEscapeAction, null), consumeInputEscapeByte(&stage, &param, &param2, '['));
    var i: usize = 0;
    while (i < @as(usize, std.math.maxInt(u16)) + 4) : (i += 1) {
        try std.testing.expectEqual(@as(?InputEscapeAction, null), consumeInputEscapeByte(&stage, &param, &param2, '0'));
    }
    try std.testing.expectEqual(@as(?InputEscapeAction, null), consumeInputEscapeByte(&stage, &param, &param2, '2'));
    try std.testing.expectEqual(@as(?InputEscapeAction, null), consumeInputEscapeByte(&stage, &param, &param2, '0'));
    try std.testing.expectEqual(@as(?InputEscapeAction, null), consumeInputEscapeByte(&stage, &param, &param2, '0'));
    try std.testing.expectEqual(@as(?InputEscapeAction, .ignore), consumeInputEscapeByte(&stage, &param, &param2, '~'));
    try std.testing.expectEqual(@as(u8, 0), stage);
    try std.testing.expectEqual(@as(u16, 0), param);
    try std.testing.expectEqual(@as(u16, 0), param2);
}

test "input escape parser ignores long parameterized false paste start without overflowing" {
    var stage: u8 = 1;
    var param: u16 = 0;
    var param2: u16 = 0;

    try std.testing.expectEqual(@as(?InputEscapeAction, null), consumeInputEscapeByte(&stage, &param, &param2, '['));
    for ("200;999999") |byte| {
        try std.testing.expectEqual(@as(?InputEscapeAction, null), consumeInputEscapeByte(&stage, &param, &param2, byte));
    }
    try std.testing.expectEqual(@as(?InputEscapeAction, .ignore), consumeInputEscapeByte(&stage, &param, &param2, '~'));
    try std.testing.expectEqual(@as(u8, 0), stage);
    try std.testing.expectEqual(@as(u16, 0), param);
    try std.testing.expectEqual(@as(u16, 0), param2);
}

test "input escape parser ignores long third csi parameter without overflowing" {
    var stage: u8 = 1;
    var param: u16 = 0;
    var param2: u16 = 0;

    try std.testing.expectEqual(@as(?InputEscapeAction, null), consumeInputEscapeByte(&stage, &param, &param2, '['));
    for ("27;2;999999") |byte| {
        try std.testing.expectEqual(@as(?InputEscapeAction, null), consumeInputEscapeByte(&stage, &param, &param2, byte));
    }
    try std.testing.expectEqual(@as(?InputEscapeAction, .ignore), consumeInputEscapeByte(&stage, &param, &param2, '~'));
    try std.testing.expectEqual(@as(u8, 0), stage);
    try std.testing.expectEqual(@as(u16, 0), param);
    try std.testing.expectEqual(@as(u16, 0), param2);
}

test "input escape parser rearms on fresh escape after incomplete sequence" {
    var stage: u8 = 1;
    var param: u16 = 0;
    var param2: u16 = 0;

    try std.testing.expectEqual(@as(?InputEscapeAction, null), consumeInputEscapeByte(&stage, &param, &param2, '['));
    try std.testing.expectEqual(@as(?InputEscapeAction, null), consumeInputEscapeByte(&stage, &param, &param2, '2'));
    try std.testing.expectEqual(@as(?InputEscapeAction, null), consumeInputEscapeByte(&stage, &param, &param2, '0'));
    try std.testing.expectEqual(@as(?InputEscapeAction, null), consumeInputEscapeByte(&stage, &param, &param2, 0x1b));
    try std.testing.expectEqual(@as(u8, 1), stage);
    try std.testing.expectEqual(@as(u16, 0), param);
    try std.testing.expectEqual(@as(u16, 0), param2);

    try std.testing.expectEqual(@as(?InputEscapeAction, null), consumeInputEscapeByte(&stage, &param, &param2, '['));
    try std.testing.expectEqual(@as(?InputEscapeAction, null), consumeInputEscapeByte(&stage, &param, &param2, '2'));
    try std.testing.expectEqual(@as(?InputEscapeAction, null), consumeInputEscapeByte(&stage, &param, &param2, '0'));
    try std.testing.expectEqual(@as(?InputEscapeAction, null), consumeInputEscapeByte(&stage, &param, &param2, '0'));
    try std.testing.expectEqual(@as(?InputEscapeAction, .paste_start), consumeInputEscapeByte(&stage, &param, &param2, '~'));
}

test "input escape parser handles ctrl+c csi u sequence" {
    // ESC[99;5u — Kitty protocol for Ctrl+C (keycode 99='c', modifier 5=ctrl+1)
    var stage: u8 = 1;
    var param: u16 = 0;
    var param2: u16 = 0;
    try std.testing.expectEqual(@as(?InputEscapeAction, null), consumeInputEscapeByte(&stage, &param, &param2, '['));
    try std.testing.expectEqual(@as(?InputEscapeAction, null), consumeInputEscapeByte(&stage, &param, &param2, '9'));
    try std.testing.expectEqual(@as(?InputEscapeAction, null), consumeInputEscapeByte(&stage, &param, &param2, '9'));
    try std.testing.expectEqual(@as(?InputEscapeAction, null), consumeInputEscapeByte(&stage, &param, &param2, ';'));
    try std.testing.expectEqual(@as(?InputEscapeAction, null), consumeInputEscapeByte(&stage, &param, &param2, '5'));
    const result = consumeInputEscapeByte(&stage, &param, &param2, 'u');
    try std.testing.expect(result != null);
    switch (result.?) {
        .remapped_byte => |b| try std.testing.expectEqual(@as(u8, 3), b),
        else => return error.TestExpectedEqual,
    }
    try std.testing.expectEqual(@as(u8, 0), stage);
}

test "input escape parser handles ctrl+v csi u sequence" {
    // ESC[118;5u — Kitty protocol for Ctrl+V (keycode 118='v', modifier 5=ctrl+1)
    var stage: u8 = 1;
    var param: u16 = 0;
    var param2: u16 = 0;
    try std.testing.expectEqual(@as(?InputEscapeAction, null), consumeInputEscapeByte(&stage, &param, &param2, '['));
    try std.testing.expectEqual(@as(?InputEscapeAction, null), consumeInputEscapeByte(&stage, &param, &param2, '1'));
    try std.testing.expectEqual(@as(?InputEscapeAction, null), consumeInputEscapeByte(&stage, &param, &param2, '1'));
    try std.testing.expectEqual(@as(?InputEscapeAction, null), consumeInputEscapeByte(&stage, &param, &param2, '8'));
    try std.testing.expectEqual(@as(?InputEscapeAction, null), consumeInputEscapeByte(&stage, &param, &param2, ';'));
    try std.testing.expectEqual(@as(?InputEscapeAction, null), consumeInputEscapeByte(&stage, &param, &param2, '5'));
    const result = consumeInputEscapeByte(&stage, &param, &param2, 'u');
    try std.testing.expect(result != null);
    switch (result.?) {
        .remapped_byte => |b| try std.testing.expectEqual(@as(u8, 22), b),
        else => return error.TestExpectedEqual,
    }
    try std.testing.expectEqual(@as(u8, 0), stage);
}

test "input escape parser admits raw ctrl+o control byte" {
    try std.testing.expectEqual(
        @as(?InputEscapeAction, .toggle_full_transcript),
        controlByteFeatureAction(15),
    );
    try std.testing.expectEqual(@as(?InputEscapeAction, null), controlByteFeatureAction(3));
}

test "input escape parser admits raw ctrl+p control byte" {
    try std.testing.expectEqual(
        @as(?InputEscapeAction, .open_model_catalog),
        controlByteFeatureAction(16),
    );
    try std.testing.expectEqual(@as(?InputEscapeAction, null), controlByteFeatureAction(14));
}

test "input escape parser admits ctrl+t, raw or reported as a key, as the effort cycle" {
    try std.testing.expectEqual(@as(?InputEscapeAction, .cycle_effort), controlByteFeatureAction(20));
    try std.testing.expectEqual(@as(?InputEscapeAction, null), controlByteFeatureAction(19));
    try std.testing.expectEqual(@as(?InputEscapeAction, null), controlByteFeatureAction(21));
    // The kitty keyboard protocol reports Ctrl+T as a key, which replays as
    // the raw byte above.
    try expectEscapeAction("[116;5u", .{ .remapped_byte = 20 });
}

test "input escape parser admits ctrl+x, raw or reported as a key, as the agent list" {
    try std.testing.expectEqual(@as(?InputEscapeAction, .open_agent_list), controlByteFeatureAction(24));
    try std.testing.expectEqual(@as(?InputEscapeAction, null), controlByteFeatureAction(25));
    // The kitty keyboard protocol reports Ctrl+X as a key, which replays as
    // the raw byte above.
    try expectEscapeAction("[120;5u", .{ .remapped_byte = 24 });
}

test "input escape parser handles ctrl+o csi u sequence" {
    var stage: u8 = 1;
    var param: u16 = 0;
    var param2: u16 = 0;
    try std.testing.expectEqual(@as(?InputEscapeAction, null), consumeInputEscapeByte(&stage, &param, &param2, '['));
    try std.testing.expectEqual(@as(?InputEscapeAction, null), consumeInputEscapeByte(&stage, &param, &param2, '1'));
    try std.testing.expectEqual(@as(?InputEscapeAction, null), consumeInputEscapeByte(&stage, &param, &param2, '1'));
    try std.testing.expectEqual(@as(?InputEscapeAction, null), consumeInputEscapeByte(&stage, &param, &param2, '1'));
    try std.testing.expectEqual(@as(?InputEscapeAction, null), consumeInputEscapeByte(&stage, &param, &param2, ';'));
    try std.testing.expectEqual(@as(?InputEscapeAction, null), consumeInputEscapeByte(&stage, &param, &param2, '5'));
    try std.testing.expectEqual(@as(?InputEscapeAction, .toggle_full_transcript), consumeInputEscapeByte(&stage, &param, &param2, 'u'));
    try std.testing.expectEqual(@as(u8, 0), stage);
}

test "input escape parser ignores meta o" {
    var stage: u8 = 1;
    var param: u16 = 0;
    var param2: u16 = 0;
    try std.testing.expectEqual(@as(?InputEscapeAction, .ignore), consumeInputEscapeByte(&stage, &param, &param2, 'o'));
    try std.testing.expectEqual(@as(u8, 0), stage);
}

test "input escape parser rejects ctrl meta o csi u sequence" {
    // ESC[111;7u is Ctrl+Meta+O. It must not reach the Ctrl-O action.
    var stage: u8 = 1;
    var param: u16 = 0;
    var param2: u16 = 0;
    for ("[111;7") |byte| {
        try std.testing.expectEqual(@as(?InputEscapeAction, null), consumeInputEscapeByte(&stage, &param, &param2, byte));
    }
    try std.testing.expectEqual(@as(?InputEscapeAction, .ignore), consumeInputEscapeByte(&stage, &param, &param2, 'u'));
}

test "input escape parser handles modifyOtherKeys ctrl o" {
    // ESC[27;5;111~ is modifyOtherKeys Ctrl+O.
    var stage: u8 = 1;
    var param: u16 = 0;
    var param2: u16 = 0;
    for ("[27;5;111") |byte| {
        try std.testing.expectEqual(@as(?InputEscapeAction, null), consumeInputEscapeByte(&stage, &param, &param2, byte));
    }
    try std.testing.expectEqual(@as(?InputEscapeAction, .toggle_full_transcript), consumeInputEscapeByte(&stage, &param, &param2, '~'));
}

test "input cursor movement edits inside line" {
    var runtime = InputRuntime{};
    defer runtime.deinit(std.testing.allocator);

    try runtime.edit_state.input.appendSlice(std.testing.allocator, "ab😀c");
    runtime.edit_state.cursor = runtime.edit_state.input.items.len;
    _ = moveHorizontalForTest(&runtime, .character_left);
    try std.testing.expectEqualStrings("ab😀c", runtime.edit_state.input.items);
    try std.testing.expect(runtime.edit_state.cursor < runtime.edit_state.input.items.len);

    try runtime.insertionState().insertByte(std.testing.allocator, 'X');
    try std.testing.expectEqualStrings("ab😀Xc", runtime.edit_state.input.items);

    try std.testing.expect(runtime.deletionState(null).delete(
        std.testing.allocator,
        .character_right,
    ));
    try std.testing.expectEqualStrings("ab😀X", runtime.edit_state.input.items);
}

test "a slash list that Esc hid stays hidden while the cursor moves and shows again on the next edit" {
    const alloc = std.testing.allocator;
    var runtime = InputRuntime{};
    defer runtime.deinit(alloc);
    try runtime.edit_state.input.appendSlice(alloc, "/mo");
    runtime.edit_state.cursor = runtime.edit_state.input.items.len;
    runtime.picker.draft.slash_completion_index = 2;
    runtime.picker.draft.slash_completion_window_start = 1;
    runtime.picker.dismissInlinePicker(&runtime.edit_state, .slash);

    _ = moveHorizontalForTest(&runtime, .character_left);
    try std.testing.expect(runtime.picker.isInlinePickerDismissed(&runtime.edit_state));

    try runtime.insertionState().insertByte(alloc, 'd');
    try std.testing.expect(!runtime.picker.isInlinePickerDismissed(&runtime.edit_state));
    try std.testing.expectEqual(@as(usize, 0), runtime.picker.draft.slash_completion_index);
    try std.testing.expectEqual(@as(usize, 0), runtime.picker.draft.slash_completion_window_start);

    runtime.inputResetState().clearCurrent(alloc);
    try std.testing.expect(!runtime.picker.isInlinePickerDismissed(&runtime.edit_state));
}

test "Esc hides the model and file lists until the next edit that keeps their kind" {
    const alloc = std.testing.allocator;
    var runtime = InputRuntime{};
    defer runtime.deinit(alloc);

    try runtime.textReplacementState().replace(alloc, "/model gpt");
    runtime.picker.dismissInlinePicker(&runtime.edit_state, .model);
    try std.testing.expect(runtime.picker.activeModelCommand(&runtime.edit_state) == null);

    try runtime.insertionState().insertByte(alloc, '-');
    try std.testing.expect(!runtime.picker.isInlinePickerDismissed(&runtime.edit_state));
    try std.testing.expect(runtime.picker.activeModelCommand(&runtime.edit_state) != null);

    try runtime.textReplacementState().replace(alloc, "@src");
    runtime.picker.dismissInlinePicker(&runtime.edit_state, .file);
    try std.testing.expect(runtime.picker.activeFilePickerQuery(&runtime.edit_state) == null);

    try std.testing.expect(runtime.deletionState(null).delete(alloc, .character_left));
    try std.testing.expect(!runtime.picker.isInlinePickerDismissed(&runtime.edit_state));
    try std.testing.expectEqualStrings("sr", runtime.picker.activeFilePickerQuery(&runtime.edit_state).?.query);

    runtime.inputResetState().clearCurrent(alloc);
    try runtime.insertionState().insertSlice(alloc, "/");
    try std.testing.expect(!runtime.picker.isInlinePickerHidden(&runtime.edit_state));
}

test "registered paste skill and image spans are atomic editor boundaries" {
    const alloc = std.testing.allocator;

    {
        var runtime = InputRuntime{};
        defer runtime.deinit(alloc);
        const placeholder = "[Pasted text #7, 1 line]";
        try runtime.edit_state.input.appendSlice(alloc, "A" ++ placeholder ++ "B");
        try runtime.entities.pasted_blocks.append(alloc, .{
            .id = 7,
            .text = try alloc.dupe(u8, "pasted"),
            .line_count = 1,
            .span = .{ .raw_start = 1, .raw_end = 1 + placeholder.len },
        });

        runtime.edit_state.cursor = 1 + placeholder.len;
        _ = moveHorizontalForTest(&runtime, .character_left);
        try std.testing.expectEqual(@as(usize, 1), runtime.edit_state.cursor);
        _ = moveHorizontalForTest(&runtime, .character_right);
        try std.testing.expectEqual(@as(usize, 1 + placeholder.len), runtime.edit_state.cursor);

        runtime.edit_state.cursor = 1 + placeholder.len - 1;
        try std.testing.expect(runtime.deletionState(null).delete(
            alloc,
            .character_left,
        ));
        try std.testing.expectEqualStrings("AB", runtime.edit_state.input.items);
        try std.testing.expectEqual(@as(usize, 0), runtime.entities.pasted_blocks.items.len);
    }

    {
        var runtime = InputRuntime{};
        defer runtime.deinit(alloc);
        try runtime.edit_state.input.appendSlice(alloc, "review hello");
        try runtime.skillBindingState().bindSkillToken(alloc, 0, "review".len, "review", "/tmp/review/SKILL.md", null);

        runtime.edit_state.cursor = 0;
        _ = moveHorizontalForTest(&runtime, .word_right);
        try std.testing.expectEqual(@as(usize, "$review".len), runtime.edit_state.cursor);
        _ = moveHorizontalForTest(&runtime, .word_left);
        try std.testing.expectEqual(@as(usize, 0), runtime.edit_state.cursor);
        try std.testing.expect(runtime.deletionState(null).delete(
            alloc,
            .character_right,
        ));
        try std.testing.expectEqualStrings(" hello", runtime.edit_state.input.items);
        try std.testing.expectEqual(@as(usize, 0), runtime.entities.skill_tokens.items.len);
    }

    {
        var runtime = InputRuntime{};
        defer runtime.deinit(alloc);
        var images: ImageBlocks = .empty;
        defer deinitImageBlocksForTest(&images, alloc);
        try runtime.edit_state.input.appendSlice(alloc, "HEAD [Image #1] TAIL");
        try appendImageBlockForTest(&runtime, &images, alloc, 1);

        runtime.edit_state.cursor = 0;
        try std.testing.expect(runtime.deletionState(&images).delete(
            alloc,
            .word_right,
        ));
        try std.testing.expectEqualStrings(" [Image #1] TAIL", runtime.edit_state.input.items);
        try std.testing.expectEqual(@as(usize, 1), images.items.len);
        try std.testing.expect(runtime.deletionState(&images).delete(
            alloc,
            .word_right,
        ));
        try std.testing.expectEqualStrings(" TAIL", runtime.edit_state.input.items);
        try std.testing.expectEqual(@as(usize, 0), images.items.len);
    }

    {
        var runtime = InputRuntime{};
        defer runtime.deinit(alloc);
        var images: ImageBlocks = .empty;
        defer deinitImageBlocksForTest(&images, alloc);
        try runtime.edit_state.input.appendSlice(alloc, "[Image #1] ");
        try appendImageBlockForTest(&runtime, &images, alloc, 1);
        runtime.edit_state.cursor = runtime.edit_state.input.items.len;

        try std.testing.expect(runtime.deletionState(&images).delete(
            alloc,
            .word_left,
        ));
        try std.testing.expectEqual(@as(usize, 0), runtime.edit_state.input.items.len);
        try std.testing.expectEqual(@as(usize, 0), images.items.len);
    }
}

test "forward delete removes a skill token with its owned separator" {
    const alloc = std.testing.allocator;
    var runtime = InputRuntime{};
    defer runtime.deinit(alloc);
    try runtime.edit_state.input.appendSlice(alloc, "review");
    try runtime.skillBindingState().bindSkillToken(
        alloc,
        0,
        "review".len,
        "review",
        "/tmp/review/SKILL.md",
        null,
    );
    try runtime.insertionState().insertSlice(alloc, "hello");

    try std.testing.expectEqualStrings("$review hello", runtime.edit_state.input.items);
    try std.testing.expect(runtime.entities.skill_tokens.items[0].owns_trailing_separator);
    runtime.edit_state.cursor = 0;
    try std.testing.expect(runtime.deletionState(null).delete(
        alloc,
        .character_right,
    ));
    try std.testing.expectEqualStrings("hello", runtime.edit_state.input.items);
}

test "forward word delete removes a skill token with its owned separator" {
    const alloc = std.testing.allocator;
    var runtime = InputRuntime{};
    defer runtime.deinit(alloc);
    try runtime.edit_state.input.appendSlice(alloc, "review");
    try runtime.skillBindingState().bindSkillToken(
        alloc,
        0,
        "review".len,
        "review",
        "/tmp/review/SKILL.md",
        null,
    );
    try runtime.insertionState().insertSlice(alloc, "hello");

    runtime.edit_state.cursor = 0;
    try std.testing.expect(runtime.deletionState(null).delete(
        alloc,
        .word_right,
    ));
    try std.testing.expectEqualStrings("hello", runtime.edit_state.input.items);
}

test "typing a separator claims the skill token gap as user input" {
    const alloc = std.testing.allocator;
    var runtime = InputRuntime{};
    defer runtime.deinit(alloc);
    try runtime.edit_state.input.appendSlice(alloc, "review");
    try runtime.skillBindingState().bindSkillToken(
        alloc,
        0,
        "review".len,
        "review",
        "/tmp/review/SKILL.md",
        null,
    );

    try std.testing.expectEqual(
        InsertResult.inserted,
        try runtime.insertionState().insertByteBounded(alloc, ' ', 4096),
    );
    try std.testing.expectEqualStrings("$review ", runtime.edit_state.input.items);
    try std.testing.expect(!runtime.entities.skill_tokens.items[0].owns_trailing_separator);
    runtime.edit_state.cursor = 0;
    try std.testing.expect(runtime.deletionState(null).delete(
        alloc,
        .character_right,
    ));
    try std.testing.expectEqualStrings(" ", runtime.edit_state.input.items);
}

test "typing a text scalar claims the skill token gap as user input" {
    const alloc = std.testing.allocator;
    var runtime = InputRuntime{};
    defer runtime.deinit(alloc);
    try runtime.edit_state.input.appendSlice(alloc, "review");
    try runtime.skillBindingState().bindSkillToken(
        alloc,
        0,
        "review".len,
        "review",
        "/tmp/review/SKILL.md",
        null,
    );

    try std.testing.expectEqual(
        InsertResult.inserted,
        try runtime.insertionState().insertSliceBounded(alloc, " ", 4096),
    );
    try std.testing.expectEqualStrings("$review ", runtime.edit_state.input.items);
    try std.testing.expect(!runtime.entities.skill_tokens.items[0].owns_trailing_separator);
    runtime.edit_state.cursor = 0;
    try std.testing.expect(runtime.deletionState(null).delete(
        alloc,
        .character_right,
    ));
    try std.testing.expectEqualStrings(" ", runtime.edit_state.input.items);
}

test "replacing a removed skill gap makes the new separator user owned" {
    const alloc = std.testing.allocator;
    var runtime = InputRuntime{};
    defer runtime.deinit(alloc);
    try runtime.edit_state.input.appendSlice(alloc, "review");
    try runtime.skillBindingState().bindSkillToken(
        alloc,
        0,
        "review".len,
        "review",
        "/tmp/review/SKILL.md",
        null,
    );

    try std.testing.expect(runtime.deletionState(null).delete(
        alloc,
        .character_left,
    ));
    try runtime.insertionState().insertByte(alloc, ' ');
    try std.testing.expect(!runtime.entities.skill_tokens.items[0].owns_trailing_separator);
    runtime.edit_state.cursor = 0;
    try std.testing.expect(runtime.deletionState(null).delete(
        alloc,
        .character_right,
    ));
    try std.testing.expectEqualStrings(" ", runtime.edit_state.input.items);
}

test "typing a separator claims the file completion gap without duplication" {
    const alloc = std.testing.allocator;
    var runtime = InputRuntime{};
    defer runtime.deinit(alloc);
    try runtime.edit_state.input.appendSlice(alloc, "@AGENTS.md ");
    runtime.edit_state.cursor = runtime.edit_state.input.items.len;
    runtime.entities.markFileCompletionSeparator(
        runtime.edit_state.input.items,
        runtime.edit_state.cursor,
        runtime.edit_state.input.items.len - 1,
    );

    try std.testing.expectEqual(
        InsertResult.inserted,
        try runtime.insertionState().insertByteBounded(
            alloc,
            ' ',
            runtime.edit_state.input.items.len,
        ),
    );
    try std.testing.expectEqualStrings("@AGENTS.md ", runtime.edit_state.input.items);
    try runtime.insertionState().insertByte(alloc, '@');
    try std.testing.expectEqualStrings("@AGENTS.md @", runtime.edit_state.input.items);
}

test "unrelated file input clears the pending separator claim" {
    const alloc = std.testing.allocator;
    var runtime = InputRuntime{};
    defer runtime.deinit(alloc);
    try runtime.edit_state.input.appendSlice(alloc, "@AGENTS.md ");
    runtime.edit_state.cursor = runtime.edit_state.input.items.len;
    runtime.entities.markFileCompletionSeparator(
        runtime.edit_state.input.items,
        runtime.edit_state.cursor,
        runtime.edit_state.input.items.len - 1,
    );

    try runtime.insertionState().insertByte(alloc, 'x');
    try std.testing.expect(runtime.deletionState(null).delete(
        alloc,
        .character_left,
    ));
    try runtime.insertionState().insertByte(alloc, ' ');
    try std.testing.expectEqualStrings("@AGENTS.md  ", runtime.edit_state.input.items);
}

test "input escape parser handles ESC b as word_left" {
    var stage: u8 = 1;
    var param: u16 = 0;
    var param2: u16 = 0;
    try std.testing.expectEqual(@as(?InputEscapeAction, .word_left), consumeInputEscapeByte(&stage, &param, &param2, 'b'));
    try std.testing.expectEqual(@as(u8, 0), stage);
}

test "input escape parser handles ESC f as word_right" {
    var stage: u8 = 1;
    var param: u16 = 0;
    var param2: u16 = 0;
    try std.testing.expectEqual(@as(?InputEscapeAction, .word_right), consumeInputEscapeByte(&stage, &param, &param2, 'f'));
    try std.testing.expectEqual(@as(u8, 0), stage);
}

test "input escape parser handles alt+arrow as word jump" {
    // ESC[1;3D — Alt+Left
    var stage: u8 = 1;
    var param: u16 = 0;
    var param2: u16 = 0;
    try std.testing.expectEqual(@as(?InputEscapeAction, null), consumeInputEscapeByte(&stage, &param, &param2, '['));
    try std.testing.expectEqual(@as(?InputEscapeAction, null), consumeInputEscapeByte(&stage, &param, &param2, '1'));
    try std.testing.expectEqual(@as(?InputEscapeAction, null), consumeInputEscapeByte(&stage, &param, &param2, ';'));
    try std.testing.expectEqual(@as(?InputEscapeAction, null), consumeInputEscapeByte(&stage, &param, &param2, '3'));
    try std.testing.expectEqual(@as(?InputEscapeAction, moveEscape(.word_left, false)), consumeInputEscapeByte(&stage, &param, &param2, 'D'));
    try std.testing.expectEqual(@as(u8, 0), stage);

    // ESC[1;3C — Alt+Right
    stage = 1;
    param = 0;
    param2 = 0;
    try std.testing.expectEqual(@as(?InputEscapeAction, null), consumeInputEscapeByte(&stage, &param, &param2, '['));
    try std.testing.expectEqual(@as(?InputEscapeAction, null), consumeInputEscapeByte(&stage, &param, &param2, '1'));
    try std.testing.expectEqual(@as(?InputEscapeAction, null), consumeInputEscapeByte(&stage, &param, &param2, ';'));
    try std.testing.expectEqual(@as(?InputEscapeAction, null), consumeInputEscapeByte(&stage, &param, &param2, '3'));
    try std.testing.expectEqual(@as(?InputEscapeAction, moveEscape(.word_right, false)), consumeInputEscapeByte(&stage, &param, &param2, 'C'));
    try std.testing.expectEqual(@as(u8, 0), stage);
}

test "input escape parser handles double-ESC as meta prefix for arrows" {
    var stage: u8 = 1;
    var param: u16 = 0;
    var param2: u16 = 0;
    // ESC ESC [ A — Option+Up on terminals that send Meta as ESC prefix
    try std.testing.expectEqual(@as(?InputEscapeAction, null), consumeInputEscapeByte(&stage, &param, &param2, 0x1b));
    try std.testing.expectEqual(@as(?InputEscapeAction, null), consumeInputEscapeByte(&stage, &param, &param2, '['));
    try std.testing.expectEqual(@as(?InputEscapeAction, moveEscape(.paragraph_up, false)), consumeInputEscapeByte(&stage, &param, &param2, 'A'));
    try std.testing.expectEqual(@as(u8, 0), stage);
}

test "input escape parser handles double-ESC meta prefix for down arrow" {
    var stage: u8 = 1;
    var param: u16 = 0;
    var param2: u16 = 0;
    try std.testing.expectEqual(@as(?InputEscapeAction, null), consumeInputEscapeByte(&stage, &param, &param2, 0x1b));
    try std.testing.expectEqual(@as(?InputEscapeAction, null), consumeInputEscapeByte(&stage, &param, &param2, '['));
    try std.testing.expectEqual(@as(?InputEscapeAction, moveEscape(.paragraph_down, false)), consumeInputEscapeByte(&stage, &param, &param2, 'B'));
    try std.testing.expectEqual(@as(u8, 0), stage);
}

test "input escape parser handles ESC 0x7f as delete_word_left" {
    var stage: u8 = 1;
    var param: u16 = 0;
    var param2: u16 = 0;
    try std.testing.expectEqual(@as(?InputEscapeAction, .delete_word_left), consumeInputEscapeByte(&stage, &param, &param2, 0x7f));
    try std.testing.expectEqual(@as(u8, 0), stage);
}

test "input escape parser handles ESC 0x08 as delete_word_left" {
    var stage: u8 = 1;
    var param: u16 = 0;
    var param2: u16 = 0;
    try std.testing.expectEqual(@as(?InputEscapeAction, .delete_word_left), consumeInputEscapeByte(&stage, &param, &param2, 0x08));
    try std.testing.expectEqual(@as(u8, 0), stage);
}

test "input escape parser handles alt+delete as delete_word_right" {
    // ESC[3;3~ — Alt+Forward-Delete
    var stage: u8 = 1;
    var param: u16 = 0;
    var param2: u16 = 0;
    try std.testing.expectEqual(@as(?InputEscapeAction, null), consumeInputEscapeByte(&stage, &param, &param2, '['));
    try std.testing.expectEqual(@as(?InputEscapeAction, null), consumeInputEscapeByte(&stage, &param, &param2, '3'));
    try std.testing.expectEqual(@as(?InputEscapeAction, null), consumeInputEscapeByte(&stage, &param, &param2, ';'));
    try std.testing.expectEqual(@as(?InputEscapeAction, null), consumeInputEscapeByte(&stage, &param, &param2, '3'));
    try std.testing.expectEqual(@as(?InputEscapeAction, .delete_word_right), consumeInputEscapeByte(&stage, &param, &param2, '~'));
    try std.testing.expectEqual(@as(u8, 0), stage);
}

test "input escape parser still returns delete_next for plain CSI 3~" {
    var stage: u8 = 1;
    var param: u16 = 0;
    var param2: u16 = 0;
    try std.testing.expectEqual(@as(?InputEscapeAction, null), consumeInputEscapeByte(&stage, &param, &param2, '['));
    try std.testing.expectEqual(@as(?InputEscapeAction, null), consumeInputEscapeByte(&stage, &param, &param2, '3'));
    try std.testing.expectEqual(@as(?InputEscapeAction, .delete_next), consumeInputEscapeByte(&stage, &param, &param2, '~'));
    try std.testing.expectEqual(@as(u8, 0), stage);
}

test "deleteWordLeft removes preceding word from input" {
    const alloc = std.testing.allocator;
    var runtime = InputRuntime{};
    defer runtime.deinit(alloc);

    try runtime.edit_state.input.appendSlice(alloc, "hello world foo");
    runtime.edit_state.cursor = runtime.edit_state.input.items.len;

    try std.testing.expect(runtime.deletionState(null).delete(
        alloc,
        .word_left,
    ));
    try std.testing.expectEqualStrings("hello world ", runtime.edit_state.input.items);
    try std.testing.expectEqual(@as(usize, "hello world ".len), runtime.edit_state.cursor);

    try std.testing.expect(runtime.deletionState(null).delete(
        alloc,
        .word_left,
    ));
    try std.testing.expectEqualStrings("hello ", runtime.edit_state.input.items);

    try std.testing.expect(runtime.deletionState(null).delete(
        alloc,
        .word_left,
    ));
    try std.testing.expectEqualStrings("", runtime.edit_state.input.items);

    try std.testing.expect(!runtime.deletionState(null).delete(
        alloc,
        .word_left,
    ));
}

test "deleteWhitespaceDelimitedWordLeft kills a token and preserves history draft" {
    const alloc = std.testing.allocator;
    var runtime = InputRuntime{};
    defer runtime.deinit(alloc);

    try primeComposerHistoryDraftForTest(&runtime, alloc, "draft");
    try runtime.textReplacementState().replace(alloc, "foo-bar  ");
    runtime.edit_state.cursor = runtime.edit_state.input.items.len;
    runtime.vertical_navigation.preferred_column = 7;

    try std.testing.expect(try runtime.killRingState(null).delete(
        alloc,
        .whitespace_word_left,
    ));
    try std.testing.expectEqualStrings("", runtime.edit_state.input.items);
    try std.testing.expectEqualStrings("foo-bar  ", runtime.kill_ring.text.items);
    try std.testing.expectEqual(@as(?usize, 0), runtime.composer_history.activeIndex());
    try std.testing.expectEqualStrings("draft", runtime.composer_history.draftText().?);
    try std.testing.expectEqual(@as(?usize, null), runtime.vertical_navigation.preferredColumn());
    try std.testing.expectEqual(
        kill_ring.YankResult{ .inserted = 0 },
        try runtime.killRingState(null).yank(alloc, 1, 4096),
    );
    try std.testing.expectEqualStrings("foo-bar  ", runtime.edit_state.input.items);
    try std.testing.expectEqual(@as(?usize, 0), runtime.composer_history.activeIndex());
    try std.testing.expectEqualStrings("draft", runtime.composer_history.draftText().?);
}

test "bounded composer inserts and yank reject without changing owner state" {
    const alloc = std.testing.allocator;
    var runtime = InputRuntime{};
    defer runtime.deinit(alloc);

    try runtime.textReplacementState().replace(alloc, "abcd");
    runtime.edit_state.cursor = 2;
    runtime.picker.draft.file_completion_index = 3;
    runtime.picker.draft.file_completion_window_start = 1;
    try runtime.kill_ring.text.appendSlice(alloc, "XY");

    try std.testing.expectEqual(
        InsertResult.limit_exceeded,
        try runtime.insertionState().insertByteBounded(alloc, '!', 4),
    );
    try std.testing.expectEqual(
        InsertResult.limit_exceeded,
        try runtime.insertionState().insertSliceBounded(alloc, "XY", 5),
    );
    try std.testing.expectEqual(
        kill_ring.YankResult{ .limit_exceeded = 2 },
        try runtime.killRingState(null).yank(alloc, 1, 5),
    );
    try std.testing.expectEqualStrings("abcd", runtime.edit_state.input.items);
    try std.testing.expectEqual(@as(usize, 2), runtime.edit_state.cursor);
    try std.testing.expectEqual(@as(usize, 3), runtime.picker.draft.file_completion_index);
    try std.testing.expectEqual(@as(usize, 1), runtime.picker.draft.file_completion_window_start);
    try std.testing.expectEqualStrings("XY", runtime.kill_ring.text.items);
}

test "bounded composer edits count registered paste backing text" {
    const alloc = std.testing.allocator;
    const placeholder = "[Pasted text #1, 1 line]";

    var insertion = InputRuntime{};
    defer insertion.deinit(alloc);
    try insertion.edit_state.input.appendSlice(alloc, placeholder);
    try appendPastedBlockForTest(&insertion, alloc, 1, "expanded");
    insertion.edit_state.cursor = insertion.edit_state.input.items.len;

    try std.testing.expectEqual(
        @as(?usize, "expanded".len),
        insertion.insertionState().expandedInputLen(),
    );
    try std.testing.expectEqual(
        InsertResult.limit_exceeded,
        try insertion.insertionState().insertByteBounded(
            alloc,
            '!',
            "expanded".len,
        ),
    );
    try std.testing.expectEqualStrings(placeholder, insertion.edit_state.input.items);

    var replacement = InputRuntime{};
    defer replacement.deinit(alloc);
    try replacement.edit_state.input.appendSlice(alloc, placeholder);
    try appendPastedBlockForTest(&replacement, alloc, 1, "expanded");
    replacement.edit_state.cursor = replacement.edit_state.input.items.len;

    try std.testing.expectEqual(
        InsertResult.inserted,
        try replacement.replacementState(null).replaceRangeBounded(
            alloc,
            .{ .start = 0, .end = placeholder.len },
            "ok",
            "ok".len,
            "ok".len,
        ),
    );
    try std.testing.expectEqualStrings("ok", replacement.edit_state.input.items);
    try std.testing.expectEqual(@as(usize, 0), replacement.entities.pasted_blocks.items.len);
}

test "deleteWhitespaceDelimitedWordLeft clears vertical intent on a no-op" {
    const alloc = std.testing.allocator;
    var runtime = InputRuntime{};
    defer runtime.deinit(alloc);

    try runtime.kill_ring.text.appendSlice(alloc, "existing kill");
    runtime.vertical_navigation.preferred_column = 7;

    try std.testing.expect(!try runtime.killRingState(null).delete(
        alloc,
        .whitespace_word_left,
    ));
    try std.testing.expectEqualStrings("", runtime.edit_state.input.items);
    try std.testing.expectEqualStrings("existing kill", runtime.kill_ring.text.items);
    try std.testing.expectEqual(@as(?usize, null), runtime.vertical_navigation.preferredColumn());
}

test "deleteWordLeft preserves punctuation boundaries" {
    const alloc = std.testing.allocator;
    var runtime = InputRuntime{};
    defer runtime.deinit(alloc);

    try runtime.edit_state.input.appendSlice(alloc, "foo-bar");
    runtime.edit_state.cursor = runtime.edit_state.input.items.len;

    try std.testing.expect(runtime.deletionState(null).delete(
        alloc,
        .word_left,
    ));
    try std.testing.expectEqualStrings("foo-", runtime.edit_state.input.items);
}

test "deleteWordRight removes the next word from input" {
    const alloc = std.testing.allocator;
    var runtime = InputRuntime{};
    defer runtime.deinit(alloc);

    try runtime.edit_state.input.appendSlice(alloc, "hello world foo");
    runtime.edit_state.cursor = 0;

    try std.testing.expect(runtime.deletionState(null).delete(
        alloc,
        .word_right,
    ));
    try std.testing.expectEqualStrings(" world foo", runtime.edit_state.input.items);
    try std.testing.expectEqual(@as(usize, 0), runtime.edit_state.cursor);

    try std.testing.expect(runtime.deletionState(null).delete(
        alloc,
        .word_right,
    ));
    try std.testing.expectEqualStrings(" foo", runtime.edit_state.input.items);

    try std.testing.expect(runtime.deletionState(null).delete(
        alloc,
        .word_right,
    ));
    try std.testing.expectEqualStrings("", runtime.edit_state.input.items);

    try std.testing.expect(!runtime.deletionState(null).delete(
        alloc,
        .word_right,
    ));
}

test "input escape parser handles alt+backspace (kitty) as delete_word_left" {
    // ESC[127;3u — Kitty protocol for Alt+Backspace (keycode 127, modifier 3=alt+1)
    var stage: u8 = 1;
    var param: u16 = 0;
    var param2: u16 = 0;
    try std.testing.expectEqual(@as(?InputEscapeAction, null), consumeInputEscapeByte(&stage, &param, &param2, '['));
    try std.testing.expectEqual(@as(?InputEscapeAction, null), consumeInputEscapeByte(&stage, &param, &param2, '1'));
    try std.testing.expectEqual(@as(?InputEscapeAction, null), consumeInputEscapeByte(&stage, &param, &param2, '2'));
    try std.testing.expectEqual(@as(?InputEscapeAction, null), consumeInputEscapeByte(&stage, &param, &param2, '7'));
    try std.testing.expectEqual(@as(?InputEscapeAction, null), consumeInputEscapeByte(&stage, &param, &param2, ';'));
    try std.testing.expectEqual(@as(?InputEscapeAction, null), consumeInputEscapeByte(&stage, &param, &param2, '3'));
    try std.testing.expectEqual(@as(?InputEscapeAction, .delete_word_left), consumeInputEscapeByte(&stage, &param, &param2, 'u'));
    try std.testing.expectEqual(@as(u8, 0), stage);
}

test "input escape parser handles cmd+backspace as delete_to_line_start" {
    // ESC[127;9u — Kitty protocol for Cmd+Backspace (keycode 127, modifier 9=super+1)
    var stage: u8 = 1;
    var param: u16 = 0;
    var param2: u16 = 0;
    try std.testing.expectEqual(@as(?InputEscapeAction, null), consumeInputEscapeByte(&stage, &param, &param2, '['));
    try std.testing.expectEqual(@as(?InputEscapeAction, null), consumeInputEscapeByte(&stage, &param, &param2, '1'));
    try std.testing.expectEqual(@as(?InputEscapeAction, null), consumeInputEscapeByte(&stage, &param, &param2, '2'));
    try std.testing.expectEqual(@as(?InputEscapeAction, null), consumeInputEscapeByte(&stage, &param, &param2, '7'));
    try std.testing.expectEqual(@as(?InputEscapeAction, null), consumeInputEscapeByte(&stage, &param, &param2, ';'));
    try std.testing.expectEqual(@as(?InputEscapeAction, null), consumeInputEscapeByte(&stage, &param, &param2, '9'));
    try std.testing.expectEqual(@as(?InputEscapeAction, .delete_to_line_start), consumeInputEscapeByte(&stage, &param, &param2, 'u'));
    try std.testing.expectEqual(@as(u8, 0), stage);
}

test "input escape parser handles cmd+fn+delete as delete_to_line_end" {
    // ESC[3;9~ — CSI for Cmd+Forward-Delete (keycode 3, modifier 9=super+1)
    var stage: u8 = 1;
    var param: u16 = 0;
    var param2: u16 = 0;
    try std.testing.expectEqual(@as(?InputEscapeAction, null), consumeInputEscapeByte(&stage, &param, &param2, '['));
    try std.testing.expectEqual(@as(?InputEscapeAction, null), consumeInputEscapeByte(&stage, &param, &param2, '3'));
    try std.testing.expectEqual(@as(?InputEscapeAction, null), consumeInputEscapeByte(&stage, &param, &param2, ';'));
    try std.testing.expectEqual(@as(?InputEscapeAction, null), consumeInputEscapeByte(&stage, &param, &param2, '9'));
    try std.testing.expectEqual(@as(?InputEscapeAction, .delete_to_line_end), consumeInputEscapeByte(&stage, &param, &param2, '~'));
    try std.testing.expectEqual(@as(u8, 0), stage);
}

test "input escape parser remaps kitty ctrl+u and ctrl+k" {
    const cases = [_]struct {
        keycode: []const u8,
        expected: u8,
    }{
        .{ .keycode = "117", .expected = 21 },
        .{ .keycode = "107", .expected = 11 },
        .{ .keycode = "119", .expected = 23 },
    };

    for (cases) |case| {
        var stage: u8 = 1;
        var param: u16 = 0;
        var param2: u16 = 0;
        try std.testing.expectEqual(@as(?InputEscapeAction, null), consumeInputEscapeByte(&stage, &param, &param2, '['));
        for (case.keycode) |byte| {
            try std.testing.expectEqual(@as(?InputEscapeAction, null), consumeInputEscapeByte(&stage, &param, &param2, byte));
        }
        try std.testing.expectEqual(@as(?InputEscapeAction, null), consumeInputEscapeByte(&stage, &param, &param2, ';'));
        try std.testing.expectEqual(@as(?InputEscapeAction, null), consumeInputEscapeByte(&stage, &param, &param2, '5'));
        try std.testing.expectEqual(
            @as(?InputEscapeAction, .{ .remapped_byte = case.expected }),
            consumeInputEscapeByte(&stage, &param, &param2, 'u'),
        );
    }
}

fn appendPastedBlockForTest(runtime: *InputRuntime, alloc: Allocator, id: usize, text: []const u8) !void {
    const line_count = paste_blocks.countLines(text);
    var placeholder_buf: [128]u8 = undefined;
    const placeholder = try paste_blocks.formatPlaceholder(&placeholder_buf, id, line_count);
    const raw_start = std.mem.find(u8, runtime.edit_state.input.items, placeholder);
    const span = if (raw_start) |start|
        entity_spans.Span{ .raw_start = start, .raw_end = start + placeholder.len }
    else
        entity_spans.Span{ .raw_start = 0, .raw_end = 0 };
    try runtime.entities.pasted_blocks.ensureUnusedCapacity(alloc, 1);
    runtime.entities.registerPastedBlockAssumeCapacity(.{
        .id = id,
        .text = try alloc.dupe(u8, text),
        .line_count = line_count,
        .span = span,
    });
}

fn appendImageBlockForTest(runtime: *InputRuntime, blocks: *ImageBlocks, alloc: Allocator, id: usize) !void {
    try blocks.append(alloc, .{
        .id = id,
        .path = try alloc.print("/tmp/{d}.png", .{id}),
        .media_type = try alloc.dupe(u8, "image/png"),
    });
    var placeholder_buf: [64]u8 = undefined;
    const placeholder = try std.mem.print(&placeholder_buf, "[Image #{d}]", .{id});
    if (std.mem.find(u8, runtime.edit_state.input.items, placeholder)) |raw_start| {
        try runtime.entities.image_tokens.ensureUnusedCapacity(alloc, 1);
        runtime.entities.registerImageTokenAssumeCapacity(.{
            .id = id,
            .span = .{ .raw_start = raw_start, .raw_end = raw_start + placeholder.len },
        });
    }
}

fn appendCapturedImageBlockForTest(
    runtime: *InputRuntime,
    blocks: *ImageBlocks,
    alloc: Allocator,
    source_path: []const u8,
    snapshot_dir: []const u8,
    id: usize,
) !void {
    var attachment = try image_attachments.loadImageAttachment(alloc, source_path);
    var attachment_owned = true;
    errdefer if (attachment_owned) {
        image_attachments.discardImageAttachment(alloc, attachment);
    };
    attachment.id = id;
    try image_attachments.captureImageSnapshot(alloc, &attachment, snapshot_dir);
    try blocks.append(alloc, attachment);
    attachment_owned = false;

    var placeholder_buf: [64]u8 = undefined;
    const placeholder = try std.mem.print(&placeholder_buf, "[Image #{d}]", .{id});
    if (std.mem.find(u8, runtime.edit_state.input.items, placeholder)) |raw_start| {
        try runtime.entities.image_tokens.ensureUnusedCapacity(alloc, 1);
        runtime.entities.registerImageTokenAssumeCapacity(.{
            .id = id,
            .span = .{ .raw_start = raw_start, .raw_end = raw_start + placeholder.len },
        });
    }
}

fn deinitImageBlocksForTest(blocks: *ImageBlocks, alloc: Allocator) void {
    for (blocks.items) |image| {
        image_attachments.discardImageAttachment(alloc, image);
    }
    blocks.deinit(alloc);
}

fn readTraceFileForTest(alloc: Allocator, path: []const u8) ![]u8 {
    var file = try std.Io.Dir.openFileAbsolute(io_mod.getIo(), path, .{});
    defer file.close(io_mod.getIo());
    return io_mod.readFileToEnd(alloc, &file, 8192);
}

test "line kill and repeated yank preserve images and exact skill provenance" {
    const alloc = std.testing.allocator;
    const original_bytes = "\x89PNG\r\n\x1a\noriginal";
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    {
        var source = try tmp.dir.createFile(std.testing.io, "source.png", .{});
        defer source.close(std.testing.io);
        try source.writeStreamingAll(std.testing.io, original_bytes);
    }
    const source_path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "source.png");
    defer alloc.free(source_path);
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const snapshot_dir = try std.Io.Dir.path.join(alloc, &.{ root, "snapshots" });
    defer alloc.free(snapshot_dir);

    var runtime = InputRuntime{};
    defer runtime.deinit(alloc);
    var images: ImageBlocks = .empty;
    defer deinitImageBlocksForTest(&images, alloc);

    const input = "pre[Image #8] $review post";
    try runtime.edit_state.input.appendSlice(alloc, input);
    try appendCapturedImageBlockForTest(
        &runtime,
        &images,
        alloc,
        source_path,
        snapshot_dir,
        8,
    );
    const ring_snapshot_path = try alloc.dupe(u8, images.items[0].snapshot_path.?);
    defer alloc.free(ring_snapshot_path);
    try tmp.dir.deleteFile(std.testing.io, "source.png");
    const skill_start = "pre[Image #8] ".len;
    try runtime.entities.skill_tokens.append(alloc, .{
        .raw_start = skill_start,
        .raw_end = skill_start + "$review".len,
        .name = try alloc.dupe(u8, "review"),
        .path = try alloc.dupe(u8, "/tmp/workspace/review/SKILL.md"),
    });
    runtime.edit_state.cursor = input.len;

    try std.testing.expect(try runtime.killRingState(&images).delete(
        alloc,
        .line_start,
    ));
    try std.testing.expectEqualStrings("", runtime.edit_state.input.items);
    try std.testing.expectEqualStrings(input, runtime.kill_ring.text.items);
    try std.testing.expectEqual(@as(usize, 1), runtime.kill_ring.images.items.len);
    try std.testing.expectEqual(@as(usize, 1), runtime.kill_ring.skill_tokens.items.len);
    try std.testing.expectEqual(@as(usize, 0), images.items.len);
    try std.testing.expectEqual(@as(usize, 0), runtime.entities.skill_tokens.items.len);

    try std.testing.expectEqual(
        kill_ring.YankResult{ .inserted = 1 },
        try runtime.killRingState(&images).yank(alloc, 100, 4096),
    );
    try std.testing.expectEqualStrings(
        "pre[Image #100] $review post",
        runtime.edit_state.input.items,
    );
    try std.testing.expectEqual(@as(usize, 1), images.items.len);
    try std.testing.expectEqual(@as(usize, 100), images.items[0].id);
    try std.testing.expectEqual(@as(usize, 1), runtime.entities.image_tokens.items.len);
    try std.testing.expectEqual(@as(usize, 1), runtime.entities.skill_tokens.items.len);
    try std.testing.expectEqualStrings(
        "/tmp/workspace/review/SKILL.md",
        runtime.entities.skill_tokens.items[0].path,
    );
    try std.testing.expect(runtime.entities.isValidSkillToken(
        runtime.edit_state.input.items,
        runtime.entities.skill_tokens.items[0],
    ));

    try std.testing.expectEqual(
        kill_ring.YankResult{ .inserted = 1 },
        try runtime.killRingState(&images).yank(alloc, 101, 4096),
    );
    try std.testing.expectEqualStrings(
        "pre[Image #100] $review postpre[Image #101] $review post",
        runtime.edit_state.input.items,
    );
    try std.testing.expectEqual(@as(usize, 2), images.items.len);
    try std.testing.expectEqual(@as(usize, 100), images.items[0].id);
    try std.testing.expectEqual(@as(usize, 101), images.items[1].id);
    try std.testing.expectEqual(@as(usize, 2), runtime.entities.image_tokens.items.len);
    try std.testing.expectEqual(@as(usize, 2), runtime.entities.skill_tokens.items.len);
    try std.testing.expect(!std.mem.eql(
        u8,
        images.items[0].snapshot_path.?,
        images.items[1].snapshot_path.?,
    ));
    for (images.items) |image| {
        var verified = try image_attachments.loadVerifiedSnapshot(alloc, image, .{});
        defer verified.deinit(alloc);
        try std.testing.expectEqualSlices(u8, original_bytes, verified.bytes);
    }
    for (runtime.entities.skill_tokens.items) |token| {
        try std.testing.expect(runtime.entities.isValidSkillToken(
            runtime.edit_state.input.items,
            token,
        ));
        try std.testing.expectEqualStrings(
            "/tmp/workspace/review/SKILL.md",
            token.path,
        );
    }

    runtime.kill_ring.deinit(alloc);
    try std.testing.expectError(
        error.FileNotFound,
        std.Io.Dir.accessAbsolute(std.testing.io, ring_snapshot_path, .{}),
    );
    for (images.items) |image| {
        var verified = try image_attachments.loadVerifiedSnapshot(alloc, image, .{});
        defer verified.deinit(alloc);
        try std.testing.expectEqualSlices(u8, original_bytes, verified.bytes);
    }
}

fn checkStructuredKillYankAllocationFailure(
    failing: *std.testing.FailingAllocator,
) !void {
    const alloc = failing.allocator();
    const image_bytes = "\x89PNG\r\n\x1a\noriginal";
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(std.testing.io, "snapshots", .default_dir);
    var digest_bytes: [std.crypto.hash.sha2.Sha256.digest_length]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(image_bytes, &digest_bytes, .{});
    const digest_hex = std.fmt.bytesToHex(digest_bytes, .lower);
    var snapshot_name_buf: [96]u8 = undefined;
    const snapshot_name = try std.mem.print(
        &snapshot_name_buf,
        "image-8-{s}.bin",
        .{digest_hex[0..16]},
    );
    var snapshot_relative_buf: [128]u8 = undefined;
    const snapshot_relative = try std.mem.print(
        &snapshot_relative_buf,
        "snapshots/{s}",
        .{snapshot_name},
    );
    {
        var snapshot_file = try tmp.dir.createFile(
            std.testing.io,
            snapshot_relative,
            .{},
        );
        defer snapshot_file.close(std.testing.io);
        try snapshot_file.writeStreamingAll(std.testing.io, image_bytes);
    }
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);

    var runtime = InputRuntime{};
    defer runtime.deinit(alloc);
    var images: ImageBlocks = .empty;
    defer deinitImageBlocksForTest(&images, alloc);

    const input = "[Image #8] $review";
    try runtime.edit_state.input.appendSlice(alloc, input);

    const image_path = try alloc.dupe(u8, "/tmp/8.png");
    var image_path_owned = true;
    errdefer if (image_path_owned) alloc.free(image_path);
    const media_type = try alloc.dupe(u8, "image/png");
    var media_type_owned = true;
    errdefer if (media_type_owned) alloc.free(media_type);
    const snapshot_path = try std.Io.Dir.path.join(
        alloc,
        &.{ root, "snapshots", snapshot_name },
    );
    var snapshot_path_owned = true;
    errdefer if (snapshot_path_owned) alloc.free(snapshot_path);
    const snapshot_sha256 = try alloc.dupe(u8, &digest_hex);
    var snapshot_sha256_owned = true;
    errdefer if (snapshot_sha256_owned) alloc.free(snapshot_sha256);
    const attachment = types.ImageAttachment{
        .id = 8,
        .path = image_path,
        .media_type = media_type,
        .snapshot_path = snapshot_path,
        .snapshot_sha256 = snapshot_sha256,
    };
    var attachment_owned = true;
    errdefer if (attachment_owned) {
        image_attachments.discardImageAttachment(alloc, attachment);
    };
    image_path_owned = false;
    media_type_owned = false;
    snapshot_path_owned = false;
    snapshot_sha256_owned = false;
    try images.append(alloc, attachment);
    attachment_owned = false;
    try runtime.entities.image_tokens.append(alloc, .{
        .id = 8,
        .span = .{ .raw_start = 0, .raw_end = "[Image #8]".len },
    });

    const skill_name = try alloc.dupe(u8, "review");
    var skill_name_owned = true;
    errdefer if (skill_name_owned) alloc.free(skill_name);
    const skill_path = try alloc.dupe(u8, "/tmp/review/SKILL.md");
    var skill_path_owned = true;
    errdefer if (skill_path_owned) alloc.free(skill_path);
    try runtime.entities.skill_tokens.append(alloc, .{
        .raw_start = "[Image #8] ".len,
        .raw_end = input.len,
        .name = skill_name,
        .path = skill_path,
    });
    skill_name_owned = false;
    skill_path_owned = false;
    try runtime.kill_ring.text.appendSlice(alloc, "previous kill");
    runtime.edit_state.cursor = input.len;

    const killed = runtime.killRingState(&images).delete(alloc, .line_start) catch |err| {
        try std.testing.expectEqualStrings(input, runtime.edit_state.input.items);
        try std.testing.expectEqual(@as(usize, 1), images.items.len);
        try std.Io.Dir.accessAbsolute(
            std.testing.io,
            images.items[0].snapshot_path.?,
            .{},
        );
        try std.testing.expectEqual(@as(usize, 1), runtime.entities.skill_tokens.items.len);
        try std.testing.expectEqualStrings(
            "previous kill",
            runtime.kill_ring.text.items,
        );
        return err;
    };
    try std.testing.expect(killed);
    try std.testing.expectEqualStrings("", runtime.edit_state.input.items);
    try std.testing.expectEqual(@as(usize, 0), images.items.len);
    try std.testing.expectEqual(@as(usize, 0), runtime.entities.skill_tokens.items.len);

    _ = runtime.killRingState(&images).yank(alloc, 100, 4096) catch |err| {
        try std.testing.expectEqualStrings("", runtime.edit_state.input.items);
        try std.testing.expectEqual(@as(usize, 0), images.items.len);
        try std.testing.expectEqual(@as(usize, 0), runtime.entities.image_tokens.items.len);
        try std.testing.expectEqual(@as(usize, 0), runtime.entities.skill_tokens.items.len);
        try std.testing.expectEqualStrings(input, runtime.kill_ring.text.items);
        try std.testing.expectEqual(@as(usize, 1), runtime.kill_ring.images.items.len);
        try std.Io.Dir.accessAbsolute(
            std.testing.io,
            runtime.kill_ring.images.items[0].snapshot_path.?,
            .{},
        );
        try std.testing.expectEqual(@as(usize, 1), runtime.kill_ring.skill_tokens.items.len);
        return err;
    };
    try std.testing.expectEqualStrings("[Image #100] $review", runtime.edit_state.input.items);
    try std.testing.expectEqual(@as(usize, 1), images.items.len);
    try std.testing.expectEqual(@as(usize, 1), runtime.entities.skill_tokens.items.len);
}

test "structured kill and yank stay atomic across allocation failures" {
    var probe = std.testing.FailingAllocator.init(testing_allocator.no_resize, .{});
    try checkStructuredKillYankAllocationFailure(&probe);
    const allocation_count = probe.alloc_index;
    try std.testing.expectEqual(probe.allocated_bytes, probe.freed_bytes);

    for (0..allocation_count) |fail_index| {
        var failing = std.testing.FailingAllocator.init(
            testing_allocator.no_resize,
            .{ .fail_index = fail_index },
        );
        checkStructuredKillYankAllocationFailure(&failing) catch |err| {
            try std.testing.expectEqual(error.OutOfMemory, err);
        };
        try std.testing.expectEqual(failing.allocated_bytes, failing.freed_bytes);
    }
}

test "deleteToLineStart removes only the current logical line prefix" {
    var runtime = InputRuntime{};
    defer runtime.deinit(std.testing.allocator);

    try runtime.insertionState().insertSlice(
        std.testing.allocator,
        "alpha\nleftMIDright\ngamma",
    );
    runtime.edit_state.cursor = "alpha\nleftMID".len;

    try std.testing.expect(try runtime.killRingState(null).delete(
        std.testing.allocator,
        .line_start,
    ));
    try std.testing.expectEqualStrings("alpha\nright\ngamma", runtime.edit_state.input.items);
    try std.testing.expectEqual(@as(usize, "alpha\n".len), runtime.edit_state.cursor);
    try std.testing.expectEqualStrings("leftMID", runtime.kill_ring.text.items);
}

test "deleteToLineEnd removes only the current logical line suffix" {
    var runtime = InputRuntime{};
    defer runtime.deinit(std.testing.allocator);

    try runtime.insertionState().insertSlice(
        std.testing.allocator,
        "alpha\nleftMIDright\ngamma",
    );
    runtime.edit_state.cursor = "alpha\nleftMID".len;

    try std.testing.expect(try runtime.killRingState(null).delete(
        std.testing.allocator,
        .line_end,
    ));
    try std.testing.expectEqualStrings("alpha\nleftMID\ngamma", runtime.edit_state.input.items);
    try std.testing.expectEqual(@as(usize, "alpha\nleftMID".len), runtime.edit_state.cursor);
    try std.testing.expectEqualStrings("right", runtime.kill_ring.text.items);
}

test "line deletion boundary no-ops preserve the kill ring" {
    var runtime = InputRuntime{};
    defer runtime.deinit(std.testing.allocator);

    try runtime.insertionState().insertSlice(std.testing.allocator, "alpha\nbeta");
    try runtime.kill_ring.text.appendSlice(std.testing.allocator, "existing kill");

    runtime.edit_state.cursor = 0;
    try std.testing.expect(!try runtime.killRingState(null).delete(
        std.testing.allocator,
        .line_start,
    ));
    try std.testing.expectEqualStrings("existing kill", runtime.kill_ring.text.items);

    runtime.edit_state.cursor = runtime.edit_state.input.items.len;
    try std.testing.expect(!try runtime.killRingState(null).delete(
        std.testing.allocator,
        .line_end,
    ));
    try std.testing.expectEqualStrings("existing kill", runtime.kill_ring.text.items);
}

test "deleteToLineEnd at non-final eol joins the next logical line" {
    var runtime = InputRuntime{};
    defer runtime.deinit(std.testing.allocator);

    try runtime.insertionState().insertSlice(
        std.testing.allocator,
        "alpha\nbeta\ngamma",
    );
    runtime.edit_state.cursor = "alpha\nbeta".len;

    try std.testing.expect(try runtime.killRingState(null).delete(
        std.testing.allocator,
        .line_end,
    ));
    try std.testing.expectEqualStrings("alpha\nbetagamma", runtime.edit_state.input.items);
    try std.testing.expectEqual(@as(usize, "alpha\nbeta".len), runtime.edit_state.cursor);
    try std.testing.expectEqualStrings("\n", runtime.kill_ring.text.items);
}

test "deleteToLineStart at non-first line start joins and keeps adjacent entities" {
    const alloc = std.testing.allocator;
    var runtime = InputRuntime{};
    defer runtime.deinit(alloc);
    var images: ImageBlocks = .empty;
    defer deinitImageBlocksForTest(&images, alloc);

    try runtime.edit_state.input.appendSlice(alloc, "[Pasted text #7, 1 line]\n[Image #8]");
    try appendPastedBlockForTest(&runtime, alloc, 7, "pasted");
    try appendImageBlockForTest(&runtime, &images, alloc, 8);
    runtime.edit_state.cursor = "[Pasted text #7, 1 line]\n".len;

    try std.testing.expect(try runtime.killRingState(&images).delete(alloc, .line_start));
    try std.testing.expectEqualStrings("[Pasted text #7, 1 line][Image #8]", runtime.edit_state.input.items);
    try std.testing.expectEqual(@as(usize, "[Pasted text #7, 1 line]".len), runtime.edit_state.cursor);
    try std.testing.expectEqualStrings("\n", runtime.kill_ring.text.items);
    try std.testing.expectEqual(@as(usize, 1), runtime.entities.pasted_blocks.items.len);
    try std.testing.expectEqual(@as(usize, 1), images.items.len);
    try std.testing.expectEqual(@as(usize, 1), runtime.entities.image_tokens.items.len);
    try std.testing.expectEqual(
        @as(usize, "[Pasted text #7, 1 line]".len),
        runtime.entities.image_tokens.items[0].span.raw_start,
    );
}

test "line deletion preserves newline ownership and utf8 outside the range" {
    const alloc = std.testing.allocator;

    {
        var runtime = InputRuntime{};
        defer runtime.deinit(alloc);
        try runtime.edit_state.input.appendSlice(alloc, "alpha\nbeta\ngamma");
        runtime.edit_state.cursor = "alpha\nbeta".len;
        try std.testing.expect(try runtime.killRingState(null).delete(alloc, .line_start));
        try std.testing.expectEqualStrings("alpha\n\ngamma", runtime.edit_state.input.items);
        try std.testing.expectEqual(@as(usize, "alpha\n".len), runtime.edit_state.cursor);
    }

    {
        var runtime = InputRuntime{};
        defer runtime.deinit(alloc);
        try runtime.edit_state.input.appendSlice(alloc, "alpha\nbeta\ngamma");
        runtime.edit_state.cursor = "alpha\n".len;
        try std.testing.expect(try runtime.killRingState(null).delete(alloc, .line_end));
        try std.testing.expectEqualStrings("alpha\n\ngamma", runtime.edit_state.input.items);
        try std.testing.expectEqual(@as(usize, "alpha\n".len), runtime.edit_state.cursor);
    }

    {
        var runtime = InputRuntime{};
        defer runtime.deinit(alloc);
        try runtime.edit_state.input.appendSlice(alloc, "écho\nnaïve😀\n尾");
        runtime.edit_state.cursor = "écho\nnaïve".len;
        try std.testing.expect(try runtime.killRingState(null).delete(alloc, .line_start));
        try std.testing.expectEqualStrings("écho\n😀\n尾", runtime.edit_state.input.items);
    }
}

test "line deletion no-op preserves input state and metadata" {
    const alloc = std.testing.allocator;
    var runtime = InputRuntime{};
    defer runtime.deinit(alloc);
    var images: ImageBlocks = .empty;
    defer deinitImageBlocksForTest(&images, alloc);

    try primeComposerHistoryDraftForTest(&runtime, alloc, "draft");
    try runtime.textReplacementState().replace(alloc, "alpha\n[Pasted text #7, 1 line]\n[Image #8]");
    runtime.edit_state.cursor = 0;
    try runtime.kill_ring.text.appendSlice(alloc, "existing kill");
    try appendPastedBlockForTest(&runtime, alloc, 7, "pasted");
    try appendImageBlockForTest(&runtime, &images, alloc, 8);
    runtime.picker.draft.effort_highlight = .auto;
    runtime.picker.draft.speed_highlight = "fast";
    runtime.picker.draft.slash_completion_index = 4;
    try runtime.picker.highlightModel(alloc, "a/model");
    runtime.picker.draft.file_completion_index = 6;
    try std.testing.expect(!try runtime.killRingState(&images).delete(alloc, .line_start));
    try std.testing.expectEqualStrings("alpha\n[Pasted text #7, 1 line]\n[Image #8]", runtime.edit_state.input.items);
    try std.testing.expectEqualStrings("existing kill", runtime.kill_ring.text.items);
    try std.testing.expectEqual(@as(usize, 1), runtime.entities.pasted_blocks.items.len);
    try std.testing.expectEqual(@as(usize, 1), images.items.len);
    try std.testing.expect(runtime.picker.draft.effort_highlight != null);
    try std.testing.expectEqual(@as(usize, 4), runtime.picker.draft.slash_completion_index);
    try std.testing.expect(runtime.picker.modelHighlight() != null);
    try std.testing.expectEqual(@as(usize, 6), runtime.picker.draft.file_completion_index);
    try std.testing.expectEqual(@as(?usize, 0), runtime.composer_history.activeIndex());
    try std.testing.expectEqualStrings("draft", runtime.composer_history.draftText().?);
}

test "line deletion on empty logical lines stops only at input boundaries and clamps an oversized cursor" {
    const alloc = std.testing.allocator;

    {
        var runtime = InputRuntime{};
        defer runtime.deinit(alloc);
        try runtime.kill_ring.text.appendSlice(alloc, "existing kill");
        try std.testing.expect(!try runtime.killRingState(null).delete(alloc, .line_start));
        try std.testing.expect(!try runtime.killRingState(null).delete(alloc, .line_end));
        try std.testing.expectEqualStrings("", runtime.edit_state.input.items);
        try std.testing.expectEqualStrings("existing kill", runtime.kill_ring.text.items);
    }

    {
        var runtime = InputRuntime{};
        defer runtime.deinit(alloc);
        try runtime.edit_state.input.appendSlice(alloc, "alpha\n");
        try runtime.kill_ring.text.appendSlice(alloc, "existing kill");
        runtime.edit_state.cursor = "alpha\n".len;
        try std.testing.expect(!try runtime.killRingState(null).delete(alloc, .line_end));
        try std.testing.expectEqualStrings("existing kill", runtime.kill_ring.text.items);
        try std.testing.expect(try runtime.killRingState(null).delete(alloc, .line_start));
        try std.testing.expectEqualStrings("alpha", runtime.edit_state.input.items);
        try std.testing.expectEqual(@as(usize, "alpha".len), runtime.edit_state.cursor);
        try std.testing.expectEqualStrings("\n", runtime.kill_ring.text.items);
    }

    var runtime = InputRuntime{};
    defer runtime.deinit(alloc);
    try runtime.edit_state.input.appendSlice(alloc, "alpha");
    runtime.edit_state.cursor = 99;
    try std.testing.expect(try runtime.killRingState(null).delete(alloc, .line_start));
    try std.testing.expectEqualStrings("", runtime.edit_state.input.items);
    try std.testing.expectEqual(@as(usize, 0), runtime.edit_state.cursor);
}

test "successful line deletion resets picker state and preserves history draft" {
    const alloc = std.testing.allocator;
    var runtime = InputRuntime{};
    defer runtime.deinit(alloc);

    try primeComposerHistoryDraftForTest(&runtime, alloc, "draft");
    try runtime.textReplacementState().replace(alloc, "alpha\nleftMIDright\ngamma");
    runtime.edit_state.cursor = "alpha\nleftMID".len;
    runtime.picker.draft.effort_highlight = .auto;
    runtime.picker.draft.speed_highlight = "fast";
    runtime.picker.draft.file_completion_index = 6;
    try std.testing.expect(try runtime.killRingState(null).delete(alloc, .line_start));
    try std.testing.expect(runtime.picker.draft.effort_highlight == null);
    try std.testing.expectEqual(@as(usize, 0), runtime.picker.draft.file_completion_index);
    try std.testing.expectEqual(@as(?usize, 0), runtime.composer_history.activeIndex());
    try std.testing.expectEqualStrings("draft", runtime.composer_history.draftText().?);
}

test "registered placeholders expand line deletion atomically and drop matching metadata" {
    const alloc = std.testing.allocator;

    {
        var runtime = InputRuntime{};
        defer runtime.deinit(alloc);
        try runtime.edit_state.input.appendSlice(alloc, "alpha\npre[Pasted text #7, 1 line]post\ngamma");
        try appendPastedBlockForTest(&runtime, alloc, 7, "pasted");
        runtime.edit_state.cursor = "alpha\npre[Pasted text #7".len;

        try std.testing.expect(try runtime.killRingState(null).delete(alloc, .line_start));
        try std.testing.expectEqualStrings("alpha\npost\ngamma", runtime.edit_state.input.items);
        try std.testing.expectEqualStrings("prepasted", runtime.kill_ring.text.items);
        try std.testing.expectEqual(@as(usize, 0), runtime.entities.pasted_blocks.items.len);
        try std.testing.expectEqual(
            kill_ring.YankResult{ .inserted = 0 },
            try runtime.killRingState(null).yank(alloc, 1, 4096),
        );
        try std.testing.expectEqualStrings("alpha\nprepastedpost\ngamma", runtime.edit_state.input.items);
    }

    {
        var runtime = InputRuntime{};
        defer runtime.deinit(alloc);
        var images: ImageBlocks = .empty;
        defer deinitImageBlocksForTest(&images, alloc);
        try runtime.edit_state.input.appendSlice(alloc, "alpha\npre[Image #8]post\ngamma");
        try appendImageBlockForTest(&runtime, &images, alloc, 8);
        runtime.edit_state.cursor = "alpha\npre[Image".len;

        try std.testing.expect(try runtime.killRingState(&images).delete(alloc, .line_end));
        try std.testing.expectEqualStrings("alpha\npre\ngamma", runtime.edit_state.input.items);
        try std.testing.expectEqualStrings("[Image #8]post", runtime.kill_ring.text.items);
        try std.testing.expectEqual(@as(usize, 0), images.items.len);
    }
}

test "same-id surviving placeholder preserves backing metadata" {
    const alloc = std.testing.allocator;
    var runtime = InputRuntime{};
    defer runtime.deinit(alloc);

    try runtime.edit_state.input.appendSlice(alloc, "[Pasted text #7, 1 line]\n[Pasted text #7, 1 line]");
    try appendPastedBlockForTest(&runtime, alloc, 7, "pasted");
    runtime.entities.pasted_blocks.items[0].span = .{
        .raw_start = "[Pasted text #7, 1 line]\n".len,
        .raw_end = "[Pasted text #7, 1 line]\n[Pasted text #7, 1 line]".len,
    };
    runtime.edit_state.cursor = "[Pasted text #7, 1 line]".len;

    try std.testing.expect(try runtime.killRingState(null).delete(alloc, .line_start));
    try std.testing.expectEqualStrings("\n[Pasted text #7, 1 line]", runtime.edit_state.input.items);
    try std.testing.expectEqual(@as(usize, 1), runtime.entities.pasted_blocks.items.len);
}

test "unregistered and truncated placeholder lookalikes remain ordinary text" {
    const alloc = std.testing.allocator;

    {
        var runtime = InputRuntime{};
        defer runtime.deinit(alloc);
        try runtime.edit_state.input.appendSlice(alloc, "pre[Pasted text #99, 1 line]post");
        runtime.edit_state.cursor = "pre[Pasted text #99".len;
        try std.testing.expect(try runtime.killRingState(null).delete(alloc, .line_start));
        try std.testing.expectEqualStrings(", 1 line]post", runtime.edit_state.input.items);
    }

    {
        var runtime = InputRuntime{};
        defer runtime.deinit(alloc);
        try runtime.edit_state.input.appendSlice(alloc, "pre[Pasted text #7, 2 lin");
        try appendPastedBlockForTest(&runtime, alloc, 7, "pasted");
        runtime.edit_state.cursor = runtime.edit_state.input.items.len;
        try std.testing.expect(try runtime.killRingState(null).delete(alloc, .line_start));
        try std.testing.expectEqualStrings("", runtime.edit_state.input.items);
        try std.testing.expectEqual(@as(usize, 1), runtime.entities.pasted_blocks.items.len);
    }
}

test "image lookalikes and truncated tokens remain ordinary text" {
    const alloc = std.testing.allocator;
    var runtime = InputRuntime{};
    defer runtime.deinit(alloc);
    var images: ImageBlocks = .empty;
    defer deinitImageBlocksForTest(&images, alloc);

    try runtime.edit_state.input.appendSlice(alloc, "pre[Image #99]post\npre[Image #7\npre[Image #999999999999999999999999999999999999999999]post");
    try appendImageBlockForTest(&runtime, &images, alloc, 7);
    runtime.edit_state.cursor = "pre[Image #99".len;
    try std.testing.expect(try runtime.killRingState(&images).delete(alloc, .line_start));
    try std.testing.expectEqualStrings("]post\npre[Image #7\npre[Image #999999999999999999999999999999999999999999]post", runtime.edit_state.input.items);
    try std.testing.expectEqual(@as(usize, 1), images.items.len);

    runtime.edit_state.cursor = "]post\npre[Image #7".len;
    try std.testing.expect(try runtime.killRingState(&images).delete(alloc, .line_start));
    try std.testing.expectEqual(@as(usize, 1), images.items.len);
}

test "placeholder boundary touching does not expand the deletion range" {
    const alloc = std.testing.allocator;

    {
        var runtime = InputRuntime{};
        defer runtime.deinit(alloc);
        const token = "[Pasted text #7, 1 line]";
        try runtime.edit_state.input.appendSlice(alloc, "pre" ++ token ++ "post");
        try appendPastedBlockForTest(&runtime, alloc, 7, "pasted");
        runtime.edit_state.cursor = "pre".len;
        try std.testing.expect(try runtime.killRingState(null).delete(alloc, .line_start));
        try std.testing.expectEqualStrings(token ++ "post", runtime.edit_state.input.items);
        try std.testing.expectEqual(@as(usize, 1), runtime.entities.pasted_blocks.items.len);
    }

    {
        var runtime = InputRuntime{};
        defer runtime.deinit(alloc);
        const token = "[Pasted text #7, 1 line]";
        try runtime.edit_state.input.appendSlice(alloc, "pre" ++ token ++ "post");
        try appendPastedBlockForTest(&runtime, alloc, 7, "pasted");
        runtime.edit_state.cursor = ("pre" ++ token).len;
        try std.testing.expect(try runtime.killRingState(null).delete(alloc, .line_end));
        try std.testing.expectEqualStrings("pre" ++ token, runtime.edit_state.input.items);
        try std.testing.expectEqual(@as(usize, 1), runtime.entities.pasted_blocks.items.len);
    }
}

test "same-id surviving image placeholder preserves backing metadata" {
    const alloc = std.testing.allocator;
    var runtime = InputRuntime{};
    defer runtime.deinit(alloc);
    var images: ImageBlocks = .empty;
    defer deinitImageBlocksForTest(&images, alloc);

    try runtime.edit_state.input.appendSlice(alloc, "[Image #7]\n[Image #7]");
    try appendImageBlockForTest(&runtime, &images, alloc, 7);
    runtime.entities.image_tokens.items[0].span = .{
        .raw_start = "[Image #7]\n".len,
        .raw_end = "[Image #7]\n[Image #7]".len,
    };
    runtime.edit_state.cursor = "[Image #7]".len;

    try std.testing.expect(try runtime.killRingState(&images).delete(alloc, .line_start));
    try std.testing.expectEqualStrings("\n[Image #7]", runtime.edit_state.input.items);
    try std.testing.expectEqual(@as(usize, 1), images.items.len);
}

test "registered pasted placeholder crossing a newline makes line deletion a no-op" {
    const alloc = std.testing.allocator;
    var runtime = InputRuntime{};
    defer runtime.deinit(alloc);

    try runtime.edit_state.input.appendSlice(alloc, "pre[Pasted text #7,\n1 line]post");
    try runtime.entities.pasted_blocks.append(alloc, .{
        .id = 7,
        .text = try alloc.dupe(u8, "pasted"),
        .line_count = 1,
        .span = .{
            .raw_start = "pre".len,
            .raw_end = "pre[Pasted text #7,\n1 line]".len,
        },
    });
    try runtime.kill_ring.text.appendSlice(alloc, "existing kill");
    runtime.edit_state.cursor = "pre".len;

    try std.testing.expect(!try runtime.killRingState(null).delete(alloc, .line_end));
    try std.testing.expectEqualStrings("pre[Pasted text #7,\n1 line]post", runtime.edit_state.input.items);
    try std.testing.expectEqualStrings("existing kill", runtime.kill_ring.text.items);
    try std.testing.expectEqual(@as(usize, 1), runtime.entities.pasted_blocks.items.len);
}

test "ordinary line deletion does not scan or remove orphan backing records" {
    const alloc = std.testing.allocator;
    var runtime = InputRuntime{};
    defer runtime.deinit(alloc);

    try runtime.edit_state.input.appendSlice(alloc, "alpha\nleftMIDright\ngamma");
    runtime.edit_state.cursor = "alpha\nleftMID".len;
    for (0..1024) |id| try appendPastedBlockForTest(&runtime, alloc, id + 1, "x");

    try std.testing.expect(try runtime.killRingState(null).delete(alloc, .line_start));
    try std.testing.expectEqual(@as(usize, 1024), runtime.entities.pasted_blocks.items.len);
}

test "line deletion removes one same-id backing and preserves unrelated image records" {
    const alloc = std.testing.allocator;
    var runtime = InputRuntime{};
    defer runtime.deinit(alloc);
    var images: ImageBlocks = .empty;
    defer deinitImageBlocksForTest(&images, alloc);

    try runtime.edit_state.input.appendSlice(alloc, "[Pasted text #7, 1 line][Pasted text #7, 1 line][Image #9]");
    try appendPastedBlockForTest(&runtime, alloc, 7, "pasted");
    for (0..1024) |id| try appendImageBlockForTest(&runtime, &images, alloc, id + 100);
    try appendImageBlockForTest(&runtime, &images, alloc, 9);
    runtime.edit_state.cursor = runtime.edit_state.input.items.len;

    try std.testing.expect(try runtime.killRingState(&images).delete(alloc, .line_start));
    try std.testing.expectEqual(@as(usize, 0), runtime.entities.pasted_blocks.items.len);
    try std.testing.expectEqual(@as(usize, 1024), images.items.len);
    for (images.items) |image| {
        try std.testing.expect(image.id != 9);
    }
}

test "known-id pasted scans reject dense different-id prefixes" {
    const alloc = std.testing.allocator;
    var runtime = InputRuntime{};
    defer runtime.deinit(alloc);

    try runtime.edit_state.input.appendSlice(alloc, "[Pasted text #7, 1 line]");
    for (0..128) |suffix| {
        var buf: [96]u8 = undefined;
        const lookalike = try std.mem.print(&buf, "[Pasted text #7{d}, nested ", .{suffix});
        try runtime.edit_state.input.appendSlice(alloc, lookalike);
    }
    try runtime.edit_state.input.append(alloc, ']');
    try appendPastedBlockForTest(&runtime, alloc, 7, "pasted");
    runtime.edit_state.cursor = runtime.edit_state.input.items.len;

    try std.testing.expect(try runtime.killRingState(null).delete(alloc, .line_start));
    try std.testing.expectEqual(@as(usize, 0), runtime.entities.pasted_blocks.items.len);
}

test "atomic line deletion trace logs dropped backing without sensitive contents" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const trace_path = try std.Io.Dir.path.join(alloc, &.{ root, "line-delete-trace.log" });
    defer alloc.free(trace_path);

    debug_trace.resetForTest();
    defer debug_trace.resetForTest();
    try debug_trace.configureForTestWithScopes(alloc, trace_path, "input");

    var runtime = InputRuntime{};
    defer runtime.deinit(alloc);
    var images: ImageBlocks = .empty;
    defer deinitImageBlocksForTest(&images, alloc);
    try runtime.edit_state.input.appendSlice(alloc, "[Pasted text #7, 1 line][Image #8]");
    try appendPastedBlockForTest(&runtime, alloc, 7, "secret pasted content");
    try appendImageBlockForTest(&runtime, &images, alloc, 8);
    runtime.edit_state.cursor = runtime.edit_state.input.items.len;

    try std.testing.expect(try runtime.killRingState(&images).delete(alloc, .line_start));
    debug_trace.shutdown();

    const trace = try readTraceFileForTest(alloc, trace_path);
    defer alloc.free(trace);
    try std.testing.expect(std.mem.find(u8, trace, "placeholder backing dropped kind=paste id=7 backing_bytes=21 reason=atomic_line_delete") != null);
    try std.testing.expect(std.mem.find(u8, trace, "placeholder backing dropped kind=image id=8 reason=atomic_line_delete") != null);
    try std.testing.expect(std.mem.find(u8, trace, "secret pasted content") == null);
    try std.testing.expect(std.mem.find(u8, trace, "/tmp/8.png") == null);
    try std.testing.expect(std.mem.find(u8, trace, "image/png") == null);
}

test "atomic line deletion trace logs a same-id backing once and skips survivors" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const trace_path = try std.Io.Dir.path.join(alloc, &.{ root, "line-delete-dedup-trace.log" });
    defer alloc.free(trace_path);

    debug_trace.resetForTest();
    defer debug_trace.resetForTest();
    try debug_trace.configureForTestWithScopes(alloc, trace_path, "input");

    {
        var runtime = InputRuntime{};
        defer runtime.deinit(alloc);
        try runtime.edit_state.input.appendSlice(alloc, "[Pasted text #7, 1 line][Pasted text #7, 1 line]");
        try appendPastedBlockForTest(&runtime, alloc, 7, "pasted");
        runtime.edit_state.cursor = runtime.edit_state.input.items.len;
        try std.testing.expect(try runtime.killRingState(null).delete(alloc, .line_start));
    }

    {
        var runtime = InputRuntime{};
        defer runtime.deinit(alloc);
        try runtime.edit_state.input.appendSlice(alloc, "[Pasted text #8, 1 line]\n[Pasted text #8, 1 line]");
        try appendPastedBlockForTest(&runtime, alloc, 8, "pasted");
        runtime.entities.pasted_blocks.items[0].span = .{
            .raw_start = "[Pasted text #8, 1 line]\n".len,
            .raw_end = "[Pasted text #8, 1 line]\n[Pasted text #8, 1 line]".len,
        };
        runtime.edit_state.cursor = "[Pasted text #8, 1 line]".len;
        try std.testing.expect(try runtime.killRingState(null).delete(alloc, .line_start));
    }

    debug_trace.shutdown();
    const trace = try readTraceFileForTest(alloc, trace_path);
    defer alloc.free(trace);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, trace, "placeholder backing dropped kind=paste id=7"));
    try std.testing.expect(std.mem.find(u8, trace, "placeholder backing dropped kind=paste id=8") == null);
}

test "input escape parser preserves existing tilde-terminated function keys" {
    const cases = [_]struct { code: []const u8, action: InputEscapeAction }{
        .{ .code = "1", .action = .home },
        .{ .code = "3", .action = .delete_next },
        .{ .code = "4", .action = .end },
        .{ .code = "7", .action = .home },
        .{ .code = "8", .action = .end },
    };

    for (cases) |case| {
        var stage: u8 = 1;
        var param: u16 = 0;
        var param2: u16 = 0;
        try std.testing.expectEqual(@as(?InputEscapeAction, null), consumeInputEscapeByte(&stage, &param, &param2, '['));
        for (case.code) |b| {
            try std.testing.expectEqual(@as(?InputEscapeAction, null), consumeInputEscapeByte(&stage, &param, &param2, b));
        }
        try std.testing.expectEqual(@as(?InputEscapeAction, case.action), consumeInputEscapeByte(&stage, &param, &param2, '~'));
        try std.testing.expectEqual(@as(u8, 0), stage);
    }
}

test "composer insertion inserts at cursor and advances" {
    var runtime = InputRuntime{};
    defer runtime.deinit(std.testing.allocator);

    try runtime.insertionState().insertSlice(std.testing.allocator, "abc");
    try std.testing.expectEqualStrings("abc", runtime.edit_state.input.items);
    try std.testing.expectEqual(@as(usize, 3), runtime.edit_state.cursor);

    runtime.edit_state.cursor = 2;
    try runtime.insertionState().insertSlice(std.testing.allocator, "xy");
    try std.testing.expectEqualStrings("abxyc", runtime.edit_state.input.items);
    try std.testing.expectEqual(@as(usize, 4), runtime.edit_state.cursor);
}

test "input escape parser handles cmd+arrow as home/end" {
    // ESC[1;9D — Cmd+Left (modifier 9=super+1)
    var stage: u8 = 1;
    var param: u16 = 0;
    var param2: u16 = 0;
    try std.testing.expectEqual(@as(?InputEscapeAction, null), consumeInputEscapeByte(&stage, &param, &param2, '['));
    try std.testing.expectEqual(@as(?InputEscapeAction, null), consumeInputEscapeByte(&stage, &param, &param2, '1'));
    try std.testing.expectEqual(@as(?InputEscapeAction, null), consumeInputEscapeByte(&stage, &param, &param2, ';'));
    try std.testing.expectEqual(@as(?InputEscapeAction, null), consumeInputEscapeByte(&stage, &param, &param2, '9'));
    try std.testing.expectEqual(@as(?InputEscapeAction, moveEscape(.line_start, false)), consumeInputEscapeByte(&stage, &param, &param2, 'D'));
    try std.testing.expectEqual(@as(u8, 0), stage);

    // ESC[1;9C — Cmd+Right
    stage = 1;
    param = 0;
    param2 = 0;
    try std.testing.expectEqual(@as(?InputEscapeAction, null), consumeInputEscapeByte(&stage, &param, &param2, '['));
    try std.testing.expectEqual(@as(?InputEscapeAction, null), consumeInputEscapeByte(&stage, &param, &param2, '1'));
    try std.testing.expectEqual(@as(?InputEscapeAction, null), consumeInputEscapeByte(&stage, &param, &param2, ';'));
    try std.testing.expectEqual(@as(?InputEscapeAction, null), consumeInputEscapeByte(&stage, &param, &param2, '9'));
    try std.testing.expectEqual(@as(?InputEscapeAction, moveEscape(.line_end, false)), consumeInputEscapeByte(&stage, &param, &param2, 'C'));
    try std.testing.expectEqual(@as(u8, 0), stage);

    // ESC[1;9A — Cmd+Up
    stage = 1;
    param = 0;
    param2 = 0;
    try std.testing.expectEqual(@as(?InputEscapeAction, null), consumeInputEscapeByte(&stage, &param, &param2, '['));
    try std.testing.expectEqual(@as(?InputEscapeAction, null), consumeInputEscapeByte(&stage, &param, &param2, '1'));
    try std.testing.expectEqual(@as(?InputEscapeAction, null), consumeInputEscapeByte(&stage, &param, &param2, ';'));
    try std.testing.expectEqual(@as(?InputEscapeAction, null), consumeInputEscapeByte(&stage, &param, &param2, '9'));
    try std.testing.expectEqual(@as(?InputEscapeAction, moveEscape(.draft_start, false)), consumeInputEscapeByte(&stage, &param, &param2, 'A'));
    try std.testing.expectEqual(@as(u8, 0), stage);

    // ESC[1;9B — Cmd+Down
    stage = 1;
    param = 0;
    param2 = 0;
    try std.testing.expectEqual(@as(?InputEscapeAction, null), consumeInputEscapeByte(&stage, &param, &param2, '['));
    try std.testing.expectEqual(@as(?InputEscapeAction, null), consumeInputEscapeByte(&stage, &param, &param2, '1'));
    try std.testing.expectEqual(@as(?InputEscapeAction, null), consumeInputEscapeByte(&stage, &param, &param2, ';'));
    try std.testing.expectEqual(@as(?InputEscapeAction, null), consumeInputEscapeByte(&stage, &param, &param2, '9'));
    try std.testing.expectEqual(@as(?InputEscapeAction, moveEscape(.draft_end, false)), consumeInputEscapeByte(&stage, &param, &param2, 'B'));
    try std.testing.expectEqual(@as(u8, 0), stage);
}

test "input escape parser treats ctrl+enter as ordinary submit" {
    // ESC[13;5u is Kitty's Ctrl+Enter encoding.
    var stage: u8 = 1;
    var param: u16 = 0;
    var param2: u16 = 0;
    try std.testing.expectEqual(@as(?InputEscapeAction, null), consumeInputEscapeByte(&stage, &param, &param2, '['));
    try std.testing.expectEqual(@as(?InputEscapeAction, null), consumeInputEscapeByte(&stage, &param, &param2, '1'));
    try std.testing.expectEqual(@as(?InputEscapeAction, null), consumeInputEscapeByte(&stage, &param, &param2, '3'));
    try std.testing.expectEqual(@as(?InputEscapeAction, null), consumeInputEscapeByte(&stage, &param, &param2, ';'));
    try std.testing.expectEqual(@as(?InputEscapeAction, null), consumeInputEscapeByte(&stage, &param, &param2, '5'));
    try std.testing.expectEqual(@as(?InputEscapeAction, .{ .remapped_byte = '\r' }), consumeInputEscapeByte(&stage, &param, &param2, 'u'));
    try std.testing.expectEqual(@as(u8, 0), stage);
}

test "input escape parser handles cmd+r as all-session resume picker" {
    // ESC[114;9u - Kitty protocol for Cmd+R (keycode 'r'=114, modifier 9=super+1)
    var stage: u8 = 1;
    var param: u16 = 0;
    var param2: u16 = 0;
    try std.testing.expectEqual(@as(?InputEscapeAction, null), consumeInputEscapeByte(&stage, &param, &param2, '['));
    try std.testing.expectEqual(@as(?InputEscapeAction, null), consumeInputEscapeByte(&stage, &param, &param2, '1'));
    try std.testing.expectEqual(@as(?InputEscapeAction, null), consumeInputEscapeByte(&stage, &param, &param2, '1'));
    try std.testing.expectEqual(@as(?InputEscapeAction, null), consumeInputEscapeByte(&stage, &param, &param2, '4'));
    try std.testing.expectEqual(@as(?InputEscapeAction, null), consumeInputEscapeByte(&stage, &param, &param2, ';'));
    try std.testing.expectEqual(@as(?InputEscapeAction, null), consumeInputEscapeByte(&stage, &param, &param2, '9'));
    try std.testing.expectEqual(@as(?InputEscapeAction, .open_all_sessions), consumeInputEscapeByte(&stage, &param, &param2, 'u'));
    try std.testing.expectEqual(@as(u8, 0), stage);
}

test "input escape parser handles ctrl+a/ctrl+e via kitty protocol" {
    // ESC[97;5u is Kitty's Ctrl+A encoding.
    var stage: u8 = 1;
    var param: u16 = 0;
    var param2: u16 = 0;
    try std.testing.expectEqual(@as(?InputEscapeAction, null), consumeInputEscapeByte(&stage, &param, &param2, '['));
    try std.testing.expectEqual(@as(?InputEscapeAction, null), consumeInputEscapeByte(&stage, &param, &param2, '9'));
    try std.testing.expectEqual(@as(?InputEscapeAction, null), consumeInputEscapeByte(&stage, &param, &param2, '7'));
    try std.testing.expectEqual(@as(?InputEscapeAction, null), consumeInputEscapeByte(&stage, &param, &param2, ';'));
    try std.testing.expectEqual(@as(?InputEscapeAction, null), consumeInputEscapeByte(&stage, &param, &param2, '5'));
    const ctrl_a = consumeInputEscapeByte(&stage, &param, &param2, 'u');
    try std.testing.expectEqual(@as(?InputEscapeAction, .{ .remapped_byte = 1 }), ctrl_a);
    try std.testing.expectEqual(@as(u8, 0), stage);

    // ESC[101;5u is Kitty's Ctrl+E encoding.
    stage = 1;
    param = 0;
    param2 = 0;
    try std.testing.expectEqual(@as(?InputEscapeAction, null), consumeInputEscapeByte(&stage, &param, &param2, '['));
    try std.testing.expectEqual(@as(?InputEscapeAction, null), consumeInputEscapeByte(&stage, &param, &param2, '1'));
    try std.testing.expectEqual(@as(?InputEscapeAction, null), consumeInputEscapeByte(&stage, &param, &param2, '0'));
    try std.testing.expectEqual(@as(?InputEscapeAction, null), consumeInputEscapeByte(&stage, &param, &param2, '1'));
    try std.testing.expectEqual(@as(?InputEscapeAction, null), consumeInputEscapeByte(&stage, &param, &param2, ';'));
    try std.testing.expectEqual(@as(?InputEscapeAction, null), consumeInputEscapeByte(&stage, &param, &param2, '5'));
    const ctrl_e = consumeInputEscapeByte(&stage, &param, &param2, 'u');
    try std.testing.expectEqual(@as(?InputEscapeAction, .{ .remapped_byte = 5 }), ctrl_e);
    try std.testing.expectEqual(@as(u8, 0), stage);
}

test "input escape parser handles ctrl+arrow as word jump" {
    // ESC[1;5D — Ctrl+Left
    var stage: u8 = 1;
    var param: u16 = 0;
    var param2: u16 = 0;
    try std.testing.expectEqual(@as(?InputEscapeAction, null), consumeInputEscapeByte(&stage, &param, &param2, '['));
    try std.testing.expectEqual(@as(?InputEscapeAction, null), consumeInputEscapeByte(&stage, &param, &param2, '1'));
    try std.testing.expectEqual(@as(?InputEscapeAction, null), consumeInputEscapeByte(&stage, &param, &param2, ';'));
    try std.testing.expectEqual(@as(?InputEscapeAction, null), consumeInputEscapeByte(&stage, &param, &param2, '5'));
    try std.testing.expectEqual(@as(?InputEscapeAction, moveEscape(.word_left, false)), consumeInputEscapeByte(&stage, &param, &param2, 'D'));
    try std.testing.expectEqual(@as(u8, 0), stage);

    // ESC[1;5C — Ctrl+Right
    stage = 1;
    param = 0;
    param2 = 0;
    try std.testing.expectEqual(@as(?InputEscapeAction, null), consumeInputEscapeByte(&stage, &param, &param2, '['));
    try std.testing.expectEqual(@as(?InputEscapeAction, null), consumeInputEscapeByte(&stage, &param, &param2, '1'));
    try std.testing.expectEqual(@as(?InputEscapeAction, null), consumeInputEscapeByte(&stage, &param, &param2, ';'));
    try std.testing.expectEqual(@as(?InputEscapeAction, null), consumeInputEscapeByte(&stage, &param, &param2, '5'));
    try std.testing.expectEqual(@as(?InputEscapeAction, moveEscape(.word_right, false)), consumeInputEscapeByte(&stage, &param, &param2, 'C'));
    try std.testing.expectEqual(@as(u8, 0), stage);
}

test "resetEscapeDecoder zeroes only terminal decoder state" {
    var input: InputRuntime = .{};
    input.gestures = gesture_state.pressCtrlCExit(input.gestures, 123).next;
    input.gestures = gesture_state.pressEscapeClear(input.gestures, 456).next;

    var terminal: Runtime = .{};
    terminal.terminal_action_decoder.stage = 2;
    terminal.terminal_action_decoder.param = 200;
    terminal.terminal_action_decoder.param2 = 1;
    terminal.terminal_action_decoder.started_ms = 99;
    terminal.terminal_action_decoder.cancel_pending = true;
    try std.testing.expect(terminal.hasPendingTerminalInput());
    terminal.resetEscapeDecoder();
    try std.testing.expectEqual(@as(u8, 0), terminal.terminal_action_decoder.stage);
    try std.testing.expectEqual(@as(u16, 0), terminal.terminal_action_decoder.param);
    try std.testing.expectEqual(@as(u16, 0), terminal.terminal_action_decoder.param2);
    try std.testing.expectEqual(@as(i64, 0), terminal.terminal_action_decoder.started_ms);
    try std.testing.expect(!terminal.terminal_action_decoder.cancel_pending);
    try std.testing.expect(!terminal.hasPendingTerminalInput());
    try std.testing.expect(input.gestures.ctrlCExitArmed());
    try std.testing.expect(input.gestures.escapeClearArmed());
}

test "per-byte decoder provenance property: untrusted bytes never produce approval or question actions while trusted keys and pastes stay intact" {
    const drainAndCheck = struct {
        fn run(
            rt: *Runtime,
            first: input_action.TerminalInputIngress,
            now_ms: i64,
            freeform: bool,
            require_all_untrusted: bool,
        ) !void {
            var ingress = first;
            var steps: usize = 0;
            while (true) {
                steps += 1;
                try std.testing.expect(steps <= 512);
                var next_byte: ?u8 = ingress.replay_byte_after_routing;
                var next_untrusted: bool = ingress.replay_byte_untrusted;
                if (ingress.event) |event| {
                    switch (event) {
                        .raw => |raw| {
                            if (require_all_untrusted) {
                                try std.testing.expect(raw.from_control_string_replay);
                            }
                            if (raw.from_control_string_replay) {
                                try std.testing.expect(raw.approval_action == null);
                                try std.testing.expect(raw.question_action == null);
                                try std.testing.expect(ingress.chord == null);
                            }
                        },
                        .action => |decoded| {
                            if (require_all_untrusted and decoded.action != .ignore) {
                                try std.testing.expect(decoded.from_control_string_replay);
                            }
                            if (decoded.from_control_string_replay) {
                                try std.testing.expect(decoded.approval_focused_edit == null);
                                try std.testing.expect(decoded.question_action == null);
                                try std.testing.expect(ingress.chord == null);
                            }
                            if (decoded.action == .remapped_byte) {
                                std.debug.assert(next_byte == null);
                                next_byte = decoded.action.remapped_byte;
                                next_untrusted = decoded.from_control_string_replay;
                            }
                        },
                        .paste_byte => {},
                    }
                }
                const replay_byte = next_byte orelse return;
                ingress = rt.decodeReplayedTerminalByte(replay_byte, .{
                    .now_ms = now_ms,
                    .paste_active = false,
                    .cancel_pending = false,
                    .question_freeform_selected = freeform,
                    .from_reply_hold = next_untrusted,
                });
            }
        }
    }.run;

    const untrusted_chunks = [_][]const u8{
        "\x1b[",
        "21;1R",
        "201;1R",
        "200;1R",
        "1",
        "2",
        "3",
        "y",
        "n",
        "\r",
        "\x1b[49u",
        "\x1b[13u",
        "\x1b[121u",
        "\x1b]11;123",
        "\x1bP123",
        "\x1b\x1b",
        "\x1b[M \x1b1",
        "\x1b[B",
        ";1R",
        "\x9b14;1R",
        "\x9b14;2R",
        "\x9b21;1R",
        "\x9b",
        "\x9d11;123",
        "\x90123",
    };
    const trusted_chunks = [_][]const u8{
        "1",
        "2",
        "3",
        "y",
        "n",
        "\r",
        "a",
        "0",
        "~",
        "\x1b",
        "\x1b[49u",
        "\x1b[200~",
        "\x1b[201~",
        "\x1b[B",
    };
    const time_steps = [_]i64{ 0, 5, 15, 35, 120, 450, 2_000 };

    // 1. Pure untrusted fuzz sweep: 256 seeded random sequences with random splits
    //    and quiet timeouts across LateMarker, AltStringReplay, CSI/Kitty/X10/double-Esc.
    var prng = std.Random.DefaultPrng.init(0x00319_7267_4242);
    const rand = prng.random();
    for (0..256) |trial| {
        var rt: Runtime = .{};
        var now_ms: i64 = 1_000;
        const freeform = (trial & 1) != 0;
        for (0..32) |_| {
            now_ms += time_steps[rand.uintLessThan(usize, time_steps.len)];
            if (rand.uintLessThan(u8, 4) == 0) {
                const flushed = rt.flushTerminalAction(now_ms, 30, false, false, false);
                try drainAndCheck(&rt, flushed, now_ms, freeform, true);
            }
            if (rand.uintLessThan(u8, 6) == 0) {
                const settled = rt.flushPendingControlString(now_ms, freeform, false);
                try drainAndCheck(&rt, settled, now_ms, freeform, true);
            }
            if (rand.uintLessThan(u8, 5) == 0) {
                const b = rand.uintLessThan(u8, 0x80);
                const ing = rt.decodeTerminalByte(b, .{
                    .now_ms = now_ms,
                    .paste_active = false,
                    .cancel_pending = false,
                    .question_freeform_selected = freeform,
                    .from_reply_hold = true,
                });
                try drainAndCheck(&rt, ing, now_ms, freeform, true);
            } else {
                const chunk = untrusted_chunks[rand.uintLessThan(usize, untrusted_chunks.len)];
                for (chunk) |b| {
                    const ing = rt.decodeTerminalByte(b, .{
                        .now_ms = now_ms,
                        .paste_active = false,
                        .cancel_pending = false,
                        .question_freeform_selected = freeform,
                        .from_reply_hold = true,
                    });
                    try drainAndCheck(&rt, ing, now_ms, freeform, true);
                }
            }
        }
        now_ms += 2_000;
        try drainAndCheck(&rt, rt.flushTerminalAction(now_ms, 30, false, false, false), now_ms, freeform, true);
    }

    // 2. Interleaved trusted + untrusted fuzz sweep: 256 trials checking that no
    //    untrusted emission ever gets approval/question enrichment or a chord.
    for (0..256) |trial| {
        var rt: Runtime = .{};
        var now_ms: i64 = 10_000;
        const freeform = (trial & 1) != 0;
        for (0..32) |_| {
            now_ms += time_steps[rand.uintLessThan(usize, time_steps.len)];
            if (rand.uintLessThan(u8, 4) == 0) {
                try drainAndCheck(&rt, rt.flushTerminalAction(now_ms, 30, false, false, false), now_ms, freeform, false);
            }
            const is_untrusted = rand.boolean();
            const chunk = if (is_untrusted)
                untrusted_chunks[rand.uintLessThan(usize, untrusted_chunks.len)]
            else
                trusted_chunks[rand.uintLessThan(usize, trusted_chunks.len)];
            for (chunk) |b| {
                const ing = rt.decodeTerminalByte(b, .{
                    .now_ms = now_ms,
                    .paste_active = false,
                    .cancel_pending = false,
                    .question_freeform_selected = freeform,
                    .from_reply_hold = is_untrusted,
                });
                try drainAndCheck(&rt, ing, now_ms, freeform, false);
            }
        }
        now_ms += 2_000;
        try drainAndCheck(&rt, rt.flushTerminalAction(now_ms, 30, false, false, false), now_ms, freeform, false);
    }

    // 3. Exact per-byte LateMarker interleaving:
    //    (a) untrusted '2' + trusted '1' -> '2' untrusted (no approval), '1' trusted (approves).
    //    (b) trusted '2' + untrusted '1' -> '2' trusted, '1' untrusted (no approval).
    {
        var rt: Runtime = .{};
        for ("\x1b[") |b| _ = rt.decodeTerminalByte(b, .{ .now_ms = 100, .paste_active = false, .cancel_pending = false, .from_reply_hold = true });
        _ = rt.flushTerminalAction(135, 30, false, false, false);
        const hold_2 = rt.decodeTerminalByte('2', .{ .now_ms = 140, .paste_active = false, .cancel_pending = false, .from_reply_hold = true });
        try std.testing.expect(hold_2.event == null);
        const give_2 = rt.decodeTerminalByte('1', .{ .now_ms = 141, .paste_active = false, .cancel_pending = false, .from_reply_hold = false });
        try std.testing.expectEqual(@as(u8, '2'), give_2.event.?.raw.byte);
        try std.testing.expect(give_2.event.?.raw.from_control_string_replay);
        try std.testing.expect(give_2.event.?.raw.approval_action == null);
        try std.testing.expectEqual(@as(?u8, '1'), give_2.replay_byte_after_routing);
        try std.testing.expect(!give_2.replay_byte_untrusted);
        const replayed_1 = rt.decodeReplayedTerminalByte('1', .{ .now_ms = 141, .paste_active = false, .cancel_pending = false, .from_reply_hold = give_2.replay_byte_untrusted });
        try std.testing.expectEqual(@as(u8, '1'), replayed_1.event.?.raw.byte);
        try std.testing.expect(!replayed_1.event.?.raw.from_control_string_replay);
        try std.testing.expect(replayed_1.event.?.raw.approval_action != null);
    }
    {
        var rt: Runtime = .{};
        for ("\x1b[") |b| _ = rt.decodeTerminalByte(b, .{ .now_ms = 100, .paste_active = false, .cancel_pending = false });
        _ = rt.flushTerminalAction(135, 30, false, false, false);
        _ = rt.decodeTerminalByte('2', .{ .now_ms = 140, .paste_active = false, .cancel_pending = false, .from_reply_hold = false });
        const give_2 = rt.decodeTerminalByte('1', .{ .now_ms = 141, .paste_active = false, .cancel_pending = false, .from_reply_hold = true });
        try std.testing.expectEqual(@as(u8, '2'), give_2.event.?.raw.byte);
        try std.testing.expect(!give_2.event.?.raw.from_control_string_replay);
        try std.testing.expect(give_2.event.?.raw.approval_action != null);
        try std.testing.expectEqual(@as(?u8, '1'), give_2.replay_byte_after_routing);
        try std.testing.expect(give_2.replay_byte_untrusted);
        const replayed_1 = rt.decodeReplayedTerminalByte('1', .{ .now_ms = 141, .paste_active = false, .cancel_pending = false, .from_reply_hold = give_2.replay_byte_untrusted });
        try std.testing.expectEqual(@as(u8, '1'), replayed_1.event.?.raw.byte);
        try std.testing.expect(replayed_1.event.?.raw.from_control_string_replay);
        try std.testing.expect(replayed_1.event.?.raw.approval_action == null);
    }

    // 4. Trusted single keys & bracketed paste invariance:
    //    every single trusted ASCII byte still maps identically, Kitty CSI-u
    //    remapped '1' still produces approval/question actions, and bracketed
    //    paste (`ESC[200~`) still produces `.paste_start` even when `ESC[200`
    //    was held/released by a cursor probe.
    for (0..0x80) |raw_u| {
        const b: u8 = @intCast(raw_u);
        if (b == 0x1b) continue;
        var rt: Runtime = .{};
        const ing = rt.decodeTerminalByte(b, .{ .now_ms = 500, .paste_active = false, .cancel_pending = false });
        if (ing.event) |ev| switch (ev) {
            .raw => |raw| {
                try std.testing.expect(!raw.from_control_string_replay);
                try std.testing.expectEqual(approvalActionFromRawByte(b), raw.approval_action);
                try std.testing.expectEqual(questionActionFromRawByte(b, false), raw.question_action);
            },
            .action => |dec| try std.testing.expect(!dec.from_control_string_replay),
            .paste_byte => {},
        };
    }
    {
        var rt: Runtime = .{};
        var last: input_action.TerminalInputIngress = .{};
        // Kitty CSI-u Ctrl+C (`ESC[99;5u`) decodes to `.remapped_byte = 3`.
        for ("\x1b[99;5u") |b| last = rt.decodeTerminalByte(b, .{ .now_ms = 600, .paste_active = false, .cancel_pending = false });
        try std.testing.expectEqual(input_action.Action{ .remapped_byte = 3 }, last.event.?.action.action);
        try std.testing.expect(!last.event.?.action.from_control_string_replay);
        try std.testing.expect(last.event.?.action.question_action != null);

        // Same Kitty CSI-u from an untrusted source must carry untrusted provenance
        // and strip question_action (and approval_action on recursive replay).
        for ("\x1b[99;5u") |b| last = rt.decodeTerminalByte(b, .{ .now_ms = 605, .paste_active = false, .cancel_pending = false, .from_reply_hold = true });
        try std.testing.expectEqual(input_action.Action{ .remapped_byte = 3 }, last.event.?.action.action);
        try std.testing.expect(last.event.?.action.from_control_string_replay);
        try std.testing.expect(last.event.?.action.question_action == null);
        const replayed = rt.decodeReplayedTerminalByte(3, .{ .now_ms = 605, .paste_active = false, .cancel_pending = false, .from_reply_hold = last.event.?.action.from_control_string_replay });
        try std.testing.expect(replayed.event.?.raw.from_control_string_replay);
        try std.testing.expect(replayed.event.?.raw.approval_action == null);
        try std.testing.expect(replayed.event.?.raw.question_action == null);

        // Bracketed paste whose `ESC[200` came through a cursor probe still decodes `.paste_start`.
        for ("\x1b[200") |b| _ = rt.decodeTerminalByte(b, .{ .now_ms = 610, .paste_active = false, .cancel_pending = false, .from_reply_hold = true });
        const paste = rt.decodeTerminalByte('~', .{ .now_ms = 610, .paste_active = false, .cancel_pending = false, .from_reply_hold = false });
        try std.testing.expectEqual(input_action.Action.paste_start, paste.event.?.action.action);

        // Bare 8-bit C1 CSI (`0x9B 14;2R`) on a decision surface enters orphan_csi
        // and drops every parameter + final byte even when `from_reply_hold = false`,
        // while valid UTF-8 with `0x80..0x9F` continuations (`中国ěé—😀`) stays trusted.
        var c1_rt: Runtime = .{};
        for ("\x9b14;2R") |b| {
            const ing = c1_rt.decodeTerminalByte(b, .{
                .now_ms = 700,
                .paste_active = false,
                .cancel_pending = false,
                .decision_surface_focused = true,
            });
            try std.testing.expect(ing.event != null);
            try std.testing.expectEqual(input_action.Action.ignore, ing.event.?.action.action);
            try std.testing.expect(ing.event.?.action.from_control_string_replay);
        }
        for ("中国ěé—😀") |b| {
            const ing = c1_rt.decodeTerminalByte(b, .{
                .now_ms = 705,
                .paste_active = false,
                .cancel_pending = false,
                .decision_surface_focused = true,
            });
            try std.testing.expectEqual(b, ing.event.?.raw.byte);
            try std.testing.expect(!ing.event.?.raw.from_control_string_replay);
        }
    }
}
