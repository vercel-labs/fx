//! `fx sandbox run [--force] [--no-copy] [--root <dir>] [--cwd <dir>] [--env <NAME>]... -- <cmd>`
//!
//! Single execution path for terminals, scripts, shims, other agents, and the
//! fx shell tool (R1.4). Copies git worktrees before running (unless `--no-copy`),
//! blocks on a changed sandbox copy until `fx sandbox pull` or `--force`, and
//! keeps warm runs to 1 Vercel Sandbox CLI call.
const std = @import("std");
const builtin = @import("builtin");
const builtin_commands = @import("../../builtins/commands.zig");
const cli_flags = @import("../cli/cli_flags.zig");
const cold_blob = @import("../shared/cold_blob.zig");
const io_mod = @import("../shared/io.zig");
const text_utils = @import("../shared/text_utils.zig");
const copy_scope = @import("../runner/copy_scope.zig");
const sandbox_policy = @import("../runner/policy.zig");
const git_ops = @import("git_ops.zig");
const markers = @import("markers.zig");
const plain = @import("plain.zig");
const wire = @import("protocol_wire.zig");
const provider = @import("provider.zig");
const resolve_mod = @import("provider_resolve.zig");
const state = @import("state.zig");
const sync = @import("sync.zig");

const Allocator = std.mem.Allocator;

pub const IoCallbacks = sync.IoCallbacks;

/// Extend the 30-minute sandbox timeout when `used_ms` is older than 10 minutes
/// (leaving less than 20 minutes remaining).
const pre_run_extend_age_ms: i64 = 10 * 60 * 1000;
const used_ms_refresh_interval_ms: i64 = 60 * 1000;

pub const RunArgs = struct {
    force: bool = false,
    no_copy: bool = false,
    no_snapshot: bool = false,
    root: ?[]const u8 = null,
    cwd: ?[]const u8 = null,
    extra_env: []const []const u8 = &.{},
    command: []const u8,
};

pub const ParseError = error{
    MissingCommand,
    MissingFlagValue,
    UnknownFlag,
    InvalidEnvName,
    OutOfMemory,
};

/// Parses arguments after `fx sandbox run` through `cli_flags` against the
/// single option list in `src/builtins/commands.zig`. Allocated slices live in `arena`.
pub fn parseRunArgs(arena: Allocator, rest: []const [:0]const u8) ParseError!RunArgs {
    var sep_index: ?usize = null;
    for (rest, 0..) |arg, i| {
        if (std.mem.eql(u8, arg, "--")) {
            sep_index = i;
            break;
        }
    }
    const start = (sep_index orelse return error.MissingCommand) + 1;
    if (start >= rest.len) return error.MissingCommand;

    var force = false;
    var no_copy = false;
    var no_snapshot = false;
    var root: ?[]const u8 = null;
    var cwd: ?[]const u8 = null;
    var env_list: std.ArrayList([]const u8) = .empty;

    var parser: cli_flags.Parser = .init(builtin_commands.sandbox_options, rest[0..sep_index.?]);
    while (parser.next() catch return error.UnknownFlag) |item| switch (item) {
        .positional => return error.UnknownFlag,
        .option => |match| switch (sync.sandbox_flag_ids[match.index].?) {
            .force => force = true,
            .no_copy => no_copy = true,
            .no_snapshot => no_snapshot = true,
            .root => {
                const val = match.value orelse return error.MissingFlagValue;
                if (val.len == 0) return error.MissingFlagValue;
                root = val;
            },
            .cwd => {
                const val = match.value orelse return error.MissingFlagValue;
                if (val.len == 0) return error.MissingFlagValue;
                cwd = val;
            },
            .env => {
                const name = match.value orelse return error.MissingFlagValue;
                if (!resolve_mod.isValidEnvName(name)) return error.InvalidEnvName;
                try env_list.append(arena, name);
            },
            .to, .all, .gone, .json, .step, .choice => return error.UnknownFlag,
        },
    };

    const cmd_words = rest[start..];
    const command = try formatCommandWords(arena, cmd_words);
    if (std.mem.trim(u8, command, " \t\r\n").len == 0) return error.MissingCommand;

    return .{
        .force = force,
        .no_copy = no_copy,
        .no_snapshot = no_snapshot,
        .root = root,
        .cwd = cwd,
        .extra_env = try env_list.toOwnedSlice(arena),
        .command = command,
    };
}

/// Converts argv words after `--` into the shell command string.
/// A single word is already a shell command string (e.g. `fx sandbox run -- "echo hi; exit 7"`).
/// Multiple words are POSIX single-quoted so `fx sandbox run -- zig build test` and
/// `fx sandbox run -- echo "a b"` preserve exact argument boundaries.
fn formatCommandWords(arena: Allocator, words: []const [:0]const u8) Allocator.Error![]const u8 {
    if (words.len == 1) return try arena.dupe(u8, words[0]);
    var out: std.Io.Writer.Allocating = .init(arena);
    const w = &out.writer;
    for (words, 0..) |word, idx| {
        if (idx > 0) w.writeByte(' ') catch return error.OutOfMemory;
        writePosixSingleQuoted(w, word) catch return error.OutOfMemory;
    }
    return out.toOwnedSlice();
}

pub fn writePosixSingleQuoted(w: *std.Io.Writer, text: []const u8) !void {
    try w.writeByte('\'');
    for (text) |byte| {
        if (byte == '\'') {
            try w.writeAll("'\"'\"'");
        } else {
            try w.writeByte(byte);
        }
    }
    try w.writeByte('\'');
}

/// Self-pipe + atomic flag so SIGTERM/SIGINT wakes `poll(2)` immediately.
var g_stop_requested: std.atomic.Value(bool) = .init(false);
var g_signal_pipe_write_fd: std.atomic.Value(std.posix.fd_t) = .init(-1);

