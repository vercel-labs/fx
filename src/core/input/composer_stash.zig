const std = @import("std");
const composer_history = @import("composer_history.zig");
const edit_history = @import("edit_history.zig");
const editor_state = @import("editor_state.zig");
const picker_state = @import("picker_state.zig");
const registered_entities = @import("registered_entities.zig");
const vertical_navigation = @import("vertical_navigation.zig");

const Allocator = std.mem.Allocator;

/// Composer state set aside while the model picker shortcut borrows the
/// composer as the catalog menu's query box. `capture` moves the state out of
/// the live composer, leaving it empty for the picker flow; `restore` moves it
/// back verbatim, tearing down whatever the flow left behind. Neither performs
/// I/O, so the round trip cannot lose the draft to a partial failure.
pub const State = struct {
    edit: editor_state.State = .{},
    entities: registered_entities.State = .{},
    edit_history: edit_history.State = .{},
    vertical_navigation: vertical_navigation.State = .{},
    history_nav: composer_history.State.NavigationSnapshot = .{},
    /// The draft's own list highlights, so the lists another draft shows
    /// meanwhile never show or take them.
    lists: picker_state.DraftLists = .{},

    /// Non-owning view of the live composer state the stash moves in and out.
    /// Callers retain ownership of every referenced state value.
    pub const ComposerView = struct {
        edit: *editor_state.State,
        entities: *registered_entities.State,
        edit_history: *edit_history.State,
        vertical_navigation: *vertical_navigation.State,
        composer_history: *composer_history.State,
        picker: *picker_state.State,
    };

    pub fn capture(view: ComposerView) State {
        const stash: State = .{
            .edit = view.edit.*,
            .entities = view.entities.*,
            .edit_history = view.edit_history.*,
            .vertical_navigation = view.vertical_navigation.*,
            .history_nav = view.composer_history.takeNavigation(),
            .lists = view.picker.takeDraft(),
        };
        view.edit.* = .{};
        view.entities.* = .{};
        view.edit_history.* = .{};
        view.vertical_navigation.* = .{};
        return stash;
    }

    /// Consumes the stash: the flow-era composer state is torn down and the
    /// stashed state moves back in, leaving the stash empty.
    pub fn restore(self: *State, alloc: Allocator, view: ComposerView) void {
        view.edit.deinit(alloc);
        view.entities.deinit(alloc);
        view.edit_history.deinit(alloc);
        view.edit.* = self.edit;
        view.entities.* = self.entities;
        view.edit_history.* = self.edit_history;
        view.vertical_navigation.* = self.vertical_navigation;
        view.composer_history.restoreNavigation(alloc, &self.history_nav);
        view.picker.putDraft(alloc, &self.lists);
        self.initInto();
    }

    /// True when the stash holds something the person typed or attached,
    /// including a draft that history browsing set aside behind an empty
    /// composer, which Down would bring back.
    pub fn holdsInput(self: *const State) bool {
        return inputHeld(&self.edit, &self.entities, self.history_nav.draftView());
    }

    /// The same rule as `holdsInput`, for the live composer.
    pub fn composerHoldsInput(
        edit: *const editor_state.State,
        entities: *const registered_entities.State,
        history: *const composer_history.State,
    ) bool {
        return inputHeld(edit, entities, history.draftView());
    }

    fn inputHeld(
        edit: *const editor_state.State,
        entities: *const registered_entities.State,
        browsed_draft: ?composer_history.EntryView,
    ) bool {
        if (edit.input.items.len > 0) return true;
        if (entities.pasted_blocks.items.len > 0 or
            entities.image_tokens.items.len > 0 or
            entities.skill_tokens.items.len > 0) return true;
        const browsed = browsed_draft orelse return false;
        return browsed.text.len > 0 or
            browsed.pasted_blocks.len > 0 or
            browsed.images.len > 0 or
            browsed.image_tokens.len > 0 or
            browsed.skill_tokens.len > 0;
    }

    /// Puts `text` into a stash that holds no input as one fresh edit: Undo,
    /// Down, and the next typed key find nothing from before it.
    fn fillEmpty(self: *State, alloc: Allocator, text: []const u8) Allocator.Error!void {
        try self.edit.setText(alloc, text);
        self.edit_history.reset(alloc);
        self.vertical_navigation.reset();
        self.history_nav.deinit(alloc);
        self.entities.clearPeerMentions(alloc);
        self.entities.discardPendingAutoSeparator();
    }

    /// Puts `text` after the stash's own draft, `separator` between, so
    /// neither is lost, as one fresh edit: after the text it shows, or after
    /// the draft history browsing set aside behind a recalled entry, which
    /// Down brings back. A recalled entry the person edited is a draft of
    /// its own, so browsing ends and the text follows it. An empty draft
    /// takes `text` alone (`fillEmpty`). Changes nothing and returns false
    /// when the draft would pass `max_bytes`.
    pub fn appendToDraft(self: *State, alloc: Allocator, separator: []const u8, text: []const u8, max_bytes: usize) Allocator.Error!bool {
        if (self.history_nav.index != null) {
            if (self.history_nav.draft) |*draft| if (draft.text.items.len > 0 or draft.pasted_blocks.items.len > 0) {
                if (draft.text.items.len + separator.len + text.len > max_bytes) return false;
                try draft.text.ensureUnusedCapacity(alloc, separator.len + text.len);
                draft.text.appendSliceAssumeCapacity(separator);
                draft.text.appendSliceAssumeCapacity(text);
                return true;
            };
            if (!self.history_nav.recallEdited(self.edit.text_revision)) {
                if (text.len > max_bytes) return false;
                try self.fillEmpty(alloc, text);
                return true;
            }
            self.history_nav.deinit(alloc);
        }
        if (!self.holdsInput()) {
            if (text.len > max_bytes) return false;
            try self.fillEmpty(alloc, text);
            return true;
        }
        const existing = self.edit.input.items;
        if (existing.len + separator.len + text.len > max_bytes) return false;
        const prev_len = existing.len;
        const joined = try std.mem.concat(alloc, u8, &.{ existing, separator, text });
        defer alloc.free(joined);
        try self.edit.setText(alloc, joined);
        self.entities.reconcilePeerMentions(alloc, joined[0..prev_len], self.edit.input.items);
        self.edit_history.reset(alloc);
        self.vertical_navigation.reset();
        self.entities.discardPendingAutoSeparator();
        return true;
    }

    pub fn initInto(self: *State) void {
        const state_info = @typeInfo(State).@"struct";
        inline for (state_info.field_names, state_info.field_types, state_info.field_attrs) |field_name, field_type, field_attrs| {
            if (comptime std.mem.eql(u8, field_name, "lists")) continue;
            @field(self.*, field_name) = field_attrs.defaultValue(field_type).?;
        }
        self.lists.initInto();
    }

    pub fn deinit(self: *State, alloc: Allocator) void {
        self.edit.deinit(alloc);
        self.entities.deinit(alloc);
        self.edit_history.deinit(alloc);
        self.history_nav.deinit(alloc);
        self.lists.deinit(alloc);
        self.initInto();
    }
};

