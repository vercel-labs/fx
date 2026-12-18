//! The v1 side of converting v1 sessions to v2 when they are opened (D55,
//! D56, D59 to D61, `tests/tla/session_manager/V1Conversion.tla`).
//!
//! It locks a v1 family (the root and the children in its registry) with
//! v1's own writer lock, reads every member read-only through v1's readers,
//! fingerprints what it read, and removes a converted member's v1 folder by
//! renaming it into `trash_dir_name` and deleting it there (D60). It writes
//! no v1 file: taking a lock may create a missing `session.lock`, which is
//! not content (D61). `session_adapter.zig` writes what this reads into v2;
//! this file never sees the session manager.

const std = @import("std");
const collections = @import("../shared/collections.zig");
const debug_trace = @import("../shared/debug_trace.zig");
const image_attachments = @import("../images/image_attachments.zig");
const io_mod = @import("../shared/io.zig");
const types = @import("../shared/types.zig");
const profile_paths = @import("../shared/profile_paths.zig");
const text_utils = @import("../shared/text_utils.zig");
const session_event = @import("session_event.zig");
const session_codec = @import("session_codec.zig");
const session_log = @import("session_log.zig");
const session_store = @import("session_store.zig");
const session_catalog_cache = @import("session_catalog_cache.zig");
const session_layout = @import("session_layout.zig");
const session_child_store = @import("session_child_store.zig");
const relationship_index_codec = @import("session_relationship_index_codec.zig");
const result_store = @import("result_store.zig");
const session_permission_state = @import("../permissions/session_permission_state.zig");
const child_state = @import("../subagent/child_state.zig");
const json_decode = @import("../shared/json_decode.zig");
const sort_utils = @import("../shared/sort_utils.zig");
const testing_allocator = @import("../shared/testing_allocator.zig");
const testing_tmpfs = @import("../shared/testing_tmpfs.zig");

const Allocator = std.mem.Allocator;
const Event = session_event.ConversationEvent;

/// Where a converted member's v1 folder goes before it is deleted (D60),
/// beside the v1 folders. No v1 scan lists it: `+` is not a v1 id byte, as
/// in v1's own `creating+{hex}` staging.
const trash_dir_name = "trash+v1";
/// The writer lock v1 takes in every session folder.
const lock_file = "session.lock";
/// v1's writer and the picker's waits (`session_log.zig` `lock_deadline_ms`).
pub const lock_wait_ms: u64 = 2000;

/// Why a member could not be read, for the user: the file and the reason
/// (D61), such as "events.jsonl line 812 is not valid JSON".
pub const Problem = struct {
    /// The longest reason kept, in bytes: room for an unsafe folder's reason
    /// without its entry name, which names an id of up to 255 bytes twice.
    pub const capacity = 1024;

    buffer: [capacity]u8 = undefined,
    len: usize = 0,

    pub fn text(problem: *const Problem) []const u8 {
        return problem.buffer[0..problem.len];
    }

    /// Records the reason, cut at the buffer's size, and returns the error
    /// that carries it.
    pub fn set(problem: *Problem, comptime fmt: []const u8, args: anytype) error{InvalidSessionFormat} {
        problem.record(fmt, args);
        return error.InvalidSessionFormat;
    }

    /// Records the reason, cut at the buffer's size.
    fn record(problem: *Problem, comptime fmt: []const u8, args: anytype) void {
        if (!problem.tryRecord(fmt, args)) problem.len = problem.buffer.len;
    }

    /// Records the reason when it fits whole; false, recording nothing,
    /// when it does not.
    fn tryRecord(problem: *Problem, comptime fmt: []const u8, args: anytype) bool {
        const written = std.mem.print(&problem.buffer, fmt, args) catch {
            problem.len = 0;
            return false;
        };
        problem.len = written.len;
        return true;
    }
};

// ---------------------------------------------------------------------------
// Finding v1 sessions

const Kind = enum { absent, root, child };

/// What v1 holds under `id`, as v1's listing tells it: nothing (no folder,
/// or one with no `session.json`), a root, or a child that only its parent
/// opens. An error when that cannot be told.
pub fn kindOf(store: *session_store.Store, alloc: Allocator, id: []const u8) !Kind {
    session_layout.validateSessionId(id) catch return .absent;
    var dir = (try openMemberDir(store, id)) orelse return .absent;
    defer dir.close();
    const marked: ?bool = switch (try readMetadata(alloc, &dir)) {
        .missing => return .absent,
        // A legacy snapshot, which holds its whole history: v1's listing
        // records no child bit for one either (`session_discovery.zig`).
        .too_large => null,
        .bytes => |bytes| blk: {
            defer alloc.free(bytes);
            const Probe = struct { subagent_child: ?bool = null };
            const parsed = json_decode.parseFromSlice(Probe, alloc, bytes, .{ .ignore_unknown_fields = true }) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => break :blk null,
            };
            defer parsed.deinit();
            break :blk parsed.value.subagent_child;
        },
    };
    return if (try child_state.isDiscoveredManagedChildSession(store.*, alloc, id, marked)) .child else .root;
}

/// `kindOf`, recording in `problem` which part of a folder others can write
/// and how to fix it when that refuses it (D61).
pub fn kindOfRecorded(store: *session_store.Store, alloc: Allocator, id: []const u8, problem: *Problem) !Kind {
    return kindOf(store, alloc, id) catch |err| switch (err) {
        error.PrivateStatePermissionsUnsupported => {
            recordUnsafe(store, id, .root, problem);
            return err;
        },
        else => err,
    };
}

/// Why v1 cannot tell the kind of its folder `id` (`kindOf` failed with
/// `err`), for the user (D61): what is wrong with `session.json` when that
/// is the cause, else the child marker `err` came from. Always
/// `error.InvalidSessionFormat`, with `problem` set.
pub fn kindProblem(store: *session_store.Store, alloc: Allocator, id: []const u8, err: anyerror, problem: *Problem) error{InvalidSessionFormat}!void {
    var dir = (openMemberDir(store, id) catch |open_err| return switch (open_err) {
        error.PrivateStatePermissionsUnsupported => {
            recordUnsafe(store, id, .root, problem);
            return error.InvalidSessionFormat;
        },
        else => problem.set("its folder can't be opened ({s})", .{@errorName(open_err)}),
    }) orelse
        return problem.set("its folder is gone", .{});
    defer dir.close();
    const metadata = readMetadata(alloc, &dir) catch |read_err| return problem.set("session.json can't be read ({s})", .{@errorName(read_err)});
    switch (metadata) {
        .missing => return problem.set("session.json is missing", .{}),
        .too_large => {},
        .bytes => |bytes| {
            defer alloc.free(bytes);
            // Running out of memory says nothing about the JSON, so it is
            // reported as such, not as a malformed file.
            const valid = std.json.validate(alloc, bytes) catch |check_err| return problem.set("session.json can't be checked ({s})", .{@errorName(check_err)});
            if (!valid) return problem.set("session.json is not valid JSON", .{});
            const conversation = isConversationMetadata(alloc, bytes) catch |check_err| return problem.set("session.json can't be checked ({s})", .{@errorName(check_err)});
            if (conversation) return problem.set("its subagent marker can't be read ({s})", .{@errorName(err)});
        },
    }
    return problem.set("session.json can't be read in any format this fx knows ({s})", .{@errorName(err)});
}

/// A v1 root, or a folder whose kind could not be told, with why.
const Root = struct {
    id: []u8,
    /// Why v1's folder could not be read to tell its kind; it is reported
    /// unreadable rather than converted (D61). Owned.
    unreadable: ?[]u8 = null,

    pub fn deinit(root: Root, alloc: Allocator) void {
        alloc.free(root.id);
        if (root.unreadable) |reason| alloc.free(reason);
    }
};

/// Every v1 root in the order v1's folder lists them, with each folder
/// whose kind could not be told, traced (D61). A child converts with its
/// root. Fails only when v1's sessions folder itself cannot be listed.
/// Caller owns the ids and the slice.
pub fn rootIds(alloc: Allocator, home: []const u8) ![]Root {
    var complete = true;
    return rootIdsUntil(alloc, home, null, &complete);
}

/// Whether `stop`, null or an optional value with `context` and
/// `requested` such as the session manager's `Stop`, says to end a scan.
/// Only the session adapter imports the session manager, so the type is
/// left to the caller.
fn stopNow(stop: anytype) bool {
    if (@TypeOf(stop) == @TypeOf(null)) return false;
    const s = stop orelse return false;
    return s.requested(s.context);
}

/// `rootIds`, ended early when `stop`, asked before each folder, says so; `complete` is then false and
/// the roots are those read before it.
pub fn rootIdsUntil(alloc: Allocator, home: []const u8, stop: anytype, complete: *bool) ![]Root {
    complete.* = true;
    var store = try session_store.Store.initReadOnlyFromHome(alloc, home, "/");
    defer store.deinit(alloc);
    var roots: collections.List(Root) = .empty;
    errdefer {
        for (roots.items) |root| root.deinit(alloc);
        roots.deinit(alloc);
    }
    var candidates = store.readOnlyCandidates();
    while (true) {
        try roots.ensureUnusedCapacity(alloc, 1);
        const id = (try candidates.nextId(alloc, null)) orelse break;
        // Asked only when a folder is left, so a scan with nothing to read
        // is complete however late it starts.
        if (stopNow(stop)) {
            debug_trace.logf("convert", "action=ScanCancelled session={s} scan=roots", .{id});
            alloc.free(id);
            complete.* = false;
            break;
        }
        errdefer alloc.free(id);
        const kind = kindOf(&store, alloc, id) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => {
                debug_trace.logf("convert", "action=KindUnknown session={s} err={t}", .{ id, err });
                var problem: Problem = .{};
                // Its only error comes after recordUnsafe wrote the problem, so the problem is set.
                kindProblem(&store, alloc, id, err, &problem) catch {};
                roots.appendAssumeCapacity(.{ .id = id, .unreadable = try alloc.dupe(u8, problem.text()) });
                continue;
            },
        };
        if (kind != .root) {
            alloc.free(id);
            continue;
        }
        roots.appendAssumeCapacity(.{ .id = id });
    }
    return roots.toOwnedSlice(alloc);
}

/// A v1 child that no root's conversion takes (D88), and the parent it
/// names, which is not a v1 root.
pub const Stray = struct {
    id: []u8,
    /// The parent its `subagent/owner.json` or `subagent/control.json`
    /// names; null when it names none.
    parent: ?[]u8,
    /// What v1 holds for that parent: nothing, a v1 child, or a folder
    /// whose kind can't be read.
    parent_kind: enum { absent, child, unreadable },

    pub fn deinit(stray: Stray, alloc: Allocator) void {
        alloc.free(stray.id);
        if (stray.parent) |parent| alloc.free(parent);
    }
};

/// Every v1 child whose parent is not a v1 root, which a conversion leaves
/// as it is (D88): a child of an earlier subagent, or one whose parent is
/// gone or already converted. A folder whose kind or parent cannot be read
/// is left out; `rootIds` reports the first. Fails only when v1's sessions
/// folder cannot be listed. Caller owns the result.
/// Ended early when `stop`, asked before each folder, says so; `complete` is
/// then false and the children are those found before it.
pub fn strayChildren(alloc: Allocator, home: []const u8, stop: anytype, complete: *bool) ![]Stray {
    complete.* = true;
    var store = try session_store.Store.initReadOnlyFromHome(alloc, home, "/");
    defer store.deinit(alloc);
    var strays: collections.List(Stray) = .empty;
    errdefer {
        for (strays.items) |stray| stray.deinit(alloc);
        strays.deinit(alloc);
    }
    var candidates = store.readOnlyCandidates();
    while (true) {
        const id = (try candidates.nextId(alloc, null)) orelse break;
        defer alloc.free(id);
        if (stopNow(stop)) {
            debug_trace.logf("convert", "action=ScanCancelled session={s} scan=strays", .{id});
            complete.* = false;
            break;
        }
        const member_kind = kindOf(&store, alloc, id) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => continue,
        };
        if (member_kind != .child) continue;
        const parent = parentOf(&store, alloc, id) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => continue,
        };
        errdefer if (parent) |value| alloc.free(value);
        const parent_kind: ?Kind = if (parent) |value| kindOf(&store, alloc, value) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => null,
        } else .absent;
        if (parent_kind == .root) {
            if (parent) |value| alloc.free(value);
            continue;
        }
        try strays.ensureUnusedCapacity(alloc, 1);
        strays.appendAssumeCapacity(.{ .id = try alloc.dupe(u8, id), .parent = parent, .parent_kind = if (parent_kind) |kind| switch (kind) {
            .child => .child,
            else => .absent,
        } else .unreadable });
    }
    return strays.toOwnedSlice(alloc);
}

