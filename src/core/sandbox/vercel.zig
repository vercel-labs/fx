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
pub const copy_timeout_ms: i64 = 300_000;
pub const apply_timeout_ms: i64 = 120_000;
pub const patch_timeout_ms: i64 = 120_000;
pub const tar_timeout_ms: i64 = 300_000;
pub const extend_timeout_ms: i64 = 30_000;
pub const list_timeout_ms: i64 = 30_000;
pub const remove_timeout_ms: i64 = 30_000;
pub const status_cli_timeout_ms: i64 = 10_000;
pub const max_patch_stdout_bytes: usize = 64 * 1024 * 1024;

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

/// Builds `vercel --cwd <vercel_dir> sandbox copy <box_name>:<remote_path> <local_path>`.
pub fn copyFromSandboxArgv(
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

pub const ExecRunParams = struct {
    vercel_dir: []const u8,
    box_name: []const u8,
    env_names: []const []const u8,
    helper_path: []const u8,
    nonce: []const u8,
    expected_gen: u64 = 0,
    top: []const u8,
    remote_cwd: []const u8,
    want_sha: []const u8 = "-",
    want_tree: []const u8 = "-",
    no_copy: bool = true,
    command: []const u8,
};

/// Builds `vercel --cwd <vercel_dir> sandbox exec [--env NAME]... <box_name> -- setsid sh <helper_path> run <nonce> <gen> <top> <cwd> <sha> <tree> <no_copy> <command>`.
/// Only variable names are placed in argv; values stay in the process environment.
pub fn execRunArgv(
    arena: Allocator,
    params: ExecRunParams,
) Allocator.Error![]const []const u8 {
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.appendSlice(arena, &.{
        vercel_bin,
        "--cwd",
        params.vercel_dir,
        "sandbox",
        "exec",
    });
    for (params.env_names) |name| {
        if (!isValidEnvName(name)) continue;
        // Pass `--env NAME` only when the variable is actually set in our environment
        // so the CLI does not emit unset-variable warnings.
        if (io_mod.getenv(name) == null) continue;
        try argv.appendSlice(arena, &.{ "--env", name });
    }
    try argv.appendSlice(arena, &.{
        params.box_name,
        "--",
        "setsid",
        "sh",
        params.helper_path,
        "run",
        params.nonce,
        try arena.print("{d}", .{params.expected_gen}),
        params.top,
        params.remote_cwd,
        params.want_sha,
        params.want_tree,
        if (params.no_copy) "1" else "0",
        params.command,
    });
    return argv.toOwnedSlice(arena);
}

/// Builds `vercel --cwd <vercel_dir> sandbox exec <box_name> -- sh <helper_path> apply ...`.
pub fn execApplyArgv(
    arena: Allocator,
    vercel_dir: []const u8,
    box_name: []const u8,
    helper_path: []const u8,
    nonce: []const u8,
    top: []const u8,
    sha: []const u8,
    tree: []const u8,
    cwip: []const u8,
    origin: []const u8,
    payload_remote: []const u8,
    force: bool,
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
        "apply",
        nonce,
        top,
        sha,
        tree,
        cwip,
        if (origin.len > 0) origin else "-",
        payload_remote,
        if (force) "1" else "0",
    });
}

/// Builds `vercel --cwd <vercel_dir> sandbox exec <box_name> -- sh <helper_path> apply-plain ...`.
pub fn execApplyPlainArgv(
    arena: Allocator,
    vercel_dir: []const u8,
    box_name: []const u8,
    helper_path: []const u8,
    nonce: []const u8,
    top: []const u8,
    digest: []const u8,
    base_digest: []const u8,
    payload_remote: []const u8,
    force: bool,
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
        "apply-plain",
        nonce,
        top,
        digest,
        base_digest,
        payload_remote,
        if (force) "1" else "0",
    });
}

pub const ExecRunPlainParams = struct {
    vercel_dir: []const u8,
    box_name: []const u8,
    env_names: []const []const u8,
    helper_path: []const u8,
    nonce: []const u8,
    expected_gen: u64 = 0,
    top: []const u8,
    remote_cwd: []const u8,
    want_digest: []const u8 = "-",
    command: []const u8,
};