fn stopSignalHandler(_: std.posix.SIG) callconv(.c) void {
    g_stop_requested.store(true, .release);
    const fd = g_signal_pipe_write_fd.load(.acquire);
    if (fd >= 0) {
        const byte = [1]u8{'s'};
        _ = std.c.write(fd, &byte, 1);
    }
}

const SignalGuard = struct {
    pipe_fds: [2]std.posix.fd_t = .{ -1, -1 },
    prev_term: std.posix.Sigaction = undefined,
    prev_int: std.posix.Sigaction = undefined,
    installed: bool = false,

    fn install() SignalGuard {
        var guard: SignalGuard = .{};
        if (comptime builtin.target.os.tag == .wasi or builtin.is_test) return guard;
        var fds: [2]std.c.fd_t = .{ -1, -1 };
        if (std.c.pipe(&fds) != 0) return guard;
        setNonBlocking(fds[0]);
        setNonBlocking(fds[1]);
        guard.pipe_fds = fds;
        g_stop_requested.store(false, .release);
        g_signal_pipe_write_fd.store(fds[1], .release);

        const act: std.posix.Sigaction = .{
            .handler = .{ .handler = stopSignalHandler },
            .mask = std.posix.sigemptyset(),
            .flags = 0,
        };
        std.posix.sigaction(.TERM, &act, &guard.prev_term);
        std.posix.sigaction(.INT, &act, &guard.prev_int);
        guard.installed = true;
        return guard;
    }

    fn uninstall(self: *SignalGuard) void {
        if (!self.installed) return;
        std.posix.sigaction(.TERM, &self.prev_term, null);
        std.posix.sigaction(.INT, &self.prev_int, null);
        g_signal_pipe_write_fd.store(-1, .release);
        if (self.pipe_fds[0] >= 0) _ = std.c.close(self.pipe_fds[0]);
        if (self.pipe_fds[1] >= 0) _ = std.c.close(self.pipe_fds[1]);
        self.installed = false;
    }
};

fn setNonBlocking(fd: std.posix.fd_t) void {
    const flags = std.c.fcntl(fd, std.c.F.GETFL);
    if (flags < 0) return;
    const nonblock: c_int = @intCast(@as(usize, 1) << @bitOffsetOf(std.posix.O, "NONBLOCK"));
    _ = std.c.fcntl(fd, std.c.F.SETFL, flags | nonblock);
}

const ForwardSink = struct {
    callbacks: IoCallbacks,
    is_stdout: bool,

    pub fn writeAll(self: *const ForwardSink, bytes: []const u8) !void {
        if (bytes.len == 0) return;
        if (self.is_stdout) {
            try self.callbacks.write_stdout(self.callbacks.ctx, bytes);
        } else {
            try self.callbacks.write_stderr(self.callbacks.ctx, bytes);
        }
    }

    pub fn writeByte(self: *const ForwardSink, byte: u8) !void {
        const buf = [1]u8{byte};
        try self.writeAll(&buf);
    }
};

