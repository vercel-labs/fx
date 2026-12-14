//! Base snapshot lifecycle through the fx sandbox protocol
//! (`tests/tla/sandbox/SandboxBase.tla`).
//!
//! Commands:
//! - `fx sandbox snapshot save [--root <dir>]`: snapshots this worktree's sandbox
//!   (`snapshot/create` with `stop: true, expiration: "0"`), removes the stopped
//!   builder sandbox without `deleteOrphanSnapshots`, atomically writes `"snapshot"`
//!   into `~/.fx/sandbox/config.json`, and removes the previous base via
//!   `snapshot/remove` only when it belongs to this host, provider, and project.
//! - `fx sandbox snapshot remove` (alias `rm`): removes the saved base via
//!   `snapshot/remove` only when it belongs to this host, provider, and project,
//!   and clears `"snapshot"` from `~/.fx/sandbox/config.json`.
const std = @import("std");
const builtin_commands = @import("../../builtins/commands.zig");
const cli_flags = @import("../cli/cli_flags.zig");
const io_mod = @import("../shared/io.zig");
const text_utils = @import("../shared/text_utils.zig");
const runner_config = @import("../runner/config.zig");
const copy_writer = @import("../runner/copy_writer.zig");
const sandbox_policy = @import("../runner/policy.zig");
const git_ops = @import("git_ops.zig");
const wire = @import("protocol_wire.zig");
const client_mod = @import("provider_client.zig");
const state = @import("state.zig");
const sync = @import("sync.zig");

const Allocator = std.mem.Allocator;
const IoCallbacks = sync.IoCallbacks;

pub const SnapshotSelection = union(enum) {
    none,
    use: []const u8,
    foreign: []const u8,
};

/// Pure selector for `sandbox/create` (`tests/tla/sandbox/SandboxBase.tla`
/// NoForeignSnapshotCreate). Returns `.use` only when the saved snapshot
/// belongs to this host, provider, and destination/org/project.
pub fn selectCreateSnapshot(
    saved: ?runner_config.BaseSnapshot,
    no_snapshot: bool,
    host_id: []const u8,
    provider_spec: []const u8,
    auth: wire.AuthStatusResult,
) SnapshotSelection {
    if (no_snapshot) return .none;
    const snap = saved orelse return .none;
    if (snap.belongsTo(host_id, provider_spec, auth.destination, auth.org_id, auth.project_id)) {
        return .{ .use = snap.id };
    }
    return .{ .foreign = snap.id };
}

/// Pure ownership decision for deleting a previous base snapshot on replacement
/// (`tests/tla/sandbox/SandboxBase.tla` ReplacedOwnBaseRemoved, NoForeignSnapshotCreate).
pub fn shouldRemoveOldSnapshot(
    previous: ?runner_config.BaseSnapshot,
    new_id: []const u8,
    host_id: []const u8,
    provider_spec: []const u8,
    auth: wire.AuthStatusResult,
) ?[]const u8 {
    const old = previous orelse return null;
    if (std.mem.eql(u8, old.id, new_id)) return null;
    if (!old.belongsTo(host_id, provider_spec, auth.destination, auth.org_id, auth.project_id)) return null;
    return old.id;
}

/// Formats a byte count in human-readable IEC units (e.g. `1.5 GiB`, `818 MiB`).
pub fn formatBytes(arena: Allocator, bytes: u64) Allocator.Error![]const u8 {
    const gib: u64 = 1024 * 1024 * 1024;
    const mib: u64 = 1024 * 1024;
    const kib: u64 = 1024;
    if (bytes >= gib) {
        const tenths = (bytes * 10 + gib / 2) / gib;
        return arena.print("{d}.{d} GiB", .{ tenths / 10, tenths % 10 });
    }
    if (bytes >= mib) {
        const rounded = (bytes + mib / 2) / mib;
        return arena.print("{d} MiB", .{rounded});
    }
    if (bytes >= kib) {
        const rounded = (bytes + kib / 2) / kib;
        return arena.print("{d} KiB", .{rounded});
    }
    return arena.print("{d} B", .{bytes});
}