/// Builds `vercel --cwd <vercel_dir> sandbox exec [--env NAME]... <box_name> -- setsid sh <helper_path> run-plain ...`.
pub fn execRunPlainArgv(
    arena: Allocator,
    params: ExecRunPlainParams,
) Allocator.Error![]const []const u8 {
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.appendSlice(arena, &.{
        vercel_bin,
        "--cwd",
        params.vercel_dir,
        "sandbox",
        "exec",
    });
    for (params.env_names) |name| {
        if (!isValidEnvName(name)) continue;
        if (io_mod.getenv(name) == null) continue;
        try argv.appendSlice(arena, &.{ "--env", name });
    }
    try argv.appendSlice(arena, &.{
        params.box_name,
        "--",
        "setsid",
        "sh",
        params.helper_path,
        "run-plain",
        params.nonce,
        try arena.print("{d}", .{params.expected_gen}),
        params.top,
        params.remote_cwd,
        params.want_digest,
        params.command,
    });
    return argv.toOwnedSlice(arena);
}

/// Builds `vercel --cwd <vercel_dir> sandbox exec <box_name> -- sh <helper_path> patch <nonce> <top>`.
pub fn execPatchArgv(
    arena: Allocator,
    vercel_dir: []const u8,
    box_name: []const u8,
    helper_path: []const u8,
    nonce: []const u8,
    top: []const u8,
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
        "patch",
        nonce,
        top,
    });
}

/// Builds `vercel --cwd <vercel_dir> sandbox exec <box_name> -- sh <helper_path> mark <nonce> <top> <expected_tree>`.
pub fn execMarkArgv(
    arena: Allocator,
    vercel_dir: []const u8,
    box_name: []const u8,
    helper_path: []const u8,
    nonce: []const u8,
    top: []const u8,
    expected_tree: []const u8,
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
        "mark",
        nonce,
        top,
        expected_tree,
    });
}

/// Builds `vercel --cwd <vercel_dir> sandbox exec <box_name> -- sh <helper_path> tar <nonce> <base_dir> <out_remote> <optional> <paths...>`.
pub fn execTarArgv(
    arena: Allocator,
    vercel_dir: []const u8,
    box_name: []const u8,
    helper_path: []const u8,
    nonce: []const u8,
    base_dir: []const u8,
    out_remote: []const u8,
    optional: bool,
    paths: []const []const u8,
) Allocator.Error![]const []const u8 {
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.appendSlice(arena, &.{
        vercel_bin,
        "--cwd",
        vercel_dir,
        "sandbox",
        "exec",
        box_name,
        "--",
        "sh",
        helper_path,
        "tar",
        nonce,
        base_dir,
        out_remote,
        if (optional) "1" else "0",
    });
    try argv.appendSlice(arena, paths);
    return argv.toOwnedSlice(arena);
}

/// Builds `vercel --cwd <vercel_dir> sandbox exec <box_name> -- sh <helper_path> rmtmp <remote_path>`.
pub fn execRmTmpArgv(
    arena: Allocator,
    vercel_dir: []const u8,
    box_name: []const u8,
    helper_path: []const u8,
    remote_path: []const u8,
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
        "rmtmp",
        remote_path,
    });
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
    return removeManyArgv(arena, vercel_dir, &.{box_name});
}

/// Builds `vercel --cwd <vercel_dir> sandbox remove --delete-orphan-snapshots <name1> [<name2>...]`.
pub fn removeManyArgv(
    arena: Allocator,
    vercel_dir: []const u8,
    names: []const []const u8,
) Allocator.Error![]const []const u8 {
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.appendSlice(arena, &.{
        vercel_bin,
        "--cwd",
        vercel_dir,
        "sandbox",
        "remove",
        "--delete-orphan-snapshots",
    });
    try argv.appendSlice(arena, names);
    return argv.toOwnedSlice(arena);
}

/// Builds `vercel --cwd <vercel_dir> sandbox list --all --name-prefix <prefix> --limit 50 [--cursor <cursor>]`.
pub fn listArgv(
    arena: Allocator,
    vercel_dir: []const u8,
    name_prefix: []const u8,
    cursor: ?[]const u8,
) Allocator.Error![]const []const u8 {
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.appendSlice(arena, &.{
        vercel_bin,
        "--cwd",
        vercel_dir,
        "sandbox",
        "list",
        "--all",
        "--name-prefix",
        name_prefix,
        "--limit",
        "50",
    });
    if (cursor) |c| {
        try argv.appendSlice(arena, &.{ "--cursor", c });
    }
    return argv.toOwnedSlice(arena);
}

