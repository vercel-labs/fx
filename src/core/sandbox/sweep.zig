//! Remote sandbox listing (with cursor pagination), snapshot-deleting removal,
//! and the throttled automatic pre-create cleanup sweep
//! (`tests/tla/sandbox/SandboxSweep.tla`, `tests/tla/sandbox/SandboxProtocol.tla`).
//!
//! Talks to the active provider only through `provider.Session`, while always
//! enforcing client-side `list_parse.isOwnSandboxName` prefix filtering.
const std = @import("std");
const collections = @import("../shared/collections.zig");
const debug_trace = @import("../shared/debug_trace.zig");
const io_mod = @import("../shared/io.zig");
const list_parse = @import("list_parse.zig");
const provider = @import("provider.zig");
const client_mod = @import("provider_client.zig");
const state = @import("state.zig");

const Allocator = std.mem.Allocator;

const max_sweep_pages: usize = 3;

pub const RemoteList = struct {
    boxes: []const list_parse.RemoteBox,
    truncated: bool = false,
};

pub const ListRemoteResult = union(enum) {
    ok: RemoteList,
    cli_missing,
    protocol_failed: []const u8,
    failed: []const u8,
};

pub const RemoveBatchResult = struct {
    removed: []const []const u8,
    failed: []const []const u8,
    protocol_error: ?[]const u8 = null,
};

/// Lists all remote sandboxes matching `own_prefix`, following pagination cursors
/// up to `list_parse.max_list_pages`. Always enforces client-side prefix filtering
/// (`SandboxSweep.tla` `OnlyOwnPrefixRemoved`, `SandboxProtocol.tla` `SweepOnlyOwnPrefix`).
pub fn listRemoteBoxes(
    arena: Allocator,
    session: *provider.Session,
    own_prefix: []const u8,
) Allocator.Error!ListRemoteResult {
    return listRemoteBoxesBounded(arena, session, own_prefix, client_mod.list_timeout_ms, list_parse.max_list_pages);
}

fn listRemoteBoxesBounded(
    arena: Allocator,
    session: *provider.Session,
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
        const res = try session.list(arena, own_prefix, true, 50, cursor, timeout_ms);
        const page = switch (res) {
            .ok => |p| p,
            .err => |ce| {
                if (ce.isProtocolOrCrash()) {
                    return .{ .protocol_failed = try ce.formatForUser(arena, session.name()) };
                }
                if (ce == .rpc and (std.mem.eql(u8, ce.rpc.message, "cli_missing") or
                    std.mem.find(u8, ce.rpc.message, "Vercel CLI (vercel) is not on PATH") != null))
                {
                    return .cli_missing;
                }
                return .{ .failed = try ce.formatForUser(arena, session.name()) };
            },
        };

        if (page.truncated) truncated = true;
        var page_kept: usize = 0;
        for (page.sandboxes) |b| {
            // Client-side host-prefix guard even if the provider ignores `prefix`.
            if (!list_parse.isOwnSandboxName(own_prefix, b.name)) continue;
            if (seen_boxes.contains(b.name)) continue;
            if (page_kept >= list_parse.max_boxes_per_page) {
                truncated = true;
                break;
            }
            page_kept += 1;
            try seen_boxes.put(arena, b.name, {});
            try all_boxes.append(arena, .{ .name = b.name, .status = b.status });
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

/// Removes own-prefix sandboxes through `session.remove` with `deleteOrphanSnapshots = true`.
/// Enforces `isOwnSandboxName` client-side before any RPC call.
pub fn removeRemoteBoxes(
    arena: Allocator,
    session: *provider.Session,
    own_prefix: []const u8,
    names: []const []const u8,
) Allocator.Error!RemoveBatchResult {
    return removeRemoteBoxesWithTimeout(arena, session, own_prefix, names, client_mod.remove_timeout_ms);
}

fn removeRemoteBoxesWithTimeout(
    arena: Allocator,
    session: *provider.Session,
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

    const res = try session.remove(arena, valid.items, true, timeout_ms);
    switch (res) {
        .ok => |rm| {
            var removed: std.ArrayList([]const u8) = .empty;
            for (rm.removed) |n| {
                if (list_parse.isOwnSandboxName(own_prefix, n)) {
                    try removed.append(arena, n);
                }
            }
            for (rm.failed) |f| {
                try failed.append(arena, f.name);
            }
            return .{
                .removed = try removed.toOwnedSlice(arena),
                .failed = try failed.toOwnedSlice(arena),
            };
        },
        .err => |ce| {
            for (valid.items) |n| try failed.append(arena, n);
            return .{
                .removed = &.{},
                .failed = try failed.toOwnedSlice(arena),
                .protocol_error = if (ce.isProtocolOrCrash()) try ce.formatForUser(arena, session.name()) else null,
            };
        },
    }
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
/// before `sandbox/create`. Never fails or blocks the run.
pub fn maybeSweepBeforeCreate(
    alloc: Allocator,
    arena: Allocator,
    session: *provider.Session,
    fx_home: []const u8,
    own_prefix: []const u8,
    current_box_name: []const u8,
) void {
    if (fx_home.len == 0 or own_prefix.len == 0) return;
    var sweep_lock = state.SweepLock.tryAcquire(fx_home) orelse return;
    defer sweep_lock.release();

    const now_ms = io_mod.milliTimestamp();
    if (!sweep_lock.isSweepDue(alloc, now_ms)) return;
    sweep_lock.touchStamp(alloc, now_ms);

    const remote_res = listRemoteBoxesBounded(arena, session, own_prefix, client_mod.sweep_timeout_ms, max_sweep_pages) catch return;
    const remote = switch (remote_res) {
        .ok => |r| r,
        .cli_missing => {
            debug_trace.logf("sandbox", "event=sweep_list_skipped detail=cli_missing", .{});
            return;
        },
        .protocol_failed => |detail| {
            debug_trace.logf("sandbox", "event=sweep_list_skipped detail={s}", .{detail});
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

    const rm_res = removeRemoteBoxesWithTimeout(arena, session, own_prefix, plan.remote_remove, client_mod.sweep_timeout_ms) catch return;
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
