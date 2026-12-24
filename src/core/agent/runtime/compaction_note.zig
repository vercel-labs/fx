const std = @import("std");
const fmt_rt = @import("../../shared/fmt_rt.zig");
const Allocator = std.mem.Allocator;
const stream_provider = @import("../stream_provider.zig");
const text_utils = @import("../../shared/text_utils.zig");

/// The one question a typed `/compact` asks, in the terminal and over ACP,
/// on a model whose provider compacts the conversation itself: automatic
/// compaction stays with the provider, and this one is fx's own summary. It
/// replaces the note below there.
pub const local_compaction_question = "This compaction will happen locally, not server-side, and the model may lose some saved thinking. Continue?";
/// Its answers. Any answer but `local_compaction_yes`, a dismissed question
/// included, leaves the conversation as it was.
pub const local_compaction_yes = "Yes";
pub const local_compaction_no = "No";

/// How the person cancels a manual compaction where the note shows.
const CancelHint = enum {
    /// The terminal, where Esc cancels it.
    escape_key,
    /// An editor over ACP, whose stop control sends `session/cancel`.
    stop_prompt,

    fn sentence(self: CancelHint) []const u8 {
        return switch (self) {
            .escape_key => "Press Esc to cancel.",
            .stop_prompt => "Stop this prompt to cancel.",
        };
    }
};

/// The note a manual compaction shows before it starts, on a model OpenAI or
/// Anthropic made, as `route` says. Null for every other model. The caller
/// owns the returned text.
pub fn manualCompactionNote(alloc: Allocator, route: stream_provider.Provider, model: []const u8, hint: CancelHint) Allocator.Error!?[]u8 {
    if (!route.fromOpenAIOrAnthropic(model)) return null;
    return try fmt_rt.allocPrint(alloc, "Compaction can drop the saved thinking of {f}, so the next reply may miss some context. {s}", .{ text_utils.terminalSafe(model), hint.sentence() });
}

const TestRoute = struct {
    fn stream(_: ?*anyopaque, _: Allocator, _: stream_provider.ModelRequest) anyerror!stream_provider.Result {
        return error.UnexpectedRequest;
    }
    fn openAIOrAnthropic(model: []const u8) bool {
        return std.mem.startsWith(u8, model, "anthropic/") or std.mem.startsWith(u8, model, "openai/");
    }
    const route: stream_provider.Provider = .{ .stream_fn = stream, .from_openai_or_anthropic_fn = openAIOrAnthropic };
};

test "a manual compaction on an OpenAI or Anthropic model notes that their saved thinking can drop, and how to cancel" {
    const alloc = std.testing.allocator;
    const terminal = (try manualCompactionNote(alloc, TestRoute.route, "anthropic/claude-fable-5.2", .escape_key)).?;
    defer alloc.free(terminal);
    try std.testing.expectEqualStrings("Compaction can drop the saved thinking of anthropic/claude-fable-5.2, so the next reply may miss some context. Press Esc to cancel.", terminal);
    const editor = (try manualCompactionNote(alloc, TestRoute.route, "openai/gpt-6.1-sol", .stop_prompt)).?;
    defer alloc.free(editor);
    try std.testing.expectEqualStrings("Compaction can drop the saved thinking of openai/gpt-6.1-sol, so the next reply may miss some context. Stop this prompt to cancel.", editor);
}

test "a manual compaction on another maker's model, or on a route that names no maker, shows no note" {
    const alloc = std.testing.allocator;
    try std.testing.expectEqual(@as(?[]u8, null), try manualCompactionNote(alloc, TestRoute.route, "google/gemini-3-flash", .escape_key));
    const silent: stream_provider.Provider = .{ .stream_fn = TestRoute.stream };
    try std.testing.expectEqual(@as(?[]u8, null), try manualCompactionNote(alloc, silent, "anthropic/claude-fable-5.2", .escape_key));
}

test "the note shows a model id that holds control bytes without them" {
    const alloc = std.testing.allocator;
    const note = (try manualCompactionNote(alloc, TestRoute.route, "openai/gpt-6.1-sol\x1b[2J", .escape_key)).?;
    defer alloc.free(note);
    try std.testing.expect(std.mem.findScalar(u8, note, 0x1b) == null);
}
