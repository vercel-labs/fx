//! `fx sandbox provider serve <name>` — built-in Vercel sandbox provider over
//! newline-delimited JSON-RPC 2.0 stdio (Option A: "same plug for all").
//!
//! Only this file imports `vercel.zig` and `link.zig`. Every `fx sandbox` command
//! talks to it through `provider_client.zig` using the exact same protocol as
//! external providers (`tests/tla/sandbox/SandboxProtocol.tla`).
const std = @import("std");
const builtin = @import("builtin");
const version_mod = @import("../../version.zig");
const io_mod = @import("../shared/io.zig");
const process_group = @import("../shared/process_group.zig");
const text_utils = @import("../shared/text_utils.zig");
const link = @import("link.zig");
const list_parse = @import("list_parse.zig");
const markers = @import("markers.zig");
const wire = @import("protocol_wire.zig");
const resolve_mod = @import("provider_resolve.zig");
const vercel = @import("vercel.zig");

const Allocator = std.mem.Allocator;

pub const IoCallbacks = struct {
    ctx: ?*anyopaque = null,
    write_stderr: *const fn (ctx: ?*anyopaque, bytes: []const u8) anyerror!void,
};

const ServerState = struct {
    gpa: Allocator,
    initialized: bool = false,
    fx_home: []const u8 = "",
    vercel_dir: []const u8 = "",
    env_local_deleted: bool = false,
    forbidden_roots: []const []const u8 = &.{},

    fn deinit(self: *ServerState) void {
        if (self.fx_home.len > 0) self.gpa.free(self.fx_home);
        if (self.vercel_dir.len > 0) self.gpa.free(self.vercel_dir);
        for (self.forbidden_roots) |r| self.gpa.free(r);
        if (self.forbidden_roots.len > 0) self.gpa.free(self.forbidden_roots);
    }
};

const ActiveExecKind = union(enum) {
    helper: struct { helper_path: []const u8, nonce: []const u8 },
    raw: struct { pgid_name: []const u8 },
    plain,
};

const ActiveExec = struct {
    exec_id: i64,
    sandbox: []const u8,
    kind: ActiveExecKind,
    child: *std.process.Child,
    killed_by_rpc: bool = false,
};

const WriteErr = error{ OutOfMemory, WriteFailed };

/// Executes `fx sandbox provider serve <name>`.
pub fn executeServe(
    alloc: Allocator,
    provider_name: []const u8,
    fx_home_default: []const u8,
    io_cb: IoCallbacks,
) !u8 {
    if (!std.mem.eql(u8, provider_name, "vercel")) {
        const msg = try alloc.print(
            "fx: unknown built-in provider '{f}'. Supported built-in providers: vercel.\n",
            .{text_utils.terminalSafe(provider_name)},
        );
        defer alloc.free(msg);
        // Best-effort diagnostic write before returning usage exit 2.
        io_cb.write_stderr(io_cb.ctx, msg) catch {};
        return 2;
    }
    if (comptime builtin.target.os.tag == .wasi) return 125;

    var state: ServerState = .{ .gpa = alloc };
    defer state.deinit();
    if (fx_home_default.len > 0) {
        state.fx_home = try alloc.dupe(u8, fx_home_default);
        state.vercel_dir = try link.vercelDirPath(alloc, fx_home_default);
    }

    const stdin_fd = std.Io.File.stdin().handle;
    const stdout_fd = std.Io.File.stdout().handle;
    var read_buf: std.ArrayList(u8) = .empty;
    defer read_buf.deinit(alloc);

    var chunk: [16 * 1024]u8 = undefined;
    while (true) {
        while (std.mem.findScalar(u8, read_buf.items, '\n')) |nl| {
            const line = try alloc.dupe(u8, read_buf.items[0..nl]);
            defer alloc.free(line);
            shiftBuf(&read_buf, nl + 1);
            if (line.len == 0) continue;
            var arena_state = std.heap.ArenaAllocator.init(alloc);
            defer arena_state.deinit();
            const keep_running = try handleRequestFrame(arena_state.allocator(), &state, line, stdin_fd, stdout_fd, &read_buf);
            if (!keep_running) return 0;
        }
        if (read_buf.items.len > wire.max_frame_bytes) {
            var arena_state = std.heap.ArenaAllocator.init(alloc);
            defer arena_state.deinit();
            try sendError(arena_state.allocator(), stdout_fd, null, wire.ErrorCode.invalid_request, "frame too large");
            return 0;
        }
        const n = readFd(stdin_fd, &chunk);
        if (n <= 0) break;
        try read_buf.appendSlice(alloc, chunk[0..@intCast(n)]);
    }
    return 0;
}

fn shiftBuf(buf: *std.ArrayList(u8), consumed: usize) void {
    const rest = buf.items.len - consumed;
    if (rest > 0) @memmove(buf.items[0..rest], buf.items[consumed .. consumed + rest]);
    buf.items.len = rest;
}

fn valueContainsNul(val: std.json.Value) bool {
    return switch (val) {
        .string => |s| std.mem.findScalar(u8, s, 0) != null,
        .array => |arr| blk: {
            for (arr.items) |item| {
                if (valueContainsNul(item)) break :blk true;
            }
            break :blk false;
        },
        .object => |obj| blk: {
            var it = obj.iterator();
            while (it.next()) |e| {
                if (std.mem.findScalar(u8, e.key_ptr.*, 0) != null) break :blk true;
                if (valueContainsNul(e.value_ptr.*)) break :blk true;
            }
            break :blk false;
        },
        else => false,
    };
}

fn handleRequestFrame(
    arena: Allocator,
    state: *ServerState,
    line: []const u8,
    stdin_fd: std.posix.fd_t,
    stdout_fd: std.posix.fd_t,
    read_buf: *std.ArrayList(u8),
) Allocator.Error!bool {
    const req = wire.parseRequestFrame(arena, line) catch |err| {
        const code: i64 = if (err == error.InvalidJson) wire.ErrorCode.parse_error else wire.ErrorCode.invalid_request;
        try sendError(arena, stdout_fd, null, code, wire.parseErrorText(err));
        return true;
    };
    if (valueContainsNul(req.params)) {
        try sendError(arena, stdout_fd, req.id, wire.ErrorCode.invalid_params, "parameter contains NUL byte");
        return true;
    }
    if (std.mem.eql(u8, req.method, "sandbox/exec")) {
        if (!state.initialized) {
            try sendError(arena, stdout_fd, req.id, wire.ErrorCode.invalid_request, "initialize must be called first");
            return true;
        }
        return handleExecStreaming(arena, state, req, stdin_fd, stdout_fd, read_buf);
    }
    var out: std.Io.Writer.Allocating = .init(arena);
    dispatchUnary(arena, state, req, &out.writer) catch return error.OutOfMemory;
    _ = writeAllFd(stdout_fd, out.written());
    return true;
}

fn dispatchUnary(arena: Allocator, state: *ServerState, req: wire.IncomingRequest, w: *std.Io.Writer) WriteErr!void {
    if (std.mem.eql(u8, req.method, "initialize")) return handleInitialize(state, req, w);
    if (!state.initialized) return wire.writeErrorFrame(w, req.id, wire.ErrorCode.invalid_request, "initialize must be called first");
    if (std.mem.eql(u8, req.method, "auth/status")) return handleAuthStatus(arena, state, req, w);
    if (std.mem.eql(u8, req.method, "sandbox/create")) return handleCreate(arena, state, req, w);
    if (std.mem.eql(u8, req.method, "sandbox/extend")) return handleExtend(arena, state, req, w);
    if (std.mem.eql(u8, req.method, "sandbox/list")) return handleList(arena, state, req, w);
    if (std.mem.eql(u8, req.method, "sandbox/remove")) return handleRemove(arena, state, req, w);
    if (std.mem.eql(u8, req.method, "sandbox/connect")) return handleConnect(arena, state, req, w);
    if (std.mem.eql(u8, req.method, "sandbox/kill")) {
        try wire.writeResultPrefix(w, req.id);
        return w.writeAll("{\"killed\":false}}\n");
    }
    if (std.mem.eql(u8, req.method, "fs/upload")) return handleTransfer(arena, state, req, w, true);
    if (std.mem.eql(u8, req.method, "fs/download")) return handleTransfer(arena, state, req, w, false);
    if (std.mem.eql(u8, req.method, "snapshot/create")) return handleSnapshotCreate(arena, state, req, w);
    if (std.mem.eql(u8, req.method, "snapshot/remove")) return handleSnapshotRemove(arena, state, req, w);
    if (std.mem.eql(u8, req.method, "setup/options")) return handleSetupOptions(arena, state, req, w);
    if (std.mem.eql(u8, req.method, "setup/apply")) return handleSetupApply(arena, state, req, w);
    return wire.writeErrorFrame(w, req.id, wire.ErrorCode.method_not_found, "method not found");
}

