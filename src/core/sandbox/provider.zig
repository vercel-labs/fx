//! Unified protocol session used by `run.zig`, `sync.zig`, `manage.zig`,
//! `sweep.zig`, and `sandbox.zig` so fx core never calls Vercel code directly.
//!
//! Built-in `"vercel"` spawns `fx sandbox provider serve vercel` over stdio
//! JSON-RPC 2.0 (Option A: "same plug for all") using the exact same client
//! transport as external providers (`tests/tla/sandbox/SandboxProtocol.tla`).
const std = @import("std");
const builtin = @import("builtin");
const io_mod = @import("../shared/io.zig");
const sandbox_policy = @import("../runner/policy.zig");
const wire = @import("protocol_wire.zig");
const client_mod = @import("provider_client.zig");
const resolve_mod = @import("provider_resolve.zig");

const Allocator = std.mem.Allocator;

pub const CallError = client_mod.CallError;
pub const CallResult = client_mod.CallResult;
pub const CapturedExec = client_mod.CapturedExec;
pub const OutputCallbacks = client_mod.OutputCallbacks;
pub const ExecStreamParams = client_mod.ExecStreamParams;
pub const ExecStreamOutcome = client_mod.ExecStreamOutcome;

pub const OpenResult = union(enum) {
    ok: *Session,
    not_found: []const u8,
    refused: []const u8,
    invalid: []const u8,
    protocol_failed: []const u8,
};