/// The parent v1's child `id` names in `subagent/owner.json`, or in
/// schema 3's `subagent/control.json`; null when it names none. Owned.
fn parentOf(store: *session_store.Store, alloc: Allocator, id: []const u8) !?[]u8 {
    var dir = (try openMemberDir(store, id)) orelse return null;
    defer dir.close();
    var subagent = (try io_mod.openRealDirIfPresent(&dir, subagent_dir)) orelse return null;
    defer subagent.close();
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][]const u8{ "owner.json", "control.json" }) |name| {
        const bytes = (try readFileIfPresent(a, &subagent, name, child_state.max_state_bytes + 1)) orelse continue;
        const Named = struct { parent_id: ?[]const u8 = null };
        const named = json_decode.text_only.parseFromSliceLeaky(Named, a, bytes, .{ .ignore_unknown_fields = true }) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => continue,
        };
        if (named.parent_id) |parent| return try alloc.dupe(u8, parent);
    }
    return null;
}

/// The session v1 remembered for `workspace` (`-c`), or null when it
/// remembers none. A bookmark fx cannot read is `RememberedSessionUnavailable`,
/// so `-c` says so, as v1 did (D86). Reads only. Caller owns it.
pub fn rememberedId(alloc: Allocator, home: []const u8, workspace: []const u8) !?[]u8 {
    var store = try session_store.Store.initReadOnlyFromHome(alloc, home, workspace);
    defer store.deinit(alloc);
    return store.readRememberedSessionId(alloc) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => {
            debug_trace.logf("convert", "action=RememberedUnreadable err={t}", .{err});
            return error.RememberedSessionUnavailable;
        },
    };
}

/// v1's read-only detail of the root `id`, for `fx session {id}` (D61), or
/// null when v1 holds no such root. It converts and writes nothing. Caller
/// owns the result.
pub fn readDetail(alloc: Allocator, home: []const u8, id: []const u8, problem: *Problem) !?session_store.ReadOnlyDetail {
    var store = try session_store.Store.initReadOnlyFromHome(alloc, home, "/");
    defer store.deinit(alloc);
    if (try kindOfRecorded(&store, alloc, id, problem) != .root) return null;
    return try store.loadReadOnlyDetail(alloc, id, .{ .allow_large_legacy = true });
}

/// Lists a root v1 could not read, with its folder's time and nothing else,
/// so opening it can say why it is refused. `cancel` ends the walk between
/// sessions, since reading each one costs I/O.
fn appendUnreadableRoots(
    store: *session_store.Store,
    alloc: Allocator,
    catalog: *session_catalog_cache.ActionableSessionCatalog,
    cancel: ?*const std.atomic.Value(bool),
) !void {
    const sessions = &(store.canonical_root.sessions orelse return);
    for (catalog.invalid_ids.items) |id| {
        if (cancel) |stop| if (stop.load(.acquire)) {
            debug_trace.logf("convert", "action=ListUnreadableCancelled session={s}", .{id});
            return error.Cancelled;
        };
        const kind = kindOf(store, alloc, id) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => blk: {
                debug_trace.logf("convert", "action=KindUnknown session={s} err={t}", .{ id, err });
                break :blk .root;
            },
        };
        if (kind != .root) continue;
        const changed_ms: i64 = if (sessions.dir.statFile(io_mod.getIo(), id, .{ .follow_symlinks = false })) |stat|
            io_mod.fileTimeMs(stat.mtime)
        else |err| blk: {
            debug_trace.logf("convert", "action=ListedWithoutTime session={s} err={t}", .{ id, err });
            break :blk 0;
        };
        const owned_id = try alloc.dupe(u8, id);
        catalog.summaries.append(alloc, .{
            .id = owned_id,
            .created_at_ms = changed_ms,
            .updated_at_ms = changed_ms,
            .conversation_language = types.ConversationLanguage.default(),
            .history_len = 0,
        }) catch |err| {
            alloc.free(owned_id);
            return err;
        };
    }
}

/// Every v1 root as v1's own listing shows it, but `active_id`, refreshing
/// v1's listing cache with the rows it verified so the next listing need not
/// read them again, unless `cancel` ends the scan first. A root v1 cannot read
/// is listed too
/// (`tests/tla/session_manager/V1Conversion.tla` Listed), with its folder's time and nothing
/// else, so opening it can say why it is refused; so is a folder whose
/// kind cannot be told. Caller owns the result.
pub fn listRoots(
    alloc: Allocator,
    home: []const u8,
    active_id: ?[]const u8,
    cancel: ?*const std.atomic.Value(bool),
) !session_catalog_cache.ActionableSessionCatalog {
    var store = try session_store.Store.initReadOnlyFromHome(alloc, home, "/");
    defer store.deinit(alloc);
    if (store.canonical_root.sessions == null) return .{};
    var catalog = try session_catalog_cache.listActionableCatalog(store, alloc, active_id, cancel);
    errdefer catalog.deinit(alloc);
    try appendUnreadableRoots(&store, alloc, &catalog, cancel);
    return catalog;
}

/// Whether v1's folder holds a session its listing could not read, which a
/// latest resume reports as unreadable rather than absent, as v1 did (D76).
pub fn hasUnreadable(alloc: Allocator, home: []const u8) !bool {
    var catalog = try listRoots(alloc, home, null, null);
    defer catalog.deinit(alloc);
    return catalog.invalid_ids.items.len > 0;
}

/// v1's folder of `id`, or null when it has none. It is read whatever its
/// read bits, as an old release left v1's folders readable by others, but
/// refused with `error.PrivateStatePermissionsUnsupported` when others can
/// write it or a file or folder directly in it, which may then not hold
/// what fx saved (D61). `recordUnsafe` says which, and how to fix it.
fn openMemberDir(store: *session_store.Store, id: []const u8) !?io_mod.VerifiedDir {
    const sessions = &(store.canonical_root.sessions orelse return null);
    var dir = (try io_mod.openRealDirIfPresent(sessions, id)) orelse return null;
    errdefer dir.close();
    var name: WritableName = undefined;
    if (try othersCanWriteIn(&dir, &name) != null) return error.PrivateStatePermissionsUnsupported;
    return dir;
}

/// Holds what `othersCanWriteIn` names: `subagent/` and an entry's name.
const WritableName = [subagent_dir.len + 1 + std.Io.Dir.max_name_bytes]u8;

/// What others can write in the member folder `dir` (D61): "" for the
/// folder itself, else a file or folder directly in it, or directly in its
/// `subagent` folder as `subagent/<name>`, copied to `buffer`; null when
/// nothing. The family's files (`children.json`, the relationship index,
/// a child's markers) sit there, with no digest. Files deeper in side
/// folders are not checked, which keeps a member's open to two folder
/// reads; salvage checks a saved result against the digest its handle
/// names (D74).
fn othersCanWriteIn(dir: *io_mod.VerifiedDir, buffer: *WritableName) !?[]const u8 {
    session_child_store.verifyOwnerWritableDirectory(dir.dir) catch |err| switch (err) {
        error.PrivateStatePermissionsUnsupported => return "",
        else => return err,
    };
    if (try writableEntry(dir.dir, "", buffer)) |name| return name;
    var subagent = (try io_mod.openRealDirIfPresent(dir, subagent_dir)) orelse return null;
    defer subagent.close();
    return writableEntry(subagent.dir, subagent_dir ++ "/", buffer);
}

/// The first file or folder directly in `dir` that others can write, as
/// `prefix` and its name in `buffer`, or null.
fn writableEntry(dir: std.Io.Dir, comptime prefix: []const u8, buffer: *WritableName) !?[]const u8 {
    const io = io_mod.getIo();
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        if (entry.kind != .file and entry.kind != .directory) continue;
        const stat = dir.statFile(io, entry.name, .{ .follow_symlinks = false }) catch |err| switch (err) {
            error.FileNotFound => continue,
            else => return err,
        };
        if (!io_mod.othersCanWrite(stat.permissions)) continue;
        @memcpy(buffer[0..prefix.len], prefix);
        @memcpy(buffer[prefix.len..][0..entry.name.len], entry.name);
        return buffer[0 .. prefix.len + entry.name.len];
    }
    return null;
}

/// Which member of a family a refused folder is, for its reason.
const MemberRole = enum { root, subagent };

/// Records in `problem` that others can write `id`'s v1 folder or what is
/// in it, and the command that makes it private (D61). The command names
/// the folder as `~/.fx/sessions/<id>` (`"$FX_HOME"/sessions/<id>` when
/// that is set): a session id holds only letters, digits, `.`, `-` and
/// `_`, so it needs no quoting, and no home path makes it long. A name read from
/// the folder is written terminal-safe, and left out when the reason would
/// not fit whole.
fn recordUnsafe(store: *session_store.Store, id: []const u8, role: MemberRole, problem: *Problem) void {
    var name: WritableName = undefined;
    const entry: []const u8 = found: {
        const sessions = &(store.canonical_root.sessions orelse break :found "");
        var dir = (io_mod.openRealDirIfPresent(sessions, id) catch break :found "") orelse break :found "";
        defer dir.close();
        break :found (othersCanWriteIn(&dir, &name) catch break :found "") orelse "";
    };
    const subagent: []const u8 = if (role == .subagent) "its subagent " else "";
    const subagent_end: []const u8 = if (role == .subagent) ": " else "";
    const shown_id = if (role == .subagent) id else "";
    const folder: []const u8 = if (profile_paths.fxHomeActive()) "\"$FX_HOME\"" else "~/" ++ profile_paths.root_dir_name;
    const fix = "so its files may not be the ones fx saved; make it private with `chmod -R go-w {s}/" ++ profile_paths.sessions_dir_name ++ "/{s}`";
    if (entry.len > 0 and problem.tryRecord("{s}{s}{s}others can write {f} in its folder, " ++ fix, .{ subagent, shown_id, subagent_end, text_utils.terminalSafe(entry), folder, id })) return;
    problem.record("{s}{s}{s}others can write {s}, " ++ fix, .{ subagent, shown_id, subagent_end, if (entry.len > 0) "something in its folder" else "its folder", folder, id });
}

/// Whether v1 has a folder named `id` in `home`'s profile. An error for
/// anything but its absence, so a new v2 id never takes a v1 id that could
/// not be checked (`tests/tla/session_manager/V1Conversion.tla` NoShadow).
pub fn hasFolder(home: []const u8, id: []const u8) !bool {
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path = try std.mem.print(&buffer, "{s}/{s}/{s}/{s}", .{ profile_paths.rootParent(home), profile_paths.rootName(), profile_paths.sessions_dir_name, id });
    _ = io_mod.statFile(std.Io.Dir.cwd(), path, .{ .follow_symlinks = false }) catch |err| return switch (err) {
        error.FileNotFound => false,
        else => err,
    };
    return id.len > 0;
}

// ---------------------------------------------------------------------------
// Locking a family (TLA `CBegin`)

pub const Locked = struct {
    id: []u8,
    dir: io_mod.VerifiedDir,
    lock: io_mod.TimedAdvisoryLock,
};

/// Releases `locked`'s lock and folder, and frees its id.
pub fn releaseLocked(alloc: Allocator, locked: *Locked) void {
    locked.lock.release();
    locked.dir.close();
    alloc.free(locked.id);
}

