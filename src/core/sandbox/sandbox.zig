//! Front door for `fx sandbox` (`RULES.md` R1.7).
//!
//! Exposes:
//! - CLI dispatch (`runCli`) for `fx sandbox run|push|diff|pull ...`
//! - Linked team/project destination reading (`readLinkDestination`, `readLink`, `unlinkedAgentMessage`)
//! - Remote launch command construction (`buildRemoteLaunch`) so the agent's
//!   shell tool runs through `fx sandbox run` (single code path, R1.4)
//! - Process owner identity (`processOwnerId`) for `FX_SANDBOX_OWNER`
const std = @import("std");
const self_exe = @import("../shared/self_exe.zig");
const archive_mod = @import("archive.zig");
const git_ops_mod = @import("git_ops.zig");
const link_mod = @import("link.zig");
const list_parse_mod = @import("list_parse.zig");
const manage_mod = @import("manage.zig");
const markers_mod = @import("markers.zig");
const plain_mod = @import("plain.zig");
const run_mod = @import("run.zig");
const state_mod = @import("state.zig");
const sweep_mod = @import("sweep.zig");
const sync_mod = @import("sync.zig");
const vercel_mod = @import("vercel.zig");

const Allocator = std.mem.Allocator;

pub const IoCallbacks = sync_mod.IoCallbacks;
pub const LinkInfo = link_mod.LinkInfo;
pub const processOwnerId = state_mod.processOwnerId;
pub const deleteEnvLocal = link_mod.deleteEnvLocal;
pub const readLink = link_mod.readLink;
pub const readLinkDestination = link_mod.destinationKey;
pub const unlinkedAgentMessage = link_mod.unlinkedAgentMessage;

pub const RemoteLaunchOptions = struct {
    workspace_root: []const u8,
    cwd: []const u8,
    command: []const u8,
    env_names: []const []const u8 = &.{},
    /// Approved remote destination pinned from admission through execution
    /// (`vercel-labs/fx/212`).
    expected_destination: ?[]const u8 = null,
};

/// Builds the `/bin/sh -c` launch string that runs `command` through
/// `fx sandbox run`. Uses `self_exe.programPath()` when available, falling back
/// to `FX_BIN` or `fx` on `PATH` (for libfx Node addon hosts).
pub fn buildRemoteLaunch(arena: Allocator, opts: RemoteLaunchOptions) Allocator.Error![]u8 {
    const exe_path = resolveFxExecutable();
    var out: std.Io.Writer.Allocating = .init(arena);
    const w = &out.writer;
    if (opts.expected_destination) |dest| {
        if (dest.len > 0) {
            w.writeAll("FX_SANDBOX_EXPECTED_DESTINATION=") catch return error.OutOfMemory;
            run_mod.writePosixSingleQuoted(w, dest) catch return error.OutOfMemory;
            w.writeAll(" ") catch return error.OutOfMemory;
        }
    }
    run_mod.writePosixSingleQuoted(w, exe_path) catch return error.OutOfMemory;
    w.writeAll(" sandbox run --root ") catch return error.OutOfMemory;
    run_mod.writePosixSingleQuoted(w, opts.workspace_root) catch return error.OutOfMemory;
    w.writeAll(" --cwd ") catch return error.OutOfMemory;
    run_mod.writePosixSingleQuoted(w, opts.cwd) catch return error.OutOfMemory;
    for (opts.env_names) |name| {
        if (!vercel_mod.isValidEnvName(name)) continue;
        w.writeAll(" --env ") catch return error.OutOfMemory;
        run_mod.writePosixSingleQuoted(w, name) catch return error.OutOfMemory;
    }
    w.writeAll(" -- ") catch return error.OutOfMemory;
    run_mod.writePosixSingleQuoted(w, opts.command) catch return error.OutOfMemory;
    return out.toOwnedSlice();
}

fn resolveFxExecutable() []const u8 {
    if (self_exe.programPath()) |path| {
        // Under libfx Node addon, executablePath resolves to `node`; fall back to `fx` on PATH.
        const base = std.Io.Dir.path.basename(path);
        if (!std.mem.eql(u8, base, "node") and !std.mem.eql(u8, base, "bun")) {
            return path;
        }
    }
    return "fx";
}