test "composer stash round trip preserves draft text, cursor, and selection" {
    const alloc = std.testing.allocator;
    var edit: editor_state.State = .{};
    defer edit.deinit(alloc);
    var entities: registered_entities.State = .{};
    defer entities.deinit(alloc);
    var history: edit_history.State = .{};
    defer history.deinit(alloc);
    var vertical: vertical_navigation.State = .{};
    var prompts: composer_history.State = .{};
    defer prompts.deinit(alloc);
    var picker: picker_state.State = .{};
    defer picker.deinit(alloc);

    const view = State.ComposerView{
        .edit = &edit,
        .entities = &entities,
        .edit_history = &history,
        .vertical_navigation = &vertical,
        .composer_history = &prompts,
        .picker = &picker,
    };

    try edit.input.appendSlice(alloc, "draft with cursor");
    edit.cursor = 5;
    edit.selection_anchor = 2;
    vertical.preferred_column = 3;

    var stash = State.capture(view);
    defer stash.deinit(alloc);

    try std.testing.expectEqual(@as(usize, 0), edit.input.items.len);
    try std.testing.expectEqual(@as(usize, 0), edit.cursor);
    try std.testing.expectEqual(@as(?usize, null), edit.selection_anchor);
    try std.testing.expectEqual(@as(?usize, null), vertical.preferred_column);

    // The borrowing flow runs on the fresh composer.
    try edit.input.appendSlice(alloc, "query");
    edit.cursor = 5;

    stash.restore(alloc, view);

    try std.testing.expectEqualStrings("draft with cursor", edit.input.items);
    try std.testing.expectEqual(@as(usize, 5), edit.cursor);
    try std.testing.expectEqual(@as(?usize, 2), edit.selection_anchor);
    try std.testing.expectEqual(@as(?usize, 3), vertical.preferred_column);
}

