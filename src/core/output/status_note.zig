//! A short note in the footer's status line that goes away by itself: what fx tells the person about something
//! they just did or are waiting on, such as a paste fx could not use, a clipboard copy, or the end of a /trace
//! job, which is no part of the conversation. The transcript and the session log never hold it. One note shows
//! at a time; a newer one takes the older one's place.

const std = @import("std");
const builtin = @import("builtin");
const types = @import("../shared/types.zig");
const text_utils = @import("../shared/text_utils.zig");

/// The longest note kept, in bytes; a longer body is cut at a whole character.
pub const max_text_bytes = 400;
/// How long a note shows.
pub const show_ms: i64 = 5_000;
/// How long a note shows when it says something failed, so the person has time to read it.
pub const error_show_ms: i64 = 8_000;

pub const Note = struct {
    buf: [max_text_bytes]u8 = undefined,
    len: usize = 0,
    tone: types.NoticeTone = .neutral,
    shown_ms: i64 = 0,
    until_ms: i64 = 0,

    /// Shows `notice`'s body from `now_ms`, in place of any note that shows. Line breaks become " · ", since the
    /// status line is one row.
    pub fn show(self: *Note, notice: types.SemanticNotice, now_ms: i64) void {
        const body = text_utils.utf8PrefixByBytes(notice.body, max_text_bytes);
        var len: usize = 0;
        var lines = std.mem.splitScalar(u8, body, '\n');
        while (lines.next()) |line| {
            const trimmed = std.mem.trim(u8, line, " ");
            if (trimmed.len == 0) continue;
            const separator: []const u8 = if (len == 0) "" else " · ";
            if (len + separator.len + trimmed.len > max_text_bytes) break;
            @memcpy(self.buf[len..][0..separator.len], separator);
            len += separator.len;
            @memcpy(self.buf[len..][0..trimmed.len], trimmed);
            len += trimmed.len;
        }
        self.len = len;
        self.tone = notice.tone;
        self.shown_ms = now_ms;
        self.until_ms = now_ms + switch (notice.tone) {
            .@"error", .warning => error_show_ms,
            else => show_ms,
        };
    }

    /// The text to show at `now_ms`, or "" once the note has gone or a newer message, said at `newer_ms`, took its
    /// place in the status line.
    pub fn textBefore(self: *const Note, now_ms: i64, newer_ms: i64) []const u8 {
        if (newer_ms > self.shown_ms) return "";
        return self.text(now_ms);
    }

    /// The text to show at `now_ms`, or "" once the note has gone.
    pub fn text(self: *const Note, now_ms: i64) []const u8 {
        if (self.len == 0 or now_ms >= self.until_ms) return "";
        return self.buf[0..self.len];
    }

    /// Whether the note says something failed or needs a look, so the footer marks it.
    pub fn warns(self: *const Note) bool {
        return self.tone == .warning or self.tone == .@"error";
    }

    /// Takes the note away now, so a status that starts, such as "Preparing trace…", is not hidden behind it.
    pub fn clear(self: *Note) void {
        self.len = 0;
    }

    /// Forgets a note whose time is up, and says whether one went, so the caller redraws the footer.
    pub fn expire(self: *Note, now_ms: i64) bool {
        if (self.len == 0 or now_ms < self.until_ms) return false;
        self.len = 0;
        return true;
    }

    /// How long until the note goes, for the input loop's wait, or null when none shows.
    pub fn wakeMs(self: *const Note, now_ms: i64) ?i32 {
        if (self.len == 0) return null;
        return @intCast(std.math.clamp(self.until_ms - now_ms, 0, std.math.maxInt(i32)));
    }
};

/// Shows `notice` in `app`'s status line (`showStatusNote`). A test app with no status line records it as a
/// notice that the session log never holds; every app fx runs has a status line.
pub fn showOn(app: anytype, notice: types.SemanticNotice) !void {
    const App = @TypeOf(app.*);
    if (comptime @hasDecl(App, "showStatusNote")) return app.showStatusNote(notice);
    if (comptime !builtin.is_test) @compileError(@typeName(App) ++ " has no status line for a status note");
    try app.writeDomainNotice(notice, false);
}

/// Shows `notice` in `app`'s status line as "topic: body", the way the transcript named it, for a note whose body
/// alone does not say what it is about, such as a setting's new value ("sound: low").
pub fn showNamedOn(app: anytype, notice: types.SemanticNotice) !void {
    const App = @TypeOf(app.*);
    if (notice.topic.len == 0 or comptime !@hasDecl(App, "showStatusNote")) return showOn(app, notice);
    var buf: [max_text_bytes]u8 = undefined;
    var named = notice;
    named.body = namedText(&buf, notice.topic, notice.body);
    return showOn(app, named);
}

