//! Remote sandbox listing (with cursor pagination), snapshot-deleting removal,
//! and the throttled automatic pre-create cleanup sweep (`tests/tla/sandbox/SandboxSweep.tla`).
//!
//! Kept separate from `sync.zig` and `manage.zig` so the `src/core/sandbox/`
//! import graph stays strictly acyclic (`RULES.md` R1.7).
const std = @import("std");
const collections = @import("../shared/collections.zig");
const debug_trace = @import("../shared/debug_trace.zig");
const io_mod = @import("../shared/io.zig");
const list_parse = @import("list_parse.zig");
const markers = @import("markers.zig");
const state = @import("state.zig");
const vercel = @import("vercel.zig");

const Allocator = std.mem.Allocator;

const max_list_stdout_bytes: usize = 2 * 1024 * 1024;
const max_list_stderr_bytes: usize = 256 * 1024;
const max_sweep_pages: usize = 3;

pub const RemoteList = struct {
    boxes: []const list_parse.RemoteBox,
    truncated: bool = false,
};

pub const ListRemoteResult = union(enum) {
    ok: RemoteList,
    cli_missing,
    failed: []const u8,
};

pub const RemoveBatchResult = struct {
    removed: []const []const u8,
    failed: []const []const u8,
};

fn firstNonEmptyLine(text: []const u8) []const u8 {
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |raw| {
        const trimmed = std.mem.trim(u8, raw, " \t\r");
        if (trimmed.len > 0) return trimmed;
    }
    return "";
}

/// Lists all remote sandboxes matching `own_prefix`, following `--cursor`
/// pagination hints up to `list_parse.max_list_pages` (1 CLI call per page).
/// Enforces client-side prefix filtering in `list_parse.parseListPage`.
pub fn listRemoteBoxes(
    alloc: Allocator,
    arena: Allocator,
    vercel_dir: []const u8,
    own_prefix: []const u8,
) Allocator.Error!ListRemoteResult {
    return listRemoteBoxesBounded(alloc, arena, vercel_dir, own_prefix, vercel.list_timeout_ms, list_parse.max_list_pages);
}

fn listRemoteBoxesBounded(
    alloc: Allocator,
    arena: Allocator,
    vercel_dir: []const u8,
    own_prefix: []const u8,
    timeout_ms: i64,
    max_pages: usize,
) Allocator.Error!ListRemoteResult {
    var all_boxes: std.ArrayList(list_parse.RemoteBox) = .empty;
    var seen_boxes: collections.StringArrayMap(void) = .empty;
    defer seen_boxes.deinit(arena);
    var seen_cursors: collections.StringArrayMap(void) = .empty;
    defer seen_cursors.deinit(arena);

    var cursor: ?[]const u8 = null;
    var truncated = false;
    var page_idx: usize = 0;
    while (page_idx < max_pages) : (page_idx += 1) {
        const argv = try vercel.listArgv(arena, vercel_dir, own_prefix, cursor);
        const res = vercel.runCapturedLimited(
            alloc,
            argv,
            timeout_ms,
            max_list_stdout_bytes,
            max_list_stderr_bytes,
        ) catch |err| {
            if (err == error.FileNotFound) return .cli_missing;
            return .{ .failed = try arena.dupe(u8, @errorName(err)) };
        };
        defer alloc.free(res.stdout);
        defer alloc.free(res.stderr);

        const ok = switch (res.term) {
            .exited => |code| code == 0,
            else => false,
        };
        if (!ok) {
            const detail = firstNonEmptyLine(if (res.stderr.len > 0) res.stderr else res.stdout);
            return .{ .failed = try arena.dupe(u8, if (detail.len > 0) detail else "vercel sandbox list failed") };
        }

        const page = try list_parse.parseListPage(arena, res.stdout, res.stderr, own_prefix);
        if (page.truncated) truncated = true;
        for (page.boxes) |b| {
            if (seen_boxes.contains(b.name)) continue;
            try seen_boxes.put(arena, b.name, {});
            try all_boxes.append(arena, b);
        }

        const next_c = page.next_cursor orelse break;
        if (seen_cursors.contains(next_c)) break;
        if (page_idx + 1 >= max_pages) {
            truncated = true;
            break;
        }
        try seen_cursors.put(arena, next_c, {});
        cursor = next_c;
    }

    return .{ .ok = .{
        .boxes = try all_boxes.toOwnedSlice(arena),
        .truncated = truncated,
    } };
}

/// Removes own-prefix sandboxes on Vercel using `--delete-orphan-snapshots`.
/// Enforces `isOwnSandboxName` client-side before any CLI call (`SandboxSweep.tla`
/// OnlyOwnPrefixRemoved, NoOrphanSnapshots). Treats 404/not-found as removed.
pub fn removeRemoteBoxes(
    alloc: Allocator,
    arena: Allocator,
    vercel_dir: []const u8,
    own_prefix: []const u8,
    names: []const []const u8,
) Allocator.Error!RemoveBatchResult {
    return removeRemoteBoxesWithTimeout(alloc, arena, vercel_dir, own_prefix, names, vercel.remove_timeout_ms);
}