/// Executes `fx sandbox snapshot save [--root <dir>]`.
pub fn executeSave(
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
        sync.writeErr(cb, "fx sandbox snapshot save: unknown flag\nusage: fx sandbox snapshot save [--root <dir>]\n");
        return 2;
    }) |item| switch (item) {
        .positional => {
            sync.writeErr(cb, "fx sandbox snapshot save: unexpected argument\nusage: fx sandbox snapshot save [--root <dir>]\n");
            return 2;
        },
        .option => |match| switch (sync.sandbox_flag_ids[match.index].?) {
            .root => root_opt = match.value,
            else => {
                sync.writeErr(cb, "fx sandbox snapshot save: unsupported flag\nusage: fx sandbox snapshot save [--root <dir>]\n");
                return 2;
            },
        },
    };

    if (!sandbox_execution_enabled) {
        sync.writeErr(
            cb,
            "fx: sandbox execution is experimental; enable it with: fx config set experimental.sandbox_execution true\n",
        );
        return 125;
    }

    const raw_root = root_opt orelse ".";
    const real_cwd = io_mod.realpathAlloc(arena, raw_root) catch |err| {
        if (err == error.FileNotFound) {
            sync.writeErrFmt(arena, cb, "fx: folder '{f}' does not exist.\n", .{text_utils.terminalSafe(raw_root)});
        } else {
            sync.writeErrFmt(arena, cb, "fx: could not resolve folder '{f}': {s}\n", .{ text_utils.terminalSafe(raw_root), @errorName(err) });
        }
        return 125;
    };
    const git_top = try git_ops.resolveGitToplevel(arena, real_cwd);
    const real_root = git_top orelse sync.findWorktreeRoot(arena, real_cwd);

    const policy = try sandbox_policy.load(alloc, fx_home, home);
    defer policy.destroy();
    if (policy.message().len > 0) {
        sync.writeErrFmt(arena, cb, "fx: invalid sandbox config: {f}\n", .{text_utils.terminalSafe(policy.message())});
        return 125;
    }
    const provider_spec = policy.provider();

    const session = switch (try sync.openProviderOrReport(alloc, arena, provider_spec, fx_home, home, real_root, cb)) {
        .ok => |s| s,
        .exit => |code| return code,
    };
    defer session.close();

    const auth = switch (try sync.ensureProviderReady(arena, session, cb)) {
        .ok => |a| a,
        .exit => |code| return code,
    };

    if (!session.hasFeature(.snapshot)) {
        sync.writeErrFmt(
            arena,
            cb,
            "fx: {f} has no snapshots, so it cannot save a base\n",
            .{text_utils.terminalSafe(session.name())},
        );
        return 125;
    }

    const host_id = state.ensureHostId(alloc, fx_home) catch |err| {
        sync.writeErrFmt(arena, cb, "fx: could not initialize sandbox host-id: {s}\n", .{@errorName(err)});
        return 125;
    };
    const owner = state.resolveOwner(io_mod.getenv("FX_SANDBOX_OWNER"));
    const key = state.computeStateKey(&host_id, owner, real_root);

    var state_dir = state.openStateDir(fx_home, &key) catch |err| {
        sync.writeErrFmt(arena, cb, "fx: could not open sandbox state directory: {s}\n", .{@errorName(err)});
        return 125;
    };
    defer state_dir.close();

    var lock = state.StateLock.acquire(&state_dir, true) catch |err| {
        sync.writeErrFmt(arena, cb, "fx: could not acquire sandbox lock: {s}\n", .{@errorName(err)});
        return 125;
    };
    defer lock.release();

    const box_rec = (try state.readBoxRecord(arena, &state_dir)) orelse {
        sync.writeErr(
            cb,
            "fx: no sandbox exists for this worktree. Start and set up one with fx sandbox run --no-copy first.\n",
        );
        return 125;
    };

    // 0. If `pending_remove` is already at cap, try to drain it before creating a new
    //    snapshot; if it stays full, refuse so no old snapshot ID is ever dropped (R3.8).
    if (policy.snapshot()) |existing_snap| {
        if (existing_snap.belongsTo(&host_id, provider_spec, auth.destination, auth.org_id, auth.project_id) and
            existing_snap.pending_remove.len >= runner_config.max_pending_remove)
        {
            var remaining: std.ArrayList([]const u8) = .empty;
            for (existing_snap.pending_remove) |pid| {
                switch (try session.snapshotRemove(arena, pid)) {
                    .ok => {},
                    .err => try remaining.append(arena, pid),
                }
            }
            if (remaining.items.len < existing_snap.pending_remove.len) {
                var drained = existing_snap;
                drained.pending_remove = remaining.items;
                var drain_cancel = std.atomic.Value(bool).init(false);
                _ = copy_writer.setSnapshot(arena, .{ .fx_home = fx_home, .home = home }, drained, &drain_cancel);
            }
            if (remaining.items.len >= runner_config.max_pending_remove) {
                sync.writeErr(
                    cb,
                    "fx: too many old base snapshots are still waiting to be removed; resolve the removal error or run fx sandbox snapshot remove first.\n",
                );
                return 125;
            }
        }
    }

    // 1. Create the base snapshot with stop=true and expiration="0" (forever).
    //    On failure, config.json and the old base remain untouched (`SandboxBase.tla` FailedSetupKeepsOldBase).
    const created = switch (try session.snapshotCreate(arena, box_rec.name, true, "0")) {
        .ok => |r| r,
        .err => |ce| {
            const msg = try ce.formatForUser(arena, session.name());
            sync.writeErrFmt(arena, cb, "fx: could not save base snapshot: {f}\n", .{text_utils.terminalSafe(msg)});
            return if (ce.isProtocolOrCrash()) 255 else 125;
        },
    };

    // 2. Delete the stopped builder sandbox WITHOUT `--delete-orphan-snapshots`
    //    so Vercel does not delete the newly saved base snapshot, and drop local
    //    box state so the next run creates a fresh box from the new base.
    _ = try session.remove(arena, &.{box_rec.name}, false, client_mod.remove_timeout_ms);
    // Best-effort cleanup of local builder box state; missing files are already clean.
    state_dir.dir.deleteFile(io_mod.getIo(), "box.json") catch {};
    state.forgetCopiedRecord(&state_dir);
    // Best-effort cleanup of plain manifest; missing file is already clean.
    state_dir.dir.deleteFile(io_mod.getIo(), "sent.json") catch {};

    // 3. Atomically record the new snapshot in `~/.fx/sandbox/config.json` under `config.lock`.
    //    If saving config fails (e.g. lock busy or symlink refused), remove the newly created
    //    snapshot so it is never left orphaned on the provider.
    var new_base: runner_config.BaseSnapshot = .{
        .id = created.snapshot,
        .host_id = &host_id,
        .provider = provider_spec,
        .destination = auth.destination orelse "",
        .org_id = auth.org_id,
        .project_id = auth.project_id,
        .created_ms = io_mod.milliTimestamp(),
        .size_bytes = created.size_bytes,
    };
    var cancel = std.atomic.Value(bool).init(false);
    const swap = copy_writer.setSnapshot(arena, .{ .fx_home = fx_home, .home = home }, new_base, &cancel);
    const previous: ?runner_config.BaseSnapshot = switch (swap) {
        .ok => |prev| prev,
        .refused => |msg| {
            // Best-effort cleanup of the newly created snapshot on config refusal so no orphan remains.
            _ = session.snapshotRemove(arena, created.snapshot) catch {};
            sync.writeErrFmt(arena, cb, "fx: {f}\n", .{text_utils.terminalSafe(msg)});
            return 125;
        },
        .lock_busy => {
            // Best-effort cleanup of the newly created snapshot on config lock timeout so no orphan remains.
            _ = session.snapshotRemove(arena, created.snapshot) catch {};
            sync.writeErr(cb, "fx: sandbox config is busy; try saving the base snapshot again.\n");
            return 125;
        },
        .cancelled => {
            // Best-effort cleanup of the newly created snapshot on cancellation so no orphan remains.
            _ = session.snapshotRemove(arena, created.snapshot) catch {};
            return 143;
        },
        .io_failed => |msg| {
            // Best-effort cleanup of the newly created snapshot on I/O failure so no orphan remains.
            _ = session.snapshotRemove(arena, created.snapshot) catch {};
            sync.writeErrFmt(arena, cb, "fx: {f}\n", .{text_utils.terminalSafe(msg)});
            return 125;
        },
    };

    // 4. Remove the previous base snapshot (and any prior pending removals) ONLY
    //    when owned by this host, provider, and destination/org/project
    //    (`SandboxBase.tla` ReplacedOwnBaseRemoved). Any ID whose removal fails
    //    is kept in `pending_remove` so the next `snapshot save` or `remove` cleans it up.
    var to_remove: std.ArrayList([]const u8) = .empty;
    if (shouldRemoveOldSnapshot(previous, created.snapshot, &host_id, provider_spec, auth)) |old_id| {
        try to_remove.append(arena, old_id);
    }
    if (previous) |prev| {
        if (prev.belongsTo(&host_id, provider_spec, auth.destination, auth.org_id, auth.project_id)) {
            for (prev.pending_remove) |pid| {
                if (std.mem.eql(u8, pid, created.snapshot)) continue;
                var dup = false;
                for (to_remove.items) |existing| {
                    if (std.mem.eql(u8, existing, pid)) {
                        dup = true;
                        break;
                    }
                }
                if (!dup and to_remove.items.len < runner_config.max_pending_remove) {
                    try to_remove.append(arena, pid);
                }
            }
        }
    }

    var still_pending: std.ArrayList([]const u8) = .empty;
    for (to_remove.items) |old_id| {
        switch (try session.snapshotRemove(arena, old_id)) {
            .ok => {},
            .err => |ce| {
                if (still_pending.items.len < runner_config.max_pending_remove) {
                    try still_pending.append(arena, old_id);
                }
                const msg = try ce.formatForUser(arena, session.name());
                sync.writeErrFmt(
                    arena,
                    cb,
                    "fx: warning: saved new base {f}, but could not remove old base {f} (kept for retry): {f}\n",
                    .{
                        text_utils.terminalSafe(created.snapshot),
                        text_utils.terminalSafe(old_id),
                        text_utils.terminalSafe(msg),
                    },
                );
            },
        }
    }
    if (still_pending.items.len > 0) {
        new_base.pending_remove = still_pending.items;
        _ = copy_writer.setSnapshot(arena, .{ .fx_home = fx_home, .home = home }, new_base, &cancel);
    }

    const line = if (created.size_bytes) |sz| blk: {
        const size_str = try formatBytes(arena, sz);
        break :blk try arena.print(
            "fx: base saved: {f} ({f}, {s})\n",
            .{ text_utils.terminalSafe(created.snapshot), text_utils.terminalSafe(session.name()), size_str },
        );
    } else try arena.print(
        "fx: base saved: {f} ({f})\n",
        .{ text_utils.terminalSafe(created.snapshot), text_utils.terminalSafe(session.name()) },
    );
    try cb.write_stdout(cb.ctx, line);
    return 0;
}