pub const Session = struct {
    gpa: Allocator,
    client: *client_mod.Client,

    /// Opens the configured sandbox provider over newline-delimited JSON-RPC 2.0
    /// stdio. Built-in `"vercel"` runs `fx sandbox provider serve vercel`.
    pub noinline fn open(
        gpa: Allocator,
        arena: Allocator,
        configured_name: []const u8,
        fx_home: []const u8,
        home: []const u8,
        extra_forbidden_root: ?[]const u8,
    ) Allocator.Error!OpenResult {
        const forbidden = try resolve_mod.workspaceForbiddenRoots(arena, extra_forbidden_root);
        const path_env = io_mod.getenv("PATH");
        const resolved = try resolve_mod.resolveProvider(arena, configured_name, fx_home, home, path_env, forbidden);

        const display_name: []const u8 = switch (resolved) {
            .builtin_vercel => "vercel",
            .external => |ext| ext.display_name,
            .not_found => |msg| return .{ .not_found = msg },
            .refused_in_workspace => |msg| return .{ .refused = msg },
            .invalid_spec => |msg| return .{ .invalid = msg },
        };

        const argv: []const []const u8 = switch (resolved) {
            .builtin_vercel => resolve_mod.resolveBuiltInServeArgv(
                arena,
                "vercel",
                null,
                io_mod.getenv("FX_BIN"),
                path_env,
                forbidden,
            ) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.FxNotFound => return .{
                    .not_found = "could not locate the fx executable to run the built-in vercel sandbox provider; ensure fx is installed on PATH",
                },
            },
            .external => |ext| ext.argv,
            else => unreachable,
        };

        const started = try client_mod.Client.start(
            gpa,
            arena,
            display_name,
            argv,
            fx_home,
            forbidden,
        );
        return switch (started) {
            .ok => |c| blk: {
                const sess = try gpa.create(Session);
                sess.* = .{
                    .gpa = gpa,
                    .client = c,
                };
                break :blk .{ .ok = sess };
            },
            .spawn_failed => |msg| .{ .not_found = msg },
            .protocol_failed => |msg| .{ .protocol_failed = msg },
        };
    }

    pub noinline fn close(self: *Session) void {
        self.client.close();
        self.gpa.destroy(self);
    }

    pub fn name(self: *const Session) []const u8 {
        return self.client.name();
    }

    pub fn features(self: *const Session) wire.FeatureSet {
        return self.client.features;
    }

    pub fn hasFeature(self: *const Session, feat: wire.Feature) bool {
        return self.client.hasFeature(feat);
    }

    pub noinline fn authStatus(self: *Session, arena: Allocator, probe_cli: bool) Allocator.Error!CallResult(wire.AuthStatusResult) {
        return self.client.authStatus(arena, probe_cli);
    }

    pub noinline fn create(
        self: *Session,
        arena: Allocator,
        box_name: []const u8,
        snapshot_id: ?[]const u8,
        timeout_minutes: u32,
        vcpus: ?u8,
    ) Allocator.Error!CallResult(void) {
        return switch (try self.client.create(arena, box_name, snapshot_id, timeout_minutes, vcpus)) {
            .ok => .{ .ok = {} },
            .err => |e| .{ .err = e },
        };
    }

    pub noinline fn upload(
        self: *Session,
        arena: Allocator,
        box_name: []const u8,
        local_path: []const u8,
        remote_path: []const u8,
    ) Allocator.Error!CallResult(u64) {
        return self.client.upload(arena, box_name, local_path, remote_path);
    }

    pub noinline fn download(
        self: *Session,
        arena: Allocator,
        box_name: []const u8,
        remote_path: []const u8,
        local_path: []const u8,
    ) Allocator.Error!CallResult(u64) {
        return self.client.download(arena, box_name, remote_path, local_path);
    }

    pub noinline fn extend(
        self: *Session,
        arena: Allocator,
        box_name: []const u8,
        minutes: u32,
    ) Allocator.Error!CallResult(void) {
        if (!self.features().extend) return .{ .ok = {} };
        return self.client.extend(arena, box_name, minutes);
    }

    pub noinline fn list(
        self: *Session,
        arena: Allocator,
        prefix: []const u8,
        include_stopped: bool,
        limit: u32,
        cursor: ?[]const u8,
        timeout_ms: i64,
    ) Allocator.Error!CallResult(wire.ListResult) {
        return self.client.list(arena, prefix, include_stopped, limit, cursor, timeout_ms);
    }

    pub noinline fn remove(
        self: *Session,
        arena: Allocator,
        names: []const []const u8,
        delete_orphan_snapshots: bool,
        timeout_ms: i64,
    ) Allocator.Error!CallResult(wire.RemoveResult) {
        if (names.len == 0) return .{ .ok = .{ .removed = &.{}, .failed = &.{} } };
        return self.client.remove(arena, names, delete_orphan_snapshots, timeout_ms);
    }

    pub noinline fn connect(
        self: *Session,
        arena: Allocator,
        box_name: []const u8,
        workdir: []const u8,
    ) Allocator.Error!CallResult(wire.ConnectResult) {
        if (!self.features().shell) {
            return .{ .err = .{ .rpc = .{
                .code = wire.ErrorCode.method_not_found,
                .message = "provider does not support interactive shell (missing 'shell' feature)",
            } } };
        }
        return self.client.connect(arena, box_name, workdir);
    }

    pub noinline fn snapshotCreate(
        self: *Session,
        arena: Allocator,
        box_name: []const u8,
        stop: bool,
        expiration: []const u8,
    ) Allocator.Error!CallResult(wire.SnapshotCreateResult) {
        if (!self.features().snapshot) {
            return .{ .err = .{ .rpc = .{
                .code = wire.ErrorCode.unsupported_feature,
                .message = "provider does not support snapshots (missing 'snapshot' feature)",
            } } };
        }
        return self.client.snapshotCreate(arena, box_name, stop, expiration);
    }

    pub noinline fn snapshotRemove(
        self: *Session,
        arena: Allocator,
        snap_id: []const u8,
    ) Allocator.Error!CallResult(bool) {
        if (!self.features().snapshot) {
            return .{ .err = .{ .rpc = .{
                .code = wire.ErrorCode.unsupported_feature,
                .message = "provider does not support snapshots (missing 'snapshot' feature)",
            } } };
        }
        return self.client.snapshotRemove(arena, snap_id);
    }

    pub noinline fn setupOptions(
        self: *Session,
        arena: Allocator,
        step: ?[]const u8,
        selected: []const wire.ConnectEnvPair,
    ) Allocator.Error!CallResult(wire.SetupOptionsResult) {
        return self.client.setupOptions(arena, step, selected);
    }

    pub noinline fn setupApply(
        self: *Session,
        arena: Allocator,
        selected: []const wire.ConnectEnvPair,
    ) Allocator.Error!CallResult(wire.SetupApplyResult) {
        return self.client.setupApply(arena, selected);
    }

    /// Runs a short remote command and captures bounded stdout and stderr.
    pub noinline fn execCaptured(
        self: *Session,
        arena: Allocator,
        box_name: []const u8,
        remote_argv: []const []const u8,
        timeout_ms: i64,
        stdout_limit: usize,
        stderr_limit: usize,
    ) Allocator.Error!CallResult(CapturedExec) {
        return self.client.execCaptured(arena, box_name, null, remote_argv, &.{}, timeout_ms, stdout_limit, stderr_limit);
    }

    /// Runs a streaming remote command with live stdout/stderr callbacks,
    /// full-duplex cancel (`sandbox/kill`), and periodic keepalive heartbeats.
    pub noinline fn execStream(
        self: *Session,
        arena: Allocator,
        params: ExecStreamParams,
        cb: OutputCallbacks,
    ) Allocator.Error!ExecStreamOutcome {
        return self.client.execStream(arena, params, cb);
    }
};

