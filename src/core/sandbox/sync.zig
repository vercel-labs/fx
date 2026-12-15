//! Worktree sync (`copyWorktree`), `fx sandbox push`, `fx sandbox diff`, and
//! `fx sandbox pull` (hardened git apply, `bring_back`, and `pull <path>`).
const std = @import("std");
const builtin = @import("builtin");
const builtin_commands = @import("../../builtins/commands.zig");
const cli_flags = @import("../cli/cli_flags.zig");
const cold_blob = @import("../shared/cold_blob.zig");
const io_mod = @import("../shared/io.zig");
const text_utils = @import("../shared/text_utils.zig");
const copy_consent = @import("../runner/copy_consent.zig");
const sandbox_policy = @import("../runner/policy.zig");
const archive = @import("archive.zig");
const git_ops = @import("git_ops.zig");
const markers = @import("markers.zig");
const plain = @import("plain.zig");
const wire = @import("protocol_wire.zig");
const provider = @import("provider.zig");
const client_mod = @import("provider_client.zig");
const state = @import("state.zig");
const sweep = @import("sweep.zig");

const Allocator = std.mem.Allocator;

pub const IoCallbacks = struct {
    ctx: ?*anyopaque = null,
    write_stdout: *const fn (?*anyopaque, []const u8) anyerror!void,
    write_stderr: *const fn (?*anyopaque, []const u8) anyerror!void,
};

pub const SandboxFlag = enum { force, no_copy, no_snapshot, root, cwd, env, to, all, gone, json, step, choice };
pub const sandbox_flag_ids = cli_flags.idTable(SandboxFlag, builtin_commands.sandbox_options);

pub fn writeErr(cb: IoCallbacks, text: []const u8) void {
    // Diagnostic stderr writes are best-effort; the process exit code still reports failure.
    cb.write_stderr(cb.ctx, text) catch {};
}

pub fn writeErrFmt(arena: Allocator, cb: IoCallbacks, comptime fmt: []const u8, args: anytype) void {
    const text = arena.print(fmt, args) catch return;
    writeErr(cb, text);
}

pub fn firstNonEmptyLine(text: []const u8) []const u8 {
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |raw| {
        const trimmed = std.mem.trim(u8, raw, " \t\r");
        if (trimmed.len > 0) return trimmed;
    }
    return "";
}

/// Interactive terminal Yes/No asker for `fx sandbox` when run directly by a
/// person in a TTY on a folder not yet listed in `~/.fx/sandbox/config.json`.
pub const TtyCopyAsker = struct {
    callbacks: IoCallbacks,

    pub fn asker(self: *TtyCopyAsker) copy_consent.Asker {
        return .{ .context = self, .ask_fn = askFn };
    }

    fn askFn(ctx: *anyopaque, question: copy_consent.Question) copy_consent.Answer {
        const self: *TtyCopyAsker = @ptrCast(@alignCast(ctx));
        const zio = io_mod.getIo();
        const stdin = std.Io.File.stdin();
        const is_tty = stdin.isTty(zio) catch false;
        if (!is_tty) return .unavailable;

        var buf: [512]u8 = undefined;
        const prompt = std.mem.print(
            &buf,
            "fx: {s}\n  {s} [y/N]: ",
            .{ question.prompt, question.explanation },
        ) catch return .unavailable;
        self.callbacks.write_stderr(self.callbacks.ctx, prompt) catch return .unavailable;

        var line: [64]u8 = undefined;
        var pos: usize = 0;
        while (pos < line.len) {
            var byte: [1]u8 = undefined;
            const n = std.c.read(stdin.handle, &byte, 1);
            if (n <= 0) {
                if (pos == 0) return .hung_up;
                break;
            }
            if (byte[0] == '\n' or byte[0] == '\r') break;
            line[pos] = byte[0];
            pos += 1;
        }
        const trimmed = std.mem.trim(u8, line[0..pos], " \t");
        if (std.ascii.eqlIgnoreCase(trimmed, "y") or std.ascii.eqlIgnoreCase(trimmed, "yes")) {
            return .yes;
        }
        return .no;
    }
};

pub fn findWorktreeRoot(arena: Allocator, start: []const u8) []const u8 {
    const zio = io_mod.getIo();
    var current = start;
    while (current.len > 0) {
        var dir = std.Io.Dir.openDirAbsolute(zio, current, .{}) catch return start;
        defer dir.close(zio);
        if (dir.access(zio, ".git", .{})) |_| {
            return arena.dupe(u8, current) catch start;
        } else |_| {}
        const parent = std.Io.Dir.path.dirname(current) orelse return start;
        if (std.mem.eql(u8, parent, current)) return start;
        current = parent;
    }
    return start;
}

/// Prints M3 when a git sandbox copy holds unpulled changes.
pub fn reportDirtyBlock(
    arena: Allocator,
    cb: IoCallbacks,
    lines: []const []const u8,
    total: usize,
) void {
    reportDirtyBlockWithKind(arena, cb, lines, total, false);
}

/// Prints M3 when a plain-folder sandbox copy holds conflicting sandbox edits.
pub fn reportPlainDirtyBlock(
    arena: Allocator,
    cb: IoCallbacks,
    lines: []const []const u8,
    total: usize,
) void {
    reportDirtyBlockWithKind(arena, cb, lines, total, true);
}

fn reportDirtyBlockWithKind(
    arena: Allocator,
    cb: IoCallbacks,
    lines: []const []const u8,
    total: usize,
    is_plain: bool,
) void {
    writeErr(cb, "fx: the sandbox copy has changes that are not on this machine, so fx did not copy over them:\n");
    const shown = @min(lines.len, markers.max_dirty_lines);
    for (lines[0..shown]) |raw_line| {
        const clean = replaceTabsWithSpace(arena, raw_line);
        writeErrFmt(arena, cb, "    {f}\n", .{text_utils.terminalSafe(clean)});
    }
    if (total > shown) {
        writeErrFmt(arena, cb, "    ... and {d} more\n", .{total - shown});
    }
    if (is_plain) {
        writeErr(
            cb,
            "fx: take them with fx sandbox pull <path>, or copy over them with fx sandbox run --force.\n",
        );
    } else {
        writeErr(
            cb,
            "fx: see them with fx sandbox diff, take them with fx sandbox pull, or copy over them with fx sandbox run --force.\n",
        );
    }
}

/// Prints M11/M12 or a scan diagnostic for a failed plain-folder inspection.
pub fn reportPlainInspectFailure(
    arena: Allocator,
    cb: IoCallbacks,
    folder: []const u8,
    res: plain.InspectPlainResult,
) void {
    switch (res) {
        .ok => {},
        .refused_root => writeErrFmt(
            arena,
            cb,
            "fx: fx will not copy {f} to a sandbox; run from a project folder.\n",
            .{text_utils.terminalSafe(folder)},
        ),
        .too_large => writeErrFmt(
            arena,
            cb,
            "fx: {f} holds more than 200 MiB without its build folders, so fx did not copy it. Make it a git repository, or run from a smaller folder.\n",
            .{text_utils.terminalSafe(folder)},
        ),
        .too_many_files => writeErrFmt(
            arena,
            cb,
            "fx: {f} holds too many files for a one-way copy without git; make it a git repository, or run from a smaller folder.\n",
            .{text_utils.terminalSafe(folder)},
        ),
        .scan_failed => |detail| writeErrFmt(
            arena,
            cb,
            "fx: could not inspect {f}: {f}\n",
            .{ text_utils.terminalSafe(folder), text_utils.terminalSafe(detail) },
        ),
    }
}

fn replaceTabsWithSpace(arena: Allocator, text: []const u8) []const u8 {
    const dup = arena.dupe(u8, text) catch return text;
    for (dup) |*c| {
        if (c.* == '\t') c.* = ' ';
    }
    return dup;
}

pub fn reportGitInspectFailure(
    arena: Allocator,
    cb: IoCallbacks,
    folder: []const u8,
    res: git_ops.InspectResult,
    subcommand_name: ?[]const u8,
) void {
    switch (res) {
        .ok => {},
        .not_git => {
            if (subcommand_name) |sub| {
                writeErrFmt(
                    arena,
                    cb,
                    "fx: {f} is not a git worktree, so fx sandbox {s} has nothing to compare; copy files back with fx sandbox pull <path>.\n",
                    .{ text_utils.terminalSafe(folder), sub },
                );
            } else {
                writeErrFmt(
                    arena,
                    cb,
                    "fx: fx sandbox needs a git worktree; {f} is not one.\n",
                    .{text_utils.terminalSafe(folder)},
                );
            }
        },
        .no_commits => |top| {
            writeErrFmt(
                arena,
                cb,
                "fx: {f} has no commits yet; fx sandbox copies git worktrees that have at least one commit.\n",
                .{text_utils.terminalSafe(top)},
            );
        },
        .nested_git_repo => |nested_path| {
            writeErrFmt(
                arena,
                cb,
                "fx: nested git repository '{f}' cannot be copied automatically; add it to .gitignore or remove its .git folder.\n",
                .{text_utils.terminalSafe(nested_path)},
            );
        },
        .includes_too_large => |msg| {
            writeErrFmt(arena, cb, "fx: {f}\n", .{text_utils.terminalSafe(msg)});
        },
        .refused => |reason| {
            writeErrFmt(
                arena,
                cb,
                "fx: hardened git refused to inspect {f} ({s}).\n",
                .{ text_utils.terminalSafe(folder), @tagName(reason) },
            );
        },
        .git_failed => |detail| {
            writeErrFmt(
                arena,
                cb,
                "fx: could not inspect git worktree {f}: {f}\n",
                .{ text_utils.terminalSafe(folder), text_utils.terminalSafe(firstNonEmptyLine(detail)) },
            );
        },
    }
}

