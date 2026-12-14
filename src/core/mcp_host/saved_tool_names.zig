//! The names of an MCP server's tools from the last list fx got from it, kept
//! on disk so the next launch's toolbox menu names them before the server
//! runs. One file for each launch config, private to the user:
//! `<fx folder>/mcp-tools/<sha256>.json`. Only names are kept: a call or a
//! search still starts the server and reads its own list.

const std = @import("std");
const io_mod = @import("../shared/io.zig");
const json_decode = @import("../shared/json_decode.zig");
const text_utils = @import("../shared/text_utils.zig");
const share_key = @import("share_key.zig");

const Allocator = std.mem.Allocator;
const Sha256 = std.crypto.hash.sha2.Sha256;

/// A file larger than this is neither read nor written.
const max_file_bytes: usize = 1024 * 1024;
const max_names: usize = 4096;
/// The longest tool name fx reads from a server (`tools_feature.Limits`).
const max_name_bytes: usize = 256;
const format_version: u32 = 1;

pub const ReadError = error{InvalidNames};

/// Which file holds a server's names: 64 lowercase hex digits.
pub const Key = [Sha256.digest_length * 2]u8;

const StoredFile = struct {
    version: u32,
    names: []const []const u8,
};

/// The key of the server that `launch` starts, listing its tools for `scope`:
/// its launch config, as `share_key` hashes it, and what its tools can depend
/// on beyond it: the folder a server that runs a process runs in, or the
/// workspace whose own login an HTTP server uses. Null is none.
pub fn keyOf(launch: share_key.Key, scope: ?[]const u8) Key {
    var hasher = Sha256.init(.{});
    hasher.update("fx mcp tool names\x00");
    hasher.update(&launch);
    if (scope) |text| {
        hasher.update(&.{1});
        hasher.update(text);
    } else hasher.update(&.{0});
    return std.fmt.bytesToHex(hasher.finalResult(), .lower);
}

/// Whether fx keeps `name`: a name a server can send, that the screen and the
/// prompt can show as it is.
fn keeps(name: []const u8) bool {
    if (name.len == 0 or name.len > max_name_bytes) return false;
    if (std.mem.findAny(u8, name, "\"\\") != null) return false;
    return text_utils.isTerminalSafe(name);
}

/// The bytes of a file that holds `names`, owned by the caller. A name fx
/// does not keep is left out, and names past the limit are dropped.
pub fn encodeAlloc(alloc: Allocator, names: []const []const u8) Allocator.Error![]u8 {
    var kept: std.ArrayList([]const u8) = .empty;
    defer kept.deinit(alloc);
    var bytes: usize = 0;
    for (names) |name| {
        if (!keeps(name)) continue;
        if (kept.items.len == max_names or bytes + name.len + 3 > max_file_bytes / 2) break;
        try kept.append(alloc, name);
        bytes += name.len + 3;
    }
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    std.json.Stringify.value(StoredFile{ .version = format_version, .names = kept.items }, .{}, &out.writer) catch return error.OutOfMemory;
    return out.toOwnedSlice();
}

/// The names a file that `encodeAlloc` wrote holds, each and the slice owned
/// by `alloc`. Bytes that are not such a file are refused whole.
pub fn decode(alloc: Allocator, bytes: []const u8) (Allocator.Error || ReadError)![][]u8 {
    if (bytes.len > max_file_bytes) return error.InvalidNames;
    var parsed = json_decode.text_only.parseFromSlice(StoredFile, alloc, bytes, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidNames,
    };
    defer parsed.deinit();
    const file = parsed.value;
    if (file.version != format_version or file.names.len > max_names) return error.InvalidNames;
    for (file.names) |name| if (!keeps(name)) return error.InvalidNames;
    const out = try alloc.alloc([]u8, file.names.len);
    var copied: usize = 0;
    errdefer {
        for (out[0..copied]) |name| alloc.free(name);
        alloc.free(out);
    }
    for (file.names, out) |name, *copy| {
        copy.* = try alloc.dupe(u8, name);
        copied += 1;
    }
    return out;
}

