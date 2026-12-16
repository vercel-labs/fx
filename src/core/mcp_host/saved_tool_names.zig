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
const tools_feature = @import("../mcp/features/tools.zig");

const Allocator = std.mem.Allocator;
const Sha256 = std.crypto.hash.sha2.Sha256;

/// A file larger than this is neither read nor written.
const max_file_bytes: usize = 1024 * 1024;
const max_names: usize = 4096;
/// The longest tool name fx reads from a server.
const max_name_bytes = (tools_feature.Limits{}).max_name_bytes;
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

/// Removes the names kept in the absolute folder `dir`, as `read` finds it,
/// for `key`, if any.
pub fn remove(dir: []const u8, key: Key) !void {
    var folder = (try io_mod.openVerifiedPrivateProfileLeafIfPresent(dir)) orelse return;
    defer folder.close();
    const name = fileName(key);
    folder.dir.deleteFile(io_mod.getIo(), &name) catch |err| switch (err) {
        error.FileNotFound => {},
        else => return err,
    };
}

pub fn freeNames(alloc: Allocator, names: []const []u8) void {
    for (names) |name| alloc.free(name);
    alloc.free(names);
}

const file_extension = ".json";
const FileName = [@typeInfo(Key).array.len + file_extension.len]u8;

fn fileName(key: Key) FileName {
    var name: FileName = undefined;
    @memcpy(name[0..key.len], &key);
    @memcpy(name[key.len..], file_extension);
    return name;
}

/// The names kept in the absolute folder `dir`, `<fx folder>/mcp-tools`, for
/// `key`, or null when none are. It follows no symlink at the fx folder or
/// below, and never waits on a FIFO or other special file. A file that is not
/// a private regular file of this user's in a private folder, that is too
/// large, or that holds no names fx keeps, is refused. The caller owns the
/// names (`freeNames`).
pub fn read(alloc: Allocator, dir: []const u8, key: Key) !?[][]u8 {
    const io = io_mod.getIo();
    var folder = (try io_mod.openVerifiedPrivateProfileLeafIfPresent(dir)) orelse return null;
    defer folder.close();
    const name = fileName(key);
    var file = io_mod.openExistingReadOnlyRegularFile(folder.dir, &name, .no_follow) catch |err| switch (err) {
        error.FileNotFound => return null,
        error.DurablePathUnsafe => return error.InvalidNames,
        else => return err,
    };
    defer file.close(io);
    const stat = try file.stat(io);
    if (stat.kind != .file or stat.nlink != 1 or (stat.permissions.toMode() & 0o077) != 0 or stat.size > max_file_bytes) return error.InvalidNames;
    const bytes = try io_mod.readFileToEnd(alloc, &file, max_file_bytes);
    defer alloc.free(bytes);
    return try decode(alloc, bytes);
}

/// Replaces the names kept in the absolute folder `dir`, as `read` finds it,
/// for `key` with `names`. The fx folder and `dir` are made private, and
/// neither is followed through a symlink. It renames a synced file into
/// place, so a crash leaves the old names or the new ones, never part of them
/// (`RULES.md` R3.4).
pub fn write(alloc: Allocator, dir: []const u8, key: Key, names: []const []const u8) !void {
    const bytes = try encodeAlloc(alloc, names);
    defer alloc.free(bytes);
    var folder = try io_mod.openOrCreateVerifiedPrivateProfileLeaf(dir);
    defer folder.close();
    const name = fileName(key);
    try io_mod.durableReplaceVerified(alloc, &folder, &name, bytes);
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
    const name = fileName(key);
    const path = try std.Io.Dir.path.join(alloc, &.{ dir, &name });
    defer alloc.free(path);
    var file = try std.Io.Dir.openFileAbsolute(io, path, .{});
    try testing.expectEqual(@as(u32, 0), (try file.stat(io)).permissions.toMode() & 0o077);
    try file.setPermissions(io, .fromMode(0o644));
    file.close(io);
    try testing.expectError(error.InvalidNames, read(alloc, dir, key));
}

/// A temp folder that stands for a home, with the fx folder `fx` in it and
/// the names folder `dir` at `<home>/fx/mcp-tools`.
const TestHome = struct {
    tmp: testing.TmpDir,
    home: []u8,
    dir: []u8,

    fn init(alloc: Allocator) !TestHome {
        var tmp = testing.tmpDir(.{});
        errdefer tmp.cleanup();
        const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
        errdefer alloc.free(home);
        const dir = try std.Io.Dir.path.join(alloc, &.{ home, "fx", "mcp-tools" });
        return .{ .tmp = tmp, .home = home, .dir = dir };
    }

    fn mode(self: *TestHome, sub_path: []const u8) !u32 {
        const stat = try self.tmp.dir.statFile(io_mod.getIo(), sub_path, .{ .follow_symlinks = false });
        return stat.permissions.toMode() & 0o777;
    }

    fn deinit(self: *TestHome, alloc: Allocator) void {
        alloc.free(self.dir);
        alloc.free(self.home);
        self.tmp.cleanup();
    }
};

test "writing saved names makes a fresh fx folder private" {
    const alloc = testing.allocator;
    var home = try TestHome.init(alloc);
    defer home.deinit(alloc);
    try write(alloc, home.dir, keyOf(@splat('k'), null), &.{"echo"});
    try testing.expectEqual(@as(u32, 0o700), try home.mode("fx"));
    try testing.expectEqual(@as(u32, 0o700), try home.mode("fx/mcp-tools"));
}

