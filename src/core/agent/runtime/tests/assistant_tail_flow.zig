const std = @import("std");
const assistant_presentation = @import("../../assistant_presentation.zig");
const runtime_assistant_stream = @import("../assistant_stream.zig");
const test_support = @import("support.zig");

const Event = assistant_presentation.Event;
const SemanticPresentationSink = runtime_assistant_stream.SemanticPresentationSink;
const StreamChunkContext = runtime_assistant_stream.StreamChunkContext;
const FakeAgentRuntimeDeps = test_support.FakeAgentRuntimeDeps;

const TailCapture = struct {
    alloc: std.mem.Allocator,
    calls: usize = 0,
    rules: usize = 0,
    last_events: usize = 0,
    last_text: std.ArrayList(u8) = .empty,
    history: std.ArrayList([]u8) = .empty,

    fn deinit(self: *TailCapture) void {
        self.last_text.deinit(self.alloc);
        for (self.history.items) |entry| self.alloc.free(entry);
        self.history.deinit(self.alloc);
    }

    fn sink(self: *TailCapture) SemanticPresentationSink {
        return .{
            .ctx = self,
            .table = unexpectedTable,
            .code_block = unexpectedCodeBlock,
            .thematic_rule = unexpectedRule,
            .assistant_tail = capture,
        };
    }

    fn sinkCountingRules(self: *TailCapture) SemanticPresentationSink {
        var value = self.sink();
        value.thematic_rule = countRule;
        return value;
    }

    fn countRule(raw: *anyopaque) !void {
        const self: *TailCapture = @ptrCast(@alignCast(raw));
        self.rules += 1;
    }

    fn capture(raw: *anyopaque, alloc: std.mem.Allocator, events: []Event) !void {
        const self: *TailCapture = @ptrCast(@alignCast(raw));
        self.calls += 1;
        self.last_events = events.len;
        self.last_text.clearRetainingCapacity();
        for (events) |event| switch (event) {
            .text => |text| try self.last_text.appendSlice(self.alloc, text),
            else => {},
        };
        try self.history.append(self.alloc, try self.alloc.dupe(u8, self.last_text.items));
        // Freed only on success: on an error the events stay the stream's.
        assistant_presentation.freeEventSlice(alloc, events);
    }

    fn unexpectedTable(_: *anyopaque, _: assistant_presentation.TablePayload) !void {
        @panic("tail test saw a committed table");
    }

    fn unexpectedCodeBlock(_: *anyopaque, _: assistant_presentation.CodeBlockPayload) !void {
        @panic("tail test saw a committed code block");
    }

    fn unexpectedRule(_: *anyopaque) !void {
        @panic("tail test saw a committed rule");
    }
};

test "the stream sends the open line as a tail and not as committed text" {
    const alloc = std.testing.allocator;
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var deps = hooks.deps();
    var capture_state = TailCapture{ .alloc = alloc };
    defer capture_state.deinit();
    var stream_ctx = StreamChunkContext{
        .hooks = &deps,
        .turn_id = 1,
        .alloc = alloc,
        .semantic_presentation = capture_state.sink(),
    };
    defer stream_ctx.deinit();

    runtime_assistant_stream.onStreamContentChunk(&stream_ctx, "Plain **bo");

    // The open bold waits for its partner, so the tail shows only "Plain" and
    // never shows "bo" in a style that could still change (FXC-2779).
    try std.testing.expectEqual(@as(usize, 0), hooks.texts.items.len);
    try std.testing.expectEqual(@as(usize, 1), capture_state.calls);
    try std.testing.expectEqualStrings("Plain", capture_state.history.items[0]);
    try std.testing.expect(std.mem.find(u8, capture_state.last_text.items, "**") == null);
}

