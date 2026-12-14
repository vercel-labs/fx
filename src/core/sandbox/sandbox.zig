//! Front door for `fx sandbox` (`RULES.md` R1.7).
//!
//! Exposes:
//! - CLI dispatch (`runCli`) for `fx sandbox list|status|run|push|diff|pull|shell|remove|provider ...`
//! - Provider-neutral readiness and destination keying (`checkReadyForAdmission`, `readDestinationForAdmission`)
//! - Remote launch command construction (`buildRemoteLaunch`) so the agent's
//!   shell tool runs through `fx sandbox run` (single code path, R1.4)
//! - Process owner identity (`processOwnerId`) for `FX_SANDBOX_OWNER`
const std = @import("std");
const io_mod = @import("../shared/io.zig");
const archive_mod = @import("archive.zig");
const git_ops_mod = @import("git_ops.zig");
const list_parse_mod = @import("list_parse.zig");
const manage_mod = @import("manage.zig");
const markers_mod = @import("markers.zig");
const plain_mod = @import("plain.zig");
const protocol_wire_mod = @import("protocol_wire.zig");
const provider_client_mod = @import("provider_client.zig");
const provider_mod = @import("provider.zig");
const provider_new_mod = @import("provider_new.zig");
const provider_resolve_mod = @import("provider_resolve.zig");
const provider_serve_mod = @import("provider_serve.zig");
const provider_test_mod = @import("provider_test.zig");
const run_mod = @import("run.zig");
const snapshot_mod = @import("snapshot.zig");
const state_mod = @import("state.zig");
const sweep_mod = @import("sweep.zig");
const sync_mod = @import("sync.zig");

const Allocator = std.mem.Allocator;

pub const IoCallbacks = sync_mod.IoCallbacks;
pub const processOwnerId = state_mod.processOwnerId;
pub const readDestinationForAdmission = provider_mod.readDestinationForAdmission;
pub const checkReadyForAdmission = provider_mod.checkReadyForAdmission;

pub const RemoteLaunchOptions = struct {
    workspace_root: []const u8,
    cwd: []const u8,
    command: []const u8,
    env_names: []const []const u8 = &.{},
    /// Approved remote destination pinned from admission through execution
    /// (`vercel-labs/fx/212`).
    expected_destination: ?[]const u8 = null,
};

pub const RemoteLaunchError = error{
    FxNotFound,
    OutOfMemory,
};

/// Builds the `/bin/sh -c` launch string that runs `command` through
/// `fx sandbox run`. Resolves `fx` to a verified absolute executable outside
/// `opts.workspace_root` and fails closed with `error.FxNotFound` rather than
/// falling back to a bare `"fx"` on host `PATH` (`vercel-labs/fx/191`, R4.4).
pub fn buildRemoteLaunch(arena: Allocator, opts: RemoteLaunchOptions) RemoteLaunchError![]u8 {
    const forbidden = try provider_resolve_mod.workspaceForbiddenRoots(arena, opts.workspace_root);
    const exe_path = try provider_resolve_mod.resolveTrustedFxExecutable(
        arena,
        null,
        io_mod.getenv("FX_BIN"),
        io_mod.getenv("PATH"),
        forbidden,
    );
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
        if (!provider_resolve_mod.isValidEnvName(name)) continue;
        w.writeAll(" --env ") catch return error.OutOfMemory;
        run_mod.writePosixSingleQuoted(w, name) catch return error.OutOfMemory;
    }
    w.writeAll(" -- ") catch return error.OutOfMemory;
    run_mod.writePosixSingleQuoted(w, opts.command) catch return error.OutOfMemory;
    return out.toOwnedSlice();
}

const usage_text =
    "usage: fx sandbox [list|ls] [--all] [--json]\n" ++
    "       fx sandbox status [--json]\n" ++
    "       fx sandbox run [--force] [--no-copy] [--no-snapshot] -- <command>\n" ++
    "       fx sandbox push [--force]\n" ++
    "       fx sandbox diff\n" ++
    "       fx sandbox pull [--force] [--to <dir>] [<path>...]\n" ++
    "       fx sandbox shell\n" ++
    "       fx sandbox remove|rm [<name>...] [--gone] [--all]\n" ++
    "       fx sandbox snapshot save [--root <dir>]\n" ++
    "       fx sandbox snapshot remove|rm\n" ++
    "       fx sandbox provider new <name> [--force]\n" ++
    "       fx sandbox provider test <program> [--json]\n" ++
    "       fx sandbox provider serve <name>\n";