/// Builds `vercel --cwd <vercel_dir> sandbox connect --workdir <workdir> <box_name>`.
pub fn connectArgv(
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

/// Builds `vercel --version`.
pub fn versionArgv(arena: Allocator) Allocator.Error![]const []const u8 {
    return arena.dupe([]const u8, &.{ vercel_bin, "--version" });
}

/// Builds `vercel whoami`.
pub fn whoamiArgv(arena: Allocator) Allocator.Error![]const []const u8 {
    return arena.dupe([]const u8, &.{ vercel_bin, "whoami" });
}

pub fn runCaptured(alloc: Allocator, argv: []const []const u8, timeout_ms: i64) !std.process.RunResult {
    return runCapturedLimited(alloc, argv, timeout_ms, 256 * 1024, 256 * 1024);
}

pub fn runCapturedLimited(
    alloc: Allocator,
    argv: []const []const u8,
    timeout_ms: i64,
    stdout_limit: usize,
    stderr_limit: usize,
) !std.process.RunResult {
    return process_group.run(alloc, io_mod.getIo(), .{
        .argv = argv,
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

    const create = try createArgv(arena, vercel_dir, "fxs-0123456789ab", 4);
    const copy = try copyArgv(arena, vercel_dir, "/tmp/h.sh", "fxs-0123456789ab", "/tmp/fx-sandbox/helper-abc.sh");
    const copy_down = try copyFromSandboxArgv(arena, vercel_dir, "fxs-0123456789ab", "/tmp/fx-sandbox/out/n1.tgz", "/tmp/local.tgz");
    const exec_run = try execRunArgv(arena, .{
        .vercel_dir = vercel_dir,
        .box_name = "fxs-0123456789ab",
        .env_names = &.{"VERCEL_TOKEN"},
        .helper_path = "/tmp/fx-sandbox/helper-abc.sh",
        .nonce = "nonce1",
        .top = "/repo",
        .remote_cwd = "/repo",
        .command = "echo hi",
    });
    const exec_apply = try execApplyArgv(arena, vercel_dir, "fxs-0123456789ab", "/tmp/fx-sandbox/helper-abc.sh", "n1", "/repo", "sha", "tree", "cwip", "-", "/tmp/fx-sandbox/in/n1.tar", false);
    const exec_patch = try execPatchArgv(arena, vercel_dir, "fxs-0123456789ab", "/tmp/fx-sandbox/helper-abc.sh", "n1", "/repo");
    const exec_mark = try execMarkArgv(arena, vercel_dir, "fxs-0123456789ab", "/tmp/fx-sandbox/helper-abc.sh", "n1", "/repo", "tree");
    const exec_tar = try execTarArgv(arena, vercel_dir, "fxs-0123456789ab", "/tmp/fx-sandbox/helper-abc.sh", "n1", "/repo", "/tmp/fx-sandbox/out/n1.tgz", false, &.{"zig-out/bin"});
    const exec_kill = try execKillArgv(arena, vercel_dir, "fxs-0123456789ab", "/tmp/fx-sandbox/helper-abc.sh", "nonce1");
    const extend = try extendArgv(arena, vercel_dir, "fxs-a1b2c3d4-0123456789ab");
    const remove = try removeArgv(arena, vercel_dir, "fxs-a1b2c3d4-0123456789ab");
    const remove_many = try removeManyArgv(arena, vercel_dir, &.{ "fxs-a1b2c3d4-0123456789ab", "fxs-a1b2c3d4-fedcba987654" });
    const list_p1 = try listArgv(arena, vercel_dir, "fxs-a1b2c3d4-", null);
    const list_p2 = try listArgv(arena, vercel_dir, "fxs-a1b2c3d4-", "cursor_tok");
    const connect = try connectArgv(arena, vercel_dir, "/repo", "fxs-a1b2c3d4-0123456789ab");

    const all = [_][]const []const u8{ create, copy, copy_down, exec_run, exec_apply, exec_patch, exec_mark, exec_tar, exec_kill, extend, remove, remove_many, list_p1, list_p2, connect };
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