pub const OpenProviderOutcome = union(enum) {
    ok: *provider.Session,
    exit: u8,
};

/// Opens the configured provider session and prints a user-facing diagnostic
/// with the right exit code (255 on protocol violation/crash, 125 on missing/refused).
pub fn openProviderOrReport(
    alloc: Allocator,
    arena: Allocator,
    provider_spec: []const u8,
    fx_home: []const u8,
    home: []const u8,
    extra_forbidden_root: ?[]const u8,
    cb: IoCallbacks,
) Allocator.Error!OpenProviderOutcome {
    const res = try provider.Session.open(alloc, arena, provider_spec, fx_home, home, extra_forbidden_root);
    return switch (res) {
        .ok => |s| .{ .ok = s },
        .not_found => |m| blk: {
            writeErrFmt(arena, cb, "fx: {f}\n", .{text_utils.terminalSafe(m)});
            break :blk .{ .exit = 125 };
        },
        .refused => |m| blk: {
            writeErrFmt(arena, cb, "fx: {f}\n", .{text_utils.terminalSafe(m)});
            break :blk .{ .exit = 125 };
        },
        .invalid => |m| blk: {
            writeErrFmt(arena, cb, "fx: invalid sandbox provider: {f}\n", .{text_utils.terminalSafe(m)});
            break :blk .{ .exit = 125 };
        },
        .protocol_failed => |m| blk: {
            writeErrFmt(arena, cb, "fx: {f}\n", .{text_utils.terminalSafe(m)});
            break :blk .{ .exit = 255 };
        },
    };
}

pub const ReadyOutcome = union(enum) {
    ok: wire.AuthStatusResult,
    exit: u8,
};

/// Checks `auth/status` on `session` before any copy or sandbox call.
/// Returns `.ok` with the provider's auth status when ready, or `.exit`
/// (`125` unready, `255` protocol/crash).
pub fn ensureProviderReady(
    arena: Allocator,
    session: *provider.Session,
    cb: IoCallbacks,
) Allocator.Error!ReadyOutcome {
    switch (try session.authStatus(arena, false)) {
        .ok => |st| {
            if (st.ready) return .{ .ok = st };
            const msg = if (!st.signed_in)
                (st.login_hint orelse try arena.print("fx: sign in to sandbox provider '{s}' first.", .{session.name()}))
            else if (session.hasFeature(.setup))
                try arena.print(
                    "fx: sandbox provider '{s}' is not set up yet, so the command did not run.\nfx: run `fx sandbox setup` to list choices, then `fx sandbox setup --choice <key>=<value>` to link it.",
                    .{session.name()},
                )
            else
                (st.setup_hint orelse st.login_hint orelse try arena.print(
                    "fx: sandbox provider '{s}' is not signed in or configured.",
                    .{session.name()},
                ));
            writeErr(cb, msg);
            if (msg.len == 0 or msg[msg.len - 1] != '\n') writeErr(cb, "\n");
            return .{ .exit = 125 };
        },
        .err => |ce| {
            const msg = try ce.formatForUser(arena, session.name());
            writeErrFmt(arena, cb, "fx: {f}\n", .{text_utils.terminalSafe(msg)});
            return .{ .exit = if (ce.isProtocolOrCrash()) 255 else 125 };
        },
    }
}

/// Resolves the saved base snapshot ID to pass to `sandbox/create`, enforcing
/// host, provider, and destination/org/project ownership (`tests/tla/sandbox/SandboxBase.tla`
/// NoForeignSnapshotCreate). Emits a diagnostic notice if a saved snapshot
/// belongs to another host, provider, or project.
pub fn resolveOwnedCreateSnapshot(
    arena: Allocator,
    policy: *const sandbox_policy.Policy,
    no_snapshot: bool,
    host_id: []const u8,
    auth: wire.AuthStatusResult,
    cb: IoCallbacks,
) ?[]const u8 {
    if (no_snapshot) return null;
    const snap = policy.snapshot() orelse return null;
    if (snap.belongsTo(host_id, policy.provider(), auth.destination, auth.org_id, auth.project_id)) {
        return snap.id;
    }
    writeErrFmt(
        arena,
        cb,
        "fx: saved base snapshot {f} belongs to another host, provider, or project; starting from default image.\n",
        .{text_utils.terminalSafe(snap.id)},
    );
    return null;
}

pub const PrepareOutcome = enum {
    ok,
    failed,
    protocol_failed,
};

pub fn prepareFreshBox(
    alloc: Allocator,
    arena: Allocator,
    session: *provider.Session,
    fx_home: []const u8,
    own_prefix: []const u8,
    state_dir: *io_mod.VerifiedDir,
    box_name: []const u8,
    owner: []const u8,
    real_root: []const u8,
    snapshot_id: ?[]const u8,
    vcpus: ?u8,
    helper_script: []const u8,
    helper_sha: []const u8,
    remote_helper_path: []const u8,
    cb: IoCallbacks,
) !PrepareOutcome {
    // Run throttled pre-create cleanup sweep (at most every 10 minutes; never blocks create).
    sweep.maybeSweepBeforeCreate(alloc, arena, session, fx_home, own_prefix, box_name);

    const create_res = try session.create(arena, box_name, snapshot_id, 30, vcpus);
    switch (create_res) {
        .ok => {},
        .err => |ce| {
            if (ce.isProtocolOrCrash()) {
                const msg = try ce.formatForUser(arena, session.name());
                writeErrFmt(arena, cb, "fx: {f}\n", .{text_utils.terminalSafe(msg)});
                return .protocol_failed;
            }
            if (ce == .rpc and ce.rpc.code == wire.ErrorCode.already_exists) {
                // Sandbox already exists on the provider; proceed to upload helper & record state.
            } else if (ce == .rpc and ce.rpc.code == wire.ErrorCode.snapshot_not_found) {
                // Stop before any file copy (`tests/tla/sandbox/SandboxBase.tla` GoneBaseStopsBeforeCopy).
                const missing_id = snapshot_id orelse ce.rpc.message;
                writeErrFmt(
                    arena,
                    cb,
                    "fx: your base {f} is gone. Ask the agent to make a new one.\n",
                    .{text_utils.terminalSafe(missing_id)},
                );
                return .failed;
            } else {
                const detail = try ce.formatForUser(arena, session.name());
                writeErrFmt(
                    arena,
                    cb,
                    "fx: sandbox create failed, so the command did not run: {f}\n",
                    .{text_utils.terminalSafe(detail)},
                );
                if (ce == .rpc and ce.rpc.code == wire.ErrorCode.unauthorized) {
                    writeErrFmt(
                        arena,
                        cb,
                        "fx: sign in to {f}, or configure its team and project.\n",
                        .{text_utils.terminalSafe(session.name())},
                    );
                }
                return .failed;
            }
        },
    }

    switch (try uploadHelper(arena, session, box_name, helper_script, remote_helper_path, cb)) {
        .ok => {},
        .failed => return .failed,
        .protocol_failed => return .protocol_failed,
    }

    const now_ms = io_mod.milliTimestamp();
    const kind: []const u8 = if (state.isGitWorktree(real_root)) "git" else "plain";
    try state.writeBoxRecord(alloc, state_dir, .{
        .name = box_name,
        .owner = owner,
        .root = real_root,
        .kind = kind,
        .created_ms = now_ms,
        .used_ms = now_ms,
        .helper_sha = helper_sha,
    });
    state.forgetCopiedRecord(state_dir);
    plain.forgetSentRecord(state_dir);
    return .ok;
}

pub fn recreateFreshBox(
    alloc: Allocator,
    arena: Allocator,
    session: *provider.Session,
    fx_home: []const u8,
    own_prefix: []const u8,
    state_dir: *io_mod.VerifiedDir,
    box_name: []const u8,
    owner: []const u8,
    real_root: []const u8,
    snapshot_id: ?[]const u8,
    vcpus: ?u8,
    helper_script: []const u8,
    helper_sha: []const u8,
    remote_helper_path: []const u8,
    cb: IoCallbacks,
) !PrepareOutcome {
    removeSandboxBestEffort(arena, session, box_name);
    return prepareFreshBox(alloc, arena, session, fx_home, own_prefix, state_dir, box_name, owner, real_root, snapshot_id, vcpus, helper_script, helper_sha, remote_helper_path, cb);
}