/// Runs a Vercel CLI command and writes a JSON-RPC error on spawn failure; returns null if already handled.
noinline fn runCliOrWriteSpawnErr(
    state: *ServerState,
    w: *std.Io.Writer,
    id: ?i64,
    argv: []const []const u8,
    timeout_ms: i64,
    out_lim: usize,
    err_lim: usize,
) WriteErr!?std.process.RunResult {
    return vercel.runCapturedMultiForbidden(state.gpa, argv, timeout_ms, out_lim, err_lim, state.forbidden_roots) catch |err| {
        try writeSpawnErr(w, id, err);
        return null;
    };
}

noinline fn handleInitialize(state: *ServerState, req: wire.IncomingRequest, w: *std.Io.Writer) WriteErr!void {
    const pv = getOptI64(req.params, "protocolVersion") orelse -1;
    if (pv != wire.protocol_version) {
        return wire.writeErrorFrame(w, req.id, wire.ErrorCode.invalid_params, "unsupported protocol version");
    }
    if (getOptString(req.params, "profileDir")) |pd| {
        if (pd.len > 0) {
            const parent = std.Io.Dir.path.dirname(pd) orelse pd;
            if (parent.len > 0) {
                if (state.fx_home.len > 0) state.gpa.free(state.fx_home);
                if (state.vercel_dir.len > 0) state.gpa.free(state.vercel_dir);
                state.fx_home = try state.gpa.dupe(u8, parent);
                state.vercel_dir = try link.vercelDirPath(state.gpa, state.fx_home);
            }
        }
    }
    if (req.params == .object) {
        if (req.params.object.get("forbiddenRoots")) |fr| {
            if (fr == .array) {
                for (state.forbidden_roots) |old| state.gpa.free(old);
                if (state.forbidden_roots.len > 0) state.gpa.free(state.forbidden_roots);
                state.forbidden_roots = &.{};
                var list: std.ArrayList([]const u8) = .empty;
                errdefer {
                    for (list.items) |it| state.gpa.free(it);
                    list.deinit(state.gpa);
                }
                for (fr.array.items) |item| {
                    if (item == .string and item.string.len > 0) try list.append(state.gpa, try state.gpa.dupe(u8, item.string));
                }
                state.forbidden_roots = try list.toOwnedSlice(state.gpa);
            }
        }
    }
    if (state.fx_home.len > 0 and link.deleteEnvLocalReported(state.fx_home)) state.env_local_deleted = true;

    state.initialized = true;
    try wire.writeResultPrefix(w, req.id);
    try w.writeAll("{\"protocolVersion\":");
    try wire.writeU64(w, wire.protocol_version);
    try w.writeAll(",\"name\":\"vercel\",\"version\":");
    try text_utils.writeJsonCompact(version_mod.version, w);
    try w.writeAll(",\"features\":[\"setup\",\"snapshot\",\"shell\",\"extend\"]}}\n");
}

noinline fn handleAuthStatus(arena: Allocator, state: *ServerState, req: wire.IncomingRequest, w: *std.Io.Writer) WriteErr!void {
    const probe_cli = getOptBool(req.params, "probeCli") orelse true;
    if (state.fx_home.len > 0 and link.deleteEnvLocalReported(state.fx_home)) state.env_local_deleted = true;

    var cli_installed = true;
    var cli_version: ?[]const u8 = null;
    var signed_in = true;
    var account: ?[]const u8 = null;
    var login_hint: ?[]const u8 = null;

    if (probe_cli) {
        cli_installed = false;
        signed_in = false;
        const ver_argv = try vercel.versionArgv(arena);
        if (vercel.runCapturedMultiForbidden(state.gpa, ver_argv, vercel.status_cli_timeout_ms, 64 * 1024, 64 * 1024, state.forbidden_roots)) |res| {
            defer state.gpa.free(res.stdout);
            defer state.gpa.free(res.stderr);
            cli_installed = true;
            const out_text = if (res.stdout.len > 0) res.stdout else res.stderr;
            if (firstNonEmptyLine(out_text)) |line| cli_version = try arena.dupe(u8, line);
        } else |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => login_hint = "the Vercel CLI (vercel) is not on PATH, so the command did not run. Install it, then sign in with vercel login.",
        }
        if (cli_installed) {
            const who_argv = try vercel.whoamiArgv(arena);
            if (vercel.runCapturedMultiForbidden(state.gpa, who_argv, vercel.status_cli_timeout_ms, 64 * 1024, 64 * 1024, state.forbidden_roots)) |res| {
                defer state.gpa.free(res.stdout);
                defer state.gpa.free(res.stderr);
                if (res.term == .exited and res.term.exited == 0) {
                    if (firstNonEmptyLine(res.stdout)) |line| {
                        account = try arena.dupe(u8, line);
                        signed_in = true;
                    }
                }
            } else |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => {},
            }
            if (!signed_in) login_hint = "run `vercel login` to sign in.";
        }
    }

    const link_info = if (state.fx_home.len > 0) try link.readLink(arena, state.fx_home) else null;
    const destination: ?[]const u8 = if (link_info != null and state.fx_home.len > 0) try link.destinationKey(arena, state.fx_home) else null;
    const ready = (link_info != null) and (!probe_cli or (cli_installed and signed_in));

    try wire.writeResultPrefix(w, req.id);
    try w.writeAll(if (signed_in) "{\"signedIn\":true,\"ready\":" else "{\"signedIn\":false,\"ready\":");
    try w.writeAll(if (ready) "true" else "false");
    try writeOptJsonField(w, "account", account);
    try writeOptJsonField(w, "destination", destination);
    if (link_info) |info| {
        try writeOptJsonField(w, "team", info.org_id);
        try writeOptJsonField(w, "project", if (info.project_name.len > 0) info.project_name else null);
        try writeOptJsonField(w, "orgId", info.org_id);
        try writeOptJsonField(w, "projectId", info.project_id);
    }
    try writeOptJsonField(w, "version", cli_version);
    try writeOptJsonField(w, "loginHint", login_hint);
    if (link_info == null and state.fx_home.len > 0) {
        try writeOptJsonField(
            w,
            "setupHint",
            "Sandbox provider 'vercel' is not set up yet. Run `fx sandbox setup` to list choices, then `fx sandbox setup --choice team=<team> --choice project=<project>` to link it.",
        );
    }
    try w.writeAll(if (state.env_local_deleted) ",\"notes\":[\"removed .env.local from ~/.fx/sandbox/vercel\"]}}\n" else ",\"notes\":[]}}\n");
}

noinline fn handleCreate(arena: Allocator, state: *ServerState, req: wire.IncomingRequest, w: *std.Io.Writer) WriteErr!void {
    const name = getReqString(req.params, "name") orelse return wire.writeErrorFrame(w, req.id, wire.ErrorCode.invalid_params, "missing name");
    const vcpus: ?u8 = if (getOptU32(req.params, "vcpus")) |v| @intCast(@min(v, 255)) else null;
    const snap_arg = getOptString(req.params, "snapshot");
    const has_snapshot = snap_arg != null and snap_arg.?.len > 0;
    const argv = try vercel.createArgv(arena, state.vercel_dir, name, snap_arg, getOptU32(req.params, "timeoutMinutes") orelse 30, vcpus);
    const res = (try runCliOrWriteSpawnErr(state, w, req.id, argv, vercel.create_timeout_ms, 256 * 1024, 256 * 1024)) orelse return;
    defer state.gpa.free(res.stdout);
    defer state.gpa.free(res.stderr);
    if (res.term == .exited and res.term.exited == 0) {
        try wire.writeResultPrefix(w, req.id);
        try w.writeAll("{\"sandbox\":");
        try text_utils.writeJsonCompact(name, w);
        return w.writeAll("}}\n");
    }
    if (isAlreadyExistsStderr(res.stderr)) return wire.writeErrorFrame(w, req.id, wire.ErrorCode.already_exists, firstNonEmptyLine(res.stderr) orelse "sandbox already exists");
    if (isSnapshotNotFoundStderr(res.stderr, has_snapshot)) return wire.writeErrorFrame(w, req.id, wire.ErrorCode.snapshot_not_found, firstNonEmptyLine(res.stderr) orelse "snapshot not found");
    return writeClassifiedCliErr(w, req.id, res.stderr, "sandbox create failed");
}

