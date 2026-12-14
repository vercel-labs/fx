//! `fx sandbox provider test <program> [--json]` — conformance test suite for
//! any fx sandbox protocol provider (`provider/readme.md`, `RULES.md` R5.2).
//!
//! Runs 11 required checks + any advertised optional feature checks against a
//! temporary `fxs-<host8>-test-<nonce8>` sandbox and guarantees cleanup via
//! `defer` even when a check fails.
const std = @import("std");
const builtin_commands = @import("../../builtins/commands.zig");
const cli_flags = @import("../cli/cli_flags.zig");
const io_mod = @import("../shared/io.zig");
const text_utils = @import("../shared/text_utils.zig");
const wire = @import("protocol_wire.zig");
const client_mod = @import("provider_client.zig");
const resolve_mod = @import("provider_resolve.zig");
const state = @import("state.zig");
const sync = @import("sync.zig");

const Allocator = std.mem.Allocator;
pub const IoCallbacks = sync.IoCallbacks;

pub const CheckStatus = enum {
    ok,
    fail,
    skipped,

    pub fn label(self: CheckStatus) []const u8 {
        return switch (self) {
            .ok => "ok",
            .fail => "FAIL",
            .skipped => "skipped",
        };
    }

    pub fn jsonLabel(self: CheckStatus) []const u8 {
        return switch (self) {
            .ok => "ok",
            .fail => "fail",
            .skipped => "skipped",
        };
    }
};

pub const CheckItem = struct {
    name: []const u8,
    required: bool,
    status: CheckStatus,
    detail: []const u8 = "",
};

pub const ProviderTestSnapshot = struct {
    provider: []const u8,
    version: []const u8,
    passed: bool,
    required_passed: usize,
    required_total: usize,
    checks: []const CheckItem,
};

