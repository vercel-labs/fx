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
    last_delta_bytes: usize = 0,
    max_call_bytes: usize = 0,
    staged_prefix: std.ArrayList(u8) = .empty,
    last_text: std.ArrayList(u8) = .empty,
    history: std.ArrayList([]u8) = .empty,

    fn deinit(self: *TailCapture) void {
        self.staged_prefix.deinit(self.alloc);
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

    fn capture(raw: *anyopaque, alloc: std.mem.Allocator, update: assistant_presentation.AssistantTailUpdate) !void {
        const self: *TailCapture = @ptrCast(@alignCast(raw));
        self.calls += 1;
        self.last_delta_bytes = update.prefix_delta.len;
        var call_bytes: usize = update.prefix_delta.len;
        switch (update.mode) {
            .replace => self.staged_prefix.clearRetainingCapacity(),
            .staged_start => {
                self.staged_prefix.clearRetainingCapacity();
                try self.staged_prefix.appendSlice(self.alloc, update.prefix_delta);
            },
            .staged_extend => try self.staged_prefix.appendSlice(self.alloc, update.prefix_delta),
        }
        self.last_events = update.events.len + @intFromBool(self.staged_prefix.items.len > 0);
        self.last_text.clearRetainingCapacity();
        try self.last_text.appendSlice(self.alloc, self.staged_prefix.items);
        for (update.events) |event| switch (event) {
            .text => |text| {
                call_bytes += text.len;
                try self.last_text.appendSlice(self.alloc, text);
            },
            else => {},
        };
        if (call_bytes > self.max_call_bytes) self.max_call_bytes = call_bytes;
        try self.history.append(self.alloc, try self.alloc.dupe(u8, self.last_text.items));
        // Freed only on success: on an error the update stays the stream's.
        update.deinit(alloc);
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
    // never shows "bo" in a style that could still change.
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

test "a live tail sink withholds under-threshold bytes and shows partial words and unfinished bold once accepted" {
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

    // Four bytes stays under the 5-byte language probe threshold, so nothing is
    // drawn on screen yet while the reply could still be rejected.
    runtime_assistant_stream.onStreamContentChunk(&stream_ctx, "read");
    try std.testing.expectEqual(@as(usize, 0), hooks.texts.items.len);
    try std.testing.expectEqual(@as(usize, 0), capture_state.calls);
    try std.testing.expectEqual(@as(usize, 0), capture_state.last_text.items.len);

    // Completing the word resolves the language gate and shows the full live tail.
    runtime_assistant_stream.onStreamContentChunk(&stream_ctx, "ing");
    try std.testing.expect(stream_ctx.response_language_accepted);
    try std.testing.expectEqualStrings("reading", capture_state.last_text.items);

    runtime_assistant_stream.onStreamContentChunk(&stream_ctx, " **bo");
    try std.testing.expectEqualStrings("reading \x1b[1mbo\x1b[22m", capture_state.last_text.items);
    try std.testing.expect(std.mem.find(u8, capture_state.last_text.items, "**") == null);

    runtime_assistant_stream.onStreamContentChunk(&stream_ctx, "ld**");
    try std.testing.expectEqualStrings("reading \x1b[1mbold\x1b[22m", capture_state.last_text.items);
}

fn formatFixedLine(buf: []u8, prefix: []const u8, number: usize, width: usize) []const u8 {
    std.debug.assert(width <= buf.len and width >= 12);
    const head = std.mem.print(buf, "{s}-{d:0>3} ", .{ prefix, number }) catch unreachable;
    const fill_end = width - 1;
    var i = head.len;
    while (i < fill_end) : (i += 1) {
        buf[i] = if ((i - head.len) % 5 == 4 and i + 1 < fill_end) ' ' else 'w';
    }
    buf[fill_end] = '\n';
    return buf[0..width];
}

test "held language gate keeps all 45x105 lines past 4 KiB off screen until accept and commits identically" {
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
        .response_language_hold_until_completion = true,
    };
    defer stream_ctx.deinit();

    var all_input: std.ArrayList(u8) = .empty;
    defer all_input.deinit(alloc);

    var line_buf: [105]u8 = undefined;
    for (1..46) |number| {
        const line = formatFixedLine(&line_buf, "vis", number, 105);
        runtime_assistant_stream.onStreamContentChunk(&stream_ctx, line);
        try all_input.appendSlice(alloc, line);
    }
    try std.testing.expect(all_input.items.len > 4096);
    try std.testing.expectEqual(@as(usize, 0), hooks.texts.items.len);
    try std.testing.expectEqual(@as(usize, 0), capture_state.calls);
    try std.testing.expectEqual(@as(usize, 0), capture_state.last_text.items.len);

    const extra_eligible = "EXTRA_VISIBLE_45X105";
    runtime_assistant_stream.onStreamContentChunk(&stream_ctx, extra_eligible);
    try all_input.appendSlice(alloc, extra_eligible);
    try std.testing.expectEqual(@as(usize, 0), hooks.texts.items.len);
    try std.testing.expectEqual(@as(usize, 0), capture_state.calls);

    runtime_assistant_stream.onStreamContentChunk(&stream_ctx, "");
    try std.testing.expectEqual(@as(usize, 0), capture_state.calls);

    try stream_ctx.accept_staged_response_language();
    try runtime_assistant_stream.flushAssistantStream(&stream_ctx);
    try runtime_assistant_stream.finishAssistantTail(&stream_ctx);
    try std.testing.expectEqual(@as(usize, 0), capture_state.last_events);

    var baseline_hooks = FakeAgentRuntimeDeps.init(alloc);
    defer baseline_hooks.deinit();
    var baseline_deps = baseline_hooks.deps();
    var baseline_capture = TailCapture{ .alloc = alloc };
    defer baseline_capture.deinit();
    var baseline_ctx = StreamChunkContext{
        .hooks = &baseline_deps,
        .turn_id = 1,
        .alloc = alloc,
        .semantic_presentation = baseline_capture.sink(),
    };
    defer baseline_ctx.deinit();
    runtime_assistant_stream.onStreamContentChunk(&baseline_ctx, all_input.items);
    try runtime_assistant_stream.flushAssistantStream(&baseline_ctx);
    try runtime_assistant_stream.finishAssistantTail(&baseline_ctx);

    var staged_joined: std.ArrayList(u8) = .empty;
    defer staged_joined.deinit(alloc);
    for (hooks.texts.items) |span| try staged_joined.appendSlice(alloc, span);

    var baseline_joined: std.ArrayList(u8) = .empty;
    defer baseline_joined.deinit(alloc);
    for (baseline_hooks.texts.items) |span| try baseline_joined.appendSlice(alloc, span);

    try std.testing.expectEqualStrings(baseline_joined.items, staged_joined.items);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, staged_joined.items, "vis-001"));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, staged_joined.items, "vis-045"));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, staged_joined.items, "EXTRA_VISIBLE_45X105"));
}

