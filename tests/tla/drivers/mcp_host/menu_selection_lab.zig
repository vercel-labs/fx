//! Drives the `/mcp` menu's selection (`src/core/mcp_host/menu_selection.zig`)
//! for menu-selection.test.ts. It reads one JSON operation per line from the
//! file named by its first argument and writes one JSON result per operation
//! to the file named by its second.
//!
//! The lab plays `menu.zig`'s part and knows nothing about the model: it keeps
//! the server's choices, its tools once they load, and the typed filter, and
//! calls the module as the menu does: `opened` when a server opens, `up` and
//! `down` for the keys, `filtered` when the filter changes, and `fit` after
//! every change of the tools or the choices (`settle`).
const std = @import("std");
const selection = @import("menu_selection");

const Op = struct {
    op: []const u8,
    choices: usize = 0,
    total: usize = 0,
    filter: []const u8 = "none",
    dir: []const u8 = "",
};

const Result = struct {
    region: []const u8,
    index: usize,
    /// What is selected: "choice", "tool", or "none".
    kind: []const u8,
    at: usize,
    @"error": ?[]const u8 = null,
};

const Lab = struct {
    choices: usize = 0,
    loaded: bool = false,
    total: usize = 0,
    /// "none", "some" (keeps every tool), or "zero" (keeps none).
    filter: []const u8 = "none",
    sel: selection.Selection = .{},

    fn counts(lab: Lab) selection.Counts {
        const kept = if (!lab.loaded or is(lab.filter, "zero")) 0 else lab.total;
        return .{ .choices = lab.choices, .tools = kept, .filtering = !is(lab.filter, "none") };
    }
};

fn is(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

fn run(lab: *Lab, op: Op, filter_buf: *[8]u8) ?[]const u8 {
    if (is(op.op, "open")) {
        lab.* = .{ .choices = op.choices, .total = op.total };
        lab.sel = selection.opened(lab.counts());
    } else if (is(op.op, "up")) {
        lab.sel = selection.up(lab.sel, lab.counts());
    } else if (is(op.op, "down")) {
        lab.sel = selection.down(lab.sel, lab.counts());
    } else if (is(op.op, "type")) {
        if (op.filter.len > filter_buf.len) return "filter too long";
        @memcpy(filter_buf[0..op.filter.len], op.filter);
        lab.filter = filter_buf[0..op.filter.len];
        lab.sel = selection.filtered(lab.counts());
    } else if (is(op.op, "load")) {
        if (lab.loaded) return "tools loaded twice";
        lab.loaded = true;
        lab.sel = selection.fit(lab.sel, lab.counts());
    } else if (is(op.op, "tools")) {
        if (!lab.loaded) return "tools changed before they loaded";
        lab.total = op.total;
        lab.sel = selection.fit(lab.sel, lab.counts());
    } else if (is(op.op, "choices")) {
        lab.choices = op.choices;
        lab.sel = selection.fit(lab.sel, lab.counts());
    } else return "unknown operation";
    return null;
}

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    // menu-selection.test.ts always passes the operations file and the results file.
    if (args.len != 3) return error.ExpectedOpsAndResultsPaths;
    const input = try std.Io.Dir.cwd().readFileAlloc(io, args[1], arena, .limited(1 << 30));
    var file = try std.Io.Dir.cwd().createFile(io, args[2], .{});
    defer file.close(io);
    var buffer: [1 << 16]u8 = undefined;
    var file_writer = file.writer(io, &buffer);
    const out = &file_writer.interface;

    var lab: Lab = .{};
    var filter_buf: [8]u8 = undefined;
    var scratch = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer scratch.deinit();
    var lines = std.mem.splitScalar(u8, input, '\n');
    while (lines.next()) |line| {
        if (line.len == 0) continue;
        _ = scratch.reset(.retain_capacity);
        const op = try std.json.parseFromSliceLeaky(Op, scratch.allocator(), line, .{ .ignore_unknown_fields = true });
        const failure = run(&lab, op, &filter_buf);
        const c = lab.counts();
        const item = selection.selected(lab.sel, c);
        const result: Result = .{
            .region = @tagName(lab.sel.region),
            .index = lab.sel.index,
            .kind = if (item) |it| @tagName(it) else "none",
            .at = if (item) |it| switch (it) {
                inline else => |i| i,
            } else 0,
            .@"error" = failure,
        };
        try std.json.Stringify.value(result, .{}, out);
        try out.writeByte('\n');
    }
    try out.flush();
}
