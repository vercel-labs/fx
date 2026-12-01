const std = @import("std");
const command_specs = @import("../slash_commands/command_specs.zig");
const settings_catalog = @import("../config/settings_catalog.zig");
const effort_menu = @import("effort_menu.zig");
const model_capabilities = @import("../config/model_capabilities.zig");
const types = @import("../shared/types.zig");
const info_panel = @import("info_panel.zig");
const usage_menu = @import("../session/usage_menu.zig");
const workspace_menu = @import("../workspace/workspace_menu.zig");
const composer_deletion = @import("composer_deletion.zig");
const composer_insertion = @import("composer_insertion.zig");
const composer_kill_ring = @import("composer_kill_ring.zig");
const composer_line_continuation = @import("composer_line_continuation.zig");
const composer_replacement = @import("composer_replacement.zig");
const composer_selection = @import("composer_selection.zig");
const composer_skill_binding = @import("composer_skill_binding.zig");
const composer_text_replacement = @import("composer_text_replacement.zig");
const composer_undo = @import("composer_undo.zig");
const debug_trace = @import("../shared/debug_trace.zig");
const pasted_blocks = @import("pasted_blocks.zig");
const composer_history = @import("composer_history.zig");
const composer_stash = @import("composer_stash.zig");
const edit_history = @import("edit_history.zig");
const editor_state = @import("editor_state.zig");
const gesture_state = @import("gesture_state.zig");
const horizontal_navigation = @import("horizontal_navigation.zig");
const input_action = @import("input_action.zig");
const input_limit_rejection = @import("input_limit_rejection.zig");
const input_reset = @import("input_reset.zig");
const kill_ring = @import("kill_ring.zig");
const paste_framing = @import("paste_framing.zig");
const picker_state = @import("picker_state.zig");
const registered_entities = @import("registered_entities.zig");
const text_scalar = @import("text_scalar.zig");
const vertical_navigation = @import("vertical_navigation.zig");

const Allocator = std.mem.Allocator;
const ImageBlocks = kill_ring.ImageBlocks;

