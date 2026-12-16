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
const own_draft = @import("own_draft.zig");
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
const testing_allocator = @import("../shared/testing_allocator.zig");
const ImageBlocks = kill_ring.ImageBlocks;

/// A model picker that borrows the composer as its query box: Ctrl+P, whose
/// flow runs through the catalog and its inline effort and fast stages, or
/// the `/model` picker opened for one agent's model, from a card's "Change
/// model" or that agent's worker (`model_choice_target`). The Gemini API key
/// prompt a worker opens once its Google plan's allowance runs out borrows it
/// the same way for its `/provider google api-key` line
/// (`provider_picker_runtime.openGoogleApiKeyPrompt`).
pub const ModelPicker = enum { ctrl_p, agent_choice, google_api_key };

/// The footer panels a typed command opens in the composer's place:
/// `/statusline`, the info panel, and `/workspace`.
pub const CompactCommandMenu = enum { statusline, info_panel, workspace };

/// The person's draft a model picker set aside, and that picker.
pub const ModelPickerDraft = struct {
    picker: ModelPicker,
    draft: composer_stash.State,
};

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
    /// What a stalled paste still sends, which fx drops (`paste_framing.LateRest`).
    late_paste: paste_framing.LateRest = .{},
    entities: registered_entities.State = .{},
    text_scalar: text_scalar.State = .{},
    gestures: gesture_state.State = .{},
    input_limit_rejection: input_limit_rejection.State = .{},
    kill_ring: kill_ring.State = .{},
    edit_history: edit_history.State = .{},
    vertical_navigation: vertical_navigation.State = .{},
    /// Set while a model picker borrows the composer as its query box: the
    /// person's draft, set aside once when the picker opened, and the picker
    /// that set it aside. Every close gives it back once
    /// (`giveBackModelPickerDraft`).
    model_picker_draft: ?ModelPickerDraft = null,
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
    /// Set while `/settings`, `/mcp`, a typed `/skills`, or the session
    /// picker opens over a draft, such as the images a command typed after
    /// them keeps, and borrows the composer as its query box
    /// (`setDraftAsideForQueryMenu`).
    query_menu_draft: ?composer_stash.State = null,
    /// Set when one of the menus above gives the person's draft back
    /// (`giveBack`), until the app takes it to make the `$` list follow that
    /// draft as if it were typed (`app_input_runtime.syncSkillListToGivenBackDraft`).
    draft_given_back: bool = false,

    /// The compact command menu that shows, if any. Each draws in the
    /// composer's place and takes no text.
    pub fn activeCompactCommandMenu(self: *const Runtime) ?CompactCommandMenu {
        if (self.statusline_menu.active) return .statusline;
        if (self.info_panel.active) return .info_panel;
        if (self.workspace_menu.active) return .workspace;
        return null;
    }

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
        if (self.late_paste.active()) _ = self.late_paste.end(.shutdown);
        self.info_panel.close();
        self.effort_menu.close(alloc);
        self.usage_menu.close();
        self.edit_state.deinit(alloc);
        self.picker.deinit(alloc);
        self.composer_history.deinit(alloc);
        self.entities.deinit(alloc);
        self.kill_ring.deinit(alloc);
        self.edit_history.deinit(alloc);
        if (self.model_picker_draft) |*set_aside| set_aside.draft.deinit(alloc);
        if (self.usage_draft) |*draft| draft.deinit(alloc);
        if (self.effort_menu_draft) |*draft| draft.deinit(alloc);
        if (self.help_menu_draft) |*draft| draft.deinit(alloc);
        if (self.query_menu_draft) |*draft| draft.deinit(alloc);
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

    /// Closes the help menu and clears its query, so the query is never kept
    /// as the draft, and gives back a draft the menu set aside. False when
    /// the menu was not open.
    pub fn closeHelpMenu(self: *Runtime, alloc: Allocator, reason: []const u8) bool {
        if (!self.help_menu.active) return false;
        self.help_menu.close();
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
            self.giveBack(alloc, draft);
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
            self.giveBack(alloc, draft);
            self.effort_menu_draft = null;
        }
        return true;
    }

    /// Sets the person's draft aside so `picker` can use the composer as its
    /// query box. A draft already set aside stays: it is the person's, and
    /// what the composer holds now is a picker's query.
    pub fn setDraftAsideForModelPicker(self: *Runtime, picker: ModelPicker) void {
        if (self.model_picker_draft != null) return;
        self.model_picker_draft = .{ .picker = picker, .draft = composer_stash.State.capture(self.composerStashView()) };
    }

    /// The model picker whose draft is set aside, if one is.
    pub fn modelPickerHoldingDraft(self: *const Runtime) ?ModelPicker {
        const set_aside = self.model_picker_draft orelse return null;
        return set_aside.picker;
    }

    /// Gives the set-aside draft back verbatim, text, cursor and selection,
    /// and drops whatever the picker left in the composer. False when no
    /// draft waits.
    pub fn giveBackModelPickerDraft(self: *Runtime, alloc: Allocator) bool {
        var set_aside = self.model_picker_draft orelse return false;
        self.model_picker_draft = null;
        self.inputResetState().clearCurrent(alloc);
        self.giveBack(alloc, &set_aside.draft);
        return true;
    }

    /// Sets the composer's draft aside before a menu that searches with the
    /// composer opens, so its query starts empty. A draft already set aside
    /// stays: it is the person's.
    pub fn setDraftAsideForQueryMenu(self: *Runtime) void {
        if (self.query_menu_draft != null or !self.composerHoldsInput()) return;
        self.query_menu_draft = composer_stash.State.capture(self.composerStashView());
    }

    /// Gives back the draft `setDraftAsideForQueryMenu` set aside, and drops
    /// the query the menu left in the composer. False when none waits.
    pub fn giveBackQueryMenuDraft(self: *Runtime, alloc: Allocator) bool {
        var draft = self.query_menu_draft orelse return false;
        self.query_menu_draft = null;
        self.inputResetState().clearCurrent(alloc);
        self.giveBack(alloc, &draft);
        return true;
    }

    /// Drops a draft a menu set aside, for a session change that clears the
    /// composer and its images.
    pub fn dropQueryMenuDraft(self: *Runtime, alloc: Allocator) void {
        if (self.query_menu_draft) |*draft| draft.deinit(alloc);
        self.query_menu_draft = null;
    }

    pub fn stashUsageDraft(self: *Runtime) void {
        if (self.usage_draft != null) return;
        if (!self.composerHoldsInput()) return;
        self.usage_draft = composer_stash.State.capture(self.composerStashView());
    }

    pub fn restoreUsageDraft(self: *Runtime, alloc: Allocator) bool {
        var draft = self.usage_draft orelse return false;
        self.usage_draft = null;
        self.giveBack(alloc, &draft);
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
            self.giveBack(alloc, draft);
            self.usage_draft = null;
        }
        return true;
    }

    /// Moves a draft a menu set aside back into the composer, and records
    /// that it came back. Every menu above gives its draft back here.
    fn giveBack(self: *Runtime, alloc: Allocator, draft: *composer_stash.State) void {
        draft.restore(alloc, self.composerStashView());
        self.draft_given_back = true;
    }

    /// Whether a menu gave a draft back since the last call.
    pub fn takeDraftGivenBack(self: *Runtime) bool {
        defer self.draft_given_back = false;
        return self.draft_given_back;
    }

    pub fn hasStashedDraft(self: *const Runtime) bool {
        if (self.model_picker_draft) |*set_aside| {
            if (set_aside.draft.holdsInput()) return true;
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
        if (self.query_menu_draft) |*draft| {
            if (draft.holdsInput()) return true;
        }
        return false;
    }

    /// Where the person's own unsent text is now (`own_draft.zig`): the
    /// draft a menu set aside while it borrows the box, nothing when
    /// `menu_holds_box` and no draft waits aside, or else the box.
    pub fn ownDraft(self: *const Runtime, menu_holds_box: bool) own_draft.Holder {
        const set_aside = [_]?*const composer_stash.State{
            if (self.model_picker_draft) |*picker| &picker.draft else null,
            if (self.usage_draft) |*draft| draft else null,
            if (self.effort_menu_draft) |*draft| draft else null,
            if (self.help_menu_draft) |*draft| draft else null,
            if (self.query_menu_draft) |*draft| draft else null,
        };
        for (set_aside, 0..) |maybe_draft, menu| {
            const draft = maybe_draft orelse continue;
            return .{ .set_aside = .{ .menu = @intCast(menu), .composer = .{
                .edit = &draft.edit,
                .pasted = draft.entities.pasted_blocks.items,
                .agent_tokens = draft.entities.agent_tokens.items,
                .browsing = if (draft.history_nav.index != null) .{
                    .set_aside = draft.history_nav.draftView(),
                    .recall_edited = draft.history_nav.recallEdited(draft.edit.text_revision),
                } else null,
            } } };
        }
        if (menu_holds_box) return .empty;
        return .{ .box = .{
            .edit = &self.edit_state,
            .pasted = self.entities.pasted_blocks.items,
            .agent_tokens = self.entities.agent_tokens.items,
            .browsing = if (self.composer_history.activeIndex() != null) .{
                .set_aside = self.composer_history.draftView(),
                .recall_edited = self.composer_history.recallEdited(self.edit_state.text_revision),
            } else null,
        } };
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
            .picker = &self.picker,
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

    try runtime.insertionState().insertSlice(alloc, "draft");
    try std.testing.expectEqualStrings("draft", runtime.edit_state.input.items);
    try std.testing.expect(!@hasField(Runtime, "terminal_action_decoder"));
    try std.testing.expect(!@hasField(Runtime, "terminal_cursor_probe"));
}

test "fx's exit traces the drop of a stalled paste's late rest that is still going on" {
    const alloc = std.testing.allocator;
    const io_mod = @import("../shared/io.zig");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const trace_path = try std.Io.Dir.path.join(alloc, &.{ root, "trace.log" });
    defer alloc.free(trace_path);
    debug_trace.resetForTest();
    defer debug_trace.resetForTest();
    try debug_trace.configureForTestWithScopes(alloc, trace_path, "input");

    {
        var runtime: Runtime = .{};
        defer runtime.deinit(alloc);
        runtime.late_paste.begin(.composer, 0);
        // `part2` was dropped, and one byte waits for the decoder.
        for (0..5) |_| runtime.late_paste.noteByte(1);
        runtime.late_paste.dropEvent();
        runtime.late_paste.noteByte(2);
    }

    debug_trace.shutdown();
    const zio = io_mod.getIo();
    var trace_file = try std.Io.Dir.openFileAbsolute(zio, trace_path, .{});
    defer trace_file.close(zio);
    const trace = try io_mod.readFileToEnd(alloc, &trace_file, 8192);
    defer alloc.free(trace);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, trace, "composer paste late input dropped bytes=6 reason=shutdown"));
}

