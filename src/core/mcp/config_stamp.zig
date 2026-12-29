//! The stamp of what decides the MCP servers fx runs in a workspace: the profile's `mcp.json`, the project's
//! `.mcp.json`, and the project servers the user approved or rejected. A load takes it part by part, of the bytes it
//! read (`builtins/mcp.zig` `loadNativeConfigsStamped`), and a check takes it of the files as they are now
//! (`builtins/mcp.zig` `configStamp`). The two are equal exactly when the load read what the files hold now, so a host
//! keeps the stamp of the bytes it was loaded from, never of a later read: a change after the load read a file, such as
//! a server another session removed while the reload read the remaining files, reads as a change at the next check
//! (`tests/tla/mcp_host/ConfigEdit.tla` `HostCurrent`). Only hashing: the callers read the files.

const std = @import("std");
const project_config = @import("project_config.zig");

/// Each input's hash, or null for one fx does not read: the profile and the choices without a home folder.
pub const Parts = struct {
    profile: ?u64 = null,
    project: ?u64 = null,
    choices: ?u64 = null,

    pub fn final(p: Parts) u64 {
        var h: std.hash.Wyhash = .init(0);
        for ([_]?u64{ p.profile, p.project, p.choices }) |part| {
            const value = part orelse {
                h.update(&.{0});
                continue;
            };
            h.update(&.{1});
            h.update(std.mem.asBytes(&value));
        }
        return h.final();
    }
};

/// A config file as a read gave it: its bytes, or that it is absent or unreadable. A read error stamps as its
/// name, so a lasting problem changes the stamp once, not at every check.
pub fn file(read: anyerror!?[]const u8) u64 {
    const text = read catch |err| return failure(err);
    var h: std.hash.Wyhash = .init(0);
    const bytes = text orelse {
        h.update(&.{0});
        return h.final();
    };
    h.update(&.{1});
    h.update(bytes);
    return h.final();
}

/// The project servers the user approved or rejected, as a read gave them.
pub noinline fn choices(c: project_config.ProjectMcpChoices) u64 {
    var h: std.hash.Wyhash = .init(0);
    h.update(&.{ 1, @intFromBool(c.enable_all), @intFromBool(c.hashes_present) });
    for ([_][]const []const u8{ c.approved, c.rejected }) |names| {
        h.update(std.mem.asBytes(&names.len));
        for (names) |name| feed(&h, name);
    }
    h.update(std.mem.asBytes(&c.hashes.len));
    var prev: ?project_config.SortPrev = null;
    for (0..c.hashes.len) |_| {
        const e = &c.hashes[project_config.nextSortedKey(c.hashes, &prev)];
        feed(&h, e.name);
        h.update(&e.hash);
    }
    return h.final();
}
noinline fn feed(h: *std.hash.Wyhash, s: []const u8) void {
    h.update(std.mem.asBytes(&s.len));
    h.update(s);
}

/// An input fx could not read, by the error's name.
pub fn failure(err: anyerror) u64 {
    var h: std.hash.Wyhash = .init(0);
    h.update(&.{2});
    h.update(@errorName(err));
    return h.final();
}

test "a stamp tells apart a missing file, an empty one, its bytes, and a read error, and each part by its place" {
    try std.testing.expect(file(null) != file(""));
    try std.testing.expect(file("a") != file("b"));
    try std.testing.expectEqual(file("a"), file("a"));
    try std.testing.expect(file(error.AccessDenied) != file(null));
    try std.testing.expectEqual(file(error.AccessDenied), failure(error.AccessDenied));
    const one = file("x");
    try std.testing.expect((Parts{ .profile = one }).final() != (Parts{ .project = one }).final());
    try std.testing.expect((Parts{}).final() != (Parts{ .choices = 0 }).final());
    try std.testing.expect(choices(.{ .approved = @constCast(&[_][]u8{@constCast("a")}) }) != choices(.{ .rejected = @constCast(&[_][]u8{@constCast("a")}) }));
    try std.testing.expect(choices(.{ .enable_all = true }) != choices(.{}));
    try std.testing.expect(choices(.{ .hashes_present = true }) != choices(.{}));
    const h1: [64]u8 = @splat('1');
    const h2: [64]u8 = @splat('2');
    const ab = [_]project_config.ServerHash{ .{ .name = "a", .hash = h1 }, .{ .name = "b", .hash = h2 } };
    const ba = [_]project_config.ServerHash{ .{ .name = "b", .hash = h2 }, .{ .name = "a", .hash = h1 } };
    try std.testing.expectEqual(choices(.{ .hashes_present = true, .hashes = @constCast(&ab) }), choices(.{ .hashes_present = true, .hashes = @constCast(&ba) }));
}