/// Executes `fx sandbox run` end-to-end and returns the process exit code.
pub fn execute(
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

    const args = parseRunArgs(arena, rest) catch |err| {
        const detail = switch (err) {
            error.MissingCommand => "missing command after --",
            error.MissingFlagValue => "flag requires a value",
            error.UnknownFlag => "unknown flag or argument before --",
            error.InvalidEnvName => "invalid or forbidden --env variable name",
            error.OutOfMemory => return error.OutOfMemory,
        };
        sync.writeErrFmt(
            arena,
            cb,
            "fx sandbox run: {s}\nusage: fx sandbox run [--force] [--no-copy] [--no-snapshot] [--root <dir>] [--cwd <dir>] [--env <NAME>]... -- <command>\n",
            .{detail},
        );
        return 2;
    };

    if (!sandbox_execution_enabled) {
        sync.writeErr(
            cb,
            "fx: sandbox execution is experimental; enable it with: fx config set experimental.sandbox_execution true\n",
        );
        return 125;
    }

    const owner_env = io_mod.getenv("FX_SANDBOX_OWNER");
    const is_agent = owner_env != null and owner_env.?.len > 0;
    const owner = state.resolveOwner(owner_env);
    const expected_dest_env = io_mod.getenv("FX_SANDBOX_EXPECTED_DESTINATION");
    const expected_dest: ?[]const u8 = if (expected_dest_env) |v| (if (v.len > 0) v else null) else null;
    // Resolve working directory and canonical root to be copied BEFORE checking
    // copy consent (`vercel-labs/fx/68`): consent must authorize the exact git
    // worktree root that will be bundled, and --cwd must stay inside --root.
    const raw_cwd = args.cwd orelse ".";
    const real_cwd = io_mod.realpathAlloc(arena, raw_cwd) catch |err| {
        sync.writeErrFmt(arena, cb, "fx: could not resolve cwd {f}: {s}\n", .{ text_utils.terminalSafe(raw_cwd), @errorName(err) });
        return 125;
    };
    const explicit_root: ?[]const u8 = if (args.root) |r|
        io_mod.realpathAlloc(arena, r) catch |err| {
            sync.writeErrFmt(arena, cb, "fx: could not resolve root {f}: {s}\n", .{ text_utils.terminalSafe(r), @errorName(err) });
            return 125;
        }
    else
        null;
    if (explicit_root) |er| {
        if (!copy_scope.covers(.{ .folders = &.{er} }, real_cwd)) {
            sync.writeErrFmt(
                arena,
                cb,
                "fx: --cwd ({f}) must be inside --root ({f}).\n",
                .{ text_utils.terminalSafe(real_cwd), text_utils.terminalSafe(er) },
            );
            return 125;
        }
    }
    const git_top = if (!args.no_copy) try git_ops.resolveGitToplevel(arena, real_cwd) else null;
    const real_root = git_top orelse (explicit_root orelse sync.findWorktreeRoot(arena, real_cwd));
    const is_plain_candidate = !args.no_copy and git_top == null and !state.isGitWorktree(real_root);

    // Load config and open provider session + readiness check BEFORE any copy (`ProviderRun.tla` NoCallWithoutLink).
    const policy = try sandbox_policy.load(alloc, fx_home, home);
    defer policy.destroy();
    if (policy.message().len > 0) {
        sync.writeErrFmt(
            arena,
            cb,
            "fx: invalid sandbox config: {f}\n",
            .{text_utils.terminalSafe(policy.message())},
        );
        return 125;
    }

    const session = switch (try sync.openProviderOrReport(alloc, arena, policy.provider(), fx_home, home, real_root, cb)) {
        .ok => |s| s,
        .exit => |code| return code,
    };
    defer session.close();

    const auth = switch (try sync.ensureProviderReady(arena, session, cb)) {
        .ok => |a| a,
        .exit => |code| return code,
    };
    if (expected_dest) |exp| {
        if (!try verifyExpectedDestination(arena, session, exp, cb)) return 125;
    }

    // Refuse system / home / /tmp roots outside git BEFORE asking for copy consent (M12).
    if (is_plain_candidate and plain.isRefusedRootResolved(arena, real_root, home, io_mod.getenv("TMPDIR"))) {
        sync.reportPlainInspectFailure(arena, cb, real_root, .refused_root);
        return 125;
    }

    var tty_asker = sync.TtyCopyAsker{ .callbacks = cb };
    const stdin_tty = if (!is_agent and !builtin.is_test)
        (std.Io.File.stdin().isTty(io_mod.getIo()) catch false)
    else
        false;
    const consent_outcome = policy.ensureCopyConsent(arena, real_root, .{
        .asker = if (stdin_tty) tty_asker.asker() else null,
        .is_subagent = false,
        .session_key = owner,
        .turn_id = 1,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Cancelled, error.TerminalHungUp => return 143,
    };
    switch (consent_outcome) {
        .allowed => {},
        .refused => |texts| {
            sync.writeErr(cb, texts.display orelse texts.model);
            sync.writeErr(cb, "\n");
            return 125;
        },
    }

    var sig_guard = SignalGuard.install();
    defer sig_guard.uninstall();

    // Build combined env var allowlist from config `env` + CLI `--env`.
    var env_names: std.ArrayList([]const u8) = .empty;
    for (policy.envNames()) |name| {
        if (resolve_mod.isValidEnvName(name)) try env_names.append(arena, name);
    }
    for (args.extra_env) |name| {
        if (resolve_mod.isValidEnvName(name)) try env_names.append(arena, name);
    }

    const grace_ms: i64 = @intCast(policy.graceMs());
    const vcpus: ?u8 = policy.vcpus();

    const host_id = state.ensureHostId(alloc, fx_home) catch |err| {
        sync.writeErrFmt(arena, cb, "fx: could not initialize sandbox host-id: {s}\n", .{@errorName(err)});
        return 125;
    };
    const base_snapshot_id = sync.resolveOwnedCreateSnapshot(arena, policy, args.no_snapshot, &host_id, auth, cb);
    const effective_root = real_root;
    const own_prefix_arr = state.hostPrefix(&host_id);
    const own_prefix: []const u8 = &own_prefix_arr;
    const key = state.computeStateKey(&host_id, owner, effective_root);
    const box_name_arr = state.computeBoxName(&host_id, key);
    const box_name: []const u8 = &box_name_arr;

    const helper_script = cold_blob.sandbox_helper.slice(0);
    const helper_sha_arr = state.helperSha12(helper_script);
    const helper_sha: []const u8 = &helper_sha_arr;
    const remote_helper_path = try arena.print("/tmp/fx-sandbox/helper-{s}.sh", .{helper_sha});

    var state_dir = state.openStateDir(fx_home, &key) catch |err| {
        sync.writeErrFmt(arena, cb, "fx: could not open sandbox state directory: {s}\n", .{@errorName(err)});
        return 125;
    };
    defer state_dir.close();

    // Acquire shared lock BEFORE inspecting the Mac git worktree so a concurrent
    // `fx sandbox pull` (exclusive lock) finishes before we compute the Mac tree.
    var lock = state.StateLock.acquire(&state_dir, false) catch |err| {
        sync.writeErrFmt(arena, cb, "fx: could not acquire sandbox lock: {s}\n", .{@errorName(err)});
        return 125;
    };
    defer lock.release();

    if (g_stop_requested.load(.acquire)) return 143;

    // Re-verify the pinned destination inside the state lock so a concurrent
    // relink while waiting for the lock cannot divert this launch (`vercel-labs/fx/212`).
    if (expected_dest) |exp| {
        if (!try verifyExpectedDestination(arena, session, exp, cb)) return 125;
    }
    // For the built-in Vercel backend, snapshot the verified `.vercel/project.json`
    // into an immutable per-launch directory inside `state_dir` so a concurrent
    // relink after the lock check cannot divert uploads or commands (`vercel-labs/fx/216`).
    var pinned_snap: provider.Session.PinnedSnapshot = .{};
    defer pinned_snap.deinit();
    if (expected_dest != null or is_agent) {
        switch (try session.pinDestinationSnapshot(arena, &state_dir, expected_dest)) {
            .ok => |snap| pinned_snap = snap,
            .mismatch => |actual| {
                sync.writeErrFmt(
                    arena,
                    cb,
                    "fx: sandbox destination changed after approval (expected {f}, found {f}); re-run to approve the new project.\n",
                    .{ text_utils.terminalSafe(expected_dest.?), text_utils.terminalSafe(actual) },
                );
                return 125;
            },
            .failed => |msg| {
                sync.writeErr(cb, msg);
                if (msg.len == 0 or msg[msg.len - 1] != '\n') sync.writeErr(cb, "\n");
                return 125;
            },
        }
    }

    const include_specs = if (!args.no_copy) try policy.includeFor(arena, effective_root) else &.{};
    var wt_opt: ?git_ops.WorktreeInfo = null;
    var plain_opt: ?plain.PlainSnapshot = null;
    if (!args.no_copy) {
        if (is_plain_candidate) {
            const plain_res = try plain.inspectPlainDir(alloc, arena, effective_root, home, include_specs, &state_dir);
            switch (plain_res) {
                .ok => |snap| plain_opt = snap,
                else => {
                    sync.reportPlainInspectFailure(arena, cb, effective_root, plain_res);
                    return 125;
                },
            }
        } else {
            const wt_res = try git_ops.inspectWorktree(arena, real_cwd, include_specs);
            switch (wt_res) {
                .ok => |info| {
                    if (!std.mem.eql(u8, info.top, effective_root)) {
                        sync.writeErrFmt(
                            arena,
                            cb,
                            "fx: resolved git worktree root ({f}) does not match consented root ({f}); refusing to copy.\n",
                            .{ text_utils.terminalSafe(info.top), text_utils.terminalSafe(effective_root) },
                        );
                        return 125;
                    }
                    wt_opt = info;
                },
                .not_git => {
                    sync.writeErrFmt(
                        arena,
                        cb,
                        "fx: {f} has a broken or unreadable .git entry, so fx did not fall back to a plain copy.\n",
                        .{text_utils.terminalSafe(effective_root)},
                    );
                    return 125;
                },
                else => {
                    sync.reportGitInspectFailure(arena, cb, effective_root, wt_res, null);
                    return 125;
                },
            }
        }
    }
    const copy_root = if (wt_opt) |wt| wt.top else if (plain_opt) |ps| ps.root else effective_root;

    var existing_box = try state.readBoxRecord(arena, &state_dir);
    var expected_gen: u64 = 0;
    var needs_copy = false;
    if (wt_opt) |wt| {
        if (args.force) {
            needs_copy = true;
        } else if (try state.readCopiedRecord(arena, &state_dir)) |copied| {
            if (std.mem.eql(u8, copied.sha, wt.head_sha) and
                std.mem.eql(u8, copied.tree, wt.tree_oid) and
                std.mem.eql(u8, copied.includes_hash, &wt.includes_hash))
            {
                expected_gen = copied.generation;
            } else {
                needs_copy = true;
            }
        } else {
            needs_copy = true;
        }
    } else if (plain_opt) |ps| {
        if (args.force) {
            needs_copy = true;
        } else if (try plain.readSentRecord(arena, &state_dir)) |sent| {
            if (std.mem.eql(u8, &sent.digest, &ps.digest)) {
                expected_gen = sent.generation;
            } else {
                needs_copy = true;
            }
        } else {
            needs_copy = true;
        }
    }

    const needs_create = existing_box == null;
    const needs_helper = if (existing_box) |b| !std.mem.eql(u8, b.helper_sha, helper_sha) else true;

    if (needs_create or needs_helper or needs_copy) {
        try lock.switchMode(true);
        if (g_stop_requested.load(.acquire)) return 143;

        // Re-read box and Mac worktree/folder after taking exclusive lock in case a sibling
        // `pull` or `copy` completed while we waited to upgrade the lock.
        existing_box = try state.readBoxRecord(arena, &state_dir);
        if (!args.no_copy) {
            if (is_plain_candidate) {
                const fresh_plain = try plain.inspectPlainDir(alloc, arena, effective_root, home, include_specs, &state_dir);
                switch (fresh_plain) {
                    .ok => |snap| plain_opt = snap,
                    else => {
                        sync.reportPlainInspectFailure(arena, cb, effective_root, fresh_plain);
                        return 125;
                    },
                }
            } else {
                const fresh_wt = try git_ops.inspectWorktree(arena, real_cwd, include_specs);
                switch (fresh_wt) {
                    .ok => |info| {
                        if (!std.mem.eql(u8, info.top, effective_root)) {
                            sync.writeErrFmt(
                                arena,
                                cb,
                                "fx: resolved git worktree root ({f}) does not match consented root ({f}); refusing to copy.\n",
                                .{ text_utils.terminalSafe(info.top), text_utils.terminalSafe(effective_root) },
                            );
                            return 125;
                        }
                        wt_opt = info;
                    },
                    .not_git => {
                        sync.writeErrFmt(
                            arena,
                            cb,
                            "fx: {f} has a broken or unreadable .git entry, so fx did not fall back to a plain copy.\n",
                            .{text_utils.terminalSafe(effective_root)},
                        );
                        return 125;
                    },
                    else => {
                        sync.reportGitInspectFailure(arena, cb, effective_root, fresh_wt, null);
                        return 125;
                    },
                }
            }
        }
        if (existing_box == null) {
            switch (try sync.prepareFreshBox(alloc, arena, session, fx_home, own_prefix, &state_dir, box_name, owner, copy_root, base_snapshot_id, vcpus, helper_script, helper_sha, remote_helper_path, cb)) {
                .ok => {},
                .failed => return if (g_stop_requested.load(.acquire)) 143 else 125,
                .protocol_failed => return 255,
            }
            existing_box = try state.readBoxRecord(arena, &state_dir);
        } else if (!std.mem.eql(u8, existing_box.?.helper_sha, helper_sha)) {
            switch (try sync.uploadHelper(arena, session, box_name, helper_script, remote_helper_path, cb)) {
                .ok => {},
                .failed => return if (g_stop_requested.load(.acquire)) 143 else 125,
                .protocol_failed => return 255,
            }
            var updated = existing_box.?;
            updated.helper_sha = helper_sha;
            updated.used_ms = io_mod.milliTimestamp();
            // Refreshing box.json metadata is best-effort; helper is already uploaded on the sandbox.
            state.writeBoxRecord(alloc, &state_dir, updated) catch {};
            existing_box = updated;
        }

        if (wt_opt) |wt| {
            // Re-check copied.json under exclusive lock (unless --force) so concurrent siblings share one copy.
            var still_needs_copy = args.force;
            if (!still_needs_copy) {
                if (try state.readCopiedRecord(arena, &state_dir)) |copied| {
                    if (std.mem.eql(u8, copied.sha, wt.head_sha) and
                        std.mem.eql(u8, copied.tree, wt.tree_oid) and
                        std.mem.eql(u8, copied.includes_hash, &wt.includes_hash))
                    {
                        expected_gen = copied.generation;
                    } else {
                        still_needs_copy = true;
                    }
                } else {
                    still_needs_copy = true;
                }
            }
            if (still_needs_copy) {
                if (g_stop_requested.load(.acquire)) return 143;
                const copy_ok = try copyWithRecreateRetry(
                    alloc,
                    arena,
                    session,
                    fx_home,
                    own_prefix,
                    &state_dir,
                    box_name,
                    owner,
                    copy_root,
                    base_snapshot_id,
                    vcpus,
                    helper_script,
                    helper_sha,
                    remote_helper_path,
                    home,
                    wt,
                    args.force,
                    cb,
                );
                switch (copy_ok) {
                    .copied => |gen| {
                        expected_gen = gen;
                        existing_box = try state.readBoxRecord(arena, &state_dir);
                    },
                    .failed => return if (g_stop_requested.load(.acquire)) 143 else 125,
                    .protocol_failed => return 255,
                }
            }
        } else if (plain_opt) |ps| {
            var still_needs_copy = args.force;
            if (!still_needs_copy) {
                if (try plain.readSentRecord(arena, &state_dir)) |sent| {
                    if (std.mem.eql(u8, &sent.digest, &ps.digest)) {
                        expected_gen = sent.generation;
                    } else {
                        still_needs_copy = true;
                    }
                } else {
                    still_needs_copy = true;
                }
            }
            if (still_needs_copy) {
                if (g_stop_requested.load(.acquire)) return 143;
                const copy_ok = try copyPlainWithRecreateRetry(
                    alloc,
                    arena,
                    session,
                    fx_home,
                    own_prefix,
                    &state_dir,
                    box_name,
                    owner,
                    copy_root,
                    base_snapshot_id,
                    vcpus,
                    helper_script,
                    helper_sha,
                    remote_helper_path,
                    ps,
                    args.force,
                    cb,
                );
                switch (copy_ok) {
                    .copied => |gen| {
                        expected_gen = gen;
                        existing_box = try state.readBoxRecord(arena, &state_dir);
                    },
                    .failed => return if (g_stop_requested.load(.acquire)) 143 else 125,
                    .protocol_failed => return 255,
                }
            }
        }
        try lock.switchMode(false);
    }

    if (g_stop_requested.load(.acquire)) return 143;

    // Extend before run only when less than ~20 minutes remain on the 30-minute timeout.
    const now_ms = io_mod.milliTimestamp();
    if (existing_box) |b| {
        if (now_ms - b.used_ms >= pre_run_extend_age_ms) {
            sync.extendSandboxBestEffort(arena, session, box_name);
        }
    }

    // Attempt warm exec; if sandbox expired/stopped, helper disappeared, or copy
    // was missing/stale BEFORE start marker, recover once and retry (never after start marker, R3.3).
    var retried = false;
    while (true) {
        if (g_stop_requested.load(.acquire)) return 143;

        const nonce_arr = state.generateNonce();
        const nonce: []const u8 = &nonce_arr;
        const exec_res = try runSingleExec(
            alloc,
            arena,
            session,
            .{
                .box_name = box_name,
                .env_names = env_names.items,
                .helper_path = remote_helper_path,
                .nonce = nonce,
                .expected_gen = expected_gen,
                .top = copy_root,
                .remote_cwd = real_cwd,
                .want_sha = if (wt_opt) |wt| wt.head_sha else "-",
                .want_tree = if (wt_opt) |wt| wt.tree_oid else "-",
                .no_copy = args.no_copy,
                .command = args.command,
            },
            if (plain_opt) |ps| &ps.digest else null,
            grace_ms,
            sig_guard.pipe_fds[0],
            cb,
        );

        switch (exec_res) {
            .exited => |done| {
                if (done.changed) {
                    sync.writeErr(
                        cb,
                        "fx: the command changed files in the sandbox copy; see them with fx sandbox diff, and take them with fx sandbox pull.\n",
                    );
                }
                const done_ms = io_mod.milliTimestamp();
                if (existing_box) |b| {
                    if (done_ms - b.used_ms >= used_ms_refresh_interval_ms) {
                        var updated = b;
                        updated.used_ms = done_ms;
                        // Refreshing used_ms is best-effort; a missed write only triggers an extra extend later.
                        state.writeBoxRecord(alloc, &state_dir, updated) catch {};
                    }
                }
                return done.code;
            },
            .stopped => return 143,
            .protocol_error => |msg| {
                sync.writeErrFmt(arena, cb, "fx: {f}\n", .{text_utils.terminalSafe(msg)});
                return 255;
            },
            .unknown => |reason| {
                switch (reason) {
                    .stream_lost => sync.writeErr(
                        cb,
                        "fx: the connection to the sandbox ended before the command did, so its exit code is unknown. fx stopped what was left of it.\n",
                    ),
                    .kill_failed => sync.writeErr(
                        cb,
                        "fx: fx could not stop the command in the sandbox; it may run there until the sandbox ends (at most 60 minutes).\n",
                    ),
                }
                return 255;
            },
            .not_run => |info| {
                if (info.reason == .dirty) {
                    if (plain_opt != null) {
                        sync.reportPlainDirtyBlock(arena, cb, info.dirty_lines, info.dirty_total);
                    } else {
                        state.forgetCopiedRecord(&state_dir);
                        sync.reportDirtyBlock(arena, cb, info.dirty_lines, info.dirty_total);
                    }
                    return 125;
                }
                if (info.reason == .busy) {
                    sync.writeErr(
                        cb,
                        "fx: a command from an earlier run still runs in the sandbox, so fx did not copy over it. Wait for it, or remove the sandbox with fx sandbox remove.\n",
                    );
                    return 125;
                }

                const can_recover = !retried and (info.cli_kind == .not_found_or_stopped or
                    info.cli_kind == .helper_missing or
                    ((info.reason == .needs_copy or info.reason == .stale) and (wt_opt != null or plain_opt != null)));
                if (can_recover) {
                    retried = true;
                    try lock.switchMode(true);
                    if (g_stop_requested.load(.acquire)) return 143;
                    if (info.cli_kind == .not_found_or_stopped) {
                        sync.removeSandboxBestEffort(arena, session, box_name);
                        switch (try sync.prepareFreshBox(alloc, arena, session, fx_home, own_prefix, &state_dir, box_name, owner, effective_root, base_snapshot_id, vcpus, helper_script, helper_sha, remote_helper_path, cb)) {
                            .ok => {},
                            .failed => return if (g_stop_requested.load(.acquire)) 143 else 125,
                            .protocol_failed => return 255,
                        }
                    } else if (info.cli_kind == .helper_missing) {
                        switch (try sync.uploadHelper(arena, session, box_name, helper_script, remote_helper_path, cb)) {
                            .ok => {},
                            .failed => return if (g_stop_requested.load(.acquire)) 143 else 125,
                            .protocol_failed => return 255,
                        }
                    }
                    if (wt_opt) |wt| {
                        state.forgetCopiedRecord(&state_dir);
                        const copy_ok = try copyWithRecreateRetry(
                            alloc,
                            arena,
                            session,
                            fx_home,
                            own_prefix,
                            &state_dir,
                            box_name,
                            owner,
                            effective_root,
                            base_snapshot_id,
                            vcpus,
                            helper_script,
                            helper_sha,
                            remote_helper_path,
                            home,
                            wt,
                            args.force,
                            cb,
                        );
                        switch (copy_ok) {
                            .copied => |gen| expected_gen = gen,
                            .failed => return if (g_stop_requested.load(.acquire)) 143 else 125,
                            .protocol_failed => return 255,
                        }
                    } else if (plain_opt) |ps| {
                        plain.forgetSentRecord(&state_dir);
                        const copy_ok = try copyPlainWithRecreateRetry(
                            alloc,
                            arena,
                            session,
                            fx_home,
                            own_prefix,
                            &state_dir,
                            box_name,
                            owner,
                            effective_root,
                            base_snapshot_id,
                            vcpus,
                            helper_script,
                            helper_sha,
                            remote_helper_path,
                            ps,
                            args.force,
                            cb,
                        );
                        switch (copy_ok) {
                            .copied => |gen| expected_gen = gen,
                            .failed => return if (g_stop_requested.load(.acquire)) 143 else 125,
                            .protocol_failed => return 255,
                        }
                    }
                    existing_box = try state.readBoxRecord(arena, &state_dir);
                    try lock.switchMode(false);
                    continue;
                }
                reportNotRun(arena, session.name(), cb, info);
                return 125;
            },
        }
    }
}

const CopyRetryResult = union(enum) {
    copied: u64,
    failed,
    protocol_failed,
};

fn copyWithRecreateRetry(
    alloc: Allocator,
    arena: Allocator,
    session: *provider.Session,
    fx_home: []const u8,
    own_prefix: []const u8,
    state_dir: *io_mod.VerifiedDir,
    box_name: []const u8,
    owner: []const u8,
    effective_root: []const u8,
    snapshot_id: ?[]const u8,
    vcpus: ?u8,
    helper_script: []const u8,
    helper_sha: []const u8,
    remote_helper_path: []const u8,
    home: []const u8,
    wt: git_ops.WorktreeInfo,
    force: bool,
    cb: IoCallbacks,
) !CopyRetryResult {
    var retried = false;
    while (true) {
        if (g_stop_requested.load(.acquire)) return .failed;
        const res = try sync.copyWorktree(alloc, arena, session, state_dir, box_name, remote_helper_path, home, wt, force, cb);
        switch (res) {
            .copied => |gen| return .{ .copied = gen },
            .dirty, .busy, .failed => return .failed,
            .protocol_failed => return .protocol_failed,
            .not_found_or_stopped => {
                if (retried) {
                    sync.writeErr(cb, "fx: sandbox is not available, so the command did not run.\n");
                    return .failed;
                }
                retried = true;
                sync.removeSandboxBestEffort(arena, session, box_name);
                switch (try sync.prepareFreshBox(alloc, arena, session, fx_home, own_prefix, state_dir, box_name, owner, effective_root, snapshot_id, vcpus, helper_script, helper_sha, remote_helper_path, cb)) {
                    .ok => {},
                    .failed => return .failed,
                    .protocol_failed => return .protocol_failed,
                }
                continue;
            },
            .helper_missing => {
                if (retried) {
                    sync.writeErr(cb, "fx: sandbox helper is missing, so the command did not run.\n");
                    return .failed;
                }
                retried = true;
                switch (try sync.uploadHelper(arena, session, box_name, helper_script, remote_helper_path, cb)) {
                    .ok => {},
                    .failed => return .failed,
                    .protocol_failed => return .protocol_failed,
                }
                continue;
            },
        }
    }
}

fn copyPlainWithRecreateRetry(
    alloc: Allocator,
    arena: Allocator,
    session: *provider.Session,
    fx_home: []const u8,
    own_prefix: []const u8,
    state_dir: *io_mod.VerifiedDir,
    box_name: []const u8,
    owner: []const u8,
    effective_root: []const u8,
    snapshot_id: ?[]const u8,
    vcpus: ?u8,
    helper_script: []const u8,
    helper_sha: []const u8,
    remote_helper_path: []const u8,
    snapshot: plain.PlainSnapshot,
    force: bool,
    cb: IoCallbacks,
) !CopyRetryResult {
    var retried = false;
    while (true) {
        if (g_stop_requested.load(.acquire)) return .failed;
        const res = try sync.copyPlainDir(alloc, arena, session, state_dir, box_name, remote_helper_path, snapshot, force, cb);
        switch (res) {
            .copied => |gen| return .{ .copied = gen },
            .dirty, .busy, .failed => return .failed,
            .protocol_failed => return .protocol_failed,
            .not_found_or_stopped => {
                if (retried) {
                    sync.writeErr(cb, "fx: sandbox is not available, so the command did not run.\n");
                    return .failed;
                }
                retried = true;
                sync.removeSandboxBestEffort(arena, session, box_name);
                switch (try sync.prepareFreshBox(alloc, arena, session, fx_home, own_prefix, state_dir, box_name, owner, effective_root, snapshot_id, vcpus, helper_script, helper_sha, remote_helper_path, cb)) {
                    .ok => {},
                    .failed => return .failed,
                    .protocol_failed => return .protocol_failed,
                }
                continue;
            },
            .helper_missing => {
                if (retried) {
                    sync.writeErr(cb, "fx: sandbox helper is missing, so the command did not run.\n");
                    return .failed;
                }
                retried = true;
                switch (try sync.uploadHelper(arena, session, box_name, helper_script, remote_helper_path, cb)) {
                    .ok => {},
                    .failed => return .failed,
                    .protocol_failed => return .protocol_failed,
                }
                continue;
            },
        }
    }
}

const NotRunInfo = struct {
    reason: markers.NotRunReason,
    cli_kind: markers.CliErrorKind,
    detail: []const u8,
    vercel_missing: bool = false,
    dirty_lines: []const []const u8 = &.{},
    dirty_total: usize = 0,
};

const ExecDone = struct {
    code: u8,
    changed: bool,
};

const ExecResult = union(enum) {
    exited: ExecDone,
    stopped,
    protocol_error: []const u8,
    unknown: markers.UnknownReason,
    not_run: NotRunInfo,
};

const HelperRunParams = struct {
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

fn reportNotRun(arena: Allocator, provider_name: []const u8, cb: IoCallbacks, info: NotRunInfo) void {
    if (info.vercel_missing) {
        sync.writeErr(
            cb,
            "fx: the Vercel CLI (vercel) is not on PATH, so the command did not run. Install it, then sign in with vercel login.\n",
        );
        return;
    }
    if (info.reason == .stale) {
        sync.writeErr(
            cb,
            "fx: the sandbox copy changed while this run waited, so the command did not run. Run it again.\n",
        );
        return;
    }
    if (info.detail.len > 0) {
        sync.writeErrFmt(
            arena,
            cb,
            "fx: sandbox exec failed, so the command did not run: {f}\n",
            .{text_utils.terminalSafe(info.detail)},
        );
    } else {
        sync.writeErr(cb, "fx: sandbox exec failed, so the command did not run.\n");
    }
    if (info.cli_kind == .unauthorized) {
        sync.writeErrFmt(
            arena,
            cb,
            "fx: sign in to {f}, or configure its team and project.\n",
            .{text_utils.terminalSafe(provider_name)},
        );
    }
}

fn runSingleExec(
    alloc: Allocator,
    arena: Allocator,
    session: *provider.Session,
    params: HelperRunParams,
    plain_digest: ?[]const u8,
    grace_ms: i64,
    signal_pipe_r: std.posix.fd_t,
    cb: IoCallbacks,
) !ExecResult {
    const gen_str = try arena.print("{d}", .{params.expected_gen});
    var remote_argv: std.ArrayList([]const u8) = .empty;
    if (plain_digest) |digest| {
        try remote_argv.appendSlice(arena, &.{
            "setsid",
            "sh",
            params.helper_path,
            "run-plain",
            params.nonce,
            gen_str,
            params.top,
            params.remote_cwd,
            digest,
            params.command,
        });
    } else {
        try remote_argv.appendSlice(arena, &.{
            "setsid",
            "sh",
            params.helper_path,
            "run",
            params.nonce,
            gen_str,
            params.top,
            params.remote_cwd,
            params.want_sha,
            params.want_tree,
            if (params.no_copy) "1" else "0",
            params.command,
        });
    }

    const StreamCtx = struct {
        alloc: Allocator,
        filter: markers.StreamFilter,
        stdout_sink: ForwardSink,
        stderr_sink: ForwardSink,

        fn onOut(raw: ?*anyopaque, data: []const u8) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            try self.stdout_sink.writeAll(data);
        }

        fn onErr(raw: ?*anyopaque, data: []const u8) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            try self.filter.feed(self.alloc, data, &self.stderr_sink);
        }
    };

    var sctx: StreamCtx = .{
        .alloc = alloc,
        .filter = markers.StreamFilter.init(params.nonce),
        .stdout_sink = .{ .callbacks = cb, .is_stdout = true },
        .stderr_sink = .{ .callbacks = cb, .is_stdout = false },
    };
    defer sctx.filter.deinit(alloc);

    const stream_res = try session.execStream(arena, .{
        .sandbox = params.box_name,
        .argv = remote_argv.items,
        .env_names = params.env_names,
        .grace_ms = grace_ms,
        .signal_pipe_r = if (signal_pipe_r >= 0) signal_pipe_r else null,
        .stop_flag = &g_stop_requested,
        .enable_heartbeat = true,
    }, .{
        .ctx = &sctx,
        .on_stdout = StreamCtx.onOut,
        .on_stderr = StreamCtx.onErr,
    });

    try sctx.filter.finish(alloc, &sctx.stderr_sink);

    var stop_requested = g_stop_requested.load(.acquire);
    var kill_succeeded = false;

    switch (stream_res) {
        .exited => {
            if (!stop_requested and sctx.filter.saw_start and !sctx.filter.saw_exit) {
                const kill_timeout_ms = @max(@as(i64, 1500), grace_ms - 1000);
                _ = try session.execCaptured(
                    arena,
                    params.box_name,
                    &.{ "sh", params.helper_path, "kill", params.nonce },
                    kill_timeout_ms,
                    4096,
                    4096,
                );
            }
        },
        .stopped => |st| {
            stop_requested = true;
            kill_succeeded = st.kill_confirmed;
        },
        .err => |ce| {
            if (ce.isProtocolOrCrash()) {
                return .{ .protocol_error = try ce.formatForUser(arena, session.name()) };
            }
            if (ce == .rpc and (std.mem.eql(u8, ce.rpc.message, "cli_missing") or
                std.mem.find(u8, ce.rpc.message, "Vercel CLI (vercel) is not on PATH") != null))
            {
                return .{ .not_run = .{
                    .reason = .cli_failed,
                    .cli_kind = .other,
                    .detail = "",
                    .vercel_missing = true,
                } };
            }
            const cli_kind: markers.CliErrorKind = switch (ce) {
                .rpc => |re| switch (re.code) {
                    wire.ErrorCode.sandbox_not_found, wire.ErrorCode.sandbox_stopped => .not_found_or_stopped,
                    wire.ErrorCode.unauthorized => .unauthorized,
                    else => .other,
                },
                else => .other,
            };
            return .{ .not_run = .{
                .reason = .cli_failed,
                .cli_kind = cli_kind,
                .detail = try ce.formatForUser(arena, session.name()),
            } };
        },
    }

    const outcome = markers.resolveOutcome(.{
        .exec_sent = true,
        .stop_requested = stop_requested,
        .kill_succeeded = kill_succeeded,
        .saw_start = sctx.filter.saw_start,
        .saw_exit = sctx.filter.saw_exit,
        .exit_code = sctx.filter.exit_code,
        .saw_cancelled = sctx.filter.saw_cancelled,
        .saw_stale = sctx.filter.saw_stale,
        .saw_dirty = sctx.filter.saw_dirty,
        .saw_need_copy = sctx.filter.saw_need_copy,
        .saw_busy = sctx.filter.saw_busy,
    });

    switch (outcome) {
        .exited => |code| return .{ .exited = .{ .code = code, .changed = sctx.filter.saw_changed } },
        .stopped => return .stopped,
        .unknown => |reason| return .{ .unknown = reason },
        .not_run => |reason| {
            var dirty_copy: std.ArrayList([]const u8) = .empty;
            for (sctx.filter.dirty_lines.items) |line| {
                try dirty_copy.append(arena, try arena.dupe(u8, line));
            }
            return .{ .not_run = .{
                .reason = reason,
                .cli_kind = sctx.filter.cli_error_kind,
                .detail = try arena.dupe(u8, sctx.filter.firstCliError()),
                .dirty_lines = try dirty_copy.toOwnedSlice(arena),
                .dirty_total = sctx.filter.dirty_total,
            } };
        },
    }
}

