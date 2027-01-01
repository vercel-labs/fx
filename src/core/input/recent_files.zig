//! The files the `@` picker lists first: the ones the person mentioned with
//! `@` in recent prompts and the ones fx edited in this chat, newest first.
//! Pure: it reads only its arguments.

const std = @import("std");
const file_picker_path = @import("file_picker_path.zig");
const text_utils = @import("../shared/text_utils.zig");
const file_index = @import("../workspace/file_index.zig");

pub const max_recent_files: usize = file_index.max_recent_candidates;
/// How many of the newest prompts are read for mentions.
pub const max_recent_prompts: usize = 100;
const max_total_path_bytes: usize = 4096;

/// Up to `max_recent_files` distinct paths in fixed storage, newest first.
/// Paths are relative to the workspace root, or absolute outside it, with no
/// trailing `/`, as the file index stores them. A path that does not fit in the
/// remaining storage is left out.
pub const RecentFiles = struct {
    bytes: [max_total_path_bytes]u8 = undefined,
    ends: [max_recent_files]u16 = undefined,
    count: usize = 0,

    pub fn pathAt(self: *const RecentFiles, index: usize) []const u8 {
        const start: usize = if (index == 0) 0 else self.ends[index - 1];
        return self.bytes[start..self.ends[index]];
    }

    /// The paths as slices that borrow `self`.
    pub fn paths(self: *const RecentFiles, out: *[max_recent_files][]const u8) []const []const u8 {
        for (out[0..self.count], 0..) |*path, index| path.* = self.pathAt(index);
        return out[0..self.count];
    }

    fn isFull(self: *const RecentFiles) bool {
        return self.count == max_recent_files;
    }

    fn contains(self: *const RecentFiles, path: []const u8) bool {
        for (0..self.count) |index| {
            if (std.mem.eql(u8, self.pathAt(index), path)) return true;
        }
        return false;
    }

    /// Returns whether `path` is new; a new path that does not fit is dropped.
    fn addIfNew(self: *RecentFiles, path: []const u8) bool {
        if (self.contains(path)) return false;
        const start: usize = if (self.count == 0) 0 else self.ends[self.count - 1];
        if (path.len > max_total_path_bytes - start) return true;
        @memcpy(self.bytes[start..][0..path.len], path);
        self.ends[self.count] = @intCast(start + path.len);
        self.count += 1;
        return true;
    }
};

/// Takes turns between the next new mention and the next new edit, so a long
/// history of one kind never hides the other. `prompts` and `edited_paths`
/// are oldest first; edited paths are absolute.
pub fn collect(
    workspace_root: []const u8,
    prompts: []const []const u8,
    edited_paths: []const []const u8,
) RecentFiles {
    // Set field by field: a literal with the storage's default would be kept
    // as a constant of its full size in a safe build.
    var recent: RecentFiles = undefined;
    recent.count = 0;
    var decoded: [max_total_path_bytes]u8 = undefined;
    var mentions: MentionCursor = .{ .workspace_root = workspace_root, .prompts = prompts, .prompt_index = prompts.len, .decoded = &decoded };
    var edit_index = edited_paths.len;
    var mentions_left = true;
    while (!recent.isFull() and (mentions_left or edit_index > 0)) {
        if (mentions_left) mentions_left = mentions.addNext(&recent);
        if (recent.isFull()) break;
        while (edit_index > 0) {
            edit_index -= 1;
            const path = workspacePath(workspace_root, edited_paths[edit_index]) orelse continue;
            if (recent.addIfNew(path)) break;
        }
    }
    return recent;
}

/// Walks the mentions of the newest prompt first, each prompt in reading order.
const MentionCursor = struct {
    workspace_root: []const u8,
    prompts: []const []const u8,
    prompt_index: usize,
    tokens: file_picker_path.Iterator = .{ .text = "" },
    decoded: *[max_total_path_bytes]u8,

    /// Adds the next mention that is new to `recent`. Returns false once no
    /// mention is left.
    fn addNext(self: *MentionCursor, recent: *RecentFiles) bool {
        while (true) {
            const token = self.tokens.next() orelse {
                if (self.prompt_index == 0) return false;
                self.prompt_index -= 1;
                self.tokens = .{ .text = self.prompts[self.prompt_index] };
                continue;
            };
            const raw = self.mentionedPath(token) orelse continue;
            const path = workspacePath(self.workspace_root, raw) orelse continue;
            if (recent.addIfNew(path)) return true;
        }
    }

    fn mentionedPath(self: *MentionCursor, token: file_picker_path.Token) ?[]const u8 {
        if (token.status != .complete) return null;
        const payload = self.tokens.text[token.path_start..token.path_end];
        if (token.quoted) return file_picker_path.decode_into(payload, self.decoded) catch null;
        return std.mem.trimEnd(u8, payload, bare_mention_trailing_punctuation);
    }
};

