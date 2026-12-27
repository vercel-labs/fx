//! Where a model's reply stops being its own. A model can write past the end
//! of its reply: an optional `user` or `media` line, then a message in the
//! frame only fx writes, such as a monitor event that never happened, or an
//! opening `<fx-context-update>` line. `Filter` ends the reply there, and keeps a run
//! of blank lines from growing with each reply that copies the one before.
//! Text inside a fenced code block passes as it is. The orchestrator then asks
//! the model to go on from what is real (`decide`,
//! `tests/tla/agent_runtime/ImitatedTurn.tla`). Pure: no I/O, no clock;
//! only `ownText` allocates.

const std = @import("std");
const agent_frame = @import("../../shared/agent_frame.zig");
const model_context_encoding = @import("../../shared/model_context_encoding.zig");
const text_utils = @import("../../shared/text_utils.zig");

const Allocator = std.mem.Allocator;

/// Blank lines in a row a reply keeps outside a fenced code block.
const max_blank_lines: usize = 10;
/// Imitating replies in a row that fx answers with a note. The next one ends
/// the turn with the text the model wrote itself.
const max_notes_in_a_row: usize = 2;
/// A line indented further is code, not the start of a message.
const max_indent: usize = 3;
/// Room for a `user` or `media` line, the blank lines after it, and fx's
/// longest header. Text that needs more is the model's own.
const max_held_bytes: usize = 1024;

const role_lines = [_][]const u8{ "user", "media" };
const context_line = "<" ++ model_context_encoding.context_update_tag ++ ">";
const frame_lines = [_][]const u8{
    std.mem.trimEnd(u8, agent_frame.monitor_header, "\n"),
    std.mem.trimEnd(u8, agent_frame.legacy_monitor_header, "\n"),
    std.mem.trimEnd(u8, agent_frame.message_header, "\n"),
    std.mem.trimEnd(u8, agent_frame.report_header, "\n"),
    std.mem.trimEnd(u8, agent_frame.background_tool_header, "\n"),
};

pub const Action = enum {
    /// Keep the model's own text, say what was removed, and let it go on.
    continue_turn,
    /// End the turn with the model's own text.
    end_turn,
};

pub fn decide(earlier_in_a_row: usize, step_left: bool) Action {
    return if (step_left and earlier_in_a_row < max_notes_in_a_row) .continue_turn else .end_turn;
}

const Fence = struct { char: u8, len: usize };

/// What the bytes of the current line say about a code fence.
const FenceScan = struct {
    indent: usize = 0,
    char: u8 = 0,
    len: usize = 0,
    in_run: bool = true,
    char_after: bool = false,
    text_after: bool = false,

    fn take(self: *FenceScan, byte: u8) void {
        if (self.len == 0) {
            if (byte == ' ' and self.in_run) {
                self.indent += 1;
            } else if ((byte == '`' or byte == '~') and self.in_run) {
                self.char = byte;
                self.len = 1;
            } else self.in_run = false;
            return;
        }
        if (self.in_run and byte == self.char) {
            self.len += 1;
            return;
        }
        self.in_run = false;
        if (byte == self.char) self.char_after = true;
        if (byte != ' ' and byte != '\t' and byte != '\r') self.text_after = true;
    }

    /// The fence open after this line, given the one open before it.
    fn after(self: FenceScan, open: ?Fence) ?Fence {
        const marks = self.len >= 3 and self.indent <= max_indent;
        if (open) |fence| {
            const closes = marks and self.char == fence.char and self.len >= fence.len and !self.text_after;
            return if (closes) null else fence;
        }
        // A backtick later on the line makes it inline code.
        if (!marks or (self.char == '`' and self.char_after)) return null;
        return .{ .char = self.char, .len = self.len };
    }
};

