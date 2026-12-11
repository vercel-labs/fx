//! Pure parser for `vercel sandbox list` table pages and pure sweep/remove
//! planner (`tests/tla/sandbox/SandboxSweep.tla`).
//!
//! No I/O, no clock (R1.5). Every byte decoder has a fuzz target (R3.2).
const std = @import("std");
const collections = @import("../shared/collections.zig");
const sort_utils = @import("../shared/sort_utils.zig");

const Allocator = std.mem.Allocator;

pub const max_boxes_per_page: usize = 512;
pub const max_list_pages: usize = 20;
pub const max_cursor_bytes: usize = 2048;
pub const max_sandbox_name_len: usize = 63;
pub const remote_gone_grace_ms: i64 = 5 * 60 * 1000;

pub const RemoteBox = struct {
    name: []const u8,
    status: []const u8,
};

pub const ListPage = struct {
    boxes: []const RemoteBox,
    next_cursor: ?[]const u8,
    truncated: bool = false,
};

pub const SweepMode = enum {
    auto_sweep,
    remove_gone,
    remove_all,
};

pub const LocalSweepInput = struct {
    key: []const u8,
    name: []const u8,
    owner_alive: bool,
    worktree_exists: bool,
    busy: bool,
    created_ms: i64,
};

pub const SweepPlan = struct {
    /// Own-prefix sandbox names to delete on Vercel with `--delete-orphan-snapshots`.
    remote_remove: []const []const u8,
    /// Local `state/<key>` keys to delete once remote removal succeeds (or already gone on Vercel).
    drop_local_keys: []const []const u8,
    /// Mapping from sandbox name to local state key (for partial failure cleanup).
    remote_keys: []const ?[]const u8,
    /// Own-prefix sandbox names skipped because a command holds their lock.
    busy_skipped: []const []const u8,
};

/// Validates a Vercel sandbox name: 1..63 lowercase ASCII alphanumeric or `-`,
/// never starting or ending with `-`.
pub fn isValidSandboxName(name: []const u8) bool {
    if (name.len == 0 or name.len > max_sandbox_name_len) return false;
    if (name[0] == '-' or name[name.len - 1] == '-') return false;
    for (name) |c| {
        const ok = (c >= 'a' and c <= 'z') or (c >= '0' and c <= '9') or c == '-';
        if (!ok) return false;
    }
    return true;
}

/// Returns true when `name` belongs to this host's prefix (`fxs-<host8>-`) and
/// is a valid sandbox name. Enforced client-side on every list, remove, and sweep
/// (`SandboxSweep.tla` OnlyOwnPrefixRemoved).
pub fn isOwnSandboxName(own_prefix: []const u8, name: []const u8) bool {
    if (own_prefix.len == 0) return false;
    if (!std.mem.startsWith(u8, name, own_prefix)) return false;
    if (name.len <= own_prefix.len) return false;
    return isValidSandboxName(name);
}

/// Returns true when a Vercel Sandbox status represents a terminated session
/// that cannot be resumed (`stopped`, `failed`, `aborted`, `error`).
pub fn isStoppedStatus(status: []const u8) bool {
    return std.ascii.eqlIgnoreCase(status, "stopped") or
        std.ascii.eqlIgnoreCase(status, "failed") or
        std.ascii.eqlIgnoreCase(status, "aborted") or
        std.ascii.eqlIgnoreCase(status, "error");
}

fn isCursorChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_' or c == '-' or c == '=' or c == '+' or c == '/' or c == '.';
}

/// Extracts the pagination cursor token after `--cursor ` or `--cursor=` from
/// Vercel CLI output, returning `null` if absent or malformed.
pub fn extractCursor(text: []const u8) ?[]const u8 {
    var pos: usize = 0;
    while (pos < text.len) {
        const idx = std.mem.find(u8, text[pos..], "--cursor") orelse return null;
        const after_flag = pos + idx + "--cursor".len;
        if (after_flag >= text.len) return null;
        const sep = text[after_flag];
        if (sep != ' ' and sep != '\t' and sep != '=') {
            pos = after_flag;
            continue;
        }
        var start = after_flag + 1;
        while (start < text.len and (text[start] == ' ' or text[start] == '\t')) : (start += 1) {}
        if (start >= text.len) return null;
        if (text[start] == '\'' or text[start] == '"') {
            start += 1;
        }
        var end = start;
        while (end < text.len and (end - start) < max_cursor_bytes and isCursorChar(text[end])) : (end += 1) {}
        if (end > start) return text[start..end];
        pos = after_flag;
    }
    return null;
}