/// A v1 family under every present member's writer lock: the root first,
/// then each child its root names whose folder exists. Release with
/// `release`, which keeps no lock.
pub const Family = struct {
    alloc: Allocator,
    /// `members[0]` is the root.
    members: collections.List(Locked) = .empty,
    /// The root's `subagent/children.json`, read under its lock; empty in
    /// schema 3, whose relationship index names children but keeps no
    /// registry.
    registry: child_state.Registry,
    /// The children the root names whose folder is gone: recorded lost
    /// (D33), and their staging swept with the family's.
    absent: collections.List([]u8) = .empty,

    pub fn release(family: *Family) void {
        for (family.members.items) |*member| releaseLocked(family.alloc, member);
        family.members.deinit(family.alloc);
        family.registry.deinit(family.alloc);
        for (family.absent.items) |id| family.alloc.free(id);
        family.absent.deinit(family.alloc);
        family.* = undefined;
    }

    /// Whether `id` is a locked member; a registry child that is not has no
    /// v1 folder left (D61: recorded lost).
    pub fn isMember(family: *const Family, id: []const u8) bool {
        for (family.members.items) |member| if (std.mem.eql(u8, member.id, id)) return true;
        return false;
    }
};

/// Locks `root_id`'s family within `wait_ms`, all members or none:
/// `error.SessionBusy` when any is held, `error.SessionNotFound` when the
/// root's folder is gone (another process may have converted it meanwhile),
/// `error.InvalidSessionFormat` with `problem` set when the registry or
/// relationship index cannot be read.
pub fn lockFamily(alloc: Allocator, store: *session_store.Store, root_id: []const u8, wait_ms: u64, problem: *Problem) !Family {
    const started = io_mod.milliTimestamp();
    var family: Family = .{ .alloc = alloc, .registry = try child_state.Registry.init(alloc, root_id) };
    errdefer family.release();
    try family.members.ensureUnusedCapacity(alloc, 1);
    family.members.appendAssumeCapacity((try lockFamilyMember(alloc, store, root_id, .root, started, wait_ms, problem)) orelse return error.SessionNotFound);
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();
    var child_ids: collections.List([]const u8) = .empty;
    if (try readRegistry(alloc, a, &family.members.items[0].dir, root_id, problem)) |registry| {
        family.registry.deinit(alloc);
        family.registry = registry;
        for (registry.children) |child| try child_ids.append(a, child.id);
    } else try indexedChildren(a, &family.members.items[0].dir, &child_ids, problem);
    for (child_ids.items) |child_id| {
        try family.members.ensureUnusedCapacity(alloc, 1);
        try family.absent.ensureUnusedCapacity(alloc, 1);
        if (try lockFamilyMember(alloc, store, child_id, .subagent, started, wait_ms, problem)) |locked| {
            family.members.appendAssumeCapacity(locked);
        } else family.absent.appendAssumeCapacity(try alloc.dupe(u8, child_id));
    }
    return family;
}

/// The locked root's `subagent/children.json`, read from its folder with
/// v1's own parser, or null when it has none. Owned by `alloc`.
fn readRegistry(alloc: Allocator, a: Allocator, root: *io_mod.VerifiedDir, root_id: []const u8, problem: *Problem) !?child_state.Registry {
    var subagent = (try io_mod.openRealDirIfPresent(root, subagent_dir)) orelse return null;
    defer subagent.close();
    const bytes = (try readFileIfPresent(a, &subagent, "children.json", child_state.max_state_bytes + 1)) orelse return null;
    return child_state.parseRegistry(alloc, bytes, root_id) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return problem.set("subagent/children.json {s}", .{try describe(a, bytes, err)}),
    };
}

/// The children schema 3's relationship index names, read only when the
/// root has no `children.json`, with v1's own codec. That format keeps no
/// registry beside it, so v1 itself has no child lines for them. In `a`.
fn indexedChildren(a: Allocator, root: *io_mod.VerifiedDir, ids: *collections.List([]const u8), problem: *Problem) !void {
    var subagent = (try io_mod.openRealDirIfPresent(root, subagent_dir)) orelse return;
    defer subagent.close();
    const index_file = session_child_store.subagent_relationship_index_file;
    const header_bytes = (try readFileIfPresent(a, &subagent, index_file, relationship_index_codec.max_header_bytes + 1)) orelse return;
    const header = relationship_index_codec.decodeHeader(header_bytes) catch |err|
        return problem.set("subagent/{s} can't be read ({s})", .{ index_file, @errorName(err) });
    var offset: u64 = 0;
    var page_number: u64 = 0;
    while (offset < header.high_watermark) : (page_number += 1) {
        const page_name = relationship_index_codec.pageFileName(page_number);
        const page_bytes = (try readFileIfPresent(a, &subagent, &page_name, relationship_index_codec.max_page_bytes + 1)) orelse
            return problem.set("subagent/{s} is missing", .{&page_name});
        const page = relationship_index_codec.decodePage(page_bytes, page_number, header.storage_epoch) catch |err|
            return problem.set("subagent/{s} can't be read ({s})", .{ &page_name, @errorName(err) });
        const slots: usize = @intCast(@min(header.high_watermark - offset, relationship_index_codec.page_slots));
        for (page.slots[0..slots]) |*slot| {
            if (!slot.occupied) continue;
            const id = slot.childId();
            // Locked once: a second lock on the same folder would be busy.
            const known = for (ids.items) |known_id| {
                if (std.mem.eql(u8, known_id, id)) break true;
            } else false;
            if (!known) try ids.append(a, try a.dupe(u8, id));
        }
        offset += slots;
    }
}

const subagent_dir = "subagent";

/// `lockMember` for `lockFamily`: a folder others can write sets `problem`
/// to say which and how to fix it (D61).
fn lockFamilyMember(alloc: Allocator, store: *session_store.Store, id: []const u8, role: MemberRole, started: i64, wait_ms: u64, problem: *Problem) !?Locked {
    return lockMember(alloc, store, id, started, wait_ms) catch |err| switch (err) {
        error.PrivateStatePermissionsUnsupported => {
            recordUnsafe(store, id, role, problem);
            return err;
        },
        else => err,
    };
}

/// One member's lock within what is left of the family's wait; null when
/// its folder is gone, including when another process converted it and
/// removed the folder while this one waited for the lock (D61).
fn lockMember(alloc: Allocator, store: *session_store.Store, id: []const u8, started: i64, wait_ms: u64) !?Locked {
    const dir = (try openMemberDir(store, id)) orelse return null;
    return lockOpened(alloc, store, id, dir, started, wait_ms);
}

/// `lockMember` once `opened`, the member's folder, is open; takes it.
fn lockOpened(alloc: Allocator, store: *session_store.Store, id: []const u8, opened: io_mod.VerifiedDir, started: i64, wait_ms: u64) !?Locked {
    var dir = opened;
    errdefer dir.close();
    const spent: u64 = @intCast(@max(io_mod.milliTimestamp() - started, 0));
    // An old release left v1's lock files readable by others, as it left
    // their folders (D61).
    var lock = io_mod.acquireTimedAdvisoryLockOnOlderFile(&dir, lock_file, wait_ms -| spent) catch |err| switch (err) {
        error.LockBusy => return error.SessionBusy,
        // Gone since it was opened here, so its lock file is gone too.
        error.FileNotFound => {
            debug_trace.logf("convert", "action=Vanished session={s}", .{id});
            dir.close();
            return null;
        },
        else => return err,
    };
    errdefer lock.release();
    if (!try stillInPlace(store, id, &dir)) {
        debug_trace.logf("convert", "action=Vanished session={s}", .{id});
        lock.release();
        dir.close();
        return null;
    }
    return .{ .id = try alloc.dupe(u8, id), .dir = dir, .lock = lock };
}

/// Whether the folder `dir` is still the one v1's sessions folder names
/// `id`: a removal renames it into the trash first.
fn stillInPlace(store: *session_store.Store, id: []const u8, dir: *io_mod.VerifiedDir) !bool {
    const io = io_mod.getIo();
    const sessions = &(store.canonical_root.sessions orelse return false);
    const named = sessions.dir.statFile(io, id, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return false,
        else => return err,
    };
    return named.kind == .directory and named.inode == (try dir.dir.stat(io)).inode;
}

/// One lock with no wait, for a leftover (TLA `CClean`): null when another
/// process holds it or the folder is gone.
pub fn tryLockLeftover(alloc: Allocator, store: *session_store.Store, id: []const u8) !?Locked {
    return lockMember(alloc, store, id, io_mod.milliTimestamp(), 0) catch |err| switch (err) {
        error.SessionBusy => null,
        else => err,
    };
}

// ---------------------------------------------------------------------------
// Reading a member

/// One step of a member's history, in the order v2 writes it.
const Step = union(enum) {
    /// A turn as v1 framed it: its pieces, and its end piece when it ended.
    framed: Framed,
    /// A whole turn: an older format's, or the one a recovery checkpoint
    /// keeps, which v1 shows as interrupted (D56).
    whole: Whole,
    compacted: Compacted,
};

const Framed = struct {
    events: []const Event,
    /// Each event's seq, for a compaction's coverage.
    seqs: []const u64,
    /// No end piece: converted as an interrupted, failed turn, as v2's own
    /// reopen keeps one (D1, D77). v1's next writable open discarded it.
    open: bool,
    ts_ms: u64,
};

const Whole = struct {
    turn: types.HistoryTurn,
    ts_ms: u64,
};

const Compacted = struct {
    summary: []const u8,
    removed_turn_count: usize,
    compaction_count: usize,
    /// The member's turn (from 0) the compaction keeps from when that turn
    /// precedes this step; null keeps the turns after it.
    keep_from: ?usize,
    /// The steps and steering messages of the first kept turn that the
    /// summary covers, which v1 left out of that turn (D87).
    keep_tool_steps: usize = 0,
    keep_steering: usize = 0,
    ts_ms: u64,
};

/// One member as v1 shows it. Everything lives in `arena`.
pub const Member = struct {
    arena: std.heap.ArenaAllocator,
    workspace: []const u8,
    created_ms: u64,
    /// The time v1's listing shows (`session_discovery.zig`), which the
    /// converted log's last settings lines keep (D20). The converted session
    /// lists at its last message's time, or its created time with none (D110).
    listed_ms: u64,
    language: types.ConversationLanguage,
    preferences: session_codec.DurableSessionPreferences,
    title: ?[]const u8,
    permissions: session_permission_state.State,
    /// True when `permissions.json` could not be read and `permissions`
    /// holds no rules in its place (`Rules.drop_unreadable`).
    rules_dropped: bool,
    steps: []const Step,
    turns: usize,
    /// Results an older format kept inline, which v1's migration stores as
    /// side files under the handles `steps` now name.
    stored: []const Stored,
    /// SHA-256 of the member's content files, lowercase hex (D60).
    fingerprint: [64]u8,

    pub fn deinit(member: *Member) void {
        member.arena.deinit();
        member.* = undefined;
    }
};

/// A side file's bytes, named `key` (`tool-results/{handle}`).
pub const Stored = struct {
    key: []const u8,
    bytes: []const u8,
};

/// What a read does with saved permission rules it can't read: a
/// conversion refuses the session, and a salvage copies the conversation
/// without them (D72).
pub const Rules = enum { required, drop_unreadable };

/// Reads a locked member read-only. `error.InvalidSessionFormat` with
/// `problem` set when v1 could not read it either.
pub fn readMember(gpa: Allocator, store: *session_store.Store, locked: *Locked, problem: *Problem, rules: Rules) !Member {
    var member: Member = undefined;
    member.arena = .init(gpa);
    errdefer member.arena.deinit();
    const a = member.arena.allocator();
    member.stored = &.{};
    member.rules_dropped = false;
    member.fingerprint = fingerprintOf(a, &locked.dir) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return problem.set("its folder can't be read ({s})", .{@errorName(err)}),
    };
    const metadata = readMetadata(a, &locked.dir) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return problem.set("session.json can't be read ({s})", .{@errorName(err)}),
    };
    switch (metadata) {
        .missing => return problem.set("session.json is missing", .{}),
        // A legacy snapshot: v1's older reader reads it whole.
        .too_large => try readOlderFormat(a, store, locked, &member, problem),
        .bytes => |bytes| {
            // validate frees its scanner before it returns, so it uses gpa, not
            // the member arena that keeps what the member holds.
            if (!(try std.json.validate(gpa, bytes))) return problem.set("session.json is not valid JSON", .{});
            if (try isConversationMetadata(a, bytes)) {
                try readConversation(a, locked, bytes, &member, problem, rules);
            } else try readOlderFormat(a, store, locked, &member, problem);
        },
    }
    member.turns = countTurns(member.steps);
    return member;
}