test "held language gate draws nothing past 4 KiB while probe is undecided, and rejection drops without commit" {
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
        .response_language_hold_until_completion = false,
    };
    defer stream_ctx.deinit();

    runtime_assistant_stream.onStreamContentChunk(&stream_ctx, "```txt\n");
    var line_buf: [52]u8 = undefined;
    var raw_bytes: usize = 7;
    for (1..86) |number| {
        const line = std.mem.print(&line_buf, "code-{d:0>3} 1234567890 1234567890 1234567890 123456789\n", .{number}) catch unreachable;
        try std.testing.expectEqual(@as(usize, 52), line.len);
        raw_bytes += line.len;
        runtime_assistant_stream.onStreamContentChunk(&stream_ctx, line);
    }
    runtime_assistant_stream.onStreamContentChunk(&stream_ctx, "```\n");
    raw_bytes += 4;
    try std.testing.expect(raw_bytes > 4096);
    try std.testing.expect(stream_ctx.holdsTextForLanguageCheck());
    try std.testing.expectEqual(@as(usize, 0), hooks.texts.items.len);
    try std.testing.expectEqual(@as(usize, 0), capture_state.calls);

    runtime_assistant_stream.onStreamContentChunk(&stream_ctx, "probe-active-next");
    try std.testing.expect(stream_ctx.holdsTextForLanguageCheck());
    try std.testing.expectEqual(@as(usize, 0), hooks.texts.items.len);
    try std.testing.expectEqual(@as(usize, 0), capture_state.calls);

    stream_ctx.drop_staged_response_language_candidate();
    try std.testing.expect(!stream_ctx.holdsTextForLanguageCheck());
    try std.testing.expectEqual(@as(usize, 0), hooks.texts.items.len);
    try std.testing.expectEqual(@as(usize, 0), capture_state.calls);
    try std.testing.expectEqual(@as(usize, 0), capture_state.last_events);

    try stream_ctx.beginRecoveryAttempt();
    runtime_assistant_stream.onStreamContentChunk(&stream_ctx, "Retry English reply.\n");
    try runtime_assistant_stream.flushAssistantStream(&stream_ctx);
    try runtime_assistant_stream.finishAssistantTail(&stream_ctx);
    try std.testing.expect(stream_ctx.response_language_accepted);

    var committed: std.ArrayList(u8) = .empty;
    defer committed.deinit(alloc);
    for (hooks.texts.items) |span| try committed.appendSlice(alloc, span);
    try std.testing.expectEqualStrings("Retry English reply.\n", committed.items);
    try std.testing.expect(std.mem.find(u8, committed.items, "code-001") == null);
    try std.testing.expect(std.mem.find(u8, committed.items, "probe-active-next") == null);
}