pub fn uploadHelper(
    arena: Allocator,
    session: *provider.Session,
    box_name: []const u8,
    helper_script: []const u8,
    remote_helper_path: []const u8,
    cb: IoCallbacks,
) !PrepareOutcome {
    const zio = io_mod.getIo();
    const nonce = state.generateNonce();
    const tmp_base = io_mod.getenv("TMPDIR") orelse "/tmp";
    const tmp_path = try arena.print("{s}/fx-sandbox-helper-{s}.sh", .{ std.mem.trimEnd(u8, tmp_base, "/"), nonce });

    {
        var file = std.Io.Dir.createFileAbsolute(zio, tmp_path, .{
            .truncate = true,
            .permissions = .fromMode(0o600),
        }) catch |err| {
            writeErrFmt(arena, cb, "fx: could not stage sandbox helper: {s}\n", .{@errorName(err)});
            return .failed;
        };
        defer file.close(zio);
        file.writeStreamingAll(zio, helper_script) catch |err| {
            writeErrFmt(arena, cb, "fx: could not write sandbox helper: {s}\n", .{@errorName(err)});
            return .failed;
        };
    }
    // Best-effort removal of the staged local helper temp file after upload.
    defer std.Io.Dir.deleteFileAbsolute(zio, tmp_path) catch {};

    switch (try session.upload(arena, box_name, tmp_path, remote_helper_path)) {
        .ok => return .ok,
        .err => |ce| {
            const detail = try ce.formatForUser(arena, session.name());
            if (ce.isProtocolOrCrash()) {
                writeErrFmt(arena, cb, "fx: {f}\n", .{text_utils.terminalSafe(detail)});
                return .protocol_failed;
            }
            writeErrFmt(
                arena,
                cb,
                "fx: sandbox helper upload failed, so the command did not run: {f}\n",
                .{text_utils.terminalSafe(detail)},
            );
            return .failed;
        },
    }
}

pub const ExtendStatus = enum {
    ok,
    not_found_or_stopped,
    failed,
};

pub fn extendSandboxStatus(arena: Allocator, session: *provider.Session, box_name: []const u8) ExtendStatus {
    const res = session.extend(arena, box_name, 30) catch return .failed;
    return switch (res) {
        .ok => .ok,
        .err => |ce| switch (ce) {
            .rpc => |r| if (r.code == wire.ErrorCode.sandbox_not_found or r.code == wire.ErrorCode.sandbox_stopped)
                .not_found_or_stopped
            else
                .failed,
            else => .failed,
        },
    };
}

pub fn extendSandboxBestEffort(arena: Allocator, session: *provider.Session, box_name: []const u8) void {
    _ = extendSandboxStatus(arena, session, box_name);
}

pub fn removeSandboxBestEffort(arena: Allocator, session: *provider.Session, box_name: []const u8) void {
    // Best-effort removal before recreate; a subsequent create handles any leftover error.
    _ = session.remove(arena, &.{box_name}, true, client_mod.remove_timeout_ms) catch {};
}

pub const CopyOutcome = union(enum) {
    copied: u64,
    dirty,
    busy,
    not_found_or_stopped,
    helper_missing,
    protocol_failed,
    failed,
};

const DiscardSink = struct {
    pub fn writeAll(_: *const DiscardSink, _: []const u8) !void {}
    pub fn writeByte(_: *const DiscardSink, _: u8) !void {}
};

/// Copies the Mac git worktree `wt` to the sandbox under the caller's exclusive
/// lock. Uploads one payload tar (`bundle` + optional `exclude` + optional
/// `includes`) and invokes `helper.sh apply` (2 CLI calls total).
pub fn copyWorktree(
    alloc: Allocator,
    arena: Allocator,
    session: *provider.Session,
    state_dir: *io_mod.VerifiedDir,
    box_name: []const u8,
    remote_helper_path: []const u8,
    home: []const u8,
    wt: git_ops.WorktreeInfo,
    force: bool,
    cb: IoCallbacks,
) !CopyOutcome {
    const cwip = (try git_ops.buildCopyCommit(arena, wt)) orelse {
        writeErr(cb, "fx: could not create git copy commit, so nothing was copied.\n");
        return .failed;
    };
    const origin = try git_ops.readOriginUrl(arena, wt);
    const excludes = try git_ops.readMacExcludes(arena, wt, home);

    var includes_buf: std.Io.Writer.Allocating = .init(arena);
    for (wt.includes) |rel| {
        includes_buf.writer.writeAll(rel) catch return error.OutOfMemory;
        includes_buf.writer.writeByte('\n') catch return error.OutOfMemory;
    }

    const strategies: []const git_ops.BundleStrategy = if (origin.len > 0)
        &.{ .remotes, .merge_base, .full }
    else
        &.{.full};

    const zio = io_mod.getIo();
    const scratch_dir = git_ops.createPrivateTempDir(arena) catch |err| {
        writeErrFmt(arena, cb, "fx: could not create temporary folder for copy: {s}\n", .{@errorName(err)});
        return .failed;
    };
    // Best-effort cleanup of local temp bundle and payload tar.
    defer std.Io.Dir.cwd().deleteTree(zio, scratch_dir) catch {};

    for (strategies) |strategy| {
        const nonce_arr = state.generateNonce();
        const nonce: []const u8 = &nonce_arr;
        const bundle_local = try std.Io.Dir.path.join(arena, &.{ scratch_dir, "copy.bundle" });
        // Remove previous strategy's bundle if present.
        std.Io.Dir.deleteFileAbsolute(zio, bundle_local) catch {};

        const built = try git_ops.createBundle(arena, wt, cwip, strategy, bundle_local, nonce);
        if (!built) continue;

        const bundle_bytes = git_ops.readBundleFile(arena, bundle_local) catch |err| {
            if (err == error.StreamTooLong) {
                writeErr(
                    cb,
                    "fx: git copy bundle exceeds the 256 MiB limit; exclude large files with .gitignore or push commits to origin first.\n",
                );
            } else {
                writeErrFmt(arena, cb, "fx: could not read git bundle: {s}\n", .{@errorName(err)});
            }
            return .failed;
        };

        var payload_entries: std.ArrayList(archive.PayloadEntry) = .empty;
        try payload_entries.append(arena, .{ .name = "bundle", .data = bundle_bytes });
        if (excludes.len > 0) {
            try payload_entries.append(arena, .{ .name = "exclude", .data = excludes });
        }
        if (includes_buf.written().len > 0) {
            try payload_entries.append(arena, .{ .name = "includes", .data = includes_buf.written() });
        }

        const payload_local = try std.Io.Dir.path.join(arena, &.{ scratch_dir, "payload.tar" });
        archive.writePayloadTar(alloc, payload_local, payload_entries.items) catch |err| {
            writeErrFmt(arena, cb, "fx: could not pack copy payload: {s}\n", .{@errorName(err)});
            return .failed;
        };

        const payload_remote = try arena.print("/tmp/fx-sandbox/in/{s}.tar", .{nonce});
        switch (try session.upload(arena, box_name, payload_local, payload_remote)) {
            .ok => {},
            .err => |ce| {
                if (ce.isProtocolOrCrash()) {
                    writeErrFmt(arena, cb, "fx: {f}\n", .{text_utils.terminalSafe(try ce.formatForUser(arena, session.name()))});
                    return .protocol_failed;
                }
                if (ce == .rpc and (ce.rpc.code == wire.ErrorCode.sandbox_not_found or ce.rpc.code == wire.ErrorCode.sandbox_stopped)) {
                    return .not_found_or_stopped;
                }
                writeErrFmt(
                    arena,
                    cb,
                    "fx: uploading copy to sandbox failed: {f}\n",
                    .{text_utils.terminalSafe(try ce.formatForUser(arena, session.name()))},
                );
                return .failed;
            },
        }

        const apply_argv = [_][]const u8{
            "sh",
            remote_helper_path,
            "apply",
            nonce,
            wt.top,
            wt.head_sha,
            wt.tree_oid,
            cwip,
            if (origin.len > 0) origin else "-",
            payload_remote,
            if (force) "1" else "0",
        };
        const apply_res = switch (try session.execCaptured(arena, box_name, &apply_argv, client_mod.apply_timeout_ms, 512 * 1024, 512 * 1024)) {
            .ok => |r| r,
            .err => |ce| {
                if (ce.isProtocolOrCrash()) {
                    writeErrFmt(arena, cb, "fx: {f}\n", .{text_utils.terminalSafe(try ce.formatForUser(arena, session.name()))});
                    return .protocol_failed;
                }
                if (ce == .rpc and (ce.rpc.code == wire.ErrorCode.sandbox_not_found or ce.rpc.code == wire.ErrorCode.sandbox_stopped)) {
                    return .not_found_or_stopped;
                }
                writeErrFmt(arena, cb, "fx: applying copy in sandbox failed: {f}\n", .{text_utils.terminalSafe(try ce.formatForUser(arena, session.name()))});
                return .failed;
            },
        };
        defer alloc.free(apply_res.stdout);
        defer alloc.free(apply_res.stderr);

        var filter = markers.StreamFilter.init(nonce);
        defer filter.deinit(alloc);
        const discard = DiscardSink{};
        try filter.feed(alloc, apply_res.stderr, &discard);
        try filter.finish(alloc, &discard);

        if (filter.saw_prereq) {
            // Sandbox lacked base commits for this bundle strategy; try the next strategy.
            continue;
        }
        if (filter.saw_dirty) {
            state.forgetCopiedRecord(state_dir);
            reportDirtyBlock(arena, cb, filter.dirty_lines.items, filter.dirty_total);
            return .dirty;
        }
        if (filter.saw_busy) {
            writeErr(
                cb,
                "fx: a command from an earlier run still runs in the sandbox, so fx did not copy over it. Wait for it, or remove the sandbox with fx sandbox remove.\n",
            );
            return .busy;
        }
        if (filter.saw_applied) {
            try state.writeCopiedRecord(alloc, state_dir, .{
                .generation = filter.applied.generation,
                .sha = wt.head_sha,
                .tree = wt.tree_oid,
                .includes_hash = &wt.includes_hash,
            });
            return .{ .copied = filter.applied.generation };
        }
        if (filter.cli_error_kind == .not_found_or_stopped) return .not_found_or_stopped;
        if (filter.cli_error_kind == .helper_missing) return .helper_missing;

        state.forgetCopiedRecord(state_dir);
        const detail = filter.firstCliError();
        if (detail.len > 0) {
            writeErrFmt(arena, cb, "fx: applying copy in sandbox failed: {f}\n", .{text_utils.terminalSafe(detail)});
        } else {
            writeErr(cb, "fx: applying copy in sandbox failed.\n");
        }
        return .failed;
    }

    writeErr(cb, "fx: could not build a git bundle for this worktree.\n");
    return .failed;
}

