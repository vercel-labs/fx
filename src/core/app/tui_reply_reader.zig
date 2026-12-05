//! The TUI's reply, drawn from its own turn's protocol messages (S14c-3): the
//! model's reply chunks render with the same renderer fx ask uses
//! (`reply_renderer.ReplyRenderer`), and the points where the engine's own
//! render path closes the reply's text come from protocol facts:
//!
//! - a tool starts when `turn_progress` changes into phase `running`;
//! - a response ends with its `model_call` (purpose `turn`);
//! - a step's text and its tool calls are apart once the first `tool_call`
//!   after that `model_call` comes;
//! - a new reply message after the last one's text, unless the last
//!   response was cut at its output limit and goes on;
//! - an ACP `notice` commits the reply's open text first, and a restart is
//!   the `notice` that `sh.fx/fxText` marks `restart`;
//! - fx's own text (`sh.fx/fxText`) closes the reply's open text;
//! - the turn ends with the prompt's answer, and a turn that ends with
//!   `end_turn` closes its reply with a newline.
//!
//! The one thing it reads that is no protocol message is the reply the
//! response-language check holds back (`TextEmission.staged_source` and
//! `staged_dropped`), which only this host previews (`tests/tla/acp/
//! AcpTuiClient.tla` LocalStaysLocal).
const std = @import("std");
const reply_renderer = @import("../../libfx/lib.zig").reply_renderer;
const debug_trace = @import("../../libfx/lib.zig").debug_trace;
const sh_fx = @import("../../protocol/fx/sh_fx.zig");

const Allocator = std.mem.Allocator;
const Value = std.json.Value;

/// Where the reader draws: the reply's text, and its blocks and tail.
pub const Draw = struct {
    ctx: *anyopaque,
    text: *const fn (ctx: *anyopaque, text: []const u8) anyerror!void,
    semantic: ?reply_renderer.SemanticPresentationSink,

    fn output(self: Draw) reply_renderer.Output {
        return .{ .ctx = self.ctx, .text = self.text, .block = noBlock, .semantic = self.semantic };
    }

    fn noBlock(_: *anyopaque) void {}
};