fn countTurns(steps: []const Step) usize {
    var turns: usize = 0;
    for (steps) |step| {
        if (step != .compacted) turns += 1;
    }
    return turns;
}

/// The start of a damaged root that v1's `fx session recover` keeps (D64),
/// read by v1's own recovery from the locked folder, as a member to import
/// under a new id. Errors as `session_store.Store.recoverableState`, and
/// `error.InvalidSessionFormat` with `problem` set when a kept turn is one
/// the current format cannot keep.
pub fn readSalvage(gpa: Allocator, store: *session_store.Store, locked: *Locked, problem: *Problem) !Member {
    var member: Member = undefined;
    member.arena = .init(gpa);
    errdefer member.arena.deinit();
    const a = member.arena.allocator();
    member.stored = &.{};
    member.rules_dropped = false;
    member.fingerprint = fingerprintOf(a, &locked.dir) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return problem.set("its folder can't be read ({s})", .{@errorName(err)}),
    };
    var recoverable = try store.recoverableState(a, &locked.dir, locked.id);
    member.listed_ms = @intCast(@max(recoverable.state.updated_at_ms, 0));
    member.title = recoverable.title;
    try fromState(a, locked, &recoverable.state, "events.jsonl", &member, problem);
    member.turns = countTurns(member.steps);
    return member;
}

/// `session.json`, unless it is missing or larger than the current
/// format's metadata ever is, as a legacy snapshot can be.
const Metadata = union(enum) { missing, too_large, bytes: []u8 };

fn readMetadata(alloc: Allocator, dir: *io_mod.VerifiedDir) !Metadata {
    const bytes = readFileIfPresent(alloc, dir, "session.json", session_codec.max_session_metadata_bytes + 1) catch |err| switch (err) {
        error.StreamTooLong => return .too_large,
        else => return err,
    };
    return if (bytes) |value| .{ .bytes = value } else .missing;
}

fn isConversationMetadata(a: Allocator, bytes: []const u8) Allocator.Error!bool {
    const Probe = struct { schema_version: u64 = 0 };
    const probe = json_decode.parseFromSliceLeaky(Probe, a, bytes, .{ .ignore_unknown_fields = true }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return false,
    };
    return probe.schema_version == session_codec.session_metadata_schema_version;
}

/// The current format: `session.json` and `events.jsonl` frames, read as
/// v1's state load reads them.
fn readConversation(a: Allocator, locked: *Locked, metadata_bytes: []const u8, member: *Member, problem: *Problem, rules: Rules) !void {
    const metadata = session_codec.decodeSessionMetadata(a, metadata_bytes) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return problem.set("session.json {s}", .{try describe(a, metadata_bytes, err)}),
    };
    const value = metadata.value;
    if (!std.mem.eql(u8, value.id, locked.id)) return problem.set("session.json names another session", .{});
    member.workspace = value.workspace_root;
    member.created_ms = @intCast(@max(value.created_at_ms, 0));
    member.language = types.ConversationLanguage.fromSlice(value.conversation_language) catch
        return problem.set("session.json has an unknown conversation language", .{});
    member.preferences = .{
        .provider = value.provider,
        .model = try a.dupe(u8, value.model),
        .effort = types.ReasoningEffort.parse(value.effort) orelse return problem.set("session.json has an unknown effort", .{}),
        .fast_mode = value.fast_mode,
        .ultrafast_mode = value.ultrafast_mode orelse false,
    };
    member.title = value.title;
    member.permissions = readPermissions(a, &locked.dir, problem) catch |err| switch (rules) {
        .required => return err,
        .drop_unreadable => if (err == error.OutOfMemory) return err else dropped: {
            problem.* = .{};
            member.rules_dropped = true;
            break :dropped .{};
        },
    };

    var frames: FrameReader = .{ .arena = a, .dir = &locked.dir, .id = locked.id, .problem = problem, .builder = .init(a) };
    defer frames.builder.deinit();
    try frames.readAll();
    try frames.finish();
    member.steps = frames.steps.items;
    member.listed_ms = listedTime(&locked.dir, value.updated_at_ms, frames.steps.items.len > 0);
}

fn readPermissions(a: Allocator, dir: *io_mod.VerifiedDir, problem: *Problem) !session_permission_state.State {
    const state = session_log.loadConversationPermissionState(a, dir) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return problem.set("permissions.json can't be read ({s})", .{@errorName(err)}),
    };
    // v1 migrates an older schema on its first writable open.
    if (state.version == session_permission_state.schema_version) return state;
    return session_permission_state.migrateV1ToV2(a, state) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return problem.set("permissions.json can't be migrated ({s})", .{@errorName(err)}),
    };
}

/// v1's listing time: `session.json`'s, or the log's change time once the
/// session has history (`session_discovery.zig`).
fn listedTime(dir: *io_mod.VerifiedDir, updated_at_ms: i64, has_history: bool) u64 {
    var listed = updated_at_ms;
    if (has_history) {
        if (dir.dir.statFile(io_mod.getIo(), "events.jsonl", .{ .follow_symlinks = false })) |stat| {
            listed = @max(listed, io_mod.fileTimeMs(stat.mtime));
        } else |_| {}
    }
    return @intCast(@max(listed, 0));
}

/// Reads `events.jsonl` frame by frame into steps, checking each turn with
/// the builder v1's reader and v2's replay share, so a log v1 can read
/// converts and one it cannot is refused.
const FrameReader = struct {
    arena: Allocator,
    dir: *io_mod.VerifiedDir,
    id: []const u8,
    problem: *Problem,
    builder: session_log.ConversationTurnBuilder,
    steps: collections.List(Step) = .empty,
    /// The seq of each written turn's last frame, for compaction coverage.
    turn_last_seq: collections.List(u64) = .empty,
    /// Where each written turn's step sits in `steps`.
    turn_steps: collections.List(usize) = .empty,
    /// The open turn's events and their seqs, and the compactions inside
    /// it, which go before it (`Compacted.keep_from`).
    open: collections.List(Event) = .empty,
    open_seqs: collections.List(u64) = .empty,
    open_user_seq: ?u64 = null,
    deferred: collections.List(Step) = .empty,
    compactions: usize = 0,
    last_seq: u64 = 0,
    last_ts: u64 = 0,
    line: usize = 0,

    /// The whole log in the arena, so each frame's strings can borrow from
    /// it rather than be copied.
    fn readAll(reader: *FrameReader) !void {
        const io = io_mod.getIo();
        // Never waits on a FIFO or other special file put in its place.
        var file = io_mod.openExistingReadOnlyRegularFile(reader.dir.dir, "events.jsonl", .no_follow) catch |err| switch (err) {
            error.FileNotFound => return,
            else => return reader.problem.set("events.jsonl can't be opened ({s})", .{@errorName(err)}),
        };
        defer file.close(io);
        const log = blk: {
            const length = file.length(io) catch |err| return reader.problem.set("events.jsonl can't be read ({s})", .{@errorName(err)});
            // One byte past the length, so the read sees the end.
            const limit = std.math.cast(usize, length +| 1) orelse return error.OutOfMemory;
            break :blk io_mod.readFileToEnd(reader.arena, &file, limit) catch |err| switch (err) {
                error.OutOfMemory => return err,
                else => return reader.problem.set("events.jsonl can't be read ({s})", .{@errorName(err)}),
            };
        };
        // A torn last line, with no newline, is left out: v1's reader stops
        // before it, and its next writable open cuts it.
        var rest = log;
        while (std.mem.findScalar(u8, rest, '\n')) |newline| {
            reader.line += 1;
            try reader.frame(rest[0 .. newline + 1]);
            rest = rest[newline + 1 ..];
        }
    }

    fn frame(reader: *FrameReader, bytes: []const u8) !void {
        const envelope = session_event.decodeConversationFrameLeaky(reader.arena, bytes, .alloc_if_needed) catch |err| switch (err) {
            error.OutOfMemory => return err,
            error.InvalidConversationFrame => return reader.problem.set("events.jsonl line {d} {s}", .{
                reader.line,
                if (try std.json.validate(reader.arena, std.mem.trimEnd(u8, bytes, "\n"))) "is not a valid event" else "is not valid JSON",
            }),
        };
        if (envelope.seq != reader.last_seq + 1) return reader.problem.set("events.jsonl line {d} is out of order", .{reader.line});
        reader.last_seq = envelope.seq;
        const ts: u64 = @intCast(envelope.timestamp_ms);
        reader.last_ts = @max(reader.last_ts, ts);
        reader.apply(envelope.event, envelope.seq) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            // `problem` already names the file, as for a prompt image.
            error.InvalidSessionFormat => return error.InvalidSessionFormat,
            else => return reader.problem.set("events.jsonl line {d} does not fit its turn ({s})", .{ reader.line, @errorName(err) }),
        };
    }

    fn apply(reader: *FrameReader, event: Event, seq: u64) !void {
        const a = reader.arena;
        switch (event) {
            .user => |value| {
                if (reader.open_user_seq != null) return error.InvalidConversationFrame;
                try reader.builder.begin(value);
                reader.open_user_seq = seq;
                var user = value;
                user.images = try withImages(a, reader.dir, reader.id, value.images, reader.problem);
                try reader.keep(.{ .user = user }, seq);
            },
            .assistant => |value| {
                try reader.requireOpen();
                try reader.builder.appendAssistant(value);
                try reader.keep(event, seq);
            },
            .tool_call => |value| {
                try reader.requireOpen();
                try reader.builder.appendToolCall(value);
                try reader.keep(event, seq);
            },
            .tool_result => |value| {
                try reader.requireOpen();
                try reader.builder.appendToolResult(value);
                try reader.keep(event, seq);
            },
            .steering => |value| {
                try reader.requireOpen();
                try reader.builder.appendSteering(value.text);
                try reader.keep(event, seq);
            },
            // v1 logs never hold a context note or runtime context; only a v2
            // session saves them (D93, D94).
            .context_note, .runtime_context, .toolbox_menu, .toolbox_noted, .turn_effort, .sent_rules, .model_call => return error.InvalidConversationFrame,
            // The builder only checks the turn; its copy lives in the arena.
            .turn_completed => |value| {
                try reader.requireOpen();
                _ = try reader.builder.finishAssistant(value);
                try reader.end(event, seq);
            },
            .interrupted => |value| {
                try reader.requireOpen();
                _ = try reader.builder.finishInterrupted(value);
                try reader.end(event, seq);
            },
            .context_checkpoint => |checkpoint| {
                try reader.builder.finishStandalone();
                reader.compactions += 1;
                // v1's window: the turns that end at or before the coverage
                // are summarized; the first turn with a frame after it stays
                // (`session_log.zig` `ConversationReplayScan`).
                var prior: usize = 0;
                var keep_from: ?usize = null;
                for (reader.turn_last_seq.items, 0..) |last, index| {
                    if (last <= checkpoint.covers_through_seq) {
                        prior += 1;
                    } else if (keep_from == null) keep_from = index;
                }
                // The first kept turn can be partly covered: v1 kept its
                // prompt and the frames after the coverage (D87).
                const covered: types.ContextHistoryCut = if (keep_from) |index| blk: {
                    const turn = reader.steps.items[reader.turn_steps.items[index]].framed;
                    break :blk try coveredSteps(turn.events, turn.seqs, checkpoint.covers_through_seq);
                } else if (reader.open_user_seq != null)
                    try coveredSteps(reader.open.items, reader.open_seqs.items, checkpoint.covers_through_seq)
                else
                    .{};
                const step: Step = .{ .compacted = .{
                    .summary = checkpoint.summary,
                    .removed_turn_count = prior,
                    .compaction_count = reader.compactions,
                    .keep_from = keep_from,
                    .keep_tool_steps = covered.tool_steps,
                    .keep_steering = covered.steering,
                    .ts_ms = reader.last_ts,
                } };
                // Inside a turn it goes before that turn.
                if (reader.open_user_seq != null) try reader.deferred.append(a, step) else try reader.steps.append(a, step);
            },
        }
    }

    /// Adds `event` to the open turn.
    fn keep(reader: *FrameReader, event: Event, seq: u64) !void {
        try reader.open.append(reader.arena, event);
        try reader.open_seqs.append(reader.arena, seq);
    }

    fn requireOpen(reader: *const FrameReader) error{InvalidConversationFrame}!void {
        if (reader.open_user_seq == null) return error.InvalidConversationFrame;
    }

    /// Ends the open turn with `event`, its end piece.
    fn end(reader: *FrameReader, event: Event, seq: u64) !void {
        try reader.keep(event, seq);
        try reader.flushDeferred();
        try reader.turn_steps.append(reader.arena, reader.steps.items.len);
        try reader.steps.append(reader.arena, .{ .framed = .{
            .events = try reader.open.toOwnedSlice(reader.arena),
            .seqs = try reader.open_seqs.toOwnedSlice(reader.arena),
            .open = false,
            .ts_ms = reader.last_ts,
        } });
        try reader.turn_last_seq.append(reader.arena, seq);
        reader.open_user_seq = null;
    }

    fn flushDeferred(reader: *FrameReader) !void {
        try reader.steps.appendSlice(reader.arena, reader.deferred.items);
        reader.deferred.clearRetainingCapacity();
    }

    /// The log's end. An open turn is the recovery checkpoint's when its
    /// seq is the log's last (D56), else its pieces, ended as v1's next
    /// writable open ends it. A checkpoint with no open turn is dropped,
    /// as v1 never shows one.
    fn finish(reader: *FrameReader) !void {
        const a = reader.arena;
        const checkpoint = session_log.loadConversationRecoveryCheckpoint(a, reader.dir, reader.last_seq) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => return reader.problem.set("recovery.json can't be read ({s})", .{@errorName(err)}),
        };
        // v1 shows the recovery checkpoint's turn whole, in place of the open
        // one a compaction inside it covered part of. A compaction that kept
        // from an earlier turn still leaves out what it covered there.
        if (checkpoint != null and reader.open_user_seq != null) for (reader.deferred.items) |*step| switch (step.*) {
            .compacted => |*compacted| if (compacted.keep_from == null) {
                compacted.keep_tool_steps = 0;
                compacted.keep_steering = 0;
            },
            else => {},
        };
        try reader.flushDeferred();
        if (reader.open_user_seq == null) {
            if (checkpoint != null) debug_trace.logf("convert", "action=RecoveryDropped session={s} reason=turn_not_open", .{reader.id});
            return;
        }
        if (checkpoint) |value| {
            var kept = value;
            // As v1's load joins a checkpoint to its open turn's work.
            if (kept.user.work_id == null) {
                if (reader.open.items[0].user.work_id) |work_id| kept.user.work_id = try a.dupe(u8, work_id);
            }
            kept.user.images = try withImages(a, reader.dir, reader.id, kept.user.images, reader.problem);
            try reader.steps.append(a, .{ .whole = .{ .turn = kept.interruptedTurn(), .ts_ms = reader.last_ts } });
            return;
        }
        try reader.steps.append(a, .{ .framed = .{
            .events = try reader.open.toOwnedSlice(a),
            .seqs = try reader.open_seqs.toOwnedSlice(a),
            .open = true,
            .ts_ms = reader.last_ts,
        } });
    }
};