/// Executes `fx sandbox snapshot remove` (alias `rm`).
pub fn executeRemove(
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

    if (rest.len > 0) {
        sync.writeErr(cb, "fx sandbox snapshot remove: unexpected argument\nusage: fx sandbox snapshot remove\n");
        return 2;
    }

    if (!sandbox_execution_enabled) {
        sync.writeErr(
            cb,
            "fx: sandbox execution is experimental; enable it with: fx config set experimental.sandbox_execution true\n",
        );
        return 125;
    }

    const policy = try sandbox_policy.load(alloc, fx_home, home);
    defer policy.destroy();
    if (policy.message().len > 0) {
        sync.writeErrFmt(arena, cb, "fx: invalid sandbox config: {f}\n", .{text_utils.terminalSafe(policy.message())});
        return 125;
    }

    const saved = policy.snapshot() orelse {
        try cb.write_stdout(cb.ctx, "No base snapshot saved.\n");
        return 0;
    };

    const provider_spec = policy.provider();
    const host_id_opt = state.readHostIdIfPresent(alloc, fx_home);
    var is_own = false;
    if (host_id_opt) |hid| {
        if (std.mem.eql(u8, saved.host_id, &hid) and std.mem.eql(u8, saved.provider, provider_spec)) {
            const session = switch (try sync.openProviderOrReport(alloc, arena, provider_spec, fx_home, home, null, cb)) {
                .ok => |s| s,
                .exit => |code| return code,
            };
            defer session.close();

            const auth = switch (try sync.ensureProviderReady(arena, session, cb)) {
                .ok => |a| a,
                .exit => |code| return code,
            };

            if (saved.belongsTo(&hid, provider_spec, auth.destination, auth.org_id, auth.project_id)) {
                is_own = true;
                if (!session.hasFeature(.snapshot)) {
                    sync.writeErrFmt(
                        arena,
                        cb,
                        "fx: {f} has no snapshots, so it cannot remove a base\n",
                        .{text_utils.terminalSafe(session.name())},
                    );
                    return 125;
                }
                switch (try session.snapshotRemove(arena, saved.id)) {
                    .ok => {},
                    .err => |ce| {
                        const msg = try ce.formatForUser(arena, session.name());
                        sync.writeErrFmt(arena, cb, "fx: could not remove base snapshot {f}: {f}\n", .{
                            text_utils.terminalSafe(saved.id),
                            text_utils.terminalSafe(msg),
                        });
                        return if (ce.isProtocolOrCrash()) 255 else 125;
                    },
                }
                for (saved.pending_remove) |pid| {
                    switch (try session.snapshotRemove(arena, pid)) {
                        .ok => {},
                        .err => |ce| {
                            const msg = try ce.formatForUser(arena, session.name());
                            sync.writeErrFmt(arena, cb, "fx: could not remove pending old base snapshot {f}: {f}\n", .{
                                text_utils.terminalSafe(pid),
                                text_utils.terminalSafe(msg),
                            });
                            return if (ce.isProtocolOrCrash()) 255 else 125;
                        },
                    }
                }
            }
        }
    }

    var cancel = std.atomic.Value(bool).init(false);
    switch (copy_writer.clearSnapshot(arena, .{ .fx_home = fx_home, .home = home }, &cancel)) {
        .ok => {},
        .refused => |msg| {
            sync.writeErrFmt(arena, cb, "fx: {f}\n", .{text_utils.terminalSafe(msg)});
            return 125;
        },
        .lock_busy => {
            sync.writeErr(cb, "fx: sandbox config is busy; try removing the base snapshot again.\n");
            return 125;
        },
        .cancelled => return 143,
        .io_failed => |msg| {
            sync.writeErrFmt(arena, cb, "fx: {f}\n", .{text_utils.terminalSafe(msg)});
            return 125;
        },
    }

    const line = if (is_own)
        try arena.print("Removed base snapshot {f}.\n", .{text_utils.terminalSafe(saved.id)})
    else
        try arena.print(
            "Cleared saved base snapshot {f} from config (belongs to another host/provider/project; not deleted remotely).\n",
            .{text_utils.terminalSafe(saved.id)},
        );
    try cb.write_stdout(cb.ctx, line);
    return 0;
}

