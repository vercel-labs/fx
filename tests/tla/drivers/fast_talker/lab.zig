//! Runs fx's Fast Talker route (`src/core/config/fast_talker.zig`) on the
//! inputs of tests/tla/fast_talker/FastTalkerRoute.tla, for driver.ts.
//!
//! Each line of standard input is one model state's inputs:
//!   {"model":"unset|mini|bad","effort":"<name>|unset|bad",
//!    "levels":{"main":{"read":true,"list":["high"]},"mini":{...}}}
//! and each line of standard output is the route fx picks:
//!   {"kind":"ready|fallback","model":"main|mini|none","effort":"<name>|omit",
//!    "warning":"none|unsupported|invalid"}
//!
//! The entry goes through `fast_talker.parse` as the `gateway` entry of a
//! profile's `fast_talker` map: "bad" is an empty model and the effort "lo w".
//!
//! driver.ts builds it with `src` linked beside it, so the imports below
//! reach fx's own files, or a copy with one planted defect.

const std = @import("std");
const fast_talker = @import("src/core/config/fast_talker.zig");
const types = @import("src/core/shared/types.zig");

const Input = struct {
    model: []const u8,
    effort: []const u8,
    levels: struct { main: LevelsIn, mini: LevelsIn },
};

const LevelsIn = struct { read: bool, list: []const []const u8 };

const Catalog = struct {
    main: fast_talker.Levels,
    mini: fast_talker.Levels,

    pub fn levels(self: Catalog, model: []const u8) fast_talker.Levels {
        return if (std.mem.eql(u8, model, "mini")) self.mini else self.main;
    }
};

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const gpa = init.gpa;
    var in_buffer: [64 * 1024]u8 = undefined;
    var stdin = std.Io.File.stdin().reader(io, &in_buffer);
    var out_buffer: [64 * 1024]u8 = undefined;
    var stdout = std.Io.File.stdout().writer(io, &out_buffer);
    const out = &stdout.interface;
    while (try stdin.interface.takeDelimiter('\n')) |line| {
        if (line.len == 0) continue;
        var arena_state: std.heap.ArenaAllocator = .init(gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const input = try std.json.parseFromSliceLeaky(Input, arena, line, .{});
        try writeRoute(arena, out, input);
    }
    try out.flush();
}

fn writeRoute(arena: std.mem.Allocator, out: *std.Io.Writer, input: Input) !void {
    var map: std.Io.Writer.Allocating = .init(arena);
    try map.writer.writeAll("{\"gateway\":{");
    var first = true;
    if (!std.mem.eql(u8, input.model, "unset")) {
        const model = if (std.mem.eql(u8, input.model, "bad")) "" else input.model;
        try map.writer.print("\"model\":\"{s}\"", .{model});
        first = false;
    }
    if (!std.mem.eql(u8, input.effort, "unset")) {
        const effort = if (std.mem.eql(u8, input.effort, "bad")) "lo w" else input.effort;
        try map.writer.print("{s}\"effort\":\"{s}\"", .{ if (first) "" else ",", effort });
    }
    try map.writer.writeAll("}}");
    const value = try std.json.parseFromSliceLeaky(std.json.Value, arena, map.written(), .{});
    var settings = try fast_talker.parse(arena, value);
    defer settings.deinit(arena);
    const catalog: Catalog = .{
        .main = try levelsOf(arena, input.levels.main),
        .mini = try levelsOf(arena, input.levels.mini),
    };
    switch (fast_talker.resolve(settings.entryFor(.gateway), "main", catalog)) {
        .fallback => try out.writeAll("{\"kind\":\"fallback\",\"model\":\"none\",\"effort\":\"omit\",\"warning\":\"none\"}\n"),
        .ready => |ready| {
            const effort = if (ready.effort) |*named| named.label() else "omit";
            const warning = switch (ready.warning) {
                .none => "none",
                .unsupported_effort => "unsupported",
                .invalid_effort => "invalid",
            };
            try out.print("{{\"kind\":\"ready\",\"model\":\"{s}\",\"effort\":\"{s}\",\"warning\":\"{s}\"}}\n", .{ ready.model, effort, warning });
        },
    }
}

fn levelsOf(arena: std.mem.Allocator, levels: LevelsIn) !fast_talker.Levels {
    if (!levels.read) return .unread;
    const list = try arena.alloc(types.ReasoningEffort, levels.list.len);
    for (levels.list, list) |name, *effort| effort.* = types.ReasoningEffort.parse(name) orelse return error.BadLevel;
    return .{ .listed = list };
}