fn setDraftWithSeparatedImage(runtime: *Runtime, alloc: Allocator, before: []const u8, after: []const u8) !void {
    const draft = try std.mem.concat(alloc, u8, &.{ before, "[Image #1] ", after });
    defer alloc.free(draft);
    try runtime.edit_state.setText(alloc, draft);
    _ = runtime.edit_state.setCursor(before.len + "[Image #1] ".len);
    runtime.entities.image_tokens.clearRetainingCapacity();
    try runtime.entities.image_tokens.append(alloc, .{
        .id = 1,
        .span = .{ .raw_start = before.len, .raw_end = before.len + "[Image #1]".len },
        .owns_trailing_separator = true,
    });
}

test "the space after a pasted image counts as the first space typed after it, also after an undo" {
    const alloc = std.testing.allocator;
    var runtime: Runtime = .{};
    defer runtime.deinit(alloc);
    try setDraftWithSeparatedImage(&runtime, alloc, "", "");

    try runtime.insertionState().insertByte(alloc, 'a');
    try std.testing.expectEqualStrings("[Image #1] a", runtime.edit_state.input.items);
    try std.testing.expect(try runtime.undoState().undo(alloc));
    try std.testing.expectEqualStrings("[Image #1] ", runtime.edit_state.input.items);

    try runtime.insertionState().insertByte(alloc, ' ');
    try std.testing.expectEqualStrings("[Image #1] ", runtime.edit_state.input.items);
    try runtime.insertionState().insertByte(alloc, ' ');
    try std.testing.expectEqualStrings("[Image #1]  ", runtime.edit_state.input.items);
}

