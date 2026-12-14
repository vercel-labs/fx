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
const process_group = @import("../shared/process_group.zig");
const text_utils = @import("../shared/text_utils.zig");
const copy_scope = @import("../runner/copy_scope.zig");
const sandbox_policy = @import("../runner/policy.zig");
const git_ops = @import("git_ops.zig");
const link = @import("link.zig");
const markers = @import("markers.zig");
const plain = @import("plain.zig");
const state = @import("state.zig");
const sync = @import("sync.zig");
const vercel = @import("vercel.zig");

const Allocator = std.mem.Allocator;

pub const IoCallbacks = sync.IoCallbacks;

/// Extend the 30-minute sandbox timeout when `used_ms` is older than 10 minutes
/// (leaving less than 20 minutes remaining) or every 5 minutes during a run.
const pre_run_extend_age_ms: i64 = 10 * 60 * 1000;
const heartbeat_extend_interval_ms: i64 = 5 * 60 * 1000;
const used_ms_refresh_interval_ms: i64 = 60 * 1000;

pub const RunArgs = struct {
    force: bool = false,
    no_copy: bool = false,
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
    var root: ?[]const u8 = null;
    var cwd: ?[]const u8 = null;
    var env_list: std.ArrayList([]const u8) = .empty;

    var parser: cli_flags.Parser = .init(builtin_commands.sandbox_options, rest[0..sep_index.?]);
    while (parser.next() catch return error.UnknownFlag) |item| switch (item) {
        .positional => return error.UnknownFlag,
        .option => |match| switch (sync.sandbox_flag_ids[match.index].?) {
            .force => force = true,
            .no_copy => no_copy = true,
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
                if (!vercel.isValidEnvName(name)) return error.InvalidEnvName;
                try env_list.append(arena, name);
            },
            .to, .all, .gone, .json => return error.UnknownFlag,
        },
    };

    const cmd_words = rest[start..];
    const command = try formatCommandWords(arena, cmd_words);
    if (std.mem.trim(u8, command, " \t\r\n").len == 0) return error.MissingCommand;

    return .{
        .force = force,
        .no_copy = no_copy,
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

    // Always delete any leftover `.env.local` on every `fx sandbox` command.
    link.deleteEnvLocal(fx_home);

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
            "fx sandbox run: {s}\nusage: fx sandbox run [--force] [--no-copy] [--root <dir>] [--cwd <dir>] [--env <NAME>]... -- <command>\n",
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

    // Link check BEFORE any sandbox CLI call (`ProviderRun.tla` NoCallWithoutLink).
    const initial_link = (try link.readLink(arena, fx_home)) orelse {
        const msg = if (is_agent)
            try link.unlinkedAgentMessage(arena, fx_home)
        else
            try link.unlinkedTerminalMessage(arena, fx_home);
        sync.writeErr(cb, msg);
        if (msg.len == 0 or msg[msg.len - 1] != '\n') sync.writeErr(cb, "\n");
        return 125;
    };
    if (expected_dest) |exp| {
        const actual = try arena.print("{s}/{s}", .{ initial_link.org_id, initial_link.project_id });
        if (!std.mem.eql(u8, exp, actual)) {
            sync.writeErrFmt(
                arena,
                cb,
                "fx: sandbox destination changed after approval (expected {f}, found {f}); re-run to approve the new project.\n",
                .{ text_utils.terminalSafe(exp), text_utils.terminalSafe(actual) },
            );
            return 125;
        }
    }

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
    const forbid_guard = vercel.forbidRoot(real_root);
    defer forbid_guard.deinit();
    const is_plain_candidate = !args.no_copy and git_top == null and !state.isGitWorktree(real_root);

    // Refuse system / home / /tmp roots outside git BEFORE asking for copy consent (M12).
    if (is_plain_candidate and plain.isRefusedRootResolved(arena, real_root, home, io_mod.getenv("TMPDIR"))) {
        sync.reportPlainInspectFailure(arena, cb, real_root, .refused_root);
        return 125;
    }

    // Reuse PR 2's `copy` consent check on the exact root that will be copied (R1.4).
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
        if (vercel.isValidEnvName(name)) try env_names.append(arena, name);
    }
    for (args.extra_env) |name| {
        if (vercel.isValidEnvName(name)) try env_names.append(arena, name);
    }

    const grace_ms: i64 = @intCast(policy.graceMs());
    const vcpus: ?u8 = policy.vcpus();

    const host_id = state.ensureHostId(alloc, fx_home) catch |err| {
        sync.writeErrFmt(arena, cb, "fx: could not initialize sandbox host-id: {s}\n", .{@errorName(err)});
        return 125;
    };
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

    // Re-read the link inside the state lock and snapshot it into an immutable
    // per-launch directory so a concurrent relink cannot divert this launch
    // to another team/project (`vercel-labs/fx/212`).
    const locked_link = (try link.readLink(arena, fx_home)) orelse {
        const msg = if (is_agent)
            try link.unlinkedAgentMessage(arena, fx_home)
        else
            try link.unlinkedTerminalMessage(arena, fx_home);
        sync.writeErr(cb, msg);
        if (msg.len == 0 or msg[msg.len - 1] != '\n') sync.writeErr(cb, "\n");
        return 125;
    };
    if (expected_dest) |exp| {
        const actual = try arena.print("{s}/{s}", .{ locked_link.org_id, locked_link.project_id });
        if (!std.mem.eql(u8, exp, actual)) {
            sync.writeErrFmt(
                arena,
                cb,
                "fx: sandbox destination changed after approval (expected {f}, found {f}); re-run to approve the new project.\n",
                .{ text_utils.terminalSafe(exp), text_utils.terminalSafe(actual) },
            );
            return 125;
        }
    }
    var pinned_link: ?PinnedVercelDir = null;
    defer if (pinned_link) |*p| p.deinit();
    const vercel_dir: []const u8 = if (expected_dest != null or is_agent) blk: {
        pinned_link = createPinnedVercelDir(arena, &state_dir, locked_link) catch |err| {
            sync.writeErrFmt(arena, cb, "fx: could not pin sandbox destination: {s}\n", .{@errorName(err)});
            return 125;
        };
        break :blk pinned_link.?.path;
    } else try link.vercelDirPath(arena, fx_home);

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
            if (!try sync.prepareFreshBox(alloc, arena, fx_home, own_prefix, &state_dir, vercel_dir, box_name, owner, copy_root, vcpus, helper_script, helper_sha, remote_helper_path, cb)) {
                return if (g_stop_requested.load(.acquire)) 143 else 125;
            }
            existing_box = try state.readBoxRecord(arena, &state_dir);
        } else if (!std.mem.eql(u8, existing_box.?.helper_sha, helper_sha)) {
            if (!try sync.uploadHelper(alloc, arena, vercel_dir, box_name, helper_script, remote_helper_path, cb)) {
                return if (g_stop_requested.load(.acquire)) 143 else 125;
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
                    fx_home,
                    own_prefix,
                    &state_dir,
                    vercel_dir,
                    box_name,
                    owner,
                    copy_root,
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
                    fx_home,
                    own_prefix,
                    &state_dir,
                    vercel_dir,
                    box_name,
                    owner,
                    copy_root,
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
            sync.extendSandboxBestEffort(alloc, arena, vercel_dir, box_name);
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
            .{
                .vercel_dir = vercel_dir,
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
                        sync.removeSandboxBestEffort(alloc, arena, vercel_dir, box_name);
                        if (!try sync.prepareFreshBox(alloc, arena, fx_home, own_prefix, &state_dir, vercel_dir, box_name, owner, effective_root, vcpus, helper_script, helper_sha, remote_helper_path, cb)) {
                            return if (g_stop_requested.load(.acquire)) 143 else 125;
                        }
                    } else if (info.cli_kind == .helper_missing) {
                        if (!try sync.uploadHelper(alloc, arena, vercel_dir, box_name, helper_script, remote_helper_path, cb)) {
                            return if (g_stop_requested.load(.acquire)) 143 else 125;
                        }
                    }
                    if (wt_opt) |wt| {
                        state.forgetCopiedRecord(&state_dir);
                        const copy_ok = try copyWithRecreateRetry(
                            alloc,
                            arena,
                            fx_home,
                            own_prefix,
                            &state_dir,
                            vercel_dir,
                            box_name,
                            owner,
                            effective_root,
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
                        }
                    } else if (plain_opt) |ps| {
                        plain.forgetSentRecord(&state_dir);
                        const copy_ok = try copyPlainWithRecreateRetry(
                            alloc,
                            arena,
                            fx_home,
                            own_prefix,
                            &state_dir,
                            vercel_dir,
                            box_name,
                            owner,
                            effective_root,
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
                        }
                    }
                    existing_box = try state.readBoxRecord(arena, &state_dir);
                    try lock.switchMode(false);
                    continue;
                }
                reportNotRun(arena, cb, info);
                return 125;
            },
        }
    }
}