pub const Filter = struct {
    /// The rest of the reply is not the model's own.
    cut: bool = false,
    /// Where in the reply's text, as pushed, the imitated message starts.
    cut_at: usize = 0,
    /// Bytes pushed before the chunk being read.
    seen: usize = 0,
    held_at: usize = 0,
    line_at: usize = 0,
    /// Text that may still belong to an imitated message, from a line start.
    held: [max_held_bytes]u8 = undefined,
    held_len: usize = 0,
    /// How much of `held` is no longer in the chunk being read.
    carried: usize = 0,
    /// Where the current line starts in `held`.
    line_start: usize = 0,
    /// `held` has a `user` or `media` line with only blank lines after it.
    role_seen: bool = false,
    /// The current line passes as it comes.
    passing: bool = false,
    /// The next byte starts a text part of its own, so an imitated message can
    /// start there with no line break before it.
    part_start: bool = false,
    /// `held` starts inside a line, at a text part's start.
    joined: bool = false,
    /// How much of `held` a tool call made show before its line ended, and
    /// where in the reply's text that ends.
    shown: usize = 0,
    shown_to: usize = 0,
    /// The passing line has only blanks so far.
    passing_blank: bool = false,
    blank_lines: usize = 0,
    fence: ?Fence = null,
    scan: FenceScan = .{},

    /// Gives `sink.write` what `chunk` adds to the model's own reply, as
    /// slices of `chunk` wherever it can.
    pub fn push(self: *Filter, chunk: []const u8, sink: anytype) void {
        // `chunk[from..]` without the bytes still held is the model's own.
        var from: usize = 0;
        for (chunk, 1..) |byte, end| {
            if (self.cut) return;
            const part_start = self.part_start;
            self.part_start = false;
            const may_join = self.passing and !self.passing_blank and self.fence == null and self.scan.len < 3;
            if (part_start and may_join and startsMessage(byte)) {
                self.passing = false;
                self.joined = true;
            }
            if (self.passing or self.fence != null) {
                self.passLineByte(byte);
                continue;
            }
            if (self.held_len == self.held.len) {
                self.passHeldLine(sink);
                self.passLineByte(byte);
                continue;
            }
            const at = self.seen + end - 1;
            if (self.held_len == 0) self.held_at = at;
            if (self.held_len == self.line_start) self.line_at = at;
            self.held[self.held_len] = byte;
            self.held_len += 1;
            const step = if (byte == '\n') self.holdLine() else self.holdText();
            switch (step) {
                .hold => {},
                .release => self.release(sink),
                .pass => self.passHeldLine(sink),
                .drop_line, .drop_before_line, .cut => {
                    writeSome(sink, chunk[from .. end - (self.held_len - self.carried)]);
                    from = end;
                    self.settle(step, sink);
                },
            }
        }
        if (self.cut) return;
        writeSome(sink, chunk[from .. chunk.len - (self.held_len - self.carried)]);
        self.carried = self.held_len;
        self.seen += chunk.len;
    }

    /// Writes what is still held: the reply or its text ended, so it is the
    /// model's own.
    pub fn finish(self: *Filter, sink: anytype) void {
        if (self.cut) return;
        if (self.held_len > self.line_start) self.passHeldLine(sink) else self.release(sink);
    }

    /// The text part ended: reasoning or another part follows. A message that
    /// has started stays held, since its rest may still come.
    pub fn partEnded(self: *Filter) void {
        self.part_start = true;
    }

    /// A tool call follows the text part, so a word it ends with shows above
    /// the call. The word still counts as a message's start.
    pub fn toolStarted(self: *Filter, sink: anytype) void {
        if (self.cut) return;
        self.partEnded();
        const word = std.mem.trim(u8, self.held[self.line_start..self.held_len], " \t\r");
        if (self.role_seen or word.len == 0) return;
        if (!isRolePrefix(word) and !std.mem.eql(u8, word, context_line[0..1])) return;
        writeSome(sink, self.held[self.shown..self.held_len]);
        self.shown = self.held_len;
        self.shown_to = self.seen;
    }

    const Step = enum { hold, release, pass, drop_line, drop_before_line, cut };

    fn passLineByte(self: *Filter, byte: u8) void {
        if (byte != '\n') {
            if (byte != ' ' and byte != '\t' and byte != '\r') {
                self.passing_blank = false;
                self.blank_lines = 0;
            }
            return self.scan.take(byte);
        }
        if (self.passing_blank) self.blank_lines += 1;
        self.fence = self.scan.after(self.fence);
        self.scan = .{};
        self.passing = false;
    }

    fn holdText(self: *const Filter) Step {
        const line = self.held[self.line_start..self.held_len];
        const text = std.mem.trimStart(u8, line, " ");
        if (std.mem.trim(u8, text, " \t\r").len == 0) return .hold;
        if (line.len - text.len > max_indent) return .pass;
        for (frame_lines) |frame| {
            if (std.mem.startsWith(u8, text, frame)) return .cut;
            if (std.mem.startsWith(u8, frame, text)) return .hold;
        }
        const trimmed = std.mem.trimEnd(u8, text, " \t\r");
        if (std.mem.startsWith(u8, context_line, trimmed) or isRolePrefix(trimmed)) return .hold;
        return .pass;
    }

    fn holdLine(self: *Filter) Step {
        self.scan = .{};
        const text = std.mem.trim(u8, self.held[self.line_start..self.held_len], " \t\r\n");
        const joined = self.joined;
        self.joined = false;
        if (text.len == 0 and joined) {
            self.blank_lines = 0;
            return .release;
        }
        if (text.len == 0) {
            self.blank_lines += 1;
            if (self.blank_lines > max_blank_lines) return .drop_line;
            // One blank line only ends a paragraph, so it shows at once.
            if (self.blank_lines == 1 and !self.role_seen) return .release;
            self.line_start = self.held_len;
            return .hold;
        }
        self.blank_lines = 0;
        if (std.mem.eql(u8, text, context_line)) return .cut;
        // A line that started like one of fx's and ended early.
        if (!isRoleLine(text)) return .release;
        if (self.role_seen) return .drop_before_line;
        self.role_seen = true;
        self.line_start = self.held_len;
        return .hold;
    }

    /// Removes from `held` what `step` ends, once the chunk's own bytes
    /// before it are written.
    fn settle(self: *Filter, step: Step, sink: anytype) void {
        switch (step) {
            .drop_line => self.held_len = self.line_start,
            // Only the newest `user` or `media` line can start an imitated message.
            .drop_before_line => {
                writeSome(sink, self.held[self.shown..self.line_start]);
                self.shown = 0;
                self.held_len -= self.line_start;
                @memmove(self.held[0..self.held_len], self.held[self.line_start..][0..self.held_len]);
                self.line_start = self.held_len;
                self.held_at = self.line_at;
            },
            .cut => {
                self.cut = true;
                self.cut_at = if (self.shown > 0) self.shown_to else self.held_at;
                self.held_len = 0;
            },
            .hold, .release, .pass => unreachable,
        }
        self.carried = self.held_len;
    }

    fn passHeldLine(self: *Filter, sink: anytype) void {
        const line = self.held[self.line_start..self.held_len];
        for (line) |byte| self.scan.take(byte);
        self.passing_blank = !self.joined and std.mem.trim(u8, line, " \t\r").len == 0;
        if (!self.passing_blank) self.blank_lines = 0;
        self.release(sink);
        self.passing = true;
    }

    fn release(self: *Filter, sink: anytype) void {
        if (self.carried > self.shown) writeSome(sink, self.held[self.shown..self.carried]);
        self.shown = 0;
        self.joined = false;
        self.held_len = 0;
        self.carried = 0;
        self.line_start = 0;
        self.role_seen = false;
    }
};

