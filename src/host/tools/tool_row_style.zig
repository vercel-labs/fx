//! A tool row's styles, as fx's terminals draw them: the label, then the
//! value in the theme's tool text color. The engine words the row of a call
//! whose arguments still stream in (`types.ToolRowWords`) and reads no theme;
//! the TUI and fx ask style it here, as they style the rows they word
//! themselves (plan row L18g-7).
const std = @import("std");
const types = @import("shared").types;
const text_utils = @import("shared").text_utils;
const active_theme = @import("../theme/active_theme.zig");
const tool_presentation = @import("../../libfx/tools/tools.zig").tool_presentation;

const Allocator = std.mem.Allocator;

/// A row that names a value: the label, a reset, then the value in tool text,
/// with `value_spec` the format of the value.
fn valueRow(comptime value_spec: []const u8) []const u8 {
    return "● {s}\x1b[0m {s}{" ++ value_spec ++ "}\x1b[0m";
}

/// A tool row's status line: a bold label, then the value in tool text.
/// The label is fx's own words. The value comes from outside fx, such as a
/// path, a query, or a tool name, so its control bytes are written as
/// visible escapes; text already escaped stays the same. The caller owns the
/// returned text.
pub fn formatToolActionValue(alloc: Allocator, label: []const u8, value: []const u8) Allocator.Error![]u8 {
    return alloc.print(valueRow("f"), .{ label, active_theme.current().tool_stdout_style, text_utils.terminalSafe(value) });
}

/// The status line of a call made through `fx mcp call` once it ended, the
/// same live and when a resume shows the row again. The caller owns the
/// returned text.
pub fn bridgeCallRowSummary(alloc: Allocator, tool: []const u8, outcome: types.BridgeCallOutcome) Allocator.Error![]u8 {
    return formatToolActionValue(alloc, tool_presentation.bridgeCallRowLabel(outcome), tool);
}

/// The row the engine worded, styled: its label and, once the call names
/// one, its value as the engine shows it. The caller owns the returned text.
pub fn formatRowWords(alloc: Allocator, words: types.ToolRowWords) Allocator.Error![]u8 {
    const value = words.value orelse return alloc.print("● {s}\x1b[0m", .{words.label});
    return alloc.print(valueRow("s"), .{ words.label, active_theme.current().tool_stdout_style, value });
}

/// `event` as a terminal draws it: a progress row the engine worded gets its
/// words styled as its text, and any other event stays as it is. A styled
/// text lives in `arena`.
pub fn styledLifecycle(arena: Allocator, event: types.ToolLifecycleEvent) Allocator.Error!types.ToolLifecycleEvent {
    const progress = switch (event) {
        .progress => |value| value,
        else => return event,
    };
    const words = progress.words orelse return event;
    var styled = progress;
    styled.text = try formatRowWords(arena, words);
    styled.words = null;
    return .{ .progress = styled };
}

test "a worded row with a value styles as a row the host words, and one with none ends its label" {
    const alloc = std.testing.allocator;
    const worded = try formatRowWords(alloc, .{ .label = "Reading", .value = "notes.md" });
    defer alloc.free(worded);
    const own = try formatToolActionValue(alloc, "Reading", "notes.md");
    defer alloc.free(own);
    try std.testing.expectEqualStrings(own, worded);
    try std.testing.expectEqualStrings("● Reading\x1b[0m \x1b[38;5;245mnotes.md\x1b[0m", worded);
    const bare = try formatRowWords(alloc, .{ .label = "Matching" });
    defer alloc.free(bare);
    try std.testing.expectEqualStrings("● Matching\x1b[0m", bare);
}

test "only a progress row the engine worded changes its text" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const id: types.ToolLifecycleId = .{ .turn_id = 1, .call_id = "c1" };
    const worded = try styledLifecycle(arena, .{ .progress = .{ .id = id, .text = "● Reading notes.md", .words = .{ .label = "Reading", .value = "notes.md" } } });
    try std.testing.expectEqualStrings("● Reading\x1b[0m \x1b[38;5;245mnotes.md\x1b[0m", worded.progress.text);
    try std.testing.expect(worded.progress.words == null);
    const own = try styledLifecycle(arena, .{ .progress = .{ .id = id, .text = "\x1b[1m● MCP progress\x1b[0m" } });
    try std.testing.expectEqualStrings("\x1b[1m● MCP progress\x1b[0m", own.progress.text);
}