/// Removes the names kept in the absolute folder `dir` for `key`, if any.
pub fn remove(dir: []const u8, key: Key) !void {
    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path = try filePath(&buf, dir, key);
    std.Io.Dir.deleteFileAbsolute(io_mod.getIo(), path) catch |err| switch (err) {
        error.FileNotFound => {},
        else => return err,
    };
}

pub fn freeNames(alloc: Allocator, names: []const []u8) void {
    for (names) |name| alloc.free(name);
    alloc.free(names);
}

fn filePath(buf: []u8, dir: []const u8, key: Key) error{NameTooLong}![]const u8 {
    return std.mem.print(buf, "{s}/{s}.json", .{ dir, key }) catch error.NameTooLong;
}

/// The names kept in the absolute folder `dir` for `key`, or null when none
/// are. A file that is not a private regular file of this user's, that is too
/// large, or that holds no names fx keeps, is refused. The caller owns the
/// names (`freeNames`).
pub fn read(alloc: Allocator, dir: []const u8, key: Key) !?[][]u8 {
    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path = try filePath(&buf, dir, key);
    const io = io_mod.getIo();
    var file = std.Io.Dir.openFileAbsolute(io, path, .{ .follow_symlinks = false, .allow_directory = false }) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    defer file.close(io);
    const stat = try file.stat(io);
    if (stat.kind != .file or stat.nlink != 1 or (stat.permissions.toMode() & 0o077) != 0 or stat.size > max_file_bytes) return error.InvalidNames;
    const bytes = try io_mod.readFileToEnd(alloc, &file, max_file_bytes);
    defer alloc.free(bytes);
    return try decode(alloc, bytes);
}

/// Replaces the names kept in the absolute folder `dir` for `key` with
/// `names`, in a private folder. It renames a synced file into place, so a
/// crash leaves the old names or the new ones, never part of them
/// (`RULES.md` R3.4).
pub fn write(alloc: Allocator, dir: []const u8, key: Key, names: []const []const u8) !void {
    const bytes = try encodeAlloc(alloc, names);
    defer alloc.free(bytes);
    const io = io_mod.getIo();
    try io_mod.makeDirRecursive(dir);
    // `.iterate` matters on Linux: without it the descriptor is O_PATH and
    // the directory fsync inside durableReplaceVerified fails with EBADF.
    var folder = try std.Io.Dir.openDirAbsolute(io, dir, .{ .follow_symlinks = false, .iterate = true });
    defer folder.close(io);
    try folder.setPermissions(io, .fromMode(0o700));
    var name_buf: [@typeInfo(Key).array.len + ".json".len]u8 = undefined;
    const name = std.mem.print(&name_buf, "{s}.json", .{key}) catch unreachable;
    var verified: io_mod.VerifiedDir = .{ .dir = folder };
    try io_mod.durableReplaceVerified(alloc, &verified, name, bytes);
}

const testing = std.testing;

test "the key of a server's names changes with its launch config and its folder" {
    const a: share_key.Key = @splat('a');
    const b: share_key.Key = @splat('b');
    try testing.expectEqualStrings(&keyOf(a, "/w"), &keyOf(a, "/w"));
    try testing.expect(!std.mem.eql(u8, &keyOf(a, "/w"), &keyOf(b, "/w")));
    try testing.expect(!std.mem.eql(u8, &keyOf(a, "/w"), &keyOf(a, "/v")));
    try testing.expect(!std.mem.eql(u8, &keyOf(a, "/w"), &keyOf(a, null)));
    try testing.expect(!std.mem.eql(u8, &keyOf(a, ""), &keyOf(a, null)));
}

test "kept names read back, and a name fx does not keep is left out" {
    const alloc = testing.allocator;
    const bytes = try encodeAlloc(alloc, &.{ "echo", "", "bad\x1bname", "quote\"d", "search_docs" });
    defer alloc.free(bytes);
    const names = try decode(alloc, bytes);
    defer freeNames(alloc, names);
    try testing.expectEqual(@as(usize, 2), names.len);
    try testing.expectEqualStrings("echo", names[0]);
    try testing.expectEqualStrings("search_docs", names[1]);
}

