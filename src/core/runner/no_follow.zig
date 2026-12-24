//! Words for a folder that fx opens without following a link in any part of
//! its path (`io.openDirAbsoluteNoFollow`). Such an open fails as `NotDir` on
//! Linux and as `SymLinkLoop` on macOS when a part is a link, which would read
//! as "a part of the path is not a folder" or "the path loops through links".
//! These words name the part that is the link instead.

const std = @import("std");
const fmt_rt = @import("../shared/fmt_rt.zig");
const io_mod = @import("../shared/io.zig");
const error_words = @import("../shared/error_words.zig");

/// A failed open of `opened`, in words, for a message that names `named`:
/// "<part> is a link, which fx does not follow", or "it is a link, ..." when
/// the link is `named` itself. The words borrow from `named` and `opened`.
pub fn words(named: []const u8, opened: []const u8, err: anyerror) Words {
    const link = if (err == error.NotDir or err == error.SymLinkLoop) firstLink(opened) else null;
    return .{ .err = err, .named = named, .link = link };
}

const Words = struct {
    err: anyerror,
    named: []const u8,
    link: ?[]const u8,

    pub fn format(self: Words, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        const link = self.link orelse return fmt_rt.print(writer, "{f}", .{error_words.of(self.err)});
        if (std.mem.eql(u8, link, self.named)) return writer.writeAll("it is a link, which fx does not follow");
        return writer.print("{s} is a link, which fx does not follow", .{link});
    }
};

/// The first part of the absolute `path`, from the root down, that is a
/// link, or null when none is. The result borrows from `path`.
fn firstLink(path: []const u8) ?[]const u8 {
    var components = std.Io.Dir.path.componentIterator(path);
    while (components.next()) |component| {
        if (isLink(component.path)) return component.path;
    }
    return null;
}

fn isLink(path: []const u8) bool {
    const stat = io_mod.statFile(std.Io.Dir.cwd(), path, .{ .follow_symlinks = false }) catch return false;
    return stat.kind == .sym_link;
}