/// Parses one page of `vercel sandbox list` output, keeping ONLY rows whose
/// name starts with `own_prefix` and passes `isValidSandboxName` (client-side
/// guard even if the CLI ignores `--name-prefix`). Allocated slices live in `arena`.
pub fn parseListPage(
    arena: Allocator,
    stdout: []const u8,
    stderr: []const u8,
    own_prefix: []const u8,
) Allocator.Error!ListPage {
    var boxes: std.ArrayList(RemoteBox) = .empty;
    var seen: collections.StringArrayMap(void) = .empty;
    defer seen.deinit(arena);
    var truncated = false;

    var lines = std.mem.splitScalar(u8, stdout, '\n');
    while (lines.next()) |raw_line| {
        const line = std.mem.trim(u8, raw_line, " \t\r");
        if (line.len == 0) continue;
        if (std.mem.startsWith(u8, line, "NAME") or
            std.mem.startsWith(u8, line, "- ") or
            std.mem.startsWith(u8, line, "More results:"))
        {
            continue;
        }

        var tok = std.mem.tokenizeAny(u8, line, " \t\r");
        const name = tok.next() orelse continue;
        const status = tok.next() orelse continue;

        if (!isOwnSandboxName(own_prefix, name)) continue;
        if (!isValidStatusToken(status)) continue;
        if (seen.contains(name)) continue;

        if (boxes.items.len >= max_boxes_per_page) {
            truncated = true;
            break;
        }

        const name_copy = try arena.dupe(u8, name);
        const status_copy = try arena.dupe(u8, status);
        try seen.put(arena, name_copy, {});
        try boxes.append(arena, .{
            .name = name_copy,
            .status = status_copy,
        });
    }

    const cursor_slice = extractCursor(stdout) orelse extractCursor(stderr);
    const next_cursor = if (cursor_slice) |c| try arena.dupe(u8, c) else null;

    return .{
        .boxes = try boxes.toOwnedSlice(arena),
        .next_cursor = next_cursor,
        .truncated = truncated,
    };
}

fn isValidStatusToken(status: []const u8) bool {
    if (status.len == 0 or status.len > 32) return false;
    for (status) |c| {
        const ok = std.ascii.isAlphanumeric(c) or c == '_' or c == '-';
        if (!ok) return false;
    }
    return true;
}

/// Pure sweep / remove planner (`tests/tla/sandbox/SandboxSweep.tla`).
/// Guarantees:
/// - `OnlyOwnPrefixRemoved`: never touches any name without `own_prefix`.
/// - `LiveWorktreeProtected`: `auto_sweep` and `remove_gone` never remove a
///   running sandbox whose worktree and owner are live.
/// - `BusyProtected`: never removes a sandbox whose local lock is held.
/// Allocated slices live in `arena`.
pub fn planSweep(
    arena: Allocator,
    local_entries: []const LocalSweepInput,
    remote_entries: []const RemoteBox,
    own_prefix: []const u8,
    exclude_box_name: ?[]const u8,
    mode: SweepMode,
    now_ms: i64,
    remote_complete: bool,
) Allocator.Error!SweepPlan {
    var remote_map: collections.StringArrayMap([]const u8) = .empty;
    defer remote_map.deinit(arena);
    for (remote_entries) |rb| {
        if (!isOwnSandboxName(own_prefix, rb.name)) continue;
        try remote_map.put(arena, rb.name, rb.status);
    }

    var local_by_name: collections.StringArrayMap(void) = .empty;
    defer local_by_name.deinit(arena);

    const Pending = struct {
        name: []const u8,
        key: ?[]const u8,
    };
    var pending: std.ArrayList(Pending) = .empty;
    var pending_seen: collections.StringArrayMap(void) = .empty;
    defer pending_seen.deinit(arena);

    var drop_keys: std.ArrayList([]const u8) = .empty;
    var busy_skipped: std.ArrayList([]const u8) = .empty;

    for (local_entries) |entry| {
        if (!isOwnSandboxName(own_prefix, entry.name)) continue;
        try local_by_name.put(arena, entry.name, {});

        if (exclude_box_name) |ex| {
            if (std.mem.eql(u8, entry.name, ex)) continue;
        }
        if (entry.busy) {
            try busy_skipped.append(arena, entry.name);
            continue;
        }

        if (remote_map.get(entry.name)) |remote_status| {
            const should_remove = switch (mode) {
                .remove_all => true,
                .auto_sweep, .remove_gone => (!entry.worktree_exists) or
                    (!entry.owner_alive) or
                    isStoppedStatus(remote_status),
            };
            if (should_remove and !pending_seen.contains(entry.name)) {
                try pending_seen.put(arena, entry.name, {});
                try pending.append(arena, .{ .name = entry.name, .key = entry.key });
            }
        } else if (remote_complete) {
            // Absent on Vercel (confirmed by a complete list): clean up local state record.
            const should_drop = switch (mode) {
                .remove_all, .remove_gone => true,
                .auto_sweep => (!entry.worktree_exists) or
                    (!entry.owner_alive) or
                    (now_ms - entry.created_ms > remote_gone_grace_ms),
            };
            if (should_drop) {
                try drop_keys.append(arena, entry.key);
            }
        }
    }

    for (remote_entries) |rb| {
        if (!isOwnSandboxName(own_prefix, rb.name)) continue;
        if (local_by_name.contains(rb.name)) continue;
        if (exclude_box_name) |ex| {
            if (std.mem.eql(u8, rb.name, ex)) continue;
        }
        const should_remove = switch (mode) {
            .remove_all => true,
            .auto_sweep, .remove_gone => isStoppedStatus(rb.status),
        };
        if (should_remove and !pending_seen.contains(rb.name)) {
            try pending_seen.put(arena, rb.name, {});
            try pending.append(arena, .{ .name = rb.name, .key = null });
        }
    }

    sort_utils.sort(Pending, pending.items, {}, struct {
        fn lessThan(_: void, a: Pending, b: Pending) bool {
            return std.mem.order(u8, a.name, b.name) == .lt;
        }
    }.lessThan);

    var remote_remove: std.ArrayList([]const u8) = .empty;
    var remote_keys: std.ArrayList(?[]const u8) = .empty;
    for (pending.items) |p| {
        try remote_remove.append(arena, p.name);
        try remote_keys.append(arena, p.key);
    }

    return .{
        .remote_remove = try remote_remove.toOwnedSlice(arena),
        .drop_local_keys = try drop_keys.toOwnedSlice(arena),
        .remote_keys = try remote_keys.toOwnedSlice(arena),
        .busy_skipped = try busy_skipped.toOwnedSlice(arena),
    };
}

