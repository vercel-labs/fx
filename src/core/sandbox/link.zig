//! Manages `~/.fx/sandbox/vercel/` link state and `.env.local` cleanup.
//!
//! `vercel link --yes --scope T --project P --cwd ~/.fx/sandbox/vercel` writes
//! `.vercel/project.json` (team `orgId`, `projectId`, `projectName`) and
//! `.env.local` (a fresh `VERCEL_OIDC_TOKEN`). Every `fx sandbox` command and
//! link check deletes `.env.local` if present so no OIDC token sits on disk,
//! while `.vercel/project.json` remains the single source of truth for team and
//! project scope.
const std = @import("std");
const debug_trace = @import("../shared/debug_trace.zig");
const io_mod = @import("../shared/io.zig");

const Allocator = std.mem.Allocator;

const max_project_json_bytes: usize = 64 * 1024;
pub const sandbox_dir_name = "sandbox";
pub const vercel_dir_name = "vercel";
pub const env_local_name = ".env.local";

/// Linked Vercel team and project from `~/.fx/sandbox/vercel/.vercel/project.json`.
pub const LinkInfo = struct {
    org_id: []const u8,
    project_id: []const u8,
    project_name: []const u8,
};

/// Returns `<fx_home>/sandbox/vercel`. Caller owns the result.
pub fn vercelDirPath(alloc: Allocator, fx_home: []const u8) Allocator.Error![]u8 {
    return std.Io.Dir.path.join(alloc, &.{ fx_home, sandbox_dir_name, vercel_dir_name });
}

fn resolveFxHome(buf: *[std.Io.Dir.max_path_bytes]u8, fx_home: []const u8) []const u8 {
    var fixed = std.heap.FixedBufferAllocator.init(buf);
    return io_mod.realpathAlloc(fixed.allocator(), fx_home) catch fx_home;
}

/// Deletes `<fx_home>/sandbox/vercel/.env.local` if it exists without following
/// symlinks inside `<fx_home>`. Returns `true` when `.env.local` was found and removed.
pub fn deleteEnvLocalReported(fx_home: []const u8) bool {
    if (fx_home.len == 0) return false;
    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const real_home = resolveFxHome(&path_buf, fx_home);
    const zio = io_mod.getIo();
    var home_dir = io_mod.openDirAbsoluteNoFollow(real_home, .{ .iterate = false }) catch return false;
    defer home_dir.close(zio);
    var home_root: io_mod.VerifiedDir = .{ .dir = home_dir };
    var sandbox_dir = (io_mod.openRealDirIfPresent(&home_root, sandbox_dir_name) catch return false) orelse return false;
    defer sandbox_dir.close();
    var vercel_dir = (io_mod.openRealDirIfPresent(&sandbox_dir, vercel_dir_name) catch return false) orelse return false;
    defer vercel_dir.close();

    vercel_dir.dir.deleteFile(zio, env_local_name) catch |err| switch (err) {
        error.FileNotFound => return false,
        else => {
            debug_trace.logf("sandbox", "event=env_local_delete_failed err={s}", .{@errorName(err)});
            return false;
        },
    };
    debug_trace.logf("sandbox", "event=env_local_deleted", .{});
    return true;
}

/// Deletes `<fx_home>/sandbox/vercel/.env.local` if it exists without following
/// symlinks inside `<fx_home>`.
pub fn deleteEnvLocal(fx_home: []const u8) void {
    _ = deleteEnvLocalReported(fx_home);
}