pub const Reader = struct {
    renderer: reply_renderer.ReplyRenderer = .{},
    staged: reply_renderer.StagedPreview = .{},
    /// The length of the reply the response-language check holds.
    staged_bytes: usize = 0,
    /// The message the reply's text goes to now.
    reply_id: ?[32]u8 = null,
    /// The current response sent text, which a separator has not closed yet.
    owes_separator: bool = false,
    /// The current response ended with text, so its first tool call starts on a new line.
    tool_separator_pending: bool = false,
    /// The last response was cut at its output limit, and the next one goes on with its text.
    continues_text: bool = false,
    /// The last `turn_progress` phase was `running`.
    running: bool = false,

    pub fn deinit(self: *Reader, alloc: Allocator) void {
        self.renderer.deinit(alloc);
        self.staged.deinit(alloc);
    }

    /// One message of the turn, as `method` and its JSON `params`.
    pub fn message(self: *Reader, alloc: Allocator, draw: Draw, method: []const u8, params: []const u8) void {
        self.read(alloc, draw, method, params) catch |err| {
            debug_trace.logf("tui_reply", "event=message_dropped method={s} bytes={d} err={s}", .{ method, params.len, @errorName(err) });
        };
    }

    fn read(self: *Reader, alloc: Allocator, draw: Draw, method: []const u8, params: []const u8) !void {
        const relevant = std.mem.eql(u8, method, "session/update") or
            std.mem.eql(u8, method, sh_fx.method.session_turn_progress) or
            std.mem.eql(u8, method, sh_fx.method.session_model_call);
        if (!relevant) return;
        const parsed = try std.json.parseFromSlice(Value, alloc, params, .{});
        defer parsed.deinit();
        if (parsed.value != .object) return;
        const root = parsed.value.object;
        if (std.mem.eql(u8, method, sh_fx.method.session_turn_progress)) {
            const phase = stringOf(root.get("phase")) orelse return;
            const running = std.mem.eql(u8, phase, "running");
            if (running and !self.running) try self.toolStarts(alloc, draw);
            self.running = running;
            return;
        }
        if (std.mem.eql(u8, method, sh_fx.method.session_model_call)) {
            const purpose = stringOf(root.get("purpose")) orelse return;
            if (!std.mem.eql(u8, purpose, "turn")) return;
            try self.responseEnds(alloc, draw, stringOf(root.get("finish")));
            return;
        }
        const update = objectOf(root.get("update")) orelse return;
        const kind = stringOf(update.get("sessionUpdate")) orelse return;
        const meta = objectOf(update.get("_meta"));
        const fx_text = if (meta) |value| objectOf(value.get("sh.fx/fxText")) else null;
        if (std.mem.eql(u8, kind, "agent_message_chunk")) {
            if (fx_text != null) return self.renderer.flush(alloc, draw.output());
            const id = stringOf(update.get("messageId")) orelse return;
            const raw = if (meta) |value| objectOf(value.get("sh.fx/rawText")) else null;
            const text = (if (raw) |value| stringOf(value.get("text")) else null) orelse
                stringOf((objectOf(update.get("content")) orelse return).get("text")) orelse return;
            return self.replyChunk(alloc, draw, id, text);
        }
        if (std.mem.eql(u8, kind, "notice")) {
            // A notice is outside the reply: the reply's open text commits
            // first. This is safe because the engine sends no notice while a
            // reply streams: the stream's callbacks send only text, phase and
            // provisional rows, and every notice comes before the reply has
            // text or after the attempt's flush. So this flush commits text
            // only for the served-model notice, which comes after that flush
            // and before the model call (`tests/e2e/tui-reply-screen.test.ts`
            // "the TUI draws a reply that ends open before the served-model
            // notice the same way"). A notice that comes mid-stream would
            // need a pin of the engine's screen first.
            try self.renderer.flush(alloc, draw.output());
            const topic = fx_text orelse return;
            const notice_kind = stringOf(topic.get("kind")) orelse return;
            if (!std.mem.eql(u8, notice_kind, sh_fx.FxTextKind.restart.jsonName())) return;
            // The attempt's text goes, and the next attempt starts fresh.
            self.owes_separator = false;
            self.tool_separator_pending = false;
            self.continues_text = false;
            return;
        }
        if (std.mem.eql(u8, kind, "tool_call")) {
            if (!self.tool_separator_pending) return;
            self.tool_separator_pending = false;
            self.owes_separator = false;
            try draw.text(draw.ctx, "\n");
        }
    }

    fn replyChunk(self: *Reader, alloc: Allocator, draw: Draw, id: []const u8, text: []const u8) !void {
        if (id.len != 32) return error.InvalidMessageId;
        const same = if (self.reply_id) |current| std.mem.eql(u8, &current, id) else false;
        if (!same) {
            // A new response: the engine's stream starts each one with a new renderer.
            if (self.owes_separator and !self.continues_text) try draw.text(draw.ctx, "\n");
            self.owes_separator = false;
            self.tool_separator_pending = false;
            self.continues_text = false;
            self.renderer.deinit(alloc);
            self.renderer = .{};
            self.reply_id = id[0..32].*;
        }
        if (text.len > 0) self.owes_separator = true;
        const output = draw.output();
        // The text the language check held, as its preview showed it: what
        // showed renders at once, and the rest in word steps.
        const shown = @min(self.staged.shown_bytes, text.len);
        if (self.staged_bytes > 0) {
            self.staged.reset(alloc, &self.renderer);
            self.staged_bytes = 0;
        }
        if (shown > 0) try self.renderer.push(alloc, output, text[0..shown], .one_shot);
        if (shown < text.len) try self.renderer.push(alloc, output, text[shown..], .split_words);
    }

    /// A tool starts: the reply's text so far commits, on its own line.
    fn toolStarts(self: *Reader, alloc: Allocator, draw: Draw) !void {
        try self.renderer.flush(alloc, draw.output());
        if (self.renderer.saw_visible_text and !self.renderer.last_byte_was_newline) {
            try draw.text(draw.ctx, "\n");
            self.renderer.recordText("\n");
        }
    }

    fn responseEnds(self: *Reader, alloc: Allocator, draw: Draw, finish: ?[]const u8) !void {
        try self.renderer.flush(alloc, draw.output());
        try self.renderer.finishTail(alloc, draw.output());
        self.tool_separator_pending = self.owes_separator;
        self.continues_text = if (finish) |value| std.mem.eql(u8, value, "length") else false;
    }

    /// A chunk of the reply the response-language check holds back.
    pub fn stagedSource(self: *Reader, alloc: Allocator, draw: Draw, chunk: []const u8) void {
        if (comptime !reply_renderer.builds_previews) return;
        const sink = draw.semantic orelse return;
        if (sink.assistant_tail == null) return;
        self.staged_bytes += chunk.len;
        self.staged.push(&self.renderer, alloc, sink, chunk, self.staged_bytes) catch |err| {
            debug_trace.logf("tui_reply", "event=staged_preview_dropped bytes={d} err={s}", .{ chunk.len, @errorName(err) });
        };
    }

    /// The held reply was dropped: its preview goes.
    pub fn stagedDropped(self: *Reader, alloc: Allocator, draw: Draw) void {
        self.staged.reset(alloc, &self.renderer);
        self.staged_bytes = 0;
        self.renderer.forgetLines();
        self.renderer.finishTail(alloc, draw.output()) catch |err| {
            debug_trace.logf("tui_reply", "event=staged_tail_dropped size=1 err={s}", .{@errorName(err)});
        };
    }

    /// The prompt's answer, as JSON: the reply's text commits, and a turn that
    /// ends with `end_turn` closes it with a newline.
    pub fn turnEnds(self: *Reader, alloc: Allocator, draw: Draw, answer: []const u8) void {
        self.endTurn(alloc, draw, answer) catch |err| {
            debug_trace.logf("tui_reply", "event=turn_end_dropped bytes={d} err={s}", .{ answer.len, @errorName(err) });
        };
        self.deinit(alloc);
        self.* = .{};
    }

    fn endTurn(self: *Reader, alloc: Allocator, draw: Draw, answer: []const u8) !void {
        try self.renderer.flush(alloc, draw.output());
        try self.renderer.finishTail(alloc, draw.output());
        const parsed = try std.json.parseFromSlice(Value, alloc, answer, .{});
        defer parsed.deinit();
        if (parsed.value != .object) return;
        const reason = stringOf(parsed.value.object.get("stopReason")) orelse return;
        if (std.mem.eql(u8, reason, "end_turn")) try draw.text(draw.ctx, "\n");
    }
};

