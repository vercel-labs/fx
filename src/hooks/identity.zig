//! The bytes whose SHA-256 is the approval hash of one hook.

const std = @import("std");
const types = @import("types.zig");
const file = @import("file.zig");

/// Writes the exact bytes whose SHA-256 is the approval hash of `hook`: in
/// order, each string with an 8-byte big-endian length first and each number
/// as an 8-byte big-endian value: event file name, id, tool list count plus
/// one (zero for no list, n + 1 for n names) and each name, command, args count
/// and each arg, timeout seconds, if_broken name. It depends only on values.
/// `hook` is borrowed; the caller owns the writer.
pub fn hashInput(hook: types.Hook, writer: *std.Io.Writer) std.Io.Writer.Error!void {
    try writeString(writer, hook.event.fileName());
    try writeString(writer, hook.id);
    if (hook.tool) |names| {
        try writeNumber(writer, @as(u64, @intCast(names.len)) + 1);
        for (names) |name| try writeString(writer, name);
    } else {
        try writeNumber(writer, 0);
    }
    try writeString(writer, hook.command);
    try writeNumber(writer, @intCast(hook.args.len));
    for (hook.args) |arg| try writeString(writer, arg);
    try writeNumber(writer, hook.timeout);
    try writeString(writer, @tagName(hook.if_broken));
}

fn writeString(writer: *std.Io.Writer, text: []const u8) std.Io.Writer.Error!void {
    try writeNumber(writer, @intCast(text.len));
    try writer.writeAll(text);
}

fn writeNumber(writer: *std.Io.Writer, value: u64) std.Io.Writer.Error!void {
    var bytes: [8]u8 = undefined;
    std.mem.writeInt(u64, &bytes, value, .big);
    try writer.writeAll(&bytes);
}

test "L18: two different hooks never have the same text for the hash" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try expectDifferentBytes(arena, .{ .event = .stop, .id = "ab", .command = "c" }, .{ .event = .stop, .id = "a", .command = "bc" });
    const names_a = [_][]const u8{"a"};
    const names_ab = [_][]const u8{"ab"};
    try expectDifferentBytes(
        arena,
        .{ .event = .stop, .id = "x", .tool = &names_a, .command = "bc" },
        .{ .event = .stop, .id = "x", .tool = &names_ab, .command = "c" },
    );
    const args_a = [_][]const u8{"a"};
    const args_ab = [_][]const u8{"ab"};
    try expectDifferentBytes(
        arena,
        .{ .event = .stop, .id = "x", .command = "bc", .args = &args_a },
        .{ .event = .stop, .id = "x", .command = "c", .args = &args_ab },
    );

    var prng = std.Random.DefaultPrng.init(0x18_1801);
    const random = prng.random();
    var iterations: usize = 0;
    while (iterations < 2000) : (iterations += 1) {
        const hook = try randomHook(random, arena);
        const original = try hashBytes(arena, hook);

        {
            var changed = hook;
            changed.event = if (hook.event == .stop) .pre_tool_use else .stop;
            try std.testing.expect(!std.mem.eql(u8, original, try hashBytes(arena, changed)));
        }
        {
            var changed = hook;
            changed.id = try std.mem.concat(arena, u8, &.{ hook.id, "x" });
            try std.testing.expect(!std.mem.eql(u8, original, try hashBytes(arena, changed)));
        }
        {
            var changed = hook;
            if (changed.tool) |names| {
                if (names.len > 0) {
                    const copied = try arena.dupe([]const u8, names);
                    copied[0] = try std.mem.concat(arena, u8, &.{ copied[0], "x" });
                    changed.tool = copied;
                } else {
                    const added = try arena.alloc([]const u8, 1);
                    added[0] = "x";
                    changed.tool = added;
                }
            } else {
                const names = try arena.alloc([]const u8, 1);
                names[0] = "x";
                changed.tool = names;
            }
            try std.testing.expect(!std.mem.eql(u8, original, try hashBytes(arena, changed)));
        }
        {
            var changed = hook;
            changed.command = try std.mem.concat(arena, u8, &.{ hook.command, "x" });
            try std.testing.expect(!std.mem.eql(u8, original, try hashBytes(arena, changed)));
        }
        {
            var changed = hook;
            if (hook.args.len > 0) {
                const copied = try arena.dupe([]const u8, hook.args);
                copied[0] = try std.mem.concat(arena, u8, &.{ copied[0], "x" });
                changed.args = copied;
            } else {
                const args = try arena.alloc([]const u8, 1);
                args[0] = "x";
                changed.args = args;
            }
            try std.testing.expect(!std.mem.eql(u8, original, try hashBytes(arena, changed)));
        }
        {
            var changed = hook;
            changed.timeout = if (hook.timeout == 600) 1 else hook.timeout + 1;
            try std.testing.expect(!std.mem.eql(u8, original, try hashBytes(arena, changed)));
        }
        {
            var changed = hook;
            changed.if_broken = if (hook.if_broken == .block) .@"continue" else .block;
            try std.testing.expect(!std.mem.eql(u8, original, try hashBytes(arena, changed)));
        }
    }
}