/// Parses `.vercel/project.json` bytes into `LinkInfo`. Strings live in `arena`.
pub fn parseProjectJson(arena: Allocator, text: []const u8) Allocator.Error!?LinkInfo {
    const root = std.json.parseFromSliceLeaky(std.json.Value, arena, text, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    const obj = switch (root) {
        .object => |fields| fields,
        else => return null,
    };
    const org_id = switch (obj.get("orgId") orelse return null) {
        .string => |s| if (s.len > 0) s else return null,
        else => return null,
    };
    const project_id = switch (obj.get("projectId") orelse return null) {
        .string => |s| if (s.len > 0) s else return null,
        else => return null,
    };
    const project_name = if (obj.get("projectName")) |v| switch (v) {
        .string => |s| s,
        else => "",
    } else "";
    return .{
        .org_id = try arena.dupe(u8, org_id),
        .project_id = try arena.dupe(u8, project_id),
        .project_name = try arena.dupe(u8, project_name),
    };
}

/// Deletes any `.env.local` in `<fx_home>/sandbox/vercel/` and reads
/// `.vercel/project.json`. Returns `null` when unlinked or malformed.
/// Returned slices live in `arena`.
pub fn readLink(arena: Allocator, fx_home: []const u8) Allocator.Error!?LinkInfo {
    if (fx_home.len == 0) return null;
    const real_home = io_mod.realpathAlloc(arena, fx_home) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => fx_home,
    };
    deleteEnvLocal(real_home);

    const zio = io_mod.getIo();
    var home_dir = io_mod.openDirAbsoluteNoFollow(real_home, .{ .iterate = false }) catch return null;
    defer home_dir.close(zio);
    var home_root: io_mod.VerifiedDir = .{ .dir = home_dir };
    var sandbox_dir = (io_mod.openRealDirIfPresent(&home_root, sandbox_dir_name) catch return null) orelse return null;
    defer sandbox_dir.close();
    var vercel_dir = (io_mod.openRealDirIfPresent(&sandbox_dir, vercel_dir_name) catch return null) orelse return null;
    defer vercel_dir.close();
    var dot_vercel = (io_mod.openRealDirIfPresent(&vercel_dir, ".vercel") catch return null) orelse return null;
    defer dot_vercel.close();

    var file = io_mod.openExistingReadOnlyRegularFile(dot_vercel.dir, "project.json", .no_follow) catch return null;
    defer file.close(zio);
    const bytes = io_mod.readFileToEnd(arena, &file, max_project_json_bytes) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    return parseProjectJson(arena, bytes);
}

/// Formats the permission destination key (`<orgId>/<projectId>`) for a linked
/// team and project, or `""` when unlinked. Changing either team or project
/// produces a distinct key so remote "always" grants reset automatically.
pub fn destinationKey(arena: Allocator, fx_home: []const u8) Allocator.Error![]const u8 {
    const info = (try readLink(arena, fx_home)) orelse return "";
    return arena.print("{s}/{s}", .{ info.org_id, info.project_id });
}

/// Terminal-facing guidance when `~/.fx/sandbox/vercel/` is not linked.
pub fn unlinkedTerminalMessage(arena: Allocator, fx_home: []const u8) Allocator.Error![]u8 {
    const dir = try vercelDirPath(arena, fx_home);
    return arena.print(
        "fx: Vercel team and project are not set, so the command did not run.\n" ++
            "fx: link a team and project with:\n" ++
            "  mkdir -p {s} && chmod 700 {s} && vercel link --cwd {s} && rm -f {s}/.env.local\n",
        .{ dir, dir, dir, dir },
    );
}

/// Agent-facing setup instructions when `~/.fx/sandbox/vercel/` is not linked.
pub fn unlinkedAgentMessage(arena: Allocator, fx_home: []const u8) Allocator.Error![]u8 {
    const dir = try vercelDirPath(arena, fx_home);
    return arena.print(
        "fx did not run this command: Vercel team and project are not set for fx sandbox.\n" ++
            "Set up the link for the user now:\n" ++
            "1. Check sign-in with `vercel whoami` (if signed out, ask the user to run `vercel login`).\n" ++
            "2. List teams with `vercel teams ls` and ask the user which team to use.\n" ++
            "3. List that team's projects with `vercel projects ls --scope <team>` and ask the user which project to use (offer `fx-sandbox`; if missing, create it with `vercel project add fx-sandbox --scope <team>`).\n" ++
            "4. Run `mkdir -p {s} && chmod 700 {s} && vercel link --yes --scope <team> --project <project> --cwd {s} && rm -f {s}/.env.local`.\n" ++
            "5. Retry the remote command.",
        .{ dir, dir, dir, dir },
    );
}