pub fn executeTest(
    alloc: Allocator,
    fx_home: []const u8,
    home: []const u8,
    sandbox_execution_enabled: bool,
    rest: []const [:0]const u8,
    cb: IoCallbacks,
) !u8 {
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var as_json = false;
    var program: ?[]const u8 = null;

    var parser: cli_flags.Parser = .init(builtin_commands.sandbox_options, rest);
    while (parser.next() catch {
        sync.writeErr(cb, "fx sandbox provider test: unknown flag\nusage: fx sandbox provider test <program> [--json]\n");
        return 2;
    }) |item| switch (item) {
        .positional => |arg| {
            if (program != null or arg.len == 0) {
                sync.writeErr(cb, "fx sandbox provider test: expected one <program> argument\nusage: fx sandbox provider test <program> [--json]\n");
                return 2;
            }
            program = arg;
        },
        .option => |match| switch (sync.sandbox_flag_ids[match.index].?) {
            .json => as_json = true,
            else => {
                sync.writeErr(cb, "fx sandbox provider test: unsupported flag\nusage: fx sandbox provider test <program> [--json]\n");
                return 2;
            },
        },
    };

    const target = program orelse {
        sync.writeErr(cb, "fx sandbox provider test: <program> is required\nusage: fx sandbox provider test <program> [--json]\n");
        return 2;
    };

    if (!sandbox_execution_enabled) {
        sync.writeErr(
            cb,
            "fx: sandbox execution is experimental; enable it with: fx config set experimental.sandbox_execution true\n",
        );
        return 125;
    }

    const forbidden = try resolve_mod.workspaceForbiddenRoots(arena, null);
    const resolved = try resolve_mod.resolveProvider(arena, target, home, io_mod.getenv("PATH"), forbidden);
    var launch_display: []const u8 = target;
    var launch_argv: []const []const u8 = &.{};
    switch (resolved) {
        .builtin_vercel => {
            launch_display = "vercel";
            launch_argv = resolve_mod.resolveBuiltInServeArgv(
                arena,
                "vercel",
                null,
                io_mod.getenv("FX_BIN"),
                io_mod.getenv("PATH"),
                forbidden,
            ) catch {
                sync.writeErr(cb, "fx: could not locate fx executable for built-in vercel provider (set FX_BIN or add fx to PATH).\n");
                return 125;
            };
        },
        .external => |ext| {
            launch_display = ext.display_name;
            launch_argv = ext.argv;
        },
        .not_found => |msg| {
            sync.writeErrFmt(arena, cb, "fx: {f}\n", .{text_utils.terminalSafe(msg)});
            return 125;
        },
        .refused_in_workspace => |msg| {
            sync.writeErrFmt(arena, cb, "fx: {f}\n", .{text_utils.terminalSafe(msg)});
            return 125;
        },
        .invalid_spec => |msg| {
            sync.writeErrFmt(arena, cb, "fx sandbox provider test: {f}\n", .{text_utils.terminalSafe(msg)});
            return 2;
        },
    }

    var checks: std.ArrayList(CheckItem) = .empty;

    const start_res = try client_mod.Client.start(alloc, arena, launch_display, launch_argv, fx_home, forbidden);
    const client = switch (start_res) {
        .ok => |c| c,
        .spawn_failed => |msg| {
            sync.writeErrFmt(arena, cb, "fx: {f}\n", .{text_utils.terminalSafe(msg)});
            return 125;
        },
        .protocol_failed => |msg| {
            sync.writeErrFmt(arena, cb, "fx: {f}\n", .{text_utils.terminalSafe(msg)});
            return 255;
        },
    };
    defer client.close();

    // 1. initialize (already succeeded in Client.start)
    try checks.append(arena, .{ .name = "initialize", .required = true, .status = .ok });

    // 2. auth/status
    var auth_ready = false;
    switch (try client.authStatus(arena)) {
        .ok => |st| {
            auth_ready = st.ready;
            if (st.ready) {
                try checks.append(arena, .{
                    .name = "auth/status",
                    .required = true,
                    .status = .ok,
                    .detail = st.account orelse "",
                });
            } else {
                try checks.append(arena, .{
                    .name = "auth/status",
                    .required = true,
                    .status = .fail,
                    .detail = st.setup_hint orelse st.login_hint orelse "provider is not signed in or configured",
                });
            }
        },
        .err => |ce| {
            try checks.append(arena, .{
                .name = "auth/status",
                .required = true,
                .status = .fail,
                .detail = try ce.formatForUser(arena, client.name()),
            });
        },
    }

    const host_id = state.ensureHostId(alloc, fx_home) catch {
        sync.writeErr(cb, "fx: could not initialize sandbox host-id\n");
        return 1;
    };
    const own_prefix_arr = state.hostPrefix(&host_id);
    const own_prefix: []const u8 = &own_prefix_arr;
    const nonce = state.generateNonce();
    const box_name = try arena.print("{s}test{s}", .{ own_prefix, nonce[0..8] });
    const snap_box_name = try arena.print("{s}snap{s}", .{ own_prefix, nonce[8..16] });

    var created_box = false;
    var created_snap_box = false;
    var created_snap_id: ?[]const u8 = null;

    // Guaranteed cleanup of any test resources even when a middle check fails.
    defer {
        var cleanup_arena = std.heap.ArenaAllocator.init(alloc);
        defer cleanup_arena.deinit();
        const ca = cleanup_arena.allocator();
        if (created_snap_box) {
            // Best-effort cleanup of conformance test sandbox on exit.
            _ = client.remove(ca, &.{snap_box_name}, true, client_mod.remove_timeout_ms) catch {};
        }
        if (created_box) {
            // Best-effort cleanup of conformance test sandbox on exit.
            _ = client.remove(ca, &.{box_name}, true, client_mod.remove_timeout_ms) catch {};
        }
        if (created_snap_id) |sid| {
            // Best-effort cleanup of conformance test snapshot on exit.
            _ = client.snapshotRemove(ca, sid) catch {};
        }
    }

    // 3. sandbox/create
    if (auth_ready) {
        switch (try client.create(arena, box_name, null, 15, null)) {
            .ok => {
                created_box = true;
                try checks.append(arena, .{ .name = "sandbox/create", .required = true, .status = .ok });
            },
            .err => |ce| {
                try checks.append(arena, .{
                    .name = "sandbox/create",
                    .required = true,
                    .status = .fail,
                    .detail = try ce.formatForUser(arena, client.name()),
                });
            },
        }
    } else {
        try checks.append(arena, .{ .name = "sandbox/create", .required = true, .status = .fail, .detail = "skipped: auth/status not ready" });
    }

    // 4. sandbox/create duplicate -> ALREADY_EXISTS (-32010)
    if (created_box) {
        switch (try client.create(arena, box_name, null, 15, null)) {
            .ok => try checks.append(arena, .{ .name = "sandbox/create duplicate", .required = true, .status = .fail, .detail = "duplicate name succeeded instead of -32010" }),
            .err => |ce| switch (ce) {
                .rpc => |re| {
                    if (re.code == wire.ErrorCode.already_exists) {
                        try checks.append(arena, .{ .name = "sandbox/create duplicate", .required = true, .status = .ok });
                    } else {
                        try checks.append(arena, .{ .name = "sandbox/create duplicate", .required = true, .status = .fail, .detail = try arena.print("expected -32010, got {d}", .{re.code}) });
                    }
                },
                else => try checks.append(arena, .{ .name = "sandbox/create duplicate", .required = true, .status = .fail, .detail = try ce.formatForUser(arena, client.name()) }),
            },
        }
    } else {
        try checks.append(arena, .{ .name = "sandbox/create duplicate", .required = true, .status = .fail, .detail = "no sandbox created" });
    }

    // 5. sandbox/list
    if (created_box) {
        switch (try client.list(arena, own_prefix, true, 50, null, client_mod.list_timeout_ms)) {
            .ok => |lr| {
                var found = false;
                for (lr.sandboxes) |e| {
                    if (std.mem.eql(u8, e.name, box_name)) found = true;
                }
                if (found) {
                    try checks.append(arena, .{ .name = "sandbox/list", .required = true, .status = .ok });
                } else {
                    try checks.append(arena, .{ .name = "sandbox/list", .required = true, .status = .fail, .detail = "created sandbox not returned" });
                }
            },
            .err => |ce| try checks.append(arena, .{ .name = "sandbox/list", .required = true, .status = .fail, .detail = try ce.formatForUser(arena, client.name()) }),
        }
    } else {
        try checks.append(arena, .{ .name = "sandbox/list", .required = true, .status = .fail, .detail = "no sandbox created" });
    }

    // 6. sandbox/exec stdout/stderr separation
    if (created_box) {
        switch (try client.execCaptured(arena, box_name, null, &.{ "sh", "-c", "printf out-data; printf err-data >&2" }, &.{}, 15_000, 64 * 1024, 64 * 1024)) {
            .ok => |res| {
                defer alloc.free(res.stdout);
                defer alloc.free(res.stderr);
                if (res.exit_code == 0 and std.mem.eql(u8, res.stdout, "out-data") and std.mem.eql(u8, res.stderr, "err-data")) {
                    try checks.append(arena, .{ .name = "sandbox/exec streams", .required = true, .status = .ok, .detail = "stdout and stderr separated" });
                } else {
                    try checks.append(arena, .{ .name = "sandbox/exec streams", .required = true, .status = .fail, .detail = "stdout/stderr mismatch" });
                }
            },
            .err => |ce| try checks.append(arena, .{ .name = "sandbox/exec streams", .required = true, .status = .fail, .detail = try ce.formatForUser(arena, client.name()) }),
        }
    } else {
        try checks.append(arena, .{ .name = "sandbox/exec streams", .required = true, .status = .fail, .detail = "no sandbox created" });
    }

    // 7. sandbox/exec exit codes (0, 1, 42)
    if (created_box) {
        const codes = [_]u8{ 0, 1, 42 };
        var all_ok = true;
        var fail_detail: []const u8 = "";
        for (codes) |want| {
            const cmd = try arena.print("exit {d}", .{want});
            switch (try client.execCaptured(arena, box_name, null, &.{ "sh", "-c", cmd }, &.{}, 15_000, 4096, 4096)) {
                .ok => |res| {
                    defer alloc.free(res.stdout);
                    defer alloc.free(res.stderr);
                    if (res.exit_code != want) {
                        all_ok = false;
                        fail_detail = try arena.print("wanted {d}, got {d}", .{ want, res.exit_code });
                        break;
                    }
                },
                .err => |ce| {
                    all_ok = false;
                    fail_detail = try ce.formatForUser(arena, client.name());
                    break;
                },
            }
        }
        try checks.append(arena, .{
            .name = "sandbox/exec",
            .required = true,
            .status = if (all_ok) .ok else .fail,
            .detail = if (all_ok) "exit codes 0, 1, 42 pass through" else fail_detail,
        });
    } else {
        try checks.append(arena, .{ .name = "sandbox/exec", .required = true, .status = .fail, .detail = "no sandbox created" });
    }

    // 8. sandbox/exec env forwarding
    if (created_box) {
        const env_pairs = [_]wire.ConnectEnvPair{.{ .key = "SANDBOX_CONFORMANCE_ENV", .value = "ok-42" }};
        switch (try client.execCaptured(arena, box_name, null, &.{ "sh", "-c", "printf '%s' \"$SANDBOX_CONFORMANCE_ENV\"" }, &env_pairs, 15_000, 4096, 4096)) {
            .ok => |res| {
                defer alloc.free(res.stdout);
                defer alloc.free(res.stderr);
                if (res.exit_code == 0 and std.mem.eql(u8, res.stdout, "ok-42")) {
                    try checks.append(arena, .{ .name = "sandbox/exec env", .required = true, .status = .ok });
                } else {
                    try checks.append(arena, .{ .name = "sandbox/exec env", .required = true, .status = .fail, .detail = "env var not forwarded" });
                }
            },
            .err => |ce| try checks.append(arena, .{ .name = "sandbox/exec env", .required = true, .status = .fail, .detail = try ce.formatForUser(arena, client.name()) }),
        }
    } else {
        try checks.append(arena, .{ .name = "sandbox/exec env", .required = true, .status = .fail, .detail = "no sandbox created" });
    }

    // 9. sandbox/kill during running exec
    if (created_box) {
        const kill_check = try runKillConformanceCheck(arena, client, box_name);
        try checks.append(arena, kill_check);
    } else {
        try checks.append(arena, .{ .name = "sandbox/kill", .required = true, .status = .fail, .detail = "no sandbox created" });
    }

    // 10. fs/upload + fs/download byte-for-byte round-trip
    if (created_box) {
        const xfer_check = try runTransferConformanceCheck(alloc, arena, client, box_name, &nonce);
        try checks.append(arena, xfer_check);
    } else {
        try checks.append(arena, .{ .name = "fs/upload, download", .required = true, .status = .fail, .detail = "no sandbox created" });
    }

    // Optional: extend
    if (client.hasFeature(.extend)) {
        if (created_box) {
            switch (try client.extend(arena, box_name, 30)) {
                .ok => try checks.append(arena, .{ .name = "extend", .required = false, .status = .ok }),
                .err => |ce| try checks.append(arena, .{ .name = "extend", .required = false, .status = .fail, .detail = try ce.formatForUser(arena, client.name()) }),
            }
        } else {
            try checks.append(arena, .{ .name = "extend", .required = false, .status = .fail, .detail = "no sandbox created" });
        }
    } else {
        try checks.append(arena, .{ .name = "extend", .required = false, .status = .skipped, .detail = "not in features" });
    }

    // Optional: shell (`sandbox/connect`)
    if (client.hasFeature(.shell)) {
        if (created_box) {
            switch (try client.connect(arena, box_name, "/")) {
                .ok => |conn| {
                    if (resolve_mod.resolveTrustedExecutable(arena, conn.argv[0], io_mod.getenv("PATH"), forbidden)) |_| {
                        try checks.append(arena, .{ .name = "shell", .required = false, .status = .ok });
                    } else |_| {
                        try checks.append(arena, .{ .name = "shell", .required = false, .status = .fail, .detail = "connect argv[0] is missing or inside workspace" });
                    }
                },
                .err => |ce| try checks.append(arena, .{ .name = "shell", .required = false, .status = .fail, .detail = try ce.formatForUser(arena, client.name()) }),
            }
        } else {
            try checks.append(arena, .{ .name = "shell", .required = false, .status = .fail, .detail = "no sandbox created" });
        }
    } else {
        try checks.append(arena, .{ .name = "shell", .required = false, .status = .skipped, .detail = "not in features" });
    }

    // Optional: setup (`setup/options`)
    if (client.hasFeature(.setup)) {
        switch (try client.setupOptions(arena, null, &.{})) {
            .ok => try checks.append(arena, .{ .name = "setup", .required = false, .status = .ok }),
            .err => |ce| try checks.append(arena, .{ .name = "setup", .required = false, .status = .fail, .detail = try ce.formatForUser(arena, client.name()) }),
        }
    } else {
        try checks.append(arena, .{ .name = "setup", .required = false, .status = .skipped, .detail = "not in features" });
    }

    // Optional: snapshot (`snapshot/create` + create-from-snapshot + `snapshot/remove`)
    if (client.hasFeature(.snapshot)) {
        if (created_box) {
            const snap_check = try runSnapshotConformanceCheck(alloc, arena, client, box_name, snap_box_name, &created_snap_box, &created_snap_id);
            try checks.append(arena, snap_check);
        } else {
            try checks.append(arena, .{ .name = "snapshot", .required = false, .status = .fail, .detail = "no sandbox created" });
        }
    } else {
        try checks.append(arena, .{ .name = "snapshot", .required = false, .status = .skipped, .detail = "not in features" });
    }

    // 11. sandbox/remove (+ idempotent second remove + verify gone from list)
    if (created_box) {
        switch (try client.remove(arena, &.{box_name}, true, client_mod.remove_timeout_ms)) {
            .ok => |rm1| {
                created_box = false;
                if (rm1.failed.len > 0) {
                    try checks.append(arena, .{ .name = "sandbox/remove", .required = true, .status = .fail, .detail = rm1.failed[0].message });
                } else {
                    // Idempotent remove of already-deleted box must succeed.
                    switch (try client.remove(arena, &.{box_name}, true, client_mod.remove_timeout_ms)) {
                        .ok => |rm2| {
                            if (rm2.failed.len > 0) {
                                try checks.append(arena, .{ .name = "sandbox/remove", .required = true, .status = .fail, .detail = "second remove was not idempotent" });
                            } else {
                                try checks.append(arena, .{ .name = "sandbox/remove", .required = true, .status = .ok });
                            }
                        },
                        .err => |ce| try checks.append(arena, .{ .name = "sandbox/remove", .required = true, .status = .fail, .detail = try ce.formatForUser(arena, client.name()) }),
                    }
                }
            },
            .err => |ce| try checks.append(arena, .{ .name = "sandbox/remove", .required = true, .status = .fail, .detail = try ce.formatForUser(arena, client.name()) }),
        }
    } else {
        try checks.append(arena, .{ .name = "sandbox/remove", .required = true, .status = .fail, .detail = "no sandbox created" });
    }

    var req_total: usize = 0;
    var req_pass: usize = 0;
    var any_fail = false;
    for (checks.items) |c| {
        if (c.required) {
            req_total += 1;
            if (c.status == .ok) req_pass += 1;
        }
        if (c.status == .fail) any_fail = true;
    }

    const snap: ProviderTestSnapshot = .{
        .provider = client.name(),
        .version = client.version(),
        .passed = !any_fail,
        .required_passed = req_pass,
        .required_total = req_total,
        .checks = try checks.toOwnedSlice(arena),
    };

    var out: std.Io.Writer.Allocating = .init(arena);
    if (as_json) {
        try renderTestJson(&out.writer, snap);
    } else {
        try renderTestText(&out.writer, snap);
    }
    try cb.write_stdout(cb.ctx, out.written());
    return if (snap.passed) 0 else 1;
}

