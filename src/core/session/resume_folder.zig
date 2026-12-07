//! The folder a resumed session works in. A session is a conversation about
//! the folder it last worked in: its saved paths, project instructions,
//! skills, hooks, and project MCP servers all come from there. So a resume
//! goes back to that folder while it exists, and fx never moves a session to
//! another folder without saying so. Pure: the caller reads the saved folder
//! and checks that it exists.

const std = @import("std");
const text_utils = @import("../shared/text_utils.zig");

/// Where a resumed session should work, from the folder it last worked in
/// and the folder fx runs in. Borrows the saved folder.
pub const Choice = union(enum) {
    /// The session last worked here, or fx cannot tell where: work here.
    here,
    /// The session last worked in this other folder, which still exists.
    elsewhere: []const u8,
    /// The session last worked in this folder, which no longer exists:
    /// work here, and say so.
    gone: []const u8,
};

/// `saved` is null when fx cannot tell where the session last worked, such
/// as for a session the older format still holds.
pub fn choose(saved: ?[]const u8, saved_is_folder: bool, here: []const u8) Choice {
    const folder = saved orelse return .here;
    if (std.mem.eql(u8, folder, here)) return .here;
    if (!saved_is_folder) return .{ .gone = folder };
    return .{ .elsewhere = folder };
}

/// The line that says a session went back to its own folder.
pub fn writeWentBack(writer: *std.Io.Writer, saved: []const u8) std.Io.Writer.Error!void {
    try writer.print("working in {f}, this session's folder", .{text_utils.terminalSafe(saved)});
}

/// The line that says a session now works in `here` instead of `saved`.
pub fn writeMoved(writer: *std.Io.Writer, saved: []const u8, here: []const u8) std.Io.Writer.Error!void {
    try writer.print("this session worked in {f} · it now works in {f}", .{ text_utils.terminalSafe(saved), text_utils.terminalSafe(here) });
}

/// The warning that a session's folder is gone, so it now works in `here`.
pub fn writeGone(writer: *std.Io.Writer, saved: []const u8, here: []const u8) std.Io.Writer.Error!void {
    try writer.print("{f} no longer exists · this session now works in {f}", .{ text_utils.terminalSafe(saved), text_utils.terminalSafe(here) });
}

test "a session goes back to the folder it last worked in while that folder exists" {
    try std.testing.expectEqualDeep(Choice.here, choose("/w", true, "/w"));
    try std.testing.expectEqualDeep(Choice{ .elsewhere = "/a" }, choose("/a", true, "/b"));
}

test "a session whose folder is gone works here and says so" {
    try std.testing.expectEqualDeep(Choice{ .gone = "/a" }, choose("/a", false, "/b"));
}

test "a session with no known folder works here" {
    try std.testing.expectEqualDeep(Choice.here, choose(null, false, "/b"));
}

test "the folder lines show only terminal-safe text" {
    var buffer: [256]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buffer);
    try writeGone(&writer, "/a\x1b[2J", "/b");
    try std.testing.expect(std.mem.findScalar(u8, writer.buffered(), 0x1b) == null);
    try std.testing.expect(std.mem.startsWith(u8, writer.buffered(), "/a"));
    try std.testing.expect(std.mem.endsWith(u8, writer.buffered(), "now works in /b"));
}