/// Copies a plain (non-git) folder one way to the sandbox under the caller's
/// exclusive lock. Streams changed files into one payload tar and invokes
/// `helper.sh apply-plain` (2 CLI calls total; retries once with a full copy if
/// the sandbox asks for `fxneedfull`).
pub fn copyPlainDir(
    alloc: Allocator,
    arena: Allocator,
    session: *provider.Session,
    state_dir: *io_mod.VerifiedDir,
    box_name: []const u8,
    remote_helper_path: []const u8,
    snapshot: plain.PlainSnapshot,
    force: bool,
    cb: IoCallbacks,
) !CopyOutcome {
    const zio = io_mod.getIo();
    const scratch_dir = git_ops.createPrivateTempDir(arena) catch |err| {
        writeErrFmt(arena, cb, "fx: could not create temporary folder for copy: {s}\n", .{@errorName(err)});
        return .failed;
    };
    // Best-effort cleanup of local temp payload tar.
    defer std.Io.Dir.cwd().deleteTree(zio, scratch_dir) catch {};

    var prev_sent = try plain.readSentRecord(arena, state_dir);
    var retried_full = false;

    while (true) {
        const plan = try plain.planCopy(arena, snapshot, prev_sent, force or retried_full);
        const nonce_arr = state.generateNonce();
        const nonce: []const u8 = &nonce_arr;
        const payload_local = try std.Io.Dir.path.join(arena, &.{ scratch_dir, "plain-payload.tar" });
        // Remove previous retry's tar if present.
        std.Io.Dir.deleteFileAbsolute(zio, payload_local) catch {};

        plain.writePlainPayloadTar(arena, snapshot.root, plan, payload_local) catch |err| {
            writeErrFmt(arena, cb, "fx: could not pack plain copy payload: {s}\n", .{@errorName(err)});
            return .failed;
        };

        const payload_remote = try arena.print("/tmp/fx-sandbox/in/{s}.tar", .{nonce});
        switch (try session.upload(arena, box_name, payload_local, payload_remote)) {
            .ok => {},
            .err => |ce| {
                if (ce.isProtocolOrCrash()) {
                    writeErrFmt(arena, cb, "fx: {f}\n", .{text_utils.terminalSafe(try ce.formatForUser(arena, session.name()))});
                    return .protocol_failed;
                }
                if (ce == .rpc and (ce.rpc.code == wire.ErrorCode.sandbox_not_found or ce.rpc.code == wire.ErrorCode.sandbox_stopped)) {
                    return .not_found_or_stopped;
                }
                writeErrFmt(
                    arena,
                    cb,
                    "fx: uploading copy to sandbox failed: {f}\n",
                    .{text_utils.terminalSafe(try ce.formatForUser(arena, session.name()))},
                );
                return .failed;
            },
        }

        const apply_argv = [_][]const u8{
            "sh",
            remote_helper_path,
            "apply-plain",
            nonce,
            snapshot.root,
            &snapshot.digest,
            plan.base_digest,
            payload_remote,
            if (force) "1" else "0",
        };
        const apply_res = switch (try session.execCaptured(arena, box_name, &apply_argv, client_mod.apply_timeout_ms, 512 * 1024, 512 * 1024)) {
            .ok => |r| r,
            .err => |ce| {
                if (ce.isProtocolOrCrash()) {
                    writeErrFmt(arena, cb, "fx: {f}\n", .{text_utils.terminalSafe(try ce.formatForUser(arena, session.name()))});
                    return .protocol_failed;
                }
                if (ce == .rpc and (ce.rpc.code == wire.ErrorCode.sandbox_not_found or ce.rpc.code == wire.ErrorCode.sandbox_stopped)) {
                    return .not_found_or_stopped;
                }
                writeErrFmt(arena, cb, "fx: applying copy in sandbox failed: {f}\n", .{text_utils.terminalSafe(try ce.formatForUser(arena, session.name()))});
                return .failed;
            },
        };
        defer alloc.free(apply_res.stdout);
        defer alloc.free(apply_res.stderr);

        var filter = markers.StreamFilter.init(nonce);
        defer filter.deinit(alloc);
        const discard = DiscardSink{};
        try filter.feed(alloc, apply_res.stderr, &discard);
        try filter.finish(alloc, &discard);

        if (filter.saw_need_full and !retried_full) {
            retried_full = true;
            prev_sent = null;
            plain.forgetSentRecord(state_dir);
            continue;
        }
        if (filter.saw_dirty) {
            reportPlainDirtyBlock(arena, cb, filter.dirty_lines.items, filter.dirty_total);
            return .dirty;
        }
        if (filter.saw_busy) {
            writeErr(
                cb,
                "fx: a command from an earlier run still runs in the sandbox, so fx did not copy over it. Wait for it, or remove the sandbox with fx sandbox remove.\n",
            );
            return .busy;
        }
        if (filter.saw_applied) {
            try plain.writeSentRecord(alloc, state_dir, snapshot, filter.applied.generation);
            return .{ .copied = filter.applied.generation };
        }
        if (filter.cli_error_kind == .not_found_or_stopped) return .not_found_or_stopped;
        if (filter.cli_error_kind == .helper_missing) return .helper_missing;

        const detail = filter.firstCliError();
        if (detail.len > 0) {
            writeErrFmt(arena, cb, "fx: applying copy in sandbox failed: {f}\n", .{text_utils.terminalSafe(detail)});
        } else {
            writeErr(cb, "fx: applying copy in sandbox failed.\n");
        }
        return .failed;
    }
}

/// Shared preamble for `push`, `diff`, and `pull`: checks experimental gate,
/// loads policy, opens provider session, checks readiness, and resolves paths.
const CommandContext = struct {
    owner: []const u8,
    is_agent: bool,
    session: *provider.Session,
    real_cwd: []const u8,
    real_root: []const u8,
    policy: *sandbox_policy.Policy,
    own_prefix: [state.host_prefix_len]u8,
    key: [state.state_key_len]u8,
    box_name: [state.box_name_len]u8,
    helper_script: []const u8,
    helper_sha: [12]u8,
    remote_helper_path: []const u8,
    base_snapshot_id: ?[]const u8,

    fn deinit(self: CommandContext) void {
        self.session.close();
        self.policy.destroy();
    }
};

const ContextOutcome = union(enum) {
    ok: CommandContext,
    exit: u8,
};