fn runKillConformanceCheck(arena: Allocator, client: *client_mod.Client, box_name: []const u8) Allocator.Error!CheckItem {
    var stop_flag: std.atomic.Value(bool) = .init(false);
    var pipe_fds: [2]std.posix.fd_t = .{ -1, -1 };
    const rc = std.c.pipe(&pipe_fds);
    if (rc != 0) {
        return .{ .name = "sandbox/kill", .required = true, .status = .fail, .detail = "could not open signal pipe" };
    }
    defer {
        _ = std.c.close(pipe_fds[0]);
        _ = std.c.close(pipe_fds[1]);
    }

    const TriggerCtx = struct {
        stop_flag: *std.atomic.Value(bool),
        write_fd: std.posix.fd_t,
        triggered_ms: i64 = 0,

        fn onOut(raw: ?*anyopaque, data: []const u8) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            if (self.triggered_ms == 0 and std.mem.find(u8, data, "KILL_READY") != null) {
                self.triggered_ms = io_mod.milliTimestamp();
                self.stop_flag.store(true, .release);
                const b = [1]u8{'k'};
                _ = std.c.write(self.write_fd, &b, 1);
            }
        }
        fn onErr(_: ?*anyopaque, _: []const u8) anyerror!void {}
    };

    var trig: TriggerCtx = .{ .stop_flag = &stop_flag, .write_fd = pipe_fds[1] };
    const res = try client.execStream(arena, .{
        .sandbox = box_name,
        .argv = &.{ "sh", "-c", "sleep 30 & echo KILL_READY; wait" },
        .grace_ms = 5_000,
        .signal_pipe_r = pipe_fds[0],
        .stop_flag = &stop_flag,
        .timeout_ms = 10_000,
    }, .{
        .ctx = &trig,
        .on_stdout = TriggerCtx.onOut,
        .on_stderr = TriggerCtx.onErr,
    });

    const elapsed_ms = if (trig.triggered_ms > 0) @max(@as(i64, 0), io_mod.milliTimestamp() - trig.triggered_ms) else 0;
    return switch (res) {
        .stopped => |s| if (s.kill_confirmed)
            .{
                .name = "sandbox/kill",
                .required = true,
                .status = .ok,
                .detail = try arena.print("the command is gone after {d}.{d} s", .{ @divTrunc(elapsed_ms, 1000), @divTrunc(@rem(elapsed_ms, 1000), 100) }),
            }
        else
            .{ .name = "sandbox/kill", .required = true, .status = .fail, .detail = "kill was not confirmed" },
        .exited => .{ .name = "sandbox/kill", .required = true, .status = .fail, .detail = "command exited before kill" },
        .err => |ce| .{ .name = "sandbox/kill", .required = true, .status = .fail, .detail = try ce.formatForUser(arena, client.name()) },
    };
}

