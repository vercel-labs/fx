const std = @import("std");
const agents = @import("../agents/agents.zig");
const composer_menu = @import("composer_menu.zig");
const file_picker_path = @import("../input/file_picker_path.zig");
const login_flow = @import("../auth/login_flow.zig");
const auth_runtime = @import("../auth/auth_runtime.zig");
const debug_trace = @import("../shared/debug_trace.zig");
const io_mod = @import("../shared/io.zig");
const text_utils = @import("../shared/text_utils.zig");
const types = @import("../shared/types.zig");
const image_attachments = @import("../images/image_attachments.zig");
const image_commands = @import("../images/image_commands.zig");
const entity_spans = @import("../shared/entity_spans.zig");
const gesture_state = @import("../input/gesture_state.zig");
const input_limit_rejection = @import("../input/input_limit_rejection.zig");
const input_reset = @import("../input/input_reset.zig");
const paste_blocks = @import("../input/pasted_blocks.zig");
const paste_framing = @import("../input/paste_framing.zig");
const registered_entities = @import("../input/registered_entities.zig");
const text_scalar = @import("../input/text_scalar.zig");
const render_request = @import("../../ui/render_request.zig");
const runtime_profile = @import("../hosts/runtime_profile.zig");
const skill_runtime = @import("../skills/skill_runtime.zig");
const input_limit_feedback = @import("input_limit_feedback.zig");
const provider_picker_runtime = @import("provider_picker_runtime.zig");
const LateComposerWrite = provider_picker_runtime.LateComposerWrite;
const status_note = @import("../output/status_note.zig");

pub const PasteCaptureTarget = struct {
    side_chat: bool = false,
    owner: paste_framing.Owner,
    buffer_limit: usize,
    /// How many key fields had opened when the paste began
    /// (`provider_picker_runtime.Runtime.keyEntriesOpened`).
    key_entries_opened: u32,
    /// A key entry held the composer when this composer paste began
    /// (`provider_picker_runtime.Runtime.keyEntryHoldsComposer`), such as the
    /// inline `/provider` key field while its key saves. The paste may be
    /// that key, so it never lands, even when the entry lets the composer go
    /// before the paste ends (`RULES.md` S3).
    key_entry_held: bool,
};

fn normalizeApprovalAmendmentPasteInPlace(bytes: []u8) []u8 {
    const normalized = text_utils.normalizeLineEndingsInPlace(bytes);
    for (normalized) |*byte| {
        if (byte.* == '\n' or byte.* == '\t') byte.* = ' ';
    }
    return normalized;
}

fn isBareImageSlashPrefix(text: []const u8) bool {
    const trimmed = std.mem.trim(u8, text, " \t");
    return std.mem.eql(u8, trimmed, "/image") or std.mem.eql(u8, trimmed, "/img");
}

fn pastedImageSlashPrefixLen(text: []const u8) ?usize {
    const trimmed = std.mem.trimStart(u8, text, " \t");
    for ([_][]const u8{ "/image", "/img" }) |command| {
        if (!std.mem.startsWith(u8, trimmed, command)) continue;
        var index = text.len - trimmed.len + command.len;
        if (index >= text.len or (text[index] != ' ' and text[index] != '\t')) continue;
        while (index < text.len and (text[index] == ' ' or text[index] == '\t')) : (index += 1) {}
        return index;
    }
    return null;
}

test "bare image slash prefix excludes image paths and other commands" {
    try std.testing.expect(isBareImageSlashPrefix("/image "));
    try std.testing.expect(isBareImageSlashPrefix("  /img\t"));
    try std.testing.expect(!isBareImageSlashPrefix("/image photo.png"));
    try std.testing.expect(!isBareImageSlashPrefix("/images clear"));
}

const ImagePasteStage = struct {
    replacement: std.ArrayList(u8) = .empty,
    images: std.ArrayList(types.ImageAttachment) = .empty,
    tokens: std.ArrayList(entity_spans.ImageTokenSpan) = .empty,

    fn deinit(self: *ImagePasteStage, alloc: std.mem.Allocator) void {
        self.replacement.deinit(alloc);
        for (self.images.items) |image| {
            image_attachments.discardImageAttachment(alloc, image);
        }
        self.images.deinit(alloc);
        self.tokens.deinit(alloc);
    }

    /// Adds the space after a placeholder that ends the paste when the draft
    /// text at `insert_end` of `draft`, where the paste ends, would touch it.
    fn separateTrailingImage(self: *ImagePasteStage, alloc: std.mem.Allocator, draft: []const u8, insert_end: usize) !void {
        if (self.tokens.items.len == 0) return;
        const last = &self.tokens.items[self.tokens.items.len - 1];
        if (last.span.raw_end != self.replacement.items.len) return;
        if (!registered_entities.imageSeparatorNeeded(draft, insert_end)) return;
        try self.replacement.append(alloc, ' ');
        last.owns_trailing_separator = true;
    }
};

test "a paste that ends in an image gets the space only where text would touch it" {
    const alloc = std.testing.allocator;
    const Case = struct { pasted: []const u8, draft: []const u8, insert_end: usize, after: []const u8 };
    const cases = [_]Case{
        .{ .pasted = "[Image #1]", .draft = "", .insert_end = 0, .after = "[Image #1] " },
        .{ .pasted = "[Image #1]", .draft = "tail", .insert_end = 0, .after = "[Image #1] " },
        .{ .pasted = "[Image #1]", .draft = " tail", .insert_end = 0, .after = "[Image #1]" },
        .{ .pasted = "[Image #1]", .draft = "\ntail", .insert_end = 0, .after = "[Image #1]" },
        .{ .pasted = "[Image #1] ", .draft = "", .insert_end = 0, .after = "[Image #1] " },
        .{ .pasted = "[Image #1],", .draft = "", .insert_end = 0, .after = "[Image #1]," },
    };
    for (cases) |case| {
        var stage: ImagePasteStage = .{};
        defer stage.deinit(alloc);
        try stage.replacement.appendSlice(alloc, case.pasted);
        try stage.tokens.append(alloc, .{ .id = 1, .span = .{ .raw_start = 0, .raw_end = "[Image #1]".len } });
        try stage.separateTrailingImage(alloc, case.draft, case.insert_end);
        try std.testing.expectEqualStrings(case.after, stage.replacement.items);
        try std.testing.expectEqual(case.after.len > case.pasted.len, stage.tokens.items[0].owns_trailing_separator);
    }
}

fn stripPastedImageSlashPrefix(stage: *ImagePasteStage) bool {
    const prefix_len = pastedImageSlashPrefixLen(stage.replacement.items) orelse return false;
    if (stage.tokens.items.len == 0 or stage.tokens.items[0].span.raw_start != prefix_len) return false;

    const remaining = stage.replacement.items.len - prefix_len;
    @memmove(stage.replacement.items[0..remaining], stage.replacement.items[prefix_len..]);
    stage.replacement.items.len = remaining;
    for (stage.tokens.items) |*token| {
        token.span.raw_start -= prefix_len;
        token.span.raw_end -= prefix_len;
    }
    return true;
}

test "pasted image slash removes only a prefix before a captured path" {
    const alloc = std.testing.allocator;
    var stage: ImagePasteStage = .{};
    defer stage.deinit(alloc);
    try stage.replacement.appendSlice(alloc, "/image [Image #1] Describe");
    try stage.tokens.append(alloc, .{ .id = 1, .span = .{ .raw_start = 7, .raw_end = 17 } });
    try std.testing.expect(stripPastedImageSlashPrefix(&stage));
    try std.testing.expectEqualStrings("[Image #1] Describe", stage.replacement.items);
    try std.testing.expectEqual(entity_spans.Span{ .raw_start = 0, .raw_end = 10 }, stage.tokens.items[0].span);

    stage.replacement.clearRetainingCapacity();
    stage.tokens.clearRetainingCapacity();
    try stage.replacement.appendSlice(alloc, "/image missing.png");
    try std.testing.expect(!stripPastedImageSlashPrefix(&stage));
    try std.testing.expectEqualStrings("/image missing.png", stage.replacement.items);
}