fn initCommandContext(
    alloc: Allocator,
    arena: Allocator,
    fx_home: []const u8,
    home: []const u8,
    sandbox_execution_enabled: bool,
    root_opt: ?[]const u8,
    require_copy_consent: bool,
    cb: IoCallbacks,
) !ContextOutcome {
    if (!sandbox_execution_enabled) {
        writeErr(
            cb,
            "fx: sandbox execution is experimental; enable it with: fx config set experimental.sandbox_execution true\n",
        );
        return .{ .exit = 125 };
    }

    const owner_env = io_mod.getenv("FX_SANDBOX_OWNER");
    const is_agent = owner_env != null and owner_env.?.len > 0;
    const owner = state.resolveOwner(owner_env);

    const real_cwd = io_mod.realpathAlloc(arena, ".") catch |err| {
        writeErrFmt(arena, cb, "fx: could not resolve current directory: {s}\n", .{@errorName(err)});
        return .{ .exit = 125 };
    };
    const explicit_root: ?[]const u8 = if (root_opt) |r|
        io_mod.realpathAlloc(arena, r) catch |err| {
            writeErrFmt(arena, cb, "fx: could not resolve root {f}: {s}\n", .{ text_utils.terminalSafe(r), @errorName(err) });
            return .{ .exit = 125 };
        }
    else
        null;
    // Resolve the canonical git worktree toplevel BEFORE checking copy consent
    // so consent covers the exact tree that will be bundled (`vercel-labs/fx/68`).
    const probe_dir = explicit_root orelse real_cwd;
    const git_top = try git_ops.resolveGitToplevel(arena, probe_dir);
    const real_root = git_top orelse (explicit_root orelse findWorktreeRoot(arena, real_cwd));

    const policy = try sandbox_policy.load(alloc, fx_home, home);
    errdefer policy.destroy();
    if (policy.message().len > 0) {
        writeErrFmt(
            arena,
            cb,
            "fx: invalid sandbox config: {f}\n",
            .{text_utils.terminalSafe(policy.message())},
        );
        policy.destroy();
        return .{ .exit = 125 };
    }

    const session = switch (try openProviderOrReport(alloc, arena, policy.provider(), fx_home, home, real_root, cb)) {
        .ok => |s| s,
        .exit => |code| {
            policy.destroy();
            return .{ .exit = code };
        },
    };
    errdefer session.close();

    const auth = switch (try ensureProviderReady(arena, session, cb)) {
        .ok => |a| a,
        .exit => |code| {
            session.close();
            policy.destroy();
            return .{ .exit = code };
        },
    };

    // Refuse system / home / /tmp roots outside git before asking for copy consent (M12).
    if (require_copy_consent and git_top == null and !state.isGitWorktree(real_root)) {
        if (plain.isRefusedRootResolved(arena, real_root, home, io_mod.getenv("TMPDIR"))) {
            reportPlainInspectFailure(arena, cb, real_root, .refused_root);
            session.close();
            policy.destroy();
            return .{ .exit = 125 };
        }
    }

    if (require_copy_consent) {
        var tty_asker = TtyCopyAsker{ .callbacks = cb };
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
            error.Cancelled, error.TerminalHungUp => {
                session.close();
                policy.destroy();
                return .{ .exit = 143 };
            },
        };
        switch (consent_outcome) {
            .allowed => {},
            .refused => |texts| {
                writeErr(cb, texts.display orelse texts.model);
                writeErr(cb, "\n");
                session.close();
                policy.destroy();
                return .{ .exit = 125 };
            },
        }
    }

    const host_id = state.ensureHostId(alloc, fx_home) catch |err| {
        writeErrFmt(arena, cb, "fx: could not initialize sandbox host-id: {s}\n", .{@errorName(err)});
        session.close();
        policy.destroy();
        return .{ .exit = 125 };
    };
    const own_prefix = state.hostPrefix(&host_id);
    const key = state.computeStateKey(&host_id, owner, real_root);
    const box_name = state.computeBoxName(&host_id, key);
    const helper_script = cold_blob.sandbox_helper.slice(0);
    const helper_sha = state.helperSha12(helper_script);
    const remote_helper_path = try arena.print("/tmp/fx-sandbox/helper-{s}.sh", .{&helper_sha});
    const base_snapshot_id = resolveOwnedCreateSnapshot(arena, policy, false, &host_id, auth, cb);

    return .{ .ok = .{
        .owner = owner,
        .is_agent = is_agent,
        .session = session,
        .real_cwd = real_cwd,
        .real_root = real_root,
        .policy = policy,
        .own_prefix = own_prefix,
        .key = key,
        .box_name = box_name,
        .helper_script = helper_script,
        .helper_sha = helper_sha,
        .remote_helper_path = remote_helper_path,
        .base_snapshot_id = base_snapshot_id,
    } };
}

/// Executes `fx sandbox push [--force] [--root <dir>]`.
pub fn executePush(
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

    var force = false;
    var root_opt: ?[]const u8 = null;
    var parser: cli_flags.Parser = .init(builtin_commands.sandbox_options, rest);
    while (parser.next() catch {
        writeErr(cb, "fx sandbox push: unknown flag\nusage: fx sandbox push [--force] [--root <dir>]\n");
        return 2;
    }) |item| switch (item) {
        .positional => {
            writeErr(cb, "fx sandbox push: unexpected argument\nusage: fx sandbox push [--force] [--root <dir>]\n");
            return 2;
        },
        .option => |match| switch (sandbox_flag_ids[match.index].?) {
            .force => force = true,
            .root => {
                const val = match.value orelse {
                    writeErr(cb, "fx sandbox push: --root requires a value\nusage: fx sandbox push [--force] [--root <dir>]\n");
                    return 2;
                };
                if (val.len == 0) {
                    writeErr(cb, "fx sandbox push: --root requires a value\n");
                    return 2;
                }
                root_opt = val;
            },
            else => {
                writeErr(cb, "fx sandbox push: unsupported flag\nusage: fx sandbox push [--force] [--root <dir>]\n");
                return 2;
            },
        },
    };

    const ctx = switch (try initCommandContext(alloc, arena, fx_home, home, sandbox_execution_enabled, root_opt, true, cb)) {
        .ok => |c| c,
        .exit => |code| return code,
    };
    defer ctx.deinit();

    var state_dir = state.openStateDir(fx_home, &ctx.key) catch |err| {
        writeErrFmt(arena, cb, "fx: could not open sandbox state directory: {s}\n", .{@errorName(err)});
        return 125;
    };
    defer state_dir.close();

    var lock = state.StateLock.acquire(&state_dir, true) catch |err| {
        writeErrFmt(arena, cb, "fx: could not acquire sandbox lock: {s}\n", .{@errorName(err)});
        return 125;
    };
    defer lock.release();

    const include_specs = try ctx.policy.includeFor(arena, ctx.real_root);
    const wt_res = try git_ops.inspectWorktree(arena, ctx.real_root, include_specs);
    var wt_opt: ?git_ops.WorktreeInfo = null;
    var plain_opt: ?plain.PlainSnapshot = null;
    switch (wt_res) {
        .ok => |info| {
            if (!std.mem.eql(u8, info.top, ctx.real_root)) {
                writeErrFmt(
                    arena,
                    cb,
                    "fx: resolved git worktree root ({f}) does not match consented root ({f}); refusing to push.\n",
                    .{ text_utils.terminalSafe(info.top), text_utils.terminalSafe(ctx.real_root) },
                );
                return 125;
            }
            wt_opt = info;
        },
        .not_git => {
            if (state.isGitWorktree(ctx.real_root)) {
                writeErrFmt(
                    arena,
                    cb,
                    "fx: {f} has a broken or unreadable .git entry, so fx did not fall back to a plain copy.\n",
                    .{text_utils.terminalSafe(ctx.real_root)},
                );
                return 125;
            }
            const plain_res = try plain.inspectPlainDir(alloc, arena, ctx.real_root, home, include_specs, &state_dir);
            switch (plain_res) {
                .ok => |snap| plain_opt = snap,
                else => {
                    reportPlainInspectFailure(arena, cb, ctx.real_root, plain_res);
                    return 125;
                },
            }
        },
        else => {
            reportGitInspectFailure(arena, cb, ctx.real_root, wt_res, null);
            return 125;
        },
    }

    const own_prefix: []const u8 = &ctx.own_prefix;
    const box_name: []const u8 = &ctx.box_name;
    const helper_sha: []const u8 = &ctx.helper_sha;
    var existing_box = try state.readBoxRecord(arena, &state_dir);
    if (existing_box == null) {
        switch (try prepareFreshBox(alloc, arena, ctx.session, fx_home, own_prefix, &state_dir, box_name, ctx.owner, ctx.real_root, ctx.base_snapshot_id, ctx.policy.vcpus(), ctx.helper_script, helper_sha, ctx.remote_helper_path, cb)) {
            .ok => {},
            .failed => return 125,
            .protocol_failed => return 255,
        }
        existing_box = try state.readBoxRecord(arena, &state_dir);
    } else if (!std.mem.eql(u8, existing_box.?.helper_sha, helper_sha)) {
        switch (try uploadHelper(arena, ctx.session, box_name, ctx.helper_script, ctx.remote_helper_path, cb)) {
            .ok => {},
            .failed => return 125,
            .protocol_failed => return 255,
        }
        var updated = existing_box.?;
        updated.helper_sha = helper_sha;
        updated.used_ms = io_mod.milliTimestamp();
        // Refreshing box.json metadata is best-effort; helper is already uploaded.
        state.writeBoxRecord(alloc, &state_dir, updated) catch {};
    }

    var retried = false;
    while (true) {
        const res = if (wt_opt) |wt|
            try copyWorktree(alloc, arena, ctx.session, &state_dir, box_name, ctx.remote_helper_path, home, wt, force, cb)
        else
            try copyPlainDir(alloc, arena, ctx.session, &state_dir, box_name, ctx.remote_helper_path, plain_opt.?, force, cb);
        switch (res) {
            .copied => {
                if (wt_opt) |wt| {
                    writeErrFmt(arena, cb, "fx: the sandbox copy of {f} matches this machine.\n", .{text_utils.terminalSafe(wt.top)});
                } else {
                    writeErrFmt(arena, cb, "fx: copied {f} to the sandbox (one way).\n", .{text_utils.terminalSafe(plain_opt.?.root)});
                }
                return 0;
            },
            .dirty, .busy, .failed => return 125,
            .protocol_failed => return 255,
            .not_found_or_stopped => {
                if (retried) {
                    writeErr(cb, "fx: sandbox is not available, so push failed.\n");
                    return 125;
                }
                retried = true;
                removeSandboxBestEffort(arena, ctx.session, box_name);
                switch (try prepareFreshBox(alloc, arena, ctx.session, fx_home, own_prefix, &state_dir, box_name, ctx.owner, ctx.real_root, ctx.base_snapshot_id, ctx.policy.vcpus(), ctx.helper_script, helper_sha, ctx.remote_helper_path, cb)) {
                    .ok => {},
                    .failed => return 125,
                    .protocol_failed => return 255,
                }
                continue;
            },
            .helper_missing => {
                if (retried) {
                    writeErr(cb, "fx: sandbox helper is missing, so push failed.\n");
                    return 125;
                }
                retried = true;
                switch (try uploadHelper(arena, ctx.session, box_name, ctx.helper_script, ctx.remote_helper_path, cb)) {
                    .ok => {},
                    .failed => return 125,
                    .protocol_failed => return 255,
                }
                continue;
            },
        }
    }
}

