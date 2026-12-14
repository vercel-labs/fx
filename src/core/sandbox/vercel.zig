//! Pure Vercel Sandbox CLI argv builders and subprocess helpers.
//!
//! Every Vercel step uses `vercel --cwd ~/.fx/sandbox/vercel sandbox ...` with
//! no `--scope` and no `--project` (R6.3), and every spawn goes through
//! `src/core/shared/process_group.zig` (`check-process-door-boundary.sh`).
//! Environment variable values never appear in argv (`--env NAME` only).
const std = @import("std");
const builtin = @import("builtin");
const io_mod = @import("../shared/io.zig");
const process_group = @import("../shared/process_group.zig");
const copy_scope = @import("../runner/copy_scope.zig");

const Allocator = std.mem.Allocator;

const vercel_bin = "vercel";
pub const default_timeout_arg = "30m";
pub const create_timeout_ms: i64 = 60_000;
pub const copy_timeout_ms: i64 = 300_000;
pub const apply_timeout_ms: i64 = 120_000;
pub const patch_timeout_ms: i64 = 120_000;
pub const tar_timeout_ms: i64 = 300_000;
pub const extend_timeout_ms: i64 = 30_000;
pub const list_timeout_ms: i64 = 30_000;
pub const sweep_timeout_ms: i64 = 5_000;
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

/// Filters a `PATH` string, dropping empty (POSIX `.`), relative, and
/// checkout-controlled entries so neither `vercel` lookup nor `#!/usr/bin/env`
/// inside `vercel` can run a repository-local binary (`vercel-labs/fx/83`, R4.4).
pub fn sanitizePath(
    arena: Allocator,
    path_env: ?[]const u8,
    forbidden_roots: []const []const u8,
) Allocator.Error![]const u8 {
    const raw_path = path_env orelse return "";
    var real_forbidden: std.ArrayList([]const u8) = .empty;
    for (forbidden_roots) |root| {
        if (root.len == 0) continue;
        const real = io_mod.realpathAlloc(arena, root) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => root,
        };
        if (real.len > 0 and real[0] == '/') {
            try real_forbidden.append(arena, real);
        }
    }

    var out: std.Io.Writer.Allocating = .init(arena);
    var first = true;
    var it = std.mem.splitScalar(u8, raw_path, ':');
    while (it.next()) |entry| {
        if (entry.len == 0 or entry[0] != '/') continue;
        const real_entry = io_mod.realpathAlloc(arena, entry) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => continue,
        };
        if (isInsideForbidden(real_forbidden.items, real_entry)) continue;
        if (!first) out.writer.writeByte(':') catch return error.OutOfMemory;
        out.writer.writeAll(real_entry) catch return error.OutOfMemory;
        first = false;
    }
    return out.toOwnedSlice();
}

/// Resolves `vercel` to a trusted absolute executable path outside the current
/// workspace/checkout (`vercel-labs/fx/83`, R4.4).
/// Rejects empty, relative (`./bin`, `node_modules/.bin`), and workspace-local
/// `PATH` entries, as well as symlinks whose realpath lands inside the checkout.
pub fn resolveTrustedVercelBin(
    arena: Allocator,
    path_env: ?[]const u8,
    forbidden_roots: []const []const u8,
) error{ FileNotFound, OutOfMemory }![]const u8 {
    if (comptime builtin.target.os.tag == .wasi) return error.FileNotFound;
    const safe_path = try sanitizePath(arena, path_env, forbidden_roots);
    if (safe_path.len == 0) return error.FileNotFound;

    var real_forbidden: std.ArrayList([]const u8) = .empty;
    for (forbidden_roots) |root| {
        if (root.len == 0) continue;
        const real = io_mod.realpathAlloc(arena, root) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => root,
        };
        if (real.len > 0 and real[0] == '/') {
            try real_forbidden.append(arena, real);
        }
    }

    const zio = io_mod.getIo();
    var it = std.mem.splitScalar(u8, safe_path, ':');
    while (it.next()) |real_entry| {
        if (real_entry.len == 0 or real_entry[0] != '/') continue;
        const candidate = try std.Io.Dir.path.join(arena, &.{ real_entry, vercel_bin });
        const real_candidate = io_mod.realpathAlloc(arena, candidate) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => continue,
        };
        if (isInsideForbidden(real_forbidden.items, real_candidate)) continue;

        const st = std.Io.Dir.cwd().statFile(zio, real_candidate, .{}) catch continue;
        if (st.kind != .file) continue;
        std.Io.Dir.accessAbsolute(zio, real_candidate, .{ .execute = true }) catch continue;
        return real_candidate;
    }
    return error.FileNotFound;
}

fn isInsideForbidden(forbidden_roots: []const []const u8, path: []const u8) bool {
    if (forbidden_roots.len == 0) return false;
    return copy_scope.covers(.{ .folders = forbidden_roots }, path);
}

pub const PreparedCommand = struct {
    argv: []const []const u8,
    cwd: std.process.Child.Cwd,
    environ_map: std.process.Environ.Map,
};

threadlocal var scoped_forbidden_root: ?[]const u8 = null;

pub const ForbiddenRootGuard = struct {
    prev: ?[]const u8,

    pub fn deinit(self: ForbiddenRootGuard) void {
        scoped_forbidden_root = self.prev;
    }
};

/// Excludes `root` (and its enclosing git root, if any) from `vercel` CLI
/// resolution for every `prepareCommand` / `runCaptured` call on this thread
/// until `deinit()` runs (`vercel-labs/fx/83`, `vercel-labs/fx/170`).
pub fn forbidRoot(root: ?[]const u8) ForbiddenRootGuard {
    const prev = scoped_forbidden_root;
    scoped_forbidden_root = root;
    return .{ .prev = prev };
}

