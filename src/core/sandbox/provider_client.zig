//! Full-duplex JSON-RPC 2.0 stdio client for the fx sandbox protocol
//! (`tests/tla/sandbox/SandboxProtocol.tla`).
//!
//! Spawns provider programs only through `src/core/shared/process_group.zig`
//! with secret-stripped environments (`provider_resolve.zig`). Every wait has a
//! deadline or signal-pipe cancel (`RULES.md` R2.3, R2.4), and `close()` guarantees
//! no provider process outlives fx (R3.9).
const std = @import("std");
const builtin = @import("builtin");
const version_mod = @import("../../version.zig");
const debug_trace = @import("../shared/debug_trace.zig");
const io_mod = @import("../shared/io.zig");
const process_group = @import("../shared/process_group.zig");
const text_utils = @import("../shared/text_utils.zig");
const wire = @import("protocol_wire.zig");
const resolve_mod = @import("provider_resolve.zig");

const Allocator = std.mem.Allocator;

pub const init_timeout_ms: i64 = 10_000;
pub const auth_timeout_ms: i64 = 10_000;
pub const create_timeout_ms: i64 = 60_000;
pub const transfer_timeout_ms: i64 = 300_000;
pub const apply_timeout_ms: i64 = 120_000;
pub const patch_timeout_ms: i64 = 120_000;
pub const tar_timeout_ms: i64 = 300_000;
pub const extend_timeout_ms: i64 = 30_000;
pub const list_timeout_ms: i64 = 30_000;
pub const sweep_timeout_ms: i64 = 5_000;
pub const remove_timeout_ms: i64 = 30_000;
pub const snapshot_create_timeout_ms: i64 = 300_000;
pub const snapshot_remove_timeout_ms: i64 = 30_000;
pub const setup_timeout_ms: i64 = 30_000;
pub const connect_rpc_timeout_ms: i64 = 10_000;
pub const shutdown_wait_ms: i64 = 500;
pub const max_patch_stdout_bytes: usize = 64 * 1024 * 1024;
const heartbeat_extend_interval_ms: i64 = 5 * 60 * 1000;

pub const CallError = union(enum) {
    rpc: wire.RpcError,
    protocol: []const u8,
    crashed: []const u8,
    timed_out: []const u8,

    pub fn isProtocolOrCrash(self: CallError) bool {
        return switch (self) {
            .protocol, .crashed => true,
            .rpc, .timed_out => false,
        };
    }

    pub fn formatForUser(self: CallError, arena: Allocator, provider_name: []const u8) Allocator.Error![]const u8 {
        return switch (self) {
            .rpc => |e| arena.print("{f}", .{text_utils.terminalSafe(e.message)}),
            .protocol => |d| arena.print("provider {f} broke the protocol: {f}", .{
                text_utils.terminalSafe(provider_name),
                text_utils.terminalSafe(d),
            }),
            .crashed => |d| arena.print("provider {f} exited unexpectedly: {f}", .{
                text_utils.terminalSafe(provider_name),
                text_utils.terminalSafe(d),
            }),
            .timed_out => |m| arena.print("provider {f} timed out during {s}", .{
                text_utils.terminalSafe(provider_name),
                m,
            }),
        };
    }
};

pub fn CallResult(comptime T: type) type {
    return union(enum) {
        ok: T,
        err: CallError,
    };
}

pub const StartResult = union(enum) {
    ok: *Client,
    spawn_failed: []const u8,
    protocol_failed: []const u8,
};

pub const OutputCallbacks = struct {
    ctx: ?*anyopaque = null,
    on_stdout: *const fn (?*anyopaque, []const u8) anyerror!void,
    on_stderr: *const fn (?*anyopaque, []const u8) anyerror!void,
};

pub const ExecStreamParams = struct {
    sandbox: []const u8,
    cwd: ?[]const u8 = null,
    argv: []const []const u8,
    env_names: []const []const u8 = &.{},
    explicit_env: []const wire.ConnectEnvPair = &.{},
    grace_ms: i64 = 5_000,
    signal_pipe_r: ?std.posix.fd_t = null,
    stop_flag: ?*const std.atomic.Value(bool) = null,
    enable_heartbeat: bool = false,
    timeout_ms: ?i64 = null,
};

pub const ExecStreamOutcome = union(enum) {
    exited: u8,
    stopped: struct {
        kill_confirmed: bool,
        saw_exec_reply: bool,
    },
    err: CallError,
};

pub const CapturedExec = struct {
    exit_code: u8,
    stdout: []u8,
    stderr: []u8,
};

