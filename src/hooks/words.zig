//! Writes the short texts of this module. `std.fmt` makes a copy of its formatter for each format text, and this
//! module may not import fx's own formatter, so a text here is a list of parts that one function writes.

const std = @import("std");

const Writer = std.Io.Writer;
pub const max_digits = 20;

/// Writes `fmt` with its `{s}` and `{d}` filled from `args`. No other placeholder and no brace is allowed in `fmt`.
pub inline fn say(writer: *Writer, comptime fmt: []const u8, args: anytype) Writer.Error!void {
    const pieces = comptime split(fmt, args.len);
    var digits: [args.len][max_digits]u8 = undefined;
    var parts: [args.len * 2 + 1][]const u8 = undefined;
    inline for (0..args.len) |index| {
        parts[index * 2] = pieces.words[index];
        parts[index * 2 + 1] = if (comptime pieces.number[index]) decimal(&digits[index], args[index]) else args[index];
    }
    parts[args.len * 2] = pieces.words[args.len];
    return writeParts(writer, &parts);
}

/// The digits of `value`, in `buffer`.
pub fn decimal(buffer: *[max_digits]u8, value: u64) []const u8 {
    return buffer[0..std.fmt.printInt(buffer, value, 10, .lower, .{})];
}

noinline fn writeParts(writer: *Writer, parts: []const []const u8) Writer.Error!void {
    for (parts) |part| try writer.writeAll(part);
}

fn Pieces(comptime count: usize) type {
    return struct { words: [count + 1][]const u8, number: [count]bool };
}

fn split(comptime fmt: []const u8, comptime count: usize) Pieces(count) {
    @setEvalBranchQuota(20_000);
    var result: Pieces(count) = undefined;
    var found: usize = 0;
    var start: usize = 0;
    var index: usize = 0;
    while (index < fmt.len) : (index += 1) {
        if (fmt[index] == '}') @compileError("a brace in: " ++ fmt);
        if (fmt[index] != '{') continue;
        if (index + 2 >= fmt.len or fmt[index + 2] != '}' or found == count) @compileError("a placeholder with no value in: " ++ fmt);
        result.words[found] = fmt[start..index];
        result.number[found] = switch (fmt[index + 1]) {
            's' => false,
            'd' => true,
            else => @compileError("only {s} and {d} in: " ++ fmt),
        };
        found += 1;
        index += 2;
        start = index + 1;
    }
    if (found != count) @compileError("a value with no placeholder in: " ++ fmt);
    result.words[count] = fmt[start..];
    return result;
}

test "say writes the same bytes as std's formatter" {
    const alloc = std.testing.allocator;
    var ours: Writer.Allocating = .init(alloc);
    defer ours.deinit();
    var theirs: Writer.Allocating = .init(alloc);
    defer theirs.deinit();
    inline for (.{
        .{ "no value", .{} },
        .{ "{s}", .{"only"} },
        .{ "{s}{d}", .{ "", @as(u64, 0) } },
        .{ "a {s} b {d} c", .{ "\"x\"\n", @as(u64, std.math.maxInt(u64)) } },
        .{ "{d}: {s}", .{ @as(u8, 7), "é" } },
        .{ "{s} at the end {d}", .{ "x", @as(usize, 1_048_576) } },
    }) |case| {
        try say(&ours.writer, case[0], case[1]);
        try theirs.writer.print(case[0], case[1]);
    }
    try std.testing.expectEqualStrings(theirs.written(), ours.written());
}