test "saved names are never read, written, or removed through a symlinked names folder or fx folder" {
    const alloc = testing.allocator;
    var home = try TestHome.init(alloc);
    defer home.deinit(alloc);
    const key = keyOf(@splat('k'), null);
    // Valid names in a private folder elsewhere.
    try write(alloc, home.dir, key, &.{"echo"});
    const io = io_mod.getIo();
    try home.tmp.dir.rename("fx", home.tmp.dir, "elsewhere", io);
    try home.tmp.dir.createDir(io, "fx", .fromMode(0o700));

    home.tmp.dir.symLink(io, "../elsewhere/mcp-tools", "fx/mcp-tools", .{ .is_directory = true }) catch |err| switch (err) {
        error.AccessDenied, error.PermissionDenied => return error.SkipZigTest,
        else => return err,
    };
    try testing.expectError(error.DurablePathUnsafe, read(alloc, home.dir, key));
    try testing.expectError(error.DurablePathUnsafe, write(alloc, home.dir, key, &.{"other"}));
    try testing.expectError(error.DurablePathUnsafe, remove(home.dir, key));

    try home.tmp.dir.deleteFile(io, "fx/mcp-tools");
    try home.tmp.dir.deleteDir(io, "fx");
    try home.tmp.dir.symLink(io, "elsewhere", "fx", .{ .is_directory = true });
    try testing.expectError(error.DurablePathUnsafe, read(alloc, home.dir, key));
    try testing.expectError(error.DurablePathUnsafe, write(alloc, home.dir, key, &.{"other"}));
    try testing.expectError(error.DurablePathUnsafe, remove(home.dir, key));

    // The names elsewhere are as they were.
    const elsewhere = try std.Io.Dir.path.join(alloc, &.{ home.home, "elsewhere", "mcp-tools" });
    defer alloc.free(elsewhere);
    const names = (try read(alloc, elsewhere, key)).?;
    defer freeNames(alloc, names);
    try testing.expectEqualStrings("echo", names[0]);
}

test "names past the count or byte limit are dropped, and what is kept reads back" {
    const alloc = testing.allocator;
    const many = try alloc.alloc([]const u8, max_names + 1);
    defer alloc.free(many);
    for (many) |*name| name.* = "echo";
    const counted = try encodeAlloc(alloc, many);
    defer alloc.free(counted);
    const kept = try decode(alloc, counted);
    defer freeNames(alloc, kept);
    try testing.expectEqual(max_names, kept.len);

    // Each long name costs its bytes and three more, so only so many fit in half the file's limit.
    const long: [max_name_bytes]u8 = @splat('x');
    const fitting = (max_file_bytes / 2) / (long.len + 3);
    const big = try alloc.alloc([]const u8, fitting + 1);
    defer alloc.free(big);
    for (big) |*name| name.* = &long;
    const sized = try encodeAlloc(alloc, big);
    defer alloc.free(sized);
    try testing.expect(sized.len <= max_file_bytes);
    const fit = try decode(alloc, sized);
    defer freeNames(alloc, fit);
    try testing.expectEqual(fitting, fit.len);
}

/// A folder for saved names in a test's own temporary folder, with one file of names for `key`. The caller owns
/// the folder's path and the file's.
fn savedForTest(alloc: Allocator, tmp: *testing.TmpDir, key: Key) !struct { dir: []u8, file: []u8 } {
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const dir = try std.Io.Dir.path.join(alloc, &.{ root, "mcp-tools" });
    errdefer alloc.free(dir);
    try write(alloc, dir, key, &.{"echo"});
    const name = fileName(key);
    return .{ .dir = dir, .file = try std.Io.Dir.path.join(alloc, &.{ dir, &name }) };
}

test "a symlink or a hardlink in a saved file's place is refused, and the file it points at is left as it is" {
    if (comptime @import("builtin").target.os.tag == .windows) return error.SkipZigTest;
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const key = keyOf(@splat('k'), "/w");
    const saved = try savedForTest(alloc, &tmp, key);
    defer alloc.free(saved.dir);
    defer alloc.free(saved.file);
    const io = io_mod.getIo();
    const other = try std.Io.Dir.path.join(alloc, &.{ saved.dir, "other.json" });
    defer alloc.free(other);

    try std.Io.Dir.renameAbsolute(saved.file, other, io);
    try std.Io.Dir.symLinkAbsolute(io, other, saved.file, .{});
    try testing.expectError(error.InvalidNames, read(alloc, saved.dir, key));

    try std.Io.Dir.deleteFileAbsolute(io, saved.file);
    try std.Io.Dir.hardLink(.cwd(), other, .cwd(), saved.file, io, .{});
    try testing.expectError(error.InvalidNames, read(alloc, saved.dir, key));
    var file = try std.Io.Dir.openFileAbsolute(io, other, .{});
    defer file.close(io);
    try testing.expectEqual(@as(u64, 2), (try file.stat(io)).nlink);
}

test "a fifo in a saved file's place is refused at once, and nothing waits for a writer to open it" {
    if (comptime @import("builtin").target.os.tag == .windows or @import("builtin").target.os.tag == .wasi) return error.SkipZigTest;
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const key = keyOf(@splat('k'), "/w");
    const saved = try savedForTest(alloc, &tmp, key);
    defer alloc.free(saved.dir);
    defer alloc.free(saved.file);
    try std.Io.Dir.deleteFileAbsolute(io_mod.getIo(), saved.file);
    const fifo = try alloc.dupeSentinel(u8, saved.file, 0);
    defer alloc.free(fifo);
    if (mkfifo(fifo, 0o600) != 0) return error.SkipZigTest;
    try testing.expectError(error.InvalidNames, read(alloc, saved.dir, key));
}

extern "c" fn mkfifo(path: [*:0]const u8, mode: std.c.mode_t) c_int;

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