fn appendForbiddenRoot(arena: Allocator, forbidden: *std.ArrayList([]const u8), root: []const u8) Allocator.Error!void {
    if (root.len == 0) return;
    const real = io_mod.realpathAlloc(arena, root) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => root,
    };
    try forbidden.append(arena, real);
    if (findGitRootNoSubprocess(real)) |git_root| {
        if (!std.mem.eql(u8, git_root, real)) {
            try forbidden.append(arena, git_root);
        }
    }
}

/// Prepares a hardened Vercel CLI invocation: resolves `argv[0]` to a trusted
/// absolute binary outside the checkout, sets a safe cwd (`~/.fx/sandbox/vercel`
/// or `/tmp`), and strips empty/relative/workspace entries from child `PATH` so
/// `#!/usr/bin/env node` inside `vercel` cannot execute a repo-local binary.
pub fn prepareCommand(
    arena: Allocator,
    argv: []const []const u8,
    extra_forbidden_root: ?[]const u8,
) error{ FileNotFound, OutOfMemory }!PreparedCommand {
    if (argv.len == 0) return error.FileNotFound;

    var forbidden: std.ArrayList([]const u8) = .empty;
    if (io_mod.realpathAlloc(arena, ".")) |cwd_real| {
        try appendForbiddenRoot(arena, &forbidden, cwd_real);
    } else |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {},
    }
    if (scoped_forbidden_root) |scoped| {
        try appendForbiddenRoot(arena, &forbidden, scoped);
    }
    if (extra_forbidden_root) |extra| {
        try appendForbiddenRoot(arena, &forbidden, extra);
    }

    const raw_path = io_mod.getenv("PATH");
    const safe_path = try sanitizePath(arena, raw_path, forbidden.items);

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

/// Walks up parent directories looking for `.git` without spawning git.
fn findGitRootNoSubprocess(start: []const u8) ?[]const u8 {
    const zio = io_mod.getIo();
    var current = start;
    while (current.len > 0) {
        var dir = std.Io.Dir.openDirAbsolute(zio, current, .{}) catch return null;
        defer dir.close(zio);
        if (dir.access(zio, ".git", .{})) |_| {
            return current;
        } else |_| {}
        const parent = std.Io.Dir.path.dirname(current) orelse return null;
        if (std.mem.eql(u8, parent, current)) return null;
        current = parent;
    }
    return null;
}

/// Returns a safe cwd for spawning `vercel` (the linked `--cwd` directory at
/// `argv[2]` for `vercel --cwd <dir> sandbox ...` invocations, otherwise `/tmp`),
/// avoiding running `vercel` with an untrusted repository checkout as its OS cwd.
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

pub fn runCaptured(alloc: Allocator, argv: []const []const u8, timeout_ms: i64) !std.process.RunResult {
    return runCapturedLimitedWithForbidden(alloc, argv, timeout_ms, 256 * 1024, 256 * 1024, null);
}

pub fn runCapturedWithForbidden(
    alloc: Allocator,
    argv: []const []const u8,
    timeout_ms: i64,
    extra_forbidden_root: ?[]const u8,
) !std.process.RunResult {
    return runCapturedLimitedWithForbidden(alloc, argv, timeout_ms, 256 * 1024, 256 * 1024, extra_forbidden_root);
}

pub fn runCapturedLimited(
    alloc: Allocator,
    argv: []const []const u8,
    timeout_ms: i64,
    stdout_limit: usize,
    stderr_limit: usize,
) !std.process.RunResult {
    return runCapturedLimitedWithForbidden(alloc, argv, timeout_ms, stdout_limit, stderr_limit, null);
}

pub fn runCapturedLimitedWithForbidden(
    alloc: Allocator,
    argv: []const []const u8,
    timeout_ms: i64,
    stdout_limit: usize,
    stderr_limit: usize,
    extra_forbidden_root: ?[]const u8,
) !std.process.RunResult {
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const prepared = try prepareCommand(arena_state.allocator(), argv, extra_forbidden_root);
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

    // Create executable fake `vercel` inside repo AND inside trusted/bin.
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
    // Also create a symlink outside repo pointing to repo's vercel.
    try tmp.dir.symLink(zio, repo_vercel, "symlink-bin/vercel", .{ .is_directory = false });

    const hostile_path = try arena.print(":.:./node_modules/.bin:{s}:{s}:{s}", .{ repo_bin, sym_bin, trusted_bin });
    const cleaned = try sanitizePath(arena, hostile_path, &.{repo_root});
    try std.testing.expect(std.mem.find(u8, cleaned, repo_bin) == null);
    try std.testing.expect(std.mem.find(u8, cleaned, "./node_modules") == null);
    try std.testing.expect(std.mem.find(u8, cleaned, trusted_bin) != null);
    const resolved = try resolveTrustedVercelBin(arena, hostile_path, &.{repo_root});
    try std.testing.expectEqualStrings(trusted_vercel, resolved);

    // Without a trusted entry, returns FileNotFound instead of falling back to repo-local binary.
    const only_hostile = try arena.print(":.:{s}:{s}", .{ repo_bin, sym_bin });
    try std.testing.expectError(error.FileNotFound, resolveTrustedVercelBin(arena, only_hostile, &.{repo_root}));

    // Scoped forbidRoot excludes an explicit --root checkout in prepareCommand (fx/83).
    {
        const guard = forbidRoot(repo_root);
        defer guard.deinit();
        const prep = prepareCommand(arena, &.{"/bin/echo"}, null) catch unreachable;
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