fn stringOf(value: ?Value) ?[]const u8 {
    const present = value orelse return null;
    return if (present == .string) present.string else null;
}

fn objectOf(value: ?Value) ?std.json.ObjectMap {
    const present = value orelse return null;
    return if (present == .object) present.object else null;
}

const Capture = struct {
    alloc: Allocator,
    text: std.ArrayList(u8) = .empty,

    fn draw(self: *Capture) Draw {
        return .{ .ctx = self, .text = add, .semantic = null };
    }

    fn add(ctx: *anyopaque, text: []const u8) anyerror!void {
        const self: *Capture = @ptrCast(@alignCast(ctx));
        try self.text.appendSlice(self.alloc, text);
    }
};

const id_a = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa";
const id_b = "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb";

fn replyChunkParams(alloc: Allocator, id: []const u8, text: []const u8) ![]u8 {
    return alloc.print("{{\"sessionId\":\"tui\",\"update\":{{\"sessionUpdate\":\"agent_message_chunk\",\"messageId\":\"{s}\",\"content\":{{\"type\":\"text\",\"text\":\"{s}\"}}}}}}", .{ id, text });
}

test "the reader renders a reply's chunks and starts a tool's line where the phase changes into running" {
    const alloc = std.testing.allocator;
    var capture = Capture{ .alloc = alloc };
    defer capture.text.deinit(alloc);
    var reader = Reader{};
    defer reader.deinit(alloc);
    const first = try replyChunkParams(alloc, id_a, "I will run the build");
    defer alloc.free(first);
    reader.message(alloc, capture.draw(), "session/update", first);
    reader.message(alloc, capture.draw(), sh_fx.method.session_turn_progress, "{\"sessionId\":\"tui\",\"phase\":\"running\",\"inputTokens\":0,\"outputTokens\":0,\"inputExact\":false,\"outputExact\":false}");
    // A repeated running phase starts nothing.
    reader.message(alloc, capture.draw(), sh_fx.method.session_turn_progress, "{\"sessionId\":\"tui\",\"phase\":\"running\",\"inputTokens\":5,\"outputTokens\":0,\"inputExact\":false,\"outputExact\":false}");
    try std.testing.expectEqualStrings("I will run the build\n", capture.text.items);
    reader.message(alloc, capture.draw(), sh_fx.method.session_model_call, "{\"sessionId\":\"tui\",\"purpose\":\"turn\",\"outcome\":\"completed\",\"provider\":\"gateway\",\"model\":\"m\",\"finish\":\"tool_calls\"}");
    reader.message(alloc, capture.draw(), "session/update", "{\"sessionId\":\"tui\",\"update\":{\"sessionUpdate\":\"tool_call\",\"toolCallId\":\"c\",\"title\":\"Running\",\"status\":\"pending\"}}");
    try std.testing.expectEqualStrings("I will run the build\n\n", capture.text.items);
    reader.turnEnds(alloc, capture.draw(), "{\"stopReason\":\"end_turn\"}");
    try std.testing.expectEqualStrings("I will run the build\n\n\n", capture.text.items);
}

