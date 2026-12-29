const std = @import("std");
const io_mod = @import("../shared/io.zig");
const mcp_contract = @import("mcp_contract.zig");
const project_config = @import("project_config.zig");
const config_stamp = @import("config_stamp.zig");

/// The largest MCP config file fx reads, in bytes; a file of exactly this
/// size is read.
pub const max_config_bytes: usize = 1024 * 1024;

/// The workspace's `.mcp.json` bytes: a regular file of at most 1 MiB, never
/// through a symlink or a hard link, so a FIFO or a device in a cloned repo
/// can't block the read. Null when there is none. When it exists but fx
/// won't read it, `error.ConfigNotRegularFile` for a file of another kind or a
/// link, `error.ConfigTooLarge` for more than 1 MiB, and
/// `error.UnreadableConfig` for any other error but `error.Canceled`, which a
/// cancel of the caller's task passes up so that its load ends. Caller owns the
/// bytes.
pub fn readFile(alloc: std.mem.Allocator, workspace_root: []const u8) !?[]u8 {
    var dir = std.Io.Dir.openDirAbsolute(io_mod.getIo(), workspace_root, .{}) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => return null,
        else => return err,
    };
    defer dir.close(io_mod.getIo());
    var file = io_mod.openExistingRegularFile(dir, ".mcp.json", .read_only) catch |err| switch (err) {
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
pub fn loadStamped(alloc: std.mem.Allocator, workspace_root: []const u8, scope: mcp_contract.ConfigScope, choices: project_config.ProjectMcpChoices, stamp: *?u64) !project_config.WorkspaceParseResult {
    var result = try parseStamped(alloc, workspace_root, scope, choices, stamp, null);
    errdefer result.deinit(alloc);
    try expandApproved(alloc, &result);
    return result;
}
pub noinline fn parseStamped(alloc: std.mem.Allocator, workspace_root: []const u8, scope: mcp_contract.ConfigScope, choices: project_config.ProjectMcpChoices, stamp: ?*?u64, out_bytes: ?*?[]u8) !project_config.WorkspaceParseResult {
    const read = readFile(alloc, workspace_root);
    if (stamp) |s| s.* = config_stamp.file(read);
    const bytes = (read catch |err| switch (err) {
        error.ConfigNotRegularFile => return invalidResult(alloc, .not_regular_file),
        error.ConfigTooLarge => return invalidResult(alloc, .too_large),
        error.UnreadableConfig => return invalidResult(alloc, .unreadable),
        else => |e| return e,
    }) orelse return .{};
    errdefer alloc.free(bytes);
    const result = try project_config.parseWorkspaceJson(alloc, bytes, scope, choices);
    if (out_bytes) |slot| slot.* = bytes else alloc.free(bytes);
    return result;
}
/// Parses and expands already-read `.mcp.json` bytes with `choices`.
pub fn loadBytes(alloc: std.mem.Allocator, bytes: []const u8, scope: mcp_contract.ConfigScope, choices: project_config.ProjectMcpChoices) !project_config.WorkspaceParseResult {
    var result = try project_config.parseWorkspaceJson(alloc, bytes, scope, choices);
    errdefer result.deinit(alloc);
    try expandApproved(alloc, &result);
    return result;
}
pub noinline fn expandApproved(alloc: std.mem.Allocator, result: *project_config.WorkspaceParseResult) !void {
    const has_approved = for (result.configs.items) |*config| {
        if (config.workspace_admission == .approved) break true;
    } else false;
    if (!has_approved) return;
    var environment = io_mod.cloneEnvironMap(alloc) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => std.process.Environ.Map.init(alloc),
    };
    defer environment.deinit();
    try project_config.expandApprovedWorkspaceConfigs(alloc, result, &environment);
}
const HashSnapshot = union(enum) { absent, invalid, valid: []project_config.ServerHash };
pub noinline fn snapshotHashes(alloc: std.mem.Allocator, workspace_root: []const u8) !HashSnapshot {
    var bytes: ?[]u8 = null;
    defer if (bytes) |b| alloc.free(b);
    var parsed = parseStamped(alloc, workspace_root, .workspace, .{}, null, &bytes) catch |err| return if (err == error.OutOfMemory or err == error.Canceled) err else .invalid;
    defer parsed.deinit(alloc);
    for (parsed.diagnostics.items) |*d| if (d.server_name == null) return .invalid;
    if (bytes == null) return .absent;
    return .{ .valid = try project_config.collectHashes(alloc, parsed.configs.items, false) };
}

/// Builds the file-problem diagnostic result for a `.mcp.json` read failure.
pub fn invalidFileResult(alloc: std.mem.Allocator, problem: project_config.FileProblem) !project_config.WorkspaceParseResult {
    return invalidResult(alloc, problem);
}

fn invalidResult(alloc: std.mem.Allocator, problem: project_config.FileProblem) !project_config.WorkspaceParseResult {
    var result: project_config.WorkspaceParseResult = .{};
    errdefer result.deinit(alloc);
    try result.diagnostics.append(alloc, .{ .cause = .invalid_entry, .file_problem = problem });
    return result;
}

test "load sorts a .mcp.json fx won't read by why, and reads one of exactly 1 MiB" {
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
        try tmp.dir.writeFile(io, .{ .sub_path = ".mcp.json", .data = bytes[0..size] });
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
    try tmp.dir.deleteFile(io, ".mcp.json");
    try tmp.dir.createDir(io, ".mcp.json", .default_dir);
    var folder = try load(alloc, root, .workspace, .{});
    defer folder.deinit(alloc);
    try std.testing.expectEqual(project_config.FileProblem.not_regular_file, folder.diagnostics.items[0].file_problem.?);
}