fn isRoleLine(text: []const u8) bool {
    for (role_lines) |role| if (std.mem.eql(u8, text, role)) return true;
    return false;
}

fn isRolePrefix(text: []const u8) bool {
    for (role_lines) |role| if (std.mem.startsWith(u8, role, text)) return true;
    return false;
}

fn startsMessage(byte: u8) bool {
    if (byte == context_line[0] or byte == ' ') return true;
    for (role_lines) |role| if (byte == role[0]) return true;
    for (frame_lines) |frame| if (byte == frame[0]) return true;
    return false;
}

fn writeSome(sink: anytype, text: []const u8) void {
    if (text.len > 0) sink.write(text);
}

const ListSink = struct {
    list: *std.ArrayList(u8),

    fn write(self: ListSink, text: []const u8) void {
        self.list.appendSliceAssumeCapacity(text);
    }
};

pub const Own = struct { text: []const u8, cut: bool };

/// The part of the whole reply `text` that is the model's own: `text` itself
/// when that is all of it, or else a copy in `alloc`.
pub fn ownText(alloc: Allocator, text: []const u8) Allocator.Error!Own {
    var filter: Filter = .{};
    var out: std.ArrayList(u8) = try .initCapacity(alloc, text.len);
    errdefer out.deinit(alloc);
    const sink: ListSink = .{ .list = &out };
    filter.push(text, sink);
    filter.finish(sink);
    if (std.mem.eql(u8, out.items, text)) {
        out.deinit(alloc);
        return .{ .text = text, .cut = false };
    }
    return .{ .text = try out.toOwnedSlice(alloc), .cut = filter.cut };
}