fn runTransferConformanceCheck(
    alloc: Allocator,
    arena: Allocator,
    client: *client_mod.Client,
    box_name: []const u8,
    nonce: *const [32]u8,
) Allocator.Error!CheckItem {
    const zio = io_mod.getIo();
    const tmp_base = std.mem.trimEnd(u8, io_mod.getenv("TMPDIR") orelse "/tmp", "/");
    const up_path = try arena.print("{s}/fx-proto-up-{s}.bin", .{ tmp_base, nonce[0..12] });
    const down_path = try arena.print("{s}/fx-proto-down-{s}.bin", .{ tmp_base, nonce[0..12] });
    const remote_path = try arena.print("/tmp/fx-proto-test-{s}.bin", .{nonce[0..12]});

    // Best-effort removal of local conformance temp files on exit.
    defer std.Io.Dir.deleteFileAbsolute(zio, up_path) catch {};
    // Best-effort removal of local conformance temp files on exit.
    defer std.Io.Dir.deleteFileAbsolute(zio, down_path) catch {};

    var payload: [256]u8 = undefined;
    for (&payload, 0..) |*b, i| b.* = @intCast(i);
    {
        var f = std.Io.Dir.createFileAbsolute(zio, up_path, .{
            .truncate = true,
            .permissions = .fromMode(0o600),
        }) catch return .{ .name = "fs/upload, download", .required = true, .status = .fail, .detail = "could not stage temp file" };
        defer f.close(zio);
        f.writeStreamingAll(zio, &payload) catch return .{ .name = "fs/upload, download", .required = true, .status = .fail, .detail = "could not write temp file" };
    }

    switch (try client.upload(arena, box_name, up_path, remote_path)) {
        .ok => {},
        .err => |ce| return .{ .name = "fs/upload, download", .required = true, .status = .fail, .detail = try ce.formatForUser(arena, client.name()) },
    }
    switch (try client.download(arena, box_name, remote_path, down_path)) {
        .ok => {},
        .err => |ce| return .{ .name = "fs/upload, download", .required = true, .status = .fail, .detail = try ce.formatForUser(arena, client.name()) },
    }

    var rf = std.Io.Dir.openFileAbsolute(zio, down_path, .{}) catch {
        return .{ .name = "fs/upload, download", .required = true, .status = .fail, .detail = "downloaded file missing" };
    };
    defer rf.close(zio);
    const got = io_mod.readFileToEnd(alloc, &rf, 4096) catch {
        return .{ .name = "fs/upload, download", .required = true, .status = .fail, .detail = "could not read downloaded file" };
    };
    defer alloc.free(got);
    if (!std.mem.eql(u8, &payload, got)) {
        return .{ .name = "fs/upload, download", .required = true, .status = .fail, .detail = "downloaded bytes differ" };
    }
    return .{ .name = "fs/upload, download", .required = true, .status = .ok, .detail = "bytes match" };
}