/// Dispatches `fx sandbox <subcommand> ...`. Returns exit code `0..255`.
pub fn runCli(
    alloc: Allocator,
    fx_home: []const u8,
    home: []const u8,
    sandbox_execution_enabled: bool,
    rest: []const [:0]const u8,
    cb: IoCallbacks,
) !u8 {
    // Bare `fx sandbox` runs `fx sandbox list` (`fx-cli-shape`).
    if (rest.len == 0) {
        return manage_mod.executeList(alloc, fx_home, home, sandbox_execution_enabled, &.{}, cb);
    }

    const sub: []const u8 = rest[0];
    if (std.mem.eql(u8, sub, "list") or std.mem.eql(u8, sub, "ls")) {
        return manage_mod.executeList(alloc, fx_home, home, sandbox_execution_enabled, rest[1..], cb);
    }
    if (std.mem.eql(u8, sub, "status")) {
        return manage_mod.executeStatus(alloc, fx_home, home, sandbox_execution_enabled, false, rest[1..], cb);
    }
    if (std.mem.eql(u8, sub, "setup")) {
        return manage_mod.executeSetup(alloc, fx_home, home, sandbox_execution_enabled, rest[1..], cb);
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
    if (std.mem.eql(u8, sub, "snapshot")) {
        return dispatchSnapshot(alloc, fx_home, home, sandbox_execution_enabled, rest[1..], cb);
    }
    if (std.mem.eql(u8, sub, "provider")) {
        return dispatchProvider(alloc, fx_home, home, sandbox_execution_enabled, rest[1..], cb);
    }

    var buf: [1024]u8 = undefined;
    const msg = std.mem.print(
        &buf,
        "fx sandbox: unknown subcommand '{s}' (available: list, status, setup, run, push, diff, pull, shell, remove, snapshot, provider)\n" ++ usage_text,
        .{sub},
    ) catch "fx sandbox: unknown subcommand\n";
    // Usage text on stderr is best-effort; exit code 2 still reports usage failure.
    cb.write_stderr(cb.ctx, msg) catch {};
    return 2;
}

fn dispatchSnapshot(
    alloc: Allocator,
    fx_home: []const u8,
    home: []const u8,
    sandbox_execution_enabled: bool,
    rest: []const [:0]const u8,
    cb: IoCallbacks,
) !u8 {
    if (rest.len == 0) {
        // Usage text on stderr is best-effort; exit code 2 still reports usage failure.
        cb.write_stderr(
            cb.ctx,
            "usage: fx sandbox snapshot save [--root <dir>]\n       fx sandbox snapshot remove|rm\n",
        ) catch {};
        return 2;
    }
    const verb: []const u8 = rest[0];
    if (std.mem.eql(u8, verb, "save")) {
        return snapshot_mod.executeSave(alloc, fx_home, home, sandbox_execution_enabled, rest[1..], cb);
    }
    if (std.mem.eql(u8, verb, "remove") or std.mem.eql(u8, verb, "rm")) {
        return snapshot_mod.executeRemove(alloc, fx_home, home, sandbox_execution_enabled, rest[1..], cb);
    }
    var buf: [256]u8 = undefined;
    const msg = std.mem.print(
        &buf,
        "fx sandbox snapshot: unknown subcommand '{s}' (available: save, remove)\nusage: fx sandbox snapshot save [--root <dir>]\n       fx sandbox snapshot remove|rm\n",
        .{verb},
    ) catch "fx sandbox snapshot: unknown subcommand\n";
    // Usage text on stderr is best-effort; exit code 2 still reports usage failure.
    cb.write_stderr(cb.ctx, msg) catch {};
    return 2;
}

fn dispatchProvider(
    alloc: Allocator,
    fx_home: []const u8,
    home: []const u8,
    sandbox_execution_enabled: bool,
    rest: []const [:0]const u8,
    cb: IoCallbacks,
) !u8 {
    if (rest.len == 0) {
        // Usage text on stderr is best-effort; exit code 2 still reports usage failure.
        cb.write_stderr(
            cb.ctx,
            "usage: fx sandbox provider new <name> [--force]\n       fx sandbox provider test <program> [--json]\n       fx sandbox provider serve <name>\n",
        ) catch {};
        return 2;
    }
    const verb: []const u8 = rest[0];
    if (std.mem.eql(u8, verb, "new")) {
        return provider_new_mod.executeNew(alloc, fx_home, sandbox_execution_enabled, rest[1..], cb);
    }
    if (std.mem.eql(u8, verb, "test")) {
        return provider_test_mod.executeTest(alloc, fx_home, home, sandbox_execution_enabled, rest[1..], cb);
    }
    if (std.mem.eql(u8, verb, "serve")) {
        if (rest.len != 2 or rest[1].len == 0) {
            // Usage text on stderr is best-effort; exit code 2 still reports usage failure.
            cb.write_stderr(cb.ctx, "usage: fx sandbox provider serve <name>\n") catch {};
            return 2;
        }
        if (!sandbox_execution_enabled) {
            // Gate hint on stderr is best-effort; exit code 125 still reports refusal.
            cb.write_stderr(
                cb.ctx,
                "fx: sandbox execution is experimental; enable it with: fx config set experimental.sandbox_execution true\n",
            ) catch {};
            return 125;
        }
        return provider_serve_mod.executeServe(alloc, rest[1], fx_home, .{
            .ctx = cb.ctx,
            .write_stderr = cb.write_stderr,
        });
    }
    var buf: [320]u8 = undefined;
    const msg = std.mem.print(
        &buf,
        "fx sandbox provider: unknown subcommand '{s}' (available: new, test, serve)\nusage: fx sandbox provider new <name> [--force]\n       fx sandbox provider test <program> [--json]\n       fx sandbox provider serve <name>\n",
        .{verb},
    ) catch "fx sandbox provider: unknown subcommand\n";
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
        .env_names = &.{ "FOO_KEY", "VERCEL_TOKEN", "AI_GATEWAY_API_KEY" },
    });
    try std.testing.expect(std.mem.find(u8, launch, " sandbox run --root '/Users/example/my repo' --cwd '/Users/example/my repo/sub' --env 'FOO_KEY' -- 'echo '\"'\"'hi'\"'\"' && exit 0'") != null);
    try std.testing.expect(std.mem.find(u8, launch, "VERCEL_TOKEN") == null);
    try std.testing.expect(std.mem.find(u8, launch, "AI_GATEWAY_API_KEY") == null);
}

test {
    _ = archive_mod;
    _ = git_ops_mod;
    _ = list_parse_mod;
    _ = manage_mod;
    _ = markers_mod;
    _ = plain_mod;
    _ = protocol_wire_mod;
    _ = provider_client_mod;
    _ = provider_mod;
    _ = provider_new_mod;
    _ = provider_resolve_mod;
    _ = provider_serve_mod;
    _ = provider_test_mod;
    _ = run_mod;
    _ = snapshot_mod;
    _ = state_mod;
    _ = sweep_mod;
    _ = sync_mod;
}