/// How much of a turn a checkpoint summarized: its steps and steering
/// messages through `coverage`, counted as v1's writer counted them when it
/// chose that coverage (`session_log.ConversationProgress`).
fn coveredSteps(events: []const Event, seqs: []const u64, coverage: u64) !types.ContextHistoryCut {
    var progress: session_log.ConversationProgress = .{};
    for (events, seqs) |event, seq| {
        if (seq > coverage) break;
        try progress.observe(seq, event, null);
    }
    // A coverage that ends at a reply with no tool call ends at that reply's
    // own seq, which the progress counts only once a later frame arrives.
    if (progress.pending_assistant) |assistant| {
        if (assistant.seq == coverage) progress.point.tool_steps += 1;
    }
    return .{ .tool_steps = progress.point.tool_steps, .steering = progress.point.steering };
}

/// Schema 3 and the legacy snapshots, through v1's older reader (D61).
fn readOlderFormat(a: Allocator, store: *session_store.Store, locked: *Locked, member: *Member, problem: *Problem) !void {
    var detail = store.loadReadOnlyDetail(a, locked.id, .{ .allow_large_legacy = true }) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return problem.set("session.json can't be read in any format this fx knows ({s})", .{@errorName(err)}),
    };
    member.listed_ms = @intCast(@max(detail.summary.updated_at_ms, 0));
    member.title = detail.summary.title;
    // Schema 3 keeps its history in its log, a legacy session in its
    // snapshot.
    const history_file: []const u8 = if (locked.dir.dir.statFile(io_mod.getIo(), "authority.json", .{ .follow_symlinks = false })) |_| "events.jsonl" else |_| "session.json";
    try fromState(a, locked, &detail.state, history_file, member, problem);
}

/// Fills `member` from a v1 state as v1's migration leaves it. `history_file`
/// names the file its turns came from, for a refusal.
fn fromState(a: Allocator, locked: *Locked, state: *session_codec.DurableSessionState, history_file: []const u8, member: *Member, problem: *Problem) !void {
    member.workspace = state.workspace_root;
    member.created_ms = @intCast(@max(state.created_at_ms, 0));
    member.language = state.conversation_language;
    member.preferences = state.preferences;
    member.permissions = state.permission_state;
    if (state.permission_state.version != session_permission_state.schema_version) {
        member.permissions = session_permission_state.migrateV1ToV2(a, state.permission_state) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => return problem.set("permissions can't be migrated ({s})", .{@errorName(err)}),
        };
    }
    // As v1's migration of an older format left it: a history-only
    // checkpoint kept as an interrupted turn, the rest dropped; empty file
    // evidence dropped; each result kept inline stored under v1's handle.
    if (!try state.archive_legacy_recovery(a) and state.recovery_checkpoint != null)
        debug_trace.logf("convert", "action=RecoveryDropped session={s} reason=older_format", .{locked.id});
    _ = try session_log.discardEmptyLegacyFileEvidence(a, state.history);
    var stored: collections.List(Stored) = .empty;
    var steps: collections.List(Step) = .empty;
    const ts_floor: u64 = member.created_ms;
    var last_ts: u64 = ts_floor;
    for (state.history, 1..) |*turn, number| {
        switch (turn.*) {
            inline .assistant, .interrupted => |*entry| {
                entry.user.images = try withImages(a, &locked.dir, locked.id, entry.user.images, problem);
                try storeInline(a, &entry.execution, &stored);
            },
            .compacted_summary => {},
        }
        try requireKeepable(a, turn.*, history_file, number, problem);
        last_ts = @max(last_ts, turnTime(turn.*));
        try steps.append(a, switch (turn.*) {
            .compacted_summary => |summary| .{ .compacted = .{
                .summary = summary.summary,
                .removed_turn_count = summary.removed_turn_count,
                .compaction_count = summary.compaction_count,
                .keep_from = null,
                .ts_ms = last_ts,
            } },
            .assistant, .interrupted => .{ .whole = .{ .turn = turn.*, .ts_ms = last_ts } },
        });
    }
    member.steps = steps.items;
    member.stored = stored.items;
}

/// Refuses an older format's turn that the current event format cannot
/// keep, as v1's own migration refuses it when it continues the session:
/// a prompt with bytes that are not UTF-8, which schema 3 kept, or another
/// field past an event rule (`session_event.validateConversationEventShape`).
fn requireKeepable(a: Allocator, turn: types.HistoryTurn, file: []const u8, number: usize, problem: *Problem) !void {
    const user = switch (turn) {
        .assistant => |entry| entry.user,
        .interrupted => |entry| entry.user,
        .compacted_summary => return,
    };
    if (!std.unicode.utf8ValidateSlice(user.text))
        return problem.set("{s} turn {d} has a prompt that is not valid UTF-8, which the current format can't keep", .{ file, number });
    var events: std.ArrayList(Event) = .empty;
    session_event.appendHistoryTurnConversationEvents(a, &events, turn) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return problem.set("{s} turn {d} has a field the current format can't keep ({s})", .{ file, number, @errorName(err) }),
    };
    for (events.items) |event| session_event.validateConversationEventShape(event, session_event.conversation_schema_version) catch |err|
        return problem.set("{s} turn {d} has a field the current format can't keep ({s})", .{ file, number, @errorName(err) });
}

/// v1's migration of an older format's results, whose completeness that
/// format did not record (`session_log.externalizeExecutionResults`): each
/// inline result goes to a side file under v1's handle and is marked
/// truncated, so v1's next load shows its preview wrapped with that handle;
/// each result gets its preview. In `a`.
fn storeInline(a: Allocator, execution: *types.ExecutionMemory, stored: *collections.List(Stored)) !void {
    for (execution.tool_steps) |*step| for (step.tool_results) |*result| {
        if (result.output_handle == null) {
            const handle = try result_store.makeHandle(a, result.tool_call_id, result.tool_name, result.output);
            try stored.append(a, .{ .key = try a.print("tool-results/{s}", .{handle}), .bytes = result.output });
            result.output_handle = handle;
            result.truncated = true;
            result.stored_output_bytes = result.output.len;
        }
        if (result.preview == null) result.preview = try result_store.previewText(a, result.output, result_store.summary_preview_bytes);
    };
}

fn turnTime(turn: types.HistoryTurn) u64 {
    const summary = switch (turn) {
        .assistant => |entry| entry.execution.turn_summary,
        .interrupted => |entry| entry.execution.turn_summary,
        .compacted_summary => null,
    } orelse return 0;
    return @intCast(@max(summary.completed_at_ms, 0));
}

/// `images` with each v1 prompt image's bytes inside, as a v2 prompt keeps
/// them (D44), since its v1 folder goes once the conversion lands. One
/// whose file is gone keeps its path, as v1 shows a lost snapshot; one that
/// cannot be read refuses the member, `problem` set, so its v1 folder
/// stays. One the oldest format saved as only its file's path is captured
/// from that file, or left out (D82). In `a`.
fn withImages(a: Allocator, dir: *io_mod.VerifiedDir, id: []const u8, images: []const types.ImageAttachment, problem: *Problem) ![]types.ImageAttachment {
    var kept: collections.List(types.ImageAttachment) = .empty;
    try kept.ensureTotalCapacity(a, images.len);
    for (images) |source| {
        var image = source;
        if (image.inline_data == null and image.snapshot_path == null) {
            if (try capturePathOnly(a, id, &image)) kept.appendAssumeCapacity(image);
            continue;
        }
        defer kept.appendAssumeCapacity(image);
        if (image.inline_data != null) continue;
        const leaf = snapshotLeaf(image.snapshot_path.?, id) orelse continue;
        const bytes = blk: {
            var images_dir = (io_mod.openRealDirIfPresent(dir, "images") catch |err|
                return problem.set("images can't be opened ({s})", .{@errorName(err)})) orelse break :blk null;
            defer images_dir.close();
            break :blk readFileIfPresent(a, &images_dir, leaf, max_image_bytes + 1) catch |err| switch (err) {
                error.OutOfMemory => return err,
                else => return problem.set("images/{s} can't be read ({s})", .{ leaf, @errorName(err) }),
            };
        };
        image.inline_data = bytes orelse {
            debug_trace.logf("convert", "action=ImageLost session={s} image={s}", .{ id, leaf });
            continue;
        };
        image.snapshot_path = null;
    }
    return kept.items;
}

/// An image the oldest format saved as only its file's path, captured from
/// that file once as v1's resume did (`repair_legacy_image_snapshots`):
/// false when it can't be, and the prompt goes on without it, as in v1
/// (D82). In `a`.
fn capturePathOnly(a: Allocator, id: []const u8, image: *types.ImageAttachment) !bool {
    const folder = try image_attachments.createTempSnapshotDir(a);
    defer std.Io.Dir.cwd().deleteTree(io_mod.getIo(), folder) catch |err|
        debug_trace.logf("convert", "action=ImageCaptureLeftover session={s} err={s}", .{ id, @errorName(err) });
    image_attachments.captureImageSnapshot(a, image, folder) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => {
            debug_trace.logf("convert", "action=ImageDropped session={s} image={d} err={s}", .{ id, image.id, @errorName(err) });
            return false;
        },
    };
    try image_attachments.inlineCapturedSnapshot(a, image);
    image.snapshot_path = null;
    return true;
}