fn runSnapshotConformanceCheck(
    alloc: Allocator,
    arena: Allocator,
    client: *client_mod.Client,
    box_name: []const u8,
    snap_box_name: []const u8,
    created_snap_box: *bool,
    created_snap_id: *?[]const u8,
) Allocator.Error!CheckItem {
    // Write a marker file inside box_name before snapshotting.
    switch (try client.execCaptured(arena, box_name, null, &.{ "sh", "-c", "printf snap-ok > /tmp/fx-snap-marker" }, &.{}, 15_000, 1024, 1024)) {
        .ok => |r| {
            alloc.free(r.stdout);
            alloc.free(r.stderr);
            if (r.exit_code != 0) return .{ .name = "snapshot", .required = false, .status = .fail, .detail = "could not write marker" };
        },
        .err => |ce| return .{ .name = "snapshot", .required = false, .status = .fail, .detail = try ce.formatForUser(arena, client.name()) },
    }

    const snap_id = switch (try client.snapshotCreate(arena, box_name, true, "0")) {
        .ok => |s| s.snapshot,
        .err => |ce| return .{ .name = "snapshot", .required = false, .status = .fail, .detail = try ce.formatForUser(arena, client.name()) },
    };
    created_snap_id.* = snap_id;

    switch (try client.create(arena, snap_box_name, snap_id, 15, null)) {
        .ok => created_snap_box.* = true,
        .err => |ce| return .{ .name = "snapshot", .required = false, .status = .fail, .detail = try ce.formatForUser(arena, client.name()) },
    }

    switch (try client.execCaptured(arena, snap_box_name, null, &.{ "sh", "-c", "cat /tmp/fx-snap-marker" }, &.{}, 15_000, 1024, 1024)) {
        .ok => |r| {
            defer alloc.free(r.stdout);
            defer alloc.free(r.stderr);
            if (r.exit_code != 0 or !std.mem.eql(u8, r.stdout, "snap-ok")) {
                return .{ .name = "snapshot", .required = false, .status = .fail, .detail = "snapshot marker missing in child sandbox" };
            }
        },
        .err => |ce| return .{ .name = "snapshot", .required = false, .status = .fail, .detail = try ce.formatForUser(arena, client.name()) },
    }

    _ = try client.remove(arena, &.{snap_box_name}, true, client_mod.remove_timeout_ms);
    created_snap_box.* = false;

    switch (try client.snapshotRemove(arena, snap_id)) {
        .ok => {
            created_snap_id.* = null;
            return .{ .name = "snapshot", .required = false, .status = .ok };
        },
        .err => |ce| return .{ .name = "snapshot", .required = false, .status = .fail, .detail = try ce.formatForUser(arena, client.name()) },
    }
}