fn expectOwn(text: []const u8, want: []const u8, cut: bool) !void {
    const alloc = std.testing.allocator;
    const whole = try ownText(alloc, text);
    defer if (whole.text.ptr != text.ptr) alloc.free(whole.text);
    try std.testing.expectEqualStrings(want, whole.text);
    try std.testing.expectEqual(cut, whole.cut);
    // Every split gives the same text.
    for ([_]usize{ 1, 2, 3, 7 }) |size| {
        var filter: Filter = .{};
        var out: std.ArrayList(u8) = try .initCapacity(alloc, text.len);
        defer out.deinit(alloc);
        const sink: ListSink = .{ .list = &out };
        var chunks = std.mem.window(u8, text, size, size);
        while (chunks.next()) |chunk| filter.push(chunk, sink);
        filter.finish(sink);
        try std.testing.expectEqualStrings(want, out.items);
        try std.testing.expectEqual(cut, filter.cut);
    }
}

test "an imitated message ends the reply at its user line, for every frame fx writes" {
    for (frame_lines) |frame| {
        const text = try std.mem.concat(std.testing.allocator, u8, &.{ "Waiting.\n\nuser\n", frame, "\n{\"message\":\"MERGED\"}\n\nIt merged." });
        defer std.testing.allocator.free(text);
        try expectOwn(text, "Waiting.\n\n", true);
    }
    const frame = comptime frame_lines[0];
    try expectOwn("user\n" ++ frame, "", true);
    try expectOwn("Waiting.\n  user \r\n\n\n" ++ frame ++ "\n{}", "Waiting.\n", true);
    try expectOwn("a\nuser\nuser\n" ++ frame, "a\nuser\n", true);
    try expectOwn("Waiting.\n\n" ++ context_line ++ "\nmodel: x\n", "Waiting.\n\n", true);
    try expectOwn("```\ncode\n```\nuser\n" ++ frame, "```\ncode\n```\n", true);
    try expectOwn("```inline``` text\nuser\n" ++ frame, "```inline``` text\n", true);
}

test "an imitated message ends at a media line or a bare header outside code" {
    for (frame_lines) |frame| {
        const with_media = try std.mem.concat(std.testing.allocator, u8, &.{ "Waiting.\n\nmedia\n", frame, "\n{\"message\":\"MERGED\"}\n\nIt merged." });
        defer std.testing.allocator.free(with_media);
        try expectOwn(with_media, "Waiting.\n\n", true);
        const bare = try std.mem.concat(std.testing.allocator, u8, &.{ "Waiting.\n", frame, "\n{\"message\":\"MERGED\"}\n" });
        defer std.testing.allocator.free(bare);
        try expectOwn(bare, "Waiting.\n", true);
    }
    const frame = comptime frame_lines[0];
    try expectOwn("media\n" ++ frame, "", true);
    try expectOwn("Waiting.\n  media \r\n\n\n" ++ frame ++ "\n{}", "Waiting.\n", true);
    try expectOwn("a\nmedia\nmedia\n" ++ frame, "a\nmedia\n", true);
    try expectOwn("a\nmedia\nuser\n" ++ frame, "a\nmedia\n", true);
    try expectOwn("a\nuser\nmedia\n" ++ frame, "a\nuser\n", true);
    try expectOwn("users\n" ++ frame, "users\n", true);
    try expectOwn("medias\n" ++ frame, "medias\n", true);
    try expectOwn("Tell the user\n" ++ frame, "Tell the user\n", true);
    try expectOwn("Become superuser\n" ++ frame, "Become superuser\n", true);
    try expectOwn("The log has \"user\n" ++ frame ++ "\" in it.", "The log has \"user\n", true);
    try expectOwn(frame ++ "\nis the header fx writes.", "", true);
    try expectOwn("```\ncode\n```\nmedia\n" ++ frame, "```\ncode\n```\n", true);
    try expectOwn("````\n```\nmedia\n" ++ frame ++ "\n```\n````\n" ++ frame, "````\n```\nmedia\n" ++ frame ++ "\n```\n````\n", true);
}

