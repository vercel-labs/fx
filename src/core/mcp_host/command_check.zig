//! Whether a stdio MCP server's command names a program that fx can start, read from the file system alone: it
//! starts no process and reads no file's content. The search is the one the spawn makes
//! (`std.Io.Threaded` `spawnPosix`): a command with a slash is a path, relative to the folder the server starts in,
//! and a bare name is looked up in fx's own `PATH`. A program counts as found when it is a file fx may run. When the
//! file system cannot say, as for an I/O error, it counts as found too, so the check never names a server that may
//! start.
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
    var dirs = std.mem.splitScalar(u8, path_env, ':');
    while (dirs.next()) |dir| {
        // An empty entry is the folder the server starts in, as in a shell.
        if (runnable(io, cwd, if (dir.len == 0) "." else dir, program)) return true;
    }
    return false;
}

/// Whether `dir`/`name`, read from `cwd` unless it is absolute, is a file fx may run.
fn runnable(io: std.Io, cwd: ?[]const u8, dir: []const u8, name: []const u8) bool {
    var buf: [Dir.max_path_bytes]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    const relative = !Dir.path.isAbsolute(if (dir.len > 0) dir else name);
    if (relative) if (cwd) |base| w.print("{s}/", .{base}) catch return true;
    if (dir.len > 0) w.print("{s}/", .{dir}) catch return true;
    w.writeAll(name) catch return true;
    const full = w.buffered();
    const stat = Dir.cwd().statFile(io, full, .{}) catch |err| return switch (err) {
        error.FileNotFound, error.NotDir, error.AccessDenied, error.NameTooLong, error.SymLinkLoop, error.BadPathName => false,
        else => true,
    };
    if (stat.kind == .directory) return false;
    Dir.cwd().access(io, full, .{ .execute = true }) catch |err| return switch (err) {
        error.FileNotFound, error.AccessDenied, error.PermissionDenied => false,
        else => true,
    };
    return true;
}

const testing = std.testing;
const io_mod = @import("../shared/io.zig");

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
    // An empty PATH entry is the folder the server starts in.
    try testing.expect(found(io, "tool", "/no/such/folder:", dir));
    try testing.expect(!found(io, "", path_env, dir));
}