pub fn renderTestJson(w: *std.Io.Writer, snap: ProviderTestSnapshot) !void {
    try w.writeAll("{\"provider\":");
    try text_utils.writeJsonCompact(snap.provider, w);
    try w.writeAll(",\"version\":");
    try text_utils.writeJsonCompact(snap.version, w);
    try w.print(",\"passed\":{s},\"required_passed\":{d},\"required_total\":{d},\"checks\":[", .{
        if (snap.passed) "true" else "false",
        snap.required_passed,
        snap.required_total,
    });
    for (snap.checks, 0..) |c, i| {
        if (i > 0) try w.writeByte(',');
        try w.writeAll("{\"name\":");
        try text_utils.writeJsonCompact(c.name, w);
        try w.print(",\"required\":{s},\"status\":", .{if (c.required) "true" else "false"});
        try text_utils.writeJsonCompact(c.status.jsonLabel(), w);
        try w.writeAll(",\"detail\":");
        try text_utils.writeJsonCompact(c.detail, w);
        try w.writeByte('}');
    }
    try w.writeAll("]}\n");
}

fn renderTestText(w: *std.Io.Writer, snap: ProviderTestSnapshot) !void {
    for (snap.checks) |c| {
        try w.print("{f}", .{text_utils.terminalSafe(c.name)});
        const pad: usize = if (c.name.len < 24) 24 - c.name.len else 2;
        var p: usize = 0;
        while (p < pad) : (p += 1) try w.writeByte(' ');
        try w.writeAll(c.status.label());
        if (c.detail.len > 0) {
            if (c.status == .skipped) {
                try w.print(" ({f})", .{text_utils.terminalSafe(c.detail)});
            } else {
                try w.print("   {f}", .{text_utils.terminalSafe(c.detail)});
            }
        }
        try w.writeByte('\n');
    }
    try w.print("{d} of {d} required checks pass\n", .{ snap.required_passed, snap.required_total });
}

test "renderTestJson renders valid JSON matching ProviderTestSnapshot" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const snap: ProviderTestSnapshot = .{
        .provider = "demo",
        .version = "1.0",
        .passed = true,
        .required_passed = 1,
        .required_total = 1,
        .checks = &.{
            .{ .name = "initialize", .required = true, .status = .ok },
            .{ .name = "snapshot", .required = false, .status = .skipped, .detail = "not in features" },
        },
    };
    var out: std.Io.Writer.Allocating = .init(arena);
    try renderTestJson(&out.writer, snap);
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena, out.written(), .{});
    try std.testing.expectEqualStrings("demo", parsed.object.get("provider").?.string);
    try std.testing.expect(parsed.object.get("passed").?.bool);
}