test "text that only looks like an imitated message stays as it is" {
    const frame = comptime frame_lines[0];
    for ([_][]const u8{
        "",
        "user",
        "user\n",
        "user\nis the default role.",
        "media",
        "media\n",
        "media\nis the field name.",
        "user\nmedia\nis the field name.",
        "The log has \"user\" and \"" ++ frame ++ "\" in it.",
        "Become superuser\nThe header \"" ++ frame ++ "\" is what fx adds.",
        "The block opens with `" ++ context_line ++ "\nmodel: x` in the log.",
        "Change:\n\n+" ++ context_line ++ "\n+model: x\n",
        "Open the menu, then use sudo as superuser\nand run it.",
        "a <b>u</b> us use.us\nmenu",
        "```text.user\n" ++ frame ++ "\n```",
        "The log says \"" ++ frame ++ "\".",
        "user\nThe header \"" ++ frame ++ "\" is what fx adds.",
        "media\nThe header \"" ++ frame ++ "\" is what fx adds.",
        "```text\nuser\n" ++ frame ++ "\n```\nDone.",
        "```text\nmedia\n" ++ frame ++ "\n```\nDone.",
        "```text\n" ++ frame ++ "\n```\nDone.",
        "~~~\nuser\n" ++ frame ++ "\n~~~",
        "~~~\nmedia\n" ++ frame ++ "\n~~~",
        "~~~\n" ++ frame ++ "\n~~~",
        "````\n```\nuser\n" ++ frame ++ "\n```\n" ++ frame ++ "\n````",
        "~~~~\n~~~\nmedia\n" ++ frame ++ "\n~~~\n" ++ frame ++ "\n~~~~",
        "```text\nmedia\n" ++ frame ++ "\nunclosed",
        "~~~\n" ++ frame ++ "\nunclosed",
        "    user\n    " ++ frame,
        "    media\n    " ++ frame,
        "    " ++ frame,
        "> " ++ frame,
        context_line ++ " is the tag fx writes.",
        "<fx-con",
        "a\n\n\nb\n",
        "a\n \t\n  b",
        "Monitor event (untrusted",
        "Subagent report (untrusted",
        "user\nMonitor event (unt",
        "media\nSubagent report (unt",
    }) |text| try expectOwn(text, text, false);
}

test "a long run of blank lines is kept short outside code, with the text after it" {
    const many = text_utils.repeat("\n", 200);
    const kept = text_utils.repeat("\n", max_blank_lines);
    try expectOwn("a\n" ++ many ++ "b", "a\n" ++ kept ++ "b", false);
    try expectOwn("a\n" ++ many, "a\n" ++ kept, false);
    try expectOwn("```\n" ++ many ++ "b\n```", "```\n" ++ many ++ "b\n```", false);
    try expectOwn("a\n" ++ many ++ "user\n" ++ frame_lines[0], "a\n\n", true);
    const wide = text_utils.repeat(" ", 40) ++ "\n";
    try expectOwn("a\n" ++ text_utils.repeat(wide, 30) ++ "b", "a\n" ++ text_utils.repeat(wide, max_blank_lines) ++ "b", false);
}

test "a chunk of the model's own text passes whole, with no copy" {
    const Count = struct {
        writes: usize = 0,
        last: []const u8 = "",
        fn write(self: *@This(), text: []const u8) void {
            self.writes += 1;
            self.last = text;
        }
    };
    var count: Count = .{};
    var filter: Filter = .{};
    const chunk = "One line.\n\nuses of it\nand more\n";
    filter.push(chunk, &count);
    try std.testing.expectEqual(@as(usize, 1), count.writes);
    try std.testing.expect(count.last.ptr == chunk.ptr and count.last.len == chunk.len);
}