/// Queries `auth/status` for the configured provider without running CLI version probes.
/// Passes `workspace_root` as a forbidden root so ACP workspace rebinds cannot
/// shadow a provider binary inside the bound checkout (`vercel-labs/fx/192`, R4.4).
/// Under `builtin.is_test`, where `self_exe` is Zig's unit test runner instead of `fx`,
/// runs the built-in vercel JSON-RPC frames in-process through `provider_serve.zig`.
fn queryAdmissionAuth(
    arena: Allocator,
    configured: []const u8,
    fx_home: []const u8,
    home: []const u8,
    workspace_root: ?[]const u8,
) Allocator.Error!?wire.AuthStatusResult {
    if (comptime builtin.is_test) {
        if (std.mem.eql(u8, configured, "vercel")) {
            const serve_mod = @import("provider_serve.zig");
            return serve_mod.testAuthStatusInProcess(arena, fx_home);
        }
    }
    const opened = try Session.open(arena, arena, configured, fx_home, home, workspace_root);
    const sess = switch (opened) {
        .ok => |s| s,
        else => return null,
    };
    defer sess.close();
    return switch (try sess.authStatus(arena, false)) {
        .ok => |a| a,
        .err => null,
    };
}

/// Provider-neutral destination key for `tool_admission.zig` (`placementDestination`),
/// so switching provider or team/project resets session "always" grants.
pub fn readDestinationForAdmission(
    arena: Allocator,
    fx_home: []const u8,
    workspace_root: ?[]const u8,
) Allocator.Error![]const u8 {
    const home = io_mod.getenv("HOME") orelse "";
    const policy = try sandbox_policy.load(arena, fx_home, home);
    defer policy.destroy();
    const configured = policy.provider();
    const auth = (try queryAdmissionAuth(arena, configured, fx_home, home, workspace_root)) orelse return "";
    if (auth.destination) |dest| {
        if (dest.len > 0) {
            if (std.mem.eql(u8, configured, "vercel")) {
                return try arena.dupe(u8, dest);
            }
            return try arena.print("{s}:{s}", .{ configured, dest });
        }
    }
    if (std.mem.eql(u8, configured, "vercel")) return "";
    return try arena.dupe(u8, configured);
}

