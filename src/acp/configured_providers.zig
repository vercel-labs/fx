//! A connection's configured providers, read from its settings at `initialize`.
//! The connection, each session bound to one of them, and each turn of such a
//! session hold the list by reference, and the last holder frees it, so a
//! connection that ends or initializes again never frees what a session or a
//! turn still reads. A list never changes once made: a session that changes
//! its provider takes another connection's list in place of its own.

const std = @import("std");
const Allocator = std.mem.Allocator;
const configured_provider = @import("../libfx/model/model.zig").configured_provider;
const provider_set = @import("../core/gateway/provider_set.zig");

pub const List = struct {
    alloc: Allocator,
    registry: configured_provider.Registry,
    holders: std.atomic.Value(u32) = .init(1),

    /// A list with one holder, the caller, that takes `registry`. On failure
    /// the caller keeps `registry`.
    pub fn create(alloc: Allocator, registry: configured_provider.Registry) Allocator.Error!*List {
        const list = try alloc.create(List);
        list.* = .{ .alloc = alloc, .registry = registry };
        return list;
    }

    pub fn hold(self: *List) *List {
        _ = self.holders.fetchAdd(1, .monotonic);
        return self;
    }

    pub fn drop(self: *List) void {
        if (self.holders.fetchSub(1, .acq_rel) != 1) return;
        self.registry.deinit(self.alloc);
        self.alloc.destroy(self);
    }
};

pub fn holdOrNull(list: ?*List) ?*List {
    return if (list) |held| held.hold() else null;
}

pub fn dropOrNull(list: ?*List) void {
    if (list) |held| held.drop();
}

/// The providers of `list`, borrowed for as long as the caller holds it; none
/// without a list.
pub fn registryOf(list: ?*const List) configured_provider.Registry {
    const held = list orelse return .{};
    return .{ .definitions = held.registry.definitions };
}

/// `host_set` with the providers of `list`, borrowed as `registryOf` says.
pub fn setWith(host_set: provider_set.Set, list: ?*const List) provider_set.Set {
    var set = host_set;
    set.definitions = registryOf(list).definitions;
    return set;
}

test "a list outlives the holder that made it while another holds it" {
    const alloc = std.testing.allocator;
    const parsed = try configured_provider.Registry.parse_json(alloc,
        \\{"local":{"protocol":"openai-chat-completions","base_url":"http://localhost:11434/v1/","auth":{"type":"none"}}}
    );
    const list = try List.create(alloc, parsed);
    const session_hold = list.hold();
    list.drop();
    try std.testing.expect(registryOf(session_hold).get("local") != null);
    session_hold.drop();
    try std.testing.expectEqual(@as(usize, 0), registryOf(null).definitions.len);
}