const CopyRetryResult = union(enum) {
    copied: u64,
    failed,
};

fn copyWithRecreateRetry(
    alloc: Allocator,
    arena: Allocator,
    fx_home: []const u8,
    own_prefix: []const u8,
    state_dir: *io_mod.VerifiedDir,
    vercel_dir: []const u8,
    box_name: []const u8,
    owner: []const u8,
    effective_root: []const u8,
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
        const res = try sync.copyWorktree(alloc, arena, state_dir, vercel_dir, box_name, remote_helper_path, home, wt, force, cb);
        switch (res) {
            .copied => |gen| return .{ .copied = gen },
            .dirty, .busy, .failed => return .failed,
            .not_found_or_stopped => {
                if (retried) {
                    sync.writeErr(cb, "fx: sandbox is not available, so the command did not run.\n");
                    return .failed;
                }
                retried = true;
                sync.removeSandboxBestEffort(alloc, arena, vercel_dir, box_name);
                if (!try sync.prepareFreshBox(alloc, arena, fx_home, own_prefix, state_dir, vercel_dir, box_name, owner, effective_root, vcpus, helper_script, helper_sha, remote_helper_path, cb)) {
                    return .failed;
                }
                continue;
            },
            .helper_missing => {
                if (retried) {
                    sync.writeErr(cb, "fx: sandbox helper is missing, so the command did not run.\n");
                    return .failed;
                }
                retried = true;
                if (!try sync.uploadHelper(alloc, arena, vercel_dir, box_name, helper_script, remote_helper_path, cb)) {
                    return .failed;
                }
                continue;
            },
        }
    }
}