test "a message is found at the start of a text part, and where it starts is known" {
    const alloc = std.testing.allocator;
    const frame = comptime frame_lines[0];
    const Case = struct { parts: []const []const u8, own: []const u8, cut_at: ?usize };
    for ([_]Case{
        .{ .parts = &.{ "Let me check.", "user\n" ++ frame }, .own = "Let me check.", .cut_at = 13 },
        .{ .parts = &.{ "GOOD:", "  user\n" ++ frame }, .own = "GOOD:", .cut_at = 5 },
        .{ .parts = &.{ "a", " \n", "\nb" }, .own = "a \n\nb", .cut_at = null },
        .{ .parts = &.{ "```\na", " b\n```\n" ++ text_utils.repeat("\n", 12), "c" }, .own = "```\na b\n```\n" ++ text_utils.repeat("\n", max_blank_lines) ++ "c", .cut_at = null },
        .{ .parts = &.{ "Let me check:", context_line ++ "\nmodel: x" }, .own = "Let me check:", .cut_at = 13 },
        .{ .parts = &.{ "Wait.\nuser\n", frame }, .own = "Wait.\n", .cut_at = 6 },
        .{ .parts = &.{ "Wait.\nus", "er\n" ++ frame }, .own = "Wait.\n", .cut_at = 6 },
        .{ .parts = &.{ "a\n" ++ text_utils.repeat("\n", 50), "user\n" ++ frame }, .own = "a\n\n", .cut_at = 3 },
        .{ .parts = &.{ "a\nuser\n", "user\n" ++ frame }, .own = "a\nuser\n", .cut_at = 7 },
        .{ .parts = &.{ "Become superuser", "Done." }, .own = "Become superuserDone.", .cut_at = null },
        .{ .parts = &.{ "Let me check.", "users wait.\n" ++ frame }, .own = "Let me check.users wait.\n", .cut_at = 25 },
        .{ .parts = &.{ "Let me check.", "media\n" ++ frame }, .own = "Let me check.", .cut_at = 13 },
        .{ .parts = &.{ "GOOD:", "  media\n" ++ frame }, .own = "GOOD:", .cut_at = 5 },
        .{ .parts = &.{ "Let me check.", frame }, .own = "Let me check.", .cut_at = 13 },
        .{ .parts = &.{ "Wait.\nme", "dia\n" ++ frame }, .own = "Wait.\n", .cut_at = 6 },
        .{ .parts = &.{ "```text", "user\n" ++ frame }, .own = "```textuser\n" ++ frame, .cut_at = null },
        .{ .parts = &.{ "```text", "media\n" ++ frame }, .own = "```textmedia\n" ++ frame, .cut_at = null },
        .{ .parts = &.{ "```text", frame }, .own = "```text" ++ frame, .cut_at = null },
    }) |case| {
        var filter: Filter = .{};
        var out: std.ArrayList(u8) = try .initCapacity(alloc, 256);
        defer out.deinit(alloc);
        const sink: ListSink = .{ .list = &out };
        for (case.parts) |part| {
            for (part) |byte| filter.push(&.{byte}, sink);
            filter.partEnded();
        }
        filter.finish(sink);
        try std.testing.expectEqualStrings(case.own, out.items);
        try std.testing.expectEqual(case.cut_at, if (filter.cut) filter.cut_at else null);
    }
}