/// Inserts `inserted` at `cursor` into `@AGENTS.md ` with a completion's
/// pending separator and a remembered column, and checks that an insert that
/// cannot allocate leaves all three as they were.
fn insertChangesNothingWhenItCannotAllocate(alloc: Allocator, inserted: []const u8, cursor: usize) !void {
    var runtime: Runtime = .{};
    defer runtime.deinit(alloc);
    try runtime.edit_state.setText(alloc, "@AGENTS.md ");
    runtime.entities.markFileCompletionSeparator(runtime.edit_state.input.items, runtime.edit_state.cursor, "@AGENTS.md".len);
    _ = runtime.edit_state.setCursor(cursor);
    runtime.vertical_navigation.preferred_column = 4;

    runtime.insertionState().insertSlice(alloc, inserted) catch |err| {
        try std.testing.expectEqualStrings("@AGENTS.md ", runtime.edit_state.input.items);
        try std.testing.expect(runtime.entities.pending_auto_separator != null);
        try std.testing.expectEqual(@as(?usize, 4), runtime.vertical_navigation.preferredColumn());
        return err;
    };
}

test "an insert that cannot allocate, at any allocation, changes nothing" {
    // Longer than the draft buffer's first capacity, so the insert must grow it.
    const long_text: [4096]u8 = @splat('x');
    try std.testing.checkAllAllocationFailures(testing_allocator.no_resize, insertChangesNothingWhenItCannotAllocate, .{ @as([]const u8, &long_text), "@AGENTS.md ".len });
}

