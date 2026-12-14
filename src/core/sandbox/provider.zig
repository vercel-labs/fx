//! Unified protocol session used by `run.zig`, `sync.zig`, `manage.zig`,
//! `sweep.zig`, and `sandbox.zig` so fx core never calls `vercel.zig` or
//! `link.zig` directly.
//!
//! External providers (`fx-sandbox-<name>` or path) speak JSON-RPC 2.0 over
//! stdio through `provider_client.zig`.
//!
//! In PR 7, `"vercel"` uses a temporary bridge to `vercel.zig` + `link.zig`
//! so PR 3-6 Vercel CLI tests stay untouched and PR 7 stays cleanly separated
//! from PR 8, which moves `vercel.zig` and `link.zig` behind
//! `fx sandbox provider serve vercel` and removes the legacy bridge.
const std = @import("std");
const io_mod = @import("../shared/io.zig");
const text_utils = @import("../shared/text_utils.zig");
const process_group = @import("../shared/process_group.zig");
const sandbox_policy = @import("../runner/policy.zig");
const link = @import("link.zig");
const list_parse = @import("list_parse.zig");
const markers = @import("markers.zig");
const wire = @import("protocol_wire.zig");
const client_mod = @import("provider_client.zig");
const resolve_mod = @import("provider_resolve.zig");
const vercel = @import("vercel.zig");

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
    backend: union(enum) {
        protocol: *client_mod.Client,
        vercel_legacy: VercelLegacy,
    },

    const VercelLegacy = struct {
        fx_home: []u8,
        vercel_dir: []u8,
        env_local_deleted: bool,
        forbidden_root: ?[]u8,
    };

    pub fn open(
        gpa: Allocator,
        arena: Allocator,
        provider_spec: []const u8,
        fx_home: []const u8,
        home: []const u8,
        extra_forbidden_root: ?[]const u8,
    ) Allocator.Error!OpenResult {
        const forbidden = try resolve_mod.workspaceForbiddenRoots(arena, extra_forbidden_root);
        const resolved = try resolve_mod.resolveProvider(arena, provider_spec, home, io_mod.getenv("PATH"), forbidden);
        switch (resolved) {
            .builtin_vercel => {
                const env_deleted = link.deleteEnvLocalReported(fx_home);
                const vdir = try link.vercelDirPath(gpa, fx_home);
                errdefer gpa.free(vdir);
                const fhome = try gpa.dupe(u8, fx_home);
                errdefer gpa.free(fhome);
                const froot = if (extra_forbidden_root) |r| try gpa.dupe(u8, r) else null;
                errdefer if (froot) |r| gpa.free(r);

                const s = try gpa.create(Session);
                s.* = .{
                    .gpa = gpa,
                    .backend = .{ .vercel_legacy = .{
                        .fx_home = fhome,
                        .vercel_dir = vdir,
                        .env_local_deleted = env_deleted,
                        .forbidden_root = froot,
                    } },
                };
                return .{ .ok = s };
            },
            .external => |ext| {
                const start_res = try client_mod.Client.start(
                    gpa,
                    arena,
                    ext.display_name,
                    ext.argv,
                    fx_home,
                    forbidden,
                );
                return switch (start_res) {
                    .ok => |c| blk: {
                        const s = try gpa.create(Session);
                        s.* = .{ .gpa = gpa, .backend = .{ .protocol = c } };
                        break :blk .{ .ok = s };
                    },
                    .spawn_failed => |msg| .{ .not_found = msg },
                    .protocol_failed => |msg| .{ .protocol_failed = msg },
                };
            },
            .not_found => |msg| return .{ .not_found = msg },
            .refused_in_workspace => |msg| return .{ .refused = msg },
            .invalid_spec => |msg| return .{ .invalid = msg },
        }
    }

    pub fn close(self: *Session) void {
        switch (self.backend) {
            .protocol => |c| c.close(),
            .vercel_legacy => |vl| {
                self.gpa.free(vl.fx_home);
                self.gpa.free(vl.vercel_dir);
                if (vl.forbidden_root) |r| self.gpa.free(r);
            },
        }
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

    pub fn pinDestinationSnapshot(
        self: *Session,
        arena: Allocator,
        state_dir: *io_mod.VerifiedDir,
        expected_dest: ?[]const u8,
    ) Allocator.Error!PinOutcome {
        switch (self.backend) {
            .protocol => return .{ .ok = .{} },
            .vercel_legacy => |*vl| {
                const locked_link = (try link.readLink(arena, vl.fx_home)) orelse {
                    return .{ .failed = try link.unlinkedAgentMessage(arena, vl.fx_home) };
                };
                if (expected_dest) |exp| {
                    const actual = try arena.print("{s}/{s}", .{ locked_link.org_id, locked_link.project_id });
                    if (!std.mem.eql(u8, exp, actual)) {
                        return .{ .mismatch = actual };
                    }
                }
                const zio = io_mod.getIo();
                const seq = pinned_launch_seq.fetchAdd(1, .monotonic);
                const sub_name = try arena.print("launch-{d}-{d}", .{ std.c.getpid(), seq });
                const dot_vercel = try arena.print("{s}/.vercel", .{sub_name});
                state_dir.dir.createDirPath(zio, dot_vercel) catch |err| {
                    return .{ .failed = try arena.print("fx: could not pin sandbox destination: {s}", .{@errorName(err)}) };
                };
                errdefer state_dir.dir.deleteTree(zio, sub_name) catch {};

                var out: std.Io.Writer.Allocating = .init(arena);
                const w = &out.writer;
                w.writeAll("{\"orgId\":") catch return error.OutOfMemory;
                text_utils.writeJsonString(w, locked_link.org_id) catch return error.OutOfMemory;
                w.writeAll(",\"projectId\":") catch return error.OutOfMemory;
                text_utils.writeJsonString(w, locked_link.project_id) catch return error.OutOfMemory;
                if (locked_link.project_name.len > 0) {
                    w.writeAll(",\"projectName\":") catch return error.OutOfMemory;
                    text_utils.writeJsonString(w, locked_link.project_name) catch return error.OutOfMemory;
                }
                w.writeAll("}\n") catch return error.OutOfMemory;

                const proj_sub = try arena.print("{s}/.vercel/project.json", .{sub_name});
                {
                    var f = state_dir.dir.createFile(zio, proj_sub, .{ .truncate = true, .permissions = .fromMode(0o600) }) catch |err| {
                        state_dir.dir.deleteTree(zio, sub_name) catch {};
                        return .{ .failed = try arena.print("fx: could not pin sandbox destination: {s}", .{@errorName(err)}) };
                    };
                    defer f.close(zio);
                    f.writeStreamingAll(zio, out.written()) catch |err| {
                        state_dir.dir.deleteTree(zio, sub_name) catch {};
                        return .{ .failed = try arena.print("fx: could not pin sandbox destination: {s}", .{@errorName(err)}) };
                    };
                }
                const abs_path = io_mod.dirRealpathAlloc(arena, state_dir.dir, sub_name) catch |err| {
                    state_dir.dir.deleteTree(zio, sub_name) catch {};
                    return .{ .failed = try arena.print("fx: could not pin sandbox destination: {s}", .{@errorName(err)}) };
                };
                const copy = try self.gpa.dupe(u8, abs_path);
                self.gpa.free(vl.vercel_dir);
                vl.vercel_dir = copy;
                return .{ .ok = .{ .state_dir = state_dir, .sub_name = sub_name } };
            },
        }
    }

    pub fn pinVercelDir(self: *Session, pinned_path: []const u8) Allocator.Error!void {
        switch (self.backend) {
            .vercel_legacy => |*vl| {
                const copy = try self.gpa.dupe(u8, pinned_path);
                self.gpa.free(vl.vercel_dir);
                vl.vercel_dir = copy;
            },
            .protocol => {},
        }
    }

    pub fn name(self: *const Session) []const u8 {
        return switch (self.backend) {
            .protocol => |c| c.name(),
            .vercel_legacy => "vercel",
        };
    }

    pub fn isExternalProtocol(self: *const Session) bool {
        return self.backend == .protocol;
    }

    pub fn features(self: *const Session) wire.FeatureSet {
        return switch (self.backend) {
            .protocol => |c| c.features,
            .vercel_legacy => .{ .setup = false, .snapshot = false, .shell = true, .extend = true },
        };
    }

    pub fn hasFeature(self: *const Session, f: wire.Feature) bool {
        return self.features().has(f);
    }

    pub fn authStatus(self: *Session, arena: Allocator, probe_cli: bool) Allocator.Error!CallResult(wire.AuthStatusResult) {
        switch (self.backend) {
            .protocol => |c| return c.authStatus(arena),
            .vercel_legacy => |vl| {
                var notes: std.ArrayList([]const u8) = .empty;
                if (vl.env_local_deleted) {
                    try notes.append(arena, "deleted ~/.fx/sandbox/vercel/.env.local");
                }
                var cli_version: ?[]const u8 = null;
                var signed_in = false;
                var account: ?[]const u8 = null;

                if (probe_cli) {
                    const ver_argv = try vercel.versionArgv(arena);
                    if (vercel.runCapturedWithForbidden(self.gpa, ver_argv, vercel.status_cli_timeout_ms, vl.forbidden_root)) |ver_res| {
                        defer self.gpa.free(ver_res.stdout);
                        defer self.gpa.free(ver_res.stderr);
                        const line = firstNonEmptyLine(if (ver_res.stdout.len > 0) ver_res.stdout else ver_res.stderr);
                        if (line.len > 0) cli_version = try arena.dupe(u8, line);

                        const who_argv = try vercel.whoamiArgv(arena);
                        if (vercel.runCapturedWithForbidden(self.gpa, who_argv, vercel.status_cli_timeout_ms, vl.forbidden_root)) |who_res| {
                            defer self.gpa.free(who_res.stdout);
                            defer self.gpa.free(who_res.stderr);
                            const ok = switch (who_res.term) {
                                .exited => |code| code == 0,
                                else => false,
                            };
                            if (ok) {
                                const wline = firstNonEmptyLine(who_res.stdout);
                                if (wline.len > 0) {
                                    signed_in = true;
                                    account = try arena.dupe(u8, wline);
                                }
                            }
                        } else |_| {}
                    } else |err| {
                        if (err == error.FileNotFound) {
                            try notes.append(arena, "vercel CLI not found on PATH");
                        } else {
                            try notes.append(arena, try arena.print("vercel --version failed: {s}", .{@errorName(err)}));
                        }
                    }
                }

                const link_opt = try link.readLink(arena, vl.fx_home);
                if (link_opt == null) {
                    try notes.append(arena, "no Vercel team/project linked in ~/.fx/sandbox/vercel");
                }
                const owner_env = io_mod.getenv("FX_SANDBOX_OWNER");
                const is_agent = owner_env != null and owner_env.?.len > 0;
                const setup_hint: ?[]const u8 = if (link_opt == null)
                    if (is_agent)
                        try link.unlinkedAgentMessage(arena, vl.fx_home)
                    else
                        try link.unlinkedTerminalMessage(arena, vl.fx_home)
                else
                    null;

                const dest: ?[]const u8 = if (link_opt) |l|
                    try arena.print("{s}/{s}", .{ l.org_id, l.project_id })
                else
                    null;

                return .{ .ok = .{
                    .signed_in = if (probe_cli) signed_in else true,
                    .ready = link_opt != null,
                    .account = account,
                    .destination = dest,
                    .team = if (link_opt) |l| l.org_id else null,
                    .project = if (link_opt) |l| (if (l.project_name.len > 0) l.project_name else l.project_id) else null,
                    .version = cli_version,
                    .login_hint = "sign in with vercel login, or link a team that you can use with vercel link --cwd ~/.fx/sandbox/vercel.",
                    .setup_hint = setup_hint,
                    .notes = try notes.toOwnedSlice(arena),
                } };
            },
        }
    }

    pub fn readLegacyLinkInfo(self: *Session, arena: Allocator) Allocator.Error!?link.LinkInfo {
        return switch (self.backend) {
            .protocol => null,
            .vercel_legacy => |vl| try link.readLink(arena, vl.fx_home),
        };
    }

    pub fn create(
        self: *Session,
        arena: Allocator,
        box_name: []const u8,
        snapshot: ?[]const u8,
        timeout_minutes: u32,
        vcpus: ?u8,
    ) Allocator.Error!CallResult(wire.CreateResult) {
        switch (self.backend) {
            .protocol => |c| return c.create(arena, box_name, snapshot, timeout_minutes, vcpus),
            .vercel_legacy => |vl| {
                const create_argv = try vercel.createArgv(arena, vl.vercel_dir, box_name, vcpus);
                const res = vercel.runCapturedWithForbidden(self.gpa, create_argv, vercel.create_timeout_ms, vl.forbidden_root) catch |err| {
                    if (err == error.FileNotFound) {
                        return .{ .err = .{ .rpc = .{
                            .code = wire.ErrorCode.internal_error,
                            .message = "the Vercel CLI (vercel) is not on PATH, so the command did not run. Install it, then sign in with vercel login.",
                        } } };
                    }
                    return .{ .err = .{ .rpc = .{ .code = wire.ErrorCode.internal_error, .message = @errorName(err) } } };
                };
                defer self.gpa.free(res.stdout);
                defer self.gpa.free(res.stderr);
                const ok = switch (res.term) {
                    .exited => |code| code == 0,
                    else => false,
                };
                if (ok) return .{ .ok = .{ .sandbox = box_name } };
                const kind = markers.classifyCliError(res.stderr);
                const detail = try arena.dupe(u8, firstNonEmptyLine(res.stderr));
                const rpc_code: i64 = switch (kind) {
                    .already_exists => wire.ErrorCode.already_exists,
                    .unauthorized => wire.ErrorCode.unauthorized,
                    .not_found_or_stopped => wire.ErrorCode.sandbox_not_found,
                    else => wire.ErrorCode.internal_error,
                };
                return .{ .err = .{ .rpc = .{ .code = rpc_code, .message = detail } } };
            },
        }
    }

    pub fn upload(
        self: *Session,
        arena: Allocator,
        box_name: []const u8,
        local_path: []const u8,
        remote_path: []const u8,
    ) Allocator.Error!CallResult(u64) {
        switch (self.backend) {
            .protocol => |c| return c.upload(arena, box_name, local_path, remote_path),
            .vercel_legacy => |vl| {
                const copy_argv = try vercel.copyArgv(arena, vl.vercel_dir, local_path, box_name, remote_path);
                const res = vercel.runCapturedWithForbidden(self.gpa, copy_argv, vercel.copy_timeout_ms, vl.forbidden_root) catch |err| {
                    return .{ .err = .{ .rpc = .{ .code = wire.ErrorCode.transfer_failed, .message = @errorName(err) } } };
                };
                defer self.gpa.free(res.stdout);
                defer self.gpa.free(res.stderr);
                const ok = switch (res.term) {
                    .exited => |code| code == 0,
                    else => false,
                };
                if (ok) return .{ .ok = 0 };
                const kind = markers.classifyCliError(res.stderr);
                const rpc_code: i64 = if (kind == .not_found_or_stopped) wire.ErrorCode.sandbox_not_found else wire.ErrorCode.transfer_failed;
                return .{ .err = .{ .rpc = .{ .code = rpc_code, .message = try arena.dupe(u8, firstNonEmptyLine(res.stderr)) } } };
            },
        }
    }

    pub fn download(
        self: *Session,
        arena: Allocator,
        box_name: []const u8,
        remote_path: []const u8,
        local_path: []const u8,
    ) Allocator.Error!CallResult(u64) {
        switch (self.backend) {
            .protocol => |c| return c.download(arena, box_name, remote_path, local_path),
            .vercel_legacy => |vl| {
                const down_argv = try vercel.copyFromSandboxArgv(arena, vl.vercel_dir, box_name, remote_path, local_path);
                const res = vercel.runCapturedWithForbidden(self.gpa, down_argv, vercel.copy_timeout_ms, vl.forbidden_root) catch |err| {
                    return .{ .err = .{ .rpc = .{ .code = wire.ErrorCode.transfer_failed, .message = @errorName(err) } } };
                };
                defer self.gpa.free(res.stdout);
                defer self.gpa.free(res.stderr);
                const ok = switch (res.term) {
                    .exited => |code| code == 0,
                    else => false,
                };
                if (ok) return .{ .ok = 0 };
                return .{ .err = .{ .rpc = .{ .code = wire.ErrorCode.transfer_failed, .message = try arena.dupe(u8, firstNonEmptyLine(res.stderr)) } } };
            },
        }
    }

    pub fn extend(self: *Session, arena: Allocator, box_name: []const u8, minutes: u32) Allocator.Error!CallResult(void) {
        switch (self.backend) {
            .protocol => |c| {
                if (!c.hasFeature(.extend)) return .{ .ok = {} };
                return c.extend(arena, box_name, minutes);
            },
            .vercel_legacy => |vl| {
                const argv = try vercel.extendArgv(arena, vl.vercel_dir, box_name);
                const res = vercel.runCapturedWithForbidden(self.gpa, argv, vercel.extend_timeout_ms, vl.forbidden_root) catch |err| {
                    return .{ .err = .{ .rpc = .{ .code = wire.ErrorCode.internal_error, .message = @errorName(err) } } };
                };
                defer self.gpa.free(res.stdout);
                defer self.gpa.free(res.stderr);
                const ok = switch (res.term) {
                    .exited => |code| code == 0,
                    else => false,
                };
                if (ok) return .{ .ok = {} };
                const kind = markers.classifyCliError(res.stderr);
                const rpc_code: i64 = if (kind == .not_found_or_stopped) wire.ErrorCode.sandbox_stopped else wire.ErrorCode.internal_error;
                return .{ .err = .{ .rpc = .{ .code = rpc_code, .message = try arena.dupe(u8, firstNonEmptyLine(res.stderr)) } } };
            },
        }
    }

    pub fn list(
        self: *Session,
        arena: Allocator,
        prefix: []const u8,
        include_stopped: bool,
        limit: u32,
        cursor: ?[]const u8,
        timeout_ms: i64,
    ) Allocator.Error!CallResult(wire.ListResult) {
        switch (self.backend) {
            .protocol => |c| return c.list(arena, prefix, include_stopped, limit, cursor, timeout_ms),
            .vercel_legacy => |vl| {
                const argv = try vercel.listArgv(arena, vl.vercel_dir, prefix, cursor);
                const res = vercel.runCapturedLimitedWithForbidden(self.gpa, argv, timeout_ms, 2 * 1024 * 1024, 256 * 1024, vl.forbidden_root) catch |err| {
                    if (err == error.FileNotFound) {
                        return .{ .err = .{ .rpc = .{
                            .code = wire.ErrorCode.internal_error,
                            .message = "cli_missing",
                        } } };
                    }
                    return .{ .err = .{ .rpc = .{ .code = wire.ErrorCode.internal_error, .message = @errorName(err) } } };
                };
                defer self.gpa.free(res.stdout);
                defer self.gpa.free(res.stderr);
                const ok = switch (res.term) {
                    .exited => |code| code == 0,
                    else => false,
                };
                if (!ok) {
                    const detail = firstNonEmptyLine(if (res.stderr.len > 0) res.stderr else res.stdout);
                    return .{ .err = .{ .rpc = .{
                        .code = wire.ErrorCode.internal_error,
                        .message = try arena.dupe(u8, if (detail.len > 0) detail else "vercel sandbox list failed"),
                    } } };
                }
                const page = try list_parse.parseListPage(arena, res.stdout, res.stderr, prefix);
                var entries = try arena.alloc(wire.ListEntry, page.boxes.len);
                for (page.boxes, 0..) |b, i| {
                    entries[i] = .{ .name = b.name, .status = b.status };
                }
                return .{ .ok = .{
                    .sandboxes = entries,
                    .next_cursor = page.next_cursor,
                    .truncated = page.truncated,
                } };
            },
        }
    }

    pub fn remove(
        self: *Session,
        arena: Allocator,
        names: []const []const u8,
        delete_orphan_snapshots: bool,
        timeout_ms: i64,
    ) Allocator.Error!CallResult(wire.RemoveResult) {
        switch (self.backend) {
            .protocol => |c| return c.remove(arena, names, delete_orphan_snapshots, timeout_ms),
            .vercel_legacy => |vl| {
                if (names.len == 0) return .{ .ok = .{ .removed = &.{}, .failed = &.{} } };
                const batch_argv = try vercel.removeManyArgv(arena, vl.vercel_dir, names);
                if (vercel.runCapturedWithForbidden(self.gpa, batch_argv, timeout_ms, vl.forbidden_root)) |r| {
                    defer self.gpa.free(r.stdout);
                    defer self.gpa.free(r.stderr);
                    const batch_ok = switch (r.term) {
                        .exited => |code| code == 0,
                        else => false,
                    };
                    if (batch_ok or (names.len == 1 and markers.classifyCliError(r.stderr) == .not_found_or_stopped)) {
                        return .{ .ok = .{ .removed = try arena.dupe([]const u8, names), .failed = &.{} } };
                    }
                } else |_| {}

                var removed: std.ArrayList([]const u8) = .empty;
                var failed: std.ArrayList(wire.RemoveFailure) = .empty;
                for (names) |n| {
                    const one_argv = try vercel.removeArgv(arena, vl.vercel_dir, n);
                    const one_res = vercel.runCapturedWithForbidden(self.gpa, one_argv, timeout_ms, vl.forbidden_root) catch {
                        try failed.append(arena, .{ .name = n, .message = "remove failed" });
                        continue;
                    };
                    defer self.gpa.free(one_res.stdout);
                    defer self.gpa.free(one_res.stderr);
                    const ok = switch (one_res.term) {
                        .exited => |code| code == 0,
                        else => false,
                    };
                    if (ok or markers.classifyCliError(one_res.stderr) == .not_found_or_stopped) {
                        try removed.append(arena, n);
                    } else {
                        try failed.append(arena, .{ .name = n, .message = try arena.dupe(u8, firstNonEmptyLine(one_res.stderr)) });
                    }
                }
                return .{ .ok = .{
                    .removed = try removed.toOwnedSlice(arena),
                    .failed = try failed.toOwnedSlice(arena),
                } };
            },
        }
    }

    pub fn connect(
        self: *Session,
        arena: Allocator,
        box_name: []const u8,
        workdir: []const u8,
    ) Allocator.Error!CallResult(wire.ConnectResult) {
        switch (self.backend) {
            .protocol => |c| return c.connect(arena, box_name, workdir),
            .vercel_legacy => |vl| {
                const raw_argv = try vercel.connectArgv(arena, vl.vercel_dir, workdir, box_name);
                return .{ .ok = .{ .argv = raw_argv, .cwd = vl.vercel_dir } };
            },
        }
    }

    pub fn setupOptions(
        self: *Session,
        arena: Allocator,
        step: ?[]const u8,
        selected: []const wire.ConnectEnvPair,
    ) Allocator.Error!CallResult(wire.SetupOptionsResult) {
        return switch (self.backend) {
            .protocol => |c| c.setupOptions(arena, step, selected),
            .vercel_legacy => .{ .err = .{ .rpc = .{
                .code = wire.ErrorCode.unsupported_feature,
                .message = "setup not supported by legacy bridge",
            } } },
        };
    }

    pub fn setupApply(
        self: *Session,
        arena: Allocator,
        selected: []const wire.ConnectEnvPair,
    ) Allocator.Error!CallResult(wire.SetupApplyResult) {
        return switch (self.backend) {
            .protocol => |c| c.setupApply(arena, selected),
            .vercel_legacy => .{ .err = .{ .rpc = .{
                .code = wire.ErrorCode.unsupported_feature,
                .message = "setup not supported by legacy bridge",
            } } },
        };
    }

    /// Runs a remote command via `sandbox/exec` and captures stdout/stderr.
    /// Caller owns returned `CapturedExec.stdout` and `.stderr` (via `self.gpa`).
    pub fn execCaptured(
        self: *Session,
        arena: Allocator,
        box_name: []const u8,
        argv: []const []const u8,
        timeout_ms: i64,
        max_stdout: usize,
        max_stderr: usize,
    ) Allocator.Error!CallResult(CapturedExec) {
        switch (self.backend) {
            .protocol => |c| return c.execCaptured(arena, box_name, null, argv, &.{}, timeout_ms, max_stdout, max_stderr),
            .vercel_legacy => |vl| {
                var full: std.ArrayList([]const u8) = .empty;
                try full.appendSlice(arena, &.{ "vercel", "--cwd", vl.vercel_dir, "sandbox", "exec", box_name, "--" });
                try full.appendSlice(arena, argv);
                const res = vercel.runCapturedLimitedWithForbidden(self.gpa, full.items, timeout_ms, max_stdout, max_stderr, vl.forbidden_root) catch |err| {
                    return .{ .err = .{ .rpc = .{ .code = wire.ErrorCode.exec_failed, .message = @errorName(err) } } };
                };
                const code: u8 = switch (res.term) {
                    .exited => |c| c,
                    else => 1,
                };
                return .{ .ok = .{ .exit_code = code, .stdout = res.stdout, .stderr = res.stderr } };
            },
        }
    }

    /// Runs `sandbox/exec` streaming stdout/stderr live with cancel/kill support.
    pub fn execStream(
        self: *Session,
        arena: Allocator,
        params: ExecStreamParams,
        cb: OutputCallbacks,
    ) Allocator.Error!ExecStreamOutcome {
        switch (self.backend) {
            .protocol => |c| return c.execStream(arena, params, cb),
            .vercel_legacy => |vl| return runLegacyExecStream(self.gpa, arena, vl, params, cb),
        }
    }

    /// Sends legacy helper-based kill for `vercel_legacy` (protocol providers
    /// already handle `sandbox/kill` full-duplex inside `execStream`).
    pub fn sendLegacyHelperKill(
        self: *Session,
        arena: Allocator,
        box_name: []const u8,
        remote_helper_path: []const u8,
        nonce: []const u8,
        grace_ms: i64,
    ) bool {
        switch (self.backend) {
            .protocol => return true,
            .vercel_legacy => |vl| {
                const kill_timeout_ms = @max(@as(i64, 1500), grace_ms - 1000);
                const argv = vercel.execKillArgv(arena, vl.vercel_dir, box_name, remote_helper_path, nonce) catch return false;
                const res = vercel.runCapturedWithForbidden(self.gpa, argv, kill_timeout_ms, vl.forbidden_root) catch return false;
                defer self.gpa.free(res.stdout);
                defer self.gpa.free(res.stderr);
                return switch (res.term) {
                    .exited => |code| code == 0,
                    else => false,
                };
            },
        }
    }
};