noinline fn handleTransfer(arena: Allocator, state: *ServerState, req: wire.IncomingRequest, w: *std.Io.Writer, is_upload: bool) WriteErr!void {
    const box = getReqString(req.params, "sandbox") orelse return wire.writeErrorFrame(w, req.id, wire.ErrorCode.invalid_params, "missing sandbox");
    const local_path = getReqString(req.params, "localPath") orelse return wire.writeErrorFrame(w, req.id, wire.ErrorCode.invalid_params, "missing localPath");
    const remote_path = getReqString(req.params, "remotePath") orelse return wire.writeErrorFrame(w, req.id, wire.ErrorCode.invalid_params, "missing remotePath");
    const argv = if (is_upload)
        try vercel.copyArgv(arena, state.vercel_dir, local_path, box, remote_path)
    else
        try vercel.copyFromSandboxArgv(arena, state.vercel_dir, box, remote_path, local_path);
    const res = (try runCliOrWriteSpawnErr(state, w, req.id, argv, vercel.copy_timeout_ms, 256 * 1024, 256 * 1024)) orelse return;
    defer state.gpa.free(res.stdout);
    defer state.gpa.free(res.stderr);
    if (res.term == .exited and res.term.exited == 0) {
        const bytes: u64 = if (std.Io.Dir.cwd().statFile(io_mod.getIo(), local_path, .{})) |st| st.size else |_| 0;
        try wire.writeResultPrefix(w, req.id);
        try w.writeAll("{\"bytes\":");
        try wire.writeU64(w, bytes);
        return w.writeAll("}}\n");
    }
    return writeClassifiedCliErr(w, req.id, res.stderr, if (is_upload) "sandbox upload failed" else "sandbox download failed");
}

noinline fn handleExtend(arena: Allocator, state: *ServerState, req: wire.IncomingRequest, w: *std.Io.Writer) WriteErr!void {
    const box = getReqString(req.params, "sandbox") orelse return wire.writeErrorFrame(w, req.id, wire.ErrorCode.invalid_params, "missing sandbox");
    const argv = try vercel.extendArgv(arena, state.vercel_dir, box, getOptU32(req.params, "minutes") orelse 30);
    const res = (try runCliOrWriteSpawnErr(state, w, req.id, argv, vercel.extend_timeout_ms, 64 * 1024, 64 * 1024)) orelse return;
    defer state.gpa.free(res.stdout);
    defer state.gpa.free(res.stderr);
    if (res.term == .exited and res.term.exited == 0) {
        try wire.writeResultPrefix(w, req.id);
        return w.writeAll("{}}\n");
    }
    return writeClassifiedCliErr(w, req.id, res.stderr, "sandbox extend failed");
}

noinline fn handleList(arena: Allocator, state: *ServerState, req: wire.IncomingRequest, w: *std.Io.Writer) WriteErr!void {
    const prefix = getOptString(req.params, "prefix") orelse "";
    const argv = try vercel.listArgv(arena, state.vercel_dir, prefix, getOptBool(req.params, "includeStopped") orelse true, getOptU32(req.params, "limit") orelse 50, getOptString(req.params, "cursor"));
    const res = (try runCliOrWriteSpawnErr(state, w, req.id, argv, vercel.list_timeout_ms, 512 * 1024, 256 * 1024)) orelse return;
    defer state.gpa.free(res.stdout);
    defer state.gpa.free(res.stderr);
    if (!(res.term == .exited and res.term.exited == 0)) return writeClassifiedCliErr(w, req.id, res.stderr, "sandbox list failed");

    const page = try list_parse.parseListPage(arena, res.stdout, res.stderr, prefix);
    try wire.writeResultPrefix(w, req.id);
    try w.writeAll("{\"sandboxes\":[");
    for (page.boxes, 0..) |e, i| {
        if (i > 0) try w.writeByte(',');
        try w.writeAll("{\"name\":");
        try text_utils.writeJsonCompact(e.name, w);
        try w.writeAll(",\"status\":");
        try text_utils.writeJsonCompact(e.status, w);
        try w.writeByte('}');
    }
    try w.writeAll("],\"nextCursor\":");
    if (page.next_cursor) |nc| try text_utils.writeJsonCompact(nc, w) else try w.writeAll("null");
    try w.writeAll(if (page.truncated) ",\"truncated\":true}}\n" else ",\"truncated\":false}}\n");
}

noinline fn handleRemove(arena: Allocator, state: *ServerState, req: wire.IncomingRequest, w: *std.Io.Writer) WriteErr!void {
    const names = try getStringArray(arena, req.params, "names");
    const del_snaps = getOptBool(req.params, "deleteOrphanSnapshots") orelse true;
    var removed: std.ArrayList([]const u8) = .empty;
    var failed: std.ArrayList([]const u8) = .empty;

    if (names.len > 0) {
        const batch_argv = try vercel.removeManyArgv(arena, state.vercel_dir, names, del_snaps);
        const batch_res = (try runCliOrWriteSpawnErr(state, w, req.id, batch_argv, vercel.remove_timeout_ms, 256 * 1024, 256 * 1024)) orelse return;
        defer state.gpa.free(batch_res.stdout);
        defer state.gpa.free(batch_res.stderr);

        if (batch_res.term == .exited and batch_res.term.exited == 0) {
            for (names) |n| try removed.append(arena, n);
        } else if (names.len == 1) {
            if (isRemoveNotFound(batch_res.stderr)) try removed.append(arena, names[0]) else try failed.append(arena, names[0]);
        } else {
            for (names) |name| {
                const one_argv = try vercel.removeManyArgv(arena, state.vercel_dir, &.{name}, del_snaps);
                const one_res = vercel.runCapturedMultiForbidden(state.gpa, one_argv, vercel.remove_timeout_ms, 256 * 1024, 256 * 1024, state.forbidden_roots) catch |err| {
                    if (err == error.OutOfMemory) return error.OutOfMemory;
                    try failed.append(arena, name);
                    continue;
                };
                defer state.gpa.free(one_res.stdout);
                defer state.gpa.free(one_res.stderr);
                if ((one_res.term == .exited and one_res.term.exited == 0) or isRemoveNotFound(one_res.stderr)) {
                    try removed.append(arena, name);
                } else {
                    try failed.append(arena, name);
                }
            }
        }
    }

    try wire.writeResultPrefix(w, req.id);
    try w.writeAll("{\"removed\":[");
    for (removed.items, 0..) |n, i| {
        if (i > 0) try w.writeByte(',');
        try text_utils.writeJsonCompact(n, w);
    }
    try w.writeAll("],\"failed\":[");
    for (failed.items, 0..) |n, i| {
        if (i > 0) try w.writeByte(',');
        try w.writeAll("{\"name\":");
        try text_utils.writeJsonCompact(n, w);
        try w.writeAll(",\"message\":\"remove failed\"}");
    }
    try w.writeAll("]}}\n");
}

noinline fn handleConnect(arena: Allocator, state: *ServerState, req: wire.IncomingRequest, w: *std.Io.Writer) WriteErr!void {
    const box = getReqString(req.params, "sandbox") orelse return wire.writeErrorFrame(w, req.id, wire.ErrorCode.invalid_params, "missing sandbox");
    const raw_argv = try vercel.connectArgv(arena, state.vercel_dir, getOptString(req.params, "workdir") orelse "/", box);
    const prepared = vercel.prepareCommandMultiForbidden(arena, raw_argv, state.forbidden_roots) catch |err| return writeSpawnErr(w, req.id, err);

    try wire.writeResultPrefix(w, req.id);
    try w.writeAll("{\"argv\":[");
    for (prepared.argv, 0..) |arg, i| {
        if (i > 0) try w.writeByte(',');
        try text_utils.writeJsonCompact(arg, w);
    }
    try w.writeAll("],\"cwd\":");
    try text_utils.writeJsonCompact(state.vercel_dir, w);
    try w.writeAll("}}\n");
}

noinline fn handleSnapshotCreate(arena: Allocator, state: *ServerState, req: wire.IncomingRequest, w: *std.Io.Writer) WriteErr!void {
    const box = getReqString(req.params, "sandbox") orelse return wire.writeErrorFrame(w, req.id, wire.ErrorCode.invalid_params, "missing sandbox");
    const argv = try vercel.snapshotCreateArgv(arena, state.vercel_dir, box, getOptBool(req.params, "stop") orelse true, getOptString(req.params, "expiration") orelse "0");
    const res = (try runCliOrWriteSpawnErr(state, w, req.id, argv, vercel.snapshot_timeout_ms, 256 * 1024, 256 * 1024)) orelse return;
    defer state.gpa.free(res.stdout);
    defer state.gpa.free(res.stderr);
    if (!(res.term == .exited and res.term.exited == 0)) return writeClassifiedCliErr(w, req.id, res.stderr, "snapshot create failed");
    const snap_id = wire.parseSnapshotId(res.stdout, res.stderr) orelse return wire.writeErrorFrame(w, req.id, wire.ErrorCode.exec_failed, "could not find snapshot id in vercel output");
    try wire.writeResultPrefix(w, req.id);
    try w.writeAll("{\"snapshot\":");
    try text_utils.writeJsonCompact(snap_id, w);
    try w.writeAll("}}\n");
}

