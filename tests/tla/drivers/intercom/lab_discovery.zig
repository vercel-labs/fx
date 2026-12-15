//! Runs Intercom discovery (`src/core/intercom/intercom.zig`) for the walk
//! in discovery.ts. It reads one JSON operation per line on stdin and writes
//! one JSON result per line on stdout, and knows nothing about the model.
//!
//!   {"op":"scan","dir":D,"host":H,"self":ID|null}
//!       one scan of contacts folder D as a reader on host H whose own chat
//!       is ID, folded into what this reader knows; the result lists what
//!       the scan found, could not read, and removed, and the status of
//!       every chat the reader knows
//!   {"op":"forget"}
//!       the reader launched again, so it knows nothing
//!   {"op":"offer","dir":D,"contact":{...}}
//!       offers a chat as an fx would, holding its lock until "withdraw" or
//!       until this process ends; the walk's process of another computer
//!   {"op":"withdraw","dir":D}
//!       withdraws the chat "offer" offered
const std = @import("std");
const intercom = @import("intercom");

const Op = struct {
    op: []const u8,
    dir: []const u8 = "",
    host: []const u8 = "",
    self: ?[]const u8 = null,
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
const Known = struct { id: []const u8, status: []const u8, pid: i32, started_ms: i64 };

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const io = init.io;
    var peers: intercom.Peers = .{};
    defer peers.deinit(gpa);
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
        if (std.mem.eql(u8, op.op, "forget")) {
            peers.deinit(gpa);
            peers = .{};
            try reply(out, .{ .ok = true });
        } else if (std.mem.eql(u8, op.op, "scan")) {
            var dir = std.Io.Dir.cwd().openDir(io, op.dir, .{ .iterate = true }) catch |err| {
                try reply(out, .{ .@"error" = @errorName(err) });
                continue;
            };
            defer dir.close(io);
            var result = try intercom.scan(gpa, io, dir, .{ .self_id = op.self, .host = op.host });
            defer result.deinit();
            try peers.fold(gpa, intercom.view(&result), op.self);
            const found = try arena.alloc(Found, result.found.len);
            for (result.found, found) |contact, *entry| entry.* = .{ .id = contact.id, .title = contact.title, .pid = contact.pid, .started_ms = contact.started_ms, .host = contact.host };
            const known = try arena.alloc(Known, peers.list.items.len);
            for (peers.list.items, known) |peer, *entry| entry.* = .{ .id = peer.id, .status = @tagName(peer.status), .pid = peer.launch.pid, .started_ms = peer.launch.started_ms };
            try reply(out, .{ .found = found, .unreadable = result.unreadable, .stale = result.stale, .skipped = result.skipped, .known = known });
        } else if (std.mem.eql(u8, op.op, "offer")) {
            const wire = op.contact orelse {
                try reply(out, .{ .@"error" = "no contact" });
                continue;
            };
            var dir = try std.Io.Dir.cwd().openDir(io, op.dir, .{});
            defer dir.close(io);
            var offer = intercom.Offer.take(io, dir, wire.id) catch |err| {
                try reply(out, .{ .@"error" = @errorName(err) });
                continue;
            };
            offer.write(gpa, io, dir, .{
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
                offer.withdraw(gpa, io, dir);
                try reply(out, .{ .@"error" = @errorName(err) });
                continue;
            };
            held = offer;
            try reply(out, .{ .ok = true });
        } else if (std.mem.eql(u8, op.op, "withdraw")) {
            var dir = try std.Io.Dir.cwd().openDir(io, op.dir, .{});
            defer dir.close(io);
            if (held) |*offer| offer.withdraw(gpa, io, dir);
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
