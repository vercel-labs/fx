//! Pins the rule that a repository's or a mod's agent profile cannot set the
//! permission mode: parsing keeps no mode from it, records the key as ignored
//! with the reason `/trace` names (`profile_key_ignored ... reason=<tag>`),
//! and an agent in that profile runs under its parent's mode. The user's own
//! profile sets the mode. The rule moves into libfx with `parse` (plan row
//! L18e, ruling E2); these pins stay byte-equal across that move.

const std = @import("std");
const profiles = @import("../../libfx/profiles/profiles.zig");
const types = @import("shared").types;

const testing = std.testing;

const modes = [_][]const u8{ "ask", "auto", "full-access", "yolo", "not-a-mode" };
const parents = [_]types.PermissionMode{ .ask, .auto, .yolo };

fn settingsWithMode(arena: std.mem.Allocator, mode: []const u8) ![]const u8 {
    return arena.print("{{\"description\": \"Pinned\", \"permission_mode\": \"{s}\"}}", .{mode});
}

fn expectRefused(source: profiles.Source, reason_tag: []const u8) !void {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for (modes) |mode| {
        var failure: ?[]const u8 = null;
        const profile = try profiles.parse(arena, "pinned", source, try settingsWithMode(arena, mode), "", &failure);
        try testing.expect(failure == null);
        try testing.expect(profile.permission_mode == null);
        try testing.expectEqual(@as(usize, 1), profile.ignored.len);
        try testing.expectEqualStrings("permission_mode", profile.ignored[0].key);
        try testing.expectEqualStrings(reason_tag, @tagName(profile.ignored[0].reason));
        for (parents) |parent| try testing.expectEqual(parent, profiles.permissionMode(&profile, parent));
    }
}

test "a repository's profile cannot set the permission mode, whatever mode it names" {
    try expectRefused(.project, "project_cannot_set_permissions");
}

test "a mod's profile cannot set the permission mode, whatever mode it names" {
    try expectRefused(.mod, "mod_cannot_set_permissions");
}

test "the user's own profile sets the permission mode it names, and refuses one it does not know" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for (modes[0..4]) |mode| {
        var failure: ?[]const u8 = null;
        const profile = try profiles.parse(arena, "pinned", .home, try settingsWithMode(arena, mode), "", &failure);
        try testing.expectEqual(@as(usize, 0), profile.ignored.len);
        try testing.expectEqual(types.PermissionMode.parse(mode).?, profiles.permissionMode(&profile, .ask));
    }
    var failure: ?[]const u8 = null;
    try testing.expectError(error.InvalidProfile, profiles.parse(arena, "pinned", .home, try settingsWithMode(arena, "not-a-mode"), "", &failure));
    try testing.expectEqualStrings("profile 'pinned': unknown permission_mode 'not-a-mode'", failure.?);
}
