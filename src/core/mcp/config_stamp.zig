//! The stamp of what decides the MCP servers fx runs in a workspace: the profile's `mcp.json`, the project's
//! `.fx/mcp.json`, the project servers the user approved or rejected, and the installed mods. A load takes it part by
//! part, of the bytes it read (`builtins/mcp.zig` `loadNativeConfigsStamped`), and a check takes it of the files as
//! they are now (`builtins/mcp.zig` `configStamp`). The two are equal exactly when the load read what the files hold
//! now, so a host keeps the stamp of the bytes it was loaded from, never of a later read: a change after the load
//! read a file, such as a server another session removed while the load waited on a mod pin, reads as a change at
//! the next check (`tests/tla/mcp_host/ConfigEdit.tla` `HostCurrent`). Only hashing: the callers read the files.

const std = @import("std");

/// Each input's hash, or null for one fx does not read: the profile, the choices, and the mods without a home
/// folder, and the mods in libfx or with `experimental.mods` off.
pub const Parts = struct {
    profile: ?u64 = null,
    project: ?u64 = null,
    choices: ?u64 = null,
    mods: ?u64 = null,

    pub fn final(p: Parts) u64 {
        var h: std.hash.Wyhash = .init(0);
        for ([_]?u64{ p.profile, p.project, p.choices, p.mods }) |part| {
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
pub fn choices(enable_all: bool, approved: []const []const u8, rejected: []const []const u8) u64 {
    var h: std.hash.Wyhash = .init(0);
    h.update(&.{ 1, @intFromBool(enable_all) });
    for ([_][]const []const u8{ approved, rejected }) |names| {
        h.update(std.mem.asBytes(&names.len));
        for (names) |name| {
            h.update(std.mem.asBytes(&name.len));
            h.update(name);
        }
    }
    return h.final();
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
    try std.testing.expect((Parts{}).final() != (Parts{ .mods = 0 }).final());
    try std.testing.expect(choices(false, &.{"a"}, &.{}) != choices(false, &.{}, &.{"a"}));
    try std.testing.expect(choices(true, &.{}, &.{}) != choices(false, &.{}, &.{}));
}
