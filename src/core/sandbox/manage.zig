//! `fx sandbox list` (`ls`, bare `fx sandbox`), `fx sandbox status`,
//! `fx sandbox remove` (`rm`, `--gone`, `--all`), automatic cleanup sweep,
//! and `fx sandbox shell`.
//!
//! Every Vercel step runs through `vercel --cwd ~/.fx/sandbox/vercel sandbox ...`
//! via `src/core/shared/process_group.zig`. Text and `--json` outputs render from
//! one snapshot struct (`RULES.md` R5.2), and all external text is sanitized with
//! `text_utils.terminalSafe` (R4.6).
const std = @import("std");
const builtin = @import("builtin");
const builtin_commands = @import("../../builtins/commands.zig");
const cli_flags = @import("../cli/cli_flags.zig");
const cold_blob = @import("../shared/cold_blob.zig");
const collections = @import("../shared/collections.zig");
const io_mod = @import("../shared/io.zig");
const process_group = @import("../shared/process_group.zig");
const sort_utils = @import("../shared/sort_utils.zig");
const text_utils = @import("../shared/text_utils.zig");
const copy_scope = @import("../runner/copy_scope.zig");
const sandbox_policy = @import("../runner/policy.zig");
const git_ops = @import("git_ops.zig");
const list_parse = @import("list_parse.zig");
const plain = @import("plain.zig");
const wire = @import("protocol_wire.zig");
const provider = @import("provider.zig");
const resolve_mod = @import("provider_resolve.zig");
const state = @import("state.zig");
const sweep = @import("sweep.zig");
const sync = @import("sync.zig");

const Allocator = std.mem.Allocator;
pub const IoCallbacks = sync.IoCallbacks;

const pre_shell_extend_age_ms: i64 = 10 * 60 * 1000;

pub const ListItem = struct {
    name: []const u8,
    state: []const u8,
    owner: ?[]const u8,
    owner_alive: ?bool,
    root: ?[]const u8,
    worktree_exists: ?bool,
    kind: ?[]const u8,
    busy: bool,
    known_locally: bool,
    created_ms: ?i64,
    used_ms: ?i64,
};

pub const ListSnapshot = struct {
    prefix: []const u8,
    sandboxes: []const ListItem,
    unrecorded_remote_count: usize = 0,
    truncated: bool = false,
};

pub const StatusSnapshot = struct {
    provider: []const u8 = "vercel",
    cli_installed: bool,
    cli_version: ?[]const u8,
    signed_in: bool,
    user: ?[]const u8,
    linked: bool,
    org_id: ?[]const u8,
    project_id: ?[]const u8,
    project_name: ?[]const u8,
    copy_all: bool,
    copy_folders: []const []const u8,
    vcpus: ?u8,
    grace_ms: u32,
    config_error: ?[]const u8,
    base_snapshot: ?[]const u8,
    base_created_ms: ?i64,
    base_size_bytes: ?u64 = null,
    host_prefix: ?[]const u8,
    local_sandbox_count: usize,
    notes: []const []const u8,
};

fn writeOut(cb: IoCallbacks, text: []const u8) !void {
    try cb.write_stdout(cb.ctx, text);
}

fn checkEnabledAndOpenSession(
    alloc: Allocator,
    arena: Allocator,
    fx_home: []const u8,
    home: []const u8,
    sandbox_execution_enabled: bool,
    extra_forbidden_root: ?[]const u8,
    cb: IoCallbacks,
) !sync.OpenProviderOutcome {
    if (!sandbox_execution_enabled) {
        sync.writeErr(
            cb,
            "fx: sandbox execution is experimental; enable it with: fx config set experimental.sandbox_execution true\n",
        );
        return .{ .exit = 125 };
    }
    const policy = try sandbox_policy.load(alloc, fx_home, home);
    defer policy.destroy();
    if (policy.message().len > 0) {
        sync.writeErrFmt(arena, cb, "fx: invalid sandbox config: {f}\n", .{text_utils.terminalSafe(policy.message())});
        return .{ .exit = 125 };
    }
    const opened = try sync.openProviderOrReport(alloc, arena, policy.provider(), fx_home, home, extra_forbidden_root, cb);
    const session = switch (opened) {
        .ok => |s| s,
        .exit => |c| return .{ .exit = c },
    };
    switch (try sync.ensureProviderReady(arena, session, cb)) {
        .ok => {},
        .exit => |code| {
            session.close();
            return .{ .exit = code };
        },
    }
    return .{ .ok = session };
}

/// Executes `fx sandbox list [--all] [--json]` (also `ls` and bare `fx sandbox`).
pub fn executeList(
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

    var show_all = false;
    var as_json = false;
    var parser: cli_flags.Parser = .init(builtin_commands.sandbox_options, rest);
    while (parser.next() catch {
        sync.writeErr(cb, "fx sandbox list: unknown flag\nusage: fx sandbox list [--all] [--json]\n");
        return 2;
    }) |item| switch (item) {
        .positional => {
            sync.writeErr(cb, "fx sandbox list: unexpected argument\nusage: fx sandbox list [--all] [--json]\n");
            return 2;
        },
        .option => |match| switch (sync.sandbox_flag_ids[match.index].?) {
            .all => show_all = true,
            .json => as_json = true,
            else => {
                sync.writeErr(cb, "fx sandbox list: unsupported flag\nusage: fx sandbox list [--all] [--json]\n");
                return 2;
            },
        },
    };

    const session = switch (try checkEnabledAndOpenSession(alloc, arena, fx_home, home, sandbox_execution_enabled, null, cb)) {
        .ok => |s| s,
        .exit => |code| return code,
    };
    defer session.close();

    const host_id = state.ensureHostId(alloc, fx_home) catch |err| {
        sync.writeErrFmt(arena, cb, "fx: could not initialize sandbox host-id: {s}\n", .{@errorName(err)});
        return 1;
    };
    const own_prefix_arr = state.hostPrefix(&host_id);
    const own_prefix: []const u8 = &own_prefix_arr;

    const remote_res = try sweep.listRemoteBoxes(arena, session, own_prefix);
    const remote = switch (remote_res) {
        .ok => |r| r,
        .cli_missing => {
            sync.writeErr(
                cb,
                "fx: the Vercel CLI (vercel) is not on PATH. Install it, then sign in with vercel login.\n",
            );
            return 1;
        },
        .protocol_failed => |detail| {
            sync.writeErrFmt(arena, cb, "fx: {f}\n", .{text_utils.terminalSafe(detail)});
            return 255;
        },
        .failed => |detail| {
            sync.writeErrFmt(arena, cb, "fx: could not list sandboxes: {f}\n", .{text_utils.terminalSafe(detail)});
            return 1;
        },
    };

    if (remote.truncated) {
        sync.writeErr(cb, "fx: sandbox list reached the safety cap; results are truncated.\n");
    }

    const local_entries = state.listLocalStates(arena, fx_home) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.StateDirUnsafe => {
            sync.writeErr(cb, "fx: refusing to read symlinked sandbox state directory.\n");
            return 1;
        },
    };
    const snapshot = try buildListSnapshot(arena, own_prefix, local_entries, remote.boxes, remote.truncated, show_all);

    var out: std.Io.Writer.Allocating = .init(arena);
    if (as_json) {
        try renderListJson(&out.writer, snapshot);
    } else {
        try renderListText(&out.writer, snapshot, home, io_mod.milliTimestamp());
    }
    try writeOut(cb, out.written());
    return 0;
}

