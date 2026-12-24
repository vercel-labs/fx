//! The folder a resumed session works in. A session is a conversation about
//! the folder it last worked in: its saved paths, project instructions,
//! skills, hooks, and project MCP servers all come from there. So a resume
//! goes back to that folder while it exists, and fx never moves a session to
//! another folder without saying so. Pure: the caller reads the saved folder
//! and the real paths of both folders.

const std = @import("std");
const fmt_rt = @import("../shared/fmt_rt.zig");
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
/// as for a session only the older format holds. `saved_real` is the real
/// path of the folder `saved` names now, null when it names none, so a link
/// to the folder fx runs in counts as here. `here` is the real path of the
/// folder fx runs in, null when that folder is gone: the session then goes
/// back to its own folder while that exists, and else the run reports the
/// missing folder as it would without a resume.
pub fn choose(saved: ?[]const u8, saved_real: ?[]const u8, here: ?[]const u8) Choice {
    const folder = saved orelse return .here;
    // The folder fx works in is here, even when it is gone since fx started.
    if (here) |current| if (std.mem.eql(u8, folder, current)) return .here;
    const real = saved_real orelse return if (here != null) .{ .gone = folder } else .here;
    if (here) |current| if (std.mem.eql(u8, real, current)) return .here;
    return .{ .elsewhere = folder };
}

/// What a terminal launch that names a session, such as `fx --resume <id>`,
/// does with it (D112). Borrows the saved folder.
pub const Launch = union(enum) {
    /// Resume the session here at once: it works here, fx cannot tell where
    /// it works, or another fx holds it, which the resume then says.
    resume_here,
    /// Ask in the session picker, as its open does: restart fx in this
    /// folder, or open the session here.
    ask: []const u8,
    /// Resume the session here at once, and say this folder is gone.
    resume_gone: []const u8,
};

/// `busy` when another fx has the session open.
pub fn planLaunch(choice: Choice, busy: bool) Launch {
    return switch (choice) {
        .here => .resume_here,
        .elsewhere => |folder| if (busy) .resume_here else .{ .ask = folder },
        .gone => |folder| .{ .resume_gone = folder },
    };
}

/// The line that says a session went back to its own folder.
pub fn writeWentBack(writer: *std.Io.Writer, saved: []const u8) std.Io.Writer.Error!void {
    try fmt_rt.print(writer, "working in {f}, this session's folder", .{text_utils.terminalSafe(saved)});
}

/// The line that says a session now works in `here` instead of `saved`.
pub fn writeMoved(writer: *std.Io.Writer, saved: []const u8, here: []const u8) std.Io.Writer.Error!void {
    try fmt_rt.print(writer, "this session worked in {f} · it now works in {f}", .{ text_utils.terminalSafe(saved), text_utils.terminalSafe(here) });
}

/// The warning that a session's folder is gone, so it now works in `here`.
pub fn writeGone(writer: *std.Io.Writer, saved: []const u8, here: []const u8) std.Io.Writer.Error!void {
    try fmt_rt.print(writer, "{f} no longer exists · this session now works in {f}", .{ text_utils.terminalSafe(saved), text_utils.terminalSafe(here) });
}

test "a session goes back to the folder it last worked in while that folder exists" {
    try std.testing.expectEqualDeep(Choice.here, choose("/w", "/w", "/w"));
    try std.testing.expectEqualDeep(Choice{ .elsewhere = "/a" }, choose("/a", "/a", "/b"));
}

test "the folder fx works in is here, even when it is gone since fx started" {
    try std.testing.expectEqualDeep(Choice.here, choose("/w", null, "/w"));
}

test "a saved folder that is a link to the folder fx runs in is here" {
    try std.testing.expectEqualDeep(Choice.here, choose("/link", "/w", "/w"));
}

test "a session whose folder is gone works here and says so" {
    try std.testing.expectEqualDeep(Choice{ .gone = "/a" }, choose("/a", null, "/b"));
}

test "a run from a folder that is gone goes back to the session's folder, or reports the missing folder" {
    try std.testing.expectEqualDeep(Choice{ .elsewhere = "/a" }, choose("/a", "/a", null));
    try std.testing.expectEqualDeep(Choice.here, choose("/a", null, null));
}

test "a session with no known folder works here" {
    try std.testing.expectEqualDeep(Choice.here, choose(null, null, "/b"));
    try std.testing.expectEqualDeep(Choice.here, choose(null, null, null));
}

test "a launch asks about a session of another folder only while no other fx holds it" {
    try std.testing.expectEqualDeep(Launch{ .ask = "/a" }, planLaunch(choose("/a", "/a", "/b"), false));
    try std.testing.expectEqualDeep(Launch.resume_here, planLaunch(choose("/a", "/a", "/b"), true));
}

test "a launch resumes at once a session that works here, has no known folder, or lost its folder" {
    try std.testing.expectEqualDeep(Launch.resume_here, planLaunch(choose("/w", "/w", "/w"), false));
    try std.testing.expectEqualDeep(Launch.resume_here, planLaunch(choose("/link", "/w", "/w"), false));
    try std.testing.expectEqualDeep(Launch.resume_here, planLaunch(choose(null, null, "/w"), false));
    try std.testing.expectEqualDeep(Launch{ .resume_gone = "/a" }, planLaunch(choose("/a", null, "/b"), false));
}

test "the folder lines show only terminal-safe text" {
    var buffer: [256]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buffer);
    try writeGone(&writer, "/a\x1b[2J", "/b");
    try std.testing.expect(std.mem.findScalar(u8, writer.buffered(), 0x1b) == null);
    try std.testing.expect(std.mem.startsWith(u8, writer.buffered(), "/a"));
    try std.testing.expect(std.mem.endsWith(u8, writer.buffered(), "now works in /b"));
}