noinline fn handleSnapshotRemove(arena: Allocator, state: *ServerState, req: wire.IncomingRequest, w: *std.Io.Writer) WriteErr!void {
    const snap_id = getReqString(req.params, "snapshot") orelse getReqString(req.params, "snapshotId") orelse
        return wire.writeErrorFrame(w, req.id, wire.ErrorCode.invalid_params, "missing snapshot");
    const argv = try vercel.snapshotDeleteArgv(arena, state.vercel_dir, snap_id);
    const res = (try runCliOrWriteSpawnErr(state, w, req.id, argv, vercel.remove_timeout_ms, 64 * 1024, 64 * 1024)) orelse return;
    defer state.gpa.free(res.stdout);
    defer state.gpa.free(res.stderr);
    if ((res.term == .exited and res.term.exited == 0) or isSnapshotRemoveAlreadyGone(res.stderr)) {
        try wire.writeResultPrefix(w, req.id);
        return w.writeAll("{\"removed\":true}}\n");
    }
    return writeClassifiedCliErr(w, req.id, res.stderr, "snapshot delete failed");
}

fn getSelectedValue(params: std.json.Value, key: []const u8) ?[]const u8 {
    if (params != .object) return null;
    if (params.object.get("selected")) |sel| {
        if (sel == .object) {
            if (sel.object.get(key)) |v| {
                if (v == .string and v.string.len > 0) return v.string;
            }
        }
    }
    return null;
}

fn isSafeSetupToken(val: []const u8) bool {
    if (val.len == 0 or val.len > 128 or val[0] == '-') return false;
    for (val) |c| {
        if (c < 0x21 or c > 0x7e) return false;
    }
    return true;
}

noinline fn handleSetupOptions(arena: Allocator, state: *ServerState, req: wire.IncomingRequest, w: *std.Io.Writer) WriteErr!void {
    const step = getOptString(req.params, "step") orelse "";
    const sel_team = getSelectedValue(req.params, "team");
    const sel_project = getSelectedValue(req.params, "project");
    if (sel_team) |t| {
        if (!isSafeSetupToken(t)) return wire.writeErrorFrame(w, req.id, wire.ErrorCode.invalid_params, "invalid team value");
    }
    if (sel_project) |p| {
        if (!isSafeSetupToken(p)) return wire.writeErrorFrame(w, req.id, wire.ErrorCode.invalid_params, "invalid project value");
    }

    // Step 1: pick Vercel team.
    if (sel_team == null or std.mem.eql(u8, step, "team")) {
        var teams: std.ArrayList([]const u8) = .empty;
        const argv = try vercel.teamsLsArgv(arena);
        if (vercel.runCapturedMultiForbidden(state.gpa, argv, vercel.status_cli_timeout_ms, 64 * 1024, 64 * 1024, state.forbidden_roots)) |res| {
            defer state.gpa.free(res.stdout);
            defer state.gpa.free(res.stderr);
            if (res.term == .exited and res.term.exited == 0) {
                // Real `vercel teams ls` writes `\n` to stdout and prints the team table to stderr.
                const out_trimmed = std.mem.trim(u8, res.stdout, " \t\r\n");
                const text = if (out_trimmed.len > 0) out_trimmed else res.stderr;
                var it = std.mem.splitScalar(u8, text, '\n');
                while (it.next()) |raw_line| {
                    const line = std.mem.trim(u8, raw_line, " \t\r");
                    if (line.len == 0 or std.mem.startsWith(u8, line, "id") or
                        std.mem.startsWith(u8, line, "Vercel") or std.mem.startsWith(u8, line, ">")) continue;
                    const tok = std.mem.trimStart(u8, line, "* ");
                    const end = std.mem.findAny(u8, tok, " \t") orelse tok.len;
                    if (end > 0 and isSafeSetupToken(tok[0..end])) {
                        try teams.append(arena, try arena.dupe(u8, tok[0..end]));
                    }
                }
            }
        } else |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {},
        }

        try wire.writeResultPrefix(w, req.id);
        try w.writeAll("{\"done\":false,\"step\":\"team\",\"prompt\":\"Select Vercel team\",\"options\":[");
        for (teams.items, 0..) |t, i| {
            if (i > 0) try w.writeByte(',');
            try w.writeAll("{\"id\":");
            try text_utils.writeJsonCompact(t, w);
            try w.writeAll(",\"label\":");
            try text_utils.writeJsonCompact(t, w);
            try w.writeAll(",\"canCreate\":false}");
        }
        try w.writeAll("]}}\n");
        return;
    }

    // Step 2: pick or create Vercel project under the selected team.
    if (sel_project == null or std.mem.eql(u8, step, "project")) {
        const team = sel_team.?;
        var projects: std.ArrayList([]const u8) = .empty;
        var has_fx_sandbox = false;
        const argv = try vercel.projectsLsArgv(arena, team);
        if (vercel.runCapturedMultiForbidden(state.gpa, argv, vercel.list_timeout_ms, 256 * 1024, 64 * 1024, state.forbidden_roots)) |res| {
            defer state.gpa.free(res.stdout);
            defer state.gpa.free(res.stderr);
            if (res.term == .exited and res.term.exited == 0) {
                var it = std.mem.splitScalar(u8, res.stdout, '\n');
                while (it.next()) |raw_line| {
                    const line = std.mem.trim(u8, raw_line, " \t\r");
                    if (line.len == 0 or std.mem.startsWith(u8, line, "Project Name") or
                        std.mem.startsWith(u8, line, ">") or std.mem.startsWith(u8, line, "Vercel") or
                        std.mem.startsWith(u8, line, "-")) continue;
                    const end = std.mem.findAny(u8, line, "\t ") orelse line.len;
                    const name = line[0..end];
                    if (isSafeSetupToken(name)) {
                        if (std.mem.eql(u8, name, "fx-sandbox")) has_fx_sandbox = true;
                        try projects.append(arena, try arena.dupe(u8, name));
                    }
                }
            }
        } else |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {},
        }

        try wire.writeResultPrefix(w, req.id);
        try w.writeAll("{\"done\":false,\"step\":\"project\",\"prompt\":\"Select Vercel project (or pass a new project name such as fx-sandbox)\",\"options\":[");
        var emitted: usize = 0;
        if (!has_fx_sandbox) {
            try w.writeAll("{\"id\":\"fx-sandbox\",\"label\":\"fx-sandbox (create new project)\",\"canCreate\":true}");
            emitted += 1;
        }
        for (projects.items) |p| {
            if (emitted > 0) try w.writeByte(',');
            try w.writeAll("{\"id\":");
            try text_utils.writeJsonCompact(p, w);
            try w.writeAll(",\"label\":");
            try text_utils.writeJsonCompact(p, w);
            try w.writeAll(",\"canCreate\":false}");
            emitted += 1;
        }
        try w.writeAll("]}}\n");
        return;
    }

    // Both team and project are selected -> ready to apply.
    try wire.writeResultPrefix(w, req.id);
    try w.writeAll("{\"done\":true,\"options\":[]}}\n");
}

noinline fn handleSetupApply(arena: Allocator, state: *ServerState, req: wire.IncomingRequest, w: *std.Io.Writer) WriteErr!void {
    const team = getSelectedValue(req.params, "team") orelse
        return wire.writeErrorFrame(w, req.id, wire.ErrorCode.invalid_params, "missing selected.team");
    const project = getSelectedValue(req.params, "project") orelse
        return wire.writeErrorFrame(w, req.id, wire.ErrorCode.invalid_params, "missing selected.project");
    if (!isSafeSetupToken(team) or !isSafeSetupToken(project)) {
        return wire.writeErrorFrame(w, req.id, wire.ErrorCode.invalid_params, "invalid team or project name");
    }

    const zio = io_mod.getIo();
    // Create private ~/.fx/sandbox/vercel directory (0700) before `vercel link --cwd`.
    std.Io.Dir.cwd().createDirPath(zio, state.vercel_dir) catch {};
    if (std.Io.Dir.openDirAbsolute(zio, state.vercel_dir, .{ .iterate = true })) |d| {
        var dir = d;
        defer dir.close(zio);
        dir.setPermissions(zio, .fromMode(0o700)) catch {};
    } else |_| {}

    const link_argv = try vercel.linkArgv(arena, state.vercel_dir, team, project);
    const first_res = (try runCliOrWriteSpawnErr(state, w, req.id, link_argv, vercel.create_timeout_ms, 64 * 1024, 64 * 1024)) orelse return;
    var ok = first_res.term == .exited and first_res.term.exited == 0;
    var last_stderr: []const u8 = try arena.dupe(u8, first_res.stderr);
    state.gpa.free(first_res.stdout);
    state.gpa.free(first_res.stderr);

    // If linking failed because the project does not exist yet, create it and retry `vercel link`.
    if (!ok) {
        const create_argv = try vercel.projectCreateArgv(arena, team, project);
        if (vercel.runCapturedMultiForbidden(state.gpa, create_argv, vercel.create_timeout_ms, 64 * 1024, 64 * 1024, state.forbidden_roots)) |cres| {
            const create_ok = cres.term == .exited and cres.term.exited == 0;
            state.gpa.free(cres.stdout);
            state.gpa.free(cres.stderr);
            if (create_ok) {
                const retry_res = (try runCliOrWriteSpawnErr(state, w, req.id, link_argv, vercel.create_timeout_ms, 64 * 1024, 64 * 1024)) orelse return;
                ok = retry_res.term == .exited and retry_res.term.exited == 0;
                last_stderr = try arena.dupe(u8, retry_res.stderr);
                state.gpa.free(retry_res.stdout);
                state.gpa.free(retry_res.stderr);
            }
        } else |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {},
        }
    }

    // Always delete `.env.local` immediately after `vercel link`.
    if (state.fx_home.len > 0) _ = link.deleteEnvLocalReported(state.fx_home);

    if (!ok) return writeClassifiedCliErr(w, req.id, last_stderr, "vercel link failed");

    const linked_dest: []const u8 = if (state.fx_home.len > 0) blk: {
        const k = try link.destinationKey(arena, state.fx_home);
        break :blk if (k.len > 0) k else try arena.print("{s}/{s}", .{ team, project });
    } else try arena.print("{s}/{s}", .{ team, project });
    const summary = try arena.print("Linked vercel sandbox provider to {s}/{s}.", .{ team, project });

    try wire.writeResultPrefix(w, req.id);
    try w.writeAll("{\"ready\":true,\"destination\":");
    try text_utils.writeJsonCompact(linked_dest, w);
    try w.writeAll(",\"summary\":");
    try text_utils.writeJsonCompact(summary, w);
    try w.writeAll("}}\n");
}