fn buildListSnapshot(
    arena: Allocator,
    own_prefix: []const u8,
    local_entries: []const state.LocalStateEntry,
    remote_boxes: []const list_parse.RemoteBox,
    truncated: bool,
    show_all: bool,
) Allocator.Error!ListSnapshot {
    var remote_map: collections.StringArrayMap([]const u8) = .empty;
    defer remote_map.deinit(arena);
    for (remote_boxes) |rb| {
        if (!list_parse.isOwnSandboxName(own_prefix, rb.name)) continue;
        try remote_map.put(arena, rb.name, rb.status);
    }

    var known_names: collections.StringArrayMap(void) = .empty;
    defer known_names.deinit(arena);

    var items: std.ArrayList(ListItem) = .empty;
    for (local_entries) |e| {
        if (!list_parse.isOwnSandboxName(own_prefix, e.record.name)) continue;
        try known_names.put(arena, e.record.name, {});
        const remote_state = remote_map.get(e.record.name) orelse if (truncated) "unknown" else "gone";
        try items.append(arena, .{
            .name = e.record.name,
            .state = remote_state,
            .owner = e.record.owner,
            .owner_alive = e.owner_alive,
            .root = e.record.root,
            .worktree_exists = e.worktree_exists,
            .kind = e.record.kind,
            .busy = e.busy,
            .known_locally = true,
            .created_ms = e.record.created_ms,
            .used_ms = e.record.used_ms,
        });
    }

    var unrecorded: std.ArrayList(list_parse.RemoteBox) = .empty;
    for (remote_boxes) |rb| {
        if (!list_parse.isOwnSandboxName(own_prefix, rb.name)) continue;
        if (known_names.contains(rb.name)) continue;
        try unrecorded.append(arena, rb);
    }
    sort_utils.sort(list_parse.RemoteBox, unrecorded.items, {}, struct {
        fn lessThan(_: void, a: list_parse.RemoteBox, b: list_parse.RemoteBox) bool {
            return std.mem.order(u8, a.name, b.name) == .lt;
        }
    }.lessThan);

    if (show_all) {
        for (unrecorded.items) |rb| {
            try items.append(arena, .{
                .name = rb.name,
                .state = rb.status,
                .owner = null,
                .owner_alive = null,
                .root = null,
                .worktree_exists = null,
                .kind = null,
                .busy = false,
                .known_locally = false,
                .created_ms = null,
                .used_ms = null,
            });
        }
    }

    return .{
        .prefix = own_prefix,
        .sandboxes = try items.toOwnedSlice(arena),
        .unrecorded_remote_count = unrecorded.items.len,
        .truncated = truncated,
    };
}

pub fn renderListJson(w: *std.Io.Writer, snap: ListSnapshot) !void {
    try w.writeAll("{\"prefix\":");
    try text_utils.writeJsonCompact(snap.prefix, w);
    try w.print(",\"truncated\":{s},\"sandboxes\":[", .{if (snap.truncated) "true" else "false"});
    for (snap.sandboxes, 0..) |item, i| {
        if (i > 0) try w.writeByte(',');
        try w.writeAll("{\"name\":");
        try text_utils.writeJsonCompact(item.name, w);
        try w.writeAll(",\"state\":");
        try text_utils.writeJsonCompact(item.state, w);
        try w.writeAll(",\"owner\":");
        try text_utils.writeJsonCompact(item.owner, w);
        try w.writeAll(",\"owner_alive\":");
        try writeOptBoolJson(w, item.owner_alive);
        try w.writeAll(",\"root\":");
        try text_utils.writeJsonCompact(item.root, w);
        try w.writeAll(",\"worktree_exists\":");
        try writeOptBoolJson(w, item.worktree_exists);
        try w.writeAll(",\"kind\":");
        try text_utils.writeJsonCompact(item.kind, w);
        try w.print(",\"busy\":{s},\"known_locally\":{s}", .{
            if (item.busy) "true" else "false",
            if (item.known_locally) "true" else "false",
        });
        try w.writeAll(",\"created_ms\":");
        try writeOptI64Json(w, item.created_ms);
        try w.writeAll(",\"used_ms\":");
        try writeOptI64Json(w, item.used_ms);
        try w.writeByte('}');
    }
    try w.writeAll("]}\n");
}

fn writeSafe(w: *std.Io.Writer, text: []const u8) !void {
    try w.print("{f}", .{text_utils.terminalSafe(text)});
}

noinline fn writePaddedSafe(w: *std.Io.Writer, text: []const u8, width: usize) !void {
    try writeSafe(w, text);
    if (text.len < width) {
        var i: usize = text.len;
        while (i < width) : (i += 1) try w.writeByte(' ');
    }
    try w.writeByte(' ');
}

fn findLocalByName(entries: []const state.LocalStateEntry, name: []const u8) ?state.LocalStateEntry {
    for (entries) |e| {
        if (std.mem.eql(u8, e.record.name, name)) return e;
    }
    return null;
}

fn renderListText(w: *std.Io.Writer, snap: ListSnapshot, home: []const u8, now_ms: i64) !void {
    if (snap.sandboxes.len == 0) {
        if (snap.unrecorded_remote_count > 0) {
            try w.print(
                "No local sandboxes ({d} unrecorded on Vercel; run `fx sandbox list --all` to include them).\n",
                .{snap.unrecorded_remote_count},
            );
        } else {
            try w.writeAll("No sandboxes.\n");
        }
        return;
    }

    try w.writeAll("NAME                       STATE     OWNER             AGE    IDLE   FOLDER\n");
    for (snap.sandboxes) |item| {
        var age_buf: [16]u8 = undefined;
        var idle_buf: [16]u8 = undefined;
        const age_str = if (item.created_ms) |ts| formatAge(&age_buf, now_ms, ts) else "-";
        const idle_str = if (item.used_ms) |ts| formatAge(&idle_buf, now_ms, ts) else "-";

        var state_buf: [32]u8 = undefined;
        const state_str = if (item.busy)
            std.mem.print(&state_buf, "{s}*", .{item.state}) catch item.state
        else
            item.state;

        var owner_buf: [48]u8 = undefined;
        const owner_str = formatOwnerLabel(&owner_buf, item.owner, item.owner_alive);

        try writePaddedSafe(w, item.name, 26);
        try writePaddedSafe(w, state_str, 9);
        try writePaddedSafe(w, owner_str, 17);
        try writePaddedSafe(w, age_str, 6);
        try writePaddedSafe(w, idle_str, 6);
        if (item.root) |root| {
            try writeShortPath(w, root, home);
            if (item.worktree_exists == false) {
                try w.writeAll(" (gone)");
            }
        } else {
            try w.writeAll("(not known on this machine)");
        }
        try w.writeByte('\n');
    }
}

fn formatOwnerLabel(buf: *[48]u8, owner: ?[]const u8, owner_alive: ?bool) []const u8 {
    const raw = owner orelse "(unknown)";
    if (state.parseFxOwnerPid(raw)) |pid| {
        const suffix = if (owner_alive == false) "ended" else "running";
        return std.mem.print(buf, "fx {d} ({s})", .{ pid, suffix }) catch raw;
    }
    return raw;
}

fn formatAge(buf: *[16]u8, now_ms: i64, ts_ms: i64) []const u8 {
    const diff_ms = @max(@as(i64, 0), now_ms - ts_ms);
    const secs: u64 = @intCast(@divTrunc(diff_ms, 1000));
    if (secs < 3600) {
        return std.mem.print(buf, "{d}m", .{secs / 60}) catch "0m";
    }
    if (secs < 86400) {
        return std.mem.print(buf, "{d}h{d:0>2}m", .{ secs / 3600, (secs % 3600) / 60 }) catch "1h";
    }
    return std.mem.print(buf, "{d}d", .{secs / 86400}) catch "1d";
}

fn writeShortPath(w: *std.Io.Writer, path: []const u8, home: []const u8) !void {
    if (home.len > 0 and std.mem.startsWith(u8, path, home) and
        (path.len == home.len or path[home.len] == '/'))
    {
        try w.writeByte('~');
        try w.print("{f}", .{text_utils.terminalSafe(path[home.len..])});
    } else {
        try w.print("{f}", .{text_utils.terminalSafe(path)});
    }
}

