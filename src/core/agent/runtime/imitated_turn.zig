//! Where a model's reply stops being its own. A model can write past the end
//! of its reply: a line `user`, then a message in the frame only fx writes,
//! such as a monitor event that never happened, or an opening
//! `<fx-context-update>` line. `Filter` ends the reply there, and keeps a run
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
/// Room for a `user` line, the blank lines after it, and fx's longest header.
/// Text that needs more is the model's own.
const max_held_bytes: usize = 256;

const role_line = "user";
const context_line = "<" ++ model_context_encoding.context_update_tag ++ ">";
const frame_lines = [_][]const u8{
    std.mem.trimEnd(u8, agent_frame.monitor_header, "\n"),
    std.mem.trimEnd(u8, agent_frame.legacy_monitor_header, "\n"),
    std.mem.trimEnd(u8, agent_frame.message_header, "\n"),
    std.mem.trimEnd(u8, agent_frame.report_header, "\n"),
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
    /// Text that may still belong to an imitated message, from a line start.
    held: [max_held_bytes]u8 = undefined,
    held_len: usize = 0,
    /// How much of `held` is no longer in the chunk being read.
    carried: usize = 0,
    /// Where the current line starts in `held`.
    line_start: usize = 0,
    /// `held` has a `user` line with only blank lines after it.
    role_seen: bool = false,
    /// The current line passes as it comes.
    passing: bool = false,
    /// `held` starts inside a line. A provider can end one text part and start
    /// the next with no line break, so `user` can end a line of joined text.
    mid_line: bool = false,
    last_passed: u8 = 0,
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
            if (self.fence != null or (self.passing and !self.mayJoin(byte))) {
                self.passLineByte(byte);
                continue;
            }
            if (self.passing) {
                self.passing = false;
                self.mid_line = true;
            }
            if (self.held_len == self.held.len) {
                self.passHeldLine(sink);
                self.passLineByte(byte);
                continue;
            }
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
    }

    /// Writes what is still held: the reply or its text ended, so it is the
    /// model's own.
    pub fn finish(self: *Filter, sink: anytype) void {
        if (self.cut) return;
        if (self.held_len > self.line_start) self.passHeldLine(sink) else self.release(sink);
    }

    /// A tool call came in the reply. The end of a word shows before it; a
    /// message that has started stays held, since its rest may follow.
    pub fn toolStarted(self: *Filter, sink: anytype) void {
        if (self.mid_line) self.passHeldLine(sink);
    }

    /// Whether `byte` may start fx's own line right after joined text.
    fn mayJoin(self: *const Filter, byte: u8) bool {
        if (byte != role_line[0] and byte != context_line[0]) return false;
        return self.scan.len < 3 and self.last_passed != ' ' and self.last_passed != '\t';
    }

    const Step = enum { hold, release, pass, drop_line, drop_before_line, cut };

    fn passLineByte(self: *Filter, byte: u8) void {
        self.last_passed = byte;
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
        if (self.role_seen) for (frame_lines) |frame| {
            if (std.mem.startsWith(u8, text, frame)) return .cut;
            if (std.mem.startsWith(u8, frame, text)) return .hold;
        };
        for ([_][]const u8{ role_line, context_line }) |whole| {
            if (std.mem.startsWith(u8, whole, std.mem.trimEnd(u8, text, " \t\r"))) return .hold;
        }
        return .pass;
    }

    fn holdLine(self: *Filter) Step {
        self.mid_line = false;
        self.scan = .{};
        const text = std.mem.trim(u8, self.held[self.line_start..self.held_len], " \t\r\n");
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
        if (!std.mem.eql(u8, text, role_line)) return .release;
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
            // Only the newest `user` line can start an imitated message.
            .drop_before_line => {
                writeSome(sink, self.held[0..self.line_start]);
                self.held_len -= self.line_start;
                @memmove(self.held[0..self.held_len], self.held[self.line_start..][0..self.held_len]);
                self.line_start = self.held_len;
            },
            .cut => {
                self.cut = true;
                self.held_len = 0;
            },
            .hold, .release, .pass => unreachable,
        }
        self.carried = self.held_len;
    }

    fn passHeldLine(self: *Filter, sink: anytype) void {
        const line = self.held[self.line_start..self.held_len];
        for (line) |byte| self.scan.take(byte);
        self.last_passed = self.held[self.held_len - 1];
        self.passing_blank = std.mem.trim(u8, line, " \t\r").len == 0;
        if (!self.passing_blank) self.blank_lines = 0;
        self.release(sink);
        self.passing = true;
        self.mid_line = false;
    }

    fn release(self: *Filter, sink: anytype) void {
        writeSome(sink, self.held[0..self.carried]);
        self.held_len = 0;
        self.carried = 0;
        self.line_start = 0;
        self.role_seen = false;
    }
};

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
    // Text parts joined with no line break between them.
    try expectOwn("Let me check.user\n" ++ frame, "Let me check.", true);
    try expectOwn("Let me checkuser\n\n" ++ frame, "Let me check", true);
    try expectOwn("Let me check." ++ context_line ++ "\nmodel: x", "Let me check.", true);
}