fn runLegacyExecStream(
    gpa: Allocator,
    arena: Allocator,
    vl: Session.VercelLegacy,
    params: ExecStreamParams,
    cb: OutputCallbacks,
) Allocator.Error!ExecStreamOutcome {
    const zio = io_mod.getIo();
    var raw_argv: std.ArrayList([]const u8) = .empty;
    try raw_argv.appendSlice(arena, &.{ "vercel", "--cwd", vl.vercel_dir, "sandbox", "exec" });
    for (params.env_names) |ename| {
        if (!resolve_mod.isValidEnvName(ename)) continue;
        if (io_mod.getenv(ename) == null) continue;
        try raw_argv.appendSlice(arena, &.{ "--env", ename });
    }
    try raw_argv.appendSlice(arena, &.{ params.sandbox, "--" });
    try raw_argv.appendSlice(arena, params.argv);

    const prepared = vercel.prepareCommand(arena, raw_argv.items, vl.forbidden_root) catch |err| {
        if (err == error.FileNotFound) {
            return .{ .err = .{ .rpc = .{
                .code = wire.ErrorCode.internal_error,
                .message = "cli_missing",
            } } };
        }
        return error.OutOfMemory;
    };

    const spawned = process_group.spawn(zio, .{
        .argv = prepared.argv,
        .cwd = prepared.cwd,
        .environ_map = &prepared.environ_map,
        .stdin = .ignore,
        .stdout = .pipe,
        .stderr = .pipe,
        .pgid = 0,
    }, .{}) catch |err| {
        if (err == error.FileNotFound) {
            return .{ .err = .{ .rpc = .{ .code = wire.ErrorCode.internal_error, .message = "cli_missing" } } };
        }
        return .{ .err = .{ .rpc = .{ .code = wire.ErrorCode.exec_failed, .message = @errorName(err) } } };
    };

    var child = spawned.child;
    const pid = child.id.?;
    const slot = spawned.slot;
    var reaped = false;
    defer if (!reaped) {
        // Best-effort cleanup of the child's process group before reaping; ESRCH is expected if already gone.
        if (pid > 0) std.posix.kill(-pid, .KILL) catch {};
        process_group.release(slot);
        child.kill(zio);
    };

    var out_open = true;
    var err_open = true;
    const out_fd = child.stdout.?.handle;
    const err_fd = child.stderr.?.handle;
    var stop_triggered = false;
    var last_extend_ms = io_mod.milliTimestamp();

    var buf: [8192]u8 = undefined;
    while (out_open or err_open) {
        if (!stop_triggered and params.stop_flag != null and params.stop_flag.?.load(.acquire)) {
            stop_triggered = true;
            break;
        }
        if (params.enable_heartbeat) {
            const now = io_mod.milliTimestamp();
            if (now - last_extend_ms >= 5 * 60 * 1000) {
                last_extend_ms = now;
                if (vercel.extendArgv(arena, vl.vercel_dir, params.sandbox)) |eargv| {
                    if (vercel.runCapturedWithForbidden(gpa, eargv, vercel.extend_timeout_ms, vl.forbidden_root)) |eres| {
                        gpa.free(eres.stdout);
                        gpa.free(eres.stderr);
                    } else |_| {}
                } else |_| {}
            }
        }

        var pfds: [3]std.posix.pollfd = undefined;
        var nfds: usize = 0;
        var idx_out: ?usize = null;
        var idx_err: ?usize = null;
        var idx_sig: ?usize = null;
        if (out_open) {
            idx_out = nfds;
            pfds[nfds] = .{ .fd = out_fd, .events = std.posix.POLL.IN, .revents = 0 };
            nfds += 1;
        }
        if (err_open) {
            idx_err = nfds;
            pfds[nfds] = .{ .fd = err_fd, .events = std.posix.POLL.IN, .revents = 0 };
            nfds += 1;
        }
        if (params.signal_pipe_r) |sfd| {
            idx_sig = nfds;
            pfds[nfds] = .{ .fd = sfd, .events = std.posix.POLL.IN, .revents = 0 };
            nfds += 1;
        }

        const ready = std.posix.poll(pfds[0..nfds], 250) catch continue;
        if (ready == 0) continue;

        if (idx_sig) |si| {
            if ((pfds[si].revents & std.posix.POLL.IN) != 0) {
                var drain: [16]u8 = undefined;
                _ = std.c.read(pfds[si].fd, &drain, drain.len);
                stop_triggered = true;
                break;
            }
        }
        if (idx_out) |oi| {
            if ((pfds[oi].revents & (std.posix.POLL.IN | std.posix.POLL.HUP | std.posix.POLL.ERR)) != 0) {
                const n = std.c.read(out_fd, &buf, buf.len);
                if (n <= 0) {
                    out_open = false;
                } else {
                    // Best-effort live stdout forwarding; keep draining child pipe so it never deadlocks on SIGPIPE.
                    cb.on_stdout(cb.ctx, buf[0..@intCast(n)]) catch {};
                }
            }
        }
        if (idx_err) |ei| {
            if ((pfds[ei].revents & (std.posix.POLL.IN | std.posix.POLL.HUP | std.posix.POLL.ERR)) != 0) {
                const n = std.c.read(err_fd, &buf, buf.len);
                if (n <= 0) {
                    err_open = false;
                } else {
                    // Best-effort live stderr forwarding; keep draining child pipe to capture exit markers.
                    cb.on_stderr(cb.ctx, buf[0..@intCast(n)]) catch {};
                }
            }
        }
    }

    if (stop_triggered) {
        // Best-effort TERM to local CLI process group; ESRCH means the child already exited.
        if (pid > 0) std.posix.kill(-pid, .TERM) catch {};
        process_group.release(slot);
        child.kill(zio);
        reaped = true;
        return .{ .stopped = .{ .kill_confirmed = false, .saw_exec_reply = false } };
    }

    const term = child.wait(zio) catch {
        process_group.release(slot);
        reaped = true;
        return .{ .exited = 1 };
    };
    process_group.release(slot);
    reaped = true;
    const code: u8 = switch (term) {
        .exited => |c| c,
        else => 1,
    };
    return .{ .exited = code };
}