fn jsonText(arena: std.mem.Allocator, text: []const u8) std.mem.Allocator.Error![]const u8 {
    return std.fmt.allocPrint(arena, "\"{s}\"", .{text});
}

fn randomSpace(random: std.Random) []const u8 {
    const spaces = [_][]const u8{ "", " ", "  ", "\n", "\n  ", "\t", "\r\n" };
    return spaces[random.uintLessThan(usize, spaces.len)];
}

const JsonEntry = struct {
    key: []const u8,
    value: []const u8,
};

fn buildHookFileText(
    arena: std.mem.Allocator,
    random: std.Random,
    hook: types.Hook,
    omit_timeout: bool,
    omit_if_broken: bool,
) std.mem.Allocator.Error![]u8 {
    var entries: std.ArrayList(JsonEntry) = .empty;
    try entries.append(arena, .{ .key = "\"id\"", .value = try jsonText(arena, hook.id) });
    if (hook.tool) |names| {
        if (names.len == 1 and random.boolean()) {
            try entries.append(arena, .{ .key = "\"tool\"", .value = try jsonText(arena, names[0]) });
        } else {
            var out: std.ArrayList(u8) = .empty;
            try out.append(arena, '[');
            for (names, 0..) |name, index| {
                if (index > 0) try out.appendSlice(arena, randomSpace(random));
                if (index > 0) try out.append(arena, ',');
                try out.appendSlice(arena, randomSpace(random));
                try out.appendSlice(arena, try jsonText(arena, name));
                try out.appendSlice(arena, randomSpace(random));
            }
            try out.append(arena, ']');
            try entries.append(arena, .{ .key = "\"tool\"", .value = try out.toOwnedSlice(arena) });
        }
    }
    try entries.append(arena, .{ .key = "\"command\"", .value = try jsonText(arena, hook.command) });
    if (hook.args.len > 0 or random.boolean()) {
        var out: std.ArrayList(u8) = .empty;
        try out.append(arena, '[');
        for (hook.args, 0..) |arg, index| {
            if (index > 0) try out.append(arena, ',');
            try out.appendSlice(arena, randomSpace(random));
            try out.appendSlice(arena, try jsonText(arena, arg));
            try out.appendSlice(arena, randomSpace(random));
        }
        try out.append(arena, ']');
        try entries.append(arena, .{ .key = "\"args\"", .value = try out.toOwnedSlice(arena) });
    }
    if (!omit_timeout) {
        try entries.append(arena, .{ .key = "\"timeout\"", .value = try std.fmt.allocPrint(arena, "{d}", .{hook.timeout}) });
    }
    if (!omit_if_broken) {
        try entries.append(arena, .{ .key = "\"if_broken\"", .value = try jsonText(arena, @tagName(hook.if_broken)) });
    }

    var i: usize = entries.items.len - 1;
    while (i > 0) : (i -= 1) {
        const j = random.uintLessThan(usize, i + 1);
        std.mem.swap(JsonEntry, &entries.items[i], &entries.items[j]);
    }

    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(arena, "{");
    try out.appendSlice(arena, randomSpace(random));
    try out.appendSlice(arena, "\"hooks\"");
    try out.appendSlice(arena, randomSpace(random));
    try out.appendSlice(arena, ":");
    try out.appendSlice(arena, randomSpace(random));
    try out.appendSlice(arena, "{");
    try out.appendSlice(arena, randomSpace(random));
    try out.appendSlice(arena, try jsonText(arena, hook.event.fileName()));
    try out.appendSlice(arena, randomSpace(random));
    try out.appendSlice(arena, ":");
    try out.appendSlice(arena, randomSpace(random));
    try out.appendSlice(arena, "[");
    try out.appendSlice(arena, randomSpace(random));
    try out.appendSlice(arena, "{");
    for (entries.items, 0..) |entry, index| {
        if (index > 0) try out.append(arena, ',');
        try out.appendSlice(arena, randomSpace(random));
        try out.appendSlice(arena, entry.key);
        try out.appendSlice(arena, randomSpace(random));
        try out.appendSlice(arena, ":");
        try out.appendSlice(arena, randomSpace(random));
        try out.appendSlice(arena, entry.value);
        try out.appendSlice(arena, randomSpace(random));
    }
    try out.appendSlice(arena, "}");
    try out.appendSlice(arena, randomSpace(random));
    try out.appendSlice(arena, "]");
    try out.appendSlice(arena, randomSpace(random));
    try out.appendSlice(arena, "}");
    try out.appendSlice(arena, randomSpace(random));
    try out.appendSlice(arena, "}");
    return out.toOwnedSlice(arena);
}