test "the stream sends a tail only when it changes" {
    const alloc = std.testing.allocator;
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var deps = hooks.deps();
    var capture_state = TailCapture{ .alloc = alloc };
    defer capture_state.deinit();
    var stream_ctx = StreamChunkContext{
        .hooks = &deps,
        .turn_id = 1,
        .alloc = alloc,
        .semantic_presentation = capture_state.sink(),
    };
    defer stream_ctx.deinit();

    runtime_assistant_stream.onStreamContentChunk(&stream_ctx, "Done.\n");
    try runtime_assistant_stream.flushAssistantStream(&stream_ctx);
    const settled = capture_state.calls;
    try runtime_assistant_stream.flushAssistantStream(&stream_ctx);
    try std.testing.expectEqual(settled, capture_state.calls);

    // "**bo" adds no decided word, so its step sends nothing new.
    runtime_assistant_stream.onStreamContentChunk(&stream_ctx, "Plain **bo");
    try std.testing.expectEqual(settled + 1, capture_state.calls);
    try std.testing.expectEqualStrings("Plain", capture_state.history.items[settled]);

    runtime_assistant_stream.onStreamContentChunk(&stream_ctx, "**\n");
    try std.testing.expectEqual(settled + 2, capture_state.calls);
    try std.testing.expectEqualStrings("Plain \x1b[1mbo\x1b[22m\n", capture_state.history.items[settled + 1]);

    try runtime_assistant_stream.flushAssistantStream(&stream_ctx);
    try std.testing.expectEqual(settled + 3, capture_state.calls);
    try std.testing.expectEqual(@as(usize, 0), capture_state.last_events);

    try runtime_assistant_stream.flushAssistantStream(&stream_ctx);
    try std.testing.expectEqual(settled + 3, capture_state.calls);
}

test "the stream ends with an empty tail" {
    const alloc = std.testing.allocator;
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var deps = hooks.deps();
    var capture_state = TailCapture{ .alloc = alloc };
    defer capture_state.deinit();
    var stream_ctx = StreamChunkContext{
        .hooks = &deps,
        .turn_id = 1,
        .alloc = alloc,
        .semantic_presentation = capture_state.sink(),
    };
    defer stream_ctx.deinit();

    runtime_assistant_stream.onStreamContentChunk(&stream_ctx, "Plain **bo");
    try std.testing.expectEqual(@as(usize, 1), capture_state.calls);
    try std.testing.expectEqualStrings("Plain", capture_state.history.items[0]);

    try runtime_assistant_stream.finishAssistantTail(&stream_ctx);
    try std.testing.expectEqual(@as(usize, 2), capture_state.calls);
    try std.testing.expectEqual(@as(usize, 0), capture_state.last_events);
}

test "a tool boundary flush sends an empty tail" {
    const alloc = std.testing.allocator;
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var deps = hooks.deps();
    var capture_state = TailCapture{ .alloc = alloc };
    defer capture_state.deinit();
    var stream_ctx = StreamChunkContext{
        .hooks = &deps,
        .turn_id = 1,
        .alloc = alloc,
        .semantic_presentation = capture_state.sink(),
    };
    defer stream_ctx.deinit();

    runtime_assistant_stream.onStreamContentChunk(&stream_ctx, "Plain **bo");
    try std.testing.expectEqual(@as(usize, 1), capture_state.calls);
    try std.testing.expectEqualStrings("Plain", capture_state.history.items[0]);
    try std.testing.expect(capture_state.last_events > 0);

    try runtime_assistant_stream.flushAssistantStream(&stream_ctx);
    try std.testing.expectEqual(@as(usize, 2), capture_state.calls);
    try std.testing.expectEqual(@as(usize, 0), capture_state.last_events);
}

test "a sink with no tail consumer gets no tail and builds no preview" {
    const alloc = std.testing.allocator;
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var deps = hooks.deps();
    var capture_state = TailCapture{ .alloc = alloc };
    defer capture_state.deinit();
    var consuming_ctx = StreamChunkContext{
        .hooks = &deps,
        .turn_id = 1,
        .alloc = alloc,
        .semantic_presentation = capture_state.sink(),
    };
    defer consuming_ctx.deinit();
    runtime_assistant_stream.onStreamContentChunk(&consuming_ctx, "Plain **bo");
    try std.testing.expectEqual(@as(usize, 1), consuming_ctx.tail_previews_built);

    var no_tail_owner: u8 = 0;
    var silent_ctx = StreamChunkContext{
        .hooks = &deps,
        .turn_id = 1,
        .alloc = alloc,
        .semantic_presentation = .{
            .ctx = &no_tail_owner,
            .table = TailCapture.unexpectedTable,
            .code_block = TailCapture.unexpectedCodeBlock,
            .thematic_rule = TailCapture.unexpectedRule,
            .assistant_tail = null,
        },
    };
    defer silent_ctx.deinit();
    runtime_assistant_stream.onStreamContentChunk(&silent_ctx, "Plain **bo");
    try runtime_assistant_stream.finishAssistantTail(&silent_ctx);
    try std.testing.expectEqual(@as(usize, 0), silent_ctx.tail_previews_built);
    try std.testing.expectEqual(@as(usize, 0), silent_ctx.sent_tail.items.len);
}

