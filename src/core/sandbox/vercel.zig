//! Pure Vercel Sandbox CLI argv builders and subprocess helpers.
//!
//! Every Vercel step uses `vercel --cwd ~/.fx/sandbox/vercel sandbox ...` with
//! no `--scope` and no `--project` (R6.3), and every spawn goes through
//! `src/core/shared/process_group.zig` (`check-process-door-boundary.sh`).
//! Environment variable values never appear in argv (`--env NAME` only).
//! Only `provider_serve.zig` imports this file (`fx sandbox provider serve vercel`).
const std = @import("std");
const io_mod = @import("../shared/io.zig");
const process_group = @import("../shared/process_group.zig");
const resolve_mod = @import("provider_resolve.zig");

const Allocator = std.mem.Allocator;

const vercel_bin = "vercel";
pub const default_timeout_arg = "30m";
pub const create_timeout_ms: i64 = 60_000;
pub const copy_timeout_ms: i64 = 300_000;
pub const extend_timeout_ms: i64 = 30_000;
pub const list_timeout_ms: i64 = 30_000;
pub const remove_timeout_ms: i64 = 30_000;
pub const status_cli_timeout_ms: i64 = 10_000;
pub const snapshot_timeout_ms: i64 = 300_000;

/// Builds `vercel --cwd <vercel_dir> sandbox create --name <name> --non-persistent --timeout <N>m [--snapshot <id>] [--vcpus <V>] --tag fx-sandbox=1`.
pub noinline fn createArgv(
    arena: Allocator,
    vercel_dir: []const u8,
    box_name: []const u8,
    snapshot_id: ?[]const u8,
    timeout_minutes: u32,
    vcpus: ?u8,
) Allocator.Error![]const []const u8 {
    var argv: std.ArrayList([]const u8) = .empty;
    const mins = if (timeout_minutes == 0) 30 else timeout_minutes;
    try argv.appendSlice(arena, &.{
        vercel_bin,
        "--cwd",
        vercel_dir,
        "sandbox",
        "create",
        "--name",
        box_name,
        "--non-persistent",
        "--timeout",
        try arena.print("{d}m", .{mins}),
    });
    if (snapshot_id) |snap| {
        if (snap.len > 0) {
            try argv.appendSlice(arena, &.{ "--snapshot", snap });
        }
    }
    if (vcpus) |v| {
        try argv.appendSlice(arena, &.{
            "--vcpus",
            try arena.print("{d}", .{v}),
        });
    }
    try argv.appendSlice(arena, &.{ "--tag", "fx-sandbox=1" });
    return argv.toOwnedSlice(arena);
}

/// Builds `vercel --cwd <vercel_dir> sandbox copy <local_path> <box_name>:<remote_path>`.
pub noinline fn copyArgv(
    arena: Allocator,
    vercel_dir: []const u8,
    local_path: []const u8,
    box_name: []const u8,
    remote_path: []const u8,
) Allocator.Error![]const []const u8 {
    const dst = try arena.print("{s}:{s}", .{ box_name, remote_path });
    return arena.dupe([]const u8, &.{
        vercel_bin,
        "--cwd",
        vercel_dir,
        "sandbox",
        "copy",
        local_path,
        dst,
    });
}

/// Builds `vercel --cwd <vercel_dir> sandbox copy <box_name>:<remote_path> <local_path>`.
pub noinline fn copyFromSandboxArgv(
    arena: Allocator,
    vercel_dir: []const u8,
    box_name: []const u8,
    remote_path: []const u8,
    local_path: []const u8,
) Allocator.Error![]const []const u8 {
    const src = try arena.print("{s}:{s}", .{ box_name, remote_path });
    return arena.dupe([]const u8, &.{
        vercel_bin,
        "--cwd",
        vercel_dir,
        "sandbox",
        "copy",
        src,
        local_path,
    });
}

/// Builds `vercel --cwd <vercel_dir> sandbox exec [--env NAME]... <box_name> -- <remote_argv...>`.
/// Only validated variable names are placed in argv; values stay strictly in the child environment.
pub noinline fn execArgv(
    arena: Allocator,
    vercel_dir: []const u8,
    box_name: []const u8,
    env_names: []const []const u8,
    remote_argv: []const []const u8,
) Allocator.Error![]const []const u8 {
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.appendSlice(arena, &.{
        vercel_bin,
        "--cwd",
        vercel_dir,
        "sandbox",
        "exec",
    });
    for (env_names) |name| {
        if (!resolve_mod.isValidEnvName(name)) continue;
        try argv.appendSlice(arena, &.{ "--env", name });
    }
    try argv.appendSlice(arena, &.{ box_name, "--" });
    try argv.appendSlice(arena, remote_argv);
    return argv.toOwnedSlice(arena);
}