const PatchFetchResult = union(enum) {
    ok: struct {
        patch_bytes: []const u8,
        files: []const []const u8,
        now_tree: []const u8,
    },
    no_box,
    protocol_failed,
    failed,
};

fn fetchSandboxPatch(
    alloc: Allocator,
    arena: Allocator,
    state_dir: *io_mod.VerifiedDir,
    ctx: CommandContext,
    top: []const u8,
    cb: IoCallbacks,
) !PatchFetchResult {
    const existing_box = (try state.readBoxRecord(arena, state_dir)) orelse return .no_box;
    const box_name: []const u8 = existing_box.name;
    const helper_sha: []const u8 = &ctx.helper_sha;

    if (!std.mem.eql(u8, existing_box.helper_sha, helper_sha)) {
        switch (try uploadHelper(arena, ctx.session, box_name, ctx.helper_script, ctx.remote_helper_path, cb)) {
            .ok => {},
            .failed => return .failed,
            .protocol_failed => return .protocol_failed,
        }
        var updated = existing_box;
        updated.helper_sha = helper_sha;
        updated.used_ms = io_mod.milliTimestamp();
        // Best-effort metadata update after helper upload.
        state.writeBoxRecord(alloc, state_dir, updated) catch {};
    }

    var retried_helper = false;
    while (true) {
        const nonce_arr = state.generateNonce();
        const nonce: []const u8 = &nonce_arr;
        const argv = [_][]const u8{ "sh", ctx.remote_helper_path, "patch", nonce, top };
        const res = switch (try ctx.session.execCaptured(arena, box_name, &argv, client_mod.patch_timeout_ms, client_mod.max_patch_stdout_bytes, 512 * 1024)) {
            .ok => |r| r,
            .err => |ce| {
                if (ce.isProtocolOrCrash()) {
                    writeErrFmt(arena, cb, "fx: {f}\n", .{text_utils.terminalSafe(try ce.formatForUser(arena, ctx.session.name()))});
                    return .protocol_failed;
                }
                if (ce == .rpc and (ce.rpc.code == wire.ErrorCode.sandbox_not_found or ce.rpc.code == wire.ErrorCode.sandbox_stopped)) {
                    return .no_box;
                }
                writeErrFmt(arena, cb, "fx: could not read sandbox diff: {f}\n", .{text_utils.terminalSafe(try ce.formatForUser(arena, ctx.session.name()))});
                return .failed;
            },
        };
        defer alloc.free(res.stdout);
        defer alloc.free(res.stderr);

        var filter = markers.StreamFilter.init(nonce);
        defer filter.deinit(alloc);
        const discard = DiscardSink{};
        try filter.feed(alloc, res.stderr, &discard);
        try filter.finish(alloc, &discard);

        if (!retried_helper and filter.cli_error_kind == .helper_missing) {
            retried_helper = true;
            switch (try uploadHelper(arena, ctx.session, box_name, ctx.helper_script, ctx.remote_helper_path, cb)) {
                .ok => {},
                .failed => return .failed,
                .protocol_failed => return .protocol_failed,
            }
            continue;
        }
        if (filter.cli_error_kind == .not_found_or_stopped) return .no_box;
        if (filter.saw_patch_done) {
            var files: std.ArrayList([]const u8) = .empty;
            for (filter.pull_files.items) |line| {
                try files.append(arena, try arena.dupe(u8, line));
            }
            return .{ .ok = .{
                .patch_bytes = try arena.dupe(u8, res.stdout),
                .files = try files.toOwnedSlice(arena),
                .now_tree = try arena.dupe(u8, filter.patchTree()),
            } };
        }
        const detail = filter.firstCliError();
        if (detail.len > 0) {
            writeErrFmt(arena, cb, "fx: {f}\n", .{text_utils.terminalSafe(detail)});
        } else {
            writeErr(cb, "fx: could not read changes from the sandbox.\n");
        }
        return .failed;
    }
}

/// Executes `fx sandbox diff [--root <dir>]`.
pub fn executeDiff(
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

    var root_opt: ?[]const u8 = null;
    var parser: cli_flags.Parser = .init(builtin_commands.sandbox_options, rest);
    while (parser.next() catch {
        writeErr(cb, "fx sandbox diff: unknown flag\nusage: fx sandbox diff [--root <dir>]\n");
        return 2;
    }) |item| switch (item) {
        .positional => {
            writeErr(cb, "fx sandbox diff: unexpected argument\nusage: fx sandbox diff [--root <dir>]\n");
            return 2;
        },
        .option => |match| switch (sandbox_flag_ids[match.index].?) {
            .root => {
                const val = match.value orelse {
                    writeErr(cb, "fx sandbox diff: --root requires a value\nusage: fx sandbox diff [--root <dir>]\n");
                    return 2;
                };
                if (val.len == 0) {
                    writeErr(cb, "fx sandbox diff: --root requires a value\n");
                    return 2;
                }
                root_opt = val;
            },
            else => {
                writeErr(cb, "fx sandbox diff: unsupported flag\nusage: fx sandbox diff [--root <dir>]\n");
                return 2;
            },
        },
    };

    const ctx = switch (try initCommandContext(alloc, arena, fx_home, home, sandbox_execution_enabled, root_opt, false, cb)) {
        .ok => |c| c,
        .exit => |code| return code,
    };
    defer ctx.deinit();

    const include_specs = try ctx.policy.includeFor(arena, ctx.real_root);
    const wt_res = try git_ops.inspectWorktree(arena, ctx.real_root, include_specs);
    const wt = switch (wt_res) {
        .ok => |info| info,
        else => {
            reportGitInspectFailure(arena, cb, ctx.real_root, wt_res, "diff");
            return 125;
        },
    };

    var state_dir = state.openStateDir(fx_home, &ctx.key) catch |err| {
        writeErrFmt(arena, cb, "fx: could not open sandbox state directory: {s}\n", .{@errorName(err)});
        return 125;
    };
    defer state_dir.close();

    var lock = state.StateLock.acquire(&state_dir, false) catch |err| {
        writeErrFmt(arena, cb, "fx: could not acquire sandbox lock: {s}\n", .{@errorName(err)});
        return 125;
    };
    defer lock.release();

    const fetched = try fetchSandboxPatch(alloc, arena, &state_dir, ctx, wt.top, cb);
    switch (fetched) {
        .no_box => {
            writeErrFmt(arena, cb, "fx: no sandbox exists for {f}, so there is nothing to diff.\n", .{text_utils.terminalSafe(wt.top)});
            return 125;
        },
        .protocol_failed => return 255,
        .failed => return 125,
        .ok => |info| {
            if (info.files.len == 0 or info.patch_bytes.len == 0) {
                writeErr(cb, "fx: the sandbox copy has no changes since the last copy.\n");
                return 0;
            }
            const safe_diff = try sanitizeDiffForDisplay(arena, info.patch_bytes);
            try cb.write_stdout(cb.ctx, safe_diff);
            return 0;
        },
    }
}