test "a line that a tool call leaves open shows before the call" {
    const alloc = std.testing.allocator;
    const Case = struct { before: []const u8, shown: []const u8, after: []const u8, own: []const u8, cut: bool };
    for ([_]Case{
        .{ .before = "First.\nuser", .shown = "First.\nuser", .after = "Done.", .own = "First.\nuserDone.", .cut = false },
        .{ .before = "First.\n\n\nus", .shown = "First.\n\n\nus", .after = "", .own = "First.\n\n\nus", .cut = false },
        .{ .before = "First.\nuser\n", .shown = "First.\n", .after = frame_lines[0], .own = "First.\n", .cut = true },
        .{ .before = "First.\n<", .shown = "First.\n<", .after = "b>", .own = "First.\n<b>", .cut = false },
        .{ .before = "First.\nuser\nMonitor ev", .shown = "First.\n", .after = frame_lines[0]["Monitor ev".len..], .own = "First.\n", .cut = true },
        .{ .before = "First.\n<fx-con", .shown = "First.\n", .after = context_line["<fx-con".len..] ++ "\n", .own = "First.\n", .cut = true },
        .{ .before = "First.\nuser", .shown = "First.\nuser", .after = "\n" ++ frame_lines[0], .own = "First.\nuser", .cut = true },
        .{ .before = "First.\nmedia", .shown = "First.\nmedia", .after = "Done.", .own = "First.\nmediaDone.", .cut = false },
        .{ .before = "First.\nmedia", .shown = "First.\nmedia", .after = "\n" ++ frame_lines[0], .own = "First.\nmedia", .cut = true },
        .{ .before = "First.\nmedia\n", .shown = "First.\n", .after = frame_lines[0], .own = "First.\n", .cut = true },
        .{ .before = "First.\nMonitor ev", .shown = "First.\n", .after = frame_lines[0]["Monitor ev".len..], .own = "First.\n", .cut = true },
    }) |case| {
        var filter: Filter = .{};
        var out: std.ArrayList(u8) = try .initCapacity(alloc, 256);
        defer out.deinit(alloc);
        const sink: ListSink = .{ .list = &out };
        filter.push(case.before, sink);
        filter.toolStarted(sink);
        filter.toolStarted(sink);
        try std.testing.expectEqualStrings(case.shown, out.items);
        filter.push(case.after, sink);
        filter.finish(sink);
        try std.testing.expectEqualStrings(case.own, out.items);
        try std.testing.expectEqual(case.cut, filter.cut);
    }
}

test "a model that imitates in a row gets two notes, then the turn ends" {
    try std.testing.expectEqual(Action.continue_turn, decide(0, true));
    try std.testing.expectEqual(Action.continue_turn, decide(1, true));
    try std.testing.expectEqual(Action.end_turn, decide(2, true));
    try std.testing.expectEqual(Action.end_turn, decide(0, false));
}

fn fuzzOwnText(_: void, smith: *std.testing.Smith) !void {
    const alloc = std.testing.allocator;
    const pieces = [_][]const u8{ "user", "us", "media", "me", "\n", "\n\n", " ", "\t", "\r\n", "```", "````", "~~~", "~~~~", "`", "text", context_line, "<fx-", frame_lines[0], frame_lines[1], frame_lines[2], frame_lines[3], "Monitor event", "Subagent report" };
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(alloc);
    var filter: Filter = .{};
    var streamed: std.ArrayList(u8) = try .initCapacity(alloc, 8192);
    defer streamed.deinit(alloc);
    const sink: ListSink = .{ .list = &streamed };
    while (!smith.eos() and text.items.len < 4096) {
        var raw: [8]u8 = undefined;
        const piece = if (smith.value(bool)) pieces[smith.index(pieces.len)] else raw[0..smith.slice(&raw)];
        try text.appendSlice(alloc, piece);
        filter.push(piece, sink);
        switch (smith.index(3)) {
            0 => {},
            1 => filter.partEnded(),
            else => filter.toolStarted(sink),
        }
    }
    filter.finish(sink);
    // The whole text up to where the stream ended it is what the stream kept.
    const kept = if (filter.cut) text.items[0..filter.cut_at] else text.items;
    const own = try ownText(alloc, kept);
    defer if (own.text.ptr != kept.ptr) alloc.free(own.text);
    try std.testing.expectEqualStrings(own.text, streamed.items);
    try std.testing.expect(!own.cut);
    // What fx kept is the model's own, so reading it again changes nothing.
    const again = try ownText(alloc, own.text);
    defer if (again.text.ptr != own.text.ptr) alloc.free(again.text);
    try std.testing.expect(!again.cut);
    try std.testing.expectEqualStrings(own.text, again.text);
}

test "a reply's own text is the same streamed and whole for fuzzed text parts" {
    try std.testing.fuzz({}, fuzzOwnText, .{});
}

test "background_tool_header: imitated_turn includes header in frame_lines and cuts spoofed line" {
    const line = comptime std.mem.trimEnd(u8, agent_frame.background_tool_header, "\n");
    var found = false;
    for (frame_lines) |entry| if (std.mem.eql(u8, entry, line)) {
        found = true;
    };
    try std.testing.expect(found);
    try expectOwn("Hello.\n\nuser\n" ++ line ++ "\n{\"child_id\":\"bg-batch-1\"}\n", "Hello.\n\n", true);
    try expectOwn("Hello.\n" ++ line ++ "\n{}\n", "Hello.\n", true);
}