pub const Runtime = struct {
    edit_state: editor_state.State = .{},
    slash_menu_categories: bool = true,
    picker: picker_state.State = .{},
    help_menu: command_specs.HelpMenu = .{},
    settings_menu: settings_catalog.Menu = .{},
    statusline_menu: settings_catalog.StatuslineMenu = .{},
    info_panel: info_panel.State = .{},
    effort_menu: effort_menu.State = .{},
    usage_menu: usage_menu.State = .{},
    workspace_menu: workspace_menu.State = .{},
    composer_history: composer_history.State = .{},
    paste: paste_framing.State = .{},
    /// Set while the sign-in or key picker reads a bracketed paste as its
    /// own keys: it took the paste start, so no paste capture opened. The
    /// rest of the paste stays the picker's until its end marker, even when
    /// a prompt shows meanwhile.
    auth_picker_paste: bool = false,
    entities: registered_entities.State = .{},
    text_scalar: text_scalar.State = .{},
    gestures: gesture_state.State = .{},
    input_limit_rejection: input_limit_rejection.State = .{},
    kill_ring: kill_ring.State = .{},
    edit_history: edit_history.State = .{},
    vertical_navigation: vertical_navigation.State = .{},
    /// Set while the Ctrl+P model picker borrows the composer: first as the
    /// catalog's query box, then for its inline effort and fast stages. Holds
    /// the draft the composer is restored to when that flow ends.
    model_picker_draft: ?composer_stash.State = null,
    /// Set while a card's "Change model" opens the model picker for a
    /// subagent, which borrows the composer as its query box. Holds the
    /// person's draft until the pick or the picker's close gives it back.
    card_model_picker_draft: ?composer_stash.State = null,
    /// Set while `/usage` opens over an existing composer draft (e.g. via a
    /// personal shortcut) and borrows the composer as its search box.
    usage_draft: ?composer_stash.State = null,
    /// The draft the composer held when the `/effort` menu opened. The menu
    /// borrows the composer as its query box and gives the draft back when
    /// it closes, as the model picker shortcut does.
    effort_menu_draft: ?composer_stash.State = null,
    /// Set while the help menu opens over a draft (e.g. via a personal
    /// shortcut) and borrows the composer as its query box.
    help_menu_draft: ?composer_stash.State = null,

    pub fn initInto(self: *Runtime) void {
        const runtime_info = @typeInfo(Runtime).@"struct";
        inline for (runtime_info.field_names, runtime_info.field_types, runtime_info.field_attrs) |field_name, field_type, field_attrs| {
            if (comptime std.mem.eql(u8, field_name, "picker")) continue;
            @field(self.*, field_name) = field_attrs.defaultValue(field_type).?;
        }
        self.picker.initInto();
    }

    pub fn deinit(self: *Runtime, alloc: Allocator) void {
        input_reset.resetPendingTextScalarWithTrace(&self.text_scalar, "shutdown");
        self.paste.deinit(alloc);
        self.info_panel.close();
        self.effort_menu.close(alloc);
        self.usage_menu.close();
        self.edit_state.deinit(alloc);
        self.picker.deinit(alloc);
        self.composer_history.deinit(alloc);
        self.entities.deinit(alloc);
        self.kill_ring.deinit(alloc);
        self.edit_history.deinit(alloc);
        if (self.model_picker_draft) |*draft| draft.deinit(alloc);
        if (self.card_model_picker_draft) |*draft| draft.deinit(alloc);
        if (self.usage_draft) |*draft| draft.deinit(alloc);
        if (self.effort_menu_draft) |*draft| draft.deinit(alloc);
        if (self.help_menu_draft) |*draft| draft.deinit(alloc);
    }

    /// Opens the help menu and sets a draft aside, so the menu's query starts
    /// empty and the draft comes back when it closes. A typed `/help` opens
    /// over an empty composer and sets nothing aside.
    pub fn openHelpMenu(self: *Runtime) void {
        if (!self.help_menu.active and self.help_menu_draft == null and self.composerHoldsInput()) {
            self.help_menu_draft = composer_stash.State.capture(self.composerStashView());
        }
        self.help_menu.open();
    }

    /// Closes the help menu. Its query is cleared when `clear_query` is set,
    /// as Esc does, and whenever the menu set a draft aside, which then comes
    /// back, so the query is never kept as the draft. False when the menu
    /// was not open.
    pub fn closeHelpMenu(self: *Runtime, alloc: Allocator, reason: []const u8, clear_query: bool) bool {
        if (!self.help_menu.active) return false;
        self.help_menu.close();
        if (!clear_query and self.help_menu_draft == null) return true;
        debug_trace.logf("input", "menu closed and its query cleared reason={s} menu=help query_bytes={d} pasted_blocks={d} image_tokens={d} draft_restored={}", .{
            reason,
            self.edit_state.input.items.len,
            self.entities.pasted_blocks.items.len,
            self.entities.image_tokens.items.len,
            self.help_menu_draft != null,
        });
        self.inputResetState().clearCurrent(alloc);
        pasted_blocks.clearBlocks(alloc, &self.entities.pasted_blocks);
        if (self.help_menu_draft) |*draft| {
            draft.restore(alloc, self.composerStashView());
            self.help_menu_draft = null;
        }
        return true;
    }

    /// Opens the `/effort` menu and sets the composer's draft aside, so the
    /// menu's query starts empty and the draft comes back when it closes.
    /// Leaves everything as it was when the menu cannot open.
    pub fn openEffortMenu(
        self: *Runtime,
        alloc: Allocator,
        model: []const u8,
        capabilities: model_capabilities.Capabilities,
        current: types.ReasoningEffort,
    ) Allocator.Error!void {
        try self.effort_menu.open(alloc, model, capabilities, current);
        if (self.effort_menu_draft == null) self.effort_menu_draft = composer_stash.State.capture(self.composerStashView());
    }

    /// Closes the `/effort` menu, clears its query from the composer, and
    /// gives back the draft `openEffortMenu` set aside. Every surface that
    /// takes the footer from the menu calls it first, so Enter never reaches
    /// a menu that is not on screen and the query is never kept as a draft.
    /// False when the menu was not open.
    pub fn cancelEffortMenu(self: *Runtime, alloc: Allocator, reason: []const u8) bool {
        if (!self.effort_menu.active) return false;
        debug_trace.logf("input", "effort menu closed and its query cleared reason={s} query_bytes={d} pasted_blocks={d} image_tokens={d} skill_tokens={d} draft_restored={}", .{
            reason,
            self.edit_state.input.items.len,
            self.entities.pasted_blocks.items.len,
            self.entities.image_tokens.items.len,
            self.entities.skill_tokens.items.len,
            self.effort_menu_draft != null,
        });
        self.effort_menu.close(alloc);
        self.inputResetState().clearCurrent(alloc);
        pasted_blocks.clearBlocks(alloc, &self.entities.pasted_blocks);
        if (self.effort_menu_draft) |*draft| {
            draft.restore(alloc, self.composerStashView());
            self.effort_menu_draft = null;
        }
        return true;
    }

    /// Gives back the draft a Ctrl+P model picker flow set aside, dropping
    /// the flow's query and stage. False when no flow holds a draft.
    pub fn restoreShortcutModelPickerDraft(self: *Runtime, alloc: Allocator) bool {
        if (self.model_picker_draft) |*draft| {
            self.inputResetState().clearCurrent(alloc);
            draft.restore(alloc, self.composerStashView());
            self.model_picker_draft = null;
            return true;
        }
        return false;
    }

    /// Sets the person's draft aside so the model picker a card's "Change
    /// model" opens can use the composer as its query box.
    pub fn stashModelPickerDraft(self: *Runtime) void {
        if (self.card_model_picker_draft != null) return;
        self.card_model_picker_draft = composer_stash.State.capture(self.composerStashView());
    }

    /// Gives the draft set aside above back verbatim, text, cursor and
    /// selection, and drops whatever the picker left in the composer. False
    /// when no draft waits.
    pub fn restoreModelPickerDraft(self: *Runtime, alloc: Allocator) bool {
        var draft = self.card_model_picker_draft orelse return false;
        self.card_model_picker_draft = null;
        draft.restore(alloc, self.composerStashView());
        return true;
    }

    pub fn stashUsageDraft(self: *Runtime) void {
        if (self.usage_draft != null) return;
        if (!self.composerHoldsInput()) return;
        self.usage_draft = composer_stash.State.capture(self.composerStashView());
    }

    pub fn restoreUsageDraft(self: *Runtime, alloc: Allocator) bool {
        var draft = self.usage_draft orelse return false;
        self.usage_draft = null;
        draft.restore(alloc, self.composerStashView());
        return true;
    }

    pub fn closeUsageMenuClearingQuery(self: *Runtime, alloc: Allocator, reason: []const u8) bool {
        if (!self.usage_menu.active) return false;
        debug_trace.logf("input", "usage menu closed and its query cleared reason={s} query_bytes={d} pasted_blocks={d} image_tokens={d} draft_restored={}", .{
            reason,
            self.edit_state.input.items.len,
            self.entities.pasted_blocks.items.len,
            self.entities.image_tokens.items.len,
            self.usage_draft != null,
        });
        self.usage_menu.close();
        self.inputResetState().clearCurrent(alloc);
        pasted_blocks.clearBlocks(alloc, &self.entities.pasted_blocks);
        if (self.usage_draft) |*draft| {
            draft.restore(alloc, self.composerStashView());
            self.usage_draft = null;
        }
        return true;
    }

    pub fn hasActiveMenu(self: *const Runtime) bool {
        return self.help_menu.active or
            self.settings_menu.active or
            self.statusline_menu.active or
            self.info_panel.active or
            self.effort_menu.active or
            self.usage_menu.active or
            self.workspace_menu.active;
    }

    pub fn hasStashedDraft(self: *const Runtime) bool {
        if (self.model_picker_draft) |*draft| {
            if (draft.holdsInput()) return true;
        }
        if (self.card_model_picker_draft) |*draft| {
            if (draft.holdsInput()) return true;
        }
        if (self.usage_draft) |*draft| {
            if (draft.holdsInput()) return true;
        }
        if (self.effort_menu_draft) |*draft| {
            if (draft.holdsInput()) return true;
        }
        if (self.help_menu_draft) |*draft| {
            if (draft.holdsInput()) return true;
        }
        return false;
    }

    /// True when the composer holds something the person typed or attached,
    /// including a draft that history browsing set aside behind it.
    pub fn composerHoldsInput(self: *const Runtime) bool {
        return composer_stash.State.composerHoldsInput(&self.edit_state, &self.entities, &self.composer_history);
    }

    pub fn composerStashView(self: *Runtime) composer_stash.State.ComposerView {
        return .{
            .edit = &self.edit_state,
            .entities = &self.entities,
            .edit_history = &self.edit_history,
            .vertical_navigation = &self.vertical_navigation,
            .composer_history = &self.composer_history,
        };
    }

    pub fn inputResetState(self: *Runtime) input_reset.State {
        return .{
            .edit = &self.edit_state,
            .picker = &self.picker,
            .composer_history = &self.composer_history,
            .paste = &self.paste,
            .entities = &self.entities,
            .text_scalar = &self.text_scalar,
            .gestures = &self.gestures,
            .input_limit_rejection = &self.input_limit_rejection,
            .kill_ring = &self.kill_ring,
            .edit_history = &self.edit_history,
            .vertical_navigation = &self.vertical_navigation,
        };
    }

    pub fn insertionState(self: *Runtime) composer_insertion.State {
        return .{
            .edit = &self.edit_state,
            .history = &self.edit_history,
            .picker = &self.picker,
            .entities = &self.entities,
            .vertical_navigation = &self.vertical_navigation,
            .input_limit_rejection = &self.input_limit_rejection,
        };
    }

    pub fn selectionState(self: *Runtime) composer_selection.State {
        return .{ .insertion = self.insertionState() };
    }

    pub fn replacementState(
        self: *Runtime,
        images: ?*ImageBlocks,
    ) composer_replacement.State {
        return .{
            .insertion = self.insertionState(),
            .images = images,
        };
    }

    pub fn deletionState(
        self: *Runtime,
        images: ?*ImageBlocks,
    ) composer_deletion.State {
        return .{ .replacement = self.replacementState(images) };
    }

    pub fn undoState(self: *Runtime) composer_undo.State {
        return .{
            .edit = &self.edit_state,
            .history = &self.edit_history,
            .picker = &self.picker,
            .entities = &self.entities,
            .vertical_navigation = &self.vertical_navigation,
            .input_limit_rejection = &self.input_limit_rejection,
        };
    }

    pub fn killRingState(
        self: *Runtime,
        images: ?*ImageBlocks,
    ) composer_kill_ring.State {
        return .{
            .ring = &self.kill_ring,
            .history = &self.edit_history,
            .active = .{
                .edit = &self.edit_state,
                .entities = &self.entities,
                .picker = &self.picker,
                .vertical_navigation = &self.vertical_navigation,
                .input_limit_rejection = &self.input_limit_rejection,
                .images = images,
            },
        };
    }

    pub fn textReplacementState(self: *Runtime) composer_text_replacement.State {
        return .{
            .edit = &self.edit_state,
            .history = &self.edit_history,
            .picker = &self.picker,
            .entities = &self.entities,
            .vertical_navigation = &self.vertical_navigation,
            .input_limit_rejection = &self.input_limit_rejection,
        };
    }

    pub fn moveInputCursor(self: *Runtime, intent: input_action.MoveIntent) bool {
        return horizontal_navigation.moveIntent(
            intent,
            &self.edit_state,
            &self.entities,
            &self.vertical_navigation,
        );
    }

    pub fn historyBoundary(self: *Runtime, alloc: Allocator) void {
        self.edit_history.reset(alloc);
    }

    pub fn lineContinuationState(self: *Runtime) composer_line_continuation.State {
        return .{
            .edit = &self.edit_state,
            .history = &self.edit_history,
            .picker = &self.picker,
            .entities = &self.entities,
            .vertical_navigation = &self.vertical_navigation,
        };
    }

    pub fn skillBindingState(self: *Runtime) composer_skill_binding.State {
        return .{ .insertion = self.insertionState() };
    }
};