test "parseListPage extracts own-prefix sandboxes, ignores other prefixes, and parses cursor" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const stdout =
        \\NAME                         STATUS    CREATED          REGION
        \\fxa-ef39cf5e02e6             running   32 seconds ago   iad1
        \\fxc-base-20261210            stopped   2 days ago       iad1
        \\fxs-deadbeef-111122223333    running   1 minute ago     iad1
        \\fxs-a1b2c3d4-0123456789ab    running   2 minutes ago    iad1
        \\fxs-a1b2c3d4-fedcba987654    stopped   40 minutes ago   iad1
        \\
        \\More results: sandbox list --all --limit 50 --cursor eyJQSyI6IjEifQ==
        \\
    ;
    const page = try parseListPage(arena, stdout, "- Fetching sandboxes...\n", "fxs-a1b2c3d4-");
    try std.testing.expectEqual(@as(usize, 2), page.boxes.len);
    try std.testing.expectEqualStrings("fxs-a1b2c3d4-0123456789ab", page.boxes[0].name);
    try std.testing.expectEqualStrings("running", page.boxes[0].status);
    try std.testing.expectEqualStrings("fxs-a1b2c3d4-fedcba987654", page.boxes[1].name);
    try std.testing.expectEqualStrings("stopped", page.boxes[1].status);
    try std.testing.expectEqualStrings("eyJQSyI6IjEifQ==", page.next_cursor.?);
}

