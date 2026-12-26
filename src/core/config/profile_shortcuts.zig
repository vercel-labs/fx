//! Reads only the profile's top-level `shortcuts` object, for the turn-end
//! reload. It opens the profile through the same store the settings load uses,
//! and never reads the rest of the configuration. `stampOf` is one stat, so a
//! turn that left the profile alone costs no read.

const std = @import("std");
const io_mod = @import("../shared/io.zig");
const json_depth = @import("../shared/json_depth.zig");
const settings_store = @import("settings_store.zig");
const shortcut_rules = @import("../shortcuts/shortcuts.zig");
const builtin_commands = @import("../../builtins/commands.zig");

/// The identity of the profile's settings file. Atomic saves replace the
/// inode; an in-place edit changes the size or the times.
pub const Stamp = struct {
    inode: std.Io.File.INode,
    size: u64,
    mtime: std.Io.Timestamp,
    ctime: std.Io.Timestamp,
};

/// Why a readable profile gave no valid map. The chord and the reason are copied
/// out of the parsed JSON and sanitized to printable ASCII, so they are safe to show.
pub const Invalid = struct {
    chord_bytes: [shortcut_rules.max_key_bytes]u8 = undefined,
    chord_len: u8 = 0,
    reason_bytes: [shortcut_rules.max_reason_bytes]u8 = undefined,
    reason_len: u16 = 0,

    /// The failing chord as written in the profile; empty when none is known.
    pub fn chord(self: *const Invalid) []const u8 {
        return self.chord_bytes[0..self.chord_len];
    }

    /// Why the chord is rejected, in words; empty when the parser gave no reason.
    pub fn reason(self: *const Invalid) []const u8 {
        return self.reason_bytes[0..self.reason_len];
    }
};

pub const Load = union(enum) {
    /// The profile sets no `shortcuts` key, or has no settings file.
    absent,
    /// `out` was updated in place with the profile's valid shortcut map.
    loaded,
    /// The file exists but cannot give a valid map: `out` is unchanged.
    invalid: Invalid,
};

/// The profile's problem, copied out of the parsed JSON so it outlives the parse.
pub fn invalidFor(problem: shortcut_rules.Problem) Invalid {
    var invalid: Invalid = .{};
    invalid.chord_len = @intCast(copyPrintable(&invalid.chord_bytes, problem.chord));
    var reason_buffer: [shortcut_rules.max_reason_bytes]u8 = undefined;
    const why = shortcut_rules.problemReason(problem, &reason_buffer) orelse "";
    invalid.reason_len = @intCast(copyPrintable(&invalid.reason_bytes, why));
    return invalid;
}

/// Copies as much of `text` as fits, each byte printable ASCII or `?`.
fn copyPrintable(dest: []u8, text: []const u8) usize {
    const len = @min(text.len, dest.len);
    for (text[0..len], 0..) |byte, index| {
        dest[index] = if (byte >= 0x20 and byte < 0x7f) byte else '?';
    }
    return len;
}

/// The stamp of the settings file, or null when the profile has none. An error
/// means the profile could not be inspected, so the caller keeps its last map.
pub fn stampOf(alloc: std.mem.Allocator, home_dir: []const u8) !?Stamp {
    var store = try settings_store.Store.initFromHome(alloc, home_dir, .read_only);
    defer store.deinit(alloc);
    const home = store.durable_home orelse return null;
    const stat = home.dir.statFile(io_mod.getIo(), "settings.json", .{}) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    return .{ .inode = stat.inode, .size = stat.size, .mtime = stat.mtime, .ctime = stat.ctime };
}

/// Parses only the `shortcuts` key into `out` in place. An I/O error is
/// returned; a readable file whose content is malformed, oversized, or not a
/// valid map returns `.invalid` and leaves `out` unchanged.
pub fn readInto(alloc: std.mem.Allocator, home_dir: []const u8, out: *shortcut_rules.Map) !Load {
    var store = try settings_store.Store.initFromHome(alloc, home_dir, .read_only);
    defer store.deinit(alloc);
    var primary = try store.loadPrimary(alloc);
    defer primary.deinit(alloc);
    const bytes = switch (primary) {
        .absent => return .absent,
        .invalid, .oversized => return .{ .invalid = .{} },
        .valid => |text| text,
    };
    if (json_depth.exceeds(bytes)) return .{ .invalid = .{} };
    var parsed = std.json.parseFromSlice(std.json.Value, alloc, bytes, .{}) catch return .{ .invalid = .{} };
    defer parsed.deinit();
    if (parsed.value != .object) return .{ .invalid = .{} };
    const value = parsed.value.object.get("shortcuts") orelse return .absent;
    var problem: shortcut_rules.Problem = .{};
    shortcut_rules.parseJsonObjectCheckedInto(value, &problem, builtin_commands.shortcutMayBind, out) catch return .{ .invalid = invalidFor(problem) };
    return .loaded;
}