const usage_text =
    "usage: fx sandbox [list|ls] [--all] [--json]\n" ++
    "       fx sandbox status [--json]\n" ++
    "       fx sandbox run [--force] [--no-copy] -- <command>\n" ++
    "       fx sandbox push [--force]\n" ++
    "       fx sandbox diff\n" ++
    "       fx sandbox pull [--force] [--to <dir>] [<path>...]\n" ++
    "       fx sandbox shell\n" ++
    "       fx sandbox remove|rm [<name>...] [--gone] [--all]\n";

/// Dispatches `fx sandbox <subcommand> ...`. Returns exit code `0..255`.
pub fn runCli(
    alloc: Allocator,
    fx_home: []const u8,
    home: []const u8,
    sandbox_execution_enabled: bool,
    rest: []const [:0]const u8,
    cb: IoCallbacks,
) !u8 {
    // Every `fx sandbox` command deletes `.env.local` if found.
    const env_local_deleted = link_mod.deleteEnvLocalReported(fx_home);

    // Bare `fx sandbox` runs `fx sandbox list` (`fx-cli-shape`).
    if (rest.len == 0) {
        return manage_mod.executeList(alloc, fx_home, home, sandbox_execution_enabled, &.{}, cb);
    }

    const sub: []const u8 = rest[0];
    if (std.mem.eql(u8, sub, "list") or std.mem.eql(u8, sub, "ls")) {
        return manage_mod.executeList(alloc, fx_home, home, sandbox_execution_enabled, rest[1..], cb);
    }
    if (std.mem.eql(u8, sub, "status")) {
        return manage_mod.executeStatus(alloc, fx_home, home, sandbox_execution_enabled, env_local_deleted, rest[1..], cb);
    }
    if (std.mem.eql(u8, sub, "remove") or std.mem.eql(u8, sub, "rm")) {
        return manage_mod.executeRemove(alloc, fx_home, home, sandbox_execution_enabled, rest[1..], cb);
    }
    if (std.mem.eql(u8, sub, "shell")) {
        return manage_mod.executeShell(alloc, fx_home, home, sandbox_execution_enabled, rest[1..], cb);
    }
    if (std.mem.eql(u8, sub, "run")) {
        return run_mod.execute(alloc, fx_home, home, sandbox_execution_enabled, rest[1..], cb);
    }
    if (std.mem.eql(u8, sub, "push")) {
        return sync_mod.executePush(alloc, fx_home, home, sandbox_execution_enabled, rest[1..], cb);
    }
    if (std.mem.eql(u8, sub, "diff")) {
        return sync_mod.executeDiff(alloc, fx_home, home, sandbox_execution_enabled, rest[1..], cb);
    }
    if (std.mem.eql(u8, sub, "pull")) {
        return sync_mod.executePull(alloc, fx_home, home, sandbox_execution_enabled, rest[1..], cb);
    }

    var buf: [640]u8 = undefined;
    const msg = std.mem.print(
        &buf,
        "fx sandbox: unknown subcommand '{s}' (available: list, status, run, push, diff, pull, shell, remove)\n" ++ usage_text,
        .{sub},
    ) catch "fx sandbox: unknown subcommand\n";
    // Usage text on stderr is best-effort; exit code 2 still reports usage failure.
    cb.write_stderr(cb.ctx, msg) catch {};
    return 2;
}

test "buildRemoteLaunch quotes executable, paths, env names, and command safely" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const launch = try buildRemoteLaunch(arena, .{
        .workspace_root = "/Users/example/my repo",
        .cwd = "/Users/example/my repo/sub",
        .command = "echo 'hi' && exit 0",
        .env_names = &.{ "FOO_KEY", "VERCEL_TOKEN" },
    });
    try std.testing.expect(std.mem.find(u8, launch, " sandbox run --root '/Users/example/my repo' --cwd '/Users/example/my repo/sub' --env 'FOO_KEY' -- 'echo '\"'\"'hi'\"'\"' && exit 0'") != null);
    try std.testing.expect(std.mem.find(u8, launch, "VERCEL_TOKEN") == null);
}

test {
    _ = archive_mod;
    _ = git_ops_mod;
    _ = link_mod;
    _ = list_parse_mod;
    _ = manage_mod;
    _ = markers_mod;
    _ = plain_mod;
    _ = run_mod;
    _ = state_mod;
    _ = sweep_mod;
    _ = sync_mod;
    _ = vercel_mod;
}
