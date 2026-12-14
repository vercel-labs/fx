const std = @import("std");
const types = @import("../shared/types.zig");
const composer_insertion = @import("composer_insertion.zig");
const composer_replacement = @import("composer_replacement.zig");
const edit_history = @import("edit_history.zig");
const editor_state = @import("editor_state.zig");
const horizontal_navigation = @import("horizontal_navigation.zig");
const input_limit_rejection = @import("input_limit_rejection.zig");
const picker_state = @import("picker_state.zig");
const registered_entities = @import("registered_entities.zig");
const text_boundaries = @import("text_boundaries.zig");
const vertical_navigation = @import("vertical_navigation.zig");

const Allocator = std.mem.Allocator;

pub const Kind = enum {
    character_left,
    character_right,
    word_left,
    word_right,
};

/// Borrows the state changed by one layout-independent composer deletion.
/// The containing runtime retains ownership of every pointer and allocation.
pub const State = struct {
    replacement: composer_replacement.State,

    pub fn delete(
        self: State,
        alloc: Allocator,
        kind: Kind,
    ) bool {
        const insertion = self.replacement.insertion;
        insertion.vertical_navigation.reset();

        if (self.replacement.deleteSelection(alloc)) {
            reconcilePicker(insertion);
            return true;
        }

        const range = deletionRange(
            insertion.edit.input.items,
            insertion.edit.cursor,
            insertion.entities,
            kind,
        ) orelse return false;
        if (!self.replacement.deleteRange(alloc, range, range.start)) return false;
        reconcilePicker(insertion);
        return true;
    }
};

fn deletionRange(
    input: []const u8,
    cursor: usize,
    entities: *const registered_entities.State,
    kind: Kind,
) ?composer_replacement.Range {
    return switch (kind) {
        .character_left => characterLeftRange(input, cursor, entities),
        .character_right => characterRightRange(input, cursor, entities),
        .word_left => wordLeftRange(input, cursor, entities),
        .word_right => wordRightRange(input, cursor, entities),
    };
}

fn characterLeftRange(
    input: []const u8,
    cursor: usize,
    entities: *const registered_entities.State,
) ?composer_replacement.Range {
    if (cursor == 0) return null;
    if (entities.imageWithSeparatorEndingAt(input, cursor)) |image| {
        return .{ .start = image.span.raw_start, .end = cursor };
    }
    if (entities.entityEndingAtOrContaining(input, cursor)) |entity| {
        return .{
            .start = entity.span.raw_start,
            .end = entities.atomicDeleteEnd(input, cursor, entity),
        };
    }
    return .{
        .start = text_boundaries.previousCharacterStart(input, cursor),
        .end = cursor,
    };
}

fn characterRightRange(
    input: []const u8,
    cursor: usize,
    entities: *const registered_entities.State,
) ?composer_replacement.Range {
    if (cursor >= input.len) return null;
    if (entities.entityStartingAtOrContaining(input, cursor)) |entity| {
        return .{
            .start = entity.span.raw_start,
            .end = entities.atomicDeleteEnd(input, cursor, entity),
        };
    }
    return .{
        .start = cursor,
        .end = text_boundaries.nextCharacterEnd(input, cursor),
    };
}

fn wordLeftRange(
    input: []const u8,
    cursor: usize,
    entities: *const registered_entities.State,
) ?composer_replacement.Range {
    if (cursor == 0) return null;
    if (entities.entityEndingAtOrContaining(input, cursor)) |entity| {
        return .{
            .start = entity.span.raw_start,
            .end = entities.atomicDeleteEnd(input, cursor, entity),
        };
    }

    const start = horizontal_navigation.previousWordStart(input, cursor, entities);
    if (start == cursor) return null;
    return .{ .start = start, .end = cursor };
}

fn wordRightRange(
    input: []const u8,
    cursor: usize,
    entities: *const registered_entities.State,
) ?composer_replacement.Range {
    if (cursor >= input.len) return null;
    if (entities.entityStartingAtOrContaining(input, cursor)) |entity| {
        return .{
            .start = entity.span.raw_start,
            .end = entities.atomicDeleteEnd(input, cursor, entity),
        };
    }

    const end = horizontal_navigation.nextWordEnd(input, cursor, entities);
    if (end == cursor) return null;
    return .{ .start = cursor, .end = end };
}