/// Builds `vercel --cwd <vercel_dir> sandbox extend <box_name> <N>m`.
pub noinline fn extendArgv(
    arena: Allocator,
    vercel_dir: []const u8,
    box_name: []const u8,
    minutes: u32,
) Allocator.Error![]const []const u8 {
    const mins = if (minutes == 0) 30 else minutes;
    return arena.dupe([]const u8, &.{
        vercel_bin,
        "--cwd",
        vercel_dir,
        "sandbox",
        "extend",
        box_name,
        try arena.print("{d}m", .{mins}),
    });
}

/// Builds `vercel --cwd <vercel_dir> sandbox remove [--delete-orphan-snapshots] <name1> [<name2>...]`.
pub noinline fn removeManyArgv(
    arena: Allocator,
    vercel_dir: []const u8,
    names: []const []const u8,
    delete_orphan_snapshots: bool,
) Allocator.Error![]const []const u8 {
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.appendSlice(arena, &.{
        vercel_bin,
        "--cwd",
        vercel_dir,
        "sandbox",
        "remove",
    });
    if (delete_orphan_snapshots) {
        try argv.append(arena, "--delete-orphan-snapshots");
    }
    try argv.appendSlice(arena, names);
    return argv.toOwnedSlice(arena);
}

/// Builds `vercel --cwd <vercel_dir> sandbox list [--all] --name-prefix <prefix> --limit <N> [--cursor <cursor>]`.
pub noinline fn listArgv(
    arena: Allocator,
    vercel_dir: []const u8,
    name_prefix: []const u8,
    include_stopped: bool,
    limit: u32,
    cursor: ?[]const u8,
) Allocator.Error![]const []const u8 {
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.appendSlice(arena, &.{
        vercel_bin,
        "--cwd",
        vercel_dir,
        "sandbox",
        "list",
    });
    if (include_stopped) {
        try argv.append(arena, "--all");
    }
    const clamped = if (limit == 0 or limit > 100) 50 else limit;
    try argv.appendSlice(arena, &.{
        "--name-prefix",
        name_prefix,
        "--limit",
        try arena.print("{d}", .{clamped}),
    });
    if (cursor) |c| {
        if (c.len > 0) {
            try argv.appendSlice(arena, &.{ "--cursor", c });
        }
    }
    return argv.toOwnedSlice(arena);
}

/// Builds `vercel --cwd <vercel_dir> sandbox connect --workdir <workdir> <box_name>`.
pub noinline fn connectArgv(
    arena: Allocator,
    vercel_dir: []const u8,
    workdir: []const u8,
    box_name: []const u8,
) Allocator.Error![]const []const u8 {
    return arena.dupe([]const u8, &.{
        vercel_bin,
        "--cwd",
        vercel_dir,
        "sandbox",
        "connect",
        "--workdir",
        workdir,
        box_name,
    });
}

/// Builds `vercel --cwd <vercel_dir> sandbox snapshot <box_name> [--stop] --expiration <exp>`.
pub noinline fn snapshotCreateArgv(
    arena: Allocator,
    vercel_dir: []const u8,
    box_name: []const u8,
    stop: bool,
    expiration: []const u8,
) Allocator.Error![]const []const u8 {
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.appendSlice(arena, &.{
        vercel_bin,
        "--cwd",
        vercel_dir,
        "sandbox",
        "snapshot",
        box_name,
    });
    if (stop) {
        try argv.append(arena, "--stop");
    }
    try argv.appendSlice(arena, &.{
        "--expiration",
        if (expiration.len > 0) expiration else "0",
    });
    return argv.toOwnedSlice(arena);
}

/// Builds `vercel --cwd <vercel_dir> sandbox snapshots delete <snap_id>`.
pub noinline fn snapshotDeleteArgv(
    arena: Allocator,
    vercel_dir: []const u8,
    snap_id: []const u8,
) Allocator.Error![]const []const u8 {
    return arena.dupe([]const u8, &.{
        vercel_bin,
        "--cwd",
        vercel_dir,
        "sandbox",
        "snapshots",
        "delete",
        snap_id,
    });
}

/// Builds `vercel --version`.
pub fn versionArgv(arena: Allocator) Allocator.Error![]const []const u8 {
    return arena.dupe([]const u8, &.{ vercel_bin, "--version" });
}

