const std = @import("std");
const io_mod = @import("../shared/io.zig");
const mcp_contract = @import("mcp_contract.zig");
const project_config = @import("project_config.zig");
const config_stamp = @import("config_stamp.zig");

/// The largest MCP config file fx reads, in bytes; a file of exactly this
/// size is read.
pub const max_config_bytes: usize = 1024 * 1024;

/// The workspace's `.fx/mcp.json` bytes: a regular file of at most 1 MiB, in a
/// `.fx` folder that is not a link, never through a symlink or a hard link, so
/// a FIFO or a device in a cloned repo can't block the read and a linked `.fx`
/// can't point it outside the repo. Null when there is none. When it exists
/// but fx won't read it, `error.ConfigNotRegularFile` for a file of another
/// kind or a link, `error.ConfigTooLarge` for more than 1 MiB, and
/// `error.UnreadableConfig` for any other error but `error.Canceled`, which a
/// cancel of the caller's task passes up so that its load ends. Caller owns the
/// bytes.
pub fn readFile(alloc: std.mem.Allocator, workspace_root: []const u8) !?[]u8 {
    const folder_path = try std.Io.Dir.path.join(alloc, &.{ workspace_root, project_config.project_folder });
    defer alloc.free(folder_path);
    var folder = std.Io.Dir.openDirAbsolute(io_mod.getIo(), folder_path, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return null,
        error.SymLinkLoop, error.NotDir => return if (try isLink(folder_path)) error.ConfigNotRegularFile else null,
        error.Canceled => return error.Canceled,
        else => return error.UnreadableConfig,
    };
    defer folder.close(io_mod.getIo());
    var file = io_mod.openExistingRegularFile(folder, project_config.project_file_name, .read_only) catch |err| switch (err) {
        error.FileNotFound => return null,
        error.DurablePathUnsafe, error.IsDir => return error.ConfigNotRegularFile,
        error.Canceled => return error.Canceled,
        else => return error.UnreadableConfig,
    };
    defer file.close(io_mod.getIo());
    const stat = try file.stat(io_mod.getIo());
    if (stat.size > max_config_bytes) return error.ConfigTooLarge;
    // `readFileToEnd` refuses a file of `max_bytes` or more, so one byte more
    // lets a file of exactly 1 MiB through.
    return io_mod.readFileToEndPassingCancel(alloc, &file, max_config_bytes + 1) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.StreamTooLong => return error.ConfigTooLarge,
        error.Canceled => return error.Canceled,
        else => return error.UnreadableConfig,
    };
}

/// Whether `path` is a symlink. A `.fx` that is a plain file holds no MCP
/// file, but a linked one is refused.
fn isLink(path: []const u8) !bool {
    const stat = std.Io.Dir.cwd().statFile(io_mod.getIo(), path, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => return false,
        error.Canceled => return error.Canceled,
        else => return error.UnreadableConfig,
    };
    return stat.kind == .sym_link;
}

/// The notice for a project that has Claude Code's `.mcp.json` and no
/// `.fx/mcp.json`, or null. It looks only for the two names and never opens
/// either file (`RULES.md` R4.10).
pub fn claudeProjectFileNotice(workspace_root: []const u8) ?[]const u8 {
    var root = std.Io.Dir.openDirAbsolute(io_mod.getIo(), workspace_root, .{}) catch return null;
    defer root.close(io_mod.getIo());
    if (nameExists(root, project_config.project_file)) return null;
    if (!nameExists(root, project_config.claude_project_file)) return null;
    return project_config.claude_project_file_notice;
}

/// Whether `sub_path` names anything in `dir`. Only a notice depends on it, so a
/// stat that fails for any reason counts as no name.
fn nameExists(dir: std.Io.Dir, sub_path: []const u8) bool {
    _ = io_mod.statFile(dir, sub_path, .{ .follow_symlinks = false }) catch return false;
    return true;
}

pub fn load(
    alloc: std.mem.Allocator,
    workspace_root: []const u8,
    scope: mcp_contract.ConfigScope,
    choices: project_config.ProjectMcpChoices,
) !project_config.WorkspaceParseResult {
    var stamp: ?u64 = null;
    return loadStamped(alloc, workspace_root, scope, choices, &stamp);
}

/// `load`, which also sets `stamp` to the stamp of the bytes it read (`config_stamp.file`), also when it fails.
pub fn loadStamped(
    alloc: std.mem.Allocator,
    workspace_root: []const u8,
    scope: mcp_contract.ConfigScope,
    choices: project_config.ProjectMcpChoices,
    stamp: *?u64,
) !project_config.WorkspaceParseResult {
    const read = readFile(alloc, workspace_root);
    stamp.* = config_stamp.file(read);
    const bytes = (read catch |err| switch (err) {
        error.ConfigNotRegularFile => return invalidResult(alloc, .not_regular_file),
        error.ConfigTooLarge => return invalidResult(alloc, .too_large),
        error.UnreadableConfig => return invalidResult(alloc, .unreadable),
        else => |e| return e,
    }) orelse return .{};
    defer alloc.free(bytes);
    var result = try project_config.parseWorkspaceJson(
        alloc,
        bytes,
        scope,
        choices,
    );
    errdefer result.deinit(alloc);
    const has_approved = for (result.configs.items) |config| {
        if (config.workspace_admission == .approved) break true;
    } else false;
    if (!has_approved) return result;
    var environment = io_mod.cloneEnvironMap(alloc) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => std.process.Environ.Map.init(alloc),
    };
    defer environment.deinit();
    try project_config.expandApprovedWorkspaceConfigs(
        alloc,
        &result,
        &environment,
    );
    return result;
}