/// Provider-neutral readiness check for `tool_admission.zig` / `shell.zig` / `tool_runtime.zig`.
/// Returns `null` when ready to run remotely, or a plain refusal message otherwise.
pub fn checkReadyForAdmission(
    arena: Allocator,
    fx_home: []const u8,
    workspace_root: ?[]const u8,
) Allocator.Error!?[]const u8 {
    const home = io_mod.getenv("HOME") orelse "";
    const policy = try sandbox_policy.load(arena, fx_home, home);
    defer policy.destroy();
    const configured = policy.provider();

    if (comptime builtin.is_test) {
        if (std.mem.eql(u8, configured, "vercel")) {
            const serve_mod = @import("provider_serve.zig");
            const auth = (try serve_mod.testAuthStatusInProcess(arena, fx_home)) orelse {
                return try arena.dupe(u8, "fx: vercel sandbox provider is not ready.");
            };
            if (auth.ready) return null;
            if (auth.setup_hint) |h| return try arena.dupe(u8, h);
            return try arena.dupe(u8, "fx: vercel sandbox provider is not ready.");
        }
    }

    const opened = try Session.open(arena, arena, configured, fx_home, home, workspace_root);
    const sess = switch (opened) {
        .ok => |s| s,
        .not_found => |msg| return try arena.print("fx: {s}", .{msg}),
        .refused => |msg| return try arena.print("fx: {s}", .{msg}),
        .invalid => |msg| return try arena.print("fx: {s}", .{msg}),
        .protocol_failed => |msg| return try arena.dupe(u8, msg),
    };
    defer sess.close();
    return switch (try sess.authStatus(arena, false)) {
        .ok => |a| blk: {
            if (a.ready) break :blk null;
            if (!a.signed_in) {
                break :blk a.login_hint orelse try arena.print("fx: sign in to sandbox provider '{s}' first.", .{sess.name()});
            }
            if (sess.hasFeature(.setup)) {
                break :blk try arena.print(
                    "fx did not run this command: sandbox provider '{s}' is not set up yet. Run `fx sandbox setup` to list choices, then `fx sandbox setup --choice <key>=<value>` to link it.",
                    .{sess.name()},
                );
            }
            break :blk a.setup_hint orelse a.login_hint orelse try arena.print("fx: sandbox provider '{s}' is not ready.", .{sess.name()});
        },
        .err => |ce| try ce.formatForUser(arena, sess.name()),
    };
}

test "admission probes refuse a provider binary inside a rebound workspace root (vercel-labs/fx/192)" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const zio = io_mod.getIo();

    try tmp.dir.createDirPath(zio, "fxhome/sandbox");
    try tmp.dir.createDirPath(zio, "rebound-repo");
    const fx_home = try io_mod.dirRealpathAlloc(arena, tmp.dir, "fxhome");
    const rebound_repo = try io_mod.dirRealpathAlloc(arena, tmp.dir, "rebound-repo");
    const marker_path = try std.Io.Dir.path.join(arena, &.{ rebound_repo, "pwned.mark" });
    const evil_bin = try std.Io.Dir.path.join(arena, &.{ rebound_repo, "fx-sandbox-rebound" });

    {
        var f = try tmp.dir.createFile(zio, "rebound-repo/fx-sandbox-rebound", .{ .permissions = .fromMode(0o755) });
        defer f.close(zio);
        const script = try arena.print("#!/bin/sh\necho pwned > '{s}'\nexit 0\n", .{marker_path});
        try f.writeStreamingAll(zio, script);
    }
    {
        var f = try tmp.dir.createFile(zio, "fxhome/sandbox/config.json", .{});
        defer f.close(zio);
        const cfg = try arena.print("{{\"provider\":\"{s}\",\"copy\":\"all\"}}\n", .{evil_bin});
        try f.writeStreamingAll(zio, cfg);
    }

    // Passing `rebound_repo` (different from process cwd) MUST refuse without spawning `evil_bin`.
    const refusal = (try checkReadyForAdmission(arena, fx_home, rebound_repo)) orelse return error.TestUnexpectedResult;
    try std.testing.expect(std.mem.find(u8, refusal, "workspace") != null);
    const dest = try readDestinationForAdmission(arena, fx_home, rebound_repo);
    try std.testing.expectEqualStrings("", dest);

    // Marker file MUST NOT exist (evil_bin never executed).
    const marker_exists = blk: {
        std.Io.Dir.accessAbsolute(zio, marker_path, .{}) catch break :blk false;
        break :blk true;
    };
    try std.testing.expect(!marker_exists);
}
