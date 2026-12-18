//! Decides what a turn tells the model about one rule file whose copy the
//! conversation holds: nothing, the changed lines, the whole file, or that the
//! file is gone. It performs no I/O; the caller stamps and reads the file.

const std = @import("std");

const Allocator = std.mem.Allocator;

/// The copy of a rule file that the conversation holds.
pub const Held = struct {
    /// The file's stamp when fx read the copy (`InstructionFiles.sourceStamp`),
    /// or 0 when the file did not exist or fx has its text but no stamp.
    stamp: u64,
    /// The text fx sent, or null when fx knows the stamp but not the text.
    text: ?[]const u8,
    /// Whether a change may go as its changed lines. False sends a changed
    /// file whole.
    may_diff: bool = true,
};

/// What to do once the file's current stamp is known.
pub const Check = enum {
    /// The held copy is current.
    keep,
    /// Read the file, then call `planAfterRead`.
    read,
    /// Tell the model the file is gone.
    deleted,
};

pub fn check(held: Held, current_stamp: u64) Check {
    if (current_stamp == 0) return if (held.stamp == 0 and held.text == null) .keep else .deleted;
    if (current_stamp != held.stamp) return .read;
    // Same file, but fx has no text to diff against later.
    return if (held.text == null) .read else .keep;
}

pub const Note = union(enum) {
    /// The model holds this text already; record it and send nothing.
    none,
    /// Send these changed lines (`lineDiff`).
    diff: []const u8,
    /// Send the whole file.
    whole,
};

/// What to send after `check` said `read` and the caller read `text`.
/// Returned diff text is allocated in `arena`.
pub fn planAfterRead(arena: Allocator, held: Held, current_stamp: u64, text: []const u8) Allocator.Error!Note {
    const old = held.text orelse return if (current_stamp == held.stamp) .none else .whole;
    if (std.mem.eql(u8, old, text)) return .none;
    if (!held.may_diff) return .whole;
    const diff = try lineDiff(arena, old, text);
    // A diff as long as the file reads worse than the file.
    return if (diff.len * 2 < text.len) .{ .diff = diff } else .whole;
}

/// One hunk with the lines between the common first and last lines of `old`
/// and `new`: `@@ line N @@`, then each removed line with `-` and each added
/// line with `+`, each ending in a newline. Allocated in `arena`.
fn lineDiff(arena: Allocator, old: []const u8, new: []const u8) Allocator.Error![]const u8 {
    const old_lines = try splitLines(arena, old);
    const new_lines = try splitLines(arena, new);
    var head: usize = 0;
    while (head < old_lines.len and head < new_lines.len and std.mem.eql(u8, old_lines[head], new_lines[head])) head += 1;
    var tail: usize = 0;
    while (tail < old_lines.len - head and tail < new_lines.len - head and
        std.mem.eql(u8, old_lines[old_lines.len - 1 - tail], new_lines[new_lines.len - 1 - tail])) tail += 1;

    var out: std.Io.Writer.Allocating = .init(arena);
    try writeHunk(&out.writer, head, old_lines[head .. old_lines.len - tail], new_lines[head .. new_lines.len - tail]);
    return out.written();
}

fn writeHunk(writer: *std.Io.Writer, head: usize, removed: []const []const u8, added: []const []const u8) Allocator.Error!void {
    writer.print("@@ line {d} @@\n", .{head + 1}) catch return error.OutOfMemory;
    for (removed) |line| writer.print("-{s}\n", .{line}) catch return error.OutOfMemory;
    for (added) |line| writer.print("+{s}\n", .{line}) catch return error.OutOfMemory;
}

fn splitLines(arena: Allocator, text: []const u8) Allocator.Error![]const []const u8 {
    var lines: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |line| try lines.append(arena, line);
    return lines.items;
}

/// Applies a `lineDiff` hunk to `old`. Test support for the diff's law.
fn applyHunk(arena: Allocator, old: []const u8, hunk: []const u8) ![]const u8 {
    var hunk_lines = std.mem.splitScalar(u8, hunk, '\n');
    const header = hunk_lines.next().?;
    const number = header["@@ line ".len .. header.len - " @@".len];
    const head = try std.fmt.parseInt(usize, number, 10) - 1;
    var removed: usize = 0;
    var added: std.ArrayList([]const u8) = .empty;
    while (hunk_lines.next()) |line| {
        if (line.len == 0) continue;
        switch (line[0]) {
            '-' => removed += 1,
            '+' => try added.append(arena, line[1..]),
            else => return error.BadHunk,
        }
    }
    const old_lines = try splitLines(arena, old);
    var result: std.ArrayList([]const u8) = .empty;
    try result.appendSlice(arena, old_lines[0..head]);
    try result.appendSlice(arena, added.items);
    try result.appendSlice(arena, old_lines[head + removed ..]);
    return std.mem.join(arena, "\n", result.items);
}