/// Builds `vercel whoami`.
pub fn whoamiArgv(arena: Allocator) Allocator.Error![]const []const u8 {
    return arena.dupe([]const u8, &.{ vercel_bin, "whoami" });
}

/// Builds `vercel teams ls`.
pub fn teamsLsArgv(arena: Allocator) Allocator.Error![]const []const u8 {
    return arena.dupe([]const u8, &.{ vercel_bin, "teams", "ls" });
}

/// Builds `vercel project list --scope <team>`.
pub fn projectsLsArgv(arena: Allocator, team: []const u8) Allocator.Error![]const []const u8 {
    return arena.dupe([]const u8, &.{ vercel_bin, "project", "list", "--scope", team });
}

/// Builds `vercel project create <project> --scope <team>`.
pub fn projectCreateArgv(arena: Allocator, team: []const u8, project: []const u8) Allocator.Error![]const []const u8 {
    return arena.dupe([]const u8, &.{ vercel_bin, "project", "create", project, "--scope", team });
}

/// Builds `vercel link --yes --scope <team> --project <project> --cwd <vercel_dir>`.
pub fn linkArgv(
    arena: Allocator,
    vercel_dir: []const u8,
    team: []const u8,
    project: []const u8,
) Allocator.Error![]const []const u8 {
    return arena.dupe([]const u8, &.{
        vercel_bin,
        "link",
        "--yes",
        "--scope",
        team,
        "--project",
        project,
        "--cwd",
        vercel_dir,
    });
}

/// Delegates `PATH` sanitization to `provider_resolve.sanitizePath` (single owner, R1.8).
pub fn sanitizePath(
    arena: Allocator,
    path_env: ?[]const u8,
    forbidden_roots: []const []const u8,
) Allocator.Error![]const u8 {
    return resolve_mod.sanitizePath(arena, path_env, forbidden_roots);
}

/// Resolves `vercel` to a trusted absolute executable path outside the current
/// workspace/checkout (`vercel-labs/fx/83`, R4.4), delegating to `provider_resolve`.
pub fn resolveTrustedVercelBin(
    arena: Allocator,
    path_env: ?[]const u8,
    forbidden_roots: []const []const u8,
) error{ FileNotFound, OutOfMemory }![]const u8 {
    return resolve_mod.resolveTrustedExecutable(arena, vercel_bin, path_env, forbidden_roots) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.FileNotFound,
    };
}

pub const PreparedCommand = struct {
    argv: []const []const u8,
    cwd: std.process.Child.Cwd,
    environ_map: std.process.Environ.Map,
};

/// Prepares a hardened Vercel CLI invocation with multiple forbidden roots
/// (`vercel-labs/fx/83`, `vercel-labs/fx/170`, R4.4).
pub noinline fn prepareCommandMultiForbidden(
    arena: Allocator,
    argv: []const []const u8,
    extra_forbidden_roots: []const []const u8,
) error{ FileNotFound, OutOfMemory }!PreparedCommand {
    if (argv.len == 0) return error.FileNotFound;

    var forbidden: std.ArrayList([]const u8) = .empty;
    const base_forbidden = try resolve_mod.workspaceForbiddenRoots(arena, null);
    try forbidden.appendSlice(arena, base_forbidden);
    for (extra_forbidden_roots) |extra| {
        if (extra.len == 0) continue;
        const extra_list = try resolve_mod.workspaceForbiddenRoots(arena, extra);
        try forbidden.appendSlice(arena, extra_list);
    }

    const raw_path = io_mod.getenv("PATH");
    const safe_path = try resolve_mod.sanitizePath(arena, raw_path, forbidden.items);

    const out_argv = if (std.mem.eql(u8, argv[0], vercel_bin)) blk: {
        const trusted = try resolveTrustedVercelBin(arena, safe_path, forbidden.items);
        const duped = try arena.alloc([]const u8, argv.len);
        duped[0] = trusted;
        if (argv.len > 1) @memcpy(duped[1..], argv[1..]);
        break :blk duped;
    } else argv;

    var env_map = io_mod.cloneEnvironMap(arena) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => std.process.Environ.Map.init(arena),
    };
    try env_map.put("PATH", safe_path);
    _ = env_map.swapRemove("VERCEL_ORG_ID");
    _ = env_map.swapRemove("VERCEL_PROJECT_ID");
    _ = env_map.swapRemove("VERCEL_TEAM_ID");

    return .{
        .argv = out_argv,
        .cwd = safeSpawnCwd(out_argv),
        .environ_map = env_map,
    };
}