const max_image_bytes = 64 * 1024 * 1024;

/// The file name of a snapshot v1 kept in session `id`'s `images` folder:
/// its log names it `images/{leaf}`, and its older reader resolves that
/// under the session's folder.
fn snapshotLeaf(path: []const u8, id: []const u8) ?[]const u8 {
    const prefix = "images/";
    const leaf = if (std.mem.startsWith(u8, path, prefix)) path[prefix.len..] else blk: {
        const at = std.mem.findLast(u8, path, "/" ++ prefix) orelse return null;
        const folder = path[0..at];
        if (!std.mem.endsWith(u8, folder, id) or (folder.len > id.len and folder[folder.len - id.len - 1] != '/')) return null;
        break :blk path[at + 1 + prefix.len ..];
    };
    if (leaf.len == 0 or std.mem.findAny(u8, leaf, "/\\") != null or std.mem.eql(u8, leaf, ".") or std.mem.eql(u8, leaf, "..")) return null;
    return leaf;
}

// ---------------------------------------------------------------------------
// Fingerprint (D60)

/// Files that are not a session's content: locks, liveness and caches,
/// which v1 rewrites without changing the session.
const not_content = [_][]const u8{ lock_file, "owner.live", "recovery.asked", "commit.lock", "history-cache.bin" };

/// SHA-256 over the member's content files, by name, as lowercase hex: its
/// top-level files but `not_content`, its registry and its client files.
pub fn fingerprintOf(a: Allocator, dir: *io_mod.VerifiedDir) ![64]u8 {
    const io = io_mod.getIo();
    var names: collections.List([]const u8) = .empty;
    var it = dir.dir.iterate();
    while (try it.next(io)) |entry| {
        if (entry.kind != .file) continue;
        const skip = for (not_content) |name| {
            if (std.mem.eql(u8, name, entry.name)) break true;
        } else false;
        if (!skip) try names.append(a, try a.dupe(u8, entry.name));
    }
    sort_utils.sort([]const u8, names.items, {}, lessThan);
    for ([_][]const u8{ "subagent/children.json", "client/system-prompt.txt", "client/mcp-tool-identities.json" }) |name| try names.append(a, name);
    var hash = std.crypto.hash.sha2.Sha256.init(.{});
    var buffer: [64 * 1024]u8 = undefined;
    for (names.items) |name| {
        var file = io_mod.openExistingReadOnlyRegularFile(dir.dir, name, .no_follow) catch |err| switch (err) {
            error.FileNotFound => continue,
            else => return err,
        };
        defer file.close(io);
        hash.update(name);
        hash.update(&.{0});
        var offset: u64 = 0;
        while (true) {
            const n = try file.readPositional(io, &.{&buffer}, offset);
            if (n == 0) break;
            hash.update(buffer[0..n]);
            offset += n;
        }
        var size: [8]u8 = undefined;
        std.mem.writeInt(u64, &size, offset, .little);
        hash.update(&size);
    }
    var digest: [32]u8 = undefined;
    hash.final(&digest);
    return std.fmt.bytesToHex(digest, .lower);
}

fn lessThan(_: void, x: []const u8, y: []const u8) bool {
    return std.mem.lessThan(u8, x, y);
}

// ---------------------------------------------------------------------------
// Removing a converted member's v1 state (TLA `CDelete`, `CClean`)

/// Renames the locked member's folder into the trash, then deletes it
/// there, while its lock is still held, so a v1 writer waiting on that lock
/// finds an emptied folder and fails instead of writing into the trash.
/// The rename is the first call that touches the folder. A refused step is
/// traced and left for a later open (D60); it never fails the caller.
pub fn removeFolder(store: *session_store.Store, id: []const u8, why: []const u8) bool {
    const io = io_mod.getIo();
    const sessions = &(store.canonical_root.sessions orelse return false);
    var trash = io_mod.openOrCreateVerifiedPrivateDir(sessions, trash_dir_name) catch |err| {
        debug_trace.logf("convert", "action=DeleteRefused session={s} why={s} step=trash err={s}", .{ id, why, @errorName(err) });
        return false;
    };
    defer trash.close();
    // A same-id entry left by an earlier removal; if it stays, the rename
    // below fails and says so.
    trash.dir.deleteTree(io, id) catch |err|
        debug_trace.logf("convert", "action=TrashKept entry={s} err={s}", .{ id, @errorName(err) });
    std.Io.Dir.rename(sessions.dir, id, trash.dir, id, io) catch |err| {
        debug_trace.logf("convert", "action=DeleteRefused session={s} why={s} step=rename err={s}", .{ id, why, @errorName(err) });
        return false;
    };
    trash.dir.deleteTree(io, id) catch |err| {
        debug_trace.logf("convert", "action=DeleteRefused session={s} why={s} step=remove err={s}", .{ id, why, @errorName(err) });
        return true;
    };
    debug_trace.logf("convert", "action=Deleted session={s} why={s}", .{ id, why });
    return true;
}

/// Empties the trash a refused or interrupted removal left (D60). What it
/// cannot remove stays for a later open, traced.
pub fn emptyTrash(alloc: Allocator, store: *session_store.Store) void {
    const io = io_mod.getIo();
    const sessions = &(store.canonical_root.sessions orelse return);
    var trash = (io_mod.openVerifiedPrivateDirIfPresent(sessions, trash_dir_name) catch |err| {
        debug_trace.logf("convert", "action=TrashKept entry=- err={s}", .{@errorName(err)});
        return;
    }) orelse return;
    defer trash.close();
    var names: collections.List([]u8) = .empty;
    defer {
        for (names.items) |name| alloc.free(name);
        names.deinit(alloc);
    }
    var it = trash.dir.iterate();
    while (it.next(io) catch |err| {
        debug_trace.logf("convert", "action=TrashKept entry=- err={s}", .{@errorName(err)});
        return;
    }) |entry| {
        names.ensureUnusedCapacity(alloc, 1) catch |err| {
            debug_trace.logf("convert", "action=TrashKept entry={s} err={s}", .{ entry.name, @errorName(err) });
            return;
        };
        names.appendAssumeCapacity(alloc.dupe(u8, entry.name) catch |err| {
            debug_trace.logf("convert", "action=TrashKept entry={s} err={s}", .{ entry.name, @errorName(err) });
            return;
        });
    }
    for (names.items) |name| trash.dir.deleteTree(io, name) catch |err| {
        debug_trace.logf("convert", "action=TrashKept entry={s} err={s}", .{ name, @errorName(err) });
    };
}

// ---------------------------------------------------------------------------
// Helpers

fn readFileIfPresent(a: Allocator, dir: *io_mod.VerifiedDir, name: []const u8, max_bytes: usize) !?[]u8 {
    var file = io_mod.openExistingReadOnlyRegularFile(dir.dir, name, .no_follow) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    defer file.close(io_mod.getIo());
    return try io_mod.readFileToEnd(a, &file, max_bytes);
}

/// The reason a file failed to decode, for `Problem`.
fn describe(a: Allocator, bytes: []const u8, err: anyerror) Allocator.Error![]const u8 {
    if (!try std.json.validate(a, bytes)) return "is not valid JSON";
    return @errorName(err);
}

test "a checkpoint inside a turn covers that turn's steps and steering as v1's writer counted them (D87)" {
    const result = struct {
        fn of(id: []const u8) Event {
            return .{ .tool_result = .{ .call_id = id, .tool_name = "shell", .status = .success, .artifact_ref = "", .stored_bytes = 0, .completeness = .complete } };
        }
    };
    const events = [_]Event{
        .{ .user = .{ .text = "go" } },
        .{ .assistant = .{ .text = "plan" } },
        .{ .tool_call = .{ .call_id = "c1", .tool_name = "shell", .arguments_json = "{}" } },
        result.of("c1"),
        .{ .steering = .{ .text = "faster" } },
        .{ .assistant = .{ .text = "a reply with no tool call" } },
        .{ .assistant = .{ .text = "then one more" } },
        .{ .tool_call = .{ .call_id = "c2", .tool_name = "shell", .arguments_json = "{}" } },
        result.of("c2"),
    };
    const seqs = [_]u64{ 1, 2, 3, 4, 5, 6, 7, 8, 9 };
    // Each coverage v1's writer can choose: a step's last result, a
    // steering message, and a reply with no tool call, at its own seq.
    try std.testing.expectEqual(types.ContextHistoryCut{ .tool_steps = 1 }, try coveredSteps(&events, &seqs, 4));
    try std.testing.expectEqual(types.ContextHistoryCut{ .tool_steps = 1, .steering = 1 }, try coveredSteps(&events, &seqs, 5));
    try std.testing.expectEqual(types.ContextHistoryCut{ .tool_steps = 2, .steering = 1 }, try coveredSteps(&events, &seqs, 6));
    try std.testing.expectEqual(types.ContextHistoryCut{ .tool_steps = 3, .steering = 1 }, try coveredSteps(&events, &seqs, 9));
}

test "a member folder another process removes after it is opened and before it is locked is gone, not an error (D61)" {
    const alloc = std.testing.allocator;
    const io = io_mod.getIo();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, ".fx/sessions/v1memberid01");
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    var store = try session_store.Store.initReadOnlyFromHome(alloc, home, "/");
    defer store.deinit(alloc);
    const opened = (try openMemberDir(&store, "v1memberid01")).?;
    // The other process's conversion removes the folder.
    try tmp.dir.deleteTree(io, ".fx/sessions/v1memberid01");
    try std.testing.expectEqual(@as(?Locked, null), try lockOpened(alloc, &store, "v1memberid01", opened, io_mod.milliTimestamp(), 0));
}

test "an older turn the current event format cannot keep names its file, turn and cause" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var problem: Problem = .{};
    // Schema 3 kept a prompt's bytes even when they were not UTF-8.
    const turn: types.HistoryTurn = .{ .assistant = .{ .user = .{ .text = @constCast("bad \xff byte") }, .assistant = @constCast("answer") } };
    try std.testing.expectError(error.InvalidSessionFormat, requireKeepable(arena.allocator(), turn, "events.jsonl", 3, &problem));
    try std.testing.expectEqualStrings("events.jsonl turn 3 has a prompt that is not valid UTF-8, which the current format can't keep", problem.text());
    const fine: types.HistoryTurn = .{ .assistant = .{ .user = .{ .text = @constCast("fine") }, .assistant = @constCast("answer") } };
    try requireKeepable(arena.allocator(), fine, "events.jsonl", 1, &problem);
}

test "a v1 child's parent is read only from a JSON string" {
    const alloc = std.testing.allocator;
    const io = io_mod.getIo();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const Case = struct { id: []const u8, owner: []const u8, parent: ?[]const u8 };
    const cases = [_]Case{
        .{ .id = "v1textchild1", .owner = "{\"parent_id\":\"v1parent1\"}", .parent = "v1parent1" },
        // The same id as an array of numbers, which no fx writes.
        .{ .id = "v1textchild2", .owner = "{\"parent_id\":[118,49,112,97,114,101,110,116,49]}", .parent = null },
    };
    for (cases) |case| {
        const folder = try alloc.print(".fx/sessions/{s}", .{case.id});
        defer alloc.free(folder);
        const subagent = try alloc.print("{s}/subagent", .{folder});
        defer alloc.free(subagent);
        try tmp.dir.createDirPath(io, subagent);
        inline for (.{ .{ "session.json", "{\"subagent_child\":true}" }, .{ "subagent/owner.json", "" } }) |file| {
            const path = try alloc.print("{s}/{s}", .{ folder, file[0] });
            defer alloc.free(path);
            var handle = try tmp.dir.createFile(io, path, .{});
            defer handle.close(io);
            try handle.writeStreamingAll(io, if (file[1].len > 0) file[1] else case.owner);
        }
    }
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    var store = try session_store.Store.initReadOnlyFromHome(alloc, home, "/");
    defer store.deinit(alloc);
    for (cases) |case| {
        const parent = try parentOf(&store, alloc, case.id);
        defer if (parent) |value| alloc.free(value);
        if (case.parent) |want| try std.testing.expectEqualStrings(want, parent.?) else try std.testing.expect(parent == null);
    }
}