fn parseOneHook(arena: std.mem.Allocator, text: []const u8) !types.Hook {
    const parsed = try file.parseFile(arena, text);
    const loaded = switch (parsed) {
        .hooks => |value| value,
        else => return error.TestUnexpectedResult,
    };
    try std.testing.expectEqual(@as(usize, 0), loaded.problems.len);
    try std.testing.expectEqual(@as(usize, 1), loaded.hooks.len);
    return loaded.hooks[0];
}

test "L19: the order of the keys and the spaces in the file do not change the hash" {
    var prng = std.Random.DefaultPrng.init(0x19_1901);
    const random = prng.random();
    var iterations: usize = 0;
    while (iterations < 1200) : (iterations += 1) {
        var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const hook = try randomHook(random, arena);
        const expected = try hashBytes(arena, hook);

        const first_text = try buildHookFileText(arena, random, hook, false, false);
        const second_text = try buildHookFileText(
            arena,
            random,
            hook,
            hook.timeout == 60 and random.boolean(),
            hook.if_broken == .block and random.boolean(),
        );
        const first = try parseOneHook(arena, first_text);
        const second = try parseOneHook(arena, second_text);
        const first_bytes = try hashBytes(arena, first);
        const second_bytes = try hashBytes(arena, second);
        try std.testing.expectEqualStrings(expected, first_bytes);
        try std.testing.expectEqualStrings(expected, second_bytes);
    }
}

fn hashBytes(arena: std.mem.Allocator, hook: types.Hook) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    defer out.deinit();
    try hashInput(hook, &out.writer);
    return arena.dupe(u8, out.written());
}

const random_chars = "abcXYZ0123_-";

fn randomText(random: std.Random, arena: std.mem.Allocator, min_len: usize, max_len: usize) std.mem.Allocator.Error![]const u8 {
    const len = if (max_len <= min_len) min_len else random.intRangeAtMost(usize, min_len, max_len);
    const text = try arena.alloc(u8, len);
    for (text) |*byte| byte.* = random_chars[random.uintLessThan(usize, random_chars.len)];
    return text;
}

fn randomHook(random: std.Random, arena: std.mem.Allocator) std.mem.Allocator.Error!types.Hook {
    var tool: ?[]const []const u8 = null;
    if (random.boolean()) {
        const count = random.uintLessThan(usize, 4);
        const names = try arena.alloc([]const u8, count);
        for (names) |*name| name.* = try randomText(random, arena, 0, 5);
        tool = names;
    }
    const arg_count = random.uintLessThan(usize, 4);
    const args = try arena.alloc([]const u8, arg_count);
    for (args) |*arg| arg.* = try randomText(random, arena, 0, 5);
    return .{
        .event = switch (random.uintLessThan(u8, 6)) {
            0 => .pre_tool_use,
            1 => .post_tool_use,
            2 => .user_prompt_submit,
            3 => .stop,
            4 => .session_start,
            else => .notification,
        },
        .id = try randomText(random, arena, 1, 8),
        .tool = tool,
        .command = try randomText(random, arena, 1, 8),
        .args = args,
        .timeout = random.intRangeAtMost(u32, 1, 600),
        .if_broken = if (random.boolean()) .block else .@"continue",
    };
}

fn expectDifferentBytes(arena: std.mem.Allocator, first: types.Hook, second: types.Hook) !void {
    const a = try hashBytes(arena, first);
    const b = try hashBytes(arena, second);
    try std.testing.expect(!std.mem.eql(u8, a, b));
}