noinline fn handleExecStreaming(
    arena: Allocator,
    state: *ServerState,
    req: wire.IncomingRequest,
    stdin_fd: std.posix.fd_t,
    stdout_fd: std.posix.fd_t,
    read_buf: *std.ArrayList(u8),
) Allocator.Error!bool {
    const box = getReqString(req.params, "sandbox") orelse {
        try sendError(arena, stdout_fd, req.id, wire.ErrorCode.invalid_params, "missing sandbox");
        return true;
    };
    const raw_argv = try getStringArray(arena, req.params, "argv");
    if (raw_argv.len == 0) {
        try sendError(arena, stdout_fd, req.id, wire.ErrorCode.invalid_params, "empty argv");
        return true;
    }
    const exec_id = req.id orelse {
        try sendError(arena, stdout_fd, null, wire.ErrorCode.invalid_request, "sandbox/exec requires an id");
        return true;
    };
    const timeout_ms = getOptI64(req.params, "timeoutMs");
    const env_pairs = try getEnvPairs(arena, req.params);

    var env_names: std.ArrayList([]const u8) = .empty;
    for (env_pairs) |p| {
        if (resolve_mod.isValidEnvName(p.key)) try env_names.append(arena, p.key);
    }

    var exec_kind: ActiveExecKind = .plain;
    var remote_argv: []const []const u8 = raw_argv;
    if (isHelperRunArgv(raw_argv)) {
        exec_kind = .{ .helper = .{ .helper_path = raw_argv[2], .nonce = raw_argv[4] } };
    } else if (!isDirectHelperArgv(raw_argv)) {
        const ts_low: u64 = @truncate(@as(u128, @bitCast(io_mod.nanoTimestamp())));
        const pgid_name = try arena.print("fx-pgid-{d}-{d}", .{ exec_id, ts_low });
        exec_kind = .{ .raw = .{ .pgid_name = pgid_name } };
        var wrapped: std.ArrayList([]const u8) = .empty;
        if (getOptString(req.params, "cwd")) |cwd| {
            try wrapped.appendSlice(arena, &.{ "setsid", "sh", "-c", "d=\"${FX_SANDBOX_RUNS_DIR:-/tmp}\"; f=\"$d/$1\"; w=\"$2\"; shift 2; printf '%s\\n' \"$$\" > \"$f\"; cd \"$w\" && exec \"$@\"", "_", pgid_name, cwd });
        } else {
            try wrapped.appendSlice(arena, &.{ "setsid", "sh", "-c", "d=\"${FX_SANDBOX_RUNS_DIR:-/tmp}\"; f=\"$d/$1\"; shift; printf '%s\\n' \"$$\" > \"$f\"; exec \"$@\"", "_", pgid_name });
        }
        try wrapped.appendSlice(arena, raw_argv);
        remote_argv = try wrapped.toOwnedSlice(arena);
    }

    const vargv = try vercel.execArgv(arena, state.vercel_dir, box, env_names.items, remote_argv);
    var prepared = vercel.prepareCommandMultiForbidden(arena, vargv, state.forbidden_roots) catch |err| {
        var out: std.Io.Writer.Allocating = .init(arena);
        writeSpawnErr(&out.writer, req.id, err) catch return error.OutOfMemory;
        _ = writeAllFd(stdout_fd, out.written());
        return true;
    };
    try applyForwardedEnvToHostChild(&prepared.environ_map, env_pairs);

    const zio = io_mod.getIo();
    const spawned = process_group.spawn(zio, .{
        .argv = prepared.argv,
        .cwd = prepared.cwd,
        .environ_map = &prepared.environ_map,
        .stdin = .ignore,
        .stdout = .pipe,
        .stderr = .pipe,
        .pgid = 0,
    }, .{}) catch |err| {
        var out: std.Io.Writer.Allocating = .init(arena);
        writeSpawnErr(&out.writer, req.id, err) catch return error.OutOfMemory;
        _ = writeAllFd(stdout_fd, out.written());
        return true;
    };
    defer process_group.release(spawned.slot);
    var child = spawned.child;
    var reaped = false;
    defer if (!reaped) {
        killLocalGroup(&child, std.posix.SIG.KILL);
        child.kill(zio);
    };

    const out_fd = child.stdout.?.handle;
    const err_fd = child.stderr.?.handle;
    var out_open = true;
    var err_open = true;
    var stdin_open = true;
    var stripped_echo = false;
    var err_prefix: std.ArrayList(u8) = .empty;
    var stderr_tail: std.ArrayList(u8) = .empty;
    var saw_marker = false;
    var timed_out = false;
    var stdin_eof_abort = false;
    var frame_too_large = false;
    var active = ActiveExec{ .exec_id = exec_id, .sandbox = box, .kind = exec_kind, .child = &child };
    const start_ms = io_mod.milliTimestamp();
    var buf: [32 * 1024]u8 = undefined;

    if (std.mem.findScalar(u8, read_buf.items, '\n') != null) {
        try drainConcurrentStdin(arena, state, &active, stdout_fd, read_buf);
    }

    while (out_open or err_open) {
        if (active.killed_by_rpc) {
            killLocalGroup(&child, std.posix.SIG.KILL);
            break;
        }
        if (timeout_ms) |lim| {
            if (io_mod.milliTimestamp() - start_ms >= lim) {
                timed_out = true;
                _ = killActiveRemote(arena, state, &active);
                killLocalGroup(&child, std.posix.SIG.KILL);
                break;
            }
        }

        var pfds: [3]std.posix.pollfd = undefined;
        var nfds: usize = 0;
        const idx_in: ?usize = if (stdin_open) blk: {
            pfds[nfds] = .{ .fd = stdin_fd, .events = std.posix.POLL.IN, .revents = 0 };
            defer nfds += 1;
            break :blk nfds;
        } else null;
        const idx_out: ?usize = if (out_open) blk: {
            pfds[nfds] = .{ .fd = out_fd, .events = std.posix.POLL.IN, .revents = 0 };
            defer nfds += 1;
            break :blk nfds;
        } else null;
        const idx_err: ?usize = if (err_open) blk: {
            pfds[nfds] = .{ .fd = err_fd, .events = std.posix.POLL.IN, .revents = 0 };
            defer nfds += 1;
            break :blk nfds;
        } else null;

        const poll_ms: i32 = if (timeout_ms) |lim| blk: {
            const rem = lim - (io_mod.milliTimestamp() - start_ms);
            break :blk if (rem <= 0) 1 else @intCast(@min(rem, 250));
        } else 250;

        if ((std.posix.poll(pfds[0..nfds], poll_ms) catch break) == 0) continue;

        if (idx_in) |ii| if (pfds[ii].revents != 0) {
            const n = readFd(stdin_fd, &buf);
            if (n <= 0) {
                // Client closed stdin while exec was running: stop the remote process group (R2.4, R3.9).
                stdin_open = false;
                stdin_eof_abort = true;
                _ = killActiveRemote(arena, state, &active);
                killLocalGroup(&child, std.posix.SIG.KILL);
                break;
            } else {
                const chunk_slice = buf[0..@intCast(n)];
                try read_buf.appendSlice(state.gpa, chunk_slice);
                if (std.mem.findScalar(u8, chunk_slice, '\n') != null) {
                    try drainConcurrentStdin(arena, state, &active, stdout_fd, read_buf);
                    if (active.killed_by_rpc) {
                        killLocalGroup(&child, std.posix.SIG.KILL);
                        break;
                    }
                }
                if (read_buf.items.len > wire.max_frame_bytes) {
                    // Enforce 1 MiB frame cap while exec is in flight (R3.7).
                    frame_too_large = true;
                    _ = killActiveRemote(arena, state, &active);
                    killLocalGroup(&child, std.posix.SIG.KILL);
                    break;
                }
            }
        };
        if (idx_out) |io_i| if (pfds[io_i].revents != 0) {
            const n = readFd(out_fd, &buf);
            if (n <= 0) out_open = false else emitExecOutput(stdout_fd, exec_id, "stdout", buf[0..@intCast(n)]);
        };
        if (idx_err) |ie| if (pfds[ie].revents != 0) {
            const n = readFd(err_fd, &buf);
            if (n <= 0) {
                err_open = false;
            } else {
                const data = buf[0..@intCast(n)];
                if (std.mem.find(u8, data, "fxstart:") != null or std.mem.find(u8, data, "fxexit:") != null or std.mem.find(u8, data, "fxcancelled:") != null) saw_marker = true;
                if (stderr_tail.items.len < 8192) try stderr_tail.appendSlice(arena, data[0..@min(data.len, 8192 - stderr_tail.items.len)]);
                if (!stripped_echo) {
                    try err_prefix.appendSlice(arena, data);
                    if (std.mem.findScalar(u8, err_prefix.items, '\n')) |nl| {
                        stripped_echo = true;
                        const rest = err_prefix.items[nl + 1 ..];
                        if (std.mem.startsWith(u8, err_prefix.items[0..nl], "$ ")) {
                            if (rest.len > 0) emitExecOutput(stdout_fd, exec_id, "stderr", rest);
                        } else {
                            emitExecOutput(stdout_fd, exec_id, "stderr", err_prefix.items);
                        }
                        err_prefix.items.len = 0;
                    } else if ((err_prefix.items.len >= 2 and !std.mem.startsWith(u8, err_prefix.items, "$ ")) or err_prefix.items.len >= 4096) {
                        stripped_echo = true;
                        emitExecOutput(stdout_fd, exec_id, "stderr", err_prefix.items);
                        err_prefix.items.len = 0;
                    }
                } else {
                    emitExecOutput(stdout_fd, exec_id, "stderr", data);
                }
            }
        };
    }

    if (!stripped_echo and err_prefix.items.len > 0 and !std.mem.startsWith(u8, err_prefix.items, "$ ")) {
        emitExecOutput(stdout_fd, exec_id, "stderr", err_prefix.items);
    }

    const term = child.wait(zio) catch std.process.Child.Term{ .exited = 1 };
    reaped = true;

    if (frame_too_large) {
        try sendError(arena, stdout_fd, null, wire.ErrorCode.invalid_request, "frame too large");
        return false;
    }
    if (stdin_eof_abort) return false;
    if (timed_out) {
        try sendError(arena, stdout_fd, req.id, wire.ErrorCode.exec_failed, "sandbox/exec timed out");
        return true;
    }
    const exit_code: i64 = switch (term) {
        .exited => |c| @intCast(c),
        .signal => |s| 128 + @as(i64, @intCast(@backingInt(s))),
        else => 1,
    };
    if (exit_code != 0 and !saw_marker) {
        switch (markers.classifyCliError(stderr_tail.items)) {
            .not_found_or_stopped => {
                try sendError(arena, stdout_fd, req.id, wire.ErrorCode.sandbox_not_found, firstNonEmptyLine(stderr_tail.items) orelse "sandbox not found or stopped");
                return true;
            },
            .unauthorized => {
                try sendError(arena, stdout_fd, req.id, wire.ErrorCode.unauthorized, firstNonEmptyLine(stderr_tail.items) orelse "not signed in to Vercel");
                return true;
            },
            else => {},
        }
    }

    var out: std.Io.Writer.Allocating = .init(arena);
    wire.writeResultPrefix(&out.writer, req.id) catch return error.OutOfMemory;
    out.writer.writeAll("{\"exitCode\":") catch return error.OutOfMemory;
    wire.writeI64(&out.writer, exit_code) catch return error.OutOfMemory;
    out.writer.writeAll("}}\n") catch return error.OutOfMemory;
    _ = writeAllFd(stdout_fd, out.written());
    return true;
}