test "an unchanged open line is not sent twice" {
    const alloc = std.testing.allocator;
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var deps = hooks.deps();
    var capture_state = TailCapture{ .alloc = alloc };
    defer capture_state.deinit();
    var stream_ctx = StreamChunkContext{
        .hooks = &deps,
        .turn_id = 1,
        .alloc = alloc,
        .semantic_presentation = capture_state.sink(),
    };
    defer stream_ctx.deinit();

    runtime_assistant_stream.onStreamContentChunk(&stream_ctx, "Hello there");
    const after_open = capture_state.calls;
    try std.testing.expect(after_open > 0);
    try std.testing.expect(capture_state.last_events > 0);

    // The last word still waits for a blank, so the shown tail stays "Hello".
    runtime_assistant_stream.onStreamContentChunk(&stream_ctx, "!");
    try std.testing.expectEqual(after_open, capture_state.calls);
    try std.testing.expectEqual(@as(usize, 0), hooks.texts.items.len);
}

fn expectTailSentAgainAfterCommit(chunk: []const u8, expected_rules: usize) !void {
    const alloc = std.testing.allocator;
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var deps = hooks.deps();
    var capture_state = TailCapture{ .alloc = alloc };
    defer capture_state.deinit();
    var stream_ctx = StreamChunkContext{
        .hooks = &deps,
        .turn_id = 1,
        .alloc = alloc,
        .semantic_presentation = capture_state.sinkCountingRules(),
    };
    defer stream_ctx.deinit();

    // A blank ends the word, so the open line shows it.
    runtime_assistant_stream.onStreamContentChunk(&stream_ctx, "REPEAT ");
    const before = capture_state.calls;
    try std.testing.expectEqualStrings("REPEAT", capture_state.last_text.items);

    // The commit clears the consumer's tail, so the same open line must be sent again.
    runtime_assistant_stream.onStreamContentChunk(&stream_ctx, chunk);
    try std.testing.expectEqual(expected_rules, capture_state.rules);
    try std.testing.expect(hooks.texts.items.len > 0 or capture_state.rules > 0);
    try std.testing.expectEqual(before + 1, capture_state.calls);
    try std.testing.expectEqualStrings("REPEAT", capture_state.last_text.items);
}

test "an equal open line after a committed paragraph is sent again" {
    try expectTailSentAgainAfterCommit("\n\nREPEAT ", 0);
}

test "an equal open line after a committed rule is sent again" {
    try expectTailSentAgainAfterCommit("\n\n---\n\nREPEAT ", 1);
}

test "a live tail sink shows partial words and unfinished bold across staged and resolved paths" {
    const alloc = std.testing.allocator;
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var deps = hooks.deps();
    var capture_state = TailCapture{ .alloc = alloc };
    defer capture_state.deinit();
    var sink = capture_state.sink();
    sink.open_line_preview = .live;
    var stream_ctx = StreamChunkContext{
        .hooks = &deps,
        .turn_id = 1,
        .alloc = alloc,
        .semantic_presentation = sink,
        .response_language_expected = .latin,
    };
    defer stream_ctx.deinit();

    // Four bytes stays under the 5-byte language probe threshold and goes through
    // the staged tail preview path.
    runtime_assistant_stream.onStreamContentChunk(&stream_ctx, "read");
    try std.testing.expectEqual(@as(usize, 0), hooks.texts.items.len);
    try std.testing.expectEqual(@as(usize, 1), capture_state.calls);
    try std.testing.expectEqualStrings("read", capture_state.last_text.items);

    // Completing the word resolves the language gate and updates the live tail in place.
    runtime_assistant_stream.onStreamContentChunk(&stream_ctx, "ing");
    try std.testing.expectEqualStrings("reading", capture_state.last_text.items);

    runtime_assistant_stream.onStreamContentChunk(&stream_ctx, " **bo");
    try std.testing.expectEqualStrings("reading \x1b[1mbo\x1b[22m", capture_state.last_text.items);
    try std.testing.expect(std.mem.find(u8, capture_state.last_text.items, "**") == null);

    runtime_assistant_stream.onStreamContentChunk(&stream_ctx, "ld**");
    try std.testing.expectEqualStrings("reading \x1b[1mbold\x1b[22m", capture_state.last_text.items);
}
