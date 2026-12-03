const std = @import("std");
const agents = @import("../agents/agents.zig");
const testing_allocator = @import("../shared/testing_allocator.zig");
const ctrl_o_byte: u8 = 15;
const ctrl_p_byte: u8 = 16;
const ctrl_r_byte: u8 = 18;
const ctrl_t_byte: u8 = 20;
const ctrl_v_byte: u8 = 22;
const ctrl_d_byte: u8 = 4;
const file_picker_path = @import("../input/file_picker_path.zig");
const question_prompt = @import("../agent/question_prompt.zig");
const wait_card = @import("../agent/wait_card.zig");
const app_agents_runtime = @import("app_agents_runtime.zig");
const app_auth_runtime = @import("app_auth_runtime.zig");
const app_permission_runtime = @import("app_permission_runtime.zig");
const personal_shortcut_runtime = @import("personal_shortcut_runtime.zig");
const shortcut_rules = @import("../shortcuts/shortcuts.zig");
const app_session_runtime = @import("app_session_runtime.zig");
const app_workspace_runtime = @import("app_workspace_runtime.zig");
const app_commands = @import("app_commands.zig");
const app_worker_runtime = @import("app_worker_runtime.zig");
const app_render_runtime = @import("app_render_runtime.zig");
const auth_runtime = @import("../auth/auth_runtime.zig");
const host = @import("../hosts/host.zig");
const runtime_profile = @import("../hosts/runtime_profile.zig");
const composer_insertion = @import("../input/composer_insertion.zig");
const composer_stash = @import("../input/composer_stash.zig");
const clipboard_read = @import("../images/clipboard_read.zig");
const gesture_state = @import("../input/gesture_state.zig");
const horizontal_navigation = @import("../input/horizontal_navigation.zig");
const info_panel = @import("../input/info_panel.zig");
const input_action = @import("../input/input_action.zig");
const transcript_presentation = @import("../output/transcript_presentation.zig");
const core_input_runtime = @import("../input/runtime.zig");
const input_limit_rejection = @import("../input/input_limit_rejection.zig");
const input_reset = @import("../input/input_reset.zig");
const picker_state = @import("../input/picker_state.zig");
const paste_framing = @import("../input/paste_framing.zig");
const text_scalar = @import("../input/text_scalar.zig");
const io_mod = @import("../shared/io.zig");
const debug_trace = @import("../shared/debug_trace.zig");
const config_runtime = @import("../config/config_runtime.zig");
const text_utils = @import("../shared/text_utils.zig");
const image_attachments = @import("../images/image_attachments.zig");
const image_commands = @import("../images/image_commands.zig");
const model_capabilities = @import("../config/model_capabilities.zig");
const model_cache_runtime = @import("model_cache_runtime.zig");
const permission_request = @import("../permissions/permission_request.zig");
const approval_decision = @import("../permissions/approval_decision.zig");
const permissions = @import("../permissions/permissions.zig");
const session_commands = @import("../session/session_commands.zig");
const session_catalog = @import("../session/session_catalog.zig");
const session_runtime = @import("../session/session.zig");
const session_adapter = @import("../session/session_adapter.zig");
const usage = @import("../../usage/usage.zig");
const usage_host = @import("usage_host.zig");
const skill_runtime = @import("../skills/skill_runtime.zig");
const file_index = @import("../workspace/file_index.zig");
const command_specs = @import("../slash_commands/command_specs.zig");
const command_router = @import("../slash_commands/command_router.zig");
const types = @import("../shared/types.zig");
const worker_runtime = @import("../agent/worker_runtime.zig");
const auto_upgrade = @import("../upgrade/auto_upgrade.zig");
const upgrade_helpers = @import("../upgrade/upgrade_helpers.zig");
const test_ui_input = @import("../../ui/input/runtime.zig");
const visual_layout = @import("../../ui/input/visual_layout.zig");
const cursor_probe = @import("../../ui/terminal/cursor_probe.zig");
const approval_ui = @import("../../ui/footer/approval_ui.zig");
const interaction_state = @import("../../ui/footer/interaction_state.zig");
const approval_prompt = @import("../permissions/approval_prompt.zig");
const picker_presentation = @import("../../ui/footer/picker_presentation.zig");
const render_input = @import("../../ui/footer/render_input.zig");
const info_panel_presentation = @import("../../ui/footer/info_panel_presentation.zig");
const paste_blocks = @import("../input/pasted_blocks.zig");
const registered_entities = @import("../input/registered_entities.zig");
const prompt_history_runtime = @import("prompt_history_runtime.zig");
const prompt_history_store = @import("../session/prompt_history_store.zig");
const shell_runtime = @import("../../ui/shell_runtime.zig");
const render_request = @import("../../ui/render_request.zig");
const transcript_runtime = @import("../../ui/transcript/runtime.zig");
const question_resolution = @import("../../ui/render_engine/question_resolution.zig");
const input_interrupt_runtime = @import("input_interrupt_runtime.zig");
const input_history_runtime = @import("input_history_runtime.zig");
const input_completion_runtime = @import("input_completion_runtime.zig");
const provider_picker_runtime = @import("provider_picker_runtime.zig");
const input_paste_runtime = @import("input_paste_runtime.zig");
const input_submit_runtime = @import("input_submit_runtime.zig");
const input_approval_runtime = @import("input_approval_runtime.zig");
const input_question_runtime = @import("input_question_runtime.zig");
const input_full_transcript_runtime = @import("input_full_transcript_runtime.zig");
const input_selection_runtime = @import("input_selection_runtime.zig");
const input_limit_feedback = @import("input_limit_feedback.zig");
const app_upgrade_runtime = @import("app_upgrade_runtime.zig");

test {
    _ = file_picker_path;
    _ = picker_state;
    _ = input_completion_runtime;
}

const ModelPickerStage = picker_state.ModelPickerStage;
const ToolPermissionDecision = types.ToolPermissionDecision;

pub const file_picker_completion_cap = input_completion_runtime.file_picker_completion_cap;
const ctrl_g_upgrade_byte: u8 = 7;

const classifyResumeFailure = session_catalog.classifyResumeFailure;

const ExplicitModelSelection = struct {
    model: []const u8,
    effort: types.ReasoningEffort,
    fast_mode: bool,
    ultrafast_mode: bool = false,
    has_fast_mode_token: bool = false,
};

const ExplicitModelSelectionParse = union(enum) {
    none,
    invalid,
    selection: ExplicitModelSelection,
};

fn parseExplicitModelSelection(input: []const u8) ExplicitModelSelectionParse {
    const trimmed = std.mem.trim(u8, input, " \t\r\n");
    // The router runs only the lowercase command, so only it switches here.
    if (!std.mem.startsWith(u8, trimmed, "/model")) return .none;
    if (trimmed.len == "/model".len) return .none;
    if (trimmed["/model".len] != ' ' and trimmed["/model".len] != '\t') return .none;

    var tokens: [4][]const u8 = undefined;
    var token_count: usize = 0;
    var iterator = std.mem.tokenizeAny(u8, trimmed["/model".len..], " \t\r\n");
    while (iterator.next()) |token| {
        if (token_count == tokens.len) return .invalid;
        tokens[token_count] = token;
        token_count += 1;
    }
    if (token_count < 2) return .none;

    const effort = types.ReasoningEffort.parse(tokens[1]) orelse return .none;

    if (token_count == 2) {
        return .{ .selection = .{
            .model = tokens[0],
            .effort = effort,
            .fast_mode = false,
            .has_fast_mode_token = false,
        } };
    }

    if (token_count != 3) return .invalid;
    const fast_mode = std.ascii.eqlIgnoreCase(tokens[2], "fast");
    const ultrafast_mode = std.ascii.eqlIgnoreCase(tokens[2], "ultrafast");
    if (!fast_mode and !ultrafast_mode and !std.ascii.eqlIgnoreCase(tokens[2], "normal")) {
        return .invalid;
    }
    return .{ .selection = .{
        .model = tokens[0],
        .effort = effort,
        .fast_mode = fast_mode,
        .ultrafast_mode = ultrafast_mode,
        .has_fast_mode_token = true,
    } };
}

fn validateExplicitModelSelection(selection: ExplicitModelSelection, capabilities: model_capabilities.Capabilities) ExplicitModelSelectionParse {
    if (!model_capabilities.reasoningEffortSupported(capabilities, selection.effort)) return .invalid;
    if (!selection.has_fast_mode_token) return .{ .selection = selection };
    if (selection.ultrafast_mode and !capabilities.supports_ultrafast_mode) return .invalid;
    if (selection.fast_mode and !capabilities.supports_fast_mode) return .invalid;
    if (!selection.fast_mode and !selection.ultrafast_mode and
        !capabilities.supports_fast_mode and !capabilities.supports_ultrafast_mode)
    {
        return .invalid;
    }
    return .{ .selection = selection };
}

test "chord unregistered command text is unknown and never routed" {
    const builtin_commands = @import("../../builtins/commands.zig");
    const parsed = command_router.parse(builtin_commands.slash_registry, "/no-such-command");
    try std.testing.expect(parsed == .unknown);
    const status = command_router.parse(builtin_commands.slash_registry, "/status");
    try std.testing.expectEqual(command_router.ChordCommandRoute.run_now, command_router.chordCommandRoute(status));
}

/// What a keystroke means while the wait card holds the keys. The card's own
/// keys arrive as question actions; every other control byte belongs to its
/// own handler (Ctrl+O, Ctrl+X, Esc), and typed text, Ctrl+V, Ctrl+D,
/// and Tab are ignored so they never reach the view's agent. Composer
/// shortcuts and pastes are dropped where they are routed.
pub const WaitCardKey = union(enum) {
    choose: usize,
    run: void,
    cancel: void,
    ignore: void,
    pass_through: void,
};

pub fn waitCardKey(byte: u8, action: ?question_prompt.Action) WaitCardKey {
    if (action) |typed| switch (typed) {
        .cancel => return .cancel,
        // The decoder submits only on Enter; Ctrl+J has no action, so it
        // passes through below and is dropped with the other composer edits.
        .submit => return .run,
        .select_ordinal => |index| return .{ .choose = index },
        else => {},
    };
    return switch (byte) {
        // Ctrl+V would read the clipboard into the composer the card covers,
        // and Ctrl+D and Tab would edit or complete its hidden draft.
        ctrl_v_byte, ctrl_d_byte, '\t' => .ignore,
        else => if (byte < 0x20) .pass_through else .ignore,
    };
}

pub fn Runtime(comptime App: type) type {
    return struct {
        const AppAgent = if (@hasField(App, "main_agent")) @FieldType(App, "main_agent") else struct {};
        const history_rt = input_history_runtime.HistoryRuntime(App);
        const completion_rt = input_completion_runtime.CompletionRuntime(App);
        const personal_shortcut_rt = personal_shortcut_runtime.Runtime(App);
        const provider_picker_rt = provider_picker_runtime.Runtime(App);
        const paste_rt = input_paste_runtime.PasteEditRuntime(App);
        const submit_rt = input_submit_runtime.SubmitRuntime(App);
        const approval_rt = input_approval_runtime.ApprovalRuntime(App);
        const question_rt = input_question_runtime.QuestionRuntime(App);
        const interrupt_rt = input_interrupt_runtime.InterruptRuntime(App);
        const full_transcript_rt = input_full_transcript_runtime.Runtime(App);

        const ctrl_c_exit_window_ms = gesture_state.ctrl_c_exit_window_ms;
        const ResolvedEscapeRoute = union(enum) {
            done,
            remapped_byte: u8,
        };

        const routeSlashCompletionMove = completion_rt.routeSlashCompletionMove;
        const advanceModelPickerOnSpace = completion_rt.advanceModelPickerOnSpace;
        const routeComposerVertical = completion_rt.routeComposerVertical;
        const routeVisiblePickerMove = completion_rt.routeVisiblePickerMove;
        const navigateModelPicker = completion_rt.navigateModelPicker;
        const cancelApprovalOperation = approval_rt.cancelApprovalOperation;

        const routeApprovalEscapeAction = approval_rt.routeApprovalEscapeAction;
        const routeQuestionEscapeAction = question_rt.routeQuestionEscapeAction;
        const submitQuestionBatch = question_rt.submitQuestionBatch;
        pub const rerenderQuestionBlock = question_rt.rerenderQuestionBlock;
        const finishPaste = paste_rt.finishPaste;
        const finalizePastedBlock = paste_rt.finalizePastedBlock;
        const handlePastedBytes = paste_rt.handlePastedBytes;
        const submit = submit_rt.submit;
        pub const installPromptHistory = history_rt.installPromptHistory;
        pub const loadAndInstallPromptHistory = history_rt.loadAndInstallPromptHistory;

        fn readClipboardText(app: *App) !?[]u8 {
            // Test apps supply a fake reader so tests never read the real clipboard.
            if (comptime @hasDecl(App, "readClipboardText")) return app.readClipboardText(app.alloc);
            if (comptime @hasDecl(App, "clipboard")) return app.clipboard().readText(app.alloc);
            return null;
        }

        /// The notice for a clipboard read that failed. A failed read is not an empty clipboard.
        fn clipboardReadFailureBody(err: anyerror) []const u8 {
            return switch (err) {
                error.ReadTimedOut => "couldn't read the clipboard: it took too long",
                error.ReadTooLarge => "clipboard text is larger than fx can paste",
                else => "couldn't read the clipboard text",
            };
        }

        /// Ctrl+V found no image: paste the clipboard text, or say why it could not.
        fn pasteClipboardTextOrNotice(app: *App, agent: *AppAgent, max_input_len: usize) !void {
            if (!try pasteClipboardText(app, agent, max_input_len)) return;
            syncCatalogMenus(app, agent);
            settleModelPickerDraft(app);
        }

        /// Reads the clipboard text and pastes it into the composer, or shows
        /// why it could not. Returns whether it reached the paste.
        fn pasteClipboardText(app: *App, agent: *AppAgent, max_input_len: usize) !bool {
            const maybe_text = readClipboardText(app) catch |err| {
                debug_trace.logf("input", "ctrl+v clipboard read failed err={s}", .{@errorName(err)});
                try app.writeDomainNotice(.{
                    .topic = "images",
                    .tone = .@"error",
                    .body = clipboardReadFailureBody(err),
                }, true);
                return false;
            };
            defer if (maybe_text) |owned| app.alloc.free(owned);
            const text: []const u8 = maybe_text orelse "";
            if (text.len == 0) {
                debug_trace.logf("input", "ctrl+v clipboard empty", .{});
                try app.writeDomainNotice(.{ .topic = "images", .tone = .neutral, .body = "no image or text found on clipboard" }, true);
                return false;
            }
            debug_trace.logf("input", "ctrl+v clipboard text bytes={d}", .{text.len});
            try paste_rt.insertClipboardText(app, agent, text, max_input_len);
            return true;
        }

        fn insertComposerSliceBounded(
            app: *App,
            agent: *AppAgent,
            bytes: []const u8,
            max_input_len: usize,
            preserve_model_picker: bool,
        ) !composer_insertion.InsertResult {
            const picker_policy: composer_insertion.PickerPolicy = if (preserve_model_picker)
                .preserve
            else
                .clear;
            return app.input_runtime.replacementState(&agent.pending_images).replaceSelectionOrInsertSliceBounded(
                app.alloc,
                bytes,
                max_input_len,
                picker_policy,
            );
        }

        pub fn clearPendingImages(app: *App, agent: *AppAgent) void {
            app.input_runtime.vertical_navigation.reset();
            app.input_runtime.entities.image_tokens.clearRetainingCapacity();
            image_attachments.discardImageSnapshots(app.alloc, agent.pending_images.items);
            for (agent.pending_images.items) |image| {
                types.freeImageAttachment(app.alloc, image);
            }
            agent.pending_images.clearRetainingCapacity();
        }

        pub fn releasePendingImages(app: *App, agent: *AppAgent) void {
            app.input_runtime.vertical_navigation.reset();
            app.input_runtime.entities.image_tokens.clearRetainingCapacity();
            for (agent.pending_images.items) |image| {
                types.freeImageAttachment(app.alloc, image);
            }
            agent.pending_images.clearRetainingCapacity();
        }

        fn routeComposerShortcutAction(app: *App, agent: *AppAgent, action: input_action.ShortcutAction, max_input_len: usize) !void {
            if (forkMenuAsking(agent) and action != .redraw) {
                debug_trace.logf("input", "fork question ignored shortcut reason=not_an_answer", .{});
                return;
            }
            if (waitCardHoldsKeys(app, agent) and action != .redraw) {
                debug_trace.logf("input", "wait card dropped shortcut reason=card_holds_keys", .{});
                return;
            }
            switch (action) {
                .move => |intent| {
                    switch (intent.kind) {
                        .character_left => {
                            app.input_runtime.vertical_navigation.reset();
                            if (!intent.extend_selection and
                                app.input_runtime.edit_state.selectionRange() == null)
                            {
                                if (!paste_rt.composerBorrowedAsQuery(app) and !agent.stream.active and try provider_picker_rt.stepBack(app)) {
                                    app.shell.render_requests.request(.footer);
                                    return;
                                }
                                if (!paste_rt.catalogMenuOwnsComposer(app) and try completion_rt.stepBackModelPicker(app, agent)) {
                                    app.shell.render_requests.request(.footer);
                                    return;
                                }
                            }
                            _ = app.input_runtime.moveInputCursor(intent);
                        },
                        .character_right => {
                            app.input_runtime.vertical_navigation.reset();
                            // In the provider picker the arrows walk columns:
                            // Left reopens the previous one, Right acts as
                            // Enter on the highlighted row. Only from the end
                            // of the text, so Right keeps moving the cursor
                            // while editing.
                            if (!paste_rt.composerBorrowedAsQuery(app) and
                                !intent.extend_selection and
                                app.input_runtime.edit_state.selectionRange() == null and
                                !agent.stream.active and
                                app.input_runtime.edit_state.cursor == app.input_runtime.edit_state.input.items.len and
                                try provider_picker_rt.submit(app))
                            {
                                app.shell.render_requests.request(.footer);
                                return;
                            }
                            if (!usageMenuActive(app) and
                                !intent.extend_selection and
                                app.input_runtime.edit_state.selectionRange() == null)
                            {
                                switch (try completion_rt.autocompleteInlineCompletion(app, agent, max_input_len)) {
                                    .inserted => {
                                        app.shell.render_requests.request(.footer);
                                        return;
                                    },
                                    .inactive => {},
                                    .limit_exceeded => {
                                        try input_limit_feedback.report(App, app, .composer, 1);
                                        app.shell.render_requests.request(.footer);
                                        return;
                                    },
                                }
                            }
                            _ = app.input_runtime.moveInputCursor(intent);
                        },
                        .word_left,
                        .word_right,
                        .line_start,
                        .line_end,
                        .draft_start,
                        .draft_end,
                        .paragraph_up,
                        .paragraph_down,
                        => {
                            completion_rt.abandonModelPickerOptions(app);
                            _ = app.input_runtime.moveInputCursor(intent);
                        },
                        .visual_up,
                        .visual_down,
                        .page_up,
                        .page_down,
                        => {
                            const direction: visual_layout.Direction = switch (intent.kind) {
                                .visual_up, .page_up => .up,
                                .visual_down, .page_down => .down,
                                else => unreachable,
                            };
                            const delta: i32 = if (direction == .up) -1 else 1;
                            try completion_rt.routeComposerVertical(
                                app,
                                agent,
                                direction,
                                delta,
                                intent.extend_selection,
                                intent.kind == .page_up or intent.kind == .page_down,
                            );
                        },
                    }
                    app.shell.render_requests.request(.footer);
                },
                .select_all => {
                    dismissActiveMenusThenRedraw(app, agent);
                    if (app.input_runtime.selectionState().selectAll()) {
                        app.shell.render_requests.request(.footer);
                    }
                },
                .copy_selection => {
                    if (comptime @hasDecl(App, "clipboard")) {
                        if (input_selection_runtime.copySelection(
                            &app.input_runtime.edit_state,
                            app.clipboard(),
                        ) == .copy_failed) {
                            debug_trace.logf(
                                "input",
                                "composer selection copy preserved reason=clipboard_copy_failed",
                                .{},
                            );
                        }
                    }
                },
                .cut_selection => {
                    if (comptime @hasDecl(App, "clipboard")) {
                        switch (input_selection_runtime.cutSelection(
                            app.alloc,
                            app.input_runtime.selectionState(),
                            &agent.pending_images,
                            app.clipboard(),
                        )) {
                            .cut => {
                                dismissActiveMenusThenRedraw(app, agent);
                                syncCatalogMenus(app, agent);
                                app.shell.render_requests.request(.footer);
                            },
                            .copy_failed => debug_trace.logf(
                                "input",
                                "composer selection cut preserved reason=clipboard_copy_failed",
                                .{},
                            ),
                            .delete_failed => debug_trace.logf(
                                "input",
                                "composer selection cut delete skipped reason=delete_failed",
                                .{},
                            ),
                            .inactive, .copied => {},
                        }
                    }
                },
                .undo => {
                    dismissActiveMenusThenRedraw(app, agent);
                    if (try app.input_runtime.undoState().undo(app.alloc)) {
                        syncCatalogMenus(app, agent);
                        app.shell.render_requests.request(.footer);
                    }
                },
                .redo => {
                    dismissActiveMenusThenRedraw(app, agent);
                    if (try app.input_runtime.undoState().redo(app.alloc)) {
                        syncCatalogMenus(app, agent);
                        app.shell.render_requests.request(.footer);
                    }
                },
                .redraw => {
                    if (!composerPickerSurfaceVisible(app, agent) or
                        activeCatalogMenuOwnsByte(app, agent, 12)) return;
                    if (comptime @hasField(App, "pacer") and
                        @hasField(App, "metrics") and
                        @hasDecl(@TypeOf(app.pacer), "discardDeferredPresentationForVisualEpoch"))
                    {
                        _ = try app_render_runtime.Runtime(App).resetVisualEpoch(app, .ctrl_l);
                    }
                },
                .history_next => {
                    try completion_rt.navigatePromptHistory(app, agent, 1);
                    syncCatalogMenus(app, agent);
                    app.shell.render_requests.request(.footer);
                },
                .delete_backward => {
                    if (app.input_runtime.edit_state.input.items.len > 0) {
                        const picker_policy: composer_insertion.PickerPolicy =
                            if (completion_rt.shouldPreserveModelPickerBackspace(app))
                                .preserve
                            else
                                .clear;
                        const changed = app.input_runtime.deletionState(
                            &agent.pending_images,
                        ).delete(app.alloc, .character_left, picker_policy);
                        if (changed) {
                            app.input_runtime.picker.resetFilePickerIndex();
                            syncCatalogMenus(app, agent);
                            app.shell.render_requests.request(.footer);
                        }
                    }
                },
                .delete_forward => {
                    dismissActiveMenusThenRedraw(app, agent);
                    if (app.input_runtime.deletionState(&agent.pending_images).delete(
                        app.alloc,
                        .character_right,
                        .clear,
                    )) {
                        syncCatalogMenus(app, agent);
                        app.shell.render_requests.request(.footer);
                    }
                },
                .delete_word_left => {
                    dismissActiveMenusThenRedraw(app, agent);
                    completion_rt.abandonModelPickerOptions(app);
                    if (app.input_runtime.deletionState(&agent.pending_images).delete(
                        app.alloc,
                        .word_left,
                        .clear,
                    )) {
                        syncCatalogMenus(app, agent);
                        app.shell.render_requests.request(.footer);
                    }
                },
                .delete_whitespace_word_left => {
                    if (try app.input_runtime.killRingState(&agent.pending_images).delete(
                        app.alloc,
                        .whitespace_word_left,
                    )) {
                        syncCatalogMenus(app, agent);
                        app.shell.render_requests.request(.footer);
                    }
                },
                .delete_word_right => {
                    dismissActiveMenusThenRedraw(app, agent);
                    completion_rt.abandonModelPickerOptions(app);
                    if (app.input_runtime.deletionState(&agent.pending_images).delete(
                        app.alloc,
                        .word_right,
                        .clear,
                    )) {
                        syncCatalogMenus(app, agent);
                        app.shell.render_requests.request(.footer);
                    }
                },
                .delete_to_line_start => {
                    dismissActiveMenusThenRedraw(app, agent);
                    if (try app.input_runtime.killRingState(&agent.pending_images).delete(
                        app.alloc,
                        .line_start,
                    )) {
                        syncCatalogMenus(app, agent);
                        app.shell.render_requests.request(.footer);
                    }
                },
                .delete_to_line_end => {
                    dismissActiveMenusThenRedraw(app, agent);
                    if (try app.input_runtime.killRingState(&agent.pending_images).delete(
                        app.alloc,
                        .line_end,
                    )) {
                        syncCatalogMenus(app, agent);
                        app.shell.render_requests.request(.footer);
                    }
                },
                .yank => {
                    // A killed image yanked into a borrowed query would outlive
                    // it, as a pasted one would (`composerBorrowedAsQuery`).
                    const killed_images = app.input_runtime.kill_ring.images.items.len;
                    if (killed_images > 0 and paste_rt.composerBorrowedAsQuery(app)) {
                        debug_trace.logf("input", "yank skipped reason=menu_borrows_composer images={d}", .{killed_images});
                        return;
                    }
                    const first_image_id = app.peekNextImageId(agent);
                    switch (try app.input_runtime.killRingState(&agent.pending_images).yank(
                        app.alloc,
                        first_image_id,
                        max_input_len,
                    )) {
                        .inserted => |image_count| {
                            for (0..image_count) |offset| {
                                const committed_id = app.nextImageId(agent);
                                std.debug.assert(committed_id == first_image_id + offset);
                            }
                            syncCatalogMenus(app, agent);
                            app.shell.render_requests.request(.footer);
                        },
                        .inactive => {},
                        .limit_exceeded => |attempted_bytes| try input_limit_feedback.report(
                            App,
                            app,
                            .composer,
                            attempted_bytes,
                        ),
                    }
                },
                .insert_newline => {
                    if (activeNewlineGuardMenuName(app, agent)) |menu| {
                        debug_trace.logf("input", "insert_newline ignored reason={s}_menu_active", .{menu});
                        return;
                    }
                    dismissActiveMenusThenRedraw(app, agent);
                    switch (try insertComposerSliceBounded(app, agent, "\n", max_input_len, false)) {
                        .inserted => app.shell.render_requests.request(.footer),
                        .inactive => unreachable,
                        .limit_exceeded => try input_limit_feedback.report(App, app, .composer, 1),
                    }
                },
            }
        }

        fn routePrimaryComposerPointerAction(
            app: *App,
            agent: *AppAgent,
            pointer: input_action.MousePointer,
        ) bool {
            if (pointer.kind != .press or pointer.shift or pointer.alt or pointer.ctrl) return false;
            if (!app.shell.footer_viewport.has_frame) return false;

            const prefix_cells: u16 = @intCast(visual_layout.inputPrefix(0).cell_width);
            const position = app.shell.footer_viewport.geometry.inputPointerPosition(
                pointer.row,
                pointer.column,
                prefix_cells,
            ) orelse return false;
            const point = visual_layout.cursorPointAtPosition(.{
                .input = app.input_runtime.edit_state.input.items,
                .cursor = app.input_runtime.edit_state.cursor,
                .terminal_cols = app.shell.layout.cols,
                .pasted_blocks = app.input_runtime.entities.pasted_blocks.items,
                .skill_tokens = app.input_runtime.entities.skill_tokens.items,
            }, position.row_index, position.content_column) orelse return false;

            dismissActiveMenusThenRedraw(app, agent);
            app.input_runtime.vertical_navigation.reset();
            if (app.input_runtime.edit_state.setCursor(point.raw_offset)) {
                app.shell.render_requests.request(.footer);
            }
            return true;
        }

        pub fn expireTerminalInputGestures(app: *App, agent: *AppAgent, now: i64) !void {
            expireCtrlCExitArm(app, now);
            expireEscClearArm(app, now);
            expireEscapeInterruptArm(app, agent, now);
            try endStalledPaste(app, now);
        }

        /// Ends a paste that has had no bytes for a while: its end marker is
        /// lost, so the keys that follow are the person's. Its text is only
        /// part of the paste, so it is dropped. Bytes that wait unread mean
        /// fx was slow to read, not that the sender stopped, so the paste
        /// goes on and the next read moves its clock.
        fn endStalledPaste(app: *App, now: i64) !void {
            if (!app.input_runtime.paste.stalled(now)) return;
            if (terminalInputWaiting(app)) return;
            // A paste with nowhere to go, such as one over a device sign-in,
            // gets the notice it gets when it ends: pasting again won't help.
            const takes_text = paste_rt.captureTakesText(app, app.input_runtime.paste.owner);
            app.input_runtime.paste.resetWithTrace(.stalled);
            app.terminal_input_runtime.resetEscapeDecoder();
            shell_runtime.resumeResizeCursorProbeAfterPaste(&app.terminal_input_runtime.terminal_cursor_probe, now);
            app.shell.render_requests.request(.footer);
            try app.writeDomainNotice(.{
                .topic = "input",
                .tone = if (takes_text) .warning else .neutral,
                .body = if (takes_text) "The paste stopped before it finished, so fx dropped it. Paste again." else input_paste_runtime.no_text_notice,
            }, true);
        }

        fn terminalInputWaiting(app: *App) bool {
            if (comptime !@hasDecl(App, "terminalInputWaiting")) return false;
            return app.terminalInputWaiting();
        }

        fn terminalDecodeContext(
            app: *App,
            agent: *AppAgent,
            paste_active: bool,
        ) input_action.TerminalDecodeContext {
            if (paste_active) {
                return .{
                    .now_ms = 0,
                    .paste_active = true,
                    .cancel_pending = false,
                    .question_freeform_selected = false,
                };
            }
            return .{
                .now_ms = io_mod.milliTimestamp(),
                .paste_active = false,
                .cancel_pending = interrupt_rt.hasActiveOperation(app, agent),
                .question_freeform_selected = agent.question_prompt.isFreeformSelected(),
            };
        }

        /// True when no surface sits above the composer: paste, approval,
        /// question, transcript, agents, pickers, menus, and an open model
        /// picker all keep their own keys.
        fn composerOwnsKeyboard(app: *App, agent: *AppAgent) bool {
            if (comptime agents.hasAgentField(App, "wait_card_prompt")) {
                if (agent.wait_card_prompt.isActive()) return false;
            }
            if (terminalPasteActive(app)) return false;
            if (agent.question_prompt.isActive() or approvalOwnsCurrentSurface(app, agent)) return false;
            if (agentsMenuActive(app) or modelPickerShortcutBlocked(app, agent)) return false;
            if (modelMenuActive(app) or modelPickerDraftStashed(app)) return false;
            if (completion_rt.hasModelQuery(app) or app.input_runtime.effort_menu.active or
                completion_rt.slashCompletionCount(app, agent) > 0) return false;
            return activeCompactCommandMenu(app) == null;
        }

        pub fn prepareTerminalDecode(app: *App, agent: *AppAgent) !?input_action.TerminalDecodeContext {
            if (!try app_worker_runtime.Runtime(App).authorizeInteractiveAdmission(app, agent)) return null;
            const paste_active = terminalPasteActive(app);
            return terminalDecodeContext(app, agent, paste_active);
        }

        fn ingressIgnored(ingress: input_action.TerminalInputIngress) bool {
            const event = ingress.event orelse return false;
            return switch (event) {
                .action => |decoded| decoded.action == .ignore,
                else => false,
            };
        }

        fn ingressCancelPending(ingress: input_action.TerminalInputIngress) bool {
            const event = ingress.event orelse return false;
            return switch (event) {
                .action => |decoded| decoded.cancel_pending,
                else => false,
            };
        }

        pub fn handleTerminalInputIngressWithLimits(
            app: *App,
            ingress: input_action.TerminalInputIngress,
            input_limits: paste_framing.InputLimits,
            max_prompt_history: usize,
        ) !?u8 {
            if (!ingress.has_routing_work()) return null;
            if (ingress.event) |event| {
                const user_key = switch (event) {
                    .paste_byte, .raw => true,
                    .action => |decoded| decoded.action != .ignore,
                };
                if (user_key) app_upgrade_runtime.Runtime(App).noteUserInput(app, io_mod.milliTimestamp());
            }
            if (terminalIngressCancelsPendingFullTranscriptOpen(ingress)) {
                _ = full_transcript_rt.cancelPendingOpenForInput(app);
            }

            defer completion_rt.reconcileFilePicker(app, agents.screenAgentOf(app));
            // Runs first so the file picker reconciles against a restored draft.
            defer settleModelPickerDraft(app);

            const paste_was_active = terminalPasteActive(app);
            defer {
                const paste_is_active = terminalPasteActive(app);
                if (!paste_was_active and paste_is_active) {
                    shell_runtime.suspendResizeCursorProbeForPaste(&app.terminal_input_runtime.terminal_cursor_probe);
                } else if (paste_was_active and !paste_is_active) {
                    shell_runtime.resumeResizeCursorProbeAfterPaste(
                        &app.terminal_input_runtime.terminal_cursor_probe,
                        io_mod.milliTimestamp(),
                    );
                }
            }

            if (ingress.interrupts_pending_text and
                text_scalar.hasPending(app.input_runtime.text_scalar))
            {
                input_reset.resetPendingTextScalarWithTrace(
                    &app.input_runtime.text_scalar,
                    "interrupted_by_non_text_input",
                );
            }

            // The open agent list takes every key first: the agent it shows
            // is a preview.
            if (ingress.event) |event| {
                if (try routeAgentsMenuInput(app, event, ingress.chord != null)) return ingress.replay_byte_after_routing;
            }

            // A chord the profile binds claims its key before the original
            // event routes. A replayed byte arrives as its own ingress without
            // a chord, so a byte such as 6 never reads as Ctrl+F here.
            if (ingress.chord) |chord| {
                if (!ingressCancelPending(ingress) and try routeBoundChord(app, agents.screenAgentOf(app), chord)) return null;
                // A named key that fx ignores, such as an unbound Alt chord or
                // a bound one that does not run while a turn runs, is still a
                // key the person pressed, so it ends every armed double press.
                if (ingressIgnored(ingress)) endArmedPresses(app, "ignored_key");
            }

            var replay_byte = ingress.replay_byte_after_routing;
            if (ingress.event) |event| {
                switch (event) {
                    .paste_byte => |byte| {
                        const routed = try routeActivePasteByte(app, byte);
                        std.debug.assert(routed);
                    },
                    .raw => |raw| try handleRawTerminalInputWithLimits(
                        app,
                        agents.screenAgentOf(app),
                        raw,
                        input_limits,
                        max_prompt_history,
                    ),
                    .action => |decoded| {
                        switch (try routeResolvedEscapeAction(
                            app,
                            decoded.action,
                            decoded.composer_shortcut,
                            decoded.approval_focused_edit,
                            decoded.question_action,
                            decoded.cancel_pending,
                            input_limits.composer_bytes,
                        )) {
                            .done => {},
                            .remapped_byte => |byte| {
                                std.debug.assert(replay_byte == null);
                                replay_byte = byte;
                            },
                        }
                    },
                }
            }
            return replay_byte;
        }

        /// Applies the theme monitor's reply deadlines. Like an escape
        /// sequence, a reply whose rest waits unread was only read late, so a
        /// due deadline waits while terminal bytes wait.
        pub fn pollThemeMonitor(app: *App, now: i64) void {
            const monitor = &app.terminal_input_runtime.terminal_theme_monitor;
            if (monitor.due(now) and terminalInputWaiting(app)) return;
            monitor.poll(now);
        }

        /// Applies the cursor probe's reply deadlines, with the same rule.
        pub fn pollCursorProbe(app: *App, now: i64) cursor_probe.PollResult {
            const probe = &app.terminal_input_runtime.terminal_cursor_probe;
            if (probe.due(now) and terminalInputWaiting(app)) return .none;
            return probe.poll(now);
        }

        /// Ends an escape sequence that has had no bytes for its timeout, such
        /// as a lone Esc. Bytes that wait unread mean fx was slow to read, not
        /// that the sequence stopped, so it waits and the next read may finish
        /// it: an arrow key's tail then stays an arrow key, not Esc and text.
        pub fn flushQuietTerminalAction(app: *App, now: i64, timeout_ms: i64) input_action.TerminalInputIngress {
            if (app.terminal_input_runtime.terminalActionFlushDue(now, timeout_ms) and terminalInputWaiting(app)) return .{};
            return app.terminal_input_runtime.flushTerminalAction(now, timeout_ms, terminalPasteActive(app));
        }

        pub fn flushPendingEscape(app: *App, agent: *AppAgent, input_escape_timeout_ms: i64) !void {
            const now = io_mod.milliTimestamp();
            try expireTerminalInputGestures(app, agent, now);
            const ingress = flushQuietTerminalAction(app, now, input_escape_timeout_ms);
            if (ingress.event) |event| {
                app_upgrade_runtime.Runtime(App).noteUserInput(app, now);
                switch (event) {
                    .action => |decoded| {
                        std.debug.assert(decoded.action == .escape);
                        disarmCtrlCExit(app, "semantic_action");
                        defer settleModelPickerDraft(app);
                        try resolveEscape(app, agent, decoded.cancel_pending, now);
                    },
                    .paste_byte, .raw => unreachable,
                }
            }
        }

        pub fn handleTerminalByteAcrossSessionTransition(
            app: *App,
            byte: u8,
            input_limits: paste_framing.InputLimits,
            max_prompt_history: usize,
        ) !void {
            const session_rt = app_session_runtime.Runtime(App);
            defer session_rt.finishDeferredSessionInputReplay(app, agents.screenAgentOf(app));
            while (true) {
                if (agents.screenAgentOf(app).session_persistence.pending_live_session_policy != null or
                    app.terminal_input_runtime.hasDeferredSessionInput())
                {
                    app_upgrade_runtime.Runtime(App).noteUserInput(app, io_mod.milliTimestamp());
                    if (try app.terminal_input_runtime.deferSessionInputByte(app.alloc, byte, input_limits.composer_bytes)) return;
                    if (agents.screenAgentOf(app).session_persistence.pending_live_session_policy != null) {
                        try session_rt.cancelPendingLiveSessionForInputLimit(app, agents.screenAgentOf(app));
                    }
                    app.terminal_input_runtime.allowCurrentDeferredSessionInputForReplay();
                }
                _ = try flushDeferredSessionInput(app, input_limits, max_prompt_history);
                if (app.should_exit) return;
                if (agents.screenAgentOf(app).session_persistence.pending_live_session_policy == null and
                    !app.terminal_input_runtime.hasDeferredSessionInput()) break;
            }
            try handleTerminalByteWithLimits(app, byte, input_limits, max_prompt_history);
        }

        pub fn flushDeferredSessionInput(
            app: *App,
            input_limits: paste_framing.InputLimits,
            max_prompt_history: usize,
        ) !bool {
            var delivered = false;
            while (!app.should_exit and agents.screenAgentOf(app).session_persistence.pending_live_session_policy == null) {
                const item = app.terminal_input_runtime.takeDeferredSessionInput() orelse break;
                delivered = true;
                switch (item) {
                    .byte => |byte| try handleTerminalByteWithLimits(app, byte, input_limits, max_prompt_history),
                    .delivery_epoch => try settleTerminalPasteDeliveryEpochWithLimits(app, agents.screenAgentOf(app), input_limits),
                }
            }
            if (app.should_exit) {
                const dropped = app.terminal_input_runtime.discardDeferredSessionInput();
                if (dropped > 0) debug_trace.logf("input", "deferred session input dropped bytes={d} reason=quit", .{dropped});
            }
            return delivered;
        }

        pub fn handleTerminalByte(app: *App, byte: u8, max_input_len: usize, max_prompt_history: usize) !void {
            return handleTerminalByteWithLimits(
                app,
                byte,
                paste_framing.InputLimits.single(max_input_len),
                max_prompt_history,
            );
        }

        pub fn handleTerminalByteWithLimits(
            app: *App,
            byte: u8,
            input_limits: paste_framing.InputLimits,
            max_prompt_history: usize,
        ) !void {
            var context = try prepareTerminalDecode(app, agents.screenAgentOf(app)) orelse return;
            var ingress = app.terminal_input_runtime.decodeTerminalByte(
                byte,
                context,
            );
            while (true) {
                const replay_byte = try handleTerminalInputIngressWithLimits(
                    app,
                    ingress,
                    input_limits,
                    max_prompt_history,
                );
                const replay = replay_byte orelse return;
                context = try prepareTerminalDecode(app, agents.screenAgentOf(app)) orelse return;
                ingress = app.terminal_input_runtime.decodeReplayedTerminalByte(replay, context);
            }
        }

        pub fn terminalPasteActive(app: *const App) bool {
            return app.input_runtime.paste.active();
        }

        fn terminalIngressCancelsPendingFullTranscriptOpen(
            ingress: input_action.TerminalInputIngress,
        ) bool {
            const event = ingress.event orelse return false;
            return switch (event) {
                .paste_byte, .raw => true,
                .action => |decoded| decoded.action != .toggle_full_transcript,
            };
        }

        pub fn routeActivePasteIngressByteWithLimits(
            app: *App,
            byte: u8,
            input_limits: paste_framing.InputLimits,
            max_prompt_history: usize,
        ) !bool {
            if (!terminalPasteActive(app)) return false;
            const replay_byte = try handleTerminalInputIngressWithLimits(
                app,
                .{ .event = .{ .paste_byte = byte } },
                input_limits,
                max_prompt_history,
            );
            std.debug.assert(replay_byte == null);
            return true;
        }

        pub fn settleTerminalPasteDeliveryEpochWithLimits(
            app: *App,
            agent: *AppAgent,
            input_limits: paste_framing.InputLimits,
        ) !void {
            const paste_was_active = terminalPasteActive(app);
            if (!paste_was_active) return;
            defer if (!terminalPasteActive(app)) {
                shell_runtime.resumeResizeCursorProbeAfterPaste(
                    &app.terminal_input_runtime.terminal_cursor_probe,
                    io_mod.milliTimestamp(),
                );
            };

            if (app.input_runtime.paste.active()) {
                const settled = try paste_rt.settlePasteDeliveryEpoch(
                    app,
                    agent,
                    input_limits.forOwner(app.input_runtime.paste.owner),
                );
                if (settled and !app.input_runtime.paste.active()) {
                    syncCatalogMenus(app, agent);
                    settleModelPickerDraft(app);
                }
            }
        }

        /// Takes a finished clipboard read and attaches its image to the
        /// agent that asked, on screen or hidden, or for Ctrl+V with no
        /// image pastes the clipboard text there. While a menu or the model
        /// picker holds the composer the read waits, and lands once it
        /// closes (`tests/tla/clipboard_read/ClipboardRead.tla`
        /// PickerComposerUntouched). It also waits for a bracketed paste
        /// that is still arriving, which owns the paste buffer the text
        /// goes through, and for a scrollback handoff: a hidden agent's
        /// transcript must not be swapped onto the screen its rows still
        /// own, as `tickChildren` waits (`ClipboardRead.tla`
        /// NoSwapDuringHandoff).
        pub fn collectClipboardImageFacts(app: *App) !void {
            if (comptime !@hasField(App, "clipboard_read")) return;
            if (paste_rt.composerBorrowedAsQuery(app)) return;
            if (app.input_runtime.paste.owner != .none) return;
            if (app.shell.sessionScrollbackHandoffPending()) return;
            var finished = app.clipboard_read.take() orelse return;
            defer finished.outcome.deinit(app.alloc);
            const images = image_commands.Commands(App);
            const requester = finished.requester orelse return images.dropClipboard(app, &finished.outcome);
            if (!try app_agents_runtime.Runtime(App).withAgentDraft(app, requester, &finished, finishClipboardIn)) {
                try images.dropClipboard(app, &finished.outcome);
            }
        }

        fn finishClipboardIn(finished: *clipboard_read.Finished, app: *App, draft: ?*composer_stash.State) anyerror!void {
            if (finished.outcome == .no_image and finished.on_no_image == .paste_text) {
                return pasteClipboardTextInto(app, draft);
            }
            try image_commands.Commands(App).finishClipboard(app, &finished.outcome, draft);
        }

        fn composerByteLimit() usize {
            return if (comptime @hasDecl(App, "input_limits"))
                App.input_limits.composer_bytes
            else if (comptime @hasDecl(App, "input_byte_limit"))
                App.input_byte_limit
            else
                std.math.maxInt(usize);
        }

        /// The input state besides the draft that a composer paste resets:
        /// `openPasteCapture` clears the gestures, the input limit notice,
        /// a character half typed, and the terminal's escape decoder, and
        /// the insertion reconciles the picker. All of it belongs to the
        /// agent on screen, so a paste into a hidden agent's draft runs on
        /// this scratch state instead, as `DraftComposer` in
        /// `image_commands.zig` keeps a scratch picker.
        const HiddenPasteScratch = struct {
            const EscapeDecoder = @FieldType(@FieldType(App, "terminal_input_runtime"), "terminal_action_decoder");

            picker: picker_state.State = .{},
            gestures: gesture_state.State = .{},
            input_limit_rejection: input_limit_rejection.State = .{},
            text_scalar: text_scalar.State = .{},
            escape_decoder: EscapeDecoder = .{},

            /// Puts this state in the place of the screen's, or back.
            fn swap(self: *HiddenPasteScratch, app: *App) void {
                std.mem.swap(picker_state.State, &app.input_runtime.picker, &self.picker);
                std.mem.swap(gesture_state.State, &app.input_runtime.gestures, &self.gestures);
                std.mem.swap(input_limit_rejection.State, &app.input_runtime.input_limit_rejection, &self.input_limit_rejection);
                std.mem.swap(text_scalar.State, &app.input_runtime.text_scalar, &self.text_scalar);
                std.mem.swap(EscapeDecoder, &app.terminal_input_runtime.terminal_action_decoder, &self.escape_decoder);
            }
        };

        /// Ctrl+V's read found no image: pastes the clipboard text where the
        /// agent in context keeps its draft. A hidden agent's stashed draft
        /// takes the composer's place for the paste, as an agent switch
        /// moves it, so the text lands by the same paste rules, and the
        /// rest of the state the paste touches is scratch.
        fn pasteClipboardTextInto(app: *App, draft: ?*composer_stash.State) !void {
            const agent = agents.screenAgentOf(app);
            const max_input_len = composerByteLimit();
            const hidden = draft orelse return pasteClipboardTextOrNotice(app, agent, max_input_len);

            const skill_menu_was_open = if (comptime @hasField(App, "skills")) app.skills.menu.active else false;
            var scratch: HiddenPasteScratch = .{};
            scratch.swap(app);
            var shown = composer_stash.State.capture(app.input_runtime.composerStashView());
            hidden.restore(app.alloc, app.input_runtime.composerStashView());
            defer {
                hidden.* = composer_stash.State.capture(app.input_runtime.composerStashView());
                shown.restore(app.alloc, app.input_runtime.composerStashView());
                scratch.swap(app);
                scratch.picker.deinit(app.alloc);
                // A `$name` pasted into a hidden draft opens no skill menu over the composer on screen.
                if (comptime @hasField(App, "skills")) {
                    if (!skill_menu_was_open and app.skills.menu.active) app.skills.closeMenu();
                }
            }
            _ = try pasteClipboardText(app, agent, max_input_len);
        }

        pub const prepareFilePicker = completion_rt.prepareFilePicker;
        pub const collectFilePickerFacts = completion_rt.collectFilePickerFacts;
        pub const holdFrameForFileListing = completion_rt.holdFrameForFileListing;
        pub const fileListingHoldPending = completion_rt.fileListingHoldPending;

        pub fn handleByte(app: *App, byte: u8, max_input_len: usize, max_prompt_history: usize) !void {
            return handleTerminalByteWithLimits(
                app,
                byte,
                paste_framing.InputLimits.single(max_input_len),
                max_prompt_history,
            );
        }

        fn routeActivePasteByte(
            app: *App,
            byte: u8,
        ) !bool {
            if (app.input_runtime.paste.active()) {
                try paste_rt.handleActivePasteByte(app, byte);
                return true;
            }
            return false;
        }

        fn handleRawTerminalInputWithLimits(
            app: *App,
            agent: *AppAgent,
            raw: input_action.RawTerminalInput,
            input_limits: paste_framing.InputLimits,
            max_prompt_history: usize,
        ) !void {
            const byte = raw.byte;
            const max_input_len = input_limits.composer_bytes;
            // Fire the max-level cue only when the slash menu becomes visible.
            const slash_menu_was_visible = slashMenuVisibleForCue(app, agent);
            defer announceSlashMenuOpened(app, agent, slash_menu_was_visible);
            if (try routeActivePasteByte(app, byte)) return;

            // The Enter beside the keystroke that answered a card must not
            // submit the draft the card hid; any other key is its own.
            if (dropEnterAfterCardAnswer(app, agent, byte)) return;

            if (byte != 3 and byte != 0x1b) disarmCtrlCExit(app, "raw_input");

            // Non-escape input disarms the pending double-Escape clear.
            if (byte != 0x1b) {
                if (disarmEscapeClear(app)) {
                    app.shell.render_requests.request(.footer);
                }
                _ = disarmEscapeInterrupt(app, "raw_input");
            }

            // Ctrl-Z arrives as raw byte 26 (ISIG disabled); kitty remaps here too.
            if (byte == 26) {
                try app.suspendToJobControl();
                return;
            }

            if (comptime runtime_profile.allows(App, .native_auth)) {
                if (!modalPromptShows(app, agent)) {
                    if (try app_auth_runtime.Runtime(App).routeAuthPickerByte(app, agent, byte)) return endArmedExitOnCtrlC(app, byte);
                }
            }
            if (try full_transcript_rt.routeByte(app, agent, byte)) return endArmedExitOnCtrlC(app, byte);
            if (try routeActiveModalInput(app, agent, raw, input_limits.decision_bytes)) return endArmedExitOnCtrlC(app, byte);
            if (byte >= 0x80) {
                try handleTextByte(app, agent, .composer, byte, max_input_len);
                return;
            }
            if (try routeUpgradeShortcut(app, agent, byte)) return;
            // A byte the wait card lets through moves no picker and closes no
            // menu behind it; `routeComposerShortcutAction` drops the edit.
            const card_holds_keys = waitCardHoldsKeys(app, agent);
            if (!card_holds_keys and try routePickerControlByte(app, agent, byte)) return;

            if (!card_holds_keys and
                isComposerEditingByte(byte, raw.composer_shortcut) and
                !activeCatalogMenuOwnsByte(app, agent, byte) and
                dismissActiveMenusForComposerEdit(app, agent))
            {
                app.shell.render_requests.request(.footer);
            }
            try handleComposerByte(
                app,
                agent,
                byte,
                raw.composer_shortcut,
                max_input_len,
                max_prompt_history,
            );
        }

        fn routeResolvedEscapeAction(
            app: *App,
            decoded: input_action.Action,
            composer_shortcut: ?input_action.ShortcutAction,
            approval_focused_edit: ?approval_decision.DraftAction,
            question_action: ?question_prompt.Action,
            was_cancel_pending: bool,
            max_input_len: usize,
        ) !ResolvedEscapeRoute {
            const resolved = decoded;
            // A semantic key, such as an arrow, Home, or Ctrl+T, ends every
            // armed double press, as a typed key does, so Esc, Left, Esc keeps
            // the draft. Esc ends only the Ctrl+C exit: it is the second press
            // of its own two. A remapped byte is routed as its byte later,
            // and a named key that fx ignores ends the armed presses where
            // its chord is read, so neither ends them here. Mouse reports and
            // paste markers are no key at all (`notAKey`).
            switch (resolved) {
                .remapped_byte, .ignore => {},
                .escape => disarmCtrlCExit(app, "semantic_action"),
                else => if (!notAKey(resolved)) endArmedPresses(app, "semantic_action"),
            }

            if (resolved == .escape) {
                if (try full_transcript_rt.routeAction(app, agents.screenAgentOf(app), resolved)) {
                    _ = disarmEscapeInterrupt(app, "full_transcript");
                    return .done;
                }
                const now = io_mod.milliTimestamp();
                expireEscClearArm(app, now);
                try resolveEscape(app, agents.screenAgentOf(app), was_cancel_pending, now);
                return .done;
            }

            // A prompt over the sign-in or key picker hides it, so the picker
            // sees none of its keys. A paste is never the picker's keys: the
            // paste start below captures it whole.
            if (authPickerTakesAction(app, resolved)) return .done;

            if (try full_transcript_rt.routeAction(app, agents.screenAgentOf(app), resolved)) {
                // A Kitty Ctrl+C or Ctrl+L arrives as its byte, which the
                // transcript takes as its own key. Either ends every armed
                // double press, as the raw byte does.
                switch (resolved) {
                    .remapped_byte => |byte| {
                        if (byte == 3) endArmedExitOnCtrlC(app, byte) else disarmCtrlCExit(app, "raw_input");
                        if (disarmEscapeClear(app)) app.shell.render_requests.request(.footer);
                        _ = disarmEscapeInterrupt(app, "raw_input");
                    },
                    else => {},
                }
                return .done;
            }

            // Ctrl+X opens the agent list whatever the composer holds. It
            // works while a prompt is open: the prompt belongs to the agent
            // on screen, and comes back with it. The open list takes the key
            // first, as Esc, in `routeAgentsMenuInput`.
            if (resolved == .open_agent_list) {
                if (comptime @hasDecl(App, "openAgentsMenu")) {
                    const screen_agent = agents.screenAgentOf(app);
                    if (forkMenuAsking(screen_agent)) {
                        debug_trace.logf("input", "open_agent_list refused reason=fork_question", .{});
                        return .done;
                    }
                    if (agentsMenuRefusal(app)) |reason| {
                        // The key is gone, and the trace is the only record:
                        // the footer shows the switch key itself only once
                        // another agent exists.
                        debug_trace.logf("input", "open_agent_list refused reason={s}", .{reason});
                        return .done;
                    }
                    _ = cancelEffortMenu(app, "agent_list_opened");
                    dismissActiveMenusThenRedraw(app, screen_agent);
                    // The list sets the draft aside itself, so the draft a
                    // Ctrl+P or a card's model picker holds goes back to the
                    // composer first, and a card's picker drops its target.
                    _ = exitModelPickerShortcutIfActive(app, screen_agent, "agent_list_opened");
                    try app.openAgentsMenu();
                }
                return .done;
            }

            if (resolved == .paste_start) {
                const screen_agent = agents.screenAgentOf(app);
                if (comptime runtime_profile.allows(App, .native_auth) and
                    @hasDecl(@TypeOf(app.auth), "signInCodeEntryActive"))
                {
                    // A sign-in that takes a code opens its code entry for
                    // the paste, unless a prompt hides it.
                    if (!modalPromptShows(app, screen_agent)) app_auth_runtime.Runtime(App).openCodeEntryForPaste(app);
                }
                if (forkMenuAsking(screen_agent)) {
                    debug_trace.logf("input", "fork question ignored action=paste_start reason=not_an_answer", .{});
                } else if (waitCardHoldsKeys(app, screen_agent)) {
                    // The paste goes to the card's prompt owner, which drops it.
                    debug_trace.logf("input", "wait card dropped paste reason=card_holds_keys", .{});
                }
                // Only a paste into the composer closes the menus over it. A
                // prompt or a card takes the paste as its own input, and a
                // sign-in's entry takes it whole, so the menus and the
                // sign-in behind them stay.
                if (paste_rt.pasteCaptureTarget(app, screen_agent, max_input_len).owner == .composer) {
                    dismissActiveMenusThenRedraw(app, screen_agent);
                }
                paste_rt.beginPaste(app, screen_agent, max_input_len);
                return .done;
            }

            if (resolved == .paste_end) {
                return .done;
            }

            switch (resolved) {
                .remapped_byte => |byte| return .{ .remapped_byte = byte },
                else => {},
            }

            // The open agent list covers the prompt, and its search box
            // takes the keys it passes on.
            if (agents.screenAgentOf(app).question_prompt.isActive() and !agentsMenuActive(app)) {
                try question_rt.routeQuestionEscapeAction(
                    app,
                    agents.screenAgentOf(app),
                    resolved,
                    question_action,
                );
                return .done;
            }

            if (agents.screenAgentOf(app).approval_prompt.isActive() and !agentsMenuActive(app)) {
                try approval_rt.routeApprovalEscapeAction(
                    app,
                    agents.screenAgentOf(app),
                    resolved,
                    approval_focused_edit,
                );
                return .done;
            }

            if (resolved == .mouse_pointer and
                routePrimaryComposerPointerAction(app, agents.screenAgentOf(app), resolved.mouse_pointer))
            {
                return .done;
            }

            if ((resolved == .cursor_left or resolved == .cursor_right) and
                waitCardHoldsKeys(app, agents.screenAgentOf(app)))
            {
                debug_trace.logf(
                    "input",
                    "wait card dropped key action={s} reason=card_holds_keys",
                    .{@tagName(resolved)},
                );
                return .done;
            }

            // A card hides the compact menu behind it, so the menu takes no key while the card holds them.
            if (!waitCardHoldsKeys(app, agents.screenAgentOf(app))) {
                if (activeCompactCommandMenu(app)) |menu| {
                    try routeCompactCommandMenuEscapeAction(app, menu, resolved);
                    return .done;
                }
            }

            if (usageMenuActive(app) and
                app.input_runtime.edit_state.input.items.len == 0 and
                (resolved == .cursor_left or resolved == .cursor_right))
            {
                if (try cycleUsageMenuPeriod(app, if (resolved == .cursor_left) -1 else 1)) {
                    app.shell.render_requests.request(.footer);
                }
                return .done;
            }

            if (settingsMenuActive(app) and
                (resolved == .cursor_left or resolved == .cursor_right))
            {
                try changeSettingsMenuSelection(
                    app,
                    agents.screenAgentOf(app),
                    if (resolved == .cursor_left) -1 else 1,
                );
                return .done;
            }

            if (resolved == .cursor_left and try backMcpHostMenuScreen(app)) return .done;
            if (resolved == .cursor_right and try enterMcpHostMenuItem(app)) return .done;

            if (try full_transcript_rt.routeComposerAction(app, agents.screenAgentOf(app), resolved)) return .done;

            if (comptime agents.hasAgentField(App, "wait_card_prompt")) {
                const card = &agents.screenAgentOf(app).wait_card_prompt;
                if (card.isActive() and !agentsMenuActive(app)) {
                    switch (resolved) {
                        .cursor_up => {
                            card.moveChoice(-1);
                            app.shell.render_requests.request(.modal);
                            return .done;
                        },
                        .cursor_down => {
                            card.moveChoice(1);
                            app.shell.render_requests.request(.modal);
                            return .done;
                        },
                        else => {},
                    }
                }
            }

            if (composer_shortcut) |action| {
                try routeComposerShortcutAction(app, agents.screenAgentOf(app), action, max_input_len);
                return .done;
            }

            switch (resolved) {
                // Every one of these carries a composer shortcut
                // (`shortcuts.fromEscapeAction`), routed above.
                .cursor_up,
                .cursor_down,
                .page_up,
                .page_down,
                .cursor_left,
                .cursor_right,
                .word_left,
                .word_right,
                .home,
                .end,
                .delete_next,
                .delete_word_left,
                .delete_word_right,
                .delete_to_line_start,
                .delete_to_line_end,
                .insert_newline,
                .composer_shortcut,
                => unreachable,
                // Each of these returns before this switch: the full
                // transcript key, the agent list key, the paste bounds, a
                // remapped byte, and Esc.
                .toggle_full_transcript,
                .open_agent_list,
                .paste_start,
                .paste_end,
                .remapped_byte,
                .escape,
                => unreachable,
                .mouse_wheel,
                .mouse_pointer,
                => {},
                .toggle_permission_mode => {
                    const screen_agent = agents.screenAgentOf(app);
                    if (waitCardHoldsKeys(app, screen_agent)) {
                        debug_trace.logf("input", "shift+tab ignored reason=wait_card_holds_keys", .{});
                    } else if (cycleHelpMenuCategory(app, -1) or cycleSettingsMenuCategory(app, -1)) {
                        app.shell.render_requests.request(.footer);
                    } else if (try toggleSessionPickerScopeIfActive(app, screen_agent)) {
                        app.shell.render_requests.request(.footer);
                    } else if (cycleModelMenuProvider(app, -1) or cycleSkillsMenuSource(app, -1)) {
                        app.shell.render_requests.request(.footer);
                    } else if (try cycleUsageMenuPeriod(app, -1)) {
                        app.shell.render_requests.request(.footer);
                    } else if (forkMenuActive(screen_agent)) {
                        debug_trace.logf("input", "shift+tab ignored reason=fork_menu_active", .{});
                    } else if (app.input_runtime.effort_menu.active) {
                        debug_trace.logf("input", "shift+tab ignored reason=effort_menu_active", .{});
                    } else if (mcpHostMenuActive(app)) {
                        debug_trace.logf("input", "shift+tab ignored reason=mcp_menu_active", .{});
                    } else {
                        try app_permission_runtime.Runtime(App).toggleMode(app, screen_agent);
                    }
                },
                .open_all_sessions => {
                    if (comptime agents.hasAgentField(App, "session_persistence") and
                        runtime_profile.allows(App, .durable_sessions))
                    {
                        const screen_agent = agents.screenAgentOf(app);
                        if (waitCardHoldsKeys(app, screen_agent)) {
                            debug_trace.logf("input", "open_all_sessions ignored reason=wait_card_holds_keys", .{});
                            return .done;
                        }
                        const blocked_menu: ?[]const u8 = if (settingsMenuActive(app))
                            "settings"
                        else if (helpMenuActive(app))
                            "help"
                        else if (skillsMenuActive(app))
                            "skills"
                        else if (modelMenuActive(app))
                            "model"
                        else if (usageMenuActive(app))
                            "usage"
                        else if (mcpHostMenuActive(app))
                            "mcp"
                        else
                            null;
                        if (blocked_menu) |menu| {
                            debug_trace.logf("input", "open_all_sessions ignored reason={s}_menu_active", .{menu});
                            return .done;
                        }
                        if (forkMenuActive(screen_agent)) {
                            debug_trace.logf("input", "open_all_sessions ignored reason=fork_menu_active", .{});
                            return .done;
                        }
                        _ = cancelEffortMenu(app, "session_picker_opened");
                        if (try refuseSessionActionWithDraft(app, screen_agent, "submit or clear the draft before switching sessions")) return .done;
                        dismissActiveMenusThenRedraw(app, screen_agent);
                        try app_session_runtime.Runtime(App).openAllSessionPicker(app, screen_agent);
                        app.shell.render_requests.request(.footer);
                    }
                },
                .open_model_catalog => {
                    const screen_agent = agents.screenAgentOf(app);
                    if (waitCardHoldsKeys(app, screen_agent)) {
                        debug_trace.logf("input", "open_model_catalog ignored reason=wait_card_holds_keys", .{});
                        return .done;
                    }
                    try openModelCatalogKey(app, screen_agent);
                },
                .cycle_effort => {
                    // Ctrl+T sets the effort of the agent on screen, as
                    // `/effort` does.
                    const agent = agents.screenAgentOf(app);
                    if (effortCycleShortcutBlocked(app, agent)) return .done;
                    // The `/effort` menu marks the level that was in use
                    // when it opened, so Ctrl+T closes it without applying
                    // its highlight.
                    _ = cancelEffortMenu(app, "ctrl_t_cycle");
                    try session_commands.Commands(App).cycleEffort(app, agent);
                    app.shell.render_requests.request(.footer);
                },
                .ignore => {},
            }
            return .done;
        }

        fn routePickerControlByte(app: *App, agent: *AppAgent, byte: u8) !bool {
            if (!composerPickerSurfaceVisible(app, agent)) return false;
            const delta = pickerControlDelta(byte) orelse return false;
            if (!try routeVisiblePickerMove(app, agent, delta)) return false;
            app.input_runtime.vertical_navigation.reset();
            app.shell.render_requests.request(.footer);
            return true;
        }

        fn pickerControlDelta(byte: u8) ?i32 {
            return switch (byte) {
                10 => 1,
                11 => -1,
                else => null,
            };
        }

        fn composerPickerSurfaceVisible(app: *App, agent: *AppAgent) bool {
            if (agent.question_prompt.isActive() or approvalOwnsCurrentSurface(app, agent)) return false;
            if (comptime @hasField(App, "terminal")) {
                if (app.terminal.fullTranscriptScreenActive()) return false;
            }
            return true;
        }

        fn routeUpgradeShortcut(app: *App, agent: *AppAgent, byte: u8) !bool {
            if (byte != ctrl_g_upgrade_byte) return false;
            if (comptime @hasDecl(App, "applyReadyUpgradeShortcut")) {
                try app.applyReadyUpgradeShortcut(agent);
            }
            return true;
        }

        fn routeActiveModalInput(
            app: *App,
            agent: *AppAgent,
            raw: input_action.RawTerminalInput,
            max_input_len: usize,
        ) !bool {
            const byte = raw.byte;
            // The open agent list covers the prompt; its search box takes the
            // bytes it passes on.
            if (agentsMenuActive(app)) return false;
            if ((agent.question_prompt.isActive() or approvalOwnsCurrentSurface(app, agent)) and byte == ctrl_g_upgrade_byte) {
                _ = try routeUpgradeShortcut(app, agent, byte);
                return true;
            }
            if (agent.question_prompt.isActive()) {
                if (byte >= 0x80) {
                    if (agent.question_prompt.isFreeformSelected()) {
                        try handleTextByte(app, agent, .question_freeform, byte, max_input_len);
                    } else {
                        input_reset.resetPendingTextScalarWithTrace(
                            &app.input_runtime.text_scalar,
                            "question_decision_active",
                        );
                    }
                    return true;
                }
                if (raw.question_action) |action| {
                    switch (try question_rt.handleQuestionActionBounded(
                        app,
                        agent,
                        action,
                        max_input_len,
                    )) {
                        .consumed => app.input_runtime.input_limit_rejection = input_limit_rejection.clear(),
                        .ignored => {},
                        .limit_exceeded => try input_limit_feedback.report(App, app, .question_freeform, 1),
                    }
                }
                return true;
            }
            if (comptime agents.hasAgentField(App, "wait_card_prompt")) {
                const card = &agent.wait_card_prompt;
                if (card.isActive()) {
                    switch (waitCardKey(byte, raw.question_action)) {
                        .choose => |index| {
                            if (card.choiceAt(index)) |choice| _ = try answerWaitCard(app, choice);
                        },
                        .run => {
                            if (card.highlighted()) |choice| _ = try answerWaitCard(app, choice);
                        },
                        .cancel => _ = try answerWaitCard(app, .cancel),
                        // The card keeps the keys, as a lent question does, and
                        // says what it dropped (R3.8; the trace carries no text).
                        .ignore => debug_trace.logf("input", "wait card dropped key reason=card_holds_keys", .{}),
                        // Ctrl+O, Ctrl+X and the rest keep their own
                        // meanings while the card shows.
                        .pass_through => return false,
                    }
                    return true;
                }
            }
            if (approvalOwnsCurrentSurface(app, agent)) {
                if (byte >= 0x80) {
                    if (agent.approval_prompt.isAmending()) {
                        try handleTextByte(app, agent, .approval_amendment, byte, max_input_len);
                    } else {
                        input_reset.resetPendingTextScalarWithTrace(
                            &app.input_runtime.text_scalar,
                            "approval_decision_active",
                        );
                    }
                    return true;
                }
                if (raw.approval_action) |action| {
                    switch (try approval_rt.handlePermissionActionBounded(
                        app,
                        agent,
                        action,
                        max_input_len,
                    )) {
                        .consumed => app.input_runtime.input_limit_rejection = input_limit_rejection.clear(),
                        .ignored => {},
                        .limit_exceeded => try input_limit_feedback.report(App, app, .approval_amendment, 1),
                    }
                }
                return true;
            }
            if (try routeMcpHostMenuByte(app, byte)) return true;
            if (try routeForkQuestionByte(app, agent, byte)) return true;
            if (activeCompactCommandMenu(app)) |menu| {
                if (byte >= 0x80) {
                    input_reset.resetPendingTextScalarWithTrace(
                        &app.input_runtime.text_scalar,
                        "compact_command_menu_active",
                    );
                    return true;
                }
                switch (byte) {
                    '\r' => try submitCompactCommandMenuSelection(app, menu, max_input_len),
                    10 => {
                        _ = moveCompactCommandMenu(app, menu, 1);
                        app.shell.render_requests.request(.footer);
                    },
                    11 => {
                        _ = moveCompactCommandMenu(app, menu, -1);
                        app.shell.render_requests.request(.footer);
                    },
                    else => {},
                }
                return true;
            }
            return false;
        }

        /// Drops the one Enter that follows a card's answer, and only while the
        /// view's own composer would take it. A prompt, the agent list or a
        /// picker that opened in the meantime owns that Enter: after the card's
        /// "Sign in", for example, the person's first Enter belongs to the
        /// sign-in picker, not to the draft the card hid. Any key spends the
        /// guard, so a later Enter is always the person's own.
        pub fn dropEnterAfterCardAnswer(app: *App, agent: *AppAgent, byte: u8) bool {
            if (comptime !@hasField(App, "wait_card_enter_guard")) return false;
            const held_enter = app.wait_card_enter_guard.dropEnter(byte);
            if (!held_enter) return false;
            if (!composerOwnsKeys(app, agent)) return false;
            debug_trace.logf("input", "wait card enter dropped reason=draft_after_answer", .{});
            return true;
        }

        /// Whether an Enter now would be the view's own: no prompt, no agent
        /// list and no picker holds the keys. Ctrl+C is not this question: an
        /// existing question prompt and the out-of-credits picker both cancel
        /// on it (`src/ui/input/runtime.zig:141`), so the card cancels too.
        fn composerOwnsKeys(app: *App, agent: *AppAgent) bool {
            if (agent.approval_prompt.isActive() or agent.question_prompt.isActive()) return false;
            if (comptime agents.hasAgentField(App, "wait_card_prompt")) {
                if (agent.wait_card_prompt.isActive()) return false;
            }
            if (provider_picker_runtime.Runtime(App).hasQuery(app)) return false;
            if (inlinePickerTakesEnter(app)) return false;
            return !agentsMenuActive(app);
        }

        /// Whether an inline completion picker holds Enter: the `/model` list a
        /// card's "Change model" opens, the `@` file list and the `/` menu each
        /// select a row with it, so that Enter is theirs.
        fn inlinePickerTakesEnter(app: *App) bool {
            if (completion_rt.hasModelQuery(app) or completion_rt.hasFileQuery(app)) return true;
            return app.input_runtime.picker.activeInlineSlashQuery(&app.input_runtime.edit_state) != null;
        }

        fn answerWaitCard(app: *App, choice: wait_card.Choice) !bool {
            if (comptime @hasDecl(App, "answerWaitCard")) return app.answerWaitCard(choice);
            return false;
        }

        fn presentedSubagentApproval(app: *const App) bool {
            _ = app;
            return false;
        }

        fn approvalOwnsCurrentSurface(_: *const App, agent: *const AppAgent) bool {
            return agent.approval_prompt.isActive();
        }

        fn handleTextByte(app: *App, agent: *AppAgent, owner: text_scalar.Owner, byte: u8, max_input_len: usize) !void {
            const transition = text_scalar.advance(app.input_runtime.text_scalar, owner, byte);
            app.input_runtime.text_scalar = transition.next;
            const step = transition.step;
            if (step.dropped) |drop| {
                debug_trace.logf(
                    "input",
                    "text scalar dropped owner={s} bytes={d} reason={s}",
                    .{ @tagName(drop.owner), drop.bytes, @tagName(drop.reason) },
                );
            }
            const scalar = step.scalar orelse return;
            const bytes = scalar.slice();
            switch (scalar.owner) {
                .question_freeform => switch (try agent.question_prompt.insertFreeformSlice(app.alloc, bytes, max_input_len)) {
                    .inserted => {
                        app.input_runtime.input_limit_rejection = input_limit_rejection.clear();
                        app.shell.render_requests.request(.modal);
                    },
                    .inactive => {},
                    .limit_exceeded => try input_limit_feedback.report(App, app, .question_freeform, bytes.len),
                },
                .approval_amendment => switch (try agent.approval_prompt.decision.insertAmendmentSlice(app.alloc, bytes, max_input_len)) {
                    .inserted => {
                        app.input_runtime.input_limit_rejection = input_limit_rejection.clear();
                        app.shell.render_requests.request(.modal);
                    },
                    .inactive => {},
                    .limit_exceeded => try input_limit_feedback.report(App, app, .approval_amendment, bytes.len),
                },
                .composer => {
                    if (!app.input_runtime.replacementState(&agent.pending_images).canReplaceSelectionOrInsert(
                        bytes.len,
                        max_input_len,
                    )) {
                        try input_limit_feedback.report(App, app, .composer, bytes.len);
                        return;
                    }
                    if (dismissActiveMenusForComposerEdit(app, agent)) {
                        app.shell.render_requests.request(.footer);
                    }
                    switch (try insertComposerSliceBounded(
                        app,
                        agent,
                        bytes,
                        max_input_len,
                        completion_rt.shouldPreserveModelPickerInsert(app),
                    )) {
                        .inserted => {},
                        .inactive => unreachable,
                        .limit_exceeded => {
                            try input_limit_feedback.report(App, app, .composer, bytes.len);
                            return;
                        },
                    }
                    app.input_runtime.picker.resetFilePickerIndex();
                    syncCatalogMenus(app, agent);
                    app.shell.render_requests.request(.footer);
                },
            }
        }

        fn handleComposerByte(
            app: *App,
            agent: *AppAgent,
            byte: u8,
            composer_shortcut: ?input_action.ShortcutAction,
            max_input_len: usize,
            max_prompt_history: usize,
        ) !void {
            switch (byte) {
                3 => {
                    try handleSemanticCtrlC(app, agent);
                },
                ctrl_d_byte => {
                    try handleSemanticCtrlD(app, agent, max_input_len);
                },
                '\t' => {
                    if (cycleHelpMenuCategory(app, 1) or cycleSettingsMenuCategory(app, 1)) {
                        app.shell.render_requests.request(.footer);
                    } else if (moveAuthPickerIfActive(app, agent, 1)) {
                        app.shell.render_requests.request(.footer);
                    } else if (try toggleSessionPickerScopeIfActive(app, agent)) {
                        app.shell.render_requests.request(.footer);
                    } else if (cycleModelMenuProvider(app, 1) or cycleSkillsMenuSource(app, 1)) {
                        app.shell.render_requests.request(.footer);
                    } else if (try cycleUsageMenuPeriod(app, 1)) {
                        app.shell.render_requests.request(.footer);
                    } else if (app.input_runtime.effort_menu.active) {
                        // The open `/effort` and `/mcp` menus own Tab, as the
                        // `/model` menu does. They have no tabs, and their
                        // queries are never commands to complete.
                        debug_trace.logf("input", "tab ignored reason=effort_menu_active", .{});
                    } else if (mcpHostMenuActive(app)) {
                        debug_trace.logf("input", "tab ignored reason=mcp_menu_active", .{});
                    } else if (picker_state.isBareModelCommandAtCursor(&app.input_runtime.edit_state)) {
                        try completion_rt.openCurrentModelPicker(app);
                    } else if (picker_state.isBareEffortCommandAtCursor(&app.input_runtime.edit_state)) {
                        try completion_rt.openCurrentEffortPicker(app);
                    } else if (completion_rt.hasCopyQuery(app)) {
                        _ = try completion_rt.autocompleteCopyPickerSelection(app, agent);
                    } else if (completion_rt.hasFileQuery(app)) {
                        if ((try completion_rt.autocompleteFilePickerSelection(app, agent, max_input_len)) == .limit_exceeded) {
                            try input_limit_feedback.report(App, app, .composer, 1);
                        }
                        app.shell.render_requests.request(.footer);
                    } else if (!commandSkillsMenuActive(app) and provider_picker_rt.hasQuery(app)) {
                        if (!agent.stream.active) try provider_picker_rt.autocomplete(app);
                    } else if (!commandSkillsMenuActive(app) and completion_rt.hasModelQuery(app)) {
                        try completion_rt.autocompleteModelPickerSelection(app);
                    } else if (completion_rt.visibleInlineCompletion(app, agent) != null) {
                        if ((try completion_rt.autocompleteInlineCompletion(app, agent, max_input_len)) == .limit_exceeded) {
                            try input_limit_feedback.report(App, app, .composer, 1);
                        }
                        app.shell.render_requests.request(.footer);
                    } else if (!(agent.stream.active and app.input_runtime.picker.isModelShapedInput(&app.input_runtime.edit_state))) {
                        const count = completion_rt.visibleSlashCompletionCount(app, agent);
                        if (count > 0) {
                            const items = app.input_runtime.edit_state.input.items;
                            const prefix = command_specs.slashCompletionPrefix(
                                app.slashRegistry(),
                                items,
                            ) orelse return;
                            const idx = app.input_runtime.picker.slash_completion_index % count;
                            if (try bindSelectedSlashSkill(app, idx)) {
                                app.shell.render_requests.request(.footer);
                            } else if (command_specs.nthSlashCompletion(app.slashRegistry(), prefix, idx)) |completion| {
                                if (command_specs.slashCompletionHasArgs(app.slashRegistry(), completion)) {
                                    try typeCommandAwaitingArgument(app, completion);
                                } else {
                                    try app.input_runtime.textReplacementState().replace(app.alloc, completion);
                                    app.shell.render_requests.request(.footer);
                                }
                            }
                        }
                    }
                },
                ' ' => {
                    dismissMentionSkillsMenuForSpace(app);
                    // Under a catalog menu the composer is only its query, so
                    // a typed `/model <id> ` switches nothing.
                    const menu_owns_query = paste_rt.catalogMenuOwnsComposer(app);
                    if (app.input_runtime.edit_state.selectionRange() == null and
                        !menu_owns_query and
                        completion_rt.hasModelQuery(app))
                    {
                        if (try completion_rt.advanceModelPickerOnSpace(app, agent)) {
                            app.shell.render_requests.request(.footer);
                        }
                    } else if (app.input_runtime.edit_state.selectionRange() == null and
                        !menu_owns_query and
                        !agent.stream.active and
                        provider_picker_rt.hasQuery(app) and
                        try provider_picker_rt.advanceOnSpace(app))
                    {
                        app.shell.render_requests.request(.footer);
                    } else {
                        switch (try insertComposerSliceBounded(app, agent, " ", max_input_len, false)) {
                            .inserted => {
                                syncCatalogMenus(app, agent);
                                app.shell.render_requests.request(.footer);
                            },
                            .inactive => unreachable,
                            .limit_exceeded => try input_limit_feedback.report(App, app, .composer, 1),
                        }
                    }
                },
                ctrl_r_byte => {
                    if (waitCardHoldsKeys(app, agent)) {
                        debug_trace.logf("input", "wait card dropped key byte=0x{x} reason=card_holds_keys", .{byte});
                    } else if ((comptime runtime_profile.allows(App, .profile_usage)) and usageMenuActive(app)) {
                        try reloadUsageMenu(app, app.input_runtime.usage_menu.period);
                    }
                },
                ctrl_v_byte => {
                    if (paste_rt.composerBorrowedAsQuery(app)) {
                        debug_trace.logf("input", "image attach skipped reason=menu_borrows_composer", .{});
                        return;
                    }
                    // The image request never waits here: the terminal answers later, or
                    // fx's own read runs off the loop and pastes the text when it finds no
                    // image (`collectClipboardImageFacts`). Where neither can give an
                    // image, the text is pasted now.
                    switch (try image_commands.Commands(App).attachClipboardImage(app)) {
                        .handled => {},
                        .no_image => try pasteClipboardTextOrNotice(app, agent, max_input_len),
                    }
                },
                24 => {
                    return;
                },
                '\r' => {
                    if (try submitEffortMenuSelection(app, agent)) return;
                    if (submitUsageMenuSelection(app)) return;
                    if (try submitAgentsMenuSelection(app)) return;
                    if (try submitSettingsMenuSelection(app, agent)) return;
                    if (try submitHelpMenuSelection(app, max_input_len, max_prompt_history)) return;
                    if (try submitMcpHostMenu(app)) return;
                    if (try submitAuthPickerSelection(app, agent)) return;
                    if (try submitModelMenuSelection(app, agent)) return;
                    if (try submitSkillsMenuSelection(app, max_input_len)) return;
                    if (try submitSlashPickerSelection(app, agent)) return;
                    if (comptime runtime_profile.allows(App, .durable_sessions)) {
                        if (try submitSessionPickerSelection(app, agent)) return;
                        if (try submitForkMenuSelection(app, agent, null, max_input_len)) return;
                    }
                    if (app.input_runtime.picker.rawCopyPickerQuery(&app.input_runtime.edit_state)) |query| {
                        const picker = &app.input_runtime.picker;
                        const picker_open = completion_rt.hasCopyQuery(app);
                        // A typed name, or a row moved to in the open picker, names a target of
                        // the picker's replies. A bare /copy after a dismissed picker names none,
                        // and neither do spaces after it, as the router trims them.
                        const names_target = std.mem.trim(u8, query.query, " \t").len > 0 or (picker_open and picker.copy_completion_moved);
                        if (names_target and completion_rt.copyPickerStale(app, agent)) {
                            debug_trace.logf("input", "copy submit refused reason=replies_changed", .{});
                            picker.revealStaleCopyPicker();
                            app.shell.render_requests.request(.footer);
                            return;
                        }
                        if (picker_open and names_target) {
                            _ = try completion_rt.autocompleteCopyPickerSelection(app, agent);
                        }
                    }
                    if (try completion_rt.submitFilePickerOnEnter(app, agent, max_input_len)) |result| {
                        if (result == .limit_exceeded) {
                            try input_limit_feedback.report(App, app, .composer, 1);
                        }
                        app.shell.render_requests.request(.footer);
                        return;
                    }
                    if (picker_state.isBareModelCommandAtCursor(&app.input_runtime.edit_state)) {
                        try openModelBrowseCatalog(app);
                        return;
                    }
                    if (provider_picker_rt.hasQuery(app)) {
                        if (try app_auth_runtime.Runtime(App).reject_provider_picker_if_busy(app, agent)) return;
                        if (try provider_picker_rt.submit(app)) return;
                    }
                    if (completion_rt.hasModelQuery(app)) {
                        if (try completion_rt.submitModelPicker(app, agent)) return;
                    }
                    if (try submitExplicitModelSelection(
                        app,
                        agent,
                        parseExplicitModelSelection(app.input_runtime.edit_state.input.items),
                    )) return;
                    // A Ctrl+P flow's or a card's borrowed composer holds only
                    // a picker query. Submitting it as a prompt or command
                    // would act on the stashed draft's pending images.
                    if (modelPickerDraftStashed(app)) {
                        debug_trace.logf("input", "submit skipped reason=model_picker_borrows_composer", .{});
                        app.shell.render_requests.request(.footer);
                        return;
                    }
                    if (app.input_runtime.lineContinuationState().replaceBackslashBeforeCursorWithNewline(app.alloc)) {
                        app.shell.render_requests.request(.footer);
                        return;
                    }
                    // Enter on an empty composer answers a request that waits
                    // for the user, which resends it.
                    if (comptime @hasDecl(@TypeOf(agent.worker), "requestRecoveryContinue")) {
                        if (recoveryWaitsForUser(app) and
                            std.mem.trim(u8, app.input_runtime.edit_state.input.items, " \t\r\n").len == 0)
                        {
                            agent.worker.requestRecoveryContinue();
                            debug_trace.logf("input", "event=recovery_continue", .{});
                            app.shell.render_requests.request(.footer);
                            return;
                        }
                    }
                    debug_trace.logf("input", "submit requested stream_active={s} queued={d} input_bytes={d}", .{ if (agent.stream.active) "true" else "false", agent.worker.queuedPromptCount(), app.input_runtime.edit_state.input.items.len });
                    try submit_rt.submit(app, max_prompt_history);
                },
                else => {
                    if (composer_shortcut) |action| {
                        try routeComposerShortcutAction(app, agent, action, max_input_len);
                        return;
                    }
                    if (byte >= 32 and byte != 127) {
                        const insertion_start = if (app.input_runtime.edit_state.selectionRange()) |selection|
                            selection.start
                        else
                            app.input_runtime.edit_state.cursor;
                        if (byte == '$' and !file_picker_path.contains_position(app.input_runtime.edit_state.input.items, insertion_start) and !usageMenuActive(app) and !paste_rt.composerBorrowedAsQuery(app)) {
                            if ((try insertComposerSliceBounded(app, agent, &.{byte}, max_input_len, false)) == .limit_exceeded) {
                                try input_limit_feedback.report(App, app, .composer, 1);
                                return;
                            }
                            app.input_runtime.picker.resetInlinePickerEpisode();
                            if (comptime @hasField(App, "skills")) {
                                app.skills.openMenuWithQuery(.dollar, .{ .start = insertion_start, .end = insertion_start + 1 }, "");
                            }
                            app.input_runtime.picker.resetFilePickerIndex();
                            app.shell.render_requests.request(.footer);
                            return;
                        }
                        const result = try insertComposerSliceBounded(
                            app,
                            agent,
                            &.{byte},
                            max_input_len,
                            completion_rt.shouldPreserveModelPickerInsert(app),
                        );
                        if (result == .limit_exceeded) {
                            try input_limit_feedback.report(App, app, .composer, 1);
                            return;
                        }
                        app.input_runtime.picker.resetFilePickerIndex();
                        syncCatalogMenus(app, agent);
                        app.shell.render_requests.request(.footer);
                    }
                },
            }
        }

        /// While the model picker borrows the composer, Ctrl+C and Ctrl+D back
        /// out of it and give the draft back, instead of freeing that draft's
        /// pending images or quitting; Ctrl+X does too before the agent list
        /// sets the draft aside. This covers a Ctrl+P flow, including
        /// its inline stages, and a card's "Change model", whose card comes
        /// back once the query is gone (`settleModelChoiceTarget`).
        fn exitModelPickerShortcutIfActive(app: *App, agent: *AppAgent, reason: []const u8) bool {
            if (comptime !@hasField(App, "model_cache")) return false;
            if (app.input_runtime.modelPickerHoldingDraft() == null) return false;
            // The picker's query, or a Ctrl+P stage's, is traced once, and
            // the draft comes back.
            _ = app_commands.Handlers(App).closeQueryMenus(app, agent, reason);
            app.shell.render_requests.request(.footer);
            return true;
        }

        /// Like the model picker, the open `/effort` menu borrows the
        /// composer; Ctrl+C and Ctrl+D back out of it and give the draft
        /// back instead of clearing that draft's images or exiting.
        fn exitEffortMenuIfActive(app: *App, reason: []const u8) bool {
            if (!cancelEffortMenu(app, reason)) return false;
            app.shell.render_requests.request(.footer);
            return true;
        }

        /// Ctrl+C, and Ctrl+D on an empty query, close a menu whose query
        /// box is the composer and clear that query, as Esc does, instead of
        /// arming or starting the exit. `/usage` keeps its own handling.
        fn exitComposerMenuIfActive(app: *App, agent: *AppAgent, reason: []const u8) bool {
            // Each close traces once, with this key's reason.
            if (!app.input_runtime.closeHelpMenu(app.alloc, reason)) {
                // A row that opens keeps its picker; Ctrl+C or Ctrl+D then
                // goes on to the exit rules.
                if (sessionPickerOpening(agent)) return false;
                if (!app_commands.Handlers(App).closeQueryMenus(app, agent, reason)) return false;
            }
            app.shell.render_requests.request(.footer);
            return true;
        }

        /// Ctrl+C under `/usage` clears a typed search first and keeps the
        /// selection; on an empty search it closes `/usage` and gives the
        /// draft back, as Ctrl+D and `/effort` do, instead of arming the exit
        /// behind a menu that stays open. The press is used up here, so it
        /// also disarms an exit a shortcut opened `/usage` over.
        fn exitUsageMenuIfActive(app: *App) bool {
            if (!usageMenuActive(app)) return false;
            disarmCtrlCExit(app, "usage_menu");
            const query = app.input_runtime.edit_state.input.items;
            if (query.len > 0 or app.input_runtime.entities.pasted_blocks.items.len > 0) {
                const prev_name = app.input_runtime.usage_menu.selectedModelName(query);
                debug_trace.logf("input", "usage search cleared bytes={d} reason=ctrl_c", .{query.len});
                app.input_runtime.inputResetState().clearCurrent(app.alloc);
                paste_blocks.clearBlocks(app.alloc, &app.input_runtime.entities.pasted_blocks);
                app.input_runtime.usage_menu.preserveSelectionAfterQueryClear(prev_name);
            } else {
                app_commands.Handlers(App).closeUsageMenu(app, "ctrl_c");
            }
            app.shell.render_requests.request(.footer);
            return true;
        }

        fn handleSemanticCtrlC(app: *App, agent: *AppAgent) !void {
            // A Ctrl+C that closes a menu is not the first of an exit pair,
            // and it ends one armed before the menu opened, as `/usage`'s does.
            if (exitModelPickerShortcutIfActive(app, agent, "ctrl_c") or
                exitEffortMenuIfActive(app, "ctrl_c") or
                exitComposerMenuIfActive(app, agent, "ctrl_c"))
            {
                disarmCtrlCExit(app, "menu_closed");
                return;
            }
            if (exitUsageMenuIfActive(app)) return;
            if (agent.stream.active and composerShowsDraft(app, agent)) {
                clearDraftState(app, agent, "ctrl_c");
                app.shell.render_requests.request(.footer);
                return;
            }

            const now = io_mod.milliTimestamp();
            const transition = gesture_state.pressCtrlCExit(
                app.input_runtime.gestures,
                now,
            );
            app.input_runtime.gestures = transition.next;
            if (transition.result == .activated) {
                debug_trace.logf("shutdown", "ctrl_c_exit_activated", .{});
                app_session_runtime.Runtime(App).requestResumeHandoff(agent);
                app.should_exit = true;
                return;
            }

            debug_trace.logf("input", "ctrl_c_exit_hint_armed", .{});

            if (interrupt_rt.hasActiveOperation(app, agent)) {
                try interrupt_rt.cancelActiveOperation(app, agent);
                app.shell.render_requests.request(.footer);
                return;
            }

            if (comptime @hasDecl(App, "cancelPendingSubmission")) {
                if (App.cancelPendingSubmission(app, agent)) return;
            }

            if (composerShowsDraft(app, agent)) clearDraftState(app, agent, "ctrl_c");
            app.shell.render_requests.request(.footer);
        }

        /// True when the composer holds input or attached images, including a
        /// draft that history browsing set aside behind it, which Down brings
        /// back. A session switch or a bound command refuses over it, and
        /// double Esc clears it.
        fn draftHasState(app: *App, agent: *AppAgent) bool {
            return app.input_runtime.composerHoldsInput() or
                agent.pending_images.items.len > 0;
        }

        /// Only the draft the composer shows. Ctrl+C also stops a turn and
        /// arms exit, so over an empty composer it does that and leaves a
        /// draft that history browsing set aside for Down.
        fn composerShowsDraft(app: *App, agent: *AppAgent) bool {
            return app.input_runtime.edit_state.input.items.len > 0 or
                app.input_runtime.entities.pasted_blocks.items.len > 0 or
                agent.pending_images.items.len > 0;
        }

        fn refuseSessionActionWithDraft(app: *App, agent: *AppAgent, body: []const u8) !bool {
            if (!draftHasState(app, agent)) return false;
            try app.writeDomainNotice(.{
                .topic = "session",
                .tone = .neutral,
                .body = body,
            }, true);
            return true;
        }

        fn clearDraftState(app: *App, agent: *AppAgent, reason: []const u8) void {
            // Clearing also ends history browsing, which drops the draft it set aside.
            const browsed = app.input_runtime.composer_history.draftView();
            debug_trace.logf(
                "input",
                "draft cleared reason={s} input_bytes={d} pasted_blocks={d} images={d} browsed_draft_bytes={d} browsed_pasted_blocks={d} browsed_images={d}",
                .{
                    reason,
                    app.input_runtime.edit_state.input.items.len,
                    app.input_runtime.entities.pasted_blocks.items.len,
                    agent.pending_images.items.len,
                    if (browsed) |draft| draft.text.len else 0,
                    if (browsed) |draft| draft.pasted_blocks.len else 0,
                    if (browsed) |draft| draft.images.len else 0,
                },
            );
            app.input_runtime.inputResetState().clearCurrent(app.alloc);
            paste_blocks.clearBlocks(app.alloc, &app.input_runtime.entities.pasted_blocks);
            app.clearPendingImages(agent);
            syncCatalogMenus(app, agent);
        }

        fn handleSemanticCtrlD(app: *App, agent: *AppAgent, max_input_len: usize) !void {
            if (exitModelPickerShortcutIfActive(app, agent, "ctrl_d")) return;
            if (exitEffortMenuIfActive(app, "ctrl_d")) return;
            if (app.input_runtime.edit_state.input.items.len == 0 and
                exitComposerMenuIfActive(app, agent, "ctrl_d")) return;
            if (app.input_runtime.edit_state.input.items.len > 0) {
                try routeComposerShortcutAction(app, agent, .delete_forward, max_input_len);
                return;
            }
            if (cancelUsageMenu(app, "ctrl_d")) {
                app.shell.render_requests.request(.footer);
                return;
            }
            if (agent.stream.active) return;
            app_session_runtime.Runtime(App).requestResumeHandoff(agent);
            app.should_exit = true;
        }

        fn isComposerEditingByte(
            byte: u8,
            composer_shortcut: ?input_action.ShortcutAction,
        ) bool {
            if (composer_shortcut) |shortcut| {
                return switch (shortcut) {
                    .redraw => false,
                    else => true,
                };
            }
            return switch (byte) {
                ' ', ctrl_v_byte => true,
                else => byte >= 32 and byte != 127,
            };
        }

        fn activeCatalogMenuOwnsByte(app: *App, agent: *AppAgent, byte: u8) bool {
            if (settingsMenuActive(app)) return true;
            // Typing filters its list.
            if (mcpHostMenuActive(app)) return true;
            if (helpMenuActive(app)) return true;
            if (modelMenuActive(app)) return true;
            if (usageMenuActive(app)) return true;
            if (sessionMenuActive(agent)) return true;
            if (comptime !@hasField(App, "skills")) return false;
            if (!app.skills.menu.active) return false;
            return byte == ' ' or commandSkillsMenuActive(app);
        }

        fn moveAuthPickerIfActive(app: *App, agent: *AppAgent, delta: i32) bool {
            if (comptime !@hasField(App, "auth")) return false;
            if (agent.stream.active) return false;
            return app.auth.movePicker(delta);
        }

        fn submitSessionPickerSelection(app: *App, agent: *AppAgent) !bool {
            if (comptime !agents.hasAgentField(App, "session_persistence")) return false;
            if (!agent.session_persistence.session_picker.active) return false;

            if (app.loadMoreSessionPicker(agent) catch |err| {
                const notice = try app.alloc.print(
                    "unable to load more saved sessions: {s}",
                    .{@errorName(err)},
                );
                defer app.alloc.free(notice);
                try app.writeDomainNotice(.{ .topic = "session", .tone = .@"error", .body = notice }, true);
                app.shell.render_requests.request(.footer);
                return true;
            }) return true;

            if (agent.session_persistence.session_picker.selectedId() == null) return true;

            _ = app.resumeSelectedSession(agent) catch |err| {
                const picker = &agent.session_persistence.session_picker;
                debug_trace.logf(
                    "session",
                    "picker resume failed err={s} picker_active={s}",
                    .{ @errorName(err), if (picker.active) "true" else "false" },
                );
                if (picker.active) {
                    picker.selection_failure = classifyResumeFailure(err);
                } else {
                    try app.writeDomainNotice(.{
                        .topic = "session",
                        .tone = .@"error",
                        .body = config_runtime.sessionConnectionNotice(err) orelse "Unable to resume selected session.",
                    }, true);
                }
                app.shell.render_requests.request(.footer);
                return true;
            };
            return true;
        }

        /// Shows the instance the list has selected.
        fn submitAgentsMenuSelection(app: *App) !bool {
            if (comptime !@hasDecl(App, "openAgentsMenu")) return false;
            return app_agents_runtime.Runtime(App).submitMenu(app);
        }

        /// Why Ctrl+X opens no agent list as the app is now, the reason its
        /// trace line names, or null when it opens one: the full transcript
        /// owns the screen, or there is no other agent to switch to.
        fn agentsMenuRefusal(app: *App) ?[]const u8 {
            if (app.shell.fullTranscriptActive()) return "full_transcript";
            if (!app_agents_runtime.Runtime(App).hasAnotherAgent(app)) return "no_other_agent";
            return null;
        }

        fn agentsMenuActive(app: *App) bool {
            if (comptime !@hasDecl(App, "openAgentsMenu")) return false;
            return app_agents_runtime.Runtime(App).menuActive(app);
        }

        /// Closes the agent list, keeping the agent it shows.
        fn cancelAgentsMenu(app: *App) bool {
            if (comptime !@hasDecl(App, "openAgentsMenu")) return false;
            return app_agents_runtime.Runtime(App).closeMenu(app);
        }

        /// Closes the agent list and shows again the agent it opened on.
        fn backAgentsMenu(app: *App) !bool {
            if (comptime !@hasDecl(App, "openAgentsMenu")) return false;
            return app_agents_runtime.Runtime(App).backMenu(app);
        }

        /// A close key on an empty search in the agent list: arms, then
        /// closes, the selected row, unless its run edited the search.
        fn pressAgentsMenuClose(app: *App, key: app_agents_runtime.CloseKey) !bool {
            if (comptime !@hasDecl(App, "openAgentsMenu")) return false;
            return app_agents_runtime.Runtime(App).pressCloseKey(app, key);
        }

        /// The close key `event` is, or null for any other event. Backspace is
        /// the bytes 127 and 8, as a terminal sends them or as Kitty's
        /// `ESC[127u` is replayed; Delete is the forward Delete key.
        fn agentsMenuCloseKey(event: input_action.TerminalInputEvent) ?app_agents_runtime.CloseKey {
            return switch (event) {
                .raw => |raw| if (raw.byte == 127 or raw.byte == 8) .backspace else null,
                .action => |decoded| switch (decoded.action) {
                    .remapped_byte => |byte| if (byte == 127 or byte == 8) .backspace else null,
                    .delete_next => .delete,
                    else => null,
                },
                else => null,
            };
        }

        /// Whether `event` is a key press. A mouse report, a sequence fx
        /// ignores, such as a Kitty key release, and a paste's byte are not,
        /// so none of them ends a run of a close key that a stray report
        /// would otherwise break. A named key that fx ignores, such as an
        /// unbound Alt+J or F12, is one: `named_key` says its report named a
        /// chord, as it does for the armed presses outside the list.
        fn agentsMenuKeyPress(event: input_action.TerminalInputEvent, named_key: bool) bool {
            return switch (event) {
                .paste_byte => false,
                .raw => true,
                .action => |decoded| switch (decoded.action) {
                    .ignore => named_key,
                    // The same list as for the armed presses outside the
                    // list: a paste's start closes the list, and a stray end
                    // or a mouse report keeps what is armed.
                    else => !notAKey(decoded.action),
                },
            };
        }

        fn noteAgentsMenuKeyPress(app: *App, pressed: ?app_agents_runtime.CloseKey) void {
            if (comptime !@hasDecl(App, "openAgentsMenu")) return;
            app_agents_runtime.Runtime(App).noteKeyPress(app, pressed);
        }

        fn noteAgentsMenuSearchEdit(app: *App, key: app_agents_runtime.CloseKey) void {
            if (comptime !@hasDecl(App, "openAgentsMenu")) return;
            app_agents_runtime.Runtime(App).noteSearchEditKey(app, key);
        }

        /// The composer, the open agent list's search box, holds a search.
        fn agentsMenuSearching(app: *App) bool {
            return app.input_runtime.edit_state.input.items.len > 0;
        }

        fn clearAgentsMenuSearch(app: *App) void {
            app.input_runtime.inputResetState().clearCurrent(app.alloc);
            paste_blocks.clearBlocks(app.alloc, &app.input_runtime.entities.pasted_blocks);
            syncAgentsMenu(app);
        }

        fn syncAgentsMenu(app: *App) void {
            if (comptime !@hasDecl(App, "openAgentsMenu")) return;
            app_agents_runtime.Runtime(App).searchChanged(app);
        }

        fn disarmAgentsMenuClose(app: *App) void {
            if (comptime !@hasDecl(App, "openAgentsMenu")) return;
            app_agents_runtime.Runtime(App).disarmClose(app);
        }

        /// While the agent list is open it takes every key, ahead of the
        /// prompts and composer of the agent it shows, which is a preview: ↑
        /// and ↓ move and show the agent they land on, ↑ on the first row
        /// closes the list, Enter keeps the agent shown, Backspace or Delete
        /// arms and then closes it, and Esc, Ctrl+X, and Ctrl+C go back to
        /// the agent the list opened on. The composer is its search box, with
        /// the agent's draft set aside: typing, Left, and Right edit it, and
        /// the list shows the match the highlight moves to; while it holds a
        /// search, Backspace and Delete edit it too and Esc clears it. A run
        /// of presses of one of them that edited the search never arms a
        /// close, however many go on past the emptied search, until a key
        /// other than it is pressed. A paste closes the list, keeping the
        /// agent shown, and lands in its draft; mouse input passes through.
        /// Any other key does nothing, so none answers the prompt behind the
        /// list. Returns whether the list took `event`.
        fn routeAgentsMenuInput(app: *App, event: input_action.TerminalInputEvent, named_key: bool) !bool {
            if (!agentsMenuActive(app)) return false;
            const agent = agents.screenAgentOf(app);
            const close_key = agentsMenuCloseKey(event);
            // Only a key press ends an armed close or a run: a mouse report or
            // a Kitty key release, such as the first Delete's own, is not one.
            if (agentsMenuKeyPress(event, named_key)) {
                if (close_key == null) disarmAgentsMenuClose(app);
                noteAgentsMenuKeyPress(app, close_key);
            }
            switch (event) {
                // A paste closes the list before its bytes arrive.
                .paste_byte => return false,
                .raw => |raw| switch (raw.byte) {
                    '\r' => _ = try submitAgentsMenuSelection(app),
                    127, 8 => if (agentsMenuSearching(app)) {
                        noteAgentsMenuSearchEdit(app, .backspace);
                        return false;
                    } else {
                        _ = try pressAgentsMenuClose(app, .backspace);
                    },
                    3 => {
                        endArmedExitOnCtrlC(app, raw.byte);
                        _ = try backAgentsMenu(app);
                    },
                    24 => _ = try backAgentsMenu(app),
                    ' '...'~' => return false,
                    10 => _ = try completion_rt.routeAgentsMenuMove(app, agent, 1),
                    11 => _ = try completion_rt.routeAgentsMenuMove(app, agent, -1),
                    else => if (raw.byte >= 0x80) return false,
                },
                .action => |decoded| switch (decoded.action) {
                    .cursor_up => _ = try completion_rt.routeAgentsMenuMove(app, agent, -1),
                    .cursor_down => _ = try completion_rt.routeAgentsMenuMove(app, agent, 1),
                    .delete_next => if (agentsMenuSearching(app)) {
                        noteAgentsMenuSearchEdit(app, .delete);
                        return false;
                    } else {
                        _ = try pressAgentsMenuClose(app, .delete);
                    },
                    .cursor_left, .cursor_right => return false,
                    .escape => {
                        if (agentsMenuSearching(app)) clearAgentsMenuSearch(app) else _ = try backAgentsMenu(app);
                        _ = disarmEscapeClear(app);
                    },
                    .open_agent_list => {
                        _ = try backAgentsMenu(app);
                        _ = disarmEscapeClear(app);
                    },
                    // A paste closes the list on the agent shown and lands in
                    // its draft.
                    .paste_start => {
                        _ = cancelAgentsMenu(app);
                        return false;
                    },
                    // Replayed as the byte it stands for, which comes back here.
                    .remapped_byte, .mouse_wheel, .mouse_pointer => return false,
                    else => {},
                },
            }
            return true;
        }

        /// Forks before the selected prompt and puts its text in the composer.
        /// Enter on `/fork`'s prompts (`bring` null), or the answer to its
        /// question whether the fork takes copies of the subagents (D97).
        fn submitForkMenuSelection(app: *App, agent: *AppAgent, bring: ?bool, max_input_len: usize) !bool {
            if (comptime !@hasDecl(App, "submitForkMenu")) return false;
            if (!forkMenuActive(agent)) return false;
            const forked = app.submitForkMenu(agent, bring) catch |err| {
                debug_trace.logf("session", "fork failed err={s}", .{@errorName(err)});
                try app.writeDomainNotice(.{
                    .topic = "session",
                    .tone = .@"error",
                    .body = "Unable to fork the session.",
                }, true);
                app.shell.render_requests.request(.footer);
                return true;
            };
            // The menu asks its question first.
            const prompt = forked orelse {
                app.shell.render_requests.request(.footer);
                return true;
            };
            defer app.alloc.free(prompt);
            if (prompt.len > max_input_len) {
                debug_trace.logf("input", "fork prompt not restored bytes={d} reason=input_limit", .{prompt.len});
                return true;
            }
            try app.input_runtime.textReplacementState().replace(app.alloc, prompt);
            app.shell.render_requests.request(.footer);
            return true;
        }

        fn dismissAuthPickerForComposerEdit(app: *App, agent: *AppAgent) bool {
            if (comptime !@hasField(App, "auth")) return false;
            if (!app.auth.pickerView().active) return false;
            cancelPromptRetryAfterAuth(app, agent);
            app.auth.closePicker(app.alloc);
            return true;
        }

        fn popOrCloseAuthPicker(app: *App, agent: *AppAgent) bool {
            if (comptime !@hasField(App, "auth")) return false;
            const picker = app.auth.pickerView();
            if (!picker.active) return false;
            cancelPromptRetryAfterAuth(app, agent);
            if (picker.stage == .root and picker.include_skip) app.auth.skipOnboarding();
            return app.auth.popPickerStage(app.alloc);
        }

        fn cancelPromptRetryAfterAuth(app: *App, agent: *AppAgent) void {
            if (comptime @hasDecl(App, "cancelPromptRetryAfterAuth")) {
                app.cancelPromptRetryAfterAuth(agent);
            }
        }

        fn commandSkillsMenuActive(app: *App) bool {
            if (comptime !@hasField(App, "skills")) return false;
            return app.skills.menu.active and !app.skills.menu.origin.isMention();
        }

        fn skillsMenuActive(app: *App) bool {
            if (comptime !@hasField(App, "skills")) return false;
            return app.skills.menuVisible();
        }

        fn modelMenuActive(app: *App) bool {
            if (comptime !@hasField(App, "model_cache")) return false;
            return app.model_cache.menu.active;
        }

        fn sessionMenuActive(agent: *AppAgent) bool {
            if (comptime !agents.hasAgentField(App, "session_persistence")) return false;
            return agent.session_persistence.session_picker.active;
        }

        /// While a picked session opens, Ctrl+C and Ctrl+D keep their exit,
        /// so quitting stays one gesture (`tests/e2e/tui-resume-open.test.ts`
        /// "quitting while a session opens exits at once and leaves the
        /// session to open again").
        fn sessionPickerOpening(agent: *AppAgent) bool {
            if (comptime !agents.hasAgentField(App, "session_persistence")) return false;
            return agent.session_persistence.session_picker_open.openingId() != null;
        }

        /// While `/fork` asks whether the fork takes copies of the session's
        /// subagents (D97), Enter or y answers yes and n answers no; Esc
        /// also answers no (`answerForkQuestionOnEscape`). Typed text, Ctrl+V,
        /// Ctrl+D, Tab, Ctrl+J, and Ctrl+K are dropped with a trace line so they
        /// never edit the hidden composer, quit fx, or move a hidden picker;
        /// other control bytes pass so Ctrl+C still works.
        fn routeForkQuestionByte(app: *App, agent: *AppAgent, byte: u8) !bool {
            if (comptime !runtime_profile.allows(App, .durable_sessions)) return false;
            if (comptime !agents.hasAgentField(App, "session_persistence")) return false;
            if (!agent.session_persistence.fork_menu.asking()) return false;
            const bring: ?bool = switch (byte) {
                '\r', 'y', 'Y' => true,
                'n', 'N' => false,
                else => null,
            };
            if (bring) |yes| {
                _ = try submitForkMenuSelection(app, agent, yes, forkPromptLimit());
                return true;
            }
            // Ctrl+V reads clipboard, Ctrl+D edits/quits, Tab completes, and
            // Ctrl+J/Ctrl+K move hidden pickers behind the question.
            switch (byte) {
                ctrl_v_byte, ctrl_d_byte, '\t', 10, 11 => {},
                else => if (byte < 0x20) return false,
            }
            if (byte >= 0x80) input_reset.resetPendingTextScalarWithTrace(&app.input_runtime.text_scalar, "fork_question");
            debug_trace.logf("input", "fork question ignored byte=0x{x} reason=not_an_answer", .{byte});
            return true;
        }

        fn answerForkQuestionOnEscape(app: *App, agent: *AppAgent) !bool {
            if (comptime !runtime_profile.allows(App, .durable_sessions)) return false;
            if (comptime !agents.hasAgentField(App, "session_persistence")) return false;
            if (!agent.session_persistence.fork_menu.asking()) return false;
            return submitForkMenuSelection(app, agent, false, forkPromptLimit());
        }

        /// The composer's limit, which the fork's restored prompt keeps.
        fn forkPromptLimit() usize {
            return if (comptime @hasDecl(App, "input_limits"))
                App.input_limits.composer_bytes
            else
                std.math.maxInt(usize);
        }

        fn forkMenuActive(agent: *AppAgent) bool {
            if (comptime !runtime_profile.allows(App, .durable_sessions)) return false;
            if (comptime !agents.hasAgentField(App, "session_persistence")) return false;
            return agent.session_persistence.fork_menu.active();
        }

        /// Whether a subagent's wait card holds the keys. The agent list open
        /// over the card takes them instead, its search box in the composer.
        fn waitCardHoldsKeys(app: *App, agent: *AppAgent) bool {
            if (comptime !agents.hasAgentField(App, "wait_card_prompt")) return false;
            return agent.wait_card_prompt.isActive() and !agentsMenuActive(app);
        }

        /// Whether the sign-in or key picker takes `action` as its key. A
        /// prompt over the picker hides it, so the picker sees none of its
        /// keys. A paste marker is never its key (`routeAuthPickerEscapeAction`).
        fn authPickerTakesAction(app: *App, action: input_action.Action) bool {
            if (modalPromptShows(app, agents.screenAgentOf(app))) return false;
            return app_auth_runtime.Runtime(App).routeAuthPickerEscapeAction(app, action);
        }

        /// Whether a question, an approval, or a wait card shows on
        /// `agent`'s screen. Each one hides the sign-in or key picker behind
        /// it (`surface_frame`), so it takes the keys before the picker does.
        /// The open agent list covers them all, as in `routeActiveModalInput`.
        pub fn modalPromptShows(app: *App, agent: *AppAgent) bool {
            if (agentsMenuActive(app)) return false;
            if (agent.question_prompt.isActive() or approvalOwnsCurrentSurface(app, agent)) return true;
            return waitCardHoldsKeys(app, agent);
        }

        fn forkMenuAsking(agent: *AppAgent) bool {
            if (comptime !runtime_profile.allows(App, .durable_sessions)) return false;
            if (comptime !agents.hasAgentField(App, "session_persistence")) return false;
            return agent.session_persistence.fork_menu.asking();
        }

        fn helpMenuActive(app: *App) bool {
            return app.input_runtime.help_menu.active;
        }

        fn settingsMenuActive(app: *App) bool {
            return app.input_runtime.settings_menu.active;
        }

        /// The `/mcp` menu.
        fn mcpHostMenuActive(app: *App) bool {
            if (comptime !@hasField(App, "mcp") or !@hasDecl(@TypeOf(app.mcp), "hostMenuActive")) return false;
            return app.mcp.hostMenuActive();
        }

        fn activeNewlineGuardMenuName(app: *App, agent: *AppAgent) ?[]const u8 {
            if (commandSkillsMenuActive(app)) return "skills";
            if (modelMenuActive(app)) return "model";
            if (sessionMenuActive(agent)) return "session";
            if (usageMenuActive(app)) return "usage";
            if (app.input_runtime.effort_menu.active) return "effort";
            if (mcpHostMenuActive(app)) return "mcp";
            if (helpMenuActive(app)) return "help";
            if (settingsMenuActive(app)) return "settings";
            return null;
        }

        /// Whether the menu asks Remove or Reject on the choice's row, where
        /// ← and → choose between yes and no.
        fn mcpHostMenuAsksOnRow(app: *App) bool {
            const menu_state = &app.mcp.host_menu;
            if (menu_state.screen != .confirm) return false;
            const c = menu_state.confirm orelse return false;
            return c.asksOnRow();
        }

        /// ← goes back a screen, like Esc, from a server's screen or an
        /// approval; on a question asked on its row it chooses yes. With a
        /// filter typed it moves the composer's cursor, and on the list there
        /// is nothing to go back to.
        fn backMcpHostMenuScreen(app: *App) !bool {
            if (comptime !@hasDecl(App, "mcpHostMenuKey")) return false;
            if (!mcpHostMenuActive(app) or app.mcp.host_menu.screen == .list) return false;
            if (mcpHostMenuAsksOnRow(app)) {
                try app.mcpHostMenuKey(.left);
                return true;
            }
            if (app.input_runtime.edit_state.input.items.len > 0) return false;
            try app.mcpHostMenuKey(.escape);
            return true;
        }

        /// → acts like Enter on the list and on a server's screen: it opens
        /// the server or runs the selected choice. On a question asked on its
        /// row it chooses no, and an approval still takes Enter, so → never
        /// confirms by accident. With the cursor inside a typed filter, →
        /// moves it instead.
        fn enterMcpHostMenuItem(app: *App) !bool {
            if (comptime !@hasDecl(App, "mcpHostMenuKey")) return false;
            if (!mcpHostMenuActive(app)) return false;
            if (mcpHostMenuAsksOnRow(app)) {
                try app.mcpHostMenuKey(.right);
                return true;
            }
            if (app.mcp.host_menu.screen == .confirm) return false;
            const edit = &app.input_runtime.edit_state;
            if (edit.cursor != edit.input.items.len) return false;
            try app.mcpHostMenuKey(.enter);
            return true;
        }

        /// On the list and on a server's screen, typing goes to the composer,
        /// which filters the servers or the server's tools. On a
        /// confirmation any printable byte means no, like `[y/N]`. Control
        /// bytes pass, so Ctrl+C and Ctrl+J/K still work.
        fn routeMcpHostMenuByte(app: *App, byte: u8) !bool {
            if (comptime !@hasDecl(App, "mcpHostMenuKey")) return false;
            if (!mcpHostMenuActive(app) or app.mcp.host_menu.screen == .list) return false;
            if (app.mcp.host_menu.screen == .server and byte != '\r') return false;
            if (byte == '\r') {
                try app.mcpHostMenuKey(.enter);
                return true;
            }
            if (byte < 0x20) return false;
            if (byte >= 0x80) input_reset.resetPendingTextScalarWithTrace(&app.input_runtime.text_scalar, "mcp_host_menu");
            if (app.mcp.host_menu.screen == .confirm) try app.mcpHostMenuKey(.escape);
            return true;
        }

        fn submitMcpHostMenu(app: *App) !bool {
            if (comptime !@hasDecl(App, "mcpHostMenuKey")) return false;
            if (!mcpHostMenuActive(app)) return false;
            try app.mcpHostMenuKey(.enter);
            return true;
        }

        fn usageMenuActive(app: *App) bool {
            return app.input_runtime.usage_menu.active;
        }

        const CompactCommandMenuKind = enum {
            statusline,
            info_panel,
            workspace,
        };

        fn activeCompactCommandMenu(app: *App) ?CompactCommandMenuKind {
            if (app.input_runtime.statusline_menu.active) return .statusline;
            if (app.input_runtime.info_panel.active) return .info_panel;
            if (app.input_runtime.workspace_menu.active) return .workspace;
            return null;
        }

        // A space never extends a mention token, so it ends the mention and
        // inserts through the normal composer path.
        fn dismissMentionSkillsMenuForSpace(app: *App) void {
            if (comptime !@hasField(App, "skills")) return;
            if (!app.skills.menu.active) return;
            if (!app.skills.menu.origin.isMention()) return;
            app.skills.closeMenu();
            app.shell.render_requests.request(.footer);
        }

        fn closeSkillsMenu(app: *App) bool {
            if (comptime !@hasField(App, "skills")) return false;
            if (!app.skills.menu.active) return false;
            app.skills.closeMenu();
            return true;
        }

        /// Opens the model picker on the cached catalog and revalidates it in
        /// the background, so models released mid-session appear once it lands.
        fn openModelMenu(app: *App) !void {
            if (comptime @hasDecl(App, "revalidateModelCache")) app.revalidateModelCache();
            try app.model_cache.openMenu();
        }

        fn openModelBrowseCatalog(app: *App) !void {
            if (comptime !@hasField(App, "model_cache")) return;
            closeMenusForModelCatalog(app);
            try showModelCatalog(app);
        }

        /// `/effort` names `/model` as what closed it; the other footer menus
        /// close as for any typed command's menu.
        fn closeMenusForModelCatalog(app: *App) void {
            _ = cancelEffortMenu(app, "model_menu_opened");
            app_commands.Handlers(App).closeFooterMenus(app);
        }

        fn showModelCatalog(app: *App) !void {
            try openModelMenu(app);
            app.input_runtime.inputResetState().clearCurrent(app.alloc);
            paste_blocks.clearBlocks(app.alloc, &app.input_runtime.entities.pasted_blocks);
            app.shell.render_requests.request(.footer);
        }

        /// Ctrl+P and a personal shortcut bound to `/model` share this path.
        fn openModelCatalogKey(app: *App, agent: *AppAgent) !void {
            if (comptime !@hasField(App, "model_cache")) return;
            // A second Ctrl+P backs out of the shortcut's flow
            // from the catalog or its inline effort and fast stages.
            if (exitModelPickerShortcutIfActive(app, agent, "ctrl_p")) return;
            if (modelMenuActive(app)) {
                _ = app_commands.Handlers(App).closeQueryMenus(app, agent, "ctrl_p");
                app.shell.render_requests.request(.footer);
                return;
            }
            if (modelPickerShortcutBlockReason(app, agent)) |reason| {
                debug_trace.logf("input", "open_model_catalog ignored reason={s}", .{reason});
                return;
            }
            // Before the draft is set aside: the query is the menu's, not a
            // draft to give back.
            _ = cancelEffortMenu(app, "model_menu_opened");
            try openModelPickerShortcut(app);
        }

        /// A personal shortcut with no binding does nothing, as an unbound
        /// Ctrl+digit always has. A preset never runs while a picker or menu
        /// owns the keyboard, so the preset path never borrows the composer.
        /// Runs the profile's binding for `chord` when the composer owns the
        /// keyboard. Returns false when nothing ran, so the original event
        /// routes exactly as before (unbound chords, other focus, prompts).
        fn routeBoundChord(app: *App, agent: *AppAgent, chord: shortcut_rules.Chord) !bool {
            if (comptime !@hasField(App, "personal_shortcuts")) return false;
            const entry = app.personal_shortcuts.map.find(chord) orelse return false;
            if (!composerOwnsKeyboard(app, agent)) return false;
            // fx keeps reserved keys for itself (shortcut_rules.reserved). The loader
            // refuses them; this is the same rule at the dispatch point.
            if (chord.reservedReason() != null) return false;
            // A bound chord is a key like any other, so it ends every armed
            // double press: the Ctrl+C exit, or the next Ctrl+C after the
            // menu it opens would quit fx, and both double-Esc gestures, or
            // the next Esc would clear the draft or stop the turn.
            endArmedPresses(app, "bound_chord");
            switch (entry.action) {
                .select_model => |*preset| try personal_shortcut_rt.applyPreset(app, agent, preset),
                .command => |*command| try runBoundCommand(app, agent, command.text()),
            }
            app.shell.render_requests.request(.footer);
            return true;
        }

        /// A bound command is a slash command the router recognizes, never the
        /// shell and never prompt text. Read-only and reversible commands run
        /// from the key and keep the draft. `/model` alone opens the native
        /// catalog. Only commands explicitly classified for preview enter an empty
        /// composer, and run only on Enter through the normal submit path with
        /// its confirmations. An existing draft is never replaced.
        fn runBoundCommand(app: *App, agent: *AppAgent, text: []const u8) !void {
            if (comptime !@hasDecl(App, "handleCommand")) return;
            const parsed = command_router.parse(app.slashRegistry(), text);
            switch (command_router.chordCommandRoute(parsed)) {
                .refuse => return refuseBoundChord(app, "this command is not available from shortcuts; nothing ran"),
                .run_now => try app.handleCommand(text),
                .open_catalog => try openModelCatalogKey(app, agent),
                .preview => {
                    if (draftHasState(app, agent)) {
                        return refuseBoundChord(app, "clear the draft to use this shortcut's command; nothing changed");
                    }
                    try app.input_runtime.textReplacementState().replace(app.alloc, text);
                    app.shell.render_requests.request(.footer);
                },
            }
        }

        fn writeShortcutRefusal(app: *App, body: []const u8) !void {
            try app.writeDomainNotice(.{ .topic = "shortcut", .tone = .warning, .body = body }, true);
        }

        /// A bound key already took the key, so the refusal says why nothing ran.
        /// The trace holds the fixed reason only, never the command text.
        fn refuseBoundChord(app: *App, body: []const u8) !void {
            debug_trace.logf("shortcut", "bound chord took the key, then refused: {s}", .{body});
            return writeShortcutRefusal(app, body);
        }

        /// Ctrl+P opens the same catalog `/model` opens, but the composer is
        /// only lent to the menu: the draft moves into a stash and comes back
        /// verbatim when the picker closes, whether a model was picked or not.
        fn openModelPickerShortcut(app: *App) !void {
            if (comptime !@hasField(App, "model_cache")) return;
            // Before the draft is set aside: a menu's query is not a draft,
            // and closing a query menu gives back a draft another model
            // picker set aside.
            closeMenusForModelCatalog(app);
            app.input_runtime.setDraftAsideForModelPicker(.ctrl_p);
            showModelCatalog(app) catch |err| {
                restoreModelPickerDraft(app);
                return err;
            };
        }

        fn restoreModelPickerDraft(app: *App) void {
            if (app.input_runtime.giveBackModelPickerDraft(app.alloc)) {
                app.shell.render_requests.request(.footer);
            }
        }

        /// A model picker lends the composer for its whole flow: Ctrl+P's
        /// catalog, then its inline effort and fast stages, or the `/model`
        /// picker opened for an agent's model. Once nothing owns it (a model
        /// was applied, Esc dismissed a stage, or an edit left the `/model`
        /// query), the set-aside draft comes back. A picker opened for an
        /// agent's model is settled with its target instead
        /// (`settleModelChoiceTarget`), so a stale stash never keeps Enter
        /// from submitting.
        pub fn settleModelPickerDraft(app: *App) void {
            const picker = app.input_runtime.modelPickerHoldingDraft() orelse return;
            if (comptime @hasField(App, "model_choice_target")) {
                if (picker == .agent_choice and app.model_choice_target != null) return;
            }
            if (modelMenuActive(app) or completion_rt.hasModelQuery(app)) return;
            const leftover_bytes = app.input_runtime.edit_state.input.items.len;
            if (leftover_bytes > 0) {
                debug_trace.logf(
                    "input",
                    "model picker flow ended; discarding borrowed composer bytes={d} picker={t} to restore the draft",
                    .{ leftover_bytes, picker },
                );
            }
            restoreModelPickerDraft(app);
        }

        /// A model picker still holds the composer until its draft comes
        /// back, even once its query is gone.
        fn modelPickerDraftStashed(app: *App) bool {
            return app.input_runtime.modelPickerHoldingDraft() != null;
        }

        /// Surfaces that own the keyboard make Ctrl+P a no-op instead of
        /// borrowing a composer they are already using.
        fn modelPickerShortcutBlockReason(app: *App, agent: *AppAgent) ?[]const u8 {
            if (settingsMenuActive(app)) return "settings_menu_active";
            if (helpMenuActive(app)) return "help_menu_active";
            if (skillsMenuActive(app)) return "skills_menu_active";
            if (sessionMenuActive(agent)) return "session_menu_active";
            if (forkMenuActive(agent)) return "fork_menu_active";
            if (mcpHostMenuActive(app)) return "mcp_menu_active";
            if (agentsMenuActive(app)) return "agents_menu_active";
            if (usageMenuActive(app)) return "usage_menu_active";
            if (comptime @hasField(App, "auth")) {
                if (app.auth.pickerView().active) return "auth_picker_active";
            }
            if (comptime @hasField(App, "terminal")) {
                if (app.terminal.fullTranscriptScreenActive()) return "full_transcript_active";
            }
            return null;
        }

        fn modelPickerShortcutBlocked(app: *App, agent: *AppAgent) bool {
            return modelPickerShortcutBlockReason(app, agent) != null;
        }

        /// Ctrl+T is a no-op while another surface owns the keyboard, and
        /// while the model picker or an `/effort ` query previews a level in
        /// the status line that is not the one in use.
        fn effortCycleShortcutBlocked(app: *App, agent: *AppAgent) bool {
            const reason: []const u8 = if (waitCardHoldsKeys(app, agent))
                "wait_card_holds_keys"
            else if (modelPickerShortcutBlocked(app, agent))
                "surface_owns_input"
            else if (modelMenuActive(app) or modelPickerDraftStashed(app))
                "model_picker_open"
            else if (completion_rt.hasModelQuery(app))
                "model_query"
            else
                return false;
            debug_trace.logf("input", "ctrl+t effort cycle ignored reason={s}", .{reason});
            return true;
        }

        fn toggleSessionPickerScopeIfActive(app: *App, agent: *AppAgent) !bool {
            if (comptime !runtime_profile.allows(App, .durable_sessions)) return false;
            if (comptime !agents.hasAgentField(App, "session_persistence")) return false;
            if (!agent.session_persistence.session_picker.active) return false;
            return try app_session_runtime.Runtime(App).toggleSessionPickerScope(app, agent);
        }

        fn dismissActiveMenusForComposerEdit(app: *App, agent: *AppAgent) bool {
            // The fork menu reads no query from the composer, so an edit
            // closes it; its subagent question holds keys until answered. The
            // agent list and the effort menu filter with it instead.
            const fork_menu_closed = !forkMenuAsking(agent) and cancelForkMenu(app, agent);
            return dismissAuthPickerForComposerEdit(app, agent) or fork_menu_closed;
        }

        pub fn dismissActiveMenusThenRedraw(app: *App, agent: *AppAgent) void {
            if (dismissActiveMenusForComposerEdit(app, agent)) {
                app.shell.render_requests.request(.footer);
            }
        }

        fn submitSkillsMenuSelection(app: *App, max_input_len: usize) !bool {
            if (comptime !@hasField(App, "skills")) return false;
            if (!app.skills.menu.active) return false;
            // Captured before the sync: a stale $ anchor makes the sync close
            // the menu, and close() resets origin to .command.
            const origin = app.skills.menu.origin;
            syncSkillsMenu(app);
            // A mention menu that is not shown offers nothing to take, so
            // Enter sends the prompt as typed.
            const shown = !origin.isMention() or app.skills.menuVisible();
            const skill = (if (shown) app.skills.selectedMenuSkill() else null) orelse {
                if (origin.isMention()) {
                    app.skills.closeMenu();
                    app.shell.render_requests.request(.footer);
                    return false;
                }
                return true;
            };
            const target = if (!origin.isMention())
                skill_runtime.SkillMenuTarget{ .start = 0, .end = app.input_runtime.edit_state.input.items.len }
            else
                app.skills.menu.target orelse skill_runtime.SkillMenuTarget{
                    .start = app.input_runtime.edit_state.cursor,
                    .end = app.input_runtime.edit_state.cursor,
                };
            const raw_len = app.input_runtime.entities.skillTokenInsertedLen(
                app.input_runtime.edit_state.input.items,
                target.end,
                skill.name,
            );
            if (!app.input_runtime.insertionState().canReplaceRange(
                target.start,
                target.end,
                raw_len,
                max_input_len,
            )) {
                app.skills.closeMenu();
                app.shell.render_requests.request(.footer);
                try input_limit_feedback.report(App, app, .composer, raw_len);
                return true;
            }

            try app.input_runtime.skillBindingState().bindSkillToken(
                app.alloc,
                target.start,
                target.end,
                skill.name,
                skill.path,
                skill_runtime.skillDisplaySource(app.skills.items, skill),
            );
            app.skills.closeMenu();
            app.shell.render_requests.request(.footer);
            return true;
        }

        fn changeSettingsMenuSelection(app: *App, agent: *AppAgent, delta: i32) !void {
            const menu = &app.input_runtime.settings_menu;
            if (comptime @hasField(App, "model_cache")) {
                if (app.model_cache.menu.active) {
                    if (delta < 0) try applyInlineSettingsModelSelection(app, agent);
                    return;
                }
            }

            const snapshot = app_commands.settingsCatalogSnapshot(app);
            const query = app.input_runtime.edit_state.input.items;
            const item = menu.selectedItem(&snapshot, query) orelse return;
            if (item.id == .model) {
                if (delta > 0 and comptime @hasField(App, "model_cache")) {
                    try openModelMenu(app);
                    app.shell.render_requests.request(.footer);
                }
                return;
            }

            const change = menu.changeSelectedOption(&snapshot, query, delta) orelse return;
            if (comptime @hasDecl(App, "notificationPreferences")) {
                try app_commands.applySettingsCatalogChange(app, change);
            }
            app.shell.render_requests.request(.footer);
        }

        fn applyInlineSettingsModelSelection(app: *App, agent: *AppAgent) !void {
            const selected = (try app.model_cache.menu.selectedModelAlloc(app.alloc)) orelse return;
            defer app.alloc.free(selected);
            try session_commands.Commands(App).selectModelFromPicker(
                app,
                agent,
                selected,
                agent.effort,
                session_commands.Commands(App).fastModeOf(app, agent),
                false,
            );
            app.model_cache.closeMenu();
            app.shell.render_requests.request(.footer);
        }

        fn submitSettingsMenuSelection(app: *App, agent: *AppAgent) !bool {
            if (!settingsMenuActive(app)) return false;
            if (comptime @hasField(App, "model_cache")) {
                if (app.model_cache.menu.active) {
                    try applyInlineSettingsModelSelection(app, agent);
                    return true;
                }

                const snapshot = app_commands.settingsCatalogSnapshot(app);
                const selected = app.input_runtime.settings_menu.selectedItem(
                    &snapshot,
                    app.input_runtime.edit_state.input.items,
                ) orelse return true;
                if (selected.id == .model) {
                    try openModelMenu(app);
                    app.shell.render_requests.request(.footer);
                }
            }
            return true;
        }

        fn submitCompactCommandMenuSelection(
            app: *App,
            menu: CompactCommandMenuKind,
            max_input_len: usize,
        ) !void {
            if (menu == .workspace) {
                try prepareWorkspaceMenuCommand(app, max_input_len);
                return;
            }
            // The panel only shows; Enter closes it as Esc does.
            if (menu == .info_panel) {
                app.input_runtime.info_panel.close();
                app.shell.render_requests.request(.footer);
                return;
            }
            const snapshot = app_commands.settingsCatalogSnapshot(app);
            const change = switch (menu) {
                .statusline => app.input_runtime.statusline_menu.selectedChange(snapshot),
                .info_panel, .workspace => unreachable,
            } orelse return;
            if (comptime @hasDecl(App, "notificationPreferences")) {
                try app_commands.applySettingsCatalogMenuChange(app, change);
            }
            app.shell.render_requests.request(.footer);
        }

        fn prepareWorkspaceMenuCommand(app: *App, max_input_len: usize) !void {
            if (comptime !@hasDecl(App, "workspaceAccess")) return;
            const entries = app.workspaceAccess().entries;
            const action = app.input_runtime.workspace_menu.selectedAction(entries) orelse return;

            var command: std.Io.Writer.Allocating = .init(app.alloc);
            defer command.deinit();
            switch (action) {
                .add => try command.writer.writeAll("/workspace add "),
                .remove => |index| {
                    if (index >= entries.len) return;
                    try command.writer.print("/workspace remove {s}", .{entries[index].path});
                },
                .clear => try command.writer.writeAll("/workspace clear"),
            }
            const text = command.written();
            if (text.len > max_input_len) return;
            var prepared_input = try app.input_runtime.textReplacementState().prepare(
                app.alloc,
                text,
            );
            defer prepared_input.deinit(app.alloc);

            app.input_runtime.workspace_menu.close();
            app.input_runtime.inputResetState().clearCurrent(app.alloc);
            paste_blocks.clearBlocks(app.alloc, &app.input_runtime.entities.pasted_blocks);
            app.input_runtime.textReplacementState().commit(app.alloc, &prepared_input);
            app.input_runtime.picker.dismissInlinePicker(.slash);
            app.shell.render_requests.request(.footer);
        }

        fn moveCompactCommandMenu(app: *App, menu: CompactCommandMenuKind, delta: i32) bool {
            return switch (menu) {
                .statusline => app.input_runtime.statusline_menu.move(delta),
                .info_panel => scrollInfoPanel(app, delta),
                .workspace => if (comptime @hasDecl(App, "workspaceAccess"))
                    app.input_runtime.workspace_menu.move(
                        delta,
                        app.workspaceAccess().entries,
                    )
                else
                    false,
            };
        }

        /// ↑↓ in a read-only panel, over the lines the footer shows it.
        fn scrollInfoPanel(app: *App, delta: i32) bool {
            const cols = app.shell.layout.cols;
            const projection = render_input.infoPanelProjection(&app.input_runtime.info_panel, cols, app.shell.layout.rows);
            const visible_rows = info_panel_presentation.footerRows(projection, cols, app.shell.layout.rows);
            return app.input_runtime.info_panel.scrollBy(
                delta,
                info_panel_presentation.lineCount(projection.rows, cols),
                info_panel_presentation.visibleLineCount(visible_rows),
            );
        }

        fn submitUsageMenuSelection(app: *App) bool {
            if (!usageMenuActive(app)) return false;
            if (app.input_runtime.usage_menu.openDetail(app.input_runtime.edit_state.input.items)) {
                app.shell.render_requests.request(.footer);
            }
            return true;
        }

        fn cycleUsageMenuPeriod(app: *App, delta: i32) !bool {
            if (!usageMenuActive(app)) return false;
            const current = app.input_runtime.usage_menu.period;
            const next = if (delta < 0) current.previous() else current.next();
            if (next != current) {
                try refreshUsageMenu(app, next);
            }
            return true;
        }

        fn routeCompactCommandMenuEscapeAction(
            app: *App,
            menu: CompactCommandMenuKind,
            resolved: input_action.Action,
        ) !void {
            if (menu == .statusline and
                (resolved == .cursor_left or resolved == .cursor_right))
            {
                const snapshot = app_commands.settingsCatalogSnapshot(app);
                const delta: i32 = if (resolved == .cursor_left) -1 else 1;
                const change = switch (menu) {
                    .statusline => app.input_runtime.statusline_menu.changeSelectedOption(&snapshot, delta),
                    .info_panel, .workspace => unreachable,
                } orelse return;
                if (comptime @hasDecl(App, "notificationPreferences")) {
                    try app_commands.applySettingsCatalogMenuChange(app, change);
                }
                return;
            }
            const delta: i32 = switch (resolved) {
                .cursor_up => -1,
                .cursor_down => 1,
                else => return,
            };
            _ = moveCompactCommandMenu(app, menu, delta);
            app.shell.render_requests.request(.footer);
        }

        fn refreshUsageMenu(app: *App, scope: usage.Period) !void {
            if (comptime !runtime_profile.allows(App, .profile_usage)) return;
            if (comptime @hasDecl(App, "refreshUsageMenu")) {
                try app.refreshUsageMenu(scope);
            } else {
                try app_commands.Handlers(App).refreshUsageMenu(app, scope);
            }
        }

        fn reloadUsageMenu(app: *App, scope: usage.Period) !void {
            if (comptime !runtime_profile.allows(App, .profile_usage)) return;
            if (comptime @hasDecl(App, "reloadUsageMenu")) {
                try app.reloadUsageMenu(scope);
            } else if (comptime @hasDecl(App, "refreshUsageMenu")) {
                try app.refreshUsageMenu(scope);
            } else {
                try app_commands.Handlers(App).reloadUsageMenu(app, scope);
            }
        }

        fn submitHelpMenuSelection(app: *App, max_input_len: usize, max_prompt_history: usize) !bool {
            if (!app.input_runtime.help_menu.active) return false;
            // A command picked in help replaces the composer, as a typed one
            // does. Over a draft the menu set aside, Enter runs nothing and
            // gives the draft back.
            if (app.input_runtime.help_menu_draft != null) {
                _ = app.input_runtime.closeHelpMenu(app.alloc, "enter_over_draft");
                try app.writeDomainNotice(.{
                    .topic = "help",
                    .tone = .warning,
                    .body = "nothing ran: help keeps your draft; run a command from help with an empty composer",
                }, true);
                app.shell.render_requests.request(.footer);
                return true;
            }
            if (app.slashRegistry().matchExact(app.input_runtime.edit_state.input.items) != null) {
                app.input_runtime.help_menu.close();
                return false;
            }
            const selected = app.input_runtime.help_menu.selectedSpec(
                app.slashRegistry(),
                app.input_runtime.edit_state.input.items,
            ) orelse {
                app.shell.render_requests.request(.footer);
                return true;
            };
            const inserted_len = selected.command.len + @intFromBool(selected.has_args);
            if (inserted_len > max_input_len) return true;
            var prepared_input = try app.input_runtime.textReplacementState().prepare(
                app.alloc,
                selected.command,
            );
            defer prepared_input.deinit(app.alloc);

            app.input_runtime.help_menu.close();
            app.input_runtime.inputResetState().clearCurrent(app.alloc);
            paste_blocks.clearBlocks(app.alloc, &app.input_runtime.entities.pasted_blocks);
            app.input_runtime.textReplacementState().commit(app.alloc, &prepared_input);
            if (selected.has_args) {
                try app.input_runtime.insertionState().insertByte(app.alloc, ' ', .clear);
                app.shell.render_requests.request(.footer);
                return true;
            }
            try submit_rt.submit(app, max_prompt_history);
            return true;
        }

        fn submitModelMenuSelection(app: *App, agent: *AppAgent) !bool {
            if (comptime !@hasField(App, "model_cache")) return false;
            if (!app.model_cache.menu.active) return false;
            const selected = (try app.model_cache.menu.selectedModelAlloc(app.alloc)) orelse {
                app.shell.render_requests.request(.footer);
                return true;
            };
            defer app.alloc.free(selected);

            // Ctrl+P and `/model` both continue into the inline effort and
            // fast stages. A Ctrl+P draft stays stashed while those stages
            // borrow the composer; settleModelPickerDraft hands it back once
            // the flow ends, and a failure here hands it back immediately.
            errdefer restoreModelPickerDraft(app);
            app.model_cache.closeMenu();
            app.input_runtime.inputResetState().clearCurrent(app.alloc);
            paste_blocks.clearBlocks(app.alloc, &app.input_runtime.entities.pasted_blocks);
            try completion_rt.beginExactModelSelection(app, agent, selected);
            return true;
        }

        fn submitAuthPickerSelection(app: *App, agent: *AppAgent) !bool {
            if (comptime !@hasField(App, "auth")) return false;
            // A running turn keeps its credential, except one waiting for the
            // sign-in fx opened for it: nothing is in flight, and finishing
            // the sign-in continues it.
            if (agent.stream.active and !recoveryWaitsForSignIn(app)) return false;
            if (!app.auth.pickerView().active) return false;
            const choice = app.auth.takePickerChoice(app.alloc) orelse {
                app.shell.render_requests.request(.footer);
                return true;
            };
            app.applyAuthPickerChoice(agent, choice) catch |err| {
                debug_trace.logf("auth", "picker choice failed choice={s} err={s}", .{ @tagName(choice), @errorName(err) });
                app.auth.closePicker(app.alloc);
                try app.writeDomainNotice(.{
                    .topic = "auth",
                    .tone = .@"error",
                    .body = "Could not load that credential. The current source is unchanged.",
                }, true);
                app.shell.render_requests.request(.footer);
                return true;
            };
            app.shell.render_requests.request(.footer);
            return true;
        }

        fn submitSlashPickerSelection(app: *App, agent: *AppAgent) !bool {
            if (comptime !@hasField(App, "skills")) return false;
            if (nonSlashPickerOwnsEnter(app, agent)) return false;
            const items = app.input_runtime.edit_state.input.items;
            const prefix = command_specs.slashCompletionPrefix(
                app.slashRegistry(),
                items,
            ) orelse return false;
            const count = completion_rt.visibleSlashCompletionCount(app, agent);
            if (app.slashRegistry().matchExact(prefix)) |exact| {
                // `/rename` typed in full waits for its title, as when it is
                // picked from a prefix below. `/rename ` with nothing after
                // it is sent on purpose, so it runs and says how to use it.
                if (count == 0 or !exact.command.requires_args) return false;
                if (std.mem.trimEnd(u8, prefix, " \t").len != prefix.len) return false;
                try typeCommandAwaitingArgument(app, prefix);
                return true;
            }
            if (count == 0) return false;
            const idx = app.input_runtime.picker.slash_completion_index % count;
            if (!picker_presentation.mixedSlashCompletionIsSkill(
                app.slashRegistry(),
                prefix,
                app.skills.items,
                idx,
            )) {
                const selected = picker_presentation.nthMixedSlashCompletionText(
                    app.slashRegistry(),
                    prefix,
                    app.skills.items,
                    idx,
                ) orelse return false;
                const spec = app.slashRegistry().matchExact(selected) orelse return false;
                if (spec.command.requires_args) {
                    // Only while the name is still being typed: text after it
                    // is the argument, and Enter sends it as it is.
                    if (std.mem.findAny(u8, prefix, " \t") != null) return false;
                    try typeCommandAwaitingArgument(app, selected);
                    return true;
                }
                if (spec.command.kind != .model) return false;
                try openModelBrowseCatalog(app);
                return true;
            }
            return try bindSelectedSlashSkill(app, idx);
        }

        /// Replaces the composer text with `command` and a space, so the
        /// command waits for its argument.
        fn typeCommandAwaitingArgument(app: *App, command: []const u8) !void {
            var buf: [128]u8 = undefined;
            const with_space = std.mem.print(&buf, "{s} ", .{command}) catch command;
            try app.input_runtime.textReplacementState().replace(app.alloc, with_space);
            app.shell.render_requests.request(.footer);
        }

        fn nonSlashPickerOwnsEnter(app: *App, agent: *AppAgent) bool {
            if (completion_rt.hasCopyQuery(app)) return true;
            if (completion_rt.filePickerOwnsSurface(app, agent)) return true;
            // Bare `/model` and `/model …` own Enter over slash/skill bind. Mid-turn
            // commit is gated separately when the model list stays hidden.
            if (app.input_runtime.picker.isModelShapedInput(&app.input_runtime.edit_state)) return true;
            if (comptime agents.hasAgentField(App, "stream")) {
                if (agent.stream.active) return false;
            }
            if (comptime agents.hasAgentField(App, "session_persistence")) {
                if (agent.session_persistence.session_picker.active) return true;
            }
            if (comptime @hasField(App, "auth")) {
                if (app.auth.pickerView().active) return true;
            }
            return false;
        }

        /// Validates a typed `/model <id> <effort> [speed]` and applies it. The model's
        /// capabilities are read once, for the validation and the apply alike.
        fn submitExplicitModelSelection(
            app: *App,
            agent: *AppAgent,
            parsed: ExplicitModelSelectionParse,
        ) !bool {
            switch (parsed) {
                .none => return false,
                .invalid => try writeExplicitModelUsage(app),
                .selection => |selection| {
                    const capabilities = model_capabilities.resolveForApp(App, app, selection.model);
                    switch (validateExplicitModelSelection(selection, capabilities)) {
                        .selection => {
                            // `selection.model` points into the composer, which is
                            // cleared before the choice applies: the choice gives a
                            // card's stashed draft back in its place.
                            const model = try app.alloc.dupe(u8, selection.model);
                            defer app.alloc.free(model);
                            app.input_runtime.inputResetState().clearCurrent(app.alloc);
                            try session_commands.Commands(App).selectModelFromPickerFrom(
                                app,
                                agent,
                                model,
                                capabilities,
                                selection.effort,
                                selection.fast_mode,
                                selection.ultrafast_mode,
                            );
                        },
                        .none, .invalid => try writeExplicitModelUsage(app),
                    }
                },
            }
            app.shell.render_requests.request(.footer);
            return true;
        }

        fn writeExplicitModelUsage(app: *App) !void {
            try app.writeDomainNotice(.{
                .topic = "",
                .tone = .@"error",
                .body = "usage: /model <id> <effort> [normal|fast|ultrafast]",
            }, true);
        }

        fn bindSelectedSlashSkill(app: *App, selected_index: usize) !bool {
            if (comptime !@hasField(App, "skills")) return false;
            const items = app.input_runtime.edit_state.input.items;
            const prefix = command_specs.slashCompletionPrefix(
                app.slashRegistry(),
                items,
            ) orelse return false;
            const skill = picker_presentation.nthMixedSlashCompletionSkill(
                app.slashRegistry(),
                prefix,
                app.skills.items,
                selected_index,
            ) orelse return false;
            const leading_ws = items.len - prefix.len;
            debug_trace.logf(
                "skills",
                "slash menu replaced composer text with skill={s} dropped_bytes={d}",
                .{ skill.name, prefix.len },
            );
            try app.input_runtime.skillBindingState().bindSkillToken(
                app.alloc,
                leading_ws,
                leading_ws + prefix.len,
                skill.name,
                skill.path,
                skill_runtime.skillDisplaySource(app.skills.items, skill),
            );
            app.input_runtime.picker.resetInlinePickerEpisode();
            app.shell.render_requests.request(.footer);
            return true;
        }

        pub fn syncCatalogMenus(app: *App, agent: *AppAgent) void {
            syncAgentsMenu(app);
            syncSettingsMenu(app);
            syncHelpMenu(app);
            syncSkillsMenu(app);
            syncModelMenu(app);
            syncUsageMenu(app);
            syncEffortMenu(app);
            syncSessionMenu(app, agent);
            syncMcpHostMenu(app);
        }

        fn syncUsageMenu(app: *App) void {
            if (!app.input_runtime.usage_menu.active) return;
            app.input_runtime.usage_menu.resetForQuery();
        }

        fn syncEffortMenu(app: *App) void {
            app.input_runtime.effort_menu.setQuery(app.input_runtime.edit_state.input.items);
        }

        fn syncMcpHostMenu(app: *App) void {
            if (comptime !@hasField(App, "mcp") or !@hasDecl(@TypeOf(app.mcp), "hostMenuFilterChanged")) return;
            app.mcp.hostMenuFilterChanged(app.input_runtime.edit_state.input.items);
        }

        fn syncSettingsMenu(app: *App) void {
            if (!app.input_runtime.settings_menu.active) return;
            app.input_runtime.settings_menu.resetForQuery();
        }

        fn syncHelpMenu(app: *App) void {
            if (!app.input_runtime.help_menu.active) return;
            app.input_runtime.help_menu.resetForQuery();
        }

        fn syncSkillsMenu(app: *App) void {
            if (comptime !@hasField(App, "skills")) return;
            if (!app.skills.menu.active) return;
            if (!app.skills.menu.origin.isMention()) {
                app.skills.setMenuQuery(
                    app.alloc,
                    app.input_runtime.edit_state.input.items,
                );
                return;
            }
            const target = app.skills.menu.target orelse return;
            const items = app.input_runtime.edit_state.input.items;
            if (target.start >= items.len or items[target.start] != '$') {
                app.skills.closeMenu();
                return;
            }
            const end = skillTokenEnd(items, target.start + 1);
            app.skills.menu.target = .{ .start = target.start, .end = end };
            app.skills.setMenuQuery(app.alloc, items[target.start + 1 .. end]);
        }

        fn syncModelMenu(app: *App) void {
            if (comptime !@hasField(App, "model_cache")) return;
            if (!app.model_cache.menu.active) return;
            app.model_cache.setMenuQuery(app.input_runtime.edit_state.input.items);
        }

        fn syncSessionMenu(app: *App, agent: *AppAgent) void {
            if (comptime !agents.hasAgentField(App, "session_persistence")) return;
            const picker = &agent.session_persistence.session_picker;
            if (!picker.active) return;
            if (comptime !runtime_profile.allows(App, .durable_sessions)) {
                picker.setQuery(app.input_runtime.edit_state.input.items);
                return;
            }
            app_session_runtime.Runtime(App).searchSessionPicker(app, agent) catch |err| {
                debug_trace.logf(
                    "session",
                    "session picker search dropped the listed sessions err={s}",
                    .{@errorName(err)},
                );
            };
        }

        fn skillTokenEnd(items: []const u8, start: usize) usize {
            var end = start;
            while (end < items.len) : (end += 1) {
                const byte = items[end];
                if (!(std.ascii.isAlphanumeric(byte) or byte == '_' or byte == '-' or byte == '.' or byte == ':')) break;
            }
            return end;
        }

        fn cycleSkillsMenuSource(app: *App, delta: i32) bool {
            if (comptime !@hasField(App, "skills")) return false;
            if (!app.skills.menuVisible()) return false;
            return app.skills.moveMenuSourceFilter(delta);
        }

        fn slashMenuVisibleForCue(app: *App, agent: *AppAgent) bool {
            if (comptime !@hasDecl(App, "playSlashMenuSound")) return false;
            if (comptime @hasDecl(App, "soundMaxEnabled")) {
                if (!app.soundMaxEnabled()) return false;
            }
            return completion_rt.slashCompletionCount(app, agent) > 0;
        }

        fn announceSlashMenuOpened(app: *App, agent: *AppAgent, was_visible: bool) void {
            if (comptime !@hasDecl(App, "playSlashMenuSound")) return;
            if (comptime @hasDecl(App, "soundMaxEnabled")) {
                if (!app.soundMaxEnabled()) return;
            }
            if (was_visible) return;
            if (completion_rt.slashCompletionCount(app, agent) == 0) return;
            app.playSlashMenuSound();
        }

        fn cycleModelMenuProvider(app: *App, delta: i32) bool {
            if (comptime !@hasField(App, "model_cache")) return false;
            if (!app.model_cache.menu.active) return false;
            _ = app.model_cache.menu.moveProvider(delta);
            return true;
        }

        fn cycleSettingsMenuCategory(app: *App, delta: i32) bool {
            if (!app.input_runtime.settings_menu.cycleCategory(delta)) return false;
            if (comptime @hasField(App, "model_cache")) app.model_cache.closeMenu();
            return true;
        }

        fn cycleHelpMenuCategory(app: *App, delta: i32) bool {
            return app.input_runtime.help_menu.cycleCategory(delta);
        }

        fn expireEscClearArm(app: *App, now: i64) void {
            const transition = gesture_state.expireEscapeClear(
                app.input_runtime.gestures,
                now,
            );
            app.input_runtime.gestures = transition.next;
            if (transition.cleared) {
                app.shell.render_requests.request(.footer);
            }
        }

        fn expireEscapeInterruptArm(app: *App, agent: *AppAgent, now: i64) void {
            // An armed interrupt guards one active operation. When that
            // operation settles on its own, the arm must not carry into
            // whatever work starts next.
            if (app.input_runtime.gestures.escapeInterruptArmed() and
                !interrupt_rt.hasActiveOperation(app, agent))
            {
                _ = disarmEscapeInterrupt(app, "operation_settled");
                return;
            }
            const transition = gesture_state.expireEscapeInterrupt(
                app.input_runtime.gestures,
                now,
            );
            app.input_runtime.gestures = transition.next;
            if (transition.cleared) {
                debug_trace.logf(
                    "input",
                    "event=esc_interrupt_disarmed reason=timeout",
                    .{},
                );
                app.shell.render_requests.request(.footer);
            }
        }

        fn expireCtrlCExitArm(app: *App, now: i64) void {
            const transition = gesture_state.expireCtrlCExit(
                app.input_runtime.gestures,
                now,
            );
            app.input_runtime.gestures = transition.next;
            if (transition.cleared) {
                debug_trace.logf(
                    "input",
                    "event=ctrl_c_exit_disarmed reason=timeout",
                    .{},
                );
                app.shell.render_requests.request(.footer);
            }
        }

        fn disarmCtrlCExit(app: *App, reason: []const u8) void {
            const transition = gesture_state.disarmCtrlCExit(
                app.input_runtime.gestures,
            );
            app.input_runtime.gestures = transition.next;
            if (transition.cleared) {
                debug_trace.logf(
                    "input",
                    "event=ctrl_c_exit_disarmed reason={s}",
                    .{reason},
                );
                app.shell.render_requests.request(.footer);
            }
        }

        /// A Ctrl+C that a prompt, the sign-in picker, or the full transcript
        /// takes as its own key ends an armed exit, as one that closes a menu
        /// does. A prompt can open while the hint shows, and only
        /// handleSemanticCtrlC arms the exit, so the next Ctrl+C arms it
        /// again instead of quitting fx.
        fn endArmedExitOnCtrlC(app: *App, byte: u8) void {
            if (byte == 3) disarmCtrlCExit(app, "modal_ctrl_c");
        }

        /// Whether `action` is no key at all: a mouse report or a paste
        /// marker. It ends no armed double press, in the agent list or
        /// outside it, so both read this one list (R1.8).
        fn notAKey(action: input_action.Action) bool {
            return switch (action) {
                .mouse_wheel, .mouse_pointer, .paste_start, .paste_end => true,
                else => false,
            };
        }

        /// Ends the armed Ctrl+C exit and both double-Esc gestures, as a key
        /// the person pressed does.
        fn endArmedPresses(app: *App, reason: []const u8) void {
            disarmCtrlCExit(app, reason);
            if (disarmEscapeClear(app)) app.shell.render_requests.request(.footer);
            _ = disarmEscapeInterrupt(app, reason);
        }

        fn disarmEscapeClear(app: *App) bool {
            const transition = gesture_state.disarmEscapeClear(
                app.input_runtime.gestures,
            );
            app.input_runtime.gestures = transition.next;
            return transition.cleared;
        }

        fn disarmEscapeInterrupt(app: *App, reason: []const u8) bool {
            const transition = gesture_state.disarmEscapeInterrupt(
                app.input_runtime.gestures,
            );
            app.input_runtime.gestures = transition.next;
            if (transition.cleared) {
                debug_trace.logf(
                    "input",
                    "event=esc_interrupt_disarmed reason={s}",
                    .{reason},
                );
                app.shell.render_requests.request(.footer);
            }
            return transition.cleared;
        }

        fn resolveEscape(app: *App, agent: *AppAgent, was_cancel_pending: bool, now: i64) !void {
            if (try full_transcript_rt.routeAction(app, agent, .escape)) return;
            // Ahead of the prompts: the open agent list shows `agent` only as
            // a preview, and Esc goes back from it.
            if (try backAgentsMenu(app)) {
                _ = disarmEscapeClear(app);
                _ = disarmEscapeInterrupt(app, "menu");
                return;
            }
            // Esc on the wait card ends that subagent's turn, and touches
            // nothing of the view's own agent.
            if (comptime agents.hasAgentField(App, "wait_card_prompt")) {
                if (agent.wait_card_prompt.isActive()) {
                    _ = try answerWaitCard(app, .cancel);
                    _ = disarmEscapeClear(app);
                    _ = disarmEscapeInterrupt(app, "wait_card");
                    return;
                }
            }
            // Esc answers `/fork`'s question: fork without the subagents (D97).
            if (try answerForkQuestionOnEscape(app, agent)) {
                _ = disarmEscapeClear(app);
                _ = disarmEscapeInterrupt(app, "fork_question");
                return;
            }
            if (was_cancel_pending) {
                if (agent.question_prompt.isActive()) {
                    // Freeform answers mirror the composer's Esc contract:
                    // Esc on a non-empty draft arms, a second press within
                    // the window clears it, and only an empty field lets
                    // Esc cancel the batch.
                    _ = disarmEscapeInterrupt(app, "question_prompt");
                    if (agent.question_prompt.freeformDraftLen() > 0) {
                        const transition = gesture_state.pressEscapeClear(
                            app.input_runtime.gestures,
                            now,
                        );
                        app.input_runtime.gestures = transition.next;
                        if (transition.result == .activated) {
                            agent.question_prompt.clearFreeformDraft("escape_clear");
                        }
                        app.shell.render_requests.request(.modal);
                        app.shell.render_requests.request(.footer);
                        return;
                    }
                    try question_rt.cancelQuestionPrompt(app, agent);
                    return;
                }
                if (agent.approval_prompt.isActive()) {
                    try approval_rt.cancelApprovalOperation(app, agent);
                    _ = disarmEscapeClear(app);
                    _ = disarmEscapeInterrupt(app, "approval_prompt");
                    return;
                }
                if (try cancelMenuOnEscape(app, agent)) {
                    _ = disarmEscapeClear(app);
                    _ = disarmEscapeInterrupt(app, "menu");
                    app.shell.render_requests.request(.footer);
                    return;
                }
                if (completion_rt.dismissVisibleInlinePicker(app, agent)) {
                    _ = disarmEscapeClear(app);
                    _ = disarmEscapeInterrupt(app, "inline_picker");
                    app.shell.render_requests.request(.footer);
                    return;
                }
                if (interrupt_rt.dismissCompactionFeedback(app, agent)) {
                    _ = disarmEscapeClear(app);
                    _ = disarmEscapeInterrupt(app, "compaction_feedback");
                    return;
                }
                // A request that waits for the user ends on one Esc, which
                // also closes a sign-in fx opened for it.
                if (recoveryWaitsForUser(app)) {
                    if (comptime @hasField(App, "auth")) {
                        if (app.auth.pickerView().active) app.auth.closePicker(app.alloc);
                    }
                    try interrupt_rt.cancelActiveOperation(app, agent);
                    _ = disarmEscapeClear(app);
                    _ = disarmEscapeInterrupt(app, "recovery_need_user");
                    app.shell.render_requests.request(.footer);
                    return;
                }
                // Interrupting active work requires a confirming second Esc
                // within the gesture window. The first press only arms.
                const transition = gesture_state.pressEscapeInterrupt(
                    app.input_runtime.gestures,
                    now,
                );
                app.input_runtime.gestures = transition.next;
                if (transition.result == .activated) {
                    try interrupt_rt.cancelActiveOperation(app, agent);
                } else {
                    debug_trace.logf(
                        "input",
                        "event=esc_interrupt_armed target=active_operation",
                        .{},
                    );
                }
                _ = disarmEscapeClear(app);
                app.shell.render_requests.request(.footer);
                return;
            }

            if (agent.approval_prompt.isActive()) {
                _ = disarmEscapeClear(app);
                return;
            }
            if (try cancelMenuOnEscape(app, agent)) {
                _ = disarmEscapeClear(app);
                app.shell.render_requests.request(.footer);
                return;
            }
            if (popOrCloseAuthPicker(app, agent)) {
                _ = disarmEscapeClear(app);
                app.shell.render_requests.request(.footer);
                return;
            }
            if (completion_rt.dismissVisibleInlinePicker(app, agent)) {
                _ = disarmEscapeClear(app);
                app.shell.render_requests.request(.footer);
                return;
            }
            if (interrupt_rt.cancelScheduledCompaction(app, agent)) {
                if (comptime @hasDecl(App, "playCancelSound")) app.playCancelSound();
                _ = disarmEscapeClear(app);
                return;
            }
            if (interrupt_rt.dismissCompactionFeedback(app, agent)) {
                _ = disarmEscapeClear(app);
                return;
            }
            if (!draftHasState(app, agent)) {
                _ = disarmEscapeClear(app);
                return;
            }
            const transition = gesture_state.pressEscapeClear(
                app.input_runtime.gestures,
                now,
            );
            app.input_runtime.gestures = transition.next;
            if (transition.result == .activated) {
                clearDraftState(app, agent, "double_escape");
                app.shell.render_requests.request(.footer);
                if (comptime @hasDecl(App, "playInputClearedSound")) app.playInputClearedSound();
            } else {
                app.shell.render_requests.request(.footer);
            }
        }

        /// Whether the status row shows a request that waits for the user.
        fn recoveryWaitsForUser(app: *App) bool {
            if (comptime !@hasDecl(@TypeOf(app.shell), "worker_status_state")) return false;
            return app.shell.worker_status_state().waitsForUser();
        }

        fn recoveryWaitsForSignIn(app: *App) bool {
            if (comptime !@hasDecl(@TypeOf(app.shell), "worker_status_state")) return false;
            return app.shell.worker_status_state().waitsForSignIn();
        }

        fn cancelCompactCommandMenu(app: *App) bool {
            if (app.input_runtime.statusline_menu.active) {
                app.input_runtime.statusline_menu.close();
                return true;
            }
            if (app.input_runtime.info_panel.active) {
                app.input_runtime.info_panel.close();
                return true;
            }
            if (app.input_runtime.workspace_menu.active) {
                app.input_runtime.workspace_menu.close();
                return true;
            }
            return false;
        }

        /// A detail screen goes back to the table and keeps the query. The
        /// table closes on one press, clears the query, and gives back the
        /// draft `/usage` set aside, as help, settings, and `/model` do.
        fn cancelUsageMenu(app: *App, reason: []const u8) bool {
            if (!usageMenuActive(app)) return false;
            if (app.input_runtime.usage_menu.closeDetail()) return true;
            app_commands.Handlers(App).closeUsageMenu(app, reason);
            return true;
        }

        /// Esc closes the menu on top. Every menu that searches with the
        /// composer closes through `closeQueryMenus`, which traces it once
        /// and closes a `/model` list open inside `/settings` too. An MCP
        /// server's screen goes back to the list, and a session row that
        /// opens drops its open while the picker stays.
        fn cancelMenuOnEscape(app: *App, agent: *AppAgent) !bool {
            if (cancelCompactCommandMenu(app)) return true;
            if (comptime @hasDecl(App, "mcpHostMenuKey")) {
                if (mcpHostMenuActive(app) and !mcpHostMenuOnList(app)) {
                    try app.mcpHostMenuKey(.escape);
                    return true;
                }
            }
            if (cancelUsageMenu(app, "escape")) return true;
            if (cancelHelpMenu(app)) return true;
            if (comptime agents.hasAgentField(App, "session_persistence")) {
                if (sessionPickerOpening(agent) and app_session_runtime.Runtime(App).cancelSessionPickerOpen(app, agent)) return true;
            }
            if (app_commands.Handlers(App).closeQueryMenus(app, agent, "escape")) return true;
            if (dismissSkillMention(app)) return true;
            if (cancelForkMenu(app, agent)) return true;
            return cancelEffortMenu(app, "escape");
        }

        fn mcpHostMenuOnList(app: *App) bool {
            if (comptime !@hasField(App, "mcp") or !@hasDecl(@TypeOf(app.mcp), "hostMenuOnList")) return true;
            return app.mcp.hostMenuOnList();
        }

        /// A `$` or pasted skill mention list closes and keeps its text,
        /// which is part of the draft.
        fn dismissSkillMention(app: *App) bool {
            if (comptime !@hasField(App, "skills")) return false;
            if (!app.skills.menuVisible() or !app.skills.menu.origin.isMention()) return false;
            app.skills.closeMenu();
            app.input_runtime.picker.dismissInlinePicker(.skill);
            return true;
        }

        fn cancelHelpMenu(app: *App) bool {
            return app.input_runtime.closeHelpMenu(app.alloc, "escape");
        }

        fn cancelForkMenu(app: *App, agent: *AppAgent) bool {
            if (comptime !agents.hasAgentField(App, "session_persistence")) return false;
            if (!forkMenuActive(agent)) return false;
            agent.session_persistence.fork_menu.close(app.alloc);
            return true;
        }

        fn cancelEffortMenu(app: *App, reason: []const u8) bool {
            return app.input_runtime.cancelEffortMenu(app.alloc, reason);
        }

        /// Applies the level highlighted in the `/effort` menu and closes it.
        /// With no level matching the query, Enter keeps the menu open and
        /// never sends the query as a prompt.
        fn submitEffortMenuSelection(app: *App, agent: *AppAgent) !bool {
            const menu = &app.input_runtime.effort_menu;
            if (!menu.active) return false;
            const effort = menu.selectedEffort() orelse {
                debug_trace.logf("input", "effort menu enter ignored reason=no_matching_level", .{});
                app.shell.render_requests.request(.footer);
                return true;
            };
            _ = cancelEffortMenu(app, "applied");
            try session_commands.Commands(App).selectEffort(app, agent, effort);
            app.shell.render_requests.request(.footer);
            return true;
        }
    };
}
test "wait card: digits choose, Enter runs, Esc and Ctrl+C cancel, Ctrl+V is ignored, and control keys pass through" {
    const Key = WaitCardKey;
    const question = question_prompt.Action;
    try std.testing.expectEqual(std.meta.Tag(Key).choose, std.meta.activeTag(waitCardKey('2', .{ .select_ordinal = 1 })));
    switch (waitCardKey('2', .{ .select_ordinal = 1 })) {
        .choose => |index| try std.testing.expectEqual(@as(usize, 1), index),
        else => return error.TestUnexpectedResult,
    }
    try std.testing.expectEqual(std.meta.Tag(Key).run, std.meta.activeTag(waitCardKey('\r', question.submit)));
    // Ctrl+J has no question action, so it goes where every other edit goes.
    try std.testing.expectEqual(std.meta.Tag(Key).pass_through, std.meta.activeTag(waitCardKey('\n', null)));
    // Ctrl+C is `.cancel` for the card exactly as it is for a question prompt
    // and the out-of-credits picker: the decoder maps byte 3 to it
    // (`src/ui/input/runtime.zig:141`), so the card changes no meaning.
    try std.testing.expectEqual(std.meta.Tag(Key).cancel, std.meta.activeTag(waitCardKey(3, question.cancel)));
    // Esc is the terminal's own byte and cancels through the decoded action;
    // every other control byte keeps its own meaning.
    try std.testing.expectEqual(std.meta.Tag(Key).pass_through, std.meta.activeTag(waitCardKey(0x1b, null)));
    try std.testing.expectEqual(std.meta.Tag(Key).pass_through, std.meta.activeTag(waitCardKey(0x0f, null)));
    try std.testing.expectEqual(std.meta.Tag(Key).pass_through, std.meta.activeTag(waitCardKey(0x10, null)));
    try std.testing.expectEqual(std.meta.Tag(Key).pass_through, std.meta.activeTag(waitCardKey(0x18, null)));
    try std.testing.expectEqual(std.meta.Tag(Key).pass_through, std.meta.activeTag(waitCardKey(ctrl_g_upgrade_byte, null)));
    // Ctrl+V would read the clipboard into the composer the card covers, and
    // Ctrl+D and Tab would edit or complete its hidden draft.
    try std.testing.expectEqual(std.meta.Tag(Key).ignore, std.meta.activeTag(waitCardKey(ctrl_v_byte, null)));
    try std.testing.expectEqual(std.meta.Tag(Key).ignore, std.meta.activeTag(waitCardKey(ctrl_d_byte, null)));
    try std.testing.expectEqual(std.meta.Tag(Key).ignore, std.meta.activeTag(waitCardKey('\t', null)));
    // Typed text never reaches the view's agent.
    try std.testing.expectEqual(std.meta.Tag(Key).ignore, std.meta.activeTag(waitCardKey('a', null)));
    try std.testing.expectEqual(std.meta.Tag(Key).ignore, std.meta.activeTag(waitCardKey(0xc3, null)));
}

const ApprovalCancelEvent = enum {
    request_cancel,
};

const FakeApprovalCancelWorker = struct {
    cancel_requested: bool = false,
    order: [1]ApprovalCancelEvent = undefined,
    order_len: usize = 0,

    fn record(self: *FakeApprovalCancelWorker, event: ApprovalCancelEvent) void {
        if (self.order_len < self.order.len) {
            self.order[self.order_len] = event;
            self.order_len += 1;
        }
    }

    pub fn isCancelRequested(self: *const FakeApprovalCancelWorker) bool {
        return self.cancel_requested;
    }

    pub fn queuedPromptCount(_: *const FakeApprovalCancelWorker) usize {
        return 0;
    }

    pub fn requestCancel(self: *FakeApprovalCancelWorker) void {
        self.cancel_requested = true;
        self.record(.request_cancel);
    }

    pub fn cancelApprovalTurn(self: *FakeApprovalCancelWorker) void {
        self.requestCancel();
    }

    fn submitPermissionResponse(
        _: *FakeApprovalCancelWorker,
        _: u64,
        response: permission_request.OwnedPermissionResponse,
    ) worker_runtime.PermissionSubmissionResult {
        var owned = response;
        owned.deinit();
        return .accepted;
    }

    pub fn submitQuestionBatchAnswer(_: *FakeApprovalCancelWorker, _: std.mem.Allocator, _: ?[]const []const u8, _: ?worker_runtime.QuestionResumeObserver) !void {}
};

const FakeApprovalPacer = struct {
    cleared: bool = false,

    pub fn clear(self: *FakeApprovalPacer, alloc: std.mem.Allocator) void {
        _ = alloc;
        self.cleared = true;
    }

    pub fn takeDeferredSaveFailure(_: *FakeApprovalPacer) ?anyerror {
        return null;
    }
};

const FakeInactiveSubagents = struct {
    fn isViewActive(_: *const FakeInactiveSubagents) bool {
        return false;
    }
};

const FakeApprovalShell = struct {
    render_requests: render_request.RenderRequestState = .{},
    layout: types.Layout = .{
        .rows = 24,
        .cols = 80,
        .content_bottom = 20,
        .divider_top_row = 21,
        .input_row = 22,
        .divider_bottom_row = 23,
        .hint_row = 24,
    },
    transcript: std.ArrayList(u8) = .empty,

    pub fn freezeAssistantTail(_: *FakeApprovalShell, _: std.mem.Allocator, _: []const u8) !void {}

    fn deinit(self: *FakeApprovalShell, alloc: std.mem.Allocator) void {
        self.transcript.deinit(alloc);
    }

    fn updateRawBytesEntry(_: *FakeApprovalShell, _: std.mem.Allocator, _: u32, _: []const u8) !bool {
        return false;
    }

    fn appendRawTranscriptEntry(_: *FakeApprovalShell, _: std.mem.Allocator, _: []const u8) !u32 {
        return 1;
    }

    pub fn scrollFullTranscript(
        _: *FakeApprovalShell,
        _: input_action.MouseWheel,
        _: transcript_runtime.TranscriptRuntime.FullTranscriptScrollUnit,
    ) void {}
};

const routing_test_slash_specs = [_]command_specs.SlashSpec{
    .{ .kind = .help, .command = "/help", .help_entry = "/help", .completion_description = "show available slash commands", .presentation_category = .general },
    .{ .kind = .clear_screen, .command = "/clear", .help_entry = "/clear", .completion_description = "clear the terminal transcript", .presentation_category = .general },
    .{ .kind = .image, .command = "/image", .aliases = &.{"/img"}, .help_entry = "/image <path> (/img)", .completion_description = "attach an image by path", .presentation_category = .media, .has_args = true, .accepts_payload = true },
    .{ .kind = .images, .command = "/images", .help_entry = "/images [clear]", .completion_description = "manage pending image attachments", .presentation_category = .media, .has_args = true, .accepts_payload = true },
    .{ .kind = .model, .command = "/model", .help_entry = "/model <id-or-query>", .completion_description = "choose a model", .presentation_category = .model, .has_args = true, .accepts_payload = true, .requires_prompt_credential = true },
    .{ .kind = .skills, .command = "/skills", .help_entry = "/skills", .completion_description = "browse and manage skills", .presentation_category = .extensions, .has_args = true, .accepts_payload = true },
    .{ .kind = .workspace, .command = "/workspace", .help_entry = "/workspace [list|add PATH|remove PATH|clear]", .completion_description = "manage additional workspace directories", .presentation_category = .workspace, .has_args = true, .accepts_payload = true },
};
const routing_test_slash_registry = command_specs.SlashRegistry{ .commands = routing_test_slash_specs[0..] };

const FakeApprovalCancelApp = struct {
    alloc: std.mem.Allocator,
    approval_screen: interaction_state.ApprovalScreenState = .{},
    subagents: FakeInactiveSubagents = .{},
    input_runtime: core_input_runtime.Runtime = .{},
    terminal_input_runtime: test_ui_input.Runtime = .{},
    main_agent: struct {
        pending_images: std.ArrayList(types.ImageAttachment) = .empty,
        approval_prompt: approval_prompt.ApprovalPrompt = .{},
        question_prompt: question_prompt.QuestionPrompt = .{},
        worker: FakeApprovalCancelWorker = .{},
        stream: types.StreamState = .{ .active = true },
    } = .{},
    shell: FakeApprovalShell = .{},
    pacer: FakeApprovalPacer = .{},
    transcript: std.ArrayList(u8) = .empty,
    last_class: transcript_runtime.RawEntryClass = .unknown_raw,
    notice_topic: std.ArrayList(u8) = .empty,
    notice_body: std.ArrayList(u8) = .empty,
    notice_tone: types.NoticeTone = .information,

    pub fn slashRegistry(_: *const FakeApprovalCancelApp) command_specs.SlashRegistry {
        return routing_test_slash_registry;
    }

    fn deinit(self: *FakeApprovalCancelApp) void {
        self.agent().approval_prompt.deinit(self.alloc);
        self.agent().question_prompt.deinit(self.alloc);
        self.clearPendingImages(&self.main_agent);
        self.agent().pending_images.deinit(self.alloc);
        self.input_runtime.deinit(self.alloc);
        self.terminal_input_runtime.deinit(self.alloc);
        self.shell.deinit(self.alloc);
        self.transcript.deinit(self.alloc);
        self.notice_topic.deinit(self.alloc);
        self.notice_body.deinit(self.alloc);
    }

    fn clearPendingImages(self: *FakeApprovalCancelApp, _: anytype) void {
        self.input_runtime.entities.image_tokens.clearRetainingCapacity();
        for (self.agent().pending_images.items) |image| types.freeImageAttachment(self.alloc, image);
        self.agent().pending_images.clearRetainingCapacity();
    }

    fn ensureTrailingBlankRow(self: *FakeApprovalCancelApp) !void {
        try self.transcript.appendSlice(self.alloc, "\n\n");
    }

    fn writeTranscript(self: *FakeApprovalCancelApp, content: []const u8, redraw: bool) !void {
        _ = redraw;
        try self.transcript.appendSlice(self.alloc, content);
    }

    pub fn writeTranscriptClassified(self: *FakeApprovalCancelApp, content: []const u8, redraw: bool, class: transcript_runtime.RawEntryClass) !void {
        self.last_class = class;
        try self.writeTranscript(content, redraw);
    }

    pub fn writeDomainNotice(self: *FakeApprovalCancelApp, notice: types.SemanticNotice, _: bool) !void {
        self.notice_topic.clearRetainingCapacity();
        self.notice_body.clearRetainingCapacity();
        try self.notice_topic.appendSlice(self.alloc, notice.topic);
        try self.notice_body.appendSlice(self.alloc, notice.body);
        self.notice_tone = notice.tone;
    }

    pub fn stopStream(self: *FakeApprovalCancelApp, _: anytype) void {
        self.agent().stream = .{};
    }

    pub fn appendReplaceableTranscriptLine(self: *FakeApprovalCancelApp, content: []const u8) !u32 {
        try self.shell.transcript.appendSlice(self.alloc, content);
        return 1;
    }

    pub fn appendReplaceableTranscriptLineClassified(self: *FakeApprovalCancelApp, content: []const u8, _: transcript_runtime.RawEntryClass) !u32 {
        return self.appendReplaceableTranscriptLine(content);
    }

    pub fn appendQuestionAnswers(self: *FakeApprovalCancelApp, answers: []const types.QuestionAnswer) !u32 {
        const text = try question_resolution.compose(self.alloc, answers, self.shell.layout.cols);
        defer self.alloc.free(text);
        return self.appendReplaceableTranscriptLine(text);
    }

    pub fn fileCompletions(
        _: *FakeApprovalCancelApp,
        _: []const u8,
        out: []file_index.SearchResult,
        _: []file_index.MatchSpan,
        _: []u8,
    ) file_index.SearchError!usize {
        if (out.len == 0) return 0;
        out[0] = .{ .path = "file.zig", .kind = .file, .matched_spans = &.{} };
        return 1;
    }

    pub fn modelCompletions(_: *FakeApprovalCancelApp, _: []const u8, out: [][]const u8) usize {
        if (out.len == 0) return 0;
        out[0] = "openai/gpt-5";
        return 1;
    }

    pub fn transitionFullTranscriptProjection(
        _: *FakeApprovalCancelApp,
        event: transcript_presentation.Event,
    ) !transcript_presentation.Depth {
        return transcript_presentation.Depth.inline_mode.transition(
            event,
        );
    }

    pub fn agent(self: anytype) @TypeOf(&self.main_agent) {
        return &self.main_agent;
    }
};

const RoutingSubagents = struct {
    active: bool = false,
    main_approval_presented: bool = false,
    handled_keys: usize = 0,
    toggle_view_calls: usize = 0,
    manager_paste: core_input_runtime.Runtime = .{},

    fn deinit(self: *RoutingSubagents, alloc: std.mem.Allocator) void {
        self.manager_paste.deinit(alloc);
    }

    pub fn isViewActive(self: *const RoutingSubagents) bool {
        return self.active;
    }

    pub fn mainApprovalPresented(self: *const RoutingSubagents) bool {
        return self.main_approval_presented;
    }

    pub fn count(_: *const RoutingSubagents) usize {
        return 0;
    }

    pub fn panelText(_: *RoutingSubagents, alloc: std.mem.Allocator, _: u16, _: u16, _: transcript_runtime.Styles) ![]u8 {
        return alloc.dupe(u8, "");
    }

    pub fn managerPasteActive(self: *const RoutingSubagents) bool {
        return self.active and self.manager_paste.paste.active();
    }

    pub fn beginManagerPaste(self: *RoutingSubagents) void {
        self.manager_paste.paste.begin(.decision_prompt, std.math.maxInt(usize));
    }

    pub fn consumeManagerPasteByte(
        self: *RoutingSubagents,
        alloc: std.mem.Allocator,
        byte: u8,
    ) !bool {
        if (!self.managerPasteActive()) return false;
        try self.manager_paste.paste.consumeByte(alloc, byte);
        return true;
    }

    pub fn settleManagerPasteDeliveryEpoch(
        self: *RoutingSubagents,
        _: std.mem.Allocator,
    ) bool {
        switch (self.manager_paste.paste.settleDeliveryEpoch()) {
            .none => return false,
            .finish => self.manager_paste.paste.resetWithTrace(.decision_prompt_active),
        }
        return true;
    }
};

const RoutingUpgradeStatus = struct {
    state: auto_upgrade.State = .ready,
    stop_count: usize = 0,
    last_user_input_ms: ?i64 = null,

    pub fn getState(self: *const RoutingUpgradeStatus) auto_upgrade.State {
        return self.state;
    }

    pub fn stop(self: *RoutingUpgradeStatus) void {
        self.stop_count += 1;
    }

    pub fn statusLabel(_: *const RoutingUpgradeStatus, _: []u8) []const u8 {
        return "";
    }
};

const RoutingWorker = struct {
    compaction: @import("../output/compaction_activity.zig").State = .{},

    submitted_permission: ?ToolPermissionDecision = null,
    submitted_permission_feedback: [64]u8 = undefined,
    submitted_permission_feedback_len: usize = 0,
    active_permission_request_id: ?u64 = null,
    permission_response: ?ToolPermissionDecision = null,
    resize_signal_on_submit: ?*shell_runtime.ResizeApprovalInterlock = null,
    question_cancelled: bool = false,
    cancel_requested_when_question_cancelled: bool = false,
    submitted_question_answer: [64]u8 = undefined,
    submitted_question_answer_len: usize = 0,
    submitted_question_answers: [2][64]u8 = undefined,
    submitted_question_answer_lens: [2]usize = .{ 0, 0 },
    submitted_question_count: usize = 0,
    question_submission_fails: bool = false,
    cancel_requested: bool = false,
    question_source: worker_runtime.QuestionPromptSource = .agent_question,
    admission_snapshot: worker_runtime.InteractiveAdmissionSnapshot = .open,
    queued_count: usize = 0,
    queued_steer_text: ?[]const u8 = null,
    synced_permission_mode: ?types.PermissionMode = null,
    permission_mode_sync_count: usize = 0,
    agent_turn_settings: worker_runtime.AgentTurnSettings = .{},

    pub fn compactionActivitySnapshot(self: *RoutingWorker) @import("../output/compaction_activity.zig").Snapshot {
        return self.compaction.snapshot;
    }

    pub fn dismissCompactionActivity(self: *RoutingWorker, id: @import("../output/compaction_activity.zig").OperationId, revision: u64) bool {
        return self.compaction.dismiss(id, revision);
    }

    pub fn queuedPromptCount(self: *const RoutingWorker) usize {
        return self.queued_count;
    }

    pub fn popQueuedSteerForEdit(self: *RoutingWorker, alloc: std.mem.Allocator) !?[]u8 {
        const text = self.queued_steer_text orelse return null;
        self.queued_steer_text = null;
        return try alloc.dupe(u8, text);
    }

    pub fn activeTurnId(_: *const RoutingWorker) u64 {
        return 1;
    }

    pub fn isCancelRequested(self: *const RoutingWorker) bool {
        return self.cancel_requested;
    }

    pub fn requestCancel(self: *RoutingWorker) void {
        self.cancel_requested = true;
    }

    pub fn requestInteractiveCancel(self: *RoutingWorker) void {
        self.cancel_requested = true;
    }

    pub fn interactiveAdmissionSnapshot(self: *RoutingWorker) worker_runtime.InteractiveAdmissionSnapshot {
        return self.admission_snapshot;
    }

    pub fn cancelApprovalTurn(self: *RoutingWorker) void {
        self.cancel_requested = true;
        if (self.active_permission_request_id != null and
            self.permission_response == null)
        {
            self.permission_response = .deny;
        }
    }

    pub fn submitPermissionResponse(
        self: *RoutingWorker,
        request_id: u64,
        response: permission_request.OwnedPermissionResponse,
    ) worker_runtime.PermissionSubmissionResult {
        var owned = response;
        defer owned.deinit();
        const decision = owned.decision;
        if (owned.feedback) |feedback| {
            self.submitted_permission_feedback_len = @min(
                feedback.len,
                self.submitted_permission_feedback.len,
            );
            @memcpy(
                self.submitted_permission_feedback[0..self.submitted_permission_feedback_len],
                feedback[0..self.submitted_permission_feedback_len],
            );
        }
        if (self.resize_signal_on_submit) |interlock| {
            interlock.noteResizeSignal();
        }
        if (self.active_permission_request_id) |active_id| {
            if (self.permission_response != null) return .no_pending;
            if (request_id != active_id) return .stale;
            self.permission_response = decision;
        }
        self.submitted_permission = decision;
        return .accepted;
    }

    pub fn submitQuestionBatchAnswer(self: *RoutingWorker, _: std.mem.Allocator, answers: ?[]const []const u8, on_resume: ?worker_runtime.QuestionResumeObserver) !void {
        if (self.question_submission_fails) return error.OutOfMemory;
        if (answers == null) {
            self.cancel_requested_when_question_cancelled = self.cancel_requested;
            self.question_cancelled = true;
            return;
        }
        const submitted = answers.?;
        self.submitted_question_count = submitted.len;
        for (submitted[0..@min(submitted.len, self.submitted_question_answers.len)], 0..) |answer, index| {
            const len = @min(answer.len, self.submitted_question_answers[index].len);
            @memcpy(self.submitted_question_answers[index][0..len], answer[0..len]);
            self.submitted_question_answer_lens[index] = len;
            if (index == 0) {
                self.submitted_question_answer_len = len;
                @memcpy(self.submitted_question_answer[0..len], answer[0..len]);
            }
        }
        if (on_resume) |observer| observer.run(observer.ctx);
    }

    pub fn pendingQuestionBatchSource(self: *RoutingWorker) worker_runtime.QuestionPromptSource {
        return self.question_source;
    }

    pub fn syncQueuedPromptModel(_: *RoutingWorker, _: std.mem.Allocator, _: []const u8) !void {}

    pub fn syncQueuedPromptPermissionSnapshot(self: *RoutingWorker, snapshot: worker_runtime.PermissionSnapshot) void {
        self.synced_permission_mode = snapshot.mode;
        self.permission_mode_sync_count += 1;
    }

    pub fn syncQueuedPromptFastMode(_: *RoutingWorker, _: bool) void {}

    pub fn syncQueuedPromptUltrafastMode(self: *RoutingWorker, enabled: bool) void {
        self.agent_turn_settings.ultrafast_mode = enabled;
    }

    pub fn syncQueuedPromptEffort(_: *RoutingWorker, _: types.ReasoningEffort) void {}

    pub fn clearQueuedPrompts(
        self: *RoutingWorker,
        _: std.mem.Allocator,
        _: []const types.ImageAttachment,
    ) void {
        self.queued_count = 0;
    }

    pub fn removeQueuedPrompt(
        self: *RoutingWorker,
        _: std.mem.Allocator,
        _: u64,
        _: []const types.ImageAttachment,
    ) bool {
        if (self.queued_count == 0) return false;
        self.queued_count -= 1;
        return true;
    }
};

const RoutingPacer = struct {
    pub fn clear(_: *RoutingPacer, _: std.mem.Allocator) void {}

    pub fn takeDeferredSaveFailure(_: *RoutingPacer) ?anyerror {
        return null;
    }
};

fn routingFullTranscriptStyles() transcript_runtime.Styles {
    return .{
        .system_notice_label_style = "",
        .system_notice_text_style = "",
        .reset_style = "",
        .dim_style = "",
        .red_style = "",
    };
}

fn armCtrlCExitForTest(input_runtime: *core_input_runtime.Runtime, armed_ms: i64) void {
    input_runtime.gestures = gesture_state.disarmCtrlCExit(
        input_runtime.gestures,
    ).next;
    input_runtime.gestures = gesture_state.pressCtrlCExit(
        input_runtime.gestures,
        armed_ms,
    ).next;
}

fn armEscapeClearForTest(input_runtime: *core_input_runtime.Runtime, armed_ms: i64) void {
    input_runtime.gestures = gesture_state.disarmEscapeClear(
        input_runtime.gestures,
    ).next;
    input_runtime.gestures = gesture_state.pressEscapeClear(
        input_runtime.gestures,
        armed_ms,
    ).next;
}

const RoutingFakeApp = struct {
    pub const input_byte_limit: usize = 4096;

    alloc: std.mem.Allocator,
    /// Stands for terminal bytes that wait unread while fx is slow.
    terminal_input_waiting: bool = false,
    metrics: types.Metrics = .{},
    approval_screen: interaction_state.ApprovalScreenState = .{},
    input_runtime: core_input_runtime.Runtime = .{},
    terminal_input_runtime: test_ui_input.Runtime = .{},
    shell: transcript_runtime.TranscriptRuntime = .{},
    terminal: shell_runtime.TerminalState = .{},
    subagents: RoutingSubagents = .{},
    permission_engine: permissions.PermissionEngine = .{},
    capability_reads: usize = 0,
    upgrader: RoutingUpgradeStatus = .{},
    instances: struct {
        agents_menu: struct {
            open: bool = false,
            draft: ?composer_stash.State = null,
        } = .{},
    } = .{},
    main_agent: struct {
        pending_images: std.ArrayList(types.ImageAttachment) = .empty,
        effort: types.ReasoningEffort = .auto,
        total_input_tokens: u64 = 0,
        approval_prompt: approval_prompt.ApprovalPrompt = .{},
        question_prompt: question_prompt.QuestionPrompt = .{},
        wait_card_prompt: wait_card.WaitCardPrompt = .{},
        session_persistence: app_session_runtime.Persistence = .{},
        worker: RoutingWorker = .{},
        stream: types.StreamState = .{},
    } = .{},
    next_image_id_counter: usize = 1,
    selected_model: std.ArrayList(u8) = .empty,
    workspace_root: []const u8 = "",
    skills: skill_runtime.Runtime = .{},
    pacer: RoutingPacer = .{},
    transcript: std.ArrayList(u8) = .empty,
    notice_topic: std.ArrayList(u8) = .empty,
    notice_body: std.ArrayList(u8) = .empty,
    notice_tone: types.NoticeTone = .information,
    notice_visibility: types.NoticeVisibility = .compact_and_full,
    notice_write_count: usize = 0,
    last_replaceable_class: transcript_runtime.RawEntryClass = .unknown_raw,
    auth: auth_runtime.Runtime = .{},
    fast_mode: bool = false,
    should_exit: bool = false,
    statusline_context: bool = false,
    permission_state: app_permission_runtime.State = .{},
    last_command: ?[]u8 = null,
    input_len_at_command: usize = 0,
    pasted_block_count_at_command: usize = 0,
    preference_commit_count: usize = 0,
    last_preference_model: std.ArrayList(u8) = .empty,
    last_preference_effort: ?types.ReasoningEffort = null,
    last_preference_fast_mode: ?bool = null,
    permission_mode_preference_commit_count: usize = 0,
    last_preference_permission_mode: ?types.PermissionMode = null,
    model_completion_values: []const []const u8 = &.{},
    gateway_metadata_model: ?[]const u8 = null,
    gateway_metadata: model_capabilities.GatewayMetadata = .{},
    model_cache_loading: bool = false,
    model_cache: model_cache_runtime.Runtime,
    // Unsupported by default, so no routing test reaches a clipboard.
    clipboard_read: clipboard_read.Runtime = .{ .loader = .{ .load = noClipboardImage, .supported = false } },
    file_completion_values: []const file_index.Candidate = &.{},
    file_completion_current: bool = true,
    expected_file_completion_kind: ?file_index.CandidateKind = null,
    validated_file_completion_kind: ?file_index.CandidateKind = null,
    file_completion_error: ?file_index.SearchError = null,
    usage_reload_count: usize = 0,
    file_completions_depend_on_index: bool = true,
    file_index_refresh_count: usize = 0,
    file_index_loading: bool = false,
    file_index_failed: bool = false,
    submitted_prompt_count: usize = 0,
    submitted_prompt: [128]u8 = undefined,
    submitted_prompt_len: usize = 0,
    approval_resize_interlock: shell_runtime.ResizeApprovalInterlock = .{},
    inject_resize_before_affirmative_claim: bool = false,
    affirmative_claim_count: usize = 0,
    affirmative_release_count: usize = 0,
    resume_selected_count: usize = 0,
    resume_selected_error: anyerror = error.SessionStoreUnavailable,
    resume_selected_closes_picker: bool = false,
    load_more_session_count: usize = 0,
    selected_credential_source: ?types.CredentialSource = null,
    selected_auth_action: ?auth_runtime.AcquisitionAction = null,
    selected_auth_team: ?usize = null,
    prompt_retry_after_auth: bool = false,
    upgrade_apply_count: usize = 0,
    upgrade_denied_count: usize = 0,
    suspend_count: usize = 0,
    mcp: struct {
        host_menu_active: bool = false,

        pub fn hostMenuActive(self: @This()) bool {
            return self.host_menu_active;
        }
    } = .{},
    workspace_access: app_workspace_runtime.Access = .{},
    clipboard_image_reads: usize = 0,
    wait_card_answers: usize = 0,
    last_wait_card_choice: ?wait_card.Choice = null,
    /// Where an attached image's snapshot goes; null rejects every image.
    image_snapshot_dir: ?[]const u8 = null,
    clipboard_text: ?[]const u8 = null,
    clipboard_text_reads: usize = 0,
    clipboard_text_error: ?anyerror = null,

    pub fn slashRegistry(_: *const RoutingFakeApp) command_specs.SlashRegistry {
        return routing_test_slash_registry;
    }

    pub fn urlOpener(_: *const RoutingFakeApp) host.UrlOpener {
        return .{ .open_fn = routingOpenUrl };
    }

    pub fn readClipboardText(self: *RoutingFakeApp, alloc: std.mem.Allocator) !?[]u8 {
        self.clipboard_text_reads += 1;
        if (self.clipboard_text_error) |err| return err;
        const text = self.clipboard_text orelse return null;
        return try alloc.dupe(u8, text);
    }

    /// Counts the card's answers and takes the card away, as the app does.
    pub fn answerWaitCard(self: *RoutingFakeApp, choice: wait_card.Choice) !bool {
        self.last_wait_card_choice = choice;
        self.wait_card_answers += 1;
        self.main_agent.wait_card_prompt.clear();
        return true;
    }

    pub fn terminalInputWaiting(self: *RoutingFakeApp) bool {
        return self.terminal_input_waiting;
    }

    fn init(alloc: std.mem.Allocator) !RoutingFakeApp {
        var app = RoutingFakeApp{
            .alloc = alloc,
            .model_cache = model_cache_runtime.Runtime.init(alloc, "/v1/models"),
        };
        try app.selected_model.appendSlice(alloc, "test/model");
        app.shell.layout = .{
            .rows = 24,
            .cols = 80,
            .content_bottom = 20,
            .divider_top_row = 21,
            .input_row = 22,
            .divider_bottom_row = 23,
            .hint_row = 24,
        };
        app.shell.owned_top_row = 1;
        app.shell.viewport_top_row = 1;
        app.shell.cursor_row = 10;
        app.shell.cursor_col = 1;
        return app;
    }

    fn deinit(self: *RoutingFakeApp) void {
        self.clipboard_read.deinit(self.alloc);
        self.auth.deinit(self.alloc);
        self.agent().approval_prompt.deinit(self.alloc);
        self.agent().question_prompt.deinit(self.alloc);
        self.input_runtime.deinit(self.alloc);
        self.terminal_input_runtime.deinit(self.alloc);
        self.subagents.deinit(self.alloc);
        self.shell.deinit(self.alloc);
        self.agent().pending_images.deinit(self.alloc);
        self.selected_model.deinit(self.alloc);
        self.agent().session_persistence.deinit(self.alloc);
        self.transcript.deinit(self.alloc);
        self.notice_topic.deinit(self.alloc);
        self.notice_body.deinit(self.alloc);
        self.last_preference_model.deinit(self.alloc);
        self.permission_engine.deinit(self.alloc);
        self.model_cache.deinit();
        self.workspace_access.deinit(self.alloc);
        if (self.last_command) |command| self.alloc.free(command);
    }

    pub fn workspaceAccess(self: *RoutingFakeApp) *app_workspace_runtime.Access {
        return &self.workspace_access;
    }

    pub fn flushBeforeBlockingExternalWork(_: *RoutingFakeApp) !void {}

    pub fn cancelPromptRetryAfterAuth(self: *RoutingFakeApp, _: anytype) void {
        self.prompt_retry_after_auth = false;
    }

    pub fn suspendToJobControl(self: *RoutingFakeApp) !void {
        self.suspend_count += 1;
    }

    pub fn modelCompletions(self: *RoutingFakeApp, query: []const u8, out: *[32][]const u8) usize {
        if (self.model_cache_loading) return 0;
        var count: usize = 0;
        for (self.model_completion_values) |value| {
            if (count == out.len) break;
            if (query.len > 0 and std.ascii.findIgnoreCase(value, query) == null) continue;
            out[count] = value;
            count += 1;
        }
        return count;
    }

    pub fn catalogModelCompletion(self: *RoutingFakeApp, model: []const u8) ?[]const u8 {
        if (self.model_cache_loading) return null;
        for (self.model_completion_values) |value| {
            if (std.mem.eql(u8, value, model)) return value;
        }
        return null;
    }

    pub fn fileCompletions(
        self: *RoutingFakeApp,
        _: []const u8,
        out: []file_index.SearchResult,
        _: []file_index.MatchSpan,
        _: []u8,
    ) file_index.SearchError!usize {
        if (self.file_completion_error) |err| return err;
        const count = @min(self.file_completion_values.len, out.len);
        for (self.file_completion_values[0..count], 0..) |value, index| {
            out[index] = .{ .path = value.path, .kind = value.kind, .matched_spans = &.{} };
        }
        return count;
    }

    pub fn prepareDirectoryCompletion(self: *RoutingFakeApp) void {
        const completion = @import("../input/file_completion_state.zig");
        const state = &self.input_runtime.picker.file_completion;
        if (self.file_completion_error != null) {
            state.stage(self.alloc, .{ .state = .ready }, .unavailable, null);
            return;
        }
        var results: [completion.capacity]file_index.SearchResult = undefined;
        for (self.file_completion_values, 0..) |value, i| results[i] = .{ .path = value.path, .kind = value.kind, .matched_spans = &.{} };
        const rows = completion.Rows.copy(self.alloc, results[0..self.file_completion_values.len]) catch {
            state.stage(self.alloc, .{ .state = .ready }, .unavailable, null);
            return;
        };
        state.stage(self.alloc, .{ .state = .ready }, if (rows.results.len == 0) .empty else .ready, rows);
    }

    pub fn refreshFileIndex(self: *RoutingFakeApp) void {
        self.file_index_refresh_count += 1;
    }

    pub fn fileCompletionsDependOnIndex(self: *const RoutingFakeApp, _: []const u8) bool {
        return self.file_completions_depend_on_index;
    }

    pub fn refreshUsageMenu(
        self: *RoutingFakeApp,
        period: usage.Period,
    ) !void {
        self.input_runtime.usage_menu.period = period;
    }

    pub fn reloadUsageMenu(
        self: *RoutingFakeApp,
        _: usage.Period,
    ) !void {
        self.usage_reload_count += 1;
    }

    pub fn isCurrentFileCompletion(self: *RoutingFakeApp, _: []const u8, _: []const u8, kind: file_index.CandidateKind) bool {
        self.validated_file_completion_kind = kind;
        return self.file_completion_current and
            (self.expected_file_completion_kind == null or self.expected_file_completion_kind.? == kind);
    }

    pub fn isModelCacheLoading(self: *const RoutingFakeApp) bool {
        return self.model_cache_loading;
    }

    pub fn isModelCacheFailed(_: *const RoutingFakeApp) bool {
        return false;
    }

    pub fn resolvedModelCapabilities(self: *RoutingFakeApp, model: []const u8) model_capabilities.Capabilities {
        self.capability_reads += 1;
        var capabilities = model_capabilities.capabilitiesForModel(model);
        if (self.gateway_metadata_model) |metadata_model| {
            if (std.mem.eql(u8, metadata_model, model)) {
                capabilities = model_capabilities.resolveCapabilities(model, self.gateway_metadata);
            }
        }
        // As the real App does, the capabilities carry the catalog state they were read in.
        capabilities.catalog_loading = self.model_cache_loading;
        return capabilities;
    }

    fn setGatewayControls(
        self: *RoutingFakeApp,
        model: []const u8,
        efforts: []const types.ReasoningEffort,
        supports_fast_mode: bool,
    ) void {
        self.gateway_metadata_model = model;
        self.gateway_metadata = .{
            .reasoning_efforts = .fromSlice(efforts),
            .supports_fast_mode = supports_fast_mode,
        };
    }

    pub fn isFileIndexLoading(self: *const RoutingFakeApp) bool {
        return self.file_index_loading;
    }

    pub fn isFileIndexFailed(self: *const RoutingFakeApp) bool {
        return self.file_index_failed;
    }

    pub fn appendReplaceableTranscriptLine(self: *RoutingFakeApp, content: []const u8) !u32 {
        try self.transcript.appendSlice(self.alloc, content);
        return 1;
    }

    pub fn appendReplaceableTranscriptLineClassified(self: *RoutingFakeApp, content: []const u8, class: transcript_runtime.RawEntryClass) !u32 {
        self.last_replaceable_class = class;
        return self.appendReplaceableTranscriptLine(content);
    }

    pub fn appendQuestionAnswers(self: *RoutingFakeApp, answers: []const types.QuestionAnswer) !u32 {
        const text = try question_resolution.compose(self.alloc, answers, self.shell.layout.cols);
        defer self.alloc.free(text);
        return self.appendReplaceableTranscriptLine(text);
    }

    pub fn writeTranscriptClassified(self: *RoutingFakeApp, content: []const u8, _: bool, _: transcript_runtime.RawEntryClass) !void {
        try self.transcript.appendSlice(self.alloc, content);
    }

    pub fn writeDomainNotice(self: *RoutingFakeApp, notice: types.SemanticNotice, _: bool) !void {
        self.notice_write_count += 1;
        self.notice_topic.clearRetainingCapacity();
        self.notice_body.clearRetainingCapacity();
        try self.notice_topic.appendSlice(self.alloc, notice.topic);
        try self.notice_body.appendSlice(self.alloc, notice.body);
        self.notice_tone = notice.tone;
        self.notice_visibility = notice.visibility;
        const rendered = if (notice.topic.len > 0)
            try self.alloc.print("{s} {s}: {s}", .{
                types.noticeGlyph(notice.tone),
                notice.topic,
                notice.body,
            })
        else
            try self.alloc.print("{s} {s}", .{ types.noticeGlyph(notice.tone), notice.body });
        defer self.alloc.free(rendered);
        try self.transcript.appendSlice(self.alloc, rendered);
    }

    pub fn appendDomainNotice(self: *RoutingFakeApp, notice: types.SemanticNotice) !u32 {
        return self.shell.appendSemanticNotice(self.alloc, notice);
    }

    pub fn appendReplaceableDomainNotice(self: *RoutingFakeApp, notice: types.SemanticNotice) !u32 {
        return self.shell.appendReplaceableSemanticNotice(self.alloc, notice);
    }

    pub fn replaceDomainNotice(self: *RoutingFakeApp, entry_id: u32, notice: types.SemanticNotice) !bool {
        return self.shell.replaceSemanticNotice(self.alloc, entry_id, notice);
    }

    pub fn writeUserPromptCard(self: *RoutingFakeApp, user: types.UserTurn) !void {
        try self.transcript.appendSlice(self.alloc, user.text);
    }

    pub fn stopStream(self: *RoutingFakeApp, _: anytype) void {
        self.agent().stream = .{};
    }

    pub fn prepareLiveSessionResume(_: *RoutingFakeApp) !void {}

    pub fn finishLiveSessionResume(_: *RoutingFakeApp) !void {}

    pub fn resumeSelectedSession(self: *RoutingFakeApp, _: anytype) !bool {
        self.resume_selected_count += 1;
        if (self.resume_selected_closes_picker) {
            self.agent().session_persistence.session_picker.active = false;
        }
        return self.resume_selected_error;
    }

    pub fn loadMoreSessionPicker(self: *RoutingFakeApp, _: anytype) !bool {
        const picker = &self.agent().session_persistence.session_picker;
        if (!picker.active or picker.load_state != .ready or !picker.has_more or
            picker.selected != picker.filteredItemCount()) return false;
        self.load_more_session_count += 1;
        return true;
    }

    pub fn applyAuthPickerChoice(self: *RoutingFakeApp, _: anytype, choice: auth_runtime.Choice) !void {
        switch (choice) {
            .provider => {},
            .source => |source| _ = try self.selectCredentialSource(source),
            .action => |action| self.selected_auth_action = action,
            .team => |index| self.selected_auth_team = index,
        }
    }

    pub fn selectCredentialSource(self: *RoutingFakeApp, source: types.CredentialSource) !bool {
        self.selected_credential_source = source;
        return true;
    }

    pub fn prepareResumeHandoffForUpgrade(_: *RoutingFakeApp, _: anytype) !void {}

    pub fn requestUpgradeRelaunch(
        self: *RoutingFakeApp,
        _: []const u8,
    ) !void {
        self.upgrade_apply_count += 1;
    }

    pub fn requestResumeHandoffForUpgrade(_: *RoutingFakeApp, _: anytype) void {}

    pub fn applyReadyUpgradeShortcut(self: *RoutingFakeApp, _: anytype) !void {
        const outcome = try app_upgrade_runtime.Runtime(RoutingFakeApp).applyReadyUpgradeWithDeps(
            self,
            self.agent(),
            .{
                .ctx = self,
                .current_executable_path = currentExecutablePathForRouting,
            },
        );
        if (outcome != .relaunch_requested) {
            self.upgrade_denied_count += 1;
        }
    }

    pub fn nextImageId(self: *RoutingFakeApp, _: anytype) usize {
        return image_attachments.allocateImageId(&self.next_image_id_counter);
    }

    pub fn captureImageAttachment(self: *RoutingFakeApp, _: anytype, attachment: *types.ImageAttachment) !void {
        const snapshot_dir = self.image_snapshot_dir orelse return error.MissingImageSnapshot;
        try image_attachments.captureImageSnapshot(self.alloc, attachment, snapshot_dir);
    }

    pub fn peekNextImageId(self: *const RoutingFakeApp, _: anytype) usize {
        return self.next_image_id_counter;
    }

    pub fn transitionFullTranscriptProjection(
        self: *RoutingFakeApp,
        event: transcript_presentation.Event,
    ) !transcript_presentation.Depth {
        self.shell.setCommandOutputRenderPolicy(
            routingFullTranscriptStyles(),
        );
        const depth = self.shell.transcriptPresentationDepth().transition(event);
        _ = try self.shell.setTranscriptPresentationDepth(self.alloc, depth);
        return depth;
    }

    pub fn writeSubagentSnapshot(self: *RoutingFakeApp) !void {
        self.subagents.toggle_view_calls += 1;
    }

    pub fn admitPendingApprovalResize(self: *RoutingFakeApp) bool {
        if (!self.approval_resize_interlock.takeResizePending()) return false;
        self.shell.render_requests.observeResizeSignal(100, 80);
        return true;
    }

    pub fn beforeApprovalAffirmativeClaim(self: *RoutingFakeApp) void {
        if (!self.inject_resize_before_affirmative_claim) return;
        self.inject_resize_before_affirmative_claim = false;
        self.approval_resize_interlock.noteResizeSignal();
    }

    pub fn claimApprovalAffirmative(self: *RoutingFakeApp) bool {
        self.affirmative_claim_count += 1;
        return self.approval_resize_interlock.claimAffirmative();
    }

    pub fn releaseApprovalAffirmative(self: *RoutingFakeApp) void {
        self.affirmative_release_count += 1;
        self.approval_resize_interlock.releaseAffirmative();
    }

    pub fn enqueuePrompt(self: *RoutingFakeApp, text: []const u8) !bool {
        self.submitted_prompt_len = @min(text.len, self.submitted_prompt.len);
        @memcpy(self.submitted_prompt[0..self.submitted_prompt_len], text[0..self.submitted_prompt_len]);
        self.submitted_prompt_count += 1;
        return true;
    }

    pub fn handleCommand(self: *RoutingFakeApp, command: []const u8) !void {
        if (self.last_command) |previous| self.alloc.free(previous);
        self.last_command = try self.alloc.dupe(u8, command);
        self.input_len_at_command = self.input_runtime.edit_state.input.items.len;
        self.pasted_block_count_at_command = self.input_runtime.entities.pasted_blocks.items.len;
    }

    pub fn persistRuntimePreferences(
        self: *RoutingFakeApp,
        _: anytype,
        patch: app_session_runtime.SessionPreferencePatch,
    ) app_session_runtime.PreferenceCommitResult {
        self.preference_commit_count += 1;
        self.last_preference_model.clearRetainingCapacity();
        if (patch.model) |model| {
            self.last_preference_model.appendSlice(self.alloc, model) catch
                return .{ .settings_error = error.OutOfMemory };
        }
        self.last_preference_effort = patch.effort;
        self.last_preference_fast_mode = patch.fast_mode;
        return .{};
    }

    pub fn persistPermissionModePreference(
        self: *RoutingFakeApp,
        mode: types.PermissionMode,
    ) !void {
        self.permission_mode_preference_commit_count += 1;
        self.last_preference_permission_mode = mode;
    }

    pub fn clearPendingImages(self: *RoutingFakeApp, _: anytype) void {
        self.input_runtime.entities.image_tokens.clearRetainingCapacity();
        image_attachments.discardImageSnapshots(self.alloc, self.agent().pending_images.items);
        for (self.agent().pending_images.items) |image| types.freeImageAttachment(self.alloc, image);
        self.agent().pending_images.clearRetainingCapacity();
    }

    pub fn agent(self: anytype) @TypeOf(&self.main_agent) {
        return &self.main_agent;
    }
};

fn routingOpenUrl(
    _: ?*anyopaque,
    _: std.mem.Allocator,
    _: []const u8,
) host.UrlOpenError!bool {
    return false;
}

fn currentExecutablePathForRouting(
    _: ?*anyopaque,
    executable_buf: []u8,
) upgrade_helpers.ExecutablePathError![]const u8 {
    const executable_path = "/tmp/fx-routing-upgraded";
    if (executable_path.len > executable_buf.len) return error.PathTooLong;
    @memcpy(executable_buf[0..executable_path.len], executable_path);
    return executable_buf[0..executable_path.len];
}

fn readTraceFileForTest(alloc: std.mem.Allocator, path: []const u8) ![]u8 {
    var file = try std.Io.Dir.openFileAbsolute(io_mod.getIo(), path, .{});
    defer file.close(io_mod.getIo());
    return io_mod.readFileToEnd(alloc, &file, 8192);
}

fn activateFullTranscriptForRoutingTest(app: *RoutingFakeApp) void {
    app.terminal.alternate_screen_owner = .full_transcript;
    app.terminal.alternate_mouse_tracking_active = false;
    app.shell.full_transcript = .{ .depth = .full, .follow_tail = true };
}

fn appendRoutingSessionPickerSummary(
    alloc: std.mem.Allocator,
    picker: *app_session_runtime.SessionPicker,
    index: usize,
) !void {
    const id = try alloc.print("session-{d}", .{index});
    errdefer alloc.free(id);
    const workspace_root = try alloc.print("/tmp/workspace-{d}", .{index});
    errdefer alloc.free(workspace_root);
    const title = try alloc.print("session {d}", .{index});
    errdefer alloc.free(title);
    const preview = try alloc.print("session {d} preview", .{index});
    errdefer alloc.free(preview);
    try picker.summaries.append(alloc, .{
        .id = id,
        .workspace_root = workspace_root,
        .title = title,
        .preview = preview,
        .display_metadata_present = true,
        .created_at_ms = 0,
        .updated_at_ms = 0,
        .conversation_language = session_runtime.ConversationLanguage.literal("en"),
        .history_len = 1,
    });
}

test "app_input_runtime slash completion movement works while stream is active" {
    const alloc = std.testing.allocator;
    var app = FakeApprovalCancelApp{ .alloc = alloc };
    defer app.deinit();

    try app.input_runtime.edit_state.input.appendSlice(alloc, "/");
    app.input_runtime.edit_state.cursor = app.input_runtime.edit_state.input.items.len;

    const count = command_specs.slashCompletionCount(app.slashRegistry(), app.input_runtime.edit_state.input.items);
    try std.testing.expect(count > 1);
    try std.testing.expect(app.agent().stream.active);

    try std.testing.expect(Runtime(FakeApprovalCancelApp).routeSlashCompletionMove(&app, (&app).agent(), 1));

    try std.testing.expectEqual(@as(usize, 1), app.input_runtime.picker.slash_completion_index);
    try std.testing.expectEqual(app.input_runtime.edit_state.input.items.len, app.input_runtime.edit_state.cursor);

    try std.testing.expect(Runtime(FakeApprovalCancelApp).routeSlashCompletionMove(&app, (&app).agent(), -1));

    try std.testing.expectEqual(@as(usize, 0), app.input_runtime.picker.slash_completion_index);
    try std.testing.expectEqual(app.input_runtime.edit_state.input.items.len, app.input_runtime.edit_state.cursor);

    app.input_runtime.picker.dismissInlinePicker(.slash);
    try std.testing.expect(!Runtime(FakeApprovalCancelApp).routeSlashCompletionMove(&app, (&app).agent(), 1));
    try std.testing.expectEqual(@as(usize, 0), app.input_runtime.picker.slash_completion_index);
}

test "app_input_runtime slash completion window moves up before reverse scrolling" {
    const alloc = std.testing.allocator;
    var app = FakeApprovalCancelApp{ .alloc = alloc };
    defer app.deinit();

    try app.input_runtime.edit_state.input.appendSlice(alloc, "/");
    app.input_runtime.edit_state.cursor = app.input_runtime.edit_state.input.items.len;

    var down: usize = 0;
    while (down < 6) : (down += 1) {
        try std.testing.expect(Runtime(FakeApprovalCancelApp).routeSlashCompletionMove(&app, (&app).agent(), 1));
    }
    try std.testing.expectEqual(@as(usize, 6), app.input_runtime.picker.slash_completion_index);
    try std.testing.expectEqual(@as(usize, 1), app.input_runtime.picker.slash_completion_window_start);

    try std.testing.expect(Runtime(FakeApprovalCancelApp).routeSlashCompletionMove(&app, (&app).agent(), -1));
    try std.testing.expectEqual(@as(usize, 5), app.input_runtime.picker.slash_completion_index);
    try std.testing.expectEqual(@as(usize, 1), app.input_runtime.picker.slash_completion_window_start);
}

test "app_input_runtime one-row session picker keeps reverse scrolling sticky" {
    const alloc = std.testing.allocator;
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    app.shell.layout.rows = 10;
    const picker = &app.agent().session_persistence.session_picker;
    picker.active = true;
    picker.load_state = .ready;
    for (0..8) |index| try appendRoutingSessionPickerSummary(alloc, picker, index);

    var down: usize = 0;
    while (down < 5) : (down += 1) {
        try Runtime(RoutingFakeApp).routeComposerVertical(&app, (&app).agent(), .down, 1, false, false);
    }
    try std.testing.expectEqual(@as(usize, 5), picker.selected);
    try std.testing.expectEqual(@as(usize, 5), picker.window_start);

    try Runtime(RoutingFakeApp).routeComposerVertical(&app, (&app).agent(), .up, -1, false, false);
    try std.testing.expectEqual(@as(usize, 4), picker.selected);
    try std.testing.expectEqual(@as(usize, 4), picker.window_start);
}

test "app_input_runtime roomy session picker scrolls after twenty inline rows" {
    const alloc = std.testing.allocator;
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    app.shell.layout.rows = 32;
    app.shell.layout.content_bottom = 28;
    app.shell.layout.divider_top_row = 29;
    app.shell.layout.input_row = 30;
    app.shell.layout.divider_bottom_row = 31;
    app.shell.layout.hint_row = 32;

    const picker = &app.agent().session_persistence.session_picker;
    picker.active = true;
    picker.load_state = .ready;
    for (0..25) |index| try appendRoutingSessionPickerSummary(alloc, picker, index);

    var down: usize = 0;
    while (down < 20) : (down += 1) {
        try Runtime(RoutingFakeApp).routeComposerVertical(&app, (&app).agent(), .down, 1, false, false);
    }

    try std.testing.expectEqual(@as(usize, 20), picker.selected);
    try std.testing.expectEqual(@as(usize, 1), picker.window_start);

    try Runtime(RoutingFakeApp).routeComposerVertical(&app, (&app).agent(), .up, -1, false, false);
    try std.testing.expectEqual(@as(usize, 19), picker.selected);
    try std.testing.expectEqual(@as(usize, 1), picker.window_start);
}

test "app_input_runtime help menu navigation skips headings and Enter executes selection" {
    const alloc = std.testing.allocator;
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    app.input_runtime.help_menu.open();

    try Runtime(RoutingFakeApp).routeComposerVertical(&app, (&app).agent(), .down, 1, false, false);
    try std.testing.expectEqual(@as(usize, 1), app.input_runtime.help_menu.selected_index);

    try Runtime(RoutingFakeApp).handleByte(&app, '\r', RoutingFakeApp.input_byte_limit, 100);

    try std.testing.expect(!app.input_runtime.help_menu.active);
    try std.testing.expectEqualStrings("/clear", app.last_command.?);
    try std.testing.expectEqual(@as(usize, 0), app.input_runtime.edit_state.input.items.len);
}

test "app_input_runtime help menu inserts argument commands with a trailing space" {
    const alloc = std.testing.allocator;
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    try app.input_runtime.textReplacementState().replace(alloc, "additional directories");
    app.input_runtime.help_menu.open();

    try Runtime(RoutingFakeApp).handleByte(&app, '\r', RoutingFakeApp.input_byte_limit, 100);

    try std.testing.expect(!app.input_runtime.help_menu.active);
    try std.testing.expectEqualStrings("/workspace ", app.input_runtime.edit_state.input.items);
    try std.testing.expect(app.last_command == null);
}

test "app_input_runtime help menu submits an exact slash command on first Enter" {
    const alloc = std.testing.allocator;
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    try app.input_runtime.textReplacementState().replace(alloc, "/clear");
    app.input_runtime.help_menu.open();

    try Runtime(RoutingFakeApp).handleByte(
        &app,
        '\r',
        RoutingFakeApp.input_byte_limit,
        100,
    );

    try std.testing.expect(!app.input_runtime.help_menu.active);
    try std.testing.expectEqualStrings("/clear", app.last_command.?);
    try std.testing.expectEqual(@as(usize, 0), app.input_runtime.edit_state.input.items.len);
}

test "app_input_runtime Escape closes help and clears its composer search" {
    const alloc = std.testing.allocator;
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    try app.input_runtime.textReplacementState().replace(alloc, "model");
    app.input_runtime.help_menu.open();

    try Runtime(RoutingFakeApp).resolveEscape(&app, (&app).agent(), false, 1);

    try std.testing.expect(!app.input_runtime.help_menu.active);
    try std.testing.expectEqual(@as(usize, 0), app.input_runtime.edit_state.input.items.len);
}

/// The menus whose query box is the composer and which Ctrl+C and Ctrl+D
/// close like Esc. `/usage`, `/effort`, and `/mcp` have their own tests.
const RoutingComposerMenu = enum { help, settings, model, skills, sessions };

fn openRoutingComposerMenu(app: *RoutingFakeApp, menu: RoutingComposerMenu) !void {
    switch (menu) {
        .help => app.input_runtime.help_menu.open(),
        .settings => app.input_runtime.settings_menu.open(),
        .model => try openRoutingModelMenu(app, &.{"alpha/one"}),
        .skills => app.skills.openMenu(),
        .sessions => app.agent().session_persistence.session_picker.active = true,
    }
}

fn routingComposerMenuActive(app: *RoutingFakeApp, menu: RoutingComposerMenu) bool {
    return switch (menu) {
        .help => app.input_runtime.help_menu.active,
        .settings => app.input_runtime.settings_menu.active,
        .model => app.model_cache.menu.active,
        .skills => app.skills.menu.active,
        .sessions => app.agent().session_persistence.session_picker.active,
    };
}

test "Ctrl+C closes each composer menu and clears its query, then arms and exits as before" {
    const alloc = std.testing.allocator;
    for (std.enums.values(RoutingComposerMenu)) |menu| {
        var app = try RoutingFakeApp.init(alloc);
        defer app.deinit();
        try openRoutingComposerMenu(&app, menu);
        try feedRoutingBytes(&app, "zq");
        try std.testing.expect(routingComposerMenuActive(&app, menu));

        // The first Ctrl+C closes the menu and its query, as Esc does.
        try Runtime(RoutingFakeApp).handleByte(&app, 3, RoutingFakeApp.input_byte_limit, 100);
        try std.testing.expect(!routingComposerMenuActive(&app, menu));
        try std.testing.expectEqualStrings("", app.input_runtime.edit_state.input.items);
        try std.testing.expect(!app.input_runtime.gestures.ctrlCExitArmed());
        try std.testing.expect(!app.should_exit);

        // With no menu open, Ctrl+C arms the exit and a second one exits.
        try Runtime(RoutingFakeApp).handleByte(&app, 3, RoutingFakeApp.input_byte_limit, 150);
        try std.testing.expect(app.input_runtime.gestures.ctrlCExitArmed());
        try std.testing.expect(!app.should_exit);
        try Runtime(RoutingFakeApp).handleByte(&app, 3, RoutingFakeApp.input_byte_limit, 200);
        try std.testing.expect(app.should_exit);
    }
}

test "Ctrl+C over a composer menu during a response closes the menu and leaves the turn running" {
    const alloc = std.testing.allocator;
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    app.input_runtime.help_menu.open();
    try feedRoutingBytes(&app, "zq");
    app.agent().stream.active = true;

    try Runtime(RoutingFakeApp).handleByte(&app, 3, RoutingFakeApp.input_byte_limit, 100);

    try std.testing.expect(!app.input_runtime.help_menu.active);
    try std.testing.expectEqualStrings("", app.input_runtime.edit_state.input.items);
    try std.testing.expect(app.agent().stream.active);
    try std.testing.expect(!app.agent().worker.cancel_requested);
    try std.testing.expect(!app.input_runtime.gestures.ctrlCExitArmed());
}

test "Ctrl+D on an empty query closes each composer menu without exiting, then exits as before" {
    const alloc = std.testing.allocator;
    for (std.enums.values(RoutingComposerMenu)) |menu| {
        var app = try RoutingFakeApp.init(alloc);
        defer app.deinit();
        try openRoutingComposerMenu(&app, menu);

        try Runtime(RoutingFakeApp).handleByte(&app, 4, RoutingFakeApp.input_byte_limit, 100);
        try std.testing.expect(!routingComposerMenuActive(&app, menu));
        try std.testing.expect(!app.should_exit);

        // With no menu open, Ctrl+D on the empty composer still exits.
        try Runtime(RoutingFakeApp).handleByte(&app, 4, RoutingFakeApp.input_byte_limit, 150);
        try std.testing.expect(app.should_exit);
    }
}

test "Ctrl+D over a composer menu with a query deletes forward and keeps the menu" {
    const alloc = std.testing.allocator;
    for (std.enums.values(RoutingComposerMenu)) |menu| {
        var app = try RoutingFakeApp.init(alloc);
        defer app.deinit();
        try openRoutingComposerMenu(&app, menu);
        try feedRoutingBytes(&app, "zq");
        // Ctrl+A puts the cursor before the query, so Ctrl+D has a byte to delete.
        try feedRoutingBytes(&app, "\x01");

        try Runtime(RoutingFakeApp).handleByte(&app, 4, RoutingFakeApp.input_byte_limit, 100);

        try std.testing.expect(routingComposerMenuActive(&app, menu));
        try std.testing.expectEqualStrings("q", app.input_runtime.edit_state.input.items);
        try std.testing.expect(!app.should_exit);
    }
}

test "app_input_runtime session picker uses the expanded responsive window before scrolling" {
    const alloc = std.testing.allocator;
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    app.shell.layout.rows = 28;
    app.shell.layout.content_bottom = 24;
    app.shell.layout.divider_top_row = 25;
    app.shell.layout.input_row = 26;
    app.shell.layout.divider_bottom_row = 27;
    app.shell.layout.hint_row = 28;

    const picker = &app.agent().session_persistence.session_picker;
    picker.active = true;
    picker.load_state = .ready;
    for (0..10) |index| try appendRoutingSessionPickerSummary(alloc, picker, index);

    var down: usize = 0;
    while (down < 6) : (down += 1) {
        try Runtime(RoutingFakeApp).routeComposerVertical(&app, (&app).agent(), .down, 1, false, false);
    }

    try std.testing.expectEqual(@as(usize, 6), picker.selected);
    try std.testing.expectEqual(@as(usize, 0), picker.window_start);
}

test "app_input_runtime session picker navigation keeps the inline window stable" {
    const alloc = std.testing.allocator;
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    app.shell.layout.rows = 28;
    app.shell.layout.content_bottom = 24;
    app.shell.layout.divider_top_row = 25;
    app.shell.layout.input_row = 26;
    app.shell.layout.divider_bottom_row = 27;
    app.shell.layout.hint_row = 28;

    const picker = &app.agent().session_persistence.session_picker;
    picker.active = true;
    picker.load_state = .ready;
    var index: usize = 0;
    while (index < 10) : (index += 1) {
        try appendRoutingSessionPickerSummary(alloc, picker, index);
    }

    var down: usize = 0;
    while (down < 4) : (down += 1) {
        try Runtime(RoutingFakeApp).routeComposerVertical(&app, (&app).agent(), .down, 1, false, false);
    }

    try std.testing.expectEqual(@as(usize, 4), picker.selected);
    try std.testing.expectEqual(@as(usize, 0), picker.window_start);

    try Runtime(RoutingFakeApp).routeComposerVertical(&app, (&app).agent(), .down, 1, false, false);

    try std.testing.expectEqual(@as(usize, 5), picker.selected);
    try std.testing.expectEqual(@as(usize, 0), picker.window_start);
}

test "app_input_runtime routes auth picker navigation before composer history" {
    const alloc = std.testing.allocator;
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    app.auth.source_inventory = auth_runtime.SourceSet.initMany(&.{ .ai_gateway_api_key, .fx_login });
    app.auth.openPicker(alloc);

    try Runtime(RoutingFakeApp).routeComposerVertical(&app, (&app).agent(), .down, 1, false, false);

    try std.testing.expect((auth_runtime.Choice{ .action = .switch_provider }).eql(app.auth.pickerView().selected_choice.?));
    try std.testing.expectEqual(@as(?usize, null), app.input_runtime.composer_history.activeIndex());
}

test "app_input_runtime Tab cycles the active auth picker" {
    const alloc = std.testing.allocator;
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    app.auth.source_inventory = auth_runtime.SourceSet.initMany(&.{ .ai_gateway_api_key, .fx_login });
    app.auth.openPicker(alloc);

    try Runtime(RoutingFakeApp).handleByte(&app, '\t', RoutingFakeApp.input_byte_limit, 100);

    try std.testing.expect((auth_runtime.Choice{ .action = .switch_provider }).eql(app.auth.pickerView().selected_choice.?));
}

test "app_input_runtime Tab leaves a dismissed slash query unchanged" {
    const alloc = std.testing.allocator;
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    try app.input_runtime.textReplacementState().replace(alloc, "/he");
    app.input_runtime.picker.dismissInlinePicker(.slash);

    try Runtime(RoutingFakeApp).handleByte(&app, '\t', RoutingFakeApp.input_byte_limit, 100);

    try std.testing.expectEqualStrings("/he", app.input_runtime.edit_state.input.items);
    try std.testing.expect(app.input_runtime.picker.isInlinePickerDismissed(.slash));
}

test "app_input_runtime workspace add handoff dismisses argument completion" {
    const alloc = std.testing.allocator;
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    app.input_runtime.workspace_menu.open();

    try Runtime(RoutingFakeApp).handleByte(&app, '\r', RoutingFakeApp.input_byte_limit, 100);

    try std.testing.expect(!app.input_runtime.workspace_menu.active);
    try std.testing.expectEqualStrings(
        "/workspace add ",
        app.input_runtime.edit_state.input.items,
    );
    try std.testing.expect(app.input_runtime.picker.isInlinePickerDismissed(.slash));
}

test "help menu whole replacement preserves the prior draft when staging fails" {
    var failing = std.testing.FailingAllocator.init(testing_allocator.no_resize, .{});
    const alloc = failing.allocator();
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    try app.input_runtime.textReplacementState().replace(
        alloc,
        "additional directories",
    );
    app.input_runtime.help_menu.open();
    failing.fail_index = failing.alloc_index;

    try std.testing.expectError(
        error.OutOfMemory,
        Runtime(RoutingFakeApp).handleByte(&app, '\r', RoutingFakeApp.input_byte_limit, 100),
    );

    try std.testing.expect(app.input_runtime.help_menu.active);
    try std.testing.expectEqualStrings(
        "additional directories",
        app.input_runtime.edit_state.input.items,
    );
}

test "workspace menu whole replacement preserves the prior draft when staging fails" {
    var failing = std.testing.FailingAllocator.init(testing_allocator.no_resize, .{});
    const alloc = failing.allocator();
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    try app.input_runtime.textReplacementState().replace(alloc, "existing draft");
    app.input_runtime.workspace_menu.open();
    // The command writer owns the first allocation; fail replacement staging.
    failing.fail_index = failing.alloc_index + 1;

    try std.testing.expectError(
        error.OutOfMemory,
        Runtime(RoutingFakeApp).handleByte(&app, '\r', RoutingFakeApp.input_byte_limit, 100),
    );

    try std.testing.expect(app.input_runtime.workspace_menu.active);
    try std.testing.expectEqualStrings(
        "existing draft",
        app.input_runtime.edit_state.input.items,
    );
}

test "app_input_runtime auth picker enter closes before selecting a switched source" {
    const alloc = std.testing.allocator;
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    app.auth.source_inventory = auth_runtime.SourceSet.initMany(&.{ .ai_gateway_api_key, .fx_login });
    app.auth.openPicker(alloc);
    app.auth.openSwitchCredentialPicker(alloc);
    _ = app.auth.movePicker(1);

    try Runtime(RoutingFakeApp).handleByte(&app, '\r', RoutingFakeApp.input_byte_limit, 100);

    try std.testing.expect(!app.auth.pickerView().active);
    try std.testing.expectEqual(types.CredentialSource.fx_login, app.selected_credential_source.?);
}

test "app_input_runtime connections picker delegates typed acquisition actions" {
    const alloc = std.testing.allocator;
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    app.auth.source_inventory = auth_runtime.SourceSet.initMany(&.{ .ai_gateway_api_key, .fx_login });
    app.auth.openPicker(alloc);

    try Runtime(RoutingFakeApp).handleByte(&app, '\r', RoutingFakeApp.input_byte_limit, 100);
    try std.testing.expectEqual(auth_runtime.PickerStage.connections, app.auth.pickerView().stage);

    try Runtime(RoutingFakeApp).handleByte(&app, '\r', RoutingFakeApp.input_byte_limit, 100);

    try std.testing.expect(!app.auth.pickerView().active);
    try std.testing.expectEqual(auth_runtime.AcquisitionAction.login, app.selected_auth_action.?);
}

test "app_input_runtime Escape closes auth picker without arming composer clear" {
    const alloc = std.testing.allocator;
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    app.auth.source_inventory = auth_runtime.SourceSet.initOne(.ai_gateway_api_key);
    app.auth.openPicker(alloc);
    app.prompt_retry_after_auth = true;

    try Runtime(RoutingFakeApp).resolveEscape(&app, (&app).agent(), false, 1);

    try std.testing.expect(!app.auth.pickerView().active);
    try std.testing.expect(!app.prompt_retry_after_auth);
    try std.testing.expect(!app.input_runtime.gestures.escapeClearArmed());
}

test "app_input_runtime onboarding Escape skips setup for the session" {
    const alloc = std.testing.allocator;
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    app.auth.openOnboardingPicker(alloc);

    try Runtime(RoutingFakeApp).resolveEscape(&app, (&app).agent(), false, 1);

    try std.testing.expect(!app.auth.pickerView().active);
    try std.testing.expect(app.auth.view().onboarding_skipped);
    try std.testing.expect(!app.input_runtime.gestures.escapeClearArmed());
}

test "app_input_runtime auth stage Escape pops before closing the picker" {
    const alloc = std.testing.allocator;
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    app.auth.source_inventory = auth_runtime.SourceSet.initOne(.stored_key);
    app.auth.openPicker(alloc);

    _ = app.auth.movePicker(-1);
    try std.testing.expect((auth_runtime.Choice{ .action = .switch_credential }).eql(
        app.auth.pickerView().selected_choice.?,
    ));

    try Runtime(RoutingFakeApp).handleByte(&app, '\r', RoutingFakeApp.input_byte_limit, 100);
    try std.testing.expectEqual(auth_runtime.PickerStage.switch_credential, app.auth.pickerView().stage);
    try std.testing.expect(app.auth.pickerView().active);

    try Runtime(RoutingFakeApp).resolveEscape(&app, (&app).agent(), false, 1);
    try std.testing.expectEqual(auth_runtime.PickerStage.root, app.auth.pickerView().stage);
    try std.testing.expect(app.auth.pickerView().active);
    try std.testing.expect((auth_runtime.Choice{ .action = .switch_credential }).eql(
        app.auth.pickerView().selected_choice.?,
    ));

    try Runtime(RoutingFakeApp).resolveEscape(&app, (&app).agent(), false, 2);
    try std.testing.expect(!app.auth.pickerView().active);
    try std.testing.expectEqual(@as(usize, 0), app.transcript.items.len);
}

test "app_input_runtime navigation bypasses disabled change team action" {
    const alloc = std.testing.allocator;
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    app.auth.source_inventory = auth_runtime.SourceSet.initOne(.stored_key);
    app.auth.openPicker(alloc);

    for (0..5) |_| _ = app.auth.movePicker(1);
    try std.testing.expect((auth_runtime.Choice{ .action = .switch_credential }).eql(
        app.auth.pickerView().selected_choice.?,
    ));

    try Runtime(RoutingFakeApp).handleByte(&app, '\r', RoutingFakeApp.input_byte_limit, 100);

    try std.testing.expect(app.auth.pickerView().active);
    try std.testing.expectEqual(auth_runtime.PickerStage.switch_credential, app.auth.pickerView().stage);
    try std.testing.expect(app.selected_auth_action == null);
    try std.testing.expectEqual(@as(usize, 0), app.transcript.items.len);
}

test "app_input_runtime Escape dismisses visible slash completions without arming composer clear" {
    const alloc = std.testing.allocator;
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    try app.input_runtime.textReplacementState().replace(alloc, "/");
    const cursor_before = app.input_runtime.edit_state.cursor;

    try Runtime(RoutingFakeApp).resolveEscape(&app, (&app).agent(), false, 1);

    try std.testing.expectEqualStrings("/", app.input_runtime.edit_state.input.items);
    try std.testing.expectEqual(cursor_before, app.input_runtime.edit_state.cursor);
    try std.testing.expect(app.input_runtime.picker.isInlinePickerDismissed(.slash));
    try std.testing.expect(!app.input_runtime.gestures.escapeClearArmed());
    try std.testing.expect(app.shell.render_requests.hasReason(.footer));

    app.shell.render_requests.clearReason(.footer);
    try Runtime(RoutingFakeApp).resolveEscape(&app, (&app).agent(), false, 2);

    try std.testing.expectEqualStrings("/", app.input_runtime.edit_state.input.items);
    try std.testing.expectEqual(cursor_before, app.input_runtime.edit_state.cursor);
    try std.testing.expect(app.input_runtime.picker.isInlinePickerDismissed(.slash));
    try std.testing.expectEqual(
        @as(?i64, 2),
        app.input_runtime.gestures.escapeClearArmedAt(),
    );
    try std.testing.expect(app.shell.render_requests.hasReason(.footer));
}

test "app_input_runtime Escape leaves unmatched slash input with the composer" {
    const alloc = std.testing.allocator;
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    try app.input_runtime.textReplacementState().replace(alloc, "/hezzzzz");

    try Runtime(RoutingFakeApp).resolveEscape(&app, (&app).agent(), false, 1);

    try std.testing.expectEqualStrings("/hezzzzz", app.input_runtime.edit_state.input.items);
    try std.testing.expect(!app.input_runtime.picker.isInlinePickerDismissed(.slash));
    try std.testing.expectEqual(@as(?i64, 1), app.input_runtime.gestures.escapeClearArmedAt());
    try std.testing.expect(app.shell.render_requests.hasReason(.footer));
}

test "app_input_runtime Escape dismisses slash matches with wrapped input" {
    const alloc = std.testing.allocator;

    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    app.shell.layout.cols = 8;
    app.shell.layout.content_bottom = 10;
    try app.input_runtime.textReplacementState().replace(alloc, "       /mo");
    try std.testing.expect(command_specs.slashCompletionCount(app.slashRegistry(), "/mo") > 0);

    try Runtime(RoutingFakeApp).resolveEscape(&app, (&app).agent(), false, 11);

    try std.testing.expect(app.input_runtime.picker.isInlinePickerDismissed(.slash));
    try std.testing.expect(!app.input_runtime.gestures.escapeClearArmed());
}

test "app_input_runtime Escape dismisses model and file pickers through one contract" {
    const alloc = std.testing.allocator;
    const cases = [_]struct {
        input: []const u8,
        kind: picker_state.InlinePickerKind,
    }{
        .{ .input = "/model ", .kind = .model },
        .{ .input = "@not-present", .kind = .file },
    };

    for (cases) |case| {
        var app = try RoutingFakeApp.init(alloc);
        defer app.deinit();
        try app.input_runtime.textReplacementState().replace(alloc, case.input);
        const cursor_before = app.input_runtime.edit_state.cursor;

        try Runtime(RoutingFakeApp).resolveEscape(&app, (&app).agent(), false, 12);

        try std.testing.expectEqualStrings(case.input, app.input_runtime.edit_state.input.items);
        try std.testing.expectEqual(cursor_before, app.input_runtime.edit_state.cursor);
        try std.testing.expect(app.input_runtime.picker.isInlinePickerDismissed(case.kind));
        try std.testing.expect(!app.input_runtime.gestures.escapeClearArmed());

        try Runtime(RoutingFakeApp).handleByte(&app, 'x', RoutingFakeApp.input_byte_limit, 100);
        try std.testing.expect(app.input_runtime.picker.isInlinePickerDismissed(case.kind));
    }
}

test "app_input_runtime Escape dismisses an idle inline skill completion" {
    const alloc = std.testing.allocator;
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    const skills = [_]skill_runtime.Skill{.{
        .name = "managed-menu",
        .description = "",
        .path = "/tmp/managed-menu/SKILL.md",
        .source = .global_fx,
    }};
    app.skills.items = @constCast(&skills);
    try app.input_runtime.textReplacementState().replace(alloc, "explain $man");
    try std.testing.expect(input_completion_runtime.CompletionRuntime(RoutingFakeApp).visibleInlineSkillCompletion(&app, (&app).agent()) != null);

    try Runtime(RoutingFakeApp).resolveEscape(&app, (&app).agent(), false, 1);

    try std.testing.expectEqualStrings("explain $man", app.input_runtime.edit_state.input.items);
    try std.testing.expect(app.input_runtime.picker.isInlinePickerDismissed(.skill));
    try std.testing.expect(input_completion_runtime.CompletionRuntime(RoutingFakeApp).visibleInlineSkillCompletion(&app, (&app).agent()) == null);
    try std.testing.expect(!app.input_runtime.gestures.escapeClearArmed());
}

test "app_input_runtime Escape dismisses an idle inline slash completion" {
    const alloc = std.testing.allocator;
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    try app.input_runtime.textReplacementState().replace(alloc, "explain /he");
    const completion_rt = input_completion_runtime.CompletionRuntime(RoutingFakeApp);
    try std.testing.expect(completion_rt.visibleInlineSlashCompletion(&app, (&app).agent()) != null);

    try Runtime(RoutingFakeApp).resolveEscape(&app, (&app).agent(), false, 1);

    try std.testing.expectEqualStrings("explain /he", app.input_runtime.edit_state.input.items);
    try std.testing.expect(app.input_runtime.picker.isInlinePickerDismissed(.slash));
    try std.testing.expect(completion_rt.visibleInlineSlashCompletion(&app, (&app).agent()) == null);
    try std.testing.expect(!app.input_runtime.gestures.escapeClearArmed());
}

test "app_input_runtime double Escape interrupts an active operation with arm, expiry, and disarm" {
    const alloc = std.testing.allocator;
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    app.agent().stream.active = true;

    // First press arms the gesture without cancelling.
    try Runtime(RoutingFakeApp).resolveEscape(&app, (&app).agent(), true, 100);
    try std.testing.expect(app.input_runtime.gestures.escapeInterruptArmed());
    try std.testing.expect(!app.agent().worker.cancel_requested);
    try std.testing.expect(app.agent().stream.active);

    // A press outside the window re-arms instead of cancelling.
    try Runtime(RoutingFakeApp).expireTerminalInputGestures(
        &app,
        (&app).agent(),
        101 + gesture_state.escape_interrupt_window_ms,
    );
    try std.testing.expect(!app.input_runtime.gestures.escapeInterruptArmed());
    try Runtime(RoutingFakeApp).resolveEscape(&app, (&app).agent(), true, 102 + gesture_state.escape_interrupt_window_ms);
    try std.testing.expect(app.input_runtime.gestures.escapeInterruptArmed());
    try std.testing.expect(!app.agent().worker.cancel_requested);

    // Non-escape input disarms the pending interrupt.
    try Runtime(RoutingFakeApp).handleByte(&app, 'x', RoutingFakeApp.input_byte_limit, 103 + gesture_state.escape_interrupt_window_ms);
    try std.testing.expect(!app.input_runtime.gestures.escapeInterruptArmed());
    try std.testing.expect(!app.agent().worker.cancel_requested);

    // Two presses inside the window cancel the active operation.
    try Runtime(RoutingFakeApp).resolveEscape(&app, (&app).agent(), true, 200);
    try std.testing.expect(app.input_runtime.gestures.escapeInterruptArmed());
    try Runtime(RoutingFakeApp).resolveEscape(&app, (&app).agent(), true, 201);
    try std.testing.expect(!app.input_runtime.gestures.escapeInterruptArmed());
    try std.testing.expect(app.agent().worker.cancel_requested);
    try std.testing.expect(!app.agent().stream.active);
}

test "app_input_runtime semantic action stands down an armed Escape interrupt" {
    const alloc = std.testing.allocator;
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    app.agent().stream.active = true;

    try Runtime(RoutingFakeApp).resolveEscape(&app, (&app).agent(), true, 100);
    try std.testing.expect(app.input_runtime.gestures.escapeInterruptArmed());

    try feedRoutingBytes(&app, "\x1b[A");

    try std.testing.expect(!app.input_runtime.gestures.escapeInterruptArmed());
    try std.testing.expect(!app.agent().worker.cancel_requested);
    try std.testing.expect(app.agent().stream.active);
}

test "app_input_runtime armed interrupt disarms when the active operation settles" {
    const alloc = std.testing.allocator;
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    app.agent().stream.active = true;

    try Runtime(RoutingFakeApp).resolveEscape(&app, (&app).agent(), true, 100);
    try std.testing.expect(app.input_runtime.gestures.escapeInterruptArmed());

    app.agent().stream.active = false;
    try Runtime(RoutingFakeApp).expireTerminalInputGestures(&app, (&app).agent(), 101);
    try std.testing.expect(!app.input_runtime.gestures.escapeInterruptArmed());
    try std.testing.expect(!app.agent().worker.cancel_requested);
}

test "app_input_runtime active operation Escape keeps precedence over inline skill dismissal" {
    const alloc = std.testing.allocator;
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    const skills = [_]skill_runtime.Skill{.{
        .name = "managed-menu",
        .description = "",
        .path = "/tmp/managed-menu/SKILL.md",
        .source = .global_fx,
    }};
    app.skills.items = @constCast(&skills);
    app.agent().stream.active = true;
    try app.input_runtime.textReplacementState().replace(alloc, "explain $man");
    try std.testing.expect(input_completion_runtime.CompletionRuntime(RoutingFakeApp).visibleInlineSkillCompletion(&app, (&app).agent()) != null);

    try Runtime(RoutingFakeApp).resolveEscape(&app, (&app).agent(), true, 1);

    try std.testing.expect(!app.agent().worker.cancel_requested);
    try std.testing.expect(app.agent().stream.active);
    try std.testing.expect(app.input_runtime.gestures.escapeInterruptArmed());
    try std.testing.expect(!app.input_runtime.picker.isInlinePickerDismissed(.skill));

    try Runtime(RoutingFakeApp).resolveEscape(&app, (&app).agent(), true, 2);

    try std.testing.expect(app.agent().worker.cancel_requested);
    try std.testing.expect(!app.agent().stream.active);
    try std.testing.expect(!app.input_runtime.gestures.escapeInterruptArmed());
    try std.testing.expect(!app.input_runtime.picker.isInlinePickerDismissed(.skill));
}

test "app_input_runtime composer editing dismisses auth picker before inserting" {
    const alloc = std.testing.allocator;
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    app.auth.source_inventory = auth_runtime.SourceSet.initOne(.ai_gateway_api_key);
    app.auth.openPicker(alloc);
    app.prompt_retry_after_auth = true;

    try Runtime(RoutingFakeApp).handleByte(&app, 'x', RoutingFakeApp.input_byte_limit, 100);

    try std.testing.expect(!app.auth.pickerView().active);
    try std.testing.expect(!app.prompt_retry_after_auth);
    try std.testing.expectEqualStrings("x", app.input_runtime.edit_state.input.items);
}

test "app_input_runtime skills menu navigation clamps before prompt history" {
    const alloc = std.testing.allocator;
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    const skills = [_]skill_runtime.Skill{
        .{ .name = "managed", .description = "", .path = "/tmp/managed/SKILL.md", .source = .global_fx },
        .{ .name = "workspace", .description = "", .path = "/tmp/workspace/SKILL.md", .source = .workspace_shared },
    };
    app.skills.items = @constCast(&skills);
    app.skills.openMenu();

    try Runtime(RoutingFakeApp).routeComposerVertical(&app, (&app).agent(), .down, 1, false, false);
    try std.testing.expectEqual(@as(usize, 1), app.skills.menu.selected_index);

    // At the last skill, down clamps (stays on the last) and does not fall
    // through to prompt history.
    try Runtime(RoutingFakeApp).routeComposerVertical(&app, (&app).agent(), .down, 1, false, false);
    try std.testing.expectEqual(@as(usize, 1), app.skills.menu.selected_index);
}

test "app_input_runtime at path dollars do not enter typed or pasted skill menus" {
    const alloc = std.testing.allocator;
    const skills = [_]skill_runtime.Skill{.{ .name = "review", .description = "", .path = "/tmp/review/SKILL.md", .source = .workspace_shared }};
    for ([_][]const u8{ "@./", "@\"./space ", "@\"./escaped\\" }) |prefix| {
        var app = try RoutingFakeApp.init(alloc);
        defer app.deinit();
        app.skills.items = @constCast(&skills);
        try app.input_runtime.textReplacementState().replace(alloc, prefix);
        try Runtime(RoutingFakeApp).handleByte(&app, '$', RoutingFakeApp.input_byte_limit, 100);
        try std.testing.expect(!app.skills.menu.active);
        try std.testing.expectEqual(prefix.len + 1, app.input_runtime.edit_state.input.items.len);
    }
    for ([_][]const u8{ "@./$review", "@\"./$review\"", "@\"./a\\\"$review\"" }) |text| {
        var app = try RoutingFakeApp.init(alloc);
        defer app.deinit();
        app.skills.items = @constCast(&skills);
        try input_paste_runtime.PasteEditRuntime(RoutingFakeApp).handlePastedBytes(&app, (&app).agent(), text, RoutingFakeApp.input_byte_limit);
        try std.testing.expect(!app.skills.menu.active);
        try std.testing.expectEqualStrings(text, app.input_runtime.edit_state.input.items);
    }
    var control = try RoutingFakeApp.init(alloc);
    defer control.deinit();
    control.skills.items = @constCast(&skills);
    try input_paste_runtime.PasteEditRuntime(RoutingFakeApp).handlePastedBytes(&control, (&control).agent(), "$review", RoutingFakeApp.input_byte_limit);
    try std.testing.expect(control.skills.menu.active);
}

test "app_input_runtime skills menu navigation remains interactive while streaming" {
    const alloc = std.testing.allocator;
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    const skills = [_]skill_runtime.Skill{
        .{ .name = "managed", .description = "", .path = "/tmp/managed/SKILL.md", .source = .global_fx },
        .{ .name = "workspace", .description = "", .path = "/tmp/workspace/SKILL.md", .source = .workspace_shared },
    };
    app.skills.items = @constCast(&skills);
    app.skills.openMenu();
    app.agent().stream.active = true;

    try Runtime(RoutingFakeApp).routeComposerVertical(&app, (&app).agent(), .down, 1, false, false);

    try std.testing.expectEqual(@as(usize, 1), app.skills.menu.selected_index);
}

test "app_input_runtime command skills navigation uses the inline composer window" {
    const alloc = std.testing.allocator;
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    const skills = [_]skill_runtime.Skill{
        .{ .name = "one", .description = "", .path = "/tmp/one/SKILL.md", .source = .global_fx },
        .{ .name = "two", .description = "", .path = "/tmp/two/SKILL.md", .source = .global_fx },
        .{ .name = "three", .description = "", .path = "/tmp/three/SKILL.md", .source = .global_fx },
        .{ .name = "four", .description = "", .path = "/tmp/four/SKILL.md", .source = .global_fx },
    };
    app.shell.layout = .{
        .rows = 16,
        .cols = 80,
        .content_bottom = 12,
        .divider_top_row = 13,
        .input_row = 14,
        .divider_bottom_row = 15,
        .hint_row = 16,
    };
    app.skills.items = @constCast(&skills);
    try app.input_runtime.textReplacementState().replace(alloc, "one\ntwo\nthree\nfour\nfive\nsix\nseven");
    app.skills.openMenuWithQuery(.command, null, "");

    try Runtime(RoutingFakeApp).routeComposerVertical(&app, (&app).agent(), .down, 1, false, false);

    try std.testing.expectEqual(@as(usize, 1), app.skills.menu.selected_index);
    try std.testing.expectEqual(@as(usize, 1), app.skills.menu.window_start);
}

test "app_input_runtime Escape closes an idle skills menu before empty-composer handling" {
    const alloc = std.testing.allocator;
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    const skills = [_]skill_runtime.Skill{.{
        .name = "managed",
        .description = "",
        .path = "/tmp/managed/SKILL.md",
        .source = .global_fx,
    }};
    app.skills.items = @constCast(&skills);
    app.skills.openMenu();

    try Runtime(RoutingFakeApp).resolveEscape(&app, (&app).agent(), false, 1);

    try std.testing.expect(!app.skills.menu.active);
    try std.testing.expect(app.shell.render_requests.hasReason(.footer));
    try std.testing.expect(!app.agent().worker.cancel_requested);
}

test "api key entry bypasses composer paste and zeroes on cancellation" {
    const alloc = std.testing.allocator;
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    const sentinel = "FX_API_KEY_HISTORY_SENTINEL";
    app.auth.openApiKeyPicker(alloc);

    try feedRoutingBytes(&app, "\x1b[200~");
    try feedRoutingBytes(&app, sentinel);
    try feedRoutingBytes(&app, "\x1b[201~");

    try std.testing.expect(app.auth.apiKeyEntryActive());
    try std.testing.expectEqual(sentinel.len, app.auth.pickerView().api_key_mask_count);
    try std.testing.expectEqual(paste_framing.Owner.none, app.input_runtime.paste.owner);
    try std.testing.expectEqual(@as(usize, 0), app.input_runtime.edit_state.input.items.len);
    try std.testing.expectEqual(@as(usize, 0), app.input_runtime.paste.buffer.items.len);
    try std.testing.expectEqual(@as(usize, 0), app.input_runtime.composer_history.count());

    try Runtime(RoutingFakeApp).resolveEscape(&app, (&app).agent(), false, 1);
    try std.testing.expect(!app.auth.apiKeyEntryActive());
    try std.testing.expectEqual(@as(usize, 0), app.auth.pickerView().api_key_mask_count);
    try std.testing.expectEqual(@as(usize, 0), app.input_runtime.edit_state.input.items.len);
}

test "app_input_runtime command skills menu reuses composer input as its query" {
    const alloc = std.testing.allocator;
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    const skills = [_]skill_runtime.Skill{.{
        .name = "managed",
        .description = "",
        .path = "/tmp/managed/SKILL.md",
        .source = .global_fx,
    }};
    app.skills.items = @constCast(&skills);
    app.skills.openMenu();

    try Runtime(RoutingFakeApp).handleByte(&app, 'x', RoutingFakeApp.input_byte_limit, 100);

    try std.testing.expect(app.skills.menu.active);
    try std.testing.expectEqualStrings("x", app.input_runtime.edit_state.input.items);
    try std.testing.expectEqualStrings("x", app.skills.menu.query());
}

test "app_input_runtime command skills search owns dollar and model-shaped text" {
    const alloc = std.testing.allocator;
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    const skills = [_]skill_runtime.Skill{.{
        .name = "model-helper",
        .description = "",
        .path = "/tmp/model-helper/SKILL.md",
        .source = .global_fx,
    }};
    app.skills.items = @constCast(&skills);
    app.skills.openMenu();

    try feedRoutingBytes(&app, "/model $");

    try std.testing.expect(app.skills.menu.active);
    try std.testing.expectEqual(skill_runtime.SkillMenuOrigin.command, app.skills.menu.origin);
    try std.testing.expect(app.skills.menu.target == null);
    try std.testing.expectEqualStrings("/model $", app.input_runtime.edit_state.input.items);
    try std.testing.expectEqualStrings("/model $", app.skills.menu.query());
}

test "app_input_runtime command skills menu keeps its query on ctrl+p and closes on ctrl-c" {
    const alloc = std.testing.allocator;
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    const skills = [_]skill_runtime.Skill{.{
        .name = "older",
        .description = "",
        .path = "/tmp/older/SKILL.md",
        .source = .global_fx,
    }};
    app.skills.items = @constCast(&skills);
    try app.input_runtime.composer_history.installTextEntries(alloc, &.{"older"});
    app.skills.openMenu();

    // Ctrl+P owns the model picker now; while the skills menu owns the
    // composer it is a no-op instead of a history recall.
    try feedRoutingBytes(&app, "\x10");
    try std.testing.expect(app.skills.menu.active);
    try std.testing.expect(!app.model_cache.menu.active);
    try std.testing.expectEqualStrings("", app.input_runtime.edit_state.input.items);
    try std.testing.expectEqualStrings("", app.skills.menu.query());
    try std.testing.expect(app.input_runtime.model_picker_draft == null);

    // Ctrl+C closes the menu as Esc does, without arming the exit.
    try feedRoutingBytes(&app, "\x03");
    try std.testing.expect(!app.skills.menu.active);
    try std.testing.expectEqualStrings("", app.input_runtime.edit_state.input.items);
    try std.testing.expectEqualStrings("", app.skills.menu.query());
    try std.testing.expect(!app.input_runtime.gestures.ctrlCExitArmed());
}

test "app_input_runtime Escape closes a command skills menu and clears its temporary query" {
    const alloc = std.testing.allocator;
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    const skills = [_]skill_runtime.Skill{.{
        .name = "managed",
        .description = "",
        .path = "/tmp/managed/SKILL.md",
        .source = .global_fx,
    }};
    app.skills.items = @constCast(&skills);
    try app.input_runtime.textReplacementState().replace(alloc, "man");
    app.skills.openMenuWithQuery(.command, null, "man");

    try Runtime(RoutingFakeApp).resolveEscape(&app, (&app).agent(), false, 1);

    try std.testing.expect(!app.skills.menu.active);
    try std.testing.expectEqualStrings("", app.input_runtime.edit_state.input.items);
    try std.testing.expectEqual(@as(usize, 0), app.input_runtime.edit_state.cursor);
}

test "app_input_runtime Space edits and filters a command skills query" {
    const alloc = std.testing.allocator;
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    const skills = [_]skill_runtime.Skill{.{
        .name = "managed",
        .description = "managed description",
        .path = "/tmp/managed/SKILL.md",
        .source = .global_fx,
    }};
    app.skills.items = @constCast(&skills);
    app.skills.openMenu();

    try Runtime(RoutingFakeApp).handleByte(&app, ' ', RoutingFakeApp.input_byte_limit, 100);

    try std.testing.expect(app.skills.menu.active);
    try std.testing.expectEqualStrings(" ", app.input_runtime.edit_state.input.items);
    try std.testing.expectEqualStrings(" ", app.skills.menu.query());
}

test "app_input_runtime command skills search owns Space in model-shaped queries" {
    const model = "anthropic/claude-sonnet-4.6";
    const completions = [_][]const u8{model};
    const cases = [_]struct {
        query: []const u8,
        exact: bool,
    }{
        .{ .query = "/model nonsense", .exact = false },
        .{ .query = "/model " ++ model, .exact = true },
    };

    for (cases) |case| {
        const alloc = std.testing.allocator;
        var app = try RoutingFakeApp.init(alloc);
        defer app.deinit();
        app.model_completion_values = &completions;
        app.skills.openMenu();
        try feedRoutingBytes(&app, case.query);

        const model_query = app.input_runtime.picker.activeModelPickerQuery(&app.input_runtime.edit_state) orelse return error.TestExpectedEqual;
        try std.testing.expectEqual(case.exact, std.ascii.eqlIgnoreCase(model_query.query, model));

        try Runtime(RoutingFakeApp).handleByte(&app, ' ', RoutingFakeApp.input_byte_limit, 100);

        try std.testing.expect(app.skills.menu.active);
        try std.testing.expectEqual(case.query.len + 1, app.input_runtime.edit_state.input.items.len);
        try std.testing.expectEqualStrings(case.query, app.input_runtime.edit_state.input.items[0..case.query.len]);
        try std.testing.expectEqual(@as(u8, ' '), app.input_runtime.edit_state.input.items[case.query.len]);
        try std.testing.expectEqualStrings(app.input_runtime.edit_state.input.items, app.skills.menu.query());
        try std.testing.expect(!app.input_runtime.picker.hasPendingModelPickerSelection());
    }
}

test "app_input_runtime Tab cycles skills menu sources before autocomplete" {
    const alloc = std.testing.allocator;
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    const skills = [_]skill_runtime.Skill{
        .{ .name = "managed", .description = "", .path = "/tmp/managed/SKILL.md", .source = .global_fx },
        .{ .name = "codex", .description = "", .path = "/tmp/codex/SKILL.md", .source = .global_codex },
    };
    app.skills.items = @constCast(&skills);
    app.skills.openMenu();
    try app.input_runtime.textReplacementState().replace(alloc, "/sk");

    try Runtime(RoutingFakeApp).handleByte(&app, '\t', RoutingFakeApp.input_byte_limit, 100);

    try std.testing.expect(app.skills.menu.active);
    try std.testing.expectEqual(skill_runtime.SkillMenuSourceFilter.fx, app.skills.menu.source_filter);
    try std.testing.expectEqualStrings("/sk", app.input_runtime.edit_state.input.items);
}

test "app_input_runtime Tab cycles skills menu sources while streaming" {
    const alloc = std.testing.allocator;
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    const skills = [_]skill_runtime.Skill{
        .{ .name = "managed", .description = "", .path = "/tmp/managed/SKILL.md", .source = .global_fx },
        .{ .name = "codex", .description = "", .path = "/tmp/codex/SKILL.md", .source = .global_codex },
    };
    app.skills.items = @constCast(&skills);
    app.skills.openMenu();
    app.agent().stream.active = true;

    try Runtime(RoutingFakeApp).handleByte(&app, '\t', RoutingFakeApp.input_byte_limit, 100);

    try std.testing.expectEqual(skill_runtime.SkillMenuSourceFilter.fx, app.skills.menu.source_filter);
}

test "app_input_runtime Tab advances settings categories before autocomplete" {
    const alloc = std.testing.allocator;
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    app.input_runtime.settings_menu.open();
    app.input_runtime.settings_menu.selected_index = 2;
    app.input_runtime.settings_menu.window_start = 1;

    try Runtime(RoutingFakeApp).handleByte(&app, '\t', RoutingFakeApp.input_byte_limit, 100);

    try std.testing.expectEqual(@import("../config/settings_catalog.zig").Category.interface, app.input_runtime.settings_menu.category);
    try std.testing.expectEqual(@as(usize, 0), app.input_runtime.settings_menu.selected_index);
    try std.testing.expectEqual(@as(usize, 0), app.input_runtime.settings_menu.window_start);
    try std.testing.expect(app.shell.render_requests.hasReason(.footer));

    app.input_runtime.settings_menu.selected_index = 2;
    app.input_runtime.settings_menu.window_start = 1;
    try feedRoutingBytes(&app, "\x1b[Z");
    try std.testing.expectEqual(@import("../config/settings_catalog.zig").Category.all, app.input_runtime.settings_menu.category);
    try std.testing.expectEqual(@as(usize, 0), app.input_runtime.settings_menu.selected_index);
    try std.testing.expectEqual(@as(usize, 0), app.input_runtime.settings_menu.window_start);
}

test "app_input_runtime Tab advances help categories before autocomplete" {
    const alloc = std.testing.allocator;
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    app.input_runtime.help_menu.open();
    app.input_runtime.help_menu.selected_index = 2;
    app.input_runtime.help_menu.window_start = 1;

    try Runtime(RoutingFakeApp).handleByte(&app, '\t', RoutingFakeApp.input_byte_limit, 100);

    try std.testing.expectEqual(@as(?command_specs.SlashPresentationCategory, .general), app.input_runtime.help_menu.category);
    try std.testing.expectEqual(@as(usize, 0), app.input_runtime.help_menu.selected_index);
    try std.testing.expectEqual(@as(usize, 0), app.input_runtime.help_menu.window_start);
    try std.testing.expect(app.shell.render_requests.hasReason(.footer));

    app.input_runtime.help_menu.selected_index = 2;
    app.input_runtime.help_menu.window_start = 1;
    try feedRoutingBytes(&app, "\x1b[Z");
    try std.testing.expect(app.input_runtime.help_menu.category == null);
    try std.testing.expectEqual(@as(usize, 0), app.input_runtime.help_menu.selected_index);
    try std.testing.expectEqual(@as(usize, 0), app.input_runtime.help_menu.window_start);
}

test "app_input_runtime Tab cycles usage periods in both directions" {
    const alloc = std.testing.allocator;
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    app.input_runtime.usage_menu.active = true;
    app.input_runtime.usage_menu.period = .month;

    try Runtime(RoutingFakeApp).handleByte(&app, '\t', RoutingFakeApp.input_byte_limit, 100);
    try std.testing.expectEqual(usage.Period.today, app.input_runtime.usage_menu.period);

    try feedRoutingBytes(&app, "\x1b[Z");
    try std.testing.expectEqual(usage.Period.month, app.input_runtime.usage_menu.period);
}

test "app_input_runtime Tab toggles session picker scope before autocomplete" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "home");
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home);
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);

    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    app.workspace_root = workspace;
    _ = try app.agent().session_persistence.adoptStore(alloc, try session_adapter.Store.open(alloc, home));
    app.agent().session_persistence.session_picker.active = true;
    app.agent().session_persistence.session_picker.scope = .current_workspace;
    try app.input_runtime.textReplacementState().replace(alloc, "/sk");

    try Runtime(RoutingFakeApp).handleByte(&app, '\t', RoutingFakeApp.input_byte_limit, 100);

    try std.testing.expect(app.agent().session_persistence.session_picker.active);
    try std.testing.expectEqual(app_session_runtime.SessionPickerScope.all_workspaces, app.agent().session_persistence.session_picker.scope);
    try std.testing.expectEqualStrings("/sk", app.input_runtime.edit_state.input.items);
}

test "app_input_runtime Shift+Tab cycles permission mode and queued prompts" {
    const alloc = std.testing.allocator;
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();

    try std.testing.expectEqual(types.PermissionMode.ask, app.permission_engine.mode);
    app.shell.render_requests.clearReason(.footer);

    try Runtime(RoutingFakeApp).handleByte(&app, 0x1b, RoutingFakeApp.input_byte_limit, 100);
    try Runtime(RoutingFakeApp).handleByte(&app, '[', RoutingFakeApp.input_byte_limit, 100);
    try Runtime(RoutingFakeApp).handleByte(&app, 'Z', RoutingFakeApp.input_byte_limit, 100);

    try std.testing.expectEqual(types.PermissionMode.auto, app.permission_engine.mode);
    try std.testing.expectEqual(@as(?types.PermissionMode, .auto), app.agent().worker.synced_permission_mode);
    try std.testing.expectEqual(@as(usize, 1), app.agent().worker.permission_mode_sync_count);
    try std.testing.expectEqual(@as(?types.PermissionMode, .auto), app.last_preference_permission_mode);
    try std.testing.expectEqual(@as(usize, 1), app.permission_mode_preference_commit_count);
    try std.testing.expect(app.shell.render_requests.hasReason(.footer));
    try std.testing.expectEqualStrings("", app.input_runtime.edit_state.input.items);

    app.shell.render_requests.clearReason(.footer);
    try Runtime(RoutingFakeApp).handleByte(&app, 0x1b, RoutingFakeApp.input_byte_limit, 100);
    try Runtime(RoutingFakeApp).handleByte(&app, '[', RoutingFakeApp.input_byte_limit, 100);
    try Runtime(RoutingFakeApp).handleByte(&app, 'Z', RoutingFakeApp.input_byte_limit, 100);

    try std.testing.expectEqual(types.PermissionMode.yolo, app.permission_engine.mode);
    try std.testing.expectEqual(@as(?types.PermissionMode, .yolo), app.agent().worker.synced_permission_mode);
    try std.testing.expectEqual(@as(usize, 2), app.agent().worker.permission_mode_sync_count);
    try std.testing.expectEqual(@as(?types.PermissionMode, .yolo), app.last_preference_permission_mode);
    try std.testing.expectEqual(@as(usize, 2), app.permission_mode_preference_commit_count);
    try std.testing.expect(app.shell.render_requests.hasReason(.footer));

    app.shell.render_requests.clearReason(.footer);
    try Runtime(RoutingFakeApp).handleByte(&app, 0x1b, RoutingFakeApp.input_byte_limit, 100);
    try Runtime(RoutingFakeApp).handleByte(&app, '[', RoutingFakeApp.input_byte_limit, 100);
    try Runtime(RoutingFakeApp).handleByte(&app, 'Z', RoutingFakeApp.input_byte_limit, 100);

    try std.testing.expectEqual(types.PermissionMode.ask, app.permission_engine.mode);
    try std.testing.expectEqual(@as(?types.PermissionMode, .ask), app.agent().worker.synced_permission_mode);
    try std.testing.expectEqual(@as(usize, 3), app.agent().worker.permission_mode_sync_count);
    try std.testing.expectEqual(@as(?types.PermissionMode, .ask), app.last_preference_permission_mode);
    try std.testing.expectEqual(@as(usize, 3), app.permission_mode_preference_commit_count);
    try std.testing.expect(app.shell.render_requests.hasReason(.footer));
}

test "app_input_runtime Shift+Tab reverses skills source without changing permission mode" {
    const alloc = std.testing.allocator;
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    const skills = [_]skill_runtime.Skill{
        .{ .name = "managed", .description = "", .path = "/tmp/managed/SKILL.md", .source = .global_fx },
        .{ .name = "claw", .description = "", .path = "/tmp/claw/SKILL.md", .source = .global_claw },
    };
    app.skills.items = @constCast(&skills);
    app.skills.openMenu();

    try feedRoutingBytes(&app, "\x1b[Z");

    try std.testing.expectEqual(skill_runtime.SkillMenuSourceFilter.claw, app.skills.menu.source_filter);
    try std.testing.expectEqual(types.PermissionMode.ask, app.permission_engine.mode);
    try std.testing.expectEqual(@as(usize, 0), app.agent().worker.permission_mode_sync_count);
}

test "app_input_runtime routes horizontal arrows to inline settings" {
    const alloc = std.testing.allocator;
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    try app.input_runtime.textReplacementState().replace(alloc, "permission");
    app.input_runtime.settings_menu.open();
    app.input_runtime.settings_menu.category = .agent;
    const cursor_before = app.input_runtime.edit_state.cursor;

    try feedRoutingBytes(&app, "\x1b[D");

    try std.testing.expect(app.input_runtime.settings_menu.active);
    try std.testing.expectEqual(cursor_before, app.input_runtime.edit_state.cursor);
    try std.testing.expect(app.shell.render_requests.hasReason(.footer));
}

test "app_input_runtime Enter stays inside the inline settings list" {
    const alloc = std.testing.allocator;
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    app.input_runtime.settings_menu.open();

    try Runtime(RoutingFakeApp).handleByte(&app, '\r', RoutingFakeApp.input_byte_limit, 100);

    try std.testing.expect(app.input_runtime.settings_menu.active);
    try std.testing.expectEqual(types.PermissionMode.ask, app.permission_engine.mode);
    try std.testing.expectEqual(@as(usize, 0), app.agent().worker.permission_mode_sync_count);
}

test "app_input_runtime Space edits the session catalog query" {
    const alloc = std.testing.allocator;
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    app.agent().session_persistence.session_picker.active = true;

    try Runtime(RoutingFakeApp).handleByte(&app, ' ', RoutingFakeApp.input_byte_limit, 100);

    try std.testing.expect(app.agent().session_persistence.session_picker.active);
    try std.testing.expectEqualStrings(" ", app.input_runtime.edit_state.input.items);
    try std.testing.expectEqualStrings(" ", app.agent().session_persistence.session_picker.query());

    try Runtime(RoutingFakeApp).handleByte(&app, ' ', RoutingFakeApp.input_byte_limit, 100);

    try std.testing.expect(app.agent().session_persistence.session_picker.active);
    try std.testing.expectEqualStrings("  ", app.input_runtime.edit_state.input.items);
    try std.testing.expectEqualStrings("  ", app.agent().session_persistence.session_picker.query());
}

test "app_input_runtime Enter binds a selected skill token" {
    const alloc = std.testing.allocator;
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    const skills = [_]skill_runtime.Skill{.{
        .name = "review",
        .description = "",
        .path = "/tmp/review/SKILL.md",
        .source = .global_fx,
    }};
    app.skills.items = @constCast(&skills);
    app.skills.openMenu();

    try Runtime(RoutingFakeApp).handleByte(&app, '\r', RoutingFakeApp.input_byte_limit, 100);

    try std.testing.expect(!app.skills.menu.active);
    try std.testing.expectEqualStrings("$review ", app.input_runtime.edit_state.input.items);
    try std.testing.expectEqual(@as(usize, "$review ".len), app.input_runtime.edit_state.cursor);
    try std.testing.expectEqual(@as(usize, 1), app.input_runtime.entities.skill_tokens.items.len);
    try std.testing.expectEqualStrings("review", app.input_runtime.entities.skill_tokens.items[0].name);
    try std.testing.expectEqualStrings("/tmp/review/SKILL.md", app.input_runtime.entities.skill_tokens.items[0].path);
    try std.testing.expectEqual(@as(usize, "$review".len), app.input_runtime.entities.skill_tokens.items[0].raw_end);
    try std.testing.expectEqual(@as(usize, 0), app.submitted_prompt_count);
    try std.testing.expect(app.last_command == null);
    try std.testing.expect(std.mem.find(u8, app.transcript.items, "Unknown command") == null);

    try Runtime(RoutingFakeApp).handleByte(&app, '\r', RoutingFakeApp.input_byte_limit, 100);
    try std.testing.expectEqual(@as(usize, 1), app.submitted_prompt_count);
    try std.testing.expect(app.last_command == null);
    try std.testing.expect(std.mem.find(u8, app.transcript.items, "Unknown command") == null);
}

test "app_input_runtime Enter reports a skill binding rejected by the input limit" {
    const alloc = std.testing.allocator;
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    const skills = [_]skill_runtime.Skill{.{
        .name = "review",
        .description = "",
        .path = "/tmp/review/SKILL.md",
        .source = .global_fx,
    }};
    app.skills.items = @constCast(&skills);
    try app.input_runtime.textReplacementState().replace(alloc, "$r suffix");
    app.input_runtime.edit_state.cursor = "$r".len;
    app.skills.openMenuWithQuery(.dollar, .{ .start = 0, .end = "$r".len }, "r");

    try Runtime(RoutingFakeApp).handleByte(&app, '\r', app.input_runtime.edit_state.input.items.len, 100);

    try std.testing.expect(!app.skills.menu.active);
    try std.testing.expectEqualStrings("$r suffix", app.input_runtime.edit_state.input.items);
    try std.testing.expectEqual(@as(usize, 0), app.input_runtime.entities.skill_tokens.items.len);
    try std.testing.expectEqualStrings(
        "That edit exceeds the local prompt safety limit and was not applied.",
        app.notice_body.items,
    );
}

test "app_input_runtime redraws a closed skill picker when the input limit notice is coalesced" {
    const alloc = std.testing.allocator;
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    const skills = [_]skill_runtime.Skill{.{
        .name = "review",
        .description = "",
        .path = "/tmp/review/SKILL.md",
        .source = .global_fx,
    }};
    app.skills.items = @constCast(&skills);
    try app.input_runtime.textReplacementState().replace(alloc, "$r suffix");
    app.input_runtime.edit_state.cursor = "$r".len;
    app.skills.openMenuWithQuery(.dollar, .{ .start = 0, .end = "$r".len }, "r");
    const limit_transition = input_limit_rejection.begin(
        app.input_runtime.input_limit_rejection,
        .composer,
    );
    app.input_runtime.input_limit_rejection = limit_transition.next;
    try std.testing.expect(limit_transition.should_report);
    app.shell.render_requests.clearReason(.footer);

    try Runtime(RoutingFakeApp).handleByte(&app, '\r', app.input_runtime.edit_state.input.items.len, 100);

    try std.testing.expect(!app.skills.menu.active);
    try std.testing.expect(app.shell.render_requests.hasReason(.footer));
    try std.testing.expectEqualStrings("$r suffix", app.input_runtime.edit_state.input.items);
    try std.testing.expectEqual(@as(usize, 0), app.input_runtime.entities.skill_tokens.items.len);
}

test "app_input_runtime keeps the skill picker open when binding allocation fails" {
    var failing = std.testing.FailingAllocator.init(testing_allocator.no_resize, .{});
    const alloc = failing.allocator();
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    const skills = [_]skill_runtime.Skill{.{
        .name = "review",
        .description = "",
        .path = "/tmp/review/SKILL.md",
        .source = .global_fx,
    }};
    app.skills.items = @constCast(&skills);
    app.skills.openMenu();
    failing.fail_index = failing.alloc_index;

    try std.testing.expectError(
        error.OutOfMemory,
        Runtime(RoutingFakeApp).handleByte(&app, '\r', RoutingFakeApp.input_byte_limit, 100),
    );

    try std.testing.expect(app.skills.menu.active);
    try std.testing.expectEqual(skill_runtime.SkillMenuOrigin.command, app.skills.menu.origin);
    try std.testing.expectEqualStrings("", app.input_runtime.edit_state.input.items);
    try std.testing.expectEqual(@as(usize, 0), app.input_runtime.edit_state.cursor);
    try std.testing.expectEqual(@as(usize, 0), app.input_runtime.entities.skill_tokens.items.len);
}

test "app_input_runtime Enter replaces the full command skills query" {
    const alloc = std.testing.allocator;
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    const skills = [_]skill_runtime.Skill{.{
        .name = "managed",
        .description = "",
        .path = "/tmp/managed/SKILL.md",
        .source = .global_fx,
    }};
    app.skills.items = @constCast(&skills);
    try app.input_runtime.textReplacementState().replace(alloc, "man");
    app.skills.openMenuWithQuery(.command, null, "man");

    try Runtime(RoutingFakeApp).handleByte(&app, '\r', RoutingFakeApp.input_byte_limit, 100);

    try std.testing.expect(!app.skills.menu.active);
    try std.testing.expectEqualStrings("$managed ", app.input_runtime.edit_state.input.items);
    try std.testing.expectEqual(@as(usize, 1), app.input_runtime.entities.skill_tokens.items.len);
    try std.testing.expectEqualStrings("/tmp/managed/SKILL.md", app.input_runtime.entities.skill_tokens.items[0].path);
}

test "app_input_runtime command skills query tracks bracketed paste" {
    const alloc = std.testing.allocator;
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    const skills = [_]skill_runtime.Skill{.{
        .name = "managed",
        .description = "",
        .path = "/tmp/managed/SKILL.md",
        .source = .global_fx,
    }};
    app.skills.items = @constCast(&skills);
    app.skills.openMenu();

    try feedRoutingBytes(&app, "\x1b[200~man\x1b[201~");

    try std.testing.expect(app.skills.menu.active);
    try std.testing.expectEqualStrings("man", app.input_runtime.edit_state.input.items);
    try std.testing.expectEqualStrings("man", app.skills.menu.query());
    try std.testing.expectEqualStrings("managed", app.skills.selectedMenuSkill().?.name);
}

test "app_input_runtime dollar opens skills menu and Escape preserves raw text" {
    const alloc = std.testing.allocator;
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    const skills = [_]skill_runtime.Skill{.{
        .name = "scale",
        .description = "",
        .path = "/tmp/scale/SKILL.md",
        .source = .global_fx,
    }};
    app.skills.items = @constCast(&skills);

    try Runtime(RoutingFakeApp).handleByte(&app, '$', RoutingFakeApp.input_byte_limit, 100);
    try std.testing.expect(app.skills.menu.active);
    try std.testing.expectEqual(skill_runtime.SkillMenuOrigin.dollar, app.skills.menu.origin);
    try std.testing.expectEqualStrings("", app.skills.menu.query());
    try std.testing.expectEqualStrings("$", app.input_runtime.edit_state.input.items);

    try Runtime(RoutingFakeApp).handleByte(&app, 's', RoutingFakeApp.input_byte_limit, 101);
    try std.testing.expect(app.skills.menu.active);
    try std.testing.expectEqualStrings("s", app.skills.menu.query());
    try std.testing.expectEqual(@as(usize, 0), app.skills.menu.target.?.start);
    try std.testing.expectEqual(@as(usize, 2), app.skills.menu.target.?.end);

    try Runtime(RoutingFakeApp).resolveEscape(&app, (&app).agent(), false, 102);
    try std.testing.expect(!app.skills.menu.active);
    try std.testing.expectEqualStrings("$s", app.input_runtime.edit_state.input.items);
    try std.testing.expect(app.input_runtime.picker.isInlinePickerDismissed(.skill));

    try Runtime(RoutingFakeApp).handleByte(&app, 'c', RoutingFakeApp.input_byte_limit, 103);
    try std.testing.expect(!app.skills.menu.active);
    try std.testing.expect(input_completion_runtime.CompletionRuntime(RoutingFakeApp).visibleInlineSkillCompletion(&app, (&app).agent()) == null);

    try Runtime(RoutingFakeApp).handleByte(&app, '$', RoutingFakeApp.input_byte_limit, 104);
    try std.testing.expect(app.skills.menu.active);
    try std.testing.expect(!app.input_runtime.picker.isInlinePickerDismissed(.skill));
    try std.testing.expectEqual(@as(usize, "$sc".len), app.skills.menu.target.?.start);
}

test "app_input_runtime typed dollar opens an anchored skills menu at every composer position" {
    const alloc = std.testing.allocator;
    const skills = [_]skill_runtime.Skill{.{
        .name = "scale",
        .description = "",
        .path = "/tmp/scale/SKILL.md",
        .source = .global_fx,
    }};
    const inputs = [_][]const u8{ " $", "hello $", "price$" };

    for (inputs) |input| {
        var app = try RoutingFakeApp.init(alloc);
        defer app.deinit();
        app.skills.items = @constCast(&skills);

        try feedRoutingBytes(&app, input);

        try std.testing.expectEqualStrings(input, app.input_runtime.edit_state.input.items);
        try std.testing.expect(app.skills.menu.active);
        try std.testing.expectEqual(skill_runtime.SkillMenuOrigin.dollar, app.skills.menu.origin);
        try std.testing.expectEqual(input.len - 1, app.skills.menu.target.?.start);
        try std.testing.expectEqual(input.len, app.skills.menu.target.?.end);
        try std.testing.expectEqualStrings("", app.skills.menu.query());
    }
}

test "app_input_runtime Tab and Right Arrow accept visible inline skill completions" {
    const alloc = std.testing.allocator;
    const skills = [_]skill_runtime.Skill{.{
        .name = "managed-menu",
        .description = "",
        .path = "/tmp/managed-menu/SKILL.md",
        .source = .global_fx,
    }};

    for ([_]enum { tab, right }{ .tab, .right }) |key| {
        var app = try RoutingFakeApp.init(alloc);
        defer app.deinit();
        app.skills.items = @constCast(&skills);
        try app.input_runtime.textReplacementState().replace(alloc, "explain $man");

        const completion = input_completion_runtime.CompletionRuntime(RoutingFakeApp).visibleInlineSkillCompletion(&app, (&app).agent()).?;
        try std.testing.expectEqualStrings("aged-menu", completion.suffix);
        try std.testing.expectEqualStrings("explain $man", app.input_runtime.edit_state.input.items);
        try std.testing.expectEqual(@as(usize, 0), app.input_runtime.entities.skill_tokens.items.len);

        switch (key) {
            .tab => try Runtime(RoutingFakeApp).handleByte(&app, '\t', RoutingFakeApp.input_byte_limit, 100),
            .right => try Runtime(RoutingFakeApp).routeComposerShortcutAction(
                &app,
                (&app).agent(),
                .{ .move = .{ .kind = .character_right } },
                RoutingFakeApp.input_byte_limit,
            ),
        }

        try std.testing.expectEqualStrings("explain $managed-menu ", app.input_runtime.edit_state.input.items);
        try std.testing.expectEqual(@as(usize, 1), app.input_runtime.entities.skill_tokens.items.len);
        try std.testing.expectEqualStrings("managed-menu", app.input_runtime.entities.skill_tokens.items[0].name);
        try std.testing.expectEqualStrings("/tmp/managed-menu/SKILL.md", app.input_runtime.entities.skill_tokens.items[0].path);
        try std.testing.expectEqual("explain ".len, app.input_runtime.entities.skill_tokens.items[0].raw_start);
    }
}

test "app_input_runtime Tab and Right Arrow accept visible inline slash completions" {
    const alloc = std.testing.allocator;

    for ([_]enum { tab, right }{ .tab, .right }) |key| {
        var app = try RoutingFakeApp.init(alloc);
        defer app.deinit();
        try feedRoutingBytes(&app, "explain /he");

        const completion_rt = input_completion_runtime.CompletionRuntime(RoutingFakeApp);
        try std.testing.expectEqualStrings(
            "lp",
            completion_rt.visibleInlineSlashCompletion(&app, (&app).agent()).?.suffix,
        );
        try std.testing.expectEqualStrings("explain /he", app.input_runtime.edit_state.input.items);

        switch (key) {
            .tab => try Runtime(RoutingFakeApp).handleByte(&app, '\t', RoutingFakeApp.input_byte_limit, 100),
            .right => try Runtime(RoutingFakeApp).routeComposerShortcutAction(
                &app,
                (&app).agent(),
                .{ .move = .{ .kind = .character_right } },
                RoutingFakeApp.input_byte_limit,
            ),
        }

        try std.testing.expectEqualStrings("explain /help", app.input_runtime.edit_state.input.items);
        try std.testing.expectEqual(app.input_runtime.edit_state.input.items.len, app.input_runtime.edit_state.cursor);
        try std.testing.expectEqual(@as(usize, 0), app.input_runtime.entities.skill_tokens.items.len);
    }
}

test "app_input_runtime Right Arrow collapses selection before inline completion" {
    const alloc = std.testing.allocator;
    const skills = [_]skill_runtime.Skill{.{
        .name = "managed-menu",
        .description = "",
        .path = "/tmp/managed-menu/SKILL.md",
        .source = .global_fx,
    }};
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    app.skills.items = @constCast(&skills);
    try app.input_runtime.textReplacementState().replace(alloc, "explain $man");
    const end = app.input_runtime.edit_state.input.items.len;
    _ = app.input_runtime.selectionState().begin(end - 1);
    _ = app.input_runtime.selectionState().extend(end);

    try Runtime(RoutingFakeApp).routeComposerShortcutAction(
        &app,
        (&app).agent(),
        .{ .move = .{ .kind = .character_right } },
        RoutingFakeApp.input_byte_limit,
    );

    try std.testing.expectEqualStrings("explain $man", app.input_runtime.edit_state.input.items);
    try std.testing.expect(app.input_runtime.edit_state.selectionRange() == null);
    try std.testing.expectEqual(end, app.input_runtime.edit_state.cursor);
    try std.testing.expectEqual(@as(usize, 0), app.input_runtime.entities.skill_tokens.items.len);
}

test "app_input_runtime ctrl-l preserves an active inline picker" {
    const alloc = std.testing.allocator;
    const skills = [_]skill_runtime.Skill{.{
        .name = "managed-menu",
        .description = "",
        .path = "/tmp/managed-menu/SKILL.md",
        .source = .global_fx,
    }};
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    app.skills.items = @constCast(&skills);
    try feedRoutingBytes(&app, "$man");
    try std.testing.expect(app.skills.menu.active);

    try Runtime(RoutingFakeApp).handleByte(&app, 12, RoutingFakeApp.input_byte_limit, 100);
    try std.testing.expect(app.skills.menu.active);
    try std.testing.expectEqualStrings("$man", app.input_runtime.edit_state.input.items);

    _ = try Runtime(RoutingFakeApp).routeResolvedEscapeAction(
        &app,
        .{ .composer_shortcut = .redraw },
        .redraw,
        null,
        null,
        false,
        RoutingFakeApp.input_byte_limit,
    );
    try std.testing.expect(app.skills.menu.active);
    try std.testing.expectEqualStrings("$man", app.input_runtime.edit_state.input.items);
}

test "app_input_runtime Enter keeps backslash newline semantics when history allocation fails" {
    const alloc = testing_allocator.no_resize;
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    try app.input_runtime.textReplacementState().replace(alloc, "draft\\");
    var failing = std.testing.FailingAllocator.init(
        alloc,
        .{ .fail_index = 0 },
    );
    app.alloc = failing.allocator();

    try Runtime(RoutingFakeApp).handleByte(&app, '\r', RoutingFakeApp.input_byte_limit, 100);
    app.alloc = alloc;

    try std.testing.expectEqualStrings("draft\n", app.input_runtime.edit_state.input.items);
    try std.testing.expectEqual(@as(usize, 0), app.submitted_prompt_count);
}

test "app_input_runtime Tab accepts a root slash completion after multiline whitespace" {
    const alloc = std.testing.allocator;
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    try app.input_runtime.textReplacementState().replace(alloc, "\n   /he");

    try Runtime(RoutingFakeApp).handleByte(&app, '\t', RoutingFakeApp.input_byte_limit, 100);

    try std.testing.expectEqualStrings("/help", app.input_runtime.edit_state.input.items);
    try std.testing.expectEqual(app.input_runtime.edit_state.input.items.len, app.input_runtime.edit_state.cursor);
}

test "app_input_runtime inline skill acceptance preserves input on limit rejection" {
    const alloc = std.testing.allocator;
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    const skills = [_]skill_runtime.Skill{.{
        .name = "managed-menu",
        .description = "",
        .path = "/tmp/managed-menu/SKILL.md",
        .source = .global_fx,
    }};
    app.skills.items = @constCast(&skills);
    try app.input_runtime.textReplacementState().replace(alloc, "explain $man");
    const original_len = app.input_runtime.edit_state.input.items.len;

    try Runtime(RoutingFakeApp).handleByte(&app, '\t', original_len, 100);

    try std.testing.expectEqualStrings("explain $man", app.input_runtime.edit_state.input.items);
    try std.testing.expectEqual(@as(usize, 0), app.input_runtime.entities.skill_tokens.items.len);
    try std.testing.expectEqualStrings(
        "That edit exceeds the local prompt safety limit and was not applied.",
        app.notice_body.items,
    );
}

test "app_input_runtime no-match dollar text keeps spaces and submits raw" {
    const alloc = std.testing.allocator;
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    const skills = [_]skill_runtime.Skill{.{
        .name = "managed",
        .description = "",
        .path = "/tmp/managed/SKILL.md",
        .source = .global_fx,
    }};
    app.skills.items = @constCast(&skills);

    try feedRoutingBytes(&app, "Explain echo $HOME");
    try std.testing.expect(app.skills.menu.active);
    try std.testing.expect(!app.skills.menuVisible());
    try std.testing.expectEqualStrings("Explain echo $HOME", app.input_runtime.edit_state.input.items);

    try feedRoutingBytes(&app, " please");
    try std.testing.expect(!app.skills.menu.active);
    try std.testing.expectEqualStrings("Explain echo $HOME please", app.input_runtime.edit_state.input.items);

    try feedRoutingBytes(&app, "\r");
    try std.testing.expectEqual(@as(usize, 1), app.submitted_prompt_count);
    try std.testing.expectEqualStrings(
        "Explain echo $HOME please",
        app.submitted_prompt[0..app.submitted_prompt_len],
    );
}

test "app_input_runtime space after matched dollar token inserts and closes menu" {
    const alloc = std.testing.allocator;
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    const skills = [_]skill_runtime.Skill{.{
        .name = "managed",
        .description = "",
        .path = "/tmp/managed/SKILL.md",
        .source = .global_fx,
    }};
    app.skills.items = @constCast(&skills);

    try feedRoutingBytes(&app, "$man");
    try std.testing.expect(app.skills.menu.active);
    try std.testing.expect(app.skills.selectedMenuSkill() != null);

    try feedRoutingBytes(&app, " x");
    try std.testing.expect(!app.skills.menu.active);
    try std.testing.expectEqualStrings("$man x", app.input_runtime.edit_state.input.items);
    try std.testing.expectEqual(@as(usize, 0), app.input_runtime.entities.skill_tokens.items.len);

    try feedRoutingBytes(&app, "\r");
    try std.testing.expectEqual(@as(usize, 1), app.submitted_prompt_count);
    try std.testing.expectEqualStrings("$man x", app.submitted_prompt[0..app.submitted_prompt_len]);
}

test "app_input_runtime dollar mention ended by punctuation submits raw on enter" {
    const alloc = std.testing.allocator;
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    const skills = [_]skill_runtime.Skill{.{
        .name = "status-second",
        .description = "",
        .path = "/tmp/status-second/SKILL.md",
        .source = .global_fx,
    }};
    app.skills.items = @constCast(&skills);

    try feedRoutingBytes(&app, "Use $status-second.");
    try std.testing.expect(!app.skills.menuVisible());
    try feedRoutingBytes(&app, "\r");

    try std.testing.expect(!app.skills.menu.active);
    try std.testing.expectEqual(@as(usize, 0), app.input_runtime.entities.skill_tokens.items.len);
    try std.testing.expectEqual(@as(usize, 1), app.submitted_prompt_count);
    try std.testing.expectEqualStrings("Use $status-second.", app.submitted_prompt[0..app.submitted_prompt_len]);
}

test "app_input_runtime matched dollar token still binds on enter" {
    const alloc = std.testing.allocator;
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    const skills = [_]skill_runtime.Skill{.{
        .name = "managed",
        .description = "",
        .path = "/tmp/managed/SKILL.md",
        .source = .global_fx,
    }};
    app.skills.items = @constCast(&skills);

    try feedRoutingBytes(&app, "$man");
    try feedRoutingBytes(&app, "\r");

    try std.testing.expect(!app.skills.menu.active);
    try std.testing.expectEqual(@as(usize, 1), app.input_runtime.entities.skill_tokens.items.len);
    try std.testing.expectEqualStrings("managed", app.input_runtime.entities.skill_tokens.items[0].name);
    try std.testing.expectEqual(@as(usize, 0), app.submitted_prompt_count);
}

test "app_input_runtime enter on tab-filtered empty dollar menu submits raw" {
    const alloc = std.testing.allocator;
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    const skills = [_]skill_runtime.Skill{.{
        .name = "managed",
        .description = "",
        .path = "/tmp/managed/SKILL.md",
        .source = .global_codex,
    }};
    app.skills.items = @constCast(&skills);

    try feedRoutingBytes(&app, "$man");
    try std.testing.expect(app.skills.selectedMenuSkill() != null);

    // .all -> .fx: the codex-sourced skill vanishes, nothing is selectable.
    try feedRoutingBytes(&app, "\t");
    try std.testing.expect(app.skills.menu.active);
    try std.testing.expect(app.skills.selectedMenuSkill() == null);

    try feedRoutingBytes(&app, "\r");
    try std.testing.expect(!app.skills.menu.active);
    try std.testing.expectEqual(@as(usize, 1), app.submitted_prompt_count);
    try std.testing.expectEqualStrings("$man", app.submitted_prompt[0..app.submitted_prompt_len]);
}

test "app_input_runtime enter submits after delete-forward removes the dollar anchor" {
    const alloc = std.testing.allocator;
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    const skills = [_]skill_runtime.Skill{.{
        .name = "managed",
        .description = "",
        .path = "/tmp/managed/SKILL.md",
        .source = .global_fx,
    }};
    app.skills.items = @constCast(&skills);

    try feedRoutingBytes(&app, "$x");
    try std.testing.expect(app.skills.menu.active);

    // Delete-forward removes the $ and synchronizes the tracked menu
    // immediately, so Enter proceeds through normal prompt submission.
    app.input_runtime.edit_state.cursor = 0;
    try feedRoutingBytes(&app, "\x04");
    try std.testing.expect(!app.skills.menu.active);
    try std.testing.expectEqualStrings("x", app.input_runtime.edit_state.input.items);

    try feedRoutingBytes(&app, "\r");
    try std.testing.expect(!app.skills.menu.active);
    try std.testing.expectEqual(@as(usize, 1), app.submitted_prompt_count);
    try std.testing.expectEqualStrings("x", app.submitted_prompt[0..app.submitted_prompt_len]);
}

test "app_input_runtime zero-match dollar query recovers matches on backspace" {
    const alloc = std.testing.allocator;
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    const skills = [_]skill_runtime.Skill{.{
        .name = "managed",
        .description = "",
        .path = "/tmp/managed/SKILL.md",
        .source = .global_fx,
    }};
    app.skills.items = @constCast(&skills);

    try feedRoutingBytes(&app, "$mzz");
    try std.testing.expect(app.skills.menu.active);
    try std.testing.expect(!app.skills.menuVisible());
    try std.testing.expect(app.skills.selectedMenuSkill() == null);

    try feedRoutingBytes(&app, "\x7f\x7f");
    try std.testing.expect(app.skills.menu.active);
    try std.testing.expect(app.skills.menuVisible());
    try std.testing.expectEqualStrings("m", app.skills.menu.query());
    try std.testing.expect(app.skills.selectedMenuSkill() != null);

    try feedRoutingBytes(&app, "\r");
    try std.testing.expectEqual(@as(usize, 1), app.input_runtime.entities.skill_tokens.items.len);
    try std.testing.expectEqualStrings("managed", app.input_runtime.entities.skill_tokens.items[0].name);
}

test "app_input_runtime hidden zero-match dollar menu yields navigation to the composer" {
    const alloc = std.testing.allocator;
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    const skills = [_]skill_runtime.Skill{.{
        .name = "managed",
        .description = "",
        .path = "/tmp/managed/SKILL.md",
        .source = .global_fx,
    }};
    app.skills.items = @constCast(&skills);

    try feedRoutingBytes(&app, "$missing");
    try std.testing.expect(app.skills.menu.active);
    try std.testing.expect(!app.skills.menuVisible());
    try std.testing.expectEqual("$missing".len, app.input_runtime.edit_state.cursor);

    try Runtime(RoutingFakeApp).routeComposerVertical(&app, (&app).agent(), .up, -1, false, false);

    try std.testing.expectEqualStrings("$missing", app.input_runtime.edit_state.input.items);
    try std.testing.expectEqual(@as(usize, 0), app.input_runtime.edit_state.cursor);
    try std.testing.expect(app.skills.menu.active);
    try std.testing.expect(!app.skills.menuVisible());
}

test "app_input_runtime Escape cancels an idle session picker before empty-composer handling" {
    const alloc = std.testing.allocator;
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    app.agent().session_persistence.session_picker.active = true;

    try Runtime(RoutingFakeApp).resolveEscape(&app, (&app).agent(), false, 1);

    try std.testing.expect(!app.agent().session_persistence.session_picker.active);
    try std.testing.expect(app.shell.render_requests.hasReason(.footer));
    try std.testing.expect(!app.agent().worker.cancel_requested);
}

test "app_input_runtime stream Escape retains cancellation precedence over session picker state" {
    const alloc = std.testing.allocator;
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    app.agent().stream.active = true;

    try Runtime(RoutingFakeApp).resolveEscape(&app, (&app).agent(), true, 1);
    try Runtime(RoutingFakeApp).resolveEscape(&app, (&app).agent(), true, 2);

    try std.testing.expect(!app.agent().session_persistence.session_picker.active);
    try std.testing.expect(app.agent().worker.cancel_requested);
    try std.testing.expect(!app.agent().stream.active);
}

test "app_input_runtime stream Escape closes the skills menu without cancelling the active operation" {
    const alloc = std.testing.allocator;
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    app.skills.openMenu();
    app.agent().stream.active = true;

    try Runtime(RoutingFakeApp).resolveEscape(&app, (&app).agent(), true, 1);

    try std.testing.expect(!app.skills.menu.active);
    try std.testing.expect(app.agent().stream.active);
    try std.testing.expect(!app.agent().worker.cancel_requested);
    try std.testing.expect(app.shell.render_requests.hasReason(.footer));
}

test "app_input_runtime stream Escape dismisses the visible slash picker before cancelling" {
    const alloc = std.testing.allocator;
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    try app.input_runtime.textReplacementState().replace(alloc, "/he");
    app.agent().stream.active = true;

    try Runtime(RoutingFakeApp).resolveEscape(&app, (&app).agent(), true, 1);

    try std.testing.expect(app.input_runtime.picker.isInlinePickerDismissed(.slash));
    try std.testing.expect(app.agent().stream.active);
    try std.testing.expect(!app.agent().worker.cancel_requested);
    try std.testing.expect(app.shell.render_requests.hasReason(.footer));
}

test "app_input_runtime model catalog owns search navigation and provider tabs" {
    const alloc = std.testing.allocator;
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    try openRoutingModelMenu(&app, &.{ "anthropic/one", "openai/two", "private/three" });

    try Runtime(RoutingFakeApp).handleByte(&app, '$', RoutingFakeApp.input_byte_limit, 100);
    try std.testing.expect(!app.skills.menu.active);
    try std.testing.expectEqualStrings("$", app.input_runtime.edit_state.input.items);
    try std.testing.expectEqualStrings("$", app.model_cache.menu.query());

    // Ctrl+U clears the query and keeps the menu; Ctrl+C would close it.
    try Runtime(RoutingFakeApp).handleByte(&app, 0x15, RoutingFakeApp.input_byte_limit, 101);
    try std.testing.expect(app.model_cache.menu.active);
    try std.testing.expectEqualStrings("", app.model_cache.menu.query());

    try Runtime(RoutingFakeApp).routeComposerVertical(&app, (&app).agent(), .down, 1, false, false);
    try std.testing.expectEqual(@as(usize, 1), app.model_cache.menu.selected_index);

    try Runtime(RoutingFakeApp).handleByte(&app, '\t', RoutingFakeApp.input_byte_limit, 102);
    try std.testing.expectEqual(@as(usize, 1), app.model_cache.menu.provider_index);
    try std.testing.expectEqual(@as(usize, 0), app.model_cache.menu.selected_index);
    try std.testing.expectEqual(model_cache_runtime.ModelProviderFilter.anthropic, app.model_cache.menu.providerFilter());
    try std.testing.expectEqual(@as(usize, 1), app.model_cache.menu.filteredItemCount());
}

test "app_input_runtime model catalog selection reuses immediate model persistence" {
    const alloc = std.testing.allocator;
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    try openRoutingModelMenu(&app, &.{ "alpha/one", "beta/two" });

    try Runtime(RoutingFakeApp).handleByte(&app, '\r', RoutingFakeApp.input_byte_limit, 100);

    try std.testing.expect(!app.model_cache.menu.active);
    try std.testing.expectEqualStrings("alpha/one", app.selected_model.items);
    try std.testing.expectEqual(@as(usize, 1), app.preference_commit_count);
    try std.testing.expectEqualStrings("alpha/one", app.last_preference_model.items);
    try std.testing.expectEqualStrings("", app.input_runtime.edit_state.input.items);
}

test "app_input_runtime model catalog selection preserves effort and fast picker stages" {
    const alloc = std.testing.allocator;
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    const model = "anthropic/claude-opus-4.8";
    const efforts = [_]types.ReasoningEffort{types.ReasoningEffort.literal("future-tier")};
    app.setGatewayControls(model, &efforts, true);
    try openRoutingModelMenu(&app, &.{model});

    try Runtime(RoutingFakeApp).handleByte(&app, '\r', RoutingFakeApp.input_byte_limit, 100);

    try std.testing.expect(!app.model_cache.menu.active);
    try std.testing.expectEqualStrings("test/model", app.selected_model.items);
    try std.testing.expectEqualStrings("/model " ++ model ++ " ", app.input_runtime.edit_state.input.items);
    try std.testing.expect(app.input_runtime.picker.hasPendingModelPickerSelection());
    try std.testing.expectEqual(picker_state.ModelPickerStage.effort, app.input_runtime.picker.model_picker_stage);
    try std.testing.expectEqual(@as(usize, 0), app.preference_commit_count);
}

test "app_input_runtime stream Escape closes the model catalog without cancelling the active operation" {
    const alloc = std.testing.allocator;
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    try openRoutingModelMenu(&app, &.{"alpha/one"});
    app.agent().stream.active = true;

    try Runtime(RoutingFakeApp).resolveEscape(&app, (&app).agent(), true, 1);

    try std.testing.expect(!app.model_cache.menu.active);
    try std.testing.expect(app.agent().stream.active);
    try std.testing.expect(!app.agent().worker.cancel_requested);
    try std.testing.expect(app.shell.render_requests.hasReason(.footer));
}

test "app_input_runtime unselectable model catalog states consume Enter without submitting" {
    const Case = enum { loading, failed, no_match };
    for ([_]Case{ .loading, .failed, .no_match }) |case| {
        const alloc = std.testing.allocator;
        var app = try RoutingFakeApp.init(alloc);
        defer app.deinit();
        switch (case) {
            .loading, .failed => {
                app.model_cache.menu.active = true;
                app.model_cache.menu.load_state = if (case == .loading) .loading else .failed;
            },
            .no_match => {
                try openRoutingModelMenu(&app, &.{"alpha/one"});
                app.model_cache.menu.setQuery("missing");
            },
        }

        try Runtime(RoutingFakeApp).handleByte(&app, '\r', RoutingFakeApp.input_byte_limit, 100);

        try std.testing.expect(app.model_cache.menu.active);
        try std.testing.expectEqual(@as(usize, 0), app.submitted_prompt_count);
        try std.testing.expect(app.last_command == null);
    }
}

test "app_input_runtime typing filters the active session catalog" {
    const alloc = std.testing.allocator;
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    app.agent().session_persistence.session_picker.active = true;

    try std.testing.expect(Runtime(RoutingFakeApp).isComposerEditingByte(22, null));

    try Runtime(RoutingFakeApp).handleByte(&app, 'x', RoutingFakeApp.input_byte_limit, 100);

    try std.testing.expect(app.agent().session_persistence.session_picker.active);
    try std.testing.expectEqualStrings("x", app.input_runtime.edit_state.input.items);
    try std.testing.expectEqualStrings("x", app.agent().session_persistence.session_picker.query());
}

test "app_input_runtime session catalog keeps Shift Enter out of the search query" {
    const alloc = std.testing.allocator;
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    app.agent().session_persistence.session_picker.active = true;
    try app.input_runtime.textReplacementState().replace(alloc, "session");
    app.agent().session_persistence.session_picker.setQuery(app.input_runtime.edit_state.input.items);

    try Runtime(RoutingFakeApp).routeComposerShortcutAction(&app, (&app).agent(), .insert_newline, RoutingFakeApp.input_byte_limit);

    try std.testing.expectEqualStrings("session", app.input_runtime.edit_state.input.items);
    try std.testing.expectEqualStrings("session", app.agent().session_persistence.session_picker.query());
}

test "app_input_runtime session picker navigation clamps before prompt history" {
    const alloc = std.testing.allocator;
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    const picker = &app.agent().session_persistence.session_picker;
    picker.active = true;
    picker.load_state = .ready;
    for (0..2) |index| try appendRoutingSessionPickerSummary(alloc, picker, index);

    try Runtime(RoutingFakeApp).routeComposerVertical(&app, (&app).agent(), .down, 1, false, false);
    try std.testing.expectEqual(@as(usize, 1), picker.selected);

    // At the last session, down clamps (stays on the last) and does not fall
    // through to prompt history.
    try Runtime(RoutingFakeApp).routeComposerVertical(&app, (&app).agent(), .down, 1, false, false);
    try std.testing.expectEqual(@as(usize, 1), picker.selected);
}

test "app_input_runtime Enter consumes an active session picker on target failure" {
    const alloc = std.testing.allocator;
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    const picker = &app.agent().session_persistence.session_picker;
    picker.active = true;
    picker.load_state = .ready;
    try picker.summaries.append(alloc, .{
        .id = try alloc.dupe(u8, "missing-session"),
        .created_at_ms = 0,
        .updated_at_ms = 0,
        .conversation_language = session_runtime.ConversationLanguage.literal("en"),
        .history_len = 0,
    });

    try Runtime(RoutingFakeApp).handleByte(&app, '\r', RoutingFakeApp.input_byte_limit, 100);

    try std.testing.expect(picker.active);
    try std.testing.expectEqual(@as(usize, 0), app.submitted_prompt_count);
    try std.testing.expectEqual(session_catalog.ResumeFailure.unavailable, picker.selection_failure.?);
    try std.testing.expect(std.mem.find(u8, app.transcript.items, "unable to resume") == null);
}

test "a resume refused for a changed or removed custom connection says which" {
    try std.testing.expectEqual(session_catalog.ResumeFailure.connection_changed, classifyResumeFailure(error.ConfiguredProviderChanged));
    try std.testing.expectEqual(session_catalog.ResumeFailure.connection_removed, classifyResumeFailure(error.ConfiguredProviderRemoved));
    try std.testing.expectEqual(session_catalog.ResumeFailure.unavailable, classifyResumeFailure(error.UnknownConfiguredProvider));
}

test "app_input_runtime reports resume failure after picker transition" {
    const alloc = std.testing.allocator;
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    const picker = &app.agent().session_persistence.session_picker;
    picker.active = true;
    picker.load_state = .ready;
    try picker.summaries.append(alloc, .{
        .id = try alloc.dupe(u8, "broken-session"),
        .created_at_ms = 0,
        .updated_at_ms = 0,
        .conversation_language = session_runtime.ConversationLanguage.literal("en"),
        .history_len = 1,
    });
    app.resume_selected_closes_picker = true;
    app.resume_selected_error = error.SessionCommitBoundaryUnavailable;

    try Runtime(RoutingFakeApp).handleByte(&app, '\r', RoutingFakeApp.input_byte_limit, 100);

    try std.testing.expect(!picker.active);
    try std.testing.expectEqual(@as(usize, 1), app.notice_write_count);
    try std.testing.expectEqualStrings("Unable to resume selected session.", app.notice_body.items);
    try std.testing.expect(std.mem.find(u8, app.transcript.items, "SessionCommitBoundaryUnavailable") == null);
}

test "app_input_runtime Enter loads the next session page from the catalog action" {
    const alloc = std.testing.allocator;
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    const picker = &app.agent().session_persistence.session_picker;
    picker.active = true;
    picker.load_state = .ready;
    picker.has_more = true;
    for (0..2) |index| try appendRoutingSessionPickerSummary(alloc, picker, index);
    picker.selected = picker.filteredItemCount();

    try Runtime(RoutingFakeApp).handleByte(&app, '\r', RoutingFakeApp.input_byte_limit, 100);

    try std.testing.expectEqual(@as(usize, 1), app.load_more_session_count);
    try std.testing.expectEqual(@as(usize, 0), app.resume_selected_count);
    try std.testing.expectEqual(@as(usize, 0), app.submitted_prompt_count);
    try std.testing.expect(picker.active);
}

test "app_input_runtime Enter consumes an empty session catalog result" {
    const alloc = std.testing.allocator;
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    const picker = &app.agent().session_persistence.session_picker;
    picker.active = true;
    picker.load_state = .ready;
    try appendRoutingSessionPickerSummary(alloc, picker, 0);
    picker.setQuery("missing");

    try Runtime(RoutingFakeApp).handleByte(&app, '\r', RoutingFakeApp.input_byte_limit, 100);

    try std.testing.expectEqual(@as(usize, 0), app.resume_selected_count);
    try std.testing.expect(picker.active);
    try std.testing.expectEqual(@as(usize, 0), app.submitted_prompt_count);
}

test "app_input_runtime approval escape arrows move choices directly" {
    const alloc = std.testing.allocator;
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    try std.testing.expect(try app.agent().approval_prompt.syncRequest(alloc, .{ .label = "shell.run npm test" }));

    app.agent().approval_prompt.decision.choice_index = 1;
    try Runtime(RoutingFakeApp).routeApprovalEscapeAction(&app, (&app).agent(), .cursor_up, null);
    try std.testing.expectEqual(@as(u8, 0), app.agent().approval_prompt.decision.choice_index);
    try std.testing.expectEqual(@as(usize, 0), app.approval_screen.document_scroll_rows);
    try std.testing.expect(app.shell.render_requests.hasReason(.modal));

    app.shell.render_requests.clearReason(.modal);
    app.agent().approval_prompt.decision.choice_index = 1;
    try Runtime(RoutingFakeApp).routeApprovalEscapeAction(&app, (&app).agent(), .cursor_left, null);
    try std.testing.expectEqual(@as(u8, 0), app.agent().approval_prompt.decision.choice_index);
    try std.testing.expect(app.shell.render_requests.hasReason(.modal));

    app.shell.render_requests.clearReason(.modal);
    app.agent().approval_prompt.decision.choice_index = 1;
    try Runtime(RoutingFakeApp).routeApprovalEscapeAction(&app, (&app).agent(), .cursor_down, null);
    try std.testing.expectEqual(@as(u8, 2), app.agent().approval_prompt.decision.choice_index);
    try std.testing.expectEqual(@as(usize, 0), app.approval_screen.document_scroll_rows);
    try std.testing.expect(app.shell.render_requests.hasReason(.modal));

    app.shell.render_requests.clearReason(.modal);
    app.agent().approval_prompt.decision.choice_index = 1;
    try Runtime(RoutingFakeApp).routeApprovalEscapeAction(&app, (&app).agent(), .cursor_right, null);
    try std.testing.expectEqual(@as(u8, 2), app.agent().approval_prompt.decision.choice_index);
    try std.testing.expect(app.shell.render_requests.hasReason(.modal));
}

test "app_input_runtime approval amendment arrows edit the selected draft" {
    const alloc = std.testing.allocator;
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    try std.testing.expect(try app.agent().approval_prompt.syncRequest(alloc, .{
        .label = "shell.run npm test",
    }));
    try Runtime(RoutingFakeApp).handleByte(&app, '\t', RoutingFakeApp.input_byte_limit, 100);
    try Runtime(RoutingFakeApp).handleByte(&app, 'a', RoutingFakeApp.input_byte_limit, 100);
    try Runtime(RoutingFakeApp).handleByte(&app, 'b', RoutingFakeApp.input_byte_limit, 100);
    try Runtime(RoutingFakeApp).handleByte(&app, 'c', RoutingFakeApp.input_byte_limit, 100);

    try Runtime(RoutingFakeApp).routeApprovalEscapeAction(&app, (&app).agent(), .cursor_left, null);
    try std.testing.expectEqual(@as(usize, 3), app.agent().approval_prompt.draftCursorForChoice(0));
    try Runtime(RoutingFakeApp).routeApprovalEscapeAction(&app, (&app).agent(), .cursor_left, .cursor_left);
    try std.testing.expectEqual(@as(u8, 0), app.agent().approval_prompt.decision.choice_index);
    try std.testing.expect(app.agent().approval_prompt.isAmending());
    try std.testing.expectEqual(@as(usize, 2), app.agent().approval_prompt.draftCursorForChoice(0));
}

test "app_input_runtime routes approval amendment home end delete and word movement" {
    const alloc = std.testing.allocator;
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    try std.testing.expect(try app.agent().approval_prompt.syncRequest(alloc, .{
        .label = "shell.run npm test",
    }));
    try Runtime(RoutingFakeApp).handleByte(&app, '\t', RoutingFakeApp.input_byte_limit, 100);
    for ("alpha beta") |byte| try Runtime(RoutingFakeApp).handleByte(&app, byte, RoutingFakeApp.input_byte_limit, 100);

    try Runtime(RoutingFakeApp).routeApprovalEscapeAction(&app, (&app).agent(), .home, .cursor_home);
    try std.testing.expectEqual(@as(usize, 0), app.agent().approval_prompt.draftCursorForChoice(0));
    try Runtime(RoutingFakeApp).routeApprovalEscapeAction(&app, (&app).agent(), .word_right, .cursor_word_right);
    try std.testing.expectEqual(@as(usize, "alpha".len), app.agent().approval_prompt.draftCursorForChoice(0));
    try Runtime(RoutingFakeApp).routeApprovalEscapeAction(&app, (&app).agent(), .delete_next, .delete_next);
    try std.testing.expectEqualStrings("alphabeta", app.agent().approval_prompt.decision.selectedDraft());
    try Runtime(RoutingFakeApp).routeApprovalEscapeAction(&app, (&app).agent(), .end, .cursor_end);
    try std.testing.expectEqual(app.agent().approval_prompt.decision.selectedDraft().len, app.agent().approval_prompt.draftCursorForChoice(0));
}

test "app_input_runtime routes focused editor aliases into approval amendment only" {
    const alloc = std.testing.allocator;
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    try app.input_runtime.edit_state.input.appendSlice(alloc, "hidden composer");
    app.input_runtime.edit_state.cursor = app.input_runtime.edit_state.input.items.len;
    try std.testing.expect(try app.agent().approval_prompt.syncRequest(alloc, .{
        .label = "shell.run npm test",
    }));

    try Runtime(RoutingFakeApp).handleByte(&app, '\t', RoutingFakeApp.input_byte_limit, 100);
    try feedRoutingBytes(&app, "alpha beta gamma");

    try Runtime(RoutingFakeApp).handleByte(&app, 1, RoutingFakeApp.input_byte_limit, 100);
    try std.testing.expectEqual(@as(usize, 0), app.agent().approval_prompt.draftCursorForChoice(0));
    try Runtime(RoutingFakeApp).handleByte(&app, 5, RoutingFakeApp.input_byte_limit, 100);
    try std.testing.expectEqual(app.agent().approval_prompt.decision.selectedDraft().len, app.agent().approval_prompt.draftCursorForChoice(0));
    try Runtime(RoutingFakeApp).handleByte(&app, 2, RoutingFakeApp.input_byte_limit, 100);
    try std.testing.expectEqual(app.agent().approval_prompt.decision.selectedDraft().len - 1, app.agent().approval_prompt.draftCursorForChoice(0));
    try Runtime(RoutingFakeApp).handleByte(&app, 6, RoutingFakeApp.input_byte_limit, 100);
    try std.testing.expectEqual(app.agent().approval_prompt.decision.selectedDraft().len, app.agent().approval_prompt.draftCursorForChoice(0));

    try Runtime(RoutingFakeApp).handleByte(&app, 23, RoutingFakeApp.input_byte_limit, 100);
    try std.testing.expectEqualStrings("alpha beta ", app.agent().approval_prompt.decision.selectedDraft());
    try Runtime(RoutingFakeApp).handleByte(&app, 21, RoutingFakeApp.input_byte_limit, 100);
    try std.testing.expectEqualStrings("", app.agent().approval_prompt.decision.selectedDraft());

    try feedRoutingBytes(&app, "alpha beta");
    try Runtime(RoutingFakeApp).handleByte(&app, 1, RoutingFakeApp.input_byte_limit, 100);
    try feedRoutingBytes(&app, "\x1bd");
    try std.testing.expectEqualStrings("beta", app.agent().approval_prompt.decision.selectedDraft());
    try Runtime(RoutingFakeApp).handleByte(&app, 5, RoutingFakeApp.input_byte_limit, 100);
    try feedRoutingBytes(&app, "\x1b\x7f");
    try std.testing.expectEqualStrings("", app.agent().approval_prompt.decision.selectedDraft());

    try feedRoutingBytes(&app, "left right");
    try Runtime(RoutingFakeApp).handleByte(&app, 1, RoutingFakeApp.input_byte_limit, 100);
    try Runtime(RoutingFakeApp).handleByte(&app, 6, RoutingFakeApp.input_byte_limit, 100);
    try Runtime(RoutingFakeApp).handleByte(&app, 11, RoutingFakeApp.input_byte_limit, 100);
    try std.testing.expectEqualStrings("l", app.agent().approval_prompt.decision.selectedDraft());
    try std.testing.expectEqualStrings("hidden composer", app.input_runtime.edit_state.input.items);
    try std.testing.expect(app.shell.render_requests.hasReason(.modal));
}

test "app_input_runtime approval wheel scrolls only a committed overflowing file document" {
    const alloc = std.testing.allocator;
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    try std.testing.expect(try app.agent().approval_prompt.syncRequest(
        alloc,
        routingFileApprovalRequest(41),
    ));

    app.approval_screen.recordScreenCommit(41, .{
        .request_id = 41,
        .rows = 24,
        .cols = 80,
        .file_identity_visible = true,
        .all_decision_controls_visible = true,
        .changed_or_notice_visible = true,
        .document_scrollable = true,
    });
    app.approval_screen.document_scroll_rows = 3;
    try Runtime(RoutingFakeApp).routeApprovalEscapeAction(
        &app,
        (&app).agent(),
        .{ .mouse_wheel = .up },
        null,
    );
    try std.testing.expectEqual(@as(usize, 6), app.approval_screen.document_scroll_rows);
    try std.testing.expect(app.shell.render_requests.hasReason(.modal));

    app.shell.render_requests.clearReason(.modal);
    app.approval_screen.recordScreenCommit(41, .{
        .request_id = 41,
        .rows = 24,
        .cols = 80,
        .file_identity_visible = true,
        .all_decision_controls_visible = true,
        .changed_or_notice_visible = true,
        .document_scrollable = false,
    });
    try Runtime(RoutingFakeApp).routeApprovalEscapeAction(
        &app,
        (&app).agent(),
        .{ .mouse_wheel = .down },
        null,
    );
    try std.testing.expectEqual(@as(usize, 6), app.approval_screen.document_scroll_rows);
    try std.testing.expect(!app.shell.render_requests.hasReason(.modal));
}

test "app_input_runtime submits raw model command when picker has no selection" {
    const alloc = std.testing.allocator;
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();

    try feedRoutingBytes(&app, "/model custom/provider-model\r");

    try std.testing.expect(app.last_command != null);
    try std.testing.expectEqualStrings("/model custom/provider-model", app.last_command.?);
    try std.testing.expectEqualStrings("", app.input_runtime.edit_state.input.items);
}

test "explicit model selection parser accepts complete picker syntax" {
    const selection = switch (parseExplicitModelSelection(
        "/model anthropic/claude-opus-4.7 auto normal",
    )) {
        .selection => |selection| selection,
        else => return error.TestExpectedEqual,
    };

    try std.testing.expectEqualStrings(
        "anthropic/claude-opus-4.7",
        selection.model,
    );
    try std.testing.expectEqual(types.ReasoningEffort.auto, selection.effort);
    try std.testing.expect(!selection.fast_mode);
    try std.testing.expect(!selection.ultrafast_mode);
    try std.testing.expect(selection.has_fast_mode_token);
}

test "explicit model selection parser reads only the lowercase command the router runs" {
    const Tag = std.meta.Tag(ExplicitModelSelectionParse);
    for ([_][]const u8{ "/MODEL acme/thinker high", "/Model acme/thinker high fast", "  /mODEL acme/thinker auto normal" }) |input| {
        try std.testing.expectEqual(Tag.none, std.meta.activeTag(parseExplicitModelSelection(input)));
    }
    try std.testing.expectEqual(Tag.selection, std.meta.activeTag(parseExplicitModelSelection("/model acme/thinker high")));
}

test "explicit model selection semantic validation uses resolved capabilities" {
    const high_efforts = [_]types.ReasoningEffort{types.ReasoningEffort.literal("high")};
    const xhigh_efforts = [_]types.ReasoningEffort{types.ReasoningEffort.literal("xhigh")};
    const unsupported_fast = switch (parseExplicitModelSelection(
        "/model anthropic/claude-sonnet-4.6 auto normal",
    )) {
        .selection => |selection| selection,
        else => return error.TestExpectedEqual,
    };
    try std.testing.expect(validateExplicitModelSelection(
        unsupported_fast,
        model_capabilities.capabilitiesForModel(unsupported_fast.model),
    ) == .invalid);

    const gateway_reasoning_only = switch (parseExplicitModelSelection(
        "/model provider/new-reasoning-model high",
    )) {
        .selection => |selection| selection,
        else => return error.TestExpectedEqual,
    };
    try std.testing.expect(validateExplicitModelSelection(
        gateway_reasoning_only,
        model_capabilities.resolveCapabilities(gateway_reasoning_only.model, .{ .reasoning_efforts = .fromSlice(&high_efforts) }),
    ) != .invalid);

    const unsupported_portable = switch (parseExplicitModelSelection(
        "/model provider/new-reasoning-model max",
    )) {
        .selection => |selection| selection,
        else => return error.TestExpectedEqual,
    };
    try std.testing.expect(validateExplicitModelSelection(
        unsupported_portable,
        model_capabilities.resolveCapabilities(unsupported_portable.model, .{ .reasoning_efforts = .fromSlice(&high_efforts) }),
    ) == .invalid);

    const verified = switch (parseExplicitModelSelection(
        "/model anthropic/claude-opus-4.8 xhigh fast",
    )) {
        .selection => |selection| selection,
        else => return error.TestExpectedEqual,
    };
    try std.testing.expect(validateExplicitModelSelection(
        verified,
        model_capabilities.resolveCapabilities(verified.model, .{
            .reasoning_efforts = .fromSlice(&xhigh_efforts),
            .supports_fast_mode = true,
        }),
    ) != .invalid);

    const ultrafast = switch (parseExplicitModelSelection(
        "/model provider/astra high ultrafast",
    )) {
        .selection => |selection| selection,
        else => return error.TestExpectedEqual,
    };
    try std.testing.expect(ultrafast.ultrafast_mode);
    try std.testing.expect(validateExplicitModelSelection(
        ultrafast,
        model_capabilities.resolveCapabilities(ultrafast.model, .{
            .reasoning_efforts = .fromSlice(&high_efforts),
            .supports_ultrafast_mode = true,
        }),
    ) != .invalid);
}

test "model picker spaces do not commit before enter" {
    const alloc = std.testing.allocator;
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    try app.input_runtime.textReplacementState().replace(
        alloc,
        "/model anthropic/claude-sonnet-4.6 auto",
    );
    try app.input_runtime.picker.beginModelPickerFlow(
        alloc,
        "anthropic/claude-sonnet-4.6",
        0,
        false,
        false,
        .effort,
    );

    try std.testing.expect(
        !try Runtime(RoutingFakeApp).advanceModelPickerOnSpace(&app, (&app).agent()),
    );
    try std.testing.expectEqualStrings(
        "/model anthropic/claude-sonnet-4.6 auto",
        app.input_runtime.edit_state.input.items,
    );
}

test "model picker space from effort reads the picked model's capabilities once" {
    const alloc = std.testing.allocator;
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    const efforts = [_]types.ReasoningEffort{types.ReasoningEffort.literal("high")};
    app.setGatewayControls("anthropic/claude-sonnet-4.6", &efforts, false);

    try app.input_runtime.textReplacementState().replace(
        alloc,
        "/model anthropic/claude-sonnet-4.6 high",
    );
    try app.input_runtime.picker.beginModelPickerFlow(
        alloc,
        "anthropic/claude-sonnet-4.6",
        0,
        false,
        false,
        .effort,
    );
    app.capability_reads = 0;

    // The model has no speed stage, so the space does not open one.
    try std.testing.expect(!try input_completion_runtime.CompletionRuntime(RoutingFakeApp).advanceModelPickerOnSpace(&app, (&app).agent()));
    try std.testing.expectEqual(@as(usize, 1), app.capability_reads);
}

test "model picker submit from effort reads the picked model's capabilities once" {
    const alloc = std.testing.allocator;
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    const efforts = [_]types.ReasoningEffort{types.ReasoningEffort.literal("high")};
    app.setGatewayControls("anthropic/claude-sonnet-4.6", &efforts, false);

    try app.input_runtime.textReplacementState().replace(
        alloc,
        "/model anthropic/claude-sonnet-4.6 high",
    );
    try app.input_runtime.picker.beginModelPickerFlow(
        alloc,
        "anthropic/claude-sonnet-4.6",
        0,
        false,
        false,
        .effort,
    );
    app.capability_reads = 0;

    try std.testing.expect(try input_completion_runtime.CompletionRuntime(RoutingFakeApp).submitModelPicker(&app, (&app).agent()));
    try std.testing.expectEqual(@as(usize, 1), app.capability_reads);
}

test "model picker submit from speed reads the picked model's capabilities once" {
    const alloc = std.testing.allocator;
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    const efforts = [_]types.ReasoningEffort{types.ReasoningEffort.literal("high")};
    app.setGatewayControls("anthropic/claude-opus-4.7", &efforts, true);

    try app.input_runtime.textReplacementState().replace(
        alloc,
        "/model anthropic/claude-opus-4.7 auto ",
    );
    try app.input_runtime.picker.beginModelPickerFlow(
        alloc,
        "anthropic/claude-opus-4.7",
        0,
        false,
        false,
        .fast,
    );
    app.capability_reads = 0;

    try std.testing.expect(try input_completion_runtime.CompletionRuntime(RoutingFakeApp).submitModelPicker(&app, (&app).agent()));
    try std.testing.expectEqual(@as(usize, 1), app.capability_reads);
}

test "model picker typed explicit selection reads the picked model's capabilities once" {
    const alloc = std.testing.allocator;
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    const efforts = [_]types.ReasoningEffort{types.ReasoningEffort.literal("high")};
    app.setGatewayControls("anthropic/claude-opus-4.7", &efforts, true);

    try app.input_runtime.textReplacementState().replace(
        alloc,
        "/model anthropic/claude-opus-4.7 high",
    );
    app.capability_reads = 0;

    try Runtime(RoutingFakeApp).handleByte(&app, '\r', RoutingFakeApp.input_byte_limit, 100);
    try std.testing.expectEqual(@as(usize, 1), app.capability_reads);
}

test "model picker pick of a model with no levels and no speed reads its capabilities once" {
    const alloc = std.testing.allocator;
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    app.setGatewayControls("acme/plain-1", &.{}, false);
    app.capability_reads = 0;

    // With no effort or speed stage to open, the pick applies at once.
    try input_completion_runtime.CompletionRuntime(RoutingFakeApp).beginExactModelSelection(&app, (&app).agent(), "acme/plain-1");
    try std.testing.expectEqualStrings("acme/plain-1", app.selected_model.items);
    try std.testing.expectEqual(@as(usize, 1), app.capability_reads);
}

test "a model preset shortcut reads the preset model's capabilities once" {
    const alloc = std.testing.allocator;
    const model_catalog = @import("../gateway/model_catalog.zig");
    const credentials = @import("../auth/credentials.zig");
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    const high = types.ReasoningEffort.literal("high");
    const efforts = [_]types.ReasoningEffort{high};
    app.setGatewayControls("acme/preset-1", &efforts, false);
    // The preset's model must be in the catalog for the preset to apply.
    var entries: std.ArrayList(model_catalog.ModelCatalogEntry) = .empty;
    errdefer model_catalog.freeModelCatalog(alloc, &entries);
    try entries.append(alloc, .{
        .id = try alloc.dupe(u8, "acme/preset-1"),
        .name = try alloc.dupe(u8, "Preset One"),
        .model_type = try alloc.dupe(u8, "language"),
    });
    app.model_cache.adoptOwnedCatalog(credentials.catalogAccessForCredential(.ai_gateway_api_key, "gw-key", null), &entries, false, .gateway);

    const model = "acme/preset-1";
    var preset: shortcut_rules.Preset = .{
        .provider = .gateway,
        .model_bytes = undefined,
        .model_len = model.len,
        .effort = high,
        .fast_mode = false,
    };
    @memcpy(preset.model_bytes[0..model.len], model);
    app.capability_reads = 0;

    try personal_shortcut_runtime.Runtime(RoutingFakeApp).applyPreset(&app, (&app).agent(), &preset);
    try std.testing.expectEqualStrings(model, app.selected_model.items);
    try std.testing.expectEqual(@as(usize, 1), app.capability_reads);
}

test "model picker enter commits normal speed from the speed stage" {
    const alloc = std.testing.allocator;
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    const efforts = [_]types.ReasoningEffort{types.ReasoningEffort.literal("high")};
    app.setGatewayControls("anthropic/claude-opus-4.7", &efforts, true);

    try app.input_runtime.textReplacementState().replace(
        alloc,
        "/model anthropic/claude-opus-4.7 auto ",
    );
    try app.input_runtime.picker.beginModelPickerFlow(
        alloc,
        "anthropic/claude-opus-4.7",
        0,
        false,
        false,
        .fast,
    );

    try Runtime(RoutingFakeApp).handleByte(&app, '\r', RoutingFakeApp.input_byte_limit, 100);

    try std.testing.expectEqual(@as(usize, 1), app.preference_commit_count);
    try std.testing.expectEqualStrings(
        "anthropic/claude-opus-4.7",
        app.selected_model.items,
    );
    try std.testing.expectEqualStrings(
        "anthropic/claude-opus-4.7",
        app.last_preference_model.items,
    );
    try std.testing.expectEqual(types.ReasoningEffort.auto, app.agent().effort);
    try std.testing.expectEqual(types.ReasoningEffort.auto, app.last_preference_effort.?);
    try std.testing.expect(!app.fast_mode);
    try std.testing.expectEqual(false, app.last_preference_fast_mode.?);
    try std.testing.expectEqualStrings("", app.input_runtime.edit_state.input.items);
    try std.testing.expectEqualStrings(
        "Switched to anthropic/claude-opus-4.7 (effort: default, speed: normal)",
        app.notice_body.items,
    );
    try std.testing.expect(std.mem.find(u8, app.transcript.items, "Invalid /model selection") == null);
}

test "active stream Enter commits a complete model choice for the next turn" {
    const alloc = std.testing.allocator;
    const model = "openai/gpt-5";
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    const efforts = [_]types.ReasoningEffort{types.ReasoningEffort.literal("high")};
    app.setGatewayControls(model, &efforts, false);

    try app.input_runtime.textReplacementState().replace(alloc, "/model " ++ model ++ " auto");
    try app.input_runtime.picker.beginModelPickerFlow(
        alloc,
        model,
        0,
        false,
        false,
        .effort,
    );
    app.agent().stream.active = true;

    try Runtime(RoutingFakeApp).handleByte(&app, '\r', RoutingFakeApp.input_byte_limit, 100);

    try std.testing.expect(app.agent().stream.active);
    try std.testing.expectEqual(@as(usize, 1), app.preference_commit_count);
    try std.testing.expectEqualStrings(model, app.selected_model.items);
    try std.testing.expectEqualStrings(model, app.last_preference_model.items);
    try std.testing.expectEqual(types.ReasoningEffort.auto, app.agent().effort);
    try std.testing.expectEqual(types.ReasoningEffort.auto, app.last_preference_effort.?);
    try std.testing.expectEqual(false, app.last_preference_fast_mode.?);
    try std.testing.expectEqualStrings("", app.input_runtime.edit_state.input.items);
    try std.testing.expectEqual(@as(usize, 0), app.submitted_prompt_count);
    try std.testing.expectEqualStrings(
        "Next turn will use " ++ model ++ " (effort: default, speed: normal)",
        app.notice_body.items,
    );
}

test "active stream Enter selects the visible model choice" {
    const alloc = std.testing.allocator;
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    const model = "provider/plain-model";
    app.model_completion_values = &.{model};

    try app.input_runtime.textReplacementState().replace(alloc, "/model provider/plain");
    app.agent().stream.active = true;

    try Runtime(RoutingFakeApp).handleByte(&app, '\r', RoutingFakeApp.input_byte_limit, 100);

    try std.testing.expect(app.agent().stream.active);
    try std.testing.expectEqual(@as(usize, 1), app.preference_commit_count);
    try std.testing.expectEqualStrings(model, app.selected_model.items);
    try std.testing.expectEqualStrings("", app.input_runtime.edit_state.input.items);
    try std.testing.expectEqualStrings(
        "Next turn will use " ++ model ++ " (effort: default, speed: normal)",
        app.notice_body.items,
    );
    try std.testing.expectEqual(@as(usize, 0), app.submitted_prompt_count);
}

test "app_input_runtime staged model picker Enter ignores hidden slash skill matches" {
    const alloc = std.testing.allocator;
    const skills = [_]skill_runtime.Skill{.{
        .name = "model-helper",
        .description = "model helper",
        .path = "/tmp/model-helper/SKILL.md",
        .source = .global_fx,
    }};
    const completions = [_][]const u8{"xai/grok-build-0.1"};

    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    app.skills.items = @constCast(&skills);
    app.model_completion_values = &completions;
    try app.input_runtime.textReplacementState().replace(alloc, "/model");

    try Runtime(RoutingFakeApp).handleByte(&app, '\t', RoutingFakeApp.input_byte_limit, 100);
    try std.testing.expectEqualStrings("/model ", app.input_runtime.edit_state.input.items);

    try Runtime(RoutingFakeApp).handleByte(&app, '\r', RoutingFakeApp.input_byte_limit, 100);

    try std.testing.expectEqual(@as(usize, 1), app.preference_commit_count);
    try std.testing.expectEqualStrings("xai/grok-build-0.1", app.selected_model.items);
    try std.testing.expectEqualStrings("xai/grok-build-0.1", app.last_preference_model.items);
    try std.testing.expectEqualStrings("", app.input_runtime.edit_state.input.items);
    try std.testing.expectEqual(@as(usize, 0), app.input_runtime.entities.skill_tokens.items.len);
    try std.testing.expectEqual(@as(usize, 0), app.submitted_prompt_count);
    try std.testing.expect(std.mem.find(u8, app.transcript.items, "Invalid /model selection") == null);
}

test "app_input_runtime Tab on bare model opens the staged picker" {
    const alloc = std.testing.allocator;
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    app.model_completion_values = &.{"openai/gpt-5"};
    try app.input_runtime.textReplacementState().replace(alloc, "/model");

    try Runtime(RoutingFakeApp).handleByte(&app, '\t', RoutingFakeApp.input_byte_limit, 100);

    try std.testing.expectEqualStrings("/model ", app.input_runtime.edit_state.input.items);
    try std.testing.expect(app.input_runtime.picker.activeModelPickerQuery(&app.input_runtime.edit_state) != null);
    try std.testing.expect(!app.model_cache.menu.active);
}

test "app_input_runtime Enter on bare model opens the browse catalog" {
    const alloc = std.testing.allocator;
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    try app.input_runtime.textReplacementState().replace(alloc, "/model");

    try Runtime(RoutingFakeApp).handleByte(&app, '\r', RoutingFakeApp.input_byte_limit, 100);

    try std.testing.expect(app.model_cache.menu.active);
    try std.testing.expectEqualStrings("", app.input_runtime.edit_state.input.items);
    try std.testing.expect(app.input_runtime.picker.activeModelPickerQuery(&app.input_runtime.edit_state) == null);
}

test "app_input_runtime Enter on selected model slash completion opens browse on first try" {
    const alloc = std.testing.allocator;
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    try app.input_runtime.textReplacementState().replace(alloc, "/mode");

    try Runtime(RoutingFakeApp).handleByte(&app, '\r', RoutingFakeApp.input_byte_limit, 100);

    try std.testing.expect(app.model_cache.menu.active);
    try std.testing.expectEqualStrings("", app.input_runtime.edit_state.input.items);
    try std.testing.expectEqual(@as(usize, 0), app.transcript.items.len);
}

test "app_input_runtime bare model Tab opens on current scrolled selection before staging effort" {
    const alloc = std.testing.allocator;
    const current_model = "anthropic/claude-opus-4.8";
    const completions = [_][]const u8{
        "provider/model-0",
        "provider/model-1",
        "provider/model-2",
        "provider/model-3",
        "provider/model-4",
        "provider/model-5",
        current_model,
    };

    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    const efforts = [_]types.ReasoningEffort{types.ReasoningEffort.literal("high")};
    app.setGatewayControls(current_model, &efforts, true);
    app.model_completion_values = &completions;
    app.selected_model.clearRetainingCapacity();
    try app.selected_model.appendSlice(alloc, current_model);
    app.agent().effort = types.ReasoningEffort.literal("high");
    app.fast_mode = false;
    try app.input_runtime.textReplacementState().replace(alloc, "/model");

    try Runtime(RoutingFakeApp).handleByte(&app, '\t', RoutingFakeApp.input_byte_limit, 100);

    try std.testing.expectEqualStrings("/model ", app.input_runtime.edit_state.input.items);
    var projected: [32][]const u8 = undefined;
    const projected_count = input_completion_runtime.CompletionRuntime(RoutingFakeApp).modelPickerCompletions(&app, "", &projected);
    const projected_index = input_completion_runtime.CompletionRuntime(RoutingFakeApp).modelPickerIndex(&app, projected[0..projected_count]);
    try std.testing.expectEqual(@as(usize, 6), projected_index);
    try std.testing.expectEqual(@as(usize, 1), input_completion_runtime.CompletionRuntime(RoutingFakeApp).modelPickerWindowStart(&app, projected_count, projected_index));
    try std.testing.expectEqualStrings(current_model, app.selected_model.items);
    try std.testing.expectEqual(types.ReasoningEffort.literal("high"), app.agent().effort);
    try std.testing.expect(!app.fast_mode);
    try std.testing.expectEqual(@as(usize, 0), app.preference_commit_count);
    try std.testing.expect(!app.input_runtime.picker.hasPendingModelPickerSelection());

    try Runtime(RoutingFakeApp).handleByte(&app, '\r', RoutingFakeApp.input_byte_limit, 100);

    try std.testing.expectEqual(ModelPickerStage.effort, app.input_runtime.picker.model_picker_stage);
    try std.testing.expectEqualStrings(current_model, app.input_runtime.picker.model_picker_pending_model.items);
    // The effort stage lands on the level the model runs at for the
    // session's effort, so Enter keeps it.
    try std.testing.expectEqual(
        1,
        app.input_runtime.picker.model_picker_effort_index,
    );
    try std.testing.expect(app.input_runtime.picker.selectedModelPickerFast());
    try std.testing.expectEqualStrings(current_model, app.selected_model.items);
    try std.testing.expectEqual(types.ReasoningEffort.literal("high"), app.agent().effort);
    try std.testing.expect(!app.fast_mode);
    try std.testing.expectEqual(@as(usize, 0), app.preference_commit_count);
}

test "app_input_runtime bare model Tab keeps current selection across catalog readiness" {
    const alloc = std.testing.allocator;
    const current_model = "anthropic/claude-opus-4.8";
    const completions = [_][]const u8{
        "provider/model-0",
        current_model,
    };

    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    const efforts = [_]types.ReasoningEffort{types.ReasoningEffort.literal("high")};
    app.setGatewayControls(current_model, &efforts, false);
    app.model_completion_values = &completions;
    app.model_cache_loading = true;
    app.selected_model.clearRetainingCapacity();
    try app.selected_model.appendSlice(alloc, current_model);
    try app.input_runtime.textReplacementState().replace(alloc, "/model");

    try Runtime(RoutingFakeApp).handleByte(&app, '\t', RoutingFakeApp.input_byte_limit, 100);
    app.model_cache_loading = false;
    try Runtime(RoutingFakeApp).handleByte(&app, '\r', RoutingFakeApp.input_byte_limit, 100);

    try std.testing.expectEqualStrings(current_model, app.input_runtime.picker.model_picker_pending_model.items);
    try std.testing.expectEqual(@as(usize, 0), app.preference_commit_count);
}

test "app_input_runtime bare model Tab keeps current selection beyond completion window" {
    const alloc = std.testing.allocator;
    const current_model = "provider/current-model";
    var completions: [33][]const u8 = @splat("provider/current-model-preview");
    completions[completions.len - 1] = current_model;

    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    const efforts = [_]types.ReasoningEffort{types.ReasoningEffort.literal("high")};
    app.setGatewayControls(current_model, &efforts, false);
    app.model_completion_values = &completions;
    app.selected_model.clearRetainingCapacity();
    try app.selected_model.appendSlice(alloc, current_model);
    try app.input_runtime.textReplacementState().replace(alloc, "/model");

    try Runtime(RoutingFakeApp).handleByte(&app, '\t', RoutingFakeApp.input_byte_limit, 100);
    try Runtime(RoutingFakeApp).handleByte(&app, '\r', RoutingFakeApp.input_byte_limit, 100);

    try std.testing.expectEqualStrings(current_model, app.input_runtime.picker.model_picker_pending_model.items);
    try std.testing.expectEqual(@as(usize, 0), app.preference_commit_count);
}

test "app_input_runtime stream model picker opens navigates and selects" {
    const alloc = std.testing.allocator;
    const models = [_][]const u8{
        "provider/first-model",
        "provider/second-model",
    };
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    app.model_completion_values = &models;
    app.agent().stream.active = true;
    try app.input_runtime.textReplacementState().replace(alloc, "/model");

    try Runtime(RoutingFakeApp).handleByte(&app, '\t', RoutingFakeApp.input_byte_limit, 100);
    try Runtime(RoutingFakeApp).routeComposerVertical(&app, (&app).agent(), .down, 1, false, false);
    try Runtime(RoutingFakeApp).handleByte(&app, '\t', RoutingFakeApp.input_byte_limit, 100);
    try Runtime(RoutingFakeApp).handleByte(&app, '\r', RoutingFakeApp.input_byte_limit, 100);

    try std.testing.expect(app.agent().stream.active);
    try std.testing.expectEqual(@as(usize, 1), app.preference_commit_count);
    try std.testing.expectEqualStrings(models[1], app.selected_model.items);
    try std.testing.expectEqualStrings("", app.input_runtime.edit_state.input.items);
    try std.testing.expectEqual(@as(usize, 0), app.submitted_prompt_count);
}

test "app_input_runtime fast-only model opens the Fast stage while streaming" {
    const alloc = std.testing.allocator;
    const model = "provider/fast-only-model";
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    app.setGatewayControls(model, &.{}, true);
    app.model_completion_values = &.{model};
    app.agent().stream.active = true;
    try app.input_runtime.textReplacementState().replace(alloc, "/model provider/fast");

    try Runtime(RoutingFakeApp).handleByte(&app, '\r', RoutingFakeApp.input_byte_limit, 100);

    const query = app.input_runtime.picker.activeModelPickerQuery(&app.input_runtime.edit_state) orelse return error.TestExpectedEqual;
    try std.testing.expectEqual(ModelPickerStage.fast, query.stage);
    try std.testing.expectEqualStrings("", query.query);

    try Runtime(RoutingFakeApp).handleByte(&app, '\r', RoutingFakeApp.input_byte_limit, 100);

    try std.testing.expect(app.agent().stream.active);
    try std.testing.expectEqualStrings(model, app.selected_model.items);
    try std.testing.expect(app.fast_mode);
    try std.testing.expectEqual(@as(usize, 1), app.preference_commit_count);
    try std.testing.expectEqualStrings("Next turn will use " ++ model ++ " (effort: default, speed: fast)", app.notice_body.items);
}

test "app_input_runtime Enter submits a dismissed slash skill query as text" {
    const alloc = std.testing.allocator;
    const skills = [_]skill_runtime.Skill{.{
        .name = "custom-skill",
        .description = "custom skill",
        .path = "/tmp/custom-skill/SKILL.md",
        .source = .global_fx,
    }};

    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    app.skills.items = @constCast(&skills);
    try app.input_runtime.textReplacementState().replace(alloc, "/custom");
    app.input_runtime.picker.dismissInlinePicker(.slash);

    try Runtime(RoutingFakeApp).handleByte(&app, '\r', RoutingFakeApp.input_byte_limit, 100);

    try std.testing.expect(app.last_command == null);
    try std.testing.expectEqual(@as(usize, 1), app.submitted_prompt_count);
    try std.testing.expectEqualStrings(
        "/custom",
        app.submitted_prompt[0..app.submitted_prompt_len],
    );
    try std.testing.expectEqual(@as(usize, 0), app.input_runtime.entities.skill_tokens.items.len);
}

test "app_input_runtime Enter binds a slash skill after multiline whitespace" {
    const alloc = std.testing.allocator;
    const skills = [_]skill_runtime.Skill{.{
        .name = "custom-skill",
        .description = "custom skill",
        .path = "/tmp/custom-skill/SKILL.md",
        .source = .global_fx,
    }};

    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    app.skills.items = @constCast(&skills);
    try app.input_runtime.textReplacementState().replace(alloc, "\n   /custom");

    try Runtime(RoutingFakeApp).handleByte(&app, '\r', RoutingFakeApp.input_byte_limit, 100);

    try std.testing.expectEqualStrings("\n   $custom-skill ", app.input_runtime.edit_state.input.items);
    try std.testing.expectEqual(@as(usize, 1), app.input_runtime.entities.skill_tokens.items.len);
    try std.testing.expectEqualStrings("custom-skill", app.input_runtime.entities.skill_tokens.items[0].name);
    try std.testing.expectEqual(@as(usize, 4), app.input_runtime.entities.skill_tokens.items[0].raw_start);
    try std.testing.expectEqual(@as(usize, 0), app.submitted_prompt_count);
}

test "app_input_runtime retired slash alias no longer shadows a matching skill" {
    const alloc = std.testing.allocator;
    const skills = [_]skill_runtime.Skill{.{
        .name = "input-helper",
        .description = "input helper",
        .path = "/tmp/input-helper/SKILL.md",
        .source = .global_fx,
    }};

    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    app.skills.items = @constCast(&skills);
    try app.input_runtime.textReplacementState().replace(alloc, "/input");

    try Runtime(RoutingFakeApp).handleByte(&app, '\r', RoutingFakeApp.input_byte_limit, 100);

    try std.testing.expect(app.last_command == null);
    try std.testing.expectEqualStrings("$input-helper ", app.input_runtime.edit_state.input.items);
    try std.testing.expectEqual(@as(usize, 1), app.input_runtime.entities.skill_tokens.items.len);
}

fn presentRoutingFilePicker(app: *RoutingFakeApp) void {
    const rt = input_completion_runtime.CompletionRuntime(RoutingFakeApp);
    rt.prepareFilePicker(app, agents.screenAgentOf(app));
    if (rt.filePickerView(app).receipt) |receipt| rt.acknowledgeFilePicker(app, agents.screenAgentOf(app), receipt);
}

test "app_input_runtime file picker replaces only the active query for Tab and Enter" {
    const alloc = std.testing.allocator;
    const completions = [_]file_index.Candidate{.{ .path = "src/main.zig", .kind = .file }};
    const before_suffix = "prefix @mai";
    const input = before_suffix ++ "/suffix";
    const expected = "prefix @src/main.zig /suffix";
    const expected_cursor = "prefix @src/main.zig ".len;

    for ([_]u8{ '\t', '\r' }) |byte| {
        var app = try RoutingFakeApp.init(alloc);
        defer app.deinit();
        app.file_completion_values = &completions;
        try app.input_runtime.textReplacementState().replace(alloc, input);
        app.input_runtime.edit_state.cursor = before_suffix.len;

        presentRoutingFilePicker(&app);
        try Runtime(RoutingFakeApp).handleByte(&app, byte, RoutingFakeApp.input_byte_limit, 100);

        try std.testing.expectEqualStrings(expected, app.input_runtime.edit_state.input.items);
        try std.testing.expectEqual(expected_cursor, app.input_runtime.edit_state.cursor);
        try std.testing.expectEqual(@as(usize, 0), app.submitted_prompt_count);
    }
}

test "app_input_runtime file completion preserves a selected skill binding" {
    const alloc = std.testing.allocator;
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    const completions = [_]file_index.Candidate{.{ .path = "target.txt", .kind = .file }};
    app.file_completion_values = &completions;
    try app.input_runtime.textReplacementState().replace(alloc, "review @tar");
    try app.input_runtime.skillBindingState().bindSkillToken(
        alloc,
        0,
        "review".len,
        "review",
        "/tmp/review/SKILL.md",
        null,
    );
    app.input_runtime.edit_state.cursor = app.input_runtime.edit_state.input.items.len;

    presentRoutingFilePicker(&app);
    try Runtime(RoutingFakeApp).handleByte(&app, '\t', RoutingFakeApp.input_byte_limit, 100);

    try std.testing.expectEqualStrings("$review @target.txt ", app.input_runtime.edit_state.input.items);
    try std.testing.expectEqual(@as(usize, 1), app.input_runtime.entities.skill_tokens.items.len);
    try std.testing.expectEqualStrings("review", app.input_runtime.entities.skill_tokens.items[0].name);
    try std.testing.expectEqualStrings(
        "/tmp/review/SKILL.md",
        app.input_runtime.entities.skill_tokens.items[0].path,
    );
    try std.testing.expectEqual(@as(usize, 0), app.input_runtime.entities.skill_tokens.items[0].raw_start);
    try std.testing.expectEqual(@as(usize, "$review".len), app.input_runtime.entities.skill_tokens.items[0].raw_end);
}

test "app_input_runtime file picker reuses one existing terminator and preserves the tail" {
    const alloc = std.testing.allocator;
    const completions = [_]file_index.Candidate{.{ .path = "src/main.zig", .kind = .file }};
    const prefix = "prefix @mai";
    const cases = [_]struct {
        tail: []const u8,
        expected_tail: []const u8,
    }{
        .{ .tail = "", .expected_tail = " " },
        .{ .tail = "/suffix", .expected_tail = " /suffix" },
        .{ .tail = " suffix", .expected_tail = " suffix" },
        .{ .tail = "\tsuffix", .expected_tail = "\tsuffix" },
        .{ .tail = "\rsuffix", .expected_tail = "\rsuffix" },
        .{ .tail = "\nsuffix", .expected_tail = "\nsuffix" },
        .{ .tail = "  suffix", .expected_tail = "  suffix" },
    };

    for (cases) |case| {
        var app = try RoutingFakeApp.init(alloc);
        defer app.deinit();
        app.file_completion_values = &completions;
        const input = try std.mem.concat(alloc, u8, &.{ prefix, case.tail });
        defer alloc.free(input);
        try app.input_runtime.textReplacementState().replace(alloc, input);
        app.input_runtime.edit_state.cursor = prefix.len;

        presentRoutingFilePicker(&app);
        try Runtime(RoutingFakeApp).handleByte(&app, '\r', RoutingFakeApp.input_byte_limit, 100);

        const expected = try std.mem.concat(alloc, u8, &.{ "prefix @src/main.zig", case.expected_tail });
        defer alloc.free(expected);
        try std.testing.expectEqualStrings(expected, app.input_runtime.edit_state.input.items);
        try std.testing.expectEqual("prefix @src/main.zig".len + 1, app.input_runtime.edit_state.cursor);
        try std.testing.expect(app.input_runtime.picker.activeFilePickerQuery(&app.input_runtime.edit_state) == null);
        try std.testing.expectEqual(@as(usize, 0), app.submitted_prompt_count);
    }
}

test "app_input_runtime opens typed directories with Tab and selects them with Enter" {
    const alloc = std.testing.allocator;
    const completions = [_]file_index.Candidate{.{ .path = "src/nested", .kind = .directory }};
    const cases = [_]struct {
        input: []const u8,
        cursor: usize,
        opened: []const u8,
        opened_cursor: usize,
        selected: []const u8,
        selected_cursor: usize,
    }{
        .{
            .input = "@srcn",
            .cursor = "@srcn".len,
            .opened = "@src/nested/",
            .opened_cursor = "@src/nested/".len,
            .selected = "@src/nested/ ",
            .selected_cursor = "@src/nested/ ".len,
        },
        .{
            .input = "before @srcn tail",
            .cursor = "before @srcn".len,
            .opened = "before @src/nested/ tail",
            .opened_cursor = "before @src/nested/".len,
            .selected = "before @src/nested/ tail",
            .selected_cursor = "before @src/nested/ ".len,
        },
    };

    for ([_]u8{ '\t', '\r' }) |byte| {
        const opens = byte == '\t';
        for (cases) |case| {
            var app = try RoutingFakeApp.init(alloc);
            defer app.deinit();
            app.file_completion_values = &completions;
            app.expected_file_completion_kind = .directory;
            try app.input_runtime.textReplacementState().replace(alloc, case.input);
            app.input_runtime.edit_state.cursor = case.cursor;

            presentRoutingFilePicker(&app);
            try Runtime(RoutingFakeApp).handleByte(&app, byte, RoutingFakeApp.input_byte_limit, 100);

            try std.testing.expectEqualStrings(if (opens) case.opened else case.selected, app.input_runtime.edit_state.input.items);
            try std.testing.expectEqual(if (opens) case.opened_cursor else case.selected_cursor, app.input_runtime.edit_state.cursor);
            try std.testing.expectEqual(file_index.CandidateKind.directory, app.validated_file_completion_kind.?);
            try std.testing.expectEqual(opens, app.input_runtime.picker.activeFilePickerQuery(&app.input_runtime.edit_state) != null);
            try std.testing.expectEqual(@as(usize, 0), app.submitted_prompt_count);
        }
    }
}

test "app_input_runtime counts the directory slash against the input limit" {
    const alloc = std.testing.allocator;
    const completions = [_]file_index.Candidate{.{ .path = "src", .kind = .directory }};
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    app.file_completion_values = &completions;
    try app.input_runtime.textReplacementState().replace(alloc, "@s");

    presentRoutingFilePicker(&app);
    try Runtime(RoutingFakeApp).handleByte(&app, '\t', "@src/".len - 1, 100);

    try std.testing.expectEqualStrings("@s", app.input_runtime.edit_state.input.items);
    try std.testing.expectEqual(@as(usize, 0), app.submitted_prompt_count);
}

test "app_input_runtime quotes whitespace paths only while they are active" {
    const alloc = std.testing.allocator;
    const directory = [_]file_index.Candidate{.{ .path = "space dir", .kind = .directory }};
    const file = [_]file_index.Candidate{.{ .path = "space dir/item.txt", .kind = .file }};
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    app.file_completion_values = &directory;
    try app.input_runtime.textReplacementState().replace(alloc, "@space");

    presentRoutingFilePicker(&app);
    try Runtime(RoutingFakeApp).handleByte(&app, '\t', RoutingFakeApp.input_byte_limit, 100);
    try std.testing.expectEqualStrings("@\"space dir/", app.input_runtime.edit_state.input.items);
    try std.testing.expect(app.input_runtime.picker.activeFilePickerQuery(&app.input_runtime.edit_state) != null);

    app.file_completion_values = &file;
    presentRoutingFilePicker(&app);
    try Runtime(RoutingFakeApp).handleByte(&app, '\t', RoutingFakeApp.input_byte_limit, 100);
    try std.testing.expectEqualStrings("@\"space dir/item.txt\" ", app.input_runtime.edit_state.input.items);
    try std.testing.expect(app.input_runtime.picker.activeFilePickerQuery(&app.input_runtime.edit_state) == null);
}

test "app_input_runtime file completion escapes quotes inside whitespace paths" {
    const alloc = std.testing.allocator;
    const completions = [_]file_index.Candidate{.{ .path = "space\" dir", .kind = .directory }};
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    app.file_completion_values = &completions;
    try app.input_runtime.textReplacementState().replace(alloc, "@space");

    presentRoutingFilePicker(&app);
    try Runtime(RoutingFakeApp).handleByte(&app, '\t', RoutingFakeApp.input_byte_limit, 100);
    try std.testing.expectEqualStrings("@\"space\\\" dir/", app.input_runtime.edit_state.input.items);
}

test "app_input_runtime rejects kind-changed selections and preserves the query" {
    const alloc = std.testing.allocator;
    const cases = [_]file_index.Candidate{
        .{ .path = "file-became-directory", .kind = .file },
        .{ .path = "directory-became-file", .kind = .directory },
    };
    for (cases) |candidate| {
        var app = try RoutingFakeApp.init(alloc);
        defer app.deinit();
        app.file_completion_values = &.{candidate};
        app.expected_file_completion_kind = switch (candidate.kind) {
            .file => .directory,
            .directory => .file,
        };
        try app.input_runtime.textReplacementState().replace(alloc, "@changed");

        presentRoutingFilePicker(&app);
        try Runtime(RoutingFakeApp).handleByte(&app, '\r', RoutingFakeApp.input_byte_limit, 100);

        try std.testing.expectEqualStrings("@changed", app.input_runtime.edit_state.input.items);
        try std.testing.expectEqual(candidate.kind, app.validated_file_completion_kind.?);
        Runtime(RoutingFakeApp).prepareFilePicker(&app, (&app).agent());
        try std.testing.expectEqual(@as(usize, 1), app.file_index_refresh_count);
        try std.testing.expectEqual(@as(usize, 0), app.submitted_prompt_count);
    }
}

test "app_input_runtime consumes file search errors without stale insertion" {
    const alloc = std.testing.allocator;
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    app.file_completion_values = &.{.{ .path = "stale.txt", .kind = .file }};
    app.file_completion_error = error.NoSpaceLeft;
    try app.input_runtime.textReplacementState().replace(alloc, "@stale");

    presentRoutingFilePicker(&app);
    try Runtime(RoutingFakeApp).handleByte(&app, '\r', RoutingFakeApp.input_byte_limit, 100);

    try std.testing.expectEqualStrings("@stale", app.input_runtime.edit_state.input.items);
    try std.testing.expectEqual(@as(usize, 0), app.submitted_prompt_count);
}

test "app_input_runtime file query submits only an acknowledged successful empty result" {
    const alloc = std.testing.allocator;
    const states = [_]struct { loading: bool, failed: bool }{
        .{ .loading = false, .failed = false },
        .{ .loading = true, .failed = false },
        .{ .loading = false, .failed = true },
    };

    for (states) |state| {
        var app = try RoutingFakeApp.init(alloc);
        defer app.deinit();
        app.file_index_loading = state.loading;
        app.file_index_failed = state.failed;
        try app.input_runtime.textReplacementState().replace(alloc, "@not-present");

        presentRoutingFilePicker(&app);
        try Runtime(RoutingFakeApp).handleByte(&app, '\r', RoutingFakeApp.input_byte_limit, 100);

        if (state.loading or state.failed) {
            try std.testing.expectEqualStrings("@not-present", app.input_runtime.edit_state.input.items);
            try std.testing.expectEqual(@as(usize, 0), app.submitted_prompt_count);
        } else {
            try std.testing.expectEqualStrings("", app.input_runtime.edit_state.input.items);
            try std.testing.expectEqual(@as(usize, 1), app.submitted_prompt_count);
            try std.testing.expectEqualStrings("@not-present", app.submitted_prompt[0..app.submitted_prompt_len]);
        }
    }
}

test "app_input_runtime dismissed file query submits as ordinary prompt text" {
    const alloc = std.testing.allocator;
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    try app.input_runtime.textReplacementState().replace(alloc, "@not-present");

    try Runtime(RoutingFakeApp).resolveEscape(&app, (&app).agent(), false, 1);
    presentRoutingFilePicker(&app);
    try Runtime(RoutingFakeApp).handleByte(&app, '\r', RoutingFakeApp.input_byte_limit, 100);

    try std.testing.expectEqual(@as(usize, 1), app.submitted_prompt_count);
    try std.testing.expectEqualStrings("@not-present", app.submitted_prompt[0..app.submitted_prompt_len]);
}

test "app_input_runtime stale file selection is rejected and refreshed" {
    const alloc = std.testing.allocator;
    const completions = [_]file_index.Candidate{.{ .path = "deleted.txt", .kind = .file }};
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    app.file_completion_values = &completions;
    app.file_completion_current = false;
    try app.input_runtime.textReplacementState().replace(alloc, "@deleted");

    presentRoutingFilePicker(&app);
    try Runtime(RoutingFakeApp).handleByte(&app, '\r', RoutingFakeApp.input_byte_limit, 100);

    try std.testing.expectEqualStrings("@deleted", app.input_runtime.edit_state.input.items);
    Runtime(RoutingFakeApp).prepareFilePicker(&app, (&app).agent());
    try std.testing.expectEqual(@as(usize, 1), app.file_index_refresh_count);
    try std.testing.expectEqual(@as(usize, 0), app.submitted_prompt_count);
    try std.testing.expect(app.shell.render_requests.hasReason(.footer));
}

test "app_input_runtime stale explicit selection does not refresh the workspace index" {
    const alloc = std.testing.allocator;
    const completions = [_]file_index.Candidate{.{ .path = "../deleted.txt", .kind = .file }};
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    app.file_completion_values = &completions;
    app.file_completion_current = false;
    app.file_completions_depend_on_index = false;
    try app.input_runtime.textReplacementState().replace(alloc, "@../deleted");

    presentRoutingFilePicker(&app);
    try Runtime(RoutingFakeApp).handleByte(&app, '\r', RoutingFakeApp.input_byte_limit, 100);

    try std.testing.expectEqualStrings("@../deleted", app.input_runtime.edit_state.input.items);
    Runtime(RoutingFakeApp).prepareFilePicker(&app, (&app).agent());
    try std.testing.expectEqual(@as(usize, 0), app.file_index_refresh_count);
}

test "app_input_runtime stale Tab selection requests a footer repaint" {
    const alloc = std.testing.allocator;
    const completions = [_]file_index.Candidate{.{ .path = "deleted.txt", .kind = .file }};
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    app.file_completion_values = &completions;
    app.file_completion_current = false;
    try app.input_runtime.textReplacementState().replace(alloc, "@deleted");

    presentRoutingFilePicker(&app);
    try Runtime(RoutingFakeApp).handleByte(&app, '\t', RoutingFakeApp.input_byte_limit, 100);

    try std.testing.expectEqualStrings("@deleted", app.input_runtime.edit_state.input.items);
    Runtime(RoutingFakeApp).prepareFilePicker(&app, (&app).agent());
    try std.testing.expectEqual(@as(usize, 1), app.file_index_refresh_count);
    try std.testing.expect(app.shell.render_requests.hasReason(.footer));
}

test "app_input_runtime stream file picker navigates and selects without submitting" {
    const alloc = std.testing.allocator;
    const completions = [_]file_index.Candidate{
        .{ .path = "first.txt", .kind = .file },
        .{ .path = "second.txt", .kind = .file },
    };
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    app.file_completion_values = &completions;
    app.agent().stream.active = true;
    try app.input_runtime.textReplacementState().replace(alloc, "@file");

    presentRoutingFilePicker(&app);
    try Runtime(RoutingFakeApp).routeComposerVertical(&app, (&app).agent(), .down, 1, false, false);
    presentRoutingFilePicker(&app);
    try Runtime(RoutingFakeApp).handleByte(&app, '\r', RoutingFakeApp.input_byte_limit, 100);

    try std.testing.expect(app.agent().stream.active);
    try std.testing.expectEqualStrings("@second.txt ", app.input_runtime.edit_state.input.items);
    try std.testing.expectEqual(@as(usize, 0), app.submitted_prompt_count);
}

test "app_input_runtime terminated and unmatched file tokens submit as prompt text" {
    const alloc = std.testing.allocator;

    {
        var app = try RoutingFakeApp.init(alloc);
        defer app.deinit();
        try app.input_runtime.textReplacementState().replace(alloc, "@literal ");
        presentRoutingFilePicker(&app);
        try Runtime(RoutingFakeApp).handleByte(&app, '\r', RoutingFakeApp.input_byte_limit, 100);
        try std.testing.expectEqual(@as(usize, 1), app.submitted_prompt_count);
        try std.testing.expectEqualStrings("@literal ", app.submitted_prompt[0..app.submitted_prompt_len]);
    }

    {
        var app = try RoutingFakeApp.init(alloc);
        defer app.deinit();
        app.agent().stream.active = true;
        try app.input_runtime.textReplacementState().replace(alloc, "@queued");
        try std.testing.expect(Runtime(RoutingFakeApp).nonSlashPickerOwnsEnter(&app, (&app).agent()));
        presentRoutingFilePicker(&app);
        try Runtime(RoutingFakeApp).handleByte(&app, '\r', RoutingFakeApp.input_byte_limit, 100);
        try std.testing.expectEqualStrings("", app.input_runtime.edit_state.input.items);
        try std.testing.expectEqual(@as(usize, 1), app.submitted_prompt_count);
        try std.testing.expectEqualStrings("@queued", app.submitted_prompt[0..app.submitted_prompt_len]);
    }
}

test "app_input_runtime refreshes each file picker episode after startup loading" {
    const alloc = std.testing.allocator;
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();

    for ("@first") |byte| {
        try Runtime(RoutingFakeApp).handleTerminalByte(&app, byte, RoutingFakeApp.input_byte_limit, 100);
    }
    Runtime(RoutingFakeApp).prepareFilePicker(&app, (&app).agent());
    try std.testing.expect(app.input_runtime.picker.file_picker_episode_seen);
    Runtime(RoutingFakeApp).prepareFilePicker(&app, (&app).agent());
    try std.testing.expectEqual(@as(usize, 1), app.file_index_refresh_count);

    try Runtime(RoutingFakeApp).handleTerminalByte(&app, ' ', RoutingFakeApp.input_byte_limit, 100);
    try Runtime(RoutingFakeApp).handleTerminalByte(&app, '@', RoutingFakeApp.input_byte_limit, 100);
    Runtime(RoutingFakeApp).prepareFilePicker(&app, (&app).agent());
    try std.testing.expectEqual(@as(usize, 2), app.file_index_refresh_count);

    for ("second") |byte| {
        try Runtime(RoutingFakeApp).handleTerminalByte(&app, byte, RoutingFakeApp.input_byte_limit, 100);
    }
    Runtime(RoutingFakeApp).prepareFilePicker(&app, (&app).agent());
    try std.testing.expectEqual(@as(usize, 2), app.file_index_refresh_count);

    try Runtime(RoutingFakeApp).handleTerminalByte(&app, ' ', RoutingFakeApp.input_byte_limit, 100);
    try Runtime(RoutingFakeApp).handleTerminalByte(&app, '@', RoutingFakeApp.input_byte_limit, 100);
    Runtime(RoutingFakeApp).prepareFilePicker(&app, (&app).agent());
    try std.testing.expectEqual(@as(usize, 3), app.file_index_refresh_count);
}

test "app_input_runtime preserves exact refresh accounting across one thousand file picker episodes" {
    const alloc = std.testing.allocator;
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();

    for (0..1_000) |episode| {
        try Runtime(RoutingFakeApp).handleTerminalByte(&app, '@', 4_096, 100);
        try std.testing.expect(app.input_runtime.picker.activeFilePickerQuery(&app.input_runtime.edit_state) != null);
        Runtime(RoutingFakeApp).prepareFilePicker(&app, (&app).agent());
        try std.testing.expectEqual(episode + 1, app.file_index_refresh_count);

        try Runtime(RoutingFakeApp).handleTerminalByte(&app, 'x', 4_096, 100);
        Runtime(RoutingFakeApp).prepareFilePicker(&app, (&app).agent());
        try std.testing.expectEqual(episode + 1, app.file_index_refresh_count);
        try Runtime(RoutingFakeApp).handleTerminalByte(&app, ' ', 4_096, 100);
        try std.testing.expect(app.input_runtime.picker.activeFilePickerQuery(&app.input_runtime.edit_state) == null);
    }

    Runtime(RoutingFakeApp).prepareFilePicker(&app, (&app).agent());
    try std.testing.expect(app.input_runtime.picker.file_picker_episode_seen);
    Runtime(RoutingFakeApp).prepareFilePicker(&app, (&app).agent());
    try std.testing.expectEqual(@as(usize, 1_000), app.file_index_refresh_count);
    try std.testing.expectEqual(@as(usize, 3_000), app.input_runtime.edit_state.input.items.len);
}

test "app_input_runtime does not duplicate the startup file index load" {
    const alloc = std.testing.allocator;
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    app.file_index_loading = true;

    for ("@first") |byte| {
        try Runtime(RoutingFakeApp).handleTerminalByte(&app, byte, RoutingFakeApp.input_byte_limit, 100);
    }
    Runtime(RoutingFakeApp).prepareFilePicker(&app, (&app).agent());
    try std.testing.expect(app.input_runtime.picker.file_picker_episode_seen);
    Runtime(RoutingFakeApp).prepareFilePicker(&app, (&app).agent());
    try std.testing.expectEqual(@as(usize, 0), app.file_index_refresh_count);

    app.file_index_loading = false;
    try Runtime(RoutingFakeApp).handleTerminalByte(&app, ' ', RoutingFakeApp.input_byte_limit, 100);
    try Runtime(RoutingFakeApp).handleTerminalByte(&app, '@', RoutingFakeApp.input_byte_limit, 100);
    Runtime(RoutingFakeApp).prepareFilePicker(&app, (&app).agent());
    try std.testing.expectEqual(@as(usize, 1), app.file_index_refresh_count);
}

test "app_input_runtime file picker navigation respects completion cap" {
    const alloc = std.testing.allocator;
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();

    var values: [file_picker_completion_cap + 1]file_index.Candidate = undefined;
    for (&values) |*value| value.* = .{ .path = "main.zig", .kind = .file };
    app.file_completion_values = values[0..];
    try app.input_runtime.textReplacementState().replace(alloc, "prefix @mai /suffix");
    app.input_runtime.edit_state.cursor = "prefix @mai".len;
    presentRoutingFilePicker(&app);
    app.input_runtime.picker.file_completion_index = file_picker_completion_cap - 1;

    try Runtime(RoutingFakeApp).routeComposerVertical(&app, (&app).agent(), .down, 1, false, false);
    try std.testing.expectEqual(@as(usize, 0), app.input_runtime.picker.file_completion_index);
}

test "app_input_runtime file picker window moves up before reverse scrolling" {
    const alloc = std.testing.allocator;
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();

    const completions: []const file_index.Candidate = &.{
        .{ .path = "main0.zig", .kind = .file },
        .{ .path = "main1.zig", .kind = .file },
        .{ .path = "main2.zig", .kind = .file },
        .{ .path = "main3.zig", .kind = .file },
        .{ .path = "main4.zig", .kind = .file },
        .{ .path = "main5.zig", .kind = .file },
        .{ .path = "main6.zig", .kind = .file },
        .{ .path = "main7.zig", .kind = .file },
    };
    app.file_completion_values = completions;
    try app.input_runtime.textReplacementState().replace(alloc, "prefix @mai /suffix");
    app.input_runtime.edit_state.cursor = "prefix @mai".len;

    presentRoutingFilePicker(&app);
    var down: usize = 0;
    while (down < 6) : (down += 1) {
        try Runtime(RoutingFakeApp).routeComposerVertical(&app, (&app).agent(), .down, 1, false, false);
    }
    try std.testing.expectEqual(@as(usize, 6), app.input_runtime.picker.file_completion_index);
    try std.testing.expectEqual(@as(usize, 1), app.input_runtime.picker.file_completion_window_start);

    try Runtime(RoutingFakeApp).routeComposerVertical(&app, (&app).agent(), .up, -1, false, false);
    try std.testing.expectEqual(@as(usize, 5), app.input_runtime.picker.file_completion_index);
    try std.testing.expectEqual(@as(usize, 1), app.input_runtime.picker.file_completion_window_start);
}

test "app_input_runtime model picker window moves up before reverse scrolling" {
    const alloc = std.testing.allocator;
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();

    const completions: []const []const u8 = &.{
        "provider/model-0",
        "provider/model-1",
        "provider/model-2",
        "provider/model-3",
        "provider/model-4",
        "provider/model-5",
        "provider/model-6",
        "provider/model-7",
    };
    app.model_completion_values = completions;
    try app.input_runtime.textReplacementState().replace(alloc, "/model ");

    var down: usize = 0;
    while (down < 6) : (down += 1) {
        Runtime(RoutingFakeApp).navigateModelPicker(&app, 1);
    }
    try std.testing.expectEqual(@as(usize, 6), app.input_runtime.picker.model_completion_index);
    try std.testing.expectEqual(@as(usize, 1), app.input_runtime.picker.model_completion_window_start);

    Runtime(RoutingFakeApp).navigateModelPicker(&app, -1);
    try std.testing.expectEqual(@as(usize, 5), app.input_runtime.picker.model_completion_index);
    try std.testing.expectEqual(@as(usize, 1), app.input_runtime.picker.model_completion_window_start);
}

test "app_input_runtime model picker consumes Enter while cache is loading for an empty query" {
    const alloc = std.testing.allocator;
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    app.model_cache_loading = true;
    try app.input_runtime.textReplacementState().replace(alloc, "/model ");
    app.shell.render_requests.clearReason(.footer);

    try Runtime(RoutingFakeApp).handleByte(&app, '\r', RoutingFakeApp.input_byte_limit, 100);

    try std.testing.expectEqualStrings("/model ", app.input_runtime.edit_state.input.items);
    try std.testing.expectEqual(@as(usize, 0), app.submitted_prompt_count);
    try std.testing.expect(app.shell.render_requests.hasReason(.footer));
}

test "app_input_runtime model picker preserves staged selections and backs out safely" {
    const alloc = std.testing.allocator;
    const completions = [_][]const u8{
        "openai/gpt-4o",
        "anthropic/claude-opus-4.7",
    };

    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    const efforts = [_]types.ReasoningEffort{
        types.ReasoningEffort.literal("low"),
        types.ReasoningEffort.literal("medium"),
        types.ReasoningEffort.literal("high"),
    };
    app.setGatewayControls("anthropic/claude-opus-4.7", &efforts, true);
    app.model_completion_values = &completions;
    app.fast_mode = true;
    try app.input_runtime.textReplacementState().replace(alloc, "/model ");
    app.input_runtime.picker.model_completion_index = 1;

    try Runtime(RoutingFakeApp).handleByte(&app, '\r', RoutingFakeApp.input_byte_limit, 100);
    try std.testing.expectEqual(ModelPickerStage.effort, app.input_runtime.picker.model_picker_stage);
    try std.testing.expectEqualStrings(
        "anthropic/claude-opus-4.7",
        app.input_runtime.picker.model_picker_pending_model.items,
    );

    const effort_input_end = app.input_runtime.edit_state.input.items.len;
    _ = app.input_runtime.selectionState().begin(effort_input_end - 1);
    _ = app.input_runtime.selectionState().extend(effort_input_end);
    try feedRoutingBytes(&app, "\x1b[D");
    try std.testing.expectEqual(ModelPickerStage.effort, app.input_runtime.picker.model_picker_stage);
    try std.testing.expect(app.input_runtime.edit_state.selectionRange() == null);
    try std.testing.expectEqual(effort_input_end - 1, app.input_runtime.edit_state.cursor);

    try feedRoutingBytes(&app, "\x1b[D");
    try std.testing.expectEqual(ModelPickerStage.model, app.input_runtime.picker.model_picker_stage);
    try std.testing.expectEqualStrings("/model anthropic/claude-opus-4.7", app.input_runtime.edit_state.input.items);
    try std.testing.expectEqual(@as(usize, 0), app.input_runtime.picker.model_completion_index);

    try Runtime(RoutingFakeApp).handleByte(&app, '\r', RoutingFakeApp.input_byte_limit, 100);
    Runtime(RoutingFakeApp).navigateModelPicker(&app, 2);
    try Runtime(RoutingFakeApp).handleByte(&app, '\r', RoutingFakeApp.input_byte_limit, 100);
    try std.testing.expectEqual(ModelPickerStage.fast, app.input_runtime.picker.model_picker_stage);
    try std.testing.expectEqualStrings(
        "/model anthropic/claude-opus-4.7 medium ",
        app.input_runtime.edit_state.input.items,
    );
    // The fast stage lands on the recommended fast default; navigation
    // still reaches normal and back.
    try std.testing.expect(app.input_runtime.picker.selectedModelPickerFast());
    Runtime(RoutingFakeApp).navigateModelPicker(&app, 1);
    try std.testing.expect(!app.input_runtime.picker.selectedModelPickerFast());
    Runtime(RoutingFakeApp).navigateModelPicker(&app, 1);
    try std.testing.expect(app.input_runtime.picker.selectedModelPickerFast());

    try Runtime(RoutingFakeApp).handleByte(&app, '\r', RoutingFakeApp.input_byte_limit, 100);
    try std.testing.expectEqual(@as(usize, 1), app.preference_commit_count);
    try std.testing.expectEqualStrings("anthropic/claude-opus-4.7", app.selected_model.items);
    try std.testing.expectEqual(types.ReasoningEffort.literal("medium"), app.agent().effort);
    try std.testing.expect(app.fast_mode);
    try std.testing.expectEqual(types.ReasoningEffort.literal("medium"), app.last_preference_effort.?);
    try std.testing.expectEqual(true, app.last_preference_fast_mode.?);
    try std.testing.expectEqualStrings("", app.input_runtime.edit_state.input.items);
}

test "app_input_runtime model picker commits a model without options directly" {
    const alloc = std.testing.allocator;
    const completions = [_][]const u8{"openai/gpt-4o"};

    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    app.model_completion_values = &completions;
    try app.input_runtime.textReplacementState().replace(alloc, "/model ");

    try Runtime(RoutingFakeApp).handleByte(&app, '\r', RoutingFakeApp.input_byte_limit, 100);

    try std.testing.expectEqual(@as(usize, 1), app.preference_commit_count);
    try std.testing.expectEqualStrings("openai/gpt-4o", app.selected_model.items);
    try std.testing.expect(app.last_preference_effort == null);
    try std.testing.expectEqual(false, app.last_preference_fast_mode.?);
    try std.testing.expectEqualStrings("", app.input_runtime.edit_state.input.items);
}

test "app_input_runtime model picker skips effort stage for reasoning model without tiers" {
    const alloc = std.testing.allocator;
    const model = "deepseek/deepseek-v4-pro-0813";
    const completions = [_][]const u8{model};

    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    app.model_completion_values = &completions;
    app.gateway_metadata_model = model;
    app.gateway_metadata = .{ .supports_reasoning = true };
    try app.input_runtime.textReplacementState().replace(alloc, "/model ");

    const capabilities = app.resolvedModelCapabilities(model);
    try std.testing.expect(capabilities.supports_reasoning);
    try std.testing.expectEqual(@as(usize, 0), capabilities.reasoning_efforts.len);

    try Runtime(RoutingFakeApp).handleByte(&app, '\r', RoutingFakeApp.input_byte_limit, 100);

    try std.testing.expectEqual(@as(usize, 1), app.preference_commit_count);
    try std.testing.expectEqualStrings(model, app.selected_model.items);
    try std.testing.expectEqual(ModelPickerStage.model, app.input_runtime.picker.model_picker_stage);
    try std.testing.expect(!app.input_runtime.picker.hasPendingModelPickerSelection());
    try std.testing.expect(app.last_preference_effort == null);
    try std.testing.expectEqual(false, app.last_preference_fast_mode.?);
    try std.testing.expectEqualStrings("", app.input_runtime.edit_state.input.items);
}

test "app_input_runtime model picker exposes opaque Gateway reasoning effort" {
    const alloc = std.testing.allocator;
    const completions = [_][]const u8{"provider/new-reasoning-model"};

    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    app.model_completion_values = &completions;
    const efforts = [_]types.ReasoningEffort{types.ReasoningEffort.literal("future-tier")};
    app.setGatewayControls("provider/new-reasoning-model", &efforts, false);
    try app.input_runtime.textReplacementState().replace(alloc, "/model ");

    try Runtime(RoutingFakeApp).handleByte(&app, '\r', RoutingFakeApp.input_byte_limit, 100);

    try std.testing.expectEqual(@as(usize, 0), app.preference_commit_count);
    try std.testing.expectEqual(ModelPickerStage.effort, app.input_runtime.picker.model_picker_stage);
    try std.testing.expectEqualStrings(
        "provider/new-reasoning-model",
        app.input_runtime.picker.model_picker_pending_model.items,
    );

    Runtime(RoutingFakeApp).navigateModelPicker(&app, 1);
    try Runtime(RoutingFakeApp).handleByte(&app, '\r', RoutingFakeApp.input_byte_limit, 100);

    try std.testing.expectEqual(@as(usize, 1), app.preference_commit_count);
    try std.testing.expectEqualStrings("provider/new-reasoning-model", app.selected_model.items);
    try std.testing.expectEqual(types.ReasoningEffort.literal("future-tier"), app.agent().effort);
    try std.testing.expect(!app.fast_mode);
    try std.testing.expectEqual(types.ReasoningEffort.literal("future-tier"), app.last_preference_effort.?);
    try std.testing.expectEqual(false, app.last_preference_fast_mode.?);
    try std.testing.expectEqualStrings("", app.input_runtime.edit_state.input.items);
}

test "app_input_runtime fatal admission rejects byte before input mutation" {
    const alloc = std.testing.allocator;
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    try app.input_runtime.edit_state.input.appendSlice(alloc, "kept");
    app.input_runtime.edit_state.cursor = app.input_runtime.edit_state.input.items.len;
    try app.transcript.appendSlice(alloc, "kept transcript");
    app.agent().worker.queued_count = 2;
    app.shell.render_requests.request(.footer);
    app.shell.transcript_band_dirty = true;
    app.metrics = .{
        .ansi_bytes = 11,
        .full_redraws = 12,
        .debounced_resizes = 13,
        .footer_line_updates = 14,
        .stream_chunks = 15,
    };
    app.agent().worker.admission_snapshot = .{ .finalization_failed = .{
        .turn_id = 44,
        .outcome = .failed,
    } };
    const metrics_before = app.metrics;

    try std.testing.expectError(
        error.TurnFinalizationDeliveryFailed,
        Runtime(RoutingFakeApp).handleByte(&app, 'x', RoutingFakeApp.input_byte_limit, 100),
    );

    try std.testing.expect(app.should_exit);
    try std.testing.expectEqualStrings("kept", app.input_runtime.edit_state.input.items);
    try std.testing.expectEqual(@as(usize, 2), app.agent().worker.queuedPromptCount());
    try std.testing.expectEqualStrings("kept transcript", app.transcript.items);
    try std.testing.expect(app.shell.render_requests.hasReason(.footer));
    try std.testing.expect(app.shell.transcript_band_dirty);
    try std.testing.expectEqualDeep(metrics_before, app.metrics);
}

test "app_input_runtime question escape arrows preserve modal contracts" {
    const alloc = std.testing.allocator;
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();

    const opts = [_]types.QuestionOption{
        .{ .label = "Alpha", .description = null },
        .{ .label = "Beta", .description = null },
        .{ .label = "Gamma", .description = null },
    };
    const entries = [_]types.QuestionBatchEntry{
        .{ .question = "First?", .options = &opts },
        .{ .question = "Second?", .options = &opts },
    };
    try app.agent().question_prompt.syncFrom(alloc, &entries);

    app.agent().question_prompt.entries.items[0].choice_index = 1;
    try Runtime(RoutingFakeApp).routeQuestionEscapeAction(&app, (&app).agent(), .cursor_up, null);
    try std.testing.expectEqual(@as(u8, 0), currentQuestionChoiceForRoutingTest(&app.agent().question_prompt));
    try std.testing.expect(app.shell.render_requests.hasReason(.modal));

    app.shell.render_requests.clearReason(.modal);
    app.agent().question_prompt.entries.items[0].choice_index = 1;
    try Runtime(RoutingFakeApp).routeQuestionEscapeAction(&app, (&app).agent(), .cursor_down, null);
    try std.testing.expectEqual(@as(u8, 2), currentQuestionChoiceForRoutingTest(&app.agent().question_prompt));
    try std.testing.expect(app.shell.render_requests.hasReason(.modal));

    app.shell.render_requests.clearReason(.modal);
    app.agent().question_prompt.current_index = 1;
    try Runtime(RoutingFakeApp).routeQuestionEscapeAction(&app, (&app).agent(), .cursor_left, null);
    try std.testing.expectEqual(@as(u8, 0), app.agent().question_prompt.current_index);
    try std.testing.expect(app.shell.render_requests.hasReason(.modal));

    app.shell.render_requests.clearReason(.modal);
    try Runtime(RoutingFakeApp).routeQuestionEscapeAction(&app, (&app).agent(), .cursor_right, null);
    try std.testing.expectEqual(@as(u8, 0), app.agent().question_prompt.current_index);
    try std.testing.expect(!app.shell.render_requests.hasReason(.modal));

    app.agent().question_prompt.entries.items[0].choice_index = 3;
    try app.agent().question_prompt.entries.items[0].freeform_buffer.appendSlice(alloc, "hi");
    app.agent().question_prompt.entries.items[0].freeform_cursor = 2;

    try Runtime(RoutingFakeApp).routeQuestionEscapeAction(
        &app,
        (&app).agent(),
        .cursor_left,
        .{ .edit_freeform = .cursor_left },
    );
    try std.testing.expectEqual(@as(usize, 1), app.agent().question_prompt.entries.items[0].freeform_cursor);
    try std.testing.expect(app.shell.render_requests.hasReason(.modal));

    app.shell.render_requests.clearReason(.modal);
    try Runtime(RoutingFakeApp).routeQuestionEscapeAction(
        &app,
        (&app).agent(),
        .cursor_right,
        .{ .edit_freeform = .cursor_right },
    );
    try std.testing.expectEqual(@as(usize, 2), app.agent().question_prompt.entries.items[0].freeform_cursor);
    try std.testing.expect(app.shell.render_requests.hasReason(.modal));
}

test "app_input_runtime routes question freeform home end delete and word movement" {
    const alloc = std.testing.allocator;
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    const opts = [_]types.QuestionOption{
        .{ .label = "Alpha", .description = null },
    };
    const entries = [_]types.QuestionBatchEntry{
        .{ .question = "Continue?", .options = &opts },
    };
    try app.agent().question_prompt.syncFrom(alloc, &entries);
    app.agent().question_prompt.moveChoice(-1);
    try feedRoutingBytes(&app, "alpha beta");

    try Runtime(RoutingFakeApp).routeQuestionEscapeAction(
        &app,
        (&app).agent(),
        .home,
        .{ .edit_freeform = .cursor_home },
    );
    try std.testing.expectEqual(@as(usize, 0), app.agent().question_prompt.entries.items[0].freeform_cursor);
    try Runtime(RoutingFakeApp).routeQuestionEscapeAction(
        &app,
        (&app).agent(),
        .word_right,
        .{ .edit_freeform = .cursor_word_right },
    );
    try std.testing.expectEqual(@as(usize, "alpha".len), app.agent().question_prompt.entries.items[0].freeform_cursor);
    try Runtime(RoutingFakeApp).routeQuestionEscapeAction(
        &app,
        (&app).agent(),
        .delete_next,
        .{ .edit_freeform = .delete_next },
    );
    try std.testing.expectEqualStrings("alphabeta", app.agent().question_prompt.entries.items[0].freeform_buffer.items);
    try Runtime(RoutingFakeApp).routeQuestionEscapeAction(
        &app,
        (&app).agent(),
        .end,
        .{ .edit_freeform = .cursor_end },
    );
    try std.testing.expectEqual(
        app.agent().question_prompt.entries.items[0].freeform_buffer.items.len,
        app.agent().question_prompt.entries.items[0].freeform_cursor,
    );
}

test "app_input_runtime routes focused editor aliases into question freeform only" {
    const alloc = std.testing.allocator;
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    try app.input_runtime.edit_state.input.appendSlice(alloc, "hidden composer");
    app.input_runtime.edit_state.cursor = app.input_runtime.edit_state.input.items.len;
    const opts = [_]types.QuestionOption{
        .{ .label = "Alpha", .description = null },
    };
    const entries = [_]types.QuestionBatchEntry{
        .{ .question = "Continue?", .options = &opts },
    };
    try app.agent().question_prompt.syncFrom(alloc, &entries);

    try Runtime(RoutingFakeApp).handleByte(&app, '2', RoutingFakeApp.input_byte_limit, 100);
    try feedRoutingBytes(&app, "alpha beta gamma");

    try Runtime(RoutingFakeApp).handleByte(&app, 1, RoutingFakeApp.input_byte_limit, 100);
    try std.testing.expectEqual(@as(usize, 0), app.agent().question_prompt.entries.items[0].freeform_cursor);
    try Runtime(RoutingFakeApp).handleByte(&app, 5, RoutingFakeApp.input_byte_limit, 100);
    try std.testing.expectEqual(
        app.agent().question_prompt.entries.items[0].freeform_buffer.items.len,
        app.agent().question_prompt.entries.items[0].freeform_cursor,
    );
    try Runtime(RoutingFakeApp).handleByte(&app, 2, RoutingFakeApp.input_byte_limit, 100);
    try std.testing.expectEqual(
        app.agent().question_prompt.entries.items[0].freeform_buffer.items.len - 1,
        app.agent().question_prompt.entries.items[0].freeform_cursor,
    );
    try Runtime(RoutingFakeApp).handleByte(&app, 6, RoutingFakeApp.input_byte_limit, 100);
    try std.testing.expectEqual(
        app.agent().question_prompt.entries.items[0].freeform_buffer.items.len,
        app.agent().question_prompt.entries.items[0].freeform_cursor,
    );

    try Runtime(RoutingFakeApp).handleByte(&app, 23, RoutingFakeApp.input_byte_limit, 100);
    try std.testing.expectEqualStrings("alpha beta ", app.agent().question_prompt.entries.items[0].freeform_buffer.items);
    try Runtime(RoutingFakeApp).handleByte(&app, 21, RoutingFakeApp.input_byte_limit, 100);
    try std.testing.expectEqualStrings("", app.agent().question_prompt.entries.items[0].freeform_buffer.items);

    try feedRoutingBytes(&app, "alpha beta");
    try Runtime(RoutingFakeApp).handleByte(&app, 1, RoutingFakeApp.input_byte_limit, 100);
    try feedRoutingBytes(&app, "\x1bd");
    try std.testing.expectEqualStrings("beta", app.agent().question_prompt.entries.items[0].freeform_buffer.items);
    try Runtime(RoutingFakeApp).handleByte(&app, 5, RoutingFakeApp.input_byte_limit, 100);
    try feedRoutingBytes(&app, "\x1b\x7f");
    try std.testing.expectEqualStrings("", app.agent().question_prompt.entries.items[0].freeform_buffer.items);

    try feedRoutingBytes(&app, "left right");
    try Runtime(RoutingFakeApp).handleByte(&app, 1, RoutingFakeApp.input_byte_limit, 100);
    try Runtime(RoutingFakeApp).handleByte(&app, 6, RoutingFakeApp.input_byte_limit, 100);
    try Runtime(RoutingFakeApp).handleByte(&app, 11, RoutingFakeApp.input_byte_limit, 100);
    try std.testing.expectEqualStrings("l", app.agent().question_prompt.entries.items[0].freeform_buffer.items);
    try std.testing.expectEqualStrings("hidden composer", app.input_runtime.edit_state.input.items);
    try std.testing.expect(app.shell.render_requests.hasReason(.modal));
}

test "app_input_runtime plain question arrows stay within multiline freeform answers" {
    const alloc = std.testing.allocator;
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    const opts = [_]types.QuestionOption{
        .{ .label = "Alpha", .description = null },
        .{ .label = "Beta", .description = null },
    };
    const entries = [_]types.QuestionBatchEntry{
        .{ .question = "Continue?", .options = &opts },
    };
    try app.agent().question_prompt.syncFrom(alloc, &entries);
    app.agent().question_prompt.moveChoice(-1);
    try std.testing.expectEqual(
        question_prompt.FreeformInsertResult.inserted,
        try app.agent().question_prompt.insertFreeformSlice(alloc, "first\nxy\nthird", 4096),
    );

    try Runtime(RoutingFakeApp).routeQuestionEscapeAction(&app, (&app).agent(), .cursor_up, null);
    try std.testing.expect(app.agent().question_prompt.isFreeformSelected());
    try std.testing.expectEqual(@as(usize, 8), app.agent().question_prompt.entries.items[0].freeform_cursor);

    try Runtime(RoutingFakeApp).routeQuestionEscapeAction(&app, (&app).agent(), .cursor_up, null);
    try std.testing.expectEqual(@as(usize, 5), app.agent().question_prompt.entries.items[0].freeform_cursor);

    try Runtime(RoutingFakeApp).routeQuestionEscapeAction(&app, (&app).agent(), .cursor_down, null);
    try std.testing.expectEqual(@as(usize, 8), app.agent().question_prompt.entries.items[0].freeform_cursor);
}

test "app_input_runtime question modal ignores non-modal text" {
    const alloc = std.testing.allocator;
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();

    const opts = [_]types.QuestionOption{
        .{ .label = "Alpha", .description = null },
        .{ .label = "Beta", .description = null },
    };
    const entries = [_]types.QuestionBatchEntry{
        .{ .question = "Continue?", .options = &opts },
    };
    try app.agent().question_prompt.syncFrom(alloc, &entries);

    try feedRoutingBytes(&app, "compose sentinel text");

    try std.testing.expectEqual(@as(usize, 0), app.submitted_prompt_count);
    try std.testing.expectEqualStrings("", app.input_runtime.edit_state.input.items);
    try std.testing.expect(app.agent().question_prompt.isActive());
    try std.testing.expectEqual(@as(usize, 0), app.agent().worker.submitted_question_count);
}

test "app_input_runtime approval modal ignores non-modal text" {
    const alloc = std.testing.allocator;
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    try std.testing.expect(try app.agent().approval_prompt.syncRequest(alloc, .{ .label = "shell.run npm test" }));

    try feedRoutingBytes(&app, "queue approval sentinel text");

    try std.testing.expectEqual(@as(usize, 0), app.submitted_prompt_count);
    try std.testing.expectEqualStrings("", app.input_runtime.edit_state.input.items);
    try std.testing.expect(app.agent().approval_prompt.isActive());
    try std.testing.expect(app.agent().worker.submitted_permission == null);
}

test "app_input_runtime modal controls win before ordinary modal input" {
    const alloc = std.testing.allocator;

    {
        var app = try RoutingFakeApp.init(alloc);
        defer app.deinit();
        const opts = [_]types.QuestionOption{
            .{ .label = "Alpha", .description = null },
            .{ .label = "Beta", .description = null },
        };
        const entries = [_]types.QuestionBatchEntry{
            .{ .question = "Continue?", .options = &opts },
        };
        try app.agent().question_prompt.syncFrom(alloc, &entries);

        try Runtime(RoutingFakeApp).handleByte(&app, '2', RoutingFakeApp.input_byte_limit, 100);

        try std.testing.expectEqual(@as(usize, 1), app.agent().worker.submitted_question_count);
        try std.testing.expectEqualStrings(
            "Beta",
            app.agent().worker.submitted_question_answer[0..app.agent().worker.submitted_question_answer_len],
        );
        try std.testing.expectEqual(@as(usize, 0), app.submitted_prompt_count);
    }

    {
        var app = try RoutingFakeApp.init(alloc);
        defer app.deinit();
        try std.testing.expect(try app.agent().approval_prompt.syncRequest(alloc, .{
            .label = "shell.run npm test",
            .amendment_allowed = true,
        }));

        try Runtime(RoutingFakeApp).handleByte(&app, '\t', RoutingFakeApp.input_byte_limit, 100);
        try Runtime(RoutingFakeApp).handleByte(&app, 'x', RoutingFakeApp.input_byte_limit, 100);

        try std.testing.expect(app.agent().approval_prompt.isAmending());
        try std.testing.expectEqualStrings("x", app.agent().approval_prompt.decision.selectedDraft());
        try std.testing.expectEqual(@as(usize, 0), app.submitted_prompt_count);
        try std.testing.expect(app.agent().worker.submitted_permission == null);
    }

    {
        var app = try RoutingFakeApp.init(alloc);
        defer app.deinit();
        try std.testing.expect(try app.agent().approval_prompt.syncRequest(alloc, .{ .label = "shell.run npm test" }));

        try Runtime(RoutingFakeApp).handleByte(&app, '3', RoutingFakeApp.input_byte_limit, 100);

        try std.testing.expectEqual(ToolPermissionDecision.deny, app.agent().worker.submitted_permission.?);
        try std.testing.expectEqual(@as(usize, 0), app.submitted_prompt_count);
    }
}

test "app_input_runtime raw CSI-u digits stay isolated from approval selection" {
    const alloc = std.testing.allocator;
    const sequences = [_][]const u8{
        "\x1b[49;5u",
        "\x1b[\x1b[49;5u",
    };

    for (sequences) |sequence| {
        var app = try RoutingFakeApp.init(alloc);
        defer app.deinit();
        try std.testing.expect(try app.agent().approval_prompt.syncRequest(alloc, .{ .label = "shell.run npm test" }));
        app.agent().approval_prompt.decision.choice_index = 2;

        try feedRoutingBytes(&app, sequence);
        try std.testing.expectEqual(@as(u8, 2), app.agent().approval_prompt.decision.choice_index);
        try std.testing.expect(app.agent().worker.submitted_permission == null);

        try feedRoutingBytes(&app, "\t");
        try std.testing.expectEqual(@as(u8, 2), app.agent().approval_prompt.decision.choice_index);
        try std.testing.expect(app.agent().approval_prompt.isAmending());
        try std.testing.expect(app.agent().worker.submitted_permission == null);
    }
}

test "app_input_runtime raw CSI-u digits stay isolated from question selection" {
    const alloc = std.testing.allocator;
    const sequences = [_][]const u8{
        "\x1b[49;5u",
        "\x1b[\x1b[49;5u",
    };
    const opts = [_]types.QuestionOption{
        .{ .label = "Alpha", .description = null },
        .{ .label = "Beta", .description = null },
        .{ .label = "Gamma", .description = null },
    };
    const entries = [_]types.QuestionBatchEntry{
        .{ .question = "Continue?", .options = &opts },
    };

    for (sequences) |sequence| {
        var app = try RoutingFakeApp.init(alloc);
        defer app.deinit();
        try app.agent().question_prompt.syncFrom(alloc, &entries);
        app.agent().question_prompt.entries.items[0].choice_index = 1;

        try feedRoutingBytes(&app, sequence);
        try std.testing.expectEqual(@as(u8, 1), currentQuestionChoiceForRoutingTest(&app.agent().question_prompt));
        try std.testing.expectEqual(@as(usize, 0), app.agent().worker.submitted_question_answer_len);

        try feedRoutingBytes(&app, "\t");
        try std.testing.expectEqual(@as(u8, 1), currentQuestionChoiceForRoutingTest(&app.agent().question_prompt));
        try std.testing.expectEqual(@as(usize, 0), app.agent().worker.submitted_question_answer_len);
    }
}

test "app_input_runtime raw CSI-u digits stay isolated from question freeform text" {
    const alloc = std.testing.allocator;
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();

    const opts = [_]types.QuestionOption{
        .{ .label = "Alpha", .description = null },
        .{ .label = "Beta", .description = null },
    };
    const entries = [_]types.QuestionBatchEntry{
        .{ .question = "Continue?", .options = &opts },
    };
    try app.agent().question_prompt.syncFrom(alloc, &entries);
    app.agent().question_prompt.entries.items[0].choice_index = 2;

    try feedRoutingBytes(&app, "\x1b[49;5u");
    try std.testing.expectEqual(@as(usize, 0), app.agent().question_prompt.entries.items[0].freeform_buffer.items.len);
    try std.testing.expectEqual(@as(usize, 0), app.agent().worker.submitted_question_answer_len);

    try feedRoutingBytes(&app, "x\r");
    try std.testing.expectEqualStrings("x", app.agent().worker.submitted_question_answer[0..app.agent().worker.submitted_question_answer_len]);
}

test "app_input_runtime decoded kitty Escape follows the raw Escape policy" {
    const alloc = std.testing.allocator;
    const question_sequences = [_][]const u8{ "\x1b[27u", "\x1b[27;1u" };
    const opts = [_]types.QuestionOption{
        .{ .label = "Alpha", .description = null },
    };
    const entries = [_]types.QuestionBatchEntry{
        .{ .question = "Continue?", .options = &opts },
    };

    for (question_sequences) |sequence| {
        var app = try RoutingFakeApp.init(alloc);
        defer app.deinit();
        app.agent().stream.active = true;
        try app.agent().question_prompt.syncFrom(alloc, &entries);

        try feedRoutingBytes(&app, sequence);

        try std.testing.expect(app.agent().worker.question_cancelled);
        try std.testing.expect(!app.agent().question_prompt.isActive());
        try std.testing.expect(!app.agent().stream.active);
        try std.testing.expect(app.agent().worker.cancel_requested);
        try std.testing.expect(app.agent().worker.cancel_requested_when_question_cancelled);
        try std.testing.expectEqual(transcript_runtime.RawEntryClass.question_resolution, app.last_replaceable_class);
    }

    {
        var app = try RoutingFakeApp.init(alloc);
        defer app.deinit();
        app.agent().stream.active = true;
        try app.agent().question_prompt.syncFrom(alloc, &entries);
        app.terminal_input_runtime.terminal_action_decoder.stage = 1;
        app.terminal_input_runtime.terminal_action_decoder.cancel_pending = true;
        app.terminal_input_runtime.terminal_action_decoder.started_ms = 0;

        try Runtime(RoutingFakeApp).flushPendingEscape(&app, (&app).agent(), 0);

        try std.testing.expect(app.agent().worker.question_cancelled);
        try std.testing.expect(!app.agent().question_prompt.isActive());
        try std.testing.expect(!app.agent().stream.active);
        try std.testing.expect(app.agent().worker.cancel_requested);
        try std.testing.expect(app.agent().worker.cancel_requested_when_question_cancelled);
        try std.testing.expectEqual(transcript_runtime.RawEntryClass.question_resolution, app.last_replaceable_class);
    }

    {
        var app = try RoutingFakeApp.init(alloc);
        defer app.deinit();
        app.agent().stream.active = true;
        try std.testing.expect(try app.agent().approval_prompt.syncRequest(alloc, .{ .label = "shell.run npm test" }));

        try feedRoutingBytes(&app, "\x1b[27u");

        try std.testing.expect(app.agent().worker.cancel_requested);
        try std.testing.expect(!app.agent().approval_prompt.isActive());
        try std.testing.expect(!app.agent().stream.active);
    }

    {
        var app = try RoutingFakeApp.init(alloc);
        defer app.deinit();
        app.agent().stream.active = true;

        try feedRoutingBytes(&app, "\x1b[27u");

        try std.testing.expect(!app.agent().worker.cancel_requested);
        try std.testing.expect(app.agent().stream.active);
        try std.testing.expect(app.input_runtime.gestures.escapeInterruptArmed());

        try feedRoutingBytes(&app, "\x1b[27u");

        try std.testing.expect(app.agent().worker.cancel_requested);
        try std.testing.expect(!app.agent().stream.active);
    }

    {
        var app = try RoutingFakeApp.init(alloc);
        defer app.deinit();
        try app.input_runtime.edit_state.input.appendSlice(alloc, "draft");

        try feedRoutingBytes(&app, "\x1b[27u");
        try std.testing.expectEqualStrings("draft", app.input_runtime.edit_state.input.items);
        try std.testing.expect(app.input_runtime.gestures.escapeClearArmed());

        try feedRoutingBytes(&app, "\x1b[27u");
        try std.testing.expectEqualStrings("", app.input_runtime.edit_state.input.items);
        try std.testing.expect(!app.input_runtime.gestures.escapeClearArmed());
    }
}

test "pending full transcript open cancels after complete escape input" {
    const alloc = std.testing.allocator;
    const sequences = [_][]const u8{
        "\x1b[A",
        "\x1b[B",
        "\x1b[5~",
        "\x1b[6~",
    };

    for (sequences) |sequence| {
        var app = try RoutingFakeApp.init(alloc);
        defer app.deinit();
        _ = try app.shell.appendRawTranscriptEntryClassified(
            alloc,
            "pending transcript\n",
            .unknown_raw,
        );
        try std.testing.expect(!app.shell.requestFullTranscriptOpen());

        try feedRoutingBytes(&app, sequence);

        try std.testing.expectEqualStrings(
            "",
            app.input_runtime.edit_state.input.items,
        );
        try std.testing.expect(!app.shell.cancelPendingFullTranscriptOpen());
    }
}

test "app_input_runtime Ghostty Escape press closes the usage dashboard" {
    const alloc = std.testing.allocator;
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    app.input_runtime.usage_menu.active = true;
    app.input_runtime.usage_menu.period = .month;

    try feedRoutingBytes(&app, "\x1b[27;1:1u");

    try std.testing.expect(!app.input_runtime.usage_menu.active);
}

test "app_input_runtime Escape on a usage detail screen goes back to the tables" {
    const alloc = std.testing.allocator;
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    app.input_runtime.usage_menu.active = true;
    app.input_runtime.usage_menu.detail = true;

    try feedRoutingBytes(&app, "\x1b[27;1:1u");
    try std.testing.expect(app.input_runtime.usage_menu.active);
    try std.testing.expect(!app.input_runtime.usage_menu.detail);

    try feedRoutingBytes(&app, "\x1b[27;1:1u");
    try std.testing.expect(!app.input_runtime.usage_menu.active);
}

test "app_input_runtime Ghostty Escape release leaves the usage dashboard open" {
    const alloc = std.testing.allocator;
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    app.input_runtime.usage_menu.active = true;
    app.input_runtime.usage_menu.period = .month;

    try feedRoutingBytes(&app, "\x1b[27;1:3u");

    try std.testing.expect(app.input_runtime.usage_menu.active);
}

test "app_input_runtime usage dashboard accepts search typing, refreshes on ctrl+r, and on Esc leaves detail before it closes and clears the query" {
    const alloc = std.testing.allocator;
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    app.input_runtime.usage_menu.active = true;

    try feedRoutingBytes(&app, "rop");
    try std.testing.expectEqualStrings("rop", app.input_runtime.edit_state.input.items);
    try std.testing.expectEqual(@as(usize, 0), app.usage_reload_count);

    app.input_runtime.usage_menu.detail = true;
    try Runtime(RoutingFakeApp).handleByte(&app, ctrl_r_byte, RoutingFakeApp.input_byte_limit, 100);
    try std.testing.expectEqual(@as(usize, 1), app.usage_reload_count);
    try std.testing.expect(app.input_runtime.usage_menu.active);
    try std.testing.expect(!app.agent().session_persistence.session_picker.active);
    try std.testing.expectEqualStrings("rop", app.input_runtime.edit_state.input.items);

    try feedRoutingBytes(&app, "\x1b[114;9u");
    try std.testing.expect(!app.agent().session_persistence.session_picker.active);

    try feedRoutingBytes(&app, "\x1b[27;1:1u");
    try std.testing.expectEqualStrings("rop", app.input_runtime.edit_state.input.items);
    try std.testing.expect(app.input_runtime.usage_menu.active);
    try std.testing.expect(!app.input_runtime.usage_menu.detail);

    try feedRoutingBytes(&app, "\x1b[27;1:1u");
    try std.testing.expect(!app.input_runtime.usage_menu.active);
    try std.testing.expectEqualStrings("", app.input_runtime.edit_state.input.items);
}

test "FXC-1930: one Esc closes /usage with a typed query, clears the query, and gives back the stashed draft" {
    const alloc = std.testing.allocator;
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();

    try feedRoutingBytes(&app, "keep my prompt");
    app.input_runtime.stashUsageDraft();
    app.input_runtime.usage_menu.active = true;
    try feedRoutingBytes(&app, "op");
    try std.testing.expectEqualStrings("op", app.input_runtime.edit_state.input.items);

    try feedRoutingBytes(&app, "\x1b[27;1:1u");

    try std.testing.expect(!app.input_runtime.usage_menu.active);
    try std.testing.expectEqualStrings("keep my prompt", app.input_runtime.edit_state.input.items);
    try std.testing.expect(app.input_runtime.usage_draft == null);
}

test "FXC-1930: Esc on a /usage detail with a query goes back to the filtered table, and the next Esc closes" {
    const alloc = std.testing.allocator;
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();

    app.input_runtime.usage_menu.open(
        try makeUsageTestSnapshot(alloc, &.{ "anthropic/claude-opus-4-6", "openai/gpt-5" }),
        1,
    );
    try feedRoutingBytes(&app, "gpt");
    try std.testing.expect(app.input_runtime.usage_menu.openDetail(app.input_runtime.edit_state.input.items));

    try feedRoutingBytes(&app, "\x1b[27;1:1u");
    try std.testing.expect(app.input_runtime.usage_menu.active);
    try std.testing.expect(!app.input_runtime.usage_menu.detail);
    try std.testing.expectEqualStrings("gpt", app.input_runtime.edit_state.input.items);
    try std.testing.expectEqualStrings(
        "openai/gpt-5",
        app.input_runtime.usage_menu.selectedModelName(app.input_runtime.edit_state.input.items).?,
    );

    try feedRoutingBytes(&app, "\x1b[27;1:1u");
    try std.testing.expect(!app.input_runtime.usage_menu.active);
    try std.testing.expectEqualStrings("", app.input_runtime.edit_state.input.items);
}

fn makeUsageTestSnapshot(alloc: std.mem.Allocator, names: []const []const u8) !usage.Snapshot {
    var views: [usage.Period.all.len]usage.View = undefined;
    for (usage.Period.all, 0..) |period, p| {
        var arena = std.heap.ArenaAllocator.init(alloc);
        const model_rows = try arena.allocator().alloc(usage.report.ModelRow, names.len);
        for (model_rows, names, 0..) |*row, name, i| {
            row.* = .{ .model = try arena.allocator().dupe(u8, name), .totals = .{ .total_cost = @floatFromInt(10 - i) } };
        }
        views[p] = .{
            .arena = arena,
            .period = period,
            .models = model_rows,
            .totals = .{},
            .today_current = true,
            .finished_current = true,
            .fetched_at_ms = 0,
            .budget = null,
        };
    }
    return .{
        .arena = std.heap.ArenaAllocator.init(alloc),
        .views = views,
        .status = .ready,
        .label = "",
        .now_ms = 0,
    };
}

test "B1828 U1: Ctrl+C clears /usage search and keeps selected model" {
    const alloc = std.testing.allocator;
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();

    app.input_runtime.usage_menu.open(
        try makeUsageTestSnapshot(alloc, &.{ "anthropic/claude-opus-4-6", "openai/gpt-5" }),
        1,
    );
    try feedRoutingBytes(&app, "gpt");
    try std.testing.expectEqualStrings(
        "openai/gpt-5",
        app.input_runtime.usage_menu.selectedModelName(app.input_runtime.edit_state.input.items).?,
    );

    try Runtime(RoutingFakeApp).handleByte(&app, 3, RoutingFakeApp.input_byte_limit, 100);
    try std.testing.expectEqualStrings("", app.input_runtime.edit_state.input.items);
    try std.testing.expect(app.input_runtime.usage_menu.active);
    try std.testing.expect(!app.input_runtime.usage_menu.detail);
    try std.testing.expectEqualStrings(
        "openai/gpt-5",
        app.input_runtime.usage_menu.selectedModelName("").?,
    );
}

test "B1828 U2: Ctrl+C clears /usage search and keeps detail view on selected model" {
    const alloc = std.testing.allocator;
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();

    app.input_runtime.usage_menu.open(
        try makeUsageTestSnapshot(alloc, &.{ "anthropic/claude-opus-4-6", "openai/gpt-5" }),
        1,
    );
    try feedRoutingBytes(&app, "gpt");
    try std.testing.expect(app.input_runtime.usage_menu.openDetail(app.input_runtime.edit_state.input.items));
    try std.testing.expect(app.input_runtime.usage_menu.detail);

    try Runtime(RoutingFakeApp).handleByte(&app, 3, RoutingFakeApp.input_byte_limit, 100);
    try std.testing.expectEqualStrings("", app.input_runtime.edit_state.input.items);
    try std.testing.expect(app.input_runtime.usage_menu.active);
    try std.testing.expect(app.input_runtime.usage_menu.detail);
    try std.testing.expectEqualStrings(
        "openai/gpt-5",
        app.input_runtime.usage_menu.selectedModelName("").?,
    );
}

test "B1829 T2: Ctrl+D closing /usage traces reason=ctrl_d instead of reason=esc" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const trace_path = try std.Io.Dir.path.join(alloc, &.{ root, "usage-ctrl-d.log" });
    defer alloc.free(trace_path);

    debug_trace.resetForTest();
    defer debug_trace.resetForTest();
    try debug_trace.configureForTestWithScopes(alloc, trace_path, "input");

    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    app.input_runtime.usage_menu.active = true;

    try Runtime(RoutingFakeApp).handleByte(&app, 4, RoutingFakeApp.input_byte_limit, 100);
    try std.testing.expect(!app.input_runtime.usage_menu.active);
    try std.testing.expect(!app.should_exit);
    debug_trace.shutdown();

    const trace = try readTraceFileForTest(alloc, trace_path);
    defer alloc.free(trace);
    try std.testing.expect(std.mem.find(u8, trace, "usage menu closed and its query cleared reason=ctrl_d") != null);
    try std.testing.expect(std.mem.find(u8, trace, "reason=esc") == null);
}

test "app_input_runtime Esc closing /usage traces reason=escape, as every Esc close does" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const trace_path = try std.Io.Dir.path.join(alloc, &.{ root, "usage-esc.log" });
    defer alloc.free(trace_path);

    debug_trace.resetForTest();
    defer debug_trace.resetForTest();
    try debug_trace.configureForTestWithScopes(alloc, trace_path, "input");

    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    app.input_runtime.usage_menu.active = true;

    try feedRoutingBytes(&app, "\x1b[27u");
    try std.testing.expect(!app.input_runtime.usage_menu.active);
    debug_trace.shutdown();

    const trace = try readTraceFileForTest(alloc, trace_path);
    defer alloc.free(trace);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, trace, "usage menu closed and its query cleared reason=escape "));
}

test "B1829 T3a: Right arrow under /effort and other composer-borrowing menus never submits provider picker" {
    const alloc = std.testing.allocator;
    const cases = [_]enum { effort, help, settings, model, model_draft, session }{
        .effort,
        .help,
        .settings,
        .model,
        .model_draft,
        .session,
    };
    for (cases) |which| {
        var app = try RoutingFakeApp.init(alloc);
        defer app.deinit();
        switch (which) {
            .effort => try app.input_runtime.effort_menu.open(alloc, "openai/gpt-5", .{}, .auto),
            .help => app.input_runtime.help_menu.active = true,
            .settings => app.input_runtime.settings_menu.active = true,
            .model => app.model_cache.menu.active = true,
            .model_draft => {
                try feedRoutingBytes(&app, "keep");
                app.input_runtime.setDraftAsideForModelPicker(.ctrl_p);
                app.model_cache.menu.active = true;
            },
            .session => app.agent().session_persistence.session_picker.active = true,
        }
        try app.input_runtime.textReplacementState().replace(alloc, "/provider codex");
        try std.testing.expectEqual("/provider codex".len, app.input_runtime.edit_state.cursor);

        try feedRoutingBytes(&app, "\x1b[C");
        try std.testing.expectEqualStrings("/provider codex", app.input_runtime.edit_state.input.items);
        try std.testing.expectEqual(picker_state.ProviderPickerStage.provider, app.input_runtime.picker.provider_picker_stage);
    }
}

test "B1829 T3b: bracketed paste of $skill under composer-borrowing catalog menus does not open skills menu" {
    const alloc = std.testing.allocator;
    const skills = [_]skill_runtime.Skill{.{
        .name = "demo",
        .description = "demo",
        .path = "/tmp/demo/SKILL.md",
        .source = .workspace_shared,
    }};
    const cases = [_]enum { help, settings, model, model_draft, session }{
        .help,
        .settings,
        .model,
        .model_draft,
        .session,
    };
    for (cases) |which| {
        var app = try RoutingFakeApp.init(alloc);
        defer app.deinit();
        app.skills.items = @constCast(&skills);
        switch (which) {
            .help => app.input_runtime.help_menu.active = true,
            .settings => app.input_runtime.settings_menu.active = true,
            .model => app.model_cache.menu.active = true,
            .model_draft => {
                try feedRoutingBytes(&app, "keep");
                app.input_runtime.setDraftAsideForModelPicker(.ctrl_p);
                app.model_cache.menu.active = true;
            },
            .session => app.agent().session_persistence.session_picker.active = true,
        }

        try input_paste_runtime.PasteEditRuntime(RoutingFakeApp).handlePastedBytes(&app, (&app).agent(), "$demo", RoutingFakeApp.input_byte_limit);
        try std.testing.expect(!app.skills.menu.active);
        try std.testing.expectEqualStrings("$demo", app.input_runtime.edit_state.input.items);
    }
}

test "B1829 T3c: Right arrow under open agents menu stays in search" {
    const alloc = std.testing.allocator;
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    app.instances.agents_menu.open = true;
    try app.input_runtime.textReplacementState().replace(alloc, "/provider codex");
    try std.testing.expectEqual("/provider codex".len, app.input_runtime.edit_state.cursor);

    try feedRoutingBytes(&app, "\x1b[C");
    try std.testing.expectEqualStrings("/provider codex", app.input_runtime.edit_state.input.items);
    try std.testing.expectEqual(picker_state.ProviderPickerStage.provider, app.input_runtime.picker.provider_picker_stage);
}

test "B1829 T4: Ctrl+C under /usage with search and pasted block clears pasted_blocks and keeps stashed draft" {
    const alloc = std.testing.allocator;
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();

    try feedRoutingBytes(&app, "keep my prompt");
    app.input_runtime.stashUsageDraft();
    app.input_runtime.usage_menu.active = true;

    const big_paste: [1024]u8 = @splat('a');
    try feedRoutingBytes(&app, "\x1b[200~" ++ &big_paste ++ "\x1b[201~");
    try feedRoutingBytes(&app, "gp");
    try std.testing.expect(app.input_runtime.entities.pasted_blocks.items.len > 0);
    try std.testing.expect(app.input_runtime.edit_state.input.items.len > 0);

    try Runtime(RoutingFakeApp).handleByte(&app, 3, RoutingFakeApp.input_byte_limit, 100);
    try std.testing.expectEqualStrings("", app.input_runtime.edit_state.input.items);
    try std.testing.expectEqual(@as(usize, 0), app.input_runtime.entities.pasted_blocks.items.len);
    try std.testing.expect(app.input_runtime.usage_menu.active);
    try std.testing.expect(app.input_runtime.usage_draft != null);
    try std.testing.expectEqualStrings("keep my prompt", app.input_runtime.usage_draft.?.edit.input.items);
}

test "FXC-2023 T3: Left arrow under borrowed composer moves cursor instead of stepping back provider or model picker" {
    const alloc = std.testing.allocator;
    {
        var app = try RoutingFakeApp.init(alloc);
        defer app.deinit();
        app.instances.agents_menu.open = true;
        try app.input_runtime.textReplacementState().replace(alloc, "/provider codex ");
        try app.input_runtime.picker.beginProviderPickerFlow(alloc, "codex", "", .method);

        try feedRoutingBytes(&app, "\x1b[D");
        try std.testing.expectEqualStrings("/provider codex ", app.input_runtime.edit_state.input.items);
        try std.testing.expectEqual("/provider codex ".len - 1, app.input_runtime.edit_state.cursor);
        try std.testing.expectEqual(picker_state.ProviderPickerStage.method, app.input_runtime.picker.provider_picker_stage);
    }
    {
        var app = try RoutingFakeApp.init(alloc);
        defer app.deinit();
        app.input_runtime.help_menu.active = true;
        try app.input_runtime.textReplacementState().replace(alloc, "/model openai/gpt-5 ");
        try app.input_runtime.picker.beginModelPickerFlow(alloc, "openai/gpt-5", 0, false, false, .effort);

        try feedRoutingBytes(&app, "\x1b[D");
        try std.testing.expectEqualStrings("/model openai/gpt-5 ", app.input_runtime.edit_state.input.items);
        try std.testing.expectEqual("/model openai/gpt-5 ".len - 1, app.input_runtime.edit_state.cursor);
        try std.testing.expectEqual(ModelPickerStage.effort, app.input_runtime.picker.model_picker_stage);
    }
}

test "FXC-2023 T4: Right arrow under /mcp menu moves cursor without inserting inline slash completion" {
    const alloc = std.testing.allocator;
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    app.shell.layout.cols = 96;
    app.mcp.host_menu_active = true;

    try feedRoutingBytes(&app, "explain /he");
    try std.testing.expectEqualStrings("explain /he", app.input_runtime.edit_state.input.items);

    try feedRoutingBytes(&app, "\x1b[C");
    try std.testing.expectEqualStrings("explain /he", app.input_runtime.edit_state.input.items);
    try std.testing.expectEqual("explain /he".len, app.input_runtime.edit_state.cursor);
    try std.testing.expect(app.mcp.hostMenuActive());
}

test "FXC-2079 T1: Tab under /mcp menu keeps filter text without running inline completions" {
    const alloc = std.testing.allocator;
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    app.mcp.host_menu_active = true;

    try feedRoutingBytes(&app, "/he");
    try std.testing.expectEqualStrings("/he", app.input_runtime.edit_state.input.items);

    try Runtime(RoutingFakeApp).handleByte(&app, '\t', RoutingFakeApp.input_byte_limit, 100);
    try std.testing.expectEqualStrings("/he", app.input_runtime.edit_state.input.items);
    try std.testing.expect(app.mcp.hostMenuActive());
}

test "FXC-2079 T2: insert_newline under /mcp menu stays a no-op like other catalog menus" {
    const alloc = std.testing.allocator;
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    app.mcp.host_menu_active = true;

    try feedRoutingBytes(&app, "abc");
    _ = try Runtime(RoutingFakeApp).routeResolvedEscapeAction(&app, .insert_newline, .insert_newline, null, null, false, RoutingFakeApp.input_byte_limit);
    try std.testing.expectEqualStrings("abc", app.input_runtime.edit_state.input.items);
    try std.testing.expect(app.mcp.hostMenuActive());
}

test "FXC-2121: insert_newline under /help and /settings menus leaves filter text unchanged" {
    const alloc = std.testing.allocator;
    {
        var app = try RoutingFakeApp.init(alloc);
        defer app.deinit();
        app.input_runtime.help_menu.active = true;

        try feedRoutingBytes(&app, "abc");
        _ = try Runtime(RoutingFakeApp).routeResolvedEscapeAction(&app, .insert_newline, .insert_newline, null, null, false, RoutingFakeApp.input_byte_limit);
        try std.testing.expectEqualStrings("abc", app.input_runtime.edit_state.input.items);
        try std.testing.expect(app.input_runtime.help_menu.active);
    }
    {
        var app = try RoutingFakeApp.init(alloc);
        defer app.deinit();
        app.input_runtime.settings_menu.active = true;

        try feedRoutingBytes(&app, "abc");
        _ = try Runtime(RoutingFakeApp).routeResolvedEscapeAction(&app, .insert_newline, .insert_newline, null, null, false, RoutingFakeApp.input_byte_limit);
        try std.testing.expectEqualStrings("abc", app.input_runtime.edit_state.input.items);
        try std.testing.expect(app.input_runtime.settings_menu.active);
    }
}

test "FXC-2079 T3: open_all_sessions under /mcp menu stays a no-op like other catalog menus" {
    const alloc = std.testing.allocator;
    {
        var app = try RoutingFakeApp.init(alloc);
        defer app.deinit();
        app.mcp.host_menu_active = true;

        _ = try Runtime(RoutingFakeApp).routeResolvedEscapeAction(&app, .open_all_sessions, null, null, null, false, RoutingFakeApp.input_byte_limit);
        try std.testing.expect(!app.agent().session_persistence.session_picker.active);
        try std.testing.expectEqual(@as(usize, 0), app.notice_write_count);
        try std.testing.expect(app.mcp.hostMenuActive());
    }
    {
        var app = try RoutingFakeApp.init(alloc);
        defer app.deinit();
        app.mcp.host_menu_active = true;

        try feedRoutingBytes(&app, "abc");
        _ = try Runtime(RoutingFakeApp).routeResolvedEscapeAction(&app, .open_all_sessions, null, null, null, false, RoutingFakeApp.input_byte_limit);
        try std.testing.expect(!app.agent().session_persistence.session_picker.active);
        try std.testing.expectEqual(@as(usize, 0), app.notice_write_count);
        try std.testing.expect(app.mcp.hostMenuActive());
    }
}

test "app_input_runtime usage dashboard preserves a stashed draft across search and clears search on Ctrl+C" {
    const alloc = std.testing.allocator;
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();

    try feedRoutingBytes(&app, "keep my prompt");
    try std.testing.expectEqualStrings("keep my prompt", app.input_runtime.edit_state.input.items);

    app.input_runtime.stashUsageDraft();
    app.input_runtime.usage_menu.active = true;
    try std.testing.expectEqualStrings("", app.input_runtime.edit_state.input.items);

    try feedRoutingBytes(&app, "op");
    try std.testing.expectEqualStrings("op", app.input_runtime.edit_state.input.items);

    // Ctrl+C clears the active search without touching the stashed prompt or closing /usage.
    try Runtime(RoutingFakeApp).handleByte(&app, 3, RoutingFakeApp.input_byte_limit, 100);
    try std.testing.expectEqualStrings("", app.input_runtime.edit_state.input.items);
    try std.testing.expect(app.input_runtime.usage_menu.active);

    try feedRoutingBytes(&app, "\x1b[27;1:1u");
    try std.testing.expect(!app.input_runtime.usage_menu.active);
    try std.testing.expectEqualStrings("keep my prompt", app.input_runtime.edit_state.input.items);
}

test "U1: Ctrl+C under /usage clears search first, then closes /usage and restores the draft without arming exit" {
    const alloc = std.testing.allocator;
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    defer app.clearPendingImages(app.agent());

    try feedRoutingBytes(&app, "keep my prompt");
    try app.agent().pending_images.append(alloc, .{
        .id = 1,
        .path = try alloc.dupe(u8, "/tmp/image.png"),
        .media_type = try alloc.dupe(u8, "image/png"),
    });
    try app.input_runtime.entities.image_tokens.append(alloc, .{
        .id = 1,
        .span = .{ .raw_start = 0, .raw_end = 10 },
    });
    app.input_runtime.stashUsageDraft();
    app.input_runtime.usage_menu.active = true;
    try feedRoutingBytes(&app, "gp");
    try std.testing.expectEqualStrings("gp", app.input_runtime.edit_state.input.items);

    // 1st Ctrl+C clears only the query and keeps /usage, stashed draft, and pending image without arming exit.
    try Runtime(RoutingFakeApp).handleByte(&app, 3, RoutingFakeApp.input_byte_limit, 100);
    try std.testing.expectEqualStrings("", app.input_runtime.edit_state.input.items);
    try std.testing.expect(app.input_runtime.usage_menu.active);
    try std.testing.expectEqual(@as(usize, 1), app.agent().pending_images.items.len);
    try std.testing.expect(app.input_runtime.usage_draft != null);
    try std.testing.expect(!app.input_runtime.gestures.ctrlCExitArmed());
    try std.testing.expect(!app.should_exit);

    // 2nd Ctrl+C closes /usage and gives back the stashed draft and image, as
    // Ctrl+D and /effort do. Arming the exit here kept /usage open behind the
    // exit hint, so it looked closed and came back when the hint timed out.
    try Runtime(RoutingFakeApp).handleByte(&app, 3, RoutingFakeApp.input_byte_limit, 150);
    try std.testing.expect(!app.input_runtime.usage_menu.active);
    try std.testing.expectEqualStrings("keep my prompt", app.input_runtime.edit_state.input.items);
    try std.testing.expectEqual(@as(usize, 1), app.agent().pending_images.items.len);
    try std.testing.expect(app.input_runtime.usage_draft == null);
    try std.testing.expect(!app.input_runtime.gestures.ctrlCExitArmed());
    try std.testing.expect(!app.should_exit);

    // 3rd Ctrl+C is the plain composer's: it arms the exit hint.
    try Runtime(RoutingFakeApp).handleByte(&app, 3, RoutingFakeApp.input_byte_limit, 200);
    try std.testing.expect(app.input_runtime.gestures.ctrlCExitArmed());
    try std.testing.expect(!app.input_runtime.usage_menu.active);
    try std.testing.expect(!app.should_exit);
}

test "Ctrl+C that closes /usage also disarms an exit armed before /usage opened" {
    const alloc = std.testing.allocator;
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();

    // A personal shortcut can open /usage while the exit hint is armed.
    try Runtime(RoutingFakeApp).handleByte(&app, 3, RoutingFakeApp.input_byte_limit, 100);
    try std.testing.expect(app.input_runtime.gestures.ctrlCExitArmed());
    app.input_runtime.usage_menu.active = true;

    try Runtime(RoutingFakeApp).handleByte(&app, 3, RoutingFakeApp.input_byte_limit, 150);
    try std.testing.expect(!app.input_runtime.usage_menu.active);
    try std.testing.expect(!app.input_runtime.gestures.ctrlCExitArmed());
    try std.testing.expect(!app.should_exit);

    try Runtime(RoutingFakeApp).handleByte(&app, 3, RoutingFakeApp.input_byte_limit, 200);
    try std.testing.expect(!app.should_exit);
}

test "Ctrl+C that closes help, settings, or /effort also disarms an exit armed before the menu opened" {
    const alloc = std.testing.allocator;
    const Menu = enum { help, settings, effort };
    for ([_]Menu{ .help, .settings, .effort }) |menu| {
        var app = try RoutingFakeApp.init(alloc);
        defer app.deinit();

        // A personal shortcut can open the menu while the exit hint is armed.
        try Runtime(RoutingFakeApp).handleByte(&app, 3, RoutingFakeApp.input_byte_limit, 100);
        try std.testing.expect(app.input_runtime.gestures.ctrlCExitArmed());
        switch (menu) {
            .help => app.input_runtime.help_menu.open(),
            .settings => app.input_runtime.settings_menu.open(),
            .effort => try app.input_runtime.openEffortMenu(alloc, "test/model", .{ .reasoning_efforts = .fromSlice(&routing_cycle_efforts) }, .auto),
        }

        try Runtime(RoutingFakeApp).handleByte(&app, 3, RoutingFakeApp.input_byte_limit, 150);
        try std.testing.expect(!app.input_runtime.help_menu.active);
        try std.testing.expect(!app.input_runtime.settings_menu.active);
        try std.testing.expect(!app.input_runtime.effort_menu.active);
        try std.testing.expect(!app.input_runtime.gestures.ctrlCExitArmed());
        try std.testing.expect(!app.should_exit);

        try Runtime(RoutingFakeApp).handleByte(&app, 3, RoutingFakeApp.input_byte_limit, 200);
        try std.testing.expect(!app.should_exit);
    }
}

test "Ctrl+C that a question or approval prompt takes ends an exit armed before the prompt opened" {
    const alloc = std.testing.allocator;
    const Prompt = enum { question, approval };
    for ([_]Prompt{ .question, .approval }) |prompt| {
        var app = try RoutingFakeApp.init(alloc);
        defer app.deinit();

        // A running turn can open the prompt while the exit hint is armed.
        try Runtime(RoutingFakeApp).handleByte(&app, 3, RoutingFakeApp.input_byte_limit, 100);
        try std.testing.expect(app.input_runtime.gestures.ctrlCExitArmed());
        switch (prompt) {
            .question => {
                const opts = [_]types.QuestionOption{
                    .{ .label = "Alpha", .description = null },
                    .{ .label = "Beta", .description = null },
                };
                const entries = [_]types.QuestionBatchEntry{
                    .{ .question = "Continue?", .options = &opts },
                };
                try app.agent().question_prompt.syncFrom(alloc, &entries);
            },
            .approval => try std.testing.expect(try app.agent().approval_prompt.syncRequest(alloc, .{ .label = "shell.run npm test" })),
        }

        try Runtime(RoutingFakeApp).handleByte(&app, 3, RoutingFakeApp.input_byte_limit, 150);
        try std.testing.expect(!app.input_runtime.gestures.ctrlCExitArmed());
        try std.testing.expect(!app.should_exit);

        try Runtime(RoutingFakeApp).handleByte(&app, 3, RoutingFakeApp.input_byte_limit, 200);
        try std.testing.expect(!app.should_exit);
    }
}

const ArmedExitSurface = enum { sign_in_code, transcript_raw, transcript_kitty, transcript_kitty_redraw };

/// Opens `surface`, arms the Ctrl+C exit as if the hint showed when the surface
/// opened, and sends Ctrl+C. The surface takes the key, so the exit must end.
fn expectSurfaceCtrlCEndsArmedExit(surface: ArmedExitSurface) !void {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var sink = try tmp.dir.createFile(std.testing.io, "armed-exit-surface.out", .{ .read = true });
    defer sink.close(io_mod.getIo());

    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    app.shell.stdout_file = sink;

    switch (surface) {
        .sign_in_code => {
            try enterPendingDecodedTestSignIn(&app, alloc);
            try std.testing.expect(app.auth.toggleSignInCodeEntry());
        },
        .transcript_raw, .transcript_kitty, .transcript_kitty_redraw => activateFullTranscriptForRoutingTest(&app),
    }
    armCtrlCExitForTest(&app.input_runtime, io_mod.milliTimestamp());
    armEscapeClearForTest(&app.input_runtime, io_mod.milliTimestamp());
    app.input_runtime.gestures = gesture_state.pressEscapeInterrupt(app.input_runtime.gestures, io_mod.milliTimestamp()).next;
    try std.testing.expect(app.input_runtime.gestures.escapeInterruptArmed());

    switch (surface) {
        .transcript_kitty => try feedRoutingBytes(&app, "\x1b[99;5u"),
        // A Kitty Ctrl+L, which the transcript takes to redraw.
        .transcript_kitty_redraw => try feedRoutingBytes(&app, "\x1b[108;5u"),
        else => try feedRoutingBytes(&app, "\x03"),
    }
    try std.testing.expect(!app.input_runtime.gestures.ctrlCExitArmed());
    try std.testing.expect(!app.input_runtime.gestures.escapeClearArmed());
    try std.testing.expect(!app.input_runtime.gestures.escapeInterruptArmed());
    try std.testing.expect(!app.should_exit);
}

test "Ctrl+C that cancels sign-in code entry ends an armed exit" {
    try expectSurfaceCtrlCEndsArmedExit(.sign_in_code);
}

test "Ctrl+C that the full transcript takes ends an armed exit" {
    try expectSurfaceCtrlCEndsArmedExit(.transcript_raw);
}

test "a Kitty Ctrl+C that the full transcript takes ends an armed exit" {
    try expectSurfaceCtrlCEndsArmedExit(.transcript_kitty);
}

test "a Kitty Ctrl+L that the full transcript takes ends an armed exit" {
    try expectSurfaceCtrlCEndsArmedExit(.transcript_kitty_redraw);
}

test "an arrow, Home, or End between two Esc presses ends the double-Esc clear, so the draft stays" {
    const alloc = std.testing.allocator;
    const esc = "\x1b[27u";
    for ([_][]const u8{ "\x1b[D", "\x1b[C", "\x1b[H", "\x1b[F" }) |key| {
        var app = try RoutingFakeApp.init(alloc);
        defer app.deinit();
        try app.input_runtime.edit_state.input.appendSlice(alloc, "draft");

        try feedRoutingBytes(&app, esc);
        try std.testing.expect(app.input_runtime.gestures.escapeClearArmed());
        try feedRoutingBytes(&app, key);
        try std.testing.expect(!app.input_runtime.gestures.escapeClearArmed());
        try feedRoutingBytes(&app, esc);
        try std.testing.expectEqualStrings("draft", app.input_runtime.edit_state.input.items);
    }
}

test "an Alt chord that fx ignores ends an armed double-Esc clear or interrupt" {
    const alloc = std.testing.allocator;
    // Alt+J names a key but has no meaning in the composer.
    const alt_j = "\x1b[106;3u";
    const esc = "\x1b[27u";

    {
        var app = try RoutingFakeApp.init(alloc);
        defer app.deinit();
        try app.input_runtime.edit_state.input.appendSlice(alloc, "draft");

        try feedRoutingBytes(&app, esc);
        try std.testing.expect(app.input_runtime.gestures.escapeClearArmed());
        try feedRoutingBytes(&app, alt_j);
        try std.testing.expect(!app.input_runtime.gestures.escapeClearArmed());
        try feedRoutingBytes(&app, esc);
        try std.testing.expectEqualStrings("draft", app.input_runtime.edit_state.input.items);
    }

    {
        var app = try RoutingFakeApp.init(alloc);
        defer app.deinit();
        app.agent().stream.active = true;

        try feedRoutingBytes(&app, esc);
        try std.testing.expect(app.input_runtime.gestures.escapeInterruptArmed());
        try feedRoutingBytes(&app, alt_j);
        try std.testing.expect(!app.input_runtime.gestures.escapeInterruptArmed());
        try feedRoutingBytes(&app, esc);
        try std.testing.expect(!app.agent().worker.cancel_requested);
        try std.testing.expect(app.agent().stream.active);
    }

    {
        var app = try RoutingFakeApp.init(alloc);
        defer app.deinit();

        try Runtime(RoutingFakeApp).handleByte(&app, 3, RoutingFakeApp.input_byte_limit, 100);
        try std.testing.expect(app.input_runtime.gestures.ctrlCExitArmed());
        try feedRoutingBytes(&app, alt_j);
        try std.testing.expect(!app.input_runtime.gestures.ctrlCExitArmed());
        try Runtime(RoutingFakeApp).handleByte(&app, 3, RoutingFakeApp.input_byte_limit, 150);
        try std.testing.expect(!app.should_exit);
    }
}

test "a mouse report or a stray paste end keeps every armed double press" {
    const alloc = std.testing.allocator;
    const esc = "\x1b[27u";
    // SGR wheel, pointer press, drag, and release, a legacy X10 wheel, and a
    // bracketed paste end with no paste: none is a key (`notAKey`), here as in
    // the agent list.
    const reports = [_][]const u8{ "\x1b[<64;10;10M", "\x1b[<0;5;2M", "\x1b[<32;6;2M", "\x1b[<0;6;2m", "\x1b[M`!!", "\x1b[201~" };

    for (reports) |report| {
        var app = try RoutingFakeApp.init(alloc);
        defer app.deinit();
        try app.input_runtime.edit_state.input.appendSlice(alloc, "draft");
        try feedRoutingBytes(&app, esc);
        try feedRoutingBytes(&app, report);
        try std.testing.expect(app.input_runtime.gestures.escapeClearArmed());
        try feedRoutingBytes(&app, esc);
        try std.testing.expectEqualStrings("", app.input_runtime.edit_state.input.items);
    }

    for (reports) |report| {
        var app = try RoutingFakeApp.init(alloc);
        defer app.deinit();
        try Runtime(RoutingFakeApp).handleByte(&app, 3, RoutingFakeApp.input_byte_limit, 100);
        try feedRoutingBytes(&app, report);
        try std.testing.expect(app.input_runtime.gestures.ctrlCExitArmed());
        try Runtime(RoutingFakeApp).handleByte(&app, 3, RoutingFakeApp.input_byte_limit, 100);
        try std.testing.expect(app.should_exit);
    }

    for (reports) |report| {
        var app = try RoutingFakeApp.init(alloc);
        defer app.deinit();
        app.agent().stream.active = true;
        try feedRoutingBytes(&app, esc);
        try feedRoutingBytes(&app, report);
        try std.testing.expect(app.input_runtime.gestures.escapeInterruptArmed());
        try feedRoutingBytes(&app, esc);
        try std.testing.expect(app.agent().worker.cancel_requested);
    }
}

test "a Kitty Esc release names no key, so it keeps an armed double-Esc clear or interrupt" {
    const alloc = std.testing.allocator;
    const esc = "\x1b[27u";
    const esc_release = "\x1b[27;1:3u";

    {
        var app = try RoutingFakeApp.init(alloc);
        defer app.deinit();
        try app.input_runtime.edit_state.input.appendSlice(alloc, "draft");
        try feedRoutingBytes(&app, esc);
        try feedRoutingBytes(&app, esc_release);
        try std.testing.expect(app.input_runtime.gestures.escapeClearArmed());
    }

    {
        var app = try RoutingFakeApp.init(alloc);
        defer app.deinit();
        app.agent().stream.active = true;
        try feedRoutingBytes(&app, esc);
        try feedRoutingBytes(&app, esc_release);
        try std.testing.expect(app.input_runtime.gestures.escapeInterruptArmed());
    }
}

test "Ctrl+C on an empty /usage detail view closes /usage without arming exit" {
    const alloc = std.testing.allocator;
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();

    app.input_runtime.usage_menu.open(
        try makeUsageTestSnapshot(alloc, &.{ "anthropic/claude-opus-4-6", "openai/gpt-5" }),
        1,
    );
    try std.testing.expect(app.input_runtime.usage_menu.openDetail(""));

    try Runtime(RoutingFakeApp).handleByte(&app, 3, RoutingFakeApp.input_byte_limit, 100);
    try std.testing.expect(!app.input_runtime.usage_menu.active);
    try std.testing.expect(!app.input_runtime.gestures.ctrlCExitArmed());
    try std.testing.expect(!app.should_exit);
}

test "U2: Ctrl+U under /usage clears only the query and preserves stashed draft images" {
    const alloc = std.testing.allocator;
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    defer app.clearPendingImages(app.agent());

    try feedRoutingBytes(&app, "draft");
    try app.agent().pending_images.append(alloc, .{
        .id = 1,
        .path = try alloc.dupe(u8, "/tmp/image.png"),
        .media_type = try alloc.dupe(u8, "image/png"),
    });
    app.input_runtime.stashUsageDraft();
    app.input_runtime.usage_menu.active = true;
    try feedRoutingBytes(&app, "gp");

    try feedRoutingBytes(&app, "\x15");
    try std.testing.expectEqualStrings("", app.input_runtime.edit_state.input.items);
    try std.testing.expect(app.input_runtime.usage_menu.active);
    try std.testing.expectEqual(@as(usize, 1), app.agent().pending_images.items.len);
}

test "U3: Ctrl+D under /usage with empty query closes /usage and restores draft without exiting" {
    const alloc = std.testing.allocator;
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();

    try feedRoutingBytes(&app, "keep draft");
    app.input_runtime.stashUsageDraft();
    app.input_runtime.usage_menu.active = true;
    try std.testing.expectEqualStrings("", app.input_runtime.edit_state.input.items);

    try Runtime(RoutingFakeApp).handleByte(&app, 4, RoutingFakeApp.input_byte_limit, 100);
    try std.testing.expect(!app.should_exit);
    try std.testing.expect(!app.input_runtime.usage_menu.active);
    try std.testing.expectEqualStrings("keep draft", app.input_runtime.edit_state.input.items);
}

test "U4: Space under /usage keeps /model and /provider queries in search without opening pickers" {
    const alloc = std.testing.allocator;
    {
        var app = try RoutingFakeApp.init(alloc);
        defer app.deinit();
        app.model_completion_values = &.{"openai/gpt-5"};
        app.input_runtime.usage_menu.active = true;

        try feedRoutingBytes(&app, "/model ");
        try std.testing.expectEqualStrings("/model ", app.input_runtime.edit_state.input.items);
        try std.testing.expect(!app.model_cache.menu.active);
        try std.testing.expectEqual(ModelPickerStage.model, app.input_runtime.picker.model_picker_stage);
        try std.testing.expect(app.input_runtime.usage_menu.active);

        try feedRoutingBytes(&app, "openai/gpt-5 ");
        try std.testing.expectEqualStrings("/model openai/gpt-5 ", app.input_runtime.edit_state.input.items);
        try std.testing.expect(!app.model_cache.menu.active);
        try std.testing.expectEqual(ModelPickerStage.model, app.input_runtime.picker.model_picker_stage);
        try std.testing.expect(app.input_runtime.usage_menu.active);
    }
    {
        var app = try RoutingFakeApp.init(alloc);
        defer app.deinit();
        app.input_runtime.usage_menu.active = true;

        try feedRoutingBytes(&app, "/provider ");
        try std.testing.expectEqualStrings("/provider ", app.input_runtime.edit_state.input.items);
        try std.testing.expect(app.input_runtime.usage_menu.active);
        try std.testing.expectEqual(picker_state.ProviderPickerStage.provider, app.input_runtime.picker.provider_picker_stage);

        try feedRoutingBytes(&app, "codex ");
        try std.testing.expectEqualStrings("/provider codex ", app.input_runtime.edit_state.input.items);
        try std.testing.expect(app.input_runtime.usage_menu.active);
        try std.testing.expectEqual(picker_state.ProviderPickerStage.provider, app.input_runtime.picker.provider_picker_stage);
    }
    {
        var app = try RoutingFakeApp.init(alloc);
        defer app.deinit();
        app.input_runtime.usage_menu.active = true;
        try feedRoutingBytes(&app, "@");
        try std.testing.expectEqual(@as(usize, 0), app.file_index_refresh_count);
        try std.testing.expectEqualStrings("@", app.input_runtime.edit_state.input.items);

        app.input_runtime.inputResetState().clearCurrent(alloc);
        try feedRoutingBytes(&app, "/h");
        try std.testing.expect(!app.input_runtime.help_menu.active);
        try std.testing.expect((try input_completion_runtime.CompletionRuntime(RoutingFakeApp).autocompleteInlineCompletion(
            &app,
            (&app).agent(),
            RoutingFakeApp.input_byte_limit,
        )) == .inactive);
    }
}

test "U5: Right arrow under /usage moves cursor and never submits provider or inline completion" {
    const alloc = std.testing.allocator;
    {
        var app = try RoutingFakeApp.init(alloc);
        defer app.deinit();
        app.input_runtime.usage_menu.active = true;
        try feedRoutingBytes(&app, "/provider codex");
        try std.testing.expectEqual("/provider codex".len, app.input_runtime.edit_state.cursor);

        try feedRoutingBytes(&app, "\x1b[C");
        try std.testing.expectEqualStrings("/provider codex", app.input_runtime.edit_state.input.items);
        try std.testing.expect(app.input_runtime.usage_menu.active);
    }
    {
        var app = try RoutingFakeApp.init(alloc);
        defer app.deinit();
        app.input_runtime.usage_menu.active = true;
        try feedRoutingBytes(&app, "/he");
        try feedRoutingBytes(&app, "\x1b[C");
        try std.testing.expectEqualStrings("/he", app.input_runtime.edit_state.input.items);
        try std.testing.expect(app.input_runtime.usage_menu.active);
    }
}

test "U6: external /usage close clears query when un-stashed and restores stashed draft" {
    const alloc = std.testing.allocator;
    {
        var app = try RoutingFakeApp.init(alloc);
        defer app.deinit();
        app.input_runtime.usage_menu.active = true;
        try feedRoutingBytes(&app, "op");
        try std.testing.expectEqualStrings("op", app.input_runtime.edit_state.input.items);

        app_commands.Handlers(RoutingFakeApp).closeFooterMenus(&app);
        try std.testing.expect(!app.input_runtime.usage_menu.active);
        try std.testing.expectEqualStrings("", app.input_runtime.edit_state.input.items);
    }
    {
        var app = try RoutingFakeApp.init(alloc);
        defer app.deinit();
        try feedRoutingBytes(&app, "keep draft");
        app.input_runtime.stashUsageDraft();
        app.input_runtime.usage_menu.active = true;
        try feedRoutingBytes(&app, "op");

        app_commands.Handlers(RoutingFakeApp).closeFooterMenus(&app);
        try std.testing.expect(!app.input_runtime.usage_menu.active);
        try std.testing.expectEqualStrings("keep draft", app.input_runtime.edit_state.input.items);
    }
}

test "U7: commandShowUsage while /usage is active preserves active menu and stashed draft" {
    const alloc = std.testing.allocator;
    const UsageCommandFakeApp = struct {
        alloc: std.mem.Allocator,
        auth: auth_runtime.Runtime = .{},
        input_runtime: core_input_runtime.Runtime = .{},
        shell: transcript_runtime.TranscriptRuntime = .{},
        usage_dashboard: usage.Dashboard,
        main_agent: struct {
            stream: types.StreamState = .{},
        } = .{},
        notice_write_count: usize = 0,

        pub fn agent(self: *@This()) *@FieldType(@This(), "main_agent") {
            return &self.main_agent;
        }
        pub fn writeDomainNotice(self: *@This(), _: types.SemanticNotice, _: bool) !void {
            self.notice_write_count += 1;
        }
    };
    var app = UsageCommandFakeApp{
        .alloc = alloc,
        .usage_dashboard = usage.Dashboard.init(alloc, usage_host.unset),
    };
    defer {
        app.auth.deinit(alloc);
        app.usage_dashboard.deinit();
        app.input_runtime.deinit(alloc);
        app.shell.deinit(alloc);
    }

    try app.input_runtime.textReplacementState().replace(alloc, "keep draft");
    app.input_runtime.stashUsageDraft();
    app.input_runtime.usage_menu.active = true;
    try app.input_runtime.textReplacementState().replace(alloc, "op");

    try app_commands.Handlers(UsageCommandFakeApp).commandShowUsage(@ptrCast(&app));

    try std.testing.expect(app.input_runtime.usage_menu.active);
    try std.testing.expectEqualStrings("op", app.input_runtime.edit_state.input.items);
    try std.testing.expect(app.input_runtime.usage_draft != null);
    try std.testing.expectEqualStrings("keep draft", app.input_runtime.usage_draft.?.edit.input.items);
}

test "U8: composerBorrowedAsQuery is true under /usage and pasted $demo does not open skills menu" {
    const alloc = std.testing.allocator;
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    const skills = [_]skill_runtime.Skill{.{
        .name = "demo",
        .description = "demo",
        .path = "/tmp/demo/SKILL.md",
        .source = .workspace_shared,
    }};
    app.skills.items = @constCast(&skills);
    app.input_runtime.usage_menu.active = true;

    try std.testing.expect(input_paste_runtime.PasteEditRuntime(RoutingFakeApp).composerBorrowedAsQuery(&app));
    try input_paste_runtime.PasteEditRuntime(RoutingFakeApp).handlePastedBytes(&app, (&app).agent(), "$demo", RoutingFakeApp.input_byte_limit);
    try std.testing.expect(!app.skills.menu.active);
    try std.testing.expectEqualStrings("$demo", app.input_runtime.edit_state.input.items);
}

test "U9: Ctrl+C with empty search under /usage and no draft closes /usage without arming exit" {
    const alloc = std.testing.allocator;
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();

    app.input_runtime.usage_menu.active = true;
    try std.testing.expectEqualStrings("", app.input_runtime.edit_state.input.items);

    try Runtime(RoutingFakeApp).handleByte(&app, 3, RoutingFakeApp.input_byte_limit, 100);
    try std.testing.expect(!app.input_runtime.usage_menu.active);
    try std.testing.expectEqualStrings("", app.input_runtime.edit_state.input.items);
    try std.testing.expect(!app.input_runtime.gestures.ctrlCExitArmed());
    try std.testing.expect(!app.should_exit);
}

test "app_input_runtime decoded kitty Backspace edits the draft without cancelling" {
    const alloc = std.testing.allocator;
    const sequences = [_][]const u8{ "\x1b[127u", "\x1b[127;1u" };

    for (sequences) |sequence| {
        var app = try RoutingFakeApp.init(alloc);
        defer app.deinit();
        app.agent().stream.active = true;
        try feedRoutingBytes(&app, "draft");

        try feedRoutingBytes(&app, sequence);

        try std.testing.expectEqualStrings("draf", app.input_runtime.edit_state.input.items);
        try std.testing.expect(!app.agent().worker.cancel_requested);
        try std.testing.expect(app.agent().stream.active);
        try std.testing.expect(!app.terminal_input_runtime.terminal_action_decoder.cancel_pending);
    }
}

test "app_input_runtime idle terminal ingress stays fast with a maximum composer draft" {
    const alloc = std.testing.allocator;
    const input_limits: paste_framing.InputLimits = .{};
    const idle_poll_count: usize = 4096;
    const max_elapsed_ms: i64 = 1000;

    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    try app.input_runtime.edit_state.input.appendNTimes(
        alloc,
        'x',
        input_limits.composer_bytes,
    );
    try std.testing.expect(app.input_runtime.edit_state.moveEnd());

    try std.testing.expect(
        app.input_runtime.picker.activeFilePickerQuery(
            &app.input_runtime.edit_state,
        ) == null,
    );

    var ingress = input_action.TerminalInputIngress{};
    std.mem.doNotOptimizeAway(&ingress);
    const started = std.Io.Clock.Timestamp.now(std.testing.io, .awake);
    for (0..idle_poll_count) |_| {
        const replay = try Runtime(RoutingFakeApp).handleTerminalInputIngressWithLimits(
            &app,
            ingress,
            input_limits,
            100,
        );
        try std.testing.expect(replay == null);
    }
    const elapsed_ms = started.durationTo(
        std.Io.Clock.Timestamp.now(std.testing.io, .awake),
    ).raw.toMilliseconds();

    try std.testing.expect(elapsed_ms < max_elapsed_ms);
}

test "app_input_runtime remapped ctrl+c reaches prompt cancellation" {
    const alloc = std.testing.allocator;

    {
        var app = try RoutingFakeApp.init(alloc);
        defer app.deinit();
        try std.testing.expect(try app.agent().approval_prompt.syncRequest(alloc, .{ .label = "shell.run npm test" }));

        try feedRoutingBytes(&app, "\x1b[99;5u");

        try std.testing.expectEqual(ToolPermissionDecision.deny, app.agent().worker.submitted_permission.?);
        try std.testing.expect(!app.agent().approval_prompt.isActive());
    }

    {
        var app = try RoutingFakeApp.init(alloc);
        defer app.deinit();
        app.agent().stream.active = true;
        const opts = [_]types.QuestionOption{
            .{ .label = "Alpha", .description = null },
        };
        const entries = [_]types.QuestionBatchEntry{
            .{ .question = "Continue?", .options = &opts },
        };
        try app.agent().question_prompt.syncFrom(alloc, &entries);

        try feedRoutingBytes(&app, "\x1b[99;5u");

        try std.testing.expect(app.agent().worker.question_cancelled);
        try std.testing.expect(!app.agent().question_prompt.isActive());
        try std.testing.expect(!app.agent().stream.active);
        try std.testing.expect(app.agent().worker.cancel_requested);
        try std.testing.expect(app.agent().worker.cancel_requested_when_question_cancelled);
        try std.testing.expectEqual(transcript_runtime.RawEntryClass.question_resolution, app.last_replaceable_class);
    }
}

test "app_input_runtime ctrl+g invokes upgrade shortcut without composer mutation" {
    const alloc = std.testing.allocator;
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();

    try Runtime(RoutingFakeApp).handleByte(&app, ctrl_g_upgrade_byte, RoutingFakeApp.input_byte_limit, 100);

    try std.testing.expectEqual(@as(usize, 1), app.upgrade_apply_count);
    try std.testing.expectEqual(@as(usize, 0), app.upgrade_denied_count);
    try std.testing.expectEqual(@as(usize, 0), app.input_runtime.edit_state.input.items.len);
    try std.testing.expectEqual(@as(usize, 0), app.submitted_prompt_count);
}

test "app_input_runtime immediate ctrl+g follows bare Escape" {
    const alloc = std.testing.allocator;
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();

    try feedRoutingBytes(&app, "\x1b\x07");

    try std.testing.expectEqual(@as(usize, 1), app.upgrade_apply_count);
    try std.testing.expectEqual(@as(usize, 0), app.upgrade_denied_count);
    try std.testing.expectEqual(@as(u8, 0), app.terminal_input_runtime.terminal_action_decoder.stage);
}

test "app_input_runtime ctrl+r no longer invokes the ready upgrade shortcut" {
    const alloc = std.testing.allocator;
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();

    try Runtime(RoutingFakeApp).handleByte(&app, 18, RoutingFakeApp.input_byte_limit, 100);

    try std.testing.expectEqual(@as(usize, 0), app.upgrade_apply_count);
    try std.testing.expectEqual(@as(usize, 0), app.upgrade_denied_count);
}

test "app_input_runtime ctrl+z suspends to job control without composer mutation" {
    const alloc = std.testing.allocator;
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();

    try app.input_runtime.edit_state.input.appendSlice(alloc, "draft");
    app.input_runtime.edit_state.cursor = app.input_runtime.edit_state.input.items.len;

    try Runtime(RoutingFakeApp).handleByte(&app, 26, RoutingFakeApp.input_byte_limit, 100);

    try std.testing.expectEqual(@as(usize, 1), app.suspend_count);
    try std.testing.expectEqualStrings("draft", app.input_runtime.edit_state.input.items);
    try std.testing.expectEqual(@as(usize, 0), app.submitted_prompt_count);
}

test "app_input_runtime ctrl+z is inert mid-escape sequence" {
    const alloc = std.testing.allocator;
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();

    try Runtime(RoutingFakeApp).handleByte(&app, 0x1b, RoutingFakeApp.input_byte_limit, 100);
    try Runtime(RoutingFakeApp).handleByte(&app, 26, RoutingFakeApp.input_byte_limit, 100);

    try std.testing.expectEqual(@as(usize, 0), app.suspend_count);
}

test "app_input_runtime immediate Ctrl-A follows bare Escape" {
    const alloc = std.testing.allocator;
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    try app.input_runtime.textReplacementState().replace(alloc, "abc");

    try feedRoutingBytes(&app, "\x1b\x01X");

    try std.testing.expectEqualStrings("Xabc", app.input_runtime.edit_state.input.items);
    try std.testing.expectEqual(@as(usize, 1), app.input_runtime.edit_state.cursor);
    try std.testing.expectEqual(@as(u8, 0), app.terminal_input_runtime.terminal_action_decoder.stage);
}

test "app_input_runtime immediate Ctrl-U follows slash completion Escape" {
    const alloc = std.testing.allocator;
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    try app.input_runtime.textReplacementState().replace(alloc, "/");

    try feedRoutingBytes(&app, "\x1b\x15after");

    try std.testing.expectEqualStrings("after", app.input_runtime.edit_state.input.items);
    try std.testing.expectEqual(@as(usize, 5), app.input_runtime.edit_state.cursor);
    try std.testing.expectEqual(@as(u8, 0), app.terminal_input_runtime.terminal_action_decoder.stage);
}

test "app_input_runtime Ctrl-X is inert after bare Escape" {
    const alloc = std.testing.allocator;
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();

    try feedRoutingBytes(&app, "\x1b\x18");

    try std.testing.expectEqual(@as(usize, 0), app.subagents.toggle_view_calls);
    try std.testing.expectEqual(@as(usize, 0), app.input_runtime.edit_state.input.items.len);
    try std.testing.expectEqual(@as(u8, 0), app.terminal_input_runtime.terminal_action_decoder.stage);
}

test "app_input_runtime ctrl+d exits on an empty idle composer" {
    const alloc = std.testing.allocator;
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();

    try std.testing.expect(!app.should_exit);

    try Runtime(RoutingFakeApp).handleByte(&app, 4, RoutingFakeApp.input_byte_limit, 100);

    try std.testing.expect(app.should_exit);
    try std.testing.expectEqual(
        app_session_runtime.ResumeHandoffIntent.requested,
        app.agent().session_persistence.resume_handoff_intent,
    );
}

test "app_input_runtime ctrl+d deletes forward when the composer holds a draft" {
    const alloc = std.testing.allocator;
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();

    try app.input_runtime.edit_state.input.appendSlice(alloc, "draft");
    app.input_runtime.edit_state.cursor = 0;

    try Runtime(RoutingFakeApp).handleByte(&app, 4, RoutingFakeApp.input_byte_limit, 100);

    try std.testing.expect(!app.should_exit);
    try std.testing.expectEqualStrings("raft", app.input_runtime.edit_state.input.items);
}

test "app_input_runtime ctrl+d does not exit while a response is streaming" {
    const alloc = std.testing.allocator;
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    app.agent().stream.active = true;

    try Runtime(RoutingFakeApp).handleByte(&app, 4, RoutingFakeApp.input_byte_limit, 100);

    try std.testing.expect(!app.should_exit);
}

test "app_input_runtime ctrl+g is denied while stream or modal owns state" {
    const alloc = std.testing.allocator;

    {
        var app = try RoutingFakeApp.init(alloc);
        defer app.deinit();
        app.agent().stream.active = true;

        try Runtime(RoutingFakeApp).handleByte(&app, ctrl_g_upgrade_byte, RoutingFakeApp.input_byte_limit, 100);

        try std.testing.expectEqual(@as(usize, 0), app.upgrade_apply_count);
        try std.testing.expectEqual(@as(usize, 1), app.upgrade_denied_count);
        try std.testing.expect(std.mem.find(u8, app.transcript.items, "response finishes") != null);
    }

    {
        var app = try RoutingFakeApp.init(alloc);
        defer app.deinit();
        const opts = [_]types.QuestionOption{
            .{ .label = "Alpha", .description = null },
        };
        const entries = [_]types.QuestionBatchEntry{
            .{ .question = "Continue?", .options = &opts },
        };
        try app.agent().question_prompt.syncFrom(alloc, &entries);

        try Runtime(RoutingFakeApp).handleByte(&app, ctrl_g_upgrade_byte, RoutingFakeApp.input_byte_limit, 100);

        try std.testing.expectEqual(@as(usize, 0), app.upgrade_apply_count);
        try std.testing.expectEqual(@as(usize, 1), app.upgrade_denied_count);
        try std.testing.expect(app.agent().question_prompt.isActive());
    }
}

test "app_input_runtime ctrl+c drops an active approval amendment" {
    const alloc = std.testing.allocator;
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    try std.testing.expect(try app.agent().approval_prompt.syncRequest(alloc, .{
        .label = "shell.run npm test",
    }));

    try feedRoutingBytes(&app, "\tsummarize the result");
    try std.testing.expect(app.agent().approval_prompt.isAmending());
    try std.testing.expectEqualStrings(
        "summarize the result",
        app.agent().approval_prompt.decision.selectedDraft(),
    );

    try feedRoutingBytes(&app, "\x1b[99;5u");

    try std.testing.expectEqual(ToolPermissionDecision.deny, app.agent().worker.submitted_permission.?);
    try std.testing.expectEqual(@as(usize, 0), app.agent().worker.submitted_permission_feedback_len);
}

test "app_input_runtime ctrl+c clears an image-only draft" {
    const alloc = std.testing.allocator;
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    try app.agent().pending_images.append(alloc, .{
        .id = 1,
        .path = try alloc.dupe(u8, "/tmp/image.png"),
        .media_type = try alloc.dupe(u8, "image/png"),
    });
    try app.input_runtime.textReplacementState().replace(alloc, "[Image #1]");

    try Runtime(RoutingFakeApp).handleByte(&app, 3, RoutingFakeApp.input_byte_limit, 100);

    try std.testing.expectEqualStrings("", app.input_runtime.edit_state.input.items);
    try std.testing.expectEqual(@as(usize, 0), app.agent().pending_images.items.len);
    try Runtime(RoutingFakeApp).handleByte(&app, '\r', RoutingFakeApp.input_byte_limit, 100);
    try std.testing.expectEqual(@as(usize, 0), app.submitted_prompt_count);
}

test "Escape dismisses idle compaction feedback without clearing the draft or cancelling a turn" {
    const alloc = std.testing.allocator;
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    try app.input_runtime.textReplacementState().replace(alloc, "keep this draft");
    const id = app.agent().worker.compaction.begin(.manual, null, 1);
    app.agent().worker.compaction.settle(id, .{ .outcome = .failed }, 2);
    try Runtime(RoutingFakeApp).resolveEscape(&app, (&app).agent(), false, 3);
    try std.testing.expect(app.agent().worker.compaction.snapshot.operation.?.dismissed);
    try std.testing.expectEqualStrings("keep this draft", app.input_runtime.edit_state.input.items);
    try std.testing.expect(!app.agent().worker.cancel_requested);
    try std.testing.expect(!app.input_runtime.gestures.escapeClearArmed());
    try std.testing.expect(app.shell.render_requests.hasReason(.footer));
}

test "app_input_runtime double escape clears an image-only draft" {
    const alloc = std.testing.allocator;
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    try app.agent().pending_images.append(alloc, .{
        .id = 1,
        .path = try alloc.dupe(u8, "/tmp/image.png"),
        .media_type = try alloc.dupe(u8, "image/png"),
    });
    try app.input_runtime.textReplacementState().replace(alloc, "[Image #1]");

    try Runtime(RoutingFakeApp).resolveEscape(&app, (&app).agent(), false, 1);
    try std.testing.expectEqual(
        @as(?i64, 1),
        app.input_runtime.gestures.escapeClearArmedAt(),
    );
    try Runtime(RoutingFakeApp).resolveEscape(&app, (&app).agent(), false, 2);

    try std.testing.expectEqualStrings("", app.input_runtime.edit_state.input.items);
    try std.testing.expectEqual(@as(usize, 0), app.agent().pending_images.items.len);
    try std.testing.expect(!app.input_runtime.gestures.escapeClearArmed());
}

test "app_input_runtime owns pending image discard and release" {
    const alloc = std.testing.allocator;
    const PendingImageLifecycleApp = struct {
        alloc: std.mem.Allocator,
        input_runtime: core_input_runtime.Runtime = .{},
        main_agent: struct {
            pending_images: std.ArrayList(types.ImageAttachment) = .empty,
        } = .{},

        pub fn agent(self: anytype) @TypeOf(&self.main_agent) {
            return &self.main_agent;
        }
    };

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    {
        var source = try tmp.dir.createFile(std.testing.io, "pending.png", .{});
        defer source.close(std.testing.io);
        try source.writeStreamingAll(std.testing.io, "\x89PNG\r\n\x1a\npending");
    }
    const source_path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "pending.png");
    defer alloc.free(source_path);
    const snapshot_root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(snapshot_root);
    const snapshot_dir = try std.Io.Dir.path.join(alloc, &.{ snapshot_root, "snapshots" });
    defer alloc.free(snapshot_dir);

    var app = PendingImageLifecycleApp{ .alloc = alloc };
    defer app.agent().pending_images.deinit(alloc);
    app.input_runtime.vertical_navigation.preferred_column = 6;
    try app.agent().pending_images.append(alloc, .{
        .id = 1,
        .path = try alloc.dupe(u8, source_path),
        .media_type = try alloc.dupe(u8, "image/png"),
    });
    try image_attachments.captureImageSnapshot(
        alloc,
        &app.agent().pending_images.items[0],
        snapshot_dir,
    );
    const discarded_path = try alloc.dupe(
        u8,
        app.agent().pending_images.items[0].snapshot_path.?,
    );
    defer alloc.free(discarded_path);

    Runtime(PendingImageLifecycleApp).clearPendingImages(&app, (&app).agent());

    try std.testing.expect(app.input_runtime.vertical_navigation.preferredColumn() == null);
    try std.testing.expectEqual(@as(usize, 0), app.agent().pending_images.items.len);
    try std.testing.expectError(
        error.FileNotFound,
        std.Io.Dir.openFileAbsolute(std.testing.io, discarded_path, .{}),
    );

    try app.agent().pending_images.append(alloc, .{
        .id = 2,
        .path = try alloc.dupe(u8, source_path),
        .media_type = try alloc.dupe(u8, "image/png"),
    });
    try image_attachments.captureImageSnapshot(
        alloc,
        &app.agent().pending_images.items[0],
        snapshot_dir,
    );
    const released_path = try alloc.dupe(
        u8,
        app.agent().pending_images.items[0].snapshot_path.?,
    );
    defer alloc.free(released_path);

    Runtime(PendingImageLifecycleApp).releasePendingImages(&app, (&app).agent());

    try std.testing.expectEqual(@as(usize, 0), app.agent().pending_images.items.len);
    var released = try std.Io.Dir.openFileAbsolute(std.testing.io, released_path, .{});
    released.close(std.testing.io);
}

fn currentQuestionChoiceForRoutingTest(prompt: *const question_prompt.QuestionPrompt) u8 {
    return prompt.entries.items[prompt.current_index].choice_index;
}

fn feedRoutingBytes(app: *RoutingFakeApp, bytes: []const u8) !void {
    return feedRoutingBytesWithLimit(app, bytes, RoutingFakeApp.input_byte_limit);
}

fn feedRoutingBytesWithLimit(app: *RoutingFakeApp, bytes: []const u8, max_input_len: usize) !void {
    for (bytes) |byte| {
        try Runtime(RoutingFakeApp).handleByte(app, byte, max_input_len, 100);
    }
    try Runtime(RoutingFakeApp).settleTerminalPasteDeliveryEpochWithLimits(
        app,
        agents.screenAgentOf(app),
        paste_framing.InputLimits.single(max_input_len),
    );
}

fn primeComposerHistoryForTest(comptime App: type, app: *App, draft: []const u8) !void {
    try app.input_runtime.composer_history.installTextEntries(
        app.alloc,
        &.{"history entry"},
    );
    try app.input_runtime.textReplacementState().replace(app.alloc, draft);
    try input_completion_runtime.CompletionRuntime(App).navigatePromptHistory(app, agents.screenAgentOf(app), -1);
}

test "prompt history movement starts a new text undo episode" {
    const alloc = std.testing.allocator;
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();

    try app.input_runtime.composer_history.installTextEntries(
        alloc,
        &.{"history entry"},
    );
    try app.input_runtime.insertionState().insertSlice(alloc, "draft", .preserve);
    try input_completion_runtime.CompletionRuntime(RoutingFakeApp).navigatePromptHistory(&app, (&app).agent(), -1);

    try std.testing.expectEqualStrings("history entry", app.input_runtime.edit_state.input.items);
    try std.testing.expect(!(try app.input_runtime.undoState().undo(alloc)));
}

fn openRoutingModelMenu(app: *RoutingFakeApp, model_ids: []const []const u8) !void {
    const menu = &app.model_cache.menu;
    menu.active = true;
    menu.load_state = .ready;
    for (model_ids) |model_id| {
        const owned_id = try app.alloc.dupe(u8, model_id);
        var item_owns_id = false;
        errdefer if (!item_owns_id) app.alloc.free(owned_id);
        const provider_end = std.mem.findScalar(u8, owned_id, '/') orelse owned_id.len;
        const provider = owned_id[0..provider_end];
        try menu.items.append(app.alloc, .{
            .id = owned_id,
            .provider = provider,
            .capabilities = app.resolvedModelCapabilities(owned_id),
        });
        item_owns_id = true;
    }
}

fn openRoutingAuthPicker(app: *RoutingFakeApp) !void {
    app.auth.source_inventory.insert(.vercel_oidc_token);
    app.auth.source_inventory.insert(.ai_gateway_api_key);
    app.auth.openPicker(app.alloc);
    try std.testing.expect(app.auth.movePicker(1));
    try std.testing.expectEqual(@as(usize, 4), app.auth.pickerView().choiceCount());
    try std.testing.expectEqual(@as(usize, 1), app.auth.pickerView().selectedIndex());
}

const RoutingDecisionKind = enum { question, approval };

fn activateRoutingDecision(app: *RoutingFakeApp, kind: RoutingDecisionKind) !void {
    switch (kind) {
        .question => {
            const options = [_]types.QuestionOption{
                .{ .label = "Alpha", .description = null },
                .{ .label = "Beta", .description = null },
            };
            const entries = [_]types.QuestionBatchEntry{
                .{ .question = "Continue?", .options = &options },
            };
            try agents.screenAgentOf(app).question_prompt.syncFrom(app.alloc, &entries);
        },
        .approval => try std.testing.expect(try agents.screenAgentOf(app).approval_prompt.syncRequest(app.alloc, .{
            .label = "shell.run npm test",
        })),
    }
}

test "app_input_runtime ctrl+w kills whitespace-delimited text and redraws only when changed" {
    const alloc = std.testing.allocator;

    {
        var app = try RoutingFakeApp.init(alloc);
        defer app.deinit();
        try primeComposerHistoryForTest(RoutingFakeApp, &app, "draft");
        try app.input_runtime.textReplacementState().replace(alloc, "foo-bar");
        app.input_runtime.vertical_navigation.preferred_column = 7;
        app.shell.render_requests.clearReason(.footer);

        try feedRoutingBytes(&app, "\x17");
        try std.testing.expectEqualStrings("", app.input_runtime.edit_state.input.items);
        try std.testing.expectEqualStrings("foo-bar", app.input_runtime.kill_ring.text.items);
        try std.testing.expectEqual(@as(?usize, 0), app.input_runtime.composer_history.activeIndex());
        try std.testing.expectEqualStrings("draft", app.input_runtime.composer_history.draftText().?);
        try std.testing.expectEqual(@as(?usize, null), app.input_runtime.vertical_navigation.preferredColumn());
        try std.testing.expect(app.shell.render_requests.hasReason(.footer));

        app.shell.render_requests.clearReason(.footer);
        try feedRoutingBytes(&app, "\x19");
        try std.testing.expectEqualStrings("foo-bar", app.input_runtime.edit_state.input.items);
        try std.testing.expectEqual(@as(?usize, 0), app.input_runtime.composer_history.activeIndex());
        try std.testing.expectEqualStrings("draft", app.input_runtime.composer_history.draftText().?);
        try std.testing.expect(app.shell.render_requests.hasReason(.footer));
    }

    {
        var app = try RoutingFakeApp.init(alloc);
        defer app.deinit();
        try app.input_runtime.edit_state.input.appendSlice(alloc, "unchanged");
        try app.input_runtime.kill_ring.text.appendSlice(alloc, "existing kill");
        app.input_runtime.vertical_navigation.preferred_column = 7;
        app.shell.render_requests.clearReason(.footer);

        try feedRoutingBytes(&app, "\x17");
        try std.testing.expectEqualStrings("unchanged", app.input_runtime.edit_state.input.items);
        try std.testing.expectEqualStrings("existing kill", app.input_runtime.kill_ring.text.items);
        try std.testing.expectEqual(@as(?usize, null), app.input_runtime.vertical_navigation.preferredColumn());
        try std.testing.expect(!app.shell.render_requests.hasReason(.footer));
    }
}

test "app_input_runtime composer control aliases move, delete, and preserve process state" {
    const alloc = std.testing.allocator;
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    try app.input_runtime.textReplacementState().replace(alloc, "abcd");

    try feedRoutingBytes(&app, "\x02");
    try std.testing.expectEqual(@as(usize, 3), app.input_runtime.edit_state.cursor);

    try feedRoutingBytes(&app, "\x02");
    try feedRoutingBytes(&app, "\x06");
    try Runtime(RoutingFakeApp).handleByte(&app, 'X', RoutingFakeApp.input_byte_limit, 100);
    try std.testing.expectEqualStrings("abcXd", app.input_runtime.edit_state.input.items);
    try std.testing.expectEqual(@as(usize, 4), app.input_runtime.edit_state.cursor);

    try feedRoutingBytes(&app, "\x04");
    try std.testing.expectEqualStrings("abcX", app.input_runtime.edit_state.input.items);
    try std.testing.expectEqual(@as(usize, 4), app.input_runtime.edit_state.cursor);
    try std.testing.expect(!app.should_exit);

    app.input_runtime.inputResetState().clearCurrent(alloc);
    app.shell.render_requests.clearReason(.footer);
    try feedRoutingBytes(&app, "\x04");
    try std.testing.expectEqualStrings("", app.input_runtime.edit_state.input.items);
    try std.testing.expect(app.should_exit);
    try std.testing.expectEqual(@as(usize, 0), app.submitted_prompt_count);
}

test "app_input_runtime ctrl+n navigates prompt history directly" {
    const alloc = std.testing.allocator;
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    try app.input_runtime.composer_history.installTextEntries(alloc, &.{ "older", "newer" });
    try app.input_runtime.textReplacementState().replace(alloc, "draft");
    armCtrlCExitForTest(&app.input_runtime, 123);

    // Enter history at the oldest entry, then ctrl+n steps newer and past the
    // end back to the draft.
    try input_completion_runtime.CompletionRuntime(RoutingFakeApp).navigatePromptHistory(&app, (&app).agent(), -1);
    try input_completion_runtime.CompletionRuntime(RoutingFakeApp).navigatePromptHistory(&app, (&app).agent(), -1);
    try std.testing.expectEqualStrings("older", app.input_runtime.edit_state.input.items);

    try feedRoutingBytes(&app, "\x0e");
    try std.testing.expectEqualStrings("newer", app.input_runtime.edit_state.input.items);
    try std.testing.expect(!app.input_runtime.gestures.ctrlCExitArmed());

    try feedRoutingBytes(&app, "\x0e");
    try std.testing.expectEqualStrings("draft", app.input_runtime.edit_state.input.items);
}

fn setRoutingModelMenuReady(app: *RoutingFakeApp, model_ids: []const []const u8) !void {
    app.model_cache.menu.load_state = .ready;
    for (model_ids) |model_id| {
        const owned_id = try app.alloc.dupe(u8, model_id);
        errdefer app.alloc.free(owned_id);
        const provider_end = std.mem.findScalar(u8, owned_id, '/') orelse owned_id.len;
        try app.model_cache.menu.items.append(app.alloc, .{
            .id = owned_id,
            .provider = owned_id[0..provider_end],
            .capabilities = app.resolvedModelCapabilities(owned_id),
        });
    }
}

/// Fixture model that offers both effort and Fast mode choices.
const routing_staged_model = "test/staged-model";
const routing_staged_efforts = [_]types.ReasoningEffort{types.ReasoningEffort.literal("future-tier")};

/// Stashes `draft` behind the Ctrl+P catalog and picks the staged fixture
/// model, leaving its inline effort stage open in the borrowed composer.
fn enterRoutingShortcutEffortStage(app: *RoutingFakeApp, draft: []const u8, cursor: usize) !void {
    app.setGatewayControls(routing_staged_model, &routing_staged_efforts, true);
    try app.input_runtime.textReplacementState().replace(app.alloc, draft);
    app.input_runtime.edit_state.cursor = cursor;
    try feedRoutingBytes(app, "\x10");
    try setRoutingModelMenuReady(app, &.{routing_staged_model});
    try Runtime(RoutingFakeApp).handleByte(app, '\r', RoutingFakeApp.input_byte_limit, 100);
}

test "app_input_runtime ctrl+p opens the model catalog and escape restores the draft" {
    const alloc = std.testing.allocator;
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    try app.input_runtime.textReplacementState().replace(alloc, "keep this draft");
    app.input_runtime.edit_state.cursor = 4;

    try feedRoutingBytes(&app, "\x10");

    try std.testing.expect(app.model_cache.menu.active);
    try std.testing.expectEqualStrings("", app.input_runtime.edit_state.input.items);
    try std.testing.expect(app.input_runtime.model_picker_draft != null);

    try Runtime(RoutingFakeApp).resolveEscape(&app, (&app).agent(), false, 1);

    try std.testing.expect(!app.model_cache.menu.active);
    try std.testing.expectEqualStrings("keep this draft", app.input_runtime.edit_state.input.items);
    try std.testing.expectEqual(@as(usize, 4), app.input_runtime.edit_state.cursor);
    try std.testing.expect(app.input_runtime.model_picker_draft == null);
    try std.testing.expectEqual(@as(usize, 0), app.preference_commit_count);
}

test "app_input_runtime ctrl+p catalog enter offers the effort and fast stages before restoring the draft" {
    const alloc = std.testing.allocator;
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    try enterRoutingShortcutEffortStage(&app, "draft survives", 3);

    // The shortcut continues into the same effort stage `/model` offers,
    // keeping the draft stashed while the stages borrow the composer.
    try std.testing.expect(!app.model_cache.menu.active);
    try std.testing.expectEqualStrings("/model " ++ routing_staged_model ++ " ", app.input_runtime.edit_state.input.items);
    try std.testing.expectEqual(picker_state.ModelPickerStage.effort, app.input_runtime.picker.model_picker_stage);
    try std.testing.expect(app.input_runtime.model_picker_draft != null);
    try std.testing.expectEqual(@as(usize, 0), app.preference_commit_count);

    try feedRoutingBytes(&app, "future");
    try Runtime(RoutingFakeApp).handleByte(&app, '\r', RoutingFakeApp.input_byte_limit, 100);
    try std.testing.expectEqual(picker_state.ModelPickerStage.fast, app.input_runtime.picker.model_picker_stage);
    try std.testing.expect(app.input_runtime.model_picker_draft != null);
    try std.testing.expectEqual(@as(usize, 0), app.preference_commit_count);

    // Fast is preselected; choosing normal proves the stage decides.
    try feedRoutingBytes(&app, "normal");
    try Runtime(RoutingFakeApp).handleByte(&app, '\r', RoutingFakeApp.input_byte_limit, 100);

    try std.testing.expectEqualStrings(routing_staged_model, app.selected_model.items);
    try std.testing.expectEqual(@as(usize, 1), app.preference_commit_count);
    try std.testing.expectEqual(routing_staged_efforts[0], app.last_preference_effort.?);
    try std.testing.expectEqual(false, app.last_preference_fast_mode.?);
    try std.testing.expectEqual(picker_state.ModelPickerStage.model, app.input_runtime.picker.model_picker_stage);
    try std.testing.expect(!app.input_runtime.picker.hasPendingModelPickerSelection());
    try std.testing.expectEqualStrings("draft survives", app.input_runtime.edit_state.input.items);
    try std.testing.expectEqual(@as(usize, 3), app.input_runtime.edit_state.cursor);
    try std.testing.expect(app.input_runtime.model_picker_draft == null);
}

test "app_input_runtime ctrl+p inline stages back out to the draft without changing the model" {
    const alloc = std.testing.allocator;
    const Exit = enum { escape, ctrl_p, ctrl_u, paste_before_query };
    for ([_]Exit{ .escape, .ctrl_p, .ctrl_u, .paste_before_query }) |exit| {
        var app = try RoutingFakeApp.init(alloc);
        defer app.deinit();
        try enterRoutingShortcutEffortStage(&app, "keep me", 2);
        try std.testing.expectEqual(picker_state.ModelPickerStage.effort, app.input_runtime.picker.model_picker_stage);

        switch (exit) {
            .escape => {
                try Runtime(RoutingFakeApp).handleByte(&app, 0x1b, RoutingFakeApp.input_byte_limit, 100);
                try Runtime(RoutingFakeApp).flushPendingEscape(&app, (&app).agent(), 0);
            },
            .ctrl_p => try feedRoutingBytes(&app, "\x10"),
            .ctrl_u => try feedRoutingBytes(&app, "\x15"),
            // The paste completes at the delivery epoch, after ingress.
            .paste_before_query => {
                try feedRoutingBytes(&app, "\x01");
                try feedRoutingBytes(&app, "\x1b[200~x\x1b[201~");
            },
        }

        try std.testing.expect(!app.model_cache.menu.active);
        try std.testing.expectEqualStrings("keep me", app.input_runtime.edit_state.input.items);
        try std.testing.expectEqual(@as(usize, 2), app.input_runtime.edit_state.cursor);
        try std.testing.expect(app.input_runtime.model_picker_draft == null);
        try std.testing.expect(!app.input_runtime.picker.hasPendingModelPickerSelection());
        try std.testing.expectEqualStrings("test/model", app.selected_model.items);
        try std.testing.expectEqual(@as(usize, 0), app.preference_commit_count);
    }
}

test "app_input_runtime ctrl+p model stage never submits the borrowed composer" {
    const alloc = std.testing.allocator;
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    defer app.clearPendingImages(app.agent());
    try app.agent().pending_images.append(alloc, .{
        .id = 1,
        .path = try alloc.dupe(u8, "/tmp/image.png"),
        .media_type = try alloc.dupe(u8, "image/png"),
    });
    try enterRoutingShortcutEffortStage(&app, "draft [Image #1]", "draft [Image #1]".len);

    // Left steps back to the inline model stage. Enter on a query that
    // matches no model must not run it as a `/model` command, which would
    // clear the stashed draft's pending image.
    try feedRoutingBytes(&app, "\x1b[D");
    try feedRoutingBytes(&app, "zz");
    try Runtime(RoutingFakeApp).handleByte(&app, '\r', RoutingFakeApp.input_byte_limit, 100);

    try std.testing.expect(app.last_command == null);
    try std.testing.expectEqual(@as(usize, 1), app.agent().pending_images.items.len);
    try std.testing.expectEqualStrings("/model " ++ routing_staged_model ++ "zz", app.input_runtime.edit_state.input.items);
    try std.testing.expect(app.input_runtime.model_picker_draft != null);

    try Runtime(RoutingFakeApp).handleByte(&app, 0x1b, RoutingFakeApp.input_byte_limit, 100);
    try Runtime(RoutingFakeApp).flushPendingEscape(&app, (&app).agent(), 0);

    try std.testing.expectEqualStrings("draft [Image #1]", app.input_runtime.edit_state.input.items);
    try std.testing.expectEqual(@as(usize, 1), app.agent().pending_images.items.len);
    try std.testing.expect(app.input_runtime.model_picker_draft == null);
}

test "app_input_runtime ctrl+p catalog enter failure restores the draft without later input" {
    var failing = std.testing.FailingAllocator.init(testing_allocator.no_resize, .{});
    const alloc = failing.allocator();
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    app.setGatewayControls(routing_staged_model, &routing_staged_efforts, true);
    try app.input_runtime.textReplacementState().replace(alloc, "fragile draft");

    try feedRoutingBytes(&app, "\x10");
    try setRoutingModelMenuReady(&app, &.{routing_staged_model});
    // The selection copy owns the first allocation; fail the stage setup.
    failing.fail_index = failing.alloc_index + 1;

    // Called directly, so no ingress settle runs after the failure.
    try std.testing.expectError(
        error.OutOfMemory,
        Runtime(RoutingFakeApp).submitModelMenuSelection(&app, (&app).agent()),
    );

    try std.testing.expect(!app.model_cache.menu.active);
    try std.testing.expectEqualStrings("fragile draft", app.input_runtime.edit_state.input.items);
    try std.testing.expect(app.input_runtime.model_picker_draft == null);
}

test "app_input_runtime ctrl+p toggles the model catalog closed" {
    const alloc = std.testing.allocator;
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    try app.input_runtime.textReplacementState().replace(alloc, "toggle draft");

    try feedRoutingBytes(&app, "\x10");
    try std.testing.expect(app.model_cache.menu.active);

    try feedRoutingBytes(&app, "\x10");
    try std.testing.expect(!app.model_cache.menu.active);
    try std.testing.expectEqualStrings("toggle draft", app.input_runtime.edit_state.input.items);
    try std.testing.expect(app.input_runtime.model_picker_draft == null);
}

test "app_input_runtime ctrl+p model catalog keeps history navigation position" {
    const alloc = std.testing.allocator;
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    try primeComposerHistoryForTest(RoutingFakeApp, &app, "draft");
    try std.testing.expectEqualStrings("history entry", app.input_runtime.edit_state.input.items);
    try std.testing.expect(app.input_runtime.composer_history.activeIndex() != null);

    try feedRoutingBytes(&app, "\x10");
    try std.testing.expect(app.model_cache.menu.active);
    try std.testing.expectEqualStrings("", app.input_runtime.edit_state.input.items);

    try Runtime(RoutingFakeApp).resolveEscape(&app, (&app).agent(), false, 1);

    try std.testing.expectEqualStrings("history entry", app.input_runtime.edit_state.input.items);
    try std.testing.expectEqual(@as(?usize, 0), app.input_runtime.composer_history.activeIndex());

    // Navigation resumes where it left off: down returns to the pending draft.
    try feedRoutingBytes(&app, "\x0e");
    try std.testing.expectEqualStrings("draft", app.input_runtime.edit_state.input.items);
}

test "app_input_runtime ctrl+p leaves the draft alone when a decision owns input" {
    const alloc = std.testing.allocator;
    for ([_]RoutingDecisionKind{ .question, .approval }) |kind| {
        var app = try RoutingFakeApp.init(alloc);
        defer app.deinit();
        try app.input_runtime.textReplacementState().replace(alloc, "undisturbed");
        try activateRoutingDecision(&app, kind);

        try feedRoutingBytes(&app, "\x10");

        try std.testing.expect(!app.model_cache.menu.active);
        try std.testing.expectEqualStrings("undisturbed", app.input_runtime.edit_state.input.items);
        try std.testing.expect(app.input_runtime.model_picker_draft == null);
    }
}

const routing_cycle_efforts = [_]types.ReasoningEffort{
    types.ReasoningEffort.literal("low"),
    types.ReasoningEffort.literal("medium"),
    types.ReasoningEffort.literal("high"),
};

test "app_input_runtime ctrl+t steps from default through the model's effort levels and back to default" {
    const alloc = std.testing.allocator;
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    app.setGatewayControls("test/model", &routing_cycle_efforts, false);
    try app.input_runtime.textReplacementState().replace(alloc, "keep this draft");
    app.input_runtime.edit_state.cursor = 4;

    // From `default` the first press takes the first level the model lists,
    // and the press after the last one goes back to `default`.
    const expected = routing_cycle_efforts ++ [_]types.ReasoningEffort{ .auto, routing_cycle_efforts[0] };
    for (expected, 1..) |effort, press| {
        app.shell.render_requests.clearReason(.footer);
        try feedRoutingBytes(&app, "\x14");

        try std.testing.expectEqual(effort, app.agent().effort);
        try std.testing.expectEqual(effort, app.last_preference_effort.?);
        try std.testing.expectEqual(press, app.preference_commit_count);
        try std.testing.expect(app.shell.render_requests.hasReason(.footer));
    }

    // The status line names the level; the draft and the transcript are
    // left alone, and the model stays the one in use.
    try std.testing.expectEqualStrings("keep this draft", app.input_runtime.edit_state.input.items);
    try std.testing.expectEqual(@as(usize, 4), app.input_runtime.edit_state.cursor);
    try std.testing.expectEqual(@as(usize, 0), app.notice_write_count);
    try std.testing.expectEqualStrings("", app.transcript.items);
    try std.testing.expectEqualStrings("test/model", app.selected_model.items);
    try std.testing.expectEqualStrings("", app.last_preference_model.items);
}

test "app_input_runtime ctrl+t reported as a key or after a bare escape still cycles the effort" {
    const alloc = std.testing.allocator;
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    app.setGatewayControls("test/model", &routing_cycle_efforts, false);

    // The kitty keyboard protocol reports Ctrl+T as a key.
    try feedRoutingBytes(&app, "\x1b[116;5u");
    try std.testing.expectEqual(routing_cycle_efforts[0], app.agent().effort);

    try feedRoutingBytes(&app, "\x1b\x14");
    try std.testing.expectEqual(routing_cycle_efforts[1], app.agent().effort);
    try std.testing.expectEqual(@as(usize, 2), app.preference_commit_count);
}

test "app_input_runtime ctrl+t steps on from the level a level the model does not offer runs at, and toggles an only level" {
    const alloc = std.testing.allocator;
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    app.setGatewayControls("test/model", &routing_cycle_efforts, false);
    // No listed level stands for this name, so the model runs at default and
    // the next level is the first.
    app.agent().effort = types.ReasoningEffort.literal("saved-for-another-model");

    try feedRoutingBytes(&app, "\x14");
    try std.testing.expectEqual(routing_cycle_efforts[0], app.agent().effort);
    try std.testing.expectEqual(routing_cycle_efforts[0], app.last_preference_effort.?);
    try std.testing.expectEqual(@as(usize, 1), app.preference_commit_count);

    // A model with one level switches between it and `default`.
    app.setGatewayControls("test/model", routing_cycle_efforts[0..1], false);
    for ([_]types.ReasoningEffort{ .auto, routing_cycle_efforts[0] }, 2..) |effort, commits| {
        try feedRoutingBytes(&app, "\x14");
        try std.testing.expectEqual(effort, app.agent().effort);
        try std.testing.expectEqual(commits, app.preference_commit_count);
    }
    try std.testing.expectEqual(@as(usize, 0), app.notice_write_count);
}

test "app_input_runtime ctrl+t on a model without levels says why and changes nothing" {
    const alloc = std.testing.allocator;
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    try app.input_runtime.textReplacementState().replace(alloc, "draft");

    try feedRoutingBytes(&app, "\x14");
    try std.testing.expectEqualStrings("effort", app.notice_topic.items);
    try std.testing.expectEqualStrings("test/model has no levels to choose from", app.notice_body.items);

    app.model_cache_loading = true;
    try feedRoutingBytes(&app, "\x14");
    try std.testing.expectEqualStrings(
        "levels for test/model are still loading; try ctrl+t again in a moment",
        app.notice_body.items,
    );

    try std.testing.expectEqual(@as(usize, 2), app.notice_write_count);
    try std.testing.expectEqual(types.ReasoningEffort.auto, app.agent().effort);
    try std.testing.expectEqual(@as(usize, 0), app.preference_commit_count);
    try std.testing.expectEqualStrings("draft", app.input_runtime.edit_state.input.items);
}

test "app_input_runtime ctrl+t leaves the effort alone when a decision owns input" {
    const alloc = std.testing.allocator;
    for ([_]RoutingDecisionKind{ .question, .approval }) |kind| {
        var app = try RoutingFakeApp.init(alloc);
        defer app.deinit();
        app.setGatewayControls("test/model", &routing_cycle_efforts, false);
        try activateRoutingDecision(&app, kind);

        try feedRoutingBytes(&app, "\x14");

        try std.testing.expectEqual(types.ReasoningEffort.auto, app.agent().effort);
        try std.testing.expectEqual(@as(usize, 0), app.preference_commit_count);
        try std.testing.expectEqual(@as(usize, 0), app.notice_write_count);
    }
}

test "app_input_runtime ctrl+t leaves the effort alone while the model picker previews one" {
    const alloc = std.testing.allocator;
    const Stage = enum { catalog, inline_effort };
    for ([_]Stage{ .catalog, .inline_effort }) |stage| {
        var app = try RoutingFakeApp.init(alloc);
        defer app.deinit();
        app.setGatewayControls("test/model", &routing_cycle_efforts, false);
        switch (stage) {
            .catalog => {
                try app.input_runtime.textReplacementState().replace(alloc, "draft");
                try feedRoutingBytes(&app, "\x10");
                try std.testing.expect(app.model_cache.menu.active);
            },
            .inline_effort => {
                try enterRoutingShortcutEffortStage(&app, "draft", 2);
                try std.testing.expectEqual(picker_state.ModelPickerStage.effort, app.input_runtime.picker.model_picker_stage);
            },
        }
        const borrowed_composer = try alloc.dupe(u8, app.input_runtime.edit_state.input.items);
        defer alloc.free(borrowed_composer);

        try feedRoutingBytes(&app, "\x14");

        // The picker keeps the keyboard and its stashed draft.
        try std.testing.expectEqual(types.ReasoningEffort.auto, app.agent().effort);
        try std.testing.expectEqual(@as(usize, 0), app.preference_commit_count);
        try std.testing.expectEqual(@as(usize, 0), app.notice_write_count);
        try std.testing.expectEqualStrings(borrowed_composer, app.input_runtime.edit_state.input.items);
        try std.testing.expect(app.input_runtime.model_picker_draft != null);
        try std.testing.expectEqual(stage == .catalog, app.model_cache.menu.active);
    }
}

test "app_input_runtime ctrl+t leaves the effort alone while another surface owns the keyboard" {
    const alloc = std.testing.allocator;
    const Surface = enum { effort_query, model_query, auth_picker, settings_menu, help_menu };
    for ([_]Surface{ .effort_query, .model_query, .auth_picker, .settings_menu, .help_menu }) |surface| {
        var app = try RoutingFakeApp.init(alloc);
        defer app.deinit();
        app.setGatewayControls("test/model", &routing_cycle_efforts, false);
        switch (surface) {
            // The `/effort ` and `/model ` columns under the composer preview
            // a level in the status line.
            .effort_query => try app.input_runtime.textReplacementState().replace(alloc, "/effort "),
            .model_query => try app.input_runtime.textReplacementState().replace(alloc, "/model test"),
            .auth_picker => try openRoutingAuthPicker(&app),
            .settings_menu => app.input_runtime.settings_menu.open(),
            .help_menu => app.input_runtime.help_menu.open(),
        }
        if (surface == .effort_query or surface == .model_query) {
            try std.testing.expect(input_completion_runtime.CompletionRuntime(RoutingFakeApp).hasModelQuery(&app));
        }
        const composer = try alloc.dupe(u8, app.input_runtime.edit_state.input.items);
        defer alloc.free(composer);

        try feedRoutingBytes(&app, "\x14");

        try std.testing.expectEqual(types.ReasoningEffort.auto, app.agent().effort);
        try std.testing.expectEqual(@as(usize, 0), app.preference_commit_count);
        try std.testing.expectEqual(@as(usize, 0), app.notice_write_count);
        try std.testing.expectEqualStrings(composer, app.input_runtime.edit_state.input.items);
    }
}

test "app_input_runtime ctrl+t closes the open effort menu and cycles from the level in use" {
    const alloc = std.testing.allocator;
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    app.setGatewayControls("test/model", &routing_cycle_efforts, false);
    app.agent().effort = routing_cycle_efforts[1];
    try app.input_runtime.effort_menu.open(
        alloc,
        "test/model",
        app.resolvedModelCapabilities("test/model"),
        app.agent().effort,
    );
    // The highlight is not the level in use, and Ctrl+T does not apply it.
    app.input_runtime.effort_menu.move(-1);

    try feedRoutingBytes(&app, "\x14");

    try std.testing.expect(!app.input_runtime.effort_menu.active);
    try std.testing.expectEqual(routing_cycle_efforts[2], app.agent().effort);
    try std.testing.expectEqual(@as(usize, 1), app.preference_commit_count);
    try std.testing.expectEqual(@as(usize, 0), app.notice_write_count);
}

test "app_input_runtime shift+tab leaves the permission mode alone while the effort menu is open" {
    const alloc = std.testing.allocator;
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    app.permission_engine.mode = .auto;
    app.setGatewayControls("test/model", &routing_cycle_efforts, false);
    try app.input_runtime.effort_menu.open(
        alloc,
        "test/model",
        app.resolvedModelCapabilities("test/model"),
        app.agent().effort,
    );

    _ = try Runtime(RoutingFakeApp).routeResolvedEscapeAction(&app, .toggle_permission_mode, null, null, null, false, RoutingFakeApp.input_byte_limit);

    try std.testing.expectEqual(types.PermissionMode.auto, app.permission_engine.mode);
    try std.testing.expect(app.input_runtime.effort_menu.active);
}

test "app_input_runtime blocks shift+tab, Super+R, and stray edits while fork menu or its question is open" {
    const alloc = std.testing.allocator;
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    app.permission_engine.mode = .auto;

    const points = try alloc.alloc(session_adapter.Session.ForkPoint, 2);
    points[0] = .{ .turn = 1, .prompt = try alloc.dupe(u8, "first") };
    points[1] = .{ .turn = 2, .prompt = try alloc.dupe(u8, "second") };
    app.agent().session_persistence.fork_menu = .{ .points = points, .selected = 1 };

    // Shift+Tab must not toggle permission mode while /fork is open.
    _ = try Runtime(RoutingFakeApp).routeResolvedEscapeAction(&app, .toggle_permission_mode, null, null, null, false, RoutingFakeApp.input_byte_limit);
    try std.testing.expectEqual(types.PermissionMode.auto, app.permission_engine.mode);
    try std.testing.expect(app.agent().session_persistence.fork_menu.active());

    // Super+R must not dismiss /fork or open the session picker.
    _ = try Runtime(RoutingFakeApp).routeResolvedEscapeAction(&app, .open_all_sessions, null, null, null, false, RoutingFakeApp.input_byte_limit);
    try std.testing.expect(app.agent().session_persistence.fork_menu.active());
    try std.testing.expect(!app.agent().session_persistence.session_picker.active);

    // Attach a pending subagent question: Ctrl+U, Shift+Enter, and bracketed paste must keep the question active.
    const children = try alloc.alloc(session_adapter.Child, 1);
    children[0] = .{
        .id = try alloc.dupe(u8, "kid"),
        .work_id = try alloc.dupe(u8, "w1"),
        .open = false,
        .outcome = .ok,
        .spawn_data = try alloc.dupe(u8, "{}"),
        .finish_data = null,
        .seq = 2,
    };
    app.agent().session_persistence.fork_menu.question = children;

    // Ctrl+V must not read the clipboard into the composer behind the fork question.
    app.clipboard_text = "pasted behind the question";
    try Runtime(RoutingFakeApp).handleByte(&app, 22, RoutingFakeApp.input_byte_limit, 100);
    try std.testing.expect(app.agent().session_persistence.fork_menu.asking());
    try std.testing.expectEqual(@as(usize, 0), app.clipboard_image_reads);
    try std.testing.expectEqual(@as(usize, 0), app.clipboard_text_reads);
    try std.testing.expectEqualStrings("", app.input_runtime.edit_state.input.items);

    // Ctrl+U (.delete_to_line_start)
    try feedRoutingBytes(&app, "\x15");
    try std.testing.expect(app.agent().session_persistence.fork_menu.asking());

    // Shift+Enter (.insert_newline)
    _ = try Runtime(RoutingFakeApp).routeResolvedEscapeAction(&app, .insert_newline, .insert_newline, null, null, false, RoutingFakeApp.input_byte_limit);
    try std.testing.expect(app.agent().session_persistence.fork_menu.asking());

    // Bracketed paste carrying 'n' must not close the question or answer it.
    _ = try Runtime(RoutingFakeApp).routeResolvedEscapeAction(&app, .paste_start, null, null, null, false, RoutingFakeApp.input_byte_limit);
    try feedRoutingBytes(&app, "no thanks");
    _ = try Runtime(RoutingFakeApp).routeResolvedEscapeAction(&app, .paste_end, null, null, null, false, RoutingFakeApp.input_byte_limit);
    try std.testing.expect(app.agent().session_persistence.fork_menu.asking());
    try std.testing.expectEqualStrings("", app.input_runtime.edit_state.input.items);

    // Ctrl+X must not open the agent list behind the fork question.
    _ = try Runtime(RoutingFakeApp).routeResolvedEscapeAction(&app, .open_agent_list, null, null, null, false, RoutingFakeApp.input_byte_limit);
    try std.testing.expect(app.agent().session_persistence.fork_menu.asking());
}

test "FXC-2133: fork question ignores Ctrl+D, Tab, Ctrl+K, Ctrl+J, and Shift/Alt+Enter" {
    const alloc = std.testing.allocator;
    const setupQuestion = struct {
        fn init(a: std.mem.Allocator) !RoutingFakeApp {
            var app = try RoutingFakeApp.init(a);
            errdefer app.deinit();
            const points = try a.alloc(session_adapter.Session.ForkPoint, 1);
            errdefer a.free(points);
            points[0] = .{ .turn = 1, .prompt = try a.dupe(u8, "first") };
            app.agent().session_persistence.fork_menu = .{ .points = points, .selected = 0 };
            const children = try a.alloc(session_adapter.Child, 1);
            errdefer a.free(children);
            children[0] = .{
                .id = try a.dupe(u8, "kid"),
                .work_id = try a.dupe(u8, "w1"),
                .open = false,
                .outcome = .ok,
                .spawn_data = try a.dupe(u8, "{}"),
                .finish_data = null,
                .seq = 2,
            };
            app.agent().session_persistence.fork_menu.question = children;
            return app;
        }
    }.init;

    // 1. Ctrl+D on an empty composer must not quit fx.
    {
        var app = try setupQuestion(alloc);
        defer app.deinit();
        try feedRoutingBytes(&app, "\x04");
        try std.testing.expectEqual(false, app.should_exit);
        try std.testing.expect(app.agent().session_persistence.fork_menu.asking());
    }

    // 2. Tab must not complete the hidden draft.
    {
        var app = try setupQuestion(alloc);
        defer app.deinit();
        try app.input_runtime.textReplacementState().replace(alloc, "/he");
        try feedRoutingBytes(&app, "\t");
        try std.testing.expectEqualStrings("/he", app.input_runtime.edit_state.input.items);
        try std.testing.expect(app.agent().session_persistence.fork_menu.asking());
    }

    // 3. Ctrl+K / Ctrl+J must not move a hidden picker.
    {
        var app = try setupQuestion(alloc);
        defer app.deinit();
        try openRoutingAuthPicker(&app);
        try std.testing.expectEqual(@as(usize, 1), app.auth.pickerView().selectedIndex());
        try feedRoutingBytes(&app, "\x0b");
        try std.testing.expectEqual(@as(usize, 1), app.auth.pickerView().selectedIndex());
        try feedRoutingBytes(&app, "\x0a");
        try std.testing.expectEqual(@as(usize, 1), app.auth.pickerView().selectedIndex());
        try std.testing.expect(app.agent().session_persistence.fork_menu.asking());
    }

    // 4. Shift+Enter and Alt+Enter must not add a newline to the hidden draft.
    {
        var app = try setupQuestion(alloc);
        defer app.deinit();
        try app.input_runtime.textReplacementState().replace(alloc, "ab");
        try feedRoutingBytes(&app, "\x1b[13;2u");
        try feedRoutingBytes(&app, "\x1b\r");
        try std.testing.expectEqualStrings("ab", app.input_runtime.edit_state.input.items);
        try std.testing.expect(app.agent().session_persistence.fork_menu.asking());
    }
}

test "FXC-2133: wait card blocks Shift+Tab, Super+R, Ctrl+P, Ctrl+T, and Shift/Alt+Enter" {
    const alloc = std.testing.allocator;
    {
        var app = try RoutingFakeApp.init(alloc);
        defer app.deinit();
        app.permission_engine.mode = .auto;
        app.setGatewayControls("test/model", &routing_cycle_efforts, false);
        try app.input_runtime.textReplacementState().replace(alloc, "keep draft");
        app.agent().wait_card_prompt.active = true;

        // Shift+Tab must not toggle permission mode behind the card.
        _ = try Runtime(RoutingFakeApp).routeResolvedEscapeAction(&app, .toggle_permission_mode, null, null, null, false, RoutingFakeApp.input_byte_limit);
        try std.testing.expectEqual(types.PermissionMode.auto, app.permission_engine.mode);

        // Ctrl+P must not open the model catalog behind the card.
        try feedRoutingBytes(&app, "\x10");
        try std.testing.expect(!app.model_cache.menu.active);
        try std.testing.expect(app.input_runtime.model_picker_draft == null);
        try std.testing.expectEqualStrings("keep draft", app.input_runtime.edit_state.input.items);

        // Ctrl+T must not cycle effort behind the card.
        _ = try Runtime(RoutingFakeApp).routeResolvedEscapeAction(&app, .cycle_effort, null, null, null, false, RoutingFakeApp.input_byte_limit);
        try std.testing.expectEqual(types.ReasoningEffort.auto, app.agent().effort);

        // Shift+Enter and Alt+Enter must not insert a newline into the hidden draft.
        try feedRoutingBytes(&app, "\x1b[13;2u");
        try feedRoutingBytes(&app, "\x1b\r");
        try std.testing.expectEqualStrings("keep draft", app.input_runtime.edit_state.input.items);
        try std.testing.expect(app.agent().wait_card_prompt.isActive());
    }

    // Super+R (.open_all_sessions) with an empty draft must not open the session picker behind the card.
    {
        var app = try RoutingFakeApp.init(alloc);
        defer app.deinit();
        app.agent().wait_card_prompt.active = true;
        _ = try Runtime(RoutingFakeApp).routeResolvedEscapeAction(&app, .open_all_sessions, null, null, null, false, RoutingFakeApp.input_byte_limit);
        try std.testing.expect(!app.agent().session_persistence.session_picker.active);
        try std.testing.expect(app.agent().wait_card_prompt.isActive());
    }
}

test "FXC-2133: waitCardHoldsKeys yields to agent list and empty-draft Ctrl+D behind wait card does not quit" {
    const alloc = std.testing.allocator;
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    app.agent().wait_card_prompt.active = true;
    try std.testing.expectEqual(true, Runtime(RoutingFakeApp).waitCardHoldsKeys(&app, (&app).agent()));

    // Empty-draft Ctrl+D (raw and Kitty) must not quit fx behind the card.
    try feedRoutingBytes(&app, "\x04");
    try std.testing.expectEqual(false, app.should_exit);
    try feedRoutingBytes(&app, "\x1b[100;5u");
    try std.testing.expectEqual(false, app.should_exit);
    try std.testing.expect(app.agent().wait_card_prompt.isActive());

    // When the agent list opens over the card, waitCardHoldsKeys yields so
    // the list owns the keys.
    const AgentsMenuWaitCardApp = struct {
        instances: struct {
            agents_menu: struct {
                open: bool = false,
            } = .{},
        } = .{},
        main_agent: struct {
            wait_card_prompt: wait_card.WaitCardPrompt = .{},
        } = .{},

        pub fn openAgentsMenu(_: *@This()) !void {}
    };
    var card_app: AgentsMenuWaitCardApp = .{};
    card_app.main_agent.wait_card_prompt.active = true;
    try std.testing.expectEqual(true, Runtime(AgentsMenuWaitCardApp).waitCardHoldsKeys(&card_app, &card_app.main_agent));
    card_app.instances.agents_menu.open = true;
    try std.testing.expectEqual(false, Runtime(AgentsMenuWaitCardApp).waitCardHoldsKeys(&card_app, &card_app.main_agent));
}

test "FXC-2247: wait card holds Shift+Tab before hidden catalog menu cyclers" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const trace_path = try startInputTraceForTest(alloc, tmp, "wait-card-shift-tab.log");
    defer alloc.free(trace_path);
    defer debug_trace.resetForTest();

    {
        var app = try RoutingFakeApp.init(alloc);
        defer app.deinit();
        app.permission_engine.mode = .auto;
        app.input_runtime.settings_menu.open();
        app.input_runtime.usage_menu.active = true;
        app.input_runtime.usage_menu.period = .today;
        app.agent().wait_card_prompt.active = true;

        try feedRoutingBytes(&app, "\x1b[Z");
        try std.testing.expectEqual(@import("../config/settings_catalog.zig").Category.all, app.input_runtime.settings_menu.category);
        try std.testing.expectEqual(usage.Period.today, app.input_runtime.usage_menu.period);
        try std.testing.expectEqual(types.PermissionMode.auto, app.permission_engine.mode);
        try std.testing.expect(app.agent().wait_card_prompt.isActive());
    }

    {
        var app = try RoutingFakeApp.init(alloc);
        defer app.deinit();
        app.permission_engine.mode = .auto;
        app.input_runtime.usage_menu.active = true;
        app.input_runtime.usage_menu.period = .today;
        app.agent().wait_card_prompt.active = true;

        try feedRoutingBytes(&app, "\x1b[Z");
        try std.testing.expectEqual(usage.Period.today, app.input_runtime.usage_menu.period);
        try std.testing.expectEqual(types.PermissionMode.auto, app.permission_engine.mode);
    }

    debug_trace.shutdown();
    const trace = try readTraceFileForTest(alloc, trace_path);
    defer alloc.free(trace);
    try std.testing.expect(std.mem.find(u8, trace, "shift+tab ignored reason=wait_card_holds_keys") != null);
}

test "FXC-2247: wait card holds Left and Right before hidden usage, settings, and mcp menus" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const trace_path = try startInputTraceForTest(alloc, tmp, "wait-card-arrows.log");
    defer alloc.free(trace_path);
    defer debug_trace.resetForTest();

    // 1. /usage menu with empty draft
    {
        var app = try RoutingFakeApp.init(alloc);
        defer app.deinit();
        app.input_runtime.usage_menu.active = true;
        app.input_runtime.usage_menu.period = .today;
        app.agent().wait_card_prompt.active = true;

        try feedRoutingBytes(&app, "\x1b[D");
        try feedRoutingBytes(&app, "\x1b[C");
        try std.testing.expectEqual(usage.Period.today, app.input_runtime.usage_menu.period);
        try std.testing.expect(!app.shell.render_requests.hasReason(.footer));
    }

    // 2. /settings menu
    {
        var app = try RoutingFakeApp.init(alloc);
        defer app.deinit();
        app.input_runtime.settings_menu.open();
        app.input_runtime.settings_menu.category = .agent;
        app.agent().wait_card_prompt.active = true;

        try feedRoutingBytes(&app, "\x1b[D");
        try feedRoutingBytes(&app, "\x1b[C");
        try std.testing.expect(!app.model_cache.menu.active);
        try std.testing.expect(!app.shell.render_requests.hasReason(.footer));
    }

    // 3. /mcp host menu
    {
        const McpWaitCardApp = struct {
            alloc: std.mem.Allocator,
            workspace_root: []const u8 = "",
            selected_model: std.ArrayList(u8) = .empty,
            fast_mode: bool = false,
            model_cache: model_cache_runtime.Runtime,
            skills: skill_runtime.Runtime = .{},
            approval_screen: interaction_state.ApprovalScreenState = .{},
            auth: auth_runtime.Runtime = .{},
            input_runtime: core_input_runtime.Runtime = .{},
            terminal_input_runtime: test_ui_input.Runtime = .{},
            shell: transcript_runtime.TranscriptRuntime = .{},
            pacer: RoutingPacer = .{},
            main_agent: struct {
                wait_card_prompt: wait_card.WaitCardPrompt = .{},
                question_prompt: question_prompt.QuestionPrompt = .{},
                approval_prompt: approval_prompt.ApprovalPrompt = .{},
                effort: types.ReasoningEffort = .auto,
                pending_images: std.ArrayList(types.ImageAttachment) = .empty,
                stream: types.StreamState = .{},
                worker: RoutingWorker = .{},
            } = .{},
            mcp: McpState = .{},

            const McpState = struct {
                host_menu: struct {
                    screen: enum { list, server, confirm } = .server,
                    confirm: ?struct {
                        pub fn asksOnRow(_: @This()) bool {
                            return false;
                        }
                    } = null,
                } = .{},
                key_calls: usize = 0,

                pub fn hostMenuActive(_: *@This()) bool {
                    return true;
                }
            };

            pub fn agent(self: *@This()) *@TypeOf(self.main_agent) {
                return &self.main_agent;
            }

            pub fn transitionFullTranscriptProjection(_: *@This(), _: anytype) !bool {
                return false;
            }

            pub fn appendReplaceableTranscriptLineClassified(_: *@This(), _: []const u8, _: anytype) !u32 {
                return 1;
            }

            pub fn appendQuestionAnswers(_: *@This(), _: anytype) !u32 {
                return 1;
            }

            pub fn stopStream(_: *@This(), _: anytype) void {}

            pub fn clearPendingImages(_: *@This(), _: anytype) void {}

            pub fn writeDomainNotice(_: *@This(), _: types.SemanticNotice, _: bool) !void {}

            pub fn slashRegistry(_: *const @This()) command_specs.SlashRegistry {
                return routing_test_slash_registry;
            }

            pub fn modelCompletions(_: *@This(), _: []const u8, _: [][]const u8) usize {
                return 0;
            }

            pub fn peekNextImageId(_: *@This(), _: anytype) usize {
                return 1;
            }

            pub fn nextImageId(_: *@This(), _: anytype) usize {
                return 1;
            }

            pub fn flushBeforeBlockingExternalWork(_: *@This()) !void {}

            pub fn urlOpener(_: *const @This()) host.UrlOpener {
                return .{ .open_fn = routingOpenUrl };
            }

            pub fn cancelPromptRetryAfterAuth(_: *@This(), _: anytype) void {}

            pub fn selectCredentialSource(_: *@This(), _: types.CredentialSource) !bool {
                return true;
            }

            pub fn applyAuthPickerChoice(_: *@This(), _: anytype, _: auth_runtime.Choice) !void {}

            pub fn resolvedModelCapabilities(_: *const @This(), _: []const u8) model_capabilities.Capabilities {
                return .{};
            }

            pub fn persistRuntimePreferences(_: *@This(), _: anytype, _: app_session_runtime.SessionPreferencePatch) app_session_runtime.PreferenceCommitResult {
                return .{};
            }

            pub fn persistPermissionModePreference(_: *@This(), _: types.PermissionMode) !void {}

            pub fn mcpHostMenuKey(self: *@This(), _: @import("../mcp_host/menu.zig").Key) !void {
                self.mcp.key_calls += 1;
            }
        };

        var app: McpWaitCardApp = .{
            .alloc = alloc,
            .model_cache = model_cache_runtime.Runtime.init(alloc, "/v1/models"),
        };
        defer app.input_runtime.deinit(alloc);
        defer app.terminal_input_runtime.deinit(alloc);
        defer app.shell.deinit(alloc);
        defer app.skills.deinit(alloc);
        defer app.model_cache.deinit();
        defer app.auth.deinit(alloc);
        defer app.selected_model.deinit(alloc);
        app.main_agent.wait_card_prompt.active = true;

        _ = try Runtime(McpWaitCardApp).routeResolvedEscapeAction(&app, .cursor_left, .{ .move = .{ .kind = .character_left } }, null, null, false, 4096);
        _ = try Runtime(McpWaitCardApp).routeResolvedEscapeAction(&app, .cursor_right, .{ .move = .{ .kind = .character_right } }, null, null, false, 4096);
        try std.testing.expectEqual(@as(usize, 0), app.mcp.key_calls);
    }

    debug_trace.shutdown();
    const trace = try readTraceFileForTest(alloc, trace_path);
    defer alloc.free(trace);
    try std.testing.expect(std.mem.find(u8, trace, "wait card dropped key action=cursor_left reason=card_holds_keys") != null);
    try std.testing.expect(std.mem.find(u8, trace, "wait card dropped key action=cursor_right reason=card_holds_keys") != null);
}

test "FXC-2247: wait card holds Ctrl+R before hidden usage menu reload" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const trace_path = try startInputTraceForTest(alloc, tmp, "wait-card-ctrl-r.log");
    defer alloc.free(trace_path);
    defer debug_trace.resetForTest();

    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    app.input_runtime.usage_menu.active = true;
    app.input_runtime.usage_menu.period = .today;
    app.agent().wait_card_prompt.active = true;

    try Runtime(RoutingFakeApp).handleByte(&app, ctrl_r_byte, RoutingFakeApp.input_byte_limit, 100);
    try std.testing.expectEqual(@as(usize, 0), app.usage_reload_count);
    try std.testing.expect(app.agent().wait_card_prompt.isActive());

    debug_trace.shutdown();
    const trace = try readTraceFileForTest(alloc, trace_path);
    defer alloc.free(trace);
    try std.testing.expect(std.mem.find(u8, trace, "wait card dropped key byte=0x12 reason=card_holds_keys") != null);
}

test "FXC-2247: wait card holds Left and Right before hidden /statusline menu while full transcript stays first" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const trace_path = try startInputTraceForTest(alloc, tmp, "wait-card-statusline.log");
    defer alloc.free(trace_path);
    defer debug_trace.resetForTest();

    {
        var app = try RoutingFakeApp.init(alloc);
        defer app.deinit();
        app.input_runtime.statusline_menu.open();
        app.agent().wait_card_prompt.active = true;

        try feedRoutingBytes(&app, "\x1b[D");
        try feedRoutingBytes(&app, "\x1b[C");
        try std.testing.expect(app.input_runtime.statusline_menu.active);
        try std.testing.expectEqual(@as(usize, 0), app.input_runtime.statusline_menu.selected_index);
        try std.testing.expect(!app.statusline_context);
        try std.testing.expect(!app.shell.render_requests.hasReason(.footer));
        try std.testing.expect(app.agent().wait_card_prompt.isActive());
    }

    // Full-transcript overlay still owns Left before the wait-card guard.
    {
        var sink = try tmp.dir.createFile(std.testing.io, "wait-card-full-transcript.out", .{ .read = true });
        defer sink.close(io_mod.getIo());
        var app = try RoutingFakeApp.init(alloc);
        defer app.deinit();
        app.shell.stdout_file = sink;
        try Runtime(RoutingFakeApp).handleByte(&app, ctrl_o_byte, RoutingFakeApp.input_byte_limit, 100);
        try std.testing.expect(app.terminal.fullTranscriptScreenActive());
        app.input_runtime.statusline_menu.open();
        app.agent().wait_card_prompt.active = true;

        try feedRoutingBytes(&app, "\x1b[D");
        try feedRoutingBytes(&app, "\x1b[C");
        try std.testing.expect(app.terminal.fullTranscriptScreenActive());
        try std.testing.expect(app.input_runtime.statusline_menu.active);
        try std.testing.expect(app.agent().wait_card_prompt.isActive());
    }

    debug_trace.shutdown();
    const trace = try readTraceFileForTest(alloc, trace_path);
    defer alloc.free(trace);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, trace, "wait card dropped key action=cursor_left reason=card_holds_keys"));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, trace, "wait card dropped key action=cursor_right reason=card_holds_keys"));
}

test "FXC-2247: wait card holds Left and Right before hidden /info panel" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const trace_path = try startInputTraceForTest(alloc, tmp, "wait-card-info-panel.log");
    defer alloc.free(trace_path);
    defer debug_trace.resetForTest();

    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    app.input_runtime.info_panel.active = true;
    app.agent().wait_card_prompt.active = true;

    try feedRoutingBytes(&app, "\x1b[D");
    try feedRoutingBytes(&app, "\x1b[C");
    try std.testing.expect(app.input_runtime.info_panel.active);
    try std.testing.expectEqual(@as(usize, 0), app.input_runtime.info_panel.scroll);
    try std.testing.expect(!app.shell.render_requests.hasReason(.footer));
    try std.testing.expect(app.agent().wait_card_prompt.isActive());

    debug_trace.shutdown();
    const trace = try readTraceFileForTest(alloc, trace_path);
    defer alloc.free(trace);
    try std.testing.expect(std.mem.find(u8, trace, "wait card dropped key action=cursor_left reason=card_holds_keys") != null);
    try std.testing.expect(std.mem.find(u8, trace, "wait card dropped key action=cursor_right reason=card_holds_keys") != null);
}

test "FXC-2247: wait card holds Left and Right before hidden /workspace menu" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const trace_path = try startInputTraceForTest(alloc, tmp, "wait-card-workspace.log");
    defer alloc.free(trace_path);
    defer debug_trace.resetForTest();

    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    app.input_runtime.workspace_menu.open();
    app.agent().wait_card_prompt.active = true;

    try feedRoutingBytes(&app, "\x1b[D");
    try feedRoutingBytes(&app, "\x1b[C");
    try std.testing.expect(app.input_runtime.workspace_menu.active);
    try std.testing.expectEqual(@as(usize, 0), app.input_runtime.workspace_menu.selected_index);
    try std.testing.expect(!app.shell.render_requests.hasReason(.footer));
    try std.testing.expect(app.agent().wait_card_prompt.isActive());

    debug_trace.shutdown();
    const trace = try readTraceFileForTest(alloc, trace_path);
    defer alloc.free(trace);
    try std.testing.expect(std.mem.find(u8, trace, "wait card dropped key action=cursor_left reason=card_holds_keys") != null);
    try std.testing.expect(std.mem.find(u8, trace, "wait card dropped key action=cursor_right reason=card_holds_keys") != null);
}

/// Starts the input trace in a file under `tmp`. The caller frees the path,
/// calls `debug_trace.shutdown` before it reads the file, and resets the trace.
fn startInputTraceForTest(alloc: std.mem.Allocator, tmp: std.testing.TmpDir, file_name: []const u8) ![]u8 {
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const trace_path = try std.Io.Dir.path.join(alloc, &.{ root, file_name });
    errdefer alloc.free(trace_path);
    debug_trace.resetForTest();
    try debug_trace.configureForTestWithScopes(alloc, trace_path, "input");
    return trace_path;
}

/// Rows well past the footer's visible lines, so a Down that reaches the
/// hidden `/status` panel would move its scroll.
const hidden_status_row_count_for_test: usize = 64;

/// A `/status` snapshot with enough rows to scroll. Takes no input from
/// the app, so the test owns it only until the panel takes it.
fn hiddenStatusPanelForTest(alloc: std.mem.Allocator) !info_panel.Snapshot {
    var arena = std.heap.ArenaAllocator.init(alloc);
    errdefer arena.deinit();
    const rows = try arena.allocator().alloc(info_panel.Row, hidden_status_row_count_for_test);
    for (rows) |*row| row.* = .{ .label = "Setting", .value = "value" };
    return .{
        .arena = arena,
        .rows = rows,
        .facts = .{ .status = .{ .history_turns = 0, .session_saved = null, .session_grants = 0 } },
        .inputs = .{ .status = .{ .preferred = null, .settings_error = null } },
    };
}

test "FXC-2429: wait card over hidden /statusline and /status takes Down and Enter for its own choice" {
    const alloc = std.testing.allocator;
    {
        var app = try RoutingFakeApp.init(alloc);
        defer app.deinit();
        app.input_runtime.statusline_menu.open();
        app.agent().wait_card_prompt.active = true;

        try feedRoutingBytes(&app, "\x1b[B");
        try std.testing.expectEqual(@as(usize, 0), app.input_runtime.statusline_menu.selected_index);
        try std.testing.expectEqual(wait_card.Choice.sign_in, app.agent().wait_card_prompt.highlighted().?);
        try feedRoutingBytes(&app, "\r");
        try std.testing.expectEqual(@as(usize, 1), app.wait_card_answers);
        try std.testing.expectEqual(wait_card.Choice.sign_in, app.last_wait_card_choice.?);
    }
    {
        var app = try RoutingFakeApp.init(alloc);
        defer app.deinit();
        app.input_runtime.statusline_menu.open();
        app.agent().wait_card_prompt.active = true;

        try feedRoutingBytes(&app, "\x1bOB");
        try std.testing.expectEqual(@as(usize, 0), app.input_runtime.statusline_menu.selected_index);
        try std.testing.expectEqual(wait_card.Choice.sign_in, app.agent().wait_card_prompt.highlighted().?);
    }
    {
        var app = try RoutingFakeApp.init(alloc);
        defer app.deinit();
        app.input_runtime.info_panel.open(try hiddenStatusPanelForTest(alloc));
        app.agent().wait_card_prompt.active = true;

        try feedRoutingBytes(&app, "\x1b[B");
        try std.testing.expectEqual(@as(usize, 0), app.input_runtime.info_panel.scroll);
        try std.testing.expectEqual(wait_card.Choice.sign_in, app.agent().wait_card_prompt.highlighted().?);
        try feedRoutingBytes(&app, "\r");
        try std.testing.expectEqual(wait_card.Choice.sign_in, app.last_wait_card_choice.?);
    }
}

test "FXC-2429: wait card over hidden /statusline lets Ctrl+O open the full transcript" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var sink = try tmp.dir.createFile(std.testing.io, "fxc-2429-ctrl-o.out", .{ .read = true });
    defer sink.close(io_mod.getIo());
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    app.shell.stdout_file = sink;
    app.input_runtime.statusline_menu.open();
    app.agent().wait_card_prompt.active = true;

    try feedRoutingBytes(&app, &.{ctrl_o_byte});
    try std.testing.expect(app.terminal.fullTranscriptScreenActive());
    try std.testing.expect(app.agent().wait_card_prompt.isActive());
}

test "FXC-2429: wait card over hidden /statusline drops Shift+Tab, Ctrl+P, Ctrl+T, Super+R, and Shift+Enter with a trace" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const trace_path = try startInputTraceForTest(alloc, tmp, "fxc-2429-drops.log");
    defer alloc.free(trace_path);
    defer debug_trace.resetForTest();

    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    app.permission_engine.mode = .auto;
    app.input_runtime.statusline_menu.open();
    app.agent().wait_card_prompt.active = true;
    const effort_before = app.agent().effort;

    try feedRoutingBytes(&app, "\x1b[Z");
    try feedRoutingBytes(&app, &.{ctrl_p_byte});
    try feedRoutingBytes(&app, &.{ctrl_t_byte});
    try feedRoutingBytes(&app, "\x1b[114;9u");
    try feedRoutingBytes(&app, "\x1b[13;2u");

    try std.testing.expectEqual(types.PermissionMode.auto, app.permission_engine.mode);
    try std.testing.expectEqual(effort_before, app.agent().effort);
    try std.testing.expect(!app.model_cache.menu.active);
    try std.testing.expect(!app.agent().session_persistence.session_picker.active);
    try std.testing.expect(app.input_runtime.statusline_menu.active);
    try std.testing.expectEqual(@as(usize, 0), app.input_runtime.statusline_menu.selected_index);
    try std.testing.expectEqualStrings("", app.input_runtime.edit_state.input.items);
    try std.testing.expect(app.agent().wait_card_prompt.isActive());

    debug_trace.shutdown();
    const trace = try readTraceFileForTest(alloc, trace_path);
    defer alloc.free(trace);
    for ([_][]const u8{
        "shift+tab ignored reason=wait_card_holds_keys",
        "open_model_catalog ignored reason=wait_card_holds_keys",
        "ctrl+t effort cycle ignored reason=wait_card_holds_keys",
        "open_all_sessions ignored reason=wait_card_holds_keys",
        "wait card dropped shortcut reason=card_holds_keys",
    }) |line| {
        try std.testing.expect(std.mem.find(u8, trace, line) != null);
    }
}

test "FXC-2429: with no wait card, Down and Up still move a visible /statusline" {
    const alloc = std.testing.allocator;
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    app.input_runtime.statusline_menu.open();

    try feedRoutingBytes(&app, "\x1b[B");
    try std.testing.expectEqual(@as(usize, 1), app.input_runtime.statusline_menu.selected_index);
    try feedRoutingBytes(&app, "\x1b[A");
    try std.testing.expectEqual(@as(usize, 0), app.input_runtime.statusline_menu.selected_index);
}

test "FXC-2429: with no wait card, Ctrl+O over a visible /statusline stays with the menu, as on main" {
    const alloc = std.testing.allocator;
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    app.input_runtime.statusline_menu.open();

    try feedRoutingBytes(&app, &.{ctrl_o_byte});
    try std.testing.expect(!app.terminal.fullTranscriptScreenActive());
    try std.testing.expect(app.input_runtime.statusline_menu.active);
}

test "FXC-2484: wait card over hidden /settings and /fork traces Super+R as held by the card" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const trace_path = try startInputTraceForTest(alloc, tmp, "fxc-2484-super-r.log");
    defer alloc.free(trace_path);
    defer debug_trace.resetForTest();

    {
        var app = try RoutingFakeApp.init(alloc);
        defer app.deinit();
        app.input_runtime.settings_menu.open();
        app.agent().wait_card_prompt.active = true;

        _ = try Runtime(RoutingFakeApp).routeResolvedEscapeAction(&app, .open_all_sessions, null, null, null, false, RoutingFakeApp.input_byte_limit);
        try std.testing.expect(app.input_runtime.settings_menu.active);
        try std.testing.expect(!app.agent().session_persistence.session_picker.active);
        try std.testing.expect(app.agent().wait_card_prompt.isActive());
    }
    {
        var app = try RoutingFakeApp.init(alloc);
        defer app.deinit();
        const points = try alloc.alloc(session_adapter.Session.ForkPoint, 1);
        points[0] = .{ .turn = 1, .prompt = try alloc.dupe(u8, "first") };
        app.agent().session_persistence.fork_menu = .{ .points = points, .selected = 0 };
        app.agent().wait_card_prompt.active = true;

        _ = try Runtime(RoutingFakeApp).routeResolvedEscapeAction(&app, .open_all_sessions, null, null, null, false, RoutingFakeApp.input_byte_limit);
        try std.testing.expect(app.agent().session_persistence.fork_menu.active());
        try std.testing.expect(!app.agent().session_persistence.session_picker.active);
        try std.testing.expect(app.agent().wait_card_prompt.isActive());
    }

    debug_trace.shutdown();
    const trace = try readTraceFileForTest(alloc, trace_path);
    defer alloc.free(trace);
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, trace, "open_all_sessions ignored reason=wait_card_holds_keys"));
    try std.testing.expect(std.mem.find(u8, trace, "open_all_sessions ignored reason=settings_menu_active") == null);
    try std.testing.expect(std.mem.find(u8, trace, "open_all_sessions ignored reason=fork_menu_active") == null);
}

test "FXC-2484: wait card over hidden /workspace takes Down and Enter for its own choice" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(std.testing.io, "primary", .default_dir);
    try tmp.dir.createDir(std.testing.io, "saved-a", .default_dir);
    try tmp.dir.createDir(std.testing.io, "saved-b", .default_dir);
    const primary = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "primary");
    defer alloc.free(primary);
    const saved_a = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "saved-a");
    defer alloc.free(saved_a);
    const saved_b = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "saved-b");
    defer alloc.free(saved_b);

    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    app.workspace_access = try app_workspace_runtime.Access.init(alloc, primary, &.{ saved_a, saved_b }, &.{}, false);
    app.input_runtime.workspace_menu.open();
    app.agent().wait_card_prompt.active = true;

    try feedRoutingBytes(&app, "\x1b[B");
    try std.testing.expectEqual(@as(usize, 0), app.input_runtime.workspace_menu.selected_index);
    try std.testing.expectEqual(wait_card.Choice.sign_in, app.agent().wait_card_prompt.highlighted().?);
    try feedRoutingBytes(&app, "\r");
    try std.testing.expectEqual(@as(usize, 1), app.wait_card_answers);
    try std.testing.expectEqual(wait_card.Choice.sign_in, app.last_wait_card_choice.?);
    try std.testing.expect(app.input_runtime.workspace_menu.active);
    try std.testing.expectEqualStrings("", app.input_runtime.edit_state.input.items);
}

test "app_input_runtime typing over the open effort menu filters it, and Enter with no match sends nothing" {
    const alloc = std.testing.allocator;
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    app.setGatewayControls("test/model", &routing_cycle_efforts, false);
    try app.input_runtime.effort_menu.open(alloc, "test/model", app.resolvedModelCapabilities("test/model"), .auto);

    try feedRoutingBytes(&app, "zz");
    try std.testing.expect(app.input_runtime.effort_menu.active);
    try std.testing.expectEqualStrings("zz", app.input_runtime.edit_state.input.items);
    try std.testing.expectEqual(@as(usize, 0), app.input_runtime.effort_menu.levels().len);
    try feedRoutingBytes(&app, "\r");
    try std.testing.expect(app.input_runtime.effort_menu.active);
    try std.testing.expectEqualStrings("zz", app.input_runtime.edit_state.input.items);
    try std.testing.expectEqual(@as(usize, 0), app.submitted_prompt_count);

    try feedRoutingBytes(&app, "\x7f\x7fh");
    try std.testing.expectEqual(@as(usize, 1), app.input_runtime.effort_menu.levels().len);
    try std.testing.expect(app.input_runtime.effort_menu.levels()[0].eql(routing_cycle_efforts[2]));
    try feedRoutingBytes(&app, "\r");
    try std.testing.expect(!app.input_runtime.effort_menu.active);
    try std.testing.expectEqual(routing_cycle_efforts[2], app.agent().effort);
    try std.testing.expectEqualStrings("", app.input_runtime.edit_state.input.items);
    try std.testing.expectEqual(@as(usize, 0), app.submitted_prompt_count);
}

test "app_input_runtime ctrl+c while the picker borrows the composer keeps the stashed draft and its image" {
    const alloc = std.testing.allocator;
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    defer app.clearPendingImages(app.agent());
    try app.agent().pending_images.append(alloc, .{
        .id = 1,
        .path = try alloc.dupe(u8, "/tmp/image.png"),
        .media_type = try alloc.dupe(u8, "image/png"),
    });
    try app.input_runtime.textReplacementState().replace(alloc, "draft [Image #1]");

    try feedRoutingBytes(&app, "\x10");
    try std.testing.expect(app.model_cache.menu.active);
    try std.testing.expectEqualStrings("", app.input_runtime.edit_state.input.items);

    try Runtime(RoutingFakeApp).handleByte(&app, 3, RoutingFakeApp.input_byte_limit, 100);

    // The picker backs out instead of clearing draft state: the pending image
    // payload and the draft text both survive, and no exit gesture was armed.
    try std.testing.expect(!app.model_cache.menu.active);
    try std.testing.expectEqualStrings("draft [Image #1]", app.input_runtime.edit_state.input.items);
    try std.testing.expectEqual(@as(usize, 1), app.agent().pending_images.items.len);
    try std.testing.expect(app.input_runtime.model_picker_draft == null);
    try std.testing.expect(!app.should_exit);
    try std.testing.expect(!app.input_runtime.gestures.ctrlCExitArmed());
}

test "app_input_runtime ctrl+d while the picker borrows the composer closes instead of exiting" {
    const alloc = std.testing.allocator;
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    try app.input_runtime.textReplacementState().replace(alloc, "keep me");

    try feedRoutingBytes(&app, "\x10");
    try std.testing.expect(app.model_cache.menu.active);

    try Runtime(RoutingFakeApp).handleByte(&app, 4, RoutingFakeApp.input_byte_limit, 100);

    try std.testing.expect(!app.model_cache.menu.active);
    try std.testing.expectEqualStrings("keep me", app.input_runtime.edit_state.input.items);
    try std.testing.expect(app.input_runtime.model_picker_draft == null);
    try std.testing.expect(!app.should_exit);
}

test "app_input_runtime Enter on a query a card's model picker cannot match keeps the draft's image and runs nothing" {
    const alloc = std.testing.allocator;
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    defer app.clearPendingImages(app.agent());
    try app.agent().pending_images.append(alloc, .{
        .id = 1,
        .path = try alloc.dupe(u8, "/tmp/image.png"),
        .media_type = try alloc.dupe(u8, "image/png"),
    });
    try app.input_runtime.textReplacementState().replace(alloc, "draft [Image #1]");
    app.input_runtime.setDraftAsideForModelPicker(.agent_choice);
    try app.input_runtime.textReplacementState().replace(alloc, "/model zzz");

    try Runtime(RoutingFakeApp).handleByte(&app, '\r', RoutingFakeApp.input_byte_limit, 100);

    try std.testing.expect(app.last_command == null);
    try std.testing.expectEqual(@as(usize, 1), app.agent().pending_images.items.len);
    try std.testing.expect(app.input_runtime.modelPickerHoldingDraft() == .agent_choice);
}

test "app_input_runtime Enter on a typed /model <id> <effort> in a card's model picker switches the model and gives the draft back" {
    const alloc = std.testing.allocator;
    const model = "openai/gpt-5";
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    const efforts = [_]types.ReasoningEffort{types.ReasoningEffort.literal("high")};
    app.setGatewayControls(model, &efforts, false);
    try app.input_runtime.textReplacementState().replace(alloc, "keep my draft");
    app.input_runtime.setDraftAsideForModelPicker(.agent_choice);
    try app.input_runtime.textReplacementState().replace(alloc, "/model " ++ model ++ " high");

    try Runtime(RoutingFakeApp).handleByte(&app, '\r', RoutingFakeApp.input_byte_limit, 100);

    try std.testing.expectEqual(@as(usize, 1), app.preference_commit_count);
    try std.testing.expectEqualStrings(model, app.selected_model.items);
    try std.testing.expect(app.input_runtime.modelPickerHoldingDraft() != .agent_choice);
    try std.testing.expectEqualStrings("keep my draft", app.input_runtime.edit_state.input.items);
}

test "app_input_runtime a card's model picker keeps Ctrl+T and bound chords out until its draft comes back" {
    const alloc = std.testing.allocator;
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    try app.input_runtime.textReplacementState().replace(alloc, "keep my draft");
    app.input_runtime.setDraftAsideForModelPicker(.agent_choice);
    try app.input_runtime.textReplacementState().replace(alloc, "/model ");
    // Esc dismissed the picker. A subagent's picker keeps the draft set aside
    // until the next tick settles its target.
    app.input_runtime.picker.dismissInlinePicker(.model);
    try std.testing.expect(!input_completion_runtime.CompletionRuntime(RoutingFakeApp).hasModelQuery(&app));

    try std.testing.expect(Runtime(RoutingFakeApp).effortCycleShortcutBlocked(&app, app.agent()));
    try std.testing.expect(!Runtime(RoutingFakeApp).composerOwnsKeyboard(&app, app.agent()));
}

test "app_input_runtime Esc over a card's model picker gives the draft back, so the next Enter submits it" {
    const alloc = std.testing.allocator;
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    try app.input_runtime.textReplacementState().replace(alloc, "/help");
    app.input_runtime.setDraftAsideForModelPicker(.agent_choice);
    try app.input_runtime.textReplacementState().replace(alloc, "/model ");

    try Runtime(RoutingFakeApp).handleByte(&app, 0x1b, RoutingFakeApp.input_byte_limit, 100);
    try Runtime(RoutingFakeApp).flushPendingEscape(&app, (&app).agent(), 0);

    try std.testing.expect(app.input_runtime.modelPickerHoldingDraft() != .agent_choice);
    try std.testing.expectEqualStrings("/help", app.input_runtime.edit_state.input.items);
    try Runtime(RoutingFakeApp).handleByte(&app, '\r', RoutingFakeApp.input_byte_limit, 100);
    try std.testing.expectEqualStrings("/help", app.last_command.?);
}

test "app_input_runtime ctrl+c and ctrl+d over a card's model picker give the draft and its image back" {
    const alloc = std.testing.allocator;
    for ([_]u8{ 3, 4 }) |byte| {
        var app = try RoutingFakeApp.init(alloc);
        defer app.deinit();
        defer app.clearPendingImages(app.agent());
        try app.agent().pending_images.append(alloc, .{
            .id = 1,
            .path = try alloc.dupe(u8, "/tmp/image.png"),
            .media_type = try alloc.dupe(u8, "image/png"),
        });
        try app.input_runtime.textReplacementState().replace(alloc, "draft [Image #1]");
        // A card's "Change model" sets the draft aside and borrows the composer.
        app.input_runtime.setDraftAsideForModelPicker(.agent_choice);
        try app.input_runtime.textReplacementState().replace(alloc, "/model ");

        try Runtime(RoutingFakeApp).handleByte(&app, byte, RoutingFakeApp.input_byte_limit, 100);

        try std.testing.expectEqualStrings("draft [Image #1]", app.input_runtime.edit_state.input.items);
        try std.testing.expectEqual(@as(usize, 1), app.agent().pending_images.items.len);
        try std.testing.expect(app.input_runtime.modelPickerHoldingDraft() != .agent_choice);
        try std.testing.expect(!app.should_exit);
        try std.testing.expect(!app.input_runtime.gestures.ctrlCExitArmed());
    }
}

test "app_input_runtime image input stays out of every menu that holds the composer as its query" {
    const alloc = std.testing.allocator;
    const Menu = enum { help, settings, effort };
    for ([_]Menu{ .help, .settings, .effort }) |menu| {
        var app = try RoutingFakeApp.init(alloc);
        defer app.deinit();
        switch (menu) {
            .help => app.input_runtime.help_menu.open(),
            .settings => app.input_runtime.settings_menu.open(),
            .effort => try app.input_runtime.openEffortMenu(alloc, "test/model", .{ .reasoning_efforts = .fromSlice(&routing_cycle_efforts) }, .auto),
        }
        // Ctrl+V, then an empty bracketed paste, which some terminals send
        // for an image-only clipboard.
        try feedRoutingBytes(&app, "\x16");
        try feedRoutingBytes(&app, "\x1b[200~\x1b[201~");
        try std.testing.expectEqual(@as(usize, 0), app.clipboard_image_reads);
        try std.testing.expectEqual(@as(usize, 0), app.agent().pending_images.items.len);
    }
}

test "app_input_runtime ctrl+y keeps a killed image out of the model picker and yanks plain text into the /effort query" {
    const alloc = std.testing.allocator;
    {
        var app = try RoutingFakeApp.init(alloc);
        defer app.deinit();
        defer app.clearPendingImages(app.agent());
        try app.agent().pending_images.append(alloc, .{
            .id = 1,
            .path = try alloc.dupe(u8, "/tmp/image.png"),
            .media_type = try alloc.dupe(u8, "image/png"),
        });
        try app.input_runtime.textReplacementState().replace(alloc, "[Image #1]");
        try app.input_runtime.entities.image_tokens.append(alloc, .{
            .id = 1,
            .span = .{ .raw_start = 0, .raw_end = "[Image #1]".len },
        });
        try feedRoutingBytes(&app, "\x15");
        try std.testing.expectEqual(@as(usize, 1), app.input_runtime.kill_ring.images.items.len);
        try feedRoutingBytes(&app, "\x10");
        try std.testing.expect(app.model_cache.menu.active);

        try feedRoutingBytes(&app, "\x19");

        try std.testing.expectEqualStrings("", app.input_runtime.edit_state.input.items);
        try std.testing.expectEqual(@as(usize, 0), app.agent().pending_images.items.len);
    }
    {
        var app = try RoutingFakeApp.init(alloc);
        defer app.deinit();
        try app.input_runtime.textReplacementState().replace(alloc, "abc");
        try feedRoutingBytes(&app, "\x15");
        try app.input_runtime.openEffortMenu(alloc, "test/model", .{ .reasoning_efforts = .fromSlice(&routing_cycle_efforts) }, .auto);

        try feedRoutingBytes(&app, "\x19");

        try std.testing.expect(app.input_runtime.effort_menu.active);
        try std.testing.expectEqualStrings("abc", app.input_runtime.edit_state.input.items);
        try std.testing.expectEqual(@as(usize, 0), app.input_runtime.effort_menu.levels().len);
    }
}

test "app_input_runtime ctrl+p catalog enter failure still closes and restores the draft" {
    var failing = std.testing.FailingAllocator.init(testing_allocator.no_resize, .{});
    const alloc = failing.allocator();
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    try app.input_runtime.textReplacementState().replace(alloc, "fragile draft");

    try feedRoutingBytes(&app, "\x10");
    try setRoutingModelMenuReady(&app, &.{"alpha/one"});
    // The selection copy owns the first allocation; fail the apply itself.
    failing.fail_index = failing.alloc_index + 1;

    try std.testing.expectError(
        error.OutOfMemory,
        Runtime(RoutingFakeApp).handleByte(&app, '\r', RoutingFakeApp.input_byte_limit, 100),
    );

    try std.testing.expect(!app.model_cache.menu.active);
    try std.testing.expectEqualStrings("fragile draft", app.input_runtime.edit_state.input.items);
    try std.testing.expect(app.input_runtime.model_picker_draft == null);
}

test "app_input_runtime image attach is skipped while the model catalog borrows the composer" {
    const alloc = std.testing.allocator;
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    try app.input_runtime.textReplacementState().replace(alloc, "draft");

    try feedRoutingBytes(&app, "\x10");
    try std.testing.expect(app.model_cache.menu.active);

    try Runtime(RoutingFakeApp).handleByte(&app, 22, RoutingFakeApp.input_byte_limit, 100);

    try std.testing.expectEqual(@as(usize, 0), app.agent().pending_images.items.len);
    try std.testing.expect(app.model_cache.menu.active);
}

fn noClipboardImage(_: ?*anyopaque, _: std.mem.Allocator, _: image_attachments.CaptureBudget) anyerror!image_attachments.ClipboardImageAttachment {
    return error.NoClipboardImage;
}

/// Counts each export on the read's task. Read the count only after
/// `waitClipboardReadDone`, which takes the read's mutex.
fn countClipboardRead(ctx: ?*anyopaque, _: std.mem.Allocator, _: image_attachments.CaptureBudget) anyerror!image_attachments.ClipboardImageAttachment {
    const reads: *usize = @ptrCast(@alignCast(ctx.?));
    reads.* += 1;
    return error.NoClipboardImage;
}

/// Makes `app`'s clipboard reads supported and counted by `clipboard_image_reads`.
fn countClipboardReads(app: *RoutingFakeApp) void {
    app.clipboard_read.loader = .{ .ctx = &app.clipboard_image_reads, .load = countClipboardRead };
}

fn waitClipboardReadDone(read: *clipboard_read.Runtime) !void {
    var waited_ms: usize = 0;
    while (true) : (waited_ms += 1) {
        read.mutex.lockUncancelable(std.testing.io);
        const done = read.phase == .done;
        read.mutex.unlock(std.testing.io);
        if (done) return;
        if (waited_ms > 10_000) return error.TestTimedOut;
        io_mod.sleep(std.time.ns_per_ms);
    }
}

/// Whether `read` has a read running or finished. Its task writes the
/// phase under the read's mutex, so the phase is read under it too.
fn clipboardReadStarted(read: *clipboard_read.Runtime) bool {
    read.mutex.lockUncancelable(std.testing.io);
    defer read.mutex.unlock(std.testing.io);
    return read.phase != .idle;
}

test "a clipboard read that finishes while the model catalog borrows the composer waits until it closes" {
    const alloc = std.testing.allocator;
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    app.clipboard_read.loader = .{ .load = noClipboardImage };
    try app.input_runtime.textReplacementState().replace(alloc, "draft");

    try std.testing.expectEqual(clipboard_read.Start.started, try app.clipboard_read.start(alloc, (&app).agent(), .notice));
    try feedRoutingBytes(&app, "\x10");
    try std.testing.expect(app.model_cache.menu.active);
    try waitClipboardReadDone(&app.clipboard_read);
    const notices_before = app.notice_write_count;

    try Runtime(RoutingFakeApp).collectClipboardImageFacts(&app);
    try std.testing.expectEqual(notices_before, app.notice_write_count);
    try std.testing.expect(app.clipboard_read.phase == .done);

    try Runtime(RoutingFakeApp).handleByte(&app, 0x1b, RoutingFakeApp.input_byte_limit, 100);
    try Runtime(RoutingFakeApp).flushPendingEscape(&app, (&app).agent(), 0);
    try std.testing.expect(!app.model_cache.menu.active);
    try Runtime(RoutingFakeApp).collectClipboardImageFacts(&app);
    try std.testing.expectEqual(notices_before + 1, app.notice_write_count);
    try std.testing.expectEqualStrings("no image found on clipboard", app.notice_body.items);
    try std.testing.expect(app.clipboard_read.phase == .idle);
    try std.testing.expectEqualStrings("draft", app.input_runtime.edit_state.input.items);
}

test "a clipboard read whose agent closed is dropped without touching the composer" {
    const alloc = std.testing.allocator;
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    app.clipboard_read.loader = .{ .load = noClipboardImage };
    try app.input_runtime.textReplacementState().replace(alloc, "draft");

    try std.testing.expectEqual(clipboard_read.Start.started, try app.clipboard_read.start(alloc, (&app).agent(), .notice));
    app.clipboard_read.forget((&app).agent());
    try waitClipboardReadDone(&app.clipboard_read);
    const notices_before = app.notice_write_count;

    try Runtime(RoutingFakeApp).collectClipboardImageFacts(&app);
    // Only an image tells the user; a read with nothing to attach is logged.
    try std.testing.expectEqual(notices_before, app.notice_write_count);
    try std.testing.expect(app.clipboard_read.phase == .idle);
    try std.testing.expectEqualStrings("draft", app.input_runtime.edit_state.input.items);
}

/// Hands back a PNG in a temp folder, as osascript leaves one, and counts
/// each export on the read's task like `countClipboardRead`.
fn loadClipboardPng(ctx: ?*anyopaque, alloc: std.mem.Allocator, _: image_attachments.CaptureBudget) anyerror!image_attachments.ClipboardImageAttachment {
    const reads: *usize = @ptrCast(@alignCast(ctx.?));
    reads.* += 1;
    const dir = try image_attachments.createTempSnapshotDir(alloc);
    errdefer {
        image_attachments.cleanupSnapshotDir(dir);
        alloc.free(dir);
    }
    const path = try std.Io.Dir.path.join(alloc, &.{ dir, "clipboard.png" });
    errdefer alloc.free(path);
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = path, .data = "\x89PNG\r\n\x1a\nclipboard" });
    return .{
        .attachment = .{ .path = path, .media_type = try alloc.dupe(u8, "image/png") },
        .source_dir = dir,
    };
}

fn freeRoutingPendingImages(app: *RoutingFakeApp) void {
    const images = app.agent().pending_images.items;
    image_attachments.discardImageSnapshots(app.alloc, images);
    for (images) |image| types.freeImageAttachment(app.alloc, image);
    app.agent().pending_images.clearRetainingCapacity();
}

test "app_input_runtime ctrl+v with a clipboard image attaches it and reads no clipboard text" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const snapshot_dir = try realTmpPath(alloc, &tmp, ".");
    defer alloc.free(snapshot_dir);

    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    defer freeRoutingPendingImages(&app);
    app.image_snapshot_dir = snapshot_dir;
    app.clipboard_read.loader = .{ .ctx = &app.clipboard_image_reads, .load = loadClipboardPng };
    app.clipboard_text = "never pasted";
    try app.input_runtime.textReplacementState().replace(alloc, "see ");

    try Runtime(RoutingFakeApp).handleByte(&app, 22, RoutingFakeApp.input_byte_limit, 100);
    try waitClipboardReadDone(&app.clipboard_read);
    try Runtime(RoutingFakeApp).collectClipboardImageFacts(&app);

    try std.testing.expectEqualStrings("see [Image #1]", app.input_runtime.edit_state.input.items);
    try std.testing.expectEqual(@as(usize, 1), app.agent().pending_images.items.len);
    try std.testing.expectEqual(@as(usize, 1), app.clipboard_image_reads);
    try std.testing.expectEqual(@as(usize, 0), app.clipboard_text_reads);
    try std.testing.expect(app.clipboard_read.phase == .idle);
}

test "app_input_runtime /paste with no clipboard image shows the notice and reads no clipboard text" {
    const alloc = std.testing.allocator;
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    countClipboardReads(&app);
    app.clipboard_text = "never pasted";

    try image_commands.Commands(RoutingFakeApp).attachClipboard(&app);
    try std.testing.expectEqualStrings("reading clipboard", app.notice_body.items);
    try waitClipboardReadDone(&app.clipboard_read);
    try Runtime(RoutingFakeApp).collectClipboardImageFacts(&app);

    try std.testing.expectEqualStrings("no image found on clipboard", app.notice_body.items);
    try std.testing.expectEqualStrings("", app.input_runtime.edit_state.input.items);
    try std.testing.expectEqual(@as(usize, 1), app.clipboard_image_reads);
    try std.testing.expectEqual(@as(usize, 0), app.clipboard_text_reads);
    try std.testing.expect(app.clipboard_read.phase == .idle);
}

test "app_input_runtime ctrl+v whose agent is hidden pastes the clipboard text into that agent's draft" {
    const alloc = std.testing.allocator;
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    try app.input_runtime.textReplacementState().replace(alloc, "visible draft");
    app.input_runtime.edit_state.cursor = "visible".len;
    // A `$review` pasted into a hidden draft must not open the skill menu on screen.
    const skills = [_]skill_runtime.Skill{.{ .name = "review", .description = "", .path = "/tmp/review/SKILL.md", .source = .workspace_shared }};
    app.skills.items = @constCast(&skills);
    app.clipboard_text = "words $review ";

    var stash: composer_stash.State = .{};
    defer stash.deinit(alloc);
    try stash.edit.input.appendSlice(alloc, "hidden draft");
    stash.edit.cursor = "hidden ".len;

    var finished: clipboard_read.Finished = .{ .requester = (&app).agent(), .on_no_image = .paste_text, .outcome = .no_image };
    try Runtime(RoutingFakeApp).finishClipboardIn(&finished, &app, &stash);

    try std.testing.expectEqualStrings("hidden words $review draft", stash.edit.input.items);
    try std.testing.expectEqual(@as(usize, "hidden words $review ".len), stash.edit.cursor);
    try std.testing.expectEqual(@as(usize, 1), app.clipboard_text_reads);
    // The composer belongs to the agent on screen and is untouched.
    try std.testing.expectEqualStrings("visible draft", app.input_runtime.edit_state.input.items);
    try std.testing.expectEqual(@as(usize, "visible".len), app.input_runtime.edit_state.cursor);
    try std.testing.expect(!app.skills.menu.active);

    // The same text pasted into the composer on screen opens the menu.
    var control = try RoutingFakeApp.init(alloc);
    defer control.deinit();
    control.skills.items = @constCast(&skills);
    try input_paste_runtime.PasteEditRuntime(RoutingFakeApp).insertClipboardText(&control, (&control).agent(), "words $review ", RoutingFakeApp.input_byte_limit);
    try std.testing.expect(control.skills.menu.active);
}

test "app_input_runtime ctrl+v text pasted into a hidden agent's draft leaves the screen's gestures, limit notice, picker, typed scalar, and escape decoder alone" {
    const alloc = std.testing.allocator;
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    try app.input_runtime.textReplacementState().replace(alloc, "/he");
    // The agent on screen is in the middle of things: Ctrl+C pressed once
    // to exit, a limit notice shown once, a slash row picked, half of a
    // typed character, and a key the terminal is still sending.
    app.input_runtime.gestures.ctrl_c_exit_armed_ms = 1_000;
    app.input_runtime.input_limit_rejection = .{ .owner = .composer };
    app.input_runtime.picker.slash_completion_index = 2;
    app.input_runtime.text_scalar = .{ .owner = .composer, .bytes = .{ 0xe2, 0, 0, 0 }, .len = 1, .expected_len = 3 };
    app.terminal_input_runtime.terminal_action_decoder.stage = 1;
    app.clipboard_text = "pasted";

    var stash: composer_stash.State = .{};
    defer stash.deinit(alloc);
    var finished: clipboard_read.Finished = .{ .requester = (&app).agent(), .on_no_image = .paste_text, .outcome = .no_image };
    try Runtime(RoutingFakeApp).finishClipboardIn(&finished, &app, &stash);

    try std.testing.expectEqualStrings("pasted", stash.edit.input.items);
    try std.testing.expectEqual(@as(?i64, 1_000), app.input_runtime.gestures.ctrl_c_exit_armed_ms);
    try std.testing.expectEqual(@as(?text_scalar.Owner, .composer), app.input_runtime.input_limit_rejection.owner);
    try std.testing.expectEqual(@as(usize, 2), app.input_runtime.picker.slash_completion_index);
    try std.testing.expectEqual(@as(usize, 1), app.input_runtime.text_scalar.len);
    try std.testing.expect(app.terminal_input_runtime.hasPendingTerminalAction());
    try std.testing.expectEqualStrings("/he", app.input_runtime.edit_state.input.items);
}

test "app_input_runtime image attach is skipped while ctrl+p inline stages borrow the composer" {
    const alloc = std.testing.allocator;
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    try enterRoutingShortcutEffortStage(&app, "draft", "draft".len);
    try std.testing.expect(!app.model_cache.menu.active);
    try std.testing.expect(app.input_runtime.model_picker_draft != null);
    const notices_before = app.notice_write_count;

    try Runtime(RoutingFakeApp).handleByte(&app, 22, RoutingFakeApp.input_byte_limit, 100);

    // Skipped before the clipboard is read: no image and no clipboard notice.
    try std.testing.expectEqual(@as(usize, 0), app.agent().pending_images.items.len);
    try std.testing.expectEqual(notices_before, app.notice_write_count);
    try std.testing.expectEqualStrings("/model " ++ routing_staged_model ++ " ", app.input_runtime.edit_state.input.items);
    try std.testing.expectEqual(picker_state.ModelPickerStage.effort, app.input_runtime.picker.model_picker_stage);
    try std.testing.expect(app.input_runtime.model_picker_draft != null);
}

test "app_input_runtime image path paste stays text while ctrl+p inline stages borrow the composer" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeTestImage(&tmp, "staged.png");
    const image_path = try realTmpPath(alloc, &tmp, "staged.png");
    defer alloc.free(image_path);
    const paste = try alloc.print("\x1b[200~{s}\x1b[201~", .{image_path});
    defer alloc.free(paste);

    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    defer app.clearPendingImages(app.agent());
    try enterRoutingShortcutEffortStage(&app, "draft", "draft".len);

    try feedRoutingBytes(&app, paste);

    // An attachment here would outlive the query once the draft returns.
    try std.testing.expectEqual(@as(usize, 0), app.agent().pending_images.items.len);
    try std.testing.expect(app.input_runtime.model_picker_draft != null);

    try Runtime(RoutingFakeApp).handleByte(&app, 0x1b, RoutingFakeApp.input_byte_limit, 100);
    try Runtime(RoutingFakeApp).flushPendingEscape(&app, (&app).agent(), 0);

    try std.testing.expectEqualStrings("draft", app.input_runtime.edit_state.input.items);
    try std.testing.expectEqual(@as(usize, 0), app.agent().pending_images.items.len);
    try std.testing.expect(app.input_runtime.model_picker_draft == null);
}

test "app_input_runtime plain arrows keep history ownership across recalled slash commands" {
    const alloc = std.testing.allocator;
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    try app.input_runtime.composer_history.installTextEntries(alloc, &.{ "older", "/help" });

    try input_completion_runtime.CompletionRuntime(RoutingFakeApp).navigatePromptHistory(&app, (&app).agent(), -1);
    try std.testing.expectEqualStrings("/help", app.input_runtime.edit_state.input.items);
    try std.testing.expectEqual(
        @as(usize, 0),
        input_completion_runtime.CompletionRuntime(RoutingFakeApp).visibleSlashCompletionCount(&app, (&app).agent()),
    );

    try feedRoutingBytes(&app, "\x1b[A");
    try feedRoutingBytes(&app, "\x1b[A");
    try std.testing.expectEqualStrings("older", app.input_runtime.edit_state.input.items);

    try feedRoutingBytes(&app, "\x1b[B");
    try std.testing.expectEqualStrings("/help", app.input_runtime.edit_state.input.items);
    try feedRoutingBytes(&app, "\x7f");
    try std.testing.expectEqualStrings("/hel", app.input_runtime.edit_state.input.items);
    try std.testing.expect(
        input_completion_runtime.CompletionRuntime(RoutingFakeApp).visibleSlashCompletionCount(&app, (&app).agent()) > 0,
    );

    app.input_runtime.inputResetState().clearCurrent(alloc);
    try Runtime(RoutingFakeApp).handleByte(&app, '/', RoutingFakeApp.input_byte_limit, 100);
    try std.testing.expect(
        input_completion_runtime.CompletionRuntime(RoutingFakeApp).visibleSlashCompletionCount(&app, (&app).agent()) > 0,
    );
}

test "app_input_runtime up arrow retracts a queued steer into an empty composer" {
    const alloc = std.testing.allocator;
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    try app.input_runtime.composer_history.installTextEntries(alloc, &.{ "older", "newer" });
    app.agent().worker.queued_steer_text = "steer text";

    try feedRoutingBytes(&app, "\x1b[A");
    // The restored text matches no history entry, proving restore over recall.
    try std.testing.expectEqualStrings("steer text", app.input_runtime.edit_state.input.items);
    try std.testing.expect(app.agent().worker.queued_steer_text == null);
    try std.testing.expect(app.input_runtime.composer_history.activeIndex() == null);

    // With the steer back in the composer, up and down cycle history normally:
    // up jumps to the draft start, then recalls the newest history entry.
    try feedRoutingBytes(&app, "\x1b[A");
    try std.testing.expectEqual(@as(usize, 0), app.input_runtime.edit_state.cursor);
    try feedRoutingBytes(&app, "\x1b[A");
    try std.testing.expectEqualStrings("newer", app.input_runtime.edit_state.input.items);
    try std.testing.expect(app.input_runtime.composer_history.activeIndex() != null);
    try feedRoutingBytes(&app, "\x1b[B");
    try std.testing.expectEqualStrings("steer text", app.input_runtime.edit_state.input.items);
    try std.testing.expect(app.input_runtime.composer_history.activeIndex() == null);
}

test "app_input_runtime up arrow during a history episode keeps the queued steer and draft" {
    const alloc = std.testing.allocator;
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    try app.input_runtime.composer_history.installTextEntries(alloc, &.{ "older", "newer" });
    app.agent().worker.queued_steer_text = "steer text";

    // Enter history with a stashed draft, then clear the recalled entry to empty.
    try app.input_runtime.textReplacementState().replace(alloc, "unsent draft");
    try input_completion_runtime.CompletionRuntime(RoutingFakeApp).navigatePromptHistory(&app, (&app).agent(), -1);
    try std.testing.expectEqualStrings("newer", app.input_runtime.edit_state.input.items);
    try app.input_runtime.textReplacementState().replace(alloc, "");
    try std.testing.expect(app.input_runtime.composer_history.activeIndex() != null);

    // Up must not retract the steer or drop the stashed draft; it navigates history.
    try feedRoutingBytes(&app, "\x1b[A");
    try std.testing.expectEqualStrings("older", app.input_runtime.edit_state.input.items);
    try std.testing.expect(app.agent().worker.queued_steer_text != null);

    // Down past the newest entry restores the stashed draft intact.
    try feedRoutingBytes(&app, "\x1b[B");
    try std.testing.expectEqualStrings("newer", app.input_runtime.edit_state.input.items);
    try feedRoutingBytes(&app, "\x1b[B");
    try std.testing.expectEqualStrings("unsent draft", app.input_runtime.edit_state.input.items);
    try std.testing.expect(app.input_runtime.composer_history.activeIndex() == null);
}

test "app_input_runtime up arrow with a non-empty draft leaves queued steers queued" {
    const alloc = std.testing.allocator;
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    try app.input_runtime.composer_history.installTextEntries(alloc, &.{"older"});
    app.agent().worker.queued_steer_text = "steer text";
    try app.input_runtime.insertionState().insertSlice(alloc, "draft", .preserve);

    try feedRoutingBytes(&app, "\x1b[A");
    try std.testing.expectEqual(@as(usize, 0), app.input_runtime.edit_state.cursor);
    try std.testing.expectEqualStrings("draft", app.input_runtime.edit_state.input.items);
    try std.testing.expect(app.agent().worker.queued_steer_text != null);

    try feedRoutingBytes(&app, "\x1b[A");
    try std.testing.expectEqualStrings("older", app.input_runtime.edit_state.input.items);
    try std.testing.expect(app.agent().worker.queued_steer_text != null);
}

test "app_input_runtime decoded history recall disarms pending Ctrl-C exit" {
    const alloc = std.testing.allocator;
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    try app.input_runtime.composer_history.installTextEntries(alloc, &.{"history sentinel"});

    try Runtime(RoutingFakeApp).handleByte(&app, 3, RoutingFakeApp.input_byte_limit, 100);
    try std.testing.expect(app.input_runtime.gestures.ctrlCExitArmed());
    armEscapeClearForTest(&app.input_runtime, io_mod.milliTimestamp());
    app.shell.render_requests.clearReason(.footer);

    try feedRoutingBytes(&app, "\x1b[A");

    try std.testing.expectEqualStrings("history sentinel", app.input_runtime.edit_state.input.items);
    try std.testing.expect(!app.input_runtime.gestures.ctrlCExitArmed());
    // Up is a key like any other, so it ends the armed double-Esc clear too.
    try std.testing.expect(!app.input_runtime.gestures.escapeClearArmed());
    try std.testing.expect(app.shell.render_requests.hasReason(.footer));
    try std.testing.expect(!app.should_exit);

    app.shell.render_requests.clearReason(.footer);
    try Runtime(RoutingFakeApp).handleByte(&app, 3, RoutingFakeApp.input_byte_limit, 100);
    try std.testing.expectEqualStrings("", app.input_runtime.edit_state.input.items);
    try std.testing.expect(app.input_runtime.gestures.ctrlCExitArmed());
    try std.testing.expect(!app.should_exit);
    try std.testing.expect(app.shell.render_requests.hasReason(.footer));
}

test "app_input_runtime bare Escape disarms pending Ctrl-C exit" {
    const alloc = std.testing.allocator;
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();

    try Runtime(RoutingFakeApp).handleByte(&app, 3, RoutingFakeApp.input_byte_limit, 100);
    try Runtime(RoutingFakeApp).handleByte(&app, 0x1b, RoutingFakeApp.input_byte_limit, 100);
    app.terminal_input_runtime.terminal_action_decoder.started_ms = io_mod.milliTimestamp() - 31;
    app.shell.render_requests.clearReason(.footer);

    try Runtime(RoutingFakeApp).flushPendingEscape(&app, (&app).agent(), 30);

    try std.testing.expect(!app.input_runtime.gestures.ctrlCExitArmed());
    try std.testing.expect(app.shell.render_requests.hasReason(.footer));

    app.shell.render_requests.clearReason(.footer);
    try Runtime(RoutingFakeApp).handleByte(&app, 3, RoutingFakeApp.input_byte_limit, 100);
    try std.testing.expect(app.input_runtime.gestures.ctrlCExitArmed());
    try std.testing.expect(!app.should_exit);
}

test "app_input_runtime holds due theme and cursor reply deadlines while terminal bytes wait" {
    const alloc = std.testing.allocator;
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    const monitor = &app.terminal_input_runtime.terminal_theme_monitor;
    const probe = &app.terminal_input_runtime.terminal_cursor_probe;
    monitor.start();
    _ = monitor.feed(0x1b, 0);
    try probe.begin(.ansi_tagged, 1);

    app.terminal_input_waiting = true;
    Runtime(RoutingFakeApp).pollThemeMonitor(&app, 1_000);
    try std.testing.expectEqual(cursor_probe.PollResult.none, Runtime(RoutingFakeApp).pollCursorProbe(&app, 1_000));
    try std.testing.expectEqual(@as(usize, 1), monitor.candidate_len);
    try std.testing.expect(probe.due(1_000));

    app.terminal_input_waiting = false;
    Runtime(RoutingFakeApp).pollThemeMonitor(&app, 1_000);
    try std.testing.expectEqual(cursor_probe.PollResult.probe_timed_out, Runtime(RoutingFakeApp).pollCursorProbe(&app, 1_000));
    try std.testing.expectEqual(@as(usize, 0), monitor.candidate_len);
}

test "app_input_runtime keeps a timed-out escape while terminal bytes wait, so its tail finishes the key" {
    const alloc = std.testing.allocator;
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();

    try Runtime(RoutingFakeApp).handleByte(&app, 0x1b, RoutingFakeApp.input_byte_limit, 100);
    app.terminal_input_runtime.terminal_action_decoder.started_ms = io_mod.milliTimestamp() - 31;
    app.terminal_input_waiting = true;
    try Runtime(RoutingFakeApp).flushPendingEscape(&app, (&app).agent(), 30);
    try std.testing.expect(app.terminal_input_runtime.hasPendingTerminalAction());

    // The tail that waited unread is `[A`, so the three bytes are one Up key.
    app.terminal_input_waiting = false;
    try Runtime(RoutingFakeApp).handleByte(&app, '[', RoutingFakeApp.input_byte_limit, 100);
    try Runtime(RoutingFakeApp).handleByte(&app, 'A', RoutingFakeApp.input_byte_limit, 100);
    try std.testing.expect(!app.terminal_input_runtime.hasPendingTerminalAction());
    try std.testing.expectEqualStrings("", app.input_runtime.edit_state.input.items);

    // With nothing waiting, the same timeout ends a lone Esc.
    try Runtime(RoutingFakeApp).handleByte(&app, 0x1b, RoutingFakeApp.input_byte_limit, 100);
    app.terminal_input_runtime.terminal_action_decoder.started_ms = io_mod.milliTimestamp() - 31;
    try Runtime(RoutingFakeApp).flushPendingEscape(&app, (&app).agent(), 30);
    try std.testing.expect(!app.terminal_input_runtime.hasPendingTerminalAction());
}

test "app_input_runtime ctrl+j and ctrl+k navigate visible composer pickers" {
    const alloc = std.testing.allocator;
    const cases = [_]struct {
        bytes: []const u8,
        expected_index: usize,
    }{
        .{ .bytes = "\x0a", .expected_index = 3 },
        .{ .bytes = "\x0b", .expected_index = 0 },
        .{ .bytes = "\x1b[106;5u", .expected_index = 3 },
        .{ .bytes = "\x1b[107;5u", .expected_index = 0 },
    };

    for (cases) |case| {
        var app = try RoutingFakeApp.init(alloc);
        defer app.deinit();
        try openRoutingAuthPicker(&app);
        try app.input_runtime.textReplacementState().replace(alloc, "/");
        app.shell.render_requests.clearReason(.footer);

        try feedRoutingBytes(&app, case.bytes);

        try std.testing.expect(app.auth.pickerView().active);
        try std.testing.expectEqual(case.expected_index, app.auth.pickerView().selectedIndex());
        try std.testing.expectEqualStrings("/", app.input_runtime.edit_state.input.items);
        try std.testing.expectEqual(@as(usize, 1), app.input_runtime.edit_state.cursor);
        try std.testing.expect(app.shell.render_requests.hasReason(.footer));
    }
}

test "app_input_runtime ctrl+j and ctrl+k preserve editor fallback behind full transcript" {
    const alloc = std.testing.allocator;
    const cases = [_]struct {
        bytes: []const u8,
        expected_input: []const u8,
    }{
        .{ .bytes = "\x0a", .expected_input = "a\nb" },
        .{ .bytes = "\x0b", .expected_input = "a" },
        .{ .bytes = "\x1b[106;5u", .expected_input = "a\nb" },
        .{ .bytes = "\x1b[107;5u", .expected_input = "a" },
    };

    for (cases) |case| {
        var app = try RoutingFakeApp.init(alloc);
        defer app.deinit();
        activateFullTranscriptForRoutingTest(&app);
        try openRoutingAuthPicker(&app);
        try app.input_runtime.textReplacementState().replace(alloc, "ab");
        app.input_runtime.edit_state.cursor = 1;

        try feedRoutingBytes(&app, case.bytes);

        try std.testing.expectEqualStrings(case.expected_input, app.input_runtime.edit_state.input.items);
        try std.testing.expectEqual(@as(usize, 1), app.auth.pickerView().selectedIndex());
        try std.testing.expect(!app.auth.pickerView().active);
        try std.testing.expect(app.terminal.fullTranscriptScreenActive());
    }
}

test "app_input_runtime modal-only controls do not reach the composer" {
    const alloc = std.testing.allocator;
    const cases = [_]struct {
        kind: RoutingDecisionKind,
        bytes: []const u8,
    }{
        .{ .kind = .question, .bytes = "\x0b" },
        .{ .kind = .question, .bytes = "\x1b[107;5u" },
        .{ .kind = .approval, .bytes = "\x0b" },
        .{ .kind = .approval, .bytes = "\x1b[107;5u" },
        // Ctrl+J raw, in the Kitty protocol, and as modifyOtherKeys sends it:
        // it is no Enter, so it answers neither prompt.
        .{ .kind = .question, .bytes = "\x0a" },
        .{ .kind = .question, .bytes = "\x1b[106;5u" },
        .{ .kind = .question, .bytes = "\x1b[27;5;106~" },
        .{ .kind = .approval, .bytes = "\x0a" },
        .{ .kind = .approval, .bytes = "\x1b[106;5u" },
        .{ .kind = .approval, .bytes = "\x1b[27;5;106~" },
    };

    for ([_]bool{ false, true }) |stacked_subagent| {
        for (cases) |case| {
            var app = try RoutingFakeApp.init(alloc);
            defer app.deinit();
            try activateRoutingDecision(&app, case.kind);
            app.subagents.active = stacked_subagent;
            try openRoutingAuthPicker(&app);
            try app.input_runtime.textReplacementState().replace(alloc, "ab");
            app.input_runtime.edit_state.cursor = 1;

            try feedRoutingBytes(&app, case.bytes);

            try std.testing.expectEqualStrings("ab", app.input_runtime.edit_state.input.items);
            try std.testing.expectEqual(@as(usize, 1), app.auth.pickerView().selectedIndex());
            try std.testing.expect(app.auth.pickerView().active);
            try std.testing.expect(app.agent().question_prompt.isActive() or app.agent().approval_prompt.isActive());
            try std.testing.expectEqual(@as(usize, 0), app.agent().worker.submitted_question_count);
            try std.testing.expect(app.agent().worker.submitted_permission == null);
            try std.testing.expectEqual(@as(usize, 0), app.subagents.handled_keys);

            try std.testing.expectEqual(@as(usize, 0), app.submitted_prompt_count);
        }
    }
}

test "app_input_runtime keys behind a wait card move no hidden picker, close no menu, and edit no draft" {
    const alloc = std.testing.allocator;
    // Ctrl+K and Ctrl+J, raw and in the Kitty protocol, then Ctrl+U and Ctrl+W.
    const cases = [_][]const u8{ "\x0b", "\x0a", "\x1b[107;5u", "\x1b[106;5u", "\x15", "\x17" };
    for (cases) |bytes| {
        var app = try RoutingFakeApp.init(alloc);
        defer app.deinit();
        try openRoutingAuthPicker(&app);
        try app.input_runtime.textReplacementState().replace(alloc, "ab");
        app.input_runtime.edit_state.cursor = 1;
        app.agent().wait_card_prompt.active = true;

        try feedRoutingBytes(&app, bytes);

        try std.testing.expectEqualStrings("ab", app.input_runtime.edit_state.input.items);
        try std.testing.expectEqual(@as(usize, 1), app.auth.pickerView().selectedIndex());
        try std.testing.expect(app.auth.pickerView().active);
        // Ctrl+J is no Enter: the card keeps its question.
        try std.testing.expect(app.agent().wait_card_prompt.isActive());
        try std.testing.expectEqual(@as(usize, 0), app.wait_card_answers);
    }

    // Enter still answers the card with its highlighted choice.
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    app.agent().wait_card_prompt.active = true;
    try feedRoutingBytes(&app, "\r");
    try std.testing.expectEqual(@as(usize, 1), app.wait_card_answers);
    try std.testing.expect(!app.agent().wait_card_prompt.isActive());
}

test "app_input_runtime a paste behind a wait card is dropped, and a sign-in code still pastes" {
    const alloc = std.testing.allocator;
    const paste_rt = input_paste_runtime.PasteEditRuntime(RoutingFakeApp);
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    app.agent().wait_card_prompt.active = true;
    try std.testing.expectEqual(paste_framing.Owner.decision_prompt, paste_rt.pasteCaptureTarget(&app, (&app).agent(), RoutingFakeApp.input_byte_limit).owner);

    // A subagent's card can be lent while the sign-in code entry is open: the
    // code entry keeps the paste.
    try enterPendingDecodedTestSignIn(&app, alloc);
    try std.testing.expect(app.auth.toggleSignInCodeEntry());
    try std.testing.expect(app.auth.signInCodeEntryActive());
    const target = paste_rt.pasteCaptureTarget(&app, (&app).agent(), RoutingFakeApp.input_byte_limit);
    try std.testing.expectEqual(paste_framing.Owner.auth_code, target.owner);
    try paste_rt.pasteDecodedText(&app, (&app).agent(), target, "secret-auth-code", RoutingFakeApp.input_byte_limit);
    try std.testing.expectEqualStrings("secret-auth-code", app.auth.sign_in_code_input.items);
}

test "app_input_runtime a wait card, question, or approval over the sign-in screen takes its keys before the hidden sign-in" {
    const alloc = std.testing.allocator;
    const Prompt = enum { wait_card, question, approval };
    for ([_]Prompt{ .wait_card, .question, .approval }) |prompt| {
        var app = try RoutingFakeApp.init(alloc);
        defer app.deinit();
        try enterPendingDecodedTestSignIn(&app, alloc);
        switch (prompt) {
            .wait_card => app.agent().wait_card_prompt.active = true,
            .question => try activateRoutingDecision(&app, .question),
            .approval => try activateRoutingDecision(&app, .approval),
        }
        if (prompt == .wait_card) {
            // Down moves the card's choice, and Tab, which would open the
            // sign-in's code entry, is the card's to drop.
            try feedRoutingBytes(&app, "\x1b[B");
            try std.testing.expectEqual(@as(usize, 1), app.agent().wait_card_prompt.selected);
            try feedRoutingBytes(&app, "\t");
            try std.testing.expect(!app.auth.signInCodeEntryActive());
        }

        try feedRoutingBytes(&app, "\r");

        switch (prompt) {
            .wait_card => try std.testing.expectEqual(@as(usize, 1), app.wait_card_answers),
            .question => try std.testing.expectEqual(@as(usize, 1), app.agent().worker.submitted_question_count),
            .approval => try std.testing.expect(app.agent().worker.submitted_permission != null),
        }
        // The hidden sign-in is untouched until a picker closes it.
        try std.testing.expect(app.auth.signInEntryActive());
    }
}

test "app_input_runtime a paste over a wait card, question, or approval never answers it, whatever sign-in it hides" {
    const alloc = std.testing.allocator;
    const Prompt = enum { wait_card, question, approval };
    const Hidden = enum { device_sign_in, code_sign_in, api_key_entry };
    for ([_]Prompt{ .wait_card, .question, .approval }) |prompt| {
        for ([_]Hidden{ .device_sign_in, .code_sign_in, .api_key_entry }) |hidden| {
            var app = try RoutingFakeApp.init(alloc);
            defer app.deinit();
            switch (hidden) {
                .device_sign_in => try enterPendingTestSignIn(&app, alloc, false),
                .code_sign_in => try enterPendingTestSignIn(&app, alloc, true),
                .api_key_entry => app.auth.openApiKeyPicker(alloc),
            }
            switch (prompt) {
                .wait_card => app.agent().wait_card_prompt.active = true,
                .question => try activateRoutingDecision(&app, .question),
                .approval => try activateRoutingDecision(&app, .approval),
            }

            // Typed, `1` then Enter would answer the prompt. Pasted, they are text.
            try feedRoutingBytes(&app, "\x1b[200~1\r\x1b[201~");

            switch (prompt) {
                .wait_card => {
                    try std.testing.expectEqual(@as(usize, 0), app.wait_card_answers);
                    try std.testing.expect(app.agent().wait_card_prompt.isActive());
                },
                .question => {
                    try std.testing.expectEqual(@as(usize, 0), app.agent().worker.submitted_question_count);
                    try std.testing.expect(app.agent().question_prompt.isActive());
                },
                .approval => {
                    try std.testing.expect(app.agent().worker.submitted_permission == null);
                    try std.testing.expect(app.agent().approval_prompt.isActive());
                },
            }
            // The hidden picker stays as it was: still open, its code entry
            // still closed, and no pasted byte in its key field.
            try std.testing.expect(!app.input_runtime.paste.active());
            try std.testing.expect(!app.auth.signInCodeEntryActive());
            switch (hidden) {
                .device_sign_in, .code_sign_in => try std.testing.expect(app.auth.signInEntryActive()),
                .api_key_entry => {
                    try std.testing.expect(app.auth.apiKeyEntryActive());
                    try std.testing.expectEqual(@as(usize, 0), app.auth.pickerView().api_key_mask_count);
                },
            }
        }
    }
}

test "app_input_runtime a card that shows mid-paste over the key field or a device sign-in gets none of the paste" {
    const alloc = std.testing.allocator;
    const Prompt = enum { wait_card, question, approval };
    const Picker = enum { device_sign_in, api_key_entry };
    for ([_]Prompt{ .wait_card, .question, .approval }) |prompt| {
        for ([_]Picker{ .device_sign_in, .api_key_entry }) |picker| {
            var app = try RoutingFakeApp.init(alloc);
            defer app.deinit();
            switch (picker) {
                .device_sign_in => try enterPendingTestSignIn(&app, alloc, false),
                .api_key_entry => app.auth.openApiKeyPicker(alloc),
            }
            // The paste starts while the picker shows, so the picker takes it.
            try feedRoutingBytes(&app, "\x1b[200~ab");
            switch (prompt) {
                .wait_card => app.agent().wait_card_prompt.active = true,
                .question => try activateRoutingDecision(&app, .question),
                .approval => try activateRoutingDecision(&app, .approval),
            }
            // Typed, Down, `1`, Esc, and Enter would answer the prompt that
            // showed meanwhile. They are the rest of the picker's paste, and
            // its Ctrl+C closes the picker first, which ends nothing.
            try feedRoutingBytes(&app, "\x03\x1b[B1\x1b\r\x1b[201~");

            switch (prompt) {
                .wait_card => {
                    try std.testing.expectEqual(@as(usize, 0), app.wait_card_answers);
                    try std.testing.expect(app.agent().wait_card_prompt.isActive());
                    try std.testing.expectEqual(@as(usize, 0), app.agent().wait_card_prompt.selected);
                },
                .question => {
                    try std.testing.expectEqual(@as(usize, 0), app.agent().worker.submitted_question_count);
                    try std.testing.expect(app.agent().question_prompt.isActive());
                },
                .approval => {
                    try std.testing.expect(app.agent().worker.submitted_permission == null);
                    try std.testing.expect(app.agent().approval_prompt.isActive());
                },
            }
            // The paste is over, so the next typed key is the prompt's again.
            try std.testing.expect(!app.input_runtime.paste.active());
        }
    }
}

test "app_input_runtime a composer paste that never ends stops after a stall, keeps the draft, and gives typed keys back" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const trace_path = try std.Io.Dir.path.join(alloc, &.{ root, "composer-stall.log" });
    defer alloc.free(trace_path);

    debug_trace.resetForTest();
    defer debug_trace.resetForTest();
    try debug_trace.configureForTestWithScopes(alloc, trace_path, "input");

    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    try feedRoutingBytes(&app, "keep");
    // The end marker never comes, so the paste stalls and ends. Its text is
    // dropped whole, and the draft stays as the person left it.
    try feedRoutingBytes(&app, "\x1b[200~hello");
    try std.testing.expect(app.input_runtime.paste.active());
    try passStalledPaste(&app);
    try std.testing.expect(!app.input_runtime.paste.active());
    try std.testing.expectEqualStrings("keep", app.input_runtime.edit_state.input.items);
    try std.testing.expectEqualStrings("The paste stopped before it finished, so fx dropped it. Paste again.", app.notice_body.items);

    // The keys after the stall are the person's own again.
    try feedRoutingBytes(&app, "x");
    try std.testing.expectEqualStrings("keepx", app.input_runtime.edit_state.input.items);
    debug_trace.shutdown();

    const trace = try readTraceFileForTest(alloc, trace_path);
    defer alloc.free(trace);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, trace, "composer paste dropped bytes=5 reason=stalled"));
}

test "app_input_runtime a paste whose bytes wait unread while fx is slow does not stall" {
    const alloc = std.testing.allocator;
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    try feedRoutingBytes(&app, "keep");
    try feedRoutingBytes(&app, "\x1b[200~hel");
    // fx was slow for over a second while the rest of the paste came: its
    // bytes wait in the terminal, so the sender has not stopped.
    app.terminal_input_waiting = true;
    try passStalledPaste(&app);
    try std.testing.expect(app.input_runtime.paste.active());
    try std.testing.expectEqual(@as(usize, 0), app.notice_write_count);

    // The loop reads them, and the paste ends on its own end marker.
    app.terminal_input_waiting = false;
    try feedRoutingBytes(&app, "lo\x1b[201~");
    try std.testing.expect(!app.input_runtime.paste.active());
    try std.testing.expectEqualStrings("keephello", app.input_runtime.edit_state.input.items);

    // With nothing waiting, a paste that stops still ends after a second.
    try feedRoutingBytes(&app, "\x1b[200~more");
    try passStalledPaste(&app);
    try std.testing.expect(!app.input_runtime.paste.active());
    try std.testing.expectEqualStrings("keephello", app.input_runtime.edit_state.input.items);
}

test "app_input_runtime a picker paste that never ends stops after a stall, so typed keys close the field and answer a later card" {
    const alloc = std.testing.allocator;
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    app.auth.openApiKeyPicker(alloc);
    // The end marker never comes, so the paste stalls and ends, and the
    // person's Ctrl+C then closes the key field.
    try feedRoutingBytes(&app, "\x1b[200~ab");
    try passStalledPaste(&app);
    try std.testing.expect(!app.input_runtime.paste.active());
    try std.testing.expectEqualStrings("The paste stopped before it finished, so fx dropped it. Paste again.", app.notice_body.items);
    try std.testing.expectEqual(@as(usize, 0), app.auth.pickerView().api_key_mask_count);
    try feedRoutingBytes(&app, "\x03");
    try std.testing.expect(!app.auth.apiKeyEntryActive());

    app.agent().wait_card_prompt.active = true;
    try feedRoutingBytes(&app, "\r");

    try std.testing.expectEqual(@as(usize, 1), app.wait_card_answers);
}

test "app_input_runtime a picker paste that never ends does not follow the person into a reopened key field" {
    const alloc = std.testing.allocator;
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    app.auth.openApiKeyPicker(alloc);
    try feedRoutingBytes(&app, "\x1b[200~ab");
    try passStalledPaste(&app);
    try feedRoutingBytes(&app, "\x03");
    try std.testing.expect(!app.input_runtime.paste.active());

    // The person opens the key field again, and a card shows over it.
    app.auth.openApiKeyPicker(alloc);
    app.agent().wait_card_prompt.active = true;
    try feedRoutingBytes(&app, "\r");

    try std.testing.expectEqual(@as(usize, 1), app.wait_card_answers);
}

test "app_input_runtime a lone Esc that ends a read in a picker's paste never reaches a card that showed meanwhile" {
    const alloc = std.testing.allocator;
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    app.auth.openApiKeyPicker(alloc);
    try feedRoutingBytes(&app, "\x1b[200~ab");
    app.agent().wait_card_prompt.active = true;
    // The read ends on an Esc, which only the escape timeout resolves.
    try feedRoutingBytes(&app, "\x1b");
    try Runtime(RoutingFakeApp).flushPendingEscape(&app, (&app).agent(), 0);

    try std.testing.expect(app.agent().wait_card_prompt.isActive());
    try std.testing.expectEqual(@as(usize, 0), app.wait_card_answers);
    try std.testing.expect(!app.agent().worker.cancel_requested);
}

const TestSignInPicker = enum { device_sign_in, api_key_entry };

fn openTestSignInPicker(app: *RoutingFakeApp, alloc: std.mem.Allocator, picker: TestSignInPicker) !void {
    switch (picker) {
        .device_sign_in => try enterPendingTestSignIn(app, alloc, false),
        .api_key_entry => app.auth.openApiKeyPicker(alloc),
    }
}

fn testSignInPickerOpen(app: *RoutingFakeApp, picker: TestSignInPicker) bool {
    return switch (picker) {
        .device_sign_in => app.auth.signInEntryActive(),
        .api_key_entry => app.auth.apiKeyEntryActive(),
    };
}

/// Runs the input clock past the point where a paste with no new bytes has
/// stalled: the event loop's next pass sees the paste's last
/// bytes, and a later pass finds none.
fn passStalledPaste(app: *RoutingFakeApp) !void {
    const now = io_mod.milliTimestamp();
    try Runtime(RoutingFakeApp).expireTerminalInputGestures(app, app.agent(), now);
    try Runtime(RoutingFakeApp).expireTerminalInputGestures(app, app.agent(), now + 5_000);
}

test "app_input_runtime an Esc in a sign-in paste that never ends closes no picker, and a later card still takes typed keys" {
    const alloc = std.testing.allocator;
    // A Kitty Esc, and an Esc that the next byte resolves at once.
    for ([_][]const u8{ "\x1b[27u", "\x1b\x1b" }) |esc| {
        for ([_]TestSignInPicker{ .device_sign_in, .api_key_entry }) |picker| {
            var app = try RoutingFakeApp.init(alloc);
            defer app.deinit();
            try openTestSignInPicker(&app, alloc, picker);
            try feedRoutingBytes(&app, "\x1b[200~ab");
            try feedRoutingBytes(&app, esc);
            app.agent().wait_card_prompt.active = true;

            // The end marker never comes, so the paste stalls and ends.
            try passStalledPaste(&app);
            try feedRoutingBytes(&app, "\r");

            try std.testing.expectEqual(@as(usize, 1), app.wait_card_answers);
            // The Esc was part of the paste, so it closed no picker.
            try std.testing.expect(testSignInPickerOpen(&app, picker));
        }
    }
}

test "app_input_runtime a sign-in that closes by itself during a paste that never ends leaves a later card its keys" {
    const alloc = std.testing.allocator;
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    try enterPendingTestSignIn(&app, alloc, false);
    try feedRoutingBytes(&app, "\x1b[200~ab");
    // The sign-in fails or finishes on its own, with no key pressed.
    _ = app.auth.popPickerStage(alloc);
    try std.testing.expect(!app.auth.signInEntryActive());
    app.agent().wait_card_prompt.active = true;

    try passStalledPaste(&app);
    try feedRoutingBytes(&app, "\r");

    try std.testing.expectEqual(@as(usize, 1), app.wait_card_answers);
}

test "app_input_runtime a sign-in paste whose first read holds Ctrl+C answers no card that shows before its second read" {
    const alloc = std.testing.allocator;
    for ([_]TestSignInPicker{ .device_sign_in, .api_key_entry }) |picker| {
        var app = try RoutingFakeApp.init(alloc);
        defer app.deinit();
        try openTestSignInPicker(&app, alloc, picker);
        try feedRoutingBytes(&app, "\x1b[200~ab\x03");
        app.agent().wait_card_prompt.active = true;
        // Typed, `1` then Enter would answer the card. They are the rest of
        // the paste.
        try feedRoutingBytes(&app, "1\r\x1b[201~");

        try std.testing.expectEqual(@as(usize, 0), app.wait_card_answers);
        try std.testing.expect(app.agent().wait_card_prompt.isActive());
        try std.testing.expectEqual(@as(usize, 0), app.agent().wait_card_prompt.selected);

        // The paste is over, so a typed Enter is the card's.
        try feedRoutingBytes(&app, "\r");
        try std.testing.expectEqual(@as(usize, 1), app.wait_card_answers);
    }
}

test "app_input_runtime a long key-field paste whose reads come with no settle between them never stalls" {
    const alloc = std.testing.allocator;
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    app.auth.openApiKeyPicker(alloc);
    const start = io_mod.milliTimestamp();
    // The event loop settles a delivery only once no more input is ready,
    // so a long paste's reads can run for seconds with no settle.
    for ("\x1b[200~abc") |byte| try Runtime(RoutingFakeApp).handleByte(&app, byte, RoutingFakeApp.input_byte_limit, 100);
    try Runtime(RoutingFakeApp).expireTerminalInputGestures(&app, app.agent(), start + 700);
    for ("def") |byte| try Runtime(RoutingFakeApp).handleByte(&app, byte, RoutingFakeApp.input_byte_limit, 100);
    try Runtime(RoutingFakeApp).expireTerminalInputGestures(&app, app.agent(), start + 1_400);
    try std.testing.expect(app.input_runtime.paste.active());
    try feedRoutingBytes(&app, "\x1b[201~");

    try std.testing.expect(app.auth.apiKeyEntryActive());
    try std.testing.expectEqual(@as(usize, 6), app.auth.pickerView().api_key_mask_count);
}

test "app_input_runtime a device sign-in drops any paste with the same notice, whatever it holds" {
    const alloc = std.testing.allocator;
    const too_long: [9000]u8 = @splat('k');
    // Too long for a key, control bytes only, and invalid UTF-8.
    const pastes = [_][]const u8{ &too_long, "\x03\x04\x1b", "ab\xffcd" };
    for (pastes) |text| {
        var app = try RoutingFakeApp.init(alloc);
        defer app.deinit();
        try enterPendingTestSignIn(&app, alloc, false);
        try feedRoutingBytes(&app, "\x1b[200~");
        try feedRoutingBytes(&app, text);
        try feedRoutingBytes(&app, "\x1b[201~");

        try std.testing.expectEqualStrings("this prompt doesn't take pasted text", app.notice_body.items);
        try std.testing.expect(app.auth.signInEntryActive());
        try std.testing.expect(!app.input_runtime.paste.active());
    }
}

test "app_input_runtime a key paste that does not fit beside the key already typed is refused whole, with a notice" {
    const alloc = std.testing.allocator;
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    app.auth.openApiKeyPicker(alloc);
    const typed: [8000]u8 = @splat('t');
    try feedRoutingBytes(&app, &typed);
    const typed_len = app.auth.api_key_input.items.len;
    try std.testing.expectEqual(@as(usize, 8000), typed_len);

    const pasted: [300]u8 = @splat('p');
    try feedRoutingBytes(&app, "\x1b[200~" ++ pasted ++ "\x1b[201~");

    // Not one pasted byte is kept: the key is the person's typed text.
    try std.testing.expectEqual(typed_len, app.auth.api_key_input.items.len);
    try std.testing.expectEqualStrings("The pasted key is too long.", app.notice_body.items);
    try std.testing.expect(app.auth.apiKeyEntryActive());

    // A paste that fits still lands whole.
    const fits: [192]u8 = @splat('f');
    try feedRoutingBytes(&app, "\x1b[200~" ++ fits ++ "\x1b[201~");
    try std.testing.expectEqual(@as(usize, 8192), app.auth.api_key_input.items.len);
}

test "app_input_runtime a stalled paste over a device sign-in gets the notice that the sign-in takes no paste" {
    const alloc = std.testing.allocator;
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    try enterPendingTestSignIn(&app, alloc, false);
    try feedRoutingBytes(&app, "\x1b[200~ab");
    try passStalledPaste(&app);

    try std.testing.expect(!app.input_runtime.paste.active());
    try std.testing.expectEqualStrings("this prompt doesn't take pasted text", app.notice_body.items);
    try std.testing.expect(app.auth.signInEntryActive());
}

test "app_input_runtime a key paste refused for its size traces every byte it brought" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const trace_path = try std.Io.Dir.path.join(alloc, &.{ root, "key-paste-limit.log" });
    defer alloc.free(trace_path);

    debug_trace.resetForTest();
    defer debug_trace.resetForTest();
    try debug_trace.configureForTestWithScopes(alloc, trace_path, "input");

    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    app.auth.openApiKeyPicker(alloc);
    const typed: [8000]u8 = @splat('t');
    try feedRoutingBytes(&app, &typed);
    // 193 bytes into a field with room for 192.
    const pasted: [193]u8 = @splat('p');
    try feedRoutingBytes(&app, "\x1b[200~" ++ pasted ++ "\x1b[201~");
    try std.testing.expectEqual(@as(usize, 8000), app.auth.api_key_input.items.len);
    debug_trace.shutdown();

    const trace = try readTraceFileForTest(alloc, trace_path);
    defer alloc.free(trace);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, trace, "sign-in paste dropped bytes=193 reason=input_limit"));
}

test "app_input_runtime a sign-in paste dropped whole traces every byte it brought" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const Case = enum { stalled_into_full_field, control_bytes_over_device_sign_in };
    for (std.enums.values(Case)) |case| {
        const trace_path = try std.Io.Dir.path.join(alloc, &.{ root, @tagName(case) });
        defer alloc.free(trace_path);
        debug_trace.resetForTest();
        defer debug_trace.resetForTest();
        try debug_trace.configureForTestWithScopes(alloc, trace_path, "input");

        var app = try RoutingFakeApp.init(alloc);
        defer app.deinit();
        const expected = switch (case) {
            .stalled_into_full_field => expected: {
                app.auth.openApiKeyPicker(alloc);
                const typed: [auth_runtime.max_api_key_entry_bytes]u8 = @splat('t');
                try feedRoutingBytes(&app, &typed);
                try feedRoutingBytes(&app, "\x1b[200~abcde");
                try passStalledPaste(&app);
                break :expected "sign-in paste dropped bytes=5 reason=stalled";
            },
            .control_bytes_over_device_sign_in => expected: {
                try enterPendingTestSignIn(&app, alloc, false);
                try feedRoutingBytes(&app, "\x1b[200~\x03\x04\x01\x1b[201~");
                break :expected "sign-in paste dropped bytes=3 reason=no_key_field";
            },
        };
        debug_trace.shutdown();

        try std.testing.expect(!app.input_runtime.paste.active());
        const trace = try readTraceFileForTest(alloc, trace_path);
        defer alloc.free(trace);
        std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, trace, expected)) catch |err| {
            std.debug.print("case={s} trace:\n{s}\n", .{ @tagName(case), trace });
            return err;
        };
    }
}

test "app_input_runtime control bytes in a key-field paste close nothing, and its text fills the field" {
    const alloc = std.testing.allocator;
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    app.auth.openApiKeyPicker(alloc);
    try feedRoutingBytes(&app, "\x1b[200~sk-a\x03\x04b\x1b[201~");

    try std.testing.expect(app.auth.apiKeyEntryActive());
    try std.testing.expectEqual(@as(usize, 5), app.auth.pickerView().api_key_mask_count);
    try std.testing.expect(!app.input_runtime.paste.active());
}

const RoutingDraftKind = enum {
    text,
    paste,
    image,
    /// Up recalled history over the typed draft and Ctrl+U cleared the
    /// recalled text, so the draft waits behind an empty composer for Down.
    browsed,
};

fn seedRoutingDraftForGuard(app: *RoutingFakeApp, kind: RoutingDraftKind) !void {
    switch (kind) {
        .browsed => {
            try primeComposerHistoryForTest(RoutingFakeApp, app, "guarded draft");
            try feedRoutingBytes(app, "\x15");
            try expectRoutingDraftForGuard(app, .browsed);
        },
        .text => try app.input_runtime.textReplacementState().replace(app.alloc, "guarded draft"),
        .paste => try app.input_runtime.entities.pasted_blocks.append(app.alloc, .{
            .id = 1,
            .text = try app.alloc.dupe(u8, "guarded pasted text"),
            .line_count = 1,
        }),
        .image => try agents.screenAgentOf(app).pending_images.append(app.alloc, .{
            .id = 1,
            .path = try app.alloc.dupe(u8, "/tmp/guarded-image.png"),
            .media_type = try app.alloc.dupe(u8, "image/png"),
        }),
    }
}

fn expectRoutingDraftForGuard(app: *const RoutingFakeApp, kind: RoutingDraftKind) !void {
    switch (kind) {
        .browsed => {
            try std.testing.expectEqual(@as(usize, 0), app.input_runtime.edit_state.input.items.len);
            try std.testing.expectEqual(@as(?usize, 0), app.input_runtime.composer_history.activeIndex());
            try std.testing.expectEqualStrings("guarded draft", app.input_runtime.composer_history.draftText().?);
        },
        .text => try std.testing.expectEqualStrings("guarded draft", app.input_runtime.edit_state.input.items),
        .paste => {
            try std.testing.expectEqual(@as(usize, 0), app.input_runtime.edit_state.input.items.len);
            try std.testing.expectEqual(@as(usize, 1), app.input_runtime.entities.pasted_blocks.items.len);
            try std.testing.expectEqualStrings("guarded pasted text", app.input_runtime.entities.pasted_blocks.items[0].text);
        },
        .image => {
            try std.testing.expectEqual(@as(usize, 0), app.input_runtime.edit_state.input.items.len);
            try std.testing.expectEqual(@as(usize, 1), agents.screenAgentOf(app).pending_images.items.len);
            try std.testing.expectEqualStrings("/tmp/guarded-image.png", agents.screenAgentOf(app).pending_images.items[0].path);
        },
    }
}

test "app_input_runtime ctrl+l preserves text paste and image drafts" {
    const alloc = std.testing.allocator;
    const control_sequences = [_][]const u8{
        "\x0c",
        "\x1b[108;5u",
    };
    const draft_kinds = [_]RoutingDraftKind{ .text, .paste, .image };

    for (control_sequences) |bytes| {
        for (draft_kinds) |kind| {
            var app = try RoutingFakeApp.init(alloc);
            defer app.deinit();
            defer app.clearPendingImages(app.agent());
            try seedRoutingDraftForGuard(&app, kind);

            try feedRoutingBytes(&app, bytes);

            try std.testing.expect(app.last_command == null);
            try expectRoutingDraftForGuard(&app, kind);
        }
    }
}

test "app_input_runtime ctrl+l does not invoke the clear command" {
    const alloc = std.testing.allocator;
    const control_sequences = [_][]const u8{
        "\x0c",
        "\x1b[108;5u",
    };

    for (control_sequences) |bytes| {
        var app = try RoutingFakeApp.init(alloc);
        defer app.deinit();

        try feedRoutingBytes(&app, bytes);

        try std.testing.expect(app.last_command == null);
    }
}

test "app_input_runtime cmd+r refuses to open sessions over text paste image and browsed drafts" {
    const alloc = std.testing.allocator;
    const draft_kinds = [_]RoutingDraftKind{ .text, .paste, .image, .browsed };

    for (draft_kinds) |kind| {
        var app = try RoutingFakeApp.init(alloc);
        defer app.deinit();
        defer app.clearPendingImages(app.agent());
        try seedRoutingDraftForGuard(&app, kind);

        try feedRoutingBytes(&app, "\x1b[114;9u");

        try std.testing.expect(!app.agent().session_persistence.session_picker.active);
        try expectRoutingDraftForGuard(&app, kind);
        try std.testing.expectEqualStrings("session", app.notice_topic.items);
        try std.testing.expectEqual(types.NoticeTone.neutral, app.notice_tone);
        try std.testing.expectEqualStrings(
            "submit or clear the draft before switching sessions",
            app.notice_body.items,
        );
    }
}

test "app_input_runtime a bound preview command refuses over text paste image and browsed drafts" {
    const alloc = std.testing.allocator;
    const draft_kinds = [_]RoutingDraftKind{ .text, .paste, .image, .browsed };

    for (draft_kinds) |kind| {
        var app = try RoutingFakeApp.init(alloc);
        defer app.deinit();
        defer app.clearPendingImages(app.agent());
        try seedRoutingDraftForGuard(&app, kind);

        try Runtime(RoutingFakeApp).runBoundCommand(&app, app.agent(), "/model provider/target-model");

        try expectRoutingDraftForGuard(&app, kind);
        try std.testing.expect(app.last_command == null);
        try std.testing.expectEqualStrings("shortcut", app.notice_topic.items);
        try std.testing.expectEqualStrings(
            "clear the draft to use this shortcut's command; nothing changed",
            app.notice_body.items,
        );
    }
}

test "app_input_runtime double Esc clears a draft history browsing set aside" {
    const alloc = std.testing.allocator;
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    try seedRoutingDraftForGuard(&app, .browsed);

    try feedRoutingBytes(&app, "\x1b[27u");
    try std.testing.expect(app.input_runtime.gestures.escapeClearArmed());
    try expectRoutingDraftForGuard(&app, .browsed);

    try feedRoutingBytes(&app, "\x1b[27u");
    try std.testing.expect(!app.input_runtime.gestures.escapeClearArmed());
    try std.testing.expectEqual(@as(?usize, null), app.input_runtime.composer_history.activeIndex());
    try std.testing.expect(app.input_runtime.composer_history.draftView() == null);
    try std.testing.expectEqualStrings("", app.input_runtime.edit_state.input.items);
}

test "app_input_runtime double Esc traces the size and pasted blocks of the browsed draft it drops" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const trace_path = try std.Io.Dir.path.join(alloc, &.{ root, "browsed-clear.log" });
    defer alloc.free(trace_path);

    debug_trace.resetForTest();
    defer debug_trace.resetForTest();
    try debug_trace.configureForTestWithScopes(alloc, trace_path, "input");

    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    try app.input_runtime.composer_history.installTextEntries(alloc, &.{"history entry"});
    try app.input_runtime.textReplacementState().replace(alloc, "guarded draft");
    try app.input_runtime.entities.pasted_blocks.append(alloc, .{
        .id = 1,
        .text = try alloc.dupe(u8, "secret pasted text"),
        .line_count = 1,
        .span = .{ .raw_start = 0, .raw_end = 7 },
    });
    try input_completion_runtime.CompletionRuntime(RoutingFakeApp).navigatePromptHistory(&app, app.agent(), -1);
    try feedRoutingBytes(&app, "\x15");
    try std.testing.expectEqual(@as(usize, 0), app.input_runtime.edit_state.input.items.len);
    try std.testing.expectEqual(@as(usize, 1), app.input_runtime.composer_history.draftView().?.pasted_blocks.len);

    try feedRoutingBytes(&app, "\x1b[27u");
    try feedRoutingBytes(&app, "\x1b[27u");
    try std.testing.expect(app.input_runtime.composer_history.draftView() == null);
    debug_trace.shutdown();

    const trace = try readTraceFileForTest(alloc, trace_path);
    defer alloc.free(trace);
    try std.testing.expect(std.mem.find(
        u8,
        trace,
        "draft cleared reason=double_escape input_bytes=0 pasted_blocks=0 images=0 browsed_draft_bytes=13 browsed_pasted_blocks=1 browsed_images=0",
    ) != null);
    try std.testing.expect(std.mem.find(u8, trace, "secret pasted text") == null);
    try std.testing.expect(std.mem.find(u8, trace, "guarded draft") == null);
}

test "app_input_runtime Ctrl+C over an empty composer leaves a draft history browsing set aside for Down" {
    const alloc = std.testing.allocator;
    for ([_]bool{ false, true }) |stream_active| {
        var app = try RoutingFakeApp.init(alloc);
        defer app.deinit();
        try seedRoutingDraftForGuard(&app, .browsed);
        app.agent().stream.active = stream_active;

        try feedRoutingBytes(&app, "\x03");

        // Ctrl+C acts on the screen: it stops the turn or arms exit.
        try std.testing.expectEqual(stream_active, app.agent().worker.cancel_requested);
        try std.testing.expect(app.input_runtime.gestures.ctrlCExitArmed());
        try std.testing.expect(!app.should_exit);
        try expectRoutingDraftForGuard(&app, .browsed);

        try Runtime(RoutingFakeApp).routeComposerShortcutAction(&app, app.agent(), .history_next, RoutingFakeApp.input_byte_limit);
        try std.testing.expectEqualStrings("guarded draft", app.input_runtime.edit_state.input.items);
    }
}

test "app_input_runtime cmd+r keeps empty composer picker behavior" {
    const alloc = std.testing.allocator;
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();

    try feedRoutingBytes(&app, "\x1b[114;9u");

    try std.testing.expect(app.agent().session_persistence.session_picker.active);
}

test "app_input_runtime ctrl+l leaves the session catalog open" {
    const alloc = std.testing.allocator;
    const cases = [_][]const u8{
        "\x0c",
        "\x1b[108;5u",
    };

    for (cases) |bytes| {
        var app = try RoutingFakeApp.init(alloc);
        defer app.deinit();
        try app.input_runtime.textReplacementState().replace(alloc, "draft with paste");
        try app.input_runtime.entities.pasted_blocks.append(alloc, .{
            .id = 1,
            .text = try alloc.dupe(u8, "owned pasted text"),
            .line_count = 1,
        });
        app.agent().session_persistence.session_picker.active = true;

        try feedRoutingBytes(&app, bytes);

        try std.testing.expect(app.last_command == null);
        try std.testing.expectEqualStrings("draft with paste", app.input_runtime.edit_state.input.items);
        try std.testing.expectEqual(@as(usize, 1), app.input_runtime.entities.pasted_blocks.items.len);
        try std.testing.expect(app.agent().session_persistence.session_picker.active);
    }
}

test "app_input_runtime decision prompts consume raw and kitty ctrl+l" {
    const alloc = std.testing.allocator;
    const cases = [_]struct {
        kind: RoutingDecisionKind,
        bytes: []const u8,
    }{
        .{ .kind = .question, .bytes = "\x0c" },
        .{ .kind = .question, .bytes = "\x1b[108;5u" },
        .{ .kind = .approval, .bytes = "\x0c" },
        .{ .kind = .approval, .bytes = "\x1b[108;5u" },
    };

    for ([_]bool{ false, true }) |stacked_subagent| {
        for (cases) |case| {
            var app = try RoutingFakeApp.init(alloc);
            defer app.deinit();
            try activateRoutingDecision(&app, case.kind);
            app.subagents.active = stacked_subagent;
            try app.input_runtime.textReplacementState().replace(alloc, "draft");

            try feedRoutingBytes(&app, case.bytes);

            try std.testing.expect(app.last_command == null);
            try std.testing.expectEqualStrings("draft", app.input_runtime.edit_state.input.items);
            try std.testing.expect(app.agent().question_prompt.isActive() or app.agent().approval_prompt.isActive());
            try std.testing.expectEqual(@as(usize, 0), app.subagents.handled_keys);
        }
    }
}

test "app_input_runtime active multiline history moves vertically before advancing" {
    const alloc = std.testing.allocator;
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    try app.input_runtime.composer_history.installTextEntries(alloc, &.{ "older", "newer top\nnewer bottom" });
    try app.input_runtime.textReplacementState().replace(alloc, "draft top\ndraft bottom");

    try input_completion_runtime.CompletionRuntime(RoutingFakeApp).navigatePromptHistory(&app, (&app).agent(), -1);
    try std.testing.expectEqualStrings("newer top\nnewer bottom", app.input_runtime.edit_state.input.items);
    _ = horizontal_navigation.move(
        .character_left,
        &app.input_runtime.edit_state,
        &app.input_runtime.entities,
        &app.input_runtime.vertical_navigation,
    );
    try feedRoutingBytes(&app, "\x1b[A");
    try std.testing.expectEqualStrings("newer top\nnewer bottom", app.input_runtime.edit_state.input.items);
    try std.testing.expectEqual(@as(usize, "newer top".len), app.input_runtime.edit_state.cursor);
    try feedRoutingBytes(&app, "\x1b[A");
    try std.testing.expectEqualStrings("newer top\nnewer bottom", app.input_runtime.edit_state.input.items);
    try std.testing.expectEqual(@as(usize, 0), app.input_runtime.edit_state.cursor);
    try feedRoutingBytes(&app, "\x1b[A");
    try std.testing.expectEqualStrings("older", app.input_runtime.edit_state.input.items);
    try feedRoutingBytes(&app, "\x1b[B");
    try std.testing.expectEqualStrings("newer top\nnewer bottom", app.input_runtime.edit_state.input.items);
    try std.testing.expectEqual(app.input_runtime.edit_state.input.items.len, app.input_runtime.edit_state.cursor);
    try feedRoutingBytes(&app, "\x1b[B");
    try std.testing.expectEqualStrings("draft top\ndraft bottom", app.input_runtime.edit_state.input.items);
    try std.testing.expectEqual(app.input_runtime.edit_state.input.items.len, app.input_runtime.edit_state.cursor);

    try input_completion_runtime.CompletionRuntime(RoutingFakeApp).navigatePromptHistory(&app, (&app).agent(), -1);
    try input_completion_runtime.CompletionRuntime(RoutingFakeApp).navigatePromptHistory(&app, (&app).agent(), -1);
    try std.testing.expectEqualStrings("older", app.input_runtime.edit_state.input.items);

    try openRoutingAuthPicker(&app);
    try feedRoutingBytes(&app, "\x1b[A");
    try std.testing.expectEqual(@as(usize, 0), app.auth.pickerView().selectedIndex());
    try std.testing.expectEqualStrings("older", app.input_runtime.edit_state.input.items);
}

test "app_input_runtime editing recalled history keeps the original draft reachable" {
    const alloc = std.testing.allocator;
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    try app.input_runtime.composer_history.installTextEntries(alloc, &.{"historical prompt"});
    try app.input_runtime.textReplacementState().replace(alloc, "unsent draft");

    try input_completion_runtime.CompletionRuntime(RoutingFakeApp).navigatePromptHistory(&app, (&app).agent(), -1);
    try Runtime(RoutingFakeApp).handleByte(&app, '!', RoutingFakeApp.input_byte_limit, 100);

    try std.testing.expectEqualStrings("historical prompt!", app.input_runtime.edit_state.input.items);
    try std.testing.expectEqual(@as(?usize, 0), app.input_runtime.composer_history.activeIndex());
    try std.testing.expectEqualStrings("unsent draft", app.input_runtime.composer_history.draftText().?);

    try Runtime(RoutingFakeApp).routeComposerShortcutAction(
        &app,
        (&app).agent(),
        .history_next,
        RoutingFakeApp.input_byte_limit,
    );
    try std.testing.expectEqualStrings("unsent draft", app.input_runtime.edit_state.input.items);
    try std.testing.expectEqual(@as(?usize, null), app.input_runtime.composer_history.activeIndex());
    try std.testing.expect(app.input_runtime.composer_history.draftView() == null);
}

test "app_input_runtime alt+d deletes the next composer word" {
    const alloc = std.testing.allocator;
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    try app.input_runtime.textReplacementState().replace(alloc, "alpha beta");
    app.input_runtime.edit_state.cursor = 0;

    try feedRoutingBytes(&app, "\x1bd");

    try std.testing.expectEqualStrings("beta", app.input_runtime.edit_state.input.items);
    try std.testing.expectEqual(@as(usize, 0), app.input_runtime.edit_state.cursor);
}

test "app_input_runtime backslash enter inserts newline after enter-owned handlers decline" {
    const alloc = std.testing.allocator;
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    try app.input_runtime.textReplacementState().replace(alloc, "one\\");

    try Runtime(RoutingFakeApp).handleByte(&app, '\r', RoutingFakeApp.input_byte_limit, 100);

    try std.testing.expectEqualStrings("one\n", app.input_runtime.edit_state.input.items);
    try std.testing.expectEqual(@as(usize, 0), app.submitted_prompt_count);
}

test "app_input_runtime backslash enter is consumed by an active command skills menu" {
    const alloc = std.testing.allocator;
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    const skills = [_]skill_runtime.Skill{.{
        .name = "review",
        .description = "",
        .path = "/tmp/review/SKILL.md",
        .source = .global_fx,
    }};
    app.skills.items = @constCast(&skills);
    app.skills.openMenu();
    // No skill matches the query, so the menu has nothing to pick and keeps
    // Enter. A query of only `\` would match every skill.
    try app.input_runtime.textReplacementState().replace(alloc, "zq\\");

    try Runtime(RoutingFakeApp).handleByte(&app, '\r', RoutingFakeApp.input_byte_limit, 100);

    try std.testing.expect(!std.mem.eql(u8, app.input_runtime.edit_state.input.items, "\n"));
    try std.testing.expectEqual(@as(usize, 0), app.submitted_prompt_count);
    try std.testing.expect(app.skills.menu.active);
}

test "app_input_runtime decision prompt owns and discards bracketed paste" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const trace_path = try std.Io.Dir.path.join(alloc, &.{ root, "decision-paste.log" });
    defer alloc.free(trace_path);

    debug_trace.resetForTest();
    defer debug_trace.resetForTest();
    try debug_trace.configureForTestWithScopes(alloc, trace_path, "input");

    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    try std.testing.expect(try app.agent().approval_prompt.syncRequest(alloc, .{ .label = "shell.run npm test" }));

    const payload = "typing\t\r\n" ++ "\x03" ++ "\x1b[99;5u" ++ "\x1b[A" ++ "\x1b[200~";
    try feedRoutingBytes(&app, "\x1b[200~");
    try std.testing.expectEqual(paste_framing.Owner.decision_prompt, app.input_runtime.paste.owner);
    try feedRoutingBytes(&app, payload);
    try std.testing.expect(app.agent().approval_prompt.isActive());
    try std.testing.expect(app.agent().worker.submitted_permission == null);
    try std.testing.expectEqual(@as(usize, 0), app.input_runtime.edit_state.input.items.len);
    try std.testing.expectEqual(@as(usize, 0), app.input_runtime.paste.buffer.items.len);

    try feedRoutingBytes(&app, "\x1b[201~");
    try std.testing.expectEqual(paste_framing.Owner.none, app.input_runtime.paste.owner);
    try std.testing.expect(app.agent().approval_prompt.isActive());
    debug_trace.shutdown();

    const trace = try readTraceFileForTest(alloc, trace_path);
    defer alloc.free(trace);
    const needle = try alloc.print("decision prompt paste dropped bytes={d} reason=decision_prompt_active", .{payload.len});
    defer alloc.free(needle);
    try std.testing.expect(std.mem.find(u8, trace, needle) != null);
}

test "app_input_runtime rejects same-epoch paste suffix without submitting it" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const trace_path = try std.Io.Dir.path.join(alloc, &.{ root, "same-epoch-paste-suffix.log" });
    defer alloc.free(trace_path);

    debug_trace.resetForTest();
    defer debug_trace.resetForTest();
    try debug_trace.configureForTestWithScopes(alloc, trace_path, "input");

    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    try app.input_runtime.textReplacementState().replace(alloc, "keep");
    countClipboardReads(&app);

    try feedRoutingBytes(
        &app,
        "\x1b[200~\x1b[201~/version\r\x1b[201~",
    );

    try std.testing.expectEqualStrings("keep", app.input_runtime.edit_state.input.items);
    try std.testing.expectEqual(@as(usize, 0), app.submitted_prompt_count);
    // The end marker had input after it in the same delivery, so the empty paste
    // does not check the clipboard: the only notice is the ignored suffix.
    try std.testing.expectEqual(@as(usize, 0), app.clipboard_image_reads);
    try std.testing.expect(app.clipboard_read.phase == .idle);
    try std.testing.expectEqual(@as(usize, 1), app.notice_write_count);
    try std.testing.expectEqual(paste_framing.Owner.none, app.input_runtime.paste.owner);

    debug_trace.shutdown();
    const trace = try readTraceFileForTest(alloc, trace_path);
    defer alloc.free(trace);
    try std.testing.expect(std.mem.find(u8, trace, "paste suffix dropped owner=composer bytes=") != null);
    try std.testing.expect(std.mem.find(u8, trace, "reason=same_delivery_as_end_marker") != null);
    try std.testing.expectEqual(@as(usize, 0), std.mem.count(u8, trace, "composer paste empty action=clipboard_image"));

    try feedRoutingBytes(&app, "\r");
    try std.testing.expectEqual(@as(usize, 1), app.submitted_prompt_count);
    try std.testing.expectEqualStrings("keep", app.submitted_prompt[0..app.submitted_prompt_len]);
}

test "app_input_runtime keeps a paste but not a same-epoch enter after it" {
    const alloc = std.testing.allocator;
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    try app.input_runtime.textReplacementState().replace(alloc, "prior");

    try feedRoutingBytes(&app, "\x1b[200~new\x1b[201~\r");

    try std.testing.expectEqualStrings("priornew", app.input_runtime.edit_state.input.items);
    try std.testing.expectEqual(@as(usize, 0), app.submitted_prompt_count);
    try std.testing.expectEqual(@as(usize, 1), app.notice_write_count);
}

test "app_input_runtime approval amendment accepts bracketed paste" {
    const alloc = std.testing.allocator;
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    try std.testing.expect(try app.agent().approval_prompt.syncRequest(alloc, .{ .label = "shell.run npm test" }));

    try feedRoutingBytes(&app, "\t");
    try std.testing.expect(app.agent().approval_prompt.isAmending());

    const payload = "pasted amendment marker " ++
        "\\x1b[200~" ++
        "\x1b[200~" ++
        "\x1b[201;1~" ++
        "\t\r\x03";
    try feedRoutingBytes(&app, "\x1b[200~");
    try std.testing.expectEqual(paste_framing.Owner.approval_amendment, app.input_runtime.paste.owner);
    try feedRoutingBytes(&app, payload);

    try std.testing.expect(app.agent().approval_prompt.isActive());
    try std.testing.expect(app.agent().approval_prompt.isAmending());
    try std.testing.expect(app.agent().worker.submitted_permission == null);
    try std.testing.expectEqual(@as(usize, 0), app.input_runtime.edit_state.input.items.len);
    try std.testing.expectEqualStrings("", app.agent().approval_prompt.decision.selectedDraft());

    try feedRoutingBytes(&app, "\x1b[201~");
    try std.testing.expectEqual(paste_framing.Owner.none, app.input_runtime.paste.owner);
    try std.testing.expect(app.agent().approval_prompt.isActive());
    try std.testing.expect(app.agent().approval_prompt.isAmending());
    try std.testing.expect(app.agent().worker.submitted_permission == null);
    try std.testing.expectEqual(@as(usize, 0), app.input_runtime.edit_state.input.items.len);
    try std.testing.expectEqualStrings(
        "pasted amendment marker \\x1b[200~[200~[201;1~  ",
        app.agent().approval_prompt.decision.selectedDraft(),
    );
}

test "app_input_runtime approval amendment rejects oversized paste visibly" {
    const alloc = std.testing.allocator;
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    try std.testing.expect(try app.agent().approval_prompt.syncRequest(alloc, .{
        .label = "shell.run npm test",
    }));
    try Runtime(RoutingFakeApp).handleByte(&app, '\t', 2, 100);

    try feedRoutingBytesWithLimit(&app, "\x1b[200~abc\x1b[201~", 2);

    try std.testing.expectEqualStrings("", app.agent().approval_prompt.decision.selectedDraft());
    try std.testing.expectEqual(@as(usize, 1), app.notice_write_count);
    try std.testing.expectEqualStrings("input", app.notice_topic.items);
    try std.testing.expect(app.shell.render_requests.hasReason(.modal));
}

test "app_input_runtime keeps composer and decision input limits independent" {
    const alloc = std.testing.allocator;
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    const limits = paste_framing.InputLimits{
        .composer_bytes = 4,
        .decision_bytes = 2,
    };

    for ("abcd") |byte| {
        try Runtime(RoutingFakeApp).handleTerminalByteWithLimits(
            &app,
            byte,
            limits,
            100,
        );
    }
    try std.testing.expectEqualStrings("abcd", app.input_runtime.edit_state.input.items);

    try std.testing.expect(try app.agent().approval_prompt.syncRequest(
        alloc,
        .{ .label = "shell.run npm test" },
    ));
    try Runtime(RoutingFakeApp).handleTerminalByteWithLimits(&app, '\t', limits, 100);
    for ("xyz") |byte| {
        try Runtime(RoutingFakeApp).handleTerminalByteWithLimits(
            &app,
            byte,
            limits,
            100,
        );
    }

    try std.testing.expectEqualStrings("xy", app.agent().approval_prompt.decision.selectedDraft());
    try std.testing.expectEqualStrings("abcd", app.input_runtime.edit_state.input.items);
}

test "app_input_runtime approval amendment paste finalization resets state after allocation failure" {
    const alloc = testing_allocator.no_resize;
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    try std.testing.expect(try app.agent().approval_prompt.syncRequest(alloc, .{ .label = "shell.run npm test" }));
    try feedRoutingBytes(&app, "\t");
    try std.testing.expect(app.agent().approval_prompt.isAmending());
    try app.input_runtime.paste.buffer.ensureTotalCapacity(alloc, 1);
    try feedRoutingBytes(&app, "\x1b[200~");

    var failing = std.testing.FailingAllocator.init(alloc, .{ .fail_index = 0 });
    app.alloc = failing.allocator();
    try std.testing.expectError(
        error.OutOfMemory,
        feedRoutingBytes(&app, "x\x1b[201~"),
    );

    try std.testing.expectEqual(paste_framing.Owner.none, app.input_runtime.paste.owner);
    try std.testing.expectEqual(@as(usize, 0), app.input_runtime.paste.buffer.items.len);
    try std.testing.expect(app.agent().approval_prompt.isActive());
    try std.testing.expect(app.agent().approval_prompt.isAmending());
}

test "app_input_runtime paste start drops pending gesture arms before capture" {
    const alloc = std.testing.allocator;
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();

    try feedRoutingBytes(&app, "\x03");
    try std.testing.expect(app.input_runtime.gestures.ctrlCExitArmed());
    armEscapeClearForTest(&app.input_runtime, 777);
    app.shell.render_requests.clearReason(.footer);

    try feedRoutingBytes(&app, "\x1b[200~");

    try std.testing.expectEqual(paste_framing.Owner.composer, app.input_runtime.paste.owner);
    try std.testing.expect(!app.input_runtime.gestures.ctrlCExitArmed());
    try std.testing.expect(!app.input_runtime.gestures.escapeClearArmed());
    try std.testing.expectEqual(@as(u8, 0), app.terminal_input_runtime.terminal_action_decoder.stage);
    try std.testing.expectEqual(@as(u16, 0), app.terminal_input_runtime.terminal_action_decoder.param);
    try std.testing.expectEqual(@as(u16, 0), app.terminal_input_runtime.terminal_action_decoder.param2);
    try std.testing.expectEqual(@as(i64, 0), app.terminal_input_runtime.terminal_action_decoder.started_ms);
    try std.testing.expect(!app.terminal_input_runtime.terminal_action_decoder.cancel_pending);
    try std.testing.expect(app.shell.render_requests.hasReason(.footer));

    try feedRoutingBytes(&app, "\x1b[201~");
}

test "app_input_runtime paste start without pending gestures skips footer redraw" {
    const alloc = std.testing.allocator;
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();

    app.shell.render_requests.clearReason(.footer);
    try feedRoutingBytes(&app, "\x1b[200~");

    try std.testing.expectEqual(paste_framing.Owner.composer, app.input_runtime.paste.owner);
    try std.testing.expect(!app.shell.render_requests.hasReason(.footer));

    try feedRoutingBytes(&app, "\x1b[201~");
}

test "app_input_runtime zero-content decision paste logs once" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const trace_path = try std.Io.Dir.path.join(alloc, &.{ root, "zero-decision-paste.log" });
    defer alloc.free(trace_path);

    debug_trace.resetForTest();
    defer debug_trace.resetForTest();
    try debug_trace.configureForTestWithScopes(alloc, trace_path, "input");

    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    try std.testing.expect(try app.agent().approval_prompt.syncRequest(alloc, .{ .label = "shell.run npm test" }));

    try feedRoutingBytes(&app, "\x1b[200~\x1b[201~");
    try std.testing.expectEqual(paste_framing.Owner.none, app.input_runtime.paste.owner);
    try std.testing.expect(app.agent().approval_prompt.isActive());
    debug_trace.shutdown();

    const trace = try readTraceFileForTest(alloc, trace_path);
    defer alloc.free(trace);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, trace, "decision prompt paste dropped bytes=0 reason=decision_prompt_active"));
}

test "app_input_runtime empty composer paste checks the clipboard for an image" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const trace_path = try std.Io.Dir.path.join(alloc, &.{ root, "empty-composer-paste.log" });
    defer alloc.free(trace_path);

    debug_trace.resetForTest();
    defer debug_trace.resetForTest();
    try debug_trace.configureForTestWithScopes(alloc, trace_path, "input");

    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();

    countClipboardReads(&app);
    const notices_before = app.notice_write_count;
    // xterm.js terminals (VS Code, VSCodium, Cursor) send this for Cmd+V
    // when the clipboard holds only an image.
    try feedRoutingBytes(&app, "\x1b[200~\x1b[201~");
    try std.testing.expectEqual(paste_framing.Owner.none, app.input_runtime.paste.owner);
    try std.testing.expectEqualStrings("", app.input_runtime.edit_state.input.items);
    try std.testing.expectEqualStrings("reading clipboard", app.notice_body.items);
    try std.testing.expectEqual(notices_before + 1, app.notice_write_count);
    try waitClipboardReadDone(&app.clipboard_read);
    try Runtime(RoutingFakeApp).collectClipboardImageFacts(&app);
    try std.testing.expectEqual(@as(usize, 1), app.clipboard_image_reads);
    try std.testing.expectEqual(notices_before + 2, app.notice_write_count);
    try std.testing.expectEqualStrings("no image found on clipboard", app.notice_body.items);
    debug_trace.shutdown();

    const trace = try readTraceFileForTest(alloc, trace_path);
    defer alloc.free(trace);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, trace, "composer paste empty action=clipboard_image"));
}

test "app_input_runtime control-only composer paste drops its bytes without a clipboard check" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const trace_path = try std.Io.Dir.path.join(alloc, &.{ root, "control-only-composer-paste.log" });
    defer alloc.free(trace_path);

    debug_trace.resetForTest();
    defer debug_trace.resetForTest();
    try debug_trace.configureForTestWithScopes(alloc, trace_path, "input");

    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();

    const notices_before = app.notice_write_count;
    try feedRoutingBytes(&app, "\x1b[200~\x01\x02\x1b[201~");
    try std.testing.expectEqual(paste_framing.Owner.none, app.input_runtime.paste.owner);
    try std.testing.expectEqualStrings("", app.input_runtime.edit_state.input.items);
    try std.testing.expectEqual(@as(usize, 0), app.clipboard_image_reads);
    try std.testing.expectEqual(notices_before + 1, app.notice_write_count);
    try std.testing.expectEqualStrings(
        "Pasted text contains unsupported bytes and was not added to the draft.",
        app.notice_body.items,
    );
    debug_trace.shutdown();

    const trace = try readTraceFileForTest(alloc, trace_path);
    defer alloc.free(trace);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, trace, "composer paste dropped bytes=2 reason=unsupported_bytes"));
    // One dropped paste writes one drop trace.
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, trace, "paste dropped"));
    try std.testing.expectEqual(@as(usize, 0), std.mem.count(u8, trace, "action=clipboard_image"));
}

test "app_input_runtime empty composer paste skips the clipboard while the model picker borrows the composer" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const trace_path = try std.Io.Dir.path.join(alloc, &.{ root, "empty-paste-model-picker.log" });
    defer alloc.free(trace_path);

    debug_trace.resetForTest();
    defer debug_trace.resetForTest();
    try debug_trace.configureForTestWithScopes(alloc, trace_path, "input");

    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    countClipboardReads(&app);
    try enterRoutingShortcutEffortStage(&app, "draft", "draft".len);

    try feedRoutingBytes(&app, "\x1b[200~\x1b[201~");
    try std.testing.expectEqual(@as(usize, 0), app.clipboard_image_reads);
    debug_trace.shutdown();

    const trace = try readTraceFileForTest(alloc, trace_path);
    defer alloc.free(trace);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, trace, "composer paste empty action=none reason=menu_borrows_composer"));
}

test "app_input_runtime ctrl+v paste of only control bytes traces the dropped bytes" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const trace_path = try std.Io.Dir.path.join(alloc, &.{ root, "ctrl-v-control-only-paste.log" });
    defer alloc.free(trace_path);

    debug_trace.resetForTest();
    defer debug_trace.resetForTest();
    try debug_trace.configureForTestWithScopes(alloc, trace_path, "input");

    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    app.clipboard_text = "\x01\x02";
    const notices_before = app.notice_write_count;

    try Runtime(RoutingFakeApp).handleByte(&app, 22, RoutingFakeApp.input_byte_limit, 100);

    try std.testing.expectEqualStrings("", app.input_runtime.edit_state.input.items);
    try std.testing.expectEqual(notices_before + 1, app.notice_write_count);
    try std.testing.expectEqualStrings(
        "Pasted text contains unsupported bytes and was not added to the draft.",
        app.notice_body.items,
    );
    debug_trace.shutdown();

    const trace = try readTraceFileForTest(alloc, trace_path);
    defer alloc.free(trace);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, trace, "composer paste dropped bytes=2 reason=unsupported_bytes"));
    // One dropped paste writes one drop trace.
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, trace, "paste dropped"));
}

test "app_input_runtime question freeform paste of only dropped bytes shows the unsupported notice" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const trace_path = try std.Io.Dir.path.join(alloc, &.{ root, "question-freeform-dropped-paste.log" });
    defer alloc.free(trace_path);

    debug_trace.resetForTest();
    defer debug_trace.resetForTest();
    try debug_trace.configureForTestWithScopes(alloc, trace_path, "input");

    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    const opts = [_]types.QuestionOption{
        .{ .label = "Alpha", .description = null },
    };
    const entries = [_]types.QuestionBatchEntry{
        .{ .question = "Continue?", .options = &opts },
    };
    try app.agent().question_prompt.syncFrom(alloc, &entries);
    app.agent().question_prompt.moveChoice(-1);
    try std.testing.expect(app.agent().question_prompt.isFreeformSelected());
    const notices_before = app.notice_write_count;

    try feedRoutingBytes(&app, "\x1b[200~\x01\x02\x1b[201~");

    try std.testing.expectEqual(paste_framing.Owner.none, app.input_runtime.paste.owner);
    try std.testing.expectEqualStrings("", app.agent().question_prompt.entries.items[0].freeform_buffer.items);
    try std.testing.expectEqual(notices_before + 1, app.notice_write_count);
    try std.testing.expectEqualStrings(
        "Pasted text contains unsupported bytes and was not added to the draft.",
        app.notice_body.items,
    );
    debug_trace.shutdown();

    const trace = try readTraceFileForTest(alloc, trace_path);
    defer alloc.free(trace);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, trace, "question freeform paste dropped bytes=2 reason=unsupported_bytes"));
    // One dropped paste writes one drop trace.
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, trace, "paste dropped"));
}

test "app_input_runtime question freeform empty paste adds nothing and shows no notice" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const trace_path = try std.Io.Dir.path.join(alloc, &.{ root, "question-freeform-empty-paste.log" });
    defer alloc.free(trace_path);

    debug_trace.resetForTest();
    defer debug_trace.resetForTest();
    try debug_trace.configureForTestWithScopes(alloc, trace_path, "input");

    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    const opts = [_]types.QuestionOption{
        .{ .label = "Alpha", .description = null },
    };
    const entries = [_]types.QuestionBatchEntry{
        .{ .question = "Continue?", .options = &opts },
    };
    try app.agent().question_prompt.syncFrom(alloc, &entries);
    app.agent().question_prompt.moveChoice(-1);
    const notices_before = app.notice_write_count;

    try feedRoutingBytes(&app, "\x1b[200~\x1b[201~");

    try std.testing.expect(app.agent().question_prompt.isFreeformSelected());
    try std.testing.expectEqualStrings("", app.agent().question_prompt.entries.items[0].freeform_buffer.items);
    try std.testing.expectEqual(notices_before, app.notice_write_count);
    debug_trace.shutdown();

    const trace = try readTraceFileForTest(alloc, trace_path);
    defer alloc.free(trace);
    try std.testing.expectEqual(@as(usize, 0), std.mem.count(u8, trace, "unsupported_bytes"));
}

test "app_input_runtime approval amendment paste of only dropped bytes shows the unsupported notice" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const trace_path = try std.Io.Dir.path.join(alloc, &.{ root, "approval-amendment-dropped-paste.log" });
    defer alloc.free(trace_path);

    debug_trace.resetForTest();
    defer debug_trace.resetForTest();
    try debug_trace.configureForTestWithScopes(alloc, trace_path, "input");

    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    try std.testing.expect(try app.agent().approval_prompt.syncRequest(alloc, .{ .label = "shell.run npm test" }));
    try feedRoutingBytes(&app, "\t");
    try std.testing.expect(app.agent().approval_prompt.isAmending());
    const notices_before = app.notice_write_count;

    try feedRoutingBytes(&app, "\x1b[200~\x01\x02\x1b[201~");

    try std.testing.expectEqual(paste_framing.Owner.none, app.input_runtime.paste.owner);
    try std.testing.expect(app.agent().approval_prompt.isAmending());
    try std.testing.expectEqualStrings("", app.agent().approval_prompt.decision.selectedDraft());
    try std.testing.expectEqual(notices_before + 1, app.notice_write_count);
    try std.testing.expectEqualStrings(
        "Pasted text contains unsupported bytes and was not added to the draft.",
        app.notice_body.items,
    );
    debug_trace.shutdown();

    const trace = try readTraceFileForTest(alloc, trace_path);
    defer alloc.free(trace);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, trace, "approval amendment paste dropped bytes=2 reason=unsupported_bytes"));
    // One dropped paste writes one drop trace.
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, trace, "paste dropped"));
}

test "app_input_runtime approval amendment empty paste adds nothing and shows no notice" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const trace_path = try std.Io.Dir.path.join(alloc, &.{ root, "approval-amendment-empty-paste.log" });
    defer alloc.free(trace_path);

    debug_trace.resetForTest();
    defer debug_trace.resetForTest();
    try debug_trace.configureForTestWithScopes(alloc, trace_path, "input");

    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    try std.testing.expect(try app.agent().approval_prompt.syncRequest(alloc, .{ .label = "shell.run npm test" }));
    try feedRoutingBytes(&app, "\t");
    const notices_before = app.notice_write_count;

    try feedRoutingBytes(&app, "\x1b[200~\x1b[201~");

    try std.testing.expect(app.agent().approval_prompt.isAmending());
    try std.testing.expectEqual(notices_before, app.notice_write_count);
    debug_trace.shutdown();

    const trace = try readTraceFileForTest(alloc, trace_path);
    defer alloc.free(trace);
    try std.testing.expectEqual(@as(usize, 0), std.mem.count(u8, trace, "unsupported_bytes"));
}

test "app_input_runtime control-only paste under the model picker traces its dropped bytes" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const trace_path = try std.Io.Dir.path.join(alloc, &.{ root, "model-picker-dropped-paste.log" });
    defer alloc.free(trace_path);

    debug_trace.resetForTest();
    defer debug_trace.resetForTest();
    try debug_trace.configureForTestWithScopes(alloc, trace_path, "input");

    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    try enterRoutingShortcutEffortStage(&app, "draft", "draft".len);
    const notices_before = app.notice_write_count;

    try feedRoutingBytes(&app, "\x1b[200~\x01\x02\x1b[201~");

    try std.testing.expect(input_paste_runtime.PasteEditRuntime(RoutingFakeApp).composerBorrowedAsQuery(&app));
    try std.testing.expectEqual(@as(usize, 0), app.clipboard_image_reads);
    try std.testing.expectEqual(notices_before + 1, app.notice_write_count);
    try std.testing.expectEqualStrings(
        "Pasted text contains unsupported bytes and was not added to the draft.",
        app.notice_body.items,
    );
    debug_trace.shutdown();

    const trace = try readTraceFileForTest(alloc, trace_path);
    defer alloc.free(trace);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, trace, "composer paste dropped bytes=2 reason=unsupported_bytes"));
    // One dropped paste writes one drop trace.
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, trace, "paste dropped"));
    try std.testing.expectEqual(@as(usize, 0), std.mem.count(u8, trace, "action=clipboard_image"));
}

test "app_input_runtime lone escape paste traces its one dropped byte" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const trace_path = try std.Io.Dir.path.join(alloc, &.{ root, "lone-escape-paste.log" });
    defer alloc.free(trace_path);

    debug_trace.resetForTest();
    defer debug_trace.resetForTest();
    try debug_trace.configureForTestWithScopes(alloc, trace_path, "input");

    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();

    try feedRoutingBytes(&app, "\x1b[200~\x1b\x1b[201~");

    try std.testing.expectEqualStrings("", app.input_runtime.edit_state.input.items);
    try std.testing.expectEqual(@as(usize, 0), app.clipboard_image_reads);
    try std.testing.expectEqualStrings(
        "Pasted text contains unsupported bytes and was not added to the draft.",
        app.notice_body.items,
    );
    debug_trace.shutdown();

    const trace = try readTraceFileForTest(alloc, trace_path);
    defer alloc.free(trace);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, trace, "composer paste dropped bytes=1 reason=unsupported_bytes"));
    // One dropped paste writes one drop trace.
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, trace, "paste dropped"));
}

test "app_input_runtime text composer paste does not read the clipboard" {
    const alloc = std.testing.allocator;
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();

    countClipboardReads(&app);
    try feedRoutingBytes(&app, "\x1b[200~hello\x1b[201~");
    try std.testing.expectEqualStrings("hello", app.input_runtime.edit_state.input.items);
    try std.testing.expectEqual(@as(usize, 0), app.clipboard_image_reads);
}

test "app_input_runtime ctrl+v reads the clipboard through the app's reader" {
    const alloc = std.testing.allocator;
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();

    countClipboardReads(&app);
    try Runtime(RoutingFakeApp).handleByte(&app, 22, RoutingFakeApp.input_byte_limit, 100);
    try waitClipboardReadDone(&app.clipboard_read);
    try std.testing.expectEqual(@as(usize, 1), app.clipboard_image_reads);
}

test "app_input_runtime ctrl+v pastes clipboard text when the clipboard has no image" {
    const alloc = std.testing.allocator;
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    countClipboardReads(&app);
    app.clipboard_text = "hello";
    const notices_before = app.notice_write_count;

    try Runtime(RoutingFakeApp).handleByte(&app, 22, RoutingFakeApp.input_byte_limit, 100);
    // The image read runs off the loop and starts silently: no text yet, no
    // "reading clipboard" line, and no "no image" notice ever.
    try std.testing.expect(clipboardReadStarted(&app.clipboard_read));
    try std.testing.expectEqual(notices_before, app.notice_write_count);
    try std.testing.expectEqualStrings("", app.input_runtime.edit_state.input.items);
    try std.testing.expectEqual(@as(usize, 0), app.clipboard_text_reads);

    try waitClipboardReadDone(&app.clipboard_read);
    try Runtime(RoutingFakeApp).collectClipboardImageFacts(&app);

    try std.testing.expectEqualStrings("hello", app.input_runtime.edit_state.input.items);
    try std.testing.expectEqual(@as(usize, 1), app.clipboard_image_reads);
    try std.testing.expectEqual(@as(usize, 1), app.clipboard_text_reads);
    try std.testing.expectEqual(notices_before, app.notice_write_count);
    try std.testing.expect(app.clipboard_read.phase == .idle);
}

test "app_input_runtime ctrl+v pastes clipboard text at once where clipboard images are unsupported" {
    const alloc = std.testing.allocator;
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    app.clipboard_text = "hello";
    const notices_before = app.notice_write_count;

    try Runtime(RoutingFakeApp).handleByte(&app, 22, RoutingFakeApp.input_byte_limit, 100);

    try std.testing.expectEqualStrings("hello", app.input_runtime.edit_state.input.items);
    try std.testing.expectEqual(@as(usize, 1), app.clipboard_text_reads);
    try std.testing.expectEqual(notices_before, app.notice_write_count);
    try std.testing.expect(app.clipboard_read.phase == .idle);
}

test "app_input_runtime ctrl+v pastes long clipboard text as a pasted block" {
    const alloc = std.testing.allocator;
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    const long_text = try alloc.alloc(u8, paste_blocks.large_paste_char_threshold + 1);
    defer alloc.free(long_text);
    for (long_text, 0..) |*byte, index| byte.* = if (index % 100 == 99) '\n' else 'x';
    app.clipboard_text = long_text;

    try Runtime(RoutingFakeApp).handleByte(&app, 22, RoutingFakeApp.input_byte_limit, 100);

    const blocks = app.input_runtime.entities.pasted_blocks.items;
    try std.testing.expectEqual(@as(usize, 1), blocks.len);
    try std.testing.expectEqualStrings(long_text, blocks[0].text);
    const input = app.input_runtime.edit_state.input.items;
    try std.testing.expect(std.mem.find(u8, input, "[Pasted text #") != null);
    try std.testing.expect(input.len < long_text.len);
}

test "app_input_runtime ctrl+v with an empty clipboard shows one notice" {
    const alloc = std.testing.allocator;
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    const notices_before = app.notice_write_count;

    try Runtime(RoutingFakeApp).handleByte(&app, 22, RoutingFakeApp.input_byte_limit, 100);

    try std.testing.expectEqualStrings("", app.input_runtime.edit_state.input.items);
    try std.testing.expectEqual(@as(usize, 1), app.clipboard_text_reads);
    try std.testing.expectEqual(notices_before + 1, app.notice_write_count);
}

test "app_input_runtime ctrl+v filters control bytes like a bracketed paste" {
    const alloc = std.testing.allocator;
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    app.clipboard_text = "a\x1b[31mb";
    const notices_before = app.notice_write_count;

    try Runtime(RoutingFakeApp).handleByte(&app, 22, RoutingFakeApp.input_byte_limit, 100);

    try std.testing.expectEqualStrings("a[31mb", app.input_runtime.edit_state.input.items);
    try std.testing.expectEqual(notices_before, app.notice_write_count);
}

test "app_input_runtime ctrl+v rejects clipboard text with invalid utf-8" {
    const alloc = std.testing.allocator;
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    app.clipboard_text = "a\xffb";
    const notices_before = app.notice_write_count;

    try Runtime(RoutingFakeApp).handleByte(&app, 22, RoutingFakeApp.input_byte_limit, 100);

    try std.testing.expectEqualStrings("", app.input_runtime.edit_state.input.items);
    try std.testing.expectEqual(notices_before + 1, app.notice_write_count);
    try std.testing.expectEqualStrings(
        "Pasted text contains unsupported bytes and was not added to the draft.",
        app.notice_body.items,
    );
}

test "app_input_runtime ctrl+v keeps the clipboard untouched while the model picker borrows the composer" {
    const alloc = std.testing.allocator;
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    countClipboardReads(&app);
    app.clipboard_text = "clip";
    try enterRoutingShortcutEffortStage(&app, "draft", "draft".len);

    try Runtime(RoutingFakeApp).handleByte(&app, 22, RoutingFakeApp.input_byte_limit, 100);

    try std.testing.expectEqual(@as(usize, 0), app.clipboard_image_reads);
    try std.testing.expectEqual(@as(usize, 0), app.clipboard_text_reads);
    try std.testing.expect(app.clipboard_read.phase == .idle);
}

test "app_input_runtime ctrl+v reports a failed clipboard read, not an empty clipboard" {
    const alloc = std.testing.allocator;
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    const cases = [_]struct { err: anyerror, body: []const u8 }{
        .{ .err = error.ReadTimedOut, .body = "couldn't read the clipboard: it took too long" },
        .{ .err = error.ReadTooLarge, .body = "clipboard text is larger than fx can paste" },
        .{ .err = error.ReadFailed, .body = "couldn't read the clipboard text" },
    };
    for (cases) |case| {
        app.clipboard_text_error = case.err;
        const notices_before = app.notice_write_count;

        try Runtime(RoutingFakeApp).handleByte(&app, 22, RoutingFakeApp.input_byte_limit, 100);

        try std.testing.expectEqualStrings("", app.input_runtime.edit_state.input.items);
        try std.testing.expectEqual(notices_before + 1, app.notice_write_count);
        try std.testing.expectEqualStrings(case.body, app.notice_body.items);
    }
}

test "app_input_runtime clipboard text traces an allocation failure while copying" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const trace_path = try std.Io.Dir.path.join(alloc, &.{ root, "clipboard-alloc-failed.log" });
    defer alloc.free(trace_path);

    debug_trace.resetForTest();
    defer debug_trace.resetForTest();
    try debug_trace.configureForTestWithScopes(alloc, trace_path, "input");

    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    var failing = std.testing.FailingAllocator.init(alloc, .{ .fail_index = 0 });
    app.alloc = failing.allocator();

    const paste = input_paste_runtime.PasteEditRuntime(RoutingFakeApp);
    try std.testing.expectError(error.OutOfMemory, paste.insertClipboardText(&app, (&app).agent(), "hello", RoutingFakeApp.input_byte_limit));
    debug_trace.shutdown();

    const trace = try readTraceFileForTest(alloc, trace_path);
    defer alloc.free(trace);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, trace, "composer paste dropped bytes=5 reason=finalize_failed error=OutOfMemory"));
    // One dropped paste writes one drop trace.
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, trace, "paste dropped"));
}

test "app_input_runtime a sign-in code paste whose copy fails traces once with every byte and holds no code bytes" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const trace_path = try std.Io.Dir.path.join(alloc, &.{ root, "code-alloc-failed.log" });
    defer alloc.free(trace_path);

    debug_trace.resetForTest();
    defer debug_trace.resetForTest();
    try debug_trace.configureForTestWithScopes(alloc, trace_path, "input");

    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    try enterPendingDecodedTestSignIn(&app, alloc);
    try std.testing.expect(app.auth.toggleSignInCodeEntry());
    var failing = std.testing.FailingAllocator.init(alloc, .{ .fail_index = 0 });
    app.alloc = failing.allocator();

    // A terminal paste event's text, as `terminal_clipboard_runtime` hands it
    // over. The two control bytes are dropped, so the copy fails at the
    // third byte.
    const paste = input_paste_runtime.PasteEditRuntime(RoutingFakeApp);
    const target = paste.pasteCaptureTarget(&app, (&app).agent(), RoutingFakeApp.input_byte_limit);
    try std.testing.expectEqual(paste_framing.Owner.auth_code, target.owner);
    try std.testing.expectError(error.OutOfMemory, paste.pasteDecodedText(&app, (&app).agent(), target, "\x01\x02abc123", RoutingFakeApp.input_byte_limit));
    app.alloc = alloc;
    debug_trace.shutdown();

    try std.testing.expectEqual(paste_framing.Owner.none, app.input_runtime.paste.owner);
    // The code buffer takes its whole limit in its first allocation, which is
    // the one that failed, so no code byte ever reached memory.
    try std.testing.expectEqual(@as(usize, 0), app.input_runtime.paste.buffer.capacity);
    try std.testing.expectEqual(@as(usize, 0), app.auth.sign_in_code_input.items.len);
    const trace = try readTraceFileForTest(alloc, trace_path);
    defer alloc.free(trace);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, trace, "authorization code paste dropped bytes=8 reason=finalize_failed error=OutOfMemory"));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, trace, "paste dropped"));
    try std.testing.expectEqual(@as(usize, 0), std.mem.count(u8, trace, "abc123"));
}

test "app_input_runtime decision paste start clears pending ctrl-c and esc gestures" {
    const alloc = std.testing.allocator;
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    try std.testing.expect(try app.agent().approval_prompt.syncRequest(alloc, .{ .label = "shell.run npm test" }));
    armCtrlCExitForTest(&app.input_runtime, io_mod.milliTimestamp());
    armEscapeClearForTest(&app.input_runtime, io_mod.milliTimestamp());
    app.shell.render_requests.clearReason(.footer);

    try feedRoutingBytes(&app, "\x1b[200~");

    try std.testing.expectEqual(paste_framing.Owner.decision_prompt, app.input_runtime.paste.owner);
    try std.testing.expect(!app.input_runtime.gestures.ctrlCExitArmed());
    try std.testing.expect(!app.input_runtime.gestures.escapeClearArmed());
    try std.testing.expect(app.shell.render_requests.hasReason(.footer));
}

test "app_input_runtime question prompt owns and discards bracketed paste" {
    const alloc = std.testing.allocator;
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();

    const opts = [_]types.QuestionOption{
        .{ .label = "Alpha", .description = null },
        .{ .label = "Beta", .description = null },
    };
    const entries = [_]types.QuestionBatchEntry{
        .{ .question = "Continue?", .options = &opts },
    };
    try app.agent().question_prompt.syncFrom(alloc, &entries);

    const payload = "typing\t\r\n" ++ "\x03" ++ "\x1b[99;5u" ++ "\x1b[A" ++ "\x1b[200~";
    try feedRoutingBytes(&app, "\x1b[200~");
    try std.testing.expectEqual(paste_framing.Owner.decision_prompt, app.input_runtime.paste.owner);
    try feedRoutingBytes(&app, payload);
    try std.testing.expect(app.agent().question_prompt.isActive());
    try std.testing.expectEqual(@as(u8, 0), currentQuestionChoiceForRoutingTest(&app.agent().question_prompt));
    try std.testing.expectEqual(@as(usize, 0), app.input_runtime.edit_state.input.items.len);
    try std.testing.expectEqual(@as(usize, 0), app.input_runtime.paste.buffer.items.len);
    try std.testing.expectEqual(@as(usize, 0), app.agent().question_prompt.entries.items[0].freeform_buffer.items.len);

    try feedRoutingBytes(&app, "\x1b[201~");
    try std.testing.expectEqual(paste_framing.Owner.none, app.input_runtime.paste.owner);
    try std.testing.expect(app.agent().question_prompt.isActive());
}

test "app_input_runtime question freeform accepts bracketed paste atomically" {
    const alloc = std.testing.allocator;
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();

    const opts = [_]types.QuestionOption{
        .{ .label = "Alpha", .description = null },
        .{ .label = "Beta", .description = null },
    };
    const entries = [_]types.QuestionBatchEntry{
        .{ .question = "Continue?", .options = &opts },
    };
    try app.agent().question_prompt.syncFrom(alloc, &entries);
    app.agent().question_prompt.moveChoice(-1);

    try feedRoutingBytes(&app, "\x1b[200~");
    try std.testing.expectEqual(paste_framing.Owner.question_freeform, app.input_runtime.paste.owner);
    try feedRoutingBytes(&app, "first\rsecond\tvalue\x03");
    try std.testing.expectEqual(@as(usize, 0), app.agent().question_prompt.entries.items[0].freeform_buffer.items.len);
    try std.testing.expectEqualStrings("first\rsecond value", app.input_runtime.paste.buffer.items);

    try feedRoutingBytes(&app, "\x1b[201~");
    try std.testing.expectEqual(paste_framing.Owner.none, app.input_runtime.paste.owner);
    try std.testing.expectEqualStrings("first\nsecond value", app.agent().question_prompt.entries.items[0].freeform_buffer.items);
    try std.testing.expectEqual(@as(usize, 0), app.input_runtime.edit_state.input.items.len);
    try std.testing.expect(app.shell.render_requests.hasReason(.modal));
}

test "app_input_runtime keeps a modal paste but never runs its same-epoch suffix" {
    const alloc = std.testing.allocator;

    {
        var app = try RoutingFakeApp.init(alloc);
        defer app.deinit();
        try std.testing.expect(try app.agent().approval_prompt.syncRequest(alloc, .{
            .label = "shell.run npm test",
        }));

        try feedRoutingBytes(&app, "\x1b[200~\x1b[201~1\r");

        try std.testing.expect(app.agent().approval_prompt.isActive());
        try std.testing.expect(app.agent().worker.submitted_permission == null);
        try std.testing.expectEqual(@as(usize, 1), app.notice_write_count);
    }

    {
        var app = try RoutingFakeApp.init(alloc);
        defer app.deinit();
        try std.testing.expect(try app.agent().approval_prompt.syncRequest(alloc, .{
            .label = "shell.run npm test",
        }));
        try feedRoutingBytes(&app, "\tkeep");

        try feedRoutingBytes(&app, "\x1b[200~new\x1b[201~\r");

        try std.testing.expectEqualStrings("keepnew", app.agent().approval_prompt.decision.selectedDraft());
        try std.testing.expect(app.agent().worker.submitted_permission == null);
        try std.testing.expectEqual(@as(usize, 1), app.notice_write_count);
    }

    {
        var app = try RoutingFakeApp.init(alloc);
        defer app.deinit();
        const opts = [_]types.QuestionOption{
            .{ .label = "Alpha", .description = null },
            .{ .label = "Other", .description = null },
        };
        const entries = [_]types.QuestionBatchEntry{
            .{ .question = "Continue?", .options = &opts },
        };
        try app.agent().question_prompt.syncFrom(alloc, &entries);
        app.agent().question_prompt.moveChoice(-1);
        try feedRoutingBytes(&app, "keep");

        try feedRoutingBytes(&app, "\x1b[200~new\x1b[201~\r");

        try std.testing.expectEqualStrings(
            "keepnew",
            app.agent().question_prompt.entries.items[0].freeform_buffer.items,
        );
        try std.testing.expect(app.agent().question_prompt.isActive());
        try std.testing.expectEqual(@as(usize, 1), app.notice_write_count);
    }
}

test "app_input_runtime question freeform rejects paste beyond input limit" {
    const alloc = std.testing.allocator;
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();

    const opts = [_]types.QuestionOption{
        .{ .label = "Alpha", .description = null },
    };
    const entries = [_]types.QuestionBatchEntry{
        .{ .question = "Continue?", .options = &opts },
    };
    try app.agent().question_prompt.syncFrom(alloc, &entries);
    app.agent().question_prompt.moveChoice(-1);

    try feedRoutingBytes(&app, "\x1b[200~");
    try feedRoutingBytes(&app, text_utils.repeat("x", 4097));
    try feedRoutingBytes(&app, "\x1b[201~");

    try std.testing.expectEqual(paste_framing.Owner.none, app.input_runtime.paste.owner);
    try std.testing.expectEqual(@as(usize, 0), app.agent().question_prompt.entries.items[0].freeform_buffer.items.len);
    try std.testing.expectEqual(@as(usize, 1), app.notice_write_count);
    try std.testing.expectEqualStrings("input", app.notice_topic.items);
    try std.testing.expect(app.shell.render_requests.hasReason(.modal));
}

test "app_input_runtime rejects invalid utf8 paste without changing the draft" {
    const alloc = std.testing.allocator;
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    try app.input_runtime.textReplacementState().replace(alloc, "safe draft");

    try feedRoutingBytes(&app, "\x1b[200~");
    try Runtime(RoutingFakeApp).handleByte(&app, 0xC3, RoutingFakeApp.input_byte_limit, 100);
    try Runtime(RoutingFakeApp).handleByte(&app, '(', RoutingFakeApp.input_byte_limit, 100);
    try feedRoutingBytes(&app, "\x1b[201~");

    try std.testing.expectEqualStrings("safe draft", app.input_runtime.edit_state.input.items);
    try std.testing.expectEqual(paste_framing.Owner.none, app.input_runtime.paste.owner);
    try std.testing.expectEqual(@as(usize, 0), app.input_runtime.paste.buffer.items.len);
    try std.testing.expectEqualStrings("input", app.notice_topic.items);
    try std.testing.expectEqual(types.NoticeTone.@"error", app.notice_tone);
}

test "app_input_runtime admits a typed utf8 scalar only when the whole scalar fits" {
    const alloc = std.testing.allocator;

    for ([_]struct {
        limit: usize,
        expected: []const u8,
    }{
        .{ .limit = 2, .expected = "x" },
        .{ .limit = 3, .expected = "xé" },
    }) |case| {
        var app = try RoutingFakeApp.init(alloc);
        defer app.deinit();
        try app.input_runtime.textReplacementState().replace(alloc, "x");

        try Runtime(RoutingFakeApp).handleByte(&app, 0xC3, case.limit, 100);
        try std.testing.expectEqualStrings("x", app.input_runtime.edit_state.input.items);
        try Runtime(RoutingFakeApp).handleByte(&app, 0xA9, case.limit, 100);

        try std.testing.expectEqualStrings(case.expected, app.input_runtime.edit_state.input.items);
        try std.testing.expect(std.unicode.utf8ValidateSlice(app.input_runtime.edit_state.input.items));
    }
}

test "app_input_runtime reports one notice for a continuous composer limit rejection" {
    const alloc = std.testing.allocator;
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    try app.input_runtime.textReplacementState().replace(alloc, "abcd");

    try Runtime(RoutingFakeApp).handleByte(&app, 'x', 4, 100);
    try Runtime(RoutingFakeApp).handleByte(&app, 'y', 4, 100);

    try std.testing.expectEqualStrings("abcd", app.input_runtime.edit_state.input.items);
    try std.testing.expectEqual(@as(usize, 1), app.notice_write_count);
    try std.testing.expectEqualStrings("input", app.notice_topic.items);
    try std.testing.expectEqual(types.NoticeTone.@"error", app.notice_tone);

    try Runtime(RoutingFakeApp).handleByte(&app, 0x7F, 4, 100);
    try Runtime(RoutingFakeApp).handleByte(&app, 'z', 4, 100);
    try Runtime(RoutingFakeApp).handleByte(&app, 'q', 4, 100);

    try std.testing.expectEqualStrings("abcz", app.input_runtime.edit_state.input.items);
    try std.testing.expectEqual(@as(usize, 2), app.notice_write_count);
}

test "app_input_runtime bounds typed question and approval drafts with visible feedback" {
    const alloc = std.testing.allocator;

    {
        var app = try RoutingFakeApp.init(alloc);
        defer app.deinit();
        const opts = [_]types.QuestionOption{
            .{ .label = "Alpha", .description = null },
        };
        const entries = [_]types.QuestionBatchEntry{
            .{ .question = "Continue?", .options = &opts },
        };
        try app.agent().question_prompt.syncFrom(alloc, &entries);
        app.agent().question_prompt.moveChoice(-1);

        try feedRoutingBytesWithLimit(&app, "abcc", 2);

        try std.testing.expectEqualStrings("ab", app.agent().question_prompt.entries.items[0].freeform_buffer.items);
        try std.testing.expectEqual(@as(usize, 1), app.notice_write_count);
        try std.testing.expect(app.shell.render_requests.hasReason(.modal));
    }

    {
        var app = try RoutingFakeApp.init(alloc);
        defer app.deinit();
        try std.testing.expect(try app.agent().approval_prompt.syncRequest(alloc, .{
            .label = "shell.run npm test",
        }));
        try Runtime(RoutingFakeApp).handleByte(&app, '\t', 2, 100);

        try feedRoutingBytesWithLimit(&app, "abcc", 2);

        try std.testing.expectEqualStrings("ab", app.agent().approval_prompt.decision.selectedDraft());
        try std.testing.expectEqual(@as(usize, 1), app.notice_write_count);
        try std.testing.expect(app.shell.render_requests.hasReason(.modal));
    }
}

test "app_input_runtime rejects yank and file completion before owner mutation" {
    const alloc = std.testing.allocator;

    {
        var app = try RoutingFakeApp.init(alloc);
        defer app.deinit();
        try app.input_runtime.textReplacementState().replace(alloc, "abc");
        try app.input_runtime.kill_ring.text.appendSlice(alloc, "XY");

        try Runtime(RoutingFakeApp).routeComposerShortcutAction(&app, (&app).agent(), .yank, 4);

        try std.testing.expectEqualStrings("abc", app.input_runtime.edit_state.input.items);
        try std.testing.expectEqualStrings("XY", app.input_runtime.kill_ring.text.items);
        try std.testing.expectEqual(@as(usize, 1), app.notice_write_count);
    }

    {
        var app = try RoutingFakeApp.init(alloc);
        defer app.deinit();
        const completions = [_]file_index.Candidate{.{ .path = "long/path.zig", .kind = .file }};
        app.file_completion_values = &completions;
        try app.input_runtime.textReplacementState().replace(alloc, "@l");
        presentRoutingFilePicker(&app);

        try Runtime(RoutingFakeApp).handleByte(&app, '\t', 2, 100);

        try std.testing.expectEqualStrings("@l", app.input_runtime.edit_state.input.items);
        try std.testing.expectEqual(@as(usize, 2), app.input_runtime.edit_state.cursor);
        try std.testing.expect(app.input_runtime.picker.activeFilePickerQuery(&app.input_runtime.edit_state) != null);
        try std.testing.expectEqual(@as(usize, 1), app.notice_write_count);
    }
}

test "app_input_runtime routes typed utf8 scalars to modal editors" {
    const alloc = std.testing.allocator;

    {
        var app = try RoutingFakeApp.init(alloc);
        defer app.deinit();
        const opts = [_]types.QuestionOption{
            .{ .label = "Alpha", .description = null },
            .{ .label = "Other", .description = null },
        };
        const entries = [_]types.QuestionBatchEntry{
            .{ .question = "Continue?", .options = &opts },
        };
        try app.agent().question_prompt.syncFrom(alloc, &entries);
        app.agent().question_prompt.entries.items[0].choice_index =
            @intCast(app.agent().question_prompt.entries.items[0].options.items.len - 1);

        try feedRoutingBytes(&app, "🙂");

        try std.testing.expectEqualStrings("🙂", app.agent().question_prompt.entries.items[0].freeform_buffer.items);
        try std.testing.expectEqualStrings("", app.input_runtime.edit_state.input.items);
    }

    {
        var app = try RoutingFakeApp.init(alloc);
        defer app.deinit();
        try std.testing.expect(try app.agent().approval_prompt.syncRequest(alloc, .{ .label = "shell.run npm test" }));
        try Runtime(RoutingFakeApp).handleByte(&app, '\t', RoutingFakeApp.input_byte_limit, 100);

        try feedRoutingBytes(&app, "🙂");

        try std.testing.expectEqualStrings("🙂", app.agent().approval_prompt.decision.selectedDraft());
        try std.testing.expectEqualStrings("", app.input_runtime.edit_state.input.items);
    }
}

test "app_input_runtime question prompt owns paste over an approval amendment" {
    const alloc = std.testing.allocator;
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    try std.testing.expect(try app.agent().approval_prompt.syncRequest(alloc, .{ .label = "shell.run npm test" }));
    try feedRoutingBytes(&app, "\tkeep");
    try std.testing.expect(app.agent().approval_prompt.isAmending());
    try std.testing.expectEqualStrings("keep", app.agent().approval_prompt.decision.selectedDraft());

    const opts = [_]types.QuestionOption{
        .{ .label = "Alpha", .description = null },
        .{ .label = "Beta", .description = null },
    };
    const entries = [_]types.QuestionBatchEntry{
        .{ .question = "Continue?", .options = &opts },
    };
    try app.agent().question_prompt.syncFrom(alloc, &entries);

    try feedRoutingBytes(&app, "\x1b[200~");
    try std.testing.expectEqual(paste_framing.Owner.decision_prompt, app.input_runtime.paste.owner);
    try feedRoutingBytes(&app, "question paste\x1b[201~");

    try std.testing.expectEqual(paste_framing.Owner.none, app.input_runtime.paste.owner);
    try std.testing.expect(app.agent().question_prompt.isActive());
    try std.testing.expectEqual(@as(u8, 0), currentQuestionChoiceForRoutingTest(&app.agent().question_prompt));
    try std.testing.expectEqualStrings("keep", app.agent().approval_prompt.decision.selectedDraft());
    try std.testing.expect(app.agent().worker.submitted_permission == null);
    try std.testing.expectEqual(@as(usize, 0), app.input_runtime.edit_state.input.items.len);
}

test "app_input_runtime routes input to the innermost active modal" {
    const alloc = std.testing.allocator;
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    try std.testing.expect(try app.agent().approval_prompt.syncRequest(alloc, .{ .label = "shell.run npm test" }));

    const opts = [_]types.QuestionOption{
        .{ .label = "Alpha", .description = null },
        .{ .label = "Beta", .description = null },
    };
    const entries = [_]types.QuestionBatchEntry{
        .{ .question = "Continue?", .options = &opts },
    };
    try app.agent().question_prompt.syncFrom(alloc, &entries);
    try Runtime(RoutingFakeApp).handleByte(&app, '\t', RoutingFakeApp.input_byte_limit, 100);
    try std.testing.expect(app.agent().question_prompt.isActive());
    try std.testing.expect(!app.agent().approval_prompt.isAmending());
    try std.testing.expectEqual(@as(usize, 0), app.subagents.handled_keys);
    try std.testing.expectEqual(@as(usize, 0), app.input_runtime.edit_state.input.items.len);

    app.agent().question_prompt.discard(alloc, "test_cleanup");
    try Runtime(RoutingFakeApp).handleByte(&app, '\t', RoutingFakeApp.input_byte_limit, 100);
    try std.testing.expect(app.agent().approval_prompt.isAmending());
    try std.testing.expectEqual(@as(usize, 0), app.subagents.handled_keys);

    app.agent().approval_prompt.clear(alloc);
    try Runtime(RoutingFakeApp).handleByte(&app, 'x', RoutingFakeApp.input_byte_limit, 100);
    try std.testing.expectEqualStrings("x", app.input_runtime.edit_state.input.items);
}

test "app_input_runtime active paste shields prompts from escape timeout cancellation" {
    const alloc = std.testing.allocator;
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    try std.testing.expect(try app.agent().approval_prompt.syncRequest(alloc, .{ .label = "shell.run npm test" }));

    try feedRoutingBytes(&app, "\x1b[200~");
    try std.testing.expectEqual(paste_framing.Owner.decision_prompt, app.input_runtime.paste.owner);
    try Runtime(RoutingFakeApp).handleByte(&app, 0x1b, RoutingFakeApp.input_byte_limit, 100);
    try std.testing.expectEqual(@as(usize, 1), app.input_runtime.paste.end_match_len);

    app.terminal_input_runtime.terminal_action_decoder.stage = 1;
    app.terminal_input_runtime.terminal_action_decoder.started_ms = 0;
    app.terminal_input_runtime.terminal_action_decoder.cancel_pending = true;
    try Runtime(RoutingFakeApp).flushPendingEscape(&app, (&app).agent(), 0);

    try std.testing.expectEqual(paste_framing.Owner.decision_prompt, app.input_runtime.paste.owner);
    try std.testing.expectEqual(@as(usize, 1), app.input_runtime.paste.end_match_len);
    try std.testing.expect(app.agent().approval_prompt.isActive());
    try std.testing.expect(app.agent().worker.submitted_permission == null);
    try std.testing.expectEqual(@as(u8, 0), app.terminal_input_runtime.terminal_action_decoder.stage);
    try std.testing.expect(!app.terminal_input_runtime.terminal_action_decoder.cancel_pending);
}

test "app_input_runtime terminal paste pauses and resumes the resize cursor probe only at exact boundaries" {
    const alloc = std.testing.allocator;
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    try app.terminal_input_runtime.terminal_cursor_probe.begin(.ansi_tagged, 0);

    for ("\x1b[200~") |byte| {
        try Runtime(RoutingFakeApp).handleTerminalByte(&app, byte, RoutingFakeApp.input_byte_limit, 100);
    }
    try std.testing.expectEqual(paste_framing.Owner.composer, app.input_runtime.paste.owner);
    switch (app.terminal_input_runtime.terminal_cursor_probe.poll(std.math.maxInt(i64))) {
        .none => {},
        else => return error.TestExpectedEqual,
    }

    for ("\x1b[201;1~") |byte| {
        try Runtime(RoutingFakeApp).handleTerminalByte(&app, byte, RoutingFakeApp.input_byte_limit, 100);
    }
    try std.testing.expectEqual(paste_framing.Owner.composer, app.input_runtime.paste.owner);
    switch (app.terminal_input_runtime.terminal_cursor_probe.poll(std.math.maxInt(i64))) {
        .none => {},
        else => return error.TestExpectedEqual,
    }

    for ("\x1b[201~") |byte| {
        try Runtime(RoutingFakeApp).handleTerminalByte(&app, byte, RoutingFakeApp.input_byte_limit, 100);
    }
    try Runtime(RoutingFakeApp).settleTerminalPasteDeliveryEpochWithLimits(
        &app,
        (&app).agent(),
        paste_framing.InputLimits.single(4096),
    );
    try std.testing.expectEqual(paste_framing.Owner.none, app.input_runtime.paste.owner);
    switch (app.terminal_input_runtime.terminal_cursor_probe.poll(std.math.maxInt(i64))) {
        .probe_timed_out => {},
        else => return error.TestExpectedEqual,
    }
}

test "app_input_runtime false paste starts leave decision prompt controls usable" {
    const alloc = std.testing.allocator;
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    try std.testing.expect(try app.agent().approval_prompt.syncRequest(alloc, .{ .label = "shell.run npm test" }));

    try feedRoutingBytes(&app, "\x1b[0200~");
    try std.testing.expectEqual(paste_framing.Owner.none, app.input_runtime.paste.owner);
    try std.testing.expect(app.agent().approval_prompt.isActive());
    try std.testing.expect(app.agent().worker.submitted_permission == null);

    try feedRoutingBytes(&app, "\x1b[200;1~");
    try std.testing.expectEqual(paste_framing.Owner.none, app.input_runtime.paste.owner);
    try std.testing.expect(app.agent().approval_prompt.isActive());
    try std.testing.expect(app.agent().worker.submitted_permission == null);

    try Runtime(RoutingFakeApp).handleByte(&app, 0x1b, RoutingFakeApp.input_byte_limit, 100);
    try Runtime(RoutingFakeApp).handleByte(&app, '[', RoutingFakeApp.input_byte_limit, 100);
    try Runtime(RoutingFakeApp).handleByte(&app, 'C', RoutingFakeApp.input_byte_limit, 100);
    try std.testing.expectEqual(@as(u8, 1), app.agent().approval_prompt.decision.choice_index);

    try Runtime(RoutingFakeApp).handleByte(&app, '\r', RoutingFakeApp.input_byte_limit, 100);
    try std.testing.expectEqual(ToolPermissionDecision.always, app.agent().worker.submitted_permission.?);
}

test "app_input_runtime false paste starts preserve stale paste and gestures" {
    const alloc = std.testing.allocator;
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    try std.testing.expect(try app.agent().approval_prompt.syncRequest(alloc, .{ .label = "shell.run npm test" }));
    app.input_runtime.paste.decision_bytes = 7;
    try app.input_runtime.paste.buffer.appendSlice(alloc, "old");
    armCtrlCExitForTest(&app.input_runtime, 123);
    armEscapeClearForTest(&app.input_runtime, 456);
    app.shell.render_requests.clearReason(.footer);

    try feedRoutingBytes(&app, "\x1b[0200~");
    try feedRoutingBytes(&app, "\x1b[200;1~");

    try std.testing.expectEqual(paste_framing.Owner.none, app.input_runtime.paste.owner);
    try std.testing.expectEqual(@as(usize, 7), app.input_runtime.paste.decision_bytes);
    try std.testing.expectEqualStrings("old", app.input_runtime.paste.buffer.items);
    try std.testing.expect(app.input_runtime.gestures.ctrlCExitArmed());
    try std.testing.expectEqual(
        @as(?i64, 123),
        app.input_runtime.gestures.ctrlCExitArmedAt(),
    );
    try std.testing.expectEqual(
        @as(?i64, 456),
        app.input_runtime.gestures.escapeClearArmedAt(),
    );
    try std.testing.expect(!app.shell.render_requests.hasReason(.footer));
}

test "app_input_runtime inline scroll actions do not open the transcript viewer" {
    const alloc = std.testing.allocator;
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    app.agent().stream.active = true;

    const cases = [_][]const u8{
        "\x1b[<64;1;1M",
        "\x1b[<65;1;1M",
        "\x1b[5~",
        "\x1b[6~",
    };
    for (cases) |bytes| {
        try feedRoutingBytes(&app, bytes);
        try std.testing.expect(!app.terminal.fullTranscriptScreenActive());
        try std.testing.expectEqual(
            transcript_presentation.Depth.inline_mode,
            app.shell.transcriptPresentationDepth(),
        );
        try std.testing.expect(app.agent().stream.active);
        try std.testing.expect(!app.agent().worker.cancel_requested);
    }
}

test "app_input_runtime ctrl-o toggles full transcript while arrows preserve detail" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const out_path = "ctrl-o-routing-harness.out";
    var sink = try tmp.dir.createFile(std.testing.io, out_path, .{ .read = true });
    var sink_open = true;
    defer if (sink_open) sink.close(io_mod.getIo());

    {
        var app = try RoutingFakeApp.init(alloc);
        defer app.deinit();
        app.shell.stdout_file = sink;

        app.shell.render_requests.clearReason(.modal);
        try Runtime(RoutingFakeApp).handleByte(&app, 15, RoutingFakeApp.input_byte_limit, 100);
        try std.testing.expect(app.terminal.fullTranscriptScreenActive());
        try std.testing.expect(!app.terminal.alternate_mouse_tracking_active);
        try std.testing.expect(app.shell.fullTranscriptActive());
        try std.testing.expect(app.shell.full_transcript.follow_tail);
        try std.testing.expect(app.shell.render_requests.hasReason(.modal));
        try std.testing.expectEqual(
            transcript_presentation.Depth.full,
            app.shell.transcriptPresentationDepth(),
        );

        try feedRoutingBytes(&app, "\x1b[C");
        try std.testing.expect(app.terminal.fullTranscriptScreenActive());
        try std.testing.expectEqual(
            transcript_presentation.Depth.full,
            app.shell.transcriptPresentationDepth(),
        );

        try feedRoutingBytes(&app, "\x1b[D");
        try std.testing.expectEqual(
            transcript_presentation.Depth.full,
            app.shell.transcriptPresentationDepth(),
        );

        try Runtime(RoutingFakeApp).handleByte(&app, 15, RoutingFakeApp.input_byte_limit, 100);
        try std.testing.expect(!app.terminal.fullTranscriptScreenActive());
        try std.testing.expect(!app.terminal.alternate_mouse_tracking_active);
        try std.testing.expect(!app.shell.fullTranscriptActive());

        try feedRoutingBytes(&app, "\x1b[111;5u");
        try std.testing.expect(app.terminal.fullTranscriptScreenActive());
        try std.testing.expect(!app.terminal.alternate_mouse_tracking_active);
        try std.testing.expect(app.shell.fullTranscriptActive());

        app.shell.render_requests.clearReason(.footer);
        try Runtime(RoutingFakeApp).handleByte(&app, 'a', RoutingFakeApp.input_byte_limit, 100);
        try Runtime(RoutingFakeApp).handleByte(&app, 'b', RoutingFakeApp.input_byte_limit, 100);
        try feedRoutingBytes(&app, "\x1b[D");
        try std.testing.expectEqualStrings("ab", app.input_runtime.edit_state.input.items);
        try std.testing.expectEqual(@as(usize, 2), app.input_runtime.edit_state.cursor);
        try std.testing.expectEqual(
            transcript_presentation.Depth.full,
            app.shell.transcriptPresentationDepth(),
        );
        try feedRoutingBytes(&app, "\x1b[C");
        try std.testing.expectEqual(@as(usize, 2), app.input_runtime.edit_state.cursor);
        try std.testing.expectEqual(
            transcript_presentation.Depth.full,
            app.shell.transcriptPresentationDepth(),
        );
        try std.testing.expect(app.terminal.fullTranscriptScreenActive());

        try Runtime(RoutingFakeApp).handleByte(&app, 24, RoutingFakeApp.input_byte_limit, 100);
        try feedRoutingBytes(&app, "\x1b[120;5u");
        try std.testing.expectEqualStrings("ab", app.input_runtime.edit_state.input.items);
        try std.testing.expectEqual(@as(usize, 2), app.input_runtime.edit_state.cursor);
        try std.testing.expectEqual(@as(usize, 0), app.subagents.toggle_view_calls);
        try std.testing.expect(app.terminal.fullTranscriptScreenActive());

        app.shell.render_requests.clearReason(.modal);
        app.shell.full_transcript.scroll_rows = 1;
        app.shell.full_transcript.follow_tail = true;
        try feedRoutingBytes(&app, "\x1b[5~");
        try std.testing.expectEqual(@as(u32, 0), app.shell.full_transcript.scroll_rows);
        try std.testing.expect(!app.shell.full_transcript.follow_tail);
        try std.testing.expect(app.shell.render_requests.hasReason(.modal));

        app.shell.full_transcript.scroll_rows = std.math.maxInt(u32) - 1;
        try feedRoutingBytes(&app, "\x1b[6~");
        try std.testing.expectEqual(std.math.maxInt(u32), app.shell.full_transcript.scroll_rows);
        try feedRoutingBytes(&app, "\x1b[<64;1;1M");
        try std.testing.expectEqual(std.math.maxInt(u32) - 3, app.shell.full_transcript.scroll_rows);
        try feedRoutingBytes(&app, "\x1b[<65;1;1M");
        try std.testing.expectEqual(std.math.maxInt(u32), app.shell.full_transcript.scroll_rows);
        try std.testing.expectEqualStrings("ab", app.input_runtime.edit_state.input.items);

        try feedRoutingBytes(&app, "\x1b[99;5u");
        try std.testing.expect(!app.terminal.fullTranscriptScreenActive());
        try std.testing.expect(!app.terminal.alternate_mouse_tracking_active);
        try std.testing.expect(!app.shell.fullTranscriptActive());
        try std.testing.expectEqualStrings("ab", app.input_runtime.edit_state.input.items);
        try std.testing.expectEqual(@as(usize, 2), app.input_runtime.edit_state.cursor);
        try std.testing.expect(!app.input_runtime.gestures.ctrlCExitArmed());
        try std.testing.expectEqual(@as(usize, 0), app.subagents.toggle_view_calls);
    }

    {
        var approval_app = try RoutingFakeApp.init(alloc);
        defer approval_app.deinit();
        approval_app.shell.stdout_file = sink;
        try std.testing.expect(try approval_app.agent().approval_prompt.syncRequest(alloc, .{ .label = "shell.run npm test" }));

        try Runtime(RoutingFakeApp).handleByte(&approval_app, 15, RoutingFakeApp.input_byte_limit, 100);
        try std.testing.expect(!approval_app.terminal.fullTranscriptScreenActive());
        try std.testing.expect(!approval_app.shell.fullTranscriptActive());

        activateFullTranscriptForRoutingTest(&approval_app);
        approval_app.shell.full_transcript.scroll_rows = 10;
        try feedRoutingBytes(&approval_app, "\x1b[5~");
        try feedRoutingBytes(&approval_app, "\x1b[<64;1;1M");
        try std.testing.expectEqual(@as(u32, 10), approval_app.shell.full_transcript.scroll_rows);
        try std.testing.expect(approval_app.terminal.fullTranscriptScreenActive());
    }

    sink.close(io_mod.getIo());
    sink_open = false;

    var read_file = try tmp.dir.openFile(io_mod.getIo(), out_path, .{});
    defer read_file.close(io_mod.getIo());
    const bytes = try io_mod.readFileToEnd(alloc, &read_file, 1024);
    defer alloc.free(bytes);
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, bytes, "\x1b[?1049h"));
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, bytes, "\x1b[?1049l"));
    try std.testing.expectEqual(@as(usize, 0), std.mem.count(u8, bytes, "\x1b[?1000h"));
    try std.testing.expectEqual(@as(usize, 0), std.mem.count(u8, bytes, "\x1b[?1006h"));
    try std.testing.expectEqual(@as(usize, 0), std.mem.count(u8, bytes, "\x1b[?1000l"));
    try std.testing.expectEqual(@as(usize, 0), std.mem.count(u8, bytes, "\x1b[?1006l"));
}

test "app_input_runtime skills catalog owns ctrl-o without opening another screen" {
    const alloc = std.testing.allocator;
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    app.skills.openMenu();
    app.terminal.alternate_screen_owner = .catalog_menu;

    try Runtime(RoutingFakeApp).handleByte(&app, 15, RoutingFakeApp.input_byte_limit, 100);

    try std.testing.expect(app.skills.menu.active);
    try std.testing.expect(app.terminal.catalogMenuScreenActive());
    try std.testing.expect(!app.terminal.fullTranscriptScreenActive());
    try std.testing.expect(!app.shell.fullTranscriptActive());
}

test "app_input_runtime skills catalog ignores ctrl-x" {
    const alloc = std.testing.allocator;
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    app.skills.openMenu();

    try Runtime(RoutingFakeApp).handleByte(&app, 24, RoutingFakeApp.input_byte_limit, 100);

    try std.testing.expect(app.skills.menu.active);
    try std.testing.expect(!app.subagents.isViewActive());
    try std.testing.expectEqual(@as(usize, 0), app.subagents.toggle_view_calls);
}

test "app_input_runtime skills catalog owns the all-sessions shortcut" {
    const alloc = std.testing.allocator;
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    app.skills.openMenu();

    try feedRoutingBytes(&app, "\x1b[114;9u");

    try std.testing.expect(app.skills.menu.active);
    try std.testing.expect(!app.agent().session_persistence.session_picker.active);
    try std.testing.expectEqual(@as(usize, 0), app.notice_body.items.len);
}

test "app_input_runtime full transcript retains ownership while ctrl-x is inert" {
    const alloc = std.testing.allocator;
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    activateFullTranscriptForRoutingTest(&app);

    app.shell.render_requests.clearReason(.footer);
    try Runtime(RoutingFakeApp).handleByte(&app, 'a', RoutingFakeApp.input_byte_limit, 100);
    try std.testing.expectEqualStrings("a", app.input_runtime.edit_state.input.items);
    try std.testing.expect(app.shell.render_requests.hasReason(.footer));
    try std.testing.expect(app.terminal.fullTranscriptScreenActive());

    try Runtime(RoutingFakeApp).handleByte(&app, 'b', RoutingFakeApp.input_byte_limit, 100);
    try feedRoutingBytes(&app, "\x1b[D");
    try std.testing.expectEqualStrings("ab", app.input_runtime.edit_state.input.items);
    try std.testing.expectEqual(@as(usize, 2), app.input_runtime.edit_state.cursor);
    try std.testing.expectEqual(
        transcript_presentation.Depth.full,
        app.shell.transcriptPresentationDepth(),
    );

    try Runtime(RoutingFakeApp).handleByte(&app, 24, RoutingFakeApp.input_byte_limit, 100);
    try feedRoutingBytes(&app, "\x1b[120;5u");
    try std.testing.expectEqualStrings("ab", app.input_runtime.edit_state.input.items);
    try std.testing.expectEqual(@as(usize, 2), app.input_runtime.edit_state.cursor);
    try std.testing.expectEqual(@as(usize, 0), app.subagents.toggle_view_calls);
    try std.testing.expect(!app.subagents.isViewActive());
    try std.testing.expect(app.terminal.fullTranscriptScreenActive());
}

test "app_input_runtime full transcript page wheel and alternate-scroll keys scroll the projection" {
    const alloc = std.testing.allocator;
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    activateFullTranscriptForRoutingTest(&app);
    app.shell.full_transcript.scroll_rows = 10;
    app.shell.full_transcript.follow_tail = true;

    app.shell.render_requests.clearReason(.modal);
    try feedRoutingBytes(&app, "\x1b[5~");
    try std.testing.expectEqual(@as(u32, 0), app.shell.full_transcript.scroll_rows);
    try std.testing.expect(!app.shell.full_transcript.follow_tail);
    try std.testing.expect(app.shell.render_requests.hasReason(.modal));

    // A page is the screen less Ctrl+O's key row and the blank row over it:
    // 22 of 24 rows.
    try feedRoutingBytes(&app, "\x1b[6~");
    try std.testing.expectEqual(@as(u32, 22), app.shell.full_transcript.scroll_rows);

    try feedRoutingBytes(&app, "\x1b[<64;1;1M");
    try std.testing.expectEqual(@as(u32, 19), app.shell.full_transcript.scroll_rows);
    try feedRoutingBytes(&app, "\x1b[<65;1;1M");
    try std.testing.expectEqual(@as(u32, 22), app.shell.full_transcript.scroll_rows);

    try feedRoutingBytes(&app, "\x1b[A");
    try std.testing.expectEqual(@as(u32, 19), app.shell.full_transcript.scroll_rows);
    try feedRoutingBytes(&app, "\x1b[B");
    try std.testing.expectEqual(@as(u32, 22), app.shell.full_transcript.scroll_rows);

    try std.testing.expect(app.terminal.fullTranscriptScreenActive());
    try std.testing.expectEqual(@as(usize, 0), app.input_runtime.edit_state.input.items.len);
}

test "app_input_runtime ctrl-o opens full detail and closes it from each encoding" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var sink = try tmp.dir.createFile(std.testing.io, "full-transcript-toggle.log", .{ .read = true });
    defer sink.close(io_mod.getIo());

    {
        var app = try RoutingFakeApp.init(alloc);
        defer app.deinit();
        app.shell.stdout_file = sink;

        try feedRoutingBytes(&app, "\x1b[111;5u");

        try std.testing.expect(app.terminal.fullTranscriptScreenActive());
        try std.testing.expect(!app.terminal.alternate_mouse_tracking_active);
        try std.testing.expect(app.shell.fullTranscriptActive());
    }

    {
        var app = try RoutingFakeApp.init(alloc);
        defer app.deinit();
        app.shell.stdout_file = sink;

        try Runtime(RoutingFakeApp).handleByte(&app, 15, RoutingFakeApp.input_byte_limit, 100);
        try feedRoutingBytes(&app, "\x1b[C");
        try std.testing.expectEqual(
            transcript_presentation.Depth.full,
            app.shell.transcriptPresentationDepth(),
        );
        try std.testing.expect(app.terminal.fullTranscriptScreenActive());

        try Runtime(RoutingFakeApp).handleByte(&app, 15, RoutingFakeApp.input_byte_limit, 100);
        try std.testing.expectEqual(
            transcript_presentation.Depth.inline_mode,
            app.shell.transcriptPresentationDepth(),
        );
        try std.testing.expect(!app.terminal.fullTranscriptScreenActive());
    }

    {
        var app = try RoutingFakeApp.init(alloc);
        defer app.deinit();
        activateFullTranscriptForRoutingTest(&app);
        app.shell.stdout_file = sink;
        try feedRoutingBytes(&app, "hi");

        try feedRoutingBytes(&app, "\x1b[C");
        try Runtime(RoutingFakeApp).handleByte(&app, 15, RoutingFakeApp.input_byte_limit, 100);

        try std.testing.expect(!app.terminal.fullTranscriptScreenActive());
        try std.testing.expectEqualStrings("hi", app.input_runtime.edit_state.input.items);
    }

    {
        var app = try RoutingFakeApp.init(alloc);
        defer app.deinit();
        activateFullTranscriptForRoutingTest(&app);
        app.shell.stdout_file = sink;
        try feedRoutingBytes(&app, "hi");

        try feedRoutingBytes(&app, "\x1b[C");
        try feedRoutingBytes(&app, "\x1b[111;5u");

        try std.testing.expect(!app.terminal.fullTranscriptScreenActive());
        try std.testing.expectEqualStrings("hi", app.input_runtime.edit_state.input.items);
    }

    {
        var app = try RoutingFakeApp.init(alloc);
        defer app.deinit();
        activateFullTranscriptForRoutingTest(&app);
        app.shell.stdout_file = sink;
        try feedRoutingBytes(&app, "hi");

        try feedRoutingBytes(&app, "\x1b[C");
        try feedRoutingBytes(&app, "\x1b[27;5;111~");

        try std.testing.expect(!app.terminal.fullTranscriptScreenActive());
        try std.testing.expectEqualStrings("hi", app.input_runtime.edit_state.input.items);
    }

    {
        var app = try RoutingFakeApp.init(alloc);
        defer app.deinit();
        app.shell.stdout_file = sink;
        try feedRoutingBytes(&app, "hi");

        try feedRoutingBytes(&app, "\x1b[27;5;111~");

        try std.testing.expect(app.terminal.fullTranscriptScreenActive());
        try std.testing.expectEqualStrings("hi", app.input_runtime.edit_state.input.items);
    }
}

test "app_input_runtime full transcript ctrl-c closes the screen and preserves the composer" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var sink = try tmp.dir.createFile(std.testing.io, "full-transcript-interrupt.log", .{ .read = true });
    defer sink.close(io_mod.getIo());

    {
        var app = try RoutingFakeApp.init(alloc);
        defer app.deinit();
        activateFullTranscriptForRoutingTest(&app);
        app.shell.stdout_file = sink;
        try feedRoutingBytes(&app, "hi");

        try Runtime(RoutingFakeApp).handleByte(&app, 3, RoutingFakeApp.input_byte_limit, 100);

        try std.testing.expect(!app.terminal.fullTranscriptScreenActive());
        try std.testing.expectEqualStrings("hi", app.input_runtime.edit_state.input.items);
        try std.testing.expect(!app.input_runtime.gestures.ctrlCExitArmed());
        try std.testing.expect(!app.should_exit);
    }

    {
        var app = try RoutingFakeApp.init(alloc);
        defer app.deinit();
        activateFullTranscriptForRoutingTest(&app);
        app.shell.stdout_file = sink;
        try feedRoutingBytes(&app, "hi");

        try feedRoutingBytes(&app, "\x1b[99;5u");

        try std.testing.expect(!app.terminal.fullTranscriptScreenActive());
        try std.testing.expectEqualStrings("hi", app.input_runtime.edit_state.input.items);
        try std.testing.expect(!app.input_runtime.gestures.ctrlCExitArmed());
        try std.testing.expect(!app.should_exit);
    }
}

test "app_input_runtime raw escape closes full transcript without cancelling active work" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var sink = try tmp.dir.createFile(std.testing.io, "full-transcript-escape.log", .{ .read = true });
    defer sink.close(io_mod.getIo());

    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    activateFullTranscriptForRoutingTest(&app);
    app.shell.stdout_file = sink;
    app.agent().stream.active = true;

    try Runtime(RoutingFakeApp).handleByte(&app, 0x1b, RoutingFakeApp.input_byte_limit, 100);
    try Runtime(RoutingFakeApp).flushPendingEscape(&app, (&app).agent(), 0);

    try std.testing.expect(!app.terminal.fullTranscriptScreenActive());
    try std.testing.expect(!app.shell.fullTranscriptActive());
    try std.testing.expect(!app.agent().worker.cancel_requested);
    try std.testing.expect(app.agent().stream.active);
}

test "app_input_runtime approval prompt blocks full transcript key interception" {
    const alloc = std.testing.allocator;
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    activateFullTranscriptForRoutingTest(&app);
    try std.testing.expect(try app.agent().approval_prompt.syncRequest(alloc, .{ .label = "shell.run npm test" }));
    app.shell.full_transcript.scroll_rows = 10;

    try feedRoutingBytes(&app, "\x1b[5~");

    try std.testing.expectEqual(@as(u32, 10), app.shell.full_transcript.scroll_rows);
    try std.testing.expect(app.terminal.fullTranscriptScreenActive());
}

test "app_input_runtime full transcript malformed private CSI does not leak digits into composer" {
    const alloc = std.testing.allocator;
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    activateFullTranscriptForRoutingTest(&app);

    try feedRoutingBytes(&app, "\x1b[?12");
    app.terminal_input_runtime.terminal_action_decoder.started_ms = 0;
    try Runtime(RoutingFakeApp).flushPendingEscape(&app, (&app).agent(), 0);

    const draft = "CTRL_O_MALFORMED_ESCAPE_DRAFT";
    try feedRoutingBytes(&app, draft);
    try Runtime(RoutingFakeApp).handleByte(&app, '\r', RoutingFakeApp.input_byte_limit, 100);

    try std.testing.expectEqual(@as(usize, 1), app.submitted_prompt_count);
    try std.testing.expectEqualStrings(draft, app.submitted_prompt[0..app.submitted_prompt_len]);
}

test "app_input_runtime stray paste end cannot finalize stale composer state" {
    const alloc = std.testing.allocator;
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    try app.input_runtime.paste.buffer.appendSlice(alloc, "stale");

    try feedRoutingBytes(&app, "\x1b[201~");

    try std.testing.expectEqual(paste_framing.Owner.none, app.input_runtime.paste.owner);
    try std.testing.expectEqualStrings("stale", app.input_runtime.paste.buffer.items);
    try std.testing.expectEqual(@as(usize, 0), app.input_runtime.edit_state.input.items.len);
}

test "app_input_runtime false paste ends cannot finalize stale composer state" {
    const alloc = std.testing.allocator;
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    try app.input_runtime.paste.buffer.appendSlice(alloc, "stale");

    try feedRoutingBytes(&app, "\x1b[0201~");
    try feedRoutingBytes(&app, "\x1b[201;1~");

    try std.testing.expectEqual(paste_framing.Owner.none, app.input_runtime.paste.owner);
    try std.testing.expectEqualStrings("stale", app.input_runtime.paste.buffer.items);
    try std.testing.expectEqual(@as(usize, 0), app.input_runtime.edit_state.input.items.len);
}

test "app_input_runtime new paste traces and clears stale inactive state" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const trace_path = try std.Io.Dir.path.join(alloc, &.{ root, "stale-paste.log" });
    defer alloc.free(trace_path);

    debug_trace.resetForTest();
    defer debug_trace.resetForTest();
    try debug_trace.configureForTestWithScopes(alloc, trace_path, "input");

    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    try std.testing.expect(try app.agent().approval_prompt.syncRequest(alloc, .{ .label = "shell.run npm test" }));
    // A composer capture whose owner was cleared, left beside decision bytes.
    app.input_runtime.paste.begin(.composer, std.math.maxInt(usize));
    try app.input_runtime.paste.ingestDecodedSlice(alloc, "old");
    app.input_runtime.paste.owner = .none;
    app.input_runtime.paste.decision_bytes = 7;

    try feedRoutingBytes(&app, "\x1b[200~");

    try std.testing.expectEqual(paste_framing.Owner.decision_prompt, app.input_runtime.paste.owner);
    try std.testing.expectEqual(@as(usize, 0), app.input_runtime.paste.decision_bytes);
    try std.testing.expectEqual(@as(usize, 0), app.input_runtime.paste.buffer.items.len);
    debug_trace.shutdown();

    const trace = try readTraceFileForTest(alloc, trace_path);
    defer alloc.free(trace);
    try std.testing.expect(std.mem.find(u8, trace, "decision prompt paste dropped bytes=7 reason=new_paste_stale_state") != null);
    try std.testing.expect(std.mem.find(u8, trace, "composer paste dropped bytes=3 reason=new_paste_stale_state") != null);
}

test "app_input_runtime composer paste stays composer owned when prompt appears" {
    const alloc = std.testing.allocator;
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();

    try feedRoutingBytes(&app, "\x1b[200~");
    try std.testing.expectEqual(paste_framing.Owner.composer, app.input_runtime.paste.owner);
    try feedRoutingBytes(&app, "hi");
    try std.testing.expect(try app.agent().approval_prompt.syncRequest(alloc, .{ .label = "shell.run npm test" }));
    try feedRoutingBytes(&app, "\x1b[201~");

    try std.testing.expectEqual(paste_framing.Owner.none, app.input_runtime.paste.owner);
    try std.testing.expectEqualStrings("hi", app.input_runtime.edit_state.input.items);
    try std.testing.expect(app.agent().approval_prompt.isActive());
    try std.testing.expect(app.agent().worker.submitted_permission == null);
}

test "app_input_runtime malformed escape bytes stay inert under composer-owned paste" {
    const alloc = std.testing.allocator;
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();

    try feedRoutingBytes(&app, "\x1b[200~");
    try std.testing.expectEqual(paste_framing.Owner.composer, app.input_runtime.paste.owner);
    try feedRoutingBytes(&app, "\x1b[9999999999999999999q\x03\x1b[A");

    try std.testing.expectEqual(paste_framing.Owner.composer, app.input_runtime.paste.owner);
    try std.testing.expectEqual(@as(u8, 0), app.terminal_input_runtime.terminal_action_decoder.stage);
    try std.testing.expect(!app.input_runtime.gestures.ctrlCExitArmed());
    try std.testing.expect(!app.should_exit);

    try feedRoutingBytes(&app, "\x1b[201~");
    try std.testing.expectEqual(paste_framing.Owner.none, app.input_runtime.paste.owner);
    try std.testing.expectEqualStrings("[9999999999999999999q[A", app.input_runtime.edit_state.input.items);
}

test "app_input_runtime modal disappearance keeps decision-owned paste pinned" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const trace_path = try std.Io.Dir.path.join(alloc, &.{ root, "modal-disappear-paste.log" });
    defer alloc.free(trace_path);

    debug_trace.resetForTest();
    defer debug_trace.resetForTest();
    try debug_trace.configureForTestWithScopes(alloc, trace_path, "input");

    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    try std.testing.expect(try app.agent().approval_prompt.syncRequest(alloc, .{ .label = "shell.run npm test" }));

    try feedRoutingBytes(&app, "\x1b[200~");
    app.agent().approval_prompt.clear(app.alloc);
    try feedRoutingBytes(&app, "remaining" ++ "\x1b[200~");
    try std.testing.expectEqual(paste_framing.Owner.decision_prompt, app.input_runtime.paste.owner);
    try std.testing.expectEqual(@as(usize, 0), app.input_runtime.edit_state.input.items.len);

    try feedRoutingBytes(&app, "\x1b[201~");
    try std.testing.expectEqual(paste_framing.Owner.none, app.input_runtime.paste.owner);
    try std.testing.expectEqual(@as(usize, 0), app.input_runtime.edit_state.input.items.len);
    debug_trace.shutdown();

    const trace = try readTraceFileForTest(alloc, trace_path);
    defer alloc.free(trace);
    try std.testing.expect(std.mem.find(u8, trace, "decision prompt paste dropped bytes=15 reason=decision_prompt_active") != null);
}

test "app_input_runtime exact paste start clears pending ctrl-c and esc gestures" {
    const alloc = std.testing.allocator;
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    armCtrlCExitForTest(&app.input_runtime, io_mod.milliTimestamp());
    armEscapeClearForTest(&app.input_runtime, io_mod.milliTimestamp());
    app.shell.render_requests.clearReason(.footer);

    try feedRoutingBytes(&app, "\x1b[200~\x1b[201~");
    try std.testing.expect(!app.input_runtime.gestures.ctrlCExitArmed());
    try std.testing.expect(!app.input_runtime.gestures.escapeClearArmed());
    try std.testing.expect(app.shell.render_requests.hasReason(.footer));

    app.shell.render_requests.clearReason(.footer);
    try Runtime(RoutingFakeApp).handleByte(&app, 3, RoutingFakeApp.input_byte_limit, 100);
    try std.testing.expect(app.input_runtime.gestures.ctrlCExitArmed());
    try std.testing.expect(!app.should_exit);
}

test "app_input_runtime idle Ctrl-C clears composer before second press exits" {
    const alloc = std.testing.allocator;
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    try app.input_runtime.textReplacementState().replace(alloc, "draft");
    app.shell.render_requests.clearReason(.footer);

    try Runtime(RoutingFakeApp).handleByte(&app, 3, RoutingFakeApp.input_byte_limit, 100);
    try std.testing.expect(app.input_runtime.gestures.ctrlCExitArmed());
    try std.testing.expect(!app.should_exit);
    try std.testing.expectEqualStrings("", app.input_runtime.edit_state.input.items);
    try std.testing.expect(app.shell.render_requests.hasReason(.footer));

    try Runtime(RoutingFakeApp).handleByte(&app, 3, RoutingFakeApp.input_byte_limit, 100);
    try std.testing.expect(app.should_exit);
    try std.testing.expectEqual(
        app_session_runtime.ResumeHandoffIntent.requested,
        app.agent().session_persistence.resume_handoff_intent,
    );
}

test "app_input_runtime pending Ctrl-C expires from state and rendering" {
    const alloc = std.testing.allocator;
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();

    try Runtime(RoutingFakeApp).handleByte(&app, 3, RoutingFakeApp.input_byte_limit, 100);
    armCtrlCExitForTest(
        &app.input_runtime,
        io_mod.milliTimestamp() - Runtime(RoutingFakeApp).ctrl_c_exit_window_ms,
    );
    app.shell.render_requests.clearReason(.footer);

    try Runtime(RoutingFakeApp).flushPendingEscape(&app, (&app).agent(), 30);

    try std.testing.expect(!app.input_runtime.gestures.ctrlCExitArmed());
    try std.testing.expect(app.shell.render_requests.hasReason(.footer));

    app.shell.render_requests.clearReason(.footer);
    try Runtime(RoutingFakeApp).flushPendingEscape(&app, (&app).agent(), 30);
    try std.testing.expect(!app.shell.render_requests.hasReason(.footer));

    try Runtime(RoutingFakeApp).handleByte(&app, 3, RoutingFakeApp.input_byte_limit, 100);
    try std.testing.expect(app.input_runtime.gestures.ctrlCExitArmed());
    try std.testing.expect(!app.should_exit);
}

test "app_input_runtime raw and Kitty Ctrl-C preserve double-press exit" {
    const sequences = [_][]const u8{ "\x03", "\x1b[99;5u" };

    for (sequences) |sequence| {
        const alloc = std.testing.allocator;
        var app = try RoutingFakeApp.init(alloc);
        defer app.deinit();

        try feedRoutingBytes(&app, sequence);
        try std.testing.expect(app.input_runtime.gestures.ctrlCExitArmed());
        try std.testing.expect(!app.should_exit);

        try feedRoutingBytes(&app, sequence);
        try std.testing.expect(app.should_exit);
    }
}

test "app_input_runtime active Ctrl-C clears drafts before cancelling work" {
    const sequences = [_][]const u8{ "\x03", "\x1b[99;5u" };
    const drafts = [_]RoutingDraftKind{ .text, .paste, .image };
    for (sequences) |sequence| {
        for (drafts) |draft| {
            for ([_]bool{ false, true }) |tool_active| {
                const alloc = std.testing.allocator;
                var app = try RoutingFakeApp.init(alloc);
                defer app.deinit();
                app.agent().stream.active = true;
                if (tool_active) {
                    _ = try app.shell.applyToolLifecycle(alloc, .{ .authoritative_started = .{
                        .id = .{ .turn_id = 1, .call_id = "command" },
                        .reconciles_provisional_call_id = null,
                        .tool_name = "shell",
                        .activity_kind = .command,
                    } });
                }
                try seedRoutingDraftForGuard(&app, draft);
                app.shell.render_requests.clearReason(.footer);

                try feedRoutingBytes(&app, sequence);

                try std.testing.expect(!Runtime(RoutingFakeApp).draftHasState(&app, (&app).agent()));
                try std.testing.expect(app.agent().stream.active);
                try std.testing.expect(!app.agent().worker.cancel_requested);
                try std.testing.expect(!app.input_runtime.gestures.ctrlCExitArmed());
                try std.testing.expect(!app.should_exit);
                try std.testing.expect(app.shell.render_requests.hasReason(.footer));

                try feedRoutingBytes(&app, sequence);

                try std.testing.expect(app.agent().worker.cancel_requested);
                try std.testing.expect(app.input_runtime.gestures.ctrlCExitArmed());
                try std.testing.expect(!app.should_exit);
            }
        }
    }
}

test "app_input_runtime active Ctrl-C cancels stream and arms exit window" {
    const alloc = std.testing.allocator;
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    app.agent().stream.active = true;
    app.shell.render_requests.clearReason(.footer);

    try Runtime(RoutingFakeApp).handleByte(&app, 3, RoutingFakeApp.input_byte_limit, 100);

    try std.testing.expect(!app.agent().stream.active);
    try std.testing.expect(app.agent().worker.cancel_requested);
    var rendered = try app.shell.prepareTranscriptSource(alloc, null);
    defer rendered.deinit(alloc);
    try std.testing.expect(std.mem.find(u8, rendered.bytes, "Cancelled") != null);
    try std.testing.expect(std.mem.find(u8, rendered.bytes, "What can fx do differently?") != null);
    try std.testing.expect(std.mem.find(u8, rendered.bytes, "System:") == null);
    try std.testing.expect(std.mem.find(u8, rendered.bytes, "Cancelling") == null);
    try std.testing.expectEqual(@as(usize, 0), app.notice_write_count);
    try std.testing.expect(app.input_runtime.gestures.ctrlCExitArmed());
    try std.testing.expect(app.input_runtime.gestures.ctrlCExitArmedAt() != null);
    try std.testing.expect(!app.should_exit);
    try std.testing.expect(app.shell.render_requests.hasReason(.footer));
}

test "automatic compaction cancellation is silent only while compaction is active" {
    const alloc = std.testing.allocator;
    for ([_]bool{ false, true }) |settled| {
        var app = try RoutingFakeApp.init(alloc);
        defer app.deinit();
        app.agent().stream.active = true;
        const id = app.agent().worker.compaction.begin(.automatic, 1, 1);
        app.agent().worker.compaction.running(id, .summary);
        if (settled) app.agent().worker.compaction.settle(id, .{ .outcome = .succeeded }, 2);
        try Runtime(RoutingFakeApp).resolveEscape(&app, (&app).agent(), true, 100);
        try std.testing.expect(!app.agent().worker.cancel_requested);
        try Runtime(RoutingFakeApp).resolveEscape(&app, (&app).agent(), true, 101);
        try std.testing.expect(app.agent().worker.cancel_requested);
        var rendered = try app.shell.prepareTranscriptSource(alloc, null);
        defer rendered.deinit(alloc);
        try std.testing.expectEqual(settled, std.mem.find(u8, rendered.bytes, "What can fx do differently?") != null);
        try std.testing.expectEqualStrings("", app.notice_body.items);
    }
}

test "app_input_runtime active tool Escape presents final cancellation immediately" {
    const alloc = std.testing.allocator;
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    app.agent().stream.active = true;
    _ = try app.shell.applyToolLifecycle(alloc, .{ .authoritative_started = .{
        .id = .{ .turn_id = 1, .call_id = "command" },
        .reconciles_provisional_call_id = null,
        .tool_name = "run_command",
        .activity_kind = .command,
    } });
    try std.testing.expectEqual(@as(usize, 1), app.shell.activeToolActivityCount());
    app.shell.render_requests.clearReason(.footer);

    try Runtime(RoutingFakeApp).resolveEscape(&app, (&app).agent(), true, 100);

    try std.testing.expect(app.agent().stream.active);
    try std.testing.expect(!app.agent().worker.cancel_requested);
    try std.testing.expect(app.input_runtime.gestures.escapeInterruptArmed());

    try Runtime(RoutingFakeApp).resolveEscape(&app, (&app).agent(), true, 101);

    try std.testing.expect(app.agent().stream.active);
    try std.testing.expect(app.agent().worker.cancel_requested);
    var rendered = try app.shell.prepareTranscriptSource(alloc, null);
    defer rendered.deinit(alloc);
    try std.testing.expect(std.mem.find(u8, rendered.bytes, "Cancelled") != null);
    try std.testing.expect(std.mem.find(u8, rendered.bytes, "What can fx do differently?") != null);
    try std.testing.expect(std.mem.find(u8, rendered.bytes, "System:") == null);
    try std.testing.expect(std.mem.find(u8, rendered.bytes, "Cancelling") == null);
    try std.testing.expectEqual(@as(usize, 1), app.shell.activeToolActivityCount());
    try std.testing.expectEqualStrings("", app.notice_topic.items);
    try std.testing.expectEqualStrings("", app.notice_body.items);
    try std.testing.expect(app.shell.render_requests.hasReason(.footer));
}

test "app_input_runtime second Ctrl-C after active cancellation exits without duplicate notice" {
    const alloc = std.testing.allocator;
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    app.agent().stream.active = true;

    try Runtime(RoutingFakeApp).handleByte(&app, 3, RoutingFakeApp.input_byte_limit, 100);
    try Runtime(RoutingFakeApp).handleByte(&app, 3, RoutingFakeApp.input_byte_limit, 100);

    try std.testing.expect(app.should_exit);
    var rendered = try app.shell.prepareTranscriptSource(alloc, null);
    defer rendered.deinit(alloc);
    try std.testing.expectEqual(
        @as(usize, 1),
        std.mem.count(u8, rendered.bytes, "What can fx do differently?"),
    );
    try std.testing.expect(std.mem.find(u8, rendered.bytes, "System:") == null);
}

test "app_input_runtime pending Ctrl-C exits before repeating active cancellation" {
    const alloc = std.testing.allocator;
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    app.agent().stream.active = true;
    app.agent().worker.cancel_requested = true;
    armCtrlCExitForTest(&app.input_runtime, io_mod.milliTimestamp());

    try Runtime(RoutingFakeApp).handleByte(&app, 3, RoutingFakeApp.input_byte_limit, 100);

    try std.testing.expect(app.should_exit);
    try std.testing.expectEqualStrings("", app.transcript.items);
}

test "app_input_runtime expired incomplete control sequence preserves approval" {
    const alloc = std.testing.allocator;
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    try std.testing.expect(try app.agent().approval_prompt.syncRequest(alloc, .{ .label = "shell.run npm test" }));
    app.terminal_input_runtime.terminal_action_decoder.stage = 3;
    app.terminal_input_runtime.terminal_action_decoder.param = 20;
    app.terminal_input_runtime.terminal_action_decoder.param2 = 2;
    app.terminal_input_runtime.terminal_action_decoder.started_ms = 0;
    app.terminal_input_runtime.terminal_action_decoder.cancel_pending = true;

    try Runtime(RoutingFakeApp).flushPendingEscape(&app, (&app).agent(), 0);

    try std.testing.expectEqual(paste_framing.Owner.none, app.input_runtime.paste.owner);
    try std.testing.expect(app.agent().approval_prompt.isActive());
    try std.testing.expect(!app.agent().worker.cancel_requested);
    try std.testing.expect(app.agent().worker.submitted_permission == null);
}

test "app_input_runtime complete unknown control sequence preserves active operation" {
    const alloc = std.testing.allocator;
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    app.agent().stream.active = true;

    try feedRoutingBytes(&app, "\x1b[>0q");

    try std.testing.expect(app.agent().stream.active);
    try std.testing.expect(!app.agent().worker.cancel_requested);
    try std.testing.expectEqual(@as(u8, 0), app.terminal_input_runtime.terminal_action_decoder.stage);
    try std.testing.expectEqualStrings("", app.input_runtime.edit_state.input.items);
}

test "app_input_runtime refreshes the pending escape deadline on decoder progress" {
    const alloc = std.testing.allocator;
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    const old_started_ms = io_mod.milliTimestamp() - 1;
    app.terminal_input_runtime.terminal_action_decoder.stage = 1;
    app.terminal_input_runtime.terminal_action_decoder.started_ms = old_started_ms;
    app.terminal_input_runtime.terminal_action_decoder.cancel_pending = true;

    try Runtime(RoutingFakeApp).handleByte(&app, '[', RoutingFakeApp.input_byte_limit, 100);

    try std.testing.expectEqual(@as(u8, 2), app.terminal_input_runtime.terminal_action_decoder.stage);
    try std.testing.expect(app.terminal_input_runtime.terminal_action_decoder.started_ms > old_started_ms);
    try std.testing.expect(app.terminal_input_runtime.terminal_action_decoder.cancel_pending);
}

test "app_input_runtime expired mouse prefixes discard their tails without cancelling approval" {
    const Case = struct {
        prefix: []const u8,
        tail: []const u8,
    };
    const cases = [_]Case{
        .{ .prefix = "\x1b[<64;79", .tail = ";12M" },
        .{ .prefix = "\x1b[M", .tail = "\x60\x2a\x25" },
    };

    for (cases) |case| {
        const alloc = std.testing.allocator;
        var app = try RoutingFakeApp.init(alloc);
        defer app.deinit();
        app.agent().stream.active = true;
        try std.testing.expect(try app.agent().approval_prompt.syncRequest(alloc, .{ .label = "shell.run npm test" }));

        try feedRoutingBytes(&app, case.prefix);
        app.terminal_input_runtime.terminal_action_decoder.started_ms = 0;
        try Runtime(RoutingFakeApp).flushPendingEscape(&app, (&app).agent(), 0);

        try std.testing.expect(app.agent().approval_prompt.isActive());
        try std.testing.expect(!app.agent().worker.cancel_requested);
        try feedRoutingBytes(&app, case.tail);
        try std.testing.expectEqualStrings("", app.input_runtime.edit_state.input.items);
        try std.testing.expect(app.agent().approval_prompt.isActive());
        try std.testing.expect(!app.agent().worker.cancel_requested);
        try std.testing.expectEqual(@as(u8, 0), app.terminal_input_runtime.terminal_action_decoder.stage);
    }
}

test "app_input_runtime tail-less expired mouse recovery releases quietly" {
    const prefixes = [_][]const u8{ "\x1b[<64", "\x1b[M" };

    for (prefixes) |prefix| {
        const alloc = std.testing.allocator;
        var app = try RoutingFakeApp.init(alloc);
        defer app.deinit();
        app.agent().stream.active = true;
        try std.testing.expect(try app.agent().approval_prompt.syncRequest(alloc, .{ .label = "shell.run npm test" }));

        try feedRoutingBytes(&app, prefix);
        app.terminal_input_runtime.terminal_action_decoder.started_ms = 0;
        try Runtime(RoutingFakeApp).flushPendingEscape(&app, (&app).agent(), 0);
        try std.testing.expect(app.agent().approval_prompt.isActive());
        try std.testing.expect(!app.agent().worker.cancel_requested);

        try Runtime(RoutingFakeApp).flushPendingEscape(&app, (&app).agent(), 0);
        try std.testing.expectEqual(@as(u8, 0), app.terminal_input_runtime.terminal_action_decoder.stage);
        try std.testing.expect(app.agent().approval_prompt.isActive());
        try std.testing.expect(!app.agent().worker.cancel_requested);
    }
}

test "app_input_runtime fresh Escape restarts expired mouse recovery before cancelling" {
    const prefixes = [_][]const u8{ "\x1b[<64", "\x1b[M" };

    for (prefixes) |prefix| {
        const alloc = std.testing.allocator;
        var app = try RoutingFakeApp.init(alloc);
        defer app.deinit();
        app.agent().stream.active = true;
        try std.testing.expect(try app.agent().approval_prompt.syncRequest(alloc, .{ .label = "shell.run npm test" }));

        try feedRoutingBytes(&app, prefix);
        app.terminal_input_runtime.terminal_action_decoder.started_ms = 0;
        try Runtime(RoutingFakeApp).flushPendingEscape(&app, (&app).agent(), 0);
        try std.testing.expect(app.agent().approval_prompt.isActive());
        try std.testing.expect(!app.agent().worker.cancel_requested);

        try Runtime(RoutingFakeApp).handleByte(&app, 0x1b, RoutingFakeApp.input_byte_limit, 100);
        try std.testing.expectEqual(@as(u8, 1), app.terminal_input_runtime.terminal_action_decoder.stage);
        try std.testing.expect(app.terminal_input_runtime.terminal_action_decoder.cancel_pending);
        app.terminal_input_runtime.terminal_action_decoder.started_ms = 0;
        try Runtime(RoutingFakeApp).flushPendingEscape(&app, (&app).agent(), 0);
        try std.testing.expect(!app.agent().approval_prompt.isActive());
        try std.testing.expect(app.agent().worker.cancel_requested);
    }
}

test "app_input_runtime fresh escape rearms generic decoder before paste start" {
    const alloc = std.testing.allocator;
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    try std.testing.expect(try app.agent().approval_prompt.syncRequest(alloc, .{ .label = "shell.run npm test" }));
    app.terminal_input_runtime.terminal_action_decoder.stage = 3;
    app.terminal_input_runtime.terminal_action_decoder.param = 20;
    app.terminal_input_runtime.terminal_action_decoder.param2 = 2;
    const old_started_ms = io_mod.milliTimestamp() - 1;
    app.terminal_input_runtime.terminal_action_decoder.started_ms = old_started_ms;
    app.terminal_input_runtime.terminal_action_decoder.cancel_pending = false;
    app.agent().stream.active = true;

    try Runtime(RoutingFakeApp).handleByte(&app, 0x1b, RoutingFakeApp.input_byte_limit, 100);
    try std.testing.expectEqual(@as(u8, 1), app.terminal_input_runtime.terminal_action_decoder.stage);
    try std.testing.expect(app.terminal_input_runtime.terminal_action_decoder.started_ms > old_started_ms);
    try std.testing.expectEqual(app.agent().stream.active, app.terminal_input_runtime.terminal_action_decoder.cancel_pending);

    try feedRoutingBytes(&app, "[200~");
    try std.testing.expectEqual(paste_framing.Owner.decision_prompt, app.input_runtime.paste.owner);
}

test "app_input_runtime plain vertical routes visible slash picker while stream is active" {
    const alloc = std.testing.allocator;
    var app = FakeApprovalCancelApp{ .alloc = alloc };
    defer app.deinit();

    try app.input_runtime.edit_state.input.appendSlice(alloc, "/");
    app.input_runtime.edit_state.cursor = app.input_runtime.edit_state.input.items.len;
    app.input_runtime.vertical_navigation.preferred_column = 9;
    try Runtime(FakeApprovalCancelApp).routeComposerVertical(&app, (&app).agent(), .down, 1, false, false);

    try std.testing.expectEqual(@as(usize, 1), app.input_runtime.picker.slash_completion_index);
    try std.testing.expectEqual(app.input_runtime.edit_state.input.items.len, app.input_runtime.edit_state.cursor);
    try std.testing.expect(app.input_runtime.vertical_navigation.preferredColumn() == null);
}

test "app_input_runtime plain vertical keeps composer precedence over wrapped slash picker" {
    const alloc = std.testing.allocator;
    var app = FakeApprovalCancelApp{ .alloc = alloc };
    defer app.deinit();
    app.agent().stream.active = false;
    app.shell.layout.cols = 8;
    app.shell.layout.content_bottom = 10;
    try app.input_runtime.edit_state.input.appendSlice(alloc, "       /mo");
    app.input_runtime.edit_state.cursor = app.input_runtime.edit_state.input.items.len;

    try Runtime(FakeApprovalCancelApp).routeComposerVertical(&app, (&app).agent(), .up, -1, false, false);
    try std.testing.expectEqual(@as(usize, 0), app.input_runtime.picker.slash_completion_index);
    try std.testing.expect(app.input_runtime.edit_state.cursor < app.input_runtime.edit_state.input.items.len);

    const cursor_after_plain = app.input_runtime.edit_state.cursor;
    app.input_runtime.picker.slash_completion_index = 7;
    try std.testing.expect(Runtime(FakeApprovalCancelApp).routeSlashCompletionMove(&app, (&app).agent(), 1));
    try std.testing.expectEqual(cursor_after_plain, app.input_runtime.edit_state.cursor);
    try std.testing.expectEqual(@as(usize, 0), app.input_runtime.picker.slash_completion_index);
}

test "app_input_runtime tiny footer keeps wrapped slash picker visible" {
    const alloc = std.testing.allocator;
    var app = FakeApprovalCancelApp{ .alloc = alloc };
    defer app.deinit();
    app.agent().stream.active = false;
    app.shell.layout.cols = 8;
    app.shell.layout.content_bottom = 4;
    try app.input_runtime.edit_state.input.appendSlice(alloc, "       /mo");
    app.input_runtime.edit_state.cursor = app.input_runtime.edit_state.input.items.len;
    app.input_runtime.picker.slash_completion_index = 7;

    try Runtime(FakeApprovalCancelApp).routeComposerVertical(&app, (&app).agent(), .down, 1, false, false);
    try std.testing.expectEqual(app.input_runtime.edit_state.input.items.len, app.input_runtime.edit_state.cursor);
    try std.testing.expectEqual(@as(usize, 0), app.input_runtime.picker.slash_completion_index);
}

test "app_input_runtime plain vertical moves to the draft edge keep the preferred column" {
    const alloc = std.testing.allocator;
    var top = FakeApprovalCancelApp{ .alloc = alloc };
    defer top.deinit();
    top.agent().stream.active = false;
    try top.input_runtime.edit_state.input.appendSlice(alloc, "\nabcdef");
    top.input_runtime.edit_state.cursor = top.input_runtime.edit_state.input.items.len;
    try Runtime(FakeApprovalCancelApp).routeComposerVertical(&top, (&top).agent(), .up, -1, false, false);
    try std.testing.expectEqual(@as(usize, 0), top.input_runtime.edit_state.cursor);
    try std.testing.expectEqual(@as(?usize, 6), top.input_runtime.vertical_navigation.preferredColumn());

    var bottom = FakeApprovalCancelApp{ .alloc = alloc };
    defer bottom.deinit();
    bottom.agent().stream.active = false;
    try bottom.input_runtime.edit_state.input.appendSlice(alloc, "abcdef\n");
    bottom.input_runtime.edit_state.cursor = 6;
    try Runtime(FakeApprovalCancelApp).routeComposerVertical(&bottom, (&bottom).agent(), .down, 1, false, false);
    try std.testing.expectEqual(bottom.input_runtime.edit_state.input.items.len, bottom.input_runtime.edit_state.cursor);
    try std.testing.expectEqual(@as(?usize, 6), bottom.input_runtime.vertical_navigation.preferredColumn());
}

test "approval cancellation uses one worker-owned terminal transition" {
    const alloc = std.testing.allocator;
    var app = FakeApprovalCancelApp{ .alloc = alloc };
    defer app.deinit();
    try std.testing.expect(try app.agent().approval_prompt.syncRequest(
        alloc,
        .{ .label = "shell.run npm test" },
    ));

    try Runtime(FakeApprovalCancelApp).cancelApprovalOperation(&app, (&app).agent());

    try std.testing.expect(app.agent().worker.cancel_requested);
    try std.testing.expectEqual(@as(usize, 1), app.agent().worker.order_len);
    try std.testing.expectEqual(ApprovalCancelEvent.request_cancel, app.agent().worker.order[0]);
    try std.testing.expect(!app.agent().approval_prompt.isActive());
    try std.testing.expect(!app.agent().stream.active);
    try std.testing.expect(app.pacer.cleared);
    try std.testing.expectEqual(@as(usize, 0), app.transcript.items.len);
    try std.testing.expectEqual(transcript_runtime.RawEntryClass.unknown_raw, app.last_class);
    try std.testing.expect(app.shell.render_requests.hasReason(.modal));
}

test "escape on a freeform draft arms then clears before cancelling the batch" {
    const alloc = std.testing.allocator;
    var app = FakeApprovalCancelApp{ .alloc = alloc };
    defer app.deinit();

    const opts = [_]types.QuestionOption{
        .{ .label = "Inspect repo state", .description = null },
    };
    const entries = [_]types.QuestionBatchEntry{
        .{ .question = "What next?", .options = &opts },
    };
    try app.agent().question_prompt.syncFrom(alloc, &entries);
    app.agent().question_prompt.moveChoice(-1);
    try std.testing.expect(app.agent().question_prompt.isFreeformSelected());
    _ = try app.agent().question_prompt.apply(alloc, .{ .insert_ascii = 'k' });

    app.terminal_input_runtime.terminal_action_decoder.stage = 1;
    app.terminal_input_runtime.terminal_action_decoder.cancel_pending = true;
    app.terminal_input_runtime.terminal_action_decoder.started_ms = 0;
    try Runtime(FakeApprovalCancelApp).flushPendingEscape(&app, (&app).agent(), 0);

    try std.testing.expect(app.input_runtime.gestures.escapeClearArmed());
    try std.testing.expectEqual(@as(usize, 1), app.agent().question_prompt.freeformDraftLen());
    try std.testing.expect(app.agent().question_prompt.isActive());
    try std.testing.expect(!app.agent().worker.cancel_requested);

    app.terminal_input_runtime.terminal_action_decoder.stage = 1;
    app.terminal_input_runtime.terminal_action_decoder.cancel_pending = true;
    app.terminal_input_runtime.terminal_action_decoder.started_ms = 0;
    try Runtime(FakeApprovalCancelApp).flushPendingEscape(&app, (&app).agent(), 0);

    try std.testing.expectEqual(@as(usize, 0), app.agent().question_prompt.freeformDraftLen());
    try std.testing.expect(app.agent().question_prompt.isFreeformSelected());
    try std.testing.expect(app.agent().question_prompt.isActive());
    try std.testing.expect(!app.input_runtime.gestures.escapeClearArmed());
    try std.testing.expect(!app.agent().worker.cancel_requested);

    app.terminal_input_runtime.terminal_action_decoder.stage = 1;
    app.terminal_input_runtime.terminal_action_decoder.cancel_pending = true;
    app.terminal_input_runtime.terminal_action_decoder.started_ms = 0;
    try Runtime(FakeApprovalCancelApp).flushPendingEscape(&app, (&app).agent(), 0);

    try std.testing.expect(!app.agent().question_prompt.isActive());
}

test "bare escape during approval uses worker-owned cancellation" {
    const alloc = std.testing.allocator;
    var app = FakeApprovalCancelApp{ .alloc = alloc };
    defer app.deinit();
    try std.testing.expect(try app.agent().approval_prompt.syncRequest(
        alloc,
        .{ .label = "shell.run npm test" },
    ));
    app.terminal_input_runtime.terminal_action_decoder.stage = 1;
    app.terminal_input_runtime.terminal_action_decoder.cancel_pending = true;
    app.terminal_input_runtime.terminal_action_decoder.started_ms = 0;

    try Runtime(FakeApprovalCancelApp).flushPendingEscape(&app, (&app).agent(), 0);

    try std.testing.expect(app.agent().worker.cancel_requested);
    try std.testing.expectEqual(ApprovalCancelEvent.request_cancel, app.agent().worker.order[0]);
    try std.testing.expect(!app.agent().approval_prompt.isActive());
    try std.testing.expect(!app.agent().stream.active);
}

test "stale approval escape cancels and wakes the worker current request" {
    const alloc = std.testing.allocator;
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    try std.testing.expect(try app.agent().approval_prompt.syncRequest(
        alloc,
        .{ .id = 41, .label = "stale A" },
    ));
    app.agent().worker.active_permission_request_id = 42;
    app.terminal_input_runtime.terminal_action_decoder.stage = 1;
    app.terminal_input_runtime.terminal_action_decoder.cancel_pending = true;
    app.terminal_input_runtime.terminal_action_decoder.started_ms = 0;

    try Runtime(RoutingFakeApp).flushPendingEscape(
        &app,
        (&app).agent(),
        0,
    );

    try std.testing.expect(app.agent().worker.cancel_requested);
    try std.testing.expectEqual(
        ToolPermissionDecision.deny,
        app.agent().worker.permission_response.?,
    );
    try std.testing.expect(!app.agent().approval_prompt.isActive());
    try std.testing.expectEqual(
        worker_runtime.PermissionSubmissionResult.no_pending,
        app.agent().worker.submitPermissionResponse(
            41,
            permission_request.OwnedPermissionResponse.init(alloc, .always, null),
        ),
    );
    try std.testing.expectEqual(
        ToolPermissionDecision.deny,
        app.agent().worker.permission_response.?,
    );
    try std.testing.expect(app.agent().worker.submitted_permission == null);
}

const routing_file_approval_preview_lines =
    [_]@import("../output/diff.zig").PreviewLine{
        .{
            .op = .deletion,
            .old_line = 2,
            .text = "before",
        },
        .{
            .op = .addition,
            .new_line = 2,
            .text = "after",
        },
    };

fn routingFileApprovalRequest(
    id: u64,
) permission_request.PermissionRequest {
    return .{
        .id = id,
        .label = "file_mutation",
        .file = .{
            .kind = .edit,
            .intent = .mutation,
            .preview = .{
                .path = "note.txt",
                .lines = &routing_file_approval_preview_lines,
                .additions = 1,
                .deletions = 1,
                .truncated = false,
            },
            .scope = .workspace_files,
        },
    };
}

fn installReadyRoutingFileApproval(app: *RoutingFakeApp) !void {
    try std.testing.expect(try agents.screenAgentOf(app).approval_prompt.syncRequest(
        app.alloc,
        routingFileApprovalRequest(41),
    ));
    agents.screenAgentOf(app).worker.active_permission_request_id = 41;
    app.shell.layout.rows = 24;
    app.shell.layout.cols = 96;
    app.shell.footer_viewport.has_frame = true;
    app.shell.footer_viewport.geometry = .{
        .top = 1,
        .top_divider = 1,
        .input_base = 2,
        .bottom_divider = 13,
        .hint = 13,
    };
    app.approval_screen.recordScreenCommit(41, .{
        .request_id = 41,
        .rows = app.shell.layout.rows,
        .cols = app.shell.layout.cols,
        .file_identity_visible = true,
        .all_decision_controls_visible = true,
        .changed_or_notice_visible = true,
        .document_scrollable = true,
    });
}

const ApprovalOwnershipBinding = struct {
    child_id: []const u8,
};

const ApprovalOwnershipSubagents = struct {
    view_active: bool = true,
    child_id: []const u8 = "selected-child",
    presented_binding: ?ApprovalOwnershipBinding = null,
    card_binding: ?ApprovalOwnershipBinding = null,

    pub fn isViewActive(self: *const ApprovalOwnershipSubagents) bool {
        return self.view_active;
    }

    pub fn childRouteId(self: *const ApprovalOwnershipSubagents) ?[]const u8 {
        return self.child_id;
    }

    pub fn mainApprovalBinding(
        self: *const ApprovalOwnershipSubagents,
        _: u64,
    ) ?ApprovalOwnershipBinding {
        return self.presented_binding;
    }

    pub fn mainApprovalCardBinding(
        self: *const ApprovalOwnershipSubagents,
        _: u64,
    ) ?ApprovalOwnershipBinding {
        return self.card_binding;
    }
};

test "app_input_runtime consumes legacy X10 reports during active file approval" {
    const alloc = std.testing.allocator;

    {
        var app = try RoutingFakeApp.init(alloc);
        defer app.deinit();
        try installReadyRoutingFileApproval(&app);
        app.approval_screen.recordScreenCommit(41, .{
            .request_id = 41,
            .rows = 24,
            .cols = 96,
            .file_identity_visible = true,
            .all_decision_controls_visible = true,
            .changed_or_notice_visible = true,
            .document_scrollable = true,
        });
        app.approval_screen.document_scroll_rows = 3;
        app.agent().stream.active = true;

        try feedRoutingBytes(&app, "\x1b[M\x60\x2a\x25");

        try std.testing.expect(app.agent().approval_prompt.isActive());
        try std.testing.expect(!app.agent().worker.cancel_requested);
        try std.testing.expect(app.agent().stream.active);
        try std.testing.expectEqual(@as(usize, 6), app.approval_screen.document_scroll_rows);
        try std.testing.expectEqual(@as(usize, 0), app.input_runtime.edit_state.input.items.len);
    }

    {
        var app = try RoutingFakeApp.init(alloc);
        defer app.deinit();
        try installReadyRoutingFileApproval(&app);
        app.agent().stream.active = true;

        try feedRoutingBytes(&app, "\x1b[M\x1b\x2a\x25");

        try std.testing.expect(app.agent().approval_prompt.isActive());
        try std.testing.expect(!app.agent().worker.cancel_requested);
        try std.testing.expect(app.agent().stream.active);
        try std.testing.expectEqual(@as(usize, 0), app.input_runtime.edit_state.input.items.len);
    }
}

test "app_input_runtime keeps in-progress SGR mouse reports past bare escape timeout" {
    const alloc = std.testing.allocator;
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    try installReadyRoutingFileApproval(&app);
    app.approval_screen.document_scroll_rows = 3;
    app.agent().stream.active = true;

    try feedRoutingBytes(&app, "\x1b[<65;79;");
    app.terminal_input_runtime.terminal_action_decoder.started_ms = io_mod.milliTimestamp() - 31;

    try Runtime(RoutingFakeApp).flushPendingEscape(&app, (&app).agent(), 30);
    try feedRoutingBytes(&app, "12M");

    try std.testing.expect(app.agent().approval_prompt.isActive());
    try std.testing.expect(!app.agent().worker.cancel_requested);
    try std.testing.expect(app.agent().stream.active);
    try std.testing.expectEqual(@as(usize, 0), app.input_runtime.edit_state.input.items.len);
    try std.testing.expectEqual(@as(u8, 0), app.terminal_input_runtime.terminal_action_decoder.stage);
    try std.testing.expectEqual(@as(u8, 0), app.terminal_input_runtime.terminal_action_decoder.mouse.sgr_bytes);
    try std.testing.expectEqual(@as(usize, 0), app.approval_screen.document_scroll_rows);
}

test "primary composer pointer press places the caret without starting a drag selection" {
    const alloc = std.testing.allocator;
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    try app.input_runtime.edit_state.setText(alloc, "alpha beta");
    _ = app.input_runtime.edit_state.selectAll();
    app.shell.footer_viewport.has_frame = true;
    app.shell.footer_viewport.geometry = .{
        .top = 21,
        .top_divider = 21,
        .input_base = 22,
        .input_first = 22,
        .input_window_first = 0,
        .bottom_divider = 23,
        .hint = 24,
    };

    const prefix_cells: u16 = @intCast(visual_layout.inputPrefix(0).cell_width);
    var report: [48]u8 = undefined;
    const click = try std.mem.print(
        &report,
        "\x1b[<0;{d};22M\x1b[<0;{d};22m",
        .{ prefix_cells + 4, prefix_cells + 4 },
    );
    try feedRoutingBytes(&app, click);

    try std.testing.expectEqual(@as(usize, 3), app.input_runtime.edit_state.cursor);
    try std.testing.expect(app.input_runtime.edit_state.selection_anchor == null);
    try std.testing.expect(app.shell.render_requests.hasReason(.footer));
}

test "file approval enter waits for the matching committed modal frame" {
    const alloc = std.testing.allocator;
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    try installReadyRoutingFileApproval(&app);

    app.shell.render_requests.request(.modal);
    try Runtime(RoutingFakeApp).handleByte(
        &app,
        '\r',
        RoutingFakeApp.input_byte_limit,
        100,
    );
    try std.testing.expect(app.agent().worker.submitted_permission == null);
    try std.testing.expect(app.agent().approval_prompt.isActive());

    app.shell.render_requests.clearReason(.modal);
    try Runtime(RoutingFakeApp).handleByte(
        &app,
        '\r',
        RoutingFakeApp.input_byte_limit,
        100,
    );
    try std.testing.expectEqual(
        ToolPermissionDecision.once,
        app.agent().worker.submitted_permission.?,
    );
    try std.testing.expect(!app.agent().approval_prompt.isActive());
}

test "file approval digit submits the mapped choice when the modal is ready" {
    const alloc = std.testing.allocator;
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    try installReadyRoutingFileApproval(&app);

    try Runtime(RoutingFakeApp).handleByte(
        &app,
        '2',
        RoutingFakeApp.input_byte_limit,
        100,
    );
    try std.testing.expectEqual(
        ToolPermissionDecision.always,
        app.agent().worker.submitted_permission.?,
    );
    try std.testing.expect(!app.agent().approval_prompt.isActive());
}

test "file approval keeps the active review when feedback materialization fails" {
    const alloc = testing_allocator.no_resize;
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    try installReadyRoutingFileApproval(&app);

    _ = try app.agent().approval_prompt.decision.apply(alloc, .tab, true, null);
    _ = try app.agent().approval_prompt.decision.apply(
        alloc,
        .{ .insert_ascii = 's' },
        true,
        null,
    );
    _ = try app.agent().approval_prompt.decision.apply(
        alloc,
        .{ .insert_ascii = 'u' },
        true,
        null,
    );
    _ = try app.agent().approval_prompt.decision.apply(
        alloc,
        .{ .insert_ascii = 'm' },
        true,
        null,
    );

    var failing = std.testing.FailingAllocator.init(alloc, .{ .fail_index = 0 });
    app.alloc = failing.allocator();
    defer app.alloc = alloc;

    try std.testing.expectError(
        error.OutOfMemory,
        Runtime(RoutingFakeApp).handleByte(
            &app,
            '\r',
            RoutingFakeApp.input_byte_limit,
            100,
        ),
    );
    try std.testing.expect(app.agent().approval_prompt.isActive());
    try std.testing.expect(app.agent().approval_prompt.isAmending());
    try std.testing.expectEqualStrings("sum", app.agent().approval_prompt.decision.selectedDraft());
    try std.testing.expect(app.agent().worker.submitted_permission == null);
    try std.testing.expectEqual(@as(usize, 1), app.affirmative_claim_count);
    try std.testing.expectEqual(@as(usize, 1), app.affirmative_release_count);
}

test "approval submission transfers feedback to the worker without a local card" {
    const alloc = std.testing.allocator;
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    try std.testing.expect(try app.agent().approval_prompt.syncRequest(alloc, .{
        .label = "shell.run printf done",
    }));
    try Runtime(RoutingFakeApp).handleByte(&app, '\t', RoutingFakeApp.input_byte_limit, 100);
    for ("summarize the output") |byte| {
        try Runtime(RoutingFakeApp).handleByte(&app, byte, RoutingFakeApp.input_byte_limit, 100);
    }

    try Runtime(RoutingFakeApp).handleByte(&app, '\r', RoutingFakeApp.input_byte_limit, 100);

    try std.testing.expect(std.mem.find(u8, app.transcript.items, "summarize the output") == null);
    try std.testing.expectEqualStrings(
        "summarize the output",
        app.agent().worker.submitted_permission_feedback[0..app.agent().worker.submitted_permission_feedback_len],
    );
}

test "byte-identical replacement waits for commit and rejects stale request input" {
    const alloc = std.testing.allocator;
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    try installReadyRoutingFileApproval(&app);

    app.agent().worker.active_permission_request_id = 42;
    try std.testing.expect(try app.agent().approval_prompt.syncRequest(
        alloc,
        routingFileApprovalRequest(42),
    ));
    app.shell.render_requests.request(.modal);

    try Runtime(RoutingFakeApp).handleByte(
        &app,
        '\r',
        RoutingFakeApp.input_byte_limit,
        100,
    );
    try std.testing.expect(app.agent().worker.submitted_permission == null);
    try std.testing.expect(app.agent().approval_prompt.isActive());
    try std.testing.expectEqual(
        worker_runtime.PermissionSubmissionResult.stale,
        app.agent().worker.submitPermissionResponse(
            41,
            permission_request.OwnedPermissionResponse.init(alloc, .once, null),
        ),
    );
    try std.testing.expect(app.agent().worker.permission_response == null);

    var attempt =
        (try app.shell.render_requests.beginAttempt()).?;
    try std.testing.expect(!approval_ui.fileApprovalAffirmativeReady(
        &app.shell,
        app.agent().approval_prompt.projection().?,
    ));
    attempt.commit(
        1_000,
        render_request.animation_interval_ms,
        false,
    );
    app.approval_screen.recordScreenCommit(42, .{
        .request_id = 42,
        .rows = app.shell.layout.rows,
        .cols = app.shell.layout.cols,
        .file_identity_visible = true,
        .all_decision_controls_visible = true,
        .changed_or_notice_visible = true,
        .document_scrollable = true,
    });

    try Runtime(RoutingFakeApp).handleByte(
        &app,
        '\r',
        RoutingFakeApp.input_byte_limit,
        100,
    );
    try std.testing.expectEqual(
        ToolPermissionDecision.once,
        app.agent().worker.submitted_permission.?,
    );
    try std.testing.expectEqual(
        ToolPermissionDecision.once,
        app.agent().worker.permission_response.?,
    );
    try std.testing.expect(!app.agent().approval_prompt.isActive());
}

test "file approval affirmative enter admits a pending raw resize" {
    const alloc = std.testing.allocator;
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    try installReadyRoutingFileApproval(&app);
    app.approval_resize_interlock.noteResizeSignal();

    try Runtime(RoutingFakeApp).handleByte(
        &app,
        '\r',
        RoutingFakeApp.input_byte_limit,
        100,
    );
    try std.testing.expect(app.agent().worker.submitted_permission == null);
    try std.testing.expect(app.shell.render_requests.resize_dirty);
    try std.testing.expect(app.shell.render_requests.hasReason(.resize));
}

test "resize signal after readiness blocks affirmative before worker submission" {
    const alloc = std.testing.allocator;
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    try installReadyRoutingFileApproval(&app);
    app.inject_resize_before_affirmative_claim = true;

    try Runtime(RoutingFakeApp).handleByte(
        &app,
        '\r',
        RoutingFakeApp.input_byte_limit,
        100,
    );

    try std.testing.expect(app.agent().worker.submitted_permission == null);
    try std.testing.expect(app.agent().approval_prompt.isActive());
    try std.testing.expectEqual(@as(usize, 1), app.affirmative_claim_count);
    try std.testing.expectEqual(@as(usize, 0), app.affirmative_release_count);
    try std.testing.expect(app.approval_resize_interlock.resizePending());

    try std.testing.expect(app.admitPendingApprovalResize());
    app.shell.render_requests.completeResizeGeometry(false);
    var attempt = (try app.shell.render_requests.beginAttempt()).?;
    attempt.commit(
        1_000,
        render_request.animation_interval_ms,
        false,
    );
    try Runtime(RoutingFakeApp).handleByte(
        &app,
        '\r',
        RoutingFakeApp.input_byte_limit,
        100,
    );
    try std.testing.expectEqual(
        ToolPermissionDecision.once,
        app.agent().worker.submitted_permission.?,
    );
    try std.testing.expectEqual(@as(usize, 2), app.affirmative_claim_count);
    try std.testing.expectEqual(@as(usize, 1), app.affirmative_release_count);
}

test "affirmative claim preserves resize raised during worker submission" {
    const alloc = std.testing.allocator;
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    try installReadyRoutingFileApproval(&app);
    app.agent().worker.resize_signal_on_submit = &app.approval_resize_interlock;

    try Runtime(RoutingFakeApp).handleByte(
        &app,
        '\r',
        RoutingFakeApp.input_byte_limit,
        100,
    );

    try std.testing.expectEqual(
        ToolPermissionDecision.once,
        app.agent().worker.submitted_permission.?,
    );
    try std.testing.expectEqual(@as(usize, 1), app.affirmative_claim_count);
    try std.testing.expectEqual(@as(usize, 1), app.affirmative_release_count);
    try std.testing.expect(app.approval_resize_interlock.resizePending());
    try std.testing.expect(app.admitPendingApprovalResize());
    try std.testing.expect(app.shell.render_requests.hasReason(.resize));
}

test "file approval denial remains actionable while modal work is pending" {
    const alloc = std.testing.allocator;
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    try installReadyRoutingFileApproval(&app);

    try Runtime(RoutingFakeApp).handleByte(
        &app,
        '3',
        RoutingFakeApp.input_byte_limit,
        100,
    );
    try std.testing.expectEqual(
        ToolPermissionDecision.deny,
        app.agent().worker.submitted_permission.?,
    );
    try std.testing.expect(!app.agent().approval_prompt.isActive());
}

test "bare escape trace captures approval interrupt context" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const trace_path = try std.Io.Dir.path.join(alloc, &.{ root, "escape-trace.log" });
    defer alloc.free(trace_path);

    debug_trace.resetForTest();
    defer debug_trace.resetForTest();
    try debug_trace.configureForTestWithScopes(alloc, trace_path, "interrupt");

    var app = FakeApprovalCancelApp{ .alloc = alloc };
    defer app.deinit();
    try std.testing.expect(try app.agent().approval_prompt.syncRequest(
        alloc,
        .{ .label = "shell.run npm test" },
    ));
    app.terminal_input_runtime.terminal_action_decoder.stage = 1;
    app.terminal_input_runtime.terminal_action_decoder.cancel_pending = true;
    app.terminal_input_runtime.terminal_action_decoder.started_ms = 0;

    try Runtime(FakeApprovalCancelApp).flushPendingEscape(&app, (&app).agent(), 0);
    debug_trace.shutdown();

    const trace = try readTraceFileForTest(alloc, trace_path);
    defer alloc.free(trace);
    try std.testing.expect(std.mem.find(u8, trace, "event=cancel_requested") != null);
    try std.testing.expect(std.mem.find(u8, trace, "source=input_approval") != null);
    try std.testing.expect(std.mem.find(u8, trace, "stream_active=true") != null);
    try std.testing.expect(std.mem.find(u8, trace, "active_streamed_text_response=false") != null);
    try std.testing.expect(std.mem.find(u8, trace, "pending_tool_call=true") != null);
    try std.testing.expect(std.mem.find(u8, trace, "approval_prompt=true") != null);
    try std.testing.expect(std.mem.find(u8, trace, "running_tool=false") != null);
}

test "question resolution append does not add a second gap after prompt card" {
    const alloc = std.testing.allocator;
    var app = FakeApprovalCancelApp{ .alloc = alloc };
    defer app.deinit();

    const opts = [_]types.QuestionOption{
        .{ .label = "Inspect repo state", .description = null },
    };
    const entries = [_]types.QuestionBatchEntry{
        .{ .question = "What would you like to do next?", .options = &opts },
    };
    try app.agent().question_prompt.syncFrom(alloc, &entries);
    try std.testing.expectEqual(
        question_prompt.QuestionInputEvent.all_decided,
        try app.agent().question_prompt.apply(alloc, .submit),
    );

    try Runtime(FakeApprovalCancelApp).submitQuestionBatch(&app, (&app).agent());

    try std.testing.expect(!std.mem.startsWith(u8, app.shell.transcript.items, "\n"));
    try std.testing.expect(std.mem.find(u8, app.shell.transcript.items, "  1) What would you like to do next?\n") != null);
    try std.testing.expect(std.mem.find(u8, app.shell.transcript.items, "     Inspect repo state") != null);
}

test "a question submission the worker refuses keeps the question open" {
    const alloc = std.testing.allocator;
    const opts = [_]types.QuestionOption{
        .{ .label = "Continue", .description = null },
    };
    const entries = [_]types.QuestionBatchEntry{
        .{ .question = "How should fx continue?", .options = &opts },
    };
    for (std.enums.values(worker_runtime.QuestionPromptSource)) |source| {
        var app = try RoutingFakeApp.init(alloc);
        defer app.deinit();
        app.agent().worker.question_source = source;
        app.agent().worker.question_submission_fails = true;
        try app.agent().question_prompt.syncFrom(alloc, &entries);
        try std.testing.expectEqual(
            question_prompt.QuestionInputEvent.all_decided,
            try app.agent().question_prompt.apply(alloc, .submit),
        );

        try std.testing.expectError(error.OutOfMemory, Runtime(RoutingFakeApp).submitQuestionBatch(&app, (&app).agent()));
        try std.testing.expect(app.agent().question_prompt.isActive());

        app.agent().worker.question_submission_fails = false;
        try Runtime(RoutingFakeApp).submitQuestionBatch(&app, (&app).agent());
        try std.testing.expect(!app.agent().question_prompt.isActive());
    }
}

test "route recovery question submit does not write agent question transcript" {
    const alloc = std.testing.allocator;
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    app.agent().worker.question_source = .route_recovery;

    const opts = [_]types.QuestionOption{
        .{ .label = "Change model", .description = null },
        .{ .label = "Try again later", .description = null },
    };
    const entries = [_]types.QuestionBatchEntry{
        .{ .question = "Route failed after 3 attempts. What should fx do?", .options = &opts },
    };
    try app.agent().question_prompt.syncFrom(alloc, &entries);
    try std.testing.expectEqual(
        question_prompt.QuestionInputEvent.all_decided,
        try app.agent().question_prompt.apply(alloc, .submit),
    );

    try Runtime(RoutingFakeApp).submitQuestionBatch(&app, (&app).agent());

    try std.testing.expectEqual(@as(usize, 1), app.agent().worker.submitted_question_count);
    try std.testing.expectEqualStrings(
        "Change model",
        app.agent().worker.submitted_question_answers[0][0..app.agent().worker.submitted_question_answer_lens[0]],
    );
    try std.testing.expect(!app.agent().question_prompt.isActive());
    try std.testing.expectEqual(@as(usize, 0), countOccurrences(app.transcript.items, "Route failed after 3 attempts. What should fx do?"));
}

test "route recovery question cancel stays local" {
    const alloc = std.testing.allocator;
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    app.agent().worker.question_source = .route_recovery;
    app.agent().stream.active = true;

    const opts = [_]types.QuestionOption{
        .{ .label = "Try again later", .description = null },
    };
    const entries = [_]types.QuestionBatchEntry{
        .{ .question = "Route failed. What should fx do?", .options = &opts },
    };
    try app.agent().question_prompt.syncFrom(alloc, &entries);

    try input_question_runtime.QuestionRuntime(RoutingFakeApp).cancelQuestionPrompt(&app, (&app).agent());

    try std.testing.expect(app.agent().worker.question_cancelled);
    try std.testing.expect(!app.agent().worker.cancel_requested_when_question_cancelled);
    try std.testing.expect(!app.agent().worker.cancel_requested);
    try std.testing.expect(!app.agent().question_prompt.isActive());
    try std.testing.expect(!app.agent().stream.active);
    try std.testing.expectEqual(@as(usize, 0), countOccurrences(app.transcript.items, "Route failed. What should fx do?"));
}

test "app_input_runtime submits multi-question answers in entry order" {
    const alloc = std.testing.allocator;
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();

    const first_options = [_]types.QuestionOption{
        .{ .label = "First", .description = null },
        .{ .label = "Second", .description = null },
    };
    const second_options = [_]types.QuestionOption{
        .{ .label = "Third", .description = null },
        .{ .label = "Fourth", .description = null },
    };
    const entries = [_]types.QuestionBatchEntry{
        .{ .question = "Choose the first answer", .options = &first_options },
        .{ .question = "Choose the second answer", .options = &second_options },
    };
    try app.agent().question_prompt.syncFrom(alloc, &entries);

    try feedRoutingBytes(&app, "\r");
    try std.testing.expect(app.agent().question_prompt.isActive());
    try feedRoutingBytes(&app, "2");

    try std.testing.expectEqual(@as(usize, 2), app.agent().worker.submitted_question_count);
    try std.testing.expectEqualStrings(
        "First",
        app.agent().worker.submitted_question_answers[0][0..app.agent().worker.submitted_question_answer_lens[0]],
    );
    try std.testing.expectEqualStrings(
        "Fourth",
        app.agent().worker.submitted_question_answers[1][0..app.agent().worker.submitted_question_answer_lens[1]],
    );
    try std.testing.expect(!app.agent().question_prompt.isActive());
    try std.testing.expectEqual(
        @as(usize, 1),
        countOccurrences(app.transcript.items, "Choose the first answer"),
    );
    try std.testing.expectEqual(
        @as(usize, 1),
        countOccurrences(app.transcript.items, "     Fourth"),
    );
}

const FakeSubmitApp = struct {
    pub const input_byte_limit: usize = 4096;

    alloc: std.mem.Allocator,
    workspace_root: []const u8 = "/tmp/workspace",
    input_runtime: core_input_runtime.Runtime = .{},
    prompt_history: prompt_history_runtime.PromptHistoryRuntime = .{},
    main_agent: struct {
        pending_images: std.ArrayList(types.ImageAttachment) = .empty,
        submission: input_submit_runtime.State = .{},
        stream: types.StreamState = .{},
        worker: struct {
            hold_available: bool = false,
            held: bool = false,
            queued_turn_id: ?u64 = null,
            queued_images: []types.ImageAttachment = &.{},
            queued_images_alloc: ?std.mem.Allocator = null,

            pub fn queuedPromptCount(_: *@This()) usize {
                return 0;
            }

            pub fn tryHoldTurnStart(self: *@This()) bool {
                if (!self.hold_available or self.held) return false;
                self.held = true;
                return true;
            }

            pub fn releaseTurnStartHold(self: *@This()) void {
                self.held = false;
            }

            pub fn removeQueuedPrompt(
                self: *@This(),
                _: std.mem.Allocator,
                turn_id: u64,
                retained_images: []const types.ImageAttachment,
            ) bool {
                if (self.queued_turn_id != turn_id) return false;
                image_attachments.deleteUnreferencedImageSnapshots(
                    self.queued_images,
                    retained_images,
                );
                self.freeQueuedImageMetadata();
                self.queued_turn_id = null;
                return true;
            }

            pub fn clearQueuedPrompts(
                self: *@This(),
                _: std.mem.Allocator,
                retained_images: []const types.ImageAttachment,
            ) void {
                image_attachments.deleteUnreferencedImageSnapshots(
                    self.queued_images,
                    retained_images,
                );
                self.freeQueuedImageMetadata();
                self.queued_turn_id = null;
            }

            fn freeQueuedImageMetadata(self: *@This()) void {
                if (self.queued_images_alloc) |alloc| {
                    types.freeImageAttachmentSlice(alloc, self.queued_images);
                }
                self.queued_images = &.{};
                self.queued_images_alloc = null;
            }

            pub fn clearQueuedPromptsForSessionTransition(
                self: *@This(),
                alloc: std.mem.Allocator,
                _: u64,
                retained_images: []const types.ImageAttachment,
            ) void {
                self.clearQueuedPrompts(alloc, retained_images);
            }

            pub fn activeTurnId(_: *const @This()) u64 {
                return 0;
            }

            pub fn requestCancel(_: *@This()) void {}
        } = .{},
    } = .{},
    pacer: struct {
        pending: bool = false,
        completed_assistant_presentation_tail: bool = false,

        pub fn hasPending(self: *const @This()) bool {
            return self.pending;
        }

        pub fn hasCompletedAssistantPresentationTail(self: *const @This()) bool {
            return self.completed_assistant_presentation_tail;
        }
    } = .{},
    shell: struct {
        render_requests: render_request.RenderRequestState = .{},
        full_transcript_active: bool = false,
        layout: types.Layout = .{
            .rows = 24,
            .cols = 80,
            .content_bottom = 20,
            .divider_top_row = 21,
            .input_row = 22,
            .divider_bottom_row = 23,
            .hint_row = 24,
        },

        pub fn fullTranscriptActive(self: *const @This()) bool {
            return self.full_transcript_active;
        }
    } = .{},
    next_image_id_counter: usize = 1,
    transcript: std.ArrayList(u8) = .empty,
    last_command: ?[]u8 = null,
    last_prompt: ?[]u8 = null,
    last_images: []types.ImageAttachment = &.{},
    last_skill_tokens: std.ArrayList(registered_entities.SkillTokenSpan) = .empty,
    notice_topic: std.ArrayList(u8) = .empty,
    notice_body: std.ArrayList(u8) = .empty,
    notice_tone: types.NoticeTone = .information,
    notice_visibility: types.NoticeVisibility = .compact_and_full,
    input_len_at_command: usize = 0,
    command_count: usize = 0,
    fail_notice: bool = false,
    prompt_admitted: bool = true,
    queue_admitted: bool = true,
    queue_accept_count: usize = 0,
    /// Every credential admission, blocking or queued.
    preflight_count: usize = 0,
    /// Admissions through `ensurePromptCredential`, which may refresh inline.
    blocking_preflight_count: usize = 0,
    notice_count: usize = 0,
    capture_count: usize = 0,
    capture_error_id: ?usize = null,
    capture_error: ?anyerror = null,
    fail_enqueue_after_snapshot: bool = false,
    fail_pending_finalization: bool = false,
    fail_command_after_pending_clear: bool = false,
    snapshot_dir: ?[]const u8 = null,
    /// Submits land on a subagent's screen, whose turns open a work in the
    /// parent's log.
    on_subagent_screen: bool = false,
    /// Works those submits opened.
    opened_turn_works: usize = 0,
    /// Whether fx waits to restart for an upgrade, which holds a submit.
    upgrader: struct { restart: auto_upgrade.RestartWait = .none, held_prompt_noted: bool = false, releasing_noted: bool = false } = .{},

    pub fn slashRegistry(_: *const FakeSubmitApp) command_specs.SlashRegistry {
        return routing_test_slash_registry;
    }

    pub fn prepareSubagentOnScreen(self: *FakeSubmitApp, _: anytype) !bool {
        return self.on_subagent_screen;
    }

    pub fn openSubagentTurnWork(self: *FakeSubmitApp) void {
        self.opened_turn_works += 1;
    }

    pub fn screenAgentId(self: *const FakeSubmitApp) []const u8 {
        return if (self.on_subagent_screen) "reviewer" else "main";
    }

    fn deinit(self: *FakeSubmitApp) void {
        if (self.agent().submission.pending) |*pending| pending.deinit(self.alloc);
        self.agent().submission.pending = null;
        self.prompt_history.deinit(self.alloc);
        self.clearPendingImages(&self.main_agent);
        self.agent().pending_images.deinit(self.alloc);
        self.input_runtime.deinit(self.alloc);
        self.transcript.deinit(self.alloc);
        self.notice_topic.deinit(self.alloc);
        self.notice_body.deinit(self.alloc);
        if (self.last_command) |text| self.alloc.free(text);
        if (self.last_prompt) |text| self.alloc.free(text);
        types.freeImageAttachmentSlice(self.alloc, self.last_images);
        self.clearLastSkillTokens();
        self.last_skill_tokens.deinit(self.alloc);
        self.agent().worker.freeQueuedImageMetadata();
    }

    pub fn writeDomainNotice(self: *FakeSubmitApp, notice: types.SemanticNotice, _: bool) !void {
        if (self.fail_notice) return error.InjectedTranscriptFailure;
        self.notice_count += 1;
        self.notice_topic.clearRetainingCapacity();
        self.notice_body.clearRetainingCapacity();
        try self.notice_topic.appendSlice(self.alloc, notice.topic);
        try self.notice_body.appendSlice(self.alloc, notice.body);
        self.notice_tone = notice.tone;
        self.notice_visibility = notice.visibility;
    }

    pub fn clearPendingImages(self: *FakeSubmitApp, _: anytype) void {
        self.input_runtime.entities.image_tokens.clearRetainingCapacity();
        image_attachments.discardImageSnapshots(self.alloc, self.agent().pending_images.items);
        for (self.agent().pending_images.items) |image| types.freeImageAttachment(self.alloc, image);
        self.agent().pending_images.clearRetainingCapacity();
    }

    pub fn releasePendingImages(self: *FakeSubmitApp, _: anytype) void {
        self.input_runtime.entities.image_tokens.clearRetainingCapacity();
        for (self.agent().pending_images.items) |image| types.freeImageAttachment(self.alloc, image);
        self.agent().pending_images.clearRetainingCapacity();
    }

    pub fn captureImageAttachment(self: *FakeSubmitApp, _: anytype, attachment: *types.ImageAttachment) !void {
        self.capture_count += 1;
        if (self.capture_error_id == attachment.id) {
            return self.capture_error orelse error.ImageTooLarge;
        }
        const snapshot_dir = self.snapshot_dir orelse return;
        try image_attachments.captureImageSnapshot(self.alloc, attachment, snapshot_dir);
    }

    pub fn handleCommand(self: *FakeSubmitApp, text: []const u8) !void {
        if (self.last_command) |old| self.alloc.free(old);
        self.last_command = try self.alloc.dupe(u8, text);
        self.command_count += 1;
        self.input_len_at_command = self.input_runtime.edit_state.input.items.len;
        if (std.mem.eql(u8, text, "/images clear")) {
            self.clearPendingImages(&self.main_agent);
            if (self.fail_command_after_pending_clear) return error.InjectedCommandFailure;
        }
        // Attach through the production handler so routing tests observe real placeholder
        // insertion, id allocation, and snapshot capture rather than a stub.
        const attach_prefix: ?[]const u8 = if (std.mem.startsWith(u8, text, "/image "))
            "/image "
        else if (std.mem.startsWith(u8, text, "/img "))
            "/img "
        else
            null;
        if (attach_prefix) |prefix| {
            try image_commands.Commands(FakeSubmitApp).attachPath(self, text[prefix.len..]);
        }
    }

    pub fn ensurePromptCredential(self: *FakeSubmitApp, _: anytype) !bool {
        self.preflight_count += 1;
        self.blocking_preflight_count += 1;
        return self.prompt_admitted;
    }

    pub fn admitQueuedPromptCredential(self: *FakeSubmitApp, _: anytype) !bool {
        self.preflight_count += 1;
        return self.prompt_admitted;
    }

    pub fn adoptPendingUserPrompt(
        _: *FakeSubmitApp,
        _: anytype,
        _: *const input_submit_runtime.PendingPromptDraft,
    ) !void {}

    pub fn finalizePendingSubmission(
        self: *FakeSubmitApp,
        _: anytype,
        draft: *const input_submit_runtime.PendingPromptDraft,
    ) !void {
        if (self.fail_pending_finalization) {
            return error.InjectedPendingFinalizationFailure;
        }
        self.agent().worker.freeQueuedImageMetadata();
        self.agent().worker.queued_images = try types.dupeImageAttachmentSlice(
            self.alloc,
            draft.images,
        );
        self.agent().worker.queued_images_alloc = self.alloc;
        self.agent().worker.queued_turn_id = draft.turn_id;
    }

    pub fn enqueuePrompt(self: *FakeSubmitApp, text: []const u8) !bool {
        return self.enqueuePromptWithSkillBindings(text, &.{});
    }

    pub fn enqueuePromptWithSkillBindings(
        self: *FakeSubmitApp,
        _: anytype,
        text: []const u8,
        skill_tokens: []const registered_entities.SkillTokenSpan,
    ) !bool {
        if (!self.queue_admitted) return false;
        const prompt_copy = try self.alloc.dupe(u8, text);
        errdefer self.alloc.free(prompt_copy);
        const images_copy = try types.dupeImageAttachmentSlice(self.alloc, self.agent().pending_images.items);
        errdefer types.freeImageAttachmentSlice(self.alloc, images_copy);
        if (self.fail_enqueue_after_snapshot) return error.InjectedEnqueueFailure;
        if (self.last_prompt) |old| self.alloc.free(old);
        self.last_prompt = prompt_copy;
        types.freeImageAttachmentSlice(self.alloc, self.last_images);
        self.last_images = images_copy;
        self.clearLastSkillTokens();
        errdefer self.clearLastSkillTokens();
        try self.last_skill_tokens.ensureTotalCapacity(self.alloc, skill_tokens.len);
        for (skill_tokens) |token| {
            const name = try self.alloc.dupe(u8, token.name);
            var appended = false;
            errdefer if (!appended) self.alloc.free(name);
            const path = try self.alloc.dupe(u8, token.path);
            errdefer if (!appended) self.alloc.free(path);
            self.last_skill_tokens.appendAssumeCapacity(.{
                .raw_start = token.raw_start,
                .raw_end = token.raw_end,
                .name = name,
                .path = path,
            });
            appended = true;
        }
        self.queue_accept_count += 1;
        return true;
    }

    pub fn nextImageId(self: *FakeSubmitApp, _: anytype) usize {
        return image_attachments.allocateImageId(&self.next_image_id_counter);
    }

    pub fn peekNextImageId(self: *const FakeSubmitApp, _: anytype) usize {
        return self.next_image_id_counter;
    }

    fn clearLastSkillTokens(self: *FakeSubmitApp) void {
        for (self.last_skill_tokens.items) |token| {
            self.alloc.free(@constCast(token.name));
            self.alloc.free(@constCast(token.path));
        }
        self.last_skill_tokens.clearRetainingCapacity();
    }

    pub fn agent(self: anytype) @TypeOf(&self.main_agent) {
        return &self.main_agent;
    }
};

const FrameSubmitApp = struct {
    alloc: std.mem.Allocator,
    workspace_root: []const u8 = "/tmp/workspace",
    input_runtime: core_input_runtime.Runtime = .{},
    main_agent: struct {
        pending_images: std.ArrayList(types.ImageAttachment) = .empty,
    } = .{},
    next_image_id_counter: usize = 1,
    shell: transcript_runtime.TranscriptRuntime,
    metrics: types.Metrics = .{},
    command_seen: bool = false,

    pub fn slashRegistry(_: *const FrameSubmitApp) command_specs.SlashRegistry {
        return routing_test_slash_registry;
    }

    fn deinit(self: *FrameSubmitApp) void {
        self.clearPendingImages(&self.main_agent);
        self.agent().pending_images.deinit(self.alloc);
        self.input_runtime.deinit(self.alloc);
        self.shell.deinit(self.alloc);
    }

    pub fn clearPendingImages(self: *FrameSubmitApp, _: anytype) void {
        self.input_runtime.entities.image_tokens.clearRetainingCapacity();
        for (self.agent().pending_images.items) |image| types.freeImageAttachment(self.alloc, image);
        self.agent().pending_images.clearRetainingCapacity();
    }

    pub fn handleCommand(self: *FrameSubmitApp, _: []const u8) !void {
        self.command_seen = true;
        try self.writeDomainNotice(.{
            .topic = "system",
            .tone = .information,
            .body = "command result",
        }, true);
    }

    pub fn writeDomainNotice(self: *FrameSubmitApp, notice: types.SemanticNotice, record: bool) !void {
        try self.shell.writeNotice(self.alloc, &self.metrics, notice, record);
    }

    pub fn enqueuePrompt(_: *FrameSubmitApp, _: []const u8) !bool {
        return true;
    }

    pub fn nextImageId(self: *FrameSubmitApp, _: anytype) usize {
        return image_attachments.allocateImageId(&self.next_image_id_counter);
    }

    pub fn peekNextImageId(self: *const FrameSubmitApp, _: anytype) usize {
        return self.next_image_id_counter;
    }

    pub fn captureImageAttachment(_: *FrameSubmitApp, _: anytype, _: *types.ImageAttachment) !void {
        return error.MissingImageSnapshot;
    }

    pub fn agent(self: anytype) @TypeOf(&self.main_agent) {
        return &self.main_agent;
    }
};

fn writeTestImage(tmp: *std.testing.TmpDir, name: []const u8) !void {
    var file = try tmp.dir.createFile(std.testing.io, name, .{});
    defer file.close(std.testing.io);
    try file.writeStreamingAll(std.testing.io, "\x89PNG\r\n\x1a\nrest");
}

fn realTmpPath(alloc: std.mem.Allocator, tmp: *std.testing.TmpDir, name: []const u8) ![]u8 {
    return io_mod.dirRealpathAlloc(alloc, tmp.dir, name);
}

fn countTestSnapshotFiles(path: []const u8) !usize {
    var dir = std.Io.Dir.openDirAbsolute(std.testing.io, path, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => return 0,
        else => return err,
    };
    defer dir.close(std.testing.io);
    var iterator = dir.iterate();
    var count: usize = 0;
    while (try iterator.next(std.testing.io)) |entry| {
        if (entry.kind == .file or entry.kind == .sym_link) count += 1;
    }
    return count;
}

fn appendOwnedPendingImage(app: *FakeSubmitApp, id: usize, path: []const u8) !void {
    const path_copy = try app.alloc.dupe(u8, path);
    errdefer app.alloc.free(path_copy);
    const media_type = try app.alloc.dupe(u8, "image/png");
    errdefer app.alloc.free(media_type);
    try agents.screenAgentOf(app).pending_images.append(app.alloc, .{
        .id = id,
        .path = path_copy,
        .media_type = media_type,
    });
}

fn appendImageTokenForPlaceholderAt(
    app: *FakeSubmitApp,
    id: usize,
    raw_start: usize,
) !void {
    var placeholder_buf: [32]u8 = undefined;
    const placeholder = try image_attachments.formatImagePlaceholder(
        &placeholder_buf,
        id,
    );
    try app.input_runtime.entities.image_tokens.append(app.alloc, .{
        .id = id,
        .span = .{
            .raw_start = raw_start,
            .raw_end = raw_start + placeholder.len,
        },
    });
}

fn countOccurrences(haystack: []const u8, needle: []const u8) usize {
    if (needle.len == 0) return 0;
    var count: usize = 0;
    var start: usize = 0;
    while (std.mem.find(u8, haystack[start..], needle)) |relative| {
        count += 1;
        start += relative + needle.len;
    }
    return count;
}

test "composer shortcut line delete handles decoded and raw mutations" {
    const alloc = std.testing.allocator;

    {
        var app = try RoutingFakeApp.init(alloc);
        defer app.deinit();
        try primeComposerHistoryForTest(RoutingFakeApp, &app, "draft");
        try app.input_runtime.textReplacementState().replace(alloc, "alpha\nleftMIDright\ngamma");
        app.input_runtime.edit_state.cursor = "alpha\nleftMID".len;
        try app.input_runtime.picker.beginModelPickerFlow(alloc, "openai/gpt-5", 3, true, false, .fast);
        app.input_runtime.picker.file_completion_index = 4;

        _ = try Runtime(RoutingFakeApp).routeResolvedEscapeAction(
            &app,
            .delete_to_line_start,
            .delete_to_line_start,
            null,
            null,
            false,
            RoutingFakeApp.input_byte_limit,
        );
        try std.testing.expectEqualStrings("alpha\nright\ngamma", app.input_runtime.edit_state.input.items);
        try std.testing.expect(app.shell.render_requests.hasReason(.footer));
        try std.testing.expectEqual(picker_state.ModelPickerStage.model, app.input_runtime.picker.model_picker_stage);
        try std.testing.expectEqual(@as(usize, 0), app.input_runtime.picker.file_completion_index);
        try std.testing.expectEqual(@as(?usize, 0), app.input_runtime.composer_history.activeIndex());
        try std.testing.expectEqualStrings("draft", app.input_runtime.composer_history.draftText().?);
    }

    {
        var app = try RoutingFakeApp.init(alloc);
        defer app.deinit();
        try app.input_runtime.edit_state.input.appendSlice(alloc, "alpha\nleftMIDright\ngamma");
        app.input_runtime.edit_state.cursor = "alpha\nleftMID".len;

        const action = test_ui_input.shortcutFromControlByte(11);
        try std.testing.expectEqual(@as(?input_action.ShortcutAction, .delete_to_line_end), action);
        try Runtime(RoutingFakeApp).handleByte(&app, 11, RoutingFakeApp.input_byte_limit, 100);
        try std.testing.expectEqualStrings("alpha\nleftMID\ngamma", app.input_runtime.edit_state.input.items);
        try std.testing.expect(app.shell.render_requests.hasReason(.footer));
    }
}

test "typed composer byte replaces a semantic selection and remains undoable" {
    const alloc = std.testing.allocator;
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();

    try app.input_runtime.textReplacementState().replace(alloc, "(alpha beta)");
    try Runtime(RoutingFakeApp).routeComposerShortcutAction(
        &app,
        (&app).agent(),
        .{ .move = .{ .kind = .word_left, .extend_selection = true } },
        RoutingFakeApp.input_byte_limit,
    );
    try Runtime(RoutingFakeApp).handleByte(&app, 'X', RoutingFakeApp.input_byte_limit, 100);
    try std.testing.expectEqualStrings("(alpha X", app.input_runtime.edit_state.input.items);

    try Runtime(RoutingFakeApp).routeComposerShortcutAction(&app, (&app).agent(), .undo, RoutingFakeApp.input_byte_limit);
    try std.testing.expectEqualStrings("(alpha beta)", app.input_runtime.edit_state.input.items);
}

test "Ctrl+X with no other agent to switch to leaves the draft as it is" {
    const alloc = std.testing.allocator;
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    try app.input_runtime.edit_state.setText(alloc, "one two");
    app.input_runtime.edit_state.cursor = 3;

    _ = try Runtime(RoutingFakeApp).routeResolvedEscapeAction(&app, .open_agent_list, null, null, null, false, RoutingFakeApp.input_byte_limit);
    try std.testing.expectEqualStrings("one two", app.input_runtime.edit_state.input.items);
    try std.testing.expectEqual(@as(usize, 3), app.input_runtime.edit_state.cursor);
}

test "composer shortcut line delete preserves no-op picker redraw and metadata state" {
    const alloc = std.testing.allocator;
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    defer app.clearPendingImages(app.agent());

    try app.input_runtime.edit_state.input.appendSlice(alloc, "[Pasted text #7, 1 line]\n[Image #8]");
    try app.input_runtime.entities.pasted_blocks.append(alloc, .{
        .id = 7,
        .text = try alloc.dupe(u8, "pasted"),
        .line_count = 1,
    });
    try app.agent().pending_images.append(alloc, .{
        .id = 8,
        .path = try alloc.dupe(u8, "/tmp/8.png"),
        .media_type = try alloc.dupe(u8, "image/png"),
    });
    try app.input_runtime.picker.beginModelPickerFlow(alloc, "openai/gpt-5", 3, true, false, .effort);
    app.input_runtime.edit_state.cursor = 0;

    const line_start_action = test_ui_input.shortcutFromControlByte(21);
    try std.testing.expectEqual(@as(?input_action.ShortcutAction, .delete_to_line_start), line_start_action);
    try Runtime(RoutingFakeApp).handleByte(&app, 21, RoutingFakeApp.input_byte_limit, 100);
    try std.testing.expect(!app.shell.render_requests.hasReason(.footer));
    try std.testing.expectEqual(picker_state.ModelPickerStage.effort, app.input_runtime.picker.model_picker_stage);
    try std.testing.expectEqualStrings("openai/gpt-5", app.input_runtime.picker.model_picker_pending_model.items);
    try std.testing.expectEqual(@as(usize, 1), app.input_runtime.entities.pasted_blocks.items.len);
    try std.testing.expectEqual(@as(usize, 1), app.agent().pending_images.items.len);

    app.shell.render_requests.request(.footer);
    _ = try Runtime(RoutingFakeApp).routeResolvedEscapeAction(
        &app,
        .delete_to_line_start,
        .delete_to_line_start,
        null,
        null,
        false,
        RoutingFakeApp.input_byte_limit,
    );
    try std.testing.expect(app.shell.render_requests.hasReason(.footer));
    try std.testing.expectEqual(picker_state.ModelPickerStage.effort, app.input_runtime.picker.model_picker_stage);

    app.shell.render_requests.clearReason(.footer);
    try app.input_runtime.picker.beginModelPickerFlow(alloc, "openai/gpt-5", 4, true, false, .fast);
    app.input_runtime.edit_state.cursor = app.input_runtime.edit_state.input.items.len;
    _ = try Runtime(RoutingFakeApp).routeResolvedEscapeAction(
        &app,
        .delete_to_line_end,
        .delete_to_line_end,
        null,
        null,
        false,
        RoutingFakeApp.input_byte_limit,
    );
    try std.testing.expect(!app.shell.render_requests.hasReason(.footer));
    try std.testing.expectEqual(picker_state.ModelPickerStage.fast, app.input_runtime.picker.model_picker_stage);
    try std.testing.expectEqualStrings("openai/gpt-5", app.input_runtime.picker.model_picker_pending_model.items);
}

test "composer shortcut line delete joins at non-final line end and rejects unknown bytes" {
    const alloc = std.testing.allocator;
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();

    try app.input_runtime.edit_state.input.appendSlice(alloc, "alpha\nbeta");
    try app.input_runtime.kill_ring.text.appendSlice(alloc, "existing kill");
    app.input_runtime.edit_state.cursor = "alpha".len;

    const action = test_ui_input.shortcutFromControlByte(11);
    try std.testing.expectEqual(@as(?input_action.ShortcutAction, .delete_to_line_end), action);
    try Runtime(RoutingFakeApp).handleByte(&app, 11, RoutingFakeApp.input_byte_limit, 100);
    try std.testing.expectEqualStrings("\n", app.input_runtime.kill_ring.text.items);
    try std.testing.expect(app.shell.render_requests.hasReason(.footer));
    try std.testing.expectEqual(@as(?input_action.ShortcutAction, null), test_ui_input.shortcutFromControlByte('x'));
    try std.testing.expectEqualStrings("alphabeta", app.input_runtime.edit_state.input.items);
}

test "composer shortcut line delete joins at non-first line start" {
    const alloc = std.testing.allocator;
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();

    try app.input_runtime.edit_state.input.appendSlice(alloc, "alpha\nbeta");
    try app.input_runtime.kill_ring.text.appendSlice(alloc, "existing kill");
    app.input_runtime.edit_state.cursor = "alpha\n".len;

    _ = try Runtime(RoutingFakeApp).routeResolvedEscapeAction(
        &app,
        .delete_to_line_start,
        .delete_to_line_start,
        null,
        null,
        false,
        RoutingFakeApp.input_byte_limit,
    );
    try std.testing.expectEqualStrings("alphabeta", app.input_runtime.edit_state.input.items);
    try std.testing.expectEqual(@as(usize, "alpha".len), app.input_runtime.edit_state.cursor);
    try std.testing.expectEqualStrings("\n", app.input_runtime.kill_ring.text.items);
    try std.testing.expect(app.shell.render_requests.hasReason(.footer));

    app.shell.render_requests.clearReason(.footer);
    app.input_runtime.edit_state.cursor = 0;
    try Runtime(RoutingFakeApp).handleByte(&app, 21, RoutingFakeApp.input_byte_limit, 100);
    try std.testing.expectEqualStrings("alphabeta", app.input_runtime.edit_state.input.items);
    try std.testing.expectEqualStrings("\n", app.input_runtime.kill_ring.text.items);
    try std.testing.expect(!app.shell.render_requests.hasReason(.footer));
}

test "composer shortcut yank commits fresh image ids only after insertion" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeTestImage(&tmp, "source.png");
    const source_path = try realTmpPath(alloc, &tmp, "source.png");
    defer alloc.free(source_path);
    const snapshot_dir = try realTmpPath(alloc, &tmp, ".");
    defer alloc.free(snapshot_dir);

    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    defer app.clearPendingImages(app.agent());

    try app.input_runtime.edit_state.input.appendSlice(alloc, "[Image #8]");
    try app.input_runtime.entities.image_tokens.append(alloc, .{
        .id = 8,
        .span = .{ .raw_start = 0, .raw_end = "[Image #8]".len },
    });
    var attachment = try image_attachments.loadImageAttachment(alloc, source_path);
    var attachment_owned = true;
    errdefer if (attachment_owned) {
        image_attachments.discardImageAttachment(alloc, attachment);
    };
    attachment.id = 8;
    try image_attachments.captureImageSnapshot(alloc, &attachment, snapshot_dir);
    try app.agent().pending_images.append(alloc, attachment);
    attachment_owned = false;
    app.input_runtime.edit_state.cursor = app.input_runtime.edit_state.input.items.len;
    app.next_image_id_counter = 9;

    try Runtime(RoutingFakeApp).handleByte(&app, 21, RoutingFakeApp.input_byte_limit, 100);
    try std.testing.expectEqualStrings("", app.input_runtime.edit_state.input.items);
    try std.testing.expectEqual(@as(usize, 0), app.agent().pending_images.items.len);
    try std.testing.expectEqual(@as(usize, 9), app.next_image_id_counter);

    try Runtime(RoutingFakeApp).handleByte(&app, 25, RoutingFakeApp.input_byte_limit, 100);
    try std.testing.expectEqualStrings("[Image #9]", app.input_runtime.edit_state.input.items);
    try std.testing.expectEqual(@as(usize, 1), app.agent().pending_images.items.len);
    try std.testing.expectEqual(@as(usize, 9), app.agent().pending_images.items[0].id);
    try std.testing.expectEqual(@as(usize, 10), app.next_image_id_counter);

    try Runtime(RoutingFakeApp).handleByte(&app, 25, RoutingFakeApp.input_byte_limit, 100);
    try std.testing.expectEqualStrings(
        "[Image #9][Image #10]",
        app.input_runtime.edit_state.input.items,
    );
    try std.testing.expectEqual(@as(usize, 2), app.agent().pending_images.items.len);
    try std.testing.expectEqual(@as(usize, 9), app.agent().pending_images.items[0].id);
    try std.testing.expectEqual(@as(usize, 10), app.agent().pending_images.items[1].id);
    try std.testing.expectEqual(@as(usize, 11), app.next_image_id_counter);
    try std.testing.expect(
        image_attachments.imageAttachmentsSortedById(app.agent().pending_images.items),
    );

    try Runtime(RoutingFakeApp).handleByte(&app, 21, RoutingFakeApp.input_byte_limit, 100);
    try app.input_runtime.textReplacementState().replace(alloc, "full");
    try Runtime(RoutingFakeApp).routeComposerShortcutAction(&app, (&app).agent(), .yank, 4);
    try std.testing.expectEqualStrings("full", app.input_runtime.edit_state.input.items);
    try std.testing.expectEqual(@as(usize, 0), app.agent().pending_images.items.len);
    try std.testing.expectEqual(@as(usize, 11), app.next_image_id_counter);
}

test "app_input_runtime submit resolves slash completion through core command specs" {
    const alloc = std.testing.allocator;
    var app = FakeSubmitApp{ .alloc = alloc };
    defer app.deinit();

    try app.input_runtime.edit_state.input.appendSlice(alloc, "/he");
    app.input_runtime.edit_state.cursor = app.input_runtime.edit_state.input.items.len;

    try Runtime(FakeSubmitApp).submit(&app, 100);

    try std.testing.expectEqualStrings("/help", app.last_command.?);
    try std.testing.expect(app.last_prompt == null);
    try std.testing.expectEqual(@as(usize, 0), app.input_runtime.edit_state.input.items.len);
    try std.testing.expect(app.shell.render_requests.hasReason(.footer));
}

test "app_input_runtime submit sends a prompt at once while the upgrade restart waits, and puts the restart off until idle" {
    const alloc = std.testing.allocator;
    var app = FakeSubmitApp{ .alloc = alloc };
    defer app.deinit();
    try app.input_runtime.edit_state.input.appendSlice(alloc, "send me now");
    app.input_runtime.edit_state.cursor = app.input_runtime.edit_state.input.items.len;

    app.upgrader.restart = .waiting;
    try Runtime(FakeSubmitApp).submit(&app, 100);
    const sent = app.last_prompt orelse app.agent().submission.pending.?.draft.prompt;
    try std.testing.expectEqualStrings("send me now", sent);
    try std.testing.expectEqual(@as(usize, 0), app.input_runtime.edit_state.input.items.len);
    try std.testing.expectEqual(auto_upgrade.RestartWait.when_idle, app.upgrader.restart);
    try std.testing.expectEqual(@as(usize, 0), app.notice_count);
}

test "app_input_runtime submit leaves a waiting upgrade restart alone when Enter sends nothing" {
    const alloc = std.testing.allocator;
    var app = FakeSubmitApp{ .alloc = alloc };
    defer app.deinit();
    try app.input_runtime.edit_state.input.appendSlice(alloc, "  ");
    app.input_runtime.edit_state.cursor = app.input_runtime.edit_state.input.items.len;

    app.upgrader.restart = .waiting;
    try Runtime(FakeSubmitApp).submit(&app, 100);
    try std.testing.expectEqual(auto_upgrade.RestartWait.waiting, app.upgrader.restart);
    try std.testing.expect(app.last_prompt == null);
    try std.testing.expect(app.agent().submission.pending == null);
}

test "app_input_runtime submit keeps a prompt in the composer only once the held turns were let go for the restart" {
    const alloc = std.testing.allocator;
    var app = FakeSubmitApp{ .alloc = alloc };
    defer app.deinit();
    try app.input_runtime.edit_state.input.appendSlice(alloc, "after the restart");
    app.input_runtime.edit_state.cursor = app.input_runtime.edit_state.input.items.len;

    app.upgrader.restart = .releasing;
    try Runtime(FakeSubmitApp).submit(&app, 100);
    try std.testing.expect(app.last_prompt == null);
    try std.testing.expect(app.agent().submission.pending == null);
    try std.testing.expectEqualStrings("after the restart", app.input_runtime.edit_state.input.items);
    try std.testing.expectEqualStrings("fx restarts for the update once the prompt is empty; clear it, or send it after the restart", app.notice_body.items);
    try std.testing.expectEqual(auto_upgrade.RestartWait.releasing, app.upgrader.restart);
    try std.testing.expectEqualStrings("update", app.notice_topic.items);
    try std.testing.expectEqual(types.NoticeTone.neutral, app.notice_tone);
}

test "app_input_runtime submit says once that a prompt waits for the restart, however often Enter is pressed" {
    const alloc = std.testing.allocator;
    var app = FakeSubmitApp{ .alloc = alloc };
    defer app.deinit();
    try app.input_runtime.edit_state.input.appendSlice(alloc, "after the restart");
    app.input_runtime.edit_state.cursor = app.input_runtime.edit_state.input.items.len;

    app.upgrader.restart = .releasing;
    try Runtime(FakeSubmitApp).submit(&app, 100);
    try Runtime(FakeSubmitApp).submit(&app, 100);
    try Runtime(FakeSubmitApp).submit(&app, 100);
    try std.testing.expect(app.last_prompt == null);
    try std.testing.expect(app.agent().submission.pending == null);
    try std.testing.expectEqualStrings("after the restart", app.input_runtime.edit_state.input.items);
    try std.testing.expectEqual(@as(usize, 1), app.notice_count);
    try std.testing.expectEqual(auto_upgrade.RestartWait.releasing, app.upgrader.restart);
}

test "app_input_runtime submit says again that a prompt waits for the restart when the notice could not be written" {
    const alloc = std.testing.allocator;
    var app = FakeSubmitApp{ .alloc = alloc };
    defer app.deinit();
    try app.input_runtime.edit_state.input.appendSlice(alloc, "after the restart");
    app.input_runtime.edit_state.cursor = app.input_runtime.edit_state.input.items.len;
    app.upgrader.restart = .releasing;

    app.fail_notice = true;
    try std.testing.expectError(error.InjectedTranscriptFailure, Runtime(FakeSubmitApp).submit(&app, 100));
    try std.testing.expectEqual(@as(usize, 0), app.notice_count);

    app.fail_notice = false;
    try Runtime(FakeSubmitApp).submit(&app, 100);
    try Runtime(FakeSubmitApp).submit(&app, 100);
    try std.testing.expectEqual(@as(usize, 1), app.notice_count);
    try std.testing.expectEqualStrings("after the restart", app.input_runtime.edit_state.input.items);
}

test "app_input_runtime idle submit commits its frame before credential preflight" {
    const alloc = std.testing.allocator;
    var app = FakeSubmitApp{ .alloc = alloc };
    defer app.deinit();
    app.agent().worker.hold_available = true;
    try app.input_runtime.edit_state.input.appendSlice(alloc, "pending first");
    app.input_runtime.edit_state.cursor = app.input_runtime.edit_state.input.items.len;

    try Runtime(FakeSubmitApp).submit(&app, 100);

    try std.testing.expect(app.agent().submission.pending != null);
    try std.testing.expectEqualStrings("pending first", app.agent().submission.pending.?.draft.prompt);
    try std.testing.expectEqual(
        input_submit_runtime.PendingPhase.awaiting_frame,
        app.agent().submission.pending.?.phase,
    );
    try std.testing.expect(app.agent().worker.held);
    try std.testing.expectEqual(@as(usize, 0), app.preflight_count);
    try std.testing.expectEqual(@as(usize, 0), app.queue_accept_count);
    try std.testing.expect(app.last_prompt == null);
    try std.testing.expectEqual(@as(usize, 1), app.input_runtime.composer_history.count());
    try std.testing.expectEqual(@as(usize, 0), app.input_runtime.edit_state.input.items.len);
    try std.testing.expect(app.shell.render_requests.hasReason(.transcript));
    try std.testing.expect(app.shell.render_requests.hasReason(.footer));

    input_submit_runtime.SubmitRuntime(FakeSubmitApp).noteCommittedFrame(&app, (&app).agent());
    input_submit_runtime.SubmitRuntime(FakeSubmitApp).collectPendingSubmissionFacts(&app, (&app).agent());

    try std.testing.expectEqual(@as(usize, 1), app.preflight_count);
    try std.testing.expectEqual(
        input_submit_runtime.PendingPhase.queued,
        app.agent().submission.pending.?.phase,
    );
}

test "app_input_runtime submit during a running turn queues without a blocking credential refresh" {
    const alloc = std.testing.allocator;
    var app = FakeSubmitApp{ .alloc = alloc };
    defer app.deinit();
    app.agent().stream.active = true;
    try app.input_runtime.edit_state.input.appendSlice(alloc, "while thinking");
    app.input_runtime.edit_state.cursor = app.input_runtime.edit_state.input.items.len;

    try Runtime(FakeSubmitApp).submit(&app, 100);

    try std.testing.expect(app.agent().submission.pending == null);
    try std.testing.expectEqual(@as(usize, 1), app.preflight_count);
    try std.testing.expectEqual(@as(usize, 0), app.blocking_preflight_count);
    try std.testing.expectEqual(@as(usize, 1), app.queue_accept_count);
    try std.testing.expectEqualStrings("while thinking", app.last_prompt.?);
    try std.testing.expectEqual(@as(usize, 0), app.input_runtime.edit_state.input.items.len);
}

test "app_input_runtime second Enter preserves the newer draft until pending acknowledgement" {
    const alloc = std.testing.allocator;
    var app = FakeSubmitApp{ .alloc = alloc };
    defer app.deinit();
    app.agent().worker.hold_available = true;
    try app.input_runtime.edit_state.input.appendSlice(alloc, "pending first");
    app.input_runtime.edit_state.cursor = app.input_runtime.edit_state.input.items.len;
    try Runtime(FakeSubmitApp).submit(&app, 100);

    try app.input_runtime.edit_state.input.appendSlice(alloc, "newer draft");
    app.input_runtime.edit_state.cursor = app.input_runtime.edit_state.input.items.len;
    try Runtime(FakeSubmitApp).submit(&app, 100);

    try std.testing.expectEqualStrings("pending first", app.agent().submission.pending.?.draft.prompt);
    try std.testing.expectEqualStrings("newer draft", app.input_runtime.edit_state.input.items);
    try std.testing.expectEqual(@as(usize, 0), app.queue_accept_count);
    try std.testing.expectEqual(@as(usize, 1), app.input_runtime.composer_history.count());
    try std.testing.expectEqual(@as(usize, 0), app.preflight_count);
    try std.testing.expectEqual(@as(usize, 0), app.command_count);
    try std.testing.expectEqual(@as(usize, 0), app.capture_count);
    try std.testing.expect(app.agent().worker.held);

    app.input_runtime.inputResetState().clearCurrent(alloc);
    try app.input_runtime.edit_state.input.appendSlice(alloc, "/help");
    app.input_runtime.edit_state.cursor = app.input_runtime.edit_state.input.items.len;
    try Runtime(FakeSubmitApp).submit(&app, 100);

    try std.testing.expectEqualStrings("/help", app.input_runtime.edit_state.input.items);
    try std.testing.expectEqual(@as(usize, 0), app.preflight_count);
    try std.testing.expectEqual(@as(usize, 0), app.command_count);
}

test "app_input_runtime recalls a submitted slash command with history previous" {
    const alloc = std.testing.allocator;
    var app = FakeSubmitApp{ .alloc = alloc };
    defer app.deinit();

    try app.input_runtime.edit_state.input.appendSlice(alloc, "/he");
    app.input_runtime.edit_state.cursor = app.input_runtime.edit_state.input.items.len;

    try Runtime(FakeSubmitApp).submit(&app, 100);

    try std.testing.expectEqual(@as(usize, 1), app.input_runtime.composer_history.count());
    try std.testing.expectEqualStrings(
        "/help",
        app.input_runtime.composer_history.entryText(0).?,
    );

    try input_completion_runtime.CompletionRuntime(FakeSubmitApp).navigatePromptHistory(
        &app,
        (&app).agent(),
        -1,
    );

    try std.testing.expectEqualStrings("/help", app.input_runtime.edit_state.input.items);
}

test "app_input_runtime submit preserves a dismissed slash query" {
    const alloc = std.testing.allocator;
    var app = FakeSubmitApp{ .alloc = alloc };
    defer app.deinit();

    try app.input_runtime.edit_state.input.appendSlice(alloc, "/he");
    app.input_runtime.edit_state.cursor = app.input_runtime.edit_state.input.items.len;
    app.input_runtime.picker.dismissInlinePicker(.slash);

    try Runtime(FakeSubmitApp).submit(&app, 100);

    try std.testing.expect(app.last_command == null);
    try std.testing.expectEqualStrings("/he", app.last_prompt.?);
}

test "app_input_runtime routes an unmatched visible slash query as an unknown command" {
    const alloc = std.testing.allocator;
    var app = FakeSubmitApp{ .alloc = alloc };
    defer app.deinit();

    try app.input_runtime.edit_state.input.appendSlice(alloc, "/foo");
    app.input_runtime.edit_state.cursor = app.input_runtime.edit_state.input.items.len;

    try Runtime(FakeSubmitApp).submit(&app, 100);

    try std.testing.expectEqualStrings("/foo", app.last_command.?);
    try std.testing.expect(app.last_prompt == null);
}

test "app_input_runtime preserves an unmatched slash prompt with arguments" {
    const alloc = std.testing.allocator;
    var app = FakeSubmitApp{ .alloc = alloc };
    defer app.deinit();

    try app.input_runtime.edit_state.input.appendSlice(alloc, "/output quiet");
    app.input_runtime.edit_state.cursor = app.input_runtime.edit_state.input.items.len;

    try Runtime(FakeSubmitApp).submit(&app, 100);

    try std.testing.expectEqualStrings("/output quiet", app.last_prompt.?);
    try std.testing.expect(app.last_command == null);
}

test "app_input_runtime submits a slash selection with wrapped input" {
    const alloc = std.testing.allocator;
    var app = FakeSubmitApp{ .alloc = alloc };
    defer app.deinit();
    app.shell.layout.cols = 8;
    app.shell.layout.content_bottom = 10;

    try app.input_runtime.edit_state.input.appendSlice(alloc, "       /he");
    app.input_runtime.edit_state.cursor = app.input_runtime.edit_state.input.items.len;

    try Runtime(FakeSubmitApp).submit(&app, 100);

    try std.testing.expectEqualStrings("/help", app.last_command.?);
    try std.testing.expect(app.last_prompt == null);
}

test "app_input_runtime clears slash input before command output" {
    const alloc = std.testing.allocator;
    var app = FakeSubmitApp{ .alloc = alloc };
    defer app.deinit();

    try app.input_runtime.edit_state.input.appendSlice(alloc, "/sk");
    app.input_runtime.edit_state.cursor = app.input_runtime.edit_state.input.items.len;

    try Runtime(FakeSubmitApp).submit(&app, 100);

    try std.testing.expectEqualStrings("/skills", app.last_command.?);
    try std.testing.expectEqual(@as(usize, 0), app.input_len_at_command);
    try std.testing.expectEqual(@as(usize, 0), app.input_runtime.edit_state.input.items.len);
}

test "app_input_runtime local commands clear unrelated pending images" {
    const alloc = std.testing.allocator;
    var app = FakeSubmitApp{ .alloc = alloc };
    defer app.deinit();
    try appendOwnedPendingImage(&app, 1, "/tmp/image.png");
    try app.input_runtime.edit_state.input.appendSlice(alloc, "/help");
    app.input_runtime.edit_state.cursor = app.input_runtime.edit_state.input.items.len;

    try Runtime(FakeSubmitApp).submit(&app, 100);

    try std.testing.expectEqualStrings("/help", app.last_command.?);
    try std.testing.expectEqual(@as(usize, 0), app.agent().pending_images.items.len);
}

test "app_input_runtime routes pending image list locally and preserves its placeholder" {
    const alloc = std.testing.allocator;
    var app = FakeSubmitApp{ .alloc = alloc, .prompt_admitted = false };
    defer app.deinit();
    try appendOwnedPendingImage(&app, 1, "/tmp/image.png");
    try app.input_runtime.edit_state.input.appendSlice(alloc, "[Image #1]/images");
    try app.input_runtime.entities.image_tokens.append(alloc, .{
        .id = 1,
        .span = .{ .raw_start = 0, .raw_end = "[Image #1]".len },
    });
    app.input_runtime.edit_state.cursor = app.input_runtime.edit_state.input.items.len;

    try Runtime(FakeSubmitApp).submit(&app, 100);

    const command = app.last_command orelse return error.TestExpectedImageCommand;
    try std.testing.expectEqualStrings("/images", command);
    try std.testing.expectEqual(@as(usize, "[Image #1]".len), app.input_len_at_command);
    try std.testing.expectEqualStrings("[Image #1]", app.input_runtime.edit_state.input.items);
    try std.testing.expectEqual(@as(usize, "[Image #1]".len), app.input_runtime.edit_state.cursor);
    try std.testing.expectEqual(@as(usize, 1), app.agent().pending_images.items.len);
    try std.testing.expectEqual(@as(usize, 0), app.preflight_count);
    try std.testing.expectEqual(@as(usize, 0), app.queue_accept_count);
    try std.testing.expectEqual(@as(usize, 1), app.input_runtime.composer_history.count());
    try std.testing.expectEqualStrings(
        "/images",
        app.input_runtime.composer_history.entryText(0).?,
    );
    try std.testing.expect(app.last_prompt == null);
}

test "app_input_runtime routes image-prefixed slash command with reversed pending image order" {
    const alloc = std.testing.allocator;
    var app = FakeSubmitApp{ .alloc = alloc };
    defer app.deinit();

    try appendOwnedPendingImage(&app, 2, "/tmp/two.png");
    try appendOwnedPendingImage(&app, 1, "/tmp/one.png");
    try app.input_runtime.edit_state.input.appendSlice(alloc, "[Image #2] [Image #1] /images");
    try appendImageTokenForPlaceholderAt(&app, 2, 0);
    try appendImageTokenForPlaceholderAt(&app, 1, "[Image #2] ".len);
    app.input_runtime.edit_state.cursor = app.input_runtime.edit_state.input.items.len;

    try Runtime(FakeSubmitApp).submit(&app, 100);

    try std.testing.expectEqualStrings("/images", app.last_command.?);
    try std.testing.expect(app.last_prompt == null);
    try std.testing.expectEqual(@as(usize, 2), app.agent().pending_images.items[0].id);
    try std.testing.expectEqual(@as(usize, 1), app.agent().pending_images.items[1].id);
}

test "app_input_runtime clears pending image placeholders after image command state clears" {
    const alloc = std.testing.allocator;

    for ([_]bool{ false, true }) |fail_after_clear| {
        var app = FakeSubmitApp{
            .alloc = alloc,
            .prompt_admitted = false,
            .fail_command_after_pending_clear = fail_after_clear,
        };
        defer app.deinit();
        try appendOwnedPendingImage(&app, 1, "/tmp/image.png");
        try app.input_runtime.edit_state.input.appendSlice(alloc, "[Image #1]/images clear");
        try app.input_runtime.entities.image_tokens.append(alloc, .{
            .id = 1,
            .span = .{ .raw_start = 0, .raw_end = "[Image #1]".len },
        });
        app.input_runtime.edit_state.cursor = app.input_runtime.edit_state.input.items.len;

        if (fail_after_clear) {
            try std.testing.expectError(
                error.InjectedCommandFailure,
                Runtime(FakeSubmitApp).submit(&app, 100),
            );
        } else {
            try Runtime(FakeSubmitApp).submit(&app, 100);
        }

        const command = app.last_command orelse return error.TestExpectedImageCommand;
        try std.testing.expectEqualStrings("/images clear", command);
        try std.testing.expectEqual(@as(usize, "[Image #1]".len), app.input_len_at_command);
        try std.testing.expectEqual(@as(usize, 0), app.input_runtime.edit_state.input.items.len);
        try std.testing.expectEqual(@as(usize, 0), app.input_runtime.edit_state.cursor);
        try std.testing.expectEqual(@as(usize, 0), app.agent().pending_images.items.len);
        try std.testing.expectEqual(@as(usize, 0), app.preflight_count);
        try std.testing.expectEqual(@as(usize, 0), app.queue_accept_count);
        try std.testing.expectEqual(
            @as(usize, 1),
            app.input_runtime.composer_history.count(),
        );
        try std.testing.expectEqualStrings(
            "/images clear",
            app.input_runtime.composer_history.entryText(0).?,
        );
        try std.testing.expect(app.last_prompt == null);
    }
}

test "app_input_runtime keeps mixed unknown and non-images attachment suffixes as prompts" {
    const alloc = std.testing.allocator;
    const cases = [_][]const u8{
        "describe [Image #1]/images",
        "[Image #2]/images",
    };

    for (cases) |input| {
        var app = FakeSubmitApp{ .alloc = alloc };
        defer app.deinit();
        try appendOwnedPendingImage(&app, 1, "/tmp/image.png");
        try app.input_runtime.edit_state.input.appendSlice(alloc, input);
        app.input_runtime.edit_state.cursor = app.input_runtime.edit_state.input.items.len;

        try Runtime(FakeSubmitApp).submit(&app, 100);

        try std.testing.expect(app.last_command == null);
        try std.testing.expectEqualStrings(input, app.last_prompt.?);
        try std.testing.expectEqual(@as(usize, 1), app.preflight_count);
        try std.testing.expectEqual(@as(usize, 1), app.queue_accept_count);
    }
}

test "app_input_runtime routes registered commands behind pending images" {
    const alloc = std.testing.allocator;
    var app = FakeSubmitApp{ .alloc = alloc, .prompt_admitted = false };
    defer app.deinit();
    try appendOwnedPendingImage(&app, 1, "/tmp/image.png");
    try app.input_runtime.edit_state.input.appendSlice(alloc, "[Image #1]/help");
    try appendImageTokenForPlaceholderAt(&app, 1, 0);
    app.input_runtime.edit_state.cursor = app.input_runtime.edit_state.input.items.len;

    try Runtime(FakeSubmitApp).submit(&app, 100);

    try std.testing.expectEqualStrings("/help", app.last_command.?);
    try std.testing.expect(app.last_prompt == null);
    try std.testing.expectEqualStrings("[Image #1]", app.input_runtime.edit_state.input.items);
    try std.testing.expectEqual(@as(usize, 1), app.agent().pending_images.items.len);
    try std.testing.expectEqual(@as(usize, 0), app.preflight_count);
    try std.testing.expectEqual(@as(usize, 0), app.queue_accept_count);
}

test "app_input_runtime preserves pending image draft when model selection preflight rejects" {
    const alloc = std.testing.allocator;
    const input = "[Image #1]/model claude";
    var app = FakeSubmitApp{ .alloc = alloc, .prompt_admitted = false };
    defer app.deinit();
    try appendOwnedPendingImage(&app, 1, "/tmp/image.png");
    app.next_image_id_counter = 2;
    try app.input_runtime.edit_state.input.appendSlice(alloc, input);
    try appendImageTokenForPlaceholderAt(&app, 1, 0);
    app.input_runtime.edit_state.cursor = input.len;

    try Runtime(FakeSubmitApp).submit(&app, 100);

    try std.testing.expectEqual(@as(usize, 1), app.preflight_count);
    try std.testing.expect(app.last_command == null);
    try std.testing.expect(app.last_prompt == null);
    try std.testing.expectEqualStrings(input, app.input_runtime.edit_state.input.items);
    try std.testing.expectEqual(input.len, app.input_runtime.edit_state.cursor);
    try std.testing.expectEqual(@as(usize, 1), app.input_runtime.entities.image_tokens.items.len);
    try std.testing.expectEqual(@as(usize, 1), app.agent().pending_images.items.len);
    try std.testing.expectEqual(@as(usize, 1), app.agent().pending_images.items[0].id);
    try std.testing.expectEqualStrings("/tmp/image.png", app.agent().pending_images.items[0].path);
    try std.testing.expectEqual(@as(usize, 2), app.next_image_id_counter);
    try std.testing.expectEqual(@as(usize, 0), app.queue_accept_count);
}

test "app_input_runtime routes image slash commands before inline attachment extraction" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeTestImage(&tmp, "slash-image.png");
    const image_path = try realTmpPath(alloc, &tmp, "slash-image.png");
    defer alloc.free(image_path);

    for ([_][]const u8{ "/image", "/img" }) |command| {
        var app = FakeSubmitApp{ .alloc = alloc, .prompt_admitted = false };
        defer app.deinit();
        const input = try alloc.print("{s} {s}", .{ command, image_path });
        defer alloc.free(input);
        try app.input_runtime.edit_state.input.appendSlice(alloc, input);
        app.input_runtime.edit_state.cursor = app.input_runtime.edit_state.input.items.len;

        try Runtime(FakeSubmitApp).submit(&app, 100);

        const last_command = app.last_command orelse return error.TestExpectedImageCommand;
        try std.testing.expectEqualStrings(input, last_command);
        try std.testing.expectEqual(@as(usize, 0), app.preflight_count);
        try std.testing.expect(app.last_prompt == null);
        try std.testing.expectEqual(@as(usize, 0), app.last_images.len);
    }
}

test "app_input_runtime keeps image-command near misses on the prompt path" {
    const alloc = std.testing.allocator;
    const cases = [_][]const u8{
        "describe [Image #1]/image",
        "[Image #2]/image",
        "[Image #1]/imagex",
        "[Image #1]/imagine a logo",
        "[Image #1] tell me about /image",
    };

    for (cases) |input| {
        var app = FakeSubmitApp{ .alloc = alloc };
        defer app.deinit();
        try appendOwnedPendingImage(&app, 1, "/tmp/first.png");
        try app.input_runtime.edit_state.input.appendSlice(alloc, input);
        app.input_runtime.edit_state.cursor = app.input_runtime.edit_state.input.items.len;

        try Runtime(FakeSubmitApp).submit(&app, 100);

        try std.testing.expect(app.last_command == null);
        try std.testing.expectEqual(@as(usize, 0), app.command_count);
        try std.testing.expectEqualStrings(input, app.last_prompt.?);
        try std.testing.expectEqual(@as(usize, 1), app.preflight_count);
        try std.testing.expectEqual(@as(usize, 1), app.queue_accept_count);
    }
}

test "app_input_runtime keeps a repeated image command local while an image is pending" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeTestImage(&tmp, "second.png");
    const second_path = try realTmpPath(alloc, &tmp, "second.png");
    defer alloc.free(second_path);

    for ([_][]const u8{ "/image", "/img" }) |command| {
        var app = FakeSubmitApp{ .alloc = alloc, .prompt_admitted = false, .queue_admitted = false };
        defer app.deinit();
        try appendOwnedPendingImage(&app, 1, "/tmp/first.png");
        app.next_image_id_counter = 2;
        const input = try alloc.print("[Image #1]{s} {s}", .{ command, second_path });
        defer alloc.free(input);
        try app.input_runtime.edit_state.input.appendSlice(alloc, input);
        try appendImageTokenForPlaceholderAt(&app, 1, 0);
        app.input_runtime.edit_state.cursor = app.input_runtime.edit_state.input.items.len;

        try Runtime(FakeSubmitApp).submit(&app, 100);

        const last_command = app.last_command orelse return error.TestExpectedImageCommand;
        try std.testing.expectEqualStrings(input["[Image #1]".len..], last_command);
        try std.testing.expectEqual(@as(usize, 1), app.command_count);
        try std.testing.expectEqual(@as(usize, 2), app.agent().pending_images.items.len);
        try std.testing.expectEqual(@as(usize, 1), app.agent().pending_images.items[0].id);
        try std.testing.expectEqual(@as(usize, 2), app.agent().pending_images.items[1].id);
        try std.testing.expectEqualStrings(second_path, app.agent().pending_images.items[1].path);
        try std.testing.expectEqualStrings("[Image #1][Image #2]", app.input_runtime.edit_state.input.items);
        try std.testing.expectEqual(@as(usize, 0), app.preflight_count);
        try std.testing.expectEqual(@as(usize, 0), app.queue_accept_count);
        try std.testing.expectEqual(@as(usize, 1), app.input_runtime.composer_history.count());
        try std.testing.expectEqualStrings(
            last_command,
            app.input_runtime.composer_history.entryText(0).?,
        );
        try std.testing.expect(app.last_prompt == null);
        try std.testing.expectEqual(@as(usize, 0), app.last_images.len);
        try std.testing.expectEqual(@as(usize, 0), app.transcript.items.len);
    }
}

test "app_input_runtime attaches three sequential image commands in appearance order" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const names = [_][]const u8{ "one.png", "two.png", "three.png" };
    for (names) |name| try writeTestImage(&tmp, name);

    var app = FakeSubmitApp{ .alloc = alloc, .prompt_admitted = false, .queue_admitted = false };
    defer app.deinit();

    for (names, 1..) |name, expected_id| {
        const path = try realTmpPath(alloc, &tmp, name);
        defer alloc.free(path);
        const suffix = try alloc.print("/image {s}", .{path});
        defer alloc.free(suffix);
        try app.input_runtime.insertionState().insertSlice(alloc, suffix, .preserve);

        try Runtime(FakeSubmitApp).submit(&app, 100);

        try std.testing.expectEqual(expected_id, app.agent().pending_images.items.len);
        try std.testing.expectEqual(expected_id, app.agent().pending_images.items[expected_id - 1].id);
    }

    try std.testing.expectEqualStrings("[Image #1][Image #2][Image #3]", app.input_runtime.edit_state.input.items);
    try std.testing.expectEqual(@as(usize, 3), app.command_count);
    try std.testing.expectEqual(@as(usize, 0), app.preflight_count);
    try std.testing.expectEqual(@as(usize, 0), app.queue_accept_count);
    try std.testing.expect(app.last_prompt == null);
}

test "app_input_runtime submits one prompt carrying every image attached by repeated commands" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeTestImage(&tmp, "second.png");
    const second_path = try realTmpPath(alloc, &tmp, "second.png");
    defer alloc.free(second_path);

    var app = FakeSubmitApp{ .alloc = alloc };
    defer app.deinit();
    try appendOwnedPendingImage(&app, 1, "/tmp/first.png");
    app.next_image_id_counter = 2;
    const attach = try alloc.print("[Image #1]/image {s}", .{second_path});
    defer alloc.free(attach);
    try app.input_runtime.edit_state.input.appendSlice(alloc, attach);
    try appendImageTokenForPlaceholderAt(&app, 1, 0);
    app.input_runtime.edit_state.cursor = app.input_runtime.edit_state.input.items.len;

    try Runtime(FakeSubmitApp).submit(&app, 100);
    try std.testing.expectEqual(@as(usize, 2), app.agent().pending_images.items.len);
    try std.testing.expectEqual(@as(usize, 0), app.queue_accept_count);

    try app.input_runtime.insertionState().insertSlice(alloc, " describe both", .preserve);
    try Runtime(FakeSubmitApp).submit(&app, 100);

    try std.testing.expectEqual(@as(usize, 1), app.queue_accept_count);
    try std.testing.expectEqual(@as(usize, 1), app.preflight_count);
    try std.testing.expectEqualStrings("[Image #1][Image #2] describe both", app.last_prompt.?);
    try std.testing.expectEqual(@as(usize, 2), app.last_images.len);
    try std.testing.expectEqual(@as(usize, 1), app.last_images[0].id);
    try std.testing.expectEqual(@as(usize, 2), app.last_images[1].id);
    try std.testing.expectEqual(@as(usize, 0), app.agent().pending_images.items.len);
    try std.testing.expectEqual(@as(usize, 0), app.input_runtime.edit_state.input.items.len);
}
test "a submit on a subagent's screen opens its turn's work only once the prompt is queued" {
    const alloc = std.testing.allocator;
    const Submit = struct { text: bool, image: bool, credential: bool = true, queue: bool = true };
    const cases = [_]struct { submit: Submit, opened: usize }{
        // Text, or an image with no text, is queued and opens one work.
        .{ .submit = .{ .text = true, .image = false }, .opened = 1 },
        .{ .submit = .{ .text = false, .image = true }, .opened = 1 },
        // A prompt that isn't queued, for want of a credential or because
        // the queue refused it, opens none.
        .{ .submit = .{ .text = true, .image = false, .credential = false }, .opened = 0 },
        .{ .submit = .{ .text = false, .image = true, .credential = false }, .opened = 0 },
        .{ .submit = .{ .text = true, .image = false, .queue = false }, .opened = 0 },
        .{ .submit = .{ .text = false, .image = true, .queue = false }, .opened = 0 },
        // Nothing to send opens none.
        .{ .submit = .{ .text = false, .image = false }, .opened = 0 },
    };
    for (cases) |case| {
        var app = FakeSubmitApp{
            .alloc = alloc,
            .on_subagent_screen = true,
            .prompt_admitted = case.submit.credential,
            .queue_admitted = case.submit.queue,
        };
        defer app.deinit();
        if (case.submit.text) try app.input_runtime.edit_state.input.appendSlice(alloc, "check the parser");
        if (case.submit.image) {
            try appendOwnedPendingImage(&app, 1, "/tmp/only.png");
            app.next_image_id_counter = 2;
        }
        try Runtime(FakeSubmitApp).submit(&app, 100);
        try std.testing.expectEqual(case.opened, app.queue_accept_count);
        try std.testing.expectEqual(case.opened, app.opened_turn_works);
    }

    // On main's screen a queued prompt opens no subagent work.
    var main_screen = FakeSubmitApp{ .alloc = alloc };
    defer main_screen.deinit();
    try main_screen.input_runtime.edit_state.input.appendSlice(alloc, "check the parser");
    try Runtime(FakeSubmitApp).submit(&main_screen, 100);
    try std.testing.expectEqual(@as(usize, 1), main_screen.queue_accept_count);
    try std.testing.expectEqual(@as(usize, 0), main_screen.opened_turn_works);
}

test "app_input_runtime rejected second image keeps the first pending image and its snapshot" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeTestImage(&tmp, "first.png");
    const first_path = try realTmpPath(alloc, &tmp, "first.png");
    defer alloc.free(first_path);
    const snapshot_dir = try realTmpPath(alloc, &tmp, ".");
    defer alloc.free(snapshot_dir);

    var app = FakeSubmitApp{
        .alloc = alloc,
        .prompt_admitted = false,
        .queue_admitted = false,
        .snapshot_dir = snapshot_dir,
    };
    defer app.deinit();
    const attach_first = try alloc.print("/image {s}", .{first_path});
    defer alloc.free(attach_first);
    try app.input_runtime.insertionState().insertSlice(alloc, attach_first, .preserve);
    try Runtime(FakeSubmitApp).submit(&app, 100);
    try std.testing.expectEqual(@as(usize, 1), app.agent().pending_images.items.len);
    const first_snapshot = try alloc.dupe(u8, app.agent().pending_images.items[0].snapshot_path.?);
    defer alloc.free(first_snapshot);

    const missing = try realTmpPath(alloc, &tmp, ".");
    defer alloc.free(missing);
    const attach_missing = try alloc.print("/image {s}/absent.png", .{missing});
    defer alloc.free(attach_missing);
    try app.input_runtime.insertionState().insertSlice(alloc, attach_missing, .preserve);

    try Runtime(FakeSubmitApp).submit(&app, 100);

    try std.testing.expectEqualStrings("images", app.notice_topic.items);
    try std.testing.expectEqualStrings("image file not found", app.notice_body.items);
    try std.testing.expectEqual(types.NoticeTone.@"error", app.notice_tone);
    try std.testing.expectEqual(@as(usize, 1), app.agent().pending_images.items.len);
    try std.testing.expectEqual(@as(usize, 1), app.agent().pending_images.items[0].id);
    try std.testing.expectEqualStrings(first_snapshot, app.agent().pending_images.items[0].snapshot_path.?);
    try std.testing.expectEqualStrings("[Image #1]", app.input_runtime.edit_state.input.items);
    try std.testing.expectEqual(@as(usize, 0), app.preflight_count);
    try std.testing.expectEqual(@as(usize, 0), app.queue_accept_count);
    try std.testing.expect(app.last_prompt == null);

    var probe = try std.Io.Dir.openDirAbsolute(std.testing.io, first_snapshot[0..std.mem.findScalarLast(u8, first_snapshot, '/').?], .{});
    defer probe.close(std.testing.io);
    var snapshot_file = try probe.openFile(std.testing.io, std.Io.Dir.path.basename(first_snapshot), .{});
    snapshot_file.close(std.testing.io);
}

test "app_input_runtime repeated image command releases every allocation on failure" {
    const alloc = testing_allocator.no_resize;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeTestImage(&tmp, "second.png");
    const second_path = try realTmpPath(alloc, &tmp, "second.png");
    defer alloc.free(second_path);
    const input = try alloc.print("[Image #1]/image {s}", .{second_path});
    defer alloc.free(input);

    var counting = std.testing.FailingAllocator.init(alloc, .{});
    try runRepeatedImageCommand(counting.allocator(), input);

    var fail_index: usize = 0;
    while (fail_index < counting.alloc_index) : (fail_index += 1) {
        var failing = std.testing.FailingAllocator.init(alloc, .{ .fail_index = fail_index });
        runRepeatedImageCommand(failing.allocator(), input) catch {};
        try std.testing.expectEqual(failing.allocated_bytes, failing.freed_bytes);
    }
}

fn runRepeatedImageCommand(alloc: std.mem.Allocator, input: []const u8) !void {
    var app = FakeSubmitApp{ .alloc = alloc, .prompt_admitted = false, .queue_admitted = false };
    defer app.deinit();
    try appendOwnedPendingImage(&app, 1, "/tmp/first.png");
    app.next_image_id_counter = 2;
    try app.input_runtime.edit_state.input.appendSlice(alloc, input);
    try appendImageTokenForPlaceholderAt(&app, 1, 0);
    app.input_runtime.edit_state.cursor = app.input_runtime.edit_state.input.items.len;
    try Runtime(FakeSubmitApp).submit(&app, 100);
}

test "app_input_runtime slash command records output without a pre-frame terminal write" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var sink = try tmp.dir.createFile(std.testing.io, "slash-command-frame.log", .{ .read = true });
    defer sink.close(io_mod.getIo());

    var app = FrameSubmitApp{
        .alloc = alloc,
        .shell = .{
            .stdout_file = sink,
            .layout = .{
                .rows = 24,
                .cols = 80,
                .content_bottom = 21,
                .divider_top_row = 22,
                .input_row = 23,
                .divider_bottom_row = 24,
                .hint_row = 22,
            },
        },
    };
    defer app.deinit();

    try app.input_runtime.edit_state.input.appendSlice(alloc, "/help");
    app.input_runtime.edit_state.cursor = app.input_runtime.edit_state.input.items.len;

    try Runtime(FrameSubmitApp).submit(&app, 100);

    try std.testing.expect(app.command_seen);
    try std.testing.expectEqual(@as(usize, 1), app.shell.notebook.entries.items.len);
    try std.testing.expect(std.mem.find(u8, app.shell.notebook.transcript.items, "command result") != null);
    try std.testing.expectEqual(@as(u64, 0), try sink.length(io_mod.getIo()));
}

test "app_input_runtime idle pasted prompt enters the pending acknowledgement frame" {
    const alloc = std.testing.allocator;
    var app = FakeSubmitApp{ .alloc = alloc };
    defer app.deinit();
    app.agent().worker.hold_available = true;

    try app.input_runtime.edit_state.input.appendSlice(alloc, "before [Pasted text #7, 2 lines] after");
    app.input_runtime.edit_state.cursor = app.input_runtime.edit_state.input.items.len;
    try app.input_runtime.entities.pasted_blocks.append(alloc, .{
        .id = 7,
        .text = try alloc.dupe(u8, "alpha\nbeta"),
        .line_count = 2,
        .span = .{
            .raw_start = "before ".len,
            .raw_end = "before [Pasted text #7, 2 lines]".len,
        },
    });

    try Runtime(FakeSubmitApp).submit(&app, 100);

    try std.testing.expect(app.last_command == null);
    try std.testing.expect(app.last_prompt == null);
    try std.testing.expectEqualStrings(
        "before alpha\nbeta after",
        app.agent().submission.pending.?.draft.prompt,
    );
    try std.testing.expectEqual(@as(usize, 0), app.input_runtime.entities.pasted_blocks.items.len);
    try std.testing.expect(app.shell.render_requests.hasReason(.transcript));
    try std.testing.expect(app.shell.render_requests.hasReason(.footer));
    try std.testing.expect(!app.shell.render_requests.blocksFrameCommit());
}

test "app_input_runtime submit rejects oversized registered paste backing" {
    const alloc = std.testing.allocator;
    const placeholder = "[Pasted text #1, 1 line]";
    var app = FakeSubmitApp{ .alloc = alloc };
    defer app.deinit();

    try app.input_runtime.edit_state.input.appendSlice(alloc, placeholder);
    try app.input_runtime.entities.pasted_blocks.append(alloc, .{
        .id = 1,
        .text = try alloc.alloc(u8, FakeSubmitApp.input_byte_limit + 1),
        .line_count = 1,
        .span = .{ .raw_start = 0, .raw_end = placeholder.len },
    });
    @memset(app.input_runtime.entities.pasted_blocks.items[0].text, 'x');
    app.input_runtime.edit_state.cursor = app.input_runtime.edit_state.input.items.len;

    try Runtime(FakeSubmitApp).submit(&app, 100);

    try std.testing.expectEqual(@as(?[]u8, null), app.last_prompt);
    try std.testing.expectEqual(@as(usize, 0), app.preflight_count);
    try std.testing.expectEqualStrings(
        "That edit exceeds the local prompt safety limit and was not applied.",
        app.notice_body.items,
    );
    try std.testing.expectEqualStrings(placeholder, app.input_runtime.edit_state.input.items);
    try std.testing.expectEqual(@as(usize, 1), app.input_runtime.entities.pasted_blocks.items.len);
}

test "app_input_runtime accepted prompt repaints while a turn is active" {
    const alloc = std.testing.allocator;
    var app = FakeSubmitApp{ .alloc = alloc, .main_agent = .{ .stream = .{ .active = true } } };
    defer app.deinit();
    app.agent().worker.hold_available = true;

    try app.input_runtime.edit_state.input.appendSlice(alloc, "queued follow-up");
    app.input_runtime.edit_state.cursor = app.input_runtime.edit_state.input.items.len;

    try Runtime(FakeSubmitApp).submit(&app, 100);

    try std.testing.expectEqualStrings("queued follow-up", app.last_prompt.?);
    try std.testing.expect(app.agent().submission.pending == null);
    try std.testing.expect(app.shell.render_requests.hasReason(.footer));
    try std.testing.expect(!app.shell.render_requests.blocksFrameCommit());
}

test "app_input_runtime completed presentation tail keeps the active queue path unblocked" {
    const alloc = std.testing.allocator;
    var app = FakeSubmitApp{
        .alloc = alloc,
        .pacer = .{ .completed_assistant_presentation_tail = true },
        .main_agent = .{ .stream = .{ .active = true } },
    };
    defer app.deinit();

    try app.input_runtime.edit_state.input.appendSlice(alloc, "paced-tail follow-up");
    app.input_runtime.edit_state.cursor = app.input_runtime.edit_state.input.items.len;

    try Runtime(FakeSubmitApp).submit(&app, 100);

    try std.testing.expectEqualStrings("paced-tail follow-up", app.last_prompt.?);
    try std.testing.expect(app.shell.render_requests.hasReason(.footer));
    try std.testing.expect(!app.shell.render_requests.blocksFrameCommit());
}

test "app_input_runtime pending paced output keeps the active queue path" {
    const alloc = std.testing.allocator;
    var app = FakeSubmitApp{
        .alloc = alloc,
        .pacer = .{ .pending = true },
    };
    defer app.deinit();
    app.agent().worker.hold_available = true;

    try app.input_runtime.edit_state.input.appendSlice(alloc, "paced-output follow-up");
    app.input_runtime.edit_state.cursor = app.input_runtime.edit_state.input.items.len;

    try Runtime(FakeSubmitApp).submit(&app, 100);

    try std.testing.expectEqualStrings("paced-output follow-up", app.last_prompt.?);
    try std.testing.expect(app.agent().submission.pending == null);
    try std.testing.expect(!app.agent().worker.held);
}

test "app_input_runtime full transcript keeps the active queue path" {
    const alloc = std.testing.allocator;
    var app = FakeSubmitApp{ .alloc = alloc };
    defer app.deinit();
    app.agent().worker.hold_available = true;
    app.shell.full_transcript_active = true;

    try app.input_runtime.edit_state.input.appendSlice(alloc, "full-transcript follow-up");
    app.input_runtime.edit_state.cursor = app.input_runtime.edit_state.input.items.len;

    try Runtime(FakeSubmitApp).submit(&app, 100);

    try std.testing.expectEqualStrings("full-transcript follow-up", app.last_prompt.?);
    try std.testing.expect(app.agent().submission.pending == null);
    try std.testing.expect(!app.agent().worker.held);
}

test "app_input_runtime blank submit repaints without a worker event" {
    const alloc = std.testing.allocator;
    var app = FakeSubmitApp{ .alloc = alloc };
    defer app.deinit();

    try app.input_runtime.edit_state.input.appendSlice(alloc, " \t ");
    app.input_runtime.edit_state.cursor = app.input_runtime.edit_state.input.items.len;

    try Runtime(FakeSubmitApp).submit(&app, 100);

    try std.testing.expect(app.last_prompt == null);
    try std.testing.expectEqual(@as(usize, 0), app.input_runtime.edit_state.input.items.len);
    try std.testing.expect(app.shell.render_requests.hasReason(.footer));
}

test "app_input_runtime idle image-only prompt enters the pending acknowledgement frame" {
    const alloc = std.testing.allocator;
    var app = FakeSubmitApp{ .alloc = alloc };
    defer app.deinit();
    app.agent().worker.hold_available = true;
    try appendOwnedPendingImage(&app, 1, "/tmp/image.png");

    try Runtime(FakeSubmitApp).submit(&app, 100);

    try std.testing.expect(app.last_prompt == null);
    try std.testing.expectEqualStrings("", app.agent().submission.pending.?.draft.prompt);
    try std.testing.expectEqual(@as(usize, 1), app.agent().submission.pending.?.draft.images.len);
    try std.testing.expectEqual(@as(usize, 0), app.agent().pending_images.items.len);
    try std.testing.expect(app.shell.render_requests.hasReason(.transcript));
    try std.testing.expect(app.shell.render_requests.hasReason(.footer));
    try std.testing.expect(!app.shell.render_requests.blocksFrameCommit());
}

test "app_input_runtime submit preserves direct prompt boundary whitespace" {
    const alloc = std.testing.allocator;
    const input = "    if True:\n        print(\"x\")\n";
    var app = FakeSubmitApp{ .alloc = alloc };
    defer app.deinit();

    try app.input_runtime.edit_state.input.appendSlice(alloc, input);
    app.input_runtime.edit_state.cursor = input.len;

    try Runtime(FakeSubmitApp).submit(&app, 100);

    try std.testing.expectEqualStrings(input, app.last_prompt.?);
    try std.testing.expectEqual(@as(usize, 1), app.input_runtime.composer_history.count());
    try std.testing.expectEqualStrings(
        input,
        app.input_runtime.composer_history.entryText(0).?,
    );
}

test "app_input_runtime disabled prompt history skips composer recall recording" {
    const alloc = std.testing.allocator;
    var app = FakeSubmitApp{ .alloc = alloc };
    defer app.deinit();

    app.prompt_history.disable();
    try app.input_runtime.edit_state.input.appendSlice(alloc, "disabled prompt");
    app.input_runtime.edit_state.cursor = app.input_runtime.edit_state.input.items.len;

    try Runtime(FakeSubmitApp).submit(&app, 100);

    try std.testing.expectEqualStrings("disabled prompt", app.last_prompt.?);
    try std.testing.expectEqual(@as(usize, 0), app.input_runtime.composer_history.count());

    app.prompt_history.enable();
    try app.input_runtime.edit_state.input.appendSlice(alloc, "enabled prompt");
    app.input_runtime.edit_state.cursor = app.input_runtime.edit_state.input.items.len;

    try Runtime(FakeSubmitApp).submit(&app, 100);

    try std.testing.expectEqualStrings("enabled prompt", app.last_prompt.?);
    try std.testing.expectEqual(@as(usize, 1), app.input_runtime.composer_history.count());
    try std.testing.expectEqualStrings(
        "enabled prompt",
        app.input_runtime.composer_history.entryText(0).?,
    );
}

test "app_input_runtime accepted large paste recalls compact and editable" {
    const alloc = std.testing.allocator;
    const placeholder = "[Pasted text #7, 1 line]";
    const backing = text_utils.repeat("x", paste_blocks.large_paste_char_threshold + 1);
    var app = FakeSubmitApp{ .alloc = alloc };
    defer app.deinit();

    try app.input_runtime.edit_state.input.appendSlice(
        alloc,
        "  " ++ placeholder ++ "  ",
    );
    app.input_runtime.edit_state.cursor = app.input_runtime.edit_state.input.items.len;
    try app.input_runtime.entities.pasted_blocks.append(alloc, .{
        .id = 7,
        .text = try alloc.dupe(u8, backing),
        .line_count = 1,
        .span = .{ .raw_start = 2, .raw_end = 2 + placeholder.len },
    });

    try Runtime(FakeSubmitApp).submit(&app, 100);
    try std.testing.expectEqualStrings("  " ++ backing ++ "  ", app.last_prompt.?);

    try input_completion_runtime.CompletionRuntime(FakeSubmitApp).navigatePromptHistory(
        &app,
        (&app).agent(),
        -1,
    );

    try std.testing.expectEqualStrings(
        "  " ++ placeholder ++ "  ",
        app.input_runtime.edit_state.input.items,
    );
    try std.testing.expectEqual(@as(usize, 1), app.input_runtime.entities.pasted_blocks.items.len);
    try std.testing.expectEqualStrings(
        backing,
        app.input_runtime.entities.pasted_blocks.items[0].text,
    );
    try std.testing.expectEqual(
        composer_insertion.InsertResult.inserted,
        try app.input_runtime.insertionState().insertSliceBounded(
            alloc,
            " edit",
            4096,
            .preserve,
        ),
    );
}

test "app_input_runtime recalled image and skill resubmit with fresh provenance" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeTestImage(&tmp, "history-image.png");
    const image_path = try realTmpPath(alloc, &tmp, "history-image.png");
    defer alloc.free(image_path);
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const snapshot_dir = try std.Io.Dir.path.join(alloc, &.{ root, "snapshots" });
    defer alloc.free(snapshot_dir);

    var app = FakeSubmitApp{
        .alloc = alloc,
        .snapshot_dir = snapshot_dir,
    };
    defer app.deinit();
    const input = try alloc.print("{s} $review", .{image_path});
    defer alloc.free(input);
    try app.input_runtime.edit_state.input.appendSlice(alloc, input);
    app.input_runtime.edit_state.cursor = input.len;
    const skill_start = image_path.len + 1;
    try app.input_runtime.entities.skill_tokens.append(alloc, .{
        .raw_start = skill_start,
        .raw_end = skill_start + "$review".len,
        .name = try alloc.dupe(u8, "review"),
        .path = try alloc.dupe(u8, "/tmp/claude/review/SKILL.md"),
    });

    try Runtime(FakeSubmitApp).submit(&app, 100);
    try std.testing.expectEqualStrings("[Image #1] $review", app.last_prompt.?);
    try std.testing.expectEqual(@as(usize, 1), app.last_images.len);
    try std.testing.expectEqual(@as(usize, 1), app.last_skill_tokens.items.len);

    try input_completion_runtime.CompletionRuntime(FakeSubmitApp).navigatePromptHistory(
        &app,
        (&app).agent(),
        -1,
    );
    try std.testing.expectEqualStrings("[Image #2] $review", app.input_runtime.edit_state.input.items);
    try std.testing.expectEqual(@as(usize, 1), app.agent().pending_images.items.len);
    try std.testing.expectEqual(@as(usize, 2), app.agent().pending_images.items[0].id);
    try std.testing.expectEqual(@as(usize, 1), app.input_runtime.entities.skill_tokens.items.len);
    try std.testing.expectEqualStrings(
        "/tmp/claude/review/SKILL.md",
        app.input_runtime.entities.skill_tokens.items[0].path,
    );
    try std.testing.expectEqual(@as(usize, 3), app.next_image_id_counter);

    try Runtime(FakeSubmitApp).submit(&app, 100);
    try std.testing.expectEqualStrings("[Image #2] $review", app.last_prompt.?);
    try std.testing.expectEqual(@as(usize, 1), app.last_images.len);
    try std.testing.expectEqual(@as(usize, 2), app.last_images[0].id);
    try std.testing.expectEqual(@as(usize, 1), app.last_skill_tokens.items.len);
    try std.testing.expectEqualStrings(
        "/tmp/claude/review/SKILL.md",
        app.last_skill_tokens.items[0].path,
    );

    app.next_image_id_counter = std.math.maxInt(usize);
    try std.testing.expectError(
        error.Overflow,
        input_completion_runtime.CompletionRuntime(FakeSubmitApp).navigatePromptHistory(
            &app,
            (&app).agent(),
            -1,
        ),
    );
    try std.testing.expectEqualStrings("", app.input_runtime.edit_state.input.items);
    try std.testing.expectEqual(@as(usize, 0), app.agent().pending_images.items.len);
    try std.testing.expectEqual(@as(?usize, null), app.input_runtime.composer_history.activeIndex());
    try std.testing.expect(app.input_runtime.composer_history.draftView() == null);
    try std.testing.expectEqual(
        std.math.maxInt(usize),
        app.next_image_id_counter,
    );
}

test "app_input_runtime recalls image after post-ack finalization failure" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeTestImage(&tmp, "failed-image.png");
    const image_path = try realTmpPath(alloc, &tmp, "failed-image.png");
    defer alloc.free(image_path);
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const snapshot_dir = try std.Io.Dir.path.join(alloc, &.{ root, "snapshots" });
    defer alloc.free(snapshot_dir);

    var app = FakeSubmitApp{
        .alloc = alloc,
        .snapshot_dir = snapshot_dir,
        .fail_pending_finalization = true,
    };
    defer app.deinit();
    app.agent().worker.hold_available = true;
    try app.input_runtime.edit_state.input.appendSlice(alloc, image_path);
    app.input_runtime.edit_state.cursor = image_path.len;

    try Runtime(FakeSubmitApp).submit(&app, 100);
    try std.testing.expect(app.agent().submission.pending != null);
    try std.testing.expectEqual(@as(usize, 1), app.input_runtime.composer_history.count());

    input_submit_runtime.SubmitRuntime(FakeSubmitApp).noteCommittedFrame(&app, (&app).agent());
    input_submit_runtime.SubmitRuntime(FakeSubmitApp).collectPendingSubmissionFacts(&app, (&app).agent());

    try std.testing.expect(app.agent().submission.pending == null);
    try std.testing.expectEqual(@as(usize, 1), app.notice_count);
    try input_completion_runtime.CompletionRuntime(FakeSubmitApp).navigatePromptHistory(
        &app,
        (&app).agent(),
        -1,
    );
    try std.testing.expectEqualStrings("[Image #2]", app.input_runtime.edit_state.input.items);
    try std.testing.expectEqual(@as(usize, 1), app.agent().pending_images.items.len);
    try std.testing.expectEqual(@as(usize, 2), app.agent().pending_images.items[0].id);
    try std.testing.expectEqual(@as(usize, 2), try countTestSnapshotFiles(snapshot_dir));

    app.clearPendingImages(app.agent());
    try std.testing.expectEqual(@as(usize, 1), try countTestSnapshotFiles(snapshot_dir));
    app.input_runtime.composer_history.clear(alloc);
    try std.testing.expectEqual(@as(usize, 0), try countTestSnapshotFiles(snapshot_dir));
}

test "app_input_runtime terminal pending cleanup preserves image history" {
    const alloc = std.testing.allocator;
    const PendingRuntime = input_submit_runtime.SubmitRuntime(FakeSubmitApp);
    const cases = [_]struct {
        name: []const u8,
        queued: bool,
        session_transition: bool,
    }{
        .{ .name = "ctrl-c-awaiting.png", .queued = false, .session_transition = false },
        .{ .name = "ctrl-c-queued.png", .queued = true, .session_transition = false },
        .{ .name = "reset-awaiting.png", .queued = false, .session_transition = true },
        .{ .name = "reset-queued.png", .queued = true, .session_transition = true },
    };

    for (cases) |case| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        try writeTestImage(&tmp, case.name);
        const image_path = try realTmpPath(alloc, &tmp, case.name);
        defer alloc.free(image_path);
        const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
        defer alloc.free(root);
        const snapshot_dir = try std.Io.Dir.path.join(alloc, &.{ root, "snapshots" });
        defer alloc.free(snapshot_dir);

        var app = FakeSubmitApp{ .alloc = alloc, .snapshot_dir = snapshot_dir };
        defer app.deinit();
        app.agent().worker.hold_available = true;
        try app.input_runtime.edit_state.input.appendSlice(alloc, image_path);
        app.input_runtime.edit_state.cursor = image_path.len;
        try Runtime(FakeSubmitApp).submit(&app, 100);
        if (case.queued) {
            PendingRuntime.noteCommittedFrame(&app, (&app).agent());
            PendingRuntime.collectPendingSubmissionFacts(&app, (&app).agent());
            try std.testing.expectEqual(
                input_submit_runtime.PendingPhase.queued,
                app.agent().submission.pending.?.phase,
            );
        }

        if (case.session_transition) {
            PendingRuntime.clearPendingSubmissionForSessionTransition(&app, (&app).agent());
            app.input_runtime.inputResetState().resetForSession(alloc);
        } else {
            try std.testing.expect(PendingRuntime.cancelPendingSubmission(&app, (&app).agent()));
        }

        try std.testing.expect(app.agent().submission.pending == null);
        try std.testing.expectEqual(@as(usize, 1), try countTestSnapshotFiles(snapshot_dir));
        try input_completion_runtime.CompletionRuntime(FakeSubmitApp).navigatePromptHistory(
            &app,
            (&app).agent(),
            -1,
        );
        try std.testing.expectEqualStrings("[Image #2]", app.input_runtime.edit_state.input.items);
        try std.testing.expectEqual(@as(usize, 2), try countTestSnapshotFiles(snapshot_dir));

        app.clearPendingImages(app.agent());
        try std.testing.expectEqual(@as(usize, 1), try countTestSnapshotFiles(snapshot_dir));
        app.input_runtime.composer_history.clear(alloc);
        try std.testing.expectEqual(@as(usize, 0), try countTestSnapshotFiles(snapshot_dir));
    }
}

test "app_input_runtime missing auth preserves the complete composer before prompt admission" {
    const alloc = std.testing.allocator;
    var app = FakeSubmitApp{ .alloc = alloc, .prompt_admitted = false };
    defer app.deinit();

    try app.input_runtime.edit_state.input.appendSlice(
        alloc,
        "before [Pasted text #7, 1 line] $review [Image #1]",
    );
    app.input_runtime.edit_state.cursor = "before ".len;
    try app.input_runtime.entities.pasted_blocks.append(alloc, .{
        .id = 7,
        .text = try alloc.dupe(u8, "pasted"),
        .line_count = 1,
        .span = .{
            .raw_start = "before ".len,
            .raw_end = "before [Pasted text #7, 1 line]".len,
        },
    });
    try app.input_runtime.entities.skill_tokens.append(alloc, .{
        .raw_start = "before [Pasted text #7, 1 line] ".len,
        .raw_end = "before [Pasted text #7, 1 line] $review".len,
        .name = try alloc.dupe(u8, "review"),
        .path = try alloc.dupe(u8, "/tmp/review/SKILL.md"),
    });
    try appendOwnedPendingImage(&app, 1, "/tmp/image.png");
    try app.input_runtime.entities.image_tokens.append(alloc, .{
        .id = 1,
        .span = .{
            .raw_start = "before [Pasted text #7, 1 line] $review ".len,
            .raw_end = "before [Pasted text #7, 1 line] $review [Image #1]".len,
        },
    });

    try Runtime(FakeSubmitApp).submit(&app, 100);

    try std.testing.expectEqual(@as(usize, 1), app.preflight_count);
    try std.testing.expectEqualStrings(
        "before [Pasted text #7, 1 line] $review [Image #1]",
        app.input_runtime.edit_state.input.items,
    );
    try std.testing.expectEqual(@as(usize, "before ".len), app.input_runtime.edit_state.cursor);
    try std.testing.expectEqual(@as(usize, 1), app.input_runtime.entities.pasted_blocks.items.len);
    try std.testing.expectEqual(@as(usize, 1), app.input_runtime.entities.skill_tokens.items.len);
    try std.testing.expectEqual(@as(usize, 1), app.agent().pending_images.items.len);
    try std.testing.expectEqual(@as(usize, 0), app.input_runtime.composer_history.count());
    try std.testing.expect(app.last_prompt == null);
}

test "app_input_runtime preflight rejection removes captured inline snapshot" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeTestImage(&tmp, "preflight.png");
    const image_path = try realTmpPath(alloc, &tmp, "preflight.png");
    defer alloc.free(image_path);
    const root = try realTmpPath(alloc, &tmp, ".");
    defer alloc.free(root);
    const snapshot_dir = try std.Io.Dir.path.join(alloc, &.{ root, "snapshots" });
    defer alloc.free(snapshot_dir);

    var app = FakeSubmitApp{
        .alloc = alloc,
        .prompt_admitted = false,
        .snapshot_dir = snapshot_dir,
    };
    defer app.deinit();
    try app.input_runtime.edit_state.input.appendSlice(alloc, image_path);
    app.input_runtime.edit_state.cursor = image_path.len;

    try Runtime(FakeSubmitApp).submit(&app, 100);

    try std.testing.expectEqualStrings(image_path, app.input_runtime.edit_state.input.items);
    try std.testing.expectEqual(@as(usize, 0), app.agent().pending_images.items.len);
    try std.testing.expectEqual(@as(usize, 0), try countTestSnapshotFiles(snapshot_dir));
}

test "app_input_runtime gates direct model selection but not bare model browse" {
    const alloc = std.testing.allocator;
    const cases = [_]struct {
        input: []const u8,
        preflight_count: usize,
        command: ?[]const u8,
        remaining_input: []const u8,
    }{
        .{ .input = "/model", .preflight_count = 0, .command = "/model", .remaining_input = "" },
        .{ .input = "/model claude", .preflight_count = 1, .command = null, .remaining_input = "/model claude" },
    };

    for (cases) |case| {
        var app = FakeSubmitApp{ .alloc = alloc, .prompt_admitted = false };
        defer app.deinit();
        try app.input_runtime.edit_state.input.appendSlice(alloc, case.input);
        app.input_runtime.edit_state.cursor = case.input.len;

        try Runtime(FakeSubmitApp).submit(&app, 100);

        try std.testing.expectEqual(case.preflight_count, app.preflight_count);
        try std.testing.expectEqualStrings(case.remaining_input, app.input_runtime.edit_state.input.items);
        if (case.command) |command| {
            try std.testing.expectEqualStrings(command, app.last_command.?);
        } else {
            try std.testing.expect(app.last_command == null);
        }
    }
}

test "app_input_runtime keeps bare model status local without auth" {
    const alloc = std.testing.allocator;
    var app = FakeSubmitApp{ .alloc = alloc, .prompt_admitted = false };
    defer app.deinit();
    try app.input_runtime.edit_state.input.appendSlice(alloc, "/model");
    app.input_runtime.edit_state.cursor = app.input_runtime.edit_state.input.items.len;

    try Runtime(FakeSubmitApp).submit(&app, 100);

    try std.testing.expectEqual(@as(usize, 0), app.preflight_count);
    try std.testing.expectEqualStrings("/model", app.last_command.?);
}

test "app_input_runtime queue rejection preserves complete composer state" {
    const alloc = std.testing.allocator;
    var app = FakeSubmitApp{ .alloc = alloc, .queue_admitted = false };
    defer app.deinit();
    const input = "before [Pasted text #7, 1 line] $review [Image #1]";
    try app.input_runtime.edit_state.input.appendSlice(alloc, input);
    app.input_runtime.edit_state.cursor = "before ".len;
    try app.input_runtime.entities.pasted_blocks.append(alloc, .{
        .id = 7,
        .text = try alloc.dupe(u8, "pasted"),
        .line_count = 1,
        .span = .{
            .raw_start = "before ".len,
            .raw_end = "before [Pasted text #7, 1 line]".len,
        },
    });
    try app.input_runtime.entities.skill_tokens.append(alloc, .{
        .raw_start = "before [Pasted text #7, 1 line] ".len,
        .raw_end = "before [Pasted text #7, 1 line] $review".len,
        .name = try alloc.dupe(u8, "review"),
        .path = try alloc.dupe(u8, "/tmp/review/SKILL.md"),
    });
    try appendOwnedPendingImage(&app, 1, "/tmp/image.png");
    try app.input_runtime.entities.image_tokens.append(alloc, .{
        .id = 1,
        .span = .{
            .raw_start = "before [Pasted text #7, 1 line] $review ".len,
            .raw_end = "before [Pasted text #7, 1 line] $review [Image #1]".len,
        },
    });

    try Runtime(FakeSubmitApp).submit(&app, 100);

    try std.testing.expectEqual(@as(usize, 1), app.preflight_count);
    try std.testing.expectEqualStrings(input, app.input_runtime.edit_state.input.items);
    try std.testing.expectEqual(@as(usize, "before ".len), app.input_runtime.edit_state.cursor);
    try std.testing.expectEqual(@as(usize, 1), app.input_runtime.entities.pasted_blocks.items.len);
    try std.testing.expectEqualStrings("pasted", app.input_runtime.entities.pasted_blocks.items[0].text);
    try std.testing.expectEqual(@as(usize, 1), app.input_runtime.entities.skill_tokens.items.len);
    try std.testing.expectEqualStrings("review", app.input_runtime.entities.skill_tokens.items[0].name);
    try std.testing.expectEqual(@as(usize, 1), app.agent().pending_images.items.len);
    try std.testing.expectEqualStrings("/tmp/image.png", app.agent().pending_images.items[0].path);
    try std.testing.expectEqual(@as(usize, 0), app.input_runtime.composer_history.count());
    try std.testing.expect(app.last_prompt == null);
    try std.testing.expect(!app.shell.render_requests.hasReason(.footer));
}

test "app_input_runtime queue rejection removes captured inline snapshot" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeTestImage(&tmp, "rejected.png");
    const image_path = try realTmpPath(alloc, &tmp, "rejected.png");
    defer alloc.free(image_path);
    const root = try realTmpPath(alloc, &tmp, ".");
    defer alloc.free(root);
    const snapshot_dir = try std.Io.Dir.path.join(alloc, &.{ root, "snapshots" });
    defer alloc.free(snapshot_dir);

    var app = FakeSubmitApp{
        .alloc = alloc,
        .queue_admitted = false,
        .snapshot_dir = snapshot_dir,
    };
    defer app.deinit();
    try app.input_runtime.edit_state.input.appendSlice(alloc, image_path);
    app.input_runtime.edit_state.cursor = image_path.len;

    try Runtime(FakeSubmitApp).submit(&app, 100);

    try std.testing.expectEqualStrings(image_path, app.input_runtime.edit_state.input.items);
    try std.testing.expectEqual(@as(usize, 0), app.agent().pending_images.items.len);
    try std.testing.expectEqual(@as(usize, 0), try countTestSnapshotFiles(snapshot_dir));
}

fn checkAcceptedPromptCleanupAcrossAllocationFailures(failing: *std.testing.FailingAllocator) !void {
    const alloc = failing.allocator();
    var app = FakeSubmitApp{ .alloc = alloc };
    defer app.deinit();
    try app.input_runtime.edit_state.input.appendSlice(alloc, "accepted prompt");
    app.input_runtime.edit_state.cursor = "accepted prompt".len;

    Runtime(FakeSubmitApp).submit(&app, 100) catch |err| {
        if (app.queue_accept_count > 0) return error.AcceptedPromptReturnedError;
        return err;
    };

    if (app.queue_accept_count > 0) {
        try std.testing.expectEqual(@as(usize, 0), app.input_runtime.edit_state.input.items.len);
        try std.testing.expectEqual(@as(usize, 0), app.agent().pending_images.items.len);
    }
}

test "app_input_runtime accepted prompt cleanup survives allocation failures" {
    var probe = std.testing.FailingAllocator.init(testing_allocator.no_resize, .{});
    try checkAcceptedPromptCleanupAcrossAllocationFailures(&probe);
    const allocation_count = probe.alloc_index;
    try std.testing.expectEqual(probe.allocated_bytes, probe.freed_bytes);

    for (0..allocation_count) |fail_index| {
        var failing = std.testing.FailingAllocator.init(
            testing_allocator.no_resize,
            .{ .fail_index = fail_index },
        );
        checkAcceptedPromptCleanupAcrossAllocationFailures(&failing) catch |err| {
            try std.testing.expectEqual(error.OutOfMemory, err);
        };
        try std.testing.expectEqual(failing.allocated_bytes, failing.freed_bytes);
    }
}

test "app_input_runtime inline image edits compose stable collision and history spans" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeTestImage(&tmp, "first.png");
    try writeTestImage(&tmp, "second.png");
    const root = try realTmpPath(alloc, &tmp, ".");
    defer alloc.free(root);
    const cases = [_]struct { input: []const u8, expected: []const u8, first_id: usize, image_count: usize }{
        .{
            .input = " \t[Pasted text #7, 2 lines]\n@./first.png,\n[Image #8]\t$review @./second.png  \r\n",
            .expected = " \talpha\n  beta\n[Image #9],\n[Image #8]\t$review [Image #10]  \r\n",
            .first_id = 9,
            .image_count = 3,
        },
        .{
            .input = " \t[Pasted text #7, 2 lines]\n[Image #9] @./first.png,\n[Image #8]\t$review  \r\n",
            .expected = " \talpha\n  beta\n[Image #9] [Image #10],\n[Image #8]\t$review  \r\n",
            .first_id = 10,
            .image_count = 2,
        },
    };
    for (cases) |case| {
        var app = FakeSubmitApp{ .alloc = alloc, .workspace_root = root, .next_image_id_counter = 9 };
        defer app.deinit();
        try app.input_runtime.edit_state.input.appendSlice(alloc, case.input);
        app.input_runtime.edit_state.cursor = case.input.len;
        try app.input_runtime.entities.pasted_blocks.append(alloc, .{
            .id = 7,
            .text = try alloc.dupe(u8, "alpha\n  beta"),
            .line_count = 2,
            .span = .{ .raw_start = 2, .raw_end = 2 + "[Pasted text #7, 2 lines]".len },
        });
        try appendOwnedPendingImage(&app, 8, "/tmp/existing.png");
        try appendImageTokenForPlaceholderAt(&app, 8, std.mem.find(u8, case.input, "[Image #8]").?);
        const skill_start = std.mem.find(u8, case.input, "$review").?;
        try app.input_runtime.entities.skill_tokens.append(alloc, .{
            .raw_start = skill_start,
            .raw_end = skill_start + "$review".len,
            .name = try alloc.dupe(u8, "review"),
            .path = try alloc.dupe(u8, "/tmp/review/SKILL.md"),
        });
        try Runtime(FakeSubmitApp).submit(&app, 100);
        try std.testing.expectEqualStrings(case.expected, app.last_prompt.?);
        try std.testing.expectEqual(case.image_count, app.last_images.len);
        try std.testing.expectEqual(case.first_id, app.last_images[0].id);
        try std.testing.expectEqual(@as(usize, 8), app.last_images[1].id);
        if (case.image_count == 3) try std.testing.expectEqual(@as(usize, 10), app.last_images[2].id);
        try std.testing.expectEqual(@as(usize, 11), app.next_image_id_counter);
        try std.testing.expectEqual(@as(usize, 1), app.last_skill_tokens.items.len);
        const skill = app.last_skill_tokens.items[0];
        try std.testing.expectEqualStrings("$review", app.last_prompt.?[skill.raw_start..skill.raw_end]);
        const history = app.input_runtime.composer_history.viewEntry(0).?;
        try std.testing.expectEqualStrings(case.expected, history.text);
        try std.testing.expectEqual(case.image_count, history.image_tokens.len);
        for (history.image_tokens) |token| {
            const parsed = image_attachments.matchImagePlaceholder(history.text, token.span.raw_start).?;
            try std.testing.expectEqual(token.id, parsed.id);
            try std.testing.expectEqual(token.span.raw_end, token.span.raw_start + parsed.length);
        }
        const stored_skill = history.skill_tokens[0];
        try std.testing.expectEqualStrings("$review", history.text[stored_skill.raw_start..stored_skill.raw_end]);
    }
}

test "app_input_runtime inline image edits retain draft IDs and snapshots on failed admission" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeTestImage(&tmp, "existing.png");
    try writeTestImage(&tmp, "first.png");
    try writeTestImage(&tmp, "second.png");
    const root = try realTmpPath(alloc, &tmp, ".");
    defer alloc.free(root);
    const existing = try realTmpPath(alloc, &tmp, "existing.png");
    defer alloc.free(existing);
    const snapshot_dir = try std.Io.Dir.path.join(alloc, &.{ root, "snapshots" });
    defer alloc.free(snapshot_dir);
    const input = " \t[Image #8]\n@./first.png @./second.png  \r\n";
    const cases = [_]struct { capture_error: ?anyerror = null, queue_admitted: bool = true, enqueue_failure: bool = false, first_id: usize = 9, expected_error: ?anyerror = null }{
        .{ .capture_error = error.Cancelled, .expected_error = error.Cancelled },
        .{ .capture_error = error.OutOfMemory, .expected_error = error.OutOfMemory },
        .{ .capture_error = error.ImageTooLarge },
        .{ .queue_admitted = false },
        .{ .enqueue_failure = true, .expected_error = error.InjectedEnqueueFailure },
        .{ .first_id = 8, .expected_error = error.DuplicateImageId },
        .{ .first_id = std.math.maxInt(usize), .expected_error = error.ImageIdOverflow },
    };
    for (cases) |case| {
        var app = FakeSubmitApp{
            .alloc = alloc,
            .workspace_root = root,
            .snapshot_dir = snapshot_dir,
            .next_image_id_counter = case.first_id,
            .capture_error_id = if (case.capture_error != null) 10 else null,
            .capture_error = case.capture_error,
            .queue_admitted = case.queue_admitted,
            .fail_enqueue_after_snapshot = case.enqueue_failure,
        };
        defer app.deinit();
        try appendOwnedPendingImage(&app, 8, existing);
        try image_attachments.captureImageSnapshot(alloc, &app.agent().pending_images.items[0], snapshot_dir);
        const digest = try alloc.dupe(u8, app.agent().pending_images.items[0].snapshot_sha256.?);
        defer alloc.free(digest);
        try app.input_runtime.edit_state.input.appendSlice(alloc, input);
        app.input_runtime.edit_state.cursor = input.len;
        try appendImageTokenForPlaceholderAt(&app, 8, 2);
        const result = Runtime(FakeSubmitApp).submit(&app, 100);
        if (case.expected_error) |err| try std.testing.expectError(err, result) else try result;
        try std.testing.expectEqualStrings(input, app.input_runtime.edit_state.input.items);
        try std.testing.expectEqual(input.len, app.input_runtime.edit_state.cursor);
        try std.testing.expectEqual(case.first_id, app.next_image_id_counter);
        try std.testing.expectEqual(@as(usize, 1), app.agent().pending_images.items.len);
        try std.testing.expectEqual(@as(usize, 8), app.agent().pending_images.items[0].id);
        try std.testing.expectEqualStrings(digest, app.agent().pending_images.items[0].snapshot_sha256.?);
        try std.testing.expectEqual(@as(usize, 1), try countTestSnapshotFiles(snapshot_dir));
        try std.testing.expectEqual(@as(usize, 1), app.input_runtime.entities.image_tokens.items.len);
        try std.testing.expectEqual(@as(usize, 0), app.input_runtime.composer_history.count());
        try std.testing.expectEqual(@as(usize, 0), app.queue_accept_count);
        try std.testing.expect(app.last_prompt == null);
    }
}

fn check_inline_image_edit_allocation_failure(failing: *std.testing.FailingAllocator, root: []const u8, snapshot_dir: []const u8) !void {
    const alloc = failing.allocator();
    const input = " \t[Image #8]\n@./first.png $review  \r\n";
    var app = FakeSubmitApp{
        .alloc = alloc,
        .workspace_root = root,
        .snapshot_dir = snapshot_dir,
        .next_image_id_counter = 9,
        .queue_admitted = false,
    };
    defer app.deinit();
    try app.input_runtime.edit_state.input.appendSlice(alloc, input);
    app.input_runtime.edit_state.cursor = input.len;
    try appendOwnedPendingImage(&app, 8, "/tmp/retained.png");
    try appendImageTokenForPlaceholderAt(&app, 8, 2);
    const skill_start = std.mem.find(u8, input, "$review").?;
    try app.input_runtime.entities.skill_tokens.ensureUnusedCapacity(alloc, 1);
    const name = try alloc.dupe(u8, "review");
    const path = alloc.dupe(u8, "/tmp/review/SKILL.md") catch |err| {
        alloc.free(name);
        return err;
    };
    app.input_runtime.entities.skill_tokens.appendAssumeCapacity(.{ .raw_start = skill_start, .raw_end = skill_start + "$review".len, .name = name, .path = path });
    const result = Runtime(FakeSubmitApp).submit(&app, 100);
    try std.testing.expectEqualStrings(input, app.input_runtime.edit_state.input.items);
    try std.testing.expectEqual(input.len, app.input_runtime.edit_state.cursor);
    try std.testing.expectEqual(@as(usize, 9), app.next_image_id_counter);
    try std.testing.expectEqual(@as(usize, 1), app.agent().pending_images.items.len);
    try std.testing.expectEqual(@as(usize, 8), app.agent().pending_images.items[0].id);
    try std.testing.expectEqual(@as(usize, 1), app.input_runtime.entities.image_tokens.items.len);
    try std.testing.expectEqual(@as(usize, 1), app.input_runtime.entities.skill_tokens.items.len);
    try std.testing.expectEqual(skill_start, app.input_runtime.entities.skill_tokens.items[0].raw_start);
    try std.testing.expectEqual(@as(usize, 0), app.input_runtime.composer_history.count());
    try std.testing.expectEqual(@as(usize, 0), app.queue_accept_count);
    try std.testing.expectEqual(@as(usize, 0), try countTestSnapshotFiles(snapshot_dir));
    try result;
}

test "app_input_runtime inline image edits roll back across allocation failures" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeTestImage(&tmp, "first.png");
    const root = try realTmpPath(std.testing.allocator, &tmp, ".");
    defer std.testing.allocator.free(root);
    const snapshot_dir = try std.Io.Dir.path.join(std.testing.allocator, &.{ root, "snapshots" });
    defer std.testing.allocator.free(snapshot_dir);
    var probe = std.testing.FailingAllocator.init(testing_allocator.no_resize, .{});
    try check_inline_image_edit_allocation_failure(&probe, root, snapshot_dir);
    try std.testing.expectEqual(probe.allocated_bytes, probe.freed_bytes);
    for (0..probe.alloc_index) |index| {
        var failing = std.testing.FailingAllocator.init(testing_allocator.no_resize, .{ .fail_index = index });
        check_inline_image_edit_allocation_failure(&failing, root, snapshot_dir) catch |err| {
            try std.testing.expectEqual(error.OutOfMemory, err);
        };
        try std.testing.expectEqual(failing.allocated_bytes, failing.freed_bytes);
        try std.testing.expectEqual(@as(usize, 0), try countTestSnapshotFiles(snapshot_dir));
    }
}

test "app_input_runtime submit projects selected skill spans onto transformed prompt text" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeTestImage(&tmp, "selected-skill.png");

    const image_path = try realTmpPath(alloc, &tmp, "selected-skill.png");
    defer alloc.free(image_path);

    var app = FakeSubmitApp{ .alloc = alloc };
    defer app.deinit();

    try app.input_runtime.entities.pasted_blocks.append(alloc, .{
        .id = 7,
        .text = try alloc.dupe(u8, "pasted"),
        .line_count = 1,
        .span = .{
            .raw_start = "  ".len,
            .raw_end = "  [Pasted text #7, 1 line]".len,
        },
    });

    const prefix = try alloc.print(
        "  [Pasted text #7, 1 line] {s}, ",
        .{image_path},
    );
    defer alloc.free(prefix);
    try app.input_runtime.edit_state.input.appendSlice(alloc, prefix);
    try app.input_runtime.edit_state.input.appendSlice(alloc, "$review");
    app.input_runtime.edit_state.cursor = app.input_runtime.edit_state.input.items.len;
    try app.input_runtime.entities.skill_tokens.append(alloc, .{
        .raw_start = prefix.len,
        .raw_end = prefix.len + "$review".len,
        .name = try alloc.dupe(u8, "review"),
        .path = try alloc.dupe(u8, "/tmp/.codex/skills/review/SKILL.md"),
    });

    try Runtime(FakeSubmitApp).submit(&app, 100);

    try std.testing.expectEqualStrings("  pasted [Image #1], $review", app.last_prompt.?);
    try std.testing.expectEqual(@as(usize, 1), app.last_images.len);
    try std.testing.expectEqualStrings(image_path, app.last_images[0].path);
    try std.testing.expectEqual(@as(usize, 1), app.last_skill_tokens.items.len);
    try std.testing.expectEqualStrings("review", app.last_skill_tokens.items[0].name);
    try std.testing.expectEqualStrings("/tmp/.codex/skills/review/SKILL.md", app.last_skill_tokens.items[0].path);
    try std.testing.expectEqual(@as(usize, "  pasted [Image #1], ".len), app.last_skill_tokens.items[0].raw_start);
    try std.testing.expectEqual(@as(usize, "  pasted [Image #1], $review".len), app.last_skill_tokens.items[0].raw_end);
}

test "app_input_runtime submit preserves side whitespace around semantic entities" {
    const alloc = std.testing.allocator;
    const input = "  [Image #1] $review\n";
    var app = FakeSubmitApp{ .alloc = alloc };
    defer app.deinit();
    try appendOwnedPendingImage(&app, 1, "/tmp/image.png");
    try app.input_runtime.edit_state.input.appendSlice(alloc, input);
    try appendImageTokenForPlaceholderAt(&app, 1, "  ".len);
    const skill_start = "  [Image #1] ".len;
    try app.input_runtime.entities.skill_tokens.append(alloc, .{
        .raw_start = skill_start,
        .raw_end = skill_start + "$review".len,
        .name = try alloc.dupe(u8, "review"),
        .path = try alloc.dupe(u8, "/tmp/review/SKILL.md"),
    });
    app.input_runtime.edit_state.cursor = input.len;

    try Runtime(FakeSubmitApp).submit(&app, 100);

    try std.testing.expectEqualStrings(input, app.last_prompt.?);
    try std.testing.expectEqual(@as(usize, 1), app.last_images.len);
    try std.testing.expectEqual(@as(usize, 1), app.last_skill_tokens.items.len);
    try std.testing.expectEqual(skill_start, app.last_skill_tokens.items[0].raw_start);
    try std.testing.expectEqual(
        skill_start + "$review".len,
        app.last_skill_tokens.items[0].raw_end,
    );
}

test "app_input_runtime submit keeps pasted dollar text separate from selected skill span" {
    const alloc = std.testing.allocator;
    var app = FakeSubmitApp{ .alloc = alloc };
    defer app.deinit();

    try app.input_runtime.entities.pasted_blocks.append(alloc, .{
        .id = 7,
        .text = try alloc.dupe(u8, "raw $review inside"),
        .line_count = 1,
        .span = .{
            .raw_start = 0,
            .raw_end = "[Pasted text #7, 1 line]".len,
        },
    });

    const prefix = "[Pasted text #7, 1 line] ";
    try app.input_runtime.edit_state.input.appendSlice(alloc, prefix);
    try app.input_runtime.edit_state.input.appendSlice(alloc, "$review");
    app.input_runtime.edit_state.cursor = app.input_runtime.edit_state.input.items.len;
    try app.input_runtime.entities.skill_tokens.append(alloc, .{
        .raw_start = prefix.len,
        .raw_end = prefix.len + "$review".len,
        .name = try alloc.dupe(u8, "review"),
        .path = try alloc.dupe(u8, "/tmp/.codex/skills/review/SKILL.md"),
    });

    try Runtime(FakeSubmitApp).submit(&app, 100);

    try std.testing.expectEqualStrings("raw $review inside $review", app.last_prompt.?);
    try std.testing.expectEqual(@as(usize, 1), app.last_skill_tokens.items.len);
    try std.testing.expectEqual(@as(usize, "raw $review inside ".len), app.last_skill_tokens.items[0].raw_start);
    try std.testing.expectEqual(@as(usize, "raw $review inside $review".len), app.last_skill_tokens.items[0].raw_end);
}

test "app_input_runtime submit keeps selected skill on its exact marker after image renumbering" {
    const alloc = std.testing.allocator;
    var app = FakeSubmitApp{ .alloc = alloc };
    defer app.deinit();

    const image_ids = [_]usize{ 10, 11, 12, 13 };
    const placeholders = [_][]const u8{
        "[Image #10]",
        "[Image #11]",
        "[Image #12]",
        "[Image #13]",
    };
    for (image_ids, placeholders, 0..) |id, placeholder, index| {
        if (index > 0) try app.input_runtime.edit_state.input.append(alloc, ' ');
        const raw_start = app.input_runtime.edit_state.input.items.len;
        try app.input_runtime.edit_state.input.appendSlice(alloc, placeholder);
        try app.input_runtime.entities.image_tokens.append(alloc, .{
            .id = id,
            .span = .{
                .raw_start = raw_start,
                .raw_end = raw_start + placeholder.len,
            },
        });
        var path_buf: [32]u8 = undefined;
        const path = try std.mem.print(&path_buf, "/tmp/image-{d}.png", .{id});
        try appendOwnedPendingImage(&app, id, path);
    }

    try app.input_runtime.edit_state.input.appendSlice(alloc, " $review$review");
    const selected_start = app.input_runtime.edit_state.input.items.len - "$review$review".len;
    try app.input_runtime.entities.skill_tokens.append(alloc, .{
        .raw_start = selected_start,
        .raw_end = selected_start + "$review".len,
        .name = try alloc.dupe(u8, "review"),
        .path = try alloc.dupe(u8, "/tmp/review/SKILL.md"),
    });
    app.input_runtime.edit_state.cursor = app.input_runtime.edit_state.input.items.len;

    try Runtime(FakeSubmitApp).submit(&app, 100);

    const expected_prefix = "[Image #10] [Image #11] [Image #12] [Image #13] ";
    try std.testing.expectEqualStrings(
        expected_prefix ++ "$review$review",
        app.last_prompt.?,
    );
    try std.testing.expectEqual(@as(usize, 1), app.last_skill_tokens.items.len);
    try std.testing.expectEqual(expected_prefix.len, app.last_skill_tokens.items[0].raw_start);
    try std.testing.expectEqual(
        expected_prefix.len + "$review".len,
        app.last_skill_tokens.items[0].raw_end,
    );
}

test "app_input_runtime persists accepted model prompt bytes after enqueue" {
    const alloc = std.testing.allocator;
    const input = "  accepted prompt\n";
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);

    var app = FakeSubmitApp{ .alloc = alloc };
    defer app.deinit();
    _ = try app.prompt_history.initialize(alloc, home, true, true);
    try app.input_runtime.edit_state.input.appendSlice(alloc, input);
    app.input_runtime.edit_state.cursor = app.input_runtime.edit_state.input.items.len;

    try Runtime(FakeSubmitApp).submit(&app, 100);

    const entries = try app.prompt_history.loadRecent(
        alloc,
        app.workspace_root,
        100,
    );
    defer prompt_history_store.freeLoadedEntries(alloc, entries);
    try std.testing.expectEqualStrings(input, app.last_prompt.?);
    try std.testing.expectEqual(@as(usize, 1), entries.len);
    try std.testing.expectEqualStrings(input, entries[0].text);
}

test "app_input_runtime persists expanded pasted prompt bytes" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);

    var app = FakeSubmitApp{ .alloc = alloc };
    defer app.deinit();
    _ = try app.prompt_history.initialize(alloc, home, true, true);
    try app.input_runtime.edit_state.input.appendSlice(
        alloc,
        "before [Pasted text #7, 2 lines] after",
    );
    app.input_runtime.edit_state.cursor = app.input_runtime.edit_state.input.items.len;
    try app.input_runtime.entities.pasted_blocks.append(alloc, .{
        .id = 7,
        .text = try alloc.dupe(u8, "alpha\nbeta"),
        .line_count = 2,
        .span = .{
            .raw_start = "before ".len,
            .raw_end = "before [Pasted text #7, 2 lines]".len,
        },
    });

    try Runtime(FakeSubmitApp).submit(&app, 100);

    const entries = try app.prompt_history.loadRecent(
        alloc,
        app.workspace_root,
        100,
    );
    defer prompt_history_store.freeLoadedEntries(alloc, entries);
    try std.testing.expectEqual(@as(usize, 1), entries.len);
    try std.testing.expectEqualStrings(
        "before alpha\nbeta after",
        entries[0].text,
    );
}

test "app_input_runtime persists slash commands in durable prompt history" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);

    var app = FakeSubmitApp{ .alloc = alloc };
    defer app.deinit();
    _ = try app.prompt_history.initialize(alloc, home, true, true);
    try app.input_runtime.edit_state.input.appendSlice(alloc, "/help");
    app.input_runtime.edit_state.cursor = app.input_runtime.edit_state.input.items.len;

    try Runtime(FakeSubmitApp).submit(&app, 100);

    const entries = try app.prompt_history.loadRecent(
        alloc,
        app.workspace_root,
        100,
    );
    defer prompt_history_store.freeLoadedEntries(alloc, entries);
    try std.testing.expectEqual(@as(usize, 1), entries.len);
    try std.testing.expectEqualStrings("/help", entries[0].text);
    try std.testing.expectEqual(@as(usize, 1), app.input_runtime.composer_history.count());
    try std.testing.expectEqualStrings(
        "/help",
        app.input_runtime.composer_history.entryText(0).?,
    );
}

test "app_input_runtime excludes image-bearing prompts from durable history" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);

    var app = FakeSubmitApp{ .alloc = alloc };
    defer app.deinit();
    _ = try app.prompt_history.initialize(alloc, home, true, true);
    try appendOwnedPendingImage(&app, 1, "/tmp/image.png");
    try app.input_runtime.edit_state.input.appendSlice(
        alloc,
        "describe [Image #1]",
    );
    try appendImageTokenForPlaceholderAt(&app, 1, "describe ".len);
    app.input_runtime.edit_state.cursor = app.input_runtime.edit_state.input.items.len;

    try Runtime(FakeSubmitApp).submit(&app, 100);

    const entries = try app.prompt_history.loadRecent(
        alloc,
        app.workspace_root,
        100,
    );
    defer prompt_history_store.freeLoadedEntries(alloc, entries);
    try std.testing.expectEqual(@as(usize, 0), entries.len);
}

test "app_input_runtime submits nonexistent relative and absolute image paths as ordinary text" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const absolute_path = try std.Io.Dir.path.join(alloc, &.{ root, "missing.png" });
    defer alloc.free(absolute_path);

    for ([_][]const u8{ "fx-missing-image.png", absolute_path }) |missing_path| {
        var app = FakeSubmitApp{ .alloc = alloc };
        defer app.deinit();
        try app.input_runtime.edit_state.input.appendSlice(alloc, missing_path);
        app.input_runtime.edit_state.cursor = app.input_runtime.edit_state.input.items.len;

        try Runtime(FakeSubmitApp).submit(&app, 100);

        try std.testing.expect(app.last_command == null);
        try std.testing.expectEqualStrings(missing_path, app.last_prompt.?);
        try std.testing.expectEqual(@as(usize, 0), app.agent().pending_images.items.len);
        try std.testing.expectEqual(@as(usize, 0), app.input_runtime.edit_state.input.items.len);
    }
}

test "app_input_runtime submits an absolute non-image path as ordinary text" {
    const alloc = std.testing.allocator;
    const input = "/Users/example/project/notes.txt please inspect";
    var app = FakeSubmitApp{ .alloc = alloc };
    defer app.deinit();
    try app.input_runtime.edit_state.input.appendSlice(alloc, input);
    app.input_runtime.edit_state.cursor = input.len;

    try Runtime(FakeSubmitApp).submit(&app, 100);

    try std.testing.expect(app.last_command == null);
    try std.testing.expectEqualStrings(input, app.last_prompt.?);
}

test "app_input_runtime submits an absolute image path instead of treating it as a command" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeTestImage(&tmp, "absolute.png");

    const image_path = try realTmpPath(alloc, &tmp, "absolute.png");
    defer alloc.free(image_path);

    var app = FakeSubmitApp{ .alloc = alloc };
    defer app.deinit();
    try app.input_runtime.edit_state.input.appendSlice(alloc, image_path);
    app.input_runtime.edit_state.cursor = app.input_runtime.edit_state.input.items.len;

    try Runtime(FakeSubmitApp).submit(&app, 100);

    try std.testing.expect(app.last_command == null);
    try std.testing.expectEqualStrings("[Image #1]", app.last_prompt.?);
    try std.testing.expectEqual(@as(usize, 1), app.last_images.len);
    try std.testing.expectEqualStrings(image_path, app.last_images[0].path);
}

test "app_input_runtime preserves punctuation after a submitted image path" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeTestImage(&tmp, "punctuated.png");
    const image_path = try realTmpPath(alloc, &tmp, "punctuated.png");
    defer alloc.free(image_path);

    var app = FakeSubmitApp{ .alloc = alloc };
    defer app.deinit();
    const input = try alloc.print("inspect {s},", .{image_path});
    defer alloc.free(input);
    try app.input_runtime.edit_state.input.appendSlice(alloc, input);
    app.input_runtime.edit_state.cursor = input.len;

    try Runtime(FakeSubmitApp).submit(&app, 100);

    try std.testing.expectEqualStrings("inspect [Image #1],", app.last_prompt.?);
    try std.testing.expectEqual(@as(usize, 1), app.last_images.len);
    try std.testing.expectEqualStrings(image_path, app.last_images[0].path);
}

test "app_input_runtime keeps a typed image lookalike literal beside a real image" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeTestImage(&tmp, "real.png");
    const image_path = try realTmpPath(alloc, &tmp, "real.png");
    defer alloc.free(image_path);

    var app = FakeSubmitApp{ .alloc = alloc };
    defer app.deinit();
    try Runtime(FakeSubmitApp).handlePastedBytes(
        &app,
        (&app).agent(),
        image_path,
        FakeSubmitApp.input_byte_limit,
    );
    try app.input_runtime.insertionState().insertSlice(alloc, " [Image #1]", .preserve);

    try Runtime(FakeSubmitApp).submit(&app, 100);

    try std.testing.expectEqualStrings("[Image #2] [Image #1]", app.last_prompt.?);
    try std.testing.expectEqual(@as(usize, 1), app.last_images.len);
    try std.testing.expectEqual(@as(usize, 2), app.last_images[0].id);
    try std.testing.expectEqualStrings(image_path, app.last_images[0].path);
    try std.testing.expectEqual(@as(usize, 3), app.next_image_id_counter);
}

test "app_input_runtime queues existing and typed images in placeholder order" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeTestImage(&tmp, "typed.png");

    const typed_path = try realTmpPath(alloc, &tmp, "typed.png");
    defer alloc.free(typed_path);

    var app = FakeSubmitApp{ .alloc = alloc };
    defer app.deinit();
    try appendOwnedPendingImage(&app, 7, "/tmp/existing.png");
    app.next_image_id_counter = 8;
    const input = try alloc.print("before [Image #7] then {s}", .{typed_path});
    defer alloc.free(input);
    try app.input_runtime.edit_state.input.appendSlice(alloc, input);
    try app.input_runtime.entities.image_tokens.append(alloc, .{
        .id = 7,
        .span = .{
            .raw_start = "before ".len,
            .raw_end = "before [Image #7]".len,
        },
    });
    app.input_runtime.edit_state.cursor = app.input_runtime.edit_state.input.items.len;

    try Runtime(FakeSubmitApp).submit(&app, 100);

    try std.testing.expectEqualStrings("before [Image #7] then [Image #8]", app.last_prompt.?);
    try std.testing.expectEqual(@as(usize, 2), app.last_images.len);
    try std.testing.expectEqual(@as(usize, 7), app.last_images[0].id);
    try std.testing.expectEqualStrings("/tmp/existing.png", app.last_images[0].path);
    try std.testing.expectEqual(@as(usize, 8), app.last_images[1].id);
    try std.testing.expectEqualStrings(typed_path, app.last_images[1].path);
    try std.testing.expectEqual(@as(usize, 9), app.next_image_id_counter);
    try std.testing.expectEqual(@as(usize, 0), app.agent().pending_images.items.len);
    try std.testing.expectEqual(@as(usize, 0), app.input_runtime.edit_state.input.items.len);
}

test "app_input_runtime restores composer and pending images after late enqueue failure" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeTestImage(&tmp, "typed.png");

    const typed_path = try realTmpPath(alloc, &tmp, "typed.png");
    defer alloc.free(typed_path);

    var app = FakeSubmitApp{ .alloc = alloc, .fail_enqueue_after_snapshot = true };
    defer app.deinit();
    try appendOwnedPendingImage(&app, 7, "/tmp/original-a.png");
    try appendOwnedPendingImage(&app, 11, "/tmp/original-b.png");
    app.next_image_id_counter = 12;
    const input = try alloc.print("[Image #11] {s} [Image #7]", .{typed_path});
    defer alloc.free(input);
    try app.input_runtime.edit_state.input.appendSlice(alloc, input);
    try app.input_runtime.entities.image_tokens.append(alloc, .{
        .id = 11,
        .span = .{ .raw_start = 0, .raw_end = "[Image #11]".len },
    });
    const last_image_start = input.len - "[Image #7]".len;
    try app.input_runtime.entities.image_tokens.append(alloc, .{
        .id = 7,
        .span = .{ .raw_start = last_image_start, .raw_end = input.len },
    });
    app.input_runtime.edit_state.cursor = app.input_runtime.edit_state.input.items.len;

    try std.testing.expectError(error.InjectedEnqueueFailure, Runtime(FakeSubmitApp).submit(&app, 100));

    try std.testing.expectEqualStrings(input, app.input_runtime.edit_state.input.items);
    try std.testing.expectEqual(@as(usize, 2), app.agent().pending_images.items.len);
    try std.testing.expectEqual(@as(usize, 7), app.agent().pending_images.items[0].id);
    try std.testing.expectEqualStrings("/tmp/original-a.png", app.agent().pending_images.items[0].path);
    try std.testing.expectEqualStrings("image/png", app.agent().pending_images.items[0].media_type);
    try std.testing.expectEqual(@as(usize, 11), app.agent().pending_images.items[1].id);
    try std.testing.expectEqualStrings("/tmp/original-b.png", app.agent().pending_images.items[1].path);
    try std.testing.expectEqualStrings("image/png", app.agent().pending_images.items[1].media_type);
    try std.testing.expect(app.last_prompt == null);
    try std.testing.expectEqual(@as(usize, 0), app.last_images.len);
}

test "app_input_runtime inline image rejection preserves the draft and rolls back only attempted snapshots" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeTestImage(&tmp, "existing.png");
    try writeTestImage(&tmp, "first.png");
    try writeTestImage(&tmp, "second.png");

    const existing_path = try realTmpPath(alloc, &tmp, "existing.png");
    defer alloc.free(existing_path);
    const first_path = try realTmpPath(alloc, &tmp, "first.png");
    defer alloc.free(first_path);
    const second_path = try realTmpPath(alloc, &tmp, "second.png");
    defer alloc.free(second_path);
    const root = try realTmpPath(alloc, &tmp, ".");
    defer alloc.free(root);
    const snapshot_dir = try std.Io.Dir.path.join(alloc, &.{ root, "snapshots" });
    defer alloc.free(snapshot_dir);
    const input = try alloc.print(
        "draft [Image #7] {s} {s}",
        .{ first_path, second_path },
    );
    defer alloc.free(input);

    var app = FakeSubmitApp{
        .alloc = alloc,
        .next_image_id_counter = 8,
        .capture_error_id = 9,
        .snapshot_dir = snapshot_dir,
    };
    defer app.deinit();
    try appendOwnedPendingImage(&app, 7, existing_path);
    try image_attachments.captureImageSnapshot(
        alloc,
        &app.agent().pending_images.items[0],
        snapshot_dir,
    );
    const existing_snapshot_path = try alloc.dupe(u8, app.agent().pending_images.items[0].snapshot_path.?);
    defer alloc.free(existing_snapshot_path);
    const existing_snapshot_digest = try alloc.dupe(u8, app.agent().pending_images.items[0].snapshot_sha256.?);
    defer alloc.free(existing_snapshot_digest);
    try app.input_runtime.edit_state.input.appendSlice(alloc, input);
    try appendImageTokenForPlaceholderAt(&app, 7, "draft ".len);
    app.input_runtime.edit_state.cursor = app.input_runtime.edit_state.input.items.len;

    try Runtime(FakeSubmitApp).submit(&app, 100);

    try std.testing.expectEqualStrings(input, app.input_runtime.edit_state.input.items);
    try std.testing.expectEqual(@as(usize, input.len), app.input_runtime.edit_state.cursor);
    try std.testing.expectEqual(@as(usize, 1), app.agent().pending_images.items.len);
    try std.testing.expectEqual(@as(usize, 7), app.agent().pending_images.items[0].id);
    try std.testing.expectEqualStrings(existing_path, app.agent().pending_images.items[0].path);
    try std.testing.expectEqualStrings(existing_snapshot_path, app.agent().pending_images.items[0].snapshot_path.?);
    try std.testing.expectEqualStrings(existing_snapshot_digest, app.agent().pending_images.items[0].snapshot_sha256.?);
    try std.testing.expectEqual(@as(usize, 2), app.capture_count);
    try std.testing.expectEqual(@as(usize, 1), app.notice_count);
    try std.testing.expectEqualStrings("images", app.notice_topic.items);
    try std.testing.expectEqualStrings(
        "image exceeds the 20 MiB limit",
        app.notice_body.items,
    );
    try std.testing.expectEqual(types.NoticeTone.@"error", app.notice_tone);
    try std.testing.expectEqual(@as(usize, 0), app.queue_accept_count);
    try std.testing.expect(app.last_prompt == null);
    try std.testing.expectEqual(@as(usize, 1), try countTestSnapshotFiles(snapshot_dir));

    app.capture_error_id = null;
    try Runtime(FakeSubmitApp).submit(&app, 100);

    try std.testing.expectEqual(@as(usize, 1), app.queue_accept_count);
    try std.testing.expectEqual(@as(usize, 3), app.last_images.len);
    try std.testing.expectEqual(@as(usize, 1), app.notice_count);
    try std.testing.expectEqual(@as(usize, 0), app.input_runtime.edit_state.input.items.len);
}

test "app_input_runtime pasted image rejection preserves the raw paste and existing images" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeTestImage(&tmp, "rejected.png");

    const path = try realTmpPath(alloc, &tmp, "rejected.png");
    defer alloc.free(path);
    const expected = try alloc.print("draft {s}", .{path});
    defer alloc.free(expected);

    var app = FakeSubmitApp{
        .alloc = alloc,
        .next_image_id_counter = 8,
        .capture_error_id = 8,
    };
    defer app.deinit();
    try appendOwnedPendingImage(&app, 7, "/tmp/existing.png");
    try app.input_runtime.edit_state.input.appendSlice(alloc, "draft ");
    app.input_runtime.edit_state.cursor = app.input_runtime.edit_state.input.items.len;

    try Runtime(FakeSubmitApp).handlePastedBytes(
        &app,
        (&app).agent(),
        path,
        FakeSubmitApp.input_byte_limit,
    );

    try std.testing.expectEqualStrings(expected, app.input_runtime.edit_state.input.items);
    try std.testing.expectEqual(@as(usize, 1), app.agent().pending_images.items.len);
    try std.testing.expectEqual(@as(usize, 7), app.agent().pending_images.items[0].id);
    try std.testing.expectEqualStrings("/tmp/existing.png", app.agent().pending_images.items[0].path);
    try std.testing.expectEqual(@as(usize, 1), app.notice_count);
    try std.testing.expectEqualStrings("images", app.notice_topic.items);
    try std.testing.expectEqualStrings(
        "image exceeds the 20 MiB limit",
        app.notice_body.items,
    );

    try Runtime(FakeSubmitApp).handlePastedBytes(
        &app,
        (&app).agent(),
        " next",
        FakeSubmitApp.input_byte_limit,
    );
    const expected_after = try alloc.print("{s} next", .{expected});
    defer alloc.free(expected_after);
    try std.testing.expectEqualStrings(
        expected_after,
        app.input_runtime.edit_state.input.items,
    );
}

test "app_input_runtime inline capture out of memory propagates without notice or mutation" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeTestImage(&tmp, "oom-inline.png");

    const path = try realTmpPath(alloc, &tmp, "oom-inline.png");
    defer alloc.free(path);

    var app = FakeSubmitApp{
        .alloc = alloc,
        .capture_error_id = 1,
        .capture_error = error.OutOfMemory,
    };
    defer app.deinit();
    try app.input_runtime.edit_state.input.appendSlice(alloc, path);
    app.input_runtime.edit_state.cursor = app.input_runtime.edit_state.input.items.len;

    try std.testing.expectError(
        error.OutOfMemory,
        Runtime(FakeSubmitApp).submit(&app, 100),
    );

    try std.testing.expectEqualStrings(path, app.input_runtime.edit_state.input.items);
    try std.testing.expectEqual(@as(usize, 0), app.agent().pending_images.items.len);
    try std.testing.expectEqual(@as(usize, 0), app.notice_count);
    try std.testing.expectEqual(@as(usize, 0), app.queue_accept_count);
}

const PromptHistoryBusyLockState = struct {
    now_ms: i64 = 0,

    fn tryLock(_: ?*anyopaque, _: std.Io.File) anyerror!bool {
        return false;
    }

    fn now(ctx: ?*anyopaque) i64 {
        const self: *PromptHistoryBusyLockState =
            @ptrCast(@alignCast(ctx.?));
        return self.now_ms;
    }

    fn sleep(ctx: ?*anyopaque, millis: u64) void {
        const self: *PromptHistoryBusyLockState =
            @ptrCast(@alignCast(ctx.?));
        self.now_ms += @intCast(millis);
    }
};

test "app_input_runtime history warning failures never block accepted submission" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);

    var app = FakeSubmitApp{ .alloc = alloc };
    defer app.deinit();
    _ = try app.prompt_history.initialize(alloc, home, true, true);
    var lock_state = PromptHistoryBusyLockState{};
    app.prompt_history.setStoreLockOpsForTest(.{
        .ctx = &lock_state,
        .try_lock = PromptHistoryBusyLockState.tryLock,
        .now_ms = PromptHistoryBusyLockState.now,
        .sleep_ms = PromptHistoryBusyLockState.sleep,
    });
    app.fail_notice = true;
    try app.input_runtime.edit_state.input.appendSlice(alloc, "still accepted");
    app.input_runtime.edit_state.cursor = app.input_runtime.edit_state.input.items.len;

    try Runtime(FakeSubmitApp).submit(&app, 100);

    try std.testing.expectEqualStrings("still accepted", app.last_prompt.?);
    try std.testing.expectEqual(@as(usize, 0), app.input_runtime.edit_state.input.items.len);
}

test "app_input_runtime history warning shows on the next failure when its notice could not be written" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);

    var app = FakeSubmitApp{ .alloc = alloc };
    defer app.deinit();
    _ = try app.prompt_history.initialize(alloc, home, true, true);
    var lock_state = PromptHistoryBusyLockState{};
    app.prompt_history.setStoreLockOpsForTest(.{
        .ctx = &lock_state,
        .try_lock = PromptHistoryBusyLockState.tryLock,
        .now_ms = PromptHistoryBusyLockState.now,
        .sleep_ms = PromptHistoryBusyLockState.sleep,
    });

    app.fail_notice = true;
    try app.input_runtime.edit_state.input.appendSlice(alloc, "first");
    app.input_runtime.edit_state.cursor = app.input_runtime.edit_state.input.items.len;
    try Runtime(FakeSubmitApp).submit(&app, 100);
    try std.testing.expectEqual(@as(usize, 0), app.notice_count);

    app.fail_notice = false;
    try app.input_runtime.edit_state.input.appendSlice(alloc, "second");
    app.input_runtime.edit_state.cursor = app.input_runtime.edit_state.input.items.len;
    try Runtime(FakeSubmitApp).submit(&app, 100);
    try std.testing.expectEqual(@as(usize, 1), app.notice_count);
    try std.testing.expectEqualStrings("history", app.notice_topic.items);

    try app.input_runtime.edit_state.input.appendSlice(alloc, "third");
    app.input_runtime.edit_state.cursor = app.input_runtime.edit_state.input.items.len;
    try Runtime(FakeSubmitApp).submit(&app, 100);
    try std.testing.expectEqual(@as(usize, 1), app.notice_count);
}

fn promptHistoryLockUnsupported(_: ?*anyopaque, _: std.Io.File) anyerror!bool {
    return error.LockUnsupported;
}

test "app_input_runtime unsupported history lock warns on the next prompt when its notice could not be written" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);

    var app = FakeSubmitApp{ .alloc = alloc };
    defer app.deinit();
    _ = try app.prompt_history.initialize(alloc, home, true, true);
    app.prompt_history.setStoreLockOpsForTest(.{ .try_lock = promptHistoryLockUnsupported });

    app.fail_notice = true;
    try app.input_runtime.edit_state.input.appendSlice(alloc, "first");
    app.input_runtime.edit_state.cursor = app.input_runtime.edit_state.input.items.len;
    try Runtime(FakeSubmitApp).submit(&app, 100);
    try std.testing.expectEqual(@as(usize, 0), app.notice_count);

    app.fail_notice = false;
    try app.input_runtime.edit_state.input.appendSlice(alloc, "second");
    app.input_runtime.edit_state.cursor = app.input_runtime.edit_state.input.items.len;
    try Runtime(FakeSubmitApp).submit(&app, 100);
    try std.testing.expectEqual(@as(usize, 1), app.notice_count);
    try std.testing.expectEqualStrings("history", app.notice_topic.items);

    try app.input_runtime.edit_state.input.appendSlice(alloc, "third");
    app.input_runtime.edit_state.cursor = app.input_runtime.edit_state.input.items.len;
    try Runtime(FakeSubmitApp).submit(&app, 100);
    try std.testing.expectEqual(@as(usize, 1), app.notice_count);
    try std.testing.expectEqualStrings("third", app.last_prompt.?);
}

test "app_input_runtime finalizePastedBlock keeps small text visible" {
    const alloc = std.testing.allocator;
    var app = FakeSubmitApp{ .alloc = alloc };
    defer app.deinit();

    try app.input_runtime.paste.buffer.appendSlice(alloc, "one\ntwo\n");

    try Runtime(FakeSubmitApp).finalizePastedBlock(&app, (&app).agent(), 4096);

    try std.testing.expectEqualStrings("one\ntwo\n", app.input_runtime.edit_state.input.items);
    try std.testing.expectEqual(@as(usize, 0), app.input_runtime.entities.pasted_blocks.items.len);
    try std.testing.expectEqual(@as(usize, 1), app.input_runtime.entities.next_paste_id);
    try std.testing.expectEqual(@as(usize, 0), app.input_runtime.paste.buffer.items.len);
}

test "app_input_runtime small paste replaces selection within the existing byte budget" {
    const alloc = std.testing.allocator;
    var app = FakeSubmitApp{ .alloc = alloc };
    defer app.deinit();
    try app.input_runtime.textReplacementState().replace(alloc, "abcde");
    _ = app.input_runtime.selectionState().begin(1);
    _ = app.input_runtime.selectionState().extend(4);
    try app.input_runtime.paste.buffer.appendSlice(alloc, "XYZ");

    try Runtime(FakeSubmitApp).finalizePastedBlock(&app, (&app).agent(), 5);

    try std.testing.expectEqualStrings("aXYZe", app.input_runtime.edit_state.input.items);
    try std.testing.expect(app.input_runtime.edit_state.selectionRange() == null);
    try std.testing.expect(try app.input_runtime.undoState().undo(alloc));
    try std.testing.expectEqualStrings("abcde", app.input_runtime.edit_state.input.items);
}

test "app_input_runtime bracketed composer paste normalizes CRLF once" {
    const alloc = std.testing.allocator;
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();

    try feedRoutingBytes(&app, "\x1b[200~a\r\nb\rc\n\x1b[201~");

    try std.testing.expectEqualStrings("a\nb\nc\n", app.input_runtime.edit_state.input.items);
    try std.testing.expectEqual(paste_framing.Owner.none, app.input_runtime.paste.owner);
    try std.testing.expectEqual(@as(usize, 0), app.input_runtime.paste.buffer.items.len);
}

test "app_input_runtime rejects a small paste atomically when it does not fit" {
    const alloc = std.testing.allocator;
    var app = FakeSubmitApp{ .alloc = alloc };
    defer app.deinit();
    try app.input_runtime.textReplacementState().replace(alloc, "abc");
    try app.input_runtime.paste.buffer.appendSlice(alloc, "XY");

    try Runtime(FakeSubmitApp).finalizePastedBlock(&app, (&app).agent(), 4);

    try std.testing.expectEqualStrings("abc", app.input_runtime.edit_state.input.items);
    try std.testing.expectEqual(@as(usize, 3), app.input_runtime.edit_state.cursor);
    try std.testing.expectEqual(@as(usize, 0), app.input_runtime.entities.pasted_blocks.items.len);
    try std.testing.expectEqual(@as(usize, 0), app.input_runtime.paste.buffer.items.len);
    try std.testing.expectEqualStrings("input", app.notice_topic.items);
    try std.testing.expectEqual(types.NoticeTone.@"error", app.notice_tone);
}

test "app_input_runtime paste edit keeps the original history draft reachable" {
    const alloc = std.testing.allocator;
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    try primeComposerHistoryForTest(RoutingFakeApp, &app, "unsent draft");
    try app.input_runtime.textReplacementState().replace(alloc, "recalled prompt");

    input_paste_runtime.PasteEditRuntime(RoutingFakeApp).beginPaste(
        &app,
        (&app).agent(),
        RoutingFakeApp.input_byte_limit,
    );
    try app.input_runtime.paste.buffer.appendSlice(alloc, " pasted edit");
    try Runtime(RoutingFakeApp).finishPaste(&app, (&app).agent(), RoutingFakeApp.input_byte_limit);

    try std.testing.expectEqualStrings("recalled prompt pasted edit", app.input_runtime.edit_state.input.items);
    try std.testing.expectEqual(@as(?usize, 0), app.input_runtime.composer_history.activeIndex());
    try std.testing.expectEqualStrings("unsent draft", app.input_runtime.composer_history.draftText().?);
}

test "ordinary submit uses one interactive prompt path" {
    const alloc = std.testing.allocator;
    var app = FakeSubmitApp{ .alloc = alloc };
    defer app.deinit();
    app.agent().stream.active = true;

    try app.input_runtime.edit_state.input.appendSlice(alloc, "steer now");
    try input_submit_runtime.SubmitRuntime(FakeSubmitApp).submit(&app, 100);
    try std.testing.expectEqualStrings("steer now", app.last_prompt.?);
}

test "app_input_runtime small paste opens skills menu for matching dollar token" {
    const alloc = std.testing.allocator;
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    const skills = [_]skill_runtime.Skill{.{
        .name = "scale",
        .description = "",
        .path = "/tmp/scale/SKILL.md",
        .source = .global_fx,
    }};
    app.skills.items = @constCast(&skills);
    try app.input_runtime.paste.buffer.appendSlice(alloc, "use $sca now");

    try Runtime(RoutingFakeApp).finalizePastedBlock(&app, (&app).agent(), RoutingFakeApp.input_byte_limit);

    try std.testing.expectEqualStrings("use $sca now", app.input_runtime.edit_state.input.items);
    try std.testing.expect(app.skills.menu.active);
    try std.testing.expectEqual(skill_runtime.SkillMenuOrigin.paste, app.skills.menu.origin);
    try std.testing.expectEqualStrings("sca", app.skills.menu.query());
    try std.testing.expectEqual(@as(usize, 4), app.skills.menu.target.?.start);
    try std.testing.expectEqual(@as(usize, 8), app.skills.menu.target.?.end);
}

test "app_input_runtime multi dollar paste preserves spaces and opens first matching skill" {
    const alloc = std.testing.allocator;
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    const skills = [_]skill_runtime.Skill{.{
        .name = "fx-test-strategy",
        .description = "",
        .path = "/tmp/fx-test-strategy/SKILL.md",
        .source = .global_fx,
    }};
    app.skills.items = @constCast(&skills);
    const pasted = "Need $fx-test and $notaskill in pasted text";
    try app.input_runtime.paste.buffer.appendSlice(alloc, pasted);

    try Runtime(RoutingFakeApp).finalizePastedBlock(&app, (&app).agent(), RoutingFakeApp.input_byte_limit);

    try std.testing.expectEqualStrings(pasted, app.input_runtime.edit_state.input.items);
    try std.testing.expect(app.skills.menu.active);
    try std.testing.expectEqual(skill_runtime.SkillMenuOrigin.paste, app.skills.menu.origin);
    try std.testing.expectEqualStrings("fx-test", app.skills.menu.query());
    try std.testing.expectEqual(@as(usize, "Need ".len), app.skills.menu.target.?.start);
    try std.testing.expectEqual(@as(usize, "Need $fx-test".len), app.skills.menu.target.?.end);

    try Runtime(RoutingFakeApp).resolveEscape(&app, (&app).agent(), false, 1);
    try std.testing.expect(!app.skills.menu.active);
    try std.testing.expectEqualStrings(pasted, app.input_runtime.edit_state.input.items);
}

test "app_input_runtime no-match dollar paste remains raw without opening skills menu" {
    const alloc = std.testing.allocator;
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    const skills = [_]skill_runtime.Skill{.{
        .name = "scale",
        .description = "",
        .path = "/tmp/scale/SKILL.md",
        .source = .global_fx,
    }};
    app.skills.items = @constCast(&skills);
    const pasted = "Need $notaskill in pasted text";
    try app.input_runtime.paste.buffer.appendSlice(alloc, pasted);

    try Runtime(RoutingFakeApp).finalizePastedBlock(&app, (&app).agent(), RoutingFakeApp.input_byte_limit);

    try std.testing.expectEqualStrings(pasted, app.input_runtime.edit_state.input.items);
    try std.testing.expect(!app.skills.menu.active);
}

test "app_input_runtime image path paste rejects the complete edit without changing draft state" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeTestImage(&tmp, "a.png");
    try writeTestImage(&tmp, "b.png");

    const path_a = try realTmpPath(alloc, &tmp, "a.png");
    defer alloc.free(path_a);
    const path_b = try realTmpPath(alloc, &tmp, "b.png");
    defer alloc.free(path_b);
    const paste = try alloc.print("{s} {s}", .{ path_a, path_b });
    defer alloc.free(paste);

    var app = FakeSubmitApp{ .alloc = alloc };
    defer app.deinit();
    try app.input_runtime.edit_state.input.appendSlice(alloc, "draft");
    app.input_runtime.edit_state.cursor = 2;
    try app.input_runtime.picker.beginModelPickerFlow(alloc, "test/model", 2, true, false, .fast);
    app.input_runtime.picker.file_completion_index = 4;
    try appendOwnedPendingImage(&app, 3, "/tmp/original.png");
    app.next_image_id_counter = 7;

    var placeholder_buf: [32]u8 = undefined;
    const first_placeholder = try image_attachments.formatImagePlaceholder(&placeholder_buf, 7);
    const limit = app.input_runtime.edit_state.input.items.len + first_placeholder.len + 1;
    try Runtime(FakeSubmitApp).handlePastedBytes(&app, (&app).agent(), paste, limit);

    try std.testing.expectEqualStrings("draft", app.input_runtime.edit_state.input.items);
    try std.testing.expectEqual(@as(usize, 2), app.input_runtime.edit_state.cursor);
    try std.testing.expect(app.input_runtime.picker.hasPendingModelPickerSelection());
    try std.testing.expectEqual(picker_state.ModelPickerStage.fast, app.input_runtime.picker.model_picker_stage);
    try std.testing.expectEqual(@as(usize, 4), app.input_runtime.picker.file_completion_index);
    try std.testing.expectEqual(@as(usize, 1), app.agent().pending_images.items.len);
    try std.testing.expectEqual(@as(usize, 3), app.agent().pending_images.items[0].id);
    try std.testing.expectEqualStrings("/tmp/original.png", app.agent().pending_images.items[0].path);
    try std.testing.expectEqual(@as(usize, 7), app.next_image_id_counter);
    try std.testing.expectEqualStrings(
        "That edit exceeds the local prompt safety limit and was not applied.",
        app.notice_body.items,
    );
}

test "app_input_runtime image path paste commits complete text and attachments in order" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeTestImage(&tmp, "a.png");
    try writeTestImage(&tmp, "b.png");

    const path_a = try realTmpPath(alloc, &tmp, "a.png");
    defer alloc.free(path_a);
    const path_b = try realTmpPath(alloc, &tmp, "b.png");
    defer alloc.free(path_b);

    const paste = try alloc.print(
        "before {s} middle {s} after",
        .{ path_a, path_b },
    );
    defer alloc.free(paste);
    const root = try realTmpPath(alloc, &tmp, ".");
    defer alloc.free(root);
    const snapshot_dir = try std.Io.Dir.path.join(alloc, &.{ root, "snapshots" });
    defer alloc.free(snapshot_dir);

    var app = FakeSubmitApp{ .alloc = alloc, .snapshot_dir = snapshot_dir };
    defer app.deinit();

    try Runtime(FakeSubmitApp).handlePastedBytes(
        &app,
        (&app).agent(),
        paste,
        FakeSubmitApp.input_byte_limit,
    );

    try std.testing.expectEqualStrings(
        "before [Image #1] middle [Image #2] after",
        app.input_runtime.edit_state.input.items,
    );
    try std.testing.expectEqual(@as(usize, 2), app.agent().pending_images.items.len);
    try std.testing.expectEqual(@as(usize, 1), app.agent().pending_images.items[0].id);
    try std.testing.expectEqualStrings(path_a, app.agent().pending_images.items[0].path);
    try std.testing.expectEqual(@as(usize, 2), app.agent().pending_images.items[1].id);
    try std.testing.expectEqualStrings(path_b, app.agent().pending_images.items[1].path);
    try std.testing.expectEqual(@as(usize, 3), app.next_image_id_counter);
    try std.testing.expectEqual(@as(usize, 2), app.input_runtime.entities.image_tokens.items.len);
    try std.testing.expectEqual(@as(usize, 2), try countTestSnapshotFiles(snapshot_dir));
}

test "app_input_runtime image path paste resolves paths from the workspace" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeTestImage(&tmp, "photo.png");

    const workspace_root = try realTmpPath(alloc, &tmp, ".");
    defer alloc.free(workspace_root);
    const expected_path = try realTmpPath(alloc, &tmp, "photo.png");
    defer alloc.free(expected_path);

    var app = FakeSubmitApp{
        .alloc = alloc,
        .workspace_root = workspace_root,
    };
    defer app.deinit();

    try Runtime(FakeSubmitApp).handlePastedBytes(
        &app,
        (&app).agent(),
        "photo.png",
        FakeSubmitApp.input_byte_limit,
    );

    try std.testing.expectEqualStrings("[Image #1]", app.input_runtime.edit_state.input.items);
    try std.testing.expectEqual(@as(usize, 1), app.agent().pending_images.items.len);
    try std.testing.expectEqualStrings(expected_path, app.agent().pending_images.items[0].path);
}

test "app_input_runtime image path paste replaces selection as one structured edit" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeTestImage(&tmp, "selection.png");
    const path = try realTmpPath(alloc, &tmp, "selection.png");
    defer alloc.free(path);

    var app = FakeSubmitApp{ .alloc = alloc };
    defer app.deinit();
    try app.input_runtime.textReplacementState().replace(alloc, "abcde");
    _ = app.input_runtime.selectionState().begin(1);
    _ = app.input_runtime.selectionState().extend(4);
    var placeholder_buf: [32]u8 = undefined;
    const placeholder = try image_attachments.formatImagePlaceholder(&placeholder_buf, 1);

    try Runtime(FakeSubmitApp).handlePastedBytes(
        &app,
        (&app).agent(),
        path,
        2 + placeholder.len,
    );

    try std.testing.expectEqualStrings("a[Image #1]e", app.input_runtime.edit_state.input.items);
    try std.testing.expectEqual(@as(usize, 1), app.agent().pending_images.items.len);
    try std.testing.expectEqual(@as(usize, 1), app.input_runtime.entities.image_tokens.items.len);
    try std.testing.expect(app.input_runtime.edit_state.selectionRange() == null);
    try std.testing.expect(!(try app.input_runtime.undoState().undo(alloc)));
}

test "app_input_runtime image path paste keeps trailing punctuation outside the badge" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeTestImage(&tmp, "punctuated.png");
    const path = try realTmpPath(alloc, &tmp, "punctuated.png");
    defer alloc.free(path);
    const paste = try alloc.print("{s},", .{path});
    defer alloc.free(paste);

    var app = FakeSubmitApp{ .alloc = alloc };
    defer app.deinit();
    try Runtime(FakeSubmitApp).handlePastedBytes(
        &app,
        (&app).agent(),
        paste,
        FakeSubmitApp.input_byte_limit,
    );

    try std.testing.expectEqualStrings("[Image #1],", app.input_runtime.edit_state.input.items);
    try std.testing.expectEqual(@as(usize, 1), app.agent().pending_images.items.len);
    try std.testing.expectEqual(@as(usize, 1), app.input_runtime.entities.image_tokens.items.len);
    try std.testing.expectEqual(
        @as(usize, "[Image #1]".len),
        app.input_runtime.entities.image_tokens.items[0].span.raw_end,
    );
}

fn checkImagePathPasteAllocationFailureIsAtomic(
    failing: *std.testing.FailingAllocator,
    path: []const u8,
) !void {
    const alloc = failing.allocator();
    var app = FakeSubmitApp{ .alloc = alloc };
    defer app.deinit();
    app.next_image_id_counter = 7;

    Runtime(FakeSubmitApp).handlePastedBytes(
        &app,
        (&app).agent(),
        path,
        FakeSubmitApp.input_byte_limit,
    ) catch |err| {
        try std.testing.expectEqual(@as(usize, 0), app.input_runtime.edit_state.input.items.len);
        try std.testing.expectEqual(@as(usize, 0), app.input_runtime.edit_state.cursor);
        try std.testing.expectEqual(@as(usize, 0), app.agent().pending_images.items.len);
        try std.testing.expectEqual(@as(usize, 7), app.next_image_id_counter);
        return err;
    };

    try std.testing.expectEqualStrings("[Image #7]", app.input_runtime.edit_state.input.items);
    try std.testing.expectEqual(@as(usize, 1), app.agent().pending_images.items.len);
    try std.testing.expectEqual(@as(usize, 7), app.agent().pending_images.items[0].id);
    try std.testing.expectEqual(@as(usize, 8), app.next_image_id_counter);
}

test "app_input_runtime image path paste stays atomic across allocation failures" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeTestImage(&tmp, "oom.png");

    const path = try realTmpPath(std.testing.allocator, &tmp, "oom.png");
    defer std.testing.allocator.free(path);

    var probe = std.testing.FailingAllocator.init(testing_allocator.no_resize, .{});
    try checkImagePathPasteAllocationFailureIsAtomic(&probe, path);
    const allocation_count = probe.alloc_index;
    try std.testing.expectEqual(probe.allocated_bytes, probe.freed_bytes);

    for (0..allocation_count) |fail_index| {
        var failing = std.testing.FailingAllocator.init(
            testing_allocator.no_resize,
            .{ .fail_index = fail_index },
        );
        checkImagePathPasteAllocationFailureIsAtomic(&failing, path) catch |err| {
            try std.testing.expectEqual(error.OutOfMemory, err);
        };
        try std.testing.expectEqual(failing.allocated_bytes, failing.freed_bytes);
    }
}

test "app_input_runtime oversized image path paste reports rejection without a snapshot" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    {
        var file = try tmp.dir.createFile(std.testing.io, "oversized.png", .{});
        defer file.close(std.testing.io);
        try file.writeStreamingAll(std.testing.io, "\x89PNG\r\n\x1a\n");
        try file.setLength(std.testing.io, image_attachments.max_image_bytes + 1);
    }

    const path = try realTmpPath(alloc, &tmp, "oversized.png");
    defer alloc.free(path);
    const root = try realTmpPath(alloc, &tmp, ".");
    defer alloc.free(root);
    const snapshot_dir = try std.Io.Dir.path.join(alloc, &.{ root, "snapshots" });
    defer alloc.free(snapshot_dir);

    var app = FakeSubmitApp{ .alloc = alloc, .snapshot_dir = snapshot_dir };
    defer app.deinit();

    try Runtime(FakeSubmitApp).handlePastedBytes(&app, (&app).agent(), path, FakeSubmitApp.input_byte_limit);

    try std.testing.expectEqualStrings(path, app.input_runtime.edit_state.input.items);
    try std.testing.expectEqualStrings("images", app.notice_topic.items);
    try std.testing.expectEqualStrings("image exceeds the 20 MiB limit", app.notice_body.items);
    try std.testing.expectEqual(types.NoticeTone.@"error", app.notice_tone);
    try std.testing.expectEqual(@as(usize, 0), app.agent().pending_images.items.len);
    try std.testing.expectEqual(@as(usize, 0), try countTestSnapshotFiles(snapshot_dir));
}

test "app_input_runtime repeated image path paste appends keep pending images sorted" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeTestImage(&tmp, "a.png");
    try writeTestImage(&tmp, "b.png");

    const path_a = try realTmpPath(alloc, &tmp, "a.png");
    defer alloc.free(path_a);
    const path_b = try realTmpPath(alloc, &tmp, "b.png");
    defer alloc.free(path_b);
    const paste = try alloc.print("{s} {s}", .{ path_a, path_b });
    defer alloc.free(paste);

    var app = FakeSubmitApp{ .alloc = alloc };
    defer app.deinit();

    try app.input_runtime.insertionState().insertByte(alloc, 'a', .clear);
    try Runtime(FakeSubmitApp).handlePastedBytes(&app, (&app).agent(), paste, FakeSubmitApp.input_byte_limit);

    try std.testing.expectEqual(@as(usize, 2), app.agent().pending_images.items.len);
    try std.testing.expect(image_attachments.imageAttachmentsSortedById(app.agent().pending_images.items));
    try std.testing.expect(!(try app.input_runtime.undoState().undo(alloc)));
}

test "app_input_runtime finalizePastedBlock registers large text placeholder atomically" {
    const alloc = std.testing.allocator;
    var app = FakeSubmitApp{ .alloc = alloc };
    defer app.deinit();

    const large_paste = text_utils.repeat("x", paste_blocks.large_paste_char_threshold + 1);

    try app.input_runtime.insertionState().insertByte(alloc, 'a', .clear);
    try app.input_runtime.paste.buffer.appendSlice(alloc, large_paste);

    try Runtime(FakeSubmitApp).finalizePastedBlock(&app, (&app).agent(), large_paste.len + 1);

    try std.testing.expectEqualStrings("a[Pasted text #1, 1 line]", app.input_runtime.edit_state.input.items);
    try std.testing.expectEqual(@as(usize, 1), app.input_runtime.entities.pasted_blocks.items.len);
    try std.testing.expectEqualStrings(large_paste, app.input_runtime.entities.pasted_blocks.items[0].text);
    try std.testing.expectEqual(@as(usize, 1), app.input_runtime.entities.pasted_blocks.items[0].line_count);
    try std.testing.expectEqual(@as(usize, 2), app.input_runtime.entities.next_paste_id);
    try std.testing.expectEqual(@as(usize, 0), app.input_runtime.paste.buffer.items.len);
    try std.testing.expect(!(try app.input_runtime.undoState().undo(alloc)));
}

test "app_input_runtime large paste replaces selection within its expanded byte budget" {
    const alloc = std.testing.allocator;
    const large_paste = text_utils.repeat("x", paste_blocks.large_paste_char_threshold + 1);
    var app = FakeSubmitApp{ .alloc = alloc };
    defer app.deinit();
    try app.input_runtime.textReplacementState().replace(alloc, "abcde");
    _ = app.input_runtime.selectionState().begin(1);
    _ = app.input_runtime.selectionState().extend(4);
    try app.input_runtime.paste.buffer.appendSlice(alloc, large_paste);

    try Runtime(FakeSubmitApp).finalizePastedBlock(&app, (&app).agent(), 2 + large_paste.len);

    try std.testing.expectEqualStrings("a[Pasted text #1, 1 line]e", app.input_runtime.edit_state.input.items);
    try std.testing.expectEqual(@as(usize, 1), app.input_runtime.entities.pasted_blocks.items.len);
    try std.testing.expectEqualStrings(large_paste, app.input_runtime.entities.pasted_blocks.items[0].text);
    try std.testing.expect(app.input_runtime.edit_state.selectionRange() == null);
    try std.testing.expect(!(try app.input_runtime.undoState().undo(alloc)));
}

test "app_input_runtime rejects a large paste when its backing text does not fit" {
    const alloc = std.testing.allocator;
    var app = FakeSubmitApp{ .alloc = alloc };
    defer app.deinit();
    const large_paste = text_utils.repeat("x", paste_blocks.large_paste_char_threshold + 1);
    try app.input_runtime.textReplacementState().replace(alloc, "draft");
    try app.input_runtime.paste.buffer.appendSlice(alloc, large_paste);

    const limit = "draft".len + large_paste.len - 1;
    try Runtime(FakeSubmitApp).finalizePastedBlock(&app, (&app).agent(), limit);

    try std.testing.expectEqualStrings("draft", app.input_runtime.edit_state.input.items);
    try std.testing.expectEqual(@as(usize, 0), app.input_runtime.entities.pasted_blocks.items.len);
    try std.testing.expectEqual(@as(usize, 1), app.input_runtime.entities.next_paste_id);
    try std.testing.expectEqual(@as(usize, 0), app.input_runtime.paste.buffer.items.len);
    try std.testing.expectEqualStrings("input", app.notice_topic.items);
    try std.testing.expectEqual(types.NoticeTone.@"error", app.notice_tone);
}

test "app_input_runtime multiple large pastes share one expanded byte budget" {
    const alloc = std.testing.allocator;
    const large_paste = text_utils.repeat("x", paste_blocks.large_paste_char_threshold + 1);
    var app = FakeSubmitApp{ .alloc = alloc };
    defer app.deinit();

    try app.input_runtime.paste.buffer.appendSlice(alloc, large_paste);
    try Runtime(FakeSubmitApp).finalizePastedBlock(&app, (&app).agent(), large_paste.len * 2 - 1);
    try std.testing.expectEqual(@as(usize, 1), app.input_runtime.entities.pasted_blocks.items.len);

    try app.input_runtime.paste.buffer.appendSlice(alloc, large_paste);
    try Runtime(FakeSubmitApp).finalizePastedBlock(&app, (&app).agent(), large_paste.len * 2 - 1);

    try std.testing.expectEqual(@as(usize, 1), app.input_runtime.entities.pasted_blocks.items.len);
    try std.testing.expectEqual(@as(usize, 2), app.input_runtime.entities.next_paste_id);
    try std.testing.expectEqual(@as(usize, 0), app.input_runtime.paste.buffer.items.len);
    try std.testing.expectEqualStrings("input", app.notice_topic.items);
}

test "app_input_runtime finalizePastedBlock leaves large paste unchanged on allocation failure" {
    const base = testing_allocator.no_resize;
    const large_paste = text_utils.repeat("x", paste_blocks.large_paste_char_threshold + 1);

    var saw_failure = false;
    var fail_index: usize = 0;
    while (fail_index < 8) : (fail_index += 1) {
        var app = FakeSubmitApp{ .alloc = base };
        defer app.deinit();
        try app.input_runtime.paste.buffer.appendSlice(base, large_paste);

        var failing = std.testing.FailingAllocator.init(base, .{ .fail_index = fail_index });
        app.alloc = failing.allocator();
        if (Runtime(FakeSubmitApp).finalizePastedBlock(&app, (&app).agent(), 4096)) |_| {
            app.alloc = base;
            if (saw_failure) break;
            continue;
        } else |err| {
            app.alloc = base;
            try std.testing.expectEqual(error.OutOfMemory, err);
            saw_failure = true;
            try std.testing.expectEqualStrings("", app.input_runtime.edit_state.input.items);
            try std.testing.expectEqual(@as(usize, 0), app.input_runtime.entities.pasted_blocks.items.len);
            try std.testing.expectEqual(@as(usize, 1), app.input_runtime.entities.next_paste_id);
            try std.testing.expectEqualStrings(large_paste, app.input_runtime.paste.buffer.items);
        }
    }
    try std.testing.expect(saw_failure);
}

test "app_input_runtime finishPaste leaves no orphan placeholder after late finalization failure" {
    const base = testing_allocator.no_resize;
    const large_paste = text_utils.repeat("x", paste_blocks.large_paste_char_threshold + 1);

    var saw_failure = false;
    var fail_index: usize = 0;
    while (fail_index < 8) : (fail_index += 1) {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const root = try io_mod.dirRealpathAlloc(base, tmp.dir, ".");
        defer base.free(root);
        const trace_path = try std.Io.Dir.path.join(base, &.{ root, "late-finalize-failed.log" });
        defer base.free(trace_path);

        debug_trace.resetForTest();
        defer debug_trace.resetForTest();
        try debug_trace.configureForTestWithScopes(base, trace_path, "input");

        var app = FakeSubmitApp{ .alloc = base };
        defer app.deinit();
        app.input_runtime.paste.begin(.composer, std.math.maxInt(usize));
        try app.input_runtime.paste.ingestDecodedSlice(base, large_paste);

        var failing = std.testing.FailingAllocator.init(base, .{ .fail_index = fail_index });
        app.alloc = failing.allocator();
        if (Runtime(FakeSubmitApp).finishPaste(&app, (&app).agent(), 4096)) |_| {
            app.alloc = base;
            debug_trace.shutdown();
            if (saw_failure) break;
            continue;
        } else |err| {
            app.alloc = base;
            try std.testing.expectEqual(error.OutOfMemory, err);
            saw_failure = true;
            try std.testing.expectEqual(paste_framing.Owner.none, app.input_runtime.paste.owner);
            try std.testing.expectEqualStrings("", app.input_runtime.edit_state.input.items);
            try std.testing.expectEqual(@as(usize, 0), app.input_runtime.entities.pasted_blocks.items.len);
            try std.testing.expectEqual(@as(usize, 1), app.input_runtime.entities.next_paste_id);
            try std.testing.expectEqual(@as(usize, 0), app.input_runtime.paste.buffer.items.len);
            debug_trace.shutdown();

            const trace = try readTraceFileForTest(base, trace_path);
            defer base.free(trace);
            const needle = try base.print(
                "composer paste dropped bytes={d} reason=finalize_failed error=OutOfMemory",
                .{large_paste.len},
            );
            defer base.free(needle);
            try std.testing.expect(std.mem.find(u8, trace, needle) != null);
        }
    }
    try std.testing.expect(saw_failure);
}

test "app_input_runtime composer paste finalization failure clears inactive state" {
    const base = testing_allocator.no_resize;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(base, tmp.dir, ".");
    defer base.free(root);
    const trace_path = try std.Io.Dir.path.join(base, &.{ root, "finalize-failed-paste.log" });
    defer base.free(trace_path);

    debug_trace.resetForTest();
    defer debug_trace.resetForTest();
    try debug_trace.configureForTestWithScopes(base, trace_path, "input");

    var app = FakeSubmitApp{ .alloc = base };
    defer app.deinit();
    app.input_runtime.paste.begin(.composer, std.math.maxInt(usize));
    try app.input_runtime.paste.ingestDecodedSlice(base, "pending");

    var failing = std.testing.FailingAllocator.init(base, .{ .fail_index = 0 });
    app.alloc = failing.allocator();
    try std.testing.expectError(error.OutOfMemory, Runtime(FakeSubmitApp).finishPaste(&app, (&app).agent(), 4096));
    app.alloc = base;

    try std.testing.expectEqual(paste_framing.Owner.none, app.input_runtime.paste.owner);
    try std.testing.expectEqual(@as(usize, 0), app.input_runtime.paste.buffer.items.len);
    try Runtime(FakeSubmitApp).finishPaste(&app, (&app).agent(), 4096);
    debug_trace.shutdown();

    const trace = try readTraceFileForTest(base, trace_path);
    defer base.free(trace);
    try std.testing.expect(std.mem.find(u8, trace, "composer paste dropped bytes=7 reason=finalize_failed error=OutOfMemory") != null);
}

test "app input bridge installs durable history into the unified input owner" {
    const alloc = std.testing.allocator;
    var app = FakeSubmitApp{ .alloc = alloc };
    defer app.deinit();
    const Entry = @import("../session/prompt_history_store.zig").LoadedPromptHistoryEntry;
    var entries = [_]Entry{
        .{ .text = try alloc.dupe(u8, "older") },
        .{ .text = try alloc.dupe(u8, "newer") },
    };
    defer {
        alloc.free(entries[0].text);
        alloc.free(entries[1].text);
    }

    try Runtime(FakeSubmitApp).installPromptHistory(&app, &entries);

    try std.testing.expectEqual(@as(usize, 2), app.input_runtime.composer_history.count());
    try std.testing.expectEqualStrings("older", app.input_runtime.composer_history.entryText(0).?);
    try std.testing.expectEqualStrings("newer", app.input_runtime.composer_history.entryText(1).?);
}

test "app input bridge loads the most recent durable history in chronological order" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);

    var seed = try prompt_history_store.Store.initFromHome(alloc, home);
    defer seed.deinit(alloc);
    for (0..101) |index| {
        var text_buf: [32]u8 = undefined;
        const text = try std.mem.print(&text_buf, "prompt-{d}", .{index});
        _ = try seed.append(alloc, @intCast(index), "/tmp/workspace", text);
    }

    var app = FakeSubmitApp{ .alloc = alloc };
    defer app.deinit();
    _ = try app.prompt_history.initialize(alloc, home, true, true);

    try Runtime(FakeSubmitApp).loadAndInstallPromptHistory(&app);

    try std.testing.expectEqual(@as(usize, 100), app.prompt_history.loaded_count);
    try std.testing.expectEqual(@as(usize, 100), app.input_runtime.composer_history.count());
    try std.testing.expectEqualStrings("prompt-1", app.input_runtime.composer_history.entryText(0).?);
    try std.testing.expectEqualStrings("prompt-100", app.input_runtime.composer_history.entryText(99).?);
}

fn pendingManualCodeDecodedTestPoll(
    _: ?*anyopaque,
    _: std.mem.Allocator,
    _: @import("../auth/oauth_transport.zig").Provider,
    _: @import("../auth/oauth.zig").Metadata,
    _: []const u8,
    _: []const u8,
    _: *std.atomic.Value(bool),
    _: std.Io.Clock.Timestamp,
) !@import("../auth/oauth.zig").PollResult {
    return .pending;
}

fn acceptManualCodeDecodedTest(_: ?*anyopaque, _: std.mem.Allocator, _: []const u8) !void {}

fn enterPendingDecodedTestSignIn(app: *RoutingFakeApp, alloc: std.mem.Allocator) !void {
    try enterPendingTestSignIn(app, alloc, true);
}

/// A device sign-in that waits for its token. With `accepts_manual_code`, the
/// person may also paste the code, as a Codex or Google sign-in takes it.
fn enterPendingTestSignIn(app: *RoutingFakeApp, alloc: std.mem.Allocator, accepts_manual_code: bool) !void {
    const login_flow = @import("../auth/login_flow.zig");
    const prepared: login_flow.PreparedLogin = .{
        .metadata = .{
            .issuer = try alloc.dupe(u8, "https://issuer.test"),
            .device_authorization_endpoint = try alloc.dupe(u8, "https://issuer.test/authorize"),
            .token_endpoint = try alloc.dupe(u8, "https://issuer.test/token"),
        },
        .device = .{
            .device_code = try alloc.dupe(u8, "device-code"),
            .user_code = try alloc.dupe(u8, ""),
            .verification_uri = try alloc.dupe(u8, "https://issuer.test/authorize"),
            .expires_in = 300,
            .interval = 1,
        },
        .client_id = try alloc.dupe(u8, "client-id"),
    };
    try std.testing.expect(try app.auth.sign_in_flow.startPrepared(alloc, prepared, .{
        .poll = .{ .poll_device_token = pendingManualCodeDecodedTestPoll },
        .submit_manual_code = if (accepts_manual_code) acceptManualCodeDecodedTest else null,
    }));
    app.auth.picker_active = true;
    app.auth.picker_stage = .sign_in;
    app.auth.sign_in_source = .grok_subscription;
}

test "app_input_runtime decoded paste matches bracketed paste in composer for short and long text" {
    const alloc = std.testing.allocator;
    const paste_rt = input_paste_runtime.PasteEditRuntime(RoutingFakeApp);

    // Short text
    {
        var bracketed = try RoutingFakeApp.init(alloc);
        defer bracketed.deinit();
        var decoded = try RoutingFakeApp.init(alloc);
        defer decoded.deinit();

        const short_text = "hello\r\nworld\t!";
        const framed = try std.mem.concat(alloc, u8, &.{ "\x1b[200~", short_text, "\x1b[201~" });
        defer alloc.free(framed);
        try feedRoutingBytes(&bracketed, framed);

        const target = paste_rt.pasteCaptureTarget(&decoded, (&decoded).agent(), RoutingFakeApp.input_byte_limit);
        try paste_rt.pasteDecodedText(&decoded, (&decoded).agent(), target, short_text, RoutingFakeApp.input_byte_limit);

        try std.testing.expectEqualStrings(bracketed.input_runtime.edit_state.input.items, decoded.input_runtime.edit_state.input.items);
        try std.testing.expectEqual(bracketed.input_runtime.entities.pasted_blocks.items.len, decoded.input_runtime.entities.pasted_blocks.items.len);
        try std.testing.expectEqual(@as(usize, 0), decoded.input_runtime.entities.pasted_blocks.items.len);
    }

    // Long multi-line text
    {
        var bracketed = try RoutingFakeApp.init(alloc);
        defer bracketed.deinit();
        var decoded = try RoutingFakeApp.init(alloc);
        defer decoded.deinit();

        const long_text = try alloc.alloc(u8, paste_blocks.large_paste_char_threshold + 1);
        defer alloc.free(long_text);
        for (long_text, 0..) |*byte, index| byte.* = if (index % 80 == 79) '\n' else 'x';

        const framed = try std.mem.concat(alloc, u8, &.{ "\x1b[200~", long_text, "\x1b[201~" });
        defer alloc.free(framed);
        try feedRoutingBytes(&bracketed, framed);

        const target = paste_rt.pasteCaptureTarget(&decoded, (&decoded).agent(), RoutingFakeApp.input_byte_limit);
        try paste_rt.pasteDecodedText(&decoded, (&decoded).agent(), target, long_text, RoutingFakeApp.input_byte_limit);

        try std.testing.expectEqualStrings(bracketed.input_runtime.edit_state.input.items, decoded.input_runtime.edit_state.input.items);
        try std.testing.expectEqual(@as(usize, 1), bracketed.input_runtime.entities.pasted_blocks.items.len);
        try std.testing.expectEqual(@as(usize, 1), decoded.input_runtime.entities.pasted_blocks.items.len);
        try std.testing.expectEqualStrings(
            bracketed.input_runtime.entities.pasted_blocks.items[0].text,
            decoded.input_runtime.entities.pasted_blocks.items[0].text,
        );
    }
}

test "app_input_runtime decoded paste keeps embedded end marker except esc unlike bracketed paste" {
    const alloc = std.testing.allocator;
    const paste_rt = input_paste_runtime.PasteEditRuntime(RoutingFakeApp);
    const payload = "before\x1b[201~after";

    var bracketed = try RoutingFakeApp.init(alloc);
    defer bracketed.deinit();
    const framed = "\x1b[200~" ++ payload ++ "\x1b[201~";
    try feedRoutingBytes(&bracketed, framed);
    try std.testing.expectEqualStrings("before", bracketed.input_runtime.edit_state.input.items);
    try std.testing.expectEqual(@as(usize, 1), bracketed.notice_write_count);

    var decoded = try RoutingFakeApp.init(alloc);
    defer decoded.deinit();
    const target = paste_rt.pasteCaptureTarget(&decoded, (&decoded).agent(), RoutingFakeApp.input_byte_limit);
    try paste_rt.pasteDecodedText(&decoded, (&decoded).agent(), target, payload, RoutingFakeApp.input_byte_limit);

    try std.testing.expectEqualStrings("before[201~after", decoded.input_runtime.edit_state.input.items);
    try std.testing.expectEqual(@as(usize, 0), decoded.notice_write_count);
    try std.testing.expectEqual(paste_framing.Owner.none, decoded.input_runtime.paste.owner);
}

test "app_input_runtime decoded paste routes to question freeform and approval amendment" {
    const alloc = std.testing.allocator;
    const paste_rt = input_paste_runtime.PasteEditRuntime(RoutingFakeApp);

    // Question freeform: tabs become spaces
    {
        var app = try RoutingFakeApp.init(alloc);
        defer app.deinit();
        const opts = [_]types.QuestionOption{
            .{ .label = "Alpha", .description = null },
            .{ .label = "Beta", .description = null },
        };
        const entries = [_]types.QuestionBatchEntry{
            .{ .question = "Continue?", .options = &opts },
        };
        try app.agent().question_prompt.syncFrom(alloc, &entries);
        app.agent().question_prompt.moveChoice(-1);

        const target = paste_rt.pasteCaptureTarget(&app, (&app).agent(), RoutingFakeApp.input_byte_limit);
        try std.testing.expectEqual(paste_framing.Owner.question_freeform, target.owner);
        try paste_rt.pasteDecodedText(&app, (&app).agent(), target, "first\rsecond\tvalue\x03", RoutingFakeApp.input_byte_limit);

        try std.testing.expectEqual(paste_framing.Owner.none, app.input_runtime.paste.owner);
        try std.testing.expectEqualStrings("first\nsecond value", app.agent().question_prompt.entries.items[0].freeform_buffer.items);
        try std.testing.expectEqual(@as(usize, 0), app.input_runtime.edit_state.input.items.len);
        try std.testing.expect(app.shell.render_requests.hasReason(.modal));
    }

    // Approval amendment
    {
        var app = try RoutingFakeApp.init(alloc);
        defer app.deinit();
        try std.testing.expect(try app.agent().approval_prompt.syncRequest(alloc, .{ .label = "shell.run npm test" }));
        try feedRoutingBytes(&app, "\t");
        try std.testing.expect(app.agent().approval_prompt.isAmending());

        const target = paste_rt.pasteCaptureTarget(&app, (&app).agent(), RoutingFakeApp.input_byte_limit);
        try std.testing.expectEqual(paste_framing.Owner.approval_amendment, target.owner);
        try paste_rt.pasteDecodedText(&app, (&app).agent(), target, "line1\r\nline2\t\x1b[201~tail\x03", RoutingFakeApp.input_byte_limit);

        try std.testing.expectEqual(paste_framing.Owner.none, app.input_runtime.paste.owner);
        try std.testing.expectEqual(@as(usize, 0), app.input_runtime.edit_state.input.items.len);
        try std.testing.expectEqualStrings("line1 line2 [201~tail", app.agent().approval_prompt.decision.selectedDraft());
        try std.testing.expect(app.shell.render_requests.hasReason(.modal));
    }
}

test "app_input_runtime decoded paste with decision prompt open drops with trace and leaves prompt open" {
    const alloc = std.testing.allocator;
    const paste_rt = input_paste_runtime.PasteEditRuntime(RoutingFakeApp);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const trace_path = try std.Io.Dir.path.join(alloc, &.{ root, "decoded-decision-paste.log" });
    defer alloc.free(trace_path);

    debug_trace.resetForTest();
    defer debug_trace.resetForTest();
    try debug_trace.configureForTestWithScopes(alloc, trace_path, "input");

    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    try std.testing.expect(try app.agent().approval_prompt.syncRequest(alloc, .{ .label = "shell.run npm test" }));

    const payload = "typing\t\r\n\x03";
    const target = paste_rt.pasteCaptureTarget(&app, (&app).agent(), RoutingFakeApp.input_byte_limit);
    try std.testing.expectEqual(paste_framing.Owner.decision_prompt, target.owner);
    try paste_rt.pasteDecodedText(&app, (&app).agent(), target, payload, RoutingFakeApp.input_byte_limit);

    try std.testing.expectEqual(paste_framing.Owner.none, app.input_runtime.paste.owner);
    try std.testing.expect(app.agent().approval_prompt.isActive());
    try std.testing.expect(app.agent().worker.submitted_permission == null);
    try std.testing.expectEqual(@as(usize, 0), app.input_runtime.edit_state.input.items.len);
    debug_trace.shutdown();

    const trace = try readTraceFileForTest(alloc, trace_path);
    defer alloc.free(trace);
    const needle = try alloc.print("decision prompt paste dropped bytes={d} reason=decision_prompt_active", .{payload.len});
    defer alloc.free(needle);
    try std.testing.expect(std.mem.find(u8, trace, needle) != null);
}

test "app_input_runtime decoded paste over composer limit shows limit notice and preserves draft" {
    const alloc = std.testing.allocator;
    const paste_rt = input_paste_runtime.PasteEditRuntime(RoutingFakeApp);
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    try app.input_runtime.textReplacementState().replace(alloc, "keep");

    const target = paste_rt.pasteCaptureTarget(&app, (&app).agent(), 6);
    try std.testing.expectEqual(paste_framing.Owner.composer, target.owner);
    try std.testing.expectEqual(@as(usize, 2), target.buffer_limit);
    try paste_rt.pasteDecodedText(&app, (&app).agent(), target, "xyz", 6);

    try std.testing.expectEqualStrings("keep", app.input_runtime.edit_state.input.items);
    try std.testing.expectEqual(paste_framing.Owner.none, app.input_runtime.paste.owner);
    try std.testing.expectEqual(@as(usize, 1), app.notice_write_count);
    try std.testing.expectEqualStrings("input", app.notice_topic.items);
    try std.testing.expectEqual(types.NoticeTone.@"error", app.notice_tone);
    try std.testing.expectEqualStrings(
        "That edit exceeds the local prompt safety limit and was not applied.",
        app.notice_body.items,
    );
}

test "app_input_runtime decoded paste reaches auth code input and zeroes paste buffer" {
    const alloc = std.testing.allocator;
    const paste_rt = input_paste_runtime.PasteEditRuntime(RoutingFakeApp);
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    try enterPendingDecodedTestSignIn(&app, alloc);
    try std.testing.expect(app.auth.toggleSignInCodeEntry());
    try std.testing.expect(app.auth.signInCodeEntryActive());

    const target = paste_rt.pasteCaptureTarget(&app, (&app).agent(), RoutingFakeApp.input_byte_limit);
    try std.testing.expectEqual(paste_framing.Owner.auth_code, target.owner);
    try paste_rt.pasteDecodedText(&app, (&app).agent(), target, "secret-auth-code", RoutingFakeApp.input_byte_limit);

    try std.testing.expectEqualStrings("secret-auth-code", app.auth.sign_in_code_input.items);
    try std.testing.expectEqual(@as(usize, 16), app.auth.pickerView().sign_in_code_mask_count);
    try std.testing.expectEqual(@as(usize, 0), app.input_runtime.edit_state.input.items.len);
    try std.testing.expectEqual(paste_framing.Owner.none, app.input_runtime.paste.owner);
    try std.testing.expect(app.input_runtime.paste.buffer.capacity > 0);
    for (app.input_runtime.paste.buffer.allocatedSlice()) |byte| {
        try std.testing.expectEqual(@as(u8, 0), byte);
    }
}

test "app_input_runtime decoded paste empty traces without opening paste or reading clipboard" {
    const alloc = std.testing.allocator;
    const paste_rt = input_paste_runtime.PasteEditRuntime(RoutingFakeApp);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const trace_path = try std.Io.Dir.path.join(alloc, &.{ root, "decoded-empty-paste.log" });
    defer alloc.free(trace_path);

    debug_trace.resetForTest();
    defer debug_trace.resetForTest();
    try debug_trace.configureForTestWithScopes(alloc, trace_path, "input");

    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    const target = paste_rt.pasteCaptureTarget(&app, (&app).agent(), RoutingFakeApp.input_byte_limit);
    try paste_rt.pasteDecodedText(&app, (&app).agent(), target, "", RoutingFakeApp.input_byte_limit);

    try std.testing.expectEqual(@as(usize, 0), app.clipboard_image_reads);
    try std.testing.expectEqual(paste_framing.Owner.none, app.input_runtime.paste.owner);
    debug_trace.shutdown();

    const trace = try readTraceFileForTest(alloc, trace_path);
    defer alloc.free(trace);
    try std.testing.expect(std.mem.find(u8, trace, "decoded paste empty") != null);
}

test "app_input_runtime decoded paste with only control bytes skips clipboard check and shows notice" {
    const alloc = std.testing.allocator;
    const paste_rt = input_paste_runtime.PasteEditRuntime(RoutingFakeApp);
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();

    const target = paste_rt.pasteCaptureTarget(&app, (&app).agent(), RoutingFakeApp.input_byte_limit);
    try paste_rt.pasteDecodedText(&app, (&app).agent(), target, "\x01\x1b", RoutingFakeApp.input_byte_limit);

    try std.testing.expectEqual(@as(usize, 0), app.clipboard_image_reads);
    try std.testing.expectEqualStrings("", app.input_runtime.edit_state.input.items);
    try std.testing.expectEqual(@as(usize, 1), app.notice_write_count);
    try std.testing.expectEqualStrings(
        "Pasted text contains unsupported bytes and was not added to the draft.",
        app.notice_body.items,
    );
}

test "app_input_runtime decoded paste zeroes auth code paste buffer on invalid input" {
    const alloc = std.testing.allocator;
    const paste_rt = input_paste_runtime.PasteEditRuntime(RoutingFakeApp);
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    try enterPendingDecodedTestSignIn(&app, alloc);
    try std.testing.expect(app.auth.toggleSignInCodeEntry());

    const target = paste_rt.pasteCaptureTarget(&app, (&app).agent(), RoutingFakeApp.input_byte_limit);
    try paste_rt.pasteDecodedText(&app, (&app).agent(), target, "bad code", RoutingFakeApp.input_byte_limit);

    try std.testing.expectEqual(@as(usize, 0), app.auth.sign_in_code_input.items.len);
    try std.testing.expectEqual(paste_framing.Owner.none, app.input_runtime.paste.owner);
    try std.testing.expect(app.input_runtime.paste.buffer.capacity > 0);
    for (app.input_runtime.paste.buffer.allocatedSlice()) |byte| {
        try std.testing.expectEqual(@as(u8, 0), byte);
    }
}

test "app_input_runtime bracketed control-only paste into auth code entry traces the drop and keeps the secret zeroed" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const trace_path = try std.Io.Dir.path.join(alloc, &.{ root, "auth-code-control-paste.log" });
    defer alloc.free(trace_path);

    debug_trace.resetForTest();
    defer debug_trace.resetForTest();
    try debug_trace.configureForTestWithScopes(alloc, trace_path, "input");

    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    try enterPendingDecodedTestSignIn(&app, alloc);
    try std.testing.expect(app.auth.toggleSignInCodeEntry());

    // The rejected code leaves retained, zeroed capacity for the control-only paste to reuse.
    try feedRoutingBytes(&app, "\x1b[200~bad code\x1b[201~");
    try feedRoutingBytes(&app, "\x1b[200~\x01\x02\x1b[201~");

    try std.testing.expectEqual(@as(usize, 0), app.auth.sign_in_code_input.items.len);
    try std.testing.expectEqual(paste_framing.Owner.none, app.input_runtime.paste.owner);
    try std.testing.expectEqualStrings("The authorization code is invalid.", app.notice_body.items);
    try std.testing.expect(app.input_runtime.paste.buffer.capacity > 0);
    for (app.input_runtime.paste.buffer.allocatedSlice()) |byte| {
        try std.testing.expectEqual(@as(u8, 0), byte);
    }
    debug_trace.shutdown();

    const trace = try readTraceFileForTest(alloc, trace_path);
    defer alloc.free(trace);
    try std.testing.expect(std.mem.find(u8, trace, "authorization code paste dropped bytes=2 reason=unsupported_bytes") != null);
    // Two dropped pastes, the bad code and the control bytes, write one drop
    // trace each.
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, trace, "authorization code paste dropped bytes=8 reason=session_reset"));
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, trace, "paste dropped"));
}

test "app_input_runtime mouse and paste ingress update the idle upgrade quiet timestamp" {
    const alloc = std.testing.allocator;
    var app = try RoutingFakeApp.init(alloc);
    defer app.deinit();
    const limits: paste_framing.InputLimits = .{};

    app.upgrader.last_user_input_ms = 1_000;
    _ = try Runtime(RoutingFakeApp).handleTerminalInputIngressWithLimits(
        &app,
        .{ .event = .{ .action = .{ .action = .ignore } } },
        limits,
        100,
    );
    try std.testing.expectEqual(@as(?i64, 1_000), app.upgrader.last_user_input_ms);

    _ = try Runtime(RoutingFakeApp).handleTerminalInputIngressWithLimits(
        &app,
        .{ .event = .{ .action = .{ .action = .{ .mouse_wheel = .down } } } },
        limits,
        100,
    );
    const after_mouse = app.upgrader.last_user_input_ms.?;
    try std.testing.expect(after_mouse > 1_000);

    app.upgrader.last_user_input_ms = 2_000;
    app.input_runtime.paste.begin(.composer, limits.composer_bytes);
    _ = try Runtime(RoutingFakeApp).handleTerminalInputIngressWithLimits(
        &app,
        .{ .event = .{ .paste_byte = 'a' } },
        limits,
        100,
    );
    try std.testing.expect(app.upgrader.last_user_input_ms.? > 2_000);
}

test "FXC-2205: app.mcp-only probes work without mcpHostMenuKey" {
    const McpOnlyFakeApp = struct {
        alloc: std.mem.Allocator,
        input_runtime: core_input_runtime.Runtime = .{},
        shell: struct {
            render_requests: RenderRequests = .{},
            const RenderRequests = struct {
                pub fn request(_: *@This(), _: anytype) void {}
            };
        } = .{},
        mcp: McpProbe = .{},

        const McpProbe = struct {
            active: bool = true,
            active_calls: usize = 0,
            close_calls: usize = 0,
            filter_calls: usize = 0,
            last_filter: [32]u8 = undefined,
            last_filter_len: usize = 0,

            pub fn hostMenuActive(self: *@This()) bool {
                self.active_calls += 1;
                return self.active;
            }

            pub fn closeHostMenu(self: *@This()) void {
                self.close_calls += 1;
                self.active = false;
            }

            pub fn hostMenuFilterChanged(self: *@This(), query: []const u8) void {
                self.filter_calls += 1;
                const len = @min(query.len, self.last_filter.len);
                @memcpy(self.last_filter[0..len], query[0..len]);
                self.last_filter_len = len;
            }
        };
    };

    const alloc = std.testing.allocator;
    var app: McpOnlyFakeApp = .{ .alloc = alloc };
    defer app.input_runtime.deinit(alloc);

    try app.input_runtime.edit_state.input.appendSlice(alloc, "gh");
    Runtime(McpOnlyFakeApp).syncMcpHostMenu(&app);
    try std.testing.expectEqual(@as(usize, 1), app.mcp.filter_calls);
    try std.testing.expectEqualStrings("gh", app.mcp.last_filter[0..app.mcp.last_filter_len]);

    // This app has no agents, so its agent type is empty.
    var no_agent: Runtime(McpOnlyFakeApp).AppAgent = .{};
    try std.testing.expect(Runtime(McpOnlyFakeApp).exitComposerMenuIfActive(&app, &no_agent, "ctrl_c"));
    try std.testing.expectEqual(@as(usize, 1), app.mcp.close_calls);
    try std.testing.expect(!app.mcp.active);
    try std.testing.expectEqual(@as(usize, 0), app.input_runtime.edit_state.input.items.len);

    app.mcp.active = true;
    try app.input_runtime.edit_state.input.appendSlice(alloc, "mcp");
    try std.testing.expect(app_worker_runtime.Runtime(McpOnlyFakeApp).giveBackBorrowedComposer(&app, "failed_prompt_restored"));
    try std.testing.expectEqual(@as(usize, 2), app.mcp.close_calls);
    try std.testing.expect(!app.mcp.active);
    try std.testing.expectEqual(@as(usize, 0), app.input_runtime.edit_state.input.items.len);
    try std.testing.expect(app.mcp.active_calls >= 2);
}