fn removeRemoteBoxesWithTimeout(
    alloc: Allocator,
    arena: Allocator,
    vercel_dir: []const u8,
    own_prefix: []const u8,
    names: []const []const u8,
    timeout_ms: i64,
) Allocator.Error!RemoveBatchResult {
    if (names.len == 0) return .{ .removed = &.{}, .failed = &.{} };

    var valid: std.ArrayList([]const u8) = .empty;
    var failed: std.ArrayList([]const u8) = .empty;
    for (names) |name| {
        if (!list_parse.isOwnSandboxName(own_prefix, name)) {
            try failed.append(arena, name);
            continue;
        }
        try valid.append(arena, name);
    }
    if (valid.items.len == 0) {
        return .{ .removed = &.{}, .failed = try failed.toOwnedSlice(arena) };
    }

    const batch_argv = try vercel.removeManyArgv(arena, vercel_dir, valid.items);
    const batch_res = vercel.runCaptured(alloc, batch_argv, timeout_ms) catch null;
    if (batch_res) |r| {
        defer alloc.free(r.stdout);
        defer alloc.free(r.stderr);
        const batch_ok = switch (r.term) {
            .exited => |code| code == 0,
            else => false,
        };
        if (batch_ok) {
            return .{
                .removed = try valid.toOwnedSlice(arena),
                .failed = try failed.toOwnedSlice(arena),
            };
        }
        if (valid.items.len == 1 and markers.classifyCliError(r.stderr) == .not_found_or_stopped) {
            return .{
                .removed = try valid.toOwnedSlice(arena),
                .failed = try failed.toOwnedSlice(arena),
            };
        }
    }

    var removed: std.ArrayList([]const u8) = .empty;
    for (valid.items) |name| {
        const one_argv = try vercel.removeArgv(arena, vercel_dir, name);
        const one_res = vercel.runCaptured(alloc, one_argv, timeout_ms) catch {
            try failed.append(arena, name);
            continue;
        };
        defer alloc.free(one_res.stdout);
        defer alloc.free(one_res.stderr);
        const ok = switch (one_res.term) {
            .exited => |code| code == 0,
            else => false,
        };
        if (ok or markers.classifyCliError(one_res.stderr) == .not_found_or_stopped) {
            try removed.append(arena, name);
        } else {
            try failed.append(arena, name);
        }
    }
    return .{
        .removed = try removed.toOwnedSlice(arena),
        .failed = try failed.toOwnedSlice(arena),
    };
}

pub fn buildSweepInputs(
    arena: Allocator,
    local_entries: []const state.LocalStateEntry,
) Allocator.Error![]list_parse.LocalSweepInput {
    var out = try arena.alloc(list_parse.LocalSweepInput, local_entries.len);
    for (local_entries, 0..) |e, i| {
        out[i] = .{
            .key = e.key,
            .name = e.record.name,
            .owner_alive = e.owner_alive,
            .worktree_exists = e.worktree_exists,
            .busy = e.busy,
            .created_ms = e.record.created_ms,
        };
    }
    return out;
}

/// Throttled (every 10 minutes), non-blocking automatic cleanup sweep invoked
/// before `vercel sandbox create`. Never fails or blocks the run.
pub fn maybeSweepBeforeCreate(
    alloc: Allocator,
    arena: Allocator,
    fx_home: []const u8,
    vercel_dir: []const u8,
    own_prefix: []const u8,
    current_box_name: []const u8,
) void {
    if (fx_home.len == 0 or own_prefix.len == 0) return;
    var sweep_lock = state.SweepLock.tryAcquire(fx_home) orelse return;
    defer sweep_lock.release();

    const now_ms = io_mod.milliTimestamp();
    if (!sweep_lock.isSweepDue(alloc, now_ms)) return;
    sweep_lock.touchStamp(alloc, now_ms);

    const remote_res = listRemoteBoxesBounded(alloc, arena, vercel_dir, own_prefix, vercel.sweep_timeout_ms, max_sweep_pages) catch return;
    const remote = switch (remote_res) {
        .ok => |r| r,
        .cli_missing => {
            debug_trace.logf("sandbox", "event=sweep_list_skipped detail=cli_missing", .{});
            return;
        },
        .failed => |detail| {
            debug_trace.logf("sandbox", "event=sweep_list_skipped detail={s}", .{detail});
            return;
        },
    };

    const local_entries = state.listLocalStates(arena, fx_home) catch return;
    const inputs = buildSweepInputs(arena, local_entries) catch return;
    const plan = list_parse.planSweep(
        arena,
        inputs,
        remote.boxes,
        own_prefix,
        current_box_name,
        .auto_sweep,
        now_ms,
        !remote.truncated,
    ) catch return;

    for (plan.drop_local_keys) |k| {
        state.deleteStateDir(fx_home, k);
    }

    if (plan.remote_remove.len == 0) {
        debug_trace.logf("sandbox", "event=sweep_done removed=0 dropped_local={d}", .{plan.drop_local_keys.len});
        return;
    }

    const rm_res = removeRemoteBoxesWithTimeout(alloc, arena, vercel_dir, own_prefix, plan.remote_remove, vercel.sweep_timeout_ms) catch return;
    var removed_set: collections.StringArrayMap(void) = .empty;
    defer removed_set.deinit(arena);
    for (rm_res.removed) |n| {
        // Best-effort tracking for deleting local state dirs after remote remove.
        removed_set.put(arena, n, {}) catch {};
    }
    for (plan.remote_remove, 0..) |name, i| {
        if (removed_set.contains(name)) {
            if (plan.remote_keys[i]) |k| state.deleteStateDir(fx_home, k);
        }
    }
    debug_trace.logf(
        "sandbox",
        "event=sweep_done removed={d} failed={d} dropped_local={d} busy_skipped={d}",
        .{ rm_res.removed.len, rm_res.failed.len, plan.drop_local_keys.len, plan.busy_skipped.len },
    );
}
