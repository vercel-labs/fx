//! What a reader knows of each chat it found, scan after scan
//! (`tests/tla/intercom/IntercomDiscovery.tla` `Status`). A chat is
//! available while a running fx offers it. When its record could not be
//! read this time it is lost, which says nothing of whether it is open: a
//! permission error or a busy disk is not a closure. It is closed only when
//! the scan read the folder and found its record gone, as its process
//! switched away from it or quit (`withdrawn`), or stale and removed, as its
//! process ended without removing it (`ended`) (ClosedMeansClosed). A scan
//! that stopped at its file limit read only part of the folder, so a chat
//! it did not find there is lost, as the model's records a scan cannot read
//! are. The reader forgets its own chat, which is no peer of its own.
//!
//! Pure: the result depends only on what it knew and the scan it is given.

const std = @import("std");
const contact_mod = @import("contact.zig");

const Allocator = std.mem.Allocator;

pub const Status = enum {
    available,
    lost,
    withdrawn,
    ended,

    pub fn closed(self: Status) bool {
        return self == .withdrawn or self == .ended;
    }
};

/// Which launch of fx offered a chat when the reader last found it.
pub const Launch = struct {
    pid: i32,
    started_ms: i64,
};

pub const Peer = struct {
    /// Owned by the `Peers` that holds it.
    id: []u8,
    status: Status,
    launch: Launch,
};

/// One scan, as `contacts.scan` returns it.
pub const View = struct {
    found: []const contact_mod.Contact,
    unreadable: []const []const u8,
    stale: []const []const u8,
    /// The scan stopped at its file limit, so a record it did not find may
    /// be one it never reached.
    truncated: bool = false,
};

/// The most chats a reader remembers. Past it, the closed ones it found
/// first are forgotten first; a chat that is open or lost stays.
pub const max_peers = 1024;

pub const Peers = struct {
    list: std.ArrayList(Peer) = .empty,

    pub fn deinit(self: *Peers, alloc: Allocator) void {
        for (self.list.items) |peer| alloc.free(peer.id);
        self.list.deinit(alloc);
        self.* = undefined;
    }

    pub fn get(self: *const Peers, id: []const u8) ?Peer {
        for (self.list.items) |peer| if (std.mem.eql(u8, peer.id, id)) return peer;
        return null;
    }

    /// Takes in `view`, the scan of a reader whose own chat is `self_id`.
    /// On an error it knows what it knew before.
    pub fn fold(self: *Peers, alloc: Allocator, view: View, self_id: ?[]const u8) Allocator.Error!void {
        var next: std.ArrayList(Peer) = .empty;
        errdefer {
            for (next.items) |peer| alloc.free(peer.id);
            next.deinit(alloc);
        }
        try next.ensureTotalCapacity(alloc, self.list.items.len + view.found.len);
        for (self.list.items) |peer| {
            if (isSelf(self_id, peer.id)) continue;
            const status: Status = if (foundIn(view.found, peer.id) != null)
                .available
            else if (peer.status.closed())
                peer.status
            else if (listed(view.unreadable, peer.id))
                .lost
            else if (listed(view.stale, peer.id))
                .ended
            else if (view.truncated)
                .lost
            else
                .withdrawn;
            const launch = if (foundIn(view.found, peer.id)) |contact| launchOf(contact) else peer.launch;
            next.appendAssumeCapacity(.{ .id = try alloc.dupe(u8, peer.id), .status = status, .launch = launch });
        }
        for (view.found) |contact| {
            if (isSelf(self_id, contact.id) or known(next.items, contact.id)) continue;
            next.appendAssumeCapacity(.{ .id = try alloc.dupe(u8, contact.id), .status = .available, .launch = launchOf(contact) });
        }
        forgetOldestClosed(alloc, &next);
        for (self.list.items) |peer| alloc.free(peer.id);
        self.list.deinit(alloc);
        self.list = next;
    }
};

fn forgetOldestClosed(alloc: Allocator, list: *std.ArrayList(Peer)) void {
    var index: usize = 0;
    while (list.items.len > max_peers and index < list.items.len) {
        if (!list.items[index].status.closed()) {
            index += 1;
            continue;
        }
        alloc.free(list.items[index].id);
        _ = list.orderedRemove(index);
    }
}

fn launchOf(contact: contact_mod.Contact) Launch {
    return .{ .pid = contact.pid, .started_ms = contact.started_ms };
}

fn isSelf(self_id: ?[]const u8, id: []const u8) bool {
    const own = self_id orelse return false;
    return std.mem.eql(u8, own, id);
}

fn foundIn(found: []const contact_mod.Contact, id: []const u8) ?contact_mod.Contact {
    for (found) |contact| if (std.mem.eql(u8, contact.id, id)) return contact;
    return null;
}

fn listed(ids: []const []const u8, id: []const u8) bool {
    for (ids) |entry| if (std.mem.eql(u8, entry, id)) return true;
    return false;
}

fn known(peers: []const Peer, id: []const u8) bool {
    for (peers) |peer| if (std.mem.eql(u8, peer.id, id)) return true;
    return false;
}

fn contactFor(id: []const u8, pid: i32) contact_mod.Contact {
    return .{ .id = id, .title = "", .folder = "/w", .mode = "ask", .state = .idle, .activity_ms = 0, .pid = pid, .started_ms = 1, .host = "h" };
}

