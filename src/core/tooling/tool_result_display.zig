const std = @import("std");
const edit_range = @import("edit_range.zig");

const content_close = "</content>";
const edit_range_open = "\n<edit_range>";
const edit_range_close = "</edit_range>";

/// Largest tail needed to read `</content>` plus an optional canonical
/// `\n<edit_range>...</edit_range>` and preceding CRLF/LF.
pub const max_content_suffix_bytes: usize =
    "\r\n".len + content_close.len + edit_range_open.len + edit_range.max_token_bytes + edit_range_close.len;

/// Returns the human-readable body from established tool result envelopes.
/// Malformed or unfamiliar output stays literal so presentation never hides
/// tool evidence it cannot identify safely.
pub fn contentForDisplay(body: []const u8) []const u8 {
    var rest = body;
    if (std.mem.startsWith(u8, rest, "<path>")) {
        const path_close = std.mem.find(u8, rest, "</path>") orelse return body;
        rest = std.mem.trimStart(u8, rest[path_close + "</path>".len ..], "\r\n");
    }
    if (!std.mem.startsWith(u8, rest, "<content>")) return body;
    rest = std.mem.trimStart(u8, rest["<content>".len..], "\r\n");
    const end = contentEnvelopeSuffixEnd(rest) orelse return body;
    return rest[0..end];
}

/// Returns the byte offset inside `suffix` where displayed content ends before
/// `</content>` (optionally followed by one canonical `\n<edit_range>...</edit_range>`),
/// or null if `suffix` is not a valid closing envelope.
pub fn contentEnvelopeSuffixEnd(suffix: []const u8) ?usize {
    var trimmed = suffix;
    if (std.mem.endsWith(u8, trimmed, edit_range_close)) {
        const without_close = trimmed[0 .. trimmed.len - edit_range_close.len];
        const open_pos = std.mem.findLast(u8, without_close, edit_range_open) orelse return null;
        const token = without_close[open_pos + edit_range_open.len ..];
        if (edit_range.parse(token) == null) return null;
        trimmed = without_close[0..open_pos];
    }
    if (!std.mem.endsWith(u8, trimmed, content_close)) return null;
    var end = trimmed.len - content_close.len;
    while (end > 0 and (trimmed[end - 1] == '\n' or trimmed[end - 1] == '\r')) {
        end -= 1;
    }
    return end;
}

/// What a read_file result says between its `<path>` and its `<content>`.
const read_path_end = "</path>\n<content>";

/// The file a read_file result says it read, such as "src/main.zig" in
/// "<path>src/main.zig</path>\n<content>...": the file core resolved the
/// call's path to, with symlinks followed, relative to the workspace for a
/// file in it. Null for any other text, and when the result holds the mark
/// after the path more than once, as a file name or the file's text can, so
/// the path it names is not sure.
pub fn readPathOfResult(output: []const u8) ?[]const u8 {
    if (!std.mem.startsWith(u8, output, "<path>")) return null;
    const end = std.mem.find(u8, output, read_path_end) orelse return null;
    if (std.mem.find(u8, output[end + 1 ..], read_path_end) != null) return null;
    const path = output["<path>".len..end];
    return if (path.len == 0) null else path;
}

test "a read_file result names the file it read only when its path is sure" {
    try std.testing.expectEqualStrings("src/main.zig", readPathOfResult("<path>src/main.zig</path>\n<content>\n1\tconst a = 1;\n</content>").?);
    try std.testing.expectEqualStrings("/private/tmp/notes (draft).md", readPathOfResult("<path>/private/tmp/notes (draft).md</path>\n<content>binary or non-utf8 file omitted (3 bytes)</content>").?);
    for ([_][]const u8{
        "plain output",
        "<path></path>\n<content>\n</content>",
        "<path>src/main.zig</path>",
        // A file named to fake the mark, or text that repeats it.
        "<path>safe.md</path>\n<content>x.md</path>\n<content>\n1\ta\n</content>",
        "<path>a.md</path>\n<content>\n1\t</path>\n<content>\n</content>",
    }) |output| {
        try std.testing.expect(readPathOfResult(output) == null);
    }
}

test "contentForDisplay unwraps path and content result" {
    try std.testing.expectEqualStrings(
        "1\talpha\n2\tbeta",
        contentForDisplay("<path>README.md</path>\n<content>\n1\talpha\n2\tbeta\n</content>"),
    );
    const with_range = "<path>README.md</path>\n<content>\n1\talpha\n2\tbeta\n</content>\n<edit_range>v1:1:2:0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef</edit_range>";
    try std.testing.expectEqualStrings("1\talpha\n2\tbeta", contentForDisplay(with_range));
    try std.testing.expectEqualStrings("README.md", readPathOfResult(with_range).?);
}

test "contentForDisplay preserves unknown or malformed output" {
    const raw = "<path>README.md</path>\n<content>missing close";
    try std.testing.expectEqualStrings(raw, contentForDisplay(raw));
    try std.testing.expectEqualStrings("plain output", contentForDisplay("plain output"));
    const bad_range = "<path>README.md</path>\n<content>\n1\talpha\n</content>\n<edit_range>not-a-canonical-token</edit_range>";
    try std.testing.expectEqualStrings(bad_range, contentForDisplay(bad_range));
    const non_canonical_range = "<path>README.md</path>\n<content>\n1\talpha\n</content>\n<edit_range>v1:01:1:0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef</edit_range>";
    try std.testing.expectEqualStrings(non_canonical_range, contentForDisplay(non_canonical_range));
}