fn verifyExpectedDestination(
    arena: Allocator,
    session: *provider.Session,
    expected: []const u8,
    cb: IoCallbacks,
) Allocator.Error!bool {
    const auth = switch (try session.authStatus(arena, false)) {
        .ok => |a| a,
        .err => |ce| {
            const msg = try ce.formatForUser(arena, session.name());
            sync.writeErr(cb, msg);
            sync.writeErr(cb, "\n");
            return false;
        },
    };
    const actual: []const u8 = if (auth.destination) |d| blk: {
        if (d.len > 0) {
            if (std.mem.eql(u8, session.name(), "vercel")) break :blk d;
            break :blk try arena.print("{s}:{s}", .{ session.name(), d });
        }
        break :blk if (std.mem.eql(u8, session.name(), "vercel")) "" else session.name();
    } else if (std.mem.eql(u8, session.name(), "vercel")) "" else session.name();
    if (!std.mem.eql(u8, expected, actual)) {
        sync.writeErrFmt(
            arena,
            cb,
            "fx: sandbox destination changed after approval (expected {f}, found {f}); re-run to approve the new project.\n",
            .{ text_utils.terminalSafe(expected), text_utils.terminalSafe(actual) },
        );
        return false;
    }
    return true;
}

test "parseRunArgs handles flags, --env validation, and command formatting" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const parsed = try parseRunArgs(arena, &.{
        "--force",
        "--no-copy",
        "--root",
        "/Users/example/repo",
        "--cwd=/Users/example/repo/sub",
        "--env",
        "FOO_BAR",
        "--",
        "zig",
        "build",
        "test",
    });
    try std.testing.expect(parsed.force);
    try std.testing.expect(parsed.no_copy);
    try std.testing.expectEqualStrings("/Users/example/repo", parsed.root.?);
    try std.testing.expectEqualStrings("/Users/example/repo/sub", parsed.cwd.?);
    try std.testing.expectEqual(@as(usize, 1), parsed.extra_env.len);
    try std.testing.expectEqualStrings("FOO_BAR", parsed.extra_env[0]);
    try std.testing.expectEqualStrings("'zig' 'build' 'test'", parsed.command);

    const single = try parseRunArgs(arena, &.{ "--", "echo hi; exit 7" });
    try std.testing.expectEqualStrings("echo hi; exit 7", single.command);

    try std.testing.expectError(error.MissingCommand, parseRunArgs(arena, &.{}));
    try std.testing.expectError(error.MissingCommand, parseRunArgs(arena, &.{"--"}));
    try std.testing.expectError(error.UnknownFlag, parseRunArgs(arena, &.{ "--bogus", "--", "true" }));
    try std.testing.expectError(error.UnknownFlag, parseRunArgs(arena, &.{ "--to", "/tmp", "--", "true" }));
    try std.testing.expectError(error.InvalidEnvName, parseRunArgs(arena, &.{ "--env", "VERCEL_TOKEN", "--", "true" }));
    try std.testing.expectError(error.InvalidEnvName, parseRunArgs(arena, &.{ "--env", "FOO=bar", "--", "true" }));
}