fn expectStatus(peers: *const Peers, id: []const u8, status: ?Status) !void {
    const found = peers.get(id);
    if (status) |want| {
        try std.testing.expect(found != null);
        try std.testing.expectEqual(want, found.?.status);
    } else try std.testing.expect(found == null);
}

test "a chat is available while offered, lost while unreadable, and closed only when gone or stale" {
    const alloc = std.testing.allocator;
    var peers: Peers = .{};
    defer peers.deinit(alloc);
    const a = contactFor("aaa", 10);
    const b = contactFor("bbb", 11);
    try peers.fold(alloc, .{ .found = &.{ a, b }, .unreadable = &.{}, .stale = &.{} }, "self");
    try expectStatus(&peers, "aaa", .available);
    try expectStatus(&peers, "bbb", .available);

    // A record the scan could not read says nothing of the chat.
    try peers.fold(alloc, .{ .found = &.{b}, .unreadable = &.{"aaa"}, .stale = &.{} }, "self");
    try expectStatus(&peers, "aaa", .lost);
    // Read again: still open.
    try peers.fold(alloc, .{ .found = &.{ a, b }, .unreadable = &.{}, .stale = &.{} }, "self");
    try expectStatus(&peers, "aaa", .available);

    // Its process switched away or quit, or ended without removing it.
    try peers.fold(alloc, .{ .found = &.{}, .unreadable = &.{}, .stale = &.{"bbb"} }, "self");
    try expectStatus(&peers, "aaa", .withdrawn);
    try expectStatus(&peers, "bbb", .ended);
    // A closed chat stays closed, also when a later scan cannot read a
    // record by its name, until a process offers it again.
    try peers.fold(alloc, .{ .found = &.{}, .unreadable = &.{"aaa"}, .stale = &.{} }, "self");
    try expectStatus(&peers, "aaa", .withdrawn);
    const moved = contactFor("aaa", 99);
    try peers.fold(alloc, .{ .found = &.{moved}, .unreadable = &.{}, .stale = &.{} }, "self");
    try expectStatus(&peers, "aaa", .available);
    try std.testing.expectEqual(@as(i32, 99), peers.get("aaa").?.launch.pid);
}

test "a truncated scan closes no chat it did not find, and still closes the ones it found stale" {
    const alloc = std.testing.allocator;
    var peers: Peers = .{};
    defer peers.deinit(alloc);
    try peers.fold(alloc, .{ .found = &.{ contactFor("aaa", 1), contactFor("bbb", 2) }, .unreadable = &.{}, .stale = &.{} }, null);
    try peers.fold(alloc, .{ .found = &.{}, .unreadable = &.{}, .stale = &.{"bbb"}, .truncated = true }, null);
    try expectStatus(&peers, "aaa", .lost);
    try expectStatus(&peers, "bbb", .ended);
}

test "a reader forgets its own chat, also one it found before it switched to it" {
    const alloc = std.testing.allocator;
    var peers: Peers = .{};
    defer peers.deinit(alloc);
    try peers.fold(alloc, .{ .found = &.{ contactFor("aaa", 1), contactFor("own", 2) }, .unreadable = &.{}, .stale = &.{} }, "own");
    try expectStatus(&peers, "own", null);
    try expectStatus(&peers, "aaa", .available);
    // It resumed aaa: aaa is its own now, neither available nor closed.
    try peers.fold(alloc, .{ .found = &.{}, .unreadable = &.{}, .stale = &.{} }, "aaa");
    try expectStatus(&peers, "aaa", null);
}

test "past max_peers a reader forgets closed chats first, never open ones" {
    const alloc = std.testing.allocator;
    var peers: Peers = .{};
    defer peers.deinit(alloc);
    var names: [max_peers + 2][8]u8 = undefined;
    var found: [max_peers + 2]contact_mod.Contact = undefined;
    for (&names, &found, 0..) |*name, *contact, index| {
        _ = std.mem.print(name, "c{d:0>7}", .{index}) catch unreachable;
        contact.* = contactFor(name, 1);
    }
    try peers.fold(alloc, .{ .found = found[0..2], .unreadable = &.{}, .stale = &.{} }, null);
    try peers.fold(alloc, .{ .found = &.{}, .unreadable = &.{}, .stale = &.{} }, null);
    try peers.fold(alloc, .{ .found = found[2..], .unreadable = &.{}, .stale = &.{} }, null);
    try std.testing.expectEqual(@as(usize, max_peers), peers.list.items.len);
    try expectStatus(&peers, &names[0], null);
    try expectStatus(&peers, &names[1], null);
    try expectStatus(&peers, &names[max_peers + 1], .available);
}

test "fold keeps what it knew when it runs out of memory" {
    const alloc = std.testing.allocator;
    var peers: Peers = .{};
    defer peers.deinit(alloc);
    try peers.fold(alloc, .{ .found = &.{contactFor("aaa", 1)}, .unreadable = &.{}, .stale = &.{} }, null);
    var failing = std.testing.FailingAllocator.init(alloc, .{ .fail_index = 1 });
    try std.testing.expectError(error.OutOfMemory, peers.fold(failing.allocator(), .{ .found = &.{contactFor("bbb", 2)}, .unreadable = &.{}, .stale = &.{} }, null));
    try expectStatus(&peers, "aaa", .available);
    try expectStatus(&peers, "bbb", null);
}