test "held language gate preserves cancellation policy across long Latin and mismatched replies without drawing" {
    const alloc = std.testing.allocator;

    {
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
            .response_language_expected = .latin,
            .response_language_hold_until_completion = true,
        };
        defer stream_ctx.deinit();

        var line_buf: [52]u8 = undefined;
        for (1..251) |number| {
            const line = formatFixedLine(&line_buf, "long", number, 52);
            runtime_assistant_stream.onStreamContentChunk(&stream_ctx, line);
            try std.testing.expectEqual(@as(usize, 0), capture_state.calls);
        }
        try std.testing.expectEqualStrings("", stream_ctx.accepted_source());
        const cancelled_source = stream_ctx.interruption_source_or("");
        try std.testing.expect(std.mem.startsWith(u8, cancelled_source, "long-001 "));
        try std.testing.expect(std.mem.find(u8, cancelled_source, "long-250 ") != null);
    }

    {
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
            .response_language_expected = .latin,
            .response_language_hold_until_completion = false,
        };
        defer stream_ctx.deinit();

        var line_buf: [96]u8 = undefined;
        for (1..90) |number| {
            const line = std.mem.print(&line_buf, "第{d:0>3}行：我会先检查锁文件和依赖清单配置。\n", .{number}) catch unreachable;
            runtime_assistant_stream.onStreamContentChunk(&stream_ctx, line);
            try std.testing.expectEqual(@as(usize, 0), capture_state.calls);
        }
        try std.testing.expectEqual(@as(usize, 0), hooks.texts.items.len);
        try std.testing.expectEqualStrings("", stream_ctx.accepted_source());
        try std.testing.expectEqualStrings("", stream_ctx.interruption_source_or(""));
    }
}

test "text_and_tail delivers committed text and replacement tail atomically and rolls back on error" {
    const alloc = std.testing.allocator;
    const AtomicCapture = struct {
        alloc: std.mem.Allocator,
        atomic_calls: usize = 0,
        tail_only_calls: usize = 0,
        fail_next: bool = false,
        committed: std.ArrayList(u8) = .empty,
        last_tail: std.ArrayList(u8) = .empty,

        fn deinit(self: *@This()) void {
            self.committed.deinit(self.alloc);
            self.last_tail.deinit(self.alloc);
        }

        fn pushTail(raw: *anyopaque, a: std.mem.Allocator, update: assistant_presentation.AssistantTailUpdate) !void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.tail_only_calls += 1;
            self.last_tail.clearRetainingCapacity();
            for (update.events) |ev| if (ev == .text) try self.last_tail.appendSlice(self.alloc, ev.text);
            update.deinit(a);
        }

        fn pushTextAndTail(raw: *anyopaque, a: std.mem.Allocator, text: []const u8, update: assistant_presentation.AssistantTailUpdate) !void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            if (self.fail_next) {
                self.fail_next = false;
                return error.OutOfMemory;
            }
            self.atomic_calls += 1;
            try self.committed.appendSlice(self.alloc, text);
            self.last_tail.clearRetainingCapacity();
            for (update.events) |ev| if (ev == .text) try self.last_tail.appendSlice(self.alloc, ev.text);
            update.deinit(a);
        }
    };

    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var deps = hooks.deps();
    var cap = AtomicCapture{ .alloc = alloc };
    defer cap.deinit();
    var stream_ctx = StreamChunkContext{
        .hooks = &deps,
        .turn_id = 1,
        .alloc = alloc,
        .semantic_presentation = .{
            .ctx = &cap,
            .table = TailCapture.unexpectedTable,
            .code_block = TailCapture.unexpectedCodeBlock,
            .thematic_rule = TailCapture.unexpectedRule,
            .assistant_tail = AtomicCapture.pushTail,
            .text_and_tail = AtomicCapture.pushTextAndTail,
            .open_line_preview = .live,
        },
    };
    defer stream_ctx.deinit();

    // First line waits in pending_top_level_line (tail only).
    runtime_assistant_stream.onStreamContentChunk(&stream_ctx, "first line\n");
    try std.testing.expectEqual(@as(usize, 0), cap.atomic_calls);
    try std.testing.expectEqual(@as(usize, 1), cap.tail_only_calls);
    try std.testing.expectEqual(@as(usize, 0), hooks.texts.items.len);

    // Second chunk commits "first line\nsecond line\n" (once "third" rules out
    // setext/definition) and leaves "third" as tail in ONE atomic call.
    runtime_assistant_stream.onStreamContentChunk(&stream_ctx, "second line\nthird");
    try std.testing.expectEqual(@as(usize, 1), cap.atomic_calls);
    try std.testing.expectEqual(@as(usize, 1), cap.tail_only_calls);
    try std.testing.expectEqual(@as(usize, 0), hooks.texts.items.len);
    try std.testing.expectEqualStrings("first line\nsecond line\n", cap.committed.items);
    try std.testing.expectEqualStrings("third", cap.last_tail.items);

    // Failure in text_and_tail must trigger rollback, keep committed unchanged, and free update without leaking.
    cap.fail_next = true;
    runtime_assistant_stream.onStreamContentChunk(&stream_ctx, " more\nfourth");
    try std.testing.expect(!cap.fail_next);
    try std.testing.expectEqual(@as(usize, 1), cap.atomic_calls);
    try std.testing.expectEqualStrings("first line\nsecond line\n", cap.committed.items);
}