fn reconcilePicker(insertion: composer_insertion.State) void {
    insertion.picker.reconcileInlinePickerAfterEdit(insertion.edit);
    insertion.picker.resetActiveCompletionIndex();
}

const Fixture = struct {
    edit: editor_state.State = .{},
    history: edit_history.State = .{},
    picker: picker_state.State = .{},
    entities: registered_entities.State = .{},
    vertical: vertical_navigation.State = .{},
    rejection: input_limit_rejection.State = .{},

    fn deinit(self: *Fixture, alloc: Allocator) void {
        self.edit.deinit(alloc);
        self.history.deinit(alloc);
        self.picker.deinit(alloc);
        self.entities.deinit(alloc);
    }

    fn deletion(
        self: *Fixture,
        images: ?*composer_replacement.ImageBlocks,
    ) State {
        return .{
            .replacement = .{
                .insertion = .{
                    .edit = &self.edit,
                    .history = &self.history,
                    .picker = &self.picker,
                    .entities = &self.entities,
                    .vertical_navigation = &self.vertical,
                    .input_limit_rejection = &self.rejection,
                },
                .images = images,
            },
        };
    }
};

test "character and word deletion use terminal-independent ranges" {
    const alloc = std.testing.allocator;
    var fixture: Fixture = .{};
    defer fixture.deinit(alloc);

    try fixture.edit.setText(alloc, "Ae\u{301}B");
    _ = fixture.edit.setCursor(1);
    try std.testing.expect(fixture.deletion(null).delete(
        alloc,
        .character_right,
    ));
    try std.testing.expectEqualStrings("AB", fixture.edit.input.items);
    try std.testing.expectEqual(@as(usize, 1), fixture.edit.cursor);

    try fixture.edit.setText(alloc, "foo-bar  ");
    fixture.history.reset(alloc);
    try std.testing.expect(fixture.deletion(null).delete(
        alloc,
        .word_left,
    ));
    try std.testing.expectEqualStrings("foo-", fixture.edit.input.items);
    try std.testing.expectEqualStrings("bar  ", fixture.history.peekUndo().?.removed.items);
}

test "word deletion removes the text that word motion moves over, as on macOS" {
    const alloc = std.testing.allocator;
    var fixture: Fixture = .{};
    defer fixture.deinit(alloc);

    const Case = struct { text: []const u8, cursor: usize, kind: Kind, after: []const u8 };
    const cases = [_]Case{
        .{ .text = "hello world", .cursor = 0, .kind = .word_right, .after = " world" },
        .{ .text = " world", .cursor = 0, .kind = .word_right, .after = "" },
        .{ .text = "hello world", .cursor = "hello".len, .kind = .word_right, .after = "hello" },
        .{ .text = "hel world", .cursor = "he".len, .kind = .word_right, .after = "he world" },
        .{ .text = "one\ntwo", .cursor = "one".len, .kind = .word_right, .after = "one" },
        .{ .text = "don't stop", .cursor = 0, .kind = .word_right, .after = " stop" },
        .{ .text = "foo—bar", .cursor = 0, .kind = .word_right, .after = "—bar" },
        .{ .text = "hello world", .cursor = "hello world".len, .kind = .word_left, .after = "hello " },
        .{ .text = "hello ", .cursor = "hello ".len, .kind = .word_left, .after = "" },
        .{ .text = "say don’t", .cursor = "say don’t".len, .kind = .word_left, .after = "say " },
        .{ .text = "foo—bar", .cursor = "foo—bar".len, .kind = .word_left, .after = "foo—" },
        .{ .text = "a 🙂", .cursor = "a 🙂".len, .kind = .word_left, .after = "" },
    };
    for (cases) |case| {
        try fixture.edit.setText(alloc, case.text);
        _ = fixture.edit.setCursor(case.cursor);
        try std.testing.expect(fixture.deletion(null).delete(alloc, case.kind));
        try std.testing.expectEqualStrings(case.after, fixture.edit.input.items);
    }
}

