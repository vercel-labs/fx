//! The session manager: one append-only log per session, one owner for
//! session storage and the live-session lifecycle.
//!
//! This file (L4) is the only public root; fx imports it and nothing else.
//! A process creates one `Manager` with `init`, which does no disk I/O.
//! Thirteen operations cover every host (`tests/tla/session_manager/system-design.md`
//! "API"), plus `verify` and `rebuild` for doctor:
//!
//!   openNew  openResume  openFork  openImport        -> Session
//!   Session.append  Session.putBlob  Session.state  Session.read  Session.close
//!   read  getBlob  list  delete                       (by id, no lock)
//!
//! Every input is checked here; the levels below trust it. A Session is
//! safe to use from any thread, and each call on it is atomic relative to
//! the others. Index (catalog) failures never fail a session change: the
//! session data is already durable, and the failure is reported through
//! the diagnostics callback (`index_stale`).

const std = @import("std");
const builtin = @import("builtin");
const schema = @import("schema.zig");
const storage = @import("storage.zig");
const fold = @import("fold.zig");
const log_mod = @import("log.zig");
const session_mod = @import("session.zig");
const catalog_mod = @import("catalog.zig");
const diag = @import("diag.zig");

pub const Role = schema.Role;
pub const Host = schema.Host;
const Reason = schema.Reason;
pub const Outcome = schema.Outcome;
pub const SetKey = schema.SetKey;
const Kind = schema.Kind;
pub const Body = schema.Body;
pub const Event = fold.Event;
pub const Piece = fold.Piece;
pub const State = fold.State;
pub const Child = fold.Child;
pub const Diagnostic = diag.Event;
pub const CloseTrace = diag.CloseTrace;
const DiagnosticKind = diag.Kind;
const Diagnostics = diag.Sink;
pub const Page = session_mod.Page;
pub const Entry = session_mod.Entry;
pub const Cursor = session_mod.Cursor;
pub const ReportsStart = session_mod.ReportsStart;
pub const From = session_mod.From;
pub const Direction = session_mod.Direction;
pub const ForkPoint = session_mod.ForkPoint;
const Verified = session_mod.Verified;
pub const VerifyOptions = session_mod.VerifyOptions;
pub const Stop = session_mod.Stop;
const LockStatus = session_mod.LockStatus;
pub const Summary = catalog_mod.Summary;
const ListPage = catalog_mod.Page;
pub const ListCursor = catalog_mod.Cursor;
pub const Filter = catalog_mod.Filter;
const Rebuilt = catalog_mod.Rebuilt;
const BlobHash = [schema.blob_hash_len]u8;
pub const max_blob_bytes = session_mod.max_blob_bytes;
pub const max_unsynced_blob_bytes = session_mod.max_unsynced_blob_bytes;
pub const new_id_len = schema.new_id_len;
pub const newId = schema.newId;
pub const validId = schema.validId;
/// Largest `data` or `value` accepted in one event; the adapter moves
/// bodies above its own, smaller threshold into blobs.
const max_value_bytes: usize = log_mod.max_line_bytes - 64 * 1024;
const max_text_bytes = 4096;

/// An I/O failure with its OS cause when known, `Io` otherwise (D29).
pub const IoFault = storage.IoFault;
pub const OpenError = error{ InvalidArgument, NotFound, Busy, ChildSession, Corrupt, UnsupportedVersion, InvalidForkPoint, Exists, OutOfMemory } || storage.IoFault;
pub const AppendError = error{ InvalidArgument, InvalidTransition, SessionClosed, TooLarge, OutOfMemory } || storage.IoFault;
const CloseError = error{OutOfMemory} || storage.IoFault;
const ReadError = error{ InvalidArgument, NotFound, OutOfMemory } || storage.IoFault;
const SessionReadError = error{ InvalidArgument, SessionClosed, OutOfMemory } || storage.IoFault;
pub const BlobError = error{ InvalidArgument, NotFound, Corrupt, OutOfMemory } || storage.IoFault;
const ListError = error{ Busy, OutOfMemory } || storage.IoFault;
const DeleteError = error{ InvalidArgument, NotFound, Busy, OutOfMemory } || storage.IoFault;
const DiscardError = error{InvalidArgument} || storage.IoFault;
const VerifyError = error{ InvalidArgument, NotFound, OutOfMemory } || storage.IoFault;
const RebuildError = error{ Busy, OutOfMemory } || storage.IoFault;

const Backend = enum { posix };

const InitOptions = struct {
    /// The sessions root, `~/.fx/sessions/v2` in fx (D19); created on first
    /// use, with any missing parent folders, all `0700`.
    root: []const u8,
    backend: Backend = .posix,
    /// Called once for every repair or drop (D14).
    diagnostics: ?Diagnostics = null,
    /// How long an open waits for a session or index lock before Busy.
    lock_wait_ms: u64 = 2000,
    /// Snapshot distance (D7).
    snapshot_every_bytes: u64 = session_mod.default_snapshot_every_bytes,
    /// Index size past which an append rewrites the index with one line
    /// per id, once at least half its lines are stale.
    index_compact_bytes: u64 = 1 << 20,
    /// The item types that are messages; a session's `updated_ms` is the
    /// time of its newest one (D110). fx passes `user`, `assistant` and
    /// `steering`; the manager only compares names (D17). Must outlive the
    /// manager.
    message_types: []const []const u8 = &.{},
    /// The item types that mark a turn as continuing an earlier one; the
    /// list counts the earlier turn and not the one that continues it
    /// (D111). fx passes `turn_continued`. Must outlive the manager.
    continuation_types: []const []const u8 = &.{},
};

const NewOptions = struct {
    workspace: []const u8,
    host: Host,
    role: Role = .root,
    /// Required for a child session.
    parent: ?[]const u8 = null,
    /// A child's id, already named in its parent's `child_spawned` (D34); a
    /// root always gets a fresh one. A taken id fails the first turn's
    /// append and leaves the existing session as it was.
    id: ?[]const u8 = null,
};

const ResumeTarget = union(enum) {
    id: []const u8,
    /// The newest updated root session in the workspace (`--resume last`).
    last,
    /// The root session this host last worked in, in the workspace (`-c` is
    /// `.last_opened = .app`, D104).
    last_opened: Host,
};

pub const ResumeOptions = struct {
    target: ResumeTarget,
    workspace: []const u8,
    host: Host,
    parent: ?[]const u8 = null,
    /// How long this open waits for the session's writer lock before Busy;
    /// null uses the manager's `lock_wait_ms`. A picker passes 0 so a
    /// session open elsewhere shows as busy at once (D38).
    lock_wait_ms: ?u64 = null,
};

const ForkOptions = struct {
    source: []const u8,
    at: ForkPoint,
    workspace: []const u8,
    host: Host,
    /// The source's children the fork takes a copy of (D97).
    children: []const ChildCopy = &.{},
};

pub const ChildCopy = session_mod.ChildCopy;

const ImportOptions = struct {
    /// The v1 id, kept (D8).
    id: []const u8,
    workspace: []const u8,
    host: Host,
    role: Role = .root,
    parent: ?[]const u8 = null,
    created_ms: u64,
};

/// A saved session as `peek` reads it. Owns everything; free with `deinit`.
pub const Peeked = struct {
    role: Role,
    /// A child's parent; null for a root.
    parent: ?[]u8 = null,
    workspace: []u8,
    /// With `created_ms` and `updated_ms` set, as `Session.state` sets them.
    state: State,

    pub fn deinit(p: *Peeked, gpa: std.mem.Allocator) void {
        if (p.parent) |value| gpa.free(value);
        gpa.free(p.workspace);
        p.state.deinit(gpa);
        p.* = undefined;
    }
};

pub const Manager = struct {
    gpa: std.mem.Allocator,
    root_path: []u8,
    env: session_mod.Env,
    root_mutex: std.Io.Mutex = .init,
    root_open: bool = false,
    index_lock: catalog_mod.IndexLock = .{},

    /// No disk I/O happens here; the root opens on first use. `gpa` must be
    /// thread-safe when Sessions are used from several threads. The Manager
    /// must outlive every Session.
    pub fn init(gpa: std.mem.Allocator, io: std.Io, options: InitOptions) error{ InvalidArgument, OutOfMemory }!*Manager {
        if (options.root.len == 0 or !std.unicode.utf8ValidateSlice(options.root)) return error.InvalidArgument;
        const m = try gpa.create(Manager);
        errdefer gpa.destroy(m);
        m.* = .{
            .gpa = gpa,
            .root_path = try gpa.dupe(u8, options.root),
            .env = .{
                .gpa = gpa,
                .s = .{ .io = io },
                .root = undefined,
                .options = .{
                    .lock_wait_ms = options.lock_wait_ms,
                    .snapshot_every_bytes = options.snapshot_every_bytes,
                    .index_compact_bytes = options.index_compact_bytes,
                    .message_types = options.message_types,
                    .continuation_types = options.continuation_types,
                },
                .diagnostics = options.diagnostics,
            },
        };
        return m;
    }

    /// Every Session must be closed and released first.
    pub fn deinit(m: *Manager) void {
        m.index_lock.close(m.env.s);
        if (m.root_open) m.env.s.closeDir(m.env.root);
        m.gpa.free(m.root_path);
        m.gpa.destroy(m);
    }

    /// Test and driver builds only: report internal steps to a tracer, and
    /// optionally plant a known bug the trace check must reject. Kept `pub`
    /// for the standalone trace driver and crash matrix outside this repo
    /// (`tests/tla/session_manager/trace/README.md`).
    pub fn setTracing(
        m: *Manager,
        observer: if (storage.hooks) session_mod.Observer else void,
        planted: if (storage.hooks) hooks.trace.Planted else void,
    ) void {
        if (storage.hooks) {
            m.env.observer = observer;
            m.env.planted = planted;
        }
    }

    /// Test and driver builds only: route storage through a fault injector.
    pub fn setFault(m: *Manager, fault: if (storage.hooks) *storage.Fault else void) void {
        if (storage.hooks) m.env.s.fault = fault;
    }

    fn ready(m: *Manager) storage.IoFault!void {
        const io = m.env.s.io;
        m.root_mutex.lockUncancelable(io);
        defer m.root_mutex.unlock(io);
        if (m.root_open) return;
        m.env.root = m.env.s.openRoot(m.root_path) catch |io_err| return storage.ioFault(io_err);
        m.root_open = true;
    }

    /// `ready` for calls that only find or read: a missing root is not
    /// created, so reading on a machine that never saved a session writes
    /// nothing. False means there is nothing to find.
    fn readyToRead(m: *Manager) storage.IoFault!bool {
        {
            const io = m.env.s.io;
            m.root_mutex.lockUncancelable(io);
            defer m.root_mutex.unlock(io);
            if (m.root_open) return true;
        }
        const present = m.env.s.rootExists(m.root_path) catch |io_err| return storage.ioFault(io_err);
        if (!present) return false;
        try ready(m);
        return true;
    }

    fn catalog(m: *Manager) catalog_mod.Catalog {
        return .{ .env = &m.env, .lock = &m.index_lock };
    }

    fn nowMs(m: *Manager) u64 {
        return std.math.cast(u64, std.Io.Timestamp.now(m.env.s.io, .real).toMilliseconds()) orelse 0;
    }

    /// Records an index failure that did not fail the session change.
    fn indexStale(m: *Manager, id: []const u8) void {
        diag.report(m.env.diagnostics, .{ .kind = .index_stale, .session_id = id });
    }

    // -- open -----------------------------------------------------------------

    /// A new session in memory. Nothing touches the disk until its first
    /// turn (D2).
    pub fn openNew(m: *Manager, options: NewOptions) OpenError!Session {
        try checkText(options.workspace);
        try checkRoleParent(options.role, options.parent);
        if (options.id) |id| {
            if (options.role != .child) return error.InvalidArgument;
            try checkId(id);
        }
        const inner = try session_mod.openNew(&m.env, .{
            .workspace = options.workspace,
            .host = options.host,
            .role = options.role,
            .parent = options.parent,
            .id = options.id,
        });
        return .{ .manager = m, .inner = inner };
    }

    /// Opens a saved session for writing: Busy if another process has it.
    pub fn openResume(m: *Manager, options: ResumeOptions) OpenError!Session {
        try checkText(options.workspace);
        if (options.parent) |p| try checkId(p);
        // Arguments are checked before the disk is asked anything.
        switch (options.target) {
            .id => |id| try checkId(id),
            .last, .last_opened => {},
        }
        if (!try readyToRead(m)) return error.NotFound;
        // An id resolved from the index is owned here.
        var resolved: ?[]u8 = null;
        defer if (resolved) |r| m.gpa.free(r);
        const id: []const u8 = switch (options.target) {
            .id => |id| id,
            .last, .last_opened => blk: {
                const target: catalog_mod.Target = switch (options.target) {
                    .last => .last,
                    .last_opened => |host| .{ .last_opened = host },
                    .id => unreachable,
                };
                resolved = (try m.resolve(options.workspace, target)) orelse return error.NotFound;
                break :blk resolved.?;
            },
        };
        const inner = session_mod.openResume(&m.env, .{
            .id = id,
            .workspace = options.workspace,
            .host = options.host,
            .parent = options.parent,
            .lock_wait_ms = options.lock_wait_ms,
        }) catch |err| return switch (err) {
            error.NotFound, error.Busy, error.ChildSession, error.Corrupt, error.UnsupportedVersion, error.OutOfMemory => |e| e,
            else => |io_err| storage.ioFault(io_err),
        };
        const session: Session = .{ .manager = m, .inner = inner, .resumed_by = options.host };
        // The repair may have moved the workspace or interrupted a turn, so
        // the whole entry is written, not only the open time (D42).
        session.updateIndex();
        return session;
    }

    fn resolve(m: *Manager, workspace: []const u8, target: catalog_mod.Target) OpenError!?[]u8 {
        return m.catalog().resolve(m.gpa, workspace, target) catch |err| switch (err) {
            error.Busy => error.Busy,
            error.OutOfMemory => error.OutOfMemory,
            else => |io_err| storage.ioFault(io_err),
        };
    }

    /// A new root session that starts as a copy of `source` up to a turn
    /// boundary (D5). The source is never changed, and may be damaged
    /// (`.last_good`, D15).
    pub fn openFork(m: *Manager, options: ForkOptions) OpenError!Session {
        try checkId(options.source);
        try checkText(options.workspace);
        for (options.children) |child| {
            try checkId(child.id);
            try checkText(child.work_id);
        }
        try ready(m);
        const forked = session_mod.openForkWithChildren(&m.env, .{
            .source = options.source,
            .at = options.at,
            .workspace = options.workspace,
            .host = options.host,
        }, options.children) catch |err| return switch (err) {
            error.NotFound, error.Busy, error.ChildSession, error.Corrupt, error.UnsupportedVersion, error.InvalidForkPoint, error.OutOfMemory => |e| e,
            else => |io_err| storage.ioFault(io_err),
        };
        defer m.gpa.free(forked.copies);
        // Each copy is whole on disk; closing it appends `closed`, and the
        // index lists it as its parent's child.
        for (forked.copies) |copy| (Session{ .manager = m, .inner = copy }).release();
        const session: Session = .{ .manager = m, .inner = forked.session };
        session.updateIndex();
        return session;
    }

    /// `source`'s state just past fork point `at`: which children it had
    /// then, and how each one's newest work stood (D97). The caller frees
    /// it with `deinit`.
    pub fn stateAt(m: *Manager, source: []const u8, at: ForkPoint) OpenError!State {
        return m.readAtPoint(State, session_mod.stateAt, source, at);
    }

    /// The seq of the line where fork point `at` of `source` ends now, which
    /// `ForkPoint.line` names: a fork chosen at `.now` keeps that end while
    /// the source grows (D119).
    pub fn forkPointLine(m: *Manager, source: []const u8, at: ForkPoint) OpenError!u64 {
        return m.readAtPoint(u64, session_mod.forkPointLine, source, at);
    }

    /// `read_at`, one of the session module's reads at a fork point, with the
    /// checks and errors every such read shares.
    fn readAtPoint(m: *Manager, comptime T: type, comptime read_at: anytype, source: []const u8, at: ForkPoint) OpenError!T {
        try checkId(source);
        if (!try readyToRead(m)) return error.NotFound;
        return read_at(&m.env, source, at) catch |err| switch (err) {
            error.NotFound, error.Busy, error.ChildSession, error.Corrupt, error.UnsupportedVersion, error.InvalidForkPoint, error.OutOfMemory => |e| e,
            else => |io_err| storage.ioFault(io_err),
        };
    }

    /// The v1 conversion only (D8): a new session under an existing id,
    /// whose batches keep their original times (`Session.appendAt`). Exists
    /// if the id is taken now or was ever deleted.
    pub fn openImport(m: *Manager, options: ImportOptions) OpenError!Session {
        try checkId(options.id);
        try checkText(options.workspace);
        try checkRoleParent(options.role, options.parent);
        try ready(m);
        if (m.env.s.stat(m.env.root, options.id)) |_| return error.Exists else |err| switch (err) {
            error.NotFound => {},
            else => |io_err| return storage.ioFault(io_err),
        }
        const deleted = m.catalog().isDeleted(m.gpa, options.id) catch |err| return switch (err) {
            error.Busy => error.Busy,
            error.OutOfMemory => error.OutOfMemory,
            else => |io_err| storage.ioFault(io_err),
        };
        if (deleted) return error.Exists;
        const inner = try session_mod.openNew(&m.env, .{
            .workspace = options.workspace,
            .host = options.host,
            .role = options.role,
            .parent = options.parent,
            .id = options.id,
            .created_ms = options.created_ms,
            .import = true,
        });
        return .{ .manager = m, .inner = inner, .import = true };
    }

    /// The v1 conversion only (D59, D61): removes the staging an abandoned
    /// import of `id` left in `.tmp/{id}`, so nothing of it stays and the
    /// next import starts clean. A published session, even a child whose
    /// root never landed, is left alone: `tests/tla/session_manager/Catalog.tla` lets no removed
    /// id come back. The caller holds the v1 locks that keep any other
    /// import of `id` away.
    pub fn discardImport(m: *Manager, id: []const u8) DiscardError!void {
        try checkId(id);
        if (!try readyToRead(m)) return;
        try session_mod.discardStaging(&m.env, id);
    }

    // -- by id, without a lock ------------------------------------------------

    /// A page of lines: forward from `.start` or a cursor, or backward from
    /// `.end` or a cursor. The caller frees the page.
    pub fn read(m: *Manager, gpa: std.mem.Allocator, id: []const u8, from: From, direction: Direction, limit: usize) ReadError!Page {
        try checkId(id);
        if (limit == 0) return error.InvalidArgument;
        if (!try readyToRead(m)) return error.NotFound;
        return session_mod.readPage(&m.env, gpa, id, from, direction, limit);
    }

    /// A blob's bytes, checked against its hash. The caller frees them.
    /// A saved session's state, folded without its lock as the catalog
    /// reads it: line 1, the newest snapshot, then the tail (D37). A torn
    /// tail is left as it is, and a child needs no parent to be read.
    pub fn peek(m: *Manager, gpa: std.mem.Allocator, id: []const u8) OpenError!Peeked {
        try checkId(id);
        if (!try readyToRead(m)) return error.NotFound;
        var summary = try session_mod.readSummary(&m.env, id);
        defer summary.deinit(m.gpa);
        var state = try summary.state.clone(gpa);
        errdefer state.deinit(gpa);
        state.created_ms = summary.created_ms;
        state.updated_ms = summary.updated_ms;
        const workspace = try gpa.dupe(u8, summary.identity.workspace);
        errdefer gpa.free(workspace);
        return .{
            .role = summary.identity.role,
            .parent = if (summary.identity.parent) |parent| try gpa.dupe(u8, parent) else null,
            .workspace = workspace,
            .state = state,
        };
    }

    /// The session `host` last worked in, as `openResume` picks it for
    /// `.last_opened` after checking the index against the logs (D104, D107).
    /// The caller frees the id.
    pub fn lastOpened(m: *Manager, gpa: std.mem.Allocator, workspace: []const u8, host: Host) OpenError!?[]u8 {
        try checkText(workspace);
        if (!try readyToRead(m)) return null;
        const id = (try m.resolve(workspace, .{ .last_opened = host })) orelse return null;
        defer m.gpa.free(id);
        return try gpa.dupe(u8, id);
    }

    /// `lastOpened`, from only the newest entries of the index, for a check
    /// that runs at every start: its cost does not grow with saved sessions
    /// (R2.2). A session `host` last worked in long ago is not found, and no
    /// log is read to check an entry (`Catalog.resolveRecent`). The caller
    /// frees the id.
    pub fn lastOpenedRecently(m: *Manager, gpa: std.mem.Allocator, workspace: []const u8, host: Host) OpenError!?[]u8 {
        try checkText(workspace);
        if (!try readyToRead(m)) return null;
        return m.catalog().resolveRecent(gpa, workspace, host) catch |err| switch (err) {
            error.Busy => error.Busy,
            error.OutOfMemory => error.OutOfMemory,
            else => |io_err| storage.ioFault(io_err),
        };
    }

    /// Whether another process has session `id` open for writing. When none
    /// has, this holds its lock for an instant (`session.zig` `isBusy`).
    pub fn isBusy(m: *Manager, id: []const u8) OpenError!bool {
        try checkId(id);
        if (!try readyToRead(m)) return error.NotFound;
        return session_mod.isBusy(&m.env, id);
    }

    /// Whether another process has session `id` open for writing, and its PID
    /// when recorded (`session.zig` `lockStatus`).
    pub fn lockStatus(m: *Manager, id: []const u8) OpenError!LockStatus {
        try checkId(id);
        if (!try readyToRead(m)) return error.NotFound;
        return session_mod.lockStatus(&m.env, id);
    }

    pub fn getBlob(m: *Manager, gpa: std.mem.Allocator, id: []const u8, hash: []const u8) BlobError![]u8 {
        try checkId(id);
        if (!schema.validBlobHash(hash)) return error.InvalidArgument;
        if (!try readyToRead(m)) return error.NotFound;
        return session_mod.readBlob(&m.env, gpa, id, hash);
    }

    /// The path of a durable blob of session `id`, for a tool that opens
    /// files by path, such as a web-fetch download (D49). The file is
    /// read-only; only `getBlob` checks its bytes. The caller frees it.
    pub fn blobPath(m: *Manager, gpa: std.mem.Allocator, id: []const u8, hash: []const u8) BlobError![]u8 {
        try checkId(id);
        if (!schema.validBlobHash(hash)) return error.InvalidArgument;
        if (!try readyToRead(m)) return error.NotFound;
        try session_mod.blobExists(&m.env, id, hash);
        return std.Io.Dir.path.join(gpa, &.{ m.root_path, id, "blobs", hash });
    }

    /// Root sessions, newest first. Missing or stale entries come from the logs (D107).
    pub fn list(m: *Manager, gpa: std.mem.Allocator, filter: Filter, cursor: ?ListCursor, limit: usize) ListError!ListPage {
        if (!try readyToRead(m)) return .{ .arena = .init(gpa), .items = &.{}, .next = null };
        return m.catalog().list(gpa, filter, cursor, @max(limit, 1));
    }

    /// The first page of `list(filter, null, limit)`, without `skip_id`,
    /// plus every later session with the last one's time, read from the
    /// recent file and the index lines appended since, or null when that
    /// file cannot say and the caller must `list` (D124).
    pub fn recentPage(m: *Manager, gpa: std.mem.Allocator, filter: Filter, limit: usize, skip_id: ?[]const u8) ListError!?ListPage {
        if (!try readyToRead(m)) return .{ .arena = .init(gpa), .items = &.{}, .next = null };
        return m.catalog().recentPage(gpa, filter, @max(limit, 1), skip_id);
    }

    /// Deletes a session and the children it owns. Busy if any is open.
    /// Order per session (`tests/tla/session_manager/Catalog.tla`): children first, then the
    /// rename to `.trash`, the index tombstone, and the purge. fx removes
    /// the matching terminal folders (D13).
    pub fn delete(m: *Manager, id: []const u8) DeleteError!void {
        try checkId(id);
        if (!try readyToRead(m)) return error.NotFound;
        return m.deleteDepth(id, 0);
    }

    fn deleteDepth(m: *Manager, id: []const u8, depth: usize) DeleteError!void {
        const children = try session_mod.childrenOf(&m.env, id);
        defer {
            for (children) |c| m.gpa.free(c);
            m.gpa.free(children);
        }
        if (depth < 8) for (children) |child| {
            m.deleteDepth(child, depth + 1) catch |err| switch (err) {
                error.NotFound => {},
                else => return err,
            };
        };
        try session_mod.trashSession(&m.env, id);
        m.catalog().del(id, m.nowMs()) catch m.indexStale(id);
        try session_mod.purgeTrashed(&m.env, id);
    }

    /// Doctor: checks every line and snapshot of one session.
    pub fn verify(m: *Manager, id: []const u8) VerifyError!Verified {
        return m.verifyWith(id, .{});
    }

    /// Doctor: `verify`, with the blob check and the stop `options` choose.
    pub fn verifyWith(m: *Manager, id: []const u8, options: VerifyOptions) VerifyError!Verified {
        try checkId(id);
        if (!try readyToRead(m)) return error.NotFound;
        return session_mod.verifySession(&m.env, id, options) catch |err| switch (err) {
            error.NotFound, error.OutOfMemory => |e| e,
            error.Busy, error.ChildSession, error.Corrupt, error.UnsupportedVersion => error.Io,
            else => |io_err| storage.ioFault(io_err),
        };
    }

    /// Doctor: re-derives the index and sweeps leftovers.
    pub fn rebuild(m: *Manager) RebuildError!Rebuilt {
        try ready(m);
        return m.catalog().rebuild(m.gpa);
    }
};