test "composer stash round trip preserves registered entities" {
    const alloc = std.testing.allocator;
    var edit: editor_state.State = .{};
    defer edit.deinit(alloc);
    var entities: registered_entities.State = .{};
    defer entities.deinit(alloc);
    var history: edit_history.State = .{};
    defer history.deinit(alloc);
    var vertical: vertical_navigation.State = .{};
    var prompts: composer_history.State = .{};
    defer prompts.deinit(alloc);
    var picker: picker_state.State = .{};
    defer picker.deinit(alloc);

    const view = State.ComposerView{
        .edit = &edit,
        .entities = &entities,
        .edit_history = &history,
        .vertical_navigation = &vertical,
        .composer_history = &prompts,
        .picker = &picker,
    };

    try edit.input.appendSlice(alloc, "draft text");
    try entities.pasted_blocks.append(alloc, .{
        .id = 1,
        .text = try alloc.dupe(u8, "block"),
        .line_count = 1,
        .span = .{ .raw_start = 0, .raw_end = 5 },
    });
    try entities.image_tokens.append(alloc, .{
        .span = .{ .raw_start = 0, .raw_end = 5 },
        .id = 7,
    });
    try entities.skill_tokens.append(alloc, .{
        .raw_start = 6,
        .raw_end = 11,
        .name = try alloc.dupe(u8, "skill"),
        .path = try alloc.dupe(u8, "/tmp/s.md"),
    });
    entities.next_paste_id = 9;

    var stash = State.capture(view);
    defer stash.deinit(alloc);

    try std.testing.expectEqual(@as(usize, 0), entities.pasted_blocks.items.len);
    try std.testing.expectEqual(@as(usize, 0), entities.image_tokens.items.len);
    try std.testing.expectEqual(@as(usize, 0), entities.skill_tokens.items.len);
    try std.testing.expectEqual(@as(usize, 1), entities.next_paste_id);

    // Flow-era registrations (e.g. a paste into the menu query) are torn down.
    try entities.pasted_blocks.append(alloc, .{
        .id = 99,
        .text = try alloc.dupe(u8, "flow"),
        .line_count = 1,
        .span = .{ .raw_start = 0, .raw_end = 4 },
    });

    stash.restore(alloc, view);

    try std.testing.expectEqual(@as(usize, 1), entities.pasted_blocks.items.len);
    try std.testing.expectEqualStrings("block", entities.pasted_blocks.items[0].text);
    try std.testing.expectEqual(@as(usize, 1), entities.pasted_blocks.items[0].id);
    try std.testing.expectEqual(@as(usize, 1), entities.image_tokens.items.len);
    try std.testing.expectEqual(@as(usize, 7), entities.image_tokens.items[0].id);
    try std.testing.expectEqual(@as(usize, 1), entities.skill_tokens.items.len);
    try std.testing.expectEqualStrings("skill", entities.skill_tokens.items[0].name);
    try std.testing.expectEqual(@as(usize, 9), entities.next_paste_id);
}

test "composer stash round trip preserves undo history and drops flow edits" {
    const alloc = std.testing.allocator;
    var edit: editor_state.State = .{};
    defer edit.deinit(alloc);
    var entities: registered_entities.State = .{};
    defer entities.deinit(alloc);
    var history: edit_history.State = .{};
    defer history.deinit(alloc);
    var vertical: vertical_navigation.State = .{};
    var prompts: composer_history.State = .{};
    defer prompts.deinit(alloc);
    var picker: picker_state.State = .{};
    defer picker.deinit(alloc);

    const view = State.ComposerView{
        .edit = &edit,
        .entities = &entities,
        .edit_history = &history,
        .vertical_navigation = &vertical,
        .composer_history = &prompts,
        .picker = &picker,
    };

    try edit.input.appendSlice(alloc, "ab");
    edit.cursor = 2;
    var prepared = try history.prepare(alloc, 0, "", "ab", 0, 2);
    history.commit(alloc, &prepared);
    try std.testing.expect(history.undo_stack.items.len == 1);

    var stash = State.capture(view);
    defer stash.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 0), history.undo_stack.items.len);

    // Flow-era edits record their own undo entries, all discarded on restore.
    try edit.input.appendSlice(alloc, "x");
    var flow_edit = try history.prepare(alloc, 0, "", "x", 0, 1);
    history.commit(alloc, &flow_edit);

    stash.restore(alloc, view);

    try std.testing.expectEqualStrings("ab", edit.input.items);
    try std.testing.expectEqual(@as(usize, 1), history.undo_stack.items.len);
}

