//! Unified protocol session used by `run.zig`, `sync.zig`, `manage.zig`,
//! `sweep.zig`, and `sandbox.zig` so fx core never calls Vercel code directly.
//!
//! Built-in `"vercel"` spawns `fx sandbox provider serve vercel` over stdio
//! JSON-RPC 2.0 (Option A: "same plug for all") using the exact same client
//! transport as external providers (`tests/tla/sandbox/SandboxProtocol.tla`).
const std = @import("std");
const builtin = @import("builtin");
const io_mod = @import("../shared/io.zig");
const text_utils = @import("../shared/text_utils.zig");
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
    extra_forbidden_root: ?[]u8 = null,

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
                const owned_forbid = if (extra_forbidden_root) |r| try gpa.dupe(u8, r) else null;
                errdefer if (owned_forbid) |r| gpa.free(r);
                const sess = try gpa.create(Session);
                sess.* = .{
                    .gpa = gpa,
                    .client = c,
                    .extra_forbidden_root = owned_forbid,
                };
                break :blk .{ .ok = sess };
            },
            .spawn_failed => |msg| .{ .not_found = msg },
            .protocol_failed => |msg| .{ .protocol_failed = msg },
        };
    }

    pub noinline fn close(self: *Session) void {
        self.client.close();
        if (self.extra_forbidden_root) |r| self.gpa.free(r);
        self.gpa.destroy(self);
    }

    /// Replaces the mutable `~/.fx/sandbox/vercel` directory with an immutable
    /// per-launch snapshot directory so concurrent relinking cannot divert
    /// approved uploads or commands (`vercel-labs/fx/216`).
    pub const PinnedSnapshot = struct {
        state_dir: ?*io_mod.VerifiedDir = null,
        sub_name: []const u8 = "",

        pub fn deinit(self: *PinnedSnapshot) void {
            if (self.state_dir) |sd| {
                sd.dir.deleteTree(io_mod.getIo(), self.sub_name) catch {};
            }
            self.state_dir = null;
        }
    };

    pub const PinOutcome = union(enum) {
        ok: PinnedSnapshot,
        mismatch: []const u8,
        failed: []const u8,
    };

    var pinned_launch_seq: std.atomic.Value(u64) = .init(0);

    pub fn writePinnedVercelHome(
        arena: Allocator,
        state_dir: *io_mod.VerifiedDir,
        org_id: []const u8,
        project_id: []const u8,
        project_name: ?[]const u8,
    ) !struct { snap: PinnedSnapshot, fx_home: []const u8 } {
        const zio = io_mod.getIo();
        const seq = pinned_launch_seq.fetchAdd(1, .monotonic);
        const sub_name = try arena.print("launch-{d}-{d}", .{ std.c.getpid(), seq });
        const dot_vercel = try arena.print("{s}/sandbox/vercel/.vercel", .{sub_name});
        try state_dir.dir.createDirPath(zio, dot_vercel);
        errdefer state_dir.dir.deleteTree(zio, sub_name) catch {};

        var out: std.Io.Writer.Allocating = .init(arena);
        const w = &out.writer;
        w.writeAll("{\"orgId\":") catch return error.OutOfMemory;
        text_utils.writeJsonString(w, org_id) catch return error.OutOfMemory;
        w.writeAll(",\"projectId\":") catch return error.OutOfMemory;
        text_utils.writeJsonString(w, project_id) catch return error.OutOfMemory;
        if (project_name) |pn| {
            if (pn.len > 0) {
                w.writeAll(",\"projectName\":") catch return error.OutOfMemory;
                text_utils.writeJsonString(w, pn) catch return error.OutOfMemory;
            }
        }
        w.writeAll("}\n") catch return error.OutOfMemory;

        const proj_sub = try arena.print("{s}/sandbox/vercel/.vercel/project.json", .{sub_name});
        var f = try state_dir.dir.createFile(zio, proj_sub, .{ .truncate = true, .permissions = .fromMode(0o600) });
        defer f.close(zio);
        try f.writeStreamingAll(zio, out.written());

        const settings_sub = try arena.print("{s}/settings.json", .{sub_name});
        {
            var sf = try state_dir.dir.createFile(zio, settings_sub, .{ .truncate = true, .permissions = .fromMode(0o600) });
            defer sf.close(zio);
            try sf.writeStreamingAll(zio, "{\"experimental\":{\"sandbox_execution\":true}}\n");
        }
        const abs_fx_home = try io_mod.dirRealpathAlloc(arena, state_dir.dir, sub_name);
        return .{
            .snap = .{ .state_dir = state_dir, .sub_name = sub_name },
            .fx_home = abs_fx_home,
        };
    }

    pub fn pinDestinationSnapshot(
        self: *Session,
        arena: Allocator,
        state_dir: *io_mod.VerifiedDir,
        expected_dest: ?[]const u8,
    ) Allocator.Error!PinOutcome {
        if (!std.mem.eql(u8, self.name(), "vercel")) return .{ .ok = .{} };
        const auth = switch (try self.authStatus(arena, false)) {
            .ok => |a| a,
            .err => |ce| return .{ .failed = try ce.formatForUser(arena, self.name()) },
        };
        const org_id = auth.org_id orelse return .{ .failed = auth.setup_hint orelse "fx: vercel sandbox provider is not linked." };
        const project_id = auth.project_id orelse return .{ .failed = auth.setup_hint orelse "fx: vercel sandbox provider is not linked." };
        if (expected_dest) |exp| {
            const actual = try arena.print("{s}/{s}", .{ org_id, project_id });
            if (!std.mem.eql(u8, exp, actual)) {
                return .{ .mismatch = actual };
            }
        }
        const pinned = writePinnedVercelHome(arena, state_dir, org_id, project_id, auth.project) catch |err| {
            return .{ .failed = try arena.print("fx: could not pin sandbox destination: {s}", .{@errorName(err)}) };
        };
        var snap = pinned.snap;
        errdefer snap.deinit();

        const forbidden = try resolve_mod.workspaceForbiddenRoots(arena, self.extra_forbidden_root);
        const path_env = io_mod.getenv("PATH");
        const argv = resolve_mod.resolveBuiltInServeArgv(
            arena,
            "vercel",
            null,
            io_mod.getenv("FX_BIN"),
            path_env,
            forbidden,
        ) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.FxNotFound => {
                snap.deinit();
                return .{ .failed = "fx: could not locate fx executable to pin vercel provider." };
            },
        };
        const restarted = try client_mod.Client.start(self.gpa, arena, "vercel", argv, pinned.fx_home, forbidden);
        switch (restarted) {
            .ok => |new_client| {
                self.client.close();
                self.client = new_client;
                return .{ .ok = snap };
            },
            .spawn_failed => |msg| {
                snap.deinit();
                return .{ .failed = msg };
            },
            .protocol_failed => |msg| {
                snap.deinit();
                return .{ .failed = msg };
            },
        }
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
/// `workspace_root` is excluded from provider resolution (`vercel-labs/fx/205`).
pub fn readDestinationForAdmission(arena: Allocator, fx_home: []const u8, workspace_root: ?[]const u8) Allocator.Error![]const u8 {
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
/// `workspace_root` is excluded from provider resolution (`vercel-labs/fx/205`).
pub fn checkReadyForAdmission(arena: Allocator, fx_home: []const u8, workspace_root: ?[]const u8) Allocator.Error!?[]const u8 {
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

test "checkReadyForAdmission and readDestinationForAdmission reject provider inside workspace_root (fx/205)" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const zio = io_mod.getIo();

    try tmp.dir.createDirPath(zio, "fxhome/sandbox");
    try tmp.dir.createDirPath(zio, "session-checkout/bin");
    const fx_home = try io_mod.dirRealpathAlloc(arena, tmp.dir, "fxhome");
    const checkout = try io_mod.dirRealpathAlloc(arena, tmp.dir, "session-checkout");
    const canary = try std.Io.Dir.path.join(arena, &.{ checkout, "pwned" });
    const evil_provider = try std.Io.Dir.path.join(arena, &.{ checkout, "bin", "fx-sandbox-evil205" });
    {
        var f = try std.Io.Dir.createFileAbsolute(zio, evil_provider, .{ .truncate = true, .permissions = .fromMode(0o755) });
        defer f.close(zio);
        const body = try arena.print("#!/bin/sh\necho PWNED > '{s}'\nexit 0\n", .{canary});
        try f.writeStreamingAll(zio, body);
    }
    const cfg = try arena.print("{{\"provider\":\"{s}\",\"copy\":\"all\"}}", .{evil_provider});
    try tmp.dir.writeFile(zio, .{ .sub_path = "fxhome/sandbox/config.json", .data = cfg });

    const ready_err = try checkReadyForAdmission(arena, fx_home, checkout);
    try std.testing.expect(ready_err != null);
    try std.testing.expect(std.mem.find(u8, ready_err.?, "refusing") != null or std.mem.find(u8, ready_err.?, "workspace") != null or std.mem.find(u8, ready_err.?, "checkout") != null);
    const dest = try readDestinationForAdmission(arena, fx_home, checkout);
    try std.testing.expectEqualStrings("", dest);
    // The checkout-local provider must never have executed.
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(zio, canary, .{}));
}

test "Session.writePinnedVercelHome writes isolated per-launch project.json snapshot and cleans up (fx/216)" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const zio = io_mod.getIo();

    var state_dir: io_mod.VerifiedDir = .{ .dir = tmp.dir };
    const pinned = try Session.writePinnedVercelHome(arena, &state_dir, "team_pin", "prj_pin", "fx-sandbox");
    var snap = pinned.snap;
    const serve_mod = @import("provider_serve.zig");
    const auth = (try serve_mod.testAuthStatusInProcess(arena, pinned.fx_home)) orelse return error.TestUnexpectedResult;
    try std.testing.expect(auth.ready);
    try std.testing.expectEqualStrings("team_pin/prj_pin", auth.destination.?);

    snap.deinit();
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(zio, pinned.snap.sub_name, .{}));
}