/// Returns a safe cwd for spawning `vercel` (the linked `--cwd` directory at
/// `argv[2]` for `vercel --cwd <dir> sandbox ...` invocations, otherwise `/tmp`).
pub fn safeSpawnCwd(argv: []const []const u8) std.process.Child.Cwd {
    if (argv.len >= 4 and std.mem.eql(u8, argv[3], "sandbox") and argv[2].len > 0 and argv[2][0] == '/') {
        const zio = io_mod.getIo();
        if (std.Io.Dir.openDirAbsolute(zio, argv[2], .{})) |d| {
            var dir = d;
            dir.close(zio);
            return .{ .path = argv[2] };
        } else |_| {}
    }
    return .{ .path = "/tmp" };
}

/// Clones the process environment for a `vercel` CLI child while stripping
/// `VERCEL_ORG_ID`, `VERCEL_PROJECT_ID`, and `VERCEL_TEAM_ID` so ambient
/// overrides cannot redirect a pinned `--cwd` link snapshot (`vercel-labs/fx/212`).
pub fn sanitizedChildEnv(alloc: Allocator) !std.process.Environ.Map {
    var env_map = try io_mod.cloneEnvironMap(alloc);
    errdefer env_map.deinit();
    _ = env_map.swapRemove("VERCEL_ORG_ID");
    _ = env_map.swapRemove("VERCEL_PROJECT_ID");
    _ = env_map.swapRemove("VERCEL_TEAM_ID");
    return env_map;
}

pub noinline fn runCapturedMultiForbidden(
    alloc: Allocator,
    argv: []const []const u8,
    timeout_ms: i64,
    stdout_limit: usize,
    stderr_limit: usize,
    forbidden_roots: []const []const u8,
) !std.process.RunResult {
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const prepared = try prepareCommandMultiForbidden(arena_state.allocator(), argv, forbidden_roots);
    return process_group.run(alloc, io_mod.getIo(), .{
        .argv = prepared.argv,
        .cwd = prepared.cwd,
        .environ_map = &prepared.environ_map,
        .timeout = .{ .duration = .{ .raw = .fromMilliseconds(timeout_ms), .clock = .awake } },
        .stdout_limit = .limited(stdout_limit),
        .stderr_limit = .limited(stderr_limit),
    });
}

test "all Vercel CLI argvs use --cwd and never include --scope, --project, or env values" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const vercel_dir = "/Users/example/.fx/sandbox/vercel";

    const create = try createArgv(arena, vercel_dir, "fxs-0123456789ab", "snap_abc123", 30, 4);
    const copy = try copyArgv(arena, vercel_dir, "/tmp/h.sh", "fxs-0123456789ab", "/tmp/fx-sandbox/helper-abc.sh");
    const copy_down = try copyFromSandboxArgv(arena, vercel_dir, "fxs-0123456789ab", "/tmp/fx-sandbox/out/n1.tgz", "/tmp/local.tgz");
    const exec_a = try execArgv(arena, vercel_dir, "fxs-0123456789ab", &.{ "VERCEL_TOKEN", "MY_SECRET_1" }, &.{ "sh", "-c", "echo hi" });
    const extend = try extendArgv(arena, vercel_dir, "fxs-a1b2c3d4-0123456789ab", 30);
    const remove_many = try removeManyArgv(arena, vercel_dir, &.{ "fxs-a1b2c3d4-0123456789ab", "fxs-a1b2c3d4-fedcba987654" }, true);
    const list_p1 = try listArgv(arena, vercel_dir, "fxs-a1b2c3d4-", true, 50, null);
    const list_p2 = try listArgv(arena, vercel_dir, "fxs-a1b2c3d4-", true, 50, "cursor_tok");
    const connect = try connectArgv(arena, vercel_dir, "/repo", "fxs-a1b2c3d4-0123456789ab");
    const snap_c = try snapshotCreateArgv(arena, vercel_dir, "fxs-a1b2c3d4-0123456789ab", true, "0");
    const snap_d = try snapshotDeleteArgv(arena, vercel_dir, "snap_abc123");

    const all = [_][]const []const u8{ create, copy, copy_down, exec_a, extend, remove_many, list_p1, list_p2, connect, snap_c, snap_d };
    for (all) |argv| {
        try std.testing.expect(argv.len >= 5);
        try std.testing.expectEqualStrings("vercel", argv[0]);
        try std.testing.expectEqualStrings("--cwd", argv[1]);
        try std.testing.expectEqualStrings(vercel_dir, argv[2]);
        try std.testing.expectEqualStrings("sandbox", argv[3]);
        for (argv) |arg| {
            try std.testing.expect(!std.mem.eql(u8, arg, "--scope"));
            try std.testing.expect(!std.mem.eql(u8, arg, "--team"));
            try std.testing.expect(!std.mem.eql(u8, arg, "--project"));
            try std.testing.expect(!std.mem.eql(u8, arg, "VERCEL_TOKEN"));
        }
    }
}