test "forward word deletion takes a registered image after separators whole" {
    const alloc = std.testing.allocator;
    const placeholder = "[Image #7]";
    var fixture: Fixture = .{};
    defer fixture.deinit(alloc);
    try fixture.edit.setText(alloc, "x " ++ placeholder ++ " tail");
    _ = fixture.edit.setCursor("x".len);
    try fixture.entities.image_tokens.append(alloc, .{
        .id = 7,
        .span = .{ .raw_start = "x ".len, .raw_end = "x ".len + placeholder.len },
    });
    var images: composer_replacement.ImageBlocks = .empty;
    defer {
        for (images.items) |image| types.freeImageAttachment(alloc, image);
        images.deinit(alloc);
    }
    try images.append(alloc, .{
        .id = 7,
        .path = try alloc.dupe(u8, "/tmp/7.png"),
        .media_type = try alloc.dupe(u8, "image/png"),
    });

    try std.testing.expect(fixture.deletion(&images).delete(alloc, .word_right));
    try std.testing.expectEqualStrings("x tail", fixture.edit.input.items);
    try std.testing.expectEqual(@as(usize, 0), fixture.entities.image_tokens.items.len);
    try std.testing.expectEqual(@as(usize, 0), images.items.len);
}

test "selection deletion wins and forgets the model picker highlights only when the text changes" {
    const alloc = std.testing.allocator;
    var fixture: Fixture = .{};
    defer fixture.deinit(alloc);
    try fixture.edit.setText(alloc, "alpha beta");
    fixture.picker.draft.effort_highlight = .auto;
    fixture.picker.draft.speed_highlight = "fast";
    _ = fixture.edit.beginSelection(2);
    _ = fixture.edit.extendSelection(7);
    fixture.vertical.preferred_column = 4;
    fixture.rejection = .{ .owner = .composer };

    try std.testing.expect(fixture.deletion(null).delete(
        alloc,
        .word_right,
    ));
    try std.testing.expectEqualStrings("aleta", fixture.edit.input.items);
    try std.testing.expect(fixture.edit.selectionRange() == null);
    try std.testing.expectEqual(@as(?usize, null), fixture.vertical.preferredColumn());
    try std.testing.expect(fixture.rejection.owner == null);
    try std.testing.expect(fixture.picker.draft.effort_highlight == null);

    fixture.picker.draft.effort_highlight = .auto;
    fixture.picker.draft.speed_highlight = "fast";
    _ = fixture.edit.setCursor(0);
    try std.testing.expect(!fixture.deletion(null).delete(
        alloc,
        .character_left,
    ));
    try std.testing.expect(fixture.picker.draft.effort_highlight != null);

    try std.testing.expect(fixture.deletion(null).delete(
        alloc,
        .character_right,
    ));
    try std.testing.expect(fixture.picker.draft.effort_highlight == null);
}

test "registered image deletion is atomic and releases its attachment" {
    const alloc = std.testing.allocator;
    const placeholder = "[Image #7]";
    var fixture: Fixture = .{};
    defer fixture.deinit(alloc);
    try fixture.edit.setText(alloc, placeholder ++ " tail");
    _ = fixture.edit.setCursor(0);
    try fixture.entities.image_tokens.append(alloc, .{
        .id = 7,
        .span = .{ .raw_start = 0, .raw_end = placeholder.len },
    });
    var images: composer_replacement.ImageBlocks = .empty;
    defer {
        for (images.items) |image| types.freeImageAttachment(alloc, image);
        images.deinit(alloc);
    }
    try images.append(alloc, .{
        .id = 7,
        .path = try alloc.dupe(u8, "/tmp/7.png"),
        .media_type = try alloc.dupe(u8, "image/png"),
    });

    try std.testing.expect(fixture.deletion(&images).delete(
        alloc,
        .character_right,
    ));
    try std.testing.expectEqualStrings(" tail", fixture.edit.input.items);
    try std.testing.expectEqual(@as(usize, 0), fixture.entities.image_tokens.items.len);
    try std.testing.expectEqual(@as(usize, 0), images.items.len);
    try std.testing.expect(fixture.history.peekUndo() == null);
}