fn invalidResult(alloc: std.mem.Allocator, problem: project_config.FileProblem) !project_config.WorkspaceParseResult {
    var result: project_config.WorkspaceParseResult = .{};
    errdefer result.deinit(alloc);
    try result.diagnostics.append(alloc, .{ .cause = .invalid_entry, .file_problem = problem });
    return result;
}

test "project servers come from .fx/mcp.json, and a Claude Code .mcp.json beside it is never opened" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = io_mod.getIo();
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    try tmp.dir.createDirPath(io, ".fx");
    try tmp.dir.writeFile(io, .{ .sub_path = ".fx/mcp.json", .data = "{\"mcpServers\":{\"fx-server\":{\"command\":\"/bin/true\"}}}" });
    // A FIFO with no writer: an open shows as a problem from fx's reader, or as
    // a wait from any other reader.
    if (comptime @import("builtin").target.os.tag == .windows or @import("builtin").target.os.tag == .wasi) return error.SkipZigTest;
    const fifo_path = try std.Io.Dir.path.joinZ(alloc, &.{ root, ".mcp.json" });
    defer alloc.free(fifo_path);
    try @import("../shared/testing_fifo.zig").makeFifo(fifo_path.ptr);

    var result = try load(alloc, root, .workspace, .{});
    defer result.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 1), result.configs.items.len);
    try std.testing.expectEqualStrings("fx-server", result.configs.items[0].name);
    try std.testing.expectEqual(@as(usize, 0), result.diagnostics.items.len);
}

test "a project with only Claude Code's .mcp.json gets the notice, by its name alone, and a project with .fx/mcp.json gets none" {
    if (comptime @import("builtin").target.os.tag == .windows or @import("builtin").target.os.tag == .wasi) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = io_mod.getIo();
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    try std.testing.expectEqual(@as(?[]const u8, null), claudeProjectFileNotice(root));

    // A FIFO with no writer: a read would wait, so the notice can only come from its name.
    const fifo_path = try std.Io.Dir.path.joinZ(alloc, &.{ root, ".mcp.json" });
    defer alloc.free(fifo_path);
    try @import("../shared/testing_fifo.zig").makeFifo(fifo_path.ptr);
    try std.testing.expectEqualStrings(project_config.claude_project_file_notice, claudeProjectFileNotice(root).?);

    try tmp.dir.createDirPath(io, ".fx");
    try tmp.dir.writeFile(io, .{ .sub_path = ".fx/mcp.json", .data = "{}" });
    try std.testing.expectEqual(@as(?[]const u8, null), claudeProjectFileNotice(root));
}

test "a linked .fx folder is refused, so a repo cannot point fx's project servers outside it" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = io_mod.getIo();
    try tmp.dir.createDirPath(io, "elsewhere");
    try tmp.dir.writeFile(io, .{ .sub_path = "elsewhere/mcp.json", .data = "{\"mcpServers\":{\"far\":{\"command\":\"/bin/true\"}}}" });
    try tmp.dir.createDirPath(io, "project");
    try tmp.dir.symLink(io, "../elsewhere", "project/.fx", .{ .is_directory = true });
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "project");
    defer alloc.free(root);

    var result = try load(alloc, root, .workspace, .{});
    defer result.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 0), result.configs.items.len);
    try std.testing.expectEqual(@as(usize, 1), result.diagnostics.items.len);
    try std.testing.expectEqual(project_config.FileProblem.not_regular_file, result.diagnostics.items[0].file_problem.?);
}

test "load sorts a .fx/mcp.json fx won't read by why, and reads one of exactly 1 MiB" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const io = io_mod.getIo();
    const head = "{\"mcpServers\":{\"big\":{\"command\":\"/bin/true\"}},\"pad\":\"";
    const bytes = try alloc.alloc(u8, max_config_bytes + 1);
    defer alloc.free(bytes);
    @memcpy(bytes[0..head.len], head);
    for ([_]usize{ max_config_bytes, max_config_bytes + 1 }) |size| {
        @memset(bytes[head.len .. size - 2], 'x');
        @memcpy(bytes[size - 2 .. size], "\"}");
        try tmp.dir.createDirPath(io, ".fx");
        try tmp.dir.writeFile(io, .{ .sub_path = ".fx/mcp.json", .data = bytes[0..size] });
        var result = try load(alloc, root, .workspace, .{});
        defer result.deinit(alloc);
        if (size == max_config_bytes) {
            try std.testing.expectEqual(@as(usize, 1), result.configs.items.len);
            try std.testing.expectEqual(@as(usize, 0), result.diagnostics.items.len);
        } else {
            try std.testing.expectEqual(@as(usize, 0), result.configs.items.len);
            try std.testing.expectEqual(project_config.FileProblem.too_large, result.diagnostics.items[0].file_problem.?);
        }
    }
    try tmp.dir.deleteFile(io, ".fx/mcp.json");
    try tmp.dir.createDir(io, ".fx/mcp.json", .default_dir);
    var folder = try load(alloc, root, .workspace, .{});
    defer folder.deinit(alloc);
    try std.testing.expectEqual(project_config.FileProblem.not_regular_file, folder.diagnostics.items[0].file_problem.?);
}