/// Decoded text, such as a terminal paste event's, that lands while a
/// bracketed paste is still arriving: the person's paste keeps every byte.
pub const paste_arriving_notice = "Clipboard paste not added while another paste was arriving; paste again";

/// The notice for a paste whose owner takes no text, such as a decision
/// prompt or a device sign-in. Bracketed pastes and terminal paste events
/// share it.
/// The status note for bytes that came after a paste's end marker in the same delivery and were no terminal report.
pub const suffix_dropped_notice = "Input that arrived right after the paste was ignored.";

const no_text_notice = "This prompt doesn't take pasted text";
pub const compact_menu_paste_notice = "Paste not added while a menu is open; paste again";

/// What fx says when a paste for `owner`, which takes no text, is dropped.
/// The notice for a paste over a decision that stopped before its end marker:
/// its quarantine holds every decision until the marker comes, and a new
/// paste brings one.
pub const decision_paste_open_notice = "A paste is still open. Paste again to finish it.";

pub fn droppedPasteNotice(owner: paste_framing.Owner) []const u8 {
    return if (owner == .compact_menu) compact_menu_paste_notice else no_text_notice;
}

/// The notices for clipboard text or an image that ends after a secret
/// entry opened, a masked key field or a sign-in code entry: it is dropped,
/// never held, so it can neither mix with the key nor land in the draft
/// after it, and the person pastes again. "Sign-in field" names either
/// entry, and no notice names the secret (`RULES.md` S3).
pub const key_field_paste_notice = "Paste not added while a sign-in field is open; paste again";
pub const key_field_typing_notice = "Typing not added while a sign-in field is open";
const key_field_image_notice = "Image not attached while a sign-in field is open; paste again";
/// The notices for clipboard text or an image whose paste a secret entry
/// opened during, which lands once the entry no longer holds the composer:
/// the clipboard may now hold the key.
pub const key_field_opened_paste_notice = "Paste not added because a sign-in field opened during it; paste again";
const key_field_opened_image_notice = "Image not attached because a sign-in field opened during it; paste again";

/// The notice for clipboard text that `late` drops.
pub fn keyFieldPasteNotice(late: LateComposerWrite) []const u8 {
    return if (late == .entry_opened_since) key_field_opened_paste_notice else key_field_paste_notice;
}

/// The notice for a clipboard image that `late` drops.
pub fn keyFieldImageNotice(late: LateComposerWrite) []const u8 {
    return if (late == .entry_opened_since) key_field_opened_image_notice else key_field_image_notice;
}

/// The notice for a sign-in paste longer than its entry takes.
pub fn secretTooLongNotice(owner: paste_framing.Owner) []const u8 {
    return if (owner == .auth_code) "The authorization code is too long." else "The pasted key is too long.";
}

