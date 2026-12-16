//! Runs the real subagent mention resolution and note
//! (src/core/agent_mentions/agent_mentions.zig) for walk.ts. Each input line
//! is `open=<ids>|refs=<ids>`, comma-separated: the subagents open when a
//! prompt enters model context, and the ids its picked mentions bound. Every
//! agent is named `reviewer`, so only the id tells them apart, as when a
//! replacement takes a closed agent's name. A mention is available when an
//! open agent is the same agent (`sameAgent`), which is what the host's
//! `childOpen` answers by id. For each line the lab prints the statuses in
//! order and how many mention lines the note holds.
const std = @import("std");
const am = @import("agent_mentions");

const name = "reviewer";

fn split(alloc: std.mem.Allocator, list: []const u8) ![]am.AgentRef {
    var refs: std.ArrayList(am.AgentRef) = .empty;
    var it = std.mem.tokenizeScalar(u8, list, ',');
    while (it.next()) |id| try refs.append(alloc, .{ .child_id = id, .name = name, .relation = .child });
    return refs.toOwnedSlice(alloc);
}

fn answer(alloc: std.mem.Allocator, line: []const u8, out: *std.Io.Writer) !void {
    const bar = std.mem.findScalar(u8, line, '|') orelse return error.BadLine;
    const open = try split(alloc, line["open=".len..bar]);
    const refs = try split(alloc, line[bar + 1 + "refs=".len ..]);
    const statuses = try alloc.alloc(am.Status, refs.len);
    for (refs, statuses) |ref, *status| {
        status.* = .unavailable;
        for (open) |agent| if (am.sameAgent(ref, agent)) {
            status.* = .available;
        };
    }
    const note = try am.noteText(alloc, refs, statuses) orelse "";
    for (statuses, 0..) |status, index| {
        if (index > 0) try out.writeAll(",");
        try out.writeAll(@tagName(status));
    }
    try out.print("|lines={d}\n", .{std.mem.count(u8, note, "\n- @")});
}

pub fn main(init: std.process.Init) !void {
    var in_buf: [4096]u8 = undefined;
    var out_buf: [4096]u8 = undefined;
    var stdin = std.Io.File.stdin().reader(init.io, &in_buf);
    var stdout = std.Io.File.stdout().writer(init.io, &out_buf);
    while (try stdin.interface.takeDelimiter('\n')) |line| {
        var arena = std.heap.ArenaAllocator.init(init.gpa);
        defer arena.deinit();
        try answer(arena.allocator(), line, &stdout.interface);
    }
    try stdout.interface.flush();
}
