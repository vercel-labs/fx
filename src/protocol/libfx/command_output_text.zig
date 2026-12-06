//! The text of one stream of a command's output as `fx acp` sends it in
//! progress updates: whole UTF-8 characters, with the unfinished end of a chunk
//! held for the stream's next chunk.

const std = @import("std");
const Allocator = std.mem.Allocator;
const text_utils = @import("../../libfx/lib.zig").text_utils;

/// Command output arrives in chunks cut at byte counts, so a chunk can end
/// partway through a UTF-8 character. Holds that unfinished end, at most
/// `text_utils.max_incomplete_utf8_tail` bytes, until the stream's next chunk,
/// and escapes bytes that are not valid UTF-8, so every progress update is
/// valid JSON text (`tests/tla/acp/AcpCommandOutput.tla` ProgressValidUtf8,
/// NothingLost).
pub const CommandOutputText = struct {
    pending: [text_utils.max_incomplete_utf8_tail]u8 = undefined,
    pending_len: u8 = 0,

    /// The text of one update, and the command's bytes it stands for. Caller owns both.
    pub const Sent = struct {
        text: []u8,
        bytes: []u8,

        pub fn deinit(self: Sent, alloc: Allocator) void {
            alloc.free(self.text);
            alloc.free(self.bytes);
        }
    };

    /// The text to send for `chunk` after the bytes held from the chunk
    /// before. Caller owns the result.
    pub fn append(self: *CommandOutputText, alloc: Allocator, chunk: []const u8) ![]u8 {
        const sent = try self.appendWithBytes(alloc, chunk);
        alloc.free(sent.bytes);
        return sent.text;
    }

    /// The text `append` sends for `chunk`, and the command's bytes that text
    /// stands for: the bytes held from the chunk before and `chunk`, without
    /// the end it now holds. Joined in order, the bytes of a stream's updates
    /// are its exact bytes.
    pub fn appendWithBytes(self: *CommandOutputText, alloc: Allocator, chunk: []const u8) !Sent {
        const joined: ?[]u8 = if (self.pending_len > 0)
            try std.mem.concat(alloc, u8, &.{ self.pending[0..self.pending_len], chunk })
        else
            null;
        defer if (joined) |bytes| alloc.free(bytes);
        const raw: []const u8 = joined orelse chunk;
        const end = raw.len - text_utils.incompleteUtf8Tail(raw);
        const text = try text_utils.dupeValidUtf8(alloc, raw[0..end]);
        errdefer alloc.free(text);
        const bytes = try alloc.dupe(u8, raw[0..end]);
        self.pending_len = @intCast(raw.len - end);
        @memcpy(self.pending[0..self.pending_len], raw[end..]);
        return .{ .text = text, .bytes = bytes };
    }

    /// The held bytes, escaped, once the stream ends. Caller owns the result.
    pub fn finish(self: *CommandOutputText, alloc: Allocator) ![]u8 {
        const sent = try self.finishWithBytes(alloc);
        alloc.free(sent.bytes);
        return sent.text;
    }

    /// The text `finish` sends, and the held bytes it stands for.
    pub fn finishWithBytes(self: *CommandOutputText, alloc: Allocator) !Sent {
        const text = try text_utils.dupeValidUtf8(alloc, self.pending[0..self.pending_len]);
        errdefer alloc.free(text);
        const bytes = try alloc.dupe(u8, self.pending[0..self.pending_len]);
        self.pending_len = 0;
        return .{ .text = text, .bytes = bytes };
    }
};

test "command output text holds a split character until the next chunk and escapes the rest" {
    const alloc = std.testing.allocator;
    var output: CommandOutputText = .{};
    const cases = [_]struct { chunk: []const u8, sent: []const u8 }{
        .{ .chunk = "a\xd0", .sent = "a" },
        .{ .chunk = "\xafb", .sent = "\xd0\xafb" },
        .{ .chunk = "\xf0\x90", .sent = "" },
        .{ .chunk = "\x90\x80", .sent = "\xf0\x90\x90\x80" },
        .{ .chunk = "\xff\xd0", .sent = "\\xff" },
    };
    for (cases) |case| {
        const text = try output.append(alloc, case.chunk);
        defer alloc.free(text);
        try std.testing.expectEqualStrings(case.sent, text);
    }
    // The stream ends with a character unfinished: its bytes go out escaped.
    const tail = try output.finish(alloc);
    defer alloc.free(tail);
    try std.testing.expectEqualStrings("\\xd0", tail);
    try std.testing.expectEqual(@as(u8, 0), output.pending_len);
}

test "command output text holds at most the bytes of an unfinished sequence" {
    const alloc = std.testing.allocator;
    var output: CommandOutputText = .{};
    // Three bytes of a four-byte character are held, and the fourth finishes it.
    const held = try output.append(alloc, "\xf0\x9f\x98");
    defer alloc.free(held);
    try std.testing.expectEqualStrings("", held);
    try std.testing.expectEqual(@as(u8, text_utils.max_incomplete_utf8_tail), output.pending_len);
    const done = try output.append(alloc, "\x80");
    defer alloc.free(done);
    try std.testing.expectEqualStrings("\xf0\x9f\x98\x80", done);
    // A lead byte that cannot start a sequence is not held.
    const stray = try output.append(alloc, "\xff");
    defer alloc.free(stray);
    try std.testing.expectEqualStrings("\\xff", stray);
    try std.testing.expectEqual(@as(u8, 0), output.pending_len);
}