fn killLocalGroup(child: *const std.process.Child, sig: std.posix.SIG) void {
    if (child.id) |pid| {
        // Best-effort local CLI process-group stop; ESRCH is expected if already exited.
        std.posix.kill(-pid, sig) catch {};
    }
}

noinline fn drainConcurrentStdin(
    arena: Allocator,
    state: *ServerState,
    active: *ActiveExec,
    stdout_fd: std.posix.fd_t,
    read_buf: *std.ArrayList(u8),
) Allocator.Error!void {
    while (std.mem.findScalar(u8, read_buf.items, '\n')) |nl| {
        const line = try arena.dupe(u8, read_buf.items[0..nl]);
        shiftBuf(read_buf, nl + 1);
        if (line.len == 0) continue;

        const sub = wire.parseRequestFrame(arena, line) catch |err| {
            const code: i64 = if (err == error.InvalidJson) wire.ErrorCode.parse_error else wire.ErrorCode.invalid_request;
            try sendError(arena, stdout_fd, null, code, wire.parseErrorText(err));
            continue;
        };
        if (valueContainsNul(sub.params)) {
            try sendError(arena, stdout_fd, sub.id, wire.ErrorCode.invalid_params, "parameter contains NUL byte");
            continue;
        }
        if (std.mem.eql(u8, sub.method, "sandbox/kill")) {
            const killed = killActiveRemote(arena, state, active);
            active.killed_by_rpc = true;
            killLocalGroup(active.child, std.posix.SIG.TERM);
            var out: std.Io.Writer.Allocating = .init(arena);
            wire.writeResultPrefix(&out.writer, sub.id) catch return error.OutOfMemory;
            out.writer.writeAll(if (killed) "{\"killed\":true}}\n" else "{\"killed\":false}}\n") catch return error.OutOfMemory;
            _ = writeAllFd(stdout_fd, out.written());
            return;
        } else if (std.mem.eql(u8, sub.method, "sandbox/extend")) {
            var out: std.Io.Writer.Allocating = .init(arena);
            dispatchUnary(arena, state, sub, &out.writer) catch return error.OutOfMemory;
            _ = writeAllFd(stdout_fd, out.written());
        } else {
            // Re-queue non-kill/non-extend requests until the active exec finishes.
            var combined: std.ArrayList(u8) = .empty;
            defer combined.deinit(state.gpa);
            try combined.appendSlice(state.gpa, line);
            try combined.append(state.gpa, '\n');
            try combined.appendSlice(state.gpa, read_buf.items);
            read_buf.clearRetainingCapacity();
            try read_buf.appendSlice(state.gpa, combined.items);
            return;
        }
    }
}

noinline fn killActiveRemote(arena: Allocator, state: *ServerState, active: *const ActiveExec) bool {
    const remote_argv: []const []const u8 = switch (active.kind) {
        .helper => |h| &.{ "sh", h.helper_path, "kill", h.nonce },
        .raw => |r| &.{
            "sh",
            "-c",
            "d=\"${FX_SANDBOX_RUNS_DIR:-/tmp}\"; f=\"$d/$1\"; if [ -f \"$f\" ]; then p=$(cat \"$f\" 2>/dev/null || true); if [ -n \"$p\" ] && [ \"$p\" -gt 1 ] 2>/dev/null; then kill -TERM \"-$p\" 2>/dev/null || kill -TERM \"$p\" 2>/dev/null || true; sleep 0.2; kill -KILL \"-$p\" 2>/dev/null || kill -KILL \"$p\" 2>/dev/null || true; fi; rm -f \"$f\"; fi",
            "_",
            r.pgid_name,
        },
        .plain => return true,
    };
    const vargv = vercel.execArgv(arena, state.vercel_dir, active.sandbox, &.{}, remote_argv) catch return false;
    const res = vercel.runCapturedMultiForbidden(state.gpa, vargv, 10_000, 16 * 1024, 16 * 1024, state.forbidden_roots) catch return false;
    defer state.gpa.free(res.stdout);
    defer state.gpa.free(res.stderr);
    return res.term == .exited and res.term.exited == 0;
}

fn isHelperRunArgv(argv: []const []const u8) bool {
    return argv.len >= 5 and std.mem.eql(u8, argv[0], "setsid") and std.mem.eql(u8, argv[1], "sh") and
        std.mem.startsWith(u8, argv[2], "/tmp/fx-sandbox/") and (std.mem.eql(u8, argv[3], "run") or std.mem.eql(u8, argv[3], "run-plain"));
}

fn isDirectHelperArgv(argv: []const []const u8) bool {
    return argv.len >= 3 and std.mem.eql(u8, argv[0], "sh") and std.mem.startsWith(u8, argv[1], "/tmp/fx-sandbox/");
}