/// The picker quotes every path that ends with one of these, so at the end of
/// a bare mention they are prose, as in `see @src/main.zig.`.
const bare_mention_trailing_punctuation = ",.;:!?)]}'\"`";

/// The path as the file index stores it, or null when it cannot be an index
/// path: a `./` prefix and a trailing `/` are dropped, and an absolute path
/// inside the workspace becomes relative.
fn workspacePath(workspace_root: []const u8, path: []const u8) ?[]const u8 {
    var result = std.mem.trimEnd(u8, path, "/");
    while (std.mem.startsWith(u8, result, "./")) result = result[2..];
    if (std.mem.startsWith(u8, result, "~")) return null;
    if (std.mem.startsWith(u8, result, workspace_root) and result.len > workspace_root.len and result[workspace_root.len] == '/') {
        result = result[workspace_root.len + 1 ..];
    }
    if (result.len == 0) return null;
    return result;
}

fn expectRecent(expected: []const []const u8, recent: RecentFiles) !void {
    var storage: [max_recent_files][]const u8 = undefined;
    const actual = recent.paths(&storage);
    try std.testing.expectEqual(expected.len, actual.len);
    for (expected, actual) |want, got| try std.testing.expectEqualStrings(want, got);
}

test "mentions come newest prompt first and each prompt in reading order" {
    const prompts = [_][]const u8{
        "look at @old.zig",
        "compare @src/a.zig with @src/b.zig",
    };
    try expectRecent(&.{ "src/a.zig", "src/b.zig", "old.zig" }, collect("/w", &prompts, &.{}));
}

test "mentions drop prose punctuation, quotes, dot slash, and trailing slash" {
    const prompts = [_][]const u8{
        "see @src/main.zig. Then (@docs/) and @./notes.md, and @\"dir name/a b.txt\"",
    };
    try expectRecent(&.{ "src/main.zig", "docs", "notes.md", "dir name/a b.txt" }, collect("/w", &prompts, &.{}));
}

test "mentions skip incomplete, invalid, home, and bare at signs" {
    const prompts = [_][]const u8{
        "mail me@example.com about @ and @~/notes.md and @\"open and @\"bad\"x",
    };
    try expectRecent(&.{}, collect("/w", &prompts, &.{}));
}

test "absolute paths inside the workspace become relative, others stay absolute" {
    const prompts = [_][]const u8{"@/w/src/a.zig @/other/b.zig @/wide/c.zig"};
    try expectRecent(&.{ "src/a.zig", "/other/b.zig", "/wide/c.zig" }, collect("/w", &prompts, &.{}));
}

test "mentions and edits take turns, newest first, without duplicates" {
    const prompts = [_][]const u8{
        "@m3.zig",
        "@m1.zig @m2.zig @e1.zig",
    };
    const edits = [_][]const u8{ "/w/e2.zig", "/w/m1.zig", "/w/e1.zig" };
    try expectRecent(
        &.{ "m1.zig", "e1.zig", "m2.zig", "e2.zig", "m3.zig" },
        collect("/w", &prompts, &edits),
    );
}

test "edits alone fill the list when no prompt mentions a file" {
    const edits = [_][]const u8{ "/w/a.zig", "/elsewhere/b.zig", "/w/a.zig" };
    try expectRecent(&.{ "a.zig", "/elsewhere/b.zig" }, collect("/w", &.{"no mentions here"}, &edits));
}

test "the list stops at its cap" {
    const prompts = [_][]const u8{"@a @b @c @d @e @f @g @h @i @j @k @l @m @n @o @p @q @r"};
    const edits = [_][]const u8{ "/w/x", "/w/y" };
    try expectRecent(
        &.{ "a", "y", "b", "x", "c", "d", "e", "f", "g", "h", "i", "j", "k", "l", "m", "n" },
        collect("/w", &prompts, &edits),
    );
}

test "a path too long for the remaining storage is left out" {
    const long = "@" ++ text_utils.repeat("a", max_total_path_bytes - 2);
    const prompts = [_][]const u8{"@short " ++ long ++ " @next"};
    try expectRecent(&.{ "short", "next" }, collect("/w", &prompts, &.{}));
}

test "empty history gives an empty list" {
    try expectRecent(&.{}, collect("/w", &.{}, &.{}));
}