pub const Session = struct {
    manager: *Manager,
    inner: *session_mod.Session,
    import: bool = false,
    /// The host that resumed the session; null when this handle created it.
    resumed_by: ?Host = null,

    pub fn id(s: Session) []const u8 {
        return s.inner.id();
    }

    /// Appends a batch and returns the seq of its last line. Returns after
    /// the fsync when the batch holds a durable-class event (D3).
    pub fn append(s: Session, events: []const Event) AppendError!u64 {
        if (s.import and s.inner.awaitsPublish()) return error.InvalidArgument;
        return s.appendChecked(events, null);
    }

    /// Returns once every line appended so far is synced (`Session.syncWritten`).
    pub fn syncWritten(s: Session) AppendError!void {
        return s.inner.syncWritten();
    }

    /// Import only, before `publishImport`: appends a batch stamped with its
    /// original time. It stays in memory until the publish (D59).
    pub fn appendAt(s: Session, events: []const Event, ts_ms: u64) AppendError!u64 {
        if (!s.import or !s.inner.awaitsPublish()) return error.InvalidArgument;
        return s.appendChecked(events, ts_ms);
    }

    /// Import only (D59): publishes every batch at once, then lists the
    /// session. A family publishes its children before its root. Until
    /// then nothing of the import is visible.
    pub fn publishImport(s: Session) AppendError!void {
        if (!s.import) return error.InvalidArgument;
        try s.manager.ready();
        try s.inner.publishImport();
        s.updateIndex();
    }

    fn appendChecked(s: Session, events: []const Event, ts_ms: ?u64) AppendError!u64 {
        // Only an import's original batches replay v1's interruptions.
        try checkEvents(s.manager.gpa, events, ts_ms != null);
        // The root opens on the first publish at the latest, and an append
        // that stays held in memory does no disk I/O at all (D2).
        if (!s.inner.staysHeld(events)) try s.manager.ready();
        const result = try s.inner.appendReport(events, ts_ms);
        // A turn's start is written at once, one index line per turn, so `-c`
        // finds the session a host worked in last even when fx dies before
        // the close and another window worked meanwhile (D104, R3.7). Its end
        // is written at once too, so the list's time and turn count are final
        // without waiting for a close that a crash or a closed tab never
        // reaches (D107). A turn whose first message comes after its start
        // writes it once more then, so `-c` holds the message's time (D110).
        if (result.published or result.listing_changed or result.turn_started or result.turn_ended or result.first_message) s.updateIndex();
        return result.last_seq;
    }

    /// The fault every later write reports once a write or sync failed this
    /// session (D40); null while it can still be written.
    pub fn failedCause(s: Session) ?IoFault {
        return s.inner.failedCause();
    }

    /// Stores a large body and returns its hash, once it is durable (D6).
    pub fn putBlob(s: Session, bytes: []const u8) AppendError!BlobHash {
        return s.inner.putBlob(bytes);
    }

    /// Stores a small (`<= max_unsynced_blob_bytes`) body without syncing its
    /// file or folder entry; never replaces an existing blob of the same name.
    pub fn putBlobUnsynced(s: Session, bytes: []const u8) AppendError!BlobHash {
        return s.inner.putBlobUnsynced(bytes);
    }

    /// Stores a body durably and atomically replaces any existing blob of the
    /// same name, skipping deduplication so truncated or corrupt blobs heal.
    pub fn repairBlob(s: Session, bytes: []const u8) AppendError!BlobHash {
        return s.inner.repairBlob(bytes);
    }

    /// As `putBlob`, for the first `len` bytes of an open file outside the
    /// session, copied in chunks (D44). A file shorter than `len` is `Io`.
    pub fn putBlobFile(s: Session, file: std.Io.File, len: u64) AppendError!BlobHash {
        return s.inner.putBlobFile(file, len);
    }

    /// A page of this session's lines through its own open log: the current
    /// session's scrollback, with no open per page. `Manager.read` is for a
    /// session that is not open here. The caller frees the page.
    pub fn read(s: Session, gpa: std.mem.Allocator, from: From, direction: Direction, limit: usize) SessionReadError!Page {
        if (limit == 0) return error.InvalidArgument;
        return s.inner.readPage(gpa, from, direction, limit);
    }

    /// Whether the session's log is on disk now, so a resume finds it.
    pub fn onDisk(s: Session) bool {
        return s.inner.onDisk();
    }

    /// An owned copy of the folded state; free with `State.deinit`.
    pub fn state(s: Session, gpa: std.mem.Allocator) error{OutOfMemory}!State {
        return s.inner.stateCopy(gpa);
    }

    /// Whether the session names any child, and where a read of its report
    /// lines may start (D115).
    pub fn reportsStart(s: Session) ReportsStart {
        return s.inner.reportsStart();
    }

    /// Keeps `from`, a line of this log before which no work the host
    /// started is open and no report is owed, as where a read of the report
    /// lines may start, in a snapshot (D115).
    pub fn keepReportsFrom(s: Session, from: Cursor) AppendError!void {
        return s.inner.keepReportsFrom(from);
    }

    /// Forgets `place`, the kept place a read of the report lines found
    /// starts no line, so the next place kept replaces it (D115).
    pub fn forgetReportsFrom(s: Session, place: Cursor) void {
        s.inner.forgetReportsFrom(place);
    }

    /// The workspace line 1 names: where the session was made (D113). It
    /// never changes, and the handle owns it.
    pub fn createdIn(s: Session) []const u8 {
        return s.inner.identity.workspace;
    }

    /// Whether every turn of the session ran in `workspace`: the session was
    /// made there and never resumed from another folder, which a `set
    /// workspace` line records. A saved path relative to a turn's workspace
    /// then names a file in `workspace`.
    pub fn ranOnlyIn(s: Session, gpa: std.mem.Allocator, workspace: []const u8) error{OutOfMemory}!bool {
        if (!std.mem.eql(u8, s.inner.identity.workspace, workspace)) return false;
        var copy = try s.state(gpa);
        defer copy.deinit(gpa);
        return copy.workspace == null;
    }

    /// Interrupts an open turn, appends `closed`, syncs, updates the index
    /// and releases the lock. Later calls get SessionClosed.
    pub fn close(s: Session) CloseError!void {
        const was_live = s.inner.closeReport() catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            else => |io_err| storage.ioFault(io_err),
        };
        if (was_live) s.updateIndex();
    }

    /// Frees the handle, closing it first if needed. No other thread may
    /// still use it.
    pub fn release(s: Session) void {
        s.close() catch {};
        s.inner.destroy();
    }

    /// Writes the session's entry. When the host using the session worked
    /// in it through this handle, that host gets the session's message time
    /// (D110) as its open time, so `-c` finds the session the host last worked in,
    /// not one it only opened. An import's own lines are no host's work
    /// (D104). The whole entry comes from one read of the session, so it can
    /// never describe a log at one moment with a time from another (D107).
    fn updateIndex(s: Session) void {
        CloseTrace.begin("index_prepare");
        const m = s.manager;
        var arena = std.heap.ArenaAllocator.init(m.gpa);
        defer arena.deinit();
        const snapshot = s.inner.indexSnapshot(arena.allocator()) catch return m.indexStale(s.id());
        var summary = s.indexSummary(arena.allocator(), &snapshot.state) catch return m.indexStale(s.id());
        if (snapshot.worked) summary.opened_ms[@backingInt(s.resumed_by orelse summary.host)] = summary.updated_ms;
        summary.log = snapshot.log;
        m.catalog().put(summary) catch m.indexStale(s.id());
    }

    fn indexSummary(s: Session, arena: std.mem.Allocator, st: *const State) error{OutOfMemory}!Summary {
        const identity = &s.inner.identity;
        const workspace = try session_mod.currentWorkspace(st, identity.workspace, arena);
        const created_ms = if (st.created_ms != 0) st.created_ms else s.manager.nowMs();
        return .{
            .id = identity.id,
            .role = identity.role,
            .host = identity.host,
            .workspace = workspace,
            .origin = identity.workspace,
            .title = st.title,
            .language = st.language,
            .parent = identity.parent,
            .created_ms = created_ms,
            // The newest message's time, else the created time, as a
            // rebuild computes it (D20, D110).
            .updated_ms = if (st.updated_ms != 0) st.updated_ms else created_ms,
            .turns = st.listedTurns(),
        };
    }
};

/// Test builds: how many loads read the lines before a snapshot again for
/// what it lacked (D114).
pub fn testRecounts() u64 {
    return if (builtin.is_test) session_mod.test_recounts.load(.monotonic) else 0;
}

/// Test builds: the disk is full, or has room again: every session log
/// refuses each batch that needs more blocks than it holds, and the open
/// turn's cancel mark still lands in its reserve (D117).
pub fn testDiskFull(full: bool) void {
    if (builtin.is_test) storage.test_disk_full.store(full, .release);
}

/// Whether a session log keeps a reserve for the cancel mark on this system
/// (D117).
pub const reserve_supported = storage.reserve_supported;

/// Test builds: a log whose snapshots read as an older fx wrote them.
pub const testLogWithOlderSnapshots = session_mod.testLogWithOlderSnapshots;

/// Test builds: a log whose newest snapshot another program edited.
pub const testLogWithNewestSnapshotEdited = session_mod.testLogWithNewestSnapshotEdited;

/// Test and driver builds only (`-Dhooks=true`): fault injection, the trace
/// writer and the internals a tracer reads. Empty in the build fx uses. Kept
/// `pub` for the standalone trace driver and crash matrix outside this repo
/// (`tests/tla/session_manager/trace/README.md`).
pub const hooks = if (storage.hooks) struct {
    pub const Fault = storage.Fault;
    pub const flipBit = @import("storage_fault.zig").flipBit;
    pub const Dir = storage.Dir;
    pub const Recorder = diag.Recorder;
    pub const trace = @import("trace.zig");
    pub const session = session_mod;
    pub const log = log_mod;
    pub const schema = @import("schema.zig");
} else struct {};

// ---------------------------------------------------------------------------
// Input checks (pure)

fn checkText(text: []const u8) error{InvalidArgument}!void {
    if (text.len == 0 or text.len > max_text_bytes) return error.InvalidArgument;
    if (!std.unicode.utf8ValidateSlice(text)) return error.InvalidArgument;
}

fn checkId(id: []const u8) error{InvalidArgument}!void {
    if (!schema.validId(id)) return error.InvalidArgument;
}

fn checkRoleParent(role: Role, parent: ?[]const u8) error{InvalidArgument}!void {
    switch (role) {
        .root => if (parent != null) return error.InvalidArgument,
        .child => try checkId(parent orelse return error.InvalidArgument),
    }
}

/// Valid JSON with no surrounding whitespace: a reader gets exactly these
/// bytes back, and a resumed state equals the live one.
fn checkJson(gpa: std.mem.Allocator, raw: []const u8) AppendError!void {
    if (raw.len > max_value_bytes) return error.TooLarge;
    if (raw.len == 0 or schema.isJsonSpace(raw[0]) or schema.isJsonSpace(raw[raw.len - 1])) return error.InvalidArgument;
    if (!(std.json.validate(gpa, raw) catch return error.OutOfMemory)) return error.InvalidArgument;
}

fn checkJsonString(gpa: std.mem.Allocator, raw: []const u8) AppendError!void {
    try checkJson(gpa, raw);
    if (raw.len < 2 or raw[0] != '"') return error.InvalidArgument;
}

/// A JSON string of 1 to 24 bytes, as v1 stores a conversation language
/// (D18); any bytes, so every v1 value converts.
fn checkLanguage(gpa: std.mem.Allocator, raw: []const u8) AppendError!void {
    try checkJsonString(gpa, raw);
    var scanner = std.json.Scanner.initCompleteInput(gpa, raw);
    defer scanner.deinit();
    const token = scanner.nextAlloc(gpa, .alloc_if_needed) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.InvalidArgument,
    };
    defer switch (token) {
        .allocated_string => |s| gpa.free(s),
        else => {},
    };
    const text = switch (token) {
        .string, .allocated_string => |s| s,
        else => return error.InvalidArgument,
    };
    const trailing = scanner.next() catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.InvalidArgument,
    };
    if (trailing != .end_of_document) return error.InvalidArgument;
    if (text.len == 0 or text.len > max_language_bytes) return error.InvalidArgument;
}

test "checkLanguage reports running out of memory, never a bad language" {
    const testing_allocator = @import("testing_allocator.zig");
    try testing_allocator.expectOutOfMemoryNotLost(testing_allocator.no_resize, checkLanguage, .{"\"\\u0065n\""});
}

const max_language_bytes = 24;

/// What a host may send: valid JSON for fx's content, and only the kinds
/// and reasons that belong to hosts. The manager writes the rest itself.
fn checkEvents(gpa: std.mem.Allocator, events: []const Event, import: bool) AppendError!void {
    if (events.len == 0) return error.InvalidArgument;
    for (events) |event| switch (event) {
        .turn_started, .turn_committed, .turn_cancelling => {},
        .item => |piece| {
            if (!schema.validItemType(piece.type)) return error.InvalidArgument;
            try checkJson(gpa, piece.data);
            for (piece.blobs) |hash| if (!schema.validBlobHash(hash)) return error.InvalidArgument;
        },
        .compacted => |data| try checkJson(gpa, data),
        // Crash and close interruptions are the manager's; an import
        // replays whatever v1 recorded.
        .turn_interrupted => |reason| switch (reason) {
            .cancel, .failed => {},
            .closed, .crash => if (!import) return error.InvalidArgument,
        },
        .set => |s| {
            switch (s.key) {
                .title, .workspace, .client_prompt => try checkJsonString(gpa, s.value),
                .language => try checkLanguage(gpa, s.value),
                .prefs, .permissions, .usage, .tool_identities, .moved_files, .compaction_records, .v1_source => try checkJson(gpa, s.value),
            }
            for (s.blobs) |hash| if (!schema.validBlobHash(hash)) return error.InvalidArgument;
        },
        .child_spawned => |c| {
            try checkId(c.child);
            try checkWorkId(c.work_id);
            if (c.data) |data| try checkChildData(gpa, data);
        },
        .child_finished => |c| {
            try checkId(c.child);
            try checkWorkId(c.work_id);
            if (c.outcome == .lost and !import) return error.InvalidArgument;
            if (c.data) |data| try checkChildData(gpa, data);
        },
        .input_accepted => |a| {
            if (a.id == 0 or a.text.len == 0) return error.InvalidArgument;
            if (a.text.len > max_value_bytes) return error.TooLarge;
            if (!std.unicode.utf8ValidateSlice(a.text)) return error.InvalidArgument;
            for (a.blobs) |hash| if (!schema.validBlobHash(hash)) return error.InvalidArgument;
            if (a.images.len > max_accepted_images) return error.TooLarge;
            for (a.images) |img| {
                if (img.id == 0) return error.InvalidArgument;
                if (img.path.len == 0 or img.path.len > max_image_ref_bytes) return error.InvalidArgument;
                if (img.media_type.len == 0 or img.media_type.len > max_image_media_type_bytes) return error.InvalidArgument;
                if (img.snapshot_path.len == 0 or img.snapshot_path.len > max_image_ref_bytes) return error.InvalidArgument;
                if (!std.unicode.utf8ValidateSlice(img.path) or
                    !std.unicode.utf8ValidateSlice(img.media_type) or
                    !std.unicode.utf8ValidateSlice(img.snapshot_path)) return error.InvalidArgument;
                if (!schema.validBlobHash(img.snapshot_sha256)) return error.InvalidArgument;
            }
        },
        .input_delivered, .input_withdrawn => |r| {
            if (r.id == 0) return error.InvalidArgument;
        },
    };
}

const max_accepted_images = 64;
const max_image_ref_bytes = std.Io.Dir.max_path_bytes;
const max_image_media_type_bytes = 128;

/// Folded into every snapshot for each child, so kept small (D22).
fn checkChildData(gpa: std.mem.Allocator, raw: []const u8) AppendError!void {
    if (raw.len > max_child_data_bytes) return error.TooLarge;
    try checkJson(gpa, raw);
}

pub const max_child_data_bytes = 4096;

fn checkWorkId(work_id: []const u8) error{InvalidArgument}!void {
    if (work_id.len == 0 or work_id.len > 255) return error.InvalidArgument;
    if (!std.unicode.utf8ValidateSlice(work_id)) return error.InvalidArgument;
}

test {
    _ = @import("storage.zig");
    _ = @import("schema.zig");
    _ = @import("log.zig");
    _ = @import("fold.zig");
    _ = @import("session.zig");
    _ = @import("catalog.zig");
    _ = @import("recent.zig");
    _ = @import("lock_wait.zig");
    _ = @import("testing_corpus.zig");
    // Fault injection and traces exist only with -Dhooks=true.
    if (storage.hooks) {
        _ = @import("storage_fault.zig");
        _ = @import("trace.zig");
    }
}

const boundary_tests = struct {
    //! The module boundary, checked on every test run: files under `src/` import
    //! only the standard library, the build options, or a sibling in `src/`.
    //! Nothing from fx reaches in, and nothing here reaches out.

    const build_options = @import("build_options");

    const Violation = struct {
        import: []const u8,
    };

    /// Pure: returns the first import in `source` that crosses the boundary.
    fn firstViolation(source: []const u8) ?Violation {
        const marker = "@import(\"";
        var at: usize = 0;
        while (std.mem.findPos(u8, source, at, marker)) |start| {
            const name_start = start + marker.len;
            const name_end = std.mem.findScalarPos(u8, source, name_start, '"') orelse
                return .{ .import = source[name_start..] };
            const name = source[name_start..name_end];
            if (!allowed(name)) return .{ .import = name };
            at = name_end;
        }
        return null;
    }

    fn allowed(name: []const u8) bool {
        const packages = [_][]const u8{ "std", "builtin", "build_options", "testing_permissions" };
        for (packages) |package| {
            if (std.mem.eql(u8, name, package)) return true;
        }
        // A sibling file: `x.zig` with no path separator and no parent reference.
        return std.mem.endsWith(u8, name, ".zig") and
            std.mem.findScalar(u8, name, '/') == null and
            std.mem.findScalar(u8, name, '\\') == null;
    }

    test "boundary scanner accepts std and siblings" {
        try std.testing.expectEqual(@as(?Violation, null), firstViolation(
            \\const std = @import("std");
            \\const log = @import("log.zig");
            \\const options = @import("build_options");
            \\const perms = @import("testing_permissions");
        ));
    }

    test "boundary scanner rejects parent paths and foreign packages" {
        const up = firstViolation("const x = @import(\"../fx/src/main.zig\");").?;
        try std.testing.expectEqualStrings("../fx/src/main.zig", up.import);
        const foreign = firstViolation("const z = @import(\"zero\");").?;
        try std.testing.expectEqualStrings("zero", foreign.import);
        const unterminated = firstViolation("@import(\"std").?;
        try std.testing.expectEqualStrings("std", unterminated.import);
    }

    test "every file under src stays inside the boundary" {
        const io = std.testing.io;
        const gpa = std.testing.allocator;
        var dir = try std.Io.Dir.cwd().openDir(io, build_options.src_dir, .{ .iterate = true });
        defer dir.close(io);
        var it = dir.iterate();
        var files: usize = 0;
        while (try it.next(io)) |entry| {
            if (entry.kind != .file or !std.mem.endsWith(u8, entry.name, ".zig")) continue;
            const source = try dir.readFileAlloc(io, entry.name, gpa, .limited(4 << 20));
            defer gpa.free(source);
            if (firstViolation(source)) |violation| {
                std.debug.print("{s} imports \"{s}\"\n", .{ entry.name, violation.import });
                return error.BoundaryViolation;
            }
            files += 1;
        }
        try std.testing.expect(files >= 2);
    }
};

test {
    _ = boundary_tests;
}

