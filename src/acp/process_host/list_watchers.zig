//! The connections of one `fx acp` process that get a hint when a list of sessions
//! changes: each one listed `sh.fx/listChanges` and called `session/list`, for one
//! folder or for every folder (`src/protocol/spec/sh-fx.md` "List changes"). A turn
//! of any connection sends the hint after it saves the change, so a `session/list`
//! the hint starts returns it (`tests/tla/acp/AcpSessionState.tla` ListFresh).

const std = @import("std");
const io_mod = @import("../../core/shared/io.zig");
const debug_trace = @import("../../core/shared/debug_trace.zig");
const connection = @import("../../protocol/libfx/connection.zig");
const frame_writer = @import("../../protocol/libfx/writer.zig");
const sh_fx = @import("../../protocol/fx/sh_fx.zig");

const Allocator = std.mem.Allocator;

pub const ListWatchers = struct {
    /// Held around every change and every hint, so a connection that ends waits for a
    /// hint that writes to it, and its writer outlives the write.
    mutex: std.Io.Mutex = .init,
    entries: std.ArrayList(Entry) = .empty,

    const Entry = struct {
        connection_id: connection.ConnectionId,
        writer: *frame_writer.Writer,
        /// It listed every folder.
        all: bool = false,
        /// The folders it listed, normalized as `session/list` normalizes its `cwd`. Owned.
        folders: std.ArrayList([]u8) = .empty,

        fn covers(entry: *const Entry, folder: []const u8) bool {
            if (entry.all) return true;
            for (entry.folders.items) |listed| {
                if (std.mem.eql(u8, listed, folder)) return true;
            }
            return false;
        }

        fn deinit(entry: *Entry, alloc: Allocator) void {
            for (entry.folders.items) |folder| alloc.free(folder);
            entry.folders.deinit(alloc);
        }
    };

    /// Records that `connection_id`, which writes through `writer`, listed `folder`, or every
    /// folder when it is null. The caller calls this before it reads the list, so a change saved
    /// after the read is hinted.
    pub fn watch(
        self: *ListWatchers,
        alloc: Allocator,
        connection_id: connection.ConnectionId,
        writer: *frame_writer.Writer,
        folder: ?[]const u8,
    ) Allocator.Error!void {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        const entry = for (self.entries.items) |*entry| {
            if (connection.sameConnection(entry.connection_id, connection_id)) break entry;
        } else added: {
            try self.entries.append(alloc, .{ .connection_id = connection_id, .writer = writer });
            break :added &self.entries.items[self.entries.items.len - 1];
        };
        const listed = folder orelse {
            entry.all = true;
            return;
        };
        if (entry.covers(listed)) return;
        const owned = try alloc.dupe(u8, listed);
        errdefer alloc.free(owned);
        try entry.folders.append(alloc, owned);
    }

    /// Forgets `connection_id`, whose connection ends. It gets no hint after this returns.
    pub fn forget(self: *ListWatchers, alloc: Allocator, connection_id: connection.ConnectionId) void {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        for (self.entries.items, 0..) |*entry, index| {
            if (!connection.sameConnection(entry.connection_id, connection_id)) continue;
            entry.deinit(alloc);
            _ = self.entries.swapRemove(index);
            return;
        }
    }

    /// Sends `_sh.fx/session/list_changed` for `folder` to each connection that listed it or
    /// every folder. The caller has saved the change. A failed write is traced: the hint is a
    /// hint, and the connection's own reader ends a connection whose client left.
    pub fn hint(self: *ListWatchers, alloc: Allocator, folder: []const u8) void {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (self.entries.items.len == 0) return;
        var params: std.Io.Writer.Allocating = .init(alloc);
        defer params.deinit();
        sh_fx.writeListChangedParams(&params.writer, folder) catch |err| {
            debug_trace.logf("acp", "event=list_hint_not_built err={s}", .{@errorName(err)});
            return;
        };
        for (self.entries.items) |*entry| {
            if (!entry.covers(folder)) continue;
            entry.writer.writeNotification(alloc, sh_fx.method.session_list_changed, params.written()) catch |err| {
                debug_trace.logf("acp", "event=list_hint_dropped err={s}", .{@errorName(err)});
            };
        }
    }

    pub fn deinit(self: *ListWatchers, alloc: Allocator) void {
        for (self.entries.items) |*entry| entry.deinit(alloc);
        self.entries.deinit(alloc);
    }
};

/// Keeps the frames a test writer wrote.
const Wire = struct {
    bytes: std.ArrayList(u8) = .empty,

    fn write(raw: ?*anyopaque, frame: []const u8) anyerror!void {
        const self: *Wire = @ptrCast(@alignCast(raw.?));
        try self.bytes.appendSlice(std.testing.allocator, frame);
    }
};

test "a hint reaches the connections that listed its folder or every folder, until they end" {
    if (comptime !connection.follow_supported) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var wires: [3]Wire = .{ .{}, .{}, .{} };
    defer for (&wires) |*wire| wire.bytes.deinit(alloc);
    var writers: [3]frame_writer.Writer = undefined;
    for (&writers, &wires) |*writer, *wire| writer.* = frame_writer.Writer.initCallback(wire, Wire.write);
    var watchers: ListWatchers = .{};
    defer watchers.deinit(alloc);
    try watchers.watch(alloc, 1, &writers[0], "/work/a");
    try watchers.watch(alloc, 2, &writers[1], null);
    try watchers.watch(alloc, 3, &writers[2], "/work/b");
    watchers.hint(alloc, "/work/a");
    try std.testing.expect(std.mem.find(u8, wires[0].bytes.items, "{\"cwd\":\"/work/a\"}") != null);
    try std.testing.expect(std.mem.find(u8, wires[1].bytes.items, "_sh.fx/session/list_changed") != null);
    try std.testing.expectEqualStrings("", wires[2].bytes.items);
    watchers.forget(alloc, 1);
    const before = wires[0].bytes.items.len;
    watchers.hint(alloc, "/work/a");
    try std.testing.expectEqual(before, wires[0].bytes.items.len);
}