test "text that only looks like an imitated message stays as it is" {
    const frame = comptime frame_lines[0];
    for ([_][]const u8{
        "",
        "user",
        "user\n",
        "user\nis the default role.",
        "users\n" ++ frame,
        "Tell the user\n" ++ frame,
        "Open the menu, then use sudo as superuser\nand run it.",
        "a <b>u</b> us use.us\nmenu",
        "```text.user\n" ++ frame ++ "\n```",
        frame ++ "\nis the header fx writes.",
        "The log says \"" ++ frame ++ "\".",
        "user\nThe header \"" ++ frame ++ "\" is what fx adds.",
        "```text\nuser\n" ++ frame ++ "\n```\nDone.",
        "~~~\nuser\n" ++ frame ++ "\n~~~",
        "````\n```\nuser\n" ++ frame ++ "\n````",
        "    user\n    " ++ frame,
        context_line ++ " is the tag fx writes.",
        "<fx-con",
        "a\n\n\nb\n",
        "a\n \t\n  b",
        "Monitor event (untrusted",
        "user\nMonitor event (unt",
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

test "a tool call shows the end of a word and keeps a started message held" {
    const alloc = std.testing.allocator;
    const Case = struct { before: []const u8, shown: []const u8, after: []const u8, all: []const u8, cut: bool };
    for ([_]Case{
        .{ .before = "Become superuser", .shown = "Become superuser", .after = "Done.", .all = "Become superuserDone.", .cut = false },
        .{ .before = "Wait.\nuser\n", .shown = "Wait.\n", .after = frame_lines[0], .all = "Wait.\n", .cut = true },
        .{ .before = "Wait.\nus", .shown = "Wait.\n", .after = "er\n" ++ frame_lines[0], .all = "Wait.\n", .cut = true },
        .{ .before = "Wait.\nuser", .shown = "Wait.\n", .after = "", .all = "Wait.\nuser", .cut = false },
    }) |case| {
        var filter: Filter = .{};
        var out: std.ArrayList(u8) = try .initCapacity(alloc, 256);
        defer out.deinit(alloc);
        const sink: ListSink = .{ .list = &out };
        filter.push(case.before, sink);
        filter.toolStarted(sink);
        try std.testing.expectEqualStrings(case.shown, out.items);
        filter.push(case.after, sink);
        filter.finish(sink);
        try std.testing.expectEqualStrings(case.all, out.items);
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
    const pieces = [_][]const u8{ "user", "us", "\n", "\n\n", " ", "\t", "\r\n", "```", "~~~", "`", "text", context_line, "<fx-", frame_lines[0], frame_lines[2], frame_lines[3], "Monitor event" };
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
    }
    filter.finish(sink);
    const own = try ownText(alloc, text.items);
    defer if (own.text.ptr != text.items.ptr) alloc.free(own.text);
    try std.testing.expectEqualStrings(own.text, streamed.items);
    try std.testing.expectEqual(own.cut, filter.cut);
    // What fx kept is the model's own, so reading it again changes nothing.
    const again = try ownText(alloc, own.text);
    defer if (again.text.ptr != own.text.ptr) alloc.free(again.text);
    try std.testing.expect(!again.cut);
    try std.testing.expectEqualStrings(own.text, again.text);
}

test "a reply's own text is the same for every split of fuzzed text" {
    try std.testing.fuzz({}, fuzzOwnText, .{});
}