fn copyPlainWithRecreateRetry(
    alloc: Allocator,
    arena: Allocator,
    fx_home: []const u8,
    own_prefix: []const u8,
    state_dir: *io_mod.VerifiedDir,
    vercel_dir: []const u8,
    box_name: []const u8,
    owner: []const u8,
    effective_root: []const u8,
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
        const res = try sync.copyPlainDir(alloc, arena, state_dir, vercel_dir, box_name, remote_helper_path, snapshot, force, cb);
        switch (res) {
            .copied => |gen| return .{ .copied = gen },
            .dirty, .busy, .failed => return .failed,
            .not_found_or_stopped => {
                if (retried) {
                    sync.writeErr(cb, "fx: sandbox is not available, so the command did not run.\n");
                    return .failed;
                }
                retried = true;
                sync.removeSandboxBestEffort(alloc, arena, vercel_dir, box_name);
                if (!try sync.prepareFreshBox(alloc, arena, fx_home, own_prefix, state_dir, vercel_dir, box_name, owner, effective_root, vcpus, helper_script, helper_sha, remote_helper_path, cb)) {
                    return .failed;
                }
                continue;
            },
            .helper_missing => {
                if (retried) {
                    sync.writeErr(cb, "fx: sandbox helper is missing, so the command did not run.\n");
                    return .failed;
                }
                retried = true;
                if (!try sync.uploadHelper(alloc, arena, vercel_dir, box_name, helper_script, remote_helper_path, cb)) {
                    return .failed;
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
    unknown: markers.UnknownReason,
    not_run: NotRunInfo,
};

fn reportNotRun(arena: Allocator, cb: IoCallbacks, info: NotRunInfo) void {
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
        sync.writeErr(
            cb,
            "fx: sign in with vercel login, or link a team that you can use with vercel link --cwd ~/.fx/sandbox/vercel.\n",
        );
    }
}

fn runRemoteKill(
    alloc: Allocator,
    arena: Allocator,
    vercel_dir: []const u8,
    box_name: []const u8,
    remote_helper_path: []const u8,
    nonce: []const u8,
    grace_ms: i64,
) bool {
    const kill_timeout_ms = @max(@as(i64, 1500), grace_ms - 1000);
    const argv = vercel.execKillArgv(arena, vercel_dir, box_name, remote_helper_path, nonce) catch return false;
    const res = vercel.runCaptured(alloc, argv, kill_timeout_ms) catch return false;
    defer alloc.free(res.stdout);
    defer alloc.free(res.stderr);
    return switch (res.term) {
        .exited => |code| code == 0,
        else => false,
    };
}

fn runSingleExec(
    alloc: Allocator,
    arena: Allocator,
    params: vercel.ExecRunParams,
    plain_digest: ?[]const u8,
    grace_ms: i64,
    signal_pipe_r: std.posix.fd_t,
    cb: IoCallbacks,
) !ExecResult {
    const zio = io_mod.getIo();
    const raw_argv = if (plain_digest) |digest|
        try vercel.execRunPlainArgv(arena, .{
            .vercel_dir = params.vercel_dir,
            .box_name = params.box_name,
            .env_names = params.env_names,
            .helper_path = params.helper_path,
            .nonce = params.nonce,
            .expected_gen = params.expected_gen,
            .top = params.top,
            .remote_cwd = params.remote_cwd,
            .want_digest = digest,
            .command = params.command,
        })
    else
        try vercel.execRunArgv(arena, params);

    const prepared = vercel.prepareCommand(arena, raw_argv, params.top) catch |err| {
        if (err == error.FileNotFound) {
            return .{ .not_run = .{
                .reason = .cli_failed,
                .cli_kind = .other,
                .detail = "",
                .vercel_missing = true,
            } };
        }
        return err;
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
            return .{ .not_run = .{
                .reason = .cli_failed,
                .cli_kind = .other,
                .detail = "",
                .vercel_missing = true,
            } };
        }
        return .{ .not_run = .{
            .reason = .cli_failed,
            .cli_kind = .other,
            .detail = @errorName(err),
        } };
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

    var filter = markers.StreamFilter.init(params.nonce);
    defer filter.deinit(alloc);
    const stdout_sink = ForwardSink{ .callbacks = cb, .is_stdout = true };
    const stderr_sink = ForwardSink{ .callbacks = cb, .is_stdout = false };

    const stdout_fd = child.stdout.?.handle;
    const stderr_fd = child.stderr.?.handle;
    var stdout_open = true;
    var stderr_open = true;
    var read_buf: [8192]u8 = undefined;
    var last_extend_ms = io_mod.milliTimestamp();

    while (stdout_open or stderr_open) {
        if (g_stop_requested.load(.acquire)) break;

        var fds: [3]std.posix.pollfd = undefined;
        var count: usize = 0;
        var stdout_idx: ?usize = null;
        var stderr_idx: ?usize = null;
        var sig_idx: ?usize = null;

        if (stdout_open) {
            stdout_idx = count;
            fds[count] = .{ .fd = stdout_fd, .events = std.posix.POLL.IN, .revents = 0 };
            count += 1;
        }
        if (stderr_open) {
            stderr_idx = count;
            fds[count] = .{ .fd = stderr_fd, .events = std.posix.POLL.IN, .revents = 0 };
            count += 1;
        }
        if (signal_pipe_r >= 0) {
            sig_idx = count;
            fds[count] = .{ .fd = signal_pipe_r, .events = std.posix.POLL.IN, .revents = 0 };
            count += 1;
        }

        const n_ready = std.posix.poll(fds[0..count], 1000) catch break;

        if (n_ready == 0) {
            const now = io_mod.milliTimestamp();
            if (filter.saw_start and now - last_extend_ms >= heartbeat_extend_interval_ms) {
                last_extend_ms = now;
                sync.extendSandboxBestEffort(alloc, arena, params.vercel_dir, params.box_name);
            }
            continue;
        }

        if (sig_idx) |idx| {
            if ((fds[idx].revents & std.posix.POLL.IN) != 0) {
                var drain: [16]u8 = undefined;
                _ = std.c.read(signal_pipe_r, &drain, drain.len);
                break;
            }
        }

        if (stdout_idx) |idx| {
            const rev = fds[idx].revents;
            if ((rev & (std.posix.POLL.IN | std.posix.POLL.HUP | std.posix.POLL.ERR)) != 0) {
                const n = std.c.read(stdout_fd, &read_buf, read_buf.len);
                if (n > 0) {
                    try stdout_sink.writeAll(read_buf[0..@intCast(n)]);
                } else if (n < 0) {
                    switch (std.posix.errno(n)) {
                        .INTR, .AGAIN => {},
                        else => stdout_open = false,
                    }
                } else {
                    stdout_open = false;
                }
            }
        }

        if (stderr_idx) |idx| {
            const rev = fds[idx].revents;
            if ((rev & (std.posix.POLL.IN | std.posix.POLL.HUP | std.posix.POLL.ERR)) != 0) {
                const n = std.c.read(stderr_fd, &read_buf, read_buf.len);
                if (n > 0) {
                    try filter.feed(alloc, read_buf[0..@intCast(n)], &stderr_sink);
                } else if (n < 0) {
                    switch (std.posix.errno(n)) {
                        .INTR, .AGAIN => {},
                        else => stderr_open = false,
                    }
                } else {
                    stderr_open = false;
                }
            }
        }
    }

    try filter.finish(alloc, &stderr_sink);

    const stop_requested = g_stop_requested.load(.acquire);
    var kill_succeeded = false;

    if (stop_requested) {
        // Always send the remote kill exec (writes .cancel first, then kills -<pgid>)
        // so even a late exec that has not printed fxstart yet is prevented from starting.
        kill_succeeded = runRemoteKill(alloc, arena, params.vercel_dir, params.box_name, params.helper_path, params.nonce, grace_ms);
        // Best-effort local CLI group cleanup after remote kill; ESRCH is expected if CLI already exited.
        if (pid > 0) std.posix.kill(-pid, .KILL) catch {};
        process_group.release(slot);
        child.kill(zio);
        reaped = true;
    } else {
        // Exit truth comes exclusively from nonce markers, not the CLI's own wait status.
        _ = child.wait(zio) catch {};
        // Best-effort cleanup of any leftover child in the CLI's process group; ESRCH is expected when empty.
        if (pid > 0) std.posix.kill(-pid, .KILL) catch {};
        process_group.release(slot);
        reaped = true;

        // If stream dropped after start marker and before exit marker, kill remote
        // process group so nothing is left orphaned (`ProviderRun.tla` StreamLost).
        if (filter.saw_start and !filter.saw_exit) {
            _ = runRemoteKill(alloc, arena, params.vercel_dir, params.box_name, params.helper_path, params.nonce, grace_ms);
        }
    }

    const outcome = markers.resolveOutcome(.{
        .exec_sent = true,
        .stop_requested = stop_requested,
        .kill_succeeded = kill_succeeded,
        .saw_start = filter.saw_start,
        .saw_exit = filter.saw_exit,
        .exit_code = filter.exit_code,
        .saw_cancelled = filter.saw_cancelled,
        .saw_stale = filter.saw_stale,
        .saw_dirty = filter.saw_dirty,
        .saw_need_copy = filter.saw_need_copy,
        .saw_busy = filter.saw_busy,
    });

    switch (outcome) {
        .exited => |code| return .{ .exited = .{ .code = code, .changed = filter.saw_changed } },
        .stopped => return .stopped,
        .unknown => |reason| return .{ .unknown = reason },
        .not_run => |reason| {
            var dirty_copy: std.ArrayList([]const u8) = .empty;
            for (filter.dirty_lines.items) |line| {
                try dirty_copy.append(arena, try arena.dupe(u8, line));
            }
            return .{ .not_run = .{
                .reason = reason,
                .cli_kind = filter.cli_error_kind,
                .detail = try arena.dupe(u8, filter.firstCliError()),
                .dirty_lines = try dirty_copy.toOwnedSlice(arena),
                .dirty_total = filter.dirty_total,
            } };
        },
    }
}

const PinnedVercelDir = struct {
    state_dir: *io_mod.VerifiedDir,
    sub_name: []const u8,
    path: []const u8,

    fn deinit(self: *PinnedVercelDir) void {
        self.state_dir.dir.deleteTree(io_mod.getIo(), self.sub_name) catch {};
    }
};

var pinned_launch_seq: std.atomic.Value(u64) = .init(0);

/// Creates an immutable per-launch `.vercel/project.json` snapshot inside
/// `state_dir` so concurrent relinking of `~/.fx/sandbox/vercel` cannot divert
/// an already-approved launch (`vercel-labs/fx/212`).
fn createPinnedVercelDir(
    arena: Allocator,
    state_dir: *io_mod.VerifiedDir,
    info: link.LinkInfo,
) !PinnedVercelDir {
    const zio = io_mod.getIo();
    const seq = pinned_launch_seq.fetchAdd(1, .monotonic);
    const sub_name = try arena.print("launch-{d}-{d}", .{ std.c.getpid(), seq });
    const dot_vercel = try arena.print("{s}/.vercel", .{sub_name});
    try state_dir.dir.createDirPath(zio, dot_vercel);
    errdefer state_dir.dir.deleteTree(zio, sub_name) catch {};

    var out: std.Io.Writer.Allocating = .init(arena);
    const w = &out.writer;
    w.writeAll("{\"orgId\":") catch return error.OutOfMemory;
    text_utils.writeJsonString(w, info.org_id) catch return error.OutOfMemory;
    w.writeAll(",\"projectId\":") catch return error.OutOfMemory;
    text_utils.writeJsonString(w, info.project_id) catch return error.OutOfMemory;
    if (info.project_name.len > 0) {
        w.writeAll(",\"projectName\":") catch return error.OutOfMemory;
        text_utils.writeJsonString(w, info.project_name) catch return error.OutOfMemory;
    }
    w.writeAll("}\n") catch return error.OutOfMemory;

    const proj_sub = try arena.print("{s}/.vercel/project.json", .{sub_name});
    var f = try state_dir.dir.createFile(zio, proj_sub, .{ .truncate = true, .permissions = .fromMode(0o600) });
    defer f.close(zio);
    try f.writeStreamingAll(zio, out.written());

    const abs_path = try io_mod.dirRealpathAlloc(arena, state_dir.dir, sub_name);
    return .{
        .state_dir = state_dir,
        .sub_name = sub_name,
        .path = abs_path,
    };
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
