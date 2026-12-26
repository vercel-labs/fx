const std = @import("std");
const edit_history = @import("edit_history.zig");
const editor_state = @import("editor_state.zig");
const input_limit_rejection = @import("input_limit_rejection.zig");
const pasted_blocks = @import("pasted_blocks.zig");
const picker_state = @import("picker_state.zig");
const registered_entities = @import("registered_entities.zig");
const text_scalar = @import("text_scalar.zig");
const vertical_navigation = @import("vertical_navigation.zig");

const Allocator = std.mem.Allocator;

pub const InsertResult = editor_state.InsertResult;

/// Borrows the state changed by one layout-independent composer insertion.
/// The containing runtime retains ownership of every pointer and allocation.
pub const State = struct {
    edit: *editor_state.State,
    history: *edit_history.State,
    picker: *picker_state.State,
    entities: *registered_entities.State,
    vertical_navigation: *vertical_navigation.State,
    input_limit_rejection: *input_limit_rejection.State,

    pub fn expandedInputLen(self: State) ?usize {
        return pasted_blocks.expandedLen(
            self.edit.input.items,
            self.entities.pasted_blocks.items,
        );
    }

    pub fn canInsert(
        self: State,
        inserted_len: usize,
        max_len: usize,
    ) bool {
        const current_len = self.expandedInputLen() orelse return false;
        return editor_state.canInsert(current_len, inserted_len, max_len);
    }

    pub fn canReplaceRange(
        self: State,
        replace_start: usize,
        replace_end: usize,
        inserted_len: usize,
        max_len: usize,
    ) bool {
        const current_len = self.expandedInputLen() orelse return false;
        const replaced_len = pasted_blocks.expandedRangeLen(
            self.edit.input.items,
            self.entities.pasted_blocks.items,
            replace_start,
            replace_end,
        ) orelse return false;
        return editor_state.canReplace(
            current_len,
            replaced_len,
            inserted_len,
            max_len,
        );
    }

    pub fn insertByte(
        self: State,
        alloc: Allocator,
        byte: u8,
    ) Allocator.Error!void {
        try self.insertSlice(alloc, &.{byte});
    }

    pub fn insertByteBounded(
        self: State,
        alloc: Allocator,
        byte: u8,
        max_len: usize,
    ) Allocator.Error!InsertResult {
        return self.insertSliceBounded(alloc, &.{byte}, max_len);
    }

    /// Inserts typed `bytes`: a typed space that an auto separator already
    /// stands for at the cursor is absorbed instead of added.
    pub fn insertSlice(
        self: State,
        alloc: Allocator,
        bytes: []const u8,
    ) Allocator.Error!void {
        // A claim that misses clears a stale pending separator; the insert
        // discards it anyway once it lands, so a failed insert puts it back.
        const pending_auto_separator = self.entities.pending_auto_separator;
        if (isTypedSpace(bytes) and self.claimAutoSeparator(' ')) return;
        self.insertLiteralSlice(alloc, bytes) catch |err| {
            self.entities.pending_auto_separator = pending_auto_separator;
            return err;
        };
    }

    /// Gives the image's separator that ends at the cursor to the person,
    /// for a paste of only that space, with every effect of a typed space
    /// that the separator absorbs. False when no image's own separator ends
    /// at the cursor.
    pub fn claimImageSeparator(self: State) bool {
        if (!self.entities.claimImageSeparator(self.edit.input.items, self.edit.cursor)) return false;
        self.entities.discardPendingAutoSeparator();
        self.vertical_navigation.reset();
        self.reconcilePickerAfterEdit();
        return true;
    }

    /// Inserts `bytes` exactly as they are, for a paste: a paste never
    /// counts as a typed space. Every allocation comes before the first
    /// change, so an insert that cannot allocate changes nothing.
    fn insertLiteralSlice(
        self: State,
        alloc: Allocator,
        bytes: []const u8,
    ) Allocator.Error!void {
        if (bytes.len == 0) return;
        const insert_start = self.edit.cursor;
        var prepared = if (self.entities.entityContaining(
            self.edit.input.items,
            insert_start,
        ) != null)
            edit_history.Prepared.boundary
        else
            try self.history.prepare(
                alloc,
                insert_start,
                "",
                bytes,
                self.edit.cursor,
                insert_start + bytes.len,
            );
        defer prepared.deinit(alloc);
        try self.edit.input.ensureUnusedCapacity(alloc, bytes.len);
        self.entities.discardPendingAutoSeparator();
        self.vertical_navigation.reset();
        self.entities.convertSkillTokenContaining(alloc, insert_start);
        self.edit.insertSliceAssumeCapacity(bytes);
        self.entities.shiftForInsert(alloc, insert_start, bytes.len);
        self.entities.prunePeerMentions(alloc, self.edit.input.items);
        self.reconcilePickerAfterEdit();
        self.history.commit(alloc, &prepared);
    }

    pub fn insertSliceBounded(
        self: State,
        alloc: Allocator,
        bytes: []const u8,
        max_len: usize,
    ) Allocator.Error!InsertResult {
        if (!self.canInsert(bytes.len, max_len)) {
            if (isTypedSpace(bytes)) {
                const pending_auto_separator = self.entities.pending_auto_separator;
                if (self.claimAutoSeparator(' ')) {
                    self.input_limit_rejection.* = input_limit_rejection.clear();
                    return .inserted;
                }
                self.entities.pending_auto_separator = pending_auto_separator;
            }
            return .limit_exceeded;
        }

        try self.insertSlice(alloc, bytes);
        self.input_limit_rejection.* = input_limit_rejection.clear();
        return .inserted;
    }

    /// `insertLiteralSlice` within `max_len`, for a paste.
    pub fn insertLiteralSliceBounded(
        self: State,
        alloc: Allocator,
        bytes: []const u8,
        max_len: usize,
    ) Allocator.Error!InsertResult {
        if (!self.canInsert(bytes.len, max_len)) return .limit_exceeded;
        try self.insertLiteralSlice(alloc, bytes);
        self.input_limit_rejection.* = input_limit_rejection.clear();
        return .inserted;
    }

    pub fn insertSliceAssumeCapacity(
        self: State,
        alloc: Allocator,
        bytes: []const u8,
    ) void {
        if (bytes.len == 0) return;

        self.entities.discardPendingAutoSeparator();
        const insert_start = self.edit.cursor;
        self.entities.convertSkillTokenContaining(alloc, insert_start);
        self.edit.insertSliceAssumeCapacity(bytes);
        self.entities.shiftForInsert(alloc, insert_start, bytes.len);
        self.entities.prunePeerMentions(alloc, self.edit.input.items);
        self.reconcilePickerAfterEdit();
    }

    fn isTypedSpace(bytes: []const u8) bool {
        return bytes.len == 1 and bytes[0] == ' ';
    }

    fn claimAutoSeparator(
        self: State,
        byte: u8,
    ) bool {
        if (!self.entities.claimAutoSeparator(
            self.edit.input.items,
            self.edit.cursor,
            byte,
        )) return false;

        self.vertical_navigation.reset();
        self.reconcilePickerAfterEdit();
        return true;
    }

    fn reconcilePickerAfterEdit(self: State) void {
        self.picker.reconcileInlinePickerAfterEdit(self.edit);
        self.picker.resetActiveCompletionIndex();
    }
};