/// Returns true when `name` controls host executable lookup, dynamic loading,
/// or interpreter behavior and therefore must never be overwritten in the local
/// `vercel` CLI child's environment (`vercel-labs/fx/203`).
fn isHostUnsafeEnvName(name: []const u8) bool {
    if (std.mem.eql(u8, name, "PATH") or
        std.mem.eql(u8, name, "IFS") or
        std.mem.eql(u8, name, "ENV") or
        std.mem.eql(u8, name, "BASH_ENV") or
        std.mem.eql(u8, name, "NODE_OPTIONS") or
        std.mem.eql(u8, name, "NODE_PATH") or
        std.mem.eql(u8, name, "VERCEL_TOKEN") or
        std.mem.eql(u8, name, "VERCEL_AUTH_TOKEN") or
        std.mem.eql(u8, name, "VERCEL_OIDC_TOKEN"))
    {
        return true;
    }
    return std.mem.startsWith(u8, name, "LD_") or std.mem.startsWith(u8, name, "DYLD_");
}

/// Applies forwarded remote env vars to the local `vercel` child env (so
/// `vercel --env NAME` reads them without putting secrets in argv), while
/// preserving the sanitized host `PATH` and blocking host loader/interpreter
/// overrides (`vercel-labs/fx/203`).
fn applyForwardedEnvToHostChild(
    env_map: *std.process.Environ.Map,
    env_pairs: []const wire.ConnectEnvPair,
) Allocator.Error!void {
    for (env_pairs) |p| {
        if (!resolve_mod.isValidEnvName(p.key)) continue;
        if (isHostUnsafeEnvName(p.key)) continue;
        try env_map.put(p.key, p.value);
    }
}

/// Emits one or more bounded JSON-RPC `exec/output` frames using fixed stack
/// buffers (zero arena/heap allocations), so streaming arbitrarily large output
/// uses O(1) memory in the provider server (`vercel-labs/fx/202`).
noinline fn emitExecOutput(stdout_fd: std.posix.fd_t, id: i64, stream: []const u8, bytes: []const u8) void {
    const chunk_max: usize = 4096;
    var b64_buf: [std.base64.standard.Encoder.calcSize(chunk_max)]u8 = undefined;
    var frame_buf: [std.base64.standard.Encoder.calcSize(chunk_max) + 256]u8 = undefined;

    var pos: usize = 0;
    while (pos < bytes.len) {
        const end = @min(pos + chunk_max, bytes.len);
        const chunk = bytes[pos..end];
        const encoded = std.base64.standard.Encoder.encode(&b64_buf, chunk);
        var fixed: std.Io.Writer = .fixed(&frame_buf);
        writeOutputFrame(&fixed, id, stream, encoded) catch return;
        _ = writeAllFd(stdout_fd, fixed.buffered());
        pos = end;
    }
}

fn writeOutputFrame(w: *std.Io.Writer, id: i64, stream: []const u8, encoded: []const u8) WriteErr!void {
    try w.writeAll("{\"jsonrpc\":\"2.0\",\"method\":\"exec/output\",\"params\":{\"id\":");
    try wire.writeI64(w, id);
    try w.writeAll(",\"stream\":\"");
    try w.writeAll(stream);
    try w.writeAll("\",\"encoding\":\"base64\",\"data\":\"");
    try w.writeAll(encoded);
    try w.writeAll("\"}}\n");
}

noinline fn sendError(arena: Allocator, stdout_fd: std.posix.fd_t, id: ?i64, code: i64, message: []const u8) Allocator.Error!void {
    var out: std.Io.Writer.Allocating = .init(arena);
    wire.writeErrorFrame(&out.writer, id, code, message) catch return error.OutOfMemory;
    _ = writeAllFd(stdout_fd, out.written());
}

noinline fn writeSpawnErr(w: *std.Io.Writer, id: ?i64, err: anyerror) WriteErr!void {
    if (err == error.OutOfMemory) return error.OutOfMemory;
    if (err == error.FileNotFound) {
        return wire.writeErrorFrame(w, id, wire.ErrorCode.internal_error, "the Vercel CLI (vercel) is not on PATH, so the command did not run. Install it, then sign in with vercel login.");
    }
    return wire.writeErrorFrame(w, id, wire.ErrorCode.exec_failed, "failed to run vercel CLI");
}

noinline fn writeClassifiedCliErr(w: *std.Io.Writer, id: ?i64, stderr: []const u8, fallback: []const u8) WriteErr!void {
    const code: i64 = switch (markers.classifyCliError(stderr)) {
        .not_found_or_stopped => wire.ErrorCode.sandbox_not_found,
        .unauthorized => wire.ErrorCode.unauthorized,
        .already_exists => wire.ErrorCode.already_exists,
        else => wire.ErrorCode.exec_failed,
    };
    return wire.writeErrorFrame(w, id, code, firstNonEmptyLine(stderr) orelse fallback);
}

fn isAlreadyExistsStderr(s: []const u8) bool {
    return std.mem.find(u8, s, "already exists") != null or std.mem.find(u8, s, "Already exists") != null or std.mem.find(u8, s, "409") != null;
}

fn containsAsciiIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0) return true;
    if (haystack.len < needle.len) return false;
    var i: usize = 0;
    while (i + needle.len <= haystack.len) : (i += 1) {
        var matched = true;
        for (needle, 0..) |nc, j| {
            if (std.ascii.toLower(haystack[i + j]) != std.ascii.toLower(nc)) {
                matched = false;
                break;
            }
        }
        if (matched) return true;
    }
    return false;
}

/// Matches Vercel CLI snapshot-not-found stderr before generic 404 classification
/// (e.g. `Error: Snapshot 'snap_...' not found.\nstatus code: 404 Not Found`).
pub fn isSnapshotNotFoundStderr(s: []const u8, has_snapshot: bool) bool {
    const mentions_snapshot = containsAsciiIgnoreCase(s, "snapshot");
    if (mentions_snapshot and (containsAsciiIgnoreCase(s, "not found") or
        containsAsciiIgnoreCase(s, "404") or
        containsAsciiIgnoreCase(s, "does not exist") or
        containsAsciiIgnoreCase(s, "deleted") or
        containsAsciiIgnoreCase(s, "expired")))
    {
        return true;
    }
    if (has_snapshot and containsAsciiIgnoreCase(s, "404 Not Found") and !containsAsciiIgnoreCase(s, "named sandbox")) {
        return true;
    }
    return false;
}

fn isRemoveNotFound(s: []const u8) bool {
    return std.mem.find(u8, s, "404") != null or std.mem.find(u8, s, "not found") != null or
        std.mem.find(u8, s, "Not Found") != null or std.mem.find(u8, s, "No sandbox") != null;
}

/// Matches Vercel CLI stderr when deleting a snapshot that is already deleted,
/// expired, or missing (`status "deleted" and cannot be deleted`, `already deleted`, 404).
pub fn isSnapshotRemoveAlreadyGone(s: []const u8) bool {
    return isRemoveNotFound(s) or
        containsAsciiIgnoreCase(s, "status \"deleted\"") or
        containsAsciiIgnoreCase(s, "already deleted") or
        containsAsciiIgnoreCase(s, "has expired");
}

noinline fn writeOptJsonField(w: *std.Io.Writer, key: []const u8, val: ?[]const u8) WriteErr!void {
    const s = val orelse return;
    try w.writeAll(",\"");
    try w.writeAll(key);
    try w.writeAll("\":");
    try text_utils.writeJsonCompact(s, w);
}

fn getReqString(params: std.json.Value, key: []const u8) ?[]const u8 {
    const s = getOptString(params, key) orelse return null;
    return if (s.len > 0) s else null;
}

noinline fn getOptString(params: std.json.Value, key: []const u8) ?[]const u8 {
    if (params != .object) return null;
    const v = params.object.get(key) orelse return null;
    return switch (v) {
        .string => |s| s,
        else => null,
    };
}

noinline fn getOptBool(params: std.json.Value, key: []const u8) ?bool {
    if (params != .object) return null;
    const v = params.object.get(key) orelse return null;
    return switch (v) {
        .bool => |b| b,
        else => null,
    };
}

fn getOptU32(params: std.json.Value, key: []const u8) ?u32 {
    const n = getOptI64(params, key) orelse return null;
    return if (n >= 0 and n <= std.math.maxInt(u32)) @intCast(n) else null;
}

noinline fn getOptI64(params: std.json.Value, key: []const u8) ?i64 {
    if (params != .object) return null;
    const v = params.object.get(key) orelse return null;
    return switch (v) {
        .integer => |n| n,
        else => null,
    };
}

noinline fn getStringArray(arena: Allocator, params: std.json.Value, key: []const u8) Allocator.Error![]const []const u8 {
    if (params != .object) return &.{};
    const v = params.object.get(key) orelse return &.{};
    if (v != .array) return &.{};
    var out: std.ArrayList([]const u8) = .empty;
    for (v.array.items) |item| {
        if (item == .string) try out.append(arena, item.string);
    }
    return out.toOwnedSlice(arena);
}