test "a typed space away from a completion's separator that cannot allocate leaves the separator pending" {
    try std.testing.checkAllAllocationFailures(testing_allocator.no_resize, insertChangesNothingWhenItCannotAllocate, .{ " ", 0 });
}

/// Pastes 4096 bytes, more than the draft buffer's first capacity, at the
/// end of `@AGENTS.md ` with a completion's pending separator and a
/// remembered column, and checks that a paste that cannot allocate leaves
/// them as they were.
fn pasteChangesNothingWhenItCannotAllocate(alloc: Allocator) !void {
    var runtime: Runtime = .{};
    defer runtime.deinit(alloc);
    try runtime.edit_state.setText(alloc, "@AGENTS.md ");
    runtime.entities.markFileCompletionSeparator(runtime.edit_state.input.items, runtime.edit_state.cursor, "@AGENTS.md".len);
    runtime.vertical_navigation.preferred_column = 4;
    const pasted: [4096]u8 = @splat('x');

    _ = runtime.replacementState(null).replaceSelectionOrInsertPastedSliceBounded(alloc, &pasted, 8192) catch |err| {
        try std.testing.expectEqualStrings("@AGENTS.md ", runtime.edit_state.input.items);
        try std.testing.expect(runtime.entities.pending_auto_separator != null);
        try std.testing.expectEqual(@as(?usize, 4), runtime.vertical_navigation.preferredColumn());
        return err;
    };
}

test "a paste that cannot allocate, at any allocation, changes nothing" {
    try std.testing.checkAllAllocationFailures(testing_allocator.no_resize, pasteChangesNothingWhenItCannotAllocate, .{});
}

/// Pastes 4096 bytes inside the skill token of `$review rest` and checks
/// that a paste that cannot allocate leaves the token registered.
fn pasteInsideSkillTokenKeepsItWhenItCannotAllocate(alloc: Allocator) !void {
    var runtime: Runtime = .{};
    defer runtime.deinit(alloc);
    try runtime.edit_state.setText(alloc, "$review rest");
    {
        // The token list owns the name and path once the append succeeds.
        const name = try alloc.dupe(u8, "review");
        errdefer alloc.free(name);
        const path = try alloc.dupe(u8, "/skills/review/SKILL.md");
        errdefer alloc.free(path);
        try runtime.entities.skill_tokens.append(alloc, .{ .raw_start = 0, .raw_end = "$review".len, .name = name, .path = path });
    }
    _ = runtime.edit_state.setCursor("$rev".len);
    const pasted: [4096]u8 = @splat('x');

    _ = runtime.replacementState(null).replaceSelectionOrInsertPastedSliceBounded(alloc, &pasted, 8192) catch |err| {
        try std.testing.expectEqualStrings("$review rest", runtime.edit_state.input.items);
        try std.testing.expectEqual(@as(usize, 1), runtime.entities.skill_tokens.items.len);
        return err;
    };
}

test "a paste inside a skill token that cannot allocate, at any allocation, keeps the token" {
    try std.testing.checkAllAllocationFailures(testing_allocator.no_resize, pasteInsideSkillTokenKeepsItWhenItCannotAllocate, .{});
}

test "an insert that fails to allocate leaves a completion's pending separator in place" {
    var runtime: Runtime = .{};
    defer runtime.deinit(std.testing.allocator);
    try runtime.edit_state.setText(std.testing.allocator, "@AGENTS.md ");
    runtime.entities.markFileCompletionSeparator(runtime.edit_state.input.items, runtime.edit_state.cursor, "@AGENTS.md".len);
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });

    try std.testing.expectError(error.OutOfMemory, runtime.insertionState().insertSlice(failing.allocator(), "x"));

    try std.testing.expectEqualStrings("@AGENTS.md ", runtime.edit_state.input.items);
    try std.testing.expect(runtime.entities.pending_auto_separator != null);
}