test "bounded insertion rejects before applying the successful transition" {
    const alloc = std.testing.allocator;
    const placeholder = "[Pasted text #1, 1 line]";

    var edit: editor_state.State = .{};
    defer edit.deinit(alloc);
    try edit.setText(alloc, placeholder);

    var picker: picker_state.State = .{};
    defer picker.deinit(alloc);
    picker.draft.effort_highlight = .auto;
    picker.draft.speed_highlight = "fast";
    picker.draft.file_completion_index = 3;
    picker.draft.file_completion_window_start = 1;

    var entities: registered_entities.State = .{};
    defer entities.deinit(alloc);
    try entities.pasted_blocks.append(alloc, .{
        .id = 1,
        .text = try alloc.dupe(u8, "expanded"),
        .line_count = 1,
        .span = .{ .raw_start = 0, .raw_end = placeholder.len },
    });

    var vertical: vertical_navigation.State = .{ .preferred_column = 7 };
    var rejection = input_limit_rejection.begin(.{}, text_scalar.Owner.composer).next;
    var history: edit_history.State = .{};
    defer history.deinit(alloc);
    var insertion = State{
        .edit = &edit,
        .history = &history,
        .picker = &picker,
        .entities = &entities,
        .vertical_navigation = &vertical,
        .input_limit_rejection = &rejection,
    };

    try std.testing.expectEqual(
        editor_state.InsertResult.limit_exceeded,
        try insertion.insertSliceBounded(alloc, "!", "expanded".len),
    );
    try std.testing.expectEqualStrings(placeholder, edit.input.items);
    try std.testing.expectEqual(@as(?usize, 7), vertical.preferredColumn());
    try std.testing.expectEqual(text_scalar.Owner.composer, rejection.owner.?);
    try std.testing.expect(picker.draft.effort_highlight != null);
    try std.testing.expectEqual(@as(usize, 3), picker.draft.file_completion_index);
    try std.testing.expectEqual(@as(usize, 1), picker.draft.file_completion_window_start);

    try std.testing.expectEqual(
        editor_state.InsertResult.inserted,
        try insertion.insertSliceBounded(alloc, "!", "expanded!".len),
    );
    try std.testing.expectEqualStrings(placeholder ++ "!", edit.input.items);
    try std.testing.expectEqual(@as(?usize, null), vertical.preferredColumn());
    try std.testing.expect(rejection.owner == null);
    try std.testing.expect(picker.draft.effort_highlight == null);
    try std.testing.expectEqual(@as(usize, 3), picker.draft.file_completion_index);
    try std.testing.expectEqual(@as(usize, 1), picker.draft.file_completion_window_start);
    try std.testing.expectEqual(@as(?usize, "expanded!".len), pasted_blocks.expandedLen(
        edit.input.items,
        entities.pasted_blocks.items,
    ));
}

test "bounded rejection preserves a pending auto separator" {
    const alloc = std.testing.allocator;

    var edit: editor_state.State = .{};
    defer edit.deinit(alloc);
    try edit.setText(alloc, "@AGENTS.md ");

    var picker: picker_state.State = .{};
    defer picker.deinit(alloc);
    var entities: registered_entities.State = .{};
    defer entities.deinit(alloc);
    entities.markFileCompletionSeparator(
        edit.input.items,
        edit.cursor,
        edit.input.items.len - 1,
    );
    var vertical: vertical_navigation.State = .{};
    var rejection: input_limit_rejection.State = .{};
    var history: edit_history.State = .{};
    defer history.deinit(alloc);
    const insertion = State{
        .edit = &edit,
        .history = &history,
        .picker = &picker,
        .entities = &entities,
        .vertical_navigation = &vertical,
        .input_limit_rejection = &rejection,
    };

    try std.testing.expectEqual(
        InsertResult.limit_exceeded,
        try insertion.insertByteBounded(alloc, 'x', edit.input.items.len),
    );
    try std.testing.expectEqual(
        InsertResult.inserted,
        try insertion.insertByteBounded(alloc, ' ', edit.input.items.len),
    );
    try std.testing.expectEqualStrings("@AGENTS.md ", edit.input.items);
}