/// Provider-neutral destination key for `tool_admission.zig` (`placementDestination`),
/// so switching provider or team/project resets remote `"always"` grants automatically.
/// `workspace_root` is excluded from provider resolution (`vercel-labs/fx/205`).
pub fn readDestinationForAdmission(arena: Allocator, fx_home: []const u8, workspace_root: ?[]const u8) Allocator.Error![]const u8 {
    const home = io_mod.homeDir() orelse "";
    const policy = sandbox_policy.load(arena, fx_home, home) catch return try link.destinationKey(arena, fx_home);
    defer policy.destroy();
    const prov = policy.provider();
    if (std.mem.eql(u8, prov, resolve_mod.builtin_vercel_name)) {
        return try link.destinationKey(arena, fx_home);
    }
    const opened = try Session.open(arena, arena, prov, fx_home, home, workspace_root);
    const sess = switch (opened) {
        .ok => |s| s,
        else => return try arena.print("provider:{s}", .{prov}),
    };
    defer sess.close();
    const st = try sess.authStatus(arena, false);
    return switch (st) {
        .ok => |a| if (a.destination) |d| try arena.print("{s}:{s}", .{ sess.name(), d }) else try arena.print("{s}:default", .{sess.name()}),
        .err => try arena.print("provider:{s}", .{prov}),
    };
}