test "parseProjectJson reads orgId, projectId, and projectName and rejects missing fields" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const parsed = (try parseProjectJson(
        arena,
        "{\"orgId\":\"team_example_1\",\"projectId\":\"prj_example_1\",\"projectName\":\"fx-sandbox\"}",
    )).?;
    try std.testing.expectEqualStrings("team_example_1", parsed.org_id);
    try std.testing.expectEqualStrings("prj_example_1", parsed.project_id);
    try std.testing.expectEqualStrings("fx-sandbox", parsed.project_name);

    try std.testing.expectEqual(@as(?LinkInfo, null), try parseProjectJson(arena, "{}"));
    try std.testing.expectEqual(@as(?LinkInfo, null), try parseProjectJson(arena, "{\"orgId\":\"team_1\"}"));
    try std.testing.expectEqual(@as(?LinkInfo, null), try parseProjectJson(arena, "not json"));
}

test "readLink deletes .env.local and returns orgId/projectId destination key" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const zio = io_mod.getIo();
    try tmp.dir.createDirPath(zio, ".fx/sandbox/vercel/.vercel");
    const fx_home = try io_mod.dirRealpathAlloc(arena, tmp.dir, ".fx");
    const proj_path = try std.Io.Dir.path.join(arena, &.{ fx_home, "sandbox", "vercel", ".vercel", "project.json" });
    const env_path = try std.Io.Dir.path.join(arena, &.{ fx_home, "sandbox", "vercel", ".env.local" });
    try io_mod.writeFileAtomic(arena, proj_path, "{\"orgId\":\"team_a\",\"projectId\":\"prj_1\",\"projectName\":\"fx-sandbox\"}");
    try io_mod.writeFileAtomic(arena, env_path, "VERCEL_OIDC_TOKEN=fake\n");

    const dest1 = try destinationKey(arena, fx_home);
    try std.testing.expectEqualStrings("team_a/prj_1", dest1);
    // `.env.local` must be deleted immediately.
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().access(zio, env_path, .{}));

    // Changing project or team yields a different destination key.
    try io_mod.writeFileAtomic(arena, proj_path, "{\"orgId\":\"team_b\",\"projectId\":\"prj_1\",\"projectName\":\"fx-sandbox\"}");
    const dest2 = try destinationKey(arena, fx_home);
    try std.testing.expectEqualStrings("team_b/prj_1", dest2);
    try std.testing.expect(!std.mem.eql(u8, dest1, dest2));

    // A symlinked parent to fx_home (like /var -> /private/var on macOS) still reads the link.
    const real_parent = try io_mod.dirRealpathAlloc(arena, tmp.dir, ".");
    const link_parent = try std.Io.Dir.path.join(arena, &.{ real_parent, "parent_link" });
    try tmp.dir.symLink(zio, fx_home, "parent_link", .{ .is_directory = true });
    const dest_via_link = try destinationKey(arena, link_parent);
    try std.testing.expectEqualStrings("team_b/prj_1", dest_via_link);
}

fn fuzzSandboxLinkJson(_: void, smith: *std.testing.Smith) !void {
    var buf: [2048]u8 = undefined;
    const len = smith.slice(&buf);
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    if (try parseProjectJson(arena_state.allocator(), buf[0..len])) |info| {
        try std.testing.expect(info.org_id.len > 0);
        try std.testing.expect(info.project_id.len > 0);
    }
}

test "sandbox_link_json parses or rejects .vercel/project.json on fuzzed bytes" {
    try std.testing.fuzz({}, fuzzSandboxLinkJson, .{ .corpus = &@import("fuzz_corpus").sandbox_link_json.* });
}