test "an insert that fails to allocate leaves the image's separator its own" {
    var runtime: Runtime = .{};
    defer runtime.deinit(std.testing.allocator);
    try setDraftWithSeparatedImage(&runtime, std.testing.allocator, "", "");
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });

    try std.testing.expectError(error.OutOfMemory, runtime.insertionState().insertSlice(failing.allocator(), " x"));

    try std.testing.expectEqualStrings("[Image #1] ", runtime.edit_state.input.items);
    try std.testing.expect(runtime.entities.image_tokens.items[0].owns_trailing_separator);
}

test "the person's own draft is the box, or the draft a menu set aside, never the menu's query" {
    const alloc = std.testing.allocator;
    var runtime: Runtime = .{};
    defer runtime.deinit(alloc);
    try runtime.edit_state.setText(alloc, "my draft");
    try std.testing.expect(runtime.ownDraft(false) == .box);

    runtime.setDraftAsideForQueryMenu();
    try runtime.edit_state.setText(alloc, "settings query");
    const held = runtime.ownDraft(true);
    try std.testing.expect(held == .set_aside);
    try std.testing.expectEqualStrings("my draft", held.set_aside.composer.edit.input.items);

    try std.testing.expect(runtime.giveBackQueryMenuDraft(alloc));
    try std.testing.expectEqualStrings("my draft", runtime.ownDraft(false).box.edit.input.items);
    // A menu over an empty box holds no draft of the person's.
    runtime.inputResetState().clearCurrent(alloc);
    runtime.setDraftAsideForQueryMenu();
    try std.testing.expect(runtime.ownDraft(true) == .empty);
}

test "subagent mention in the draft a menu or history browsing set aside reaches the own draft with its binding" {
    const alloc = std.testing.allocator;
    const agent_mentions = @import("../agent_mentions/agent_mentions.zig");
    var runtime: Runtime = .{};
    defer runtime.deinit(alloc);
    try runtime.edit_state.setText(alloc, "ask @reviewer");
    try runtime.entities.restoreAgentToken(alloc, runtime.edit_state.input.items, .{ .child_id = "child-1", .name = "reviewer", .relation = .child, .at = 4 }, "session-1");
    var storage: [agent_mentions.max_refs_per_prompt]agent_mentions.AgentRef = undefined;

    // A menu borrows the box: its set-aside draft keeps the mention.
    runtime.setDraftAsideForQueryMenu();
    try runtime.edit_state.setText(alloc, "settings query");
    const held = runtime.ownDraft(true);
    try std.testing.expect(held == .set_aside);
    const found = own_draft.mentions(held, "ask @reviewer", "session-1", &storage);
    try std.testing.expectEqual(@as(usize, 1), found.len);
    try std.testing.expectEqualStrings("child-1", found[0].child_id);
    try std.testing.expectEqual(@as(usize, 4), found[0].at);
    try std.testing.expect(runtime.giveBackQueryMenuDraft(alloc));

    // History browsing set the typed draft aside, with its mention.
    try runtime.composer_history.installTextEntries(alloc, &.{"old prompt"});
    runtime.composer_history.index = 0;
    runtime.composer_history.draft = .{};
    try runtime.composer_history.draft.?.text.appendSlice(alloc, "typed @reviewer");
    var copies = try registered_entities.dupeAgentTokens(alloc, &.{.{ .raw_start = 6, .raw_end = 15, .child_id = "child-1", .name = "reviewer", .relation = .child, .origin = "session-1" }});
    runtime.composer_history.draft.?.agent_tokens = copies;
    copies = .empty;
    try runtime.edit_state.setText(alloc, "old prompt");
    const browsing = runtime.ownDraft(false);
    const browsed = own_draft.mentions(browsing, "typed @reviewer", "session-1", &storage);
    try std.testing.expectEqual(@as(usize, 1), browsed.len);
    try std.testing.expectEqual(@as(usize, 6), browsed[0].at);
}