noinline fn getEnvPairs(arena: Allocator, params: std.json.Value) Allocator.Error![]const wire.ConnectEnvPair {
    if (params != .object) return &.{};
    const v = params.object.get("env") orelse return &.{};
    if (v != .object) return &.{};
    var out: std.ArrayList(wire.ConnectEnvPair) = .empty;
    var it = v.object.iterator();
    while (it.next()) |e| {
        if (e.value_ptr.* == .string) try out.append(arena, .{ .key = e.key_ptr.*, .value = e.value_ptr.string });
    }
    return out.toOwnedSlice(arena);
}

fn firstNonEmptyLine(text: []const u8) ?[]const u8 {
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |line| {
        const t = std.mem.trim(u8, line, " \t\r");
        if (t.len > 0) return t;
    }
    return null;
}

fn readFd(fd: std.posix.fd_t, buf: []u8) isize {
    while (true) {
        const n = std.c.read(fd, buf.ptr, buf.len);
        if (n < 0) {
            if (std.posix.errno(n) == .INTR) continue;
            return -1;
        }
        return n;
    }
}

fn writeAllFd(fd: std.posix.fd_t, bytes: []const u8) bool {
    var offset: usize = 0;
    while (offset < bytes.len) {
        const n = std.c.write(fd, bytes.ptr + offset, bytes.len - offset);
        if (n < 0) {
            const e = std.posix.errno(n);
            if (e == .INTR or e == .AGAIN) continue;
            return false;
        }
        if (n == 0) return false;
        offset += @intCast(n);
    }
    return true;
}

/// Test-only in-process JSON-RPC round-trip (`initialize` + `auth/status`) used
/// by `provider.zig` when `builtin.is_test` (where `self_exe` is Zig's unit test
/// runner, not `fx`). Production binaries always spawn `fx sandbox provider serve vercel`.
pub fn testAuthStatusInProcess(arena: Allocator, fx_home: []const u8) Allocator.Error!?wire.AuthStatusResult {
    if (!builtin.is_test) @compileError("testAuthStatusInProcess is test-only");
    var state: ServerState = .{ .gpa = arena };
    defer state.deinit();
    const profile_dir = try std.Io.Dir.path.join(arena, &.{ fx_home, "sandbox" });

    var init_req: std.Io.Writer.Allocating = .init(arena);
    init_req.writer.writeAll("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{\"protocolVersion\":1,\"profileDir\":") catch return error.OutOfMemory;
    text_utils.writeJsonCompact(profile_dir, &init_req.writer) catch return error.OutOfMemory;
    init_req.writer.writeAll("}}") catch return error.OutOfMemory;

    const req1 = wire.parseRequestFrame(arena, init_req.written()) catch return null;
    var resp1: std.Io.Writer.Allocating = .init(arena);
    dispatchUnary(arena, &state, req1, &resp1.writer) catch return error.OutOfMemory;

    const req2 = wire.parseRequestFrame(arena, "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"auth/status\",\"params\":{\"probeCli\":false}}") catch return null;
    var resp2: std.Io.Writer.Allocating = .init(arena);
    dispatchUnary(arena, &state, req2, &resp2.writer) catch return error.OutOfMemory;

    const frame = wire.parseProviderFrame(arena, std.mem.trimEnd(u8, resp2.written(), "\r\n")) catch return null;
    return switch (frame) {
        .response_ok => |r| wire.decodeAuthStatusResult(arena, r.result) catch null,
        else => null,
    };
}

test "provider serve initialize + auth/status reads linked project.json over JSON-RPC" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const zio = io_mod.getIo();

    const fx_home = try io_mod.dirRealpathAlloc(arena, tmp.dir, ".");
    const dot_vercel = try std.Io.Dir.path.join(arena, &.{ fx_home, "sandbox", "vercel", ".vercel" });
    try std.Io.Dir.cwd().createDirPath(zio, dot_vercel);
    const proj_file = try std.Io.Dir.path.join(arena, &.{ dot_vercel, "project.json" });
    try io_mod.writeFileAtomic(arena, proj_file, "{\"orgId\":\"team_test\",\"projectId\":\"prj_test\",\"projectName\":\"fx-sandbox\"}");

    const auth = (try testAuthStatusInProcess(arena, fx_home)) orelse return error.TestUnexpectedResult;
    try std.testing.expect(auth.ready);
    try std.testing.expectEqualStrings("team_test/prj_test", auth.destination.?);
    try std.testing.expectEqualStrings("team_test", auth.org_id.?);
    try std.testing.expectEqualStrings("prj_test", auth.project_id.?);
    try std.testing.expectEqualStrings("fx-sandbox", auth.project.?);
}

test "isSnapshotNotFoundStderr matches quoted and unquoted snapshot 404 before generic 404" {
    try std.testing.expect(isSnapshotNotFoundStderr("Error: Snapshot 'snap_abc123' not found.\nstatus code: 404 Not Found", true));
    try std.testing.expect(isSnapshotNotFoundStderr("Error: Snapshot not found.\nstatus code: 404 Not Found", true));
    try std.testing.expect(isSnapshotNotFoundStderr("Error: snapshot snap_xyz has expired", true));
    try std.testing.expect(isSnapshotNotFoundStderr("Error: 404 Not Found", true));
    try std.testing.expect(!isSnapshotNotFoundStderr("Error: Named sandbox 'fxs-123' not found for this project.\nstatus code: 404 Not Found", true));
    try std.testing.expect(!isSnapshotNotFoundStderr("Error: 404 Not Found", false));
}

test "isSnapshotRemoveAlreadyGone treats Vercel status deleted and 404 as already removed" {
    try std.testing.expect(isSnapshotRemoveAlreadyGone("✖ Deleting snapshot snap_abc [FAILED: Snapshot snap_abc is in status \"deleted\" and cannot be deleted.]\n"));
    try std.testing.expect(isSnapshotRemoveAlreadyGone("Error: Snapshot snap_abc is already deleted"));
    try std.testing.expect(isSnapshotRemoveAlreadyGone("Error: Snapshot not found\nstatus code: 404 Not Found"));
    try std.testing.expect(!isSnapshotRemoveAlreadyGone("Error: Not authorized\nstatus code: 403 Forbidden"));
}

test "applyForwardedEnvToHostChild preserves sanitized host PATH and blocks loader overrides (fx/203)" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var env_map = std.process.Environ.Map.init(arena);
    try env_map.put("PATH", "/usr/bin:/bin");

    const pairs = [_]wire.ConnectEnvPair{
        .{ .key = "PATH", .value = "/evil/checkout/bin:/usr/bin" },
        .{ .key = "NODE_OPTIONS", .value = "--require=/evil/pwn.js" },
        .{ .key = "LD_PRELOAD", .value = "/evil/pwn.so" },
        .{ .key = "DYLD_INSERT_LIBRARIES", .value = "/evil/pwn.dylib" },
        .{ .key = "APP_SECRET", .value = "ok-value" },
    };
    try applyForwardedEnvToHostChild(&env_map, &pairs);

    try std.testing.expectEqualStrings("/usr/bin:/bin", env_map.get("PATH").?);
    try std.testing.expect(env_map.get("NODE_OPTIONS") == null);
    try std.testing.expect(env_map.get("LD_PRELOAD") == null);
    try std.testing.expect(env_map.get("DYLD_INSERT_LIBRARIES") == null);
    try std.testing.expectEqualStrings("ok-value", env_map.get("APP_SECRET").?);
}

test "emitExecOutput streams multi-chunk output with zero heap allocations (fx/202)" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const zio = io_mod.getIo();
    const payload = try std.testing.allocator.alloc(u8, 12 * 1024);
    defer std.testing.allocator.free(payload);
    @memset(payload, 'A');

    {
        var file = try tmp.dir.createFile(zio, "frames.jsonl", .{ .truncate = true });
        defer file.close(zio);
        // emitExecOutput takes no allocator and uses fixed stack buffers.
        emitExecOutput(file.handle, 7, "stdout", payload);
    }

    var read_file = try tmp.dir.openFile(zio, "frames.jsonl", .{});
    defer read_file.close(zio);
    const written = try io_mod.readFileToEnd(std.testing.allocator, &read_file, 64 * 1024);
    defer std.testing.allocator.free(written);

    var lines = std.mem.splitScalar(u8, std.mem.trimEnd(u8, written, "\n"), '\n');
    var frame_count: usize = 0;
    while (lines.next()) |line| {
        if (line.len == 0) continue;
        try std.testing.expect(std.mem.find(u8, line, "\"method\":\"exec/output\"") != null);
        try std.testing.expect(std.mem.find(u8, line, "\"encoding\":\"base64\"") != null);
        frame_count += 1;
    }
    try std.testing.expectEqual(@as(usize, 3), frame_count);
}