const api_tests = struct {
    //! The API as fx will use it: this file imports only `api.zig`.

    const api = @import("api.zig");

    const testing = std.testing;
    const gpa = testing.allocator;
    const io = testing.io;

    const Recorder = struct {
        kinds: std.ArrayList(api.DiagnosticKind) = .empty,
        mutex: std.Io.Mutex = .init,

        fn sink(r: *Recorder) api.Diagnostics {
            return .{ .context = r, .emit = emit };
        }

        fn emit(context: ?*anyopaque, event: api.Diagnostic) void {
            const r: *Recorder = @ptrCast(@alignCast(context.?));
            r.mutex.lockUncancelable(io);
            defer r.mutex.unlock(io);
            r.kinds.append(gpa, event.kind) catch {};
        }

        fn count(r: *Recorder, kind: api.DiagnosticKind) usize {
            var n: usize = 0;
            for (r.kinds.items) |k| {
                if (k == kind) n += 1;
            }
            return n;
        }
    };

    const Fixture = struct {
        tmp: testing.TmpDir,
        root: []u8,
        recorder: Recorder = .{},
        manager: *api.Manager,

        fn init(f: *Fixture) !void {
            return f.initWith(1 << 20);
        }

        fn initWith(f: *Fixture, index_compact_bytes: u64) !void {
            f.tmp = testing.tmpDir(.{ .iterate = true });
            const base = try f.tmp.dir.realPathFileAlloc(io, ".", gpa);
            defer gpa.free(base);
            f.root = try std.Io.Dir.path.join(gpa, &.{ base, "sessions", "v2" });
            f.recorder = .{};
            f.manager = try api.Manager.init(gpa, io, .{
                .root = f.root,
                .message_types = &test_message_types,
                .continuation_types = &.{"turn_continued"},
                .diagnostics = f.recorder.sink(),
                .lock_wait_ms = 50,
                .index_compact_bytes = index_compact_bytes,
            });
        }

        fn deinit(f: *Fixture) void {
            f.manager.deinit();
            f.recorder.kinds.deinit(gpa);
            gpa.free(f.root);
            f.tmp.cleanup();
        }

        fn dir(f: *Fixture) !std.Io.Dir {
            return std.Io.Dir.cwd().openDir(io, f.root, .{});
        }
    };

    /// fx's message types (`session_adapter.message_item_types`).
    const test_message_types = [_][]const u8{ "user", "assistant", "steering" };
    const piece: api.Event = .{ .item = .{ .type = "assistant", .data = "{\"text\":\"hi\"}" } };

    /// Returns once the wall clock shows a later millisecond than when called.
    fn nextMillisecond() !void {
        const start = std.Io.Timestamp.now(io, .real).toMilliseconds();
        while (std.Io.Timestamp.now(io, .real).toMilliseconds() == start) try io.sleep(.fromMilliseconds(1), .awake);
    }

    fn listIds(m: *api.Manager, filter: api.Filter) ![][]const u8 {
        var page = try m.list(gpa, filter, null, 100);
        defer page.deinit();
        const ids = try gpa.alloc([]const u8, page.items.len);
        for (page.items, ids) |item, *id| id.* = try gpa.dupe(u8, item.id);
        return ids;
    }

    /// Holds that `items` names exactly `expected`, in that order, once each:
    /// a count alone would let a wrong session, or a repeated one, pass.
    fn expectListedExactly(items: anytype, expected: []const []const u8) !void {
        try testing.expectEqual(expected.len, items.len);
        for (expected, 0..) |id, i| try testing.expectEqualStrings(id, items[i].id);
    }

    /// `expectIdSet` for a page's rows rather than a list of ids.
    fn expectListedSet(items: anytype, expected: []const []const u8) !void {
        try testing.expectEqual(expected.len, items.len);
        for (expected) |id| {
            var seen: usize = 0;
            for (items) |item| if (std.mem.eql(u8, item.id, id)) {
                seen += 1;
            };
            try testing.expectEqual(@as(usize, 1), seen);
        }
    }

    /// Holds that `ids` names exactly `expected`, once each, in any order: the
    /// count as well as the membership, so an extra row or a repeated one
    /// fails too.
    fn expectIdSet(ids: []const []const u8, expected: []const []const u8) !void {
        try testing.expectEqual(expected.len, ids.len);
        for (expected) |id| {
            var seen: usize = 0;
            for (ids) |listed| if (std.mem.eql(u8, listed, id)) {
                seen += 1;
            };
            try testing.expectEqual(@as(usize, 1), seen);
        }
    }

    fn freeIds(ids: [][]const u8) void {
        for (ids) |id| gpa.free(id);
        gpa.free(ids);
    }

    test "init touches nothing on disk" {
        var f: Fixture = undefined;
        try f.init();
        defer f.deinit();
        try testing.expectError(error.FileNotFound, f.dir());
        // Held settings and a close before any turn: still nothing, not even the
        // root folder, so fx starting up does no session I/O (D2).
        const s = try f.manager.openNew(.{ .workspace = "/w", .host = .app });
        _ = try s.append(&.{.{ .set = .{ .key = .title, .value = "\"draft\"" } }});
        s.release();
        try testing.expectError(error.FileNotFound, f.dir());
        // The first turn creates the root and publishes the session.
        const t = try f.manager.openNew(.{ .workspace = "/w", .host = .app });
        defer t.release();
        _ = try t.append(&.{ .turn_started, piece, .turn_committed });
        var root = try f.dir();
        root.close(io);
    }

    test "reads before any session create nothing on disk" {
        var f: Fixture = undefined;
        try f.init();
        defer f.deinit();
        // An editor listing sessions on a machine that never saved one.
        var page = try f.manager.list(gpa, .all, null, 10);
        try testing.expectEqual(@as(usize, 0), page.items.len);
        page.deinit();
        try testing.expectError(error.NotFound, f.manager.read(gpa, "AAAAAAAAAAAA", .start, .forward, 10));
        try testing.expectError(error.NotFound, f.manager.getBlob(gpa, "AAAAAAAAAAAA", &@as([64]u8, @splat('0'))));
        try testing.expectError(error.NotFound, f.manager.openResume(.{ .target = .last, .workspace = "/w", .host = .acp }));
        try testing.expectError(error.NotFound, f.manager.verify("AAAAAAAAAAAA"));
        try testing.expectError(error.NotFound, f.manager.delete("AAAAAAAAAAAA"));
        try testing.expectError(error.FileNotFound, f.dir());
        // Once a session is saved, the same calls find it.
        const s = try f.manager.openNew(.{ .workspace = "/w", .host = .acp });
        _ = try s.append(&.{ .turn_started, piece, .turn_committed });
        const id = try gpa.dupe(u8, s.id());
        defer gpa.free(id);
        s.release();
        var listed = try f.manager.list(gpa, .all, null, 10);
        defer listed.deinit();
        try testing.expectEqual(@as(usize, 1), listed.items.len);
        try testing.expectEqualStrings(id, listed.items[0].id);
    }

    test "a read-only session folder fails with AccessDenied, not Io (D29)" {
        const testing_permissions = @import("testing_permissions");
        try testing_permissions.skipIfWritePermissionsBypassed();
        var f: Fixture = undefined;
        try f.init();
        defer f.deinit();
        const s = try f.manager.openNew(.{ .workspace = "/w", .host = .app });
        _ = try s.append(&.{ .turn_started, piece, .turn_committed });
        const id = try gpa.dupe(u8, s.id());
        defer gpa.free(id);
        s.release();
        var root = try f.dir();
        defer root.close(io);
        var folder = try root.openDir(io, id, .{});
        defer folder.close(io);
        try folder.setFilePermissions(io, "log.jsonl", .fromMode(0o400), .{});
        defer folder.setFilePermissions(io, "log.jsonl", .fromMode(0o600), .{}) catch {};
        try testing.expectError(error.AccessDenied, f.manager.openResume(.{ .target = .{ .id = id }, .workspace = "/w", .host = .app }));
    }

    test "a session's whole life through the API" {
        var f: Fixture = undefined;
        try f.init();
        defer f.deinit();
        const m = f.manager;
        const s = try m.openNew(.{ .workspace = "/w", .host = .app });
        _ = try s.append(&.{.{ .set = .{ .key = .title, .value = "\"first\"" } }});
        _ = try s.append(&.{ .turn_started, piece });
        const hash = try s.putBlob("big tool output");
        const refs = [_][]const u8{&hash};
        _ = try s.append(&.{ .{ .item = .{ .type = "tool_result", .data = "{\"tool\":1}", .blobs = &refs } }, .turn_committed });
        const id = try gpa.dupe(u8, s.id());
        defer gpa.free(id);

        // Listed from the first turn on, with its title.
        {
            var page = try m.list(gpa, .{ .workspace = "/w" }, null, 10);
            defer page.deinit();
            try testing.expectEqual(@as(usize, 1), page.items.len);
            try testing.expectEqualStrings(s.id(), page.items[0].id);
            try testing.expectEqualStrings("\"first\"", page.items[0].title.?);
        }
        s.release();
        {
            var page = try m.list(gpa, .all, null, 10);
            defer page.deinit();
            try testing.expectEqual(@as(usize, 1), page.items.len);
            try testing.expectEqualStrings(id, page.items[0].id);
            try testing.expectEqual(@as(u64, 1), page.items[0].turns);
        }

        // Scrollback: newest first.
        var back = try m.read(gpa, id, .end, .backward, 2);
        defer back.deinit();
        try testing.expectEqual(api.Kind.closed, back.entries[0].kind.?);
        try testing.expectEqual(api.Kind.turn_committed, back.entries[1].kind.?);
        const bytes = try m.getBlob(gpa, id, &hash);
        defer gpa.free(bytes);
        try testing.expectEqualStrings("big tool output", bytes);

        // Resume, state, and verify.
        const r = try m.openResume(.{ .target = .{ .id = id }, .workspace = "/w", .host = .ask });
        var state = try r.state(gpa);
        defer state.deinit(gpa);
        try testing.expectEqual(@as(u64, 1), state.committed);
        try testing.expect(state.clean_exit);
        r.release();
        const verified = try m.verify(id);
        try testing.expectEqual(@as(?u64, null), verified.damaged_at);
        try testing.expectEqual(@as(u64, 0), verified.bad_snapshots);
    }

    test "sessions tied on their update time resolve as the list sorts them (D11)" {
        var f: Fixture = undefined;
        try f.init();
        defer f.deinit();
        const m = f.manager;
        // Written in the same millisecond, as a fast machine does.
        for ([_][]const u8{ "1786460757753-tie-f", "1786460757753-tie-c", "1786460757753-tie-e", "1786460757753-tie-a", "1786460757753-tie-d", "1786460757753-tie-b" }) |id| {
            const s = try m.openImport(.{ .id = id, .workspace = "/w", .host = .app, .created_ms = 1000 });
            _ = try s.appendAt(&.{ .turn_started, .turn_committed }, 2000);
            try s.publishImport();
            s.release();
        }
        const ids = try listIds(m, .all);
        defer freeIds(ids);
        try testing.expectEqual(@as(usize, 6), ids.len);
        try testing.expectEqualStrings("1786460757753-tie-a", ids[0]);
        // Paged two at a time, through the tie, the order is the same.
        var cursor: ?ListCursor = null;
        var paged: usize = 0;
        while (true) {
            var page = try m.list(gpa, .all, cursor, 2);
            defer page.deinit();
            for (page.items) |item| {
                try testing.expectEqualStrings(ids[paged], item.id);
                paged += 1;
            }
            cursor = page.next orelse break;
        }
        try testing.expectEqual(ids.len, paged);
        const last = try m.openResume(.{ .target = .last, .workspace = "/w", .host = .ask });
        defer last.release();
        try testing.expectEqualStrings(ids[0], last.id());
    }

    test "-c and --resume last stay distinct (D11)" {
        var f: Fixture = undefined;
        try f.init();
        defer f.deinit();
        const m = f.manager;
        const a = try m.openNew(.{ .workspace = "/w", .host = .app });
        _ = try a.append(&.{ .turn_started, .turn_committed });
        const a_id = try gpa.dupe(u8, a.id());
        defer gpa.free(a_id);
        a.release();
        // b's turn comes a millisecond later at least, so b is the newer one
        // however fast this runs; opening a session moves no time (D104).
        try nextMillisecond();
        const b = try m.openNew(.{ .workspace = "/w", .host = .ask });
        _ = try b.append(&.{ .turn_started, .turn_committed });
        const b_id = try gpa.dupe(u8, b.id());
        defer gpa.free(b_id);
        b.release();
        const other = try m.openNew(.{ .workspace = "/elsewhere", .host = .app });
        _ = try other.append(&.{ .turn_started, .turn_committed });
        other.release();

        // The app opens a; then ask and acp open b.
        (try m.openResume(.{ .target = .{ .id = a_id }, .workspace = "/w", .host = .app })).release();
        (try m.openResume(.{ .target = .{ .id = b_id }, .workspace = "/w", .host = .ask })).release();
        (try m.openResume(.{ .target = .{ .id = b_id }, .workspace = "/w", .host = .acp })).release();

        // b has the newest turn; the app worked only in a. This check runs
        // as `fx ask --resume last`.
        {
            const last = try m.openResume(.{ .target = .last, .workspace = "/w", .host = .ask });
            defer last.release();
            try testing.expectEqualStrings(b_id, last.id());
        }
        {
            const c = try m.openResume(.{ .target = .{ .last_opened = .app }, .workspace = "/w", .host = .app });
            defer c.release();
            try testing.expectEqualStrings(a_id, c.id());
        }
        try testing.expectError(error.NotFound, m.openResume(.{ .target = .{ .last_opened = .sdk }, .workspace = "/w", .host = .sdk }));
        try testing.expectError(error.NotFound, m.openResume(.{ .target = .last, .workspace = "/nowhere", .host = .app }));
    }

    test "opening another host's newer session without a turn leaves -c on the session the app worked in (D104)" {
        var f: Fixture = undefined;
        try f.init();
        defer f.deinit();
        const m = f.manager;
        const app = try m.openNew(.{ .workspace = "/w", .host = .app });
        _ = try app.append(&.{ .turn_started, piece, .turn_committed });
        const app_id = try gpa.dupe(u8, app.id());
        defer gpa.free(app_id);
        app.release();
        try nextMillisecond();
        const ask = try m.openNew(.{ .workspace = "/w", .host = .ask });
        _ = try ask.append(&.{ .turn_started, piece, .turn_committed });
        const ask_id = try gpa.dupe(u8, ask.id());
        defer gpa.free(ask_id);
        ask.release();

        // `fx --resume <ask session>`, quit with no turn.
        (try m.openResume(.{ .target = .{ .id = ask_id }, .workspace = "/w", .host = .app })).release();
        const kept = (try m.lastOpened(gpa, "/w", .app)).?;
        defer gpa.free(kept);
        try testing.expectEqualStrings(app_id, kept);

        // A turn there is work, so -c moves to it.
        {
            const r = try m.openResume(.{ .target = .{ .id = ask_id }, .workspace = "/w", .host = .app });
            defer r.release();
            _ = try r.append(&.{ .turn_started, piece, .turn_committed });
        }
        const moved = (try m.lastOpened(gpa, "/w", .app)).?;
        defer gpa.free(moved);
        try testing.expectEqualStrings(ask_id, moved);
    }

    /// Lines in the index file now.
    fn indexLines(f: *Fixture) !usize {
        var dir = try f.dir();
        defer dir.close(io);
        const bytes = try dir.readFileAlloc(io, "index.jsonl", gpa, .limited(1 << 20));
        defer gpa.free(bytes);
        return std.mem.count(u8, bytes, "\n");
    }

    test "-c follows a later turn in a window that dies before the close, while another window worked in between (D104)" {
        var f: Fixture = undefined;
        try f.init();
        defer f.deinit();
        const m = f.manager;
        // Window A works in its session and stays open.
        const a = try m.openNew(.{ .workspace = "/w", .host = .app });
        _ = try a.append(&.{ .turn_started, piece, .turn_committed });
        const a_id = try gpa.dupe(u8, a.id());
        defer gpa.free(a_id);
        // Window B works in another session and quits.
        try nextMillisecond();
        const b = try m.openNew(.{ .workspace = "/w", .host = .app });
        _ = try b.append(&.{ .turn_started, piece, .turn_committed });
        b.release();
        // Window A starts a second turn and is killed mid-turn.
        try nextMillisecond();
        _ = try a.append(&.{ .turn_started, piece });
        a.inner.abandon();
        const continued = (try m.lastOpened(gpa, "/w", .app)).?;
        defer gpa.free(continued);
        try testing.expectEqualStrings(a_id, continued);
    }

    test "a long turn writes the index at its start and its end, and at nothing else (D104, D107, R3.7)" {
        var f: Fixture = undefined;
        try f.init();
        defer f.deinit();
        const m = f.manager;
        const s = try m.openNew(.{ .workspace = "/w", .host = .app });
        defer s.release();
        _ = try s.append(&.{ .turn_started, piece, .turn_committed });
        for (0..3) |_| {
            const before = try indexLines(&f);
            _ = try s.append(&.{ .turn_started, piece });
            // The 50 items in the turn write nothing: the entry is written
            // when the turn's facts become final, not on every line.
            for (0..50) |_| _ = try s.append(&.{piece});
            _ = try s.append(&.{.turn_committed});
            try testing.expectEqual(before + 2, try indexLines(&f));
        }
    }

    test "an import handle that works after its publish credits its host, though the import itself does not (D104)" {
        var f: Fixture = undefined;
        try f.init();
        defer f.deinit();
        const m = f.manager;
        const id = "1786460757753-worked";
        const s = try m.openImport(.{ .id = id, .workspace = "/w", .host = .app, .created_ms = 1000 });
        defer s.release();
        _ = try s.appendAt(&.{ .turn_started, piece, .turn_committed }, 2000);
        try s.publishImport();
        try testing.expectEqual(@as(?[]u8, null), try m.lastOpened(gpa, "/w", .app));
        _ = try s.append(&.{ .turn_started, piece, .turn_committed });
        const continued = (try m.lastOpened(gpa, "/w", .app)).?;
        defer gpa.free(continued);
        try testing.expectEqualStrings(id, continued);
    }

    test "closing an import with an open turn credits no host, and a host's own close of its turn does (D104)" {
        var f: Fixture = undefined;
        try f.init();
        defer f.deinit();
        const m = f.manager;
        const imported = "1786460757753-open-turn";
        const s = try m.openImport(.{ .id = imported, .workspace = "/w", .host = .app, .created_ms = 1000 });
        _ = try s.appendAt(&.{ .turn_started, piece }, 2000);
        try s.publishImport();
        // The close interrupts the imported turn: the import's line, not
        // the app's work.
        s.release();
        try testing.expectEqual(@as(?[]u8, null), try m.lastOpened(gpa, "/w", .app));
        var peeked = try m.peek(gpa, imported);
        defer peeked.deinit(gpa);
        try testing.expectEqual(@as(?u64, null), peeked.state.open_turn);

        const own = try m.openNew(.{ .workspace = "/w", .host = .app });
        _ = try own.append(&.{ .turn_started, piece });
        const own_id = try gpa.dupe(u8, own.id());
        defer gpa.free(own_id);
        own.release();
        const continued = (try m.lastOpened(gpa, "/w", .app)).?;
        defer gpa.free(continued);
        try testing.expectEqualStrings(own_id, continued);
    }

    test "-c finds a session the app worked in when fx dies before the close (D104)" {
        var f: Fixture = undefined;
        try f.init();
        defer f.deinit();
        const m = f.manager;
        const s = try m.openNew(.{ .workspace = "/w", .host = .ask });
        _ = try s.append(&.{ .turn_started, piece, .turn_committed });
        const id = try gpa.dupe(u8, s.id());
        defer gpa.free(id);
        s.release();

        const r = try m.openResume(.{ .target = .{ .id = id }, .workspace = "/w", .host = .app });
        _ = try r.append(&.{ .turn_started, piece });
        // fx is killed mid-turn: nothing more is written, not even `closed`.
        r.inner.abandon();
        const continued = (try m.lastOpened(gpa, "/w", .app)).?;
        defer gpa.free(continued);
        try testing.expectEqualStrings(id, continued);
    }

    test "a resume from another workspace lists the session there at once, and keeps -c (D42)" {
        var f: Fixture = undefined;
        try f.init();
        defer f.deinit();
        const m = f.manager;
        const s = try m.openNew(.{ .workspace = "/w", .host = .acp });
        _ = try s.append(&.{ .turn_started, .turn_committed });
        const id = try gpa.dupe(u8, s.id());
        defer gpa.free(id);
        s.release();

        // Still open: the index names the new workspace before any close.
        const r = try m.openResume(.{ .target = .{ .id = id }, .workspace = "/x", .host = .app });
        try expectListedIn(m, "/x", id);
        try expectListedIn(m, "/w", null);
        r.release();
        try expectListedIn(m, "/x", id);
        // The host that worked in it finds it in /x. The app's open with no
        // turn is not work, so the app's `-c` finds it only after a turn (D104).
        const acp = try m.openResume(.{ .target = .{ .last_opened = .acp }, .workspace = "/x", .host = .acp });
        try testing.expectEqualStrings(id, acp.id());
        acp.release();
        try testing.expectError(error.NotFound, m.openResume(.{ .target = .{ .last_opened = .app }, .workspace = "/x", .host = .app }));
        {
            const worked = try m.openResume(.{ .target = .{ .id = id }, .workspace = "/x", .host = .app });
            defer worked.release();
            _ = try worked.append(&.{ .turn_started, .turn_committed });
        }
        const c = try m.openResume(.{ .target = .{ .last_opened = .app }, .workspace = "/x", .host = .app });
        try testing.expectEqualStrings(id, c.id());
        c.release();
    }

    /// A root made in /w and resumed from /x, which moves it there. The
    /// caller frees the id.
    fn movedSession(m: *api.Manager) ![]u8 {
        const s = try m.openNew(.{ .workspace = "/w", .host = .app });
        _ = try s.append(&.{ .turn_started, piece, .turn_committed });
        const id = try gpa.dupe(u8, s.id());
        errdefer gpa.free(id);
        s.release();
        (try m.openResume(.{ .target = .{ .id = id }, .workspace = "/x", .host = .app })).release();
        return id;
    }

    /// The newest `put` line of `id` in the index, as it is on disk.
    fn newestPutLine(f: *Fixture, a: std.mem.Allocator, id: []const u8) ![]const u8 {
        var root = try f.dir();
        defer root.close(io);
        const index = try root.readFileAlloc(io, "index.jsonl", a, .limited(1 << 20));
        const start = try a.print("{{\"op\":\"put\",\"id\":\"{s}\",", .{id});
        var newest: ?[]const u8 = null;
        var lines = std.mem.splitScalar(u8, index, '\n');
        while (lines.next()) |line| {
            if (std.mem.startsWith(u8, line, start)) newest = line;
        }
        return newest orelse error.TestUnexpectedResult;
    }

    test "a session resumed from another workspace lists the one it was made in as its origin (D113)" {
        var f: Fixture = undefined;
        try f.init();
        defer f.deinit();
        const m = f.manager;
        const id = try movedSession(m);
        defer gpa.free(id);
        var arena_state = std.heap.ArenaAllocator.init(gpa);
        defer arena_state.deinit();
        const a = arena_state.allocator();

        var listed = try m.list(gpa, .all, null, 10);
        defer listed.deinit();
        try expectListedExactly(listed.items, &.{id});
        try testing.expectEqualStrings("/x", listed.items[0].workspace);
        try testing.expectEqualStrings("/w", listed.items[0].origin.?);
        try testing.expect(std.mem.find(u8, try newestPutLine(&f, a, id), "\"workspace\":\"/x\",\"origin\":\"/w\",") != null);
        // A rebuild reads it from line 1 as well.
        _ = try m.rebuild();
        try testing.expect(std.mem.find(u8, try newestPutLine(&f, a, id), "\"workspace\":\"/x\",\"origin\":\"/w\",") != null);
    }

    test "an entry an older fx wrote without the origin is read again once (D107, D113)" {
        var f: Fixture = undefined;
        try f.init();
        defer f.deinit();
        const m = f.manager;
        const id = try movedSession(m);
        defer gpa.free(id);
        var arena_state = std.heap.ArenaAllocator.init(gpa);
        defer arena_state.deinit();
        const a = arena_state.allocator();

        // Rewrite the entry as an older fx wrote it: the same facts, the
        // stamp of the same log and both current rules, but no origin.
        const entry = (try catalog_mod.decodeRecord(a, try std.mem.concat(a, u8, &.{ try newestPutLine(&f, a, id), "\n" }))).?.put;
        var older: std.ArrayList(u8) = .empty;
        try log_mod.appendFramed(a, &older, try a.print(
            "{{\"op\":\"put\",\"id\":\"{s}\",\"role\":\"root\",\"host\":\"app\",\"workspace\":\"/x\",\"created\":{d},\"updated\":{d},\"turns\":{d},\"opened\":[0,0,0,0,0],\"log\":{d},\"log_mtime\":{d},\"updated_key\":\"message\",\"turns_key\":\"ended\"",
            .{ id, entry.created_ms, entry.updated_ms, entry.turns, entry.log.len, entry.log.mtime_ms },
        ));
        var root = try f.dir();
        defer root.close(io);
        try root.writeFile(io, .{ .sub_path = "index.jsonl", .data = older.items });

        var first = try m.list(gpa, .all, null, 10);
        defer first.deinit();
        try expectListedExactly(first.items, &.{id});
        try testing.expectEqualStrings("/x", first.items[0].workspace);
        try testing.expectEqualStrings("/w", first.items[0].origin.?);
        const repaired = try root.readFileAlloc(io, "index.jsonl", a, .limited(1 << 20));
        try testing.expect(std.mem.find(u8, repaired, "\"workspace\":\"/x\",\"origin\":\"/w\",") != null);

        // Once: the entry now matches its log, so the next list writes nothing.
        var second = try m.list(gpa, .all, null, 10);
        defer second.deinit();
        try testing.expectEqualStrings(repaired, try root.readFileAlloc(io, "index.jsonl", a, .limited(1 << 20)));
    }

    test "an entry without the origin whose log cannot be read again lists no origin, and the listing goes on (D113)" {
        var f: Fixture = undefined;
        try f.init();
        defer f.deinit();
        const m = f.manager;
        const id = try movedSession(m);
        defer gpa.free(id);
        var arena_state = std.heap.ArenaAllocator.init(gpa);
        defer arena_state.deinit();
        const a = arena_state.allocator();

        // The entry as an older fx wrote it, with no origin.
        const entry = (try catalog_mod.decodeRecord(a, try std.mem.concat(a, u8, &.{ try newestPutLine(&f, a, id), "\n" }))).?.put;
        var older: std.ArrayList(u8) = .empty;
        try log_mod.appendFramed(a, &older, try a.print(
            "{{\"op\":\"put\",\"id\":\"{s}\",\"role\":\"root\",\"host\":\"app\",\"workspace\":\"/x\",\"created\":{d},\"updated\":{d},\"turns\":{d},\"opened\":[0,0,0,0,0],\"log\":{d},\"log_mtime\":{d},\"updated_key\":\"message\",\"turns_key\":\"ended\"",
            .{ id, entry.created_ms, entry.updated_ms, entry.turns, entry.log.len, entry.log.mtime_ms },
        ));
        var root = try f.dir();
        defer root.close(io);
        try root.writeFile(io, .{ .sub_path = "index.jsonl", .data = older.items });
        // The log is no file to read, so nothing can prove where the session
        // was made.
        const log_path = try a.print("{s}/log.jsonl", .{id});
        try root.deleteFile(io, log_path);
        try root.createDirPath(io, log_path);

        var listed = try m.list(gpa, .all, null, 10);
        defer listed.deinit();
        try expectListedExactly(listed.items, &.{id});
        try testing.expectEqualStrings("/x", listed.items[0].workspace);
        try testing.expect(listed.items[0].origin == null);
        // The entry stands as it is, so the listing wrote nothing.
        try testing.expectEqualStrings(older.items, try root.readFileAlloc(io, "index.jsonl", a, .limited(1 << 20)));
    }

    test "a session ran only in its workspace until it is resumed from another" {
        var f: Fixture = undefined;
        try f.init();
        defer f.deinit();
        const m = f.manager;
        const s = try m.openNew(.{ .workspace = "/w", .host = .app });
        _ = try s.append(&.{ .turn_started, .turn_committed });
        try testing.expect(try s.ranOnlyIn(gpa, "/w"));
        try testing.expect(!try s.ranOnlyIn(gpa, "/x"));
        const id = try gpa.dupe(u8, s.id());
        defer gpa.free(id);
        s.release();
        const same = try m.openResume(.{ .target = .{ .id = id }, .workspace = "/w", .host = .app });
        try testing.expect(try same.ranOnlyIn(gpa, "/w"));
        same.release();
        // Once resumed from /x, its turns may have run there, even after it
        // comes back to /w.
        const moved = try m.openResume(.{ .target = .{ .id = id }, .workspace = "/x", .host = .app });
        try testing.expect(!try moved.ranOnlyIn(gpa, "/x"));
        try testing.expect(!try moved.ranOnlyIn(gpa, "/w"));
        moved.release();
        const back = try m.openResume(.{ .target = .{ .id = id }, .workspace = "/w", .host = .app });
        try testing.expect(!try back.ranOnlyIn(gpa, "/w"));
        back.release();
    }

    test "a published session is listed and remembered even when the index never took its first write" {
        var f: Fixture = undefined;
        try f.init();
        defer f.deinit();
        const m = f.manager;
        m.env.options.lock_wait_ms = 0;
        try m.ready();
        const s = try m.openNew(.{ .workspace = "/w", .host = .app });
        defer s.release();
        {
            const lock = try holdIndexLockOfTest(m);
            defer releaseIndexLockOfTest(m, lock);
            _ = try s.append(&.{ .turn_started, piece });
            const found = try m.lastOpened(gpa, "/w", .app) orelse return error.MissingSession;
            defer gpa.free(found);
            try testing.expectEqualStrings(s.id(), found);
            try testing.expect(try m.lastOpened(gpa, "/w", .ask) == null);
            try testing.expect(try m.lastOpened(gpa, "/elsewhere", .app) == null);
        }
        const ids = try listIds(m, .all);
        defer freeIds(ids);
        try testing.expectEqual(@as(usize, 1), ids.len);
        try testing.expectEqualStrings(s.id(), ids[0]);
        try testing.expectEqual(@as(usize, 1), try indexLines(&f));
    }

    test "a lost index does not expose children or credit the app for a conversion" {
        var f: Fixture = undefined;
        try f.init();
        defer f.deinit();
        const m = f.manager;
        const id = "1786460757753-import";
        const parent = try m.openImport(.{ .id = id, .workspace = "/w", .host = .app, .created_ms = 1000 });
        defer parent.release();
        _ = try parent.appendAt(&.{ .{ .set = .{ .key = .v1_source, .value = "{}" } }, .turn_started, piece, .turn_committed }, 2000);
        try parent.publishImport();
        const child = try m.openNew(.{ .workspace = "/w", .host = .child, .role = .child, .parent = id });
        defer child.release();
        _ = try child.append(&.{ .turn_started, piece });
        var dir = try f.dir();
        defer dir.close(io);
        try dir.deleteFile(io, "index.jsonl");
        const ids = try listIds(m, .all);
        defer freeIds(ids);
        try expectIdSet(ids, &.{id});
        try testing.expect(try m.lastOpened(gpa, "/w", .app) == null);
        try dir.deleteFile(io, "index.jsonl");
        _ = try m.rebuild();
        try testing.expect(try m.lastOpened(gpa, "/w", .app) == null);
    }

    test "a direct rebuild restores the creating host when the index is missing" {
        var f: Fixture = undefined;
        try f.init();
        defer f.deinit();
        const m = f.manager;
        const s = try m.openNew(.{ .workspace = "/w", .host = .app });
        defer s.release();
        _ = try s.append(&.{ .turn_started, piece, .turn_committed });
        var dir = try f.dir();
        defer dir.close(io);
        try dir.deleteFile(io, "index.jsonl");
        _ = try m.rebuild();
        const found = try m.lastOpened(gpa, "/w", .app) orelse return error.MissingSession;
        defer gpa.free(found);
        try testing.expectEqualStrings(s.id(), found);
        try testing.expect(try m.lastOpened(gpa, "/w", .ask) == null);
    }

    test "listing and rebuilding skip a folder whose name differs from its log id" {
        var f: Fixture = undefined;
        try f.init();
        defer f.deinit();
        const m = f.manager;
        const s = try m.openNew(.{ .workspace = "/w", .host = .app });
        _ = try s.append(&.{ .turn_started, piece, .turn_committed });
        const id = try gpa.dupe(u8, s.id());
        defer gpa.free(id);
        s.release();
        var dir = try f.dir();
        defer dir.close(io);
        try dir.rename(id, dir, "other", io);
        try dir.writeFile(io, .{ .sub_path = "index.jsonl", .data = "" });
        const ids = try listIds(m, .all);
        defer freeIds(ids);
        try testing.expectEqual(@as(usize, 0), ids.len);
        try testing.expectEqual(@as(usize, 0), try indexLines(&f));
        try testing.expectEqual(@as(u64, 0), (try m.rebuild()).sessions);
        try testing.expectEqual(@as(usize, 0), try indexLines(&f));
    }

    test "a fork of a conversion counts as app work after index loss, but the conversion does not" {
        var f: Fixture = undefined;
        try f.init();
        defer f.deinit();
        const m = f.manager;
        const id = "1786460757753-source";
        const source = try m.openImport(.{ .id = id, .workspace = "/w", .host = .app, .created_ms = 1000 });
        defer source.release();
        _ = try source.appendAt(&.{ .turn_started, piece, .turn_committed, .{ .set = .{ .key = .v1_source, .value = "{}" } } }, 2000);
        try source.publishImport();
        _ = try source.append(&.{ .turn_started, piece, .turn_committed });
        const fork = try m.openFork(.{ .source = id, .workspace = "/w", .host = .app, .at = .{ .turn = 2 } });
        defer fork.release();
        var state = try fork.state(gpa);
        defer state.deinit(gpa);
        try testing.expect(state.v1_source != null);
        var dir = try f.dir();
        defer dir.close(io);
        for ([_]bool{ false, true }) |rebuild| {
            try dir.deleteFile(io, "index.jsonl");
            if (rebuild) _ = try m.rebuild();
            const found = try m.lastOpened(gpa, "/w", .app) orelse return error.MissingFork;
            defer gpa.free(found);
            try testing.expectEqualStrings(fork.id(), found);
        }
    }

    test "lastOpened names the app's session from the index, and isBusy sees its writer" {
        var f: Fixture = undefined;
        try f.init();
        defer f.deinit();
        const m = f.manager;
        const s = try m.openNew(.{ .workspace = "/w", .host = .app });
        _ = try s.append(&.{ .turn_started, .turn_committed });
        const id = try gpa.dupe(u8, s.id());
        defer gpa.free(id);
        s.release();

        const found = (try m.lastOpened(gpa, "/w", .app)).?;
        defer gpa.free(found);
        try testing.expectEqualStrings(id, found);
        try testing.expect(try m.lastOpened(gpa, "/elsewhere", .app) == null);
        try testing.expect(try m.lastOpened(gpa, "/w", .sdk) == null);

        try testing.expect(!try m.isBusy(id));
        const open = try m.openResume(.{ .target = .{ .id = id }, .workspace = "/w", .host = .app });
        try testing.expect(try m.isBusy(id));
        open.release();
        try testing.expect(!try m.isBusy(id));
    }

    fn expectListedIn(m: *api.Manager, workspace: []const u8, want: ?[]const u8) !void {
        var page = try m.list(gpa, .{ .workspace = workspace }, null, 10);
        defer page.deinit();
        if (want) |expected| {
            try testing.expectEqual(@as(usize, 1), page.items.len);
            try testing.expectEqualStrings(expected, page.items[0].id);
        } else {
            try testing.expectEqual(@as(usize, 0), page.items.len);
        }
    }

    test "fork, children, delete: listing and ids" {
        var f: Fixture = undefined;
        try f.init();
        defer f.deinit();
        const m = f.manager;
        const p = try m.openNew(.{ .workspace = "/w", .host = .app });
        // Released below, once the listing has been checked; an assertion that
        // fails first must not leak the handle.
        var released = false;
        defer if (!released) p.release();
        _ = try p.append(&.{ .turn_started, piece, .turn_committed });
        const p_id = try gpa.dupe(u8, p.id());
        defer gpa.free(p_id);
        const c = try m.openNew(.{ .workspace = "/w", .host = .child, .role = .child, .parent = p_id });
        _ = try p.append(&.{ .turn_started, .{ .child_spawned = .{ .child = c.id(), .work_id = "w" } } });
        _ = try c.append(&.{ .turn_started, .turn_committed });
        _ = try p.append(&.{ .{ .child_finished = .{ .child = c.id(), .work_id = "w", .outcome = .ok } }, .turn_committed });
        const c_id = try gpa.dupe(u8, c.id());
        defer gpa.free(c_id);
        c.release();

        const fork = try m.openFork(.{ .source = p_id, .at = .{ .turn = 1 }, .workspace = "/w", .host = .app });
        const fork_id = try gpa.dupe(u8, fork.id());
        defer gpa.free(fork_id);
        fork.release();

        // Children are never listed.
        const ids = try listIds(m, .all);
        defer freeIds(ids);
        // The parent and the fork are listed, once each and nothing else, and
        // the child never is. Their order is not fixed here: a fork carries
        // the times of the turns it copied, so it can sort below its source.
        try expectIdSet(ids, &.{ p_id, fork_id });
        for (ids) |id| try testing.expect(!std.mem.eql(u8, id, c_id));

        try testing.expectError(error.Busy, m.delete(p_id));
        p.release();
        released = true;
        try m.delete(p_id);
        try testing.expectError(error.NotFound, m.read(gpa, c_id, .start, .forward, 1));
        const after = try listIds(m, .all);
        defer freeIds(after);
        try testing.expectEqual(@as(usize, 1), after.len);
        try testing.expectEqualStrings(fork_id, after[0]);
        // A deleted id never comes back, not even through an import.
        try testing.expectError(error.Exists, m.openImport(.{ .id = p_id, .workspace = "/w", .host = .app, .created_ms = 1 }));
        try testing.expectError(error.NotFound, m.delete(p_id));
    }

    test "a child opens under the id its parent recorded, until its first turn creates the log (D34)" {
        var f: Fixture = undefined;
        try f.init();
        defer f.deinit();
        const m = f.manager;
        const p = try m.openNew(.{ .workspace = "/w", .host = .app });
        defer p.release();
        const child_id = "1786460757753-child";
        _ = try p.append(&.{ .turn_started, .{ .child_spawned = .{ .child = child_id, .work_id = "w1" } } });

        // The first attempt never starts a turn, as when a crash loses the work:
        // nothing reaches the disk, and the id stays free for the next attempt.
        const lost = try m.openNew(.{ .workspace = "/w", .host = .child, .role = .child, .parent = p.id(), .id = child_id });
        try testing.expectEqualStrings(child_id, lost.id());
        lost.release();
        try testing.expectError(error.NotFound, m.read(gpa, child_id, .start, .forward, 1));

        const c = try m.openNew(.{ .workspace = "/w", .host = .child, .role = .child, .parent = p.id(), .id = child_id });
        _ = try c.append(&.{ .turn_started, piece, .turn_committed });
        c.release();
        var page = try m.read(gpa, child_id, .start, .forward, 1);
        defer page.deinit();
        try testing.expectEqual(api.Kind.session_created, page.entries[0].kind.?);
        // Resuming it needs its parent, as for any child.
        try testing.expectError(error.ChildSession, m.openResume(.{ .target = .{ .id = child_id }, .workspace = "/w", .host = .child }));
        const again = try m.openResume(.{ .target = .{ .id = child_id }, .workspace = "/w", .host = .child, .parent = p.id() });
        again.release();
    }

    test "only a child takes an id, it must be valid, and a taken id never replaces a session (D34)" {
        var f: Fixture = undefined;
        try f.init();
        defer f.deinit();
        const m = f.manager;
        try testing.expectError(error.InvalidArgument, m.openNew(.{ .workspace = "/w", .host = .app, .id = "1786460757753-root" }));
        const p = try m.openNew(.{ .workspace = "/w", .host = .app });
        defer p.release();
        _ = try p.append(&.{ .turn_started, piece, .turn_committed });
        try testing.expectError(error.InvalidArgument, m.openNew(.{ .workspace = "/w", .host = .child, .role = .child, .parent = p.id(), .id = "../escape" }));

        const first = try m.openNew(.{ .workspace = "/w", .host = .child, .role = .child, .parent = p.id(), .id = "1786460757753-taken" });
        _ = try first.append(&.{ .turn_started, piece, .turn_committed });
        first.release();
        var before = try m.read(gpa, "1786460757753-taken", .start, .forward, 100);
        defer before.deinit();

        const second = try m.openNew(.{ .workspace = "/w", .host = .child, .role = .child, .parent = p.id(), .id = "1786460757753-taken" });
        defer second.release();
        try testing.expectError(error.Io, second.append(&.{ .turn_started, piece, .turn_committed }));
        var after = try m.read(gpa, "1786460757753-taken", .start, .forward, 100);
        defer after.deinit();
        try testing.expectEqual(before.entries.len, after.entries.len);
        for (before.entries, after.entries) |b, a| {
            try testing.expectEqual(b.seq, a.seq);
            try testing.expectEqual(b.kind, a.kind);
            try testing.expectEqual(b.ts_ms, a.ts_ms);
        }
    }

    test "peek reads a session without its lock and repairs nothing (D37)" {
        var f: Fixture = undefined;
        try f.init();
        defer f.deinit();
        const m = f.manager;
        // Nothing saved yet: NotFound, and the root is not created.
        try testing.expectError(error.NotFound, m.peek(gpa, "1786460757753-none"));
        try testing.expectError(error.InvalidArgument, m.peek(gpa, "../escape"));

        const p = try m.openNew(.{ .workspace = "/w", .host = .app });
        _ = try p.append(&.{ .turn_started, piece, .turn_committed, .{ .set = .{ .key = .title, .value = "\"T\"" } } });
        const p_id = try gpa.dupe(u8, p.id());
        defer gpa.free(p_id);
        // Open for writing elsewhere: peek still reads it.
        {
            var peeked = try m.peek(gpa, p_id);
            defer peeked.deinit(gpa);
            try testing.expectEqual(api.Role.root, peeked.role);
            try testing.expectEqualStrings("/w", peeked.workspace);
            try testing.expectEqual(@as(u64, 1), peeked.state.last_turn);
            try testing.expectEqualStrings("\"T\"", peeked.state.title.?);
            try testing.expect(peeked.state.created_ms > 0);
        }
        const c = try m.openNew(.{ .workspace = "/w", .host = .child, .role = .child, .parent = p_id, .id = "1786460757753-peek-kid" });
        _ = try p.append(&.{.{ .child_spawned = .{ .child = c.id(), .work_id = "w" } }});
        _ = try c.append(&.{ .turn_started, .turn_committed });
        c.release();
        p.release();

        // A child reads without its parent.
        {
            var peeked = try m.peek(gpa, "1786460757753-peek-kid");
            defer peeked.deinit(gpa);
            try testing.expectEqual(api.Role.child, peeked.role);
            try testing.expectEqualStrings(p_id, peeked.parent.?);
        }

        // A torn tail is read around and left in place.
        var root = try f.dir();
        defer root.close(io);
        const log_path = try std.Io.Dir.path.join(gpa, &.{ p_id, "log.jsonl" });
        defer gpa.free(log_path);
        var torn_len: u64 = 0;
        {
            var log = try root.openFile(io, log_path, .{ .mode = .read_write });
            defer log.close(io);
            try log.writePositionalAll(io, "{\"v\":1,\"seq", try log.length(io));
            torn_len = try log.length(io);
        }
        var peeked = try m.peek(gpa, p_id);
        defer peeked.deinit(gpa);
        try testing.expectEqual(@as(u64, 1), peeked.state.last_turn);
        const after = try root.statFile(io, log_path, .{});
        try testing.expectEqual(torn_len, after.size);
    }

    test "import keeps the v1 id and the original times" {
        var f: Fixture = undefined;
        try f.init();
        defer f.deinit();
        const m = f.manager;
        const s = try m.openImport(.{ .id = "1786460757753-v1", .workspace = "/w", .host = .app, .created_ms = 1000 });
        try testing.expectError(error.InvalidArgument, s.append(&.{.turn_started}));
        _ = try s.appendAt(&.{ .turn_started, piece, .turn_committed }, 2000);
        _ = try s.appendAt(&.{ .turn_started, .{ .turn_interrupted = .crash } }, 3000);
        // Held in memory until the publish (D59): nothing is on disk.
        try testing.expectError(error.NotFound, m.env.s.stat(m.env.root, "1786460757753-v1"));
        try s.publishImport();
        s.release();
        var page = try m.read(gpa, "1786460757753-v1", .start, .forward, 10);
        defer page.deinit();
        try testing.expectEqual(@as(u64, 1000), page.entries[0].ts_ms);
        try testing.expectEqual(@as(u64, 2000), page.entries[1].ts_ms);
        try testing.expectEqual(@as(u64, 3000), page.entries[5].ts_ms);
        try testing.expectError(error.Exists, m.openImport(.{ .id = "1786460757753-v1", .workspace = "/w", .host = .app, .created_ms = 1 }));
        // The list shows the original times, not the time of the conversion (D20).
        var listed = try m.list(gpa, .all, null, 10);
        defer listed.deinit();
        try testing.expectEqual(@as(usize, 1), listed.items.len);
        try testing.expectEqualStrings("1786460757753-v1", listed.items[0].id);
        try testing.expectEqual(@as(u64, 1000), listed.items[0].created_ms);
        // The newest message is the converted turn's, at 2000; the cut-off
        // turn at 3000 said nothing (D110).
        try testing.expectEqual(@as(u64, 2000), listed.items[0].updated_ms);
    }

    test "an import stages its blobs, publishes once, and leaves nothing visible when abandoned (D59)" {
        var f: Fixture = undefined;
        try f.init();
        defer f.deinit();
        const m = f.manager;
        const id = "1786460757753-staged";
        {
            // Abandoned before its publish, as a crash would: nothing visible.
            const s = try m.openImport(.{ .id = id, .workspace = "/w", .host = .app, .created_ms = 1000 });
            _ = try s.putBlob("a side file from the abandoned try");
            _ = try s.appendAt(&.{ .turn_started, piece, .turn_committed }, 2000);
            s.release();
        }
        try testing.expectError(error.NotFound, m.env.s.stat(m.env.root, id));
        {
            const s = try m.openImport(.{ .id = id, .workspace = "/w", .host = .app, .created_ms = 1000 });
            defer s.release();
            const hash = try s.putBlob("a v1 side file");
            const refs = [_][]const u8{&hash};
            _ = try s.appendAt(&.{ .turn_started, piece, .{ .item = .{ .type = "tool_result", .data = "{\"tool\":1}", .blobs = &refs } }, .turn_committed }, 2000);
            // A reference to a blob that was never staged is refused.
            const missing = [_][]const u8{&schema.blobHash("never stored")};
            try testing.expectError(error.InvalidTransition, s.appendAt(&.{ .turn_started, .{ .item = .{ .type = "tool_result", .data = "{}", .blobs = &missing } } }, 3000));
            try testing.expectError(error.NotFound, m.env.s.stat(m.env.root, id));
            try s.publishImport();
            // Published and live: later turns append as usual.
            _ = try s.append(&.{ .turn_started, piece, .turn_committed });
            const body = try m.getBlob(gpa, id, &hash);
            defer gpa.free(body);
            try testing.expectEqualStrings("a v1 side file", body);
        }
        var page = try m.read(gpa, id, .start, .forward, 20);
        defer page.deinit();
        // One header, then the imported turn, then the new one: the
        // abandoned try's lines are nowhere.
        var headers: usize = 0;
        var turns: usize = 0;
        for (page.entries) |entry| if (entry.body) |body| switch (body) {
            .session_created => headers += 1,
            .turn_committed => turns += 1,
            else => {},
        };
        try testing.expectEqual(@as(usize, 1), headers);
        try testing.expectEqual(@as(usize, 2), turns);
        const resumed = try m.openResume(.{ .target = .{ .id = id }, .workspace = "/w", .host = .app });
        defer resumed.release();
    }

    test "discardImport removes an abandoned import's staging and nothing published (D59, D61)" {
        var f: Fixture = undefined;
        try f.init();
        defer f.deinit();
        const m = f.manager;
        // Nothing on disk yet: nothing to do, and the root is not created.
        try m.discardImport("1786460757753-none");
        try testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(io, f.root, .{}));
        try testing.expectError(error.InvalidArgument, m.discardImport("../x"));

        const id = "1786460757753-gone";
        {
            const s = try m.openImport(.{ .id = id, .workspace = "/w", .host = .app, .created_ms = 1000 });
            _ = try s.putBlob("staged before a crash");
            s.release();
        }
        const tmp = try m.env.s.openDir(m.env.root, ".tmp");
        defer m.env.s.closeDir(tmp);
        _ = try m.env.s.stat(tmp, id);
        try m.discardImport(id);
        try testing.expectError(error.NotFound, m.env.s.stat(tmp, id));
        try m.discardImport(id);

        // A published session stays, a child whose root never landed too.
        const child = "1786460757753-orphan";
        {
            const s = try m.openImport(.{ .id = child, .workspace = "/w", .host = .app, .role = .child, .parent = "1786460757753-root", .created_ms = 1000 });
            defer s.release();
            _ = try s.appendAt(&.{ .turn_started, piece, .turn_committed }, 2000);
            try s.publishImport();
        }
        try m.discardImport(child);
        var page = try m.read(gpa, child, .start, .forward, 10);
        defer page.deinit();
        try testing.expect(page.entries.len >= 4);
    }

    test "v1_source is a JSON setting kept by the fold and snapshots (D60)" {
        var f: Fixture = undefined;
        try f.init();
        defer f.deinit();
        const m = f.manager;
        const id = "1786460757753-source";
        const value = "{\"fingerprint\":\"ab\"}";
        {
            const s = try m.openImport(.{ .id = id, .workspace = "/w", .host = .ask, .created_ms = 1000 });
            defer s.release();
            try testing.expectError(error.InvalidArgument, s.appendAt(&.{.{ .set = .{ .key = .v1_source, .value = "not json" } }}, 1500));
            _ = try s.appendAt(&.{ .turn_started, piece, .turn_committed, .{ .set = .{ .key = .v1_source, .value = value } } }, 2000);
            try s.publishImport();
        }
        var peeked = try m.peek(gpa, id);
        defer peeked.deinit(gpa);
        try testing.expectEqualStrings(value, peeked.state.v1_source.?);
        const resumed = try m.openResume(.{ .target = .{ .id = id }, .workspace = "/w", .host = .ask });
        defer resumed.release();
        var st = try resumed.state(gpa);
        defer st.deinit(gpa);
        try testing.expectEqualStrings(value, st.v1_source.?);
    }

    /// `ts` of the newest line in a session's log.
    fn newestTs(m: *api.Manager, id: []const u8) !u64 {
        var page = try m.read(gpa, id, .end, .backward, 1);
        defer page.deinit();
        return page.entries[0].ts_ms;
    }

    test "state carries the created and updated times, and the list agrees (D20)" {
        var f: Fixture = undefined;
        try f.init();
        defer f.deinit();
        const m = f.manager;
        const s = try m.openNew(.{ .workspace = "/w", .host = .app });
        {
            var st = try s.state(gpa);
            defer st.deinit(gpa);
            try testing.expectEqual(@as(u64, 0), st.created_ms);
            try testing.expectEqual(@as(u64, 0), st.updated_ms);
        }
        _ = try s.append(&.{ .turn_started, piece, .turn_committed });
        const id = try gpa.dupe(u8, s.id());
        defer gpa.free(id);
        var first = try s.state(gpa);
        defer first.deinit(gpa);
        try testing.expect(first.created_ms > 0);
        try testing.expectEqual(try newestTs(m, id), first.updated_ms);
        s.release();

        // Resume reads both back from the log; the list shows the same times.
        // The newest line is now `closed`, which is no message (D110).
        const r = try m.openResume(.{ .target = .{ .id = id }, .workspace = "/w", .host = .app });
        var st = try r.state(gpa);
        defer st.deinit(gpa);
        try testing.expectEqual(first.created_ms, st.created_ms);
        try testing.expectEqual(first.updated_ms, st.updated_ms);
        r.release();
        var listed = try m.list(gpa, .all, null, 10);
        defer listed.deinit();
        try testing.expectEqual(@as(usize, 1), listed.items.len);
        try testing.expectEqualStrings(id, listed.items[0].id);
        try testing.expectEqual(first.created_ms, listed.items[0].created_ms);
        try testing.expectEqual(first.updated_ms, listed.items[0].updated_ms);

        // A fork is created now; its copied lines keep older times.
        const fk = try m.openFork(.{ .source = id, .at = .{ .turn = 1 }, .workspace = "/w", .host = .app });
        defer fk.release();
        var forked = try fk.state(gpa);
        defer forked.deinit(gpa);
        try testing.expect(forked.created_ms >= st.updated_ms);
        try testing.expectEqual(forked.created_ms, forked.updated_ms);
    }

    test "a turn's end writes the index at once, and an open handle leaves it right (D107, D110)" {
        var f: Fixture = undefined;
        try f.init();
        defer f.deinit();
        const m = f.manager;
        const s = try m.openNew(.{ .workspace = "/w", .host = .app });
        // The handle stays open until after the check, so no close writes the
        // entry: only the turn's own lines can.
        defer s.release();
        _ = try s.append(&.{.turn_started});
        try nextMillisecond();
        _ = try s.append(&.{piece});
        const said = try newestTs(m, s.id());
        try nextMillisecond();
        _ = try s.append(&.{.turn_committed});
        var listed = try m.list(gpa, .all, null, 10);
        defer listed.deinit();
        try testing.expectEqual(@as(usize, 1), listed.items.len);
        try testing.expectEqualStrings(s.id(), listed.items[0].id);
        try testing.expectEqual(@as(u64, 1), listed.items[0].turns);
        // The time is the answer's, not the turn's end that followed it.
        try testing.expectEqual(said, listed.items[0].updated_ms);
        try testing.expect(try newestTs(m, s.id()) > said);
    }

    test "a cancelled turn writes the index at once, with its count, and moves no time (D107, D110)" {
        var f: Fixture = undefined;
        try f.init();
        defer f.deinit();
        const m = f.manager;
        const s = try m.openNew(.{ .workspace = "/w", .host = .app });
        defer s.release();
        _ = try s.append(&.{.turn_started});
        try nextMillisecond();
        const before = try newestTs(m, s.id());
        _ = try s.append(&.{.{ .turn_interrupted = .cancel }});
        var listed = try m.list(gpa, .all, null, 10);
        defer listed.deinit();
        try testing.expectEqual(@as(usize, 1), listed.items.len);
        try testing.expectEqualStrings(s.id(), listed.items[0].id);
        try testing.expectEqual(@as(u64, 1), listed.items[0].turns);
        // Nothing was said, so the session keeps its created time.
        try testing.expectEqual(listed.items[0].created_ms, listed.items[0].updated_ms);
        try testing.expect(try newestTs(m, s.id()) > before);
    }

    test "a clean close writes the log's own stamp, and the first listing after it writes nothing (D107)" {
        var f: Fixture = undefined;
        try f.init();
        defer f.deinit();
        const m = f.manager;
        const s = try m.openNew(.{ .workspace = "/w", .host = .app });
        _ = try s.append(&.{ .turn_started, piece, .turn_committed });
        const id = try gpa.dupe(u8, s.id());
        defer gpa.free(id);
        const newest = try newestTs(m, id);
        s.release();

        // The entry the close wrote describes the log as the close left it,
        // so it carries a real stamp and not the zeros a closed handle used
        // to answer with.
        var dir = try f.dir();
        defer dir.close(io);
        const before = try dir.readFileAlloc(io, "index.jsonl", gpa, .limited(1 << 20));
        defer gpa.free(before);
        const last_put = std.mem.findLast(u8, before, "{\"op\":\"put\"").?;
        const line = before[last_put..];
        try testing.expect(std.mem.find(u8, line, "\"log\":0,") == null);
        const lines_after_close = std.mem.count(u8, before, "\n");

        // Nothing is owed, so the first listing repairs nothing and writes
        // nothing: a read-only profile lists a clean session (D107).
        var listed = try m.list(gpa, .all, null, 10);
        defer listed.deinit();
        try testing.expectEqual(@as(usize, 1), listed.items.len);
        try testing.expectEqualStrings(id, listed.items[0].id);
        try testing.expectEqual(@as(u64, 1), listed.items[0].turns);
        try testing.expectEqual(newest, listed.items[0].updated_ms);
        try testing.expectEqual(lines_after_close, try indexLines(&f));
    }

    test "an entry pairs one read of the session with the log that read describes (D107)" {
        var f: Fixture = undefined;
        try f.init();
        defer f.deinit();
        const m = f.manager;
        const s = try m.openNew(.{ .workspace = "/w", .host = .app });
        defer s.release();
        _ = try s.append(&.{.turn_started});
        try nextMillisecond();
        _ = try s.append(&.{piece});
        const said = try newestTs(m, s.id());
        try nextMillisecond();
        _ = try s.append(&.{.turn_committed});

        // The state and the stamp a writer builds an entry from are one read,
        // so what it writes describes one moment of the log and no later
        // listing has to guess which (D107).
        var arena = std.heap.ArenaAllocator.init(gpa);
        defer arena.deinit();
        var snapshot = try s.inner.indexSnapshot(arena.allocator());
        defer snapshot.state.deinit(arena.allocator());
        try testing.expectEqual(@as(u64, 1), snapshot.state.committed);
        try testing.expectEqual(said, snapshot.state.updated_ms);
        // The stamp is the log the state came from, so it is real.
        try testing.expect(snapshot.log.len > 0);
    }

    test "turns from two threads keep the entry with the log they describe (D107)" {
        var f: Fixture = undefined;
        try f.init();
        defer f.deinit();
        const m = f.manager;
        const s = try m.openNew(.{ .workspace = "/w", .host = .app });
        defer s.release();
        // Two windows on one session append at once, each write racing the
        // other's index write.
        const Run = struct {
            fn turns(session: Session) void {
                // A failed append shows in the count the test checks after
                // the join, which is what this test is about.
                for (0..20) |_| _ = session.append(&.{ .turn_started, piece, .turn_committed }) catch {};
            }
        };
        var threads: [2]std.Thread = undefined;
        {
            // Joins every started thread, a failed spawn included, before
            // the session they append to is released.
            var started: usize = 0;
            defer for (threads[0..started]) |thread| thread.join();
            for (&threads) |*thread| {
                thread.* = try std.Thread.spawn(.{}, Run.turns, .{s});
                started += 1;
            }
        }

        // The entry is built from one read of the session, so its count and
        // the stamp of the log it names cannot come from two moments and
        // leave a stale entry that no later listing repairs (D107).
        var arena = std.heap.ArenaAllocator.init(gpa);
        defer arena.deinit();
        var snapshot = try s.inner.indexSnapshot(arena.allocator());
        defer snapshot.state.deinit(arena.allocator());
        try testing.expectEqual(@as(u64, 40), snapshot.state.committed);
        const log_path = try std.Io.Dir.path.join(gpa, &.{ "sessions", "v2", s.id(), "log.jsonl" });
        defer gpa.free(log_path);
        const st = try f.tmp.dir.statFile(io, log_path, .{ .follow_symlinks = false });
        try testing.expectEqual(st.size, snapshot.log.len);
        try testing.expectEqual(@as(u64, @intCast(st.mtime.toMilliseconds())), snapshot.log.mtime_ms);

        // Every entry the race wrote is one moment of the log: folding the
        // log's first `log.len` bytes gives exactly its turn count. Two
        // threads may append out of order, and a listing repairs an entry the
        // log has moved past, so only a pair that never existed is wrong
        // (D107).
        const id = try gpa.dupe(u8, s.id());
        defer gpa.free(id);
        var dir = try f.dir();
        defer dir.close(io);
        const index_bytes = try dir.readFileAlloc(io, "index.jsonl", gpa, .limited(1 << 20));
        defer gpa.free(index_bytes);
        var lines: usize = 0;
        var max_turns: u64 = 0;
        // Each record is parsed with its newline, as the fold reads it.
        const log_bytes = try f.tmp.dir.readFileAlloc(io, log_path, gpa, .limited(1 << 20));
        defer gpa.free(log_bytes);
        var at: usize = 0;
        while (std.mem.findScalarPos(u8, index_bytes, at, '\n')) |nl| : (at = nl + 1) {
            const record = (try catalog_mod.decodeRecord(arena.allocator(), index_bytes[at .. nl + 1])) orelse continue;
            const put = switch (record) {
                .put => |summary| summary,
                else => continue,
            };
            if (!std.mem.eql(u8, put.id, id)) continue;
            // Folding the log's first `log.len` bytes must give this entry's
            // own count; a stale count with a newer stamp is the poisoning
            // the single snapshot exists to prevent.
            try testing.expect(put.log.len <= log_bytes.len);
            const committed = std.mem.count(u8, log_bytes[0..put.log.len], "\"kind\":\"turn_committed\"");
            if (committed != put.turns) {
                std.debug.print("entry disagrees with its log: turns={d} log={d} len={d}\n", .{ put.turns, committed, put.log.len });
                return error.TestUnexpectedResult;
            }
            max_turns = @max(max_turns, put.turns);
            lines += 1;
        }
        try testing.expect(lines > 1);
        // The race reached the last turn: some entry holds all forty.
        try testing.expectEqual(@as(u64, 40), max_turns);

        // And the listing agrees with the log, repairing any entry the log
        // has moved past.
        var listed = try m.list(gpa, .all, null, 10);
        defer listed.deinit();
        try testing.expectEqual(@as(usize, 1), listed.items.len);
        try testing.expectEqualStrings(id, listed.items[0].id);
        try testing.expectEqual(@as(u64, 40), listed.items[0].turns);
    }

    /// Holds the index lock from this process, as another fx would, and
    /// answers the file that holds it. Free it with `releaseIndexLockOfTest`.
    fn holdIndexLockOfTest(m: *api.Manager) !storage.File {
        const s = m.env.s;
        const file = s.openFile(m.env.root, "index.lock", .read_write) catch
            try s.createFile(m.env.root, "index.lock");
        errdefer s.closeFile(file);
        if (!try s.tryLock(file)) return error.TestUnexpectedResult;
        return file;
    }

    fn releaseIndexLockOfTest(m: *api.Manager, file: storage.File) void {
        m.env.s.unlock(file);
        m.env.s.closeFile(file);
    }

    test "a listing pays the store's lock wait once, however many entries need a write (D107, R2.3)" {
        const Marks = struct {
            waits: usize = 0,

            fn note(context: *anyopaque, name: []const u8) void {
                const self: *@This() = @ptrCast(@alignCast(context));
                if (std.mem.eql(u8, name, "index_lock_wait")) self.waits += 1;
            }
        };
        var f: Fixture = undefined;
        try f.init();
        defer f.deinit();
        const m = f.manager;

        const first = try m.openNew(.{ .workspace = "/w", .host = .app });
        _ = try first.append(&.{ .turn_started, piece, .turn_committed });
        const kept = try gpa.dupe(u8, first.id());
        defer gpa.free(kept);
        first.release();
        var gone: [3][]u8 = undefined;
        for (&gone) |*id| {
            const other = try m.openNew(.{ .workspace = "/w", .host = .app });
            _ = try other.append(&.{ .turn_started, piece, .turn_committed });
            id.* = try gpa.dupe(u8, other.id());
            other.release();
        }
        defer for (gone) |id| gpa.free(id);

        var dir = try f.dir();
        defer dir.close(io);
        const index_path = "index.jsonl";
        const good = try dir.readFileAlloc(io, index_path, gpa, .limited(1 << 20));
        defer gpa.free(good);
        const damaged = try std.mem.concat(gpa, u8, &.{ good, "{\"op\":\"put\",\"id\":\"unreadable\"}\n" });
        defer gpa.free(damaged);
        try dir.writeFile(io, .{ .sub_path = index_path, .data = damaged });

        const lock = try holdIndexLockOfTest(m);
        var held = true;
        defer if (held) releaseIndexLockOfTest(m, lock);

        var recorder: Recorder = .{};
        defer recorder.kinds.deinit(gpa);
        const wait_ms: u64 = 100;
        const lister = try api.Manager.init(gpa, SlowSleeps.wrap(1), .{
            .root = f.root,
            .lock_wait_ms = wait_ms,
            .diagnostics = recorder.sink(),
        });
        defer lister.deinit();

        // One refusal for the damaged line, then the same listing again with
        // three more sessions whose folders are gone. The pass pays the wait
        // once, so the second costs one lock wait and one budget on the fake
        // monotonic clock, not one wait per entry that wanted a write.
        var marks: Marks = .{};
        const scope = api.CloseTrace.start(.{ .context = &marks, .begin_fn = Marks.note });
        defer scope.end();

        SlowSleeps.restart();
        try expectList(lister, &.{ kept, gone[0], gone[1], gone[2] }, &.{});
        try testing.expectEqual(@as(usize, 1), marks.waits);
        try testing.expectEqual(@as(usize, 1), recorder.count(.index_stale));
        try expectWaitEndsAtBudget(wait_ms, 5);

        for (gone) |id| {
            const path = try std.Io.Dir.path.join(gpa, &.{ "sessions", "v2", id });
            defer gpa.free(path);
            try f.tmp.dir.deleteTree(io, path);
        }
        marks = .{};
        recorder.kinds.clearRetainingCapacity();
        SlowSleeps.restart();
        try expectList(lister, &.{kept}, &.{ gone[0], gone[1], gone[2] });
        releaseIndexLockOfTest(m, lock);
        held = false;

        try testing.expectEqual(@as(usize, 1), marks.waits);
        try testing.expectEqual(@as(usize, 4), recorder.count(.index_stale));
        try expectWaitEndsAtBudget(wait_ms, 5);
    }

    /// Runs one listing and holds it to what it must answer: exactly these
    /// sessions, once each, and none of `gone`.
    fn expectList(m: *api.Manager, expected: []const []const u8, gone: []const []const u8) !void {
        var page = try m.list(gpa, .all, null, 10);
        defer page.deinit();
        try expectListedSet(page.items, expected);
        for (page.items) |item| {
            for (gone) |id| try testing.expect(!std.mem.eql(u8, item.id, id));
        }
    }

    test "a converted session with no turn lists at its created time and stamps no host (D104)" {
        var f: Fixture = undefined;
        try f.init();
        defer f.deinit();
        const m = f.manager;
        const empty = "1786460757753-empty";
        const s = try m.openImport(.{ .id = empty, .workspace = "/w", .host = .app, .created_ms = 2000 });
        _ = try s.appendAt(&.{.{ .set = .{ .key = .title, .value = "\"empty\"" } }}, 3000);
        try s.publishImport();
        var st = try s.state(gpa);
        defer st.deinit(gpa);
        try testing.expectEqual(@as(u64, 2000), st.updated_ms);
        s.release();
        for (0..2) |pass| {
            // The second pass reads the time back from the log alone.
            if (pass == 1) _ = try m.rebuild();
            var listed = try m.list(gpa, .all, null, 10);
            defer listed.deinit();
            try testing.expectEqual(@as(usize, 1), listed.items.len);
            try testing.expectEqualStrings(empty, listed.items[0].id);
            try testing.expectEqual(@as(u64, 2000), listed.items[0].updated_ms);
            try testing.expectEqual(@as(?[]u8, null), try m.lastOpened(gpa, "/w", .app));
        }
    }

    test "a close that interrupts a running turn keeps its message's time, and a fork at turn 0 keeps its created time (D110)" {
        var f: Fixture = undefined;
        try f.init();
        defer f.deinit();
        const m = f.manager;
        const s = try m.openNew(.{ .workspace = "/w", .host = .app });
        _ = try s.append(&.{ .turn_started, piece });
        const id = try gpa.dupe(u8, s.id());
        defer gpa.free(id);
        var running = try s.state(gpa);
        defer running.deinit(gpa);
        try nextMillisecond();
        s.release();
        var listed = try m.list(gpa, .all, null, 10);
        defer listed.deinit();
        // The close interrupts the turn, but it is no message: the session
        // keeps the time of the message that started the turn.
        try testing.expectEqual(@as(usize, 1), listed.items.len);
        try testing.expectEqualStrings(id, listed.items[0].id);
        try testing.expectEqual(running.updated_ms, listed.items[0].updated_ms);
        try testing.expect(try newestTs(m, id) > listed.items[0].updated_ms);

        const fork = try m.openFork(.{ .source = id, .at = .{ .turn = 0 }, .workspace = "/w", .host = .app });
        const fork_id = try gpa.dupe(u8, fork.id());
        defer gpa.free(fork_id);
        var forked = try fork.state(gpa);
        defer forked.deinit(gpa);
        try testing.expectEqual(forked.created_ms, forked.updated_ms);
        fork.release();
        try nextMillisecond();
        (try m.openResume(.{ .target = .{ .id = fork_id }, .workspace = "/w", .host = .app })).release();
        var peeked = try m.peek(gpa, fork_id);
        defer peeked.deinit(gpa);
        try testing.expectEqual(forked.created_ms, peeked.state.updated_ms);
    }

    const user_item: api.Event = .{ .item = .{ .type = "user", .data = "{\"text\":\"fix it\"}" } };
    const steering_item: api.Event = .{ .item = .{ .type = "steering", .data = "{\"text\":\"and the docs\"}" } };
    const tool_call_item: api.Event = .{ .item = .{ .type = "tool_call", .data = "{}" } };
    const tool_result_item: api.Event = .{ .item = .{ .type = "tool_result", .data = "{}" } };
    const recovery_item: api.Event = .{ .item = .{ .type = "recovery", .data = "{}" } };

    /// Holds the listed time of every session in `expected`, in that order,
    /// from the index and then from the logs alone.
    fn expectListedTimes(m: *api.Manager, expected: []const struct { []const u8, u64 }) !void {
        var ids: [4][]const u8 = undefined;
        for (expected, 0..) |want, i| ids[i] = want[0];
        for (0..2) |pass| {
            if (pass == 1) _ = try m.rebuild();
            var listed = try m.list(gpa, .all, null, 10);
            defer listed.deinit();
            try expectListedExactly(listed.items, ids[0..expected.len]);
            for (expected, listed.items) |want, item| try testing.expectEqual(want[1], item.updated_ms);
            for (expected) |want| {
                var peeked = try m.peek(gpa, want[0]);
                defer peeked.deinit(gpa);
                try testing.expectEqual(want[1], peeked.state.updated_ms);
            }
        }
    }

    test "a session's time is its newest message, not its newest line (D110)" {
        var f: Fixture = undefined;
        try f.init();
        defer f.deinit();
        const m = f.manager;
        const worked = "1786460757753-worked";
        const other = "1786460757753-other1";
        {
            const s = try m.openImport(.{ .id = worked, .workspace = "/w", .host = .app, .created_ms = 1000 });
            defer s.release();
            _ = try s.appendAt(&.{ .turn_started, user_item, piece, .turn_committed }, 2000);
            // A turn of tool calls and recovery notes with no message, then
            // a turn started and cancelled before anything was said.
            _ = try s.appendAt(&.{ .turn_started, tool_call_item, tool_result_item, recovery_item, .turn_committed }, 3000);
            _ = try s.appendAt(&.{ .turn_started, .{ .turn_interrupted = .cancel } }, 4000);
            try s.publishImport();
            var st = try s.state(gpa);
            defer st.deinit(gpa);
            try testing.expectEqual(@as(u64, 2000), st.updated_ms);
        }
        {
            const s = try m.openImport(.{ .id = other, .workspace = "/w", .host = .app, .created_ms = 1000 });
            defer s.release();
            _ = try s.appendAt(&.{ .turn_started, user_item, piece, .turn_committed }, 2500);
            try s.publishImport();
        }
        // The newest line of `worked` is at 4000, but its newest message is
        // at 2000, so `other` leads.
        try expectListedTimes(m, &.{ .{ other, 2500 }, .{ worked, 2000 } });

        // Live, a turn of tool calls alone still moves nothing.
        {
            const r = try m.openResume(.{ .target = .{ .id = worked }, .workspace = "/w", .host = .app });
            defer r.release();
            _ = try r.append(&.{ .turn_started, tool_call_item, tool_result_item, .turn_committed });
            var st = try r.state(gpa);
            defer st.deinit(gpa);
            try testing.expectEqual(@as(u64, 2000), st.updated_ms);
        }
        try expectListedTimes(m, &.{ .{ other, 2500 }, .{ worked, 2000 } });

        // An answer is a message: it moves the session to the top. Its time
        // is read before the release, whose `closed` line can come later.
        const answered = blk: {
            const r = try m.openResume(.{ .target = .{ .id = worked }, .workspace = "/w", .host = .app });
            defer r.release();
            _ = try r.append(&.{ .turn_started, piece, .turn_committed });
            break :blk try newestTs(m, worked);
        };
        try testing.expect(answered > 4000);
        try expectListedTimes(m, &.{ .{ worked, answered }, .{ other, 2500 } });
    }

    test "an entry an older fx wrote is repaired by the next list, though its stamp matches (D110)" {
        var f: Fixture = undefined;
        try f.init();
        defer f.deinit();
        const m = f.manager;
        const worked = "1786460757753-older1";
        {
            const s = try m.openImport(.{ .id = worked, .workspace = "/w", .host = .app, .created_ms = 1000 });
            defer s.release();
            _ = try s.appendAt(&.{ .turn_started, user_item, piece, .turn_committed }, 2000);
            _ = try s.appendAt(&.{ .turn_started, tool_call_item, .turn_committed }, 3000);
            try s.publishImport();
        }
        try expectListedTimes(m, &.{.{ worked, 2000 }});

        // Rewrite the entry as an older fx wrote it: the stamp of the same
        // log, the time of its newest activity line, and no rule.
        var arena_state = std.heap.ArenaAllocator.init(gpa);
        defer arena_state.deinit();
        const a = arena_state.allocator();
        var root = try f.dir();
        defer root.close(io);
        const index = try root.readFileAlloc(io, "index.jsonl", a, .limited(1 << 20));
        var stamp: ?session_mod.LogStamp = null;
        var lines = std.mem.splitScalar(u8, index, '\n');
        while (lines.next()) |line| {
            if (line.len == 0) continue;
            const record = (try catalog_mod.decodeRecord(a, try std.mem.concat(a, u8, &.{ line, "\n" }))) orelse continue;
            if (record == .put and std.mem.eql(u8, record.put.id, worked)) stamp = record.put.log;
        }
        const log = stamp.?;
        var older: std.ArrayList(u8) = .empty;
        try log_mod.appendFramed(a, &older, try a.print("{{\"op\":\"put\",\"id\":\"{s}\",\"role\":\"root\",\"host\":\"app\",\"workspace\":\"/w\",\"created\":1000,\"updated\":3000,\"turns\":2,\"opened\":[0,0,0,0,0],\"log\":{d},\"log_mtime\":{d}", .{ worked, log.len, log.mtime_ms }));
        try root.writeFile(io, .{ .sub_path = "index.jsonl", .data = older.items });

        var listed = try m.list(gpa, .all, null, 10);
        defer listed.deinit();
        try expectListedExactly(listed.items, &.{worked});
        try testing.expectEqual(@as(u64, 2000), listed.items[0].updated_ms);
    }

    test "a first turn with no message keeps the created time in the open session too (D20, D110)" {
        var f: Fixture = undefined;
        try f.init();
        defer f.deinit();
        const m = f.manager;
        const s = try m.openNew(.{ .workspace = "/w", .host = .app });
        defer s.release();
        _ = try s.append(&.{.turn_started});
        var st = try s.state(gpa);
        defer st.deinit(gpa);
        try testing.expect(st.created_ms > 0);
        try testing.expectEqual(st.created_ms, st.updated_ms);
        var peeked = try m.peek(gpa, s.id());
        defer peeked.deinit(gpa);
        try testing.expectEqual(st.updated_ms, peeked.state.updated_ms);
    }

    test "a turn whose message comes after its start credits -c with the message's time before the turn ends (D104, D110)" {
        var f: Fixture = undefined;
        try f.init();
        defer f.deinit();
        const m = f.manager;
        const first = "1786460757753-first1";
        const second = "1786460757753-secnd1";
        for ([_][]const u8{ first, second }) |id| {
            const s = try m.openImport(.{ .id = id, .workspace = "/w", .host = .app, .created_ms = 1000 });
            defer s.release();
            _ = try s.appendAt(&.{ .turn_started, user_item, piece, .turn_committed }, 2000);
            try s.publishImport();
        }
        // The app works in the second session, then in the first.
        {
            const r = try m.openResume(.{ .target = .{ .id = second }, .workspace = "/w", .host = .app });
            defer r.release();
            _ = try r.append(&.{ .turn_started, user_item, piece, .turn_committed });
        }
        try nextMillisecond();
        const r = try m.openResume(.{ .target = .{ .id = first }, .workspace = "/w", .host = .app });
        defer r.release();
        // A prompt too large to inline: the turn starts alone, its message
        // follows in its own batch, and fx may die before the turn ends.
        _ = try r.append(&.{.turn_started});
        try nextMillisecond();
        _ = try r.append(&.{user_item});
        const last = (try m.lastOpened(gpa, "/w", .app)).?;
        defer gpa.free(last);
        try testing.expectEqualStrings(first, last);
    }

    test "a whole log with turn lines and no message lists at its created time in every read (D110)" {
        var f: Fixture = undefined;
        try f.init();
        defer f.deinit();
        const m = f.manager;
        const imported = "1786460757753-quiet1";
        {
            const s = try m.openImport(.{ .id = imported, .workspace = "/w", .host = .app, .created_ms = 1000 });
            defer s.release();
            _ = try s.appendAt(&.{ .turn_started, tool_call_item, .turn_committed }, 2000);
            try s.publishImport();
            var st = try s.state(gpa);
            defer st.deinit(gpa);
            try testing.expectEqual(@as(u64, 1000), st.updated_ms);
        }
        const live = try m.openNew(.{ .workspace = "/w", .host = .app });
        _ = try live.append(&.{ .turn_started, tool_call_item });
        try nextMillisecond();
        _ = try live.append(&.{.turn_committed});
        const live_id = try gpa.dupe(u8, live.id());
        defer gpa.free(live_id);
        var live_state = try live.state(gpa);
        defer live_state.deinit(gpa);
        try testing.expectEqual(live_state.created_ms, live_state.updated_ms);
        live.release();
        for (0..2) |pass| {
            if (pass == 1) _ = try m.rebuild();
            for ([_]struct { []const u8, u64 }{ .{ imported, 1000 }, .{ live_id, live_state.created_ms } }) |want| {
                var peeked = try m.peek(gpa, want[0]);
                defer peeked.deinit(gpa);
                try testing.expectEqual(want[1], peeked.state.updated_ms);
                var listed = try m.list(gpa, .all, null, 10);
                defer listed.deinit();
                var found = false;
                for (listed.items) |item| {
                    if (!std.mem.eql(u8, item.id, want[0])) continue;
                    try testing.expect(!found);
                    found = true;
                    try testing.expectEqual(want[1], item.updated_ms);
                }
                try testing.expect(found);
            }
        }
    }

    test "a manager that names no message types reads every session at its created time (D110)" {
        var f: Fixture = undefined;
        try f.init();
        defer f.deinit();
        const id = "1786460757753-said11";
        {
            const s = try f.manager.openImport(.{ .id = id, .workspace = "/w", .host = .app, .created_ms = 1000 });
            defer s.release();
            _ = try s.appendAt(&.{ .turn_started, user_item, piece, .turn_committed }, 2000);
            try s.publishImport();
        }
        const blind = try api.Manager.init(gpa, io, .{ .root = f.root });
        defer blind.deinit();
        var peeked = try blind.peek(gpa, id);
        defer peeked.deinit(gpa);
        try testing.expectEqual(@as(u64, 1000), peeked.state.updated_ms);
    }

    test "a turn started in the batch that ends the last one still credits -c at its first message (D104, D110)" {
        var f: Fixture = undefined;
        try f.init();
        defer f.deinit();
        const m = f.manager;
        const a = try m.openNew(.{ .workspace = "/w", .host = .app });
        defer a.release();
        _ = try a.append(&.{ .turn_started, user_item });
        // One batch ends that turn with its answer and starts the next one.
        _ = try a.append(&.{ piece, .turn_committed, .turn_started });
        try nextMillisecond();
        // The app works in another session meanwhile.
        {
            const b = try m.openNew(.{ .workspace = "/w", .host = .app });
            defer b.release();
            _ = try b.append(&.{ .turn_started, user_item, piece, .turn_committed });
        }
        try nextMillisecond();
        // The second turn's first message, and fx may die before its end.
        _ = try a.append(&.{user_item});
        const last = (try m.lastOpened(gpa, "/w", .app)) orelse return error.TestUnexpectedResult;
        defer gpa.free(last);
        try testing.expectEqualStrings(a.id(), last);
    }

    test "an import's open turn credits -c when the host's message comes after the publish (D104, D110)" {
        var f: Fixture = undefined;
        try f.init();
        defer f.deinit();
        const m = f.manager;
        const id = "1786460757753-openi1";
        const s = try m.openImport(.{ .id = id, .workspace = "/w", .host = .app, .created_ms = 1000 });
        defer s.release();
        _ = try s.appendAt(&.{ .turn_started, user_item }, 2000);
        try s.publishImport();
        // The import credits no host; the host's answer in that turn does.
        try testing.expectEqual(@as(?[]u8, null), try m.lastOpened(gpa, "/w", .app));
        _ = try s.append(&.{piece});
        const last = (try m.lastOpened(gpa, "/w", .app)) orelse return error.TestUnexpectedResult;
        defer gpa.free(last);
        try testing.expectEqualStrings(id, last);
    }

    test "a turn a crash cut off counts once, whether fx sends it again or the person moves on (D111)" {
        var f: Fixture = undefined;
        try f.init();
        defer f.deinit();
        const m = f.manager;
        const continued: api.Event = .{ .item = .{ .type = "turn_continued", .data = "{\"crashes\":1}" } };
        var ids: [2][]u8 = undefined;
        for (&ids, 0..) |*id, case| {
            const s = try m.openNew(.{ .workspace = "/w", .host = .app });
            _ = try s.append(&.{ .turn_started, user_item, piece, .turn_committed });
            id.* = try gpa.dupe(u8, s.id());
            // fx is killed in the second turn.
            _ = try s.append(&.{ .turn_started, user_item });
            s.inner.abandon();
            const r = try m.openResume(.{ .target = .{ .id = id.* }, .workspace = "/w", .host = .app });
            defer r.release();
            // The open ends the cut-off turn: two turns ended.
            var repaired = try r.state(gpa);
            defer repaired.deinit(gpa);
            try testing.expectEqual(@as(u64, 2), repaired.listedTurns());
            if (case == 0) {
                // fx sends the cut-off turn again: the same turn, not a third.
                _ = try r.append(&.{ .turn_started, continued, piece, .turn_committed });
            } else {
                // The person sends a new message instead: a third turn.
                _ = try r.append(&.{ .turn_started, user_item, piece, .turn_committed });
            }
        }
        defer for (ids) |id| gpa.free(id);
        for (0..3) |pass| {
            // Then from the logs alone, and after an open with no turn.
            if (pass == 1) _ = try m.rebuild();
            if (pass == 2) (try m.openResume(.{ .target = .{ .id = ids[0] }, .workspace = "/w", .host = .app })).release();
            var listed = try m.list(gpa, .all, null, 10);
            defer listed.deinit();
            try expectListedSet(listed.items, &.{ ids[0], ids[1] });
            for (listed.items) |item| {
                const want: u64 = if (std.mem.eql(u8, item.id, ids[0])) 2 else 3;
                try testing.expectEqual(want, item.turns);
                var peeked = try m.peek(gpa, item.id);
                defer peeked.deinit(gpa);
                try testing.expectEqual(want, peeked.state.listedTurns());
            }
        }
    }

    test "a steering note is a message, and so is a person's message alone (D110)" {
        var f: Fixture = undefined;
        try f.init();
        defer f.deinit();
        const m = f.manager;
        const steered = "1786460757753-steer1";
        const asked = "1786460757753-asked1";
        {
            const s = try m.openImport(.{ .id = steered, .workspace = "/w", .host = .app, .created_ms = 1000 });
            defer s.release();
            _ = try s.appendAt(&.{ .turn_started, user_item }, 2000);
            _ = try s.appendAt(&.{ tool_call_item, steering_item }, 3000);
            _ = try s.appendAt(&.{ tool_result_item, .turn_committed }, 4000);
            try s.publishImport();
        }
        {
            // A turn the person started and that never got an answer.
            const s = try m.openImport(.{ .id = asked, .workspace = "/w", .host = .app, .created_ms = 1000 });
            defer s.release();
            _ = try s.appendAt(&.{ .turn_started, user_item }, 2500);
            _ = try s.appendAt(&.{ tool_call_item, .{ .turn_interrupted = .failed } }, 5000);
            try s.publishImport();
        }
        try expectListedTimes(m, &.{ .{ steered, 3000 }, .{ asked, 2500 } });
    }

    test "opening a session and leaving it without a turn keeps its time, its place in the list, and -c (D104)" {
        var f: Fixture = undefined;
        try f.init();
        defer f.deinit();
        const m = f.manager;
        // Two sessions the app worked in long ago; the import keeps their times.
        const older = "1786460757753-older";
        const newer = "1786460757753-newer";
        for ([_]struct { []const u8, u64 }{ .{ older, 2000 }, .{ newer, 5000 } }) |saved| {
            const s = try m.openImport(.{ .id = saved[0], .workspace = "/w", .host = .app, .created_ms = saved[1] - 500 });
            _ = try s.appendAt(&.{ .turn_started, piece, .turn_committed }, saved[1]);
            try s.publishImport();
            s.release();
        }

        // The app opens the newer one, then the older one, and leaves each.
        (try m.openResume(.{ .target = .{ .id = newer }, .workspace = "/w", .host = .app })).release();
        (try m.openResume(.{ .target = .{ .id = older }, .workspace = "/w", .host = .app })).release();
        for (0..2) |pass| {
            // The second pass reads the times back from the logs alone.
            if (pass == 1) _ = try m.rebuild();
            var listed = try m.list(gpa, .all, null, 10);
            defer listed.deinit();
            try expectListedExactly(listed.items, &.{ newer, older });
            try testing.expectEqual(@as(u64, 5000), listed.items[0].updated_ms);
            try testing.expectEqual(@as(u64, 2000), listed.items[1].updated_ms);
        }
        // Neither the import nor an open with no turn is the app's work.
        try testing.expectEqual(@as(?[]u8, null), try m.lastOpened(gpa, "/w", .app));

        // A turn in the older one is new activity: it leads the list and -c.
        {
            const r = try m.openResume(.{ .target = .{ .id = older }, .workspace = "/w", .host = .app });
            defer r.release();
            _ = try r.append(&.{ .turn_started, piece, .turn_committed });
        }
        var listed = try m.list(gpa, .all, null, 10);
        defer listed.deinit();
        try expectListedExactly(listed.items, &.{ older, newer });
        try testing.expect(listed.items[0].updated_ms > 5000);
        const after_turn = (try m.lastOpened(gpa, "/w", .app)).?;
        defer gpa.free(after_turn);
        try testing.expectEqualStrings(older, after_turn);
    }

    test "hosts end turns as cancel or failed; closed and crash stay the manager's (D21)" {
        var f: Fixture = undefined;
        try f.init();
        defer f.deinit();
        const s = try f.manager.openNew(.{ .workspace = "/w", .host = .app });
        defer s.release();
        _ = try s.append(&.{.turn_started});
        try testing.expectError(error.InvalidArgument, s.append(&.{.{ .turn_interrupted = .closed }}));
        try testing.expectError(error.InvalidArgument, s.append(&.{.{ .turn_interrupted = .crash }}));
        _ = try s.append(&.{.{ .turn_interrupted = .failed }});
        var st = try s.state(gpa);
        defer st.deinit(gpa);
        try testing.expectEqual(api.Reason.failed, st.last_interrupted.?.reason);
    }

    test "child data is small, exact, and never lost; outcomes include cancelled (D22)" {
        var f: Fixture = undefined;
        try f.init();
        defer f.deinit();
        const m = f.manager;
        const p = try m.openNew(.{ .workspace = "/w", .host = .app });
        defer p.release();
        _ = try p.append(&.{.turn_started});
        const c = try m.openNew(.{ .workspace = "/w", .host = .child, .role = .child, .parent = p.id() });
        defer c.release();

        const big = try gpa.alloc(u8, api.max_child_data_bytes + 1);
        defer gpa.free(big);
        @memset(big, 'a');
        big[0] = '"';
        big[big.len - 1] = '"';
        try testing.expectError(error.TooLarge, p.append(&.{.{ .child_spawned = .{ .child = c.id(), .work_id = "w1", .data = big } }}));
        try testing.expectError(error.InvalidArgument, p.append(&.{.{ .child_spawned = .{ .child = c.id(), .work_id = "w1", .data = " {}" } }}));
        const data = "{\"name\": \"reviewer\", \"agent\": \"general\"}";
        _ = try p.append(&.{.{ .child_spawned = .{ .child = c.id(), .work_id = "w1", .data = data } }});
        try testing.expectError(error.InvalidArgument, p.append(&.{.{ .child_finished = .{ .child = c.id(), .work_id = "w1", .outcome = .lost } }}));
        try testing.expectError(error.InvalidTransition, p.append(&.{.{ .child_spawned = .{ .child = c.id(), .work_id = "w2" } }}));
        _ = try p.append(&.{.{ .child_finished = .{ .child = c.id(), .work_id = "w1", .outcome = .cancelled } }});

        var st = try p.state(gpa);
        defer st.deinit(gpa);
        try testing.expectEqual(@as(usize, 1), st.children.items.len);
        const child: api.Child = st.children.items[0];
        try testing.expectEqualStrings(c.id(), child.id);
        try testing.expectEqualStrings(data, child.spawn_data.?);
        try testing.expectEqual(@as(?api.Outcome, .cancelled), child.outcome);
        try testing.expect(!child.open);
    }

    test "raw values with surrounding whitespace are refused, so readers get the exact bytes" {
        var f: Fixture = undefined;
        try f.init();
        defer f.deinit();
        const s = try f.manager.openNew(.{ .workspace = "/w", .host = .app });
        defer s.release();
        try testing.expectError(error.InvalidArgument, s.append(&.{.{ .set = .{ .key = .prefs, .value = "{} " } }}));
        try testing.expectError(error.InvalidArgument, s.append(&.{.{ .set = .{ .key = .title, .value = " \"t\"" } }}));
        _ = try s.append(&.{ .turn_started, .{ .set = .{ .key = .usage, .value = "null" } } });
        try testing.expectError(error.InvalidArgument, s.append(&.{.{ .item = .{ .type = "user", .data = "\n{}" } }}));
    }

    test "a state too large for one snapshot is skipped and reported; the append and resume stand" {
        var f: Fixture = undefined;
        try f.init();
        defer f.deinit();
        const m = f.manager;
        // Two settings of 3 MiB each fit one line apiece, but not one snapshot.
        const big = try gpa.alloc(u8, 3 << 20);
        defer gpa.free(big);
        @memset(big, 'a');
        big[0] = '"';
        big[big.len - 1] = '"';
        const s = try m.openNew(.{ .workspace = "/w", .host = .app });
        _ = try s.append(&.{ .turn_started, .{ .set = .{ .key = .prefs, .value = big } } });
        _ = try s.append(&.{.{ .set = .{ .key = .usage, .value = big } }});
        _ = try s.append(&.{ .{ .compacted = "{}" }, .turn_committed });
        try testing.expect(f.recorder.count(.snapshot_skipped) >= 1);
        const id = try gpa.dupe(u8, s.id());
        defer gpa.free(id);
        s.release();

        const r = try m.openResume(.{ .target = .{ .id = id }, .workspace = "/w", .host = .app });
        defer r.release();
        var st = try r.state(gpa);
        defer st.deinit(gpa);
        try testing.expectEqual(@as(u64, 1), st.committed);
        try testing.expectEqualStrings(big, st.prefs.?);
        try testing.expectEqualStrings(big, st.usage.?);
        const verified = try m.verify(id);
        try testing.expectEqual(@as(?u64, null), verified.damaged_at);
        try testing.expectEqual(@as(u64, 0), verified.bad_snapshots);
    }

    test "list self-heals a missing folder and rebuild restores the index, each reported once" {
        var f: Fixture = undefined;
        try f.init();
        defer f.deinit();
        const m = f.manager;
        var ids: [3][]u8 = undefined;
        for (&ids) |*id| {
            const s = try m.openNew(.{ .workspace = "/w", .host = .app });
            _ = try s.append(&.{ .turn_started, .turn_committed });
            id.* = try gpa.dupe(u8, s.id());
            s.release();
        }
        defer for (ids) |id| gpa.free(id);
        var root = try f.dir();
        defer root.close(io);

        // A folder vanishes behind the manager's back.
        try root.deleteTree(io, ids[0]);
        const healed = try listIds(m, .all);
        defer freeIds(healed);
        try testing.expectEqual(@as(usize, 2), healed.len);
        try testing.expectEqual(@as(usize, 1), f.recorder.count(.index_healed));
        const again = try listIds(m, .all);
        defer freeIds(again);
        try testing.expectEqual(@as(usize, 1), f.recorder.count(.index_healed));

        // The index is lost, and a leftover sits in .trash.
        try root.deleteFile(io, "index.jsonl");
        try root.createDirPath(io, ".trash/leftover");
        const recovered = try listIds(m, .all);
        defer freeIds(recovered);
        try testing.expectEqual(healed.len, recovered.len);
        for (healed, recovered) |expected, actual| try testing.expectEqualStrings(expected, actual);
        try root.deleteFile(io, "index.jsonl");
        const rebuilt = try m.rebuild();
        try testing.expectEqual(@as(u64, 2), rebuilt.sessions);
        try testing.expectEqual(@as(u64, 1), rebuilt.swept);
        try testing.expectEqual(@as(usize, 1), f.recorder.count(.rebuild_swept));
        const restored = try listIds(m, .all);
        defer freeIds(restored);
        try testing.expectEqual(@as(usize, 2), restored.len);
    }

    test "a torn index tail is cut before the next record, and a big index compacts" {
        var f: Fixture = undefined;
        try f.initWith(4096);
        defer f.deinit();
        const m = f.manager;
        const s = try m.openNew(.{ .workspace = "/w", .host = .app });
        _ = try s.append(&.{ .turn_started, .turn_committed });
        const id = try gpa.dupe(u8, s.id());
        defer gpa.free(id);
        s.release();
        var root = try f.dir();
        defer root.close(io);
        {
            var index = try root.openFile(io, "index.jsonl", .{ .mode = .read_write });
            defer index.close(io);
            const len = try index.length(io);
            try index.writePositionalAll(io, "{\"op\":\"put\",\"id\":\"tor", len);
        }
        for (0..40) |_| (try m.openResume(.{ .target = .{ .id = id }, .workspace = "/w", .host = .app })).release();
        const ids = try listIds(m, .all);
        defer freeIds(ids);
        try testing.expectEqual(@as(usize, 1), ids.len);
        try testing.expectEqual(@as(usize, 0), f.recorder.count(.index_healed));
        const st = try root.statFile(io, "index.jsonl", .{});
        try testing.expect(st.size < 4096);
    }

    test "an index past its compaction size is rewritten once half its lines are stale, not on every append" {
        var f: Fixture = undefined;
        try f.initWith(4096);
        defer f.deinit();
        const m = f.manager;
        var first: ?[]u8 = null;
        defer if (first) |id| gpa.free(id);
        // Live lines alone are past 4096 bytes.
        for (0..30) |_| {
            const s = try m.openNew(.{ .workspace = "/w", .host = .app });
            _ = try s.append(&.{ .turn_started, .turn_committed });
            if (first == null) first = try gpa.dupe(u8, s.id());
            s.release();
        }
        var root = try f.dir();
        defer root.close(io);
        var before = try root.statFile(io, "index.jsonl", .{});
        var rewrites: usize = 0;
        var rewritten_size: u64 = std.math.maxInt(u64);
        // Once rewritten, the index stays within twice what the rewrite
        // left, plus the two lines a resume and its close append.
        var largest_since: u64 = 0;
        // Two appends each: the resume's and the close's.
        for (0..60) |_| {
            (try m.openResume(.{ .target = .{ .id = first.? }, .workspace = "/w", .host = .app })).release();
            const st = try root.statFile(io, "index.jsonl", .{});
            if (st.inode != before.inode) {
                rewrites += 1;
                rewritten_size = @min(rewritten_size, st.size);
            } else if (rewrites > 0) largest_since = @max(largest_since, st.size);
            before = st;
        }
        try testing.expect(rewrites >= 1 and rewrites <= 8);
        try testing.expect(largest_since <= 2 * rewritten_size + 1024);
        const ids = try listIds(m, .all);
        defer freeIds(ids);
        try testing.expectEqual(@as(usize, 30), ids.len);
    }

    test "inputs are checked at the boundary" {
        var f: Fixture = undefined;
        try f.init();
        defer f.deinit();
        const m = f.manager;
        try testing.expectError(error.InvalidArgument, m.openNew(.{ .workspace = "", .host = .app }));
        try testing.expectError(error.InvalidArgument, m.openNew(.{ .workspace = "/w", .host = .child, .role = .child }));
        try testing.expectError(error.InvalidArgument, m.openResume(.{ .target = .{ .id = "../etc" }, .workspace = "/w", .host = .app }));
        const s = try m.openNew(.{ .workspace = "/w", .host = .app });
        defer s.release();
        _ = try s.append(&.{.turn_started});
        try testing.expectError(error.InvalidArgument, s.append(&.{.{ .item = .{ .type = "assistant", .data = "{not json" } }}));
        for ([_][]const u8{ "", "Steering", "tool-call", &@as([33]u8, @splat('x')) }) |bad_type| {
            try testing.expectError(error.InvalidArgument, s.append(&.{.{ .item = .{ .type = bad_type, .data = "{}" } }}));
        }
        try testing.expectError(error.InvalidArgument, s.append(&.{.{ .set = .{ .key = .title, .value = "42" } }}));
        try testing.expectError(error.InvalidArgument, s.append(&.{.{ .turn_interrupted = .crash }}));
        try testing.expectError(error.InvalidArgument, s.append(&.{}));
        try testing.expectError(error.InvalidArgument, m.getBlob(gpa, s.id(), "nothex"));
        // Nothing was written by any refused call.
        var page = try m.read(gpa, s.id(), .start, .forward, 10);
        defer page.deinit();
        try testing.expectEqual(@as(usize, 2), page.entries.len);
    }

    test "item types: stored on the line, returned by read, never interpreted" {
        var f: Fixture = undefined;
        try f.init();
        defer f.deinit();
        const m = f.manager;
        const s = try m.openNew(.{ .workspace = "/w", .host = .app });
        const id = try gpa.dupe(u8, s.id());
        defer gpa.free(id);
        const types = [_][]const u8{ "user", "assistant", "tool_call", "tool_result", "steering", "a_name_fx_adds_later" };
        _ = try s.append(&.{.turn_started});
        for (types) |t| _ = try s.append(&.{.{ .item = .{ .type = t, .data = "{}" } }});
        _ = try s.append(&.{.turn_committed});
        s.release();

        // `read` gives every type back, in order.
        var page = try m.read(gpa, id, .start, .forward, 100);
        defer page.deinit();
        var seen: usize = 0;
        for (page.entries) |entry| {
            const body = entry.body orelse continue;
            if (body != .item) continue;
            try testing.expectEqualStrings(types[seen], body.item.type);
            seen += 1;
        }
        try testing.expectEqual(types.len, seen);

        // On disk the type is a plain field, so `grep` and `jq` find a steer.
        var dir = try f.dir();
        defer dir.close(io);
        var path: [300]u8 = undefined;
        const bytes = try dir.readFileAlloc(io, try std.mem.print(&path, "{s}/log.jsonl", .{id}), gpa, .limited(1 << 20));
        defer gpa.free(bytes);
        try testing.expectEqual(@as(usize, 1), std.mem.count(u8, bytes, "\"kind\":\"item\",\"turn\":1,\"type\":\"steering\""));
    }

    test "the conversation language is listed, follows changes, survives rebuild and resume" {
        var f: Fixture = undefined;
        try f.init();
        defer f.deinit();
        const m = f.manager;
        const s = try m.openNew(.{ .workspace = "/w", .host = .app });
        const id = try gpa.dupe(u8, s.id());
        defer gpa.free(id);
        // Held before the first turn, like any setting (D2).
        _ = try s.append(&.{.{ .set = .{ .key = .language, .value = "\"es\"" } }});
        _ = try s.append(&.{ .turn_started, piece, .turn_committed });
        try expectListedLanguage(m, "\"es\"");

        _ = try s.append(&.{.{ .set = .{ .key = .language, .value = "\"und-Latn\"" } }});
        try expectListedLanguage(m, "\"und-Latn\"");

        // Refused: not a string, empty, longer than 24 bytes. Nothing changes.
        for ([_][]const u8{ "42", "\"\"", "\"" ++ &@as([25]u8, @splat('x')) ++ "\"" }) |bad| {
            try testing.expectError(error.InvalidArgument, s.append(&.{.{ .set = .{ .key = .language, .value = bad } }}));
        }
        s.release();
        try expectListedLanguage(m, "\"und-Latn\"");

        // The index is derived: a rebuild finds the language in the log.
        _ = try m.rebuild();
        try expectListedLanguage(m, "\"und-Latn\"");

        const r = try m.openResume(.{ .target = .{ .id = id }, .workspace = "/w", .host = .app });
        defer r.release();
        var st = try r.state(gpa);
        defer st.deinit(gpa);
        try testing.expectEqualStrings("\"und-Latn\"", st.language.?);
    }

    fn expectListedLanguage(m: *api.Manager, want: []const u8) !void {
        var page = try m.list(gpa, .all, null, 10);
        defer page.deinit();
        try testing.expectEqual(@as(usize, 1), page.items.len);
        try testing.expectEqualStrings(want, page.items[0].language.?);
    }

    test "Session.read pages the open session exactly like read by id" {
        var f: Fixture = undefined;
        try f.init();
        defer f.deinit();
        const m = f.manager;
        const s = try m.openNew(.{ .workspace = "/w", .host = .app });
        defer s.release();
        // Nothing on disk before the first turn: an empty page, not an error.
        var empty = try s.read(gpa, .end, .backward, 10);
        try testing.expectEqual(@as(usize, 0), empty.entries.len);
        empty.deinit();
        try testing.expectError(error.InvalidArgument, s.read(gpa, .end, .backward, 0));

        for (0..12) |_| _ = try s.append(&.{ .turn_started, piece, piece, .turn_committed });
        for ([_]api.Direction{ .backward, .forward }) |direction| {
            var from_open: api.From = if (direction == .backward) .end else .start;
            var from_id = from_open;
            var pages: usize = 0;
            while (true) : (pages += 1) {
                var a = try s.read(gpa, from_open, direction, 7);
                defer a.deinit();
                var b = try m.read(gpa, s.id(), from_id, direction, 7);
                defer b.deinit();
                try testing.expectEqual(b.entries.len, a.entries.len);
                for (a.entries, b.entries) |x, y| {
                    try testing.expectEqual(y.seq, x.seq);
                    try testing.expectEqual(y.offset, x.offset);
                }
                try testing.expectEqual(b.next == null, a.next == null);
                from_open = .{ .at = a.next orelse break };
                from_id = .{ .at = b.next.? };
            }
            try testing.expect(pages > 1);
        }
    }

    test "Session.read while another thread appends, and after close" {
        var f: Fixture = undefined;
        try f.init();
        defer f.deinit();
        const m = f.manager;
        const s = try m.openNew(.{ .workspace = "/w", .host = .app });
        defer s.release();
        _ = try s.append(&.{ .turn_started, piece, .turn_committed });
        const Writer = struct {
            fn run(session: api.Session) void {
                for (0..200) |_| _ = session.append(&.{ .turn_started, piece, .turn_committed }) catch return;
            }
        };
        {
            // Joins the writer before the session it appends to is released,
            // also when a read or a check below fails.
            const writer = try std.Thread.spawn(.{}, Writer.run, .{s});
            defer writer.join();
            for (0..200) |_| {
                var page = try s.read(gpa, .end, .backward, 20);
                defer page.deinit();
                // Newest first, one line after another, never a torn line.
                for (page.entries[1..], page.entries[0 .. page.entries.len - 1]) |older, newer| {
                    try testing.expectEqual(newer.seq - 1, older.seq);
                }
            }
        }
        try s.close();
        try testing.expectError(error.SessionClosed, s.read(gpa, .end, .backward, 10));
    }

    test "the index entry reads the workspace from its own state copy while another thread moves it" {
        var f: Fixture = undefined;
        try f.init();
        defer f.deinit();
        const m = f.manager;
        const s = try m.openNew(.{ .workspace = "/w", .host = .app });
        defer s.release();
        _ = try s.append(&.{ .turn_started, piece, .turn_committed });
        // Each append writes the index entry, which reads the workspace,
        // while the other thread's append replaces it.
        const Mover = struct {
            fn run(session: api.Session, value: []const u8) void {
                for (0..200) |_| _ = session.append(&.{.{ .set = .{ .key = .workspace, .value = value } }}) catch return;
            }
        };
        const other = try std.Thread.spawn(.{}, Mover.run, .{ s, "\"/b\"" });
        Mover.run(s, "\"/a\"");
        other.join();
        var listed = try m.list(gpa, .all, null, 10);
        defer listed.deinit();
        try testing.expectEqual(@as(usize, 1), listed.items.len);
        const workspace = listed.items[0].workspace;
        try testing.expect(std.mem.eql(u8, workspace, "/a") or std.mem.eql(u8, workspace, "/b"));
    }

    test "a resume sets its own wait for a held session, and none is Busy at once (D38)" {
        var f: Fixture = undefined;
        try f.init();
        defer f.deinit();
        const held = try f.manager.openNew(.{ .workspace = "/w", .host = .app });
        _ = try held.append(&.{ .turn_started, piece, .turn_committed });
        const id = try gpa.dupe(u8, held.id());
        defer gpa.free(id);
        var released = false;
        defer if (!released) held.release();

        const contender = try api.Manager.init(gpa, SlowSleeps.wrap(1), .{ .root = f.root, .lock_wait_ms = 50 });
        defer contender.deinit();

        const Timed = struct {
            fn expectBusyAfter(manager: *api.Manager, session_id: []const u8, wait: ?u64) !void {
                SlowSleeps.restart();
                try testing.expectError(error.Busy, manager.openResume(.{ .target = .{ .id = session_id }, .workspace = "/w", .host = .app, .lock_wait_ms = wait }));
            }
        };
        // The contender waits 50 ms by default; each open's own wait wins.
        try Timed.expectBusyAfter(contender, id, 400);
        try expectWaitEndsAtBudget(400, 10);
        try Timed.expectBusyAfter(contender, id, 0);
        try testing.expectEqual(@as(u64, 0), SlowSleeps.sleeps);
        try testing.expectEqual(@as(i96, 0), SlowSleeps.elapsedMs());
        // No wait of its own still waits out the manager's.
        try Timed.expectBusyAfter(contender, id, null);
        try expectWaitEndsAtBudget(50, 10);

        held.release();
        released = true;
        const reopened = try contender.openResume(.{ .target = .{ .id = id }, .workspace = "/w", .host = .app, .lock_wait_ms = 0 });
        reopened.release();
    }

    /// `io` with sleeps that return at once and move a fake monotonic clock
    /// `factor` times as far as they asked, as a loaded machine or a
    /// background process stretches every sleep. It never waits in real time
    /// (`RULES.md` R7.3). The copied vtable and the clock are process
    /// storage, so one test uses it at a time.
    const SlowSleeps = struct {
        var vtable: std.Io.VTable = undefined;
        var awake_ns: i96 = 0;
        var factor: i96 = 1;
        var sleeps: u64 = 0;
        /// Past this, a sleep is canceled, so a wait that never ends fails
        /// its test instead of hanging it.
        const max_sleeps: u64 = 100_000;

        fn wrap(sleep_factor: i96) std.Io {
            vtable = io.vtable.*;
            vtable.now = now;
            vtable.sleep = fakeSleep;
            factor = sleep_factor;
            restart();
            return .{ .userdata = io.userdata, .vtable = &vtable };
        }

        fn now(userdata: ?*anyopaque, clock: std.Io.Clock) std.Io.Timestamp {
            if (clock == .awake) return .fromNanoseconds(awake_ns);
            return io.vtable.now(userdata, clock);
        }

        fn fakeSleep(_: ?*anyopaque, timeout: std.Io.Timeout) std.Io.Cancelable!void {
            switch (timeout) {
                .duration => |duration| {
                    sleeps += 1;
                    if (sleeps > max_sleeps) return error.Canceled;
                    awake_ns += duration.raw.nanoseconds * factor;
                },
                // The lock waits sleep only for a duration; any other sleep is
                // canceled, which ends the wait early and fails its test.
                .none, .deadline => return error.Canceled,
            }
        }

        fn restart() void {
            awake_ns = 0;
            sleeps = 0;
        }

        /// The fake monotonic milliseconds since `wrap` or `restart`.
        fn elapsedMs() i96 {
            return @divTrunc(awake_ns, std.time.ns_per_ms);
        }
    };

    /// The wait took its whole budget and at most one stretched sleep more.
    fn expectWaitEndsAtBudget(budget_ms: i96, longest_sleep_ms: i96) !void {
        const waited_ms = SlowSleeps.elapsedMs();
        if (waited_ms < budget_ms or waited_ms > budget_ms + longest_sleep_ms) {
            std.debug.print("waited {d} ms on the monotonic clock for a budget of {d} ms\n", .{ waited_ms, budget_ms });
            return error.TestUnexpectedResult;
        }
    }

    test "a resume behind another writer is Busy once its wait is spent on the monotonic clock, though each sleep lasts three times as long (D38)" {
        var f: Fixture = undefined;
        try f.init();
        defer f.deinit();
        const held = try f.manager.openNew(.{ .workspace = "/w", .host = .app });
        defer held.release();
        _ = try held.append(&.{ .turn_started, piece, .turn_committed });

        const contender = try api.Manager.init(gpa, SlowSleeps.wrap(3), .{ .root = f.root, .lock_wait_ms = 2000 });
        defer contender.deinit();
        try testing.expectError(error.Busy, contender.openResume(.{ .target = .{ .id = held.id() }, .workspace = "/w", .host = .app }));
        // Each 10 ms retry sleep lasts 30 ms, which 2000 ms is no multiple of.
        try expectWaitEndsAtBudget(2000, 30);
    }

    test "shutdown tracing separates a busy index from a successful log sync and an uncontended write" {
        const Marks = struct {
            waits: usize = 0,
            writes: usize = 0,
            syncs: usize = 0,

            fn note(context: *anyopaque, name: []const u8) void {
                const self: *@This() = @ptrCast(@alignCast(context));
                if (std.mem.eql(u8, name, "index_lock_wait")) self.waits += 1;
                if (std.mem.eql(u8, name, "index_write")) self.writes += 1;
                if (std.mem.eql(u8, name, "log_sync")) self.syncs += 1;
            }
        };
        var f: Fixture = undefined;
        try f.init();
        defer f.deinit();
        f.manager.env.options.lock_wait_ms = 0;
        const s = try f.manager.openNew(.{ .workspace = "/w", .host = .app });
        defer s.release();
        _ = try s.append(&.{ .turn_started, piece });
        var root = try f.dir();
        defer root.close(io);
        const other = try root.openFile(io, "index.lock", .{ .mode = .read_write });
        defer other.close(io);
        var marks: Marks = .{};
        const scope = api.CloseTrace.start(.{ .context = &marks, .begin_fn = Marks.note });
        defer scope.end();
        {
            try testing.expect(try other.tryLock(io, .exclusive));
            defer other.unlock(io);
            _ = try s.append(&.{.turn_committed});
            try testing.expectEqual(@as(usize, 1), marks.waits);
            try testing.expectEqual(@as(usize, 0), marks.writes);
        }
        marks = .{};
        try s.close();
        try testing.expectEqual(Marks{ .syncs = 1, .writes = 1 }, marks);
    }

    test "an index write behind another process's index lock gives up once its wait is spent on the monotonic clock, though each sleep lasts three times as long (D38)" {
        var f: Fixture = undefined;
        try f.init();
        defer f.deinit();
        var recorder: Recorder = .{};
        defer recorder.kinds.deinit(gpa);
        const writer = try api.Manager.init(gpa, SlowSleeps.wrap(3), .{ .root = f.root, .lock_wait_ms = 2000, .diagnostics = recorder.sink() });
        defer writer.deinit();
        const s = try writer.openNew(.{ .workspace = "/w", .host = .app });
        defer s.release();
        _ = try s.append(&.{ .turn_started, piece, .turn_committed });

        var root = try f.dir();
        defer root.close(io);
        const other_process = try root.openFile(io, "index.lock", .{ .mode = .read_write });
        defer other_process.close(io);
        try testing.expect(try other_process.tryLock(io, .exclusive));
        defer other_process.unlock(io);

        SlowSleeps.restart();
        try s.close();
        try testing.expectEqual(@as(usize, 1), recorder.count(.index_stale));
        // Each 5 ms retry sleep lasts 15 ms, which 2000 ms is no multiple of.
        try expectWaitEndsAtBudget(2000, 15);
    }

    test "a resume behind another writer still gives up when the monotonic clock never moves (D38)" {
        var f: Fixture = undefined;
        try f.init();
        defer f.deinit();
        const held = try f.manager.openNew(.{ .workspace = "/w", .host = .app });
        defer held.release();
        _ = try held.append(&.{ .turn_started, piece, .turn_committed });

        const contender = try api.Manager.init(gpa, SlowSleeps.wrap(0), .{ .root = f.root, .lock_wait_ms = 2000 });
        defer contender.deinit();
        try testing.expectError(error.Busy, contender.openResume(.{ .target = .{ .id = held.id() }, .workspace = "/w", .host = .app }));
        // As many 10 ms sleeps as fit in 2000 ms, as before the clock counted.
        try testing.expectEqual(@as(u64, 200), SlowSleeps.sleeps);
    }

    test "a lost or damaged blob damages its session: verify counts it and a recover fork stops before it (D39)" {
        for ([_]bool{ false, true }) |overwrite| {
            var f: Fixture = undefined;
            try f.init();
            defer f.deinit();
            const m = f.manager;
            const s = try m.openNew(.{ .workspace = "/w", .host = .app });
            // Turn 1 names no blob, turn 2 names one, turn 3 names none.
            _ = try s.append(&.{ .turn_started, piece, .turn_committed });
            _ = try s.append(&.{.turn_started});
            const hash = try s.putBlob("the body of a long answer");
            const refs = [_][]const u8{&hash};
            _ = try s.append(&.{ .{ .item = .{ .type = "assistant", .data = "{}", .blobs = &refs } }, .turn_committed });
            _ = try s.append(&.{ .turn_started, piece, .turn_committed });
            const id = try gpa.dupe(u8, s.id());
            defer gpa.free(id);
            s.release();
            try testing.expectEqual(@as(u64, 0), (try m.verify(id)).bad_blobs);

            var root = try f.dir();
            defer root.close(io);
            const path = try gpa.print("{s}/blobs/{s}", .{ id, &hash });
            defer gpa.free(path);
            if (overwrite) {
                const testing_permissions = @import("testing_permissions");
                // A blob is read-only (D49), so damage replaces the file, as
                // an editor that renames over it would.
                if (!testing_permissions.canBypassWritePermissions()) {
                    try testing.expectError(error.AccessDenied, root.writeFile(io, .{ .sub_path = path, .data = "x" }));
                }
                try root.deleteFile(io, path);
                try root.writeFile(io, .{ .sub_path = path, .data = "the body of a long ANSWER" });
            } else {
                try root.deleteFile(io, path);
            }

            // The log is intact; the blob it names is not.
            const verified = try m.verify(id);
            try testing.expectEqual(@as(u64, 1), verified.bad_blobs);
            try testing.expectEqual(@as(?u64, null), verified.damaged_at);
            try testing.expectError(if (overwrite) error.Corrupt else error.NotFound, m.getBlob(gpa, id, &hash));

            // Recover copies turn 1 only; a fork past turn 1 is refused.
            const copy = try m.openFork(.{ .source = id, .at = .last_good, .workspace = "/w", .host = .app });
            var st = try copy.state(gpa);
            defer st.deinit(gpa);
            try testing.expectEqual(@as(u64, 1), st.last_turn);
            copy.release();
            try testing.expectError(error.InvalidForkPoint, m.openFork(.{ .source = id, .at = .{ .turn = 3 }, .workspace = "/w", .host = .app }));
            const early = try m.openFork(.{ .source = id, .at = .{ .turn = 1 }, .workspace = "/w", .host = .app });
            early.release();
        }
    }

    test "a setting lists blobs outside a turn under the item's rule, and fork, verify and recover follow it (D47)" {
        var f: Fixture = undefined;
        try f.init();
        defer f.deinit();
        const m = f.manager;
        const s = try m.openNew(.{ .workspace = "/w", .host = .app });
        // Held before the first turn: nothing is on disk, so no blob exists.
        const absent = [_][]const u8{&@as([64]u8, @splat('a'))};
        try testing.expectError(error.InvalidTransition, s.append(&.{.{ .set = .{ .key = .moved_files, .value = "{}", .blobs = &absent } }}));
        _ = try s.append(&.{ .turn_started, piece, .turn_committed });
        // A malformed hash is refused at the boundary, a missing one by the rule.
        const malformed = [_][]const u8{"../x"};
        try testing.expectError(error.InvalidArgument, s.append(&.{.{ .set = .{ .key = .moved_files, .value = "{}", .blobs = &malformed } }}));
        try testing.expectError(error.InvalidTransition, s.append(&.{.{ .set = .{ .key = .moved_files, .value = "{}", .blobs = &absent } }}));
        const hash = try s.putBlob("a body from the side folder");
        const refs = [_][]const u8{&hash};
        const value = try gpa.print("{{\"map\":\"{s}\"}}", .{&hash});
        defer gpa.free(value);
        _ = try s.append(&.{.{ .set = .{ .key = .moved_files, .value = value, .blobs = &refs } }});
        _ = try s.append(&.{ .turn_started, piece, .turn_committed });
        const id = try gpa.dupe(u8, s.id());
        defer gpa.free(id);
        s.release();

        const r = try m.openResume(.{ .target = .{ .id = id }, .workspace = "/w", .host = .app });
        var st = try r.state(gpa);
        defer st.deinit(gpa);
        try testing.expectEqualStrings(value, st.moved_files.?);
        r.release();
        try testing.expectEqual(@as(u64, 0), (try m.verify(id)).bad_blobs);
        const fork = try m.openFork(.{ .source = id, .at = .{ .turn = 2 }, .workspace = "/w", .host = .app });
        const fork_id = try gpa.dupe(u8, fork.id());
        defer gpa.free(fork_id);
        fork.release();
        const body = try m.getBlob(gpa, fork_id, &hash);
        defer gpa.free(body);
        try testing.expectEqualStrings("a body from the side folder", body);

        // A lost blob that only the setting names damages the session there.
        var root = try f.dir();
        defer root.close(io);
        const path = try gpa.print("{s}/blobs/{s}", .{ id, &hash });
        defer gpa.free(path);
        try root.deleteFile(io, path);
        try testing.expectEqual(@as(u64, 1), (try m.verify(id)).bad_blobs);
        const copy = try m.openFork(.{ .source = id, .at = .last_good, .workspace = "/w", .host = .app });
        var copied = try copy.state(gpa);
        defer copied.deinit(gpa);
        try testing.expectEqual(@as(u64, 1), copied.last_turn);
        try testing.expectEqual(@as(?[]u8, null), copied.moved_files);
        copy.release();
    }

    test "verify checks each blob once, only stats it in exists mode, and ends where a stop asks" {
        var f: Fixture = undefined;
        try f.init();
        defer f.deinit();
        const m = f.manager;
        const s = try m.openNew(.{ .workspace = "/w", .host = .app });
        _ = try s.append(&.{ .turn_started, piece, .turn_committed });
        const hash = try s.putBlob("a body from the side folder");
        const refs = [_][]const u8{&hash};
        const value = try gpa.print("{{\"map\":\"{s}\"}}", .{&hash});
        defer gpa.free(value);
        // Two lines name the same blob.
        _ = try s.append(&.{.{ .set = .{ .key = .moved_files, .value = value, .blobs = &refs } }});
        _ = try s.append(&.{.{ .set = .{ .key = .moved_files, .value = value, .blobs = &refs } }});
        const id = try gpa.dupe(u8, s.id());
        defer gpa.free(id);
        s.release();

        var root = try f.dir();
        defer root.close(io);
        const path = try gpa.print("{s}/blobs/{s}", .{ id, &hash });
        defer gpa.free(path);
        // Other bytes under the same name: only reading the blob finds it,
        // and it counts once though two lines name it.
        try root.deleteFile(io, path);
        try root.writeFile(io, .{ .sub_path = path, .data = "A body from the side folder" });
        try testing.expectEqual(@as(u64, 1), (try m.verify(id)).bad_blobs);
        try testing.expectEqual(@as(u64, 0), (try m.verifyWith(id, .{ .blobs = .exists })).bad_blobs);
        // A missing blob is found either way.
        try root.deleteFile(io, path);
        try testing.expectEqual(@as(u64, 1), (try m.verifyWith(id, .{ .blobs = .exists })).bad_blobs);

        const Always = struct {
            fn requested(_: *anyopaque) bool {
                return true;
            }
        };
        var context: u8 = 0;
        const stopped = try m.verifyWith(id, .{ .stop = .{ .context = &context, .requested = Always.requested } });
        try testing.expectEqual(@as(?u64, 0), stopped.stopped_at);
        try testing.expectEqual(@as(u64, 0), stopped.lines);
        const whole = try m.verify(id);
        try testing.expectEqual(@as(?u64, null), whole.stopped_at);

        // A stop that comes once the last line is read leaves the check whole.
        const AfterLast = struct {
            lines: u64,
            asked: u64 = 0,
            fn requested(raw: *anyopaque) bool {
                const self: *@This() = @ptrCast(@alignCast(raw));
                self.asked += 1;
                return self.asked > self.lines;
            }
        };
        var after: AfterLast = .{ .lines = whole.lines };
        const late = try m.verifyWith(id, .{ .stop = .{ .context = &after, .requested = AfterLast.requested } });
        try testing.expectEqual(@as(?u64, null), late.stopped_at);
        try testing.expectEqual(whole.lines, late.lines);
        // One line earlier, it stops at the last line.
        var before: AfterLast = .{ .lines = whole.lines - 1 };
        const cut = try m.verifyWith(id, .{ .stop = .{ .context = &before, .requested = AfterLast.requested } });
        try testing.expect(cut.stopped_at != null);
        try testing.expectEqual(whole.lines - 1, cut.lines);
    }

    test "compactor records are a setting that lists blobs inside a turn, and the newest wins on resume and in a fork (D50)" {
        var f: Fixture = undefined;
        try f.init();
        defer f.deinit();
        const m = f.manager;
        const s = try m.openNew(.{ .workspace = "/w", .host = .app });
        _ = try s.append(&.{ .turn_started, piece });
        // Mid-turn, as auto compaction runs: the records and their map.
        const record = try s.putBlob("T1 shell: ls\nResult:\nfirst\n");
        const first_map = try s.putBlob("{\"compacted-T1.txt\":\"r\"}");
        const first = try gpa.print("{{\"map\":\"{s}\"}}", .{&first_map});
        defer gpa.free(first);
        _ = try s.append(&.{.{ .set = .{ .key = .compaction_records, .value = first, .blobs = &.{ &record, &first_map } } }});
        _ = try s.append(&.{ piece, .turn_committed });
        // A later compaction rewrites the map; the newest value wins.
        _ = try s.append(&.{.turn_started});
        const second_map = try s.putBlob("{\"compacted-T1.txt\":\"r\",\"compacted-M1.txt\":\"m\"}");
        const second = try gpa.print("{{\"map\":\"{s}\"}}", .{&second_map});
        defer gpa.free(second);
        _ = try s.append(&.{.{ .set = .{ .key = .compaction_records, .value = second, .blobs = &.{&second_map} } }});
        _ = try s.append(&.{ piece, .turn_committed });
        const id = try gpa.dupe(u8, s.id());
        defer gpa.free(id);
        s.release();

        const r = try m.openResume(.{ .target = .{ .id = id }, .workspace = "/w", .host = .app });
        var st = try r.state(gpa);
        defer st.deinit(gpa);
        try testing.expectEqualStrings(second, st.compaction_records.?);
        r.release();
        try testing.expectEqual(@as(u64, 0), (try m.verify(id)).bad_blobs);

        // A fork at turn 1 keeps the first map and links its records.
        const fork = try m.openFork(.{ .source = id, .at = .{ .turn = 1 }, .workspace = "/w", .host = .app });
        const fork_id = try gpa.dupe(u8, fork.id());
        defer gpa.free(fork_id);
        var forked = try fork.state(gpa);
        defer forked.deinit(gpa);
        try testing.expectEqualStrings(first, forked.compaction_records.?);
        fork.release();
        const body = try m.getBlob(gpa, fork_id, &record);
        defer gpa.free(body);
        try testing.expectEqualStrings("T1 shell: ls\nResult:\nfirst\n", body);
    }

    test "a blob is read-only and its path opens to its bytes, in the session and in a fork (D49)" {
        const testing_permissions = @import("testing_permissions");
        try testing_permissions.skipIfWritePermissionsBypassed();
        var f: Fixture = undefined;
        try f.init();
        defer f.deinit();
        const m = f.manager;
        const s = try m.openNew(.{ .workspace = "/w", .host = .app });
        _ = try s.append(&.{.turn_started});
        const hash = try s.putBlob("%PDF-1.7 a download");
        const refs = [_][]const u8{&hash};
        _ = try s.append(&.{ .{ .item = .{ .type = "tool", .data = "{}", .blobs = &refs } }, .turn_committed });
        const id = try gpa.dupe(u8, s.id());
        defer gpa.free(id);
        s.release();

        const path = try m.blobPath(gpa, id, &hash);
        defer gpa.free(path);
        try testing.expect(std.mem.endsWith(u8, path, &hash));
        var file = try std.Io.Dir.openFileAbsolute(io, path, .{});
        var buffer: [64]u8 = undefined;
        const len = try file.readPositional(io, &.{&buffer}, 0);
        const st = try file.stat(io);
        file.close(io);
        try testing.expectEqualStrings("%PDF-1.7 a download", buffer[0..len]);
        try testing.expectEqual(@as(std.posix.mode_t, storage.blob_mode), st.permissions.toMode() & 0o777);
        try testing.expectError(error.AccessDenied, std.Io.Dir.openFileAbsolute(io, path, .{ .mode = .read_write }));

        // A fork's hard link is the same read-only file under the fork's folder.
        const fork = try m.openFork(.{ .source = id, .at = .{ .turn = 1 }, .workspace = "/w", .host = .app });
        const fork_id = try gpa.dupe(u8, fork.id());
        defer gpa.free(fork_id);
        fork.release();
        const fork_path = try m.blobPath(gpa, fork_id, &hash);
        defer gpa.free(fork_path);
        try testing.expect(std.mem.find(u8, fork_path, fork_id) != null);
        const fork_st = try std.Io.Dir.cwd().statFile(io, fork_path, .{});
        try testing.expectEqual(@as(std.posix.mode_t, storage.blob_mode), fork_st.permissions.toMode() & 0o777);

        // Only a well-formed hash this session holds has a path.
        try testing.expectError(error.NotFound, m.blobPath(gpa, id, &@as([64]u8, @splat('b'))));
        try testing.expectError(error.InvalidArgument, m.blobPath(gpa, id, "../x"));
        try testing.expectError(error.NotFound, m.blobPath(gpa, "nosuchsession", &hash));
    }

    test "a file's bytes become the same blob as the bytes themselves, copied in chunks (D44)" {
        var f: Fixture = undefined;
        try f.init();
        defer f.deinit();
        const m = f.manager;
        const s = try m.openNew(.{ .workspace = "/w", .host = .app });
        defer s.release();
        var spool_dir = testing.tmpDir(.{});
        defer spool_dir.cleanup();
        // Larger than one copy chunk, and not a multiple of it.
        const body = try gpa.alloc(u8, 600 * 1024 + 7);
        defer gpa.free(body);
        for (body, 0..) |*byte, i| byte.* = @truncate(i *% 31);
        try spool_dir.dir.writeFile(io, .{ .sub_path = "spool", .data = body });
        var spool = try spool_dir.dir.openFile(io, "spool", .{});
        defer spool.close(io);

        // A held session has no folder for a blob.
        try testing.expectError(error.InvalidTransition, s.putBlobFile(spool, body.len));
        _ = try s.append(&.{.turn_started});
        const from_file = try s.putBlobFile(spool, body.len);
        try testing.expectEqualStrings(&schema.blobHash(body), &from_file);
        try testing.expectEqualStrings(&from_file, &(try s.putBlob(body)));
        const prefix = try s.putBlobFile(spool, 10);
        try testing.expectEqualStrings(&schema.blobHash(body[0..10]), &prefix);
        // A file shorter than claimed stores nothing.
        try testing.expectError(error.Io, s.putBlobFile(spool, body.len + 1));
        try testing.expectError(error.TooLarge, s.putBlobFile(spool, max_blob_bytes + 1));

        const refs = [_][]const u8{ &from_file, &prefix };
        _ = try s.append(&.{ .{ .item = .{ .type = "tool", .data = "{}", .blobs = &refs } }, .turn_committed });
        const stored = try m.getBlob(gpa, s.id(), &from_file);
        defer gpa.free(stored);
        try testing.expectEqualSlices(u8, body, stored);
        var root = try f.dir();
        defer root.close(io);
        const blobs_path = try gpa.print("{s}/blobs", .{s.id()});
        defer gpa.free(blobs_path);
        var blobs = try root.openDir(io, blobs_path, .{ .iterate = true });
        defer blobs.close(io);
        var names = blobs.iterate();
        var count: usize = 0;
        while (try names.next(io)) |entry| {
            try testing.expect(schema.validBlobHash(entry.name));
            const st = try blobs.statFile(io, entry.name, .{});
            try testing.expectEqual(@as(std.posix.mode_t, storage.blob_mode), st.permissions.toMode() & 0o777);
            count += 1;
        }
        try testing.expectEqual(@as(usize, 2), count);
    }

    test "an ACP client's prompt and tool identities are settings that resume keeps (D46)" {
        var f: Fixture = undefined;
        try f.init();
        defer f.deinit();
        const m = f.manager;
        const s = try m.openNew(.{ .workspace = "/w", .host = .acp });
        // The prompt is a JSON string; anything else is refused.
        try testing.expectError(error.InvalidArgument, s.append(&.{.{ .set = .{ .key = .client_prompt, .value = "{\"text\":1}" } }}));
        _ = try s.append(&.{
            .{ .set = .{ .key = .client_prompt, .value = "\"You run inside Mini.\"" } },
            .{ .set = .{ .key = .tool_identities, .value = "{\"mcp_mini_read\":{\"server\":\"mini\",\"tool\":\"read\"}}" } },
        });
        _ = try s.append(&.{ .turn_started, piece, .turn_committed });
        const id = try gpa.dupe(u8, s.id());
        defer gpa.free(id);
        s.release();

        const r = try m.openResume(.{ .target = .{ .id = id }, .workspace = "/w", .host = .acp });
        defer r.release();
        var st = try r.state(gpa);
        defer st.deinit(gpa);
        try testing.expectEqualStrings("\"You run inside Mini.\"", st.client_prompt.?);
        try testing.expectEqualStrings("{\"mcp_mini_read\":{\"server\":\"mini\",\"tool\":\"read\"}}", st.tool_identities.?);
    }

    test "Manager.read decodes input_accepted, input_delivered, and input_withdrawn lines" {
        var f: Fixture = undefined;
        try f.init();
        defer f.deinit();

        const id = "rawapiread01";
        const session_dir_path = try std.Io.Dir.path.join(gpa, &.{ f.root, id });
        defer gpa.free(session_dir_path);
        try std.Io.Dir.cwd().createDirPath(io, session_dir_path);
        var session_dir = try std.Io.Dir.cwd().openDir(io, session_dir_path, .{});
        defer session_dir.close(io);

        var bytes: std.ArrayList(u8) = .empty;
        defer bytes.deinit(gpa);
        const payloads = [_][]const u8{
            "{\"v\":1,\"seq\":1,\"ts\":1,\"kind\":\"session_created\",\"id\":\"rawapiread01\",\"workspace\":\"/w\",\"role\":\"root\",\"host\":\"app\"",
            "{\"v\":1,\"seq\":2,\"ts\":2,\"kind\":\"input_accepted\",\"id\":1,\"text\":\"hello\"",
            "{\"v\":1,\"seq\":3,\"ts\":3,\"kind\":\"input_delivered\",\"id\":1",
            "{\"v\":1,\"seq\":4,\"ts\":4,\"kind\":\"input_withdrawn\",\"id\":2",
            "{\"v\":1,\"seq\":5,\"ts\":5,\"kind\":\"closed\"",
        };
        for (payloads) |p| try log_mod.appendFramed(gpa, &bytes, p);
        try session_dir.writeFile(io, .{ .sub_path = "log.jsonl", .data = bytes.items });

        var page = try f.manager.read(gpa, id, .start, .forward, 10);
        defer page.deinit();
        try testing.expectEqual(@as(usize, 5), page.entries.len);
        for (page.entries) |entry| {
            try testing.expect(entry.kind != null);
            try testing.expect(entry.body != null);
        }
    }

    test "input_accepted, input_delivered, and input_withdrawn validate id, text UTF-8, and max_value_bytes" {
        var f: Fixture = undefined;
        try f.init();
        defer f.deinit();
        const m = f.manager;
        const s = try m.openNew(.{ .workspace = "/w", .host = .app });
        defer s.release();

        try testing.expectError(error.InvalidArgument, s.append(&.{.{ .input_accepted = .{ .id = 0, .text = "hi" } }}));
        try testing.expectError(error.InvalidArgument, s.append(&.{.{ .input_accepted = .{ .id = 1, .text = "" } }}));
        try testing.expectError(error.InvalidArgument, s.append(&.{.{ .input_accepted = .{ .id = 1, .text = "\xff" } }}));
        try testing.expectError(error.InvalidArgument, s.append(&.{.{ .input_delivered = .{ .id = 0 } }}));
        try testing.expectError(error.InvalidArgument, s.append(&.{.{ .input_withdrawn = .{ .id = 0 } }}));

        const too_large = try gpa.alloc(u8, api.max_value_bytes + 1);
        defer gpa.free(too_large);
        @memset(too_large, 'a');
        try testing.expectError(error.TooLarge, s.append(&.{.{ .input_accepted = .{ .id = 1, .text = too_large } }}));

        const at_limit = try gpa.alloc(u8, api.max_value_bytes);
        defer gpa.free(at_limit);
        @memset(at_limit, 'a');
        _ = try s.append(&.{
            .{ .input_accepted = .{ .id = 1, .text = at_limit } },
            .{ .turn_started = {} },
            .{ .input_delivered = .{ .id = 1 } },
            .{ .input_accepted = .{ .id = 2, .text = "steer" } },
            .{ .input_withdrawn = .{ .id = 2 } },
            .{ .turn_committed = {} },
        });
    }

    test "input_accepted validates optional image references" {
        var f: Fixture = undefined;
        try f.init();
        defer f.deinit();
        const s = try f.manager.openNew(.{ .workspace = "/w", .host = .app });
        defer s.release();

        const valid_sha = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef";
        const valid_img = [_]schema.Body.InputAcceptedImage{.{
            .id = 1,
            .path = "/Users/example/a.png",
            .media_type = "image/png",
            .snapshot_path = "/tmp/fx-snap/a.bin",
            .snapshot_sha256 = valid_sha,
        }};
        _ = try s.append(&.{.{ .input_accepted = .{ .id = 1, .text = "hi [Image #1]", .images = &valid_img } }});

        var bad = valid_img;
        bad[0].id = 0;
        try testing.expectError(error.InvalidArgument, s.append(&.{.{ .input_accepted = .{ .id = 2, .text = "x", .images = &bad } }}));
        bad = valid_img;
        bad[0].snapshot_sha256 = "not-a-hash";
        try testing.expectError(error.InvalidArgument, s.append(&.{.{ .input_accepted = .{ .id = 2, .text = "x", .images = &bad } }}));
        bad = valid_img;
        bad[0].snapshot_path = "";
        try testing.expectError(error.InvalidArgument, s.append(&.{.{ .input_accepted = .{ .id = 2, .text = "x", .images = &bad } }}));
        bad = valid_img;
        bad[0].media_type = "\xff";
        try testing.expectError(error.InvalidArgument, s.append(&.{.{ .input_accepted = .{ .id = 2, .text = "x", .images = &bad } }}));
    }
};

test {
    _ = api_tests;
}