test "deleting a pasted image takes the space fx added after it, from either side and from after it" {
    const alloc = std.testing.allocator;
    var runtime: Runtime = .{};
    defer runtime.deinit(alloc);
    const Case = struct { kind: composer_deletion.Kind, cursor: usize };
    for ([_]Case{
        .{ .kind = .character_left, .cursor = "look [Image #1]".len },
        .{ .kind = .word_left, .cursor = "look [Image #1]".len },
        .{ .kind = .character_right, .cursor = "look ".len },
        .{ .kind = .word_right, .cursor = "look ".len },
    }) |case| {
        try setDraftWithSeparatedImage(&runtime, alloc, "look ", "tail");
        _ = runtime.edit_state.setCursor(case.cursor);
        try std.testing.expect(runtime.deletionState(null).delete(alloc, case.kind));
        try std.testing.expectEqualStrings("look tail", runtime.edit_state.input.items);
        try std.testing.expectEqual(@as(usize, "look ".len), runtime.edit_state.cursor);
    }

    try setDraftWithSeparatedImage(&runtime, alloc, "look:", "tail");
    _ = runtime.edit_state.setCursor("look:[Image #1]".len);
    try std.testing.expect(runtime.deletionState(null).delete(alloc, .character_left));
    try std.testing.expectEqualStrings("look: tail", runtime.edit_state.input.items);

    // Backspace right after the paste removes the image, as before fx added the space.
    try setDraftWithSeparatedImage(&runtime, alloc, "look ", "tail");
    try std.testing.expect(runtime.deletionState(null).delete(alloc, .character_left));
    try std.testing.expectEqualStrings("look tail", runtime.edit_state.input.items);
    try std.testing.expectEqual(@as(usize, 0), runtime.entities.image_tokens.items.len);

    // A space the person claimed is theirs, and Backspace takes only it.
    try setDraftWithSeparatedImage(&runtime, alloc, "", "");
    try runtime.insertionState().insertByte(alloc, ' ');
    try std.testing.expect(runtime.deletionState(null).delete(alloc, .character_left));
    try std.testing.expectEqualStrings("[Image #1]", runtime.edit_state.input.items);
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

test "every menu that gives a draft back records it once, and a close with no draft records nothing" {
    const alloc = std.testing.allocator;
    const Menu = enum { help, effort, model_picker, query_menu, usage_close, usage_error };
    for (std.enums.values(Menu)) |menu| {
        for ([_]bool{ true, false }) |had_draft| {
            var runtime: Runtime = .{};
            defer runtime.deinit(alloc);
            if (had_draft) try runtime.insertionState().insertSlice(alloc, "use $de");
            switch (menu) {
                .help => runtime.openHelpMenu(),
                .effort => try runtime.openEffortMenu(alloc, "openai/gpt-5", .{}, .auto),
                .model_picker => runtime.setDraftAsideForModelPicker(.ctrl_p),
                .query_menu => runtime.setDraftAsideForQueryMenu(),
                .usage_close, .usage_error => {
                    runtime.stashUsageDraft();
                    runtime.usage_menu.active = true;
                },
            }
            try std.testing.expect(!runtime.takeDraftGivenBack());
            switch (menu) {
                .help => _ = runtime.closeHelpMenu(alloc, "test"),
                .effort => _ = runtime.cancelEffortMenu(alloc, "test"),
                .model_picker => _ = runtime.giveBackModelPickerDraft(alloc),
                .query_menu => _ = runtime.giveBackQueryMenuDraft(alloc),
                .usage_close => _ = runtime.closeUsageMenuClearingQuery(alloc, "test"),
                .usage_error => _ = runtime.restoreUsageDraft(alloc),
            }
            if (had_draft) try std.testing.expectEqualStrings("use $de", runtime.edit_state.input.items);
            // `/effort` and the model picker set aside an empty composer too.
            const set_aside = had_draft or menu == .effort or menu == .model_picker;
            try std.testing.expectEqual(set_aside, runtime.takeDraftGivenBack());
            try std.testing.expect(!runtime.takeDraftGivenBack());
        }
    }
}

test "runtime initInto preserves defaults without copying file picker scratch buffers" {
    var actual: Runtime = undefined;
    @memset(std.mem.asBytes(&actual), 0xa5);
    actual.initInto();

    var expected: Runtime = .{};
    @memset(expected.picker.draft.file_completion.raw_query[0..], 0xa5);
    @memset(expected.picker.draft.file_completion.lookup_query[0..], 0xa5);
    // The effort menu's options are undefined past `option_count`, so both
    // get the same defined value instead of comparing undefined bytes.
    @memset(expected.effort_menu.options[expected.effort_menu.option_count..], .auto);
    @memset(actual.effort_menu.options[actual.effort_menu.option_count..], .auto);

    try std.testing.expectEqualDeep(expected, actual);
}