/// Provider-neutral agent readiness check for `tool_admission.zig` and `shell.zig`.
/// Returns `null` when ready, or an actionable setup/error message when not ready.
/// `workspace_root` is excluded from provider resolution (`vercel-labs/fx/205`).
pub fn checkReadyForAdmission(arena: Allocator, fx_home: []const u8, workspace_root: ?[]const u8) Allocator.Error!?[]const u8 {
    const home = io_mod.homeDir() orelse "";
    const policy = sandbox_policy.load(arena, fx_home, home) catch {
        if ((try link.readLink(arena, fx_home)) == null) {
            return try link.unlinkedAgentMessage(arena, fx_home);
        }
        return null;
    };
    defer policy.destroy();
    const prov = policy.provider();
    if (std.mem.eql(u8, prov, resolve_mod.builtin_vercel_name)) {
        if ((try link.readLink(arena, fx_home)) == null) {
            return try link.unlinkedAgentMessage(arena, fx_home);
        }
        return null;
    }
    const opened = try Session.open(arena, arena, prov, fx_home, home, workspace_root);
    const sess = switch (opened) {
        .ok => |s| s,
        .not_found => |m| return m,
        .refused => |m| return m,
        .invalid => |m| return m,
        .protocol_failed => |m| return m,
    };
    defer sess.close();
    const st = try sess.authStatus(arena, false);
    return switch (st) {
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
            break :blk a.setup_hint orelse a.login_hint orelse try arena.print("sandbox provider '{s}' is not ready.", .{sess.name()});
        },
        .err => |ce| try ce.formatForUser(arena, sess.name()),
    };
}