/// "topic: body" in `buf`, with the body cut at a whole character when both do not fit.
fn namedText(buf: *[max_text_bytes]u8, topic: []const u8, body: []const u8) []const u8 {
    const head = text_utils.utf8PrefixByBytes(topic, max_text_bytes / 2);
    @memcpy(buf[0..head.len], head);
    @memcpy(buf[head.len..][0..2], ": ");
    const kept = text_utils.utf8PrefixByBytes(body, max_text_bytes - head.len - 2);
    @memcpy(buf[head.len + 2 ..][0..kept.len], kept);
    return buf[0 .. head.len + 2 + kept.len];
}

test "a named note says its topic before its body, and keeps a whole last character" {
    var buf: [max_text_bytes]u8 = undefined;
    try std.testing.expectEqualStrings("sound: low", namedText(&buf, "sound", "low"));
    const long = text_utils.repeat("é", max_text_bytes);
    const text = namedText(&buf, "theme", long);
    try std.testing.expect(std.mem.startsWith(u8, text, "theme: é"));
    try std.testing.expect(text.len <= max_text_bytes);
    try std.testing.expect(std.unicode.utf8ValidateSlice(text));
}

test "a note shows its body for a few seconds, then goes" {
    var note: Note = .{};
    try std.testing.expectEqualStrings("", note.text(0));
    try std.testing.expectEqual(@as(?i32, null), note.wakeMs(0));
    note.show(.{ .topic = "clipboard", .tone = .neutral, .body = "Copied to clipboard." }, 1_000);
    try std.testing.expectEqualStrings("Copied to clipboard.", note.text(1_000));
    try std.testing.expectEqual(@as(?i32, show_ms), note.wakeMs(1_000));
    try std.testing.expect(!note.expire(1_000 + show_ms - 1));
    try std.testing.expectEqualStrings("Copied to clipboard.", note.text(1_000 + show_ms - 1));
    try std.testing.expectEqualStrings("", note.text(1_000 + show_ms));
    try std.testing.expect(note.expire(1_000 + show_ms));
    try std.testing.expect(!note.expire(1_000 + show_ms));
    try std.testing.expectEqual(@as(?i32, null), note.wakeMs(1_000 + show_ms));

    note.show(.{ .topic = "trace", .tone = .neutral, .body = "Trace copied to clipboard." }, 2_000);
    note.clear();
    try std.testing.expectEqualStrings("", note.text(2_000));
    try std.testing.expectEqual(@as(?i32, null), note.wakeMs(2_000));

    // A newer message in the status line, such as MCP news, takes the note's place.
    note.show(.{ .topic = "trace", .tone = .neutral, .body = "Trace copied to clipboard." }, 3_000);
    try std.testing.expectEqualStrings("Trace copied to clipboard.", note.textBefore(3_100, 2_900));
    try std.testing.expectEqualStrings("", note.textBefore(3_100, 3_050));
}

test "a note that says something failed stays longer, and a newer note takes its place" {
    var note: Note = .{};
    note.show(.{ .topic = "", .tone = .@"error", .body = "Failed to build trace." }, 0);
    try std.testing.expect(note.warns());
    try std.testing.expectEqualStrings("Failed to build trace.", note.text(error_show_ms - 1));
    note.show(.{ .topic = "", .tone = .neutral, .body = "Trace copied to clipboard." }, 10);
    try std.testing.expect(!note.warns());
    try std.testing.expectEqualStrings("Trace copied to clipboard.", note.text(10));
    try std.testing.expectEqualStrings("", note.text(10 + show_ms));
}

test "a note keeps one row and a whole last character" {
    var note: Note = .{};
    note.show(.{ .topic = "", .tone = .neutral, .body = "Trace saved at /tmp/a.\n\n  It includes a crash report.\n" }, 0);
    try std.testing.expectEqualStrings("Trace saved at /tmp/a. · It includes a crash report.", note.text(0));
    const long = text_utils.repeat("é", max_text_bytes / 2 + 3);
    note.show(.{ .topic = "", .tone = .neutral, .body = long }, 0);
    try std.testing.expect(std.unicode.utf8ValidateSlice(note.text(0)));
    try std.testing.expect(note.text(0).len <= max_text_bytes);
}
