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
/// A fence indented further is code, not a fence opener/closer.
const max_indent: usize = 3;
/// Room for a `user`/`media` line and fx's longest header.
/// Text that needs more is the model's own.
const max_held_bytes: usize = 1024;

const role_lines = [_][]const u8{ "user", "media" };
const context_line = "<" ++ model_context_encoding.context_update_tag ++ ">";
const frame_lines = [_][]const u8{
    std.mem.trimEnd(u8, agent_frame.monitor_header, "\n"),
    std.mem.trimEnd(u8, agent_frame.legacy_monitor_header, "\n"),
    std.mem.trimEnd(u8, agent_frame.message_header, "\n"),
    std.mem.trimEnd(u8, agent_frame.report_header, "\n"),
};

pub const Action = enum {
    /// Kept text is non-empty (or a completed provider-executed tool call stands
    /// alone) and no local tool call was dropped: finish cleanly.
    finish_clean,
    /// Kept text is empty or a local tool call was dropped, while a scoped
    /// helper or queued mail is pending: finish empty and wait.
    wait_for_child,
    /// Kept text is empty or a local tool call was dropped, and nothing is
    /// pending: discard the attempt and retry with backoff (no 3-strike cap).
    retry_discarded,
};

pub fn decide(has_kept_work: bool, dropped_local_tools: bool, has_pending_child_work: bool) Action {
    if (has_kept_work and !dropped_local_tools) return .finish_clean;
    return if (has_pending_child_work) .wait_for_child else .retry_discarded;
}

fn isRoleLine(line: []const u8) bool {
    for (role_lines) |role| if (std.mem.eql(u8, line, role)) return true;
    return false;
}

fn isFrameLine(line: []const u8) bool {
    for (frame_lines) |frame| if (std.mem.eql(u8, line, frame)) return true;
    return false;
}

fn startsCandidate(byte: u8) bool {
    if (byte == context_line[0]) return true;
    for (role_lines) |role| if (byte == role[0]) return true;
    for (frame_lines) |frame| if (byte == frame[0]) return true;
    return false;
}

fn stripOptionalTrailingCr(line: []const u8) []const u8 {
    return if (line.len > 0 and line[line.len - 1] == '\r') line[0 .. line.len - 1] else line;
}

