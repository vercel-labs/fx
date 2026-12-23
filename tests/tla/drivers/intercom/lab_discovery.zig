//! Runs Intercom discovery (`src/core/intercom/intercom.zig`) for the walk
//! driver. Reads one JSON operation per line on stdin and writes one JSON
//! result per line on stdout.

const std = @import("std");
const intercom = @import("intercom");

const Op = struct {
    op: []const u8,
    dir: []const u8 = "",
    host: []const u8 = "",
    self: ?[]const u8 = null,
    prune_stale: bool = false,
    now_ms: i64 = 0,
    contact: ?Wire = null,
};

const Wire = struct {
    id: []const u8,
    title: []const u8,
    folder: []const u8,
    mode: []const u8,
    state: []const u8,
    activity_ms: i64,
    pid: i32,
    started_ms: i64,
    host: []const u8,
};

const Found = struct { id: []const u8, title: []const u8, pid: i32, started_ms: i64, host: []const u8 };

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const io = init.io;
    var held: ?intercom.Offer = null;

    var in_buf: [64 * 1024]u8 = undefined;
    var stdin = std.Io.File.stdin().reader(io, &in_buf);
    var out_buf: [64 * 1024]u8 = undefined;
    var stdout = std.Io.File.stdout().writer(io, &out_buf);
    const out = &stdout.interface;

    while (stdin.interface.takeDelimiter('\n') catch null) |line| {
        if (line.len == 0) continue;
        var arena_state = std.heap.ArenaAllocator.init(gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const op = std.json.parseFromSliceLeaky(Op, arena, line, .{ .ignore_unknown_fields = true }) catch |err| {
            try reply(out, .{ .@"error" = @errorName(err) });
            continue;
        };
        if (std.mem.eql(u8, op.op, "scan")) {
            var dir = std.Io.Dir.cwd().openDir(io, op.dir, .{ .iterate = true }) catch |err| {
                try reply(out, .{ .@"error" = @errorName(err) });
                continue;
            };
            defer dir.close(io);
            var result = try intercom.scan(gpa, io, dir, .{
                .self_id = op.self,
                .host = op.host,
                .prune_stale = op.prune_stale,
                .now_ms = op.now_ms,
            });
            defer result.deinit();
            const found = try arena.alloc(Found, result.found.len);
            for (result.found, found) |contact, *entry| {
                entry.* = .{
                    .id = contact.id,
                    .title = contact.title,
                    .pid = contact.pid,
                    .started_ms = contact.started_ms,
                    .host = contact.host,
                };
            }
            try reply(out, .{
                .found = found,
                .unreadable = result.unreadable,
                .stale = result.stale,
                .skipped = result.skipped,
                .truncated = result.truncated,
            });
        } else if (std.mem.eql(u8, op.op, "offer")) {
            const wire = op.contact orelse {
                try reply(out, .{ .@"error" = "no contact" });
                continue;
            };
            var dir = try std.Io.Dir.cwd().openDir(io, op.dir, .{ .iterate = true });
            defer dir.close(io);
            var offer = intercom.Offer.take(io, dir, wire.id) catch |err| {
                try reply(out, .{ .@"error" = @errorName(err) });
                continue;
            };
            offer.write(io, dir, .{
                .id = wire.id,
                .title = wire.title,
                .folder = wire.folder,
                .mode = wire.mode,
                .state = std.meta.stringToEnum(intercom.State, wire.state) orelse .idle,
                .activity_ms = wire.activity_ms,
                .pid = wire.pid,
                .started_ms = wire.started_ms,
                .host = wire.host,
            }) catch |err| {
                offer.withdraw(io, dir);
                try reply(out, .{ .@"error" = @errorName(err) });
                continue;
            };
            held = offer;
            try reply(out, .{ .ok = true });
        } else if (std.mem.eql(u8, op.op, "withdraw")) {
            var dir = try std.Io.Dir.cwd().openDir(io, op.dir, .{ .iterate = true });
            defer dir.close(io);
            if (held) |*offer| offer.withdraw(io, dir);
            held = null;
            try reply(out, .{ .ok = true });
        } else try reply(out, .{ .@"error" = "unknown op" });
    }
}

fn reply(out: *std.Io.Writer, value: anytype) !void {
    try std.json.Stringify.value(value, .{}, out);
    try out.writeByte('\n');
    try out.flush();
}
