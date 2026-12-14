//! Pure Vercel Sandbox CLI argv builders and subprocess helpers.
//!
//! Every Vercel step uses `vercel --cwd ~/.fx/sandbox/vercel sandbox ...` with
//! no `--scope` and no `--project` (R6.3), and every spawn goes through
//! `src/core/shared/process_group.zig` (`check-process-door-boundary.sh`).
//! Environment variable values never appear in argv (`--env NAME` only).
const std = @import("std");
const io_mod = @import("../shared/io.zig");
const process_group = @import("../shared/process_group.zig");

const Allocator = std.mem.Allocator;

pub const vercel_bin = "vercel";
pub const default_timeout_arg = "30m";
pub const create_timeout_ms: i64 = 60_000;
pub const copy_timeout_ms: i64 = 120_000;
pub const extend_timeout_ms: i64 = 30_000;
pub const remove_timeout_ms: i64 = 30_000;

const forbidden_env_names = [_][]const u8{
    "VERCEL_TOKEN",
    "VERCEL_AUTH_TOKEN",
    "VERCEL_OIDC_TOKEN",
};

pub fn isForbiddenEnvName(name: []const u8) bool {
    for (forbidden_env_names) |forbidden| {
        if (std.mem.eql(u8, name, forbidden)) return true;
    }
    return false;
}

/// Validates an environment variable name passed via `--env NAME`.
pub fn isValidEnvName(name: []const u8) bool {
    if (name.len == 0 or name.len > 64) return false;
    if (isForbiddenEnvName(name)) return false;
    for (name, 0..) |c, i| {
        const ok = if (i == 0)
            (std.ascii.isAlphabetic(c) or c == '_')
        else
            (std.ascii.isAlphanumeric(c) or c == '_');
        if (!ok) return false;
    }
    return true;
}

/// Builds `vercel --cwd <vercel_dir> sandbox create --name <name> --non-persistent --timeout 30m [--vcpus <V>] --tag fx-sandbox=1`.
pub fn createArgv(
    arena: Allocator,
    vercel_dir: []const u8,
    box_name: []const u8,
    vcpus: ?u8,
) Allocator.Error![]const []const u8 {
    var argv: std.ArrayList([]const u8) = .empty;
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
        default_timeout_arg,
    });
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
pub fn copyArgv(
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

/// Builds `vercel --cwd <vercel_dir> sandbox exec [--env NAME]... <box_name> -- setsid sh <helper_path> run <nonce> <cwd> <command>`.
/// Only variable names are placed in argv; values stay in the process environment.
pub fn execRunArgv(
    arena: Allocator,
    vercel_dir: []const u8,
    box_name: []const u8,
    env_names: []const []const u8,
    helper_path: []const u8,
    nonce: []const u8,
    remote_cwd: []const u8,
    command: []const u8,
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
        if (!isValidEnvName(name)) continue;
        // Pass `--env NAME` only when the variable is actually set in our environment
        // so the CLI does not emit unset-variable warnings.
        if (io_mod.getenv(name) == null) continue;
        try argv.appendSlice(arena, &.{ "--env", name });
    }
    try argv.appendSlice(arena, &.{
        box_name,
        "--",
        "setsid",
        "sh",
        helper_path,
        "run",
        nonce,
        remote_cwd,
        command,
    });
    return argv.toOwnedSlice(arena);
}

/// Builds `vercel --cwd <vercel_dir> sandbox exec <box_name> -- sh <helper_path> kill <nonce>`.
pub fn execKillArgv(
    arena: Allocator,
    vercel_dir: []const u8,
    box_name: []const u8,
    helper_path: []const u8,
    nonce: []const u8,
) Allocator.Error![]const []const u8 {
    return arena.dupe([]const u8, &.{
        vercel_bin,
        "--cwd",
        vercel_dir,
        "sandbox",
        "exec",
        box_name,
        "--",
        "sh",
        helper_path,
        "kill",
        nonce,
    });
}

/// Builds `vercel --cwd <vercel_dir> sandbox extend <box_name> 30m`.
pub fn extendArgv(
    arena: Allocator,
    vercel_dir: []const u8,
    box_name: []const u8,
) Allocator.Error![]const []const u8 {
    return arena.dupe([]const u8, &.{
        vercel_bin,
        "--cwd",
        vercel_dir,
        "sandbox",
        "extend",
        box_name,
        default_timeout_arg,
    });
}

/// Builds `vercel --cwd <vercel_dir> sandbox remove --delete-orphan-snapshots <box_name>`.
pub fn removeArgv(
    arena: Allocator,
    vercel_dir: []const u8,
    box_name: []const u8,
) Allocator.Error![]const []const u8 {
    return arena.dupe([]const u8, &.{
        vercel_bin,
        "--cwd",
        vercel_dir,
        "sandbox",
        "remove",
        "--delete-orphan-snapshots",
        box_name,
    });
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

pub fn runCaptured(alloc: Allocator, argv: []const []const u8, timeout_ms: i64) !std.process.RunResult {
    var env_map = try sanitizedChildEnv(alloc);
    defer env_map.deinit();
    return process_group.run(alloc, io_mod.getIo(), .{
        .argv = argv,
        .environ_map = &env_map,
        .timeout = .{ .duration = .{ .raw = .fromMilliseconds(timeout_ms), .clock = .awake } },
        .stdout_limit = .limited(256 * 1024),
        .stderr_limit = .limited(256 * 1024),
    });
}

test "all Vercel CLI argvs use --cwd and never include --scope, --project, or env values" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const vercel_dir = "/Users/example/.fx/sandbox/vercel";

    const create = try createArgv(arena, vercel_dir, "fxs-0123456789ab", 4);
    const copy = try copyArgv(arena, vercel_dir, "/tmp/h.sh", "fxs-0123456789ab", "/tmp/fx-sandbox/helper-abc.sh");
    const exec_run = try execRunArgv(arena, vercel_dir, "fxs-0123456789ab", &.{"VERCEL_TOKEN"}, "/tmp/fx-sandbox/helper-abc.sh", "nonce1", "/repo", "echo hi");
    const exec_kill = try execKillArgv(arena, vercel_dir, "fxs-0123456789ab", "/tmp/fx-sandbox/helper-abc.sh", "nonce1");
    const extend = try extendArgv(arena, vercel_dir, "fxs-0123456789ab");
    const remove = try removeArgv(arena, vercel_dir, "fxs-0123456789ab");

    const all = [_][]const []const u8{ create, copy, exec_run, exec_kill, extend, remove };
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
    try std.testing.expect(!isValidEnvName("VERCEL_TOKEN"));
    try std.testing.expect(!isValidEnvName("VERCEL_AUTH_TOKEN"));
    try std.testing.expect(!isValidEnvName("VERCEL_OIDC_TOKEN"));
    try std.testing.expect(!isValidEnvName("FOO=bar"));
    try std.testing.expect(isValidEnvName("MY_SECRET_1"));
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
