const std = @import("std");
const testing_allocator = @import("../shared/testing_allocator.zig");
const contracts = @import("contracts.zig");

const Allocator = std.mem.Allocator;

pub const Row = struct {
    session_id: []u8,
    label: []u8,

    fn deinit(self: *Row, alloc: Allocator) void {
        alloc.free(self.label);
        alloc.free(self.session_id);
        self.* = undefined;
    }
};

pub const Snapshot = struct {
    alloc: Allocator,
    rows: []Row,

    pub fn deinit(self: *Snapshot) void {
        for (self.rows) |*row| row.deinit(self.alloc);
        self.alloc.free(self.rows);
        self.* = undefined;
    }
};

pub const Store = struct {
    rows: std.ArrayList(Row) = .empty,

    pub fn deinit(self: *Store, alloc: Allocator) void {
        for (self.rows.items) |*row| row.deinit(alloc);
        self.rows.deinit(alloc);
        self.* = .{};
    }

    pub fn observe(
        self: *Store,
        alloc: Allocator,
        request: contracts.ActionRequest,
        result: contracts.Result,
    ) !void {
        const success = switch (result) {
            .success => |value| value,
            .failure => return,
        };
        switch (success) {
            .list => |value| switch (request) {
                .list => try self.replaceAll(alloc, value.sessions),
                else => unreachable,
            },
            .inspect => |value| try self.upsert(
                alloc,
                value.session,
                value.command orelse value.shell,
            ),
            .start => |value| try self.upsert(alloc, value.session, labelFromRequest(request)),
            .read => |value| try self.upsert(alloc, value.session, null),
            .screen => |value| try self.upsert(alloc, value.session, null),
            .write => |value| try self.upsert(alloc, value.session, null),
            .wait => |value| try self.upsert(alloc, value.session, null),
            .signal => |value| try self.upsert(alloc, value.session, null),
            .close => |value| try self.upsert(alloc, value.session, null),
        }
    }

    pub fn snapshot(self: *const Store, alloc: Allocator) !Snapshot {
        const rows = try alloc.alloc(Row, self.rows.items.len);
        var initialized: usize = 0;
        errdefer {
            for (rows[0..initialized]) |*row| row.deinit(alloc);
            alloc.free(rows);
        }
        for (self.rows.items, rows) |source, *target| {
            const session_id = try alloc.dupe(u8, source.session_id);
            errdefer alloc.free(session_id);
            target.* = .{
                .session_id = session_id,
                .label = try alloc.dupe(u8, source.label),
            };
            initialized += 1;
        }
        return .{ .alloc = alloc, .rows = rows };
    }

    fn replaceAll(
        self: *Store,
        alloc: Allocator,
        sessions: []const contracts.SessionFacts,
    ) !void {
        var replacement: Store = .{};
        errdefer replacement.deinit(alloc);
        for (sessions) |facts| {
            var label: ?[]const u8 = null;
            for (self.rows.items) |row| {
                if (std.mem.eql(u8, row.session_id, facts.session_id)) {
                    label = row.label;
                    break;
                }
            }
            try replacement.upsert(alloc, facts, label);
        }
        var previous = self.*;
        self.* = replacement;
        previous.deinit(alloc);
    }

    fn upsert(
        self: *Store,
        alloc: Allocator,
        facts: contracts.SessionFacts,
        label: ?[]const u8,
    ) !void {
        for (self.rows.items) |*row| {
            if (!std.mem.eql(u8, row.session_id, facts.session_id)) continue;
            if (label) |value| {
                const replacement = try alloc.dupe(u8, value);
                alloc.free(row.label);
                row.label = replacement;
            }
            return;
        }
        const session_id = try alloc.dupe(u8, facts.session_id);
        errdefer alloc.free(session_id);
        const display = label orelse facts.session_id;
        const display_copy = try alloc.dupe(u8, display);
        errdefer alloc.free(display_copy);
        try self.rows.append(alloc, .{
            .session_id = session_id,
            .label = display_copy,
        });
    }
};

fn labelFromRequest(request: contracts.ActionRequest) ?[]const u8 {
    return switch (request) {
        .start => |value| value.command orelse switch (value.shell) {
            .user_login => "interactive shell",
            .executable => |shell| shell.path,
        },
        else => null,
    };
}

fn checkUpsertAllocationFailures(alloc: Allocator) !void {
    var store: Store = .{};
    defer store.deinit(alloc);
    try store.upsert(
        alloc,
        testFacts("terminal-a", .running),
        "display label",
    );
}

test "upsert releases owned row fields on every allocation failure" {
    try std.testing.checkAllAllocationFailures(
        testing_allocator.no_resize,
        checkUpsertAllocationFailures,
        .{},
    );
}

fn testFacts(
    session_id: []const u8,
    lifecycle: contracts.Lifecycle,
) contracts.SessionFacts {
    return .{
        .session_id = session_id,
        .lifecycle = lifecycle,
        .attention = .{},
        .backend = .native,
        .output_cursor = .{ .segment = 1, .offset = 0 },
        .screen_recovery = .{ .unavailable = .missing },
    };
}