test "selectCreateSnapshot and shouldRemoveOldSnapshot enforce host, provider, and project ownership" {
    const auth: wire.AuthStatusResult = .{
        .signed_in = true,
        .ready = true,
        .destination = "team_1/prj_1",
        .org_id = "team_1",
        .project_id = "prj_1",
    };
    const own: runner_config.BaseSnapshot = .{
        .id = "snap_own1",
        .host_id = "0123456789abcdef",
        .provider = "vercel",
        .destination = "team_1/prj_1",
        .org_id = "team_1",
        .project_id = "prj_1",
    };
    const foreign_host: runner_config.BaseSnapshot = .{
        .id = "snap_other_host",
        .host_id = "fedcba9876543210",
        .provider = "vercel",
        .destination = "team_1/prj_1",
        .org_id = "team_1",
        .project_id = "prj_1",
    };
    const foreign_proj: runner_config.BaseSnapshot = .{
        .id = "snap_other_proj",
        .host_id = "0123456789abcdef",
        .provider = "vercel",
        .destination = "team_1/prj_2",
        .org_id = "team_1",
        .project_id = "prj_2",
    };

    try std.testing.expectEqual(std.meta.Tag(SnapshotSelection).none, std.meta.activeTag(selectCreateSnapshot(null, false, "0123456789abcdef", "vercel", auth)));
    try std.testing.expectEqual(std.meta.Tag(SnapshotSelection).none, std.meta.activeTag(selectCreateSnapshot(own, true, "0123456789abcdef", "vercel", auth)));

    switch (selectCreateSnapshot(own, false, "0123456789abcdef", "vercel", auth)) {
        .use => |id| try std.testing.expectEqualStrings("snap_own1", id),
        else => return error.TestUnexpectedResult,
    }
    switch (selectCreateSnapshot(foreign_host, false, "0123456789abcdef", "vercel", auth)) {
        .foreign => |id| try std.testing.expectEqualStrings("snap_other_host", id),
        else => return error.TestUnexpectedResult,
    }
    switch (selectCreateSnapshot(foreign_proj, false, "0123456789abcdef", "vercel", auth)) {
        .foreign => |id| try std.testing.expectEqualStrings("snap_other_proj", id),
        else => return error.TestUnexpectedResult,
    }

    try std.testing.expectEqualStrings("snap_own1", shouldRemoveOldSnapshot(own, "snap_new2", "0123456789abcdef", "vercel", auth).?);
    try std.testing.expect(shouldRemoveOldSnapshot(own, "snap_own1", "0123456789abcdef", "vercel", auth) == null);
    try std.testing.expect(shouldRemoveOldSnapshot(foreign_host, "snap_new2", "0123456789abcdef", "vercel", auth) == null);
    try std.testing.expect(shouldRemoveOldSnapshot(foreign_proj, "snap_new2", "0123456789abcdef", "vercel", auth) == null);
}

test "formatBytes formats GiB, MiB, KiB, and B cleanly" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try std.testing.expectEqualStrings("1.5 GiB", try formatBytes(arena, 1610612736));
    try std.testing.expectEqualStrings("818 MiB", try formatBytes(arena, 818 * 1024 * 1024));
    try std.testing.expectEqualStrings("4 KiB", try formatBytes(arena, 4096));
    try std.testing.expectEqualStrings("512 B", try formatBytes(arena, 512));
}