pub const Client = struct {
    gpa: Allocator,
    display_name: []u8,
    provider_name: []u8,
    provider_version: []u8,
    features: wire.FeatureSet,
    child: std.process.Child,
    pid: std.posix.pid_t,
    slot: process_group.Slot,
    stdin_closed: bool = false,
    reaped: bool = false,
    next_id: i64 = 1,
    stdout_buf: std.ArrayList(u8) = .empty,
    stderr_buf: std.ArrayList(u8) = .empty,
    /// Custom model provider secret env names stripped from provider & remote exec.
    extra_stripped_envs: [][]u8 = &.{},
    /// Stashed response received out-of-order (e.g. `sandbox/exec` finishing
    /// while we wait for `sandbox/kill` or `sandbox/extend`).
    stashed_frames: std.ArrayList(u8) = .empty,

    /// Spawns the provider executable with a secret-stripped environment and runs
    /// the mandatory `initialize` handshake (pinning `protocolVersion == 1`).
    pub fn start(
        gpa: Allocator,
        arena: Allocator,
        display_name: []const u8,
        argv: []const []const u8,
        fx_home: []const u8,
        forbidden_roots: []const []const u8,
    ) Allocator.Error!StartResult {
        if (comptime builtin.target.os.tag == .wasi) {
            return .{ .spawn_failed = "sandbox providers are not supported on wasm" };
        }
        const zio = io_mod.getIo();
        var inherited = io_mod.cloneEnvironMap(arena) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => std.process.Environ.Map.init(arena),
        };
        const custom_secret_envs = try resolve_mod.readCustomProviderSecretEnvNames(arena, fx_home);
        var env_map = try resolve_mod.buildProviderEnvironMap(arena, &inherited, custom_secret_envs, forbidden_roots);
        const safe_cwd = resolve_mod.safeProviderCwd(arena, fx_home);

        const spawned = process_group.spawn(zio, .{
            .argv = argv,
            .cwd = safe_cwd,
            .environ_map = &env_map,
            .stdin = .pipe,
            .stdout = .pipe,
            .stderr = .pipe,
            .pgid = 0,
        }, .{}) catch |err| {
            return .{ .spawn_failed = try arena.print("could not start provider '{s}': {s}", .{ display_name, @errorName(err) }) };
        };

        const client = blk: {
            var owned_stripped: std.ArrayList([]u8) = .empty;
            errdefer {
                for (owned_stripped.items) |s| gpa.free(s);
                owned_stripped.deinit(gpa);
            }
            for (custom_secret_envs) |env_name| {
                try owned_stripped.append(gpa, try gpa.dupe(u8, env_name));
            }

            const owned_display_name = try gpa.dupe(u8, display_name);
            errdefer gpa.free(owned_display_name);
            const owned_provider_name = try gpa.dupe(u8, display_name);
            errdefer gpa.free(owned_provider_name);
            const owned_provider_version = try gpa.dupe(u8, "");
            errdefer gpa.free(owned_provider_version);
            const extra_stripped_envs = try owned_stripped.toOwnedSlice(gpa);
            errdefer {
                for (extra_stripped_envs) |s| gpa.free(s);
                gpa.free(extra_stripped_envs);
            }

            const c = try gpa.create(Client);
            c.* = .{
                .gpa = gpa,
                .display_name = owned_display_name,
                .provider_name = owned_provider_name,
                .provider_version = owned_provider_version,
                .features = .{},
                .child = spawned.child,
                .pid = spawned.child.id.?,
                .slot = spawned.slot,
                .extra_stripped_envs = extra_stripped_envs,
            };
            break :blk c;
        };
        errdefer client.close();

        const profile_dir = if (fx_home.len > 0)
            try std.Io.Dir.path.join(arena, &.{ fx_home, "sandbox" })
        else
            "";

        const init_res = try client.callInitialize(arena, profile_dir);
        switch (init_res) {
            .ok => |info| {
                if (info.protocol_version != wire.protocol_version) {
                    const msg = try arena.print(
                        "provider {f} uses unsupported protocol version {d} (fx supports {d})",
                        .{ text_utils.terminalSafe(info.name), info.protocol_version, wire.protocol_version },
                    );
                    client.close();
                    return .{ .protocol_failed = msg };
                }
                const new_name = try gpa.dupe(u8, info.name);
                errdefer gpa.free(new_name);
                const new_version = try gpa.dupe(u8, info.version);
                gpa.free(client.provider_name);
                client.provider_name = new_name;
                gpa.free(client.provider_version);
                client.provider_version = new_version;
                client.features = info.features;
                return .{ .ok = client };
            },
            .err => |ce| {
                const msg = try ce.formatForUser(arena, display_name);
                client.close();
                return .{ .protocol_failed = msg };
            },
        }
    }

    /// Closes stdin, waits briefly for graceful exit, then terminates the provider's
    /// process group so no provider process ever outlives fx (R3.9).
    pub fn close(self: *Client) void {
        const zio = io_mod.getIo();
        if (!self.stdin_closed) {
            if (self.child.stdin) |f| {
                f.close(zio);
                self.child.stdin = null;
            }
            self.stdin_closed = true;
        }
        if (!self.reaped) {
            // Brief non-blocking wait for clean EOF exit before terminating group.
            const deadline = io_mod.milliTimestamp() + shutdown_wait_ms;
            while (io_mod.milliTimestamp() < deadline) {
                if (self.tryReapNonBlocking()) break;
                io_mod.sleep(10 * std.time.ns_per_ms);
            }
            if (!self.reaped) {
                if (self.pid > 0) {
                    // Best-effort termination of provider process group; ESRCH means already exited.
                    std.posix.kill(-self.pid, .TERM) catch {};
                    io_mod.sleep(50 * std.time.ns_per_ms);
                    _ = self.tryReapNonBlocking();
                }
                if (!self.reaped) {
                    if (self.pid > 0) {
                        // Force-kill unresponsive provider process group before reaping.
                        std.posix.kill(-self.pid, .KILL) catch {};
                    }
                    self.child.kill(zio);
                    self.reaped = true;
                }
            }
            process_group.release(self.slot);
        }
        if (self.child.stdout) |f| {
            f.close(zio);
            self.child.stdout = null;
        }
        if (self.child.stderr) |f| {
            f.close(zio);
            self.child.stderr = null;
        }
        for (self.extra_stripped_envs) |s| self.gpa.free(s);
        if (self.extra_stripped_envs.len > 0) self.gpa.free(self.extra_stripped_envs);
        self.stdout_buf.deinit(self.gpa);
        self.stderr_buf.deinit(self.gpa);
        self.stashed_frames.deinit(self.gpa);
        self.gpa.free(self.display_name);
        self.gpa.free(self.provider_name);
        self.gpa.free(self.provider_version);
        self.gpa.destroy(self);
    }

    fn tryReapNonBlocking(self: *Client) bool {
        if (self.reaped or self.pid <= 0) return true;
        var status: c_int = 0;
        const rc = std.c.waitpid(self.pid, &status, std.c.W.NOHANG);
        if (rc == self.pid) {
            self.reaped = true;
            return true;
        }
        return false;
    }

    pub fn name(self: *const Client) []const u8 {
        return self.provider_name;
    }

    pub fn version(self: *const Client) []const u8 {
        return self.provider_version;
    }

    pub fn hasFeature(self: *const Client, f: wire.Feature) bool {
        return self.features.has(f);
    }

    fn allocId(self: *Client) i64 {
        const id = self.next_id;
        self.next_id += 1;
        return id;
    }

    fn sendFrame(self: *Client, frame: []const u8) !void {
        const f = self.child.stdin orelse return error.BrokenPipe;
        var written: usize = 0;
        while (written < frame.len) {
            const n = std.c.write(f.handle, frame.ptr + written, frame.len - written);
            if (n < 0) {
                const e = std.c.errno(n);
                if (e == .INTR) continue;
                return error.BrokenPipe;
            }
            if (n == 0) return error.BrokenPipe;
            written += @intCast(n);
        }
    }

    fn drainStderrChunk(self: *Client, fd: std.posix.fd_t) bool {
        var tmp: [4096]u8 = undefined;
        const n = std.c.read(fd, &tmp, tmp.len);
        if (n <= 0) return false;
        const got: usize = @intCast(n);
        if (self.stderr_buf.items.len < wire.max_provider_stderr_bytes) {
            const room = wire.max_provider_stderr_bytes - self.stderr_buf.items.len;
            const take = @min(room, got);
            // Best-effort diagnostic buffering; protocol handling does not depend on stderr.
            self.stderr_buf.appendSlice(self.gpa, tmp[0..take]) catch {};
        }
        return true;
    }

    const ReadLineResult = union(enum) {
        line: []u8,
        eof,
        frame_too_large,
        timed_out,
        signal_woken,
    };

    /// Polls provider stdout (and drains stderr) until one `\n`-terminated frame
    /// arrives, EOF occurs, `signal_pipe_r` fires, or `deadline_ms` expires.
    fn readLine(
        self: *Client,
        arena: Allocator,
        deadline_ms: ?i64,
        signal_pipe_r: ?std.posix.fd_t,
    ) Allocator.Error!ReadLineResult {
        // First check already-buffered bytes.
        if (self.popBufferedLine(arena)) |res| return res;

        const stdout_fd = (self.child.stdout orelse return .eof).handle;
        var stderr_open = self.child.stderr != null;
        var stdout_open = true;

        while (stdout_open) {
            var poll_timeout: i32 = 250;
            if (deadline_ms) |dl| {
                const rem = dl - io_mod.milliTimestamp();
                if (rem <= 0) return .timed_out;
                poll_timeout = @intCast(@min(rem, 250));
            }

            var pfds: [3]std.posix.pollfd = undefined;
            var nfds: usize = 0;
            const idx_out = nfds;
            pfds[nfds] = .{ .fd = stdout_fd, .events = std.posix.POLL.IN, .revents = 0 };
            nfds += 1;

            var idx_err: ?usize = null;
            if (stderr_open) {
                if (self.child.stderr) |ef| {
                    idx_err = nfds;
                    pfds[nfds] = .{ .fd = ef.handle, .events = std.posix.POLL.IN, .revents = 0 };
                    nfds += 1;
                }
            }

            var idx_sig: ?usize = null;
            if (signal_pipe_r) |sfd| {
                idx_sig = nfds;
                pfds[nfds] = .{ .fd = sfd, .events = std.posix.POLL.IN, .revents = 0 };
                nfds += 1;
            }

            const ready = std.posix.poll(pfds[0..nfds], poll_timeout) catch continue;
            if (ready == 0) {
                if (deadline_ms) |dl| {
                    if (io_mod.milliTimestamp() >= dl) return .timed_out;
                }
                continue;
            }

            if (idx_sig) |si| {
                if ((pfds[si].revents & std.posix.POLL.IN) != 0) {
                    var drain: [16]u8 = undefined;
                    _ = std.c.read(pfds[si].fd, &drain, drain.len);
                    return .signal_woken;
                }
            }

            if (idx_err) |ei| {
                if ((pfds[ei].revents & (std.posix.POLL.IN | std.posix.POLL.HUP | std.posix.POLL.ERR)) != 0) {
                    if (!self.drainStderrChunk(pfds[ei].fd)) {
                        stderr_open = false;
                    }
                }
            }

            if ((pfds[idx_out].revents & (std.posix.POLL.IN | std.posix.POLL.HUP | std.posix.POLL.ERR)) != 0) {
                var tmp: [16 * 1024]u8 = undefined;
                const n = std.c.read(stdout_fd, &tmp, tmp.len);
                if (n < 0) {
                    const e = std.c.errno(n);
                    if (e == .INTR) continue;
                    stdout_open = false;
                } else if (n == 0) {
                    stdout_open = false;
                } else {
                    const got: usize = @intCast(n);
                    if (self.stdout_buf.items.len + got > wire.max_frame_bytes + 1) {
                        // Still check if a newline landed within limit before failing!
                        if (std.mem.findScalar(u8, tmp[0..got], '\n')) |nl| {
                            if (self.stdout_buf.items.len + nl <= wire.max_frame_bytes) {
                                try self.stdout_buf.appendSlice(self.gpa, tmp[0..got]);
                                if (self.popBufferedLine(arena)) |res| return res;
                            }
                        }
                        return .frame_too_large;
                    }
                    try self.stdout_buf.appendSlice(self.gpa, tmp[0..got]);
                    if (self.popBufferedLine(arena)) |res| return res;
                }
            }
        }

        if (self.stdout_buf.items.len > 0) {
            if (self.stdout_buf.items.len > wire.max_frame_bytes) return .frame_too_large;
            const rem = try arena.dupe(u8, self.stdout_buf.items);
            self.stdout_buf.clearRetainingCapacity();
            return .{ .line = rem };
        }
        return .eof;
    }

    fn popBufferedLine(self: *Client, arena: Allocator) ?ReadLineResult {
        const items = self.stdout_buf.items;
        const nl = std.mem.findScalar(u8, items, '\n') orelse return null;
        if (nl > wire.max_frame_bytes) {
            self.stdout_buf.clearRetainingCapacity();
            return .frame_too_large;
        }
        const line = arena.dupe(u8, items[0..nl]) catch return null;
        const rest_len = items.len - (nl + 1);
        if (rest_len > 0) {
            @memmove(items[0..rest_len], items[nl + 1 ..]);
        }
        self.stdout_buf.shrinkRetainingCapacity(rest_len);
        return .{ .line = line };
    }

    fn crashDetail(self: *Client, arena: Allocator) Allocator.Error![]const u8 {
        const trimmed = std.mem.trim(u8, self.stderr_buf.items, " \t\r\n");
        if (trimmed.len > 0) {
            const first_nl = std.mem.findScalar(u8, trimmed, '\n') orelse trimmed.len;
            return arena.dupe(u8, trimmed[0..@min(first_nl, 200)]);
        }
        return arena.dupe(u8, "EOF before response");
    }

    fn waitResponse(
        self: *Client,
        arena: Allocator,
        expected_id: i64,
        method_name: []const u8,
        timeout_ms: i64,
    ) Allocator.Error!CallResult(std.json.Value) {
        const deadline = io_mod.milliTimestamp() + timeout_ms;
        while (true) {
            const rl = try self.readLine(arena, deadline, null);
            switch (rl) {
                .line => |line| {
                    if (std.mem.trim(u8, line, " \t\r").len == 0) continue;
                    const frame = wire.parseProviderFrame(arena, line) catch |err| {
                        return .{ .err = .{ .protocol = wire.parseErrorText(err) } };
                    };
                    switch (frame) {
                        .response_ok => |ok| {
                            if (ok.id != expected_id) {
                                return .{ .err = .{ .protocol = try arena.print("mismatched response id {d} (expected {d})", .{ ok.id, expected_id }) } };
                            }
                            return .{ .ok = ok.result };
                        },
                        .response_err => |er| {
                            if (er.id != expected_id) {
                                return .{ .err = .{ .protocol = try arena.print("mismatched error id {d} (expected {d})", .{ er.id, expected_id }) } };
                            }
                            return .{ .err = .{ .rpc = er.err } };
                        },
                        .exec_output => |out| {
                            debug_trace.logf("sandbox", "event=unexpected_exec_output id={d} expected={d}", .{ out.id, expected_id });
                        },
                        .other_notification => {},
                    }
                },
                .frame_too_large => return .{ .err = .{ .protocol = "frame exceeded 1048576 bytes" } },
                .timed_out => return .{ .err = .{ .timed_out = method_name } },
                .eof => return .{ .err = .{ .crashed = try self.crashDetail(arena) } },
                .signal_woken => continue,
            }
        }
    }

    fn callInitialize(self: *Client, arena: Allocator, profile_dir: []const u8) Allocator.Error!CallResult(wire.InitializeResult) {
        const id = self.allocId();
        var out: std.Io.Writer.Allocating = .init(arena);
        const w = &out.writer;
        wire.writeRequestPrefix(w, id, "initialize") catch return error.OutOfMemory;
        w.print("{{\"protocolVersion\":{d},\"client\":{{\"name\":\"fx\",\"version\":", .{wire.protocol_version}) catch return error.OutOfMemory;
        text_utils.writeJsonCompact(version_mod.version, w) catch return error.OutOfMemory;
        w.writeAll("},\"profileDir\":") catch return error.OutOfMemory;
        text_utils.writeJsonCompact(profile_dir, w) catch return error.OutOfMemory;
        w.writeAll("}}\n") catch return error.OutOfMemory;

        self.sendFrame(out.written()) catch return .{ .err = .{ .crashed = "broken stdin pipe during initialize" } };
        const resp = try self.waitResponse(arena, id, "initialize", init_timeout_ms);
        return switch (resp) {
            .ok => |val| .{ .ok = wire.decodeInitializeResult(val) catch |err| {
                return .{ .err = .{ .protocol = @errorName(err) } };
            } },
            .err => |e| .{ .err = e },
        };
    }

    pub fn authStatus(self: *Client, arena: Allocator) Allocator.Error!CallResult(wire.AuthStatusResult) {
        const id = self.allocId();
        var out: std.Io.Writer.Allocating = .init(arena);
        const w = &out.writer;
        wire.writeRequestPrefix(w, id, "auth/status") catch return error.OutOfMemory;
        w.writeAll("{}}\n") catch return error.OutOfMemory;

        self.sendFrame(out.written()) catch return .{ .err = .{ .crashed = "broken stdin pipe during auth/status" } };
        const resp = try self.waitResponse(arena, id, "auth/status", auth_timeout_ms);
        return switch (resp) {
            .ok => |val| .{ .ok = wire.decodeAuthStatusResult(arena, val) catch |err| {
                return .{ .err = .{ .protocol = @errorName(err) } };
            } },
            .err => |e| .{ .err = e },
        };
    }

    pub fn create(
        self: *Client,
        arena: Allocator,
        box_name: []const u8,
        snapshot: ?[]const u8,
        timeout_minutes: u32,
        vcpus: ?u8,
    ) Allocator.Error!CallResult(wire.CreateResult) {
        const id = self.allocId();
        var out: std.Io.Writer.Allocating = .init(arena);
        const w = &out.writer;
        wire.writeRequestPrefix(w, id, "sandbox/create") catch return error.OutOfMemory;
        w.writeAll("{\"name\":") catch return error.OutOfMemory;
        text_utils.writeJsonCompact(box_name, w) catch return error.OutOfMemory;
        w.print(",\"timeoutMinutes\":{d}", .{timeout_minutes}) catch return error.OutOfMemory;
        if (snapshot) |s| {
            w.writeAll(",\"snapshot\":") catch return error.OutOfMemory;
            text_utils.writeJsonCompact(s, w) catch return error.OutOfMemory;
        }
        if (vcpus) |v| {
            w.print(",\"vcpus\":{d}", .{v}) catch return error.OutOfMemory;
        }
        w.writeAll(",\"tags\":{\"fx-sandbox\":\"1\"}}}\n") catch return error.OutOfMemory;

        self.sendFrame(out.written()) catch return .{ .err = .{ .crashed = "broken stdin pipe during sandbox/create" } };
        const resp = try self.waitResponse(arena, id, "sandbox/create", create_timeout_ms);
        return switch (resp) {
            .ok => |val| .{ .ok = wire.decodeCreateResult(val) catch |err| {
                return .{ .err = .{ .protocol = @errorName(err) } };
            } },
            .err => |e| .{ .err = e },
        };
    }

    pub fn upload(
        self: *Client,
        arena: Allocator,
        box_name: []const u8,
        local_path: []const u8,
        remote_path: []const u8,
    ) Allocator.Error!CallResult(u64) {
        const id = self.allocId();
        var out: std.Io.Writer.Allocating = .init(arena);
        const w = &out.writer;
        wire.writeRequestPrefix(w, id, "fs/upload") catch return error.OutOfMemory;
        w.writeAll("{\"sandbox\":") catch return error.OutOfMemory;
        text_utils.writeJsonCompact(box_name, w) catch return error.OutOfMemory;
        w.writeAll(",\"localPath\":") catch return error.OutOfMemory;
        text_utils.writeJsonCompact(local_path, w) catch return error.OutOfMemory;
        w.writeAll(",\"remotePath\":") catch return error.OutOfMemory;
        text_utils.writeJsonCompact(remote_path, w) catch return error.OutOfMemory;
        w.writeAll("}}\n") catch return error.OutOfMemory;

        self.sendFrame(out.written()) catch return .{ .err = .{ .crashed = "broken stdin pipe during fs/upload" } };
        const resp = try self.waitResponse(arena, id, "fs/upload", transfer_timeout_ms);
        return switch (resp) {
            .ok => |val| .{ .ok = wire.decodeTransferBytes(val) catch |err| {
                return .{ .err = .{ .protocol = @errorName(err) } };
            } },
            .err => |e| .{ .err = e },
        };
    }

    pub fn download(
        self: *Client,
        arena: Allocator,
        box_name: []const u8,
        remote_path: []const u8,
        local_path: []const u8,
    ) Allocator.Error!CallResult(u64) {
        const id = self.allocId();
        var out: std.Io.Writer.Allocating = .init(arena);
        const w = &out.writer;
        wire.writeRequestPrefix(w, id, "fs/download") catch return error.OutOfMemory;
        w.writeAll("{\"sandbox\":") catch return error.OutOfMemory;
        text_utils.writeJsonCompact(box_name, w) catch return error.OutOfMemory;
        w.writeAll(",\"remotePath\":") catch return error.OutOfMemory;
        text_utils.writeJsonCompact(remote_path, w) catch return error.OutOfMemory;
        w.writeAll(",\"localPath\":") catch return error.OutOfMemory;
        text_utils.writeJsonCompact(local_path, w) catch return error.OutOfMemory;
        w.writeAll("}}\n") catch return error.OutOfMemory;

        self.sendFrame(out.written()) catch return .{ .err = .{ .crashed = "broken stdin pipe during fs/download" } };
        const resp = try self.waitResponse(arena, id, "fs/download", transfer_timeout_ms);
        return switch (resp) {
            .ok => |val| .{ .ok = wire.decodeTransferBytes(val) catch |err| {
                return .{ .err = .{ .protocol = @errorName(err) } };
            } },
            .err => |e| .{ .err = e },
        };
    }

    pub fn list(
        self: *Client,
        arena: Allocator,
        prefix: []const u8,
        include_stopped: bool,
        limit: u32,
        cursor: ?[]const u8,
        timeout_ms: i64,
    ) Allocator.Error!CallResult(wire.ListResult) {
        const id = self.allocId();
        var out: std.Io.Writer.Allocating = .init(arena);
        const w = &out.writer;
        wire.writeRequestPrefix(w, id, "sandbox/list") catch return error.OutOfMemory;
        w.writeAll("{\"prefix\":") catch return error.OutOfMemory;
        text_utils.writeJsonCompact(prefix, w) catch return error.OutOfMemory;
        w.print(",\"includeStopped\":{s},\"limit\":{d}", .{
            if (include_stopped) "true" else "false",
            limit,
        }) catch return error.OutOfMemory;
        if (cursor) |c| {
            w.writeAll(",\"cursor\":") catch return error.OutOfMemory;
            text_utils.writeJsonCompact(c, w) catch return error.OutOfMemory;
        }
        w.writeAll("}}\n") catch return error.OutOfMemory;

        self.sendFrame(out.written()) catch return .{ .err = .{ .crashed = "broken stdin pipe during sandbox/list" } };
        const resp = try self.waitResponse(arena, id, "sandbox/list", timeout_ms);
        return switch (resp) {
            .ok => |val| .{ .ok = wire.decodeListResult(arena, val) catch |err| {
                return .{ .err = .{ .protocol = @errorName(err) } };
            } },
            .err => |e| .{ .err = e },
        };
    }

    pub fn remove(
        self: *Client,
        arena: Allocator,
        names: []const []const u8,
        delete_orphan_snapshots: bool,
        timeout_ms: i64,
    ) Allocator.Error!CallResult(wire.RemoveResult) {
        const id = self.allocId();
        var out: std.Io.Writer.Allocating = .init(arena);
        const w = &out.writer;
        wire.writeRequestPrefix(w, id, "sandbox/remove") catch return error.OutOfMemory;
        w.writeAll("{\"names\":[") catch return error.OutOfMemory;
        for (names, 0..) |n, i| {
            if (i > 0) w.writeByte(',') catch return error.OutOfMemory;
            text_utils.writeJsonCompact(n, w) catch return error.OutOfMemory;
        }
        w.print("],\"deleteOrphanSnapshots\":{s}}}}}\n", .{
            if (delete_orphan_snapshots) "true" else "false",
        }) catch return error.OutOfMemory;

        self.sendFrame(out.written()) catch return .{ .err = .{ .crashed = "broken stdin pipe during sandbox/remove" } };
        const resp = try self.waitResponse(arena, id, "sandbox/remove", timeout_ms);
        return switch (resp) {
            .ok => |val| .{ .ok = wire.decodeRemoveResult(arena, val) catch |err| {
                return .{ .err = .{ .protocol = @errorName(err) } };
            } },
            .err => |e| .{ .err = e },
        };
    }

    pub fn extend(self: *Client, arena: Allocator, box_name: []const u8, minutes: u32) Allocator.Error!CallResult(void) {
        const id = self.allocId();
        var out: std.Io.Writer.Allocating = .init(arena);
        const w = &out.writer;
        wire.writeRequestPrefix(w, id, "sandbox/extend") catch return error.OutOfMemory;
        w.writeAll("{\"sandbox\":") catch return error.OutOfMemory;
        text_utils.writeJsonCompact(box_name, w) catch return error.OutOfMemory;
        w.print(",\"minutes\":{d}}}}}\n", .{minutes}) catch return error.OutOfMemory;

        self.sendFrame(out.written()) catch return .{ .err = .{ .crashed = "broken stdin pipe during sandbox/extend" } };
        const resp = try self.waitResponse(arena, id, "sandbox/extend", extend_timeout_ms);
        return switch (resp) {
            .ok => .{ .ok = {} },
            .err => |e| .{ .err = e },
        };
    }

    pub fn snapshotCreate(
        self: *Client,
        arena: Allocator,
        box_name: []const u8,
        stop: bool,
        expiration: []const u8,
    ) Allocator.Error!CallResult(wire.SnapshotCreateResult) {
        const id = self.allocId();
        var out: std.Io.Writer.Allocating = .init(arena);
        const w = &out.writer;
        wire.writeRequestPrefix(w, id, "snapshot/create") catch return error.OutOfMemory;
        w.writeAll("{\"sandbox\":") catch return error.OutOfMemory;
        text_utils.writeJsonCompact(box_name, w) catch return error.OutOfMemory;
        w.print(",\"stop\":{s},\"expiration\":", .{if (stop) "true" else "false"}) catch return error.OutOfMemory;
        text_utils.writeJsonCompact(expiration, w) catch return error.OutOfMemory;
        w.writeAll("}}\n") catch return error.OutOfMemory;

        self.sendFrame(out.written()) catch return .{ .err = .{ .crashed = "broken stdin pipe during snapshot/create" } };
        const resp = try self.waitResponse(arena, id, "snapshot/create", snapshot_create_timeout_ms);
        return switch (resp) {
            .ok => |val| .{ .ok = wire.decodeSnapshotCreateResult(val) catch |err| {
                return .{ .err = .{ .protocol = @errorName(err) } };
            } },
            .err => |e| .{ .err = e },
        };
    }

    pub fn snapshotRemove(self: *Client, arena: Allocator, snap_id: []const u8) Allocator.Error!CallResult(bool) {
        const id = self.allocId();
        var out: std.Io.Writer.Allocating = .init(arena);
        const w = &out.writer;
        wire.writeRequestPrefix(w, id, "snapshot/remove") catch return error.OutOfMemory;
        w.writeAll("{\"snapshot\":") catch return error.OutOfMemory;
        text_utils.writeJsonCompact(snap_id, w) catch return error.OutOfMemory;
        w.writeAll("}}\n") catch return error.OutOfMemory;

        self.sendFrame(out.written()) catch return .{ .err = .{ .crashed = "broken stdin pipe during snapshot/remove" } };
        const resp = try self.waitResponse(arena, id, "snapshot/remove", snapshot_remove_timeout_ms);
        return switch (resp) {
            .ok => |val| .{ .ok = wire.decodeSnapshotRemoveResult(val) catch |err| {
                return .{ .err = .{ .protocol = @errorName(err) } };
            } },
            .err => |e| .{ .err = e },
        };
    }

    pub fn connect(self: *Client, arena: Allocator, box_name: []const u8, workdir: ?[]const u8) Allocator.Error!CallResult(wire.ConnectResult) {
        const id = self.allocId();
        var out: std.Io.Writer.Allocating = .init(arena);
        const w = &out.writer;
        wire.writeRequestPrefix(w, id, "sandbox/connect") catch return error.OutOfMemory;
        w.writeAll("{\"sandbox\":") catch return error.OutOfMemory;
        text_utils.writeJsonCompact(box_name, w) catch return error.OutOfMemory;
        if (workdir) |wd| {
            w.writeAll(",\"workdir\":") catch return error.OutOfMemory;
            text_utils.writeJsonCompact(wd, w) catch return error.OutOfMemory;
        }
        w.writeAll("}}\n") catch return error.OutOfMemory;

        self.sendFrame(out.written()) catch return .{ .err = .{ .crashed = "broken stdin pipe during sandbox/connect" } };
        const resp = try self.waitResponse(arena, id, "sandbox/connect", connect_rpc_timeout_ms);
        return switch (resp) {
            .ok => |val| .{ .ok = wire.decodeConnectResult(arena, val) catch |err| {
                return .{ .err = .{ .protocol = @errorName(err) } };
            } },
            .err => |e| .{ .err = e },
        };
    }

    pub fn setupOptions(
        self: *Client,
        arena: Allocator,
        step: ?[]const u8,
        selected: []const wire.ConnectEnvPair,
    ) Allocator.Error!CallResult(wire.SetupOptionsResult) {
        const id = self.allocId();
        var out: std.Io.Writer.Allocating = .init(arena);
        const w = &out.writer;
        wire.writeRequestPrefix(w, id, "setup/options") catch return error.OutOfMemory;
        w.writeAll("{") catch return error.OutOfMemory;
        var has_field = false;
        if (step) |st| {
            if (st.len > 0) {
                w.writeAll("\"step\":") catch return error.OutOfMemory;
                text_utils.writeJsonCompact(st, w) catch return error.OutOfMemory;
                has_field = true;
            }
        }
        if (selected.len > 0) {
            if (has_field) w.writeByte(',') catch return error.OutOfMemory;
            w.writeAll("\"selected\":{") catch return error.OutOfMemory;
            for (selected, 0..) |pair, i| {
                if (i > 0) w.writeByte(',') catch return error.OutOfMemory;
                text_utils.writeJsonCompact(pair.key, w) catch return error.OutOfMemory;
                w.writeByte(':') catch return error.OutOfMemory;
                text_utils.writeJsonCompact(pair.value, w) catch return error.OutOfMemory;
            }
            w.writeByte('}') catch return error.OutOfMemory;
        }
        w.writeAll("}}\n") catch return error.OutOfMemory;

        self.sendFrame(out.written()) catch return .{ .err = .{ .crashed = "broken stdin pipe during setup/options" } };
        const resp = try self.waitResponse(arena, id, "setup/options", setup_timeout_ms);
        return switch (resp) {
            .ok => |val| .{ .ok = wire.decodeSetupOptionsResult(arena, val) catch |err| {
                return .{ .err = .{ .protocol = wire.parseErrorText(err) } };
            } },
            .err => |e| .{ .err = e },
        };
    }

    pub fn setupApply(
        self: *Client,
        arena: Allocator,
        selected: []const wire.ConnectEnvPair,
    ) Allocator.Error!CallResult(wire.SetupApplyResult) {
        const id = self.allocId();
        var out: std.Io.Writer.Allocating = .init(arena);
        const w = &out.writer;
        wire.writeRequestPrefix(w, id, "setup/apply") catch return error.OutOfMemory;
        w.writeAll("{\"selected\":{") catch return error.OutOfMemory;
        for (selected, 0..) |pair, i| {
            if (i > 0) w.writeByte(',') catch return error.OutOfMemory;
            text_utils.writeJsonCompact(pair.key, w) catch return error.OutOfMemory;
            w.writeByte(':') catch return error.OutOfMemory;
            text_utils.writeJsonCompact(pair.value, w) catch return error.OutOfMemory;
        }
        w.writeAll("}}}\n") catch return error.OutOfMemory;

        self.sendFrame(out.written()) catch return .{ .err = .{ .crashed = "broken stdin pipe during setup/apply" } };
        const resp = try self.waitResponse(arena, id, "setup/apply", setup_timeout_ms);
        return switch (resp) {
            .ok => |val| .{ .ok = wire.decodeSetupApplyResult(val) catch |err| {
                return .{ .err = .{ .protocol = wire.parseErrorText(err) } };
            } },
            .err => |e| .{ .err = e },
        };
    }

    fn sendKillAsync(self: *Client, arena: Allocator, box_name: []const u8, exec_id: i64, grace_ms: i64) Allocator.Error!?i64 {
        const kill_id = self.allocId();
        var out: std.Io.Writer.Allocating = .init(arena);
        const w = &out.writer;
        wire.writeRequestPrefix(w, kill_id, "sandbox/kill") catch return error.OutOfMemory;
        w.writeAll("{\"sandbox\":") catch return error.OutOfMemory;
        text_utils.writeJsonCompact(box_name, w) catch return error.OutOfMemory;
        w.print(",\"execId\":{d},\"graceMs\":{d}}}}}\n", .{ exec_id, @max(@as(i64, 1000), grace_ms) }) catch return error.OutOfMemory;
        self.sendFrame(out.written()) catch return null;
        return kill_id;
    }

    fn sendExtendAsync(self: *Client, arena: Allocator, box_name: []const u8, minutes: u32) Allocator.Error!?i64 {
        const ext_id = self.allocId();
        var out: std.Io.Writer.Allocating = .init(arena);
        const w = &out.writer;
        wire.writeRequestPrefix(w, ext_id, "sandbox/extend") catch return error.OutOfMemory;
        w.writeAll("{\"sandbox\":") catch return error.OutOfMemory;
        text_utils.writeJsonCompact(box_name, w) catch return error.OutOfMemory;
        w.print(",\"minutes\":{d}}}}}\n", .{minutes}) catch return error.OutOfMemory;
        self.sendFrame(out.written()) catch return null;
        return ext_id;
    }

    /// Streams `sandbox/exec`, forwarding `exec/output` notifications live and
    /// supporting full-duplex `sandbox/kill` on `signal_pipe_r` / `stop_flag`
    /// (`SandboxProtocol.tla` `NoOrphanOnExit143`, `CrashOrBadFrameExits255`).
    pub fn execStream(
        self: *Client,
        arena: Allocator,
        params: ExecStreamParams,
        cb: OutputCallbacks,
    ) Allocator.Error!ExecStreamOutcome {
        const exec_id = self.allocId();
        {
            var out: std.Io.Writer.Allocating = .init(arena);
            const w = &out.writer;
            wire.writeRequestPrefix(w, exec_id, "sandbox/exec") catch return error.OutOfMemory;
            w.writeAll("{\"sandbox\":") catch return error.OutOfMemory;
            text_utils.writeJsonCompact(params.sandbox, w) catch return error.OutOfMemory;
            if (params.cwd) |cwd| {
                w.writeAll(",\"cwd\":") catch return error.OutOfMemory;
                text_utils.writeJsonCompact(cwd, w) catch return error.OutOfMemory;
            }
            w.writeAll(",\"argv\":[") catch return error.OutOfMemory;
            for (params.argv, 0..) |arg, i| {
                if (i > 0) w.writeByte(',') catch return error.OutOfMemory;
                text_utils.writeJsonCompact(arg, w) catch return error.OutOfMemory;
            }
            w.writeAll("]") catch return error.OutOfMemory;

            // Only forward explicitly permitted env vars; values stay on stdin JSON-RPC, never argv.
            var wrote_env_key = false;
            for (params.env_names) |ename| {
                if (!resolve_mod.isValidEnvName(ename)) continue;
                if (resolve_mod.isInNameList(self.extra_stripped_envs, ename)) continue;
                const val = io_mod.getenv(ename) orelse continue;
                if (!wrote_env_key) {
                    w.writeAll(",\"env\":{") catch return error.OutOfMemory;
                    wrote_env_key = true;
                } else {
                    w.writeByte(',') catch return error.OutOfMemory;
                }
                text_utils.writeJsonCompact(ename, w) catch return error.OutOfMemory;
                w.writeByte(':') catch return error.OutOfMemory;
                text_utils.writeJsonCompact(val, w) catch return error.OutOfMemory;
            }
            for (params.explicit_env) |pair| {
                if (!resolve_mod.isValidEnvName(pair.key)) continue;
                if (!wrote_env_key) {
                    w.writeAll(",\"env\":{") catch return error.OutOfMemory;
                    wrote_env_key = true;
                } else {
                    w.writeByte(',') catch return error.OutOfMemory;
                }
                text_utils.writeJsonCompact(pair.key, w) catch return error.OutOfMemory;
                w.writeByte(':') catch return error.OutOfMemory;
                text_utils.writeJsonCompact(pair.value, w) catch return error.OutOfMemory;
            }
            if (wrote_env_key) w.writeByte('}') catch return error.OutOfMemory;
            w.writeAll("}}\n") catch return error.OutOfMemory;

            self.sendFrame(out.written()) catch return .{ .err = .{ .crashed = "broken stdin pipe during sandbox/exec" } };
        }

        const start_ms = io_mod.milliTimestamp();
        const hard_deadline: ?i64 = if (params.timeout_ms) |t| start_ms + t else null;
        var last_extend_ms = start_ms;
        var pending_extend_id: ?i64 = null;

        var kill_sent = false;
        var kill_id: ?i64 = null;
        var kill_confirmed = false;
        var kill_replied = false;
        var kill_deadline: ?i64 = null;
        var saw_exec_reply = false;
        var exec_exit_code: u8 = 0;

        // Per-frame scratch arena so long streaming runs keep O(1) memory (R3.7).
        var frame_arena_state = std.heap.ArenaAllocator.init(self.gpa);
        defer frame_arena_state.deinit();

        while (true) {
            _ = frame_arena_state.reset(.retain_capacity);
            const farena = frame_arena_state.allocator();

            // Check stop flag before waiting.
            if (!kill_sent and params.stop_flag != null and params.stop_flag.?.load(.acquire)) {
                kill_sent = true;
                kill_id = try self.sendKillAsync(farena, params.sandbox, exec_id, params.grace_ms);
                const k_timeout = @max(@as(i64, 1500), params.grace_ms - 1000);
                kill_deadline = io_mod.milliTimestamp() + k_timeout;
                if (kill_id == null) {
                    return .{ .stopped = .{ .kill_confirmed = false, .saw_exec_reply = false } };
                }
            }

            // Heartbeat extend during long runs if provider supports `extend`.
            if (!kill_sent and params.enable_heartbeat and self.hasFeature(.extend) and pending_extend_id == null) {
                const now = io_mod.milliTimestamp();
                if (now - last_extend_ms >= heartbeat_extend_interval_ms) {
                    last_extend_ms = now;
                    pending_extend_id = try self.sendExtendAsync(farena, params.sandbox, 30);
                }
            }

            const effective_deadline: ?i64 = if (kill_deadline) |kd| kd else hard_deadline;
            const rl = try self.readLine(farena, effective_deadline, if (kill_sent) null else params.signal_pipe_r);
            switch (rl) {
                .signal_woken => {
                    if (!kill_sent) {
                        kill_sent = true;
                        kill_id = try self.sendKillAsync(farena, params.sandbox, exec_id, params.grace_ms);
                        const k_timeout = @max(@as(i64, 1500), params.grace_ms - 1000);
                        kill_deadline = io_mod.milliTimestamp() + k_timeout;
                        if (kill_id == null) {
                            return .{ .stopped = .{ .kill_confirmed = false, .saw_exec_reply = false } };
                        }
                    }
                    continue;
                },
                .frame_too_large => {
                    return .{ .err = .{ .protocol = "frame exceeded 1048576 bytes" } };
                },
                .eof => {
                    if (kill_sent) {
                        return .{ .stopped = .{ .kill_confirmed = kill_confirmed, .saw_exec_reply = saw_exec_reply } };
                    }
                    return .{ .err = .{ .crashed = try self.crashDetail(arena) } };
                },
                .timed_out => {
                    if (kill_sent) {
                        return .{ .stopped = .{ .kill_confirmed = kill_confirmed, .saw_exec_reply = saw_exec_reply } };
                    }
                    // Exec deadline hit: best-effort kill, then report timeout.
                    _ = try self.sendKillAsync(farena, params.sandbox, exec_id, params.grace_ms);
                    return .{ .err = .{ .timed_out = "sandbox/exec" } };
                },
                .line => |line| {
                    if (std.mem.trim(u8, line, " \t\r").len == 0) continue;
                    const frame = wire.parseProviderFrame(farena, line) catch |err| {
                        return .{ .err = .{ .protocol = wire.parseErrorText(err) } };
                    };
                    switch (frame) {
                        .exec_output => |out| {
                            if (out.id != exec_id) {
                                debug_trace.logf("sandbox", "event=ignored_exec_output id={d} active={d}", .{ out.id, exec_id });
                                continue;
                            }
                            if (out.stream == .stdout) {
                                // Best-effort live stdout forwarding; keep reading protocol frames for exit status.
                                cb.on_stdout(cb.ctx, out.data) catch {};
                            } else {
                                // Best-effort live stderr forwarding; keep reading protocol frames for exit status.
                                cb.on_stderr(cb.ctx, out.data) catch {};
                            }
                        },
                        .other_notification => {},
                        .response_ok => |ok| {
                            if (ok.id == exec_id) {
                                exec_exit_code = wire.decodeExecResult(ok.result) catch |err| {
                                    return .{ .err = .{ .protocol = @errorName(err) } };
                                };
                                saw_exec_reply = true;
                                if (!kill_sent) return .{ .exited = exec_exit_code };
                                if (kill_replied) {
                                    return .{ .stopped = .{ .kill_confirmed = kill_confirmed, .saw_exec_reply = true } };
                                }
                            } else if (kill_id != null and ok.id == kill_id.?) {
                                kill_confirmed = wire.decodeKillResult(ok.result) catch false;
                                kill_replied = true;
                                // Wait briefly for exec to finish draining once kill is confirmed.
                                if (saw_exec_reply or !kill_confirmed) {
                                    return .{ .stopped = .{ .kill_confirmed = kill_confirmed, .saw_exec_reply = saw_exec_reply } };
                                }
                                const drain_dl = io_mod.milliTimestamp() + 1000;
                                if (kill_deadline == null or drain_dl < kill_deadline.?) {
                                    kill_deadline = drain_dl;
                                }
                            } else if (pending_extend_id != null and ok.id == pending_extend_id.?) {
                                pending_extend_id = null;
                            } else {
                                return .{ .err = .{ .protocol = try arena.print("unexpected response id {d}", .{ok.id}) } };
                            }
                        },
                        .response_err => |er| {
                            if (er.id == exec_id) {
                                if (kill_sent) {
                                    saw_exec_reply = true;
                                    if (kill_replied) {
                                        return .{ .stopped = .{ .kill_confirmed = kill_confirmed, .saw_exec_reply = true } };
                                    }
                                    continue;
                                }
                                return .{ .err = .{ .rpc = .{
                                    .code = er.err.code,
                                    .message = try arena.dupe(u8, er.err.message),
                                } } };
                            } else if (kill_id != null and er.id == kill_id.?) {
                                kill_confirmed = false;
                                kill_replied = true;
                                return .{ .stopped = .{ .kill_confirmed = false, .saw_exec_reply = saw_exec_reply } };
                            } else if (pending_extend_id != null and er.id == pending_extend_id.?) {
                                pending_extend_id = null;
                            } else {
                                return .{ .err = .{ .protocol = try arena.print("unexpected error id {d}", .{er.id}) } };
                            }
                        },
                    }
                },
            }
        }
    }

    /// Runs `sandbox/exec` and captures stdout/stderr up to `max_stdout`/`max_stderr`.
    /// Caller owns `CapturedExec.stdout` and `CapturedExec.stderr` (allocated with `self.gpa`).
    pub fn execCaptured(
        self: *Client,
        arena: Allocator,
        box_name: []const u8,
        cwd: ?[]const u8,
        argv: []const []const u8,
        explicit_env: []const wire.ConnectEnvPair,
        timeout_ms: i64,
        max_stdout: usize,
        max_stderr: usize,
    ) Allocator.Error!CallResult(CapturedExec) {
        const CaptureCtx = struct {
            alloc: Allocator,
            out: std.ArrayList(u8) = .empty,
            err: std.ArrayList(u8) = .empty,
            max_out: usize,
            max_err: usize,

            fn onOut(raw: ?*anyopaque, data: []const u8) anyerror!void {
                const c: *@This() = @ptrCast(@alignCast(raw.?));
                if (c.out.items.len < c.max_out) {
                    const take = @min(c.max_out - c.out.items.len, data.len);
                    try c.out.appendSlice(c.alloc, data[0..take]);
                }
            }

            fn onErr(raw: ?*anyopaque, data: []const u8) anyerror!void {
                const c: *@This() = @ptrCast(@alignCast(raw.?));
                if (c.err.items.len < c.max_err) {
                    const take = @min(c.max_err - c.err.items.len, data.len);
                    try c.err.appendSlice(c.alloc, data[0..take]);
                }
            }
        };
        var cap: CaptureCtx = .{
            .alloc = self.gpa,
            .max_out = max_stdout,
            .max_err = max_stderr,
        };
        errdefer cap.out.deinit(self.gpa);
        errdefer cap.err.deinit(self.gpa);

        const res = try self.execStream(arena, .{
            .sandbox = box_name,
            .cwd = cwd,
            .argv = argv,
            .explicit_env = explicit_env,
            .timeout_ms = timeout_ms,
        }, .{
            .ctx = &cap,
            .on_stdout = CaptureCtx.onOut,
            .on_stderr = CaptureCtx.onErr,
        });

        switch (res) {
            .exited => |code| return .{ .ok = .{
                .exit_code = code,
                .stdout = try cap.out.toOwnedSlice(self.gpa),
                .stderr = try cap.err.toOwnedSlice(self.gpa),
            } },
            .stopped => {
                cap.out.deinit(self.gpa);
                cap.err.deinit(self.gpa);
                return .{ .err = .{ .timed_out = "sandbox/exec" } };
            },
            .err => |e| {
                cap.out.deinit(self.gpa);
                cap.err.deinit(self.gpa);
                return .{ .err = e };
            },
        }
    }
};