// The case `assistant_stream.zig`'s "a cut reply that streamed no text shows
// its normalized text" pins for the engine: the TUI renders the reply's
// source as markdown, as every other reply, and as ACP clients get it
// (Pranit's choice, `docs/fx-architect-build/slices.md` S14c), while fx ask
// keeps the normalized text.
test "the reader renders a cut reply that streamed no text as markdown, not as normalized text" {
    const alloc = std.testing.allocator;
    var capture = Capture{ .alloc = alloc };
    defer capture.text.deinit(alloc);
    var reader = Reader{};
    defer reader.deinit(alloc);
    const source = try replyChunkParams(alloc, id_b, "Use **bold** and `code`.");
    defer alloc.free(source);
    reader.message(alloc, capture.draw(), sh_fx.method.session_model_call, "{\"sessionId\":\"tui\",\"purpose\":\"turn\",\"outcome\":\"completed\",\"provider\":\"gateway\",\"model\":\"m\",\"finish\":\"length\"}");
    reader.message(alloc, capture.draw(), "session/update", source);
    reader.message(alloc, capture.draw(), "session/update", "{\"sessionId\":\"tui\",\"update\":{\"sessionUpdate\":\"agent_message_chunk\",\"messageId\":\"cccccccccccccccccccccccccccccccc\",\"content\":{\"type\":\"text\",\"text\":\"The reply reached the output limit.\"},\"_meta\":{\"sh.fx/fxText\":{\"kind\":\"savedReply\"}}}}");
    try std.testing.expect(std.mem.find(u8, capture.text.items, "**") == null);
    try std.testing.expect(std.mem.find(u8, capture.text.items, "bold") != null);
    try std.testing.expect(!std.mem.eql(u8, "Use bold and code.", capture.text.items));
}

test "the reader commits a reply's open line before a notice" {
    const alloc = std.testing.allocator;
    var capture = Capture{ .alloc = alloc };
    defer capture.text.deinit(alloc);
    var reader = Reader{};
    defer reader.deinit(alloc);
    const open = try replyChunkParams(alloc, id_a, "An open line");
    defer alloc.free(open);
    reader.message(alloc, capture.draw(), "session/update", open);
    try std.testing.expect(std.mem.find(u8, capture.text.items, "An open line") == null);
    reader.message(alloc, capture.draw(), "session/update", "{\"sessionId\":\"tui\",\"update\":{\"sessionUpdate\":\"notice\",\"severity\":\"info\",\"title\":\"requested model\"}}");
    try std.testing.expect(std.mem.find(u8, capture.text.items, "An open line") != null);
}
