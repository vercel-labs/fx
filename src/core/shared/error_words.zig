//! An error as a person reads it, never by its code's name: "the file was
//! not found" for FileNotFound, and for a name with no words of its own, its
//! parts in lower case, such as "read failed" for ReadFailed or "rate
//! limited" for rate_limited. Messages, Ctrl+O, and doctor all use it.

const std = @import("std");
const fmt_rt = @import("fmt_rt.zig");
const builtin = @import("builtin");

const Phrase = struct { name: []const u8, words: []const u8 };

/// Errors a person meets often, in words that say what happened.
const phrases = [_]Phrase{
    .{ .name = "FileNotFound", .words = "the file was not found" },
    .{ .name = "AccessDenied", .words = "access was denied" },
    .{ .name = "PermissionDenied", .words = "access was denied" },
    .{ .name = "IsDir", .words = "the path names a folder, not a file" },
    .{ .name = "NotDir", .words = "a part of the path is not a folder" },
    .{ .name = "FileTooBig", .words = "the file is too large" },
    .{ .name = "StreamTooLong", .words = "the file is too large" },
    .{ .name = "NameTooLong", .words = "the path is too long" },
    .{ .name = "SymLinkLoop", .words = "the path loops through links" },
    .{ .name = "ResultHandleNotFound", .words = "there is no saved result by that name" },
    .{ .name = "ConnectionRefused", .words = "the connection was refused" },
    .{ .name = "ConnectionResetByPeer", .words = "the connection was reset" },
    .{ .name = "ConnectionTimedOut", .words = "the connection timed out" },
    .{ .name = "Timeout", .words = "it timed out" },
    .{ .name = "HomeNotSet", .words = "HOME is not set" },
    .{ .name = "OutOfMemory", .words = "fx ran out of memory" },
    .{ .name = "McpConfigInvalidJson", .words = "it is not valid JSON" },
    .{ .name = "DurablePathUnsafe", .words = "it is a link, or not the kind of file or folder fx expects" },
};

/// Writes the error that `name` names, as the module comment says.
pub fn write(writer: *std.Io.Writer, name: []const u8) std.Io.Writer.Error!void {
    for (phrases) |phrase| if (std.mem.eql(u8, phrase.name, name)) return writer.writeAll(phrase.words);
    try writeParts(writer, name);
}

/// `err` in words as a `{f}` format argument.
pub fn of(err: anyerror) Words {
    return .{ .name = @errorName(err) };
}

/// `err` in words, for a message kept as a string. The caller owns the result.
pub fn text(allocator: std.mem.Allocator, err: anyerror) std.mem.Allocator.Error![]u8 {
    return fmt_rt.allocPrint(allocator, "{f}", .{of(err)});
}

/// Fails when `message` names an error the way Zig does, as `NotDir` does,
/// and the failure shows the name it found. For tests.
pub fn expectNoErrorName(message: []const u8) !void {
    if (!builtin.is_test) @compileError("expectNoErrorName is for tests");
    try std.testing.expectEqualStrings("", errorNameIn(message));
}

/// The first word in `message` with a capital after a small letter, as in
/// `ConnectionRefused`, or "" when there is none.
fn errorNameIn(message: []const u8) []const u8 {
    for (message, 0..) |byte, index| {
        if (index == 0 or !std.ascii.isUpper(byte) or !std.ascii.isLower(message[index - 1])) continue;
        var start = index;
        while (start > 0 and std.ascii.isAlphanumeric(message[start - 1])) start -= 1;
        var end = index;
        while (end < message.len and std.ascii.isAlphanumeric(message[end])) end += 1;
        return message[start..end];
    }
    return "";
}

/// The error `name` names, in words, as a `{f}` format argument.
pub fn named(name: []const u8) Words {
    return .{ .name = name };
}

pub const Words = struct {
    name: []const u8,

    pub fn format(self: Words, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        return write(writer, self.name);
    }
};

/// "ReadFailed" as "read failed", "rate_limited" as "rate limited": a new
/// word at each underscore and each capital that follows a small letter or
/// starts a word after capitals, as in "TLSFailure".
fn writeParts(writer: *std.Io.Writer, name: []const u8) std.Io.Writer.Error!void {
    for (name, 0..) |byte, index| {
        if (byte == '_') {
            try writer.writeByte(' ');
            continue;
        }
        const starts_word = std.ascii.isUpper(byte) and index > 0 and name[index - 1] != '_' and
            (std.ascii.isLower(name[index - 1]) or std.ascii.isDigit(name[index - 1]) or
                (std.ascii.isUpper(name[index - 1]) and index + 1 < name.len and std.ascii.isLower(name[index + 1])));
        if (starts_word) try writer.writeByte(' ');
        try writer.writeByte(std.ascii.toLower(byte));
    }
}

test "an error reads in words, never by its name" {
    const Case = struct { name: []const u8, words: []const u8 };
    for ([_]Case{
        .{ .name = "FileNotFound", .words = "the file was not found" },
        .{ .name = "AccessDenied", .words = "access was denied" },
        .{ .name = "ReadFailed", .words = "read failed" },
        .{ .name = "DurablePathUnsafe", .words = "it is a link, or not the kind of file or folder fx expects" },
        .{ .name = "TLSInitializationFailed", .words = "tls initialization failed" },
        .{ .name = "rate_limited", .words = "rate limited" },
        .{ .name = "unavailable", .words = "unavailable" },
    }) |case| {
        var buffer: [96]u8 = undefined;
        var writer = std.Io.Writer.fixed(&buffer);
        try write(&writer, case.name);
        try std.testing.expectEqualStrings(case.words, writer.buffered());
    }
    var buffer: [64]u8 = undefined;
    try std.testing.expectEqualStrings("failed: the connection was reset", try std.mem.print(&buffer, "failed: {f}", .{of(error.ConnectionResetByPeer)}));
}

test "an error name in a message is found whole, and words are not" {
    try std.testing.expectEqualStrings("ConnectionRefused", errorNameIn("sending failed: ConnectionRefused now"));
    try std.testing.expectEqualStrings("", errorNameIn("the connection was refused; HOME is not set"));
    try expectNoErrorName("the file was not found");
}