test "runtime owns product input state without terminal mechanics" {
    const alloc = std.testing.allocator;
    var runtime: Runtime = .{};
    defer runtime.deinit(alloc);

    try runtime.insertionState().insertSlice(alloc, "draft", .clear);
    try std.testing.expectEqualStrings("draft", runtime.edit_state.input.items);
    try std.testing.expect(!@hasField(Runtime, "terminal_action_decoder"));
    try std.testing.expect(!@hasField(Runtime, "terminal_cursor_probe"));
}

test "closing /usage gives back a draft that history browsing set aside behind the empty composer" {
    const alloc = std.testing.allocator;
    var runtime: Runtime = .{};
    defer runtime.deinit(alloc);
    // Up recalled an entry over a typed draft, and the entry was cleared.
    try runtime.composer_history.installTextEntries(alloc, &.{"history entry"});
    runtime.composer_history.index = 0;
    runtime.composer_history.draft = .{};
    try runtime.composer_history.draft.?.text.appendSlice(alloc, "kept draft");

    runtime.stashUsageDraft();
    runtime.usage_menu.active = true;
    try std.testing.expect(runtime.closeUsageMenuClearingQuery(alloc, "escape"));

    try std.testing.expectEqualStrings("", runtime.edit_state.input.items);
    try std.testing.expectEqual(@as(?usize, 0), runtime.composer_history.index);
    const browsed = runtime.composer_history.draftView();
    try std.testing.expect(browsed != null);
    try std.testing.expectEqualStrings("kept draft", browsed.?.text);
}

test "runtime initInto preserves defaults without copying file picker scratch buffers" {
    var actual: Runtime = undefined;
    @memset(std.mem.asBytes(&actual), 0xa5);
    actual.initInto();

    var expected: Runtime = .{};
    @memset(expected.picker.file_completion.raw_query[0..], 0xa5);
    @memset(expected.picker.file_completion.lookup_query[0..], 0xa5);
    // The effort menu's options are undefined past `option_count`, so both
    // get the same defined value instead of comparing undefined bytes.
    @memset(expected.effort_menu.options[expected.effort_menu.option_count..], .auto);
    @memset(actual.effort_menu.options[actual.effort_menu.option_count..], .auto);

    try std.testing.expectEqualDeep(expected, actual);
}