test "planSweep protects live worktrees, busy sandboxes, and foreign prefixes" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const prefix = "fxs-a1b2c3d4-";
    const local = [_]LocalSweepInput{
        // Live worktree, running -> KEEP in auto_sweep and remove_gone
        .{ .key = "k_live", .name = "fxs-a1b2c3d4-111111111111", .owner_alive = true, .worktree_exists = true, .busy = false, .created_ms = 1000 },
        // Gone worktree, running -> REMOVE in auto_sweep and remove_gone
        .{ .key = "k_gone", .name = "fxs-a1b2c3d4-222222222222", .owner_alive = true, .worktree_exists = false, .busy = false, .created_ms = 1000 },
        // Dead owner, running -> REMOVE in auto_sweep and remove_gone
        .{ .key = "k_dead", .name = "fxs-a1b2c3d4-333333333333", .owner_alive = false, .worktree_exists = true, .busy = false, .created_ms = 1000 },
        // Busy running command, even if worktree gone -> SKIP in every mode
        .{ .key = "k_busy", .name = "fxs-a1b2c3d4-444444444444", .owner_alive = true, .worktree_exists = false, .busy = true, .created_ms = 1000 },
        // Live worktree, stopped -> REMOVE in auto_sweep and remove_gone
        .{ .key = "k_stop", .name = "fxs-a1b2c3d4-555555555555", .owner_alive = true, .worktree_exists = true, .busy = false, .created_ms = 1000 },
    };
    const remote = [_]RemoteBox{
        .{ .name = "fxs-a1b2c3d4-111111111111", .status = "running" },
        .{ .name = "fxs-a1b2c3d4-222222222222", .status = "running" },
        .{ .name = "fxs-a1b2c3d4-333333333333", .status = "running" },
        .{ .name = "fxs-a1b2c3d4-444444444444", .status = "running" },
        .{ .name = "fxs-a1b2c3d4-555555555555", .status = "stopped" },
        // Unknown remote own stopped -> REMOVE; unknown remote own running -> KEEP in sweep
        .{ .name = "fxs-a1b2c3d4-666666666666", .status = "stopped" },
        .{ .name = "fxs-a1b2c3d4-777777777777", .status = "running" },
        // Foreign prefixes -> NEVER touched in any mode
        .{ .name = "fxa-999999999999", .status = "stopped" },
        .{ .name = "fxc-base-20261210", .status = "stopped" },
        .{ .name = "fxs-deadbeef-000000000000", .status = "stopped" },
    };

    const gone_plan = try planSweep(arena, &local, &remote, prefix, null, .remove_gone, 1_000_000, true);
    try std.testing.expectEqual(@as(usize, 4), gone_plan.remote_remove.len);
    try std.testing.expectEqualStrings("fxs-a1b2c3d4-222222222222", gone_plan.remote_remove[0]);
    try std.testing.expectEqualStrings("fxs-a1b2c3d4-333333333333", gone_plan.remote_remove[1]);
    try std.testing.expectEqualStrings("fxs-a1b2c3d4-555555555555", gone_plan.remote_remove[2]);
    try std.testing.expectEqualStrings("fxs-a1b2c3d4-666666666666", gone_plan.remote_remove[3]);
    try std.testing.expectEqual(@as(usize, 1), gone_plan.busy_skipped.len);
    try std.testing.expectEqualStrings("fxs-a1b2c3d4-444444444444", gone_plan.busy_skipped[0]);

    const all_plan = try planSweep(arena, &local, &remote, prefix, null, .remove_all, 1_000_000, true);
    // All 6 non-busy own boxes (1,2,3,5,6,7); busy (4) skipped; 3 foreign untouched.
    try std.testing.expectEqual(@as(usize, 6), all_plan.remote_remove.len);
    for (all_plan.remote_remove) |name| {
        try std.testing.expect(isOwnSandboxName(prefix, name));
        try std.testing.expect(!std.mem.eql(u8, name, "fxs-a1b2c3d4-444444444444"));
    }

    // Truncated remote list (`remote_complete == false`) must never drop local state for unshown boxes.
    const partial_plan = try planSweep(arena, &local, &.{}, prefix, null, .remove_gone, 1_000_000, false);
    try std.testing.expectEqual(@as(usize, 0), partial_plan.drop_local_keys.len);
}

test "parseListPage marks truncated when more than max_boxes_per_page own rows appear" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var buf: std.Io.Writer.Allocating = .init(arena);
    try buf.writer.writeAll("NAME STATUS\n");
    for (0..max_boxes_per_page + 1) |i| {
        try buf.writer.print("fxs-a1b2c3d4-{x:0>12} running\n", .{i});
    }
    const page = try parseListPage(arena, buf.written(), "", "fxs-a1b2c3d4-");
    try std.testing.expectEqual(max_boxes_per_page, page.boxes.len);
    try std.testing.expect(page.truncated);
}

fn fuzzSandboxCliList(_: void, smith: *std.testing.Smith) !void {
    var buf: [4096]u8 = undefined;
    const len = smith.slice(&buf);
    const input = buf[0..len];
    const split = len / 2;
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const prefix = "fxs-a1b2c3d4-";
    const page = try parseListPage(arena_state.allocator(), input[0..split], input[split..], prefix);
    try std.testing.expect(page.boxes.len <= max_boxes_per_page);
    for (page.boxes) |b| {
        try std.testing.expect(isOwnSandboxName(prefix, b.name));
        try std.testing.expect(b.status.len > 0 and b.status.len <= 32);
    }
    if (page.next_cursor) |c| {
        try std.testing.expect(c.len > 0 and c.len <= max_cursor_bytes);
    }
}

test "sandbox_cli_list parses vercel sandbox list output and cursors safely on fuzzed bytes" {
    try std.testing.fuzz({}, fuzzSandboxCliList, .{ .corpus = &@import("fuzz_corpus").sandbox_cli_list.* });
}