fn firstNonEmptyLine(text: []const u8) []const u8 {
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |raw| {
        const trimmed = std.mem.trim(u8, raw, " \t\r");
        if (trimmed.len > 0) return trimmed;
    }
    return "";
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
    try std.testing.expect(std.mem.startsWith(u8, dest, "provider:"));
    // The checkout-local provider must never have executed.
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(zio, canary, .{}));
}

test "Session.pinVercelDir replaces mutable sandbox/vercel with per-launch snapshot (fx/216)" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const zio = io_mod.getIo();

    try tmp.dir.createDirPath(zio, "fxhome/sandbox/vercel/.vercel");
    try tmp.dir.createDirPath(zio, "pinned/.vercel");
    const fx_home = try io_mod.dirRealpathAlloc(arena, tmp.dir, "fxhome");
    const pinned = try io_mod.dirRealpathAlloc(arena, tmp.dir, "pinned");

    const opened = try Session.open(std.testing.allocator, arena, "vercel", fx_home, fx_home, null);
    const sess = switch (opened) {
        .ok => |s| s,
        else => return error.TestUnexpectedResult,
    };
    defer sess.close();
    try sess.pinVercelDir(pinned);
    switch (sess.backend) {
        .vercel_legacy => |vl| try std.testing.expectEqualStrings(pinned, vl.vercel_dir),
        .protocol => return error.TestUnexpectedResult,
    }
}