/// Executes `fx sandbox status [--json]`. Works both unlinked and linked.
pub fn executeStatus(
    alloc: Allocator,
    fx_home: []const u8,
    home: []const u8,
    sandbox_execution_enabled: bool,
    env_local_deleted: bool,
    rest: []const [:0]const u8,
    cb: IoCallbacks,
) !u8 {
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var as_json = false;
    var parser: cli_flags.Parser = .init(builtin_commands.sandbox_options, rest);
    while (parser.next() catch {
        sync.writeErr(cb, "fx sandbox status: unknown flag\nusage: fx sandbox status [--json]\n");
        return 2;
    }) |item| switch (item) {
        .positional => {
            sync.writeErr(cb, "fx sandbox status: unexpected argument\nusage: fx sandbox status [--json]\n");
            return 2;
        },
        .option => |match| switch (sync.sandbox_flag_ids[match.index].?) {
            .json => as_json = true,
            else => {
                sync.writeErr(cb, "fx sandbox status: unsupported flag\nusage: fx sandbox status [--json]\n");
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

    var notes: std.ArrayList([]const u8) = .empty;
    if (env_local_deleted) {
        try notes.append(arena, "removed .env.local from ~/.fx/sandbox/vercel");
    }

    // 1. Policy / copy config.
    const policy = try sandbox_policy.load(alloc, fx_home, home);
    defer policy.destroy();
    const copy_cfg = policy.copyConfig();
    var copy_folders: std.ArrayList([]const u8) = .empty;
    for (copy_cfg.folders) |f| {
        try copy_folders.append(arena, try arena.dupe(u8, f));
    }
    const config_error: ?[]const u8 = if (policy.message().len > 0) try arena.dupe(u8, policy.message()) else null;
    if (config_error) |ce| {
        try notes.append(arena, try arena.print("invalid sandbox config: {s}", .{ce}));
    }

    // 2. Open configured provider and query `auth/status`.
    var provider_name: []const u8 = policy.provider();
    var cli_installed = false;
    var cli_version: ?[]const u8 = null;
    var signed_in = false;
    var user: ?[]const u8 = null;
    var linked = false;
    var org_id: ?[]const u8 = null;
    var project_id: ?[]const u8 = null;
    var project_name: ?[]const u8 = null;

    var auth_destination: ?[]const u8 = null;
    var auth_org_id: ?[]const u8 = null;
    var auth_project_id: ?[]const u8 = null;

    switch (try provider.Session.open(alloc, arena, policy.provider(), fx_home, home, null)) {
        .ok => |session| {
            defer session.close();
            provider_name = try arena.dupe(u8, session.name());
            switch (try session.authStatus(arena, true)) {
                .ok => |auth| {
                    const missing_cli = if (auth.login_hint) |h|
                        std.mem.find(u8, h, "not on PATH") != null
                    else
                        false;
                    cli_installed = auth.version != null or !missing_cli;
                    cli_version = auth.version;
                    signed_in = auth.signed_in;
                    user = auth.account;
                    linked = (auth.org_id != null) or auth.ready;
                    org_id = auth.org_id orelse auth.team;
                    project_id = auth.project_id orelse auth.destination;
                    project_name = auth.project;
                    auth_destination = auth.destination;
                    auth_org_id = auth.org_id;
                    auth_project_id = auth.project_id;
                    for (auth.notes) |n| {
                        if (env_local_deleted and std.mem.find(u8, n, ".env.local") != null) continue;
                        try notes.append(arena, n);
                    }
                },
                .err => |ce| {
                    try notes.append(arena, try ce.formatForUser(arena, session.name()));
                },
            }
        },
        .not_found => |m| try notes.append(arena, m),
        .refused => |m| try notes.append(arena, m),
        .invalid => |m| try notes.append(arena, m),
        .protocol_failed => |m| try notes.append(arena, m),
    }

    // 3. Base snapshot (`~/.fx/sandbox/config.json` first, legacy `base.json` read-only fallback),
    //    host prefix, and local sandbox count.
    const host_id_opt = state.readHostIdIfPresent(alloc, fx_home);
    const host_prefix: ?[]const u8 = if (host_id_opt) |hid| blk: {
        const p = state.hostPrefix(&hid);
        break :blk try arena.dupe(u8, &p);
    } else null;

    var base_snapshot: ?[]const u8 = null;
    var base_created_ms: ?i64 = null;
    var base_size_bytes: ?u64 = null;
    if (policy.snapshot()) |cfg_snap| {
        const matches = if (host_id_opt) |hid|
            cfg_snap.belongsTo(&hid, policy.provider(), auth_destination, auth_org_id, auth_project_id)
        else
            false;
        if (matches) {
            base_snapshot = try arena.dupe(u8, cfg_snap.id);
            base_created_ms = cfg_snap.created_ms;
            base_size_bytes = cfg_snap.size_bytes;
        } else {
            try notes.append(
                arena,
                try arena.print(
                    "saved base snapshot {s} belongs to another host, provider, or project and is ignored",
                    .{cfg_snap.id},
                ),
            );
        }
    } else if (try state.readBaseRecord(arena, fx_home)) |legacy_base| {
        base_snapshot = legacy_base.snapshot;
        base_created_ms = legacy_base.created_ms;
    }

    const local_entries = state.listLocalStates(arena, fx_home) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.StateDirUnsafe => blk: {
            try notes.append(arena, "sandbox state directory is a symlink and was not read");
            break :blk &.{};
        },
    };

    const snap: StatusSnapshot = .{
        .provider = provider_name,
        .cli_installed = cli_installed,
        .cli_version = cli_version,
        .signed_in = signed_in,
        .user = user,
        .linked = linked,
        .org_id = org_id,
        .project_id = project_id,
        .project_name = project_name,
        .copy_all = copy_cfg.all,
        .copy_folders = try copy_folders.toOwnedSlice(arena),
        .vcpus = policy.vcpus(),
        .grace_ms = policy.graceMs(),
        .config_error = config_error,
        .base_snapshot = base_snapshot,
        .base_created_ms = base_created_ms,
        .base_size_bytes = base_size_bytes,
        .host_prefix = host_prefix,
        .local_sandbox_count = local_entries.len,
        .notes = try notes.toOwnedSlice(arena),
    };

    var out: std.Io.Writer.Allocating = .init(arena);
    if (as_json) {
        try renderStatusJson(&out.writer, snap);
    } else {
        try renderStatusText(&out.writer, snap, home);
    }
    try writeOut(cb, out.written());
    return 0;
}

pub fn renderStatusJson(w: *std.Io.Writer, snap: StatusSnapshot) !void {
    try w.writeAll("{\"provider\":");
    try text_utils.writeJsonCompact(snap.provider, w);
    try w.print(",\"cli_installed\":{s},\"cli_version\":", .{if (snap.cli_installed) "true" else "false"});
    try text_utils.writeJsonCompact(snap.cli_version, w);
    try w.print(",\"signed_in\":{s},\"user\":", .{if (snap.signed_in) "true" else "false"});
    try text_utils.writeJsonCompact(snap.user, w);
    try w.print(",\"linked\":{s},\"org_id\":", .{if (snap.linked) "true" else "false"});
    try text_utils.writeJsonCompact(snap.org_id, w);
    try w.writeAll(",\"project_id\":");
    try text_utils.writeJsonCompact(snap.project_id, w);
    try w.writeAll(",\"project_name\":");
    try text_utils.writeJsonCompact(snap.project_name, w);
    try w.print(",\"copy_all\":{s},\"copy_folders\":[", .{if (snap.copy_all) "true" else "false"});
    for (snap.copy_folders, 0..) |folder, i| {
        if (i > 0) try w.writeByte(',');
        try text_utils.writeJsonCompact(folder, w);
    }
    try w.writeByte(']');
    try w.writeAll(",\"vcpus\":");
    if (snap.vcpus) |v| {
        try w.print("{d}", .{v});
    } else {
        try w.writeAll("null");
    }
    try w.print(",\"grace_ms\":{d},\"config_error\":", .{snap.grace_ms});
    try text_utils.writeJsonCompact(snap.config_error, w);
    try w.writeAll(",\"base_snapshot\":");
    try text_utils.writeJsonCompact(snap.base_snapshot, w);
    try w.writeAll(",\"base_created_ms\":");
    try writeOptI64Json(w, snap.base_created_ms);
    try w.writeAll(",\"base_size_bytes\":");
    if (snap.base_size_bytes) |sz| {
        try w.print("{d}", .{sz});
    } else {
        try w.writeAll("null");
    }
    try w.writeAll(",\"host_prefix\":");
    try text_utils.writeJsonCompact(snap.host_prefix, w);
    try w.print(",\"local_sandbox_count\":{d},\"notes\":[", .{snap.local_sandbox_count});
    for (snap.notes, 0..) |note, i| {
        if (i > 0) try w.writeByte(',');
        try text_utils.writeJsonCompact(note, w);
    }
    try w.writeAll("]}\n");
}

fn renderStatusText(w: *std.Io.Writer, snap: StatusSnapshot, home: []const u8) !void {
    try w.print("Provider:      {f}\n", .{text_utils.terminalSafe(snap.provider)});
    try w.writeAll("Version:       ");
    if (snap.cli_installed) {
        try w.print("{f}\n", .{text_utils.terminalSafe(snap.cli_version orelse "installed")});
    } else {
        try w.writeAll("not found\n");
    }

    try w.writeAll("Signed in:     ");
    if (snap.signed_in) {
        try w.print("{f}\n", .{text_utils.terminalSafe(snap.user orelse "yes")});
    } else {
        try w.writeAll("no (run `vercel login`)\n");
    }

    try w.writeAll("Team/project:  ");
    if (snap.linked) {
        const proj = snap.project_name orelse snap.project_id orelse "(unknown)";
        const org = snap.org_id orelse "(unknown)";
        try w.print("{f} / {f}\n", .{ text_utils.terminalSafe(org), text_utils.terminalSafe(proj) });
    } else {
        try w.writeAll("not linked\n");
    }

    try w.writeAll("Copy scope:    ");
    if (snap.copy_all) {
        try w.writeAll("all\n");
    } else if (snap.copy_folders.len == 0) {
        try w.writeAll("none (asks per folder)\n");
    } else {
        for (snap.copy_folders, 0..) |f, i| {
            if (i > 0) try w.writeAll(", ");
            try writeShortPath(w, f, home);
        }
        try w.writeByte('\n');
    }

    try w.writeAll("Base snapshot: ");
    if (snap.base_snapshot) |b| {
        try w.print("{f}\n", .{text_utils.terminalSafe(b)});
    } else {
        try w.writeAll("none\n");
    }

    if (snap.host_prefix) |p| {
        try w.print("Host prefix:   {f}\n", .{text_utils.terminalSafe(p)});
    }
    try w.print("Sandboxes:     {d} known locally\n", .{snap.local_sandbox_count});

    for (snap.notes) |note| {
        try w.print("Note:          {f}\n", .{text_utils.terminalSafe(note)});
    }
}

/// Executes `fx sandbox remove [<name>...] [--gone] [--all]` (alias `rm`).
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

    var gone = false;
    var all = false;
    var root_opt: ?[]const u8 = null;
    var explicit_names: std.ArrayList([]const u8) = .empty;

    var parser: cli_flags.Parser = .init(builtin_commands.sandbox_options, rest);
    while (parser.next() catch {
        sync.writeErr(cb, "fx sandbox remove: unknown flag\nusage: fx sandbox remove [<name>...] [--gone] [--all]\n");
        return 2;
    }) |item| switch (item) {
        .positional => |arg| {
            if (arg.len == 0) {
                sync.writeErr(cb, "fx sandbox remove: empty sandbox name\nusage: fx sandbox remove [<name>...] [--gone] [--all]\n");
                return 2;
            }
            try explicit_names.append(arena, arg);
        },
        .option => |match| switch (sync.sandbox_flag_ids[match.index].?) {
            .gone => gone = true,
            .all => all = true,
            .root => {
                const val = match.value orelse {
                    sync.writeErr(cb, "fx sandbox remove: --root requires a value\nusage: fx sandbox remove [<name>...] [--gone] [--all]\n");
                    return 2;
                };
                if (val.len == 0) {
                    sync.writeErr(cb, "fx sandbox remove: --root requires a value\n");
                    return 2;
                }
                root_opt = val;
            },
            else => {
                sync.writeErr(cb, "fx sandbox remove: unsupported flag\nusage: fx sandbox remove [<name>...] [--gone] [--all]\n");
                return 2;
            },
        },
    };

    if ((gone and all) or
        (explicit_names.items.len > 0 and (gone or all)) or
        (root_opt != null and (gone or all or explicit_names.items.len > 0)))
    {
        sync.writeErr(
            cb,
            "fx sandbox remove: combine at most one of <name>..., --gone, or --all\nusage: fx sandbox remove [<name>...] [--gone] [--all]\n",
        );
        return 2;
    }

    const session = switch (try checkEnabledAndOpenSession(alloc, arena, fx_home, home, sandbox_execution_enabled, root_opt, cb)) {
        .ok => |s| s,
        .exit => |code| return code,
    };
    defer session.close();

    const host_id = state.ensureHostId(alloc, fx_home) catch |err| {
        sync.writeErrFmt(arena, cb, "fx: could not initialize sandbox host-id: {s}\n", .{@errorName(err)});
        return 1;
    };
    const own_prefix_arr = state.hostPrefix(&host_id);
    const own_prefix: []const u8 = &own_prefix_arr;

    const local_entries = state.listLocalStates(arena, fx_home) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.StateDirUnsafe => {
            sync.writeErr(cb, "fx: refusing to use symlinked sandbox state directory.\n");
            return 1;
        },
    };

    // Mode 1: explicit `<name>...`
    if (explicit_names.items.len > 0) {
        // Validate EVERY name before making any Vercel CLI call (`SandboxSweep.tla` OnlyOwnPrefixRemoved).
        for (explicit_names.items) |name| {
            if (!list_parse.isOwnSandboxName(own_prefix, name)) {
                sync.writeErrFmt(
                    arena,
                    cb,
                    "fx: refusing to remove '{f}': not owned by this host (expected prefix '{s}').\n",
                    .{ text_utils.terminalSafe(name), own_prefix },
                );
                return 1;
            }
        }

        var to_remove: std.ArrayList([]const u8) = .empty;
        var seen: collections.StringArrayMap(void) = .empty;
        defer seen.deinit(arena);
        var had_failure = false;

        for (explicit_names.items) |name| {
            if (seen.contains(name)) continue;
            try seen.put(arena, name, {});
            if (findLocalByName(local_entries, name)) |le| {
                if (le.busy) {
                    sync.writeErrFmt(
                        arena,
                        cb,
                        "fx: refusing to remove '{f}': sandbox is running a command.\n",
                        .{text_utils.terminalSafe(name)},
                    );
                    had_failure = true;
                    continue;
                }
            }
            try to_remove.append(arena, name);
        }

        const rm_res = try sweep.removeRemoteBoxes(arena, session, own_prefix, to_remove.items);
        if (rm_res.protocol_error) |pe| {
            sync.writeErrFmt(arena, cb, "fx: {f}\n", .{text_utils.terminalSafe(pe)});
            return 255;
        }
        for (rm_res.removed) |name| {
            if (findLocalByName(local_entries, name)) |le| state.deleteStateDir(fx_home, le.key);
            const line = try arena.print("Removed {f}\n", .{text_utils.terminalSafe(name)});
            try writeOut(cb, line);
        }
        for (rm_res.failed) |name| {
            sync.writeErrFmt(arena, cb, "fx: could not remove '{f}'.\n", .{text_utils.terminalSafe(name)});
            had_failure = true;
        }
        return if (had_failure) 1 else 0;
    }

    // Mode 2: `--gone` or `--all`
    if (gone or all) {
        const remote_res = try sweep.listRemoteBoxes(arena, session, own_prefix);
        const remote = switch (remote_res) {
            .ok => |r| r,
            .cli_missing => {
                sync.writeErr(
                    cb,
                    "fx: the Vercel CLI (vercel) is not on PATH. Install it, then sign in with vercel login.\n",
                );
                return 1;
            },
            .protocol_failed => |detail| {
                sync.writeErrFmt(arena, cb, "fx: {f}\n", .{text_utils.terminalSafe(detail)});
                return 255;
            },
            .failed => |detail| {
                sync.writeErrFmt(arena, cb, "fx: could not list sandboxes: {f}\n", .{text_utils.terminalSafe(detail)});
                return 1;
            },
        };

        if (remote.truncated) {
            sync.writeErr(cb, "fx: sandbox list reached the safety cap; keeping local state for unshown sandboxes.\n");
        }

        const inputs = try sweep.buildSweepInputs(arena, local_entries);
        const plan = try list_parse.planSweep(
            arena,
            inputs,
            remote.boxes,
            own_prefix,
            null,
            if (all) .remove_all else .remove_gone,
            io_mod.milliTimestamp(),
            !remote.truncated,
        );

        var had_failure = false;
        for (plan.busy_skipped) |name| {
            if (all) {
                sync.writeErrFmt(
                    arena,
                    cb,
                    "fx: refusing to remove '{f}': sandbox is running a command.\n",
                    .{text_utils.terminalSafe(name)},
                );
                had_failure = true;
            } else {
                sync.writeErrFmt(
                    arena,
                    cb,
                    "fx: skipped '{f}': sandbox is running a command.\n",
                    .{text_utils.terminalSafe(name)},
                );
            }
        }

        for (plan.drop_local_keys) |k| {
            state.deleteStateDir(fx_home, k);
        }

        const rm_res = try sweep.removeRemoteBoxes(arena, session, own_prefix, plan.remote_remove);
        if (rm_res.protocol_error) |pe| {
            sync.writeErrFmt(arena, cb, "fx: {f}\n", .{text_utils.terminalSafe(pe)});
            return 255;
        }
        var removed_set: collections.StringArrayMap(void) = .empty;
        defer removed_set.deinit(arena);
        for (rm_res.removed) |name| {
            try removed_set.put(arena, name, {});
            const line = try arena.print("Removed {f}\n", .{text_utils.terminalSafe(name)});
            try writeOut(cb, line);
        }
        for (plan.remote_remove, 0..) |name, i| {
            if (removed_set.contains(name)) {
                if (plan.remote_keys[i]) |k| state.deleteStateDir(fx_home, k);
            }
        }
        for (rm_res.failed) |name| {
            sync.writeErrFmt(arena, cb, "fx: could not remove '{f}'.\n", .{text_utils.terminalSafe(name)});
            had_failure = true;
        }

        if (rm_res.removed.len == 0 and plan.drop_local_keys.len == 0 and !had_failure) {
            try writeOut(cb, "Nothing to remove.\n");
        }
        return if (had_failure) 1 else 0;
    }

    // Mode 3: current worktree for current owner
    const owner = state.resolveOwner(io_mod.getenv("FX_SANDBOX_OWNER"));
    const raw_root = root_opt orelse ".";
    const resolved_cwd = io_mod.realpathAlloc(arena, raw_root) catch |err| {
        sync.writeErrFmt(arena, cb, "fx: could not resolve {f}: {s}\n", .{ text_utils.terminalSafe(raw_root), @errorName(err) });
        return 1;
    };
    const git_top = try git_ops.resolveGitToplevel(arena, resolved_cwd);
    const real_root = git_top orelse (if (root_opt != null) resolved_cwd else sync.findWorktreeRoot(arena, resolved_cwd));
    const key = state.computeStateKey(&host_id, owner, real_root);
    const box_name_arr = state.computeBoxName(&host_id, key);
    const box_name: []const u8 = &box_name_arr;

    var found: ?state.LocalStateEntry = null;
    for (local_entries) |e| {
        if (std.mem.eql(u8, e.key, &key)) {
            found = e;
            break;
        }
    }
    const entry = found orelse {
        try writeOut(cb, "No sandbox for this worktree.\n");
        return 0;
    };
    if (entry.busy) {
        sync.writeErrFmt(
            arena,
            cb,
            "fx: refusing to remove '{s}': sandbox is running a command.\n",
            .{box_name},
        );
        return 1;
    }

    const rm_res = try sweep.removeRemoteBoxes(arena, session, own_prefix, &.{box_name});
    if (rm_res.protocol_error) |pe| {
        sync.writeErrFmt(arena, cb, "fx: {f}\n", .{text_utils.terminalSafe(pe)});
        return 255;
    }
    if (rm_res.failed.len > 0) {
        sync.writeErrFmt(arena, cb, "fx: could not remove '{s}'.\n", .{box_name});
        return 1;
    }
    state.deleteStateDir(fx_home, &key);
    const line = try arena.print("Removed {s}\n", .{box_name});
    try writeOut(cb, line);
    return 0;
}