test "unaccepted response-language text is never drawn as a staged tail before rejection or tool start" {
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
        .step_id = 2,
        .alloc = alloc,
        .semantic_presentation = sink,
        .response_language_expected = .latin,
        .response_language_hold_until_completion = false,
    };
    defer stream_ctx.deinit();

    runtime_assistant_stream.onStreamContentChunk(
        &stream_ctx,
        "我现在检查一下仓库里的文件配置和日志信息，确认为什么会出现这个现象。\n",
    );
    try std.testing.expect(stream_ctx.holdsTextForLanguageCheck());
    try std.testing.expectEqual(@as(usize, 0), capture_state.calls);
    try std.testing.expectEqual(@as(usize, 0), capture_state.last_text.items.len);
    try std.testing.expectEqual(@as(usize, 0), hooks.texts.items.len);

    runtime_assistant_stream.onStreamToolStart(&stream_ctx, "c1", "shell", null, null);
    try std.testing.expectEqual(@as(usize, 0), capture_state.calls);
    try std.testing.expectEqual(@as(usize, 0), hooks.texts.items.len);
    try std.testing.expect(!stream_ctx.saw_visible_text);

    stream_ctx.drop_staged_response_language_candidate();
    try std.testing.expect(!stream_ctx.holdsTextForLanguageCheck());
    try std.testing.expectEqual(@as(usize, 0), hooks.texts.items.len);
}

test "beforeToolRow resolves held English prose before tool start so prose stays ahead of tool rows" {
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
        .step_id = 2,
        .alloc = alloc,
        .semantic_presentation = sink,
        .response_language_expected = .latin,
        .response_language_hold_until_completion = true,
    };
    defer stream_ctx.deinit();

    runtime_assistant_stream.onStreamContentChunk(
        &stream_ctx,
        "Now I am checking the three workspace commands in pure English.",
    );
    // While held until completion, nothing is drawn yet and nothing is committed.
    try std.testing.expect(stream_ctx.holdsTextForLanguageCheck());
    try std.testing.expectEqual(@as(usize, 0), capture_state.calls);
    try std.testing.expectEqual(@as(usize, 0), hooks.texts.items.len);

    // When the first tool starts, pre-tool prose is complete and must accept and flush BEFORE the tool row.
    runtime_assistant_stream.onStreamToolStart(&stream_ctx, "c1", "shell", null, null);
    try std.testing.expect(stream_ctx.response_language_accepted);
    try std.testing.expect(stream_ctx.saw_visible_text);
    try std.testing.expect(stream_ctx.provisional_statuses.presentation_group_id != null);
    try std.testing.expectEqual(@as(u32, 2), stream_ctx.provisional_statuses.presentation_group_id.?.anchor_step_id);

    var committed: std.ArrayList(u8) = .empty;
    defer committed.deinit(alloc);
    for (hooks.texts.items) |span| try committed.appendSlice(alloc, span);
    try std.testing.expect(std.mem.find(u8, committed.items, "Now I am checking the three workspace commands in pure English.") != null);
}