fn writeProfile(dir: std.Io.Dir, sub_path: []const u8, text: []const u8) !void {
    var file = try dir.createFile(io_mod.getIo(), sub_path, .{ .truncate = true });
    defer file.close(io_mod.getIo());
    try file.writeStreamingAll(io_mod.getIo(), text);
}

fn tempHome(tmp: *std.testing.TmpDir) ![]u8 {
    try tmp.dir.createDirPath(io_mod.getIo(), "home/.fx");
    return io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, "home");
}

test "profile shortcuts are absent without a settings file or key" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try tempHome(&tmp);
    defer std.testing.allocator.free(home);

    var map: shortcut_rules.Map = .{};
    try std.testing.expectEqual(@as(?Stamp, null), try stampOf(std.testing.allocator, home));
    try std.testing.expectEqual(std.meta.Tag(Load).absent, std.meta.activeTag(try readInto(std.testing.allocator, home, &map)));

    try writeProfile(tmp.dir, "home/.fx/settings.json", "{\"theme\":\"dark\"}");
    try std.testing.expectEqual(std.meta.Tag(Load).absent, std.meta.activeTag(try readInto(std.testing.allocator, home, &map)));
}

test "profile shortcuts load the valid map and report malformed content as invalid" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try tempHome(&tmp);
    defer std.testing.allocator.free(home);

    var map: shortcut_rules.Map = .{};
    try writeProfile(tmp.dir, "home/.fx/settings.json",
        \\{"shortcuts":{"ctrl+1":"/model"}}
    );
    const loaded = try readInto(std.testing.allocator, home, &map);
    try std.testing.expectEqual(std.meta.Tag(Load).loaded, std.meta.activeTag(loaded));
    try std.testing.expect(map.find(shortcut_rules.Chord.parse("ctrl+1").?) != null);
    try std.testing.expect(map.find(shortcut_rules.Chord.parse("alt+m").?) == null);

    try writeProfile(tmp.dir, "home/.fx/settings.json", "{\"shortcuts\":");
    const malformed = try readInto(std.testing.allocator, home, &map);
    try std.testing.expectEqual(std.meta.Tag(Load).invalid, std.meta.activeTag(malformed));
    try std.testing.expectEqualStrings("", malformed.invalid.chord());
    try std.testing.expect(map.find(shortcut_rules.Chord.parse("ctrl+1").?) != null);

    try writeProfile(tmp.dir, "home/.fx/settings.json",
        \\{"shortcuts":{"ctrl+not-a-key":"/model"}}
    );
    const bad_chord = try readInto(std.testing.allocator, home, &map);
    try std.testing.expectEqual(std.meta.Tag(Load).invalid, std.meta.activeTag(bad_chord));
    try std.testing.expectEqualStrings("ctrl+not-a-key", bad_chord.invalid.chord());
    try std.testing.expect(map.find(shortcut_rules.Chord.parse("ctrl+1").?) != null);
}

test "profile stamp changes on atomic replace and on a resized edit" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try tempHome(&tmp);
    defer std.testing.allocator.free(home);

    try writeProfile(tmp.dir, "home/.fx/settings.json", "{}");
    const first = (try stampOf(std.testing.allocator, home)).?;

    try writeProfile(tmp.dir, "home/.fx/settings-next.json", "{\"shortcuts\":{}}");
    try tmp.dir.rename("home/.fx/settings-next.json", tmp.dir, "home/.fx/settings.json", io_mod.getIo());
    const replaced = (try stampOf(std.testing.allocator, home)).?;
    try std.testing.expect(replaced.inode != first.inode);

    try writeProfile(tmp.dir, "home/.fx/settings.json", "{\"shortcuts\":{\"alt+m\":\"/model\"}}");
    const edited = (try stampOf(std.testing.allocator, home)).?;
    try std.testing.expect(edited.size != replaced.size);
}

test "profile shortcuts name a refused command and keep the last map" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try tempHome(&tmp);
    defer std.testing.allocator.free(home);

    var map: shortcut_rules.Map = .{};
    try writeProfile(tmp.dir, "home/.fx/settings.json",
        \\{"shortcuts":{"ctrl+u":"/permissions ask"}}
    );
    const loaded = try readInto(std.testing.allocator, home, &map);
    try std.testing.expectEqual(std.meta.Tag(Load).invalid, std.meta.activeTag(loaded));
    try std.testing.expectEqualStrings("ctrl+u", loaded.invalid.chord());
    try std.testing.expectEqualStrings("/permissions ask is not available from shortcuts", loaded.invalid.reason());
}