test "kindOf, parentOf, and isConversationMetadata return OutOfMemory on parse OOM" {
    const alloc = testing_allocator.no_resize;
    const io = io_mod.getIo();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, ".fx/sessions/v1oomchild1/subagent");
    {
        var file = try tmp.dir.createFile(io, ".fx/sessions/v1oomchild1/session.json", .{});
        defer file.close(io);
        // Deep nesting forces std.json.Scanner to allocate its bitstack on the heap.
        try file.writeStreamingAll(io, "{\"subagent_child\":true,\"pad\":[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[1]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]}");
    }
    {
        var file = try tmp.dir.createFile(io, ".fx/sessions/v1oomchild1/subagent/owner.json", .{});
        defer file.close(io);
        try file.writeStreamingAll(io, "{\"parent_id\":\"v1parent1\",\"pad\":[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[1]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]}");
    }
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    var store = try session_store.Store.initReadOnlyFromHome(alloc, home, "/");
    defer store.deinit(alloc);

    // kindOf must propagate OOM from parseFromSlice instead of falling back to .root.
    var kind_oom = false;
    var fail_index: usize = 0;
    while (fail_index < 64) : (fail_index += 1) {
        var failing = std.testing.FailingAllocator.init(alloc, .{ .fail_index = fail_index });
        const res = kindOf(&store, failing.allocator(), "v1oomchild1");
        if (!failing.has_induced_failure) {
            _ = try res;
            break;
        }
        if (res) |_| {
            return error.TestUnexpectedResult;
        } else |err| {
            try std.testing.expectEqual(error.OutOfMemory, err);
            kind_oom = true;
        }
    }
    try std.testing.expect(kind_oom);

    // parentOf must propagate OOM from parseFromSliceLeaky instead of returning null.
    var parent_oom = false;
    fail_index = 0;
    while (fail_index < 64) : (fail_index += 1) {
        var failing = std.testing.FailingAllocator.init(alloc, .{ .fail_index = fail_index });
        const res = parentOf(&store, failing.allocator(), "v1oomchild1");
        if (!failing.has_induced_failure) {
            if (try res) |p| failing.allocator().free(p);
            break;
        }
        if (res) |maybe_p| {
            if (maybe_p) |p| failing.allocator().free(p);
            return error.TestUnexpectedResult;
        } else |err| {
            try std.testing.expectEqual(error.OutOfMemory, err);
            parent_oom = true;
        }
    }
    try std.testing.expect(parent_oom);

    var meta_failing = std.testing.FailingAllocator.init(alloc, .{ .fail_index = 0 });
    try std.testing.expectError(
        error.OutOfMemory,
        isConversationMetadata(
            meta_failing.allocator(),
            "{\"schema_version\":1,\"pad\":[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[1]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]}",
        ),
    );
    try std.testing.expect(meta_failing.has_induced_failure);
}

test "readMember returns OutOfMemory when validating session.json runs out of memory" {
    const alloc = testing_allocator.no_resize;
    const io = io_mod.getIo();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, ".fx/sessions/v1oommember1");
    {
        var file = try tmp.dir.createFile(io, ".fx/sessions/v1oommember1/session.json", .{});
        defer file.close(io);
        // Unclosed nesting: validate's bit stack grows several times on gpa.
        const prefix = "{\"pad\":";
        const depth = 60_000;
        var session: [prefix.len + depth]u8 = undefined;
        @memcpy(session[0..prefix.len], prefix);
        @memset(session[prefix.len..], '[');
        try file.writeStreamingAll(io, &session);
    }
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    var store = try session_store.Store.initReadOnlyFromHome(alloc, home, "/");
    defer store.deinit(alloc);
    const opened = (try openMemberDir(&store, "v1oommember1")).?;
    var locked = (try lockOpened(alloc, &store, "v1oommember1", opened, io_mod.milliTimestamp(), 0)).?;
    defer releaseLocked(alloc, &locked);

    var problem: Problem = .{};
    var saw_oom = false;
    var saw_non_oom = false;
    var fail_index: usize = 0;
    while (fail_index < 256) : (fail_index += 1) {
        var failing = std.testing.FailingAllocator.init(alloc, .{ .fail_index = fail_index });
        const res = readMember(failing.allocator(), &store, &locked, &problem, .required);
        if (!failing.has_induced_failure) {
            try std.testing.expectError(error.InvalidSessionFormat, res);
            try std.testing.expectEqualStrings("session.json is not valid JSON", problem.text());
            saw_non_oom = true;
            break;
        }
        try std.testing.expectError(error.OutOfMemory, res);
        saw_oom = true;
    }
    try std.testing.expect(saw_oom);
    try std.testing.expect(saw_non_oom);
}

test "kindProblem never blames invalid JSON when its JSON check runs out of memory" {
    const alloc = testing_allocator.no_resize;
    const io = io_mod.getIo();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, ".fx/sessions/v1oomkind1");
    {
        var file = try tmp.dir.createFile(io, ".fx/sessions/v1oomkind1/session.json", .{});
        defer file.close(io);
        // Closed nesting: valid JSON that no format reads, and validate's bit
        // stack allocates on the way down.
        const depth = 64;
        var session: [9 + 2 * depth]u8 = undefined;
        @memcpy(session[0..7], "{\"pad\":");
        @memset(session[7 .. 7 + depth], '[');
        session[7 + depth] = '1';
        @memset(session[8 + depth .. 8 + 2 * depth], ']');
        session[8 + 2 * depth] = '}';
        try file.writeStreamingAll(io, &session);
    }
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    var store = try session_store.Store.initReadOnlyFromHome(alloc, home, "/");
    defer store.deinit(alloc);

    var saw_oom = false;
    var saw_non_oom = false;
    var fail_index: usize = 0;
    while (fail_index < 512) : (fail_index += 1) {
        // The failing allocator wraps the leak-checking one directly, so a leak
        // in kindProblem on any path fails the test.
        var failing = std.testing.FailingAllocator.init(alloc, .{ .fail_index = fail_index });
        var problem: Problem = .{};
        try std.testing.expectError(
            error.InvalidSessionFormat,
            kindProblem(&store, failing.allocator(), "v1oomkind1", error.InvalidSessionFormat, &problem),
        );
        if (!failing.has_induced_failure) {
            try std.testing.expectEqualStrings("session.json can't be read in any format this fx knows (InvalidSessionFormat)", problem.text());
            saw_non_oom = true;
            break;
        }
        try std.testing.expect(std.mem.find(u8, problem.text(), "not valid JSON") == null);
        try std.testing.expect(std.mem.find(u8, problem.text(), "OutOfMemory") != null);
        saw_oom = true;
    }
    try std.testing.expect(saw_oom);
    try std.testing.expect(saw_non_oom);
}

test "FrameReader.frame returns OutOfMemory when event validation runs out of memory" {
    const alloc = testing_allocator.no_resize;
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    var problem: Problem = .{};
    var dir: io_mod.VerifiedDir = undefined;
    // Deep nesting makes std.json.validate allocate its bitstack. The line
    // never closes, so it is not valid JSON.
    const line = "{\"pad\":[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[1";

    var saw_oom = false;
    var saw_non_oom = false;
    var fail_index: usize = 0;
    while (fail_index < 128) : (fail_index += 1) {
        var failing = std.testing.FailingAllocator.init(arena.allocator(), .{ .fail_index = fail_index });
        var reader = FrameReader{
            .arena = failing.allocator(),
            .dir = &dir,
            .id = "v1oomframe1",
            .problem = &problem,
            .builder = undefined,
            .line = 1,
        };
        const res = reader.frame(line);
        if (!failing.has_induced_failure) {
            try std.testing.expectError(error.InvalidSessionFormat, res);
            try std.testing.expectEqualStrings("events.jsonl line 1 is not valid JSON", problem.text());
            saw_non_oom = true;
            break;
        }
        try std.testing.expectError(error.OutOfMemory, res);
        saw_oom = true;
    }
    try std.testing.expect(saw_oom);
    try std.testing.expect(saw_non_oom);
}

test "FrameReader.frame names valid JSON that is not an event, and runs out of memory cleanly" {
    const alloc = testing_allocator.no_resize;
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    var problem: Problem = .{};
    var dir: io_mod.VerifiedDir = undefined;
    // Closed nesting of 64 arrays: valid JSON with no event fields, and std.json.validate allocates its bitstack.
    const depth = 64;
    var line: [9 + 2 * depth]u8 = undefined;
    @memcpy(line[0..7], "{\"pad\":");
    @memset(line[7 .. 7 + depth], '[');
    line[7 + depth] = '1';
    @memset(line[8 + depth .. 8 + 2 * depth], ']');
    line[8 + 2 * depth] = '}';

    var saw_oom = false;
    var saw_non_oom = false;
    var fail_index: usize = 0;
    while (fail_index < 512) : (fail_index += 1) {
        var failing = std.testing.FailingAllocator.init(arena.allocator(), .{ .fail_index = fail_index });
        var reader = FrameReader{
            .arena = failing.allocator(),
            .dir = &dir,
            .id = "v1oomframe2",
            .problem = &problem,
            .builder = undefined,
            .line = 1,
        };
        const res = reader.frame(&line);
        if (!failing.has_induced_failure) {
            try std.testing.expectError(error.InvalidSessionFormat, res);
            try std.testing.expectEqualStrings("events.jsonl line 1 is not a valid event", problem.text());
            saw_non_oom = true;
            break;
        }
        try std.testing.expectError(error.OutOfMemory, res);
        saw_oom = true;
    }
    try std.testing.expect(saw_oom);
    try std.testing.expect(saw_non_oom);
}

test "describe returns OutOfMemory when the JSON check runs out of memory" {
    const alloc = testing_allocator.no_resize;
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    // Closed nesting of 64 arrays: valid JSON, and std.json.validate allocates its bitstack.
    const depth = 64;
    var bytes: [9 + 2 * depth]u8 = undefined;
    @memcpy(bytes[0..7], "{\"pad\":");
    @memset(bytes[7 .. 7 + depth], '[');
    bytes[7 + depth] = '1';
    @memset(bytes[8 + depth .. 8 + 2 * depth], ']');
    bytes[8 + 2 * depth] = '}';

    var saw_oom = false;
    var saw_non_oom = false;
    var fail_index: usize = 0;
    while (fail_index < 512) : (fail_index += 1) {
        var failing = std.testing.FailingAllocator.init(arena.allocator(), .{ .fail_index = fail_index });
        const res: anyerror![]const u8 = describe(failing.allocator(), &bytes, error.InvalidSessionFormat);
        if (!failing.has_induced_failure) {
            try std.testing.expectEqualStrings("InvalidSessionFormat", try res);
            saw_non_oom = true;
            break;
        }
        try std.testing.expectError(error.OutOfMemory, res);
        saw_oom = true;
    }
    try std.testing.expect(saw_oom);
    try std.testing.expect(saw_non_oom);
}

/// Fails only the allocation at `target`, so a later allocation cannot hide
/// which call site swallowed the failure.
const SingleFailAt = struct {
    backing: Allocator,
    target: usize,
    calls: usize = 0,
    induced: bool = false,

    fn allocator(self: *@This()) Allocator {
        return .{ .ptr = self, .vtable = &.{ .alloc = allocFn, .resize = resizeFn, .remap = remapFn, .free = freeFn } };
    }
    fn allocFn(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
        const self: *@This() = @ptrCast(@alignCast(ctx));
        const idx = self.calls;
        self.calls += 1;
        if (idx == self.target) {
            self.induced = true;
            return null;
        }
        return self.backing.rawAlloc(len, alignment, ret_addr);
    }
    fn resizeFn(ctx: *anyopaque, mem: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) bool {
        const self: *@This() = @ptrCast(@alignCast(ctx));
        return self.backing.rawResize(mem, alignment, new_len, ret_addr);
    }
    fn remapFn(ctx: *anyopaque, mem: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
        const self: *@This() = @ptrCast(@alignCast(ctx));
        return self.backing.rawRemap(mem, alignment, new_len, ret_addr);
    }
    fn freeFn(ctx: *anyopaque, mem: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
        const self: *@This() = @ptrCast(@alignCast(ctx));
        self.backing.rawFree(mem, alignment, ret_addr);
    }
};