/// Sanitizes sandbox-controlled diff output against terminal control/escape
/// injection (`vercel-labs/fx/196`, e.g. OSC52 clipboard overwrite, ANSI CSI,
/// C1 8-bit/UTF-8 controls, bare CR, and Unicode Bidi overrides) while keeping
/// ordinary printable UTF-8 diff lines (`\n`, `\t`) intact.
pub fn sanitizeDiffForDisplay(arena: Allocator, raw: []const u8) Allocator.Error![]const u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    var i: usize = 0;
    while (i < raw.len) {
        const b = raw[i];
        if (b == '\n' or b == '\t') {
            out.writer.writeByte(b) catch return error.OutOfMemory;
            i += 1;
        } else if (b < 0x20 or b == 0x7f) {
            out.writer.print("\\x{x:0>2}", .{b}) catch return error.OutOfMemory;
            i += 1;
        } else if (b < 0x80) {
            out.writer.writeByte(b) catch return error.OutOfMemory;
            i += 1;
        } else {
            const seq_len = std.unicode.utf8ByteSequenceLength(b) catch 0;
            if (seq_len >= 2 and i + seq_len <= raw.len) {
                const cp: u21 = switch (seq_len) {
                    2 => std.unicode.utf8Decode2(raw[i..][0..2].*) catch 0,
                    3 => std.unicode.utf8Decode3(raw[i..][0..3].*) catch 0,
                    4 => std.unicode.utf8Decode4(raw[i..][0..4].*) catch 0,
                    else => 0,
                };
                const is_c1 = cp >= 0x80 and cp <= 0x9f;
                const is_bidi = (cp >= 0x202a and cp <= 0x202e) or (cp >= 0x2066 and cp <= 0x2069);
                if (cp >= 0x80 and !is_c1 and !is_bidi) {
                    out.writer.writeAll(raw[i .. i + seq_len]) catch return error.OutOfMemory;
                    i += seq_len;
                    continue;
                }
                for (raw[i .. i + seq_len]) |esc_b| {
                    out.writer.print("\\x{x:0>2}", .{esc_b}) catch return error.OutOfMemory;
                }
                i += seq_len;
            } else {
                out.writer.print("\\x{x:0>2}", .{b}) catch return error.OutOfMemory;
                i += 1;
            }
        }
    }
    return out.written();
}

/// Executes `fx sandbox pull [--root <dir>] [--to <dir>] [<path>...]`.
pub fn executePull(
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

    var force = false;
    var root_opt: ?[]const u8 = null;
    var to_opt: ?[]const u8 = null;
    var pull_paths: std.ArrayList([]const u8) = .empty;

    var parser: cli_flags.Parser = .init(builtin_commands.sandbox_options, rest);
    while (parser.next() catch {
        writeErr(cb, "fx sandbox pull: unknown flag\nusage: fx sandbox pull [--force] [--to <dir>] [<path>...]\n");
        return 2;
    }) |item| switch (item) {
        .positional => |pos| try pull_paths.append(arena, pos),
        .option => |match| switch (sandbox_flag_ids[match.index].?) {
            .force => force = true,
            .root => {
                const val = match.value orelse {
                    writeErr(cb, "fx sandbox pull: --root requires a value\nusage: fx sandbox pull [--force] [--to <dir>] [<path>...]\n");
                    return 2;
                };
                if (val.len == 0) {
                    writeErr(cb, "fx sandbox pull: --root requires a value\n");
                    return 2;
                }
                root_opt = val;
            },
            .to => {
                const val = match.value orelse {
                    writeErr(cb, "fx sandbox pull: --to requires a value\nusage: fx sandbox pull [--force] [--to <dir>] [<path>...]\n");
                    return 2;
                };
                if (val.len == 0) {
                    writeErr(cb, "fx sandbox pull: --to requires a value\n");
                    return 2;
                }
                to_opt = val;
            },
            else => {
                writeErr(cb, "fx sandbox pull: unsupported flag\nusage: fx sandbox pull [--force] [--to <dir>] [<path>...]\n");
                return 2;
            },
        },
    };

    if (to_opt != null and pull_paths.items.len == 0) {
        writeErr(cb, "fx sandbox pull: --to requires at least one path\nusage: fx sandbox pull [--force] [--to <dir>] [<path>...]\n");
        return 2;
    }

    const ctx = switch (try initCommandContext(alloc, arena, fx_home, home, sandbox_execution_enabled, root_opt, false, cb)) {
        .ok => |c| c,
        .exit => |code| return code,
    };
    defer ctx.deinit();

    var state_dir = state.openStateDir(fx_home, &ctx.key) catch |err| {
        writeErrFmt(arena, cb, "fx: could not open sandbox state directory: {s}\n", .{@errorName(err)});
        return 125;
    };
    defer state_dir.close();

    var lock = state.StateLock.acquire(&state_dir, true) catch |err| {
        writeErrFmt(arena, cb, "fx: could not acquire sandbox lock: {s}\n", .{@errorName(err)});
        return 125;
    };
    defer lock.release();

    // Path pull mode: `fx sandbox pull [--force] <path>... [--to <dir>]` (works for git and non-git).
    if (pull_paths.items.len > 0) {
        const dest_dir = if (to_opt) |d|
            if (std.Io.Dir.path.isAbsolute(d)) d else try std.Io.Dir.path.join(arena, &.{ ctx.real_cwd, d })
        else
            ctx.real_cwd;
        const ok = try pullArchivePaths(alloc, arena, &state_dir, ctx, ctx.real_cwd, dest_dir, pull_paths.items, false, force, cb);
        return if (ok) 0 else 125;
    }

    // Plain `fx sandbox pull`: apply sandbox git patch with hardened git + copy bring_back paths.
    const include_specs = try ctx.policy.includeFor(arena, ctx.real_root);
    const wt_res = try git_ops.inspectWorktree(arena, ctx.real_root, include_specs);
    const wt = switch (wt_res) {
        .ok => |info| info,
        else => {
            reportGitInspectFailure(arena, cb, ctx.real_root, wt_res, "pull");
            return 125;
        },
    };

    const fetched = try fetchSandboxPatch(alloc, arena, &state_dir, ctx, wt.top, cb);
    const patch_info = switch (fetched) {
        .no_box => {
            writeErrFmt(arena, cb, "fx: no sandbox exists for {f}, so there is nothing to pull.\n", .{text_utils.terminalSafe(wt.top)});
            return 125;
        },
        .protocol_failed => return 255,
        .failed => return 125,
        .ok => |info| info,
    };

    if (patch_info.files.len > 0 and patch_info.patch_bytes.len > 0) {
        const apply_res = try git_ops.applyPatchHardened(arena, wt.top, patch_info.patch_bytes);
        switch (apply_res) {
            .applied => {
                writeErrFmt(arena, cb, "fx: applied sandbox changes to {f}:\n", .{text_utils.terminalSafe(wt.top)});
                for (patch_info.files) |line| {
                    const clean = replaceTabsWithSpace(arena, line);
                    writeErrFmt(arena, cb, "  {f}\n", .{text_utils.terminalSafe(clean)});
                }
            },
            .conflict => |stderr_text| {
                var line_it = std.mem.splitScalar(u8, stderr_text, '\n');
                while (line_it.next()) |raw_line| {
                    const line = std.mem.trimEnd(u8, raw_line, "\r");
                    if (line.len == 0) continue;
                    writeErrFmt(arena, cb, "{f}\n", .{text_utils.terminalSafe(line)});
                }
                writeErrFmt(
                    arena,
                    cb,
                    "fx: the patch does not apply cleanly to {f}; nothing changed. See it with fx sandbox diff.\n",
                    .{text_utils.terminalSafe(wt.top)},
                );
                return 125;
            },
            .unsafe_patch => |reason| {
                writeErrFmt(
                    arena,
                    cb,
                    "fx: refused unsafe sandbox patch ({s}); nothing changed. See it with fx sandbox diff.\n",
                    .{reason},
                );
                return 125;
            },
            .refused => |reason| {
                writeErrFmt(
                    arena,
                    cb,
                    "fx: hardened git refused to apply patch in {f} ({s}); nothing changed.\n",
                    .{ text_utils.terminalSafe(wt.top), @tagName(reason) },
                );
                return 125;
            },
            .git_failed => |stderr_text| {
                writeErrFmt(
                    arena,
                    cb,
                    "fx: failed to apply patch in {f}: {f}\n",
                    .{ text_utils.terminalSafe(wt.top), text_utils.terminalSafe(firstNonEmptyLine(stderr_text)) },
                );
                return 125;
            },
        }

        // CAS-mark the sandbox marker as pulled so the next run is unblocked.
        const box_rec = (try state.readBoxRecord(arena, &state_dir)).?;
        const mark_nonce = state.generateNonce();
        const mark_argv = [_][]const u8{
            "sh",
            ctx.remote_helper_path,
            "mark",
            &mark_nonce,
            wt.top,
            patch_info.now_tree,
        };
        const mark_res = ctx.session.execCaptured(arena, box_rec.name, &mark_argv, client_mod.apply_timeout_ms, 64 * 1024, 64 * 1024) catch null;
        var mark_ok = false;
        if (mark_res) |mres| {
            switch (mres) {
                .ok => |mr| {
                    defer alloc.free(mr.stdout);
                    defer alloc.free(mr.stderr);
                    var mf = markers.StreamFilter.init(&mark_nonce);
                    defer mf.deinit(alloc);
                    const discard = DiscardSink{};
                    // Parsing mark response is best-effort; if it fails, mark_ok stays false and copied.json is forgotten below.
                    if (mf.feed(alloc, mr.stderr, &discard)) |_| {
                        mf.finish(alloc, &discard) catch {}; // Same best-effort fallback: mark_ok stays false.
                    } else |_| {}
                    mark_ok = mf.saw_marked and mf.marked_ok;
                },
                .err => {},
            }
        }

        // Refresh copied.json if the Mac's new tree matches the pulled sandbox tree
        // (so the next run is a 1-call warm run); otherwise forget copied.json so
        // the next run copies any unpushed non-conflicting Mac edits to the sandbox.
        const after_res = try git_ops.inspectWorktree(arena, wt.top, include_specs);
        if (mark_ok and after_res == .ok and std.mem.eql(u8, after_res.ok.tree_oid, patch_info.now_tree)) {
            const prev_gen = if (try state.readCopiedRecord(arena, &state_dir)) |prev| prev.generation else 0;
            const rec: state.CopiedRecord = .{
                .generation = prev_gen,
                .sha = after_res.ok.head_sha,
                .tree = after_res.ok.tree_oid,
                .includes_hash = &after_res.ok.includes_hash,
            };
            // Updating copied.json after a clean pull is best-effort; a miss only triggers one sync check.
            state.writeCopiedRecord(alloc, &state_dir, rec) catch {};
        } else {
            state.forgetCopiedRecord(&state_dir);
        }
    } else {
        writeErr(cb, "fx: the sandbox copy has no git changes since the last copy.\n");
    }

    // Also copy configured `bring_back` paths (never copied automatically after runs, D10).
    const bring_back = try ctx.policy.bringBackFor(arena, wt.top);
    if (bring_back.len > 0) {
        if (!try pullArchivePaths(alloc, arena, &state_dir, ctx, wt.top, wt.top, bring_back, true, true, cb)) {
            return 125;
        }
    }
    return 0;
}