/// True when `line` (no `\n`) is an exact prefix of `target`, or equals
/// `target` followed by a single trailing `\r` awaiting `\n`.
fn isLinePrefixOrCr(target: []const u8, line: []const u8) bool {
    if (std.mem.startsWith(u8, target, line)) return true;
    return line.len == target.len + 1 and line[target.len] == '\r' and std.mem.startsWith(u8, line, target);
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
    /// `held` has a `user` line with only blank lines after it.
    role_seen: bool = false,
    /// The current line passes as it comes.
    passing: bool = false,
    /// The next byte starts a text part of its own, so an imitated message can
    /// start there with no line break before it.
    part_start: bool = false,
    /// `held` starts inside a line, at a text part's start.
    joined: bool = false,
    /// True when `toolStarted` flushed withheld candidate bytes mid-stream so
    /// post-stream `keepOwnReply` does not retroactively cut across that boundary.
    had_tool_flush: bool = false,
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
            if (part_start and may_join and startsCandidate(byte)) {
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

    /// Writes what is still held: when `clean_eof` is true, an exact column-0
    /// frame header at EOF is cut instead of flushed. When `clean_eof` is false
    /// (cancel or transport error), all unconfirmed held bytes are released.
    pub fn finish(self: *Filter, sink: anytype, clean_eof: bool) void {
        if (self.cut) return;
        if (clean_eof and self.held_len > self.line_start) {
            const line = self.held[self.line_start..self.held_len];
            if (isFrameLine(line)) {
                self.cut = true;
                self.cut_at = self.held_at;
                self.held_len = 0;
                self.carried = 0;
                return;
            }
        }
        if (self.held_len > self.line_start) self.passHeldLine(sink) else self.release(sink);
    }

    /// The text part ended: reasoning or another part follows. A message that
    /// has started stays held, since its rest may still come.
    pub fn partEnded(self: *Filter) void {
        self.part_start = true;
    }

    /// A tool call follows: release every withheld non-matching byte in order
    /// and allow the first text after the tool start to match a column-0 header.
    pub fn toolStarted(self: *Filter, sink: anytype) void {
        if (self.cut) return;
        const mid_line = self.passing or self.joined or (self.held_len > self.line_start);
        if (self.carried > 0) self.had_tool_flush = true;
        self.release(sink);
        self.part_start = true;
        if (mid_line and self.fence == null and self.scan.len < 3) {
            self.passing = false;
            self.joined = true;
            self.scan = .{ .in_run = false };
        }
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
        // Hold whitespace-only lines only past `max_blank_lines` so the 11th+
        // blank line can be dropped without delaying ordinary indented text or
        // retaining a preceding `user`/`media` marker across a blank line.
        if (!self.role_seen and !self.joined and self.blank_lines >= max_blank_lines and
            std.mem.trim(u8, line, " \t\r").len == 0) return .hold;
        for (frame_lines) |frame| {
            if (isLinePrefixOrCr(frame, line)) return .hold;
        }
        for (role_lines) |role| {
            if (isLinePrefixOrCr(role, line)) return .hold;
        }
        if (isLinePrefixOrCr(context_line, line)) return .hold;
        return .pass;
    }

    fn holdLine(self: *Filter) Step {
        self.scan = .{};
        const raw = self.held[self.line_start .. self.held_len - 1];
        const joined = self.joined;
        self.joined = false;
        if (std.mem.trim(u8, raw, " \t\r").len == 0) {
            if (joined) {
                self.blank_lines = 0;
                return .release;
            }
            self.blank_lines += 1;
            if (!self.role_seen and self.blank_lines > max_blank_lines) return .drop_line;
            // Release blank lines immediately (and any preceding marker, since
            // a blank line breaks marker-to-header adjacency).
            return .release;
        }
        self.blank_lines = 0;
        const line = stripOptionalTrailingCr(raw);
        if (isFrameLine(line) or std.mem.eql(u8, line, context_line)) return .cut;
        if (!isRoleLine(line)) return .release;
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
                self.held_at = self.line_at;
            },
            .cut => {
                self.cut = true;
                self.cut_at = self.held_at;
                self.held_len = 0;
            },
            .hold, .release, .pass => unreachable,
        }
        self.carried = self.held_len;
    }

    fn passHeldLine(self: *Filter, sink: anytype) void {
        const line = self.held[self.line_start..self.held_len];
        if (self.joined) {
            self.scan.in_run = false;
        } else {
            for (line) |byte| self.scan.take(byte);
        }
        self.passing_blank = !self.joined and std.mem.trim(u8, line, " \t\r").len == 0;
        if (!self.passing_blank) self.blank_lines = 0;
        self.release(sink);
        self.passing = true;
    }

    fn release(self: *Filter, sink: anytype) void {
        if (self.carried > 0) writeSome(sink, self.held[0..self.carried]);
        self.joined = false;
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
fn ownText(alloc: Allocator, text: []const u8) Allocator.Error!Own {
    return ownTextWithEof(alloc, text, true);
}

/// Like `ownText`, passing `clean_eof` to `Filter.finish` so an unterminated
/// stream (`false`) never cuts an exact column-0 header lacking a trailing LF.
pub fn ownTextWithEof(alloc: Allocator, text: []const u8, clean_eof: bool) Allocator.Error!Own {
    var filter: Filter = .{};
    var out: std.ArrayList(u8) = try .initCapacity(alloc, text.len);
    errdefer out.deinit(alloc);
    const sink: ListSink = .{ .list = &out };
    filter.push(text, sink);
    filter.finish(sink, clean_eof);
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
        filter.finish(sink, true);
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
    try expectOwn("Waiting.\n  user \r\n\n\n" ++ frame ++ "\n{}", "Waiting.\n  user \r\n\n\n", true);
    try expectOwn("Waiting.\nuser\r\n" ++ frame ++ "\n{}", "Waiting.\n", true);
    try expectOwn("a\nuser\nuser\n" ++ frame, "a\nuser\n", true);
    try expectOwn("Waiting.\n\n" ++ context_line ++ "\nmodel: x\n", "Waiting.\n\n", true);
    try expectOwn("```\ncode\n```\nuser\n" ++ frame, "```\ncode\n```\n", true);
    try expectOwn("```inline``` text\nuser\n" ++ frame, "```inline``` text\n", true);
}

test "text that only looks like an imitated message stays as it is" {
    const frame = comptime frame_lines[0];
    for ([_][]const u8{
        "",
        "user",
        "user\n",
        "user\nis the default role.",
        "The log has \"user\n" ++ frame ++ "\" in it.",
        "The block opens with `" ++ context_line ++ "\nmodel: x` in the log.",
        "Change:\n\n+" ++ context_line ++ "\n+model: x\n",
        "Open the menu, then use sudo as superuser\nand run it.",
        "a <b>u</b> us use.us\nmenu",
        "```text.user\n" ++ frame ++ "\n```",
        frame ++ " is the header fx writes.",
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
    try expectOwn("a\n" ++ many ++ "user\n" ++ frame_lines[0], "a\n" ++ kept, true);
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
        .{ .parts = &.{ "GOOD:", "user\n" ++ frame }, .own = "GOOD:", .cut_at = 5 },
        .{ .parts = &.{ "GOOD:", "  user\n" ++ frame }, .own = "GOOD:  user\n", .cut_at = 12 },
        .{ .parts = &.{ "a", " \n", "\nb" }, .own = "a \n\nb", .cut_at = null },
        .{ .parts = &.{ "```\na", " b\n```\n" ++ text_utils.repeat("\n", 12), "c" }, .own = "```\na b\n```\n" ++ text_utils.repeat("\n", max_blank_lines) ++ "c", .cut_at = null },
        .{ .parts = &.{ "Let me check:", context_line ++ "\nmodel: x" }, .own = "Let me check:", .cut_at = 13 },
        .{ .parts = &.{ "Wait.\nuser\n", frame }, .own = "Wait.\n", .cut_at = 6 },
        .{ .parts = &.{ "Wait.\nus", "er\n" ++ frame }, .own = "Wait.\n", .cut_at = 6 },
        .{ .parts = &.{ "a\n" ++ text_utils.repeat("\n", 50), "user\n" ++ frame }, .own = "a\n" ++ text_utils.repeat("\n", max_blank_lines), .cut_at = 52 },
        .{ .parts = &.{ "a\nuser\n", "user\n" ++ frame }, .own = "a\nuser\n", .cut_at = 7 },
        .{ .parts = &.{ "Become superuser", "Done." }, .own = "Become superuserDone.", .cut_at = null },
        .{ .parts = &.{ "Let me check.", "users wait.\n" ++ frame }, .own = "Let me check.users wait.\n", .cut_at = 25 },
        .{ .parts = &.{ "```text", "user\n" ++ frame }, .own = "```textuser\n" ++ frame, .cut_at = null },
    }) |case| {
        var filter: Filter = .{};
        var out: std.ArrayList(u8) = try .initCapacity(alloc, 256);
        defer out.deinit(alloc);
        const sink: ListSink = .{ .list = &out };
        for (case.parts) |part| {
            for (part) |byte| filter.push(&.{byte}, sink);
            filter.partEnded();
        }
        filter.finish(sink, true);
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
        .{ .before = "First.\nuser\n", .shown = "First.\nuser\n", .after = frame_lines[0], .own = "First.\nuser\n", .cut = true },
        .{ .before = "First.\n<", .shown = "First.\n<", .after = "b>", .own = "First.\n<b>", .cut = false },
        .{ .before = "First.\nuser\nMonitor ev", .shown = "First.\nuser\nMonitor ev", .after = frame_lines[0]["Monitor ev".len..], .own = "First.\nuser\n" ++ frame_lines[0], .cut = false },
        .{ .before = "First.\n<fx-con", .shown = "First.\n<fx-con", .after = context_line["<fx-con".len..] ++ "\n", .own = "First.\n" ++ context_line ++ "\n", .cut = false },
        .{ .before = "First.\nuser", .shown = "First.\nuser", .after = "\n" ++ frame_lines[0], .own = "First.\nuser\n", .cut = true },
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
        filter.finish(sink, true);
        try std.testing.expectEqualStrings(case.own, out.items);
        try std.testing.expectEqual(case.cut, filter.cut);
    }
}

test "decide finishes on kept work without dropped tools, waits when child work is pending, else retries" {
    try std.testing.expectEqual(Action.finish_clean, decide(true, false, false));
    try std.testing.expectEqual(Action.finish_clean, decide(true, false, true));
    try std.testing.expectEqual(Action.wait_for_child, decide(false, false, true));
    try std.testing.expectEqual(Action.wait_for_child, decide(true, true, true));
    try std.testing.expectEqual(Action.retry_discarded, decide(false, false, false));
    try std.testing.expectEqual(Action.retry_discarded, decide(true, true, false));
}

fn fuzzOwnText(_: void, smith: *std.testing.Smith) !void {
    const alloc = std.testing.allocator;
    const pieces = [_][]const u8{ "user", "us", "media", "me", "\n", "\n\n", "\r", " ", "\t", "\r\n", "```", "````", "~~~", "~~~~", "`", "text", context_line, "<fx-", frame_lines[0], frame_lines[1], frame_lines[2], frame_lines[3], "Monitor event", " extra" };
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(alloc);
    var filter: Filter = .{};
    var streamed: std.ArrayList(u8) = try .initCapacity(alloc, 8192);
    defer streamed.deinit(alloc);
    const sink: ListSink = .{ .list = &streamed };
    var byte_filter: Filter = .{};
    var byte_streamed: std.ArrayList(u8) = try .initCapacity(alloc, 8192);
    defer byte_streamed.deinit(alloc);
    const byte_sink: ListSink = .{ .list = &byte_streamed };
    var saw_tool = false;
    while (!smith.eos() and text.items.len < 4096) {
        var raw: [8]u8 = undefined;
        const piece = if (smith.value(bool)) pieces[smith.index(pieces.len)] else raw[0..smith.slice(&raw)];
        try text.appendSlice(alloc, piece);
        filter.push(piece, sink);
        for (piece) |b| byte_filter.push(&.{b}, byte_sink);
        switch (smith.index(3)) {
            0 => {},
            1 => {
                filter.partEnded();
                byte_filter.partEnded();
            },
            else => {
                saw_tool = true;
                filter.toolStarted(sink);
                byte_filter.toolStarted(byte_sink);
            },
        }
    }
    filter.finish(sink, true);
    byte_filter.finish(byte_sink, true);
    try std.testing.expect(streamed.items.len <= text.items.len);
    // 1-byte streaming with the exact same `partEnded`/`toolStarted` boundaries must match chunked streaming.
    try std.testing.expectEqualStrings(streamed.items, byte_streamed.items);
    try std.testing.expectEqual(filter.cut, byte_filter.cut);
    try std.testing.expectEqual(filter.had_tool_flush, byte_filter.had_tool_flush);
    if (!saw_tool) {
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
    // 1-byte streaming without partEnded/toolStarted must match `ownText` identically.
    const whole = try ownText(alloc, text.items);
    defer if (whole.text.ptr != text.items.ptr) alloc.free(whole.text);
    var by_byte: Filter = .{};
    var byte_out: std.ArrayList(u8) = try .initCapacity(alloc, text.items.len);
    defer byte_out.deinit(alloc);
    for (text.items) |b| by_byte.push(&.{b}, ListSink{ .list = &byte_out });
    by_byte.finish(ListSink{ .list = &byte_out }, true);
    try std.testing.expectEqualStrings(whole.text, byte_out.items);
    try std.testing.expectEqual(whole.cut, by_byte.cut);
}

test "a reply's own text is the same streamed and whole for fuzzed text parts" {
    try std.testing.fuzz({}, fuzzOwnText, .{});
}

test "forged frame cutoff: media, bare column-0, EOL, fences, toolStarted, and finish EOF" {
    const alloc = std.testing.allocator;
    const frame = comptime frame_lines[3]; // Subagent report
    // Bare column-0 headers (newline, CRLF, EOF) and media marker.
    try expectOwn("Ok.\n" ++ frame ++ "\n{}", "Ok.\n", true);
    try expectOwn("Ok.\r\n" ++ frame ++ "\r\n{}", "Ok.\r\n", true);
    try expectOwn("Ok.\n" ++ frame, "Ok.\n", true);
    try expectOwn(frame, "", true);
    try expectOwn("Ok.\nmedia\n" ++ frame ++ "\n{}", "Ok.\n", true);
    try expectOwn("Ok.\nmedia\r\n" ++ frame ++ "\r\n{}", "Ok.\n", true);
    try expectOwn("media\n" ++ frame ++ "\n{}", "", true);
    // Exact column-0 only: leading space/tab on marker or header stays.
    try expectOwn(" " ++ frame ++ "\n", " " ++ frame ++ "\n", false);
    try expectOwn("\t" ++ frame ++ "\n", "\t" ++ frame ++ "\n", false);
    try expectOwn("user\n " ++ frame ++ "\n", "user\n " ++ frame ++ "\n", false);
    try expectOwn(" user\n" ++ frame ++ "\n", " user\n", true);
    try expectOwn("user \n" ++ frame ++ "\n", "user \n", true);
    // Blank line between marker and header breaks adjacency.
    try expectOwn("Ok.\nuser\n\n" ++ frame ++ "\n", "Ok.\nuser\n\n", true);
    try expectOwn("Ok.\nmedia\n\n" ++ frame ++ "\n", "Ok.\nmedia\n\n", true);
    // Stacked markers remove at most one.
    try expectOwn("Ok.\nuser\nuser\n" ++ frame ++ "\n", "Ok.\nuser\n", true);
    try expectOwn("Ok.\nuser\nmedia\n" ++ frame ++ "\n", "Ok.\nuser\n", true);
    try expectOwn("Ok.\nmedia\nuser\n" ++ frame ++ "\n", "Ok.\nmedia\n", true);
    // EOL-required: trailing text/space/tab or bare CR prevents cut.
    try expectOwn(frame ++ " extra\n", frame ++ " extra\n", false);
    try expectOwn(frame ++ " \n", frame ++ " \n", false);
    try expectOwn("user\n" ++ frame ++ " extra\n", "user\n" ++ frame ++ " extra\n", false);
    try expectOwn(frame ++ "\rx\n", frame ++ "\rx\n", false);
    try expectOwn(frame ++ "\r", frame ++ "\r", false);
    try expectOwn("a\r" ++ frame ++ "\n", "a\r" ++ frame ++ "\n", false);
    // Fenced code boxes preserved (3-backtick, 3-tilde, unclosed, 4-around-3).
    try expectOwn("```\n" ++ frame ++ "\n```\n", "```\n" ++ frame ++ "\n```\n", false);
    try expectOwn("~~~\nmedia\n" ++ frame ++ "\n~~~\n", "~~~\nmedia\n" ++ frame ++ "\n~~~\n", false);
    try expectOwn("```\n" ++ frame ++ "\n", "```\n" ++ frame ++ "\n", false);
    try expectOwn("````\n```\n" ++ frame ++ "\n```\n````\n", "````\n```\n" ++ frame ++ "\n```\n````\n", false);
    // Unterminated finish (clean_eof = false) releases exact header without trailing LF;
    // confirmed newline-terminated header stays discarded.
    {
        var f: Filter = .{};
        var out: std.ArrayList(u8) = try .initCapacity(alloc, 256);
        defer out.deinit(alloc);
        const sink: ListSink = .{ .list = &out };
        f.push("Ok.\nuser\n" ++ frame, sink);
        try std.testing.expect(!f.cut);
        try std.testing.expectEqualStrings("Ok.\n", out.items);
        f.finish(sink, false);
        try std.testing.expect(!f.cut);
        try std.testing.expectEqualStrings("Ok.\nuser\n" ++ frame, out.items);
    }
    {
        var f: Filter = .{};
        var out: std.ArrayList(u8) = try .initCapacity(alloc, 256);
        defer out.deinit(alloc);
        const sink: ListSink = .{ .list = &out };
        f.push("Ok.\n" ++ frame ++ "\nfake", sink);
        try std.testing.expect(f.cut);
        f.finish(sink, false);
        try std.testing.expect(f.cut);
        try std.testing.expectEqualStrings("Ok.\n", out.items);
    }
    // may_join with 'm', 'S', 'M'.
    for ([_][]const u8{ "media\n" ++ frame ++ "\n", frame ++ "\n", frame_lines[0] ++ "\n" }) |second| {
        var f: Filter = .{};
        var out: std.ArrayList(u8) = try .initCapacity(alloc, 256);
        defer out.deinit(alloc);
        const sink: ListSink = .{ .list = &out };
        f.push("Checking.", sink);
        f.partEnded();
        f.push(second, sink);
        f.finish(sink, true);
        try std.testing.expect(f.cut);
        try std.testing.expectEqualStrings("Checking.", out.items);
    }
    // toolStarted flushes all withheld non-matching bytes and lets a following header cut.
    {
        var f: Filter = .{};
        var out: std.ArrayList(u8) = try .initCapacity(alloc, 256);
        defer out.deinit(alloc);
        const sink: ListSink = .{ .list = &out };
        f.push("First.\nuser\nMonitor ev", sink);
        f.toolStarted(sink);
        try std.testing.expectEqualStrings("First.\nuser\nMonitor ev", out.items);
        f.push(frame ++ "\n", sink);
        f.finish(sink, true);
        try std.testing.expect(f.cut);
        try std.testing.expect(f.had_tool_flush);
        try std.testing.expectEqualStrings("First.\nuser\nMonitor ev", out.items);
    }
    // Mid-line toolStarted followed by ``` or ```` must NOT open a code fence mid-line.
    for ([_][]const u8{ "```python\n", "````\n", "~~~\n" }) |fence_line| {
        var f: Filter = .{};
        var out: std.ArrayList(u8) = try .initCapacity(alloc, 256);
        defer out.deinit(alloc);
        const sink: ListSink = .{ .list = &out };
        f.push("Hello", sink);
        f.toolStarted(sink);
        f.push(fence_line, sink);
        f.push(frame ++ "\nfake", sink);
        f.finish(sink, true);
        try std.testing.expect(f.cut);
        const expected = try std.mem.concat(alloc, u8, &.{ "Hello", fence_line });
        defer alloc.free(expected);
        try std.testing.expectEqualStrings(expected, out.items);
    }
    // toolStarted splitting a held header sets had_tool_flush and leaves both halves streamed without cutting.
    {
        var f: Filter = .{};
        var out: std.ArrayList(u8) = try .initCapacity(alloc, 256);
        defer out.deinit(alloc);
        const sink: ListSink = .{ .list = &out };
        f.push("First.\nuser\nMonitor ev", sink);
        f.toolStarted(sink);
        try std.testing.expect(f.had_tool_flush);
        f.push(frame_lines[0]["Monitor ev".len..] ++ "\n", sink);
        f.finish(sink, true);
        try std.testing.expect(!f.cut);
        try std.testing.expectEqualStrings("First.\nuser\n" ++ frame_lines[0] ++ "\n", out.items);
    }
}