test "check keeps a current copy and reads a changed or textless one" {
    const text: ?[]const u8 = "rules";
    try std.testing.expectEqual(Check.keep, check(.{ .stamp = 7, .text = text }, 7));
    try std.testing.expectEqual(Check.read, check(.{ .stamp = 7, .text = text }, 9));
    try std.testing.expectEqual(Check.read, check(.{ .stamp = 7, .text = null }, 7));
    try std.testing.expectEqual(Check.deleted, check(.{ .stamp = 7, .text = text }, 0));
    try std.testing.expectEqual(Check.keep, check(.{ .stamp = 0, .text = null }, 0));
    try std.testing.expectEqual(Check.read, check(.{ .stamp = 0, .text = null }, 5));
    // A copy fx has the text of but no stamp, as a host file's.
    try std.testing.expectEqual(Check.read, check(.{ .stamp = 0, .text = text }, 5));
    try std.testing.expectEqual(Check.deleted, check(.{ .stamp = 0, .text = text }, 0));
}

test "planAfterRead sends nothing for the same text and a diff for a small change" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const rest = "Keep functions small.\nName things for what they are.\nReturn early on errors.\nWrite the test before the fix.\n";
    const old = "# Rules\nUse tabs.\nTest first.\n" ++ rest;
    try std.testing.expectEqual(Note.none, try planAfterRead(arena, .{ .stamp = 1, .text = old }, 2, old));

    const new = "# Rules\nUse tabs.\nTest first with Vitest.\n" ++ rest;
    const note = try planAfterRead(arena, .{ .stamp = 1, .text = old }, 2, new);
    try std.testing.expectEqualStrings("@@ line 3 @@\n-Test first.\n+Test first with Vitest.\n", note.diff);
}

test "planAfterRead sends the whole file when the diff is not smaller than half of it" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try std.testing.expectEqual(Note.whole, try planAfterRead(arena, .{ .stamp = 1, .text = "a\nb\n" }, 2, "x\ny\n"));
}

test "planAfterRead sends a copy that may not diff whole when it changed, and nothing when it did not" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const old = "# Rules\nLine one.\nLine two.\nLine three.\nLine four.\nPolicy: old\n";
    const held: Held = .{ .stamp = 1, .text = old, .may_diff = false };
    try std.testing.expectEqual(Note.whole, try planAfterRead(arena, held, 2, "# Rules\nLine one.\nLine two.\nLine three.\nLine four.\nPolicy: new\n"));
    try std.testing.expectEqual(Note.none, try planAfterRead(arena, held, 2, old));
    try std.testing.expectEqual(Check.keep, check(held, 1));
}

test "planAfterRead without held text records an unchanged file and sends a changed one whole" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try std.testing.expectEqual(Note.none, try planAfterRead(arena, .{ .stamp = 4, .text = null }, 4, "rules"));
    try std.testing.expectEqual(Note.whole, try planAfterRead(arena, .{ .stamp = 4, .text = null }, 5, "rules"));
    try std.testing.expectEqual(Note.whole, try planAfterRead(arena, .{ .stamp = 0, .text = null }, 5, "new file"));
    try std.testing.expectEqual(Note.none, try planAfterRead(arena, .{ .stamp = 0, .text = "rules" }, 5, "rules"));
}

test "applying lineDiff to the old text gives the new text" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var prng = std.Random.DefaultPrng.init(0x3877);
    const random = prng.random();
    const words = [_][]const u8{ "a", "b", "c", "", "rule" };
    for (0..500) |_| {
        var pair: [2][]const u8 = undefined;
        for (&pair) |*text| {
            var lines: std.ArrayList([]const u8) = .empty;
            for (0..random.uintLessThan(usize, 8)) |_| try lines.append(arena, words[random.uintLessThan(usize, words.len)]);
            text.* = try std.mem.join(arena, "\n", lines.items);
        }
        const hunk = try lineDiff(arena, pair[0], pair[1]);
        try std.testing.expectEqualStrings(pair[1], try applyHunk(arena, pair[0], hunk));
    }
}