fn pullArchivePaths(
    alloc: Allocator,
    arena: Allocator,
    state_dir: *io_mod.VerifiedDir,
    ctx: CommandContext,
    remote_base_dir: []const u8,
    local_dest_dir: []const u8,
    paths: []const []const u8,
    optional: bool,
    allow_overwrite: bool,
    cb: IoCallbacks,
) !bool {
    const existing_box = (try state.readBoxRecord(arena, state_dir)) orelse {
        writeErrFmt(arena, cb, "fx: no sandbox exists for {f}, so there is nothing to pull.\n", .{text_utils.terminalSafe(ctx.real_root)});
        return false;
    };
    const box_name: []const u8 = existing_box.name;
    const helper_sha: []const u8 = &ctx.helper_sha;

    // Validate every requested path locally before invoking the sandbox helper.
    for (paths) |p| {
        _ = archive.sanitizeEntryPath(arena, p) catch {
            writeErrFmt(arena, cb, "fx: unsafe pull path: {f}\n", .{text_utils.terminalSafe(p)});
            return false;
        };
    }

    if (!std.mem.eql(u8, existing_box.helper_sha, helper_sha)) {
        if (try uploadHelper(arena, ctx.session, box_name, ctx.helper_script, ctx.remote_helper_path, cb) != .ok) {
            return false;
        }
        var updated = existing_box;
        updated.helper_sha = helper_sha;
        updated.used_ms = io_mod.milliTimestamp();
        // Best-effort metadata refresh after uploading helper.
        state.writeBoxRecord(alloc, state_dir, updated) catch {};
    }

    const nonce_arr = state.generateNonce();
    const nonce: []const u8 = &nonce_arr;
    const remote_tar = try arena.print("/tmp/fx-sandbox/out/{s}.tgz", .{nonce});
    var tar_argv: std.ArrayList([]const u8) = .empty;
    try tar_argv.appendSlice(arena, &.{
        "sh",
        ctx.remote_helper_path,
        "tar",
        nonce,
        remote_base_dir,
        remote_tar,
        if (optional) "1" else "0",
    });
    try tar_argv.appendSlice(arena, paths);

    const tar_res = switch (try ctx.session.execCaptured(arena, box_name, tar_argv.items, client_mod.tar_timeout_ms, 512 * 1024, 512 * 1024)) {
        .ok => |r| r,
        .err => |ce| {
            writeErrFmt(arena, cb, "fx: could not archive files in sandbox: {f}\n", .{text_utils.terminalSafe(try ce.formatForUser(arena, ctx.session.name()))});
            return false;
        },
    };
    defer alloc.free(tar_res.stdout);
    defer alloc.free(tar_res.stderr);

    var filter = markers.StreamFilter.init(nonce);
    defer filter.deinit(alloc);
    const discard = DiscardSink{};
    try filter.feed(alloc, tar_res.stderr, &discard);
    try filter.finish(alloc, &discard);

    if (!filter.saw_tar_done) {
        const detail = filter.firstCliError();
        if (detail.len > 0) {
            writeErrFmt(arena, cb, "fx: {f}\n", .{text_utils.terminalSafe(detail)});
        } else {
            writeErr(cb, "fx: could not archive requested files in the sandbox.\n");
        }
        return false;
    }

    const got_remote_path = filter.tarRemotePath();
    if (got_remote_path.len == 0) {
        // Optional bring_back paths were not present in sandbox yet.
        return true;
    }

    defer {
        // Best-effort cleanup of the remote temporary tarball after download.
        const rm_argv = [_][]const u8{ "sh", ctx.remote_helper_path, "rmtmp", got_remote_path };
        if (ctx.session.execCaptured(arena, box_name, &rm_argv, client_mod.remove_timeout_ms, 4096, 4096)) |rm_res| {
            switch (rm_res) {
                .ok => |r| {
                    alloc.free(r.stdout);
                    alloc.free(r.stderr);
                },
                .err => {},
            }
        } else |_| {}
    }

    const zio = io_mod.getIo();
    const scratch_dir = git_ops.createPrivateTempDir(arena) catch |err| {
        writeErrFmt(arena, cb, "fx: could not create temp dir for pull: {s}\n", .{@errorName(err)});
        return false;
    };
    // Best-effort cleanup of local temporary tarball after extraction.
    defer std.Io.Dir.cwd().deleteTree(zio, scratch_dir) catch {};

    const local_tgz = try std.Io.Dir.path.join(arena, &.{ scratch_dir, "pull.tgz" });
    switch (try ctx.session.download(arena, box_name, got_remote_path, local_tgz)) {
        .ok => {},
        .err => |ce| {
            writeErrFmt(
                arena,
                cb,
                "fx: downloading files from sandbox failed: {f}\n",
                .{text_utils.terminalSafe(try ce.formatForUser(arena, ctx.session.name()))},
            );
            return false;
        },
    }

    var tgz_file = std.Io.Dir.openFileAbsolute(zio, local_tgz, .{}) catch |err| {
        writeErrFmt(arena, cb, "fx: could not open downloaded archive: {s}\n", .{@errorName(err)});
        return false;
    };
    defer tgz_file.close(zio);
    const gz_bytes = io_mod.readFileToEnd(arena, &tgz_file, archive.max_archive_bytes) catch |err| {
        writeErrFmt(arena, cb, "fx: could not read downloaded archive: {s}\n", .{@errorName(err)});
        return false;
    };

    const count = archive.extractGzipTarSafe(alloc, gz_bytes, local_dest_dir, paths, allow_overwrite) catch |err| {
        if (err == error.FileAlreadyExists) {
            writeErr(
                cb,
                "fx: refusing to overwrite existing files on this machine; nothing changed. Re-run with fx sandbox pull --force <path> to overwrite.\n",
            );
        } else {
            writeErrFmt(arena, cb, "fx: refused unsafe or corrupt archive from sandbox ({s}).\n", .{@errorName(err)});
        }
        return false;
    };
    writeErrFmt(
        arena,
        cb,
        "fx: copied {d} {s} into {f}.\n",
        .{ count, if (count == 1) "file" else "files", text_utils.terminalSafe(local_dest_dir) },
    );
    return true;
}

test "sanitizeDiffForDisplay escapes ANSI, OSC52, C1, raw 8-bit C1, Bidi, and CR while keeping normal diffs intact (fx/196)" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const normal = "diff --git a/f.txt b/f.txt\n@@ -1 +1 @@\n-old\tval\n+new\tval\n";
    try std.testing.expectEqualStrings(normal, try sanitizeDiffForDisplay(arena, normal));

    const malicious = "+hello \x1b]52;c;cHduZWQ=\x07 \x1b[31mred\x1b[0m \xc2\x9b31m \x9d52;c;x\x9c \rFAKE\n";
    const sanitized = try sanitizeDiffForDisplay(arena, malicious);
    try std.testing.expectEqual(@as(?usize, null), std.mem.findScalar(u8, sanitized, 0x1b));
    try std.testing.expectEqual(@as(?usize, null), std.mem.findScalar(u8, sanitized, 0x07));
    try std.testing.expectEqual(@as(?usize, null), std.mem.findScalar(u8, sanitized, '\r'));
    try std.testing.expectEqual(@as(?usize, null), std.mem.findScalar(u8, sanitized, 0x9d));
    try std.testing.expectEqual(@as(?usize, null), std.mem.find(u8, sanitized, "\xc2\x9b"));
    try std.testing.expect(std.mem.find(u8, sanitized, "\\x1b]52;c;cHduZWQ=\\x07") != null);
    try std.testing.expect(std.mem.find(u8, sanitized, "\\x0dFAKE\n") != null);
}
