//! Whether a stdio MCP server's command names a program that fx can start, read from the file system alone: it
//! starts no process and reads no file's content. The search is the one the spawn makes
//! (`std.Io.Threaded` `spawnPosix`): a command with a slash is a path, relative to the folder the server starts in,
//! and a bare name is looked up in each folder of fx's own `PATH`, which skips empty entries. A program counts as
//! found when it is a regular file fx may run. When the file system cannot say, as for an I/O error, it counts as
//! found too, so the check never names a server that may start.
const std = @import("std");

const Dir = std.Io.Dir;

/// The search path of the spawn when fx's environment has no `PATH` (`std.Io.Threaded.default_PATH`).
pub const default_path = "/usr/local/bin:/bin:/usr/bin";

/// Whether `program` names a file that fx may run: found in `path_env`, a `PATH` value, when it has no slash. `cwd` is
/// the folder the server starts in, which a relative path and a relative `PATH` entry name files in; null is fx's
/// own folder.
pub fn found(io: std.Io, program: []const u8, path_env: []const u8, cwd: ?[]const u8) bool {
    if (program.len == 0) return false;
    if (std.mem.findScalar(u8, program, '/') != null) return runnable(io, cwd, "", program);
    var dirs = std.mem.tokenizeScalar(u8, path_env, ':');
    while (dirs.next()) |dir| if (runnable(io, cwd, dir, program)) return true;
    return false;
}

/// Whether `dir`/`name`, read from `cwd` unless it is absolute, is a regular file fx may run.
fn runnable(io: std.Io, cwd: ?[]const u8, dir: []const u8, name: []const u8) bool {
    var buf: [Dir.max_path_bytes]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    const relative = !Dir.path.isAbsolute(if (dir.len > 0) dir else name);
    if (relative) if (cwd) |base| w.print("{s}/", .{base}) catch return true;
    if (dir.len > 0) w.print("{s}/", .{dir}) catch return true;
    w.writeAll(name) catch return true;
    const full = w.buffered();
    if (!namesFit(full)) return false;
    const stat = Dir.cwd().statFile(io, full, .{}) catch |err| return switch (err) {
        error.FileNotFound, error.NotDir, error.AccessDenied, error.NameTooLong, error.SymLinkLoop, error.BadPathName => false,
        else => true,
    };
    if (stat.kind != .file) return false;
    Dir.cwd().access(io, full, .{ .execute = true }) catch |err| return switch (err) {
        error.FileNotFound, error.AccessDenied, error.PermissionDenied => false,
        else => true,
    };
    return true;
}

/// Whether each name in `path` fits the file system's limit. A longer one fails the spawn, and a stat of it is a
/// panic in a debug build (`std.Io.Threaded` takes `NAMETOOLONG` for a bug), so it is checked first.
fn namesFit(path: []const u8) bool {
    var names = std.mem.tokenizeScalar(u8, path, '/');
    while (names.next()) |name| if (name.len > Dir.max_name_bytes) return false;
    return true;
}

const testing = std.testing;
const io_mod = @import("../shared/io.zig");
const testing_fifo = @import("../shared/testing_fifo.zig");

test "a program is found by its path or in PATH, and a missing one is not" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "tool", .data = "#!/bin/sh\n", .flags = .{ .permissions = .executable_file } });
    try tmp.dir.writeFile(io, .{ .sub_path = "plain", .data = "text\n" });
    try tmp.dir.createDir(io, "sub", .default_dir);
    const dir = try io_mod.dirRealpathAlloc(testing.allocator, tmp.dir, ".");
    defer testing.allocator.free(dir);
    const tool = try testing.allocator.print("{s}/tool", .{dir});
    defer testing.allocator.free(tool);
    const path_env = try testing.allocator.print("/no/such/folder:{s}", .{dir});
    defer testing.allocator.free(path_env);

    // A bare name is looked up in PATH, entry by entry.
    try testing.expect(found(io, "tool", path_env, null));
    try testing.expect(!found(io, "missing", path_env, null));
    // A file fx may not run, or a folder, is no program.
    try testing.expect(!found(io, "plain", path_env, null));
    try testing.expect(!found(io, "sub", path_env, null));
    // A path is read as it is, from the folder the server starts in.
    try testing.expect(found(io, tool, "", null));
    try testing.expect(found(io, "./tool", "", dir));
    try testing.expect(!found(io, "./tool", path_env, "/no/such/folder"));
    try testing.expect(!found(io, "", path_env, dir));
}

test "an empty PATH entry names no folder, as the spawn skips it, so a program only in the server's folder is not found" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "localtool", .data = "#!/bin/sh\n", .flags = .{ .permissions = .executable_file } });
    const dir = try io_mod.dirRealpathAlloc(testing.allocator, tmp.dir, ".");
    defer testing.allocator.free(dir);

    for ([_][]const u8{ "", ":", "/no/such/folder:", ":/no/such/folder", "/no/such/folder::/no/such/other" }) |path_env| {
        errdefer std.debug.print("PATH=\"{s}\"\n", .{path_env});
        try testing.expect(!found(io, "localtool", path_env, dir));
    }
    // The same program by its path is found.
    try testing.expect(found(io, "./localtool", "", dir));
}

test "a link is followed to the program it names, and a file that is not a regular one is no program" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "tool", .data = "#!/bin/sh\n", .flags = .{ .permissions = .executable_file } });
    try tmp.dir.createDir(io, "sub", .default_dir);
    try tmp.dir.symLink(io, "tool", "linked", .{ .is_directory = false });
    try tmp.dir.symLink(io, "no-such-tool", "dangling", .{ .is_directory = false });
    try tmp.dir.symLink(io, "sub", "to-folder", .{ .is_directory = true });
    try tmp.dir.symLink(io, "loop", "loop", .{ .is_directory = false });
    const dir = try io_mod.dirRealpathAlloc(testing.allocator, tmp.dir, ".");
    defer testing.allocator.free(dir);
    const pipe = try std.Io.Dir.path.joinZ(testing.allocator, &.{ dir, "pipe" });
    defer testing.allocator.free(pipe);
    try testing_fifo.makeFifo(pipe.ptr);
    // Execute bits on a pipe: the spawn still cannot run it.
    try tmp.dir.setFilePermissions(io, "pipe", std.Io.File.Permissions.fromMode(0o755), .{});

    try testing.expect(found(io, "linked", dir, null));
    try testing.expect(!found(io, "dangling", dir, null));
    try testing.expect(!found(io, "to-folder", dir, null));
    try testing.expect(!found(io, "loop", dir, null));
    try testing.expect(!found(io, "pipe", dir, null));
}

test "a name longer than the file system takes is not found" {
    const io = testing.io;
    const long_name: [300]u8 = @splat('x');
    const long_path = "/tmp/".* ++ long_name;
    try testing.expect(!found(io, &long_name, "/usr/bin:/bin", null));
    try testing.expect(!found(io, &long_path, "", null));
}