pub fn PasteEditRuntime(comptime App: type) type {
    return struct {
        const AppAgent = if (@hasField(App, "main_agent")) @FieldType(App, "main_agent") else struct {};
        fn authCodeEntryActive(app: *const App) bool {
            if (comptime !@hasField(App, "auth") or
                !@hasDecl(@TypeOf(app.auth), "signInCodeEntryActive")) return false;
            return app.auth.signInCodeEntryActive();
        }

        /// The `/login` key field or a device sign-in, which takes a paste
        /// whole: none of its bytes is a key.
        fn authPickerEntryActive(app: *const App) bool {
            if (comptime !@hasField(App, "auth") or
                !@hasDecl(@TypeOf(app.auth), "apiKeyEntryActive")) return false;
            return app.auth.signInEntryActive() or app.auth.apiKeyEntryActive();
        }

        /// The bytes the key field still takes, so a key paste lands whole or
        /// not at all: a paste past it is refused with a notice, never cut.
        fn apiKeyRoom(app: *const App) usize {
            if (comptime !@hasField(App, "auth") or
                !@hasField(@TypeOf(app.auth), "api_key_input")) return auth_runtime.max_api_key_entry_bytes;
            return auth_runtime.max_api_key_entry_bytes -| app.auth.api_key_input.items.len;
        }

        fn apiKeyEntryActive(app: *const App) bool {
            if (comptime !@hasField(App, "auth") or
                !@hasDecl(@TypeOf(app.auth), "apiKeyEntryActive")) return false;
            return app.auth.apiKeyEntryActive();
        }

        /// Whether a paste captured for `owner` can put its text anywhere. A
        /// prompt that takes no text, or a device sign-in, which has no text
        /// field, drops it.
        pub fn captureTakesText(app: *const App, owner: paste_framing.Owner) bool {
            return switch (owner) {
                .none, .decision_prompt, .compact_menu => false,
                .auth_picker => apiKeyEntryActive(app),
                .composer, .question_freeform, .approval_amendment, .auth_code => true,
            };
        }

        /// Whether a screen that shows a decision holds the keys: a key there
        /// answers, approves, denies, or confirms something, so a paste never
        /// does (`paste_framing.LateRest`). This is the one list:
        /// - an approval prompt, for a command or a file (an amendment is
        ///   free text);
        /// - a question prompt on a choice (its free-text answer is text);
        /// - `/fork`'s question whether the fork takes the subagents;
        /// - the session picker's folder question and its busy row;
        /// - a subagent's wait card, unless a sign-in code entry covers it;
        /// - `/mcp`'s confirmation: approve, remove, or reject a server.
        fn decisionShows(app: *App, agent: *AppAgent) bool {
            // The open agent list covers the prompts of the agent it shows.
            const prompt_shows = !composer_menu.Menus(App).isOpen(app, agent, .agents);
            if (prompt_shows and agent.question_prompt.isActive() and !agent.question_prompt.isWait()) return !agent.question_prompt.isFreeformSelected();
            if (prompt_shows and agent.approval_prompt.isActive() and !agent.approval_prompt.isAmending()) return true;
            if (forkMenuAsking(agent) or pickerRowAsks(agent)) return true;
            const code_entry_covers = composer_menu.Menus(App).signInPlace(app, agent) != .hidden and authCodeEntryActive(app);
            if (prompt_shows and waitCardActive(agent) and !code_entry_covers) return true;
            return mcpConfirmationShows(app);
        }

        fn mcpConfirmationShows(app: *App) bool {
            if (comptime !@hasField(App, "mcp") or !@hasDecl(@TypeOf(app.mcp), "hostMenuActive")) return false;
            if (comptime !@hasField(@TypeOf(app.mcp), "host_menu") or !@hasField(@FieldType(@TypeOf(app.mcp), "host_menu"), "screen")) return false;
            return app.mcp.hostMenuActive() and app.mcp.host_menu.screen == .confirm;
        }

        /// A subagent's wait card holds the keys, so a paste must not reach
        /// the composer it covers, nor an empty one read the clipboard.
        fn waitCardActive(agent: *const AppAgent) bool {
            return agent.question_prompt.isWait();
        }

        fn forkMenuAsking(agent: *const AppAgent) bool {
            if (comptime !runtime_profile.allows(App, .durable_sessions)) return false;
            if (comptime !agents.hasAgentField(App, "session_persistence")) return false;
            return agent.session_persistence.fork_menu.asking();
        }

        /// The session picker's folder question (D112) and its busy row take
        /// no text, so a paste never reaches the search behind them.
        fn pickerRowAsks(agent: *const AppAgent) bool {
            if (comptime !runtime_profile.allows(App, .durable_sessions)) return false;
            if (comptime !agents.hasAgentField(App, "session_persistence")) return false;
            return agent.session_persistence.session_picker_open.question != null or
                agent.session_persistence.session_picker.offersFork();
        }

        fn captureTargetForOwner(
            app: *App,
            agent: *AppAgent,
            owner: paste_framing.Owner,
            max_input_len: usize,
        ) PasteCaptureTarget {
            const buffer_limit = switch (owner) {
                .composer => composerPasteRoom(app, agent, max_input_len),
                .auth_code => login_flow.max_manual_code_bytes,
                .auth_picker => apiKeyRoom(app),
                .none, .decision_prompt, .question_freeform, .approval_amendment, .compact_menu => max_input_len,
            };
            const key_rules = provider_picker_runtime.Runtime(App);
            return .{
                .owner = owner,
                .buffer_limit = buffer_limit,
                .key_entries_opened = key_rules.keyEntriesOpened(app),
                .key_entry_held = owner == .composer and key_rules.keyEntryHoldsComposer(app),
            };
        }

        /// The bytes a composer paste may hold: the draft's room, and one
        /// more right after an image's own separator, which takes the
        /// paste's first space (`pastedTextAtCursor`). `finalizePastedBlock`
        /// refuses a paste whose text without that space still passes the
        /// room, so the byte serves only that space.
        fn composerPasteRoom(app: *App, agent: *AppAgent, max_input_len: usize) usize {
            const room = app.input_runtime.replacementState(&agent.pending_images).availableBytesForSelectionOrInsertion(max_input_len);
            if (app.input_runtime.edit_state.selectionRange() != null) return room;
            const input = app.input_runtime.edit_state.input.items;
            if (app.input_runtime.entities.imageWithSeparatorEndingAt(input, app.input_runtime.edit_state.cursor) == null) return room;
            return room +| 1;
        }

        fn composerTarget(app: *App, agent: *AppAgent, max_input_len: usize) PasteCaptureTarget {
            return captureTargetForOwner(app, agent, .composer, max_input_len);
        }

        /// The capture target for a paste that starts now (`pasteOwner`).
        pub fn pasteCaptureTarget(app: *App, agent: *AppAgent, max_input_len: usize) PasteCaptureTarget {
            var target = captureTargetForOwner(app, agent, pasteOwner(app, agent), max_input_len);
            if (comptime @hasDecl(App, "sideChatOwnsInput")) {
                if (target.owner == .composer and app.sideChatOwnsInput()) {
                    target.side_chat = true;
                    target.buffer_limit = app.side_chat.composer.replacementState(null).availableBytesForSelectionOrInsertion(@import("side_question.zig").question_bytes);
                }
            }
            return target;
        }

        /// The owner of a paste that starts now: whichever prompt or the
        /// auth code entry owns input, otherwise the composer.
        pub fn pasteOwner(app: *App, agent: *AppAgent) paste_framing.Owner {
            // The open agent list covers the prompts of the agent it shows
            // (`composer_menu.Surface.agents`), so they take no paste.
            const prompt_shows = !composer_menu.Menus(App).isOpen(app, agent, .agents);
            // The full transcript and a turn that does not wait for the
            // sign-in hide its picker, and the composer takes the paste
            // (`composer_menu.SignInPicker.place`).
            const sign_in_shows = composer_menu.Menus(App).signInPlace(app, agent) != .hidden;
            // Free text that a decision screen holds takes the paste as text.
            return if (prompt_shows and agent.question_prompt.isActive() and agent.question_prompt.isFreeformSelected())
                .question_freeform
            else if (prompt_shows and !agent.question_prompt.isActive() and agent.approval_prompt.isAmending())
                .approval_amendment
            else if (decisionShows(app, agent))
                .decision_prompt
            else if (sign_in_shows and authCodeEntryActive(app))
                .auth_code
            else if (sign_in_shows and authPickerEntryActive(app))
                .auth_picker
                // It draws in the composer's place, so the paste reaches
                // neither the composer nor a menu it covers.
            else if (app.input_runtime.activeCompactCommandMenu() != null)
                .compact_menu
            else
                .composer;
        }

        /// What a capture does to the terminal's own input as it opens.
        /// A paste's start marker was decoded just before, so its capture
        /// starts the terminal's input afresh. Decoded text, a paste event's
        /// or Ctrl+V's clipboard text, lands in the tick, after the terminal
        /// may have sent more: the start of a paste's marker, a lone Esc, or
        /// a character half typed can wait in the input then, and must stay
        /// whole. Reset, the rest of the paste would arrive as keys and could
        /// answer a prompt ("a paste event's text that lands while a
        /// bracketed paste's start marker is half read keeps the marker, so
        /// the paste answers no approval" in `app_input_runtime.zig`).
        const TerminalInput = enum { restart, keep };

        fn openPasteCapture(app: *App, capture: PasteCaptureTarget, terminal_input: TerminalInput) void {
            if (terminal_input == .restart) input_reset.resetPendingTextScalarWithTrace(
                &app.input_runtime.text_scalar,
                "paste_started",
            );
            if (comptime @hasField(App, "side_chat")) {
                app.side_chat.paste_scope = if (capture.side_chat) app.side_chat.scope_generation else null;
                if (capture.side_chat) app.side_chat.composer.text_scalar = .{};
            }
            app.input_runtime.paste.begin(capture.owner, capture.buffer_limit);
            if (comptime has_paste_reply_filter) {
                app.terminal_input_runtime.paste_reply_filter.reset();
            }
            app.input_runtime.paste.key_entries_opened = capture.key_entries_opened;
            app.input_runtime.paste.key_entry_held = capture.key_entry_held;
            app.input_runtime.paste.noteStarted(io_mod.milliTimestamp());
            app.input_runtime.input_limit_rejection = input_limit_rejection.clear();

            const gesture_reset = gesture_state.reset(app.input_runtime.gestures);
            app.input_runtime.gestures = gesture_reset.next;
            if (gesture_reset.cleared_ctrl_c_exit) {
                debug_trace.logf(
                    "input",
                    "event=ctrl_c_exit_disarmed reason=pending_gesture_reset",
                    .{},
                );
            }
            if (gesture_reset.cleared_escape_clear) {
                debug_trace.logf(
                    "input",
                    "event=esc_clear_disarmed reason=pending_gesture_reset",
                    .{},
                );
            }
            if (gesture_reset.cleared_escape_interrupt) {
                debug_trace.logf(
                    "input",
                    "event=esc_interrupt_disarmed reason=pending_gesture_reset",
                    .{},
                );
            }
            if (terminal_input == .restart) app.terminal_input_runtime.resetEscapeDecoder();
            if (gesture_reset.clearedAny()) {
                app.shell.render_requests.request(.footer);
            }

            debug_trace.logf(
                "input",
                "paste begin owner={s}",
                .{@tagName(app.input_runtime.paste.owner)},
            );
        }

        pub fn beginPaste(app: *App, agent: *AppAgent, max_input_len: usize) void {
            openPasteCapture(app, pasteCaptureTarget(app, agent, max_input_len), .restart);
        }

        /// Pastes text that never passed through the terminal's input as
        /// keys, so what waits there stays (`TerminalInput.keep`).
        pub fn pasteDecodedText(
            app: *App,
            agent: *AppAgent,
            capture: PasteCaptureTarget,
            text: []const u8,
            max_input_len: usize,
        ) !void {
            if (text.len == 0) {
                debug_trace.logf("input", "decoded paste empty", .{});
                return;
            }
            // Decided before any paste state changes: a paste of the key may
            // still be arriving into the field, and opening a capture would
            // reset it.
            const late = composerPasteVerdict(app, capture.owner, capture.key_entries_opened, capture.key_entry_held);
            if (late != .lands) return dropDecodedPasteOverKeyField(app, text.len, late);

            if (pasteArriving(app)) return dropDecodedPasteWhilePasteArrives(app, capture.owner, text.len);
            openPasteCapture(app, capture, .keep);
            // A failed copy is traced once, by the reset, with every byte
            // of `text`.
            app.input_runtime.paste.ingestDecodedSlice(app.alloc, text) catch |err| {
                if (capture.owner == .auth_code or capture.owner == .auth_picker) {
                    app.input_runtime.paste.resetSecretWithTrace(.{ .finalize_failed = .{
                        .owner = capture.owner,
                        .error_name = @errorName(err),
                    } });
                    return err;
                }
                return failPaste(app, capture.owner, err);
            };

            debug_trace.logf(
                "input",
                "paste end owner={s} bytes={d}",
                .{ @tagName(capture.owner), app.input_runtime.paste.byteCount() },
            );
            try finishPaste(app, agent, max_input_len);
        }

        /// Drops decoded text that lands while a bracketed paste is still
        /// arriving, and says so. Opening a capture for it would reset that
        /// paste: the bytes it already took would be lost, and the rest would
        /// arrive as keys, so a carriage return in it would submit.
        fn dropDecodedPasteWhilePasteArrives(app: *App, owner: paste_framing.Owner, byte_count: usize) !void {
            debug_trace.logf(
                "input",
                "decoded paste dropped owner={s} bytes={d} open_paste_owner={s} reason=paste_arriving",
                .{ @tagName(owner), byte_count, @tagName(app.input_runtime.paste.owner) },
            );
            try noticePasteArriving(app);
        }

        /// Whether a bracketed paste is still arriving, its end marker
        /// included while a continuation may follow it. Nothing else that
        /// lands then may touch the composer or the terminal's input: a
        /// terminal's clipboard reply, a paste event, or Ctrl+V's text is
        /// dropped, and the person's paste keeps every byte (RULES D9).
        pub fn pasteArriving(app: *const App) bool {
            return app.input_runtime.paste.active();
        }

        /// Says that clipboard input went nowhere because a paste was
        /// arriving (`pasteArriving`). Each caller traces what it dropped, by
        /// kind and size, never by content.
        pub fn noticePasteArriving(app: *App) !void {
            try status_note.showOn(app, .{
                .topic = "input",
                .tone = .neutral,
                .body = paste_arriving_notice,
            });
        }

        fn consumeRawPasteByte(app: *App, byte: u8) !void {
            const paste = &app.input_runtime.paste;
            const in_suffix = paste.afterEndMarker();
            try paste.consumeByte(app.alloc, byte);
            if (comptime !has_launch_cursor) return;
            // A reply that the terminal still owes fx's launch queries can come
            // right after a paste's end: it stays dropped, as the whole suffix
            // does, but it is not input the person typed (`owed_replies.zig`).
            const owed = &app.terminal_input_runtime.terminal_launch_cursor.owed;
            if (!owed.any() or !paste.afterEndMarker()) return;
            if (!in_suffix) return owed.restart();
            const reply_len = owed.take(byte);
            if (reply_len > 0) paste.noteSuffixReply(reply_len);
        }

        pub fn handleActivePasteByte(app: *App, byte: u8) !void {
            const paste = &app.input_runtime.paste;
            const filters_text_body = switch (paste.owner) {
                .composer, .question_freeform, .approval_amendment, .auth_code, .auth_picker => true,
                .none, .decision_prompt, .compact_menu => false,
            };
            if (comptime has_paste_reply_filter) {
                if (filters_text_body and !paste.afterEndMarker()) {
                    const monitor = &app.terminal_input_runtime.terminal_theme_monitor;
                    const now_ms = io_mod.milliTimestamp();
                    const launch_cpr_outstanding = if (comptime has_launch_cursor)
                        app.terminal_input_runtime.terminal_launch_cursor.hasOutstandingLateCpr(now_ms)
                    else
                        false;
                    switch (app.terminal_input_runtime.paste_reply_filter.feed(byte, .{
                        .cpr_pair = launch_cpr_outstanding,
                        .osc11_background = monitor.hasOutstandingOsc11(now_ms),
                        .da1 = monitor.hasOutstandingDa1(now_ms),
                        .color_scheme_report = monitor.hasOutstandingColorSchemeReport(now_ms),
                    })) {
                        .pass => try consumeRawPasteByte(app, byte),
                        .pending => return,
                        .consumed => |reply| {
                            switch (reply.kind) {
                                .cpr_pair => if (comptime has_launch_cursor) {
                                    app.terminal_input_runtime.terminal_launch_cursor.noteLateCprConsumed();
                                },
                                .osc11_background => monitor.noteLateOsc11Consumed(),
                                .da1 => monitor.noteLateDa1Consumed(),
                                .color_scheme_report => monitor.noteLateColorSchemeReportConsumed(),
                            }
                            debug_trace.logf(
                                "input",
                                "paste terminal reply stripped kind={s} bytes={d}",
                                .{ @tagName(reply.kind), reply.bytes },
                            );
                            return;
                        },
                        .forward => |forwarded| {
                            for (forwarded.slice()) |forwarded_byte| {
                                try consumeRawPasteByte(app, forwarded_byte);
                            }
                            return;
                        },
                    }
                    return;
                }
            }
            try consumeRawPasteByte(app, byte);
        }

        const has_paste_reply_filter = blk: {
            if (!@hasField(App, "terminal_input_runtime")) break :blk false;
            const Rt = @FieldType(App, "terminal_input_runtime");
            break :blk @hasField(Rt, "paste_reply_filter") and @hasField(Rt, "terminal_theme_monitor");
        };

        const has_launch_cursor = blk: {
            if (!@hasField(App, "terminal_input_runtime")) break :blk false;
            break :blk @hasField(@FieldType(App, "terminal_input_runtime"), "terminal_launch_cursor");
        };

        pub fn settlePasteDeliveryEpoch(app: *App, agent: *AppAgent, max_input_len: usize) !bool {
            const finish = switch (app.input_runtime.paste.settleDeliveryEpoch()) {
                .none => return false,
                .finish => |finish| finish,
            };
            const owner = app.input_runtime.paste.owner;
            debug_trace.logf(
                "input",
                "paste end owner={s} bytes={d}",
                .{ @tagName(owner), app.input_runtime.paste.byteCount() },
            );
            // The paste is kept, but input that followed its end marker in the
            // same delivery never runs: it may be clipboard content after an
            // end marker embedded in the paste. The trace says what the bytes
            // were by kind. A terminal's report that came right after a paste
            // is no input the person typed, so only other bytes get a status
            // note (RULES.md D9).
            var dropped_other_bytes: usize = 0;
            if (finish.dropped_suffix_bytes > 0) {
                const shape = app.input_runtime.paste.suffixShape();
                dropped_other_bytes = shape.other_bytes;
                debug_trace.logf(
                    "input",
                    "paste suffix dropped owner={s} bytes={d} reason=same_delivery_as_end_marker terminal_reports={d} report_bytes={d} other_bytes={d}",
                    .{ @tagName(owner), finish.dropped_suffix_bytes, shape.reports, shape.report_bytes, shape.other_bytes },
                );
            }
            if (finish.reply_bytes > 0) {
                debug_trace.logf(
                    "input",
                    "paste suffix replies dropped owner={s} bytes={d} reason=owed_launch_reply",
                    .{ @tagName(owner), finish.reply_bytes },
                );
            }
            try finishPaste(app, agent, max_input_len);
            if (dropped_other_bytes > 0) try status_note.showOn(app, .{
                .topic = "input",
                .tone = .warning,
                .body = suffix_dropped_notice,
            });
            return true;
        }

        /// Drops the paste whose bytes fx cannot keep, and says so. `reason`
        /// is `.invalid_utf8` or `.unsupported_bytes`; the reset traces it.
        fn rejectUnsupportedPaste(app: *App, reason: paste_framing.ResetReason, render_reason: render_request.Reason) !void {
            app.input_runtime.paste.resetWithTrace(reason);
            app.shell.render_requests.request(render_reason);
            try status_note.showOn(app, .{
                .topic = "input",
                .tone = .@"error",
                .body = "Pasted text contains unsupported bytes and was not added to the draft.",
            });
        }

        /// True when every payload byte of the paste was one the owner's filter dropped.
        fn onlyDroppedBytes(app: *const App) bool {
            return app.input_runtime.paste.buffer.items.len == 0 and app.input_runtime.paste.carried_bytes > 0;
        }

        /// Drops a paste whose bytes the owner's filter all removed, and says so.
        fn rejectFilteredPaste(app: *App, owner: paste_framing.Owner, render_reason: render_request.Reason) !void {
            try rejectUnsupportedPaste(app, .{ .unsupported_bytes = owner }, render_reason);
        }

        /// Resets the paste after `owner` failed to take it and returns `err`.
        fn failPaste(app: *App, owner: paste_framing.Owner, err: anytype) @TypeOf(err) {
            app.input_runtime.paste.resetWithTrace(.{ .finalize_failed = .{
                .owner = owner,
                .error_name = @errorName(err),
            } });
            return err;
        }

        /// What a composer paste that lands now does, by the rule for late
        /// composer writes (`provider_picker_runtime.Runtime.lateComposerWrite`).
        /// `key_entries_opened` is the count when the paste began, and
        /// `key_entry_held` whether a key entry held the composer then: such
        /// a paste never lands, as it would not have at its start
        /// (`PasteCaptureTarget.key_entry_held`). A paste for any other owner
        /// lands.
        fn composerPasteVerdict(app: *App, owner: paste_framing.Owner, key_entries_opened: u32, key_entry_held: bool) LateComposerWrite {
            if (owner != .composer) return .lands;
            if (key_entry_held) return .entry_holds_composer;
            const key_rules = provider_picker_runtime.Runtime(App);
            return key_rules.lateComposerWrite(app, key_rules.keyFieldOpenedSince(app, key_entries_opened));
        }

        pub fn finishPaste(app: *App, agent: *AppAgent, max_input_len: usize) !void {
            const paste = &app.input_runtime.paste;
            if (comptime @hasField(App, "side_chat")) {
                if (app.side_chat.paste_scope) |scope| {
                    app.side_chat.paste_scope = null;
                    defer paste.finishHandled();
                    defer app.shell.render_requests.request(.footer);
                    if (scope != app.side_chat.scope_generation or !app.sideChatActive()) return;
                    if (paste.overflow_bytes > 0) {
                        app.side_chat.notice = "Side question is too long.";
                    } else if (onlyDroppedBytes(app)) {
                        app.side_chat.notice = "That paste had no supported text.";
                    } else {
                        const bytes = text_utils.normalizeLineEndingsInPlace(paste.buffer.items);
                        try app.side_chat.insert(app.alloc, bytes);
                    }
                    return;
                }
            }
            const late = composerPasteVerdict(app, paste.owner, paste.key_entries_opened, paste.key_entry_held);
            if (late != .lands) return dropComposerPasteOverKeyField(app, late);
            // A sign-in paste with nowhere to go is dropped with one notice,
            // whatever it holds: too long, unsupported, or control bytes.
            if (app.input_runtime.paste.owner == .auth_picker and !captureTakesText(app, .auth_picker)) {
                return dropAuthPickerPaste(app);
            }
            if (app.input_runtime.paste.overflow_bytes > 0) {
                const attempted_bytes = app.input_runtime.paste.attemptedBytes();
                const secret_owner = app.input_runtime.paste.owner;
                if (secret_owner == .auth_code or secret_owner == .auth_picker) return refuseLongSecretPaste(app, secret_owner);
                const owner: text_scalar.Owner = switch (app.input_runtime.paste.owner) {
                    .composer => .composer,
                    .question_freeform => .question_freeform,
                    .approval_amendment => .approval_amendment,
                    .none, .decision_prompt, .auth_code, .auth_picker, .compact_menu => unreachable,
                };
                app.input_runtime.paste.resetWithTrace(.{ .input_limit = switch (owner) {
                    .composer => .composer,
                    .question_freeform => .question_freeform,
                    .approval_amendment => .approval_amendment,
                } });
                try input_limit_feedback.report(App, app, owner, attempted_bytes);
                return;
            }

            switch (app.input_runtime.paste.owner) {
                .composer, .question_freeform => {
                    const normalized = text_utils.normalizeLineEndingsInPlace(app.input_runtime.paste.buffer.items);
                    app.input_runtime.paste.buffer.items.len = normalized.len;
                },
                .approval_amendment => {
                    const normalized = normalizeApprovalAmendmentPasteInPlace(app.input_runtime.paste.buffer.items);
                    app.input_runtime.paste.buffer.items.len = normalized.len;
                },
                .auth_code, .auth_picker => {},
                else => {},
            }

            if (app.input_runtime.paste.owner != .none and
                app.input_runtime.paste.owner != .decision_prompt and
                app.input_runtime.paste.owner != .compact_menu and
                !text_utils.isModelSafeText(app.input_runtime.paste.buffer.items))
            {
                const render_reason: render_request.Reason = switch (app.input_runtime.paste.owner) {
                    .question_freeform, .approval_amendment => .modal,
                    else => .footer,
                };
                try rejectUnsupportedPaste(app, .invalid_utf8, render_reason);
                return;
            }

            switch (app.input_runtime.paste.owner) {
                .none => {},
                .decision_prompt => app.input_runtime.paste.resetWithTrace(.decision_prompt_active),
                .compact_menu => try dropCompactMenuPaste(app),
                .question_freeform => {
                    if (comptime agents.hasAgentField(App, "question_prompt")) {
                        if (onlyDroppedBytes(app)) return rejectFilteredPaste(app, .question_freeform, .modal);
                        const outcome = agent.question_prompt.insertFreeformSlice(
                            app.alloc,
                            app.input_runtime.paste.buffer.items,
                            max_input_len,
                        ) catch |err| return failPaste(app, .question_freeform, err);
                        switch (outcome) {
                            .inserted => {
                                app.input_runtime.input_limit_rejection = input_limit_rejection.clear();
                                app.input_runtime.paste.finishHandled();
                                app.shell.render_requests.request(.modal);
                            },
                            .inactive => app.input_runtime.paste.resetWithTrace(.session_reset),
                            .limit_exceeded => {
                                const attempted_bytes = app.input_runtime.paste.buffer.items.len;
                                app.input_runtime.paste.resetWithTrace(.{ .input_limit = .question_freeform });
                                input_limit_feedback.report(App, app, .question_freeform, attempted_bytes) catch |err|
                                    return failPaste(app, .question_freeform, err);
                            },
                        }
                    } else {
                        app.input_runtime.paste.resetWithTrace(.session_reset);
                    }
                },
                .composer => {
                    app.input_runtime.paste.beginHandling();
                    finalizePastedBlock(app, agent, max_input_len) catch |err| {
                        app.input_runtime.paste.resetWithTrace(.{ .finalize_failed = .{
                            .owner = .composer,
                            .error_name = @errorName(err),
                        } });
                        return err;
                    };
                    app.input_runtime.paste.finishHandled();
                    app.shell.render_requests.request(.footer);
                },
                .approval_amendment => {
                    if (comptime agents.hasAgentField(App, "approval_prompt")) {
                        if (onlyDroppedBytes(app)) return rejectFilteredPaste(app, .approval_amendment, .modal);
                        const outcome = agent.approval_prompt.decision.insertAmendmentSlice(
                            app.alloc,
                            app.input_runtime.paste.buffer.items,
                            max_input_len,
                        ) catch |err| return failPaste(app, .approval_amendment, err);
                        switch (outcome) {
                            .inserted => app.input_runtime.input_limit_rejection = input_limit_rejection.clear(),
                            .inactive => {
                                app.input_runtime.paste.resetWithTrace(.session_reset);
                                return;
                            },
                            .limit_exceeded => {
                                const attempted_bytes = app.input_runtime.paste.buffer.items.len;
                                app.input_runtime.paste.resetWithTrace(.{ .input_limit = .approval_amendment });
                                input_limit_feedback.report(App, app, .approval_amendment, attempted_bytes) catch |err|
                                    return failPaste(app, .approval_amendment, err);
                                return;
                            },
                        }
                        app.input_runtime.paste.finishHandled();
                        app.shell.render_requests.request(.modal);
                    } else {
                        app.input_runtime.paste.resetWithTrace(.session_reset);
                    }
                },
                .auth_code => {
                    if (comptime @hasField(App, "auth") and
                        @hasDecl(@TypeOf(app.auth), "replaceSignInCodeInput"))
                    {
                        const accepted = app.auth.replaceSignInCodeInput(
                            app.alloc,
                            app.input_runtime.paste.buffer.items,
                        ) catch |err| {
                            app.input_runtime.paste.resetSecretWithTrace(.{ .finalize_failed = .{
                                .owner = .auth_code,
                                .error_name = @errorName(err),
                            } });
                            return err;
                        };
                        if (!accepted) {
                            app.input_runtime.paste.resetSecretWithTrace(if (onlyDroppedBytes(app)) .{ .unsupported_bytes = .auth_code } else .session_reset);
                            try app.writeDomainNotice(.{
                                .topic = "auth",
                                .tone = .@"error",
                                .body = "The authorization code is invalid.",
                            }, true);
                            return;
                        }
                        app.input_runtime.paste.beginHandling();
                        app.input_runtime.paste.finishSecretHandled();
                        app.shell.render_requests.request(.footer);
                    } else {
                        app.input_runtime.paste.resetSecretWithTrace(.session_reset);
                    }
                },
                .auth_picker => try finishAuthPickerPaste(app),
            }
        }

        /// Puts a key-field paste's text in the key field. A device sign-in
        /// has no text field, and a key field that closed meanwhile is gone,
        /// so there the paste is dropped and the notice says so. The text is
        /// a secret either way, so its buffer is wiped.
        fn finishAuthPickerPaste(app: *App) !void {
            const paste = &app.input_runtime.paste;
            if (onlyDroppedBytes(app)) return rejectFilteredPaste(app, .auth_picker, .footer);
            if (paste.buffer.items.len == 0) {
                paste.resetSecretWithTrace(.session_reset);
                return;
            }
            if (comptime @hasField(App, "auth") and @hasDecl(@TypeOf(app.auth), "appendApiKeySlice")) {
                const result = app.auth.appendApiKeySlice(app.alloc, paste.buffer.items) catch |err| {
                    paste.resetSecretWithTrace(.{ .finalize_failed = .{
                        .owner = .auth_picker,
                        .error_name = @errorName(err),
                    } });
                    return err;
                };
                switch (result) {
                    .taken => {
                        paste.beginHandling();
                        paste.finishSecretHandled();
                        app.shell.render_requests.request(.footer);
                        return;
                    },
                    // A key typed while a terminal paste event was read can
                    // leave less room than the paste had when it began.
                    .too_long => return refuseLongSecretPaste(app, .auth_picker),
                    .no_key_field => {},
                }
            }
            return dropAuthPickerPaste(app);
        }

        /// Drops a sign-in paste that does not fit its entry, whole, with a
        /// notice: a key or code is never cut.
        fn refuseLongSecretPaste(app: *App, owner: paste_framing.Owner) !void {
            app.input_runtime.paste.resetSecretWithTrace(.{ .input_limit = owner });
            app.shell.render_requests.request(.footer);
            try app.writeDomainNotice(.{
                .topic = "auth",
                .tone = .@"error",
                .body = secretTooLongNotice(owner),
            }, true);
        }

        /// Drops decoded text for the composer, such as a terminal paste
        /// event's, that the rule for late composer writes refuses, and says
        /// so. Its owner zeroes the bytes (`clipboard_protocol.TextOutcome`).
        fn dropDecodedPasteOverKeyField(app: *App, byte_count: usize, late: LateComposerWrite) !void {
            debug_trace.logf("input", "decoded composer paste dropped bytes={d} reason={t}", .{ byte_count, late });
            try noticeKeyFieldHoldsComposer(app, keyFieldPasteNotice(late));
        }

        /// Drops a composer paste that the rule for late composer writes
        /// refuses, and says so. The paste's bytes are zeroed, as they may
        /// hold the key.
        fn dropComposerPasteOverKeyField(app: *App, late: LateComposerWrite) !void {
            const paste = &app.input_runtime.paste;
            debug_trace.logf("input", "composer paste dropped bytes={d} reason={t}", .{ paste.carried_bytes, late });
            paste.beginHandling();
            paste.finishSecretHandled();
            try noticeKeyFieldHoldsComposer(app, keyFieldPasteNotice(late));
        }

        /// Says with `body` that input bound for the composer went nowhere,
        /// because a key entry holds the composer
        /// (`provider_picker_runtime.keyEntryHoldsComposer`): a paste or a
        /// terminal's reply that ends then, a Ctrl+V refused before it reads
        /// the clipboard, or keys typed while the full transcript hides the
        /// key field. A paste that a key field opened during says so with its
        /// own body (`keyFieldPasteNotice`).
        pub fn noticeKeyFieldHoldsComposer(app: *App, body: []const u8) !void {
            app.shell.render_requests.request(.footer);
            try status_note.showOn(app, .{
                .topic = "input",
                .tone = .neutral,
                .body = body,
            });
        }

        fn dropCompactMenuPaste(app: *App) !void {
            const paste = &app.input_runtime.paste;
            debug_trace.logf("input", "compact menu paste dropped bytes={d} reason=compact_menu_active", .{paste.byteCount()});
            paste.finishHandled();
            app.shell.render_requests.request(.footer);
            try status_note.showOn(app, .{
                .topic = "input",
                .tone = .neutral,
                .body = compact_menu_paste_notice,
            });
        }

        fn dropAuthPickerPaste(app: *App) !void {
            const paste = &app.input_runtime.paste;
            debug_trace.logf("input", "sign-in paste dropped bytes={d} reason=no_key_field", .{paste.carried_bytes});
            paste.beginHandling();
            paste.finishSecretHandled();
            app.shell.render_requests.request(.footer);
            try status_note.showOn(app, .{
                .topic = "input",
                .tone = .neutral,
                .body = no_text_notice,
            });
        }

        /// Whether a menu holds the composer as its search
        /// (`composer_menu.Menus.active`). Under one, the composer holds only
        /// that query, never a command to run or a skill to mention.
        pub fn catalogMenuOwnsComposer(app: *App) bool {
            const agent = if (comptime agents.hasAgentField(App, "session_persistence")) agents.screenAgentOf(app) else {};
            return composer_menu.Menus(App).active(app, agent) != null;
        }

        /// Whether the composer holds a query that something else owns: a
        /// catalog menu's, or the model picker's while the person's draft
        /// waits aside (a Ctrl+P flow, or a card's "Change model"). An image
        /// attached there would outlive the query, so image input stays out.
        pub fn composerBorrowedAsQuery(app: *App) bool {
            if (catalogMenuOwnsComposer(app)) return true;
            return app.input_runtime.modelPickerHoldingDraft() != null;
        }

        /// xterm.js terminals send an empty paste for Cmd+V when the clipboard holds only an image.
        fn checkClipboardOnEmptyPaste(app: *App) !void {
            if (composerBorrowedAsQuery(app)) {
                debug_trace.logf("input", "composer paste empty action=none reason=menu_borrows_composer", .{});
                return;
            }
            // Input after the end marker in the same delivery means the marker came
            // from pasted text, not from a terminal's Cmd+V.
            if (app.input_runtime.paste.unsafe_suffix_bytes > 0) {
                debug_trace.logf("input", "composer paste empty action=none reason=same_delivery_as_end_marker", .{});
                return;
            }
            debug_trace.logf("input", "composer paste empty action=clipboard_image", .{});
            try image_commands.Commands(App).attachClipboardForEmptyPaste(app);
        }

        pub fn finalizePastedBlock(app: *App, agent: *AppAgent, max_input_len: usize) !void {
            if (app.input_runtime.paste.buffer.items.len == 0) {
                if (app.input_runtime.paste.carried_bytes == 0) return checkClipboardOnEmptyPaste(app);
                return rejectFilteredPaste(app, .composer, .footer);
            }

            const pasted = pastedTextAtCursor(app);
            if (pasted.len == 0) {
                // The paste was only the space the image's separator stands
                // for, so the separator is the person's now, as when they
                // type that space.
                _ = app.input_runtime.insertionState().claimImageSeparator();
                debug_trace.logf("input", "composer paste took the image separator bytes=1", .{});
                app.input_runtime.paste.buffer.clearRetainingCapacity();
                return;
            }
            // The capture's extra byte after an image's separator is only for
            // the space that separator takes (`composerPasteRoom`).
            if (pasted.len > app.input_runtime.replacementState(&agent.pending_images).availableBytesForSelectionOrInsertion(max_input_len)) {
                const attempted_bytes = app.input_runtime.paste.buffer.items.len;
                debug_trace.logf("input", "composer paste dropped bytes={d} reason=input_limit", .{attempted_bytes});
                app.input_runtime.paste.buffer.clearRetainingCapacity();
                try input_limit_feedback.report(App, app, .composer, attempted_bytes);
                return;
            }

            // Inline image paths create pending attachments, not pasted-text blocks.
            if (image_attachments.hasImagePathToken(pasted)) {
                if (!composerBorrowedAsQuery(app)) {
                    try handlePastedBytes(app, agent, pasted, max_input_len);
                    app.input_runtime.paste.buffer.clearRetainingCapacity();
                    return;
                }
                debug_trace.logf("input", "image path paste kept as text reason=menu_borrows_composer", .{});
            }

            const text = try app.alloc.dupe(u8, pasted);
            var text_owned_by_block = false;
            errdefer if (!text_owned_by_block) app.alloc.free(text);

            if (!paste_blocks.shouldUsePlaceholder(text)) {
                const start = if (app.input_runtime.edit_state.selectionRange()) |selection|
                    selection.start
                else
                    app.input_runtime.edit_state.cursor;
                switch (try app.input_runtime.replacementState(&agent.pending_images).replaceSelectionOrInsertPastedSliceBounded(
                    app.alloc,
                    text,
                    max_input_len,
                )) {
                    .inserted => maybeOpenPastedSkillMenu(app, start, start + text.len),
                    .inactive => unreachable,
                    .limit_exceeded => try input_limit_feedback.report(App, app, .composer, text.len),
                }
                app.input_runtime.paste.buffer.clearRetainingCapacity();
                app.alloc.free(text);
                return;
            }

            const line_count = paste_blocks.countLines(text);
            const id = app.input_runtime.entities.next_paste_id;

            var buf: [64]u8 = undefined;
            const placeholder = try paste_blocks.formatPlaceholder(&buf, id, line_count);
            const replacement = app.input_runtime.replacementState(&agent.pending_images);
            if (!replacement.canReplaceSelectionOrInsert(text.len, max_input_len)) {
                try input_limit_feedback.report(App, app, .composer, text.len);
                app.input_runtime.paste.buffer.clearRetainingCapacity();
                app.alloc.free(text);
                return;
            }
            try app.input_runtime.entities.pasted_blocks.ensureUnusedCapacity(app.alloc, 1);
            try app.input_runtime.edit_state.input.ensureUnusedCapacity(app.alloc, placeholder.len);

            const raw_start = if (app.input_runtime.edit_state.selectionRange()) |selection|
                selection.start
            else
                app.input_runtime.edit_state.cursor;
            std.debug.assert(try replacement.replaceSelectionOrInsertPastedSliceBounded(
                app.alloc,
                placeholder,
                max_input_len,
            ) == .inserted);
            app.input_runtime.entities.registerPastedBlockAssumeCapacity(.{
                .id = id,
                .text = text,
                .line_count = line_count,
                .span = .{
                    .raw_start = raw_start,
                    .raw_end = raw_start + placeholder.len,
                },
            });
            text_owned_by_block = true;
            app.input_runtime.entities.next_paste_id += 1;
            if (comptime @hasDecl(@TypeOf(app.input_runtime), "historyBoundary")) {
                app.input_runtime.historyBoundary(app.alloc);
            }
            app.input_runtime.paste.buffer.clearRetainingCapacity();
        }

        /// The paste buffer as the composer inserts it: without its first
        /// space right after an image's own separator, which stands in for
        /// it. Every later step, from the size check to the image tokens'
        /// offsets, measures this text. Borrows the paste buffer.
        fn pastedTextAtCursor(app: *App) []const u8 {
            const pasted = app.input_runtime.paste.buffer.items;
            if (app.input_runtime.edit_state.selectionRange() != null) return pasted;
            return app.input_runtime.entities.textToPasteAt(
                app.input_runtime.edit_state.input.items,
                app.input_runtime.edit_state.cursor,
                pasted,
            );
        }

        /// Pastes clipboard text the way a composer paste lands, for Ctrl+V with no
        /// clipboard image.
        pub fn insertClipboardText(app: *App, agent: *AppAgent, text: []const u8, max_input_len: usize) !void {
            try pasteDecodedText(app, agent, composerTarget(app, agent, max_input_len), text, max_input_len);
        }

        pub fn handlePastedBytes(app: *App, agent: *AppAgent, bytes: []const u8, max_input_len: usize) !void {
            var stage: ImagePasteStage = .{};
            defer stage.deinit(app.alloc);

            const first_image_id = app.peekNextImageId(agent);
            var prev: usize = 0;
            var i: usize = 0;
            while (i < bytes.len) {
                while (i < bytes.len and image_attachments.isWhitespace(bytes[i])) : (i += 1) {}
                if (i >= bytes.len) break;
                const start = i;
                i = image_attachments.nextShellTokenEnd(bytes, start);
                const raw = bytes[start..i];
                if (image_attachments.splitImagePathToken(raw)) |token| {
                    const maybe_img = image_attachments.load_inline_image_attachment(
                        app.alloc,
                        app.workspace_root,
                        token,
                    ) catch |err| switch (err) {
                        error.OutOfMemory => return err,
                        else => null,
                    };
                    if (maybe_img) |img| {
                        var attached = img;
                        var owns_attached = true;
                        defer if (owns_attached) {
                            image_attachments.discardImageAttachment(app.alloc, attached);
                        };

                        const id = std.math.add(
                            usize,
                            first_image_id,
                            stage.images.items.len,
                        ) catch return error.ImageIdOverflow;
                        attached.id = id;
                        switch (try image_attachments.captureImageAttachmentForAdmission(App, app, &attached)) {
                            .captured => {},
                            .rejected => continue,
                        }

                        var ph_buf: [32]u8 = undefined;
                        const placeholder = try image_attachments.formatImagePlaceholder(&ph_buf, id);
                        try stage.replacement.appendSlice(app.alloc, bytes[prev..start]);
                        const relative_start = stage.replacement.items.len;
                        try stage.replacement.appendSlice(app.alloc, placeholder);
                        try stage.tokens.append(app.alloc, .{
                            .span = .{
                                .raw_start = relative_start,
                                .raw_end = relative_start + placeholder.len,
                            },
                            .id = id,
                        });
                        try stage.replacement.appendSlice(app.alloc, token.suffix);
                        try stage.images.append(app.alloc, attached);
                        owns_attached = false;
                        prev = i;
                    }
                }
            }
            try stage.replacement.appendSlice(app.alloc, bytes[prev..]);
            if (app.input_runtime.edit_state.input.items.len == 0 and
                agent.pending_images.items.len == 0 and
                stripPastedImageSlashPrefix(&stage))
            {
                debug_trace.logf("input", "event=image_slash_prefix_consumed reason=pasted_slash_command", .{});
            }

            const image_count = stage.images.items.len;
            const start = if (app.input_runtime.edit_state.selectionRange()) |selection|
                selection.start
            else
                app.input_runtime.edit_state.cursor;
            if (image_count == 0) {
                switch (try app.input_runtime.replacementState(&agent.pending_images).replaceSelectionOrInsertPastedSliceBounded(
                    app.alloc,
                    stage.replacement.items,
                    max_input_len,
                )) {
                    .inserted => {
                        app.input_runtime.input_limit_rejection = input_limit_rejection.clear();
                        maybeOpenPastedSkillMenu(
                            app,
                            start,
                            start + stage.replacement.items.len,
                        );
                    },
                    .inactive => unreachable,
                    .limit_exceeded => try input_limit_feedback.report(
                        App,
                        app,
                        .composer,
                        bytes.len,
                    ),
                }
                return;
            }

            const replacement = app.input_runtime.replacementState(&agent.pending_images);
            if (!replacement.canReplaceSelectionOrInsert(
                stage.replacement.items.len,
                max_input_len,
            )) {
                try input_limit_feedback.report(App, app, .composer, bytes.len);
                return;
            }
            // The images matter more than the space after them: a draft with
            // room for only the paste gets the paste alone.
            if (replacement.canReplaceSelectionOrInsert(stage.replacement.items.len + 1, max_input_len)) {
                const insert_end = if (app.input_runtime.edit_state.selectionRange()) |selection|
                    selection.end
                else
                    app.input_runtime.edit_state.cursor;
                try stage.separateTrailingImage(app.alloc, app.input_runtime.edit_state.input.items, insert_end);
            }

            const next_image_id = std.math.add(
                usize,
                first_image_id,
                image_count,
            ) catch return error.ImageIdOverflow;

            try app.input_runtime.edit_state.input.ensureUnusedCapacity(app.alloc, stage.replacement.items.len);
            try agent.pending_images.ensureUnusedCapacity(app.alloc, image_count);
            try app.input_runtime.entities.image_tokens.ensureUnusedCapacity(app.alloc, image_count);

            if (image_count > 0 and agent.pending_images.items.len > 0) {
                std.debug.assert(
                    agent.pending_images.items[agent.pending_images.items.len - 1].id <
                        stage.images.items[0].id,
                );
            }

            const consume_image_slash = agent.pending_images.items.len == 0 and
                app.input_runtime.edit_state.selectionRange() == null and
                start == app.input_runtime.edit_state.input.items.len and
                isBareImageSlashPrefix(app.input_runtime.edit_state.input.items);
            if (consume_image_slash) {
                debug_trace.logf("input", "event=image_slash_prefix_consumed reason=pasted_image_attachment", .{});
                // Nothing may fail once the draft is cleared: the room is
                // reserved above, and the paste ends in a history boundary,
                // so the text goes in without an undo entry to allocate.
                app.input_runtime.inputResetState().clearCurrent(app.alloc);
                app.input_runtime.insertionState().insertSliceAssumeCapacity(app.alloc, stage.replacement.items);
            } else {
                std.debug.assert(try replacement.replaceSelectionOrInsertPastedSliceBounded(
                    app.alloc,
                    stage.replacement.items,
                    max_input_len,
                ) == .inserted);
            }
            const structured_start: usize = if (consume_image_slash) 0 else start;
            for (stage.images.items) |image| {
                agent.pending_images.appendAssumeCapacity(image);
            }
            stage.images.clearRetainingCapacity();
            for (stage.tokens.items) |token| {
                app.input_runtime.entities.registerImageTokenAssumeCapacity(.{
                    .span = .{
                        .raw_start = structured_start + token.span.raw_start,
                        .raw_end = structured_start + token.span.raw_end,
                    },
                    .id = token.id,
                    .owns_trailing_separator = token.owns_trailing_separator,
                });
            }

            for (0..image_count) |offset| {
                const committed_id = app.nextImageId(agent);
                std.debug.assert(committed_id == first_image_id + offset);
            }
            std.debug.assert(app.peekNextImageId(agent) == next_image_id);

            if (image_count > 0) {
                if (comptime @hasDecl(@TypeOf(app.input_runtime), "historyBoundary")) {
                    app.input_runtime.historyBoundary(app.alloc);
                }
            }
            app.input_runtime.input_limit_rejection = input_limit_rejection.clear();
            maybeOpenPastedSkillMenu(
                app,
                structured_start,
                structured_start + stage.replacement.items.len,
            );
            if (image_count > 0) app.input_runtime.picker.resetFilePickerIndex();
        }

        fn maybeOpenPastedSkillMenu(app: *App, start: usize, end: usize) void {
            if (comptime !@hasField(App, "skills")) return;
            // A pasted `$name` is part of a borrowed query, not a mention.
            if (composerBorrowedAsQuery(app)) return;
            const input = app.input_runtime.edit_state.input.items;
            // The paste can end the `$` mention a menu follows, as `. $beta`
            // after `$alpha` does, so the menu follows the text first.
            app.skills.syncMentionMenu(input, app.input_runtime.edit_state.cursor);
            // A `$` mention can keep the menu open with nothing drawn; a
            // pasted `$name` takes its place, as a typed one does.
            if (app.skills.menuVisible(app.input_runtime.edit_state.input.items)) return;

            var index = @min(start, input.len);
            const limit = @min(end, input.len);
            var paths: file_picker_path.Iterator = .{ .text = input };
            var protected = paths.next();
            while (index < limit) : (index += 1) {
                while (protected) |path| {
                    if (index < path.end) break;
                    protected = paths.next();
                }
                if (protected) |path| {
                    if (index >= path.start) {
                        index = path.end - 1;
                        continue;
                    }
                }
                if (input[index] != '$') continue;
                const query_start = index + 1;
                const query_end = skill_runtime.skillTokenEnd(input, query_start);
                if (query_end == query_start) continue;

                const query = input[query_start..query_end];
                // A finished mention, such as `$alpha.`, opens no menu, so
                // the scan goes on to the next `$`.
                if (!skill_runtime.mentionMenuOpen(app.skills.items, query)) continue;
                app.skills.openMenuAt(.paste, .{ .start = index, .end = query_end }, app.input_runtime.edit_state.input.items);
                return;
            }
        }
    };
}

test "approval amendment paste normalizes line and tab separators to spaces" {
    var storage = [_]u8{ 'o', 'n', 'e', '\r', '\n', 't', 'w', 'o', '\r', 't', 'h', 'r', 'e', 'e', '\n', '\t', 'f', 'o', 'u', 'r' };
    const normalized = normalizeApprovalAmendmentPasteInPlace(&storage);

    try std.testing.expectEqualStrings("one two three  four", normalized);
}