test "a file that is not one fx wrote is refused whole" {
    const alloc = testing.allocator;
    for ([_][]const u8{
        "",
        "{}",
        "{\"version\":2,\"names\":[]}",
        "{\"version\":1,\"names\":[\"\"]}",
        "{\"version\":1,\"names\":[\"a\\u001bb\"]}",
        "{\"version\":1,\"names\":[1]}",
        "{\"version\":1,\"names\":[],\"extra\":1}",
        "{\"version\":1,\"names\":[\"a\"]",
    }) |bytes| try testing.expectError(error.InvalidNames, decode(alloc, bytes));
    var long: [max_name_bytes + 1]u8 = @splat('x');
    const too_long = try alloc.print("{{\"version\":1,\"names\":[\"{s}\"]}}", .{&long});
    defer alloc.free(too_long);
    try testing.expectError(error.InvalidNames, decode(alloc, too_long));
}

test "written names are private and read back, and a file others can read is refused" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const dir = try std.Io.Dir.path.join(alloc, &.{ root, "mcp-tools" });
    defer alloc.free(dir);
    const key = keyOf(@splat('k'), "/w");

    try testing.expect((try read(alloc, dir, key)) == null);
    try write(alloc, dir, key, &.{ "echo", "search" });
    const names = (try read(alloc, dir, key)).?;
    defer freeNames(alloc, names);
    try testing.expectEqual(@as(usize, 2), names.len);
    try testing.expectEqualStrings("search", names[1]);
    try remove(dir, key);
    try testing.expect((try read(alloc, dir, key)) == null);
    try remove(dir, key);
    try write(alloc, dir, key, &.{ "echo", "search" });

    const io = io_mod.getIo();
    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    var file = try std.Io.Dir.openFileAbsolute(io, try filePath(&buf, dir, key), .{});
    try testing.expectEqual(@as(u32, 0), (try file.stat(io)).permissions.toMode() & 0o077);
    try file.setPermissions(io, .fromMode(0o644));
    file.close(io);
    try testing.expectError(error.InvalidNames, read(alloc, dir, key));
}

const fuzz_buffer_bytes = 4096;

fn fuzzDecode(_: void, smith: *testing.Smith) anyerror!void {
    var buffer: [fuzz_buffer_bytes]u8 = undefined;
    const len: usize = @intCast(smith.slice(&buffer));
    const alloc = testing.allocator;
    const names = decode(alloc, buffer[0..len]) catch |err| switch (err) {
        error.OutOfMemory => return err,
        error.InvalidNames => return,
    };
    defer freeNames(alloc, names);
    try testing.expect(names.len <= max_names);
    for (names) |name| try testing.expect(keeps(name));
    // What reads writes back the same.
    const bytes = try encodeAlloc(alloc, names);
    defer alloc.free(bytes);
    const again = try decode(alloc, bytes);
    defer freeNames(alloc, again);
    try testing.expectEqual(names.len, again.len);
    for (names, again) |x, y| try testing.expectEqualStrings(x, y);
}

test "saved MCP tool names decode or are refused on fuzzed bytes, and what decodes writes back the same" {
    try testing.fuzz({}, fuzzDecode, .{
        .corpus = &(@import("fuzz_seed").slices(.{
            "",
            "{\"version\":1,\"names\":[]}",
            "{\"version\":1,\"names\":[\"echo\",\"search_docs\"]}",
            "{\"version\":1,\"names\":[\"a\\u0000b\"]}",
            "{\"version\":1,\"names\":[\"\\ud800\"]}",
            "{\"version\":2,\"names\":[\"echo\"]}",
        }) ++ @import("fuzz_corpus").mcp_saved_tool_names.*),
    });
}

test "every saved input of the mcp_saved_tool_names fuzz target starts with the length of the bytes it holds" {
    try @import("fuzz_seed").expectSavedSlicesWithin(@import("fuzz_corpus").mcp_saved_tool_names, fuzz_buffer_bytes);
}