test "resolveHeldResponseLanguageOnCancel commits eligible held text once and drops wrong-language text" {
    const alloc = std.testing.allocator;

    // 1. Eligible/undecidable held text (e.g. code block with no prose evidence) commits once on cancel.
    {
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
            .response_language_expected = .latin,
            .response_language_hold_until_completion = true,
        };
        defer stream_ctx.deinit();

        runtime_assistant_stream.onStreamContentChunk(&stream_ctx, "alpha line\nEXTRA_CANCEL_LINE");
        try std.testing.expectEqual(@as(usize, 0), hooks.texts.items.len);
        try std.testing.expectEqual(@as(usize, 0), capture_state.calls);

        try stream_ctx.resolveHeldResponseLanguageOnCancel();
        try std.testing.expect(stream_ctx.response_language_accepted);

        var committed: std.ArrayList(u8) = .empty;
        defer committed.deinit(alloc);
        for (hooks.texts.items) |span| try committed.appendSlice(alloc, span);
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, committed.items, "alpha line"));
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, committed.items, "EXTRA_CANCEL_LINE"));
    }

    // 2. Wrong-language held text (CJK on English session) is dropped on cancel and never committed.
    {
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
            .response_language_expected = .latin,
            .response_language_hold_until_completion = false,
        };
        defer stream_ctx.deinit();

        runtime_assistant_stream.onStreamContentChunk(
            &stream_ctx,
            "我现在检查一下仓库里的文件配置和日志信息，确认为什么会出现这个现象。\n",
        );
        try std.testing.expectEqual(@as(usize, 0), hooks.texts.items.len);
        try std.testing.expectEqual(@as(usize, 0), capture_state.calls);

        try stream_ctx.resolveHeldResponseLanguageOnCancel();
        try std.testing.expect(!stream_ctx.response_language_accepted);
        try std.testing.expectEqual(@as(usize, 0), hooks.texts.items.len);
        try std.testing.expectEqual(@as(usize, 0), capture_state.calls);
        try std.testing.expectEqualStrings("", stream_ctx.interruption_source_or(""));
    }
}

test "held response-language chunks mirror while staging and clear on accept, drop, recovery, and deinit" {
    const alloc = std.testing.allocator;
    const WorkerRuntime = @import("../../worker_runtime.zig").WorkerRuntime;
    const Script = @import("../../../shared/language_script.zig").Script;

    // 1. WorkerRuntime mirror append / take / clear semantics.
    {
        var worker: WorkerRuntime = .{};
        defer worker.deinit(alloc);
        worker.appendHeldLanguageChunk(alloc, .latin, "```txt\nrow-001\n");
        worker.appendHeldLanguageChunk(alloc, .latin, "row-002\n");
        const snap = worker.takeHeldLanguageText(alloc).?;
        defer alloc.free(snap.text);
        try std.testing.expectEqual(@as(?Script, .latin), snap.expected);
        try std.testing.expectEqualStrings("```txt\nrow-001\nrow-002\n", snap.text);
        try std.testing.expect(worker.takeHeldLanguageText(alloc) == null);

        worker.appendHeldLanguageChunk(alloc, .latin, "stale");
        worker.clearHeldLanguageText();
        try std.testing.expect(worker.takeHeldLanguageText(alloc) == null);
    }

    // 2. StreamChunkContext mirrors held chunks and clears on accept, drop, and deinit.
    {
        const Holder = struct {
            var worker: WorkerRuntime = .{};
            fn note(_: *anyopaque, script: ?Script, chunk: []const u8) void {
                worker.appendHeldLanguageChunk(std.testing.allocator, script, chunk);
            }
            fn clear(_: *anyopaque) void {
                worker.clearHeldLanguageText();
            }
        };
        Holder.worker = .{};
        defer Holder.worker.deinit(alloc);

        var hooks = FakeAgentRuntimeDeps.init(alloc);
        defer hooks.deinit();
        var deps = hooks.deps();
        deps.note_held_language_chunk = Holder.note;
        deps.clear_held_language_text = Holder.clear;

        var stream_ctx = StreamChunkContext{
            .hooks = &deps,
            .turn_id = 1,
            .alloc = alloc,
            .response_language_expected = .latin,
            .response_language_hold_until_completion = true,
        };
        defer stream_ctx.deinit();

        runtime_assistant_stream.onStreamContentChunk(&stream_ctx, "```txt\nexrow-001\n");
        const snap1 = Holder.worker.takeHeldLanguageText(alloc).?;
        defer alloc.free(snap1.text);
        try std.testing.expectEqualStrings("```txt\nexrow-001\n", snap1.text);

        runtime_assistant_stream.onStreamContentChunk(&stream_ctx, "exrow-002\n");
        try stream_ctx.accept_staged_response_language();
        try std.testing.expect(Holder.worker.takeHeldLanguageText(alloc) == null);
    }
}