/// Executes `fx sandbox shell [--root <dir>] [--cwd <dir>]`.
/// Copies when the sandbox is missing or clean, and still opens the shell even
/// when the sandbox copy has unpulled changes (without overwriting them).
pub fn executeShell(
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
    var cwd_opt: ?[]const u8 = null;
    var parser: cli_flags.Parser = .init(builtin_commands.sandbox_options, rest);
    while (parser.next() catch {
        sync.writeErr(cb, "fx sandbox shell: unknown flag\nusage: fx sandbox shell [--root <dir>] [--cwd <dir>]\n");
        return 2;
    }) |item| switch (item) {
        .positional => {
            sync.writeErr(cb, "fx sandbox shell: unexpected argument\nusage: fx sandbox shell [--root <dir>] [--cwd <dir>]\n");
            return 2;
        },
        .option => |match| switch (sync.sandbox_flag_ids[match.index].?) {
            .root => {
                const val = match.value orelse {
                    sync.writeErr(cb, "fx sandbox shell: --root requires a value\nusage: fx sandbox shell [--root <dir>] [--cwd <dir>]\n");
                    return 2;
                };
                if (val.len == 0) {
                    sync.writeErr(cb, "fx sandbox shell: --root requires a value\n");
                    return 2;
                }
                root_opt = val;
            },
            .cwd => {
                const val = match.value orelse {
                    sync.writeErr(cb, "fx sandbox shell: --cwd requires a value\nusage: fx sandbox shell [--root <dir>] [--cwd <dir>]\n");
                    return 2;
                };
                if (val.len == 0) {
                    sync.writeErr(cb, "fx sandbox shell: --cwd requires a value\n");
                    return 2;
                }
                cwd_opt = val;
            },
            else => {
                sync.writeErr(cb, "fx sandbox shell: unsupported flag\nusage: fx sandbox shell [--root <dir>] [--cwd <dir>]\n");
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

    const owner_env = io_mod.getenv("FX_SANDBOX_OWNER");
    const is_agent = owner_env != null and owner_env.?.len > 0;
    const owner = state.resolveOwner(owner_env);

    const raw_cwd = cwd_opt orelse ".";
    const real_cwd = io_mod.realpathAlloc(arena, raw_cwd) catch |err| {
        sync.writeErrFmt(arena, cb, "fx: could not resolve cwd {f}: {s}\n", .{ text_utils.terminalSafe(raw_cwd), @errorName(err) });
        return 125;
    };
    const explicit_root: ?[]const u8 = if (root_opt) |r|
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
    const git_top = try git_ops.resolveGitToplevel(arena, real_cwd);
    const real_root = git_top orelse (explicit_root orelse sync.findWorktreeRoot(arena, real_cwd));
    const is_plain_candidate = git_top == null and !state.isGitWorktree(real_root);

    const policy = try sandbox_policy.load(alloc, fx_home, home);
    defer policy.destroy();
    if (policy.message().len > 0) {
        sync.writeErrFmt(arena, cb, "fx: invalid sandbox config: {f}\n", .{text_utils.terminalSafe(policy.message())});
        return 125;
    }

    const session = switch (try sync.openProviderOrReport(alloc, arena, policy.provider(), fx_home, home, real_root, cb)) {
        .ok => |s| s,
        .exit => |code| return code,
    };
    defer session.close();

    if (!session.hasFeature(.shell)) {
        sync.writeErrFmt(
            arena,
            cb,
            "fx: {f} has no shell, so it cannot open an interactive shell\n",
            .{text_utils.terminalSafe(session.name())},
        );
        return 125;
    }

    const auth = switch (try sync.ensureProviderReady(arena, session, cb)) {
        .ok => |a| a,
        .exit => |code| return code,
    };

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

    const host_id = state.ensureHostId(alloc, fx_home) catch |err| {
        sync.writeErrFmt(arena, cb, "fx: could not initialize sandbox host-id: {s}\n", .{@errorName(err)});
        return 125;
    };
    const base_snapshot_id = sync.resolveOwnedCreateSnapshot(arena, policy, false, &host_id, auth, cb);
    const own_prefix_arr = state.hostPrefix(&host_id);
    const own_prefix: []const u8 = &own_prefix_arr;
    const key = state.computeStateKey(&host_id, owner, real_root);
    const box_name_arr = state.computeBoxName(&host_id, key);
    const box_name: []const u8 = &box_name_arr;

    const helper_script = cold_blob.sandbox_helper.slice(0);
    const helper_sha_arr = state.helperSha12(helper_script);
    const helper_sha: []const u8 = &helper_sha_arr;
    const remote_helper_path = try arena.print("/tmp/fx-sandbox/helper-{s}.sh", .{helper_sha});
    const vcpus = policy.vcpus();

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

    // Ensure sandbox exists and copy when clean; if sandbox copy is dirty, keep
    // its changes intact and still open the interactive shell.
    var existing_box = try state.readBoxRecord(arena, &state_dir);
    var box_verified_live = false;
    if (existing_box == null) {
        switch (try sync.prepareFreshBox(alloc, arena, session, fx_home, own_prefix, &state_dir, box_name, owner, real_root, base_snapshot_id, vcpus, helper_script, helper_sha, remote_helper_path, cb)) {
            .ok => {},
            .failed => return 125,
            .protocol_failed => return 255,
        }
        existing_box = try state.readBoxRecord(arena, &state_dir);
        box_verified_live = true;
    } else if (!std.mem.eql(u8, existing_box.?.helper_sha, helper_sha)) {
        switch (try sync.uploadHelper(arena, session, box_name, helper_script, remote_helper_path, cb)) {
            .ok => {},
            .protocol_failed => return 255,
            .failed => {
                switch (try sync.recreateFreshBox(alloc, arena, session, fx_home, own_prefix, &state_dir, box_name, owner, real_root, base_snapshot_id, vcpus, helper_script, helper_sha, remote_helper_path, cb)) {
                    .ok => {},
                    .failed => return 125,
                    .protocol_failed => return 255,
                }
            },
        }
        existing_box = try state.readBoxRecord(arena, &state_dir);
        box_verified_live = true;
    }

    if (is_plain_candidate) {
        const include_specs = try policy.includeFor(arena, real_root);
        const plain_res = try plain.inspectPlainDir(alloc, arena, real_root, home, include_specs, &state_dir);
        switch (plain_res) {
            .ok => |snap| {
                var needs_copy = true;
                if (try plain.readSentRecord(arena, &state_dir)) |sent| {
                    if (std.mem.eql(u8, &sent.digest, &snap.digest)) {
                        needs_copy = false;
                    }
                }
                if (!needs_copy and !box_verified_live) {
                    if (sync.extendSandboxStatus(arena, session, box_name) == .not_found_or_stopped) {
                        switch (try sync.recreateFreshBox(alloc, arena, session, fx_home, own_prefix, &state_dir, box_name, owner, real_root, base_snapshot_id, vcpus, helper_script, helper_sha, remote_helper_path, cb)) {
                            .ok => {},
                            .failed => return 125,
                            .protocol_failed => return 255,
                        }
                        needs_copy = true;
                    }
                    box_verified_live = true;
                }
                if (needs_copy) {
                    const copy_res = try sync.copyPlainDir(alloc, arena, session, &state_dir, box_name, remote_helper_path, snap, false, cb);
                    switch (copy_res) {
                        .copied => box_verified_live = true,
                        .dirty => {
                            box_verified_live = true;
                            sync.writeErr(cb, "fx: sandbox copy has unpulled changes; opening shell without copying over them.\n");
                        },
                        .not_found_or_stopped => {
                            switch (try sync.recreateFreshBox(alloc, arena, session, fx_home, own_prefix, &state_dir, box_name, owner, real_root, base_snapshot_id, vcpus, helper_script, helper_sha, remote_helper_path, cb)) {
                                .ok => {},
                                .failed => return 125,
                                .protocol_failed => return 255,
                            }
                            const retry = try sync.copyPlainDir(alloc, arena, session, &state_dir, box_name, remote_helper_path, snap, false, cb);
                            if (retry == .protocol_failed) return 255;
                            if (retry != .copied and retry != .dirty) return 125;
                            box_verified_live = true;
                        },
                        .helper_missing => {
                            switch (try sync.uploadHelper(arena, session, box_name, helper_script, remote_helper_path, cb)) {
                                .ok => {},
                                .failed => return 125,
                                .protocol_failed => return 255,
                            }
                            const retry = try sync.copyPlainDir(alloc, arena, session, &state_dir, box_name, remote_helper_path, snap, false, cb);
                            if (retry == .protocol_failed) return 255;
                            if (retry != .copied and retry != .dirty) return 125;
                            box_verified_live = true;
                        },
                        .protocol_failed => return 255,
                        .busy, .failed => return 125,
                    }
                }
            },
            else => {
                sync.reportPlainInspectFailure(arena, cb, real_root, plain_res);
                return 125;
            },
        }
    } else {
        const include_specs = try policy.includeFor(arena, real_root);
        const wt_res = try git_ops.inspectWorktree(arena, real_cwd, include_specs);
        switch (wt_res) {
            .ok => |wt| {
                // Re-verify that the re-inspected git worktree root still matches
                // the consented root so a concurrent symlink swap on `real_cwd`
                // cannot upload a different repository (`vercel-labs/fx/217`).
                if (!std.mem.eql(u8, wt.top, real_root)) {
                    sync.writeErrFmt(
                        arena,
                        cb,
                        "fx: resolved git worktree root ({f}) does not match consented root ({f}); refusing to copy.\n",
                        .{ text_utils.terminalSafe(wt.top), text_utils.terminalSafe(real_root) },
                    );
                    return 125;
                }
                var needs_copy = true;
                if (try state.readCopiedRecord(arena, &state_dir)) |copied| {
                    if (std.mem.eql(u8, copied.sha, wt.head_sha) and
                        std.mem.eql(u8, copied.tree, wt.tree_oid) and
                        std.mem.eql(u8, copied.includes_hash, &wt.includes_hash))
                    {
                        needs_copy = false;
                    }
                }
                if (!needs_copy and !box_verified_live) {
                    if (sync.extendSandboxStatus(arena, session, box_name) == .not_found_or_stopped) {
                        switch (try sync.recreateFreshBox(alloc, arena, session, fx_home, own_prefix, &state_dir, box_name, owner, real_root, base_snapshot_id, vcpus, helper_script, helper_sha, remote_helper_path, cb)) {
                            .ok => {},
                            .failed => return 125,
                            .protocol_failed => return 255,
                        }
                        needs_copy = true;
                    }
                    box_verified_live = true;
                }
                if (needs_copy) {
                    const copy_res = try sync.copyWorktree(alloc, arena, session, &state_dir, box_name, remote_helper_path, home, wt, false, cb);
                    switch (copy_res) {
                        .copied => box_verified_live = true,
                        .dirty => {
                            box_verified_live = true;
                            sync.writeErr(cb, "fx: sandbox copy has unpulled changes; opening shell without copying over them.\n");
                        },
                        .not_found_or_stopped => {
                            switch (try sync.recreateFreshBox(alloc, arena, session, fx_home, own_prefix, &state_dir, box_name, owner, real_root, base_snapshot_id, vcpus, helper_script, helper_sha, remote_helper_path, cb)) {
                                .ok => {},
                                .failed => return 125,
                                .protocol_failed => return 255,
                            }
                            const retry = try sync.copyWorktree(alloc, arena, session, &state_dir, box_name, remote_helper_path, home, wt, false, cb);
                            if (retry == .protocol_failed) return 255;
                            if (retry != .copied and retry != .dirty) return 125;
                            box_verified_live = true;
                        },
                        .helper_missing => {
                            switch (try sync.uploadHelper(arena, session, box_name, helper_script, remote_helper_path, cb)) {
                                .ok => {},
                                .failed => return 125,
                                .protocol_failed => return 255,
                            }
                            const retry = try sync.copyWorktree(alloc, arena, session, &state_dir, box_name, remote_helper_path, home, wt, false, cb);
                            if (retry == .protocol_failed) return 255;
                            if (retry != .copied and retry != .dirty) return 125;
                            box_verified_live = true;
                        },
                        .protocol_failed => return 255,
                        .busy, .failed => return 125,
                    }
                }
            },
            .not_git => {
                sync.writeErrFmt(
                    arena,
                    cb,
                    "fx: {f} has a broken or unreadable .git entry, so fx did not open a shell.\n",
                    .{text_utils.terminalSafe(real_root)},
                );
                return 125;
            },
            else => {
                sync.reportGitInspectFailure(arena, cb, real_root, wt_res, null);
                return 125;
            },
        }
    }

    // Hold shared lock while the interactive shell session runs so a concurrent sweep skips it.
    try lock.switchMode(false);

    const now_ms = io_mod.milliTimestamp();
    if (!box_verified_live) {
        if (existing_box) |b| {
            if (now_ms - b.used_ms >= pre_shell_extend_age_ms) {
                sync.extendSandboxBestEffort(arena, session, box_name);
            }
        }
    }

    const conn = switch (try session.connect(arena, box_name, real_cwd)) {
        .ok => |c| c,
        .err => |ce| {
            const detail = try ce.formatForUser(arena, session.name());
            sync.writeErrFmt(arena, cb, "fx: {f}\n", .{text_utils.terminalSafe(detail)});
            return if (ce.isProtocolOrCrash()) 255 else 125;
        },
    };
    const exit_code = runInteractiveConnect(arena, conn, fx_home, real_root, session.name(), cb);

    // Best-effort refresh of `used_ms` after the interactive shell closes.
    if (state.readBoxRecord(arena, &state_dir) catch null) |rec| {
        var updated = rec;
        updated.used_ms = io_mod.milliTimestamp();
        // Refreshing used_ms is best-effort; worst case next run extends early.
        state.writeBoxRecord(alloc, &state_dir, updated) catch {};
    }

    return exit_code;
}

fn runInteractiveConnect(
    arena: Allocator,
    conn: wire.ConnectResult,
    fx_home: []const u8,
    extra_forbidden_root: []const u8,
    provider_name: []const u8,
    cb: IoCallbacks,
) u8 {
    const zio = io_mod.getIo();
    const forbidden = resolve_mod.workspaceForbiddenRoots(arena, extra_forbidden_root) catch return 125;
    const trusted_bin = resolve_mod.resolveTrustedExecutable(arena, conn.argv[0], io_mod.getenv("PATH"), forbidden) catch |err| {
        switch (err) {
            error.InWorkspace => {
                sync.writeErrFmt(
                    arena,
                    cb,
                    "fx: provider {f} broke the protocol: connect executable lies inside the workspace\n",
                    .{text_utils.terminalSafe(provider_name)},
                );
                return 255;
            },
            error.FileNotFound => {
                sync.writeErrFmt(
                    arena,
                    cb,
                    "fx: could not find shell command '{f}' on PATH.\n",
                    .{text_utils.terminalSafe(conn.argv[0])},
                );
                return 125;
            },
            error.OutOfMemory => return 125,
        }
    };

    const argv = arena.alloc([]const u8, conn.argv.len) catch return 125;
    argv[0] = trusted_bin;
    if (conn.argv.len > 1) @memcpy(argv[1..], conn.argv[1..]);

    var inherited = io_mod.cloneEnvironMap(arena) catch std.process.Environ.Map.init(arena);
    const custom_secret_envs = resolve_mod.readCustomProviderSecretEnvNames(arena, fx_home) catch &.{};
    var env_map = resolve_mod.buildProviderEnvironMap(arena, &inherited, custom_secret_envs, forbidden) catch return 125;
    for (conn.env) |pair| {
        if (resolve_mod.isStrippedProviderEnv(pair.key)) continue;
        if (resolve_mod.isInNameList(custom_secret_envs, pair.key)) continue;
        env_map.put(pair.key, pair.value) catch return 125;
    }

    const safe_cwd: std.process.Child.Cwd = if (conn.cwd) |c| .{ .path = c } else resolve_mod.safeProviderCwd(arena, fx_home);

    var prev_int: std.posix.Sigaction = undefined;
    const have_sig = comptime (builtin.target.os.tag != .wasi and !builtin.is_test);
    if (have_sig) {
        const ignore_act: std.posix.Sigaction = .{
            .handler = .{ .handler = std.posix.SIG.IGN },
            .mask = std.posix.sigemptyset(),
            .flags = 0,
        };
        std.posix.sigaction(.INT, &ignore_act, &prev_int);
    }
    defer if (have_sig) {
        std.posix.sigaction(.INT, &prev_int, null);
    };

    const spawned = process_group.spawn(zio, .{
        .argv = argv,
        .cwd = safe_cwd,
        .environ_map = &env_map,
        .stdin = .inherit,
        .stdout = .inherit,
        .stderr = .inherit,
    }, .{}) catch |err| {
        sync.writeErrFmt(arena, cb, "fx: could not start interactive sandbox shell: {s}\n", .{@errorName(err)});
        return 125;
    };
    var child = spawned.child;
    defer process_group.release(spawned.slot);

    const term = child.wait(zio) catch return 1;
    return switch (term) {
        .exited => |code| code,
        .signal => |sig| blk: {
            const num: u32 = @backingInt(sig);
            break :blk @intCast(@min(255, 128 + num));
        },
        else => 1,
    };
}

pub const SetupSnapshot = struct {
    provider: []const u8,
    applied: bool,
    done: bool,
    ready: bool = false,
    step: ?[]const u8 = null,
    prompt: ?[]const u8 = null,
    only_option: bool = false,
    options: []const wire.SetupOption = &.{},
    next_command: ?[]const u8 = null,
    destination: ?[]const u8 = null,
    summary: ?[]const u8 = null,
};

/// Executes `fx sandbox setup [--json] [--step <name>] [--choice <key>=<value>]...`.
/// Never reads from stdin or prompts; every step is driven strictly by `--choice`
/// so agents (with only the shell tool) and scripts can complete setup alone.
pub fn executeSetup(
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
    var step_opt: ?[]const u8 = null;
    var choices: std.ArrayList(wire.ConnectEnvPair) = .empty;

    var parser: cli_flags.Parser = .init(builtin_commands.sandbox_options, rest);
    while (parser.next() catch {
        sync.writeErr(cb, "fx sandbox setup: unknown flag\nusage: fx sandbox setup [--json] [--step <name>] [--choice <key>=<value>]...\n");
        return 2;
    }) |item| switch (item) {
        .positional => {
            sync.writeErr(cb, "fx sandbox setup: unexpected argument\nusage: fx sandbox setup [--json] [--step <name>] [--choice <key>=<value>]...\n");
            return 2;
        },
        .option => |match| switch (sync.sandbox_flag_ids[match.index].?) {
            .json => as_json = true,
            .step => {
                const v = match.value orelse {
                    sync.writeErr(cb, "fx sandbox setup: --step requires a value\n");
                    return 2;
                };
                if (v.len == 0 or std.mem.findScalar(u8, v, 0) != null) {
                    sync.writeErr(cb, "fx sandbox setup: invalid --step value\n");
                    return 2;
                }
                step_opt = v;
            },
            .choice => {
                const raw = match.value orelse {
                    sync.writeErr(cb, "fx sandbox setup: --choice requires <key>=<value>\n");
                    return 2;
                };
                const eq = std.mem.findScalar(u8, raw, '=') orelse {
                    sync.writeErr(cb, "fx sandbox setup: --choice must be <key>=<value>\n");
                    return 2;
                };
                const key = raw[0..eq];
                const val = raw[eq + 1 ..];
                if (key.len == 0 or val.len == 0 or
                    std.mem.findScalar(u8, key, 0) != null or
                    std.mem.findScalar(u8, val, 0) != null)
                {
                    sync.writeErr(cb, "fx sandbox setup: --choice requires non-empty <key>=<value>\n");
                    return 2;
                }
                // Replace prior value for the same key if repeated, else append.
                var replaced = false;
                for (choices.items) |*existing| {
                    if (std.mem.eql(u8, existing.key, key)) {
                        existing.value = val;
                        replaced = true;
                        break;
                    }
                }
                if (!replaced) {
                    try choices.append(arena, .{ .key = key, .value = val });
                }
            },
            else => {
                sync.writeErr(cb, "fx sandbox setup: unsupported flag\nusage: fx sandbox setup [--json] [--step <name>] [--choice <key>=<value>]...\n");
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

    const policy = try sandbox_policy.load(alloc, fx_home, home);
    defer policy.destroy();
    if (policy.message().len > 0) {
        sync.writeErrFmt(arena, cb, "fx: invalid sandbox config: {f}\n", .{text_utils.terminalSafe(policy.message())});
        return 125;
    }

    const session = switch (try sync.openProviderOrReport(alloc, arena, policy.provider(), fx_home, home, null, cb)) {
        .ok => |s| s,
        .exit => |code| return code,
    };
    defer session.close();

    // When the provider lacks the `setup` feature, fall back to its own auth/status hint.
    if (!session.hasFeature(.setup)) {
        switch (try session.authStatus(arena, true)) {
            .ok => |st| {
                if (st.ready) {
                    const summary = try arena.print(
                        "Sandbox provider '{s}' is already configured ({s}).",
                        .{ session.name(), st.destination orelse "ready" },
                    );
                    const snap: SetupSnapshot = .{
                        .provider = session.name(),
                        .applied = false,
                        .done = true,
                        .ready = true,
                        .destination = st.destination,
                        .summary = summary,
                    };
                    var out: std.Io.Writer.Allocating = .init(arena);
                    if (as_json) try renderSetupJson(&out.writer, snap) else try renderSetupText(&out.writer, snap);
                    try writeOut(cb, out.written());
                    return 0;
                }
                const hint = st.setup_hint orelse st.login_hint orelse try arena.print(
                    "fx: sandbox provider '{s}' does not support `fx sandbox setup`; configure it directly.",
                    .{session.name()},
                );
                sync.writeErr(cb, hint);
                if (hint.len == 0 or hint[hint.len - 1] != '\n') sync.writeErr(cb, "\n");
                return 125;
            },
            .err => |ce| {
                const msg = try ce.formatForUser(arena, session.name());
                sync.writeErrFmt(arena, cb, "fx: {f}\n", .{text_utils.terminalSafe(msg)});
                return if (ce.isProtocolOrCrash()) 255 else 125;
            },
        }
    }

    const opts = switch (try session.setupOptions(arena, step_opt, choices.items)) {
        .ok => |r| r,
        .err => |ce| {
            const msg = try ce.formatForUser(arena, session.name());
            sync.writeErrFmt(arena, cb, "fx: {f}\n", .{text_utils.terminalSafe(msg)});
            return if (ce.isProtocolOrCrash()) 255 else 125;
        },
    };

    if (!opts.done) {
        const next_cmd = try buildNextSetupCommand(arena, choices.items, opts.step, opts.options);
        const snap: SetupSnapshot = .{
            .provider = session.name(),
            .applied = false,
            .done = false,
            .step = opts.step,
            .prompt = opts.prompt,
            .only_option = opts.options.len == 1,
            .options = opts.options,
            .next_command = next_cmd,
        };
        var out: std.Io.Writer.Allocating = .init(arena);
        if (as_json) try renderSetupJson(&out.writer, snap) else try renderSetupText(&out.writer, snap);
        try writeOut(cb, out.written());
        return 0;
    }

    const applied = switch (try session.setupApply(arena, choices.items)) {
        .ok => |r| r,
        .err => |ce| {
            const msg = try ce.formatForUser(arena, session.name());
            sync.writeErrFmt(arena, cb, "fx: {f}\n", .{text_utils.terminalSafe(msg)});
            return if (ce.isProtocolOrCrash()) 255 else 125;
        },
    };

    const snap: SetupSnapshot = .{
        .provider = session.name(),
        .applied = true,
        .done = true,
        .ready = applied.ready,
        .destination = applied.destination,
        .summary = applied.summary,
    };
    var out: std.Io.Writer.Allocating = .init(arena);
    if (as_json) try renderSetupJson(&out.writer, snap) else try renderSetupText(&out.writer, snap);
    try writeOut(cb, out.written());
    return if (applied.ready) 0 else 125;
}

fn buildNextSetupCommand(
    arena: Allocator,
    prior: []const wire.ConnectEnvPair,
    next_step: ?[]const u8,
    options: []const wire.SetupOption,
) Allocator.Error![]const u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    const w = &out.writer;
    w.writeAll("fx sandbox setup") catch return error.OutOfMemory;
    for (prior) |pair| {
        if (next_step) |ns| {
            if (std.mem.eql(u8, pair.key, ns)) continue;
        }
        w.print(" --choice {f}={f}", .{
            text_utils.terminalSafe(pair.key),
            text_utils.terminalSafe(pair.value),
        }) catch return error.OutOfMemory;
    }
    if (next_step) |ns| {
        const val_hint = if (options.len == 1) options[0].id else "<id>";
        w.print(" --choice {f}={f}", .{
            text_utils.terminalSafe(ns),
            text_utils.terminalSafe(val_hint),
        }) catch return error.OutOfMemory;
    }
    return out.toOwnedSlice();
}

fn renderSetupText(w: *std.Io.Writer, snap: SetupSnapshot) !void {
    if (snap.applied or snap.done) {
        if (snap.summary) |s| {
            try w.print("{f}\n", .{text_utils.terminalSafe(s)});
        } else if (snap.destination) |d| {
            try w.print("Configured {f}: {f}\n", .{
                text_utils.terminalSafe(snap.provider),
                text_utils.terminalSafe(d),
            });
        }
        return;
    }
    if (snap.prompt) |p| {
        try w.print("{f}\n", .{text_utils.terminalSafe(p)});
    }
    for (snap.options) |opt| {
        if (std.mem.eql(u8, opt.id, opt.label)) {
            try w.print("  {f}", .{text_utils.terminalSafe(opt.id)});
        } else {
            try w.print("  {f}  ({f})", .{
                text_utils.terminalSafe(opt.id),
                text_utils.terminalSafe(opt.label),
            });
        }
        if (opt.can_create) {
            try w.writeAll(" [can create]");
        }
        try w.writeByte('\n');
    }
    if (snap.only_option) {
        try w.writeAll("(only option; can be selected without asking)\n");
    }
    if (snap.next_command) |cmd| {
        try w.print("Next: {s}\n", .{cmd});
    }
}

fn renderSetupJson(w: *std.Io.Writer, snap: SetupSnapshot) !void {
    try w.writeAll("{\"provider\":");
    try text_utils.writeJsonCompact(snap.provider, w);
    try w.print(",\"applied\":{s},\"done\":{s},\"ready\":{s}", .{
        if (snap.applied) "true" else "false",
        if (snap.done) "true" else "false",
        if (snap.ready) "true" else "false",
    });
    try w.writeAll(",\"step\":");
    try text_utils.writeJsonCompact(snap.step, w);
    try w.writeAll(",\"prompt\":");
    try text_utils.writeJsonCompact(snap.prompt, w);
    try w.print(",\"only_option\":{s},\"options\":[", .{if (snap.only_option) "true" else "false"});
    for (snap.options, 0..) |opt, i| {
        if (i > 0) try w.writeByte(',');
        try w.writeAll("{\"id\":");
        try text_utils.writeJsonCompact(opt.id, w);
        try w.writeAll(",\"label\":");
        try text_utils.writeJsonCompact(opt.label, w);
        try w.print(",\"can_create\":{s}}}", .{if (opt.can_create) "true" else "false"});
    }
    try w.writeAll("],\"next_command\":");
    try text_utils.writeJsonCompact(snap.next_command, w);
    try w.writeAll(",\"destination\":");
    try text_utils.writeJsonCompact(snap.destination, w);
    try w.writeAll(",\"summary\":");
    try text_utils.writeJsonCompact(snap.summary, w);
    try w.writeAll("}\n");
}

fn writeOptBoolJson(w: *std.Io.Writer, value: ?bool) !void {
    if (value) |v| {
        try w.writeAll(if (v) "true" else "false");
    } else {
        try w.writeAll("null");
    }
}

fn writeOptI64Json(w: *std.Io.Writer, value: ?i64) !void {
    if (value) |v| {
        try w.print("{d}", .{v});
    } else {
        try w.writeAll("null");
    }
}

test "ListSnapshot renders identical data to JSON and text" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const snap: ListSnapshot = .{
        .prefix = "fxs-a1b2c3d4-",
        .sandboxes = &.{
            .{
                .name = "fxs-a1b2c3d4-0123456789ab",
                .state = "running",
                .owner = "shell",
                .owner_alive = true,
                .root = "/Users/example/repo",
                .worktree_exists = true,
                .kind = "git",
                .busy = false,
                .known_locally = true,
                .created_ms = 1_000_000,
                .used_ms = 1_060_000,
            },
        },
    };

    var j_out: std.Io.Writer.Allocating = .init(arena);
    try renderListJson(&j_out.writer, snap);
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena, j_out.written(), .{});
    const obj = parsed.object;
    try std.testing.expectEqualStrings("fxs-a1b2c3d4-", obj.get("prefix").?.string);
    const arr = obj.get("sandboxes").?.array;
    try std.testing.expectEqual(@as(usize, 1), arr.items.len);
    try std.testing.expectEqualStrings("fxs-a1b2c3d4-0123456789ab", arr.items[0].object.get("name").?.string);

    var t_out: std.Io.Writer.Allocating = .init(arena);
    try renderListText(&t_out.writer, snap, "/Users/example", 1_120_000);
    try std.testing.expect(std.mem.find(u8, t_out.written(), "fxs-a1b2c3d4-0123456789ab") != null);
    try std.testing.expect(std.mem.find(u8, t_out.written(), "~/repo") != null);
}

test "StatusSnapshot renders valid JSON and text from one struct" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const snap: StatusSnapshot = .{
        .cli_installed = true,
        .cli_version = "Vercel CLI 68.2.0",
        .signed_in = true,
        .user = "example-user",
        .linked = true,
        .org_id = "team_example_1",
        .project_id = "prj_example_1",
        .project_name = "fx-sandbox",
        .copy_all = false,
        .copy_folders = &.{"/Users/example/code"},
        .vcpus = 8,
        .grace_ms = 5000,
        .config_error = null,
        .base_snapshot = "snap_abc123",
        .base_created_ms = 1700000000000,
        .host_prefix = "fxs-a1b2c3d4-",
        .local_sandbox_count = 2,
        .notes = &.{"removed .env.local from ~/.fx/sandbox/vercel"},
    };

    var j_out: std.Io.Writer.Allocating = .init(arena);
    try renderStatusJson(&j_out.writer, snap);
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena, j_out.written(), .{});
    try std.testing.expectEqualStrings("fx-sandbox", parsed.object.get("project_name").?.string);
    try std.testing.expectEqualStrings("snap_abc123", parsed.object.get("base_snapshot").?.string);
    try std.testing.expectEqual(@as(i64, 2), parsed.object.get("local_sandbox_count").?.integer);

    var t_out: std.Io.Writer.Allocating = .init(arena);
    try renderStatusText(&t_out.writer, snap, "/Users/example");
    try std.testing.expect(std.mem.find(u8, t_out.written(), "fx-sandbox") != null);
    try std.testing.expect(std.mem.find(u8, t_out.written(), "snap_abc123") != null);
    try std.testing.expect(std.mem.find(u8, t_out.written(), "~/code") != null);
}