test "composer stash holds input for typed text and for each registered entity" {
    const alloc = std.testing.allocator;

    var empty: State = .{};
    defer empty.deinit(alloc);
    try std.testing.expect(!empty.holdsInput());

    var typed: State = .{};
    defer typed.deinit(alloc);
    try typed.edit.input.appendSlice(alloc, "draft");
    try std.testing.expect(typed.holdsInput());

    var pasted: State = .{};
    defer pasted.deinit(alloc);
    try pasted.entities.pasted_blocks.append(alloc, .{
        .id = 1,
        .text = try alloc.dupe(u8, "block"),
        .line_count = 1,
        .span = .{ .raw_start = 0, .raw_end = 5 },
    });
    try std.testing.expect(pasted.holdsInput());

    var image: State = .{};
    defer image.deinit(alloc);
    try image.entities.image_tokens.append(alloc, .{
        .span = .{ .raw_start = 0, .raw_end = 5 },
        .id = 7,
    });
    try std.testing.expect(image.holdsInput());

    var skill: State = .{};
    defer skill.deinit(alloc);
    try skill.entities.skill_tokens.append(alloc, .{
        .raw_start = 0,
        .raw_end = 5,
        .name = try alloc.dupe(u8, "skill"),
        .path = try alloc.dupe(u8, "/tmp/s.md"),
    });
    try std.testing.expect(skill.holdsInput());
}

test "composer stash holds a draft that history browsing set aside behind an empty composer" {
    const alloc = std.testing.allocator;

    // Browsing that started from an empty composer sets aside nothing.
    var browsed_empty: State = .{};
    defer browsed_empty.deinit(alloc);
    browsed_empty.history_nav = .{ .draft = .{}, .index = 0 };
    try std.testing.expect(!browsed_empty.holdsInput());

    var browsed_text: State = .{};
    defer browsed_text.deinit(alloc);
    browsed_text.history_nav = .{ .draft = .{}, .index = 0 };
    try browsed_text.history_nav.draft.?.text.appendSlice(alloc, "kept draft");
    try std.testing.expect(browsed_text.holdsInput());

    var browsed_image: State = .{};
    defer browsed_image.deinit(alloc);
    browsed_image.history_nav = .{ .draft = .{}, .index = 0 };
    try browsed_image.history_nav.draft.?.images.append(alloc, .{
        .path = try alloc.dupe(u8, "/tmp/a.png"),
        .media_type = try alloc.dupe(u8, "image/png"),
    });
    try std.testing.expect(browsed_image.holdsInput());

    var browsed_skill: State = .{};
    defer browsed_skill.deinit(alloc);
    browsed_skill.history_nav = .{ .draft = .{}, .index = 0 };
    try browsed_skill.history_nav.draft.?.skill_tokens.append(alloc, .{
        .raw_start = 0,
        .raw_end = 5,
        .name = try alloc.dupe(u8, "skill"),
        .path = try alloc.dupe(u8, "/tmp/s.md"),
    });
    try std.testing.expect(browsed_skill.holdsInput());
}

test "composer stash and live composer hold a browsed draft's pasted blocks and image tokens" {
    const alloc = std.testing.allocator;

    var browsed_paste: State = .{};
    defer browsed_paste.deinit(alloc);
    browsed_paste.history_nav = .{ .draft = .{}, .index = 0 };
    try browsed_paste.history_nav.draft.?.pasted_blocks.append(alloc, .{
        .id = 1,
        .text = try alloc.dupe(u8, "block"),
        .line_count = 1,
        .span = .{ .raw_start = 0, .raw_end = 5 },
    });
    try std.testing.expect(browsed_paste.holdsInput());

    var browsed_image_token: State = .{};
    defer browsed_image_token.deinit(alloc);
    browsed_image_token.history_nav = .{ .draft = .{}, .index = 0 };
    try browsed_image_token.history_nav.draft.?.image_tokens.append(alloc, .{
        .span = .{ .raw_start = 0, .raw_end = 5 },
        .id = 7,
    });
    try std.testing.expect(browsed_image_token.holdsInput());

    // The live composer reads the same rule through its history.
    const edit: editor_state.State = .{};
    const entities: registered_entities.State = .{};
    var history: composer_history.State = .{};
    defer history.deinit(alloc);
    try std.testing.expect(!State.composerHoldsInput(&edit, &entities, &history));
    history.restoreNavigation(alloc, &browsed_paste.history_nav);
    try std.testing.expect(State.composerHoldsInput(&edit, &entities, &history));
}

