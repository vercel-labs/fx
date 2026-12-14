const std = @import("std");
const host = @import("../hosts/host.zig");
const input_loop_guard = @import("../shared/input_loop_guard.zig");
const composer_selection = @import("../input/composer_selection.zig");
const composer_replacement = @import("../input/composer_replacement.zig");
const composer_undo = @import("../input/composer_undo.zig");
const edit_history = @import("../input/edit_history.zig");
const editor_state = @import("../input/editor_state.zig");
const input_limit_rejection = @import("../input/input_limit_rejection.zig");
const picker_state = @import("../input/picker_state.zig");
const registered_entities = @import("../input/registered_entities.zig");
const vertical_navigation = @import("../input/vertical_navigation.zig");

pub const ClipboardResult = enum {
    inactive,
    copied,
    cut,
    copy_failed,
    delete_failed,
};

pub fn copySelection(
    edit: *const editor_state.State,
    clipboard: host.Clipboard,
) ClipboardResult {
    const selected = edit.selectedText() orelse return .inactive;
    if (!copyText(clipboard, selected)) return .copy_failed;
    return .copied;
}

pub fn cutSelection(
    alloc: std.mem.Allocator,
    selection: composer_selection.State,
    pending_images: ?*composer_replacement.ImageBlocks,
    clipboard: host.Clipboard,
) ClipboardResult {
    const selected = selection.selectedText() orelse return .inactive;
    if (!copyText(clipboard, selected)) return .copy_failed;
    if (!selection.delete(alloc, pending_images)) return .delete_failed;
    return .cut;
}

/// The one copy of the composer's Cmd+C and Cmd+X. The key runs on the input
/// loop, and a clipboard that starts a child, as the native one does on macOS
/// and Linux, waits for it there: the listed wait `composer_copy_clipboard`
/// until the copy moves off the loop (N1090).
fn copyText(clipboard: host.Clipboard, text: []const u8) bool {
    const known = if (clipboard.starts_child) input_loop_guard.beginKnownWait(.composer_copy_clipboard, &.{.process_spawn}) else null;
    defer if (known) |scope| scope.end();
    return clipboard.copy(text) catch false;
}

const TestInput = struct {
    edit: editor_state.State = .{},
    history: edit_history.State = .{},
    picker: picker_state.State = .{},
    entities: registered_entities.State = .{},
    vertical_navigation: vertical_navigation.State = .{},
    input_limit_rejection: input_limit_rejection.State = .{},

    fn deinit(self: *TestInput, alloc: std.mem.Allocator) void {
        self.edit.deinit(alloc);
        self.history.deinit(alloc);
        self.picker.deinit(alloc);
        self.entities.deinit(alloc);
    }

    fn selection(self: *TestInput) composer_selection.State {
        return .{ .insertion = .{
            .edit = &self.edit,
            .history = &self.history,
            .picker = &self.picker,
            .entities = &self.entities,
            .vertical_navigation = &self.vertical_navigation,
            .input_limit_rejection = &self.input_limit_rejection,
        } };
    }

    fn undo(self: *TestInput) composer_undo.State {
        return .{
            .edit = &self.edit,
            .history = &self.history,
            .picker = &self.picker,
            .entities = &self.entities,
            .vertical_navigation = &self.vertical_navigation,
            .input_limit_rejection = &self.input_limit_rejection,
        };
    }
};

const TestClipboard = struct {
    copied: std.ArrayList(u8) = .empty,
    succeed: bool = true,
    /// Stands in for the native clipboard, which starts its tool through the
    /// process door and waits for it.
    starts_child: bool = false,

    fn deinit(self: *TestClipboard, alloc: std.mem.Allocator) void {
        self.copied.deinit(alloc);
    }

    fn clipboard(self: *TestClipboard) host.Clipboard {
        return .{ .context = self, .copy_fn = copy, .starts_child = self.starts_child };
    }

    fn copy(raw_context: ?*anyopaque, bytes: []const u8) host.ClipboardError!bool {
        const self: *TestClipboard = @ptrCast(@alignCast(raw_context.?));
        if (self.starts_child) input_loop_guard.noteBlockingWork(.process_spawn);
        if (!self.succeed) return false;
        self.copied.appendSlice(std.testing.allocator, bytes) catch return error.CopyFailed;
        return true;
    }
};

test "selection clipboard operations copy before cut" {
    const alloc = std.testing.allocator;
    var input: TestInput = .{};
    defer input.deinit(alloc);
    try input.edit.setText(alloc, "alpha beta");
    _ = input.selection().begin(0);
    _ = input.selection().extend("alpha".len);

    var test_clipboard: TestClipboard = .{};
    defer test_clipboard.deinit(alloc);
    try std.testing.expectEqual(
        ClipboardResult.copied,
        copySelection(&input.edit, test_clipboard.clipboard()),
    );
    try std.testing.expectEqualStrings("alpha", test_clipboard.copied.items);
    try std.testing.expectEqualStrings("alpha beta", input.edit.input.items);

    test_clipboard.copied.clearRetainingCapacity();
    try std.testing.expectEqual(
        ClipboardResult.cut,
        cutSelection(alloc, input.selection(), null, test_clipboard.clipboard()),
    );
    try std.testing.expectEqualStrings("alpha", test_clipboard.copied.items);
    try std.testing.expectEqualStrings(" beta", input.edit.input.items);
    try std.testing.expect(try input.undo().undo(alloc));
    try std.testing.expectEqualStrings("alpha beta", input.edit.input.items);
}

test "Cmd+C and Cmd+X in the composer wait for a clipboard tool only at their listed site" {
    const alloc = std.testing.allocator;
    var input: TestInput = .{};
    defer input.deinit(alloc);
    try input.edit.setText(alloc, "alpha beta");
    _ = input.selection().begin(0);
    _ = input.selection().extend("alpha".len);
    var test_clipboard: TestClipboard = .{ .starts_child = true };
    defer test_clipboard.deinit(alloc);

    // The keys run on the input loop.
    input_loop_guard.enter();
    defer input_loop_guard.leave();
    const reports = input_loop_guard.reportCountForTest();
    try std.testing.expectEqual(ClipboardResult.copied, copySelection(&input.edit, test_clipboard.clipboard()));
    try std.testing.expectEqual(ClipboardResult.cut, cutSelection(alloc, input.selection(), null, test_clipboard.clipboard()));
    try std.testing.expectEqual(reports, input_loop_guard.reportCountForTest());
    try std.testing.expectEqualStrings("alphaalpha", test_clipboard.copied.items);
    try std.testing.expectEqualStrings(" beta", input.edit.input.items);
}

test "failed clipboard copy preserves selection and text" {
    const alloc = std.testing.allocator;
    var input: TestInput = .{};
    defer input.deinit(alloc);
    try input.edit.setText(alloc, "alpha beta");
    _ = input.selection().begin(0);
    _ = input.selection().extend("alpha".len);

    var test_clipboard: TestClipboard = .{ .succeed = false };
    defer test_clipboard.deinit(alloc);
    try std.testing.expectEqual(
        ClipboardResult.copy_failed,
        cutSelection(alloc, input.selection(), null, test_clipboard.clipboard()),
    );
    try std.testing.expectEqualStrings("alpha beta", input.edit.input.items);
    try std.testing.expectEqualStrings("alpha", input.selection().selectedText().?);
}