test "strayChildren returns OutOfMemory when child kindOf fails with OOM" {
    const alloc = testing_allocator.no_resize;
    const io = io_mod.getIo();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, ".fx/sessions/v1straykind1");
    {
        var file = try tmp.dir.createFile(io, ".fx/sessions/v1straykind1/session.json", .{});
        defer file.close(io);
        try file.writeStreamingAll(io, "{\"subagent_child\":true,\"pad\":[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[1]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]}");
    }
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);

    var saw_oom = false;
    var target: usize = 0;
    while (target < 128) : (target += 1) {
        var fail_at = SingleFailAt{ .backing = alloc, .target = target };
        var complete = false;
        const res = strayChildren(fail_at.allocator(), home, null, &complete);
        if (!fail_at.induced) {
            const strays = try res;
            defer {
                for (strays) |stray| stray.deinit(fail_at.allocator());
                fail_at.allocator().free(strays);
            }
            try std.testing.expectEqual(@as(usize, 1), strays.len);
            try std.testing.expect(complete);
            break;
        }
        if (res) |strays| {
            for (strays) |stray| stray.deinit(fail_at.allocator());
            fail_at.allocator().free(strays);
            return error.TestUnexpectedResult;
        } else |err| {
            try std.testing.expectEqual(error.OutOfMemory, err);
            saw_oom = true;
        }
    }
    try std.testing.expect(saw_oom);
}

test "strayChildren returns OutOfMemory when parent kindOf fails with OOM" {
    const alloc = testing_allocator.no_resize;
    const io = io_mod.getIo();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, ".fx/sessions/v1straychild2/subagent");
    try tmp.dir.createDirPath(io, ".fx/sessions/v1strayparent2");
    {
        var file = try tmp.dir.createFile(io, ".fx/sessions/v1straychild2/session.json", .{});
        defer file.close(io);
        try file.writeStreamingAll(io, "{\"subagent_child\":true}");
    }
    {
        var file = try tmp.dir.createFile(io, ".fx/sessions/v1straychild2/subagent/owner.json", .{});
        defer file.close(io);
        try file.writeStreamingAll(io, "{\"parent_id\":\"v1strayparent2\"}");
    }
    {
        var file = try tmp.dir.createFile(io, ".fx/sessions/v1strayparent2/session.json", .{});
        defer file.close(io);
        try file.writeStreamingAll(io, "{\"pad\":[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[1]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]}");
    }
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);

    var saw_oom = false;
    var target: usize = 0;
    while (target < 128) : (target += 1) {
        var fail_at = SingleFailAt{ .backing = alloc, .target = target };
        var complete = false;
        const res = strayChildren(fail_at.allocator(), home, null, &complete);
        if (!fail_at.induced) {
            const strays = try res;
            defer {
                for (strays) |stray| stray.deinit(fail_at.allocator());
                fail_at.allocator().free(strays);
            }
            try std.testing.expectEqual(@as(usize, 0), strays.len);
            try std.testing.expect(complete);
            break;
        }
        if (res) |strays| {
            for (strays) |stray| stray.deinit(fail_at.allocator());
            fail_at.allocator().free(strays);
            return error.TestUnexpectedResult;
        } else |err| {
            try std.testing.expectEqual(error.OutOfMemory, err);
            saw_oom = true;
        }
    }
    try std.testing.expect(saw_oom);
}

test "hasFolder distinguishes absent v1 folders from non-directory profile paths" {
    const alloc = std.testing.allocator;
    const io = io_mod.getIo();

    // Missing `.fx` directory -> false.
    {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
        defer alloc.free(home);
        try std.testing.expectEqual(false, try hasFolder(home, "v1-session-id"));
    }

    // `.fx` itself replaced by a regular file -> error.NotDir.
    {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var file = try tmp.dir.createFile(io, ".fx", .{});
        file.close(io);
        const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
        defer alloc.free(home);
        try std.testing.expectError(error.NotDir, hasFolder(home, "v1-session-id"));
    }

    // `.fx/sessions` replaced by a regular file -> error.NotDir.
    {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        try tmp.dir.createDirPath(io, ".fx");
        var file = try tmp.dir.createFile(io, ".fx/sessions", .{});
        file.close(io);
        const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
        defer alloc.free(home);
        try std.testing.expectError(error.NotDir, hasFolder(home, "v1-session-id"));
    }

    // `.fx/sessions` present without id -> false; with id -> true.
    {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        try tmp.dir.createDirPath(io, ".fx/sessions");
        const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
        defer alloc.free(home);
        try std.testing.expectEqual(false, try hasFolder(home, "v1-session-id"));

        try tmp.dir.createDirPath(io, ".fx/sessions/v1-session-id");
        try std.testing.expectEqual(true, try hasFolder(home, "v1-session-id"));
    }
}

test "listRoots ends as cancelled when the caller has already stopped" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, ".fx/sessions/one");
    try tmp.dir.createDirPath(std.testing.io, ".fx/sessions/two");
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);

    const trace_path = try std.Io.Dir.path.join(alloc, &.{ home, "roots-cancel.log" });
    defer alloc.free(trace_path);
    debug_trace.resetForTest();
    defer debug_trace.resetForTest();
    try debug_trace.configureForTest(alloc, trace_path);

    var cancel = std.atomic.Value(bool).init(true);
    try std.testing.expectError(error.Cancelled, listRoots(alloc, home, null, &cancel));
    debug_trace.shutdown();

    var file = try std.Io.Dir.openFileAbsolute(io_mod.getIo(), trace_path, .{});
    defer file.close(io_mod.getIo());
    const trace = try io_mod.readFileToEnd(alloc, &file, 65536);
    defer alloc.free(trace);
    // The stop is said out loud, so a closed menu leaves a record.
    try std.testing.expect(std.mem.find(u8, trace, "session catalog cache cancelled read=0") != null);
}

const StopProbe = struct {
    hit: bool = true,
    fn requested(context: *anyopaque) bool {
        const self: *@This() = @ptrCast(@alignCast(context));
        return self.hit;
    }
};

const StopHandle = struct {
    context: *anyopaque,
    requested: *const fn (*anyopaque) bool,
};

fn tracedHome(alloc: Allocator, tmp: *std.testing.TmpDir) !struct { home: []u8, path: []u8 } {
    try tmp.dir.createDirPath(std.testing.io, ".fx/sessions/one");
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    errdefer alloc.free(home);
    const path = try std.Io.Dir.path.join(alloc, &.{ home, "stop.log" });
    errdefer alloc.free(path);
    debug_trace.resetForTest();
    try debug_trace.configureForTest(alloc, path);
    return .{ .home = home, .path = path };
}

fn tracedLog(alloc: Allocator, path: []const u8) ![]u8 {
    debug_trace.shutdown();
    var file = try std.Io.Dir.openFileAbsolute(io_mod.getIo(), path, .{});
    defer file.close(io_mod.getIo());
    return io_mod.readFileToEnd(alloc, &file, 65536);
}

test "a root walk that stops says which session it reached" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const traced = try tracedHome(alloc, &tmp);
    defer alloc.free(traced.home);
    defer alloc.free(traced.path);
    defer debug_trace.resetForTest();

    var probe = StopProbe{};
    const stop: ?StopHandle = .{ .context = &probe, .requested = StopProbe.requested };
    var complete = true;
    const roots = try rootIdsUntil(alloc, traced.home, stop, &complete);
    defer {
        for (roots) |root| root.deinit(alloc);
        alloc.free(roots);
    }
    try std.testing.expect(!complete);

    const trace = try tracedLog(alloc, traced.path);
    defer alloc.free(trace);
    try std.testing.expect(std.mem.find(u8, trace, "action=ScanCancelled session=one scan=roots") != null);
}

test "a stray walk that stops says which session it reached" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const traced = try tracedHome(alloc, &tmp);
    defer alloc.free(traced.home);
    defer alloc.free(traced.path);
    defer debug_trace.resetForTest();

    var probe = StopProbe{};
    const stop: ?StopHandle = .{ .context = &probe, .requested = StopProbe.requested };
    var complete = true;
    const strays = try strayChildren(alloc, traced.home, stop, &complete);
    defer {
        for (strays) |stray| stray.deinit(alloc);
        alloc.free(strays);
    }
    try std.testing.expect(!complete);

    const trace = try tracedLog(alloc, traced.path);
    defer alloc.free(trace);
    try std.testing.expect(std.mem.find(u8, trace, "action=ScanCancelled session=one scan=strays") != null);
}

test "listing an unreadable session stops when the caller says so, and says why" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const traced = try tracedHome(alloc, &tmp);
    defer alloc.free(traced.home);
    defer alloc.free(traced.path);
    defer debug_trace.resetForTest();

    var store = try session_store.Store.initReadOnlyFromHome(alloc, traced.home, "/");
    defer store.deinit(alloc);
    var catalog: session_catalog_cache.ActionableSessionCatalog = .{};
    defer catalog.deinit(alloc);
    try catalog.invalid_ids.append(alloc, try alloc.dupe(u8, "one"));

    var cancel = std.atomic.Value(bool).init(true);
    try std.testing.expectError(error.Cancelled, appendUnreadableRoots(&store, alloc, &catalog, &cancel));

    const trace = try tracedLog(alloc, traced.path);
    defer alloc.free(trace);
    try std.testing.expect(std.mem.find(u8, trace, "action=ListUnreadableCancelled session=one") != null);
}

test "a v1 log with a time far in the past keeps the session's own listing time" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var home = try testing_tmpfs.TmpfsDir.make(alloc, io, "fx-v1-listed-mtime");
    defer home.deinit(alloc, io);
    try home.dir.writeFile(io, .{ .sub_path = "events.jsonl", .data = "" });
    var dir = io_mod.VerifiedDir{ .dir = home.dir };

    try home.setTimes(io, "events.jsonl", testing_tmpfs.far_past_ns);
    try std.testing.expectEqual(@as(u64, 5000), listedTime(&dir, 5000, true));
    try home.setTimes(io, "events.jsonl", testing_tmpfs.far_future_ns);
    try std.testing.expectEqual(@as(u64, std.math.maxInt(i64)), listedTime(&dir, 5000, true));
}

test "an unreadable v1 root lists at its folder's time, held at the ends of i64" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var home = try testing_tmpfs.TmpfsDir.make(alloc, io, "fx-v1-unreadable-mtime");
    defer home.deinit(alloc, io);
    const id = "22222222222222222222222222222222";
    const folder = ".fx/sessions/" ++ id;
    try home.dir.createDirPath(io, folder);
    try home.dir.writeFile(io, .{ .sub_path = folder ++ "/session.json", .data = "{", .flags = .{ .permissions = .fromMode(0o600) } });
    var store = try session_store.Store.initReadOnlyFromHome(alloc, home.path, "/");
    defer store.deinit(alloc);

    const cases = [_]struct { ns: i96, listed_ms: i64 }{
        .{ .ns = testing_tmpfs.far_past_ns, .listed_ms = std.math.minInt(i64) },
        .{ .ns = testing_tmpfs.far_future_ns, .listed_ms = std.math.maxInt(i64) },
    };
    for (cases) |case| {
        try home.setTimes(io, folder, case.ns);
        var catalog: session_catalog_cache.ActionableSessionCatalog = .{};
        defer catalog.deinit(alloc);
        try catalog.invalid_ids.append(alloc, try alloc.dupe(u8, id));
        try appendUnreadableRoots(&store, alloc, &catalog, null);
        try std.testing.expectEqual(@as(usize, 1), catalog.summaries.items.len);
        try std.testing.expectEqual(case.listed_ms, catalog.summaries.items[0].updated_at_ms);
        try std.testing.expectEqual(case.listed_ms, catalog.summaries.items[0].created_at_ms);
    }
}