test "filling an empty composer stash clears column intent, a pending separator, history browsing, and undo" {
    const alloc = std.testing.allocator;
    var stash: State = .{};
    defer stash.deinit(alloc);

    stash.vertical_navigation.preferred_column = 4;
    stash.entities.pending_auto_separator = .{ .raw_offset = 0, .owner = .file };
    stash.history_nav = .{ .draft = .{}, .index = 0 };
    var prepared = try stash.edit_history.prepare(alloc, 0, "", "ab", 0, 2);
    stash.edit_history.commit(alloc, &prepared);
    try std.testing.expect(!stash.holdsInput());

    try stash.fillEmpty(alloc, "failed prompt");

    try std.testing.expectEqualStrings("failed prompt", stash.edit.input.items);
    try std.testing.expectEqual(@as(?usize, null), stash.vertical_navigation.preferred_column);
    try std.testing.expect(stash.entities.pending_auto_separator == null);
    try std.testing.expect(stash.history_nav.draft == null);
    try std.testing.expectEqual(@as(?usize, null), stash.history_nav.index);
    try std.testing.expectEqual(@as(usize, 0), stash.edit_history.undo_stack.items.len);
}

test "a given-back prompt follows a stash's own draft, or the draft history browsing set aside, and never passes the limit" {
    const alloc = std.testing.allocator;
    var stash: State = .{};
    defer stash.deinit(alloc);
    try std.testing.expect(try stash.appendToDraft(alloc, "\n\n", "first", 64));
    try std.testing.expectEqualStrings("first", stash.edit.input.items);
    try std.testing.expect(try stash.appendToDraft(alloc, "\n\n", "second", 64));
    try std.testing.expectEqualStrings("first\n\nsecond", stash.edit.input.items);
    try std.testing.expect(!try stash.appendToDraft(alloc, "\n\n", "0123456789" ++ "0123456789" ++ "0123456789" ++ "0123456789" ++ "0123456789" ++ "0123456789", 64));
    try std.testing.expectEqualStrings("first\n\nsecond", stash.edit.input.items);

    // Browsing shows a recalled entry over a draft it set aside: the prompt
    // follows that draft, which Down brings back.
    var prompts: composer_history.State = .{};
    defer prompts.deinit(alloc);
    try prompts.installTextEntries(alloc, &.{"recalled"});
    prompts.index = 0;
    prompts.draft = .{};
    try prompts.draft.?.text.appendSlice(alloc, "typed before Up");
    var browsing: State = .{ .history_nav = prompts.takeNavigation() };
    defer browsing.deinit(alloc);
    try browsing.edit.setText(alloc, "recalled");
    browsing.history_nav.recall_revision = browsing.edit.text_revision;
    try std.testing.expect(try browsing.appendToDraft(alloc, "\n\n", "prompt", 64));
    try std.testing.expectEqualStrings("recalled", browsing.edit.input.items);
    try std.testing.expectEqualStrings("typed before Up\n\nprompt", browsing.history_nav.draftView().?.text);

    // An unedited recalled entry over no draft is not the person's: the prompt takes its place.
    var unedited: State = .{ .history_nav = .{ .index = 0 } };
    defer unedited.deinit(alloc);
    try unedited.edit.setText(alloc, "recalled");
    unedited.history_nav.recall_revision = unedited.edit.text_revision;
    try std.testing.expect(try unedited.appendToDraft(alloc, "\n\n", "prompt", 64));
    try std.testing.expectEqualStrings("prompt", unedited.edit.input.items);
    try std.testing.expect(unedited.history_nav.index == null);

    // An edited one is a draft of its own: browsing ends, and the prompt follows it.
    var edited: State = .{ .history_nav = .{ .index = 0 } };
    defer edited.deinit(alloc);
    try edited.edit.setText(alloc, "recalled, edited");
    try std.testing.expect(try edited.appendToDraft(alloc, "\n\n", "prompt", 64));
    try std.testing.expectEqualStrings("recalled, edited\n\nprompt", edited.edit.input.items);
    try std.testing.expect(edited.history_nav.index == null);
}