test "resolveTrustedVercelBin rejects empty, relative, and checkout-local PATH entries (fx/83)" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const zio = io_mod.getIo();

    try tmp.dir.createDirPath(zio, "repo/node_modules/.bin");
    try tmp.dir.createDirPath(zio, "trusted/bin");
    try tmp.dir.createDirPath(zio, "symlink-bin");
    const repo_root = try io_mod.dirRealpathAlloc(arena, tmp.dir, "repo");
    const repo_bin = try io_mod.dirRealpathAlloc(arena, tmp.dir, "repo/node_modules/.bin");
    const trusted_bin = try io_mod.dirRealpathAlloc(arena, tmp.dir, "trusted/bin");
    const sym_bin = try io_mod.dirRealpathAlloc(arena, tmp.dir, "symlink-bin");

    const repo_vercel = try std.Io.Dir.path.join(arena, &.{ repo_bin, "vercel" });
    const trusted_vercel = try std.Io.Dir.path.join(arena, &.{ trusted_bin, "vercel" });
    {
        var f1 = try std.Io.Dir.createFileAbsolute(zio, repo_vercel, .{ .truncate = true, .permissions = .fromMode(0o755) });
        defer f1.close(zio);
        try f1.writeStreamingAll(zio, "#!/bin/sh\nexit 0\n");
    }
    {
        var f2 = try std.Io.Dir.createFileAbsolute(zio, trusted_vercel, .{ .truncate = true, .permissions = .fromMode(0o755) });
        defer f2.close(zio);
        try f2.writeStreamingAll(zio, "#!/bin/sh\nexit 0\n");
    }
    try tmp.dir.symLink(zio, repo_vercel, "symlink-bin/vercel", .{ .is_directory = false });

    const hostile_path = try arena.print(":.:./node_modules/.bin:{s}:{s}:{s}", .{ repo_bin, sym_bin, trusted_bin });
    const cleaned = try sanitizePath(arena, hostile_path, &.{repo_root});
    try std.testing.expect(std.mem.find(u8, cleaned, repo_bin) == null);
    try std.testing.expect(std.mem.find(u8, cleaned, "./node_modules") == null);
    try std.testing.expect(std.mem.find(u8, cleaned, trusted_bin) != null);
    const resolved = try resolveTrustedVercelBin(arena, hostile_path, &.{repo_root});
    try std.testing.expectEqualStrings(trusted_vercel, resolved);

    const only_hostile = try arena.print(":.:{s}:{s}", .{ repo_bin, sym_bin });
    try std.testing.expectError(error.FileNotFound, resolveTrustedVercelBin(arena, only_hostile, &.{repo_root}));

    // prepareCommandMultiForbidden excludes an explicit --root checkout (fx/83).
    {
        const prep = prepareCommandMultiForbidden(arena, &.{"/bin/echo"}, &.{repo_root}) catch unreachable;
        const p = prep.environ_map.get("PATH") orelse "";
        try std.testing.expect(std.mem.find(u8, p, repo_bin) == null);
    }
}

test "sanitizedChildEnv strips VERCEL_ORG_ID, VERCEL_PROJECT_ID, and VERCEL_TEAM_ID (fx/212)" {
    var env_src = std.process.Environ.Map.init(std.testing.allocator);
    defer env_src.deinit();
    try env_src.put("PATH", "/usr/bin:/bin");
    try env_src.put("VERCEL_ORG_ID", "team_attacker");
    try env_src.put("VERCEL_PROJECT_ID", "prj_attacker");
    try env_src.put("VERCEL_TEAM_ID", "team_attacker");
    try env_src.put("KEEP_ME", "yes");

    const prev = io_mod.environMap();
    io_mod.setEnvironMap(&env_src);
    defer if (prev) |p| io_mod.setEnvironMap(p) else io_mod.resetEnvironForTest();

    var cleaned = try sanitizedChildEnv(std.testing.allocator);
    defer cleaned.deinit();
    try std.testing.expect(cleaned.get("VERCEL_ORG_ID") == null);
    try std.testing.expect(cleaned.get("VERCEL_PROJECT_ID") == null);
    try std.testing.expect(cleaned.get("VERCEL_TEAM_ID") == null);
    try std.testing.expectEqualStrings("yes", cleaned.get("KEEP_ME").?);
}
