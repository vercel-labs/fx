//! L2: one session and its lifecycle.
//!
//! - `openNew` touches nothing on disk. `set` lines are held in memory until
//!   the first `turn_started`, which publishes the session (D2).
//! - `append` assigns seq and ts under the Session mutex, checks the batch
//!   with the pure rules in fold.zig, writes it with one call, and syncs
//!   after the unlock when the batch holds a durable-class event (D3).
//! - `openResume` takes the flock, cuts a torn tail, folds from the newest
//!   snapshot, and repairs what a crash left open (D1).
//! - `close` interrupts an open turn, appends `closed`, syncs, unlocks.
//! - `readPage` reads any session without a lock.
//!
//! Locks, always in this order: the flock on `{id}/lock` (one writing
//! process), then `Session.mutex` (one call at a time), then
//! `Session.sync_mutex` (one fsync at a time). Hosts never lock anything.

const std = @import("std");
const builtin = @import("builtin");
const schema = @import("schema.zig");
const storage = @import("storage.zig");
const log_mod = @import("log.zig");
const fold = @import("fold.zig");
const diag = @import("diag.zig");
const lock_wait = @import("lock_wait.zig");
const testing_corpus = @import("testing_corpus.zig");
const trace = if (storage.hooks) @import("trace.zig") else struct {};

const hooks = storage.hooks;
const Log = log_mod.Log;

/// D7, tuned by `zig build bench`: at 10K turns resume takes 1.2 ms at
/// 256 KB and 0.4 ms at 64 KB. Smaller distances gain little and cost more
/// log bytes when the folded state (settings, children) is large.
pub const default_snapshot_every_bytes: u64 = 64 << 10;

/// How long `openResume` sleeps between tries of a held flock.
const session_lock_retry_ms: u64 = 10;

const Options = struct {
    /// How long `openResume` retries a held flock before Busy.
    lock_wait_ms: u64 = 2000,
    /// A snapshot follows once this many weighted bytes were appended since the
    /// last one (D7); each `.item` line counts at most
    /// `@max(1, snapshot_every_bytes / 4)`. A `compacted` line always gets one.
    snapshot_every_bytes: u64 = default_snapshot_every_bytes,
    /// The index is rewritten with one line per id past this size, once at
    /// least half its lines are stale.
    index_compact_bytes: u64 = 1 << 20,
    /// The item types that are messages, such as fx's `user`, `assistant`
    /// and `steering`. A session's `updated_ms` is the time of its newest
    /// item of one of these types (D110). The host names them; the manager
    /// only compares names (D17). Must outlive the manager.
    message_types: []const []const u8 = &.{},
    /// The item types that mark a turn as continuing an earlier one, such
    /// as fx's `turn_continued`. The list counts the earlier turn and not
    /// the turn that continues it (D111). The host names them; the manager
    /// only compares names (D17). Must outlive the manager.
    continuation_types: []const []const u8 = &.{},
};

/// What every Session of one manager shares. Owned by L4; outlives them.
pub const Env = struct {
    /// Thread-safe when Sessions are used from several threads.
    gpa: std.mem.Allocator,
    s: storage.Storage,
    root: storage.Dir,
    options: Options = .{},
    diagnostics: ?diag.Sink = null,
    observer: if (hooks) ?Observer else void = if (hooks) null else {},
    catalog_observer: if (hooks) ?CatalogObserver else void = if (hooks) null else {},
    planted: if (hooks) trace.Planted else void = if (hooks) .none else {},

    /// Hooks only: reports a catalog-level step (`tests/tla/session_manager/Catalog.tla`).
    pub fn observeCatalog(env: *const Env, id: []const u8, what: CatalogStep) void {
        if (hooks) {
            const observer = env.catalog_observer orelse return;
            observer.notify(observer.context, id, what);
        }
    }

    fn nowMs(env: *const Env) u64 {
        return std.math.cast(u64, std.Io.Timestamp.now(env.s.io, .real).toMilliseconds()) orelse 0;
    }

    pub fn isPlanted(env: *const Env, bug: anytype) bool {
        return if (hooks) env.planted == bug else false;
    }
};

/// Hooks only: what the Session just did, for the spec tracers in tests.
pub const Observed = union(enum) {
    opened_new,
    made_tmp,
    /// One line reached the file (observed mode writes line by line).
    wrote_line: struct { seq: u64, kind: schema.Kind, cause: Cause },
    publish_synced,
    renamed,
    published,
    /// Resume took the lock and repaired an open turn (if any).
    reopened,
    closed,
    /// `append` holds the mutex / is about to release it after writing.
    mutex_acquired,
    mutex_releasing,
    /// The flock was released by `close`.
    unlocked,
};

/// Hooks only: catalog-level steps, for the Catalog tracer in tests.
pub const CatalogStep = enum { index_put, index_del, trashed, purged, healed, rebuilt };

pub const CatalogObserver = struct {
    context: *anyopaque,
    notify: *const fn (context: *anyopaque, id: []const u8, what: CatalogStep) void,
};

const Cause = enum { header, host, snapshot, close, interrupt_repair, child_repair, workspace_repair };

pub const Observer = struct {
    context: *anyopaque,
    notify: *const fn (context: *anyopaque, session: *Session, what: Observed) void,
};

const AppendError = error{ InvalidTransition, SessionClosed, TooLarge, OutOfMemory } || storage.IoFault;
const OpenError = error{ NotFound, Busy, ChildSession, Corrupt, UnsupportedVersion, OutOfMemory } || storage.IoFault;

const Identity = struct {
    id: []u8,
    workspace: []u8,
    role: schema.Role,
    host: schema.Host,
    parent: ?[]u8 = null,
    forked_from: ?Origin = null,

    const Origin = struct { id: []u8, seq: u64 };

    fn fromCreated(gpa: std.mem.Allocator, c: schema.Body.Created) error{OutOfMemory}!Identity {
        var identity: Identity = .{
            .id = try gpa.dupe(u8, c.id),
            .workspace = &.{},
            .role = c.role,
            .host = c.host,
        };
        errdefer identity.deinit(gpa);
        identity.workspace = try gpa.dupe(u8, c.workspace);
        if (c.parent) |parent| identity.parent = try gpa.dupe(u8, parent);
        if (c.forked_from) |origin| {
            const origin_id = try gpa.dupe(u8, origin.id);
            identity.forked_from = .{ .id = origin_id, .seq = origin.seq };
        }
        return identity;
    }

    fn created(identity: *const Identity) schema.Body.Created {
        return .{
            .id = identity.id,
            .workspace = identity.workspace,
            .role = identity.role,
            .host = identity.host,
            .parent = identity.parent,
            .forked_from = if (identity.forked_from) |o| .{ .id = o.id, .seq = o.seq } else null,
        };
    }

    /// Child lines at or before this seq belong to a fork's source.
    fn forkSeq(identity: *const Identity) u64 {
        return if (identity.forked_from) |o| o.seq else 0;
    }

    fn deinit(identity: *Identity, gpa: std.mem.Allocator) void {
        gpa.free(identity.id);
        gpa.free(identity.workspace);
        if (identity.parent) |parent| gpa.free(parent);
        if (identity.forked_from) |origin| gpa.free(origin.id);
    }
};

const Live = struct {
    dir: storage.Dir,
    log: Log,
    lock: storage.File,
};

const Phase = union(enum) {
    /// Before the first turn: nothing on disk.
    held,
    live: Live,
    /// A write or sync failed; durability is unknown until a reopen.
    failed: ?Live,
    closed,
};

/// The last written seq, which `syncThrough` reads without `mutex` so that
/// appends go on during an fsync. A 64-bit atomic where the target has one;
/// on 32-bit targets such as fx's wasm build, a value behind its own brief
/// lock (never held across an fsync).
const SeqCell = if (@bitSizeOf(usize) >= 64) struct {
    value: std.atomic.Value(u64) = .init(0),

    fn store(cell: *@This(), _: std.Io, seq: u64) void {
        cell.value.store(seq, .release);
    }

    fn load(cell: *@This(), _: std.Io) u64 {
        return cell.value.load(.acquire);
    }
} else struct {
    mutex: std.Io.Mutex = .init,
    value: u64 = 0,

    fn store(cell: *@This(), io: std.Io, seq: u64) void {
        cell.mutex.lockUncancelable(io);
        defer cell.mutex.unlock(io);
        cell.value = seq;
    }

    fn load(cell: *@This(), io: std.Io) u64 {
        cell.mutex.lockUncancelable(io);
        defer cell.mutex.unlock(io);
        return cell.value;
    }
};

pub const Session = struct {
    env: *const Env,
    mutex: std.Io.Mutex = .init,
    sync_mutex: std.Io.Mutex = .init,

    identity: Identity,
    /// Under `mutex`.
    state: fold.State = .{},
    phase: Phase,
    /// Import only (D8): keep the original timestamp of each event.
    import_ts: ?u64 = null,
    /// Import (D59): every batch waits framed in `batch`, behind line 1,
    /// until `publishImport` stages them all with one write and one fsync.
    import: bool = false,
    /// Import only, under `mutex`: its `.tmp/{id}`, made for the first blob
    /// or at the publish, which then makes it the session's folder.
    staged: ?storage.Dir = null,
    /// `ts` of line 1: set by an import, else by the first publish or fork,
    /// or read back on resume.
    created_ms: ?u64 = null,
    /// `ts` of the newest message (`isMessage`), never before `created_ms`;
    /// the created time from the publish until the first message, and 0
    /// before the publish (D20, D110). Under `mutex`.
    updated_ms: u64 = 0,
    /// This handle wrote an activity line, or created the session with
    /// one: the host using it worked in it. An import's held lines do not
    /// count (D104). Under `mutex`.
    worked: bool = false,
    /// The open turn has a message the index has seen: its start's batch
    /// held one, or a later batch did and wrote the index (D110). Under
    /// `mutex`.
    turn_said: bool = false,
    /// The log's stamp as the close left it, taken while its file was still
    /// open. The entry a close writes describes the log after the close's own
    /// lines, so it carries this and not a stamp read once the file is gone
    /// (D107). Under `mutex`.
    closed_log: ?LogStamp = null,

    // Scratch and held lines, under `mutex`.
    held: std.ArrayList(u8) = .empty,
    held_lines: u64 = 0,
    batch: std.ArrayList(u8) = .empty,
    bounds: std.ArrayList(usize) = .empty,
    bodies: std.ArrayList(schema.Body) = .empty,
    /// Weighted bytes appended since the newest snapshot, or since line 1.
    snapshot_bytes: u64 = 0,

    // Durability, under `sync_mutex`.
    sync_file: ?storage.File = null,
    synced_seq: u64 = 0,
    /// Written under `mutex`, read under `sync_mutex`.
    written_seq: SeqCell = .{},
    /// A sync that failed outside `mutex`, as a `FaultCode`; `none` until then.
    sync_fault: std.atomic.Value(u8) = .init(@backingInt(FaultCode.none)),
    /// Under `mutex`: the cause of the write or sync that failed the
    /// session. Every later call reports it (D40).
    fault: ?storage.IoFault = null,
    /// Under `mutex`: the write that failed the session was refused before
    /// it touched the log, so the log is whole and its reserve may still
    /// take the open turn's cancel mark, once (D117).
    cancel_room: bool = false,

    pub fn id(session: *const Session) []const u8 {
        return session.identity.id;
    }

    /// Whether this open session's log is on disk, so a resume finds it:
    /// from the publish of its first turn (D2), or from its open when it
    /// was resumed or forked (D58). A failed session keeps the log it had.
    /// One whose first publish failed counts as not on disk, though the
    /// publish may have landed before the failure (D90).
    pub fn onDisk(session: *Session) bool {
        const io = session.env.s.io;
        session.mutex.lockUncancelable(io);
        defer session.mutex.unlock(io);
        return switch (session.phase) {
            .held, .closed => false,
            .live => true,
            .failed => |live| live != null,
        };
    }

    /// The one read an index entry is built from: the state, whether this
    /// host worked in the session, and the stamp of the log that state
    /// describes, taken together under one lock. Reading them apart lets an
    /// append land between two of the reads and pair a stale summary with a
    /// newer stamp, which the cache would then trust for good (D107).
    const IndexSnapshot = struct {
        state: fold.State,
        worked: bool,
        log: LogStamp,
    };

    /// The state, the host flag, and the log stamp one index entry is built
    /// from, all read with the session's mutex held, so they cannot come
    /// from two different moments (D107).
    pub fn indexSnapshot(session: *Session, gpa: std.mem.Allocator) error{OutOfMemory}!IndexSnapshot {
        const io = session.env.s.io;
        session.mutex.lockUncancelable(io);
        defer session.mutex.unlock(io);
        var copy = try session.state.clone(gpa);
        copy.created_ms = session.created_ms orelse 0;
        copy.updated_ms = session.updated_ms;
        return .{ .state = copy, .worked = session.worked, .log = session.stampLocked() };
    }

    /// The stamp of the log as this handle last left it. Under `mutex`.
    fn stampLocked(session: *Session) LogStamp {
        const live = switch (session.phase) {
            .live => |live| live,
            .failed => |maybe_live| maybe_live orelse return .{},
            // A close released the file; the stamp it took then is the one
            // the entry must carry.
            .closed => return session.closed_log orelse .{},
            .held => return .{},
        };
        return stampOfLog(session.env.s, live.log.file);
    }

    /// Whether appending `events` leaves this session held in memory, so it
    /// needs no disk, not even the root folder (D2). A publishing thread
    /// always opens the root first, so a stale answer is harmless.
    pub fn staysHeld(session: *Session, events: []const fold.Event) bool {
        const io = session.env.s.io;
        session.mutex.lockUncancelable(io);
        defer session.mutex.unlock(io);
        if (session.phase != .held) return false;
        if (session.import) return true;
        return !startsTurn(events);
    }

    /// A page of this session's own lines through its open log: no open and
    /// no scan for the end, so paging the current session's transcript
    /// costs only the reads. Holds `mutex` while it reads one page, so a
    /// concurrent `close` cannot take the file away. Before the first turn
    /// nothing is on disk: an empty page.
    pub fn readPage(
        session: *Session,
        gpa: std.mem.Allocator,
        from: From,
        direction: Direction,
        limit: usize,
    ) (error{ SessionClosed, OutOfMemory } || storage.IoFault)!Page {
        const io = session.env.s.io;
        session.mutex.lockUncancelable(io);
        defer session.mutex.unlock(io);
        const log: *const Log = switch (session.phase) {
            .held => return .{ .arena = .init(gpa), .entries = &.{}, .next = null, .damaged = false },
            .live => |*live| &live.log,
            // After a failed write, the lines up to the tracked end are whole.
            .failed => |*maybe| if (maybe.*) |*live| &live.log else return error.SessionClosed,
            .closed => return error.SessionClosed,
        };
        return readLines(session.env.s, gpa, log.file, log.end, from, direction, limit);
    }

    /// An owned copy of the folded state, taken under the mutex.
    pub fn stateCopy(session: *Session, gpa: std.mem.Allocator) error{OutOfMemory}!fold.State {
        const io = session.env.s.io;
        session.mutex.lockUncancelable(io);
        defer session.mutex.unlock(io);
        var copy = try session.state.clone(gpa);
        copy.created_ms = session.created_ms orelse 0;
        copy.updated_ms = session.updated_ms;
        return copy;
    }

    /// Created the session at `ts` through this handle, with its first
    /// turn or as a fork: the host worked in it, and its time starts there.
    fn wrote(session: *Session, ts: u64) void {
        session.moveTime(ts);
        session.worked = true;
    }

    /// A message stamped `ts` reached the log (D110).
    fn moveTime(session: *Session, ts: u64) void {
        session.updated_ms = @max(ts, session.created_ms orelse 0);
    }

    /// A batch stamped `ts` reached the log. A message in it moves the
    /// time (D110). An activity line the host wrote credits the host for
    /// `-c`; the manager's own lines, such as the close that interrupts an
    /// imported turn, are no host's work (D104).
    fn wroteBodies(session: *Session, bodies: []const schema.Body, ts: u64, cause: Cause) void {
        if (hasMessage(session.env.options.message_types, bodies)) session.moveTime(ts);
        if (cause == .host and hasActivity(bodies)) session.worked = true;
    }

    /// Appends a batch and returns the seq of its last line. The batch is
    /// written with one call; it is checked as a whole, so a refused batch
    /// writes nothing. Returns after the fsync if the batch holds a
    /// durable-class event.
    fn append(session: *Session, events: []const fold.Event) AppendError!u64 {
        return (try session.appendReport(events, null)).last_seq;
    }

    const Appended = struct {
        last_seq: u64,
        /// This call published the session (its first turn).
        published: bool,
        /// The batch set the title or the workspace.
        listing_changed: bool,
        /// The batch starts a turn in a published session.
        turn_started: bool,
        /// The batch ended a turn in a published session, so the list's turn
        /// count and time are final for it: it holds a turn's end, or it
        /// moved a count, so a counted interruption and a commit read the
        /// same (D104), and counts at the top of the range still do.
        turn_ended: bool,
        /// The batch holds the open turn's first message, after a start
        /// that held none, as a prompt too large to inline is written. The
        /// index takes it once, so `-c` credits the host with the message's
        /// time even if fx dies before the turn ends (D104, D110).
        first_message: bool,
    };

    /// `append`, plus what the catalog needs to know. `ts_ms` stamps the
    /// batch with an original time (import only).
    pub fn appendReport(session: *Session, events: []const fold.Event, ts_ms: ?u64) AppendError!Appended {
        const io = session.env.s.io;
        var sync_through: ?u64 = null;
        const result = blk: {
            session.mutex.lockUncancelable(io);
            defer session.mutex.unlock(io);
            session.observe(.mutex_acquired);
            const was_held = session.phase == .held;
            const committed_before = session.state.committed;
            const interrupted_before = session.state.interrupted;
            // An import's batches keep their own times; a host's append
            // after the publish, and the lines after it, take the clock.
            session.import_ts = ts_ms;
            diag.CloseTrace.begin("log_write");
            const last = try session.appendLocked(events, &sync_through);
            session.observe(.mutex_releasing);
            const live = session.phase == .live;
            const starts = startsTurn(events);
            // Walked in order, as a batch may end one turn and start the
            // next; a held import's batches credit no host, so only a
            // published session tracks it (D104, D110).
            var first_message = false;
            if (live) for (events) |event| switch (event) {
                .turn_started => session.turn_said = false,
                .item => |piece| if (!session.turn_said and isMessageType(session.env.options.message_types, piece.type)) {
                    session.turn_said = true;
                    if (!starts) first_message = true;
                },
                else => {},
            };
            break :blk Appended{
                .last_seq = last,
                .published = was_held and live,
                // Only a published session is in the index.
                .listing_changed = live and changesListing(events),
                .turn_started = live and starts,
                // A turn's end in the batch, or a count the batch moved, even
                // when the counts sit at the top of the range (RULES S6).
                .turn_ended = live and (endsTurn(events) or session.state.committed != committed_before or session.state.interrupted != interrupted_before),
                .first_message = first_message,
            };
        };
        if (sync_through) |seq| try session.syncThrough(seq);
        return result;
    }

    fn appendLocked(session: *Session, events: []const fold.Event, sync_through: *?u64) AppendError!u64 {
        switch (session.phase) {
            .closed => return error.SessionClosed,
            .failed => return session.appendFailedLocked(events, sync_through),
            .held, .live => {},
        }
        if (faultFromCode(session.sync_fault.load(.acquire))) |cause| {
            session.markFailed(cause);
            return cause;
        }
        if (events.len == 0) return session.state.last_seq;
        const gpa = session.env.gpa;
        try session.bodies.resize(gpa, events.len);
        const bodies = session.bodies.items;
        fold.plan(&session.state, events, bodies) catch |err| {
            if (!session.plantedItemOutsideTurn(events, bodies)) return err;
        };
        const ts = session.timestamp();
        switch (session.phase) {
            .held => if (session.import) try session.holdImport(bodies, ts) else {
                // Nothing exists on disk yet, so no blob can be referenced.
                if (hasBlobRefs(bodies)) return error.InvalidTransition;
                if (!hasTurnStart(bodies)) {
                    try session.hold(bodies, ts);
                } else {
                    // The publish syncs every line it writes.
                    try session.publish(bodies, ts);
                    try session.maybeSnapshot(&session.phase.live, bodies, ts);
                }
            },
            .live => |*live| {
                try session.checkBlobRefs(live, bodies);
                try session.writeBodies(live, bodies, ts, .host);
                try session.maybeSnapshot(live, bodies, ts);
                // `writeBodies` already folded `bodies`, so `open_turn` reflects them:
                // in-turn `set.usage` rides the next durability point, while
                // between-turn `set.usage` syncs at once (D126).
                if (needsSync(bodies) or (session.state.open_turn == null and hasUsageSet(bodies))) sync_through.* = session.state.last_seq;
            },
            .failed, .closed => unreachable,
        }
        return session.state.last_seq;
    }

    /// A failed session takes one more batch, and only when the disk failed
    /// it with a clean refusal: the open turn's cancel mark alone, which
    /// lands in the log's reserve and is synced, so a launch after a crash
    /// does not continue the turn (D117, `tests/tla/turn_cancel/TurnCancel.tla`
    /// FullDiskCancelKept). Every other batch gets the session's cause (D40).
    fn appendFailedLocked(session: *Session, events: []const fold.Event, sync_through: *?u64) AppendError!u64 {
        const cause = session.fault orelse error.Io;
        if (!session.cancel_room or events.len != 1 or events[0] != .turn_cancelling) return cause;
        const live = switch (session.phase) {
            .failed => |*maybe| if (maybe.*) |*live| live else return cause,
            else => unreachable,
        };
        // A sync that failed leaves the log's bytes unknown (D40).
        if (faultFromCode(session.sync_fault.load(.acquire)) != null) return cause;
        try session.bodies.resize(session.env.gpa, 1);
        fold.plan(&session.state, events, session.bodies.items) catch return cause;
        session.cancel_room = false;
        try session.writeBodies(live, session.bodies.items, session.timestamp(), .host);
        sync_through.* = session.state.last_seq;
        return session.state.last_seq;
    }

    /// Hooks only: the planted TurnLifecycle bug writes an item anyway.
    fn plantedItemOutsideTurn(session: *Session, events: []const fold.Event, bodies: []schema.Body) bool {
        if (!session.env.isPlanted(.accept_item_outside_turn)) return false;
        if (events.len != 1 or events[0] != .item or session.phase != .live) return false;
        bodies[0] = .{ .item = .{ .turn = session.state.last_turn, .type = events[0].item.type, .data = events[0].item.data } };
        return true;
    }

    /// Before the first turn, a batch without `turn_started` may only hold
    /// settings or input records; they wait in memory, already framed (seq 2 onward).
    fn hold(session: *Session, bodies: []const schema.Body, ts: u64) AppendError!void {
        for (bodies) |body| switch (body) {
            .set, .input_accepted, .input_delivered, .input_withdrawn => {},
            else => return error.InvalidTransition,
        };
        const gpa = session.env.gpa;
        const start = session.held.items.len;
        errdefer session.held.shrinkRetainingCapacity(start);
        for (bodies, 0..) |body, i| {
            try session.frame(&session.held, 2 + session.held_lines + i, ts, body);
        }
        for (bodies, 0..) |body, i| {
            try fold.apply(gpa, &session.state, 0, .{ .seq = 2 + session.held_lines + i, .offset = 0, .body = body, .continues = continuesTurn(session.env.options.continuation_types, body) });
        }
        session.held_lines += bodies.len;
    }

    /// Import only: frames a batch in `batch` behind line 1, which the first
    /// batch frames, so each line's offset is its offset in the log, and
    /// folds it. A blob it refers to must already be staged.
    fn holdImport(session: *Session, bodies: []const schema.Body, ts: u64) AppendError!void {
        const gpa = session.env.gpa;
        if (session.bounds.items.len == 0) {
            const created = session.created_ms orelse ts;
            try session.frameMarked(1, created, .{ .session_created = session.identity.created() });
            session.created_ms = created;
            session.addSnapshotBytes(.session_created, session.bounds.items[0]);
        }
        if (hasBlobRefs(bodies)) {
            const dir = session.staged orelse return error.InvalidTransition;
            try session.checkBlobRefsIn(dir, bodies);
        }
        const first: usize = session.bounds.items.len;
        const kept_bytes = session.batch.items.len;
        errdefer {
            session.batch.shrinkRetainingCapacity(kept_bytes);
            session.bounds.shrinkRetainingCapacity(first);
        }
        for (bodies, 0..) |body, i| try session.frameMarked(first + 1 + i, ts, body);
        for (bodies, 0..) |body, i| {
            try fold.apply(gpa, &session.state, 0, .{
                .seq = first + 1 + i,
                .offset = session.bounds.items[first + i - 1],
                .body = body,
                .continues = continuesTurn(session.env.options.continuation_types, body),
            });
        }
        session.addBatchSnapshotBytes(bodies, first);
        if (hasMessage(session.env.options.message_types, bodies)) session.moveTime(ts);
    }

    /// Import only (D59): writes every held line through the staged publish
    /// (one write, one fsync of the log, one rename), then a snapshot once
    /// the log is long enough, so the first resume reads little. The
    /// session is then live and writable under its lock.
    pub fn publishImport(session: *Session) AppendError!void {
        const io = session.env.s.io;
        session.mutex.lockUncancelable(io);
        defer session.mutex.unlock(io);
        if (!session.import or session.phase != .held or session.bounds.items.len < 2) return error.InvalidTransition;
        // Nothing is visible; later calls name the cause (D40).
        const live = session.stage(null) catch |err| {
            session.phase = .{ .failed = null };
            if (session.fault == null) session.fault = asIoFault(err);
            return err;
        };
        session.phase = .{ .live = live };
        session.written_seq.store(io, session.state.last_seq);
        session.setSyncFile(live.log.file, session.state.last_seq);
        // At the newest batch's time, so the log's times never go back.
        try session.maybeSnapshot(&session.phase.live, &.{}, session.timestamp());
        // With no message, the session's time is its created time, as a
        // read of the log gives it (D110).
        if (session.updated_ms == 0) session.updated_ms = session.created_ms orelse 0;
    }

    /// Import only: whether the batches still wait for `publishImport`.
    pub fn awaitsPublish(session: *Session) bool {
        const io = session.env.s.io;
        session.mutex.lockUncancelable(io);
        defer session.mutex.unlock(io);
        return session.import and session.phase == .held;
    }

    /// The first turn: stage the session in `.tmp/{id}`, make line 1
    /// durable, then rename it into place and sync the root, so a visible
    /// session always has a durable first line (`tests/tla/session_manager/Lifecycle.tla`).
    fn publish(session: *Session, bodies: []const schema.Body, ts: u64) AppendError!void {
        session.writeFirstTurn(bodies, ts) catch |err| {
            // Nothing is visible; later calls name the cause (D40).
            session.phase = .{ .failed = null };
            if (session.fault == null) session.fault = asIoFault(err);
            return err;
        };
    }

    fn writeFirstTurn(session: *Session, bodies: []const schema.Body, ts: u64) AppendError!void {
        const gpa = session.env.gpa;

        // Frame everything first: line 1, the held lines, then the batch.
        session.batch.clearRetainingCapacity();
        session.bounds.clearRetainingCapacity();
        const created = session.created_ms orelse ts;
        try session.frameMarked(1, created, .{ .session_created = session.identity.created() });
        session.created_ms = created;
        var at: usize = 0;
        while (at < session.held.items.len) {
            const nl = std.mem.findScalarPos(u8, session.held.items, at, '\n').?;
            try session.batch.appendSlice(gpa, session.held.items[at .. nl + 1]);
            try session.bounds.append(gpa, session.batch.items.len);
            at = nl + 1;
        }
        const first_batch_seq = 2 + session.held_lines;
        for (bodies, 0..) |body, i| try session.frameMarked(first_batch_seq + i, ts, body);

        const live = try session.stage(null);

        // Fold the batch; line 1 has no state and the held lines are folded.
        const held_count: usize = @intCast(session.held_lines);
        for (bodies, 0..) |body, i| {
            const line_index = 1 + held_count + i;
            try fold.apply(gpa, &session.state, 0, .{
                .seq = first_batch_seq + i,
                .offset = session.bounds.items[line_index - 1],
                .body = body,
                .continues = continuesTurn(session.env.options.continuation_types, body),
            });
        }
        // Line 1 and all held lines are non-`.item` (see `hold`).
        session.addSnapshotBytes(.session_created, session.bounds.items[held_count]);
        session.addBatchSnapshotBytes(bodies, 1 + held_count);
        session.phase = .{ .live = live };
        session.worked = true;
        // A first turn with no message lists at the created time, as an
        // import and a resume give it (D20, D110).
        if (hasMessage(session.env.options.message_types, bodies)) session.moveTime(ts) else session.updated_ms = created;
        session.held.clearAndFree(gpa);
        session.held_lines = 0;
        session.written_seq.store(session.env.s.io, session.state.last_seq);
        session.setSyncFile(live.log.file, session.state.last_seq);
    }

    /// The staged publish shared by the first turn and fork: `.tmp/{id}`,
    /// the lines framed in `session.batch`, blobs linked from a fork's
    /// source, a synced log, the lock, a synced folder, the rename into
    /// place, and a synced root. Only then is the session visible, always
    /// with a durable first line (`tests/tla/session_manager/Lifecycle.tla`).
    fn stage(session: *Session, source_blobs: ?storage.Dir) AppendError!Live {
        const env = session.env;
        const s = env.s;
        const tmp = s.ensureDir(env.root, ".tmp") catch |io_err| return storage.ioFault(io_err);
        defer s.closeDir(tmp);
        // An import that staged blobs already has its folder.
        const dir = if (session.staged) |staged| staged else try session.makeStaging(tmp);
        session.staged = null;
        errdefer s.closeDir(dir);
        {
            const blobs = s.ensureDir(dir, "blobs") catch |io_err| return storage.ioFault(io_err);
            defer s.closeDir(blobs);
            if (source_blobs) |source| {
                try session.linkBlobs(source, blobs);
                s.syncDir(blobs) catch |io_err| return storage.ioFault(io_err);
            }
        }
        var log = Log.create(s, dir, "log.jsonl", .{}) catch |io_err| return storage.ioFault(io_err);
        errdefer log.close();
        session.writeFramed(&log, 1, .header, .keep_reserve) catch |io_err| return storage.ioFault(io_err);

        const rename_first = env.isPlanted(.rename_before_fsync);
        if (rename_first) try session.publishRename(tmp);
        s.sync(log.file) catch |io_err| return storage.ioFault(io_err);
        session.observe(.publish_synced);
        const lock = s.createFile(dir, "lock") catch |io_err| return storage.ioFault(io_err);
        errdefer s.closeFile(lock);
        if (!(s.tryLock(lock) catch |io_err| return storage.ioFault(io_err))) return error.Io;
        s.writeLockPid(lock, currentPid());
        s.syncDir(dir) catch |io_err| return storage.ioFault(io_err);
        if (!rename_first) try session.publishRename(tmp);
        s.syncDir(env.root) catch |io_err| return storage.ioFault(io_err);
        session.observe(.published);
        return .{ .dir = dir, .log = log, .lock = lock };
    }

    /// Makes and opens `.tmp/{id}`, clearing a crashed attempt's leftover.
    fn makeStaging(session: *Session, tmp: storage.Dir) AppendError!storage.Dir {
        const s = session.env.s;
        const id_ = session.identity.id;
        s.makeDir(tmp, id_) catch |err| switch (err) {
            // A leftover from a crashed attempt with the same id (an import).
            error.AlreadyExists => {
                s.deleteTree(tmp, id_) catch |io_err| return storage.ioFault(io_err);
                s.makeDir(tmp, id_) catch |io_err| return storage.ioFault(io_err);
            },
            else => |io_err| return storage.ioFault(io_err),
        };
        session.observe(.made_tmp);
        return s.openDir(tmp, id_) catch |io_err| return storage.ioFault(io_err);
    }

    /// Import only, under `mutex`: the staged folder's `blobs`, made with
    /// the folder on first use. The caller closes it.
    fn stagedBlobs(session: *Session) AppendError!storage.Dir {
        const s = session.env.s;
        const staged = session.staged orelse blk: {
            const tmp = s.ensureDir(session.env.root, ".tmp") catch |io_err| return storage.ioFault(io_err);
            defer s.closeDir(tmp);
            const made = try session.makeStaging(tmp);
            session.staged = made;
            break :blk made;
        };
        return s.ensureDir(staged, "blobs") catch |io_err| return storage.ioFault(io_err);
    }

    /// Hard-links every blob of a fork's source (D6), copying when a link
    /// is refused, for example across file systems.
    fn linkBlobs(session: *Session, source: storage.Dir, target: storage.Dir) AppendError!void {
        const s = session.env.s;
        var skipped_one = false;
        var listing = s.list(source);
        while (listing.next() catch |io_err| return storage.ioFault(io_err)) |entry| {
            if (entry.kind != .file or !schema.validBlobHash(entry.name)) continue;
            if (session.env.isPlanted(.fork_skips_blob_link) and !skipped_one) {
                skipped_one = true;
                continue;
            }
            s.link(source, entry.name, target, entry.name) catch |err| switch (err) {
                error.AlreadyExists => {},
                error.NoSpace => return error.NoSpaceLeft,
                else => try copyBlob(session.env, source, target, entry.name),
            };
        }
    }

    /// Stores `bytes` as a blob of this session and returns its name, the
    /// SHA-256 hash (D6). Returns only once the blob and its name are
    /// durable: a line referring to it may become durable through any later
    /// fsync, including one another thread starts. Storing the same bytes
    /// again costs one stat.
    pub fn putBlob(session: *Session, bytes: []const u8) AppendError![schema.blob_hash_len]u8 {
        if (bytes.len > max_blob_bytes) return error.TooLarge;
        return session.storeBlob(.{ .bytes = bytes });
    }

    /// As `putBlob`, for the first `len` bytes of `file`, an open file
    /// outside the session such as a command's output spool. They are
    /// copied in chunks, so the body is never whole in memory (D44).
    pub fn putBlobFile(session: *Session, file: std.Io.File, len: u64) AppendError![schema.blob_hash_len]u8 {
        if (len > max_blob_bytes) return error.TooLarge;
        return session.storeBlob(.{ .file = .{ .file = file, .len = len } });
    }

    const BlobSource = union(enum) {
        bytes: []const u8,
        file: struct { file: std.Io.File, len: u64 },
    };

    const blob_copy_chunk_bytes = 256 * 1024;

    fn storeBlob(session: *Session, source: BlobSource) AppendError![schema.blob_hash_len]u8 {
        const env = session.env;
        const s = env.s;
        const io = s.io;
        // Hold the mutex only to check the phase and borrow the folder.
        const dir = blk: {
            session.mutex.lockUncancelable(io);
            defer session.mutex.unlock(io);
            // A sync that failed outside the mutex fails the session for
            // every later call, as `appendLocked` does (D40).
            switch (session.phase) {
                .held, .live => if (faultFromCode(session.sync_fault.load(.acquire))) |cause| {
                    session.markFailed(cause);
                    return cause;
                },
                .failed, .closed => {},
            }
            switch (session.phase) {
                .live => |live| break :blk s.openDir(live.dir, "blobs") catch |io_err| return storage.ioFault(io_err),
                // An import stages its blobs before its one publish (D59).
                .held => if (session.import) break :blk try session.stagedBlobs() else return error.InvalidTransition,
                .failed => return session.fault orelse error.Io,
                .closed => return error.SessionClosed,
            }
        };
        defer s.closeDir(dir);
        // Bytes in hand name themselves before any write; a file is named
        // once copied.
        const known: ?[schema.blob_hash_len]u8 = switch (source) {
            .bytes => |bytes| schema.blobHash(bytes),
            .file => null,
        };
        if (known) |hash| if (s.stat(dir, &hash)) |_| return hash else |_| {};
        var suffix: [8]u8 = undefined;
        io.random(&suffix);
        const tmp_name = ".pending.".* ++ std.fmt.bytesToHex(suffix, .lower) ++ ".tmp".*;
        const name: []const u8 = &tmp_name;
        const file = s.createReadOnlyFile(dir, name) catch |io_err| return storage.ioFault(io_err);
        var renamed = false;
        // Best-effort cleanup of the pending temp file on failure.
        defer if (!renamed) s.deleteFile(dir, name) catch {};
        var file_open = true;
        defer if (file_open) s.closeFile(file);
        const hash = switch (source) {
            .bytes => |bytes| blk: {
                s.writeAt(file, bytes, 0) catch |io_err| return storage.ioFault(io_err);
                break :blk known.?;
            },
            .file => |from| try copyBlobFrom(env, file, from.file, from.len),
        };
        if (known == null) if (s.stat(dir, &hash)) |_| {
            // The temp copy is discarded unpublished; close without counting it
            // as an unsynced durable write, then the defer deletes it (RULES S6).
            s.closeDerived(file);
            file_open = false;
            return hash;
        } else |_| {};
        s.sync(file) catch |io_err| return storage.ioFault(io_err);
        s.closeFile(file);
        file_open = false;
        s.rename(dir, name, dir, &hash) catch |io_err| return storage.ioFault(io_err);
        renamed = true;
        s.syncDir(dir) catch |io_err| return storage.ioFault(io_err);
        return hash;
    }

    /// Every blob an item or a setting refers to must already exist in this
    /// session (`tests/tla/session_manager/Fork.tla` `RefsExist`).
    fn checkBlobRefs(session: *Session, live: *Live, bodies: []const schema.Body) AppendError!void {
        if (!hasBlobRefs(bodies)) return;
        try session.checkBlobRefsIn(live.dir, bodies);
    }

    /// As `checkBlobRefs`, in the session folder `folder`: the live one, or
    /// an import's staged one.
    fn checkBlobRefsIn(session: *Session, folder: storage.Dir, bodies: []const schema.Body) AppendError!void {
        const s = session.env.s;
        const dir = s.openDir(folder, "blobs") catch |io_err| return storage.ioFault(io_err);
        defer s.closeDir(dir);
        for (bodies) |body| for (body.blobRefs()) |hash| {
            if (!schema.validBlobHash(hash)) return error.InvalidTransition;
            _ = s.stat(dir, hash) catch return error.InvalidTransition;
        };
    }

    fn publishRename(session: *Session, tmp: storage.Dir) AppendError!void {
        session.env.s.rename(tmp, session.identity.id, session.env.root, session.identity.id) catch |io_err| return storage.ioFault(io_err);
        session.observe(.renamed);
    }

    /// Frames `bodies` at the end of the live log, writes them, and folds them.
    fn writeBodies(session: *Session, live: *Live, bodies: []const schema.Body, ts: u64, cause: Cause) AppendError!void {
        const gpa = session.env.gpa;
        const first_seq = live.log.next_seq;
        // Every line written must read back, so the batch's last seq stays
        // at most `max_seq`; a log with no room left takes no more lines
        // (RULES S6).
        if (first_seq > schema.max_seq or bodies.len > schema.max_seq - first_seq + 1) return error.TooLarge;
        const base = live.log.end;
        session.batch.clearRetainingCapacity();
        session.bounds.clearRetainingCapacity();
        for (bodies, 0..) |body, i| try session.frameMarked(first_seq + i, ts, body);
        const mark = isCancelMark(bodies);
        session.writeFramed(&live.log, first_seq, cause, if (mark) .may_use_reserve else .keep_reserve) catch |err| {
            // Refused before it touched the file: the log is whole, and the
            // open turn's mark still fits in its reserve (D117). Read before
            // `markFailed`, which moves the phase and so `live` with it.
            const clean = err == error.NoSpace and live.log.status == .open and !mark;
            // A write that tore is cut back to where its batch began, so a
            // later open finds none of the batch's lines: a prompt's item
            // never lands without its delivered marker (D123,
            // `tests/tla/session/AcceptedInput.tla` FailDelivery). A cut
            // that fails too leaves the log down, and the next open cuts
            // only the torn last line, as before.
            if (live.log.status != .open) _ = live.log.cutBack();
            const fault = storage.ioFault(err);
            session.markFailed(fault);
            if (clean) session.cancel_room = true;
            return fault;
        };
        const fork_seq = session.identity.forkSeq();
        for (bodies, 0..) |body, i| {
            const offset = base + if (i == 0) 0 else session.bounds.items[i - 1];
            try fold.apply(gpa, &session.state, fork_seq, .{ .seq = first_seq + i, .offset = offset, .body = body, .continues = continuesTurn(session.env.options.continuation_types, body) });
        }
        session.addBatchSnapshotBytes(bodies, 0);
        session.wroteBodies(bodies, ts, cause);
        session.written_seq.store(session.env.s.io, session.state.last_seq);
    }

    /// Writes `session.batch` (lines ending at `session.bounds`) in one
    /// append, observed or not, so traced runs and crash matrices see the
    /// write pattern production has. An observer then sees each line; a
    /// tracer reading the disk bounds its view by the line's seq.
    fn writeFramed(session: *Session, log: *Log, first_seq: u64, cause: Cause, room: Log.Room) log_mod.AppendError!void {
        try log.append(session.batch.items, session.bounds.items.len, room);
        if (!session.observing()) return;
        var start: usize = 0;
        for (session.bounds.items, 0..) |end, i| {
            const line = session.batch.items[start..end];
            const header = log_mod.checkLine(line) catch return error.Io;
            // In a publish only line 1 is the header; the held and batch
            // lines after it come from the host.
            const line_cause: Cause = if (cause != .header) cause else if (i == 0) .header else .host;
            session.observe(.{ .wrote_line = .{ .seq = first_seq + i, .kind = header.kind.?, .cause = line_cause } });
            start = end;
        }
    }

    fn addSnapshotBytes(session: *Session, kind: ?schema.Kind, line_len: usize) void {
        session.snapshot_bytes +|= snapshotWeight(session.env.options.snapshot_every_bytes, kind, line_len);
    }

    fn addBatchSnapshotBytes(session: *Session, bodies: []const schema.Body, first_index: usize) void {
        for (bodies, 0..) |body, i| {
            const idx = first_index + i;
            const prev_end = if (idx == 0) 0 else session.bounds.items[idx - 1];
            session.addSnapshotBytes(std.meta.activeTag(body), session.bounds.items[idx] - prev_end);
        }
    }

    fn maybeSnapshot(session: *Session, live: *Live, bodies: []const schema.Body, ts: u64) AppendError!void {
        var compacted = false;
        for (bodies) |body| {
            if (body == .compacted) compacted = true;
        }
        if (!compacted and session.snapshot_bytes < session.env.options.snapshot_every_bytes) return;
        try session.writeCacheSnapshot(live, ts);
        // Written, skipped, or cut back: the next one waits as long again.
        session.snapshot_bytes = 0;
    }

    /// Whether the session names any child, and where a read of its report
    /// lines may start (D115), without copying the state.
    pub fn reportsStart(session: *Session) ReportsStart {
        const io = session.env.s.io;
        session.mutex.lockUncancelable(io);
        defer session.mutex.unlock(io);
        const from: ?Cursor = if (session.state.reports_from) |kept| .{ .offset = kept.offset, .seq = kept.seq } else null;
        return .{ .has_children = session.state.children.items.len > 0, .from = from };
    }

    /// Keeps `from` as where a read of the report lines may start, when it
    /// is past the line kept and past the fork point, and writes a snapshot
    /// that holds it, as a cache (D115). The host names a line before which
    /// no work it started is open and no report is owed.
    pub fn keepReportsFrom(session: *Session, from: Cursor) AppendError!void {
        const io = session.env.s.io;
        session.mutex.lockUncancelable(io);
        defer session.mutex.unlock(io);
        const live = switch (session.phase) {
            .live => |*live| live,
            else => return,
        };
        if (from.seq < 2 or from.seq > session.state.last_seq or from.seq <= session.identity.forkSeq()) return;
        if (session.state.reports_from) |kept| if (kept.seq >= from.seq) return;
        session.state.reports_from = .{ .offset = from.offset, .seq = from.seq };
        try session.writeCacheSnapshot(live, session.timestamp());
    }

    /// Forgets `place`, the place kept for the report lines, when the host
    /// found that it starts no line and read them from line 1, so the next
    /// place the host keeps replaces it (D115, `ResumeSnapshot.tla`
    /// `UnreadMarkReplaced`). Writes nothing: a snapshot written before
    /// then holds no place, which reads from line 1 too.
    pub fn forgetReportsFrom(session: *Session, place: Cursor) void {
        const io = session.env.s.io;
        session.mutex.lockUncancelable(io);
        defer session.mutex.unlock(io);
        const kept = session.state.reports_from orelse return;
        if (kept.seq != place.seq or kept.offset != place.offset) return;
        session.state.reports_from = null;
    }

    /// Writes a snapshot of the state folded so far, as a cache: after an
    /// append's or an import's batch, the one an open writes for what an
    /// older one lacked (D114), and the one that keeps where the report
    /// lines may be read from (D115). One that does not fit in a line is
    /// skipped and reported, and a write that fails is cut back to where it
    /// began and reported. The session goes on as if it was never tried: the
    /// batch already written stands, the session keeps what it found, and a
    /// later snapshot writes it. Fails only when the cut fails too, since
    /// the log's end is then unknown.
    fn writeCacheSnapshot(session: *Session, live: *Live, ts: u64) AppendError!void {
        const gpa = session.env.gpa;
        const seq = live.log.next_seq;
        if (seq > schema.max_seq) return;
        var encoded: std.ArrayList(u8) = .empty;
        defer encoded.deinit(gpa);
        const body = try session.snapshotBody(&encoded);
        session.batch.clearRetainingCapacity();
        session.bounds.clearRetainingCapacity();
        session.frameMarked(seq, ts, body) catch |err| switch (err) {
            error.TooLarge => return diag.report(session.env.diagnostics, .{
                .kind = .snapshot_skipped,
                .session_id = session.identity.id,
                .count = encoded.items.len,
            }),
            else => |other| return other,
        };
        const offset = live.log.end;
        session.writeFramed(&live.log, seq, .snapshot, .keep_reserve) catch |err| {
            // A snapshot the disk had no room for touched nothing (D117).
            if (live.log.status != .open and !live.log.cutBack()) {
                const fault = storage.ioFault(err);
                session.markFailed(fault);
                return fault;
            }
            diag.report(session.env.diagnostics, .{
                .kind = .snapshot_write_failed,
                .session_id = session.identity.id,
                .count = session.batch.items.len,
                .err = @errorName(err),
            });
            return;
        };
        try fold.apply(gpa, &session.state, session.identity.forkSeq(), .{ .seq = seq, .offset = offset, .body = body, .continues = false });
        session.wroteBodies(&.{body}, ts, .snapshot);
        session.written_seq.store(session.env.s.io, session.state.last_seq);
        session.snapshot_bytes = 0;
    }

    /// A snapshot of the state folded so far. The body borrows `encoded`.
    fn snapshotBody(session: *Session, encoded: *std.ArrayList(u8)) error{OutOfMemory}!schema.Body {
        const gpa = session.env.gpa;
        if (session.env.isPlanted(.snapshot_drops_field)) {
            var copy = try session.state.clone(gpa);
            defer copy.deinit(gpa);
            if (copy.prefs) |p| gpa.free(p);
            copy.prefs = null;
            try fold.encodeState(gpa, encoded, &copy);
        } else {
            try fold.encodeState(gpa, encoded, &session.state);
        }
        return .{ .snapshot = .{
            .covers_seq = session.state.last_seq,
            .state = encoded.items,
            .compaction_offset = session.state.compaction_offset,
        } };
    }

    fn frame(session: *Session, out: *std.ArrayList(u8), seq: u64, ts: u64, body: schema.Body) AppendError!void {
        const gpa = session.env.gpa;
        var fields: std.ArrayList(u8) = .empty;
        defer fields.deinit(gpa);
        try schema.appendBody(gpa, &fields, body);
        log_mod.appendLine(gpa, out, schema.first_version, seq, ts, std.meta.activeTag(body), fields.items) catch |err| switch (err) {
            error.TooLarge => return error.TooLarge,
            error.OutOfMemory => return error.OutOfMemory,
        };
    }

    fn frameMarked(session: *Session, seq: u64, ts: u64, body: schema.Body) AppendError!void {
        try session.frame(&session.batch, seq, ts, body);
        try session.bounds.append(session.env.gpa, session.batch.items.len);
    }

    /// `frameMarked`, then folds the line, as `copyFolded` folds each line
    /// it copies.
    fn frameFolded(session: *Session, seq: u64, ts: u64, body: schema.Body, fork_seq: u64) AppendError!void {
        const start = session.batch.items.len;
        try session.frameMarked(seq, ts, body);
        try fold.apply(session.env.gpa, &session.state, fork_seq, .{ .seq = seq, .offset = start, .body = body, .continues = continuesTurn(session.env.options.continuation_types, body) });
        session.addSnapshotBytes(std.meta.activeTag(body), session.batch.items.len - start);
    }

    /// Returns once every line written so far is synced, so a request fx
    /// sends next never gets ahead of the log that holds its prompt
    /// (`RULES.md` H1). A held session has nothing on disk, and its publish
    /// syncs every line it writes (D2).
    pub fn syncWritten(session: *Session) AppendError!void {
        const io = session.env.s.io;
        const seq = blk: {
            session.mutex.lockUncancelable(io);
            defer session.mutex.unlock(io);
            switch (session.phase) {
                .live => break :blk session.state.last_seq,
                .held => return,
                .closed => return error.SessionClosed,
                .failed => return session.fault orelse error.Io,
            }
        };
        try session.syncThrough(seq);
    }

    /// Returns once every line through `seq` is synced. Runs outside
    /// `mutex`, so appends from other threads continue during the fsync;
    /// one fsync covers every line written before it started.
    fn syncThrough(session: *Session, seq: u64) AppendError!void {
        diag.CloseTrace.begin("log_sync");
        const io = session.env.s.io;
        session.sync_mutex.lockUncancelable(io);
        defer session.sync_mutex.unlock(io);
        if (session.synced_seq >= seq) return;
        // A sync that failed while this call waited for the mutex leaves
        // its bytes unknown, so this call reports that cause and does not
        // sync again (D40).
        if (faultFromCode(session.sync_fault.load(.acquire))) |cause| return cause;
        const file = session.sync_file orelse return error.SessionClosed;
        const target = session.written_seq.load(io);
        std.debug.assert(target >= seq);
        session.env.s.sync(file) catch |err| {
            const fault = storage.ioFault(err);
            // Only the first cause is kept; a later failure changes nothing.
            _ = session.sync_fault.cmpxchgStrong(@backingInt(FaultCode.none), @backingInt(faultCode(fault)), .release, .monotonic);
            return fault;
        };
        session.synced_seq = target;
    }

    fn setSyncFile(session: *Session, file: ?storage.File, synced: u64) void {
        const io = session.env.s.io;
        session.sync_mutex.lockUncancelable(io);
        defer session.sync_mutex.unlock(io);
        session.sync_file = file;
        session.synced_seq = synced;
    }

    /// The fault every later write reports, once a write or sync failed the
    /// session (D40); null while it can still be written.
    pub fn failedCause(session: *Session) ?storage.IoFault {
        const io = session.env.s.io;
        session.mutex.lockUncancelable(io);
        defer session.mutex.unlock(io);
        return switch (session.phase) {
            .failed => session.fault orelse error.Io,
            // A closed session reports `SessionClosed`, even when its close's
            // own sync failed, so no fault is left to name.
            .closed => null,
            .held, .live => faultFromCode(session.sync_fault.load(.acquire)),
        };
    }

    /// Fails a live session with `cause`; the first cause is the one kept.
    /// It moves `session.phase` from `.live` to `.failed`, so a pointer into
    /// the live arm, such as a `*Live` or its `*Log`, names the old arm
    /// after it: a caller reads what it needs first and returns, as
    /// `writeBodies` and `writeCacheSnapshot` do, or reads `session.phase`
    /// again, as `closeLocked` does.
    fn markFailed(session: *Session, cause: storage.IoFault) void {
        switch (session.phase) {
            .live => |live| session.phase = .{ .failed = live },
            else => {},
        }
        if (session.fault == null) session.fault = cause;
    }

    fn timestamp(session: *const Session) u64 {
        return session.import_ts orelse session.env.nowMs();
    }

    fn observing(session: *const Session) bool {
        return if (hooks) session.env.observer != null else false;
    }

    fn observe(session: *Session, what: Observed) void {
        if (hooks) {
            const observer = session.env.observer orelse return;
            observer.notify(observer.context, session, what);
        }
    }

    /// Ends the session: an open turn is interrupted, `closed` is appended
    /// and synced, and the flock is released. Later calls get SessionClosed.
    /// Calling it again does nothing. The handle stays valid until `destroy`.
    fn close(session: *Session) AppendError!void {
        _ = try session.closeReport();
    }

    /// `close`, returning whether the session exists on disk (it was
    /// published) and this call closed it.
    pub fn closeReport(session: *Session) AppendError!bool {
        diag.CloseTrace.begin("session_lock");
        const io = session.env.s.io;
        session.mutex.lockUncancelable(io);
        defer session.mutex.unlock(io);
        // A sync that failed outside the mutex fails the session first, so
        // the close neither writes after the unknown bytes nor syncs them
        // again (D40).
        if (session.phase == .live) {
            if (faultFromCode(session.sync_fault.load(.acquire))) |cause| session.markFailed(cause);
        }
        const was_live = session.phase == .live;
        try session.closeLocked();
        return was_live;
    }

    fn closeLocked(session: *Session) AppendError!void {
        if (session.phase != .live) diag.CloseTrace.begin("log_release");
        switch (session.phase) {
            .closed => return,
            .held => {
                if (session.held_lines > 0) diag.report(session.env.diagnostics, .{
                    .kind = .held_lines_dropped,
                    .session_id = session.identity.id,
                    .count = session.held_lines,
                });
                session.held.clearAndFree(session.env.gpa);
                session.held_lines = 0;
                // An unpublished import's staging stays for the next
                // attempt's publish to clear.
                if (session.staged) |staged| session.env.s.closeDir(staged);
                session.staged = null;
                session.phase = .closed;
            },
            .failed => |*maybe_live| {
                if (maybe_live.*) |*live| {
                    live.log.releaseReserve();
                    session.env.s.clearLockPid(live.lock);
                    session.release(live.*);
                }
                session.phase = .closed;
            },
            .live => |*live| {
                var result: AppendError!void = {};
                var bodies_buffer: [2]schema.Body = undefined;
                var n: usize = 0;
                if (session.state.open_turn) |turn| {
                    bodies_buffer[n] = .{ .turn_interrupted = .{ .turn = turn, .reason = endReason(&session.state, .closed) } };
                    n += 1;
                }
                bodies_buffer[n] = .closed;
                n += 1;
                diag.CloseTrace.begin("log_write");
                if (session.writeBodies(live, bodies_buffer[0..n], session.timestamp(), .close)) {
                    session.observe(.closed);
                    result = session.syncThrough(session.state.last_seq);
                } else |err| result = err;
                diag.CloseTrace.begin("log_release");
                const resources = switch (session.phase) {
                    .live => |*l| l,
                    .failed => |*l| &l.*.?,
                    else => unreachable,
                };
                // Before the stamp: the cut that gives back the reserve
                // moves the log's time (D117).
                resources.log.releaseReserve();
                // The entry a close writes describes the log as the close
                // leaves it, so its stamp is taken now, while the file is
                // still open (D107). A failed close keeps whatever the last
                // write left, which is the truth about this log. The arm is
                // read after the switch, because a failed write moves the
                // session from `.live` to `.failed`.
                session.closed_log = stampOfLog(session.env.s, resources.log.file);
                session.env.s.clearLockPid(resources.lock);
                session.release(resources.*);
                session.phase = .closed;
                return result;
            },
        }
    }

    fn release(session: *Session, live: Live) void {
        const s = session.env.s;
        session.setSyncFile(null, session.synced_seq);
        var log = live.log;
        s.unlock(live.lock);
        session.observe(.unlocked);
        s.closeFile(live.lock);
        log.close();
        s.closeDir(live.dir);
    }

    /// Releases the lock and files without writing anything, as a process
    /// crash would, then frees the handle. Used when `openResume` fails
    /// midway, and by tests to simulate a crash.
    pub fn abandon(session: *Session) void {
        switch (session.phase) {
            .live => |live| session.release(live),
            .failed => |maybe_live| if (maybe_live) |live| session.release(live),
            .held, .closed => {},
        }
        session.phase = .closed;
        session.destroy();
    }

    /// Frees the handle. The session must be closed, and no other thread
    /// may still be using it.
    pub fn destroy(session: *Session) void {
        std.debug.assert(session.phase == .closed);
        const gpa = session.env.gpa;
        session.identity.deinit(gpa);
        session.state.deinit(gpa);
        session.held.deinit(gpa);
        session.batch.deinit(gpa);
        session.bounds.deinit(gpa);
        session.bodies.deinit(gpa);
        gpa.destroy(session);
    }
};

/// Blobs above this size are refused; the adapter keeps fx's own, smaller limits.
pub const max_blob_bytes: usize = 512 << 20;

/// An I/O fault as one byte, so a sync on another thread can hand its cause
/// to the next append through an atomic.
const FaultCode = enum(u8) { none, io, no_space, access_denied, read_only, too_big };

fn faultCode(fault: storage.IoFault) FaultCode {
    return switch (fault) {
        error.Io => .io,
        error.NoSpaceLeft => .no_space,
        error.AccessDenied => .access_denied,
        error.ReadOnlyFileSystem => .read_only,
        error.FileTooBig => .too_big,
    };
}

/// The I/O fault an append failed with, if it was one.
fn asIoFault(err: AppendError) ?storage.IoFault {
    return switch (err) {
        error.Io => error.Io,
        error.NoSpaceLeft => error.NoSpaceLeft,
        error.AccessDenied => error.AccessDenied,
        error.ReadOnlyFileSystem => error.ReadOnlyFileSystem,
        error.FileTooBig => error.FileTooBig,
        else => null,
    };
}

fn faultFromCode(code: u8) ?storage.IoFault {
    return switch (std.enums.fromInt(FaultCode, code) orelse .io) {
        .none => null,
        .io => error.Io,
        .no_space => error.NoSpaceLeft,
        .access_denied => error.AccessDenied,
        .read_only => error.ReadOnlyFileSystem,
        .too_big => error.FileTooBig,
    };
}

test "a fault code round trips every I/O fault, and none is no fault" {
    const faults = [_]storage.IoFault{ error.Io, error.NoSpaceLeft, error.AccessDenied, error.ReadOnlyFileSystem, error.FileTooBig };
    for (faults) |fault| try std.testing.expectEqual(fault, faultFromCode(@backingInt(faultCode(fault))).?);
    try std.testing.expectEqual(@as(?storage.IoFault, null), faultFromCode(@backingInt(FaultCode.none)));
}

/// Weighted bytes `line_len` contributes toward `snapshot_every_bytes`.
/// Non-`.item` and unknown kinds count in full; each `.item` line is capped at
/// `@max(1, every / 4)` so a single large item cannot trigger a snapshot alone.
fn snapshotWeight(every: u64, kind: ?schema.Kind, line_len: usize) u64 {
    const len: u64 = @intCast(line_len);
    return if (kind == .item) @min(len, @max(1, every / 4)) else len;
}

fn hasBlobRefs(bodies: []const schema.Body) bool {
    for (bodies) |body| {
        if (body.blobRefs().len > 0) return true;
    }
    return false;
}

/// Copies the first `len` bytes of `from` into `to` in chunks and returns
/// their blob name. A source shorter than `len` is an I/O failure.
fn copyBlobFrom(env: *const Env, to: storage.File, from: std.Io.File, len: u64) AppendError![schema.blob_hash_len]u8 {
    const s = env.s;
    const buffer = try env.gpa.alloc(u8, @intCast(@min(len, Session.blob_copy_chunk_bytes)));
    defer env.gpa.free(buffer);
    var hasher = std.crypto.hash.sha2.Sha256.init(.{});
    var offset: u64 = 0;
    while (offset < len) {
        const want: usize = @intCast(@min(len - offset, buffer.len));
        const got = from.readPositional(s.io, &.{buffer[0..want]}, offset) catch return error.Io;
        if (got == 0) return error.Io;
        hasher.update(buffer[0..got]);
        s.writeAt(to, buffer[0..got], offset) catch |io_err| return storage.ioFault(io_err);
        offset += got;
    }
    var digest: [32]u8 = undefined;
    hasher.final(&digest);
    return std.fmt.bytesToHex(digest, .lower);
}

/// The copy fallback when a hard link is refused: the copy is synced
/// before the folder is.
fn copyBlob(env: *const Env, source: storage.Dir, target: storage.Dir, name: []const u8) AppendError!void {
    const s = env.s;
    const gpa = env.gpa;
    const from = s.openFile(source, name, .read_only) catch |io_err| return storage.ioFault(io_err);
    defer s.closeFile(from);
    const len = s.length(from) catch |io_err| return storage.ioFault(io_err);
    if (len > max_blob_bytes) return error.Io;
    const bytes = try gpa.alloc(u8, @intCast(len));
    defer gpa.free(bytes);
    if ((s.readAt(from, bytes, 0) catch |io_err| return storage.ioFault(io_err)) != bytes.len) return error.Io;
    const to = s.createReadOnlyFile(target, name) catch |io_err| return storage.ioFault(io_err);
    defer s.closeFile(to);
    s.writeAt(to, bytes, 0) catch |io_err| return storage.ioFault(io_err);
    s.sync(to) catch |io_err| return storage.ioFault(io_err);
}

/// Whether a line records work in the session: a turn's start or end, or an
/// item in a turn. `closed`, snapshots, settings, and the crash repair a
/// later open writes are not. It credits the host that wrote it for `-c`
/// (D104); only a message moves the session's time (D110).
fn isActivity(body: schema.Body) bool {
    return switch (body) {
        .turn_interrupted => |interrupted| interrupted.reason != .crash,
        else => isActivityKind(body),
    };
}

/// `isActivity` for every kind but `turn_interrupted`, which needs its reason.
fn isActivityKind(kind: schema.Kind) bool {
    return switch (kind) {
        .turn_started, .item, .turn_committed, .turn_cancelling => true,
        else => false,
    };
}

fn changesListing(events: []const fold.Event) bool {
    for (events) |event| switch (event) {
        .set => |s| if (s.key == .title or s.key == .workspace or s.key == .language) return true,
        else => {},
    };
    return false;
}

/// Whether a line is a message: an item whose type the host named as one
/// (D110). Turn lines, tool calls, recovery notes, the crash repair and the
/// `turn_started` a resume writes to send a cut-off turn again are not, so
/// none of them moves a session's time or its place in the list.
fn isMessage(message_types: []const []const u8, body: schema.Body) bool {
    return switch (body) {
        .item => |piece| isMessageType(message_types, piece.type),
        else => false,
    };
}

/// Whether a line is an item that marks its turn as continuing an earlier
/// one (D111).
fn continuesTurn(continuation_types: []const []const u8, body: schema.Body) bool {
    return switch (body) {
        .item => |piece| isMessageType(continuation_types, piece.type),
        else => false,
    };
}

fn isMessageType(message_types: []const []const u8, item_type: []const u8) bool {
    for (message_types) |name| {
        if (std.mem.eql(u8, name, item_type)) return true;
    }
    return false;
}

fn hasMessage(message_types: []const []const u8, bodies: []const schema.Body) bool {
    for (bodies) |body| {
        if (isMessage(message_types, body)) return true;
    }
    return false;
}

fn hasActivity(bodies: []const schema.Body) bool {
    for (bodies) |body| {
        if (isActivity(body)) return true;
    }
    return false;
}

fn endsTurn(events: []const fold.Event) bool {
    for (events) |event| switch (event) {
        .turn_committed, .turn_interrupted => return true,
        else => {},
    };
    return false;
}

fn startsTurn(events: []const fold.Event) bool {
    for (events) |event| {
        if (event == .turn_started) return true;
    }
    return false;
}

/// The batch is the open turn's cancel mark alone, the one batch the log's
/// reserve takes on a full disk (D117).
fn isCancelMark(bodies: []const schema.Body) bool {
    return bodies.len == 1 and bodies[0] == .turn_cancelling;
}

fn hasTurnStart(bodies: []const schema.Body) bool {
    for (bodies) |body| {
        if (body == .turn_started) return true;
    }
    return false;
}

/// Durability points (`tests/tla/session_manager/system-design.md` "Durable State And Schema").
fn needsSync(bodies: []const schema.Body) bool {
    for (bodies) |body| switch (body) {
        // A cancel mark is synced before fx says the turn is cancelled (D108).
        // `compacted` is synced directly rather than riding a later `set.usage` (D126).
        .turn_committed, .turn_interrupted, .turn_cancelling, .compacted, .child_spawned, .child_finished => return true,
        // fx removes the side folder only once the move is durable (D47).
        // Compactor records need no sync of their own: the compaction line
        // that cites them comes later in the log, which keeps a prefix (D50).
        // In-turn `set.usage` stays unsynced; between-turn `set.usage` syncs
        // in `appendLocked` once `open_turn == null` (D126).
        .set => |s| switch (s.key) {
            .permissions, .moved_files => return true,
            .prefs, .title, .usage, .workspace, .language, .client_prompt, .tool_identities, .compaction_records, .v1_source => {},
        },
        // Accepted input records stay unsynced on the input path; a process crash keeps written bytes,
        // and the turn syncs them before its request leaves (`syncWritten`).
        .input_accepted, .input_delivered, .input_withdrawn => {},
        else => {},
    };
    return false;
}

fn hasUsageSet(bodies: []const schema.Body) bool {
    for (bodies) |body| {
        if (body == .set and body.set.key == .usage) return true;
    }
    return false;
}

// ---------------------------------------------------------------------------
// Opening

const NewOptions = struct {
    workspace: []const u8,
    role: schema.Role = .root,
    host: schema.Host,
    parent: ?[]const u8 = null,
    forked_from: ?schema.ForkOrigin = null,
    /// Import (D8) keeps a v1 id; otherwise a fresh id is drawn.
    id: ?[]const u8 = null,
    /// Import only: the original creation time, stamped on line 1.
    created_ms: ?u64 = null,
    /// Import only (D59): hold every batch until `publishImport`.
    import: bool = false,
};

/// A new session in memory. Nothing touches the disk until the first turn.
pub fn openNew(env: *const Env, options: NewOptions) error{OutOfMemory}!*Session {
    const gpa = env.gpa;
    var fresh_id: [schema.new_id_len]u8 = undefined;
    const id_ = options.id orelse blk: {
        schema.newId(env.s.io, &fresh_id);
        break :blk &fresh_id;
    };
    var identity = try Identity.fromCreated(gpa, .{
        .id = id_,
        .workspace = options.workspace,
        .role = options.role,
        .host = options.host,
        .parent = options.parent,
        .forked_from = options.forked_from,
    });
    errdefer identity.deinit(gpa);
    const session = try gpa.create(Session);
    session.* = .{ .env = env, .identity = identity, .phase = .held, .created_ms = options.created_ms, .import = options.import };
    session.observe(.opened_new);
    return session;
}

const ResumeOptions = struct {
    id: []const u8,
    workspace: []const u8,
    host: schema.Host,
    /// Required to resume a child session.
    parent: ?[]const u8 = null,
    /// How long to wait for the flock before Busy; null uses the
    /// environment's `lock_wait_ms` (D38).
    lock_wait_ms: ?u64 = null,
};

/// Opens a published session for writing: the flock (else Busy after the
/// retry window), the tail cut, line 1, the newest snapshot and the tail
/// after it, then the crash repair and one sync. Cost does not grow with
/// the session's age, except once for a snapshot an older fx wrote (D114).
pub fn openResume(env: *const Env, options: ResumeOptions) OpenError!*Session {
    var parts = try openParts(env, options);
    const upgrade = parts.loaded.upgrade;
    const session = env.gpa.create(Session) catch {
        parts.deinit(env);
        return error.OutOfMemory;
    };
    // Ownership of every part moves into the Session here.
    session.* = .{
        .env = env,
        .identity = parts.loaded.identity,
        .state = parts.loaded.state,
        .phase = .{ .live = .{ .dir = parts.dir, .log = parts.log, .lock = parts.lock } },
        .snapshot_bytes = parts.loaded.snapshot_bytes,
        .created_ms = parts.loaded.created_ms,
        .updated_ms = parts.loaded.updated_ms,
    };
    session.written_seq.store(session.env.s.io, session.state.last_seq);
    session.setSyncFile(parts.log.file, session.state.last_seq);
    repair(session, options.workspace) catch |err| {
        session.abandon();
        return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            else => |io_err| storage.ioFault(io_err),
        };
    };
    // The load counted again what the newest snapshot lacked: write the
    // state as this fx keeps it, once, so later opens and list reads skip
    // the count (D114, `tests/tla/session_manager/ResumeSnapshot.tla`
    // `UpgradesOnce`, `FailedWriteKeepsOpen`). The flock is held and no
    // other thread has the session yet. A snapshot is a cache, so it takes
    // no sync of its own: the next one, at the latest the close's, covers
    // it, and a crash before it leaves a cut line the next open repeats. A
    // write that fails is cut back and the open goes on.
    if (upgrade) session.writeCacheSnapshot(&session.phase.live, session.timestamp()) catch |err| {
        session.abandon();
        return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            else => |io_err| storage.ioFault(io_err),
        };
    };
    return session;
}

const Parts = struct {
    dir: storage.Dir,
    lock: storage.File,
    log: Log,
    loaded: Loaded,

    fn deinit(p: *Parts, env: *const Env) void {
        p.loaded.deinit(env.gpa);
        p.log.close();
        env.s.closeFile(p.lock);
        env.s.closeDir(p.dir);
    }
};

/// Everything `openResume` needs before the Session exists; on error,
/// everything acquired so far is released here.
fn openParts(env: *const Env, options: ResumeOptions) OpenError!Parts {
    const s = env.s;
    const gpa = env.gpa;
    if (!schema.validId(options.id)) return error.NotFound;
    const dir = s.openDir(env.root, options.id) catch |err| return switch (err) {
        error.NotFound => error.NotFound,
        else => |io_err| storage.ioFault(io_err),
    };
    errdefer s.closeDir(dir);
    const lock = s.openFile(dir, "lock", .read_write) catch |err| return switch (err) {
        error.NotFound => error.Corrupt,
        else => |io_err| storage.ioFault(io_err),
    };
    errdefer s.closeFile(lock);
    const locked = !env.isPlanted(.skip_flock);
    if (locked) {
        try acquireLock(env, lock, options.lock_wait_ms orelse env.options.lock_wait_ms);
        s.writeLockPid(lock, currentPid());
    }
    // Declared after `closeFile`, so it runs first: the PID is cleared before the file closes.
    errdefer if (locked) s.clearLockPid(lock);

    var opened = Log.open(gpa, s, dir, "log.jsonl", .read_write, .{}) catch |err| return switch (err) {
        error.NotFound => error.Corrupt,
        error.OutOfMemory => error.OutOfMemory,
        else => |io_err| storage.ioFault(io_err),
    };
    errdefer opened.log.close();
    if (opened.cut_bytes > 0) diag.report(env.diagnostics, .{
        .kind = .torn_tail_cut,
        .session_id = options.id,
        .count = opened.cut_bytes,
        .offset = opened.log.end,
    });
    switch (opened.verdict) {
        .clean, .torn => {},
        .corrupt => |c| {
            diag.report(env.diagnostics, .{ .kind = .opened_read_only, .session_id = options.id, .offset = c.at });
            return error.Corrupt;
        },
        .newer_version => |n| {
            diag.report(env.diagnostics, .{ .kind = .opened_read_only, .session_id = options.id, .offset = n.at });
            return error.UnsupportedVersion;
        },
    }
    if (opened.log.lineCount() == 0) return error.Corrupt;

    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    var damaged_at: u64 = 0;
    var loaded = loadFolded(env, &arena_state, opened.log.file, opened.log.end, &damaged_at, .open) catch |err| {
        // Damage behind the tail, found while folding: reported once here.
        if (err == error.Corrupt) diag.report(env.diagnostics, .{
            .kind = .opened_read_only,
            .session_id = options.id,
            .offset = damaged_at,
        });
        return err;
    };
    errdefer loaded.deinit(gpa);
    if (!std.mem.eql(u8, loaded.identity.id, options.id)) return error.Corrupt;
    if (loaded.identity.role == .child) {
        const parent = options.parent orelse return error.ChildSession;
        const own = loaded.identity.parent orelse return error.ChildSession;
        if (!std.mem.eql(u8, parent, own)) return error.ChildSession;
    }
    return .{ .dir = dir, .lock = lock, .log = opened.log, .loaded = loaded };
}

fn acquireLock(env: *const Env, lock: storage.File, wait_ms: u64) OpenError!void {
    const io = env.s.io;
    const wait: lock_wait.Wait = .{ .budget_ms = wait_ms, .retry_ms = session_lock_retry_ms };
    const started = std.Io.Timestamp.now(io, .awake);
    var sleeps: u64 = 0;
    // flock has no timed wait, so the wait polls a non-blocking try between short sleeps.
    while (true) : (sleeps += 1) {
        if (env.s.tryLock(lock) catch |io_err| return storage.ioFault(io_err)) return;
        const elapsed_ms = lock_wait.elapsedMs(started, std.Io.Timestamp.now(io, .awake));
        switch (lock_wait.afterFailedTry(wait, elapsed_ms, sleeps)) {
            .give_up => return error.Busy,
            .sleep_ms => |ms| io.sleep(.fromMilliseconds(@intCast(ms)), .awake) catch return error.Busy,
        }
    }
}

const Loaded = struct {
    identity: Identity,
    state: fold.State,
    /// Weighted bytes appended since the newest snapshot, or since line 1.
    snapshot_bytes: u64,
    /// `ts` of line 1 and of the newest message, or of the newest turn line
    /// when damage behind the snapshot hides it (D110).
    created_ms: u64,
    updated_ms: u64,
    /// The newest snapshot lacked what this fx keeps, and the load counted
    /// it again from the lines before it, whole: the open writes the state
    /// as a snapshot once (D114).
    upgrade: bool = false,

    fn deinit(l: *Loaded, gpa: std.mem.Allocator) void {
        l.identity.deinit(gpa);
        l.state.deinit(gpa);
    }
};

/// Line 1, then the newest snapshot found scanning backward, then the tail
/// after it. Without a snapshot, the whole log is folded.
/// What a load is for: an open for writing, which keeps the open inputs, or
/// a list read, which needs none of them (D114).
const LoadPurpose = enum { open, list };

fn loadFolded(env: *const Env, arena_state: *std.heap.ArenaAllocator, file: storage.File, end: u64, damaged_at: *u64, purpose: LoadPurpose) OpenError!Loaded {
    const gpa = env.gpa;
    const arena = arena_state.allocator();
    var first = log_mod.ForwardReader.init(gpa, env.s, file, 0, end, 1);
    defer first.deinit();
    const line1 = (first.next() catch |err| {
        damaged_at.* = first.damaged_at orelse 0;
        return mapRead(err);
    }) orelse return error.Corrupt;
    if (line1.header.kind != .session_created) return error.Corrupt;
    const created = schema.parseBody(arena, .session_created, line1.body()) catch |err| return corruptBody(err);
    var identity = try Identity.fromCreated(gpa, created.session_created);
    errdefer identity.deinit(gpa);
    const line1_end = line1.offset + line1.bytes.len;

    // Lines parsed one at a time, in the scan and the tail.
    var line_arena = std.heap.ArenaAllocator.init(gpa);
    defer line_arena.deinit();
    // The newest snapshot and the newest message, scanning back from the
    // end. When no message follows the snapshot, the scan goes on past it
    // to the session's last message (D110).
    var snapshot: ?struct { seq: u64, end: u64, state: []const u8 } = null;
    var message_ms: ?u64 = null;
    // The newest turn line, the time a session lists at when damage behind
    // its snapshot hides its last message.
    var activity_ms: ?u64 = null;
    // Damage behind the snapshot ended the scan before it found a message.
    var scan_cut = false;
    {
        var back = log_mod.BackwardReader.init(gpa, env.s, file, end);
        defer back.deinit();
        while (true) {
            const line = (back.next() catch |err| {
                // Behind the snapshot, open never reads the log, so a damaged
                // frame there only ends the search for the last message (D37).
                if (snapshot != null and err == error.Corrupt) {
                    scan_cut = true;
                    break;
                }
                damaged_at.* = back.damaged_at orelse 0;
                return mapRead(err);
            }) orelse break;
            if (line.offset < line1_end) break;
            const kind = line.header.kind orelse continue;
            if (activity_ms == null and isActivityKind(kind)) activity_ms = line.header.ts_ms;
            if (message_ms == null and kind == .item) {
                _ = line_arena.reset(.retain_capacity);
                const body = schema.parseBody(line_arena.allocator(), .item, line.body()) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    // Past the snapshot the tail's fold reads this line and
                    // reports the damage. Before it, open never reads the
                    // line, so a damaged one is not a message and the scan
                    // goes on (D37).
                    error.BadBody => if (snapshot == null) return error.Corrupt else continue,
                };
                if (isMessage(env.options.message_types, body)) message_ms = line.header.ts_ms;
            }
            if (snapshot == null and kind == .snapshot) {
                const body = schema.parseBody(arena, .snapshot, line.body()) catch |err| return corruptBody(err);
                snapshot = .{ .seq = line.header.seq, .end = line.offset + line.bytes.len, .state = body.snapshot.state };
            }
            // With no message types named, no line is a message, so the
            // scan ends at the snapshot (D110).
            if (snapshot != null and (message_ms != null or env.options.message_types.len == 0)) break;
        }
    }

    var state: fold.State = .{};
    errdefer state.deinit(gpa);
    const fork_seq = identity.forkSeq();
    var from = line1_end;
    var expected: u64 = 2;
    var upgrade = false;
    state.last_seq = 1;
    if (snapshot) |snap| {
        const decoded = fold.decodeSnapshotState(gpa, arena, snap.state) catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.BadBody => error.Corrupt,
        };
        state = decoded.state;
        // A snapshot copied from a fork's source carries the source's
        // children, and its inputs' offsets are the source's: line 1 differs.
        if (snap.seq <= fork_seq) {
            state.clearChildren(gpa);
            state.forgetOpenInputs(gpa);
        }
        // Where the report lines may be read from names a line past the
        // fork point and before the snapshot; a fork's copied snapshot names
        // its source's. Any other, and one in a shape this fx can't read,
        // reads from line 1 (D115).
        const dropped: ?[]const u8 = if (decoded.reports_from_unreadable)
            "unreadable_shape"
        else if (state.reports_from) |reports_from|
            if (snap.seq <= fork_seq or reports_from.seq <= fork_seq)
                "fork_point"
            else if (reports_from.seq >= snap.seq or reports_from.offset >= snap.end)
                "past_snapshot"
            else
                null
        else
            null;
        if (dropped) |reason| {
            state.reports_from = null;
            diag.report(env.diagnostics, .{ .kind = .reports_from_dropped, .session_id = identity.id, .offset = snap.end, .err = reason });
        }
        // A snapshot an older fx wrote does not say how many turns continue
        // earlier ones (D111), or which inputs are open; nor does a fork's
        // copied one. Count what is missing from the lines before it, in
        // one read (D114). With no continuation types named, no turn
        // continues another; a list read needs no inputs; and a snapshot
        // that says this fx's fold gave up on them needs no count.
        const missing: Missing = .{
            .continued = !decoded.counts_continued and env.options.continuation_types.len > 0,
            .inputs = purpose == .open and !state.inputs_known and (snap.seq <= fork_seq or !decoded.inputs_unknown),
        };
        if (missing.continued or missing.inputs) {
            var recount = try recountBeforeSnapshot(env, file, line1_end, snap.end, missing);
            defer recount.inputs.deinit(gpa);
            if (missing.continued) {
                // The snapshot's own counts are what fx writes back, so a
                // count from lines that disagree with it stays within them:
                // past them, the next snapshot would be one
                // `decodeSnapshotState` refuses (RULES S6).
                state.continued = @min(recount.continued, state.committed +| state.interrupted);
                state.open_turn_continues = state.open_turn != null and recount.open_turn_continues;
            }
            if (missing.inputs and !recount.damaged) state.takeOpenInputs(gpa, &recount.inputs);
            upgrade = !recount.damaged;
        }
        state.last_seq = snap.seq;
        from = snap.end;
        expected = snap.seq + 1;
    }
    const created_ms = line1.header.ts_ms;
    var snapshot_bytes: u64 = if (snapshot == null) line1_end else 0;
    var tail = log_mod.ForwardReader.init(gpa, env.s, file, from, end, expected);
    defer tail.deinit();
    while (tail.next() catch |err| {
        damaged_at.* = tail.damaged_at orelse 0;
        return mapRead(err);
    }) |line| {
        _ = line_arena.reset(.retain_capacity);
        const kind = line.header.kind orelse {
            state.last_seq = line.header.seq; // unknown kinds are skipped
            state.clean_exit = false;
            snapshot_bytes +|= snapshotWeight(env.options.snapshot_every_bytes, null, line.bytes.len);
            continue;
        };
        const body = schema.parseBody(line_arena.allocator(), kind, line.body()) catch |err| return corruptBody(err);
        try fold.apply(gpa, &state, fork_seq, .{ .seq = line.header.seq, .offset = line.offset, .body = body, .continues = continuesTurn(env.options.continuation_types, body) });
        snapshot_bytes +|= snapshotWeight(env.options.snapshot_every_bytes, kind, line.bytes.len);
    }
    return .{
        .identity = identity,
        .state = state,
        .snapshot_bytes = snapshot_bytes,
        .created_ms = created_ms,
        // A fork's copied lines keep the source's older times (D20).
        // A whole log with no message lists at its created time; only a scan
        // that damage cut short falls back to the newest turn line (D110).
        .updated_ms = @max(message_ms orelse (if (scan_cut) activity_ms orelse created_ms else created_ms), created_ms),
        .upgrade = upgrade,
    };
}

/// What the newest snapshot lacks, which a load counts from the lines
/// before it (D111, D114).
const Missing = struct { continued: bool, inputs: bool };

/// The lines before a snapshot, read once for what it lacks: the ended
/// turns that continue earlier ones and whether the turn open at the
/// snapshot does (D111), and the open inputs, folded by the fold's own
/// rules (D114). Open never reads these lines otherwise, so damage among
/// them is not the open's: it gives none of either, the counts an older fx
/// had, and a scan of the whole log for the inputs (D37).
const Recount = struct {
    continued: u64 = 0,
    open_turn_continues: bool = false,
    /// Only the inputs of this state are folded. Owned through `gpa`.
    inputs: fold.State = .{},
    damaged: bool = false,
};

/// Test builds count the reads, so a test can show a reopen reads no
/// lines before the snapshot (D114).
pub var test_recounts: if (builtin.is_test) std.atomic.Value(u64) else void = if (builtin.is_test) .init(0) else {};

fn recountBeforeSnapshot(env: *const Env, file: storage.File, from: u64, end: u64, missing: Missing) error{OutOfMemory}!Recount {
    const gpa = env.gpa;
    if (builtin.is_test) _ = test_recounts.fetchAdd(1, .monotonic);
    var recount: Recount = .{};
    errdefer recount.inputs.deinit(gpa);
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    var reader = log_mod.ForwardReader.init(gpa, env.s, file, from, end, 2);
    defer reader.deinit();
    var open = false;
    var continues = false;
    while (true) {
        const line = (reader.next() catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return damagedRecount(gpa, &recount),
        }) orelse break;
        const kind = line.header.kind orelse continue;
        switch (kind) {
            .turn_started => {
                open = true;
                continues = false;
            },
            .turn_committed, .turn_interrupted => {
                if (continues) recount.continued += 1;
                open = false;
                continues = false;
            },
            .item => if (missing.continued and open and !continues) {
                _ = arena_state.reset(.retain_capacity);
                const body = schema.parseBody(arena_state.allocator(), .item, line.body()) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    error.BadBody => return damagedRecount(gpa, &recount),
                };
                continues = continuesTurn(env.options.continuation_types, body);
            },
            .input_accepted, .input_delivered, .input_withdrawn => if (missing.inputs) {
                _ = arena_state.reset(.retain_capacity);
                const body = schema.parseBody(arena_state.allocator(), kind, line.body()) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    error.BadBody => return damagedRecount(gpa, &recount),
                };
                try fold.apply(gpa, &recount.inputs, 0, .{ .seq = line.header.seq, .offset = line.offset, .body = body, .continues = false });
            },
            else => {},
        }
    }
    recount.open_turn_continues = open and continues;
    return recount;
}

fn damagedRecount(gpa: std.mem.Allocator, recount: *Recount) Recount {
    recount.inputs.deinit(gpa);
    return .{ .damaged = true };
}

/// For tests: `log` with every snapshot as an fx from before D111 and D114
/// wrote it, without `continued`, `open_inputs` or `open_inputs_unknown`.
/// Spaces take their place, so every line keeps its offset. Caller owns the
/// result.
pub fn testLogWithOlderSnapshots(gpa: std.mem.Allocator, log: []const u8) error{ OutOfMemory, Corrupt }![]u8 {
    const out = try gpa.dupe(u8, log);
    errdefer gpa.free(out);
    var framed: std.ArrayList(u8) = .empty;
    defer framed.deinit(gpa);
    var at: usize = 0;
    while (std.mem.findScalarPos(u8, out, at, '\n')) |nl| : (at = nl + 1) {
        const line = out[at .. nl + 1];
        const checked = log_mod.checkFrame(line) catch return error.Corrupt;
        const header = schema.parseHeader(checked) catch return error.Corrupt;
        if (header.kind != .snapshot) continue;
        const payload = line[0..checked.len];
        for ([_][]const u8{ ",\"continued\":", ",\"open_inputs\":", ",\"open_inputs_unknown\":" }) |name| blankField(payload, name);
        framed.clearRetainingCapacity();
        log_mod.appendFramed(gpa, &framed, payload) catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.TooLarge => error.Corrupt,
        };
        @memcpy(line, framed.items);
    }
    return out;
}

/// For tests: `log` with `old` in its newest snapshot's payload replaced by
/// `new`, and that line framed again with a valid checksum, as another
/// program that edits the snapshot would write it. Lines after it move.
/// Caller owns the result.
pub fn testLogWithNewestSnapshotEdited(gpa: std.mem.Allocator, log: []const u8, old: []const u8, new: []const u8) error{ OutOfMemory, Corrupt }![]u8 {
    var newest: ?[2]usize = null;
    var at: usize = 0;
    while (std.mem.findScalarPos(u8, log, at, '\n')) |nl| : (at = nl + 1) {
        const checked = log_mod.checkFrame(log[at .. nl + 1]) catch return error.Corrupt;
        const header = schema.parseHeader(checked) catch return error.Corrupt;
        if (header.kind == .snapshot) newest = .{ at, nl + 1 };
    }
    const line = newest orelse return error.Corrupt;
    const payload = log_mod.checkFrame(log[line[0]..line[1]]) catch return error.Corrupt;
    if (std.mem.find(u8, payload, old) == null) return error.Corrupt;
    const edited = try std.mem.replaceOwned(u8, gpa, payload, old, new);
    defer gpa.free(edited);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try out.appendSlice(gpa, log[0..line[0]]);
    log_mod.appendFramed(gpa, &out, edited) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.TooLarge => error.Corrupt,
    };
    try out.appendSlice(gpa, log[line[1]..]);
    return out.toOwnedSlice(gpa);
}

/// Spaces over the field `name` starts and its value, a number, a word or
/// one object or array.
fn blankField(payload: []u8, name: []const u8) void {
    const start = std.mem.find(u8, payload, name) orelse return;
    var end = start + name.len;
    var depth: usize = 0;
    while (end < payload.len) : (end += 1) {
        switch (payload[end]) {
            '{', '[' => depth += 1,
            '}', ']' => {
                if (depth == 0) break;
                depth -= 1;
                if (depth == 0) {
                    end += 1;
                    break;
                }
            },
            ',' => if (depth == 0) break,
            else => {},
        }
    }
    @memset(payload[start..end], ' ');
}

/// A line whose body does not parse damages its log, but running out of
/// memory while reading it stays an error.
fn corruptBody(err: schema.BodyError) error{ Corrupt, OutOfMemory } {
    return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.BadBody => error.Corrupt,
    };
}

fn mapRead(err: log_mod.ReadError) OpenError {
    return switch (err) {
        error.Corrupt => error.Corrupt,
        error.OutOfMemory => error.OutOfMemory,
        else => |io_err| storage.ioFault(io_err),
    };
}

/// The reason the manager ends the open turn with at a close or a reopen:
/// `cancel` for a turn the person cancelled, so no later launch continues
/// it, and `otherwise` for the rest (D108,
/// `tests/tla/session_manager/TurnLifecycle.tla` MarkedTurnEndsCancelled).
fn endReason(state: *const fold.State, otherwise: schema.Reason) schema.Reason {
    return if (state.open_turn_cancelling) .cancel else otherwise;
}

/// Crash repair at the end of `openResume` (D1, `tests/tla/session_manager/Subagents.tla`).
fn repair(session: *Session, workspace: []const u8) AppendError!void {
    const gpa = session.env.gpa;
    const live = &session.phase.live;
    const ts = session.timestamp();
    // An open turn from the previous owner is interrupted (D1).
    if (session.state.open_turn) |turn| {
        try session.writeBodies(live, &.{.{ .turn_interrupted = .{ .turn = turn, .reason = endReason(&session.state, .crash) } }}, ts, .interrupt_repair);
    }
    session.observe(.reopened);
    // Every unfinished work item gets a known outcome (tests/tla/session_manager/Subagents.tla).
    var finished: std.ArrayList(schema.Body) = .empty;
    defer finished.deinit(gpa);
    for (session.state.children.items) |child| {
        if (!child.open) continue;
        const has_log = childHasLog(session.env, child.id);
        try finished.append(gpa, .{ .child_finished = .{
            .child = child.id,
            .work_id = child.work_id,
            .outcome = if (has_log) .interrupted else .lost,
        } });
    }
    if (finished.items.len > 0) {
        // `writeBodies` folds the lines, which updates the children the
        // bodies borrow from; frame from copies.
        var copies = std.heap.ArenaAllocator.init(gpa);
        defer copies.deinit();
        for (finished.items) |*body| {
            body.child_finished.child = try copies.allocator().dupe(u8, body.child_finished.child);
            body.child_finished.work_id = try copies.allocator().dupe(u8, body.child_finished.work_id);
        }
        if (session.env.isPlanted(.repair_marks_child_twice)) {
            // Copied first: appending may move the list it came from.
            const twice = finished.items[0];
            try finished.append(gpa, twice);
        }
        try session.writeBodies(live, finished.items, ts, .child_repair);
    }
    // Resumed from another workspace, or the saved one is not text: record
    // the workspace in effect.
    var scratch = std.heap.ArenaAllocator.init(gpa);
    defer scratch.deinit();
    const saved = try savedWorkspace(&session.state, scratch.allocator());
    const unreadable = saved == null and session.state.workspace != null;
    if (unreadable or !std.mem.eql(u8, saved orelse session.identity.workspace, workspace)) {
        var value: std.ArrayList(u8) = .empty;
        defer value.deinit(gpa);
        try schema.appendJsonString(gpa, &value, workspace);
        try session.writeBodies(live, &.{.{ .set = .{ .key = .workspace, .value = value.items } }}, ts, .workspace_repair);
    }
    try session.syncThrough(session.state.last_seq);
}

/// The workspace in effect in `state`: the newest `set workspace`, else
/// line 1's (`created_in`), as when the saved one is not text. Once other
/// threads can append, pass a copy from `stateCopy`. The result may point
/// into `arena`, `state`, or `created_in`.
pub fn currentWorkspace(state: *const fold.State, created_in: []const u8, arena: std.mem.Allocator) error{OutOfMemory}![]const u8 {
    return (try savedWorkspace(state, arena)) orelse created_in;
}

/// The newest `set workspace`'s text, or null when there is none or it is
/// not text (`schema.jsonText`). It may point into `arena` or `state`.
fn savedWorkspace(state: *const fold.State, arena: std.mem.Allocator) error{OutOfMemory}!?[]const u8 {
    const raw = state.workspace orelse return null;
    return schema.jsonText(arena, raw);
}

test "a saved workspace that is not text leaves line 1's workspace in effect" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var state: fold.State = .{};
    // An array of numbers, and a JSON string with bytes that are not UTF-8:
    // neither is a path fx can show or write to the index again.
    for ([_][]const u8{ "[255]", "[47,120]", "\"/w\x8f\"" }) |raw| {
        state.workspace = try arena.dupe(u8, raw);
        try std.testing.expectEqualStrings("/w", try currentWorkspace(&state, "/w", arena));
    }
    state.workspace = try arena.dupe(u8, "\"/elsewhere\"");
    try std.testing.expectEqualStrings("/elsewhere", try currentWorkspace(&state, "/w", arena));
}

fn childHasLog(env: *const Env, child: []const u8) bool {
    if (!schema.validId(child)) return false;
    const dir = env.s.openDir(env.root, child) catch return false;
    defer env.s.closeDir(dir);
    _ = env.s.stat(dir, "log.jsonl") catch return false;
    return true;
}

// ---------------------------------------------------------------------------
// Reading (lock-free)

/// `Session.reportsStart`: whether there are report lines to read, and from
/// where; null reads from line 1.
pub const ReportsStart = struct { has_children: bool, from: ?Cursor };

/// A position between two lines.
pub const Cursor = struct {
    /// A line boundary in the log.
    offset: u64,
    /// Seq of the line that starts at `offset`.
    seq: u64,
};

pub const From = union(enum) { start, end, at: Cursor };
pub const Direction = enum { forward, backward };

pub const Entry = struct {
    seq: u64,
    /// Byte offset of the line: a `Cursor` for reading from it.
    offset: u64,
    ts_ms: u64,
    kind: ?schema.Kind,
    kind_name: []const u8,
    /// Parsed fields; null for a kind this version does not know.
    body: ?schema.Body,
};

/// One page of lines. Owns everything it points to; free with `deinit`.
pub const Page = struct {
    arena: std.heap.ArenaAllocator,
    /// In reading order: oldest first forward, newest first backward.
    entries: []Entry,
    /// Where the next page in the same direction starts; null at the end.
    next: ?Cursor,
    /// Reading stopped at a damaged line: nothing past it can be trusted.
    damaged: bool,

    pub noinline fn deinit(page: *Page) void {
        page.arena.deinit();
    }
};

const ReadError = error{ NotFound, OutOfMemory } || storage.IoFault;

/// Reads up to `limit` lines of any session without taking its lock. Only
/// complete, valid lines are returned; written lines never change, so a
/// concurrent writer cannot disturb a reader.
pub fn readPage(
    env: *const Env,
    gpa: std.mem.Allocator,
    id_: []const u8,
    from: From,
    direction: Direction,
    limit: usize,
) ReadError!Page {
    const s = env.s;
    if (!schema.validId(id_)) return error.NotFound;
    const dir = s.openDir(env.root, id_) catch |err| return switch (err) {
        error.NotFound => error.NotFound,
        else => |io_err| storage.ioFault(io_err),
    };
    defer s.closeDir(dir);
    const file = s.openFile(dir, "log.jsonl", .read_only) catch |err| return switch (err) {
        error.NotFound => error.NotFound,
        else => |io_err| storage.ioFault(io_err),
    };
    defer s.closeFile(file);
    const len = s.length(file) catch |io_err| return storage.ioFault(io_err);
    const end = log_mod.lastLineEnd(s, file, len) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => |io_err| storage.ioFault(io_err),
    };
    return readLines(s, gpa, file, end, from, direction, limit);
}

/// A page of the lines before `end` in an open log, shared by the read by
/// id and `Session.readPage`. The caller keeps `file` open throughout.
/// Entries of a page allocated up front, without the safety fill.
const max_raw_page_entries = 1024;

fn readLines(
    s: storage.Storage,
    gpa: std.mem.Allocator,
    file: storage.File,
    end: u64,
    from: From,
    direction: Direction,
    limit: usize,
) (error{OutOfMemory} || storage.IoFault)!Page {
    var page: Page = .{ .arena = .init(gpa), .entries = &.{}, .next = null, .damaged = false };
    errdefer page.arena.deinit();
    const arena = page.arena.allocator();
    // Raw, as `log.ReadBuffer` explains: every entry is written in full
    // before it is read. A longer page grows the list as usual.
    const first_capacity: usize = @min(limit, max_raw_page_entries);
    const first_memory = arena.rawAlloc(first_capacity * @sizeOf(Entry), .of(Entry), @returnAddress()) orelse return error.OutOfMemory;
    const first_entries: [*]Entry = @ptrCast(@alignCast(first_memory));
    var entries: std.ArrayList(Entry) = .initBuffer(first_entries[0..first_capacity]);
    switch (direction) {
        .forward => {
            const at: Cursor = switch (from) {
                .start => .{ .offset = 0, .seq = 1 },
                .end => return page,
                .at => |c| c,
            };
            var reader = log_mod.ForwardReader.init(gpa, s, file, at.offset, end, at.seq);
            defer reader.deinit();
            var last: ?Cursor = null;
            while (entries.items.len < limit) {
                const line = reader.next() catch |err| switch (err) {
                    error.Corrupt => {
                        page.damaged = true;
                        break;
                    },
                    error.OutOfMemory => return error.OutOfMemory,
                    else => |io_err| return storage.ioFault(io_err),
                } orelse break;
                try entries.append(arena, try copyEntry(arena, line));
                last = .{ .offset = line.offset + line.bytes.len, .seq = line.header.seq + 1 };
            }
            if (!page.damaged and entries.items.len == limit) {
                if (last) |c| if (c.offset < end) {
                    page.next = c;
                };
            }
        },
        .backward => {
            var reader = switch (from) {
                .start => return page,
                .end => log_mod.BackwardReader.init(gpa, s, file, end),
                .at => |c| blk: {
                    var r = log_mod.BackwardReader.init(gpa, s, file, c.offset);
                    r.expected_seq = if (c.seq > 1) c.seq - 1 else null;
                    break :blk r;
                },
            };
            defer reader.deinit();
            var oldest: ?Cursor = null;
            while (entries.items.len < limit) {
                const line = reader.next() catch |err| switch (err) {
                    error.Corrupt => {
                        page.damaged = true;
                        break;
                    },
                    error.OutOfMemory => return error.OutOfMemory,
                    else => |io_err| return storage.ioFault(io_err),
                } orelse break;
                try entries.append(arena, try copyEntry(arena, line));
                oldest = .{ .offset = line.offset, .seq = line.header.seq };
            }
            if (!page.damaged and entries.items.len == limit) {
                if (oldest) |c| if (c.offset > 0) {
                    page.next = c;
                };
            }
        },
    }
    page.entries = entries.items;
    return page;
}

fn copyEntry(arena: std.mem.Allocator, line: log_mod.Line) error{OutOfMemory}!Entry {
    // The reader's buffer is reused on the next line: copy before parsing.
    // Raw, as `log.ReadBuffer` explains: the copy writes every byte.
    const bytes = (arena.rawAlloc(line.bytes.len, .@"1", @returnAddress()) orelse return error.OutOfMemory)[0..line.bytes.len];
    @memcpy(bytes, line.bytes);
    // The reader checked the line; only the header's name moves.
    var header = line.header;
    header.kind_name = bytes[@intFromPtr(header.kind_name.ptr) - @intFromPtr(line.bytes.ptr) ..][0..header.kind_name.len];
    const kind = header.kind;
    const body: ?schema.Body = if (kind) |k|
        schema.parseLineBody(arena, k, bytes) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.BadBody => null,
        }
    else
        null;
    return .{ .seq = header.seq, .offset = line.offset, .ts_ms = header.ts_ms, .kind = kind, .kind_name = header.kind_name, .body = body };
}

// ---------------------------------------------------------------------------
// Blobs, fork and delete

const BlobError = error{ NotFound, Corrupt, OutOfMemory } || storage.IoFault;

/// Reads a blob of any session without a lock. The bytes are checked
/// against their name, so a damaged blob is reported, never returned.
/// The caller owns the result.
pub fn readBlob(env: *const Env, gpa: std.mem.Allocator, id_: []const u8, hash: []const u8) BlobError![]u8 {
    const s = env.s;
    if (!schema.validId(id_) or !schema.validBlobHash(hash)) return error.NotFound;
    const dir = s.openDir(env.root, id_) catch |err| return notFoundOr(err);
    defer s.closeDir(dir);
    const blobs = s.openDir(dir, "blobs") catch |err| return notFoundOr(err);
    defer s.closeDir(blobs);
    return readBlobIn(s, blobs, gpa, hash);
}

/// `readBlob` within a session's open blobs folder. The caller owns the
/// result.
fn readBlobIn(s: storage.Storage, blobs: storage.Dir, gpa: std.mem.Allocator, hash: []const u8) BlobError![]u8 {
    const file = s.openFile(blobs, hash, .read_only) catch |err| return notFoundOr(err);
    defer s.closeFile(file);
    const len = s.length(file) catch |io_err| return storage.ioFault(io_err);
    if (len > max_blob_bytes) return error.Corrupt;
    const bytes = try gpa.alloc(u8, @intCast(len));
    errdefer gpa.free(bytes);
    if ((s.readAt(file, bytes, 0) catch |io_err| return storage.ioFault(io_err)) != bytes.len) return error.Io;
    const actual = schema.blobHash(bytes);
    if (!std.mem.eql(u8, &actual, hash)) return error.Corrupt;
    return bytes;
}

/// Whether session `id_` holds a regular blob file named `hash`; its bytes
/// are not read (D49).
pub fn blobExists(env: *const Env, id_: []const u8, hash: []const u8) (error{NotFound} || storage.IoFault)!void {
    const s = env.s;
    if (!schema.validId(id_) or !schema.validBlobHash(hash)) return error.NotFound;
    const dir = s.openDir(env.root, id_) catch |err| return notFoundOr(err);
    defer s.closeDir(dir);
    const blobs = s.openDir(dir, "blobs") catch |err| return notFoundOr(err);
    defer s.closeDir(blobs);
    return blobFileIn(s, blobs, hash);
}

/// `blobExists` within a session's open blobs folder.
fn blobFileIn(s: storage.Storage, blobs: storage.Dir, hash: []const u8) (error{NotFound} || storage.IoFault)!void {
    const st = s.stat(blobs, hash) catch |err| return notFoundOr(err);
    if (st.kind != .file) return error.NotFound;
}

fn notFoundOr(err: storage.Error) (error{NotFound} || storage.IoFault) {
    return if (err == error.NotFound) error.NotFound else error.Io;
}

/// Whether a blob of session `id_` is present and matches its name. A
/// missing or damaged one damages its session like a bad line (D39).
fn blobIsWhole(env: *const Env, id_: []const u8, hash: []const u8) (error{OutOfMemory} || storage.IoFault)!bool {
    const bytes = readBlob(env, env.gpa, id_, hash) catch |err| switch (err) {
        error.NotFound, error.Corrupt => return false,
        else => |e| return e,
    };
    env.gpa.free(bytes);
    return true;
}

pub const ForkPoint = union(enum) {
    /// The end of this turn; 0 means before the first turn.
    turn: u64,
    /// The last turn that ended before any damage (`fx session recover`, D15).
    last_good,
    /// The session as it stands: its last line before any damage where no
    /// turn is open, so a setting after the last turn comes too and a turn
    /// that runs stays out. A close line is never the end (D119).
    now,
    /// The line with this seq, one that `.now` named: it stays the end
    /// while the source grows, so every read of a fork chosen at `.now`
    /// sees one point (`forkPointLine`, D119).
    line: u64,
};

const ForkOptions = struct {
    source: []const u8,
    at: ForkPoint,
    workspace: []const u8,
    host: schema.Host,
};

/// A child of a fork's source that the fork takes a copy of (D97): its log
/// up to the fork point, registered in the fork as one finished work item.
pub const ChildCopy = struct {
    /// The source's child session.
    id: []const u8,
    /// The copy's registration in the fork; `data` is fx's, byte for byte.
    work_id: []const u8,
    outcome: schema.Outcome,
    spawn_data: ?[]const u8 = null,
    finish_data: ?[]const u8 = null,
};

const Forked = struct {
    session: *Session,
    /// The children's copies, each published and open for writing, in the
    /// order asked. The caller indexes, closes and frees each.
    copies: []*Session,
};

const ForkError = OpenError || error{InvalidForkPoint};

/// A new root session whose lines 2..S are the source's, unchanged, where
/// S ends a turn (D5), and whose saved permissions are the source's newest
/// (D116). The source is read without its lock and never changed; a
/// damaged source forks up to its last good turn. Every source blob is
/// hard-linked (D6), so the fork stays whole if the source goes.
fn openFork(env: *const Env, options: ForkOptions) ForkError!*Session {
    const forked = try openForkWithChildren(env, options, &.{});
    env.gpa.free(forked.copies);
    return forked.session;
}

/// A source session's folder and log, open for reading without its lock,
/// and the end of the log's last whole line.
const SourceLog = struct {
    dir: storage.Dir,
    file: storage.File,
    end: u64,

    fn open(env: *const Env, id_: []const u8) ForkError!SourceLog {
        const s = env.s;
        if (!schema.validId(id_)) return error.NotFound;
        const dir = s.openDir(env.root, id_) catch |err| return notFoundOr(err);
        errdefer s.closeDir(dir);
        const file = s.openFile(dir, "log.jsonl", .read_only) catch |err| return switch (err) {
            error.NotFound => error.Corrupt,
            else => |io_err| storage.ioFault(io_err),
        };
        errdefer s.closeFile(file);
        const len = s.length(file) catch |io_err| return storage.ioFault(io_err);
        const end = log_mod.lastLineEnd(s, file, len) catch |err| return mapRead(err);
        return .{ .dir = dir, .file = file, .end = end };
    }

    fn close(self: SourceLog, s: storage.Storage) void {
        s.closeFile(self.file);
        s.closeDir(self.dir);
    }
};

/// `openFork`, where the fork also takes a copy of each of `children`
/// (D97, `tests/tla/session_manager/ForkChildren.tla`). Every copy is on
/// disk before the fork, and the fork's first batch registers them all, so
/// the fork never names a copy that is not there (RegisteredExist) and has
/// all or none of them (AllOrNone). A failure before the fork is published
/// deletes the copies it made; only a crash can leave a copy no session
/// names, which nothing lists.
pub fn openForkWithChildren(env: *const Env, options: ForkOptions, children: []const ChildCopy) ForkError!Forked {
    const s = env.s;
    const gpa = env.gpa;
    const source_log = try SourceLog.open(env, options.source);
    defer source_log.close(s);
    const src_dir = source_log.dir;
    const src = source_log.file;
    const end = source_log.end;
    const point = try findForkPoint(env, options.source, src, end, options.at);

    const session = try openNew(env, .{
        .workspace = options.workspace,
        .host = options.host,
        .forked_from = .{ .id = options.source, .seq = point.seq },
    });
    errdefer {
        session.phase = .closed;
        session.destroy();
    }
    const copies = try gpa.alloc(*Session, children.len);
    var made: usize = 0;
    errdefer {
        // A fork whose folder was published names its copies, so they stay.
        const published = if (s.stat(env.root, session.identity.id)) |_| true else |_| false;
        for (copies[0..made]) |copy| {
            if (published) {
                // Best-effort close on error unwind; the published fork keeps the copy.
                copy.close() catch {};
                copy.destroy();
            } else discardCopy(env, copy);
        }
        gpa.free(copies);
    }
    for (children) |child| {
        copies[made] = try openChildCopy(env, .{
            .source = child.id,
            .parent = session.identity.id,
            .workspace = options.workspace,
            .cut_ms = point.ts_ms,
        });
        made += 1;
    }
    // Line 1 is new; lines 2..S are copied (see `copyFolded`).
    session.batch.clearRetainingCapacity();
    session.bounds.clearRetainingCapacity();
    const created = env.nowMs();
    // Folded, so a fork that copies no line still holds line 1 as its last.
    session.frameFolded(1, created, .{ .session_created = session.identity.created() }, point.seq) catch |err| return forkError(err);
    session.created_ms = created;
    const copied = try gpa.alloc(u8, @intCast(point.end - point.line1_end));
    defer gpa.free(copied);
    if ((s.readAt(src, copied, point.line1_end) catch |io_err| return storage.ioFault(io_err)) != copied.len) return error.Io;
    var seq = point.seq;
    copyFolded(session, copied, point.seq, &seq, created) catch |err| return forkError(err);
    // Then one finished work item per copy, after S, so the fork owns them.
    for (children, copies) |child, copy| {
        const ids: schema.Body.WorkItem = .{ .child = copy.identity.id, .work_id = child.work_id, .data = child.spawn_data };
        seq += 1;
        session.frameFolded(seq, created, .{ .child_spawned = ids }, point.seq) catch |err| return forkError(err);
        seq += 1;
        session.frameFolded(seq, created, .{ .child_finished = .{
            .child = ids.child,
            .work_id = ids.work_id,
            .outcome = child.outcome,
            .data = child.finish_data,
        } }, point.seq) catch |err| return forkError(err);
    }
    // Then the source's saved permissions as they stand now, when it saved
    // them after S: a rule the person saved or revoked holds in the fork as
    // it does in the source (D116). Each session writes its own from here.
    if (try newestPermissionsAfter(env, src, point.end, end, point.seq + 1)) |newest| {
        defer gpa.free(newest);
        const unchanged = if (session.state.permissions) |at_point| std.mem.eql(u8, at_point, newest) else false;
        if (!unchanged) {
            seq += 1;
            session.frameFolded(seq, created, .{ .set = .{ .key = .permissions, .value = newest } }, point.seq) catch |err| return forkError(err);
        }
    }
    const blobs = s.openDir(src_dir, "blobs") catch |err| switch (err) {
        error.NotFound => null,
        else => |io_err| return storage.ioFault(io_err),
    };
    defer if (blobs) |b| s.closeDir(b);
    const live = session.stage(blobs) catch |err| return forkError(err);
    session.phase = .{ .live = live };
    session.wrote(created);
    session.written_seq.store(session.env.s.io, seq);
    session.setSyncFile(live.log.file, seq);
    return .{ .session = session, .copies = copies };
}

/// The value of the newest `permissions` setting in the source's lines from
/// `from`, whose first seq is `first_seq`, to `end`; null when they hold
/// none. Reading stops at the first damaged line, as `findForkPoint` does.
/// The caller owns the value.
fn newestPermissionsAfter(env: *const Env, src: storage.File, from: u64, end: u64, first_seq: u64) ForkError!?[]u8 {
    const gpa = env.gpa;
    var reader = log_mod.ForwardReader.init(gpa, env.s, src, from, end, first_seq);
    defer reader.deinit();
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    var newest: ?[]u8 = null;
    errdefer if (newest) |value| gpa.free(value);
    while (true) {
        const line = (reader.next() catch |err| switch (err) {
            error.Corrupt => break,
            error.OutOfMemory => return error.OutOfMemory,
            else => |io_err| return storage.ioFault(io_err),
        }) orelse break;
        try forkReads(line.header);
        if (line.header.kind != .set) continue;
        _ = arena.reset(.retain_capacity);
        const body = schema.parseBody(arena.allocator(), .set, line.body()) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.BadBody => break,
        };
        if (body.set.key != .permissions) continue;
        const value = try gpa.dupe(u8, body.set.value);
        if (newest) |older| gpa.free(older);
        newest = value;
    }
    return newest;
}

/// Closes and deletes a copy a failed fork made, which no session names.
fn discardCopy(env: *const Env, copy: *Session) void {
    var id_buffer: [schema.new_id_len]u8 = undefined;
    const id_ = id_buffer[0..copy.identity.id.len];
    @memcpy(id_, copy.identity.id);
    // Best-effort close and cleanup; the unreferenced copy is being discarded.
    copy.close() catch {};
    copy.destroy();
    trashSession(env, id_) catch return;
    // Best-effort purge; an entry left in trash is cleaned up later.
    purgeTrashed(env, id_) catch {};
}

const ChildCopyOptions = struct {
    /// The source's child session.
    source: []const u8,
    /// The fork that owns the copy.
    parent: []const u8,
    workspace: []const u8,
    /// The time of the fork point's line in the source's parent.
    cut_ms: u64,
};

/// A new child session of `options.parent` whose lines 2..k are child
/// `options.source`'s lines up to the fork point's time, unchanged, as
/// `openFork` copies its source (D97). A child's turn can hold many work
/// items, so the cut is a time, not a turn: line k is the last one written
/// at or before `cut_ms`, and a turn still open there ends as cancelled,
/// as Esc ends one (`tests/tla/session_manager/ForkChildren.tla`
/// CopyAtPoint). Reading stops at the first damage, as `findForkPoint`
/// does. Its blobs are hard-linked. The caller owns the copy, open for
/// writing.
fn openChildCopy(env: *const Env, options: ChildCopyOptions) ForkError!*Session {
    const s = env.s;
    const gpa = env.gpa;
    const source_log = try SourceLog.open(env, options.source);
    defer source_log.close(s);
    const src_dir = source_log.dir;
    const src = source_log.file;
    const end = source_log.end;
    const cut = try findChildCut(env, options.source, src, end, options.cut_ms);

    const session = try openNew(env, .{
        .workspace = options.workspace,
        .role = .child,
        .host = .child,
        .parent = options.parent,
        .forked_from = .{ .id = options.source, .seq = cut.seq },
    });
    errdefer {
        session.phase = .closed;
        session.destroy();
    }
    session.batch.clearRetainingCapacity();
    session.bounds.clearRetainingCapacity();
    const created = env.nowMs();
    // Folded, so a copy that copies no line still holds line 1 as its last.
    session.frameFolded(1, created, .{ .session_created = session.identity.created() }, cut.seq) catch |err| return forkError(err);
    session.created_ms = created;
    const copied = try gpa.alloc(u8, @intCast(cut.end - cut.line1_end));
    defer gpa.free(copied);
    if ((s.readAt(src, copied, cut.line1_end) catch |io_err| return storage.ioFault(io_err)) != copied.len) return error.Io;
    var seq = cut.seq;
    copyFolded(session, copied, cut.seq, &seq, cut.ts_ms) catch |err| return forkError(err);
    if (session.state.open_turn) |turn| {
        // At the last copied line's time, which is at or before the cut.
        seq += 1;
        session.frameFolded(seq, cut.ts_ms, .{ .turn_interrupted = .{ .turn = turn, .reason = .cancel } }, cut.seq) catch |err| return forkError(err);
    }
    const blobs = s.openDir(src_dir, "blobs") catch |err| switch (err) {
        error.NotFound => null,
        else => |io_err| return storage.ioFault(io_err),
    };
    defer if (blobs) |b| s.closeDir(b);
    const live = session.stage(blobs) catch |err| return forkError(err);
    session.phase = .{ .live = live };
    session.wrote(created);
    session.written_seq.store(session.env.s.io, seq);
    session.setSyncFile(live.log.file, seq);
    return session;
}

/// Where a child copy ends: the last whole line written at or before
/// `cut_ms`. Lines are written in time order, so it is a prefix.
fn findChildCut(env: *const Env, source: []const u8, src: storage.File, end: u64, cut_ms: u64) ForkError!ForkPointFound {
    const gpa = env.gpa;
    var reader = log_mod.ForwardReader.init(gpa, env.s, src, 0, end, 1);
    defer reader.deinit();
    const line1 = (reader.next() catch |err| return mapRead(err)) orelse return error.Corrupt;
    try forkReads(line1.header);
    if (line1.header.kind != .session_created) return error.Corrupt;
    const line1_end = line1.offset + line1.bytes.len;
    var cut: ForkPointFound = .{ .seq = 1, .end = line1_end, .line1_end = line1_end, .ts_ms = line1.header.ts_ms };
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    while (true) {
        const line = (reader.next() catch |err| switch (err) {
            error.Corrupt => break, // the good part ends here (D15)
            error.OutOfMemory => return error.OutOfMemory,
            else => |io_err| return storage.ioFault(io_err),
        }) orelse break;
        try forkReads(line.header);
        if (line.header.ts_ms > cut_ms) break;
        if (line.header.kind) |kind| switch (kind) {
            .item, .set => {
                _ = arena.reset(.retain_capacity);
                const body = schema.parseBody(arena.allocator(), kind, line.body()) catch |err| return corruptBody(err);
                var whole = true;
                for (body.blobRefs()) |hash| {
                    if (!try blobIsWhole(env, source, hash)) whole = false;
                }
                if (!whole) break;
            },
            else => {},
        };
        cut = .{ .seq = line.header.seq, .end = line.offset + line.bytes.len, .line1_end = line1_end, .ts_ms = line.header.ts_ms };
    }
    // A newer line past the cut refuses the copy too, whatever lines come
    // before it, as a resume of the child refuses it.
    try forkReadsRest(&reader);
    return cut;
}

/// The seq of the line where fork point `at` of `source` ends now, as
/// `.line` names it, so a fork chosen at `.now` keeps that end while the
/// source grows (D119).
pub fn forkPointLine(env: *const Env, source: []const u8, at: ForkPoint) ForkError!u64 {
    const source_log = try SourceLog.open(env, source);
    defer source_log.close(env.s);
    const point = try findForkPoint(env, source, source_log.file, source_log.end, at);
    return point.seq;
}

/// The source's state just past fork point `at`, as its fold stood then:
/// which children it had, and how each one's newest work stood (D97). When
/// the source is a fork and `at` falls in the history it copied, which ends
/// before the fork registers its copies, each copy stands as its source
/// child did at `at` (`addCopiesAt`). The caller frees it with `deinit`.
pub fn stateAt(env: *const Env, source: []const u8, at: ForkPoint) ForkError!fold.State {
    const s = env.s;
    const gpa = env.gpa;
    const source_log = try SourceLog.open(env, source);
    defer source_log.close(s);
    const src = source_log.file;
    const end = source_log.end;
    const point = try findForkPoint(env, source, src, end, at);

    var state: fold.State = .{};
    errdefer state.deinit(gpa);
    var reader = log_mod.ForwardReader.init(gpa, s, src, 0, point.end, 1);
    defer reader.deinit();
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    // A fork's own source's children before its fork point are not its own.
    // Only line 1 sets the fork point; a later session_created does not.
    var fork_seq: u64 = 0;
    while (reader.next() catch |err| return mapRead(err)) |line| {
        const kind = line.header.kind orelse continue;
        _ = arena.reset(.retain_capacity);
        const body = schema.parseBody(arena.allocator(), kind, line.body()) catch |err| return corruptBody(err);
        if (line.header.seq == 1 and body == .session_created) {
            if (body.session_created.forked_from) |origin| fork_seq = origin.seq;
        }
        try fold.apply(gpa, &state, fork_seq, .{ .seq = line.header.seq, .offset = line.offset, .body = body, .continues = continuesTurn(env.options.continuation_types, body) });
    }
    if (fork_seq > 0 and point.seq <= fork_seq) try addCopiesAt(env, src, end, point.seq, fork_seq, &state);
    return state;
}

/// A chain of copies is as long as the forks of forks that made it; the
/// bound only keeps a damaged trail from looping.
const max_copy_hops = 64;

/// Adds to `state` the copies that fork `src` registered right after its
/// copied lines, which end at `fork_seq`. Each one stands as its source
/// child did at `point_seq` in those lines, and one whose source child they
/// don't show there, or whose trail back to it is gone, is left out.
fn addCopiesAt(env: *const Env, src: storage.File, end: u64, point_seq: u64, fork_seq: u64, state: *fold.State) ForkError!void {
    const gpa = env.gpa;
    // The children of the fork's own source at the point.
    var inherited: fold.State = .{};
    defer inherited.deinit(gpa);
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const Registered = struct { id: []const u8, seq: u64 };
    var copies: std.ArrayList(Registered) = .empty;
    var line_arena = std.heap.ArenaAllocator.init(gpa);
    defer line_arena.deinit();
    var reader = log_mod.ForwardReader.init(gpa, env.s, src, 0, end, 1);
    defer reader.deinit();
    while (reader.next() catch |err| return mapRead(err)) |line| {
        const seq = line.header.seq;
        if (seq > point_seq and seq <= fork_seq) continue;
        const kind = line.header.kind orelse continue;
        // The first batch ends with the copies' registrations.
        if (seq > fork_seq and kind != .child_spawned and kind != .child_finished) break;
        _ = line_arena.reset(.retain_capacity);
        const body = schema.parseBody(line_arena.allocator(), kind, line.body()) catch |err| return corruptBody(err);
        if (seq <= point_seq) {
            try fold.apply(gpa, &inherited, 0, .{ .seq = seq, .offset = line.offset, .body = body, .continues = continuesTurn(env.options.continuation_types, body) });
        } else if (body == .child_spawned) {
            try copies.append(arena, .{ .id = try arena.dupe(u8, body.child_spawned.child), .seq = seq });
        }
    }
    for (copies.items) |copy| {
        const stood = (try sourceChildOf(env, arena, &inherited, copy.id)) orelse continue;
        try fold.apply(gpa, state, 0, .{ .seq = copy.seq, .offset = 0, .body = .{ .child_spawned = .{ .child = copy.id, .work_id = stood.work_id, .data = stood.spawn_data } } });
        if (!stood.open) {
            try fold.apply(gpa, state, 0, .{ .seq = copy.seq, .offset = 0, .body = .{ .child_finished = .{ .child = copy.id, .work_id = stood.work_id, .outcome = stood.outcome.?, .data = stood.finish_data } } });
        }
    }
}

/// The child of `inherited` that copy `id` was made from, followed back
/// through each copy's `forked_from`; null when the trail reaches a
/// session that is gone or damaged before it reaches such a child.
fn sourceChildOf(env: *const Env, arena: std.mem.Allocator, inherited: *const fold.State, id: []const u8) ForkError!?fold.Child {
    var at = id;
    for (0..max_copy_hops) |_| {
        const from = (try forkedFromOf(env, arena, at)) orelse return null;
        for (inherited.children.items) |child| {
            if (std.mem.eql(u8, child.id, from)) return child;
        }
        at = from;
    }
    return null;
}

/// Session `id`'s `forked_from` id, in `arena`; null when it has none or
/// its log is gone or damaged.
fn forkedFromOf(env: *const Env, arena: std.mem.Allocator, id: []const u8) ForkError!?[]const u8 {
    const log = SourceLog.open(env, id) catch |err| switch (err) {
        error.NotFound, error.Corrupt => return null,
        else => |e| return e,
    };
    defer log.close(env.s);
    var reader = log_mod.ForwardReader.init(env.gpa, env.s, log.file, 0, log.end, 1);
    defer reader.deinit();
    const line = (reader.next() catch |err| return mapRead(err)) orelse return null;
    if (line.header.kind != .session_created) return null;
    const body = schema.parseBody(arena, .session_created, line.body()) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.BadBody => return null,
    };
    const origin = body.session_created.forked_from orelse return null;
    return try arena.dupe(u8, origin.id);
}

fn forkError(err: AppendError) ForkError {
    return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        // Copied lines were checked on read; anything else is an I/O failure.
        error.InvalidTransition, error.SessionClosed, error.TooLarge => error.Io,
        else => |io_err| storage.ioFault(io_err),
    };
}

const ForkPointFound = struct {
    seq: u64,
    /// Offset just past line S in the source.
    end: u64,
    /// Offset just past line 1 in the source.
    line1_end: u64,
    /// Line S's time, where a copy of a child ends (D97).
    ts_ms: u64,
};

/// A fork refuses a source line of a newer format than fx reads, as a
/// resume does: copying it with the version fx writes would rewrite a
/// format fx does not know (RULES H2). Each pass 1 checks every line of the
/// source's good part, past its point too (`forkReadsRest`), so a fork
/// refuses every source a resume refuses, and holds every line pass 2
/// copies.
fn forkReads(header: schema.Header) error{UnsupportedVersion}!void {
    if (header.v > schema.version) return error.UnsupportedVersion;
}

/// Checks the lines `reader` has not read yet with `forkReads`, up to the
/// end of the log or its first damaged line, where a resume stops too.
fn forkReadsRest(reader: *log_mod.ForwardReader) ForkError!void {
    if (reader.damaged_at != null) return;
    while (true) {
        const line = (reader.next() catch |err| switch (err) {
            error.Corrupt => return,
            error.OutOfMemory => return error.OutOfMemory,
            else => |io_err| return storage.ioFault(io_err),
        }) orelse return;
        try forkReads(line.header);
    }
}

/// Pass 1 of a fork: where S is. Reading stops at the first damage: a bad
/// line, or a line naming a missing or damaged blob (D39).
fn findForkPoint(env: *const Env, source: []const u8, src: storage.File, end: u64, at: ForkPoint) ForkError!ForkPointFound {
    var reader = log_mod.ForwardReader.init(env.gpa, env.s, src, 0, end, 1);
    defer reader.deinit();
    const point = try forkPointIn(env, source, &reader, at);
    try forkReadsRest(&reader);
    return point;
}

fn forkPointIn(env: *const Env, source: []const u8, reader: *log_mod.ForwardReader, at: ForkPoint) ForkError!ForkPointFound {
    const gpa = env.gpa;
    const line1 = (reader.next() catch |err| return mapRead(err)) orelse return error.Corrupt;
    try forkReads(line1.header);
    if (line1.header.kind != .session_created) return error.Corrupt;
    const line1_end = line1.offset + line1.bytes.len;
    var before_first_turn: ForkPointFound = .{ .seq = 1, .end = line1_end, .line1_end = line1_end, .ts_ms = line1.header.ts_ms };
    var turn_seen = false;
    var turn_open = false;
    var last_end: ?ForkPointFound = null;
    var last_idle = before_first_turn;
    // Line 1 opens no turn and is no close line, so it is a line `.now` can
    // name, as it does while the first turn runs.
    if (at == .line and at.line == before_first_turn.seq) return before_first_turn;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    while (true) {
        const line = (reader.next() catch |err| switch (err) {
            error.Corrupt => break, // the good part ends here (D15)
            error.OutOfMemory => return error.OutOfMemory,
            else => |io_err| return storage.ioFault(io_err),
        }) orelse break;
        try forkReads(line.header);
        const here: ForkPointFound = .{ .seq = line.header.seq, .end = line.offset + line.bytes.len, .line1_end = line1_end, .ts_ms = line.header.ts_ms };
        const kind = line.header.kind orelse continue;
        switch (kind) {
            .turn_started => {
                turn_seen = true;
                turn_open = true;
            },
            .item, .set => {
                _ = arena.reset(.retain_capacity);
                const body = schema.parseBody(arena.allocator(), kind, line.body()) catch |err| return corruptBody(err);
                var whole = true;
                for (body.blobRefs()) |hash| {
                    if (!try blobIsWhole(env, source, hash)) whole = false;
                }
                if (!whole) break;
            },
            .turn_committed, .turn_interrupted => {
                _ = arena.reset(.retain_capacity);
                const body = schema.parseBody(arena.allocator(), kind, line.body()) catch |err| return corruptBody(err);
                const turn = switch (body) {
                    .turn_committed => |t| t.turn,
                    .turn_interrupted => |t| t.turn,
                    else => unreachable,
                };
                last_end = here;
                turn_open = false;
                if (at == .turn and at.turn == turn) return here;
            },
            else => {},
        }
        if (!turn_seen) before_first_turn = here;
        const idle = !turn_open and kind != .closed;
        if (idle) last_idle = here;
        if (at == .line and at.line == here.seq) return if (idle) here else error.InvalidForkPoint;
    }
    return switch (at) {
        .turn => |turn| if (turn == 0) before_first_turn else error.InvalidForkPoint,
        .last_good => last_end orelse error.InvalidForkPoint,
        .now => last_idle,
        .line => error.InvalidForkPoint,
    };
}

/// Pass 2 of a fork: appends the source's lines 2..S to the batch and folds
/// each at its offset in the fork. Lines are copied byte for byte, so their
/// crc holds, with two exceptions. A line of a version fx no longer writes
/// is framed again with the version it writes. A snapshot records byte
/// offsets, and the fork's line 1 has a different length, so each snapshot
/// is encoded again from the fork's own fold at that point, with the same
/// seq and time.
/// Any `input_accepted` pending at S is withdrawn right after S so the fork
/// does not inherit the source's queued prompts.
fn copyFolded(
    session: *Session,
    copied: []const u8,
    fork_seq: u64,
    seq: *u64,
    withdraw_ts_ms: u64,
) AppendError!void {
    const gpa = session.env.gpa;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    var encoded: std.ArrayList(u8) = .empty;
    defer encoded.deinit(gpa);
    var accepted_ids: std.ArrayList(u64) = .empty;
    defer accepted_ids.deinit(gpa);
    var settled_ids: std.AutoHashMapUnmanaged(u64, void) = .empty;
    defer settled_ids.deinit(gpa);
    var at: usize = 0;
    while (std.mem.findScalarPos(u8, copied, at, '\n')) |nl| : (at = nl + 1) {
        _ = arena.reset(.retain_capacity);
        const source_line = copied[at .. nl + 1];
        const source_header = log_mod.checkLine(source_line) catch |io_err| return storage.ioFault(io_err);
        // Pass 1 refused it (`forkReads`), so the source changed under the
        // fork. This holds for a snapshot too, though the fork encodes it
        // again rather than copying it.
        if (source_header.v > schema.version) return error.Io;
        const start = session.batch.items.len;
        if (source_header.kind == .snapshot) {
            encoded.clearRetainingCapacity();
            try session.frameMarked(source_header.seq, source_header.ts_ms, try session.snapshotBody(&encoded));
        } else {
            if (source_header.v == schema.first_version) {
                try session.batch.appendSlice(gpa, source_line);
            } else {
                // A line of a version fx no longer writes is copied with the
                // first one, which it means the same in (`schema.version`),
                // so an older fx reads the fork.
                log_mod.appendWithVersion(gpa, &session.batch, source_line, schema.first_version) catch |err| return switch (err) {
                    error.OutOfMemory => error.OutOfMemory,
                    error.TooLarge, error.BadLine => error.Io,
                };
            }
            try session.bounds.append(gpa, session.batch.items.len);
        }
        const line = session.batch.items[start..];
        const header = log_mod.checkLine(line) catch |io_err| return storage.ioFault(io_err);
        if (header.kind) |kind| {
            const body = schema.parseBody(arena.allocator(), kind, log_mod.lineBody(line, header)) catch |err| return switch (err) {
                error.OutOfMemory => error.OutOfMemory,
                error.BadBody => error.Io,
            };
            switch (body) {
                .input_accepted => |a| try accepted_ids.append(gpa, a.id),
                .input_delivered, .input_withdrawn => |r| try settled_ids.put(gpa, r.id, {}),
                else => {},
            }
            try fold.apply(gpa, &session.state, fork_seq, .{ .seq = header.seq, .offset = start, .body = body, .continues = continuesTurn(session.env.options.continuation_types, body) });
            if (kind == .snapshot) session.snapshot_bytes = 0 else session.addSnapshotBytes(kind, line.len);
        } else {
            session.state.last_seq = header.seq;
            session.addSnapshotBytes(null, line.len);
        }
    }
    for (accepted_ids.items) |input_id| {
        const entry = try settled_ids.getOrPut(gpa, input_id);
        if (entry.found_existing) continue;
        seq.* += 1;
        try session.frameFolded(seq.*, withdraw_ts_ms, .{ .input_withdrawn = .{ .id = input_id } }, fork_seq);
    }
    // The fork owns no children spawned before its fork point.
    std.debug.assert(session.state.children.items.len == 0);
}

const DeleteError = error{ NotFound, Busy, OutOfMemory } || storage.IoFault;

/// Test-only: the child ids a session owns, from its `child_spawned` lines. The
/// caller frees each id and the list.
pub fn childrenOf(env: *const Env, id_: []const u8) DeleteError![][]u8 {
    if (comptime !builtin.is_test) @compileError("childrenOf is test-only");
    const s = env.s;
    const gpa = env.gpa;
    if (!schema.validId(id_)) return error.NotFound;
    const dir = s.openDir(env.root, id_) catch |err| return notFoundOr(err);
    defer s.closeDir(dir);
    var children: std.ArrayList([]u8) = .empty;
    errdefer {
        for (children.items) |c| gpa.free(c);
        children.deinit(gpa);
    }
    try collectChildren(env, dir, &children);
    return children.toOwnedSlice(gpa);
}

/// Step 1 of a delete (`tests/tla/session_manager/Catalog.tla` `Trash`): Busy if the session is
/// open anywhere, else it is renamed to `.trash/{id}`, which makes it gone
/// for everyone at once. The caller then appends the index tombstone and
/// calls `purgeTrashed`; owned children are deleted first (`childrenOf`),
/// so a Busy child never leaves an orphan.
pub fn trashSession(env: *const Env, id_: []const u8) DeleteError!void {
    const s = env.s;
    if (!schema.validId(id_)) return error.NotFound;
    const dir = s.openDir(env.root, id_) catch |err| return notFoundOr(err);
    var dir_open = true;
    defer if (dir_open) s.closeDir(dir);
    const lock = s.openFile(dir, "lock", .read_write) catch |err| switch (err) {
        error.NotFound => null,
        else => |io_err| return storage.ioFault(io_err),
    };
    defer if (lock) |l| s.closeFile(l);
    if (lock) |l| if (!(s.tryLock(l) catch |io_err| return storage.ioFault(io_err))) return error.Busy;
    const trash = s.ensureDir(env.root, ".trash") catch |io_err| return storage.ioFault(io_err);
    defer s.closeDir(trash);
    s.deleteTree(trash, id_) catch |io_err| return storage.ioFault(io_err);
    s.closeDir(dir);
    dir_open = false;
    s.rename(env.root, id_, trash, id_) catch |err| return notFoundOr(err);
    s.syncDir(env.root) catch |io_err| return storage.ioFault(io_err);
    env.observeCatalog(id_, .trashed);
}

/// Step 3 of a delete (`Purge`): removes `.trash/{id}` and everything in it.
pub fn purgeTrashed(env: *const Env, id_: []const u8) DeleteError!void {
    const s = env.s;
    const trash = s.openDir(env.root, ".trash") catch |err| return notFoundOr(err);
    defer s.closeDir(trash);
    s.deleteTree(trash, id_) catch |io_err| return storage.ioFault(io_err);
    env.observeCatalog(id_, .purged);
}

/// Removes `.tmp/{id}`, the staging an abandoned import left (D59); a
/// missing one is nothing to do. Never touches a published session.
pub fn discardStaging(env: *const Env, id_: []const u8) storage.IoFault!void {
    const s = env.s;
    const tmp = s.openDir(env.root, ".tmp") catch |err| return switch (err) {
        error.NotFound => {},
        else => |io_err| storage.ioFault(io_err),
    };
    defer s.closeDir(tmp);
    s.deleteTree(tmp, id_) catch |io_err| return storage.ioFault(io_err);
}

pub const LockStatus = union(enum) {
    free,
    /// Held by another process; null when no valid PID was recorded.
    busy: ?i64,
};

fn currentPid() i64 {
    if (comptime builtin.target.os.tag == .wasi or builtin.target.os.tag == .freestanding) return 0;
    return std.c.getpid();
}

/// Whether another process has session `id_` open for writing, and its PID
/// when it recorded one. When none has, this holds the lock for an instant.
pub fn lockStatus(env: *const Env, id_: []const u8) DeleteError!LockStatus {
    const s = env.s;
    if (!schema.validId(id_)) return error.NotFound;
    const dir = s.openDir(env.root, id_) catch |err| return notFoundOr(err);
    defer s.closeDir(dir);
    const lock = s.openFile(dir, "lock", .read_write) catch |err| return switch (err) {
        error.NotFound => .free,
        else => |io_err| storage.ioFault(io_err),
    };
    defer s.closeFile(lock);
    if (!(s.tryLock(lock) catch |io_err| return storage.ioFault(io_err))) {
        return .{ .busy = s.readLockPid(lock) };
    }
    s.unlock(lock);
    return .free;
}

pub fn isBusy(env: *const Env, id_: []const u8) DeleteError!bool {
    return switch (try lockStatus(env, id_)) {
        .free => false,
        .busy => true,
    };
}

/// The distinct child ids named by `child_spawned` lines after the fork point. A fork's lines up to its
/// `forked_from.seq` are copies of its source's, and so are the children they name (`Identity.forkSeq`).
/// A log whose first line is not a readable `session_created` owns none.
fn collectChildren(env: *const Env, dir: storage.Dir, out: *std.ArrayList([]u8)) DeleteError!void {
    if (comptime !builtin.is_test) @compileError("collectChildren is test-only");
    const s = env.s;
    const gpa = env.gpa;
    const file = s.openFile(dir, "log.jsonl", .read_only) catch |err| return switch (err) {
        error.NotFound => {},
        else => |io_err| storage.ioFault(io_err),
    };
    defer s.closeFile(file);
    const len = s.length(file) catch |io_err| return storage.ioFault(io_err);
    var reader = log_mod.ForwardReader.init(gpa, s, file, 0, len, 1);
    defer reader.deinit();
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const first = (reader.next() catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Corrupt => return,
        else => |io_err| return storage.ioFault(io_err),
    }) orelse return;
    if (first.header.kind != .session_created) return;
    const created = schema.parseBody(arena.allocator(), .session_created, first.body()) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.BadBody => return,
    };
    const fork_seq: u64 = if (created.session_created.forked_from) |origin| origin.seq else 0;
    while (true) {
        const line = (reader.next() catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Corrupt => break, // a damaged log still deletes; its later children are not found
            // A read fault is not a damaged log: the delete fails, so no child is orphaned.
            else => |io_err| return storage.ioFault(io_err),
        }) orelse break;
        if (line.header.kind != .child_spawned or line.header.seq <= fork_seq) continue;
        _ = arena.reset(.retain_capacity);
        const body = schema.parseBody(arena.allocator(), .child_spawned, line.body()) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.BadBody => continue,
        };
        const child = body.child_spawned.child;
        for (out.items) |known| {
            if (std.mem.eql(u8, known, child)) break;
        } else {
            const copy = try gpa.dupe(u8, child);
            errdefer gpa.free(copy);
            try out.append(gpa, copy);
        }
    }
}

// ---------------------------------------------------------------------------
// Doctor

pub const Verified = struct {
    lines: u64,
    /// Offset of the first damaged line, if any; lines past it were not checked.
    damaged_at: ?u64,
    /// Snapshots whose state differs from the fold at their position.
    bad_snapshots: u64,
    /// Blobs a line names that are missing or fail their hash (D39).
    bad_blobs: u64 = 0,
    /// Offset of the first line left unchecked because the caller stopped
    /// the check; null when the check reached the end of the log.
    stopped_at: ?u64 = null,
};

pub const VerifyOptions = struct {
    /// `hash` reads each blob and checks its bytes against its name.
    /// `exists` only checks that each blob is a regular file, which costs
    /// one `stat` in place of an open, a read, and a hash per blob.
    blobs: enum { hash, exists } = .hash,
    /// Asked before each line is checked; when it says stop, the check ends
    /// there and `Verified.stopped_at` names the line.
    stop: ?Stop = null,
};

/// Asked between the steps of a long read, such as `verifySession`;
/// true ends the read there.
pub const Stop = struct {
    context: *anyopaque,
    requested: *const fn (context: *anyopaque) bool,

    pub fn now(stop: ?Stop) bool {
        const s = stop orelse return false;
        return s.requested(s.context);
    }
};

/// The blobs folder of the session being verified, opened on first use, and
/// the blobs already checked, so each is checked once however many lines
/// name it.
const BlobChecker = struct {
    s: storage.Storage,
    session_dir: storage.Dir,
    mode: @FieldType(VerifyOptions, "blobs"),
    folder: union(enum) { unopened, missing, open: storage.Dir } = .unopened,
    seen: std.StringHashMapUnmanaged(void) = .empty,
    names: std.heap.ArenaAllocator,

    fn init(gpa: std.mem.Allocator, s: storage.Storage, session_dir: storage.Dir, mode: @FieldType(VerifyOptions, "blobs")) BlobChecker {
        return .{ .s = s, .session_dir = session_dir, .mode = mode, .names = .init(gpa) };
    }

    fn deinit(c: *BlobChecker, gpa: std.mem.Allocator) void {
        if (c.folder == .open) c.s.closeDir(c.folder.open);
        c.seen.deinit(gpa);
        c.names.deinit();
    }

    /// Whether the blob is present and, in `hash` mode, matches its name.
    /// A blob already checked counts as whole: its first check reported it.
    fn whole(c: *BlobChecker, gpa: std.mem.Allocator, hash: []const u8) (error{OutOfMemory} || storage.IoFault)!bool {
        if (c.seen.contains(hash)) return true;
        try c.seen.put(gpa, try c.names.allocator().dupe(u8, hash), {});
        if (!schema.validBlobHash(hash)) return false;
        const blobs = switch (c.folder) {
            .open => |dir| dir,
            .missing => return false,
            .unopened => blk: {
                const dir = c.s.openDir(c.session_dir, "blobs") catch |err| switch (err) {
                    error.NotFound => {
                        c.folder = .missing;
                        return false;
                    },
                    else => return error.Io,
                };
                c.folder = .{ .open = dir };
                break :blk dir;
            },
        };
        switch (c.mode) {
            .exists => blobFileIn(c.s, blobs, hash) catch |err| switch (err) {
                error.NotFound => return false,
                else => |e| return e,
            },
            .hash => {
                const bytes = readBlobIn(c.s, blobs, gpa, hash) catch |err| switch (err) {
                    error.NotFound, error.Corrupt => return false,
                    else => |e| return e,
                };
                gpa.free(bytes);
            },
        }
        return true;
    }
};

/// Reads a whole log without its lock: every line's frame, checksum and
/// seq, and every snapshot against the fold at its position (a snapshot is
/// a cache that must equal what it replaces).
/// `options` choose the blob check and the stop.
pub fn verifySession(env: *const Env, id_: []const u8, options: VerifyOptions) OpenError!Verified {
    const s = env.s;
    const gpa = env.gpa;
    if (!schema.validId(id_)) return error.NotFound;
    const dir = s.openDir(env.root, id_) catch |err| return notFoundOr(err);
    defer s.closeDir(dir);
    const file = s.openFile(dir, "log.jsonl", .read_only) catch |err| return notFoundOr(err);
    defer s.closeFile(file);
    const len = s.length(file) catch |io_err| return storage.ioFault(io_err);
    const end = log_mod.lastLineEnd(s, file, len) catch |err| return mapRead(err);
    var reader = log_mod.ForwardReader.init(gpa, s, file, 0, end, 1);
    defer reader.deinit();
    var state: fold.State = .{};
    defer state.deinit(gpa);
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    var blobs = BlobChecker.init(gpa, s, dir, options.blobs);
    defer blobs.deinit(gpa);
    var result: Verified = .{ .lines = 0, .damaged_at = null, .bad_snapshots = 0 };
    var fork_seq: u64 = 0;
    while (true) {
        const line = (reader.next() catch |err| switch (err) {
            error.Corrupt => {
                result.damaged_at = reader.damaged_at;
                break;
            },
            error.OutOfMemory => return error.OutOfMemory,
            else => |io_err| return storage.ioFault(io_err),
        }) orelse break;
        // Asked only when a line is left, so a check that reached the end
        // is whole however late the stop comes.
        if (Stop.now(options.stop)) {
            result.stopped_at = line.offset;
            break;
        }
        result.lines += 1;
        _ = arena.reset(.retain_capacity);
        const kind = line.header.kind orelse continue;
        const body = schema.parseBody(arena.allocator(), kind, line.body()) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.BadBody => {
                result.damaged_at = line.offset;
                break;
            },
        };
        for (body.blobRefs()) |hash| {
            if (!try blobs.whole(gpa, hash)) result.bad_blobs += 1;
        }
        switch (body) {
            .session_created => |c| if (line.header.seq == 1) {
                fork_seq = if (c.forked_from) |o| o.seq else 0;
            },
            .snapshot => |snap| {
                const read = fold.decodeSnapshotState(gpa, arena.allocator(), snap.state) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    error.BadBody => {
                        result.bad_snapshots += 1;
                        continue;
                    },
                };
                var decoded = read.state;
                defer decoded.deinit(gpa);
                // A snapshot an older fx wrote holds no continued count; open
                // counts it from the lines before, as this replay did (D111).
                if (!read.counts_continued) {
                    decoded.continued = state.continued;
                    decoded.open_turn_continues = state.open_turn_continues;
                }
                decoded.last_seq = state.last_seq;
                decoded.clean_exit = state.clean_exit;
                // A snapshot copied from a fork's source carries its children
                // and the source's offsets for its inputs.
                if (line.header.seq <= fork_seq) {
                    decoded.clearChildren(gpa);
                    decoded.forgetOpenInputs(gpa);
                }
                // One that doesn't know the open inputs, as an older fx wrote
                // it, must hold everything else.
                const same = if (decoded.inputs_known) decoded.eql(&state) else decoded.eqlBesideInputs(&state);
                if (!same) result.bad_snapshots += 1;
            },
            else => {},
        }
        try fold.apply(gpa, &state, fork_seq, .{ .seq = line.header.seq, .offset = line.offset, .body = body, .continues = continuesTurn(env.options.continuation_types, body) });
    }
    return result;
}

/// What the catalog records about one session, read without its lock.
pub const Summary = struct {
    identity: Identity,
    state: fold.State,
    created_ms: u64,
    updated_ms: u64,
    /// The log these facts were read from: its length and modification time.
    /// A reader that cached this summary re-reads the log only when its own
    /// stamp differs from this one.
    log: LogStamp = .{},

    pub fn deinit(summary: *Summary, gpa: std.mem.Allocator) void {
        summary.identity.deinit(gpa);
        summary.state.deinit(gpa);
    }
};

/// A log's identity for a cached summary: its length and modification time.
/// Equal stamps mean the log cannot have changed, because a session log is
/// only ever appended to, never rewritten or renamed (D2, RULES H1).
pub const LogStamp = struct {
    len: u64 = 0,
    /// Milliseconds since the epoch; 0 when the system gave none.
    mtime_ms: u64 = 0,

    pub fn same(a: LogStamp, b: LogStamp) bool {
        return a.len == b.len and a.mtime_ms == b.mtime_ms;
    }
};

/// The stamp of an open log, read from its own handle. Zero when the system
/// will not say, which no reader can match, so the entry is repaired instead
/// of trusted.
fn stampOfLog(s: storage.Storage, file: storage.File) LogStamp {
    const st = s.statFile(file) catch return .{};
    return .{ .len = st.size, .mtime_ms = std.math.cast(u64, st.mtime_ms) orelse 0 };
}

/// Line 1, the newest snapshot and the tail of a session, read-only.
pub fn readSummary(env: *const Env, id_: []const u8) OpenError!Summary {
    const s = env.s;
    const gpa = env.gpa;
    if (!schema.validId(id_)) return error.NotFound;
    const dir = s.openDir(env.root, id_) catch |err| return notFoundOr(err);
    defer s.closeDir(dir);
    const file = s.openFile(dir, "log.jsonl", .read_only) catch |err| return notFoundOr(err);
    defer s.closeFile(file);
    // One stat of the open handle gives both the end and the stamp the
    // catalog stores with these facts.
    const st = s.statFile(file) catch |io_err| return storage.ioFault(io_err);
    const end = log_mod.lastLineEnd(s, file, st.size) catch |err| return mapRead(err);
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    var damaged_at: u64 = 0;
    const loaded = try loadFolded(env, &arena_state, file, end, &damaged_at, .list);
    return .{
        .identity = loaded.identity,
        .state = loaded.state,
        .created_ms = loaded.created_ms,
        .updated_ms = loaded.updated_ms,
        .log = .{ .len = st.size, .mtime_ms = std.math.cast(u64, st.mtime_ms) orelse 0 },
    };
}

const session_tests = struct {
    //! L2 behavior, through the Session only: data-flow.md scenarios 1 to 3 and
    //! 5 to 11. Runs with and without hooks; fault-only cases skip without.

    const session_mod = @import("session.zig");

    const testing = std.testing;
    const gpa = testing.allocator;
    const io = testing.io;
    const Fault = storage.Fault;
    const testing_allocator = @import("testing_allocator.zig");

    const TestEnv = struct {
        tmp: testing.TmpDir,
        fault: if (hooks) Fault else void,
        recorder: diag.Recorder,
        env: session_mod.Env,
        /// Set by `crash`: a crash closes written files unsynced by definition.
        crashed: bool = false,

        /// In place: `env` points into `t`, so `t` must not move afterwards.
        fn init(t: *TestEnv, options: session_mod.Options) void {
            t.crashed = false;
            t.tmp = testing.tmpDir(.{ .iterate = true });
            t.recorder = .{ .gpa = gpa, .io = io };
            if (hooks) t.fault = .init(gpa, io, 1);
            t.env = .{
                .gpa = gpa,
                .s = if (hooks) .{ .io = io, .fault = &t.fault } else .{ .io = io },
                .root = .{ .handle = t.tmp.dir },
                .options = options,
                .diagnostics = t.recorder.sink(),
            };
        }

        fn deinit(t: *TestEnv) void {
            if (hooks) {
                // Every written file was closed only after a sync.
                if (!t.crashed) testing.expectEqual(@as(usize, 0), t.fault.closed_unsynced) catch @panic("a written file was closed unsynced");
                t.fault.deinit();
            }
            t.recorder.deinit();
            t.tmp.cleanup();
        }

        fn kinds(t: *TestEnv, id: []const u8) ![]schema.Kind {
            var page = try session_mod.readPage(&t.env, gpa, id, .start, .forward, 1 << 20);
            defer page.deinit();
            const out = try gpa.alloc(schema.Kind, page.entries.len);
            for (page.entries, 0..) |entry, i| {
                try testing.expectEqual(@as(u64, i + 1), entry.seq);
                out[i] = entry.kind.?;
            }
            return out;
        }
    };

    /// fx dies: nothing more is written, and the kernel drops the flock.
    fn crash(t: *TestEnv, s: *Session) void {
        t.crashed = true;
        s.abandon();
    }

    fn expectKinds(t: *TestEnv, id: []const u8, expected: []const schema.Kind) !void {
        const got = try t.kinds(id);
        defer gpa.free(got);
        try testing.expectEqualSlices(schema.Kind, expected, got);
    }

    fn newRoot(t: *TestEnv) !*Session {
        return session_mod.openNew(&t.env, .{ .workspace = "/w", .host = .app });
    }

    fn resumeRoot(t: *TestEnv, id: []const u8) !*Session {
        return session_mod.openResume(&t.env, .{ .id = id, .workspace = "/w", .host = .app });
    }

    fn closeAndDestroy(s: *Session) !void {
        try s.close();
        s.destroy();
    }

    /// Delete as L3 composes it, minus the index: children first, then trash
    /// and purge.
    fn deleteWithoutIndex(env: *const session_mod.Env, id: []const u8) session_mod.DeleteError!void {
        const children = try session_mod.childrenOf(env, id);
        defer {
            for (children) |c| env.gpa.free(c);
            env.gpa.free(children);
        }
        for (children) |child| deleteWithoutIndex(env, child) catch |err| switch (err) {
            error.NotFound => {},
            else => return err,
        };
        try session_mod.trashSession(env, id);
        try session_mod.purgeTrashed(env, id);
    }

    const item: fold.Event = .{ .item = .{ .type = "assistant", .data = "{\"text\":\"piece\"}" } };

    /// The format version of each line of session `id`'s log, oldest first.
    fn lineVersions(t: *TestEnv, id: []const u8) ![]u32 {
        const dir = try t.env.s.openDir(t.env.root, id);
        defer t.env.s.closeDir(dir);
        const file = try t.env.s.openFile(dir, "log.jsonl", .read_only);
        defer t.env.s.closeFile(file);
        const bytes = try gpa.alloc(u8, @intCast(try t.env.s.length(file)));
        defer gpa.free(bytes);
        _ = try t.env.s.readAt(file, bytes, 0);
        var versions: std.ArrayList(u32) = .empty;
        errdefer versions.deinit(gpa);
        var at: usize = 0;
        while (std.mem.findScalarPos(u8, bytes, at, '\n')) |nl| : (at = nl + 1) {
            try versions.append(gpa, (try log_mod.checkLine(bytes[at .. nl + 1])).v);
        }
        return versions.toOwnedSlice(gpa);
    }

    /// Rewrites lines `from` and later of session `id`'s log with format
    /// version `v`: 2, as development builds wrote them after a compaction
    /// that kept a turn in progress in part records, or one newer than fx
    /// reads.
    fn raiseLines(t: *TestEnv, id: []const u8, from: usize, v: u32) !void {
        const path = try gpa.print("{s}/log.jsonl", .{id});
        defer gpa.free(path);
        const bytes = try t.tmp.dir.readFileAlloc(io, path, gpa, .limited(1 << 20));
        defer gpa.free(bytes);
        var raised: std.ArrayList(u8) = .empty;
        defer raised.deinit(gpa);
        var at: usize = 0;
        var number: usize = 1;
        while (std.mem.findScalarPos(u8, bytes, at, '\n')) |nl| : ({
            at = nl + 1;
            number += 1;
        }) {
            const line = bytes[at .. nl + 1];
            if (number < from) try raised.appendSlice(gpa, line) else try log_mod.appendWithVersion(gpa, &raised, line, v);
        }
        try t.tmp.dir.writeFile(io, .{ .sub_path = path, .data = raised.items });
    }

    /// A closed root session whose log has a compaction inside a turn, and
    /// version 2 from that line on.
    fn raisedRootId(t: *TestEnv) ![]u8 {
        const s = try newRoot(t);
        _ = try s.append(&.{ .turn_started, item });
        _ = try s.append(&.{ .{ .compacted = "{}" }, item, .turn_committed });
        const id = try gpa.dupe(u8, s.id());
        errdefer gpa.free(id);
        try closeAndDestroy(s);
        try raiseLines(t, id, 4, 2);
        const versions = try lineVersions(t, id);
        defer gpa.free(versions);
        try testing.expectEqual(@as(u32, 2), versions[versions.len - 1]);
        return id;
    }

    test "a session whose last lines have version 2 resumes, and every line written after them has the first version (RULES H2)" {
        var t: TestEnv = undefined;
        t.init(.{});
        defer t.deinit();
        const id = try raisedRootId(&t);
        defer gpa.free(id);
        const before = try lineVersions(&t, id);
        defer gpa.free(before);
        const r = try resumeRoot(&t, id);
        _ = try r.append(&.{ .turn_started, item, .turn_committed });
        crash(&t, r);
        // The resume's repair, the turn, and a later resume's lines all have
        // the first version, so the last lines an older fx checks do too.
        const again = try resumeRoot(&t, id);
        _ = try again.append(&.{ .turn_started, item, .turn_committed });
        try closeAndDestroy(again);
        const versions = try lineVersions(&t, id);
        defer gpa.free(versions);
        try testing.expect(versions.len >= before.len + 6);
        try testing.expectEqualSlices(u32, before, versions[0..before.len]);
        for (versions[before.len..]) |v| try testing.expectEqual(schema.first_version, v);
        // The raised lines in the middle still read.
        _ = try verifySession(&t.env, id, .{});
        const read = try t.kinds(id);
        defer gpa.free(read);
        try testing.expectEqual(versions.len, read.len);
        try testing.expectEqual(schema.Kind.compacted, read[3]);
    }

    test "a fork of a session with lines of version 2 writes every line with the first version (RULES H2)" {
        var t: TestEnv = undefined;
        t.init(.{});
        defer t.deinit();
        const id = try raisedRootId(&t);
        defer gpa.free(id);
        const f = try session_mod.openFork(&t.env, .{ .source = id, .at = .last_good, .workspace = "/w", .host = .app });
        const fork_id = try gpa.dupe(u8, f.id());
        defer gpa.free(fork_id);
        try closeAndDestroy(f);
        const forked = try lineVersions(&t, fork_id);
        defer gpa.free(forked);
        for (forked) |v| try testing.expectEqual(schema.first_version, v);
        const fork_kinds = try t.kinds(fork_id);
        defer gpa.free(fork_kinds);
        try testing.expect(std.mem.findScalar(schema.Kind, fork_kinds, .compacted) != null);
        _ = try verifySession(&t.env, fork_id, .{});
    }

    test "a fork of a session with lines of a newer version than fx reads fails and leaves the source as it was (RULES H2)" {
        var t: TestEnv = undefined;
        t.init(.{});
        defer t.deinit();
        const s = try newRoot(&t);
        _ = try s.append(&.{ .turn_started, item, .turn_committed });
        _ = try s.append(&.{ .turn_started, item, .turn_committed });
        const id = try gpa.dupe(u8, s.id());
        defer gpa.free(id);
        try closeAndDestroy(s);
        try raiseLines(&t, id, 2, schema.version + 1);
        const before = try lineVersions(&t, id);
        defer gpa.free(before);
        const points = [_]session_mod.ForkPoint{ .last_good, .now, .{ .turn = 1 }, .{ .turn = 2 }, .{ .line = 4 } };
        for (points) |at| {
            try testing.expectError(error.UnsupportedVersion, session_mod.openFork(&t.env, .{ .source = id, .at = at, .workspace = "/w", .host = .app }));
            try testing.expectError(error.UnsupportedVersion, session_mod.forkPointLine(&t.env, id, at));
        }
        const after = try lineVersions(&t, id);
        defer gpa.free(after);
        try testing.expectEqualSlices(u32, before, after);
    }

    test "a copy of a child with lines of a newer version than fx reads fails and leaves the child as it was (RULES H2)" {
        var t: TestEnv = undefined;
        t.init(.{});
        defer t.deinit();
        const s = try newRoot(&t);
        _ = try s.append(&.{ .turn_started, item, .turn_committed });
        const k = try newChild(&t, s.id());
        _ = try k.append(&.{ .turn_started, item, .turn_committed });
        const kid = try gpa.dupe(u8, k.id());
        defer gpa.free(kid);
        try closeAndDestroy(k);
        try raiseLines(&t, kid, 2, schema.version + 1);
        const before = try lineVersions(&t, kid);
        defer gpa.free(before);
        try testing.expectError(error.UnsupportedVersion, openChildCopy(&t.env, .{ .source = kid, .parent = s.id(), .workspace = "/w", .cut_ms = std.math.maxInt(u64) }));
        const after = try lineVersions(&t, kid);
        defer gpa.free(after);
        try testing.expectEqualSlices(u32, before, after);
        try closeAndDestroy(s);
    }

    test "a fork of a session with lines of a newer version than fx reads only after its fork point fails and leaves the source as it was (RULES H2)" {
        var t: TestEnv = undefined;
        t.init(.{});
        defer t.deinit();
        const s = try newRoot(&t);
        _ = try s.append(&.{ .turn_started, item, .turn_committed });
        _ = try s.append(&.{.{ .set = .{ .key = .permissions, .value = "{\"allow\":[]}" } }});
        _ = try s.append(&.{ .turn_started, item, .turn_committed });
        const id = try gpa.dupe(u8, s.id());
        defer gpa.free(id);
        try closeAndDestroy(s);
        // Turn 1 ends on line 4; the permissions, turn 2, and the close are newer.
        try raiseLines(&t, id, 5, schema.version + 1);
        const before = try lineVersions(&t, id);
        defer gpa.free(before);
        try testing.expectEqual(schema.first_version, before[3]);
        const points = [_]session_mod.ForkPoint{ .{ .turn = 0 }, .{ .turn = 1 }, .{ .line = 1 }, .{ .line = 4 } };
        for (points) |at| {
            try testing.expectError(error.UnsupportedVersion, session_mod.openFork(&t.env, .{ .source = id, .at = at, .workspace = "/w", .host = .app }));
            try testing.expectError(error.UnsupportedVersion, session_mod.forkPointLine(&t.env, id, at));
            try testing.expectError(error.UnsupportedVersion, session_mod.stateAt(&t.env, id, at));
        }
        const after = try lineVersions(&t, id);
        defer gpa.free(after);
        try testing.expectEqualSlices(u32, before, after);
    }

    test "a fork of a session whose line 1 alone has a newer version than fx reads fails (RULES H2)" {
        var t: TestEnv = undefined;
        t.init(.{});
        defer t.deinit();
        const s = try newRoot(&t);
        _ = try s.append(&.{ .turn_started, item, .turn_committed });
        const id = try gpa.dupe(u8, s.id());
        defer gpa.free(id);
        try closeAndDestroy(s);
        try raiseLines(&t, id, 1, schema.version + 1);
        try raiseLines(&t, id, 2, schema.first_version);
        const before = try lineVersions(&t, id);
        defer gpa.free(before);
        try testing.expectEqual(schema.version + 1, before[0]);
        for (before[1..]) |v| try testing.expectEqual(schema.first_version, v);
        const points = [_]session_mod.ForkPoint{ .{ .line = 1 }, .{ .turn = 0 }, .now };
        for (points) |at| {
            try testing.expectError(error.UnsupportedVersion, session_mod.openFork(&t.env, .{ .source = id, .at = at, .workspace = "/w", .host = .app }));
        }
        const after = try lineVersions(&t, id);
        defer gpa.free(after);
        try testing.expectEqualSlices(u32, before, after);
    }

    test "a copy of a child with a line of a newer version than fx reads past the cut fails, whatever lines come between (RULES H2)" {
        var t: TestEnv = undefined;
        t.init(.{});
        defer t.deinit();
        const s = try newRoot(&t);
        _ = try s.append(&.{ .turn_started, item, .turn_committed });
        const k = try newChild(&t, s.id());
        _ = try k.append(&.{ .turn_started, item, .turn_committed });
        const kid = try gpa.dupe(u8, k.id());
        defer gpa.free(kid);
        try closeAndDestroy(k);
        // Every line after line 1 is past a cut at time 0: line 2 has the
        // first version, and the lines after it are newer.
        try raiseLines(&t, kid, 3, schema.version + 1);
        const before = try lineVersions(&t, kid);
        defer gpa.free(before);
        try testing.expectEqual(schema.first_version, before[1]);
        try testing.expectError(error.UnsupportedVersion, openChildCopy(&t.env, .{ .source = kid, .parent = s.id(), .workspace = "/w", .cut_ms = 0 }));
        const after = try lineVersions(&t, kid);
        defer gpa.free(after);
        try testing.expectEqualSlices(u32, before, after);
        try closeAndDestroy(s);
    }

    test "pass 2 of a fork refuses a snapshot line of a newer version than fx reads, which pass 1 did not see (RULES H2)" {
        var t: TestEnv = undefined;
        t.init(.{ .snapshot_every_bytes = 1 });
        defer t.deinit();
        const s = try newRoot(&t);
        _ = try s.append(&.{ .turn_started, item, .turn_committed });
        const id = try gpa.dupe(u8, s.id());
        defer gpa.free(id);
        try closeAndDestroy(s);
        const path = try gpa.print("{s}/log.jsonl", .{id});
        defer gpa.free(path);
        const bytes = try t.tmp.dir.readFileAlloc(io, path, gpa, .limited(1 << 20));
        defer gpa.free(bytes);
        var newer: std.ArrayList(u8) = .empty;
        defer newer.deinit(gpa);
        var at: usize = 0;
        while (std.mem.findScalarPos(u8, bytes, at, '\n')) |nl| : (at = nl + 1) {
            const line = bytes[at .. nl + 1];
            if ((try log_mod.checkLine(line)).kind == .snapshot) {
                try log_mod.appendWithVersion(gpa, &newer, line, schema.version + 1);
                break;
            }
        }
        try testing.expect(newer.items.len > 0);
        const f = try openNew(&t.env, .{ .workspace = "/w", .host = .app });
        defer {
            f.phase = .closed;
            f.destroy();
        }
        f.batch.clearRetainingCapacity();
        f.bounds.clearRetainingCapacity();
        var seq: u64 = 1;
        try testing.expectError(error.Io, copyFolded(f, newer.items, 1, &seq, 0));
    }

    test "every line of a session has the first version, through a resume" {
        var t: TestEnv = undefined;
        t.init(.{});
        defer t.deinit();
        const s = try newRoot(&t);
        _ = try s.append(&.{ .turn_started, item, .{ .compacted = "{}" }, item, .turn_committed });
        const id = try gpa.dupe(u8, s.id());
        defer gpa.free(id);
        try closeAndDestroy(s);
        const r = try resumeRoot(&t, id);
        _ = try r.append(&.{ .turn_started, item, .turn_committed });
        try closeAndDestroy(r);
        const versions = try lineVersions(&t, id);
        defer gpa.free(versions);
        for (versions) |v| try testing.expectEqual(schema.first_version, v);
    }

    test "a session that never starts a turn leaves nothing on disk" {
        var t: TestEnv = undefined;
        t.init(.{});
        defer t.deinit();
        const s = try newRoot(&t);
        _ = try s.append(&.{.{ .set = .{ .key = .title, .value = "\"draft\"" } }});
        try testing.expectError(error.InvalidTransition, s.append(&.{item}));
        try closeAndDestroy(s);
        var listing = t.env.s.list(t.env.root);
        try testing.expectEqual(@as(?storage.Entry, null), try listing.next());
        try testing.expectEqual(@as(usize, 1), t.recorder.count(.held_lines_dropped));
    }

    test "the first turn publishes line 1, the held settings and the batch" {
        var t: TestEnv = undefined;
        t.init(.{});
        defer t.deinit();
        const s = try newRoot(&t);
        _ = try s.append(&.{.{ .set = .{ .key = .title, .value = "\"hello\"" } }});
        try testing.expectEqual(@as(u64, 4), try s.append(&.{ .turn_started, item }));
        const dir = try t.env.s.openDir(t.env.root, s.id());
        defer t.env.s.closeDir(dir);
        try testing.expectEqual(storage.Kind.file, (try t.env.s.stat(dir, "lock")).kind);
        try testing.expectEqual(storage.Kind.directory, (try t.env.s.stat(dir, "blobs")).kind);
        // The staging folder is empty again.
        const tmp = try t.env.s.openDir(t.env.root, ".tmp");
        defer t.env.s.closeDir(tmp);
        var listing = t.env.s.list(tmp);
        try testing.expectEqual(@as(?storage.Entry, null), try listing.next());

        try expectKinds(&t, s.id(), &.{ .session_created, .set, .turn_started, .item });
        _ = try s.append(&.{.turn_committed});
        var state = try s.stateCopy(gpa);
        defer state.deinit(gpa);
        try testing.expectEqualStrings("\"hello\"", state.title.?);
        try testing.expectEqual(@as(u64, 1), state.committed);
        const id = try gpa.dupe(u8, s.id());
        defer gpa.free(id);
        try closeAndDestroy(s);
        try expectKinds(&t, id, &.{ .session_created, .set, .turn_started, .item, .turn_committed, .closed });
    }

    test "a refused batch writes nothing" {
        var t: TestEnv = undefined;
        t.init(.{});
        defer t.deinit();
        const s = try newRoot(&t);
        defer closeAndDestroy(s) catch {};
        _ = try s.append(&.{.turn_started});
        try testing.expectError(error.InvalidTransition, s.append(&.{ item, .turn_started }));
        try testing.expectError(error.InvalidTransition, s.append(&.{ .turn_committed, .turn_committed }));
        try expectKinds(&t, s.id(), &.{ .session_created, .turn_started });
    }

    test "a crash leaves an open turn, and resume interrupts it" {
        var t: TestEnv = undefined;
        t.init(.{});
        defer t.deinit();
        const s = try newRoot(&t);
        _ = try s.append(&.{ .turn_started, item });
        const id = try gpa.dupe(u8, s.id());
        defer gpa.free(id);
        crash(&t, s);

        const r = try resumeRoot(&t, id);
        var state = try r.stateCopy(gpa);
        defer state.deinit(gpa);
        try testing.expectEqual(@as(?u64, null), state.open_turn);
        try testing.expectEqual(schema.Reason.crash, state.last_interrupted.?.reason);
        try testing.expect(!state.clean_exit);
        // The next turn is turn 2.
        _ = try r.append(&.{ .turn_started, item, .turn_committed });
        var after = try r.stateCopy(gpa);
        defer after.deinit(gpa);
        try testing.expectEqual(@as(u64, 2), after.last_turn);
        try closeAndDestroy(r);
        try expectKinds(&t, id, &.{ .session_created, .turn_started, .item, .turn_interrupted, .turn_started, .item, .turn_committed, .closed });
    }

    test "a turn the person cancelled stays cancelled through a crash: resume ends it as a cancel (D108)" {
        var t: TestEnv = undefined;
        t.init(.{});
        defer t.deinit();
        const s = try newRoot(&t);
        _ = try s.append(&.{ .turn_started, item });
        const marked_seq = try s.append(&.{.turn_cancelling});
        // The mark returns only after its own sync, so fx may then say the
        // turn is cancelled.
        s.sync_mutex.lockUncancelable(io);
        const synced = s.synced_seq;
        s.sync_mutex.unlock(io);
        try testing.expect(synced >= marked_seq);
        // The turn stays open and keeps taking its pieces.
        _ = try s.append(&.{item});
        var open = try s.stateCopy(gpa);
        defer open.deinit(gpa);
        try testing.expectEqual(@as(?u64, 1), open.open_turn);
        try testing.expect(open.open_turn_cancelling);
        const id = try gpa.dupe(u8, s.id());
        defer gpa.free(id);
        crash(&t, s);

        const r = try resumeRoot(&t, id);
        var state = try r.stateCopy(gpa);
        defer state.deinit(gpa);
        try testing.expectEqual(@as(?u64, null), state.open_turn);
        try testing.expect(!state.open_turn_cancelling);
        try testing.expectEqual(schema.Reason.cancel, state.last_interrupted.?.reason);
        try closeAndDestroy(r);
        try expectKinds(&t, id, &.{ .session_created, .turn_started, .item, .turn_cancelling, .item, .turn_interrupted, .closed });
    }

    /// An item whose data is `len` bytes of text, too large for any reserve.
    fn largeItem(len: usize) !struct { data: []u8, event: fold.Event } {
        const data = try gpa.alloc(u8, len + 11);
        @memcpy(data[0..9], "{\"text\":\"");
        @memset(data[9 .. len + 9], 'x');
        @memcpy(data[len + 9 ..], "\"}");
        return .{ .data = data, .event = .{ .item = .{ .type = "assistant", .data = data } } };
    }

    test "a cancel on a disk that filled after the turn's first write lands in the log's reserve, synced, and survives a power loss (D117)" {
        if (!hooks or !storage.reserve_supported_for_test) return error.SkipZigTest;
        var t: TestEnv = undefined;
        t.init(.{});
        defer t.deinit();
        const s = try newRoot(&t);
        _ = try s.append(&.{ .turn_started, item });
        const id = try gpa.dupe(u8, s.id());
        defer gpa.free(id);

        // The disk fills and stays full. The turn's next piece needs new
        // blocks, so the disk refuses it.
        t.fault.disk_full = true;
        const large = try largeItem(200 * 1024);
        defer gpa.free(large.data);
        try testing.expectError(error.NoSpaceLeft, s.append(&.{large.event}));
        try testing.expectEqual(@as(?storage.IoFault, error.NoSpaceLeft), s.failedCause());

        // The cancel's mark still lands, and returns only after its sync, so
        // fx may say the turn is cancelled (`tests/tla/turn_cancel/TurnCancel.tla`
        // FullDiskCancelKept).
        const marked_seq = try s.append(&.{.turn_cancelling});
        s.sync_mutex.lockUncancelable(io);
        const synced = s.synced_seq;
        s.sync_mutex.unlock(io);
        try testing.expect(synced >= marked_seq);
        // Nothing else lands after it, and the session keeps its cause (D40).
        try testing.expectError(error.NoSpaceLeft, s.append(&.{item}));
        try testing.expectError(error.NoSpaceLeft, s.append(&.{.turn_cancelling}));

        crash(&t, s);
        _ = t.fault.powerLoss();
        t.fault.reboot();
        t.fault.disk_full = false;
        try expectKinds(&t, id, &.{ .session_created, .turn_started, .item, .turn_cancelling });
        const r = try resumeRoot(&t, id);
        var state = try r.stateCopy(gpa);
        defer state.deinit(gpa);
        try testing.expectEqual(schema.Reason.cancel, state.last_interrupted.?.reason);
        try closeAndDestroy(r);
    }

    test "a snapshot the full disk has no room for touches nothing and fails nothing, and the mark still lands after the next refused write (D117, D114)" {
        if (!hooks or !storage.reserve_supported_for_test) return error.SkipZigTest;
        var t: TestEnv = undefined;
        t.init(.{ .snapshot_every_bytes = 1 });
        defer t.deinit();
        const s = try newRoot(&t);
        _ = try s.append(&.{ .turn_started, item });
        const id = try gpa.dupe(u8, s.id());
        defer gpa.free(id);
        t.fault.disk_full = true;

        // An item that leaves exactly the reserve lands; the snapshot after
        // it would reach into the reserve, so the disk refuses it untouched.
        const live = &s.phase.live;
        var probe: std.ArrayList(u8) = .empty;
        defer probe.deinit(gpa);
        try s.frame(&probe, live.log.next_seq, s.timestamp(), .{ .item = .{ .turn = 1, .type = "assistant", .data = "{\"text\":\"\"}" } });
        const large = try largeItem(@intCast(live.log.reserved_end - live.log.end - log_mod.reserve_bytes - probe.items.len));
        defer gpa.free(large.data);
        const len = try logLen(&t, id);
        _ = try s.append(&.{large.event});
        try testing.expectEqual(live.log.reserved_end, live.log.end + log_mod.reserve_bytes);
        try testing.expectEqual(@as(usize, 1), t.recorder.count(.snapshot_write_failed));
        try testing.expectEqual(@as(?storage.IoFault, null), s.failedCause());
        try testing.expectEqual(live.log.end, try logLen(&t, id));
        try testing.expect(live.log.end > len);

        // The next piece is refused untouched, and the mark lands after it.
        try testing.expectError(error.NoSpaceLeft, s.append(&.{item}));
        _ = try s.append(&.{.turn_cancelling});
        crash(&t, s);
        const kinds = try t.kinds(id);
        defer gpa.free(kinds);
        try testing.expectEqualSlices(schema.Kind, &.{ .item, .turn_cancelling }, kinds[kinds.len - 2 ..]);
    }

    test "a sync that failed after the full disk's clean refusal leaves the log's bytes unknown, so the reserve takes no mark (D40, D117)" {
        if (!hooks or !storage.reserve_supported_for_test) return error.SkipZigTest;
        var t: TestEnv = undefined;
        t.init(.{});
        defer t.deinit();
        const s = try newRoot(&t);
        _ = try s.append(&.{ .turn_started, item });
        const id = try gpa.dupe(u8, s.id());
        defer gpa.free(id);
        // A piece lands and waits for a sync.
        _ = try s.append(&.{item});
        // The disk fills, and the next piece is refused before it touches
        // the log: the session is failed cleanly, with room for the mark.
        t.fault.disk_full = true;
        const large = try largeItem(200 * 1024);
        defer gpa.free(large.data);
        try testing.expectError(error.NoSpaceLeft, s.append(&.{large.event}));
        // Then the sync of the piece before it fails, as another thread's
        // sync outside the session's lock does.
        t.fault.fail_next_sync = true;
        try testing.expectError(error.Io, s.syncThrough(s.state.last_seq));
        // The bytes the log holds are unknown now, so the mark stays out.
        try testing.expectError(error.NoSpaceLeft, s.append(&.{.turn_cancelling}));
        crash(&t, s);
        const kinds = try t.kinds(id);
        defer gpa.free(kinds);
        try testing.expect(std.mem.findScalar(schema.Kind, kinds, .turn_cancelling) == null);
    }

    test "a write the full disk tore is cut back, and the session takes no mark after it (D40, D117, D123)" {
        if (!hooks) return error.SkipZigTest;
        var t: TestEnv = undefined;
        t.init(.{});
        defer t.deinit();
        const s = try newRoot(&t);
        _ = try s.append(&.{ .turn_started, item });
        const id = try gpa.dupe(u8, s.id());
        defer gpa.free(id);
        // Some bytes of the piece land, then the disk refuses the rest.
        t.fault.fail_error = error.NoSpace;
        t.fault.next_write = .{ .keep = 10, .then = .fail };
        try testing.expectError(error.NoSpaceLeft, s.append(&.{item}));
        try testing.expectError(error.NoSpaceLeft, s.append(&.{.turn_cancelling}));
        crash(&t, s);
        try expectKinds(&t, id, &.{ .session_created, .turn_started, .item });
    }

    /// A session with one committed turn and one accepted prompt, id 2.
    fn newRootWithAcceptedPrompt(t: *TestEnv) !*Session {
        const s = try newRoot(t);
        _ = try s.append(&.{ .turn_started, item, .turn_committed });
        _ = try s.append(&.{.{ .input_accepted = .{ .id = 2, .text = "two" } }});
        return s;
    }

    test "a prompt's batch that a file-size limit tears at any byte is cut back, so an open finds none of its lines and the prompt still open (D123)" {
        if (!hooks) return error.SkipZigTest;
        const batch = [_]fold.Event{ .turn_started, item, .{ .input_delivered = .{ .id = 2 } } };
        const batch_len = probe: {
            var t: TestEnv = undefined;
            t.init(.{});
            defer t.deinit();
            const s = try newRootWithAcceptedPrompt(&t);
            const before = try logLen(&t, s.id());
            _ = try s.append(&batch);
            const after = try logLen(&t, s.id());
            try closeAndDestroy(s);
            break :probe after - before;
        };
        // From no byte to every byte: a write can fail after all of it landed.
        var keep: usize = 0;
        while (keep <= batch_len) : (keep += 1) {
            var t: TestEnv = undefined;
            t.init(.{});
            defer t.deinit();
            const s = try newRootWithAcceptedPrompt(&t);
            const id = try gpa.dupe(u8, s.id());
            defer gpa.free(id);
            t.fault.fail_error = error.TooBig;
            t.fault.next_write = .{ .keep = keep, .then = .fail };
            try testing.expectError(error.FileTooBig, s.append(&batch));
            crash(&t, s);
            try expectKinds(&t, id, &.{ .session_created, .turn_started, .item, .turn_committed, .input_accepted });
            const r = try resumeRoot(&t, id);
            var state = try r.stateCopy(gpa);
            defer state.deinit(gpa);
            try testing.expectEqual(@as(?u64, null), state.open_turn);
            try testing.expectEqual(@as(usize, 1), state.open_inputs.items.len);
            try testing.expectEqual(@as(u64, 2), state.open_inputs.items[0].id);
            try closeAndDestroy(r);
        }
    }

    test "a torn prompt's batch whose cut back fails too fails the session, and the next open cuts only the torn line, as before (D123)" {
        if (!hooks) return error.SkipZigTest;
        var t: TestEnv = undefined;
        t.init(.{});
        defer t.deinit();
        const s = try newRootWithAcceptedPrompt(&t);
        const id = try gpa.dupe(u8, s.id());
        defer gpa.free(id);
        // The turn's start lands whole, the item only in part.
        t.fault.fail_error = error.TooBig;
        t.fault.next_write = .{ .keep = 100, .then = .fail };
        t.fault.fail_next_set_length = true;
        try testing.expectError(error.FileTooBig, s.append(&.{ .turn_started, item, .{ .input_delivered = .{ .id = 2 } } }));
        try testing.expectError(error.FileTooBig, s.append(&.{item}));
        crash(&t, s);
        try expectKinds(&t, id, &.{ .session_created, .turn_started, .item, .turn_committed, .input_accepted, .turn_started });
    }

    test "close ends a turn the person cancelled as a cancel, not as closed (D108)" {
        var t: TestEnv = undefined;
        t.init(.{});
        defer t.deinit();
        const s = try newRoot(&t);
        _ = try s.append(&.{ .turn_started, item, .turn_cancelling });
        const id = try gpa.dupe(u8, s.id());
        defer gpa.free(id);
        try closeAndDestroy(s);
        try expectKinds(&t, id, &.{ .session_created, .turn_started, .item, .turn_cancelling, .turn_interrupted, .closed });
        const r = try resumeRoot(&t, id);
        var state = try r.stateCopy(gpa);
        defer state.deinit(gpa);
        try testing.expectEqual(schema.Reason.cancel, state.last_interrupted.?.reason);
        try closeAndDestroy(r);
    }

    test "a cancel mark needs an open turn, once per turn (D108)" {
        var t: TestEnv = undefined;
        t.init(.{});
        defer t.deinit();
        const s = try newRoot(&t);
        _ = try s.append(&.{ .turn_started, .turn_committed });
        try testing.expectError(error.InvalidTransition, s.append(&.{.turn_cancelling}));
        _ = try s.append(&.{ .turn_started, .turn_cancelling });
        try testing.expectError(error.InvalidTransition, s.append(&.{.turn_cancelling}));
        _ = try s.append(&.{.{ .turn_interrupted = .cancel }});
        try closeAndDestroy(s);
    }

    /// Returns once the wall clock shows a later millisecond than when called.
    fn nextMillisecond() !void {
        const start = std.Io.Timestamp.now(io, .real).toMilliseconds();
        while (std.Io.Timestamp.now(io, .real).toMilliseconds() == start) try io.sleep(.fromMilliseconds(1), .awake);
    }

    test "only messages move the updated time, read back past a later snapshot (D110)" {
        var t: TestEnv = undefined;
        // A snapshot after every batch, so a resume starts after the last message.
        t.init(.{ .snapshot_every_bytes = 1, .message_types = &.{ "user", "assistant", "steering" } });
        defer t.deinit();
        const s = try newRoot(&t);
        _ = try s.append(&.{ .turn_started, item });
        var worked = try s.stateCopy(gpa);
        defer worked.deinit(gpa);
        const id = try gpa.dupe(u8, s.id());
        defer gpa.free(id);
        crash(&t, s);

        // The crash repair, the move to another workspace, a title, and the
        // close are lines fx writes later; none of them is a message.
        try nextMillisecond();
        const r = try session_mod.openResume(&t.env, .{ .id = id, .workspace = "/x", .host = .app });
        _ = try r.append(&.{.{ .set = .{ .key = .title, .value = "\"later\"" } }});
        var reopened = try r.stateCopy(gpa);
        defer reopened.deinit(gpa);
        try testing.expectEqual(worked.updated_ms, reopened.updated_ms);
        try closeAndDestroy(r);
        var listed = try session_mod.readSummary(&t.env, id);
        defer listed.deinit(gpa);
        try testing.expectEqual(worked.updated_ms, listed.updated_ms);

        // A new turn's answer is a message.
        try nextMillisecond();
        const again = try resumeRoot(&t, id);
        _ = try again.append(&.{ .turn_started, item, .turn_committed });
        var turned = try again.stateCopy(gpa);
        defer turned.deinit(gpa);
        try testing.expect(turned.updated_ms > worked.updated_ms);
        try closeAndDestroy(again);
        var relisted = try session_mod.readSummary(&t.env, id);
        defer relisted.deinit(gpa);
        try testing.expectEqual(turned.updated_ms, relisted.updated_ms);
    }

    test "damage behind the newest snapshot ends the search for the last message, not the open (D37, D110)" {
        if (!hooks) return error.SkipZigTest;
        var t: TestEnv = undefined;
        // A snapshot after every batch, so the last turn's lines sit behind one.
        t.init(.{ .snapshot_every_bytes = 1, .message_types = &.{ "user", "assistant", "steering" } });
        defer t.deinit();
        const s = try newRoot(&t);
        _ = try s.append(&.{ .turn_started, item, .turn_committed });
        var said = try s.stateCopy(gpa);
        defer said.deinit(gpa);
        try nextMillisecond();
        _ = try s.append(&.{ .turn_started, .{ .item = .{ .type = "tool_call", .data = "{\"name\":\"read\"}" } }, .turn_committed });
        const id = try gpa.dupe(u8, s.id());
        defer gpa.free(id);
        try closeAndDestroy(s);

        // One bit of the tool call's line, which no message follows.
        var path_buffer: [300]u8 = undefined;
        const path = try std.mem.print(&path_buffer, "{s}/log.jsonl", .{id});
        const bytes = try t.tmp.dir.readFileAlloc(io, path, gpa, .limited(1 << 20));
        defer gpa.free(bytes);
        const at = std.mem.find(u8, bytes, "\"tool_call\"").?;
        const dir = try t.env.s.openDir(t.env.root, id);
        defer t.env.s.closeDir(dir);
        try @import("storage_fault.zig").flipBit(io, dir, "log.jsonl", at + 3, 1);

        // Open reads only the snapshot and the tail after it, so the session
        // opens; its time is the newest turn line the scan saw.
        const r = try resumeRoot(&t, id);
        var reopened = try r.stateCopy(gpa);
        defer reopened.deinit(gpa);
        try testing.expectEqual(@as(u64, 2), reopened.committed);
        try testing.expect(reopened.updated_ms > said.updated_ms);
        try closeAndDestroy(r);
        var listed = try session_mod.readSummary(&t.env, id);
        defer listed.deinit(gpa);
        try testing.expectEqual(reopened.updated_ms, listed.updated_ms);
    }

    test "a snapshot an older fx wrote without the continued count is counted from the lines before it (D111)" {
        var t: TestEnv = undefined;
        // A snapshot after every batch, so the last line is one.
        t.init(.{ .snapshot_every_bytes = 1, .message_types = &.{ "user", "assistant", "steering" }, .continuation_types = &.{"turn_continued"} });
        defer t.deinit();
        const s = try newRoot(&t);
        _ = try s.append(&.{ .turn_started, item, .turn_committed });
        _ = try s.append(&.{ .turn_started, item });
        const id = try gpa.dupe(u8, s.id());
        defer gpa.free(id);
        crash(&t, s);
        // fx sends the cut-off turn again.
        const r = try resumeRoot(&t, id);
        _ = try r.append(&.{ .turn_started, .{ .item = .{ .type = "turn_continued", .data = "{}" } }, item, .turn_committed });
        crash(&t, r);

        // Write the newest snapshot again as an older fx did, without
        // `continued`, so its state alone counts the cut-off turn twice.
        var path_buffer: [300]u8 = undefined;
        const path = try std.mem.print(&path_buffer, "{s}/log.jsonl", .{id});
        const bytes = try t.tmp.dir.readFileAlloc(io, path, gpa, .limited(1 << 20));
        defer gpa.free(bytes);
        const last_start = (std.mem.findScalarLast(u8, bytes[0 .. bytes.len - 1], '\n') orelse return error.TestUnexpectedResult) + 1;
        const payload = try log_mod.checkFrame(bytes[last_start..]);
        try testing.expect(std.mem.find(u8, payload, "\"kind\":\"snapshot\"") != null);
        const older = try std.mem.replaceOwned(u8, gpa, payload, ",\"continued\":1", "");
        defer gpa.free(older);
        try testing.expect(older.len < payload.len);
        var rewritten: std.ArrayList(u8) = .empty;
        defer rewritten.deinit(gpa);
        try rewritten.appendSlice(gpa, bytes[0..last_start]);
        try log_mod.appendFramed(gpa, &rewritten, older);
        try t.tmp.dir.writeFile(io, .{ .sub_path = path, .data = rewritten.items });

        var listed = try session_mod.readSummary(&t.env, id);
        defer listed.deinit(gpa);
        try testing.expectEqual(@as(u64, 2), listed.state.committed);
        try testing.expectEqual(@as(u64, 1), listed.state.interrupted);
        try testing.expectEqual(@as(u64, 1), listed.state.continued);
        try testing.expectEqual(@as(u64, 2), listed.state.listedTurns());
    }

    /// The log of `id` as an fx from before D111 and D114 left it: no
    /// snapshot holds `continued` or the open inputs. Says whether any line
    /// changed.
    fn asOlderFx(t: *TestEnv, id: []const u8) !bool {
        var path_buffer: [300]u8 = undefined;
        const path = try std.mem.print(&path_buffer, "{s}/log.jsonl", .{id});
        const bytes = try t.tmp.dir.readFileAlloc(io, path, gpa, .limited(1 << 24));
        defer gpa.free(bytes);
        const older = try session_mod.testLogWithOlderSnapshots(gpa, bytes);
        defer gpa.free(older);
        try t.tmp.dir.writeFile(io, .{ .sub_path = path, .data = older });
        return !std.mem.eql(u8, bytes, older);
    }

    fn recounts() u64 {
        return session_mod.test_recounts.load(.monotonic);
    }

    /// `resumed` is the state a fold of every line of `id` gives now.
    fn expectFullFold(t: *TestEnv, id: []const u8, resumed: *const fold.State) !void {
        var reference = try fullFold(t, id);
        defer reference.deinit(gpa);
        try testing.expectEqual(reference.inputs_known, resumed.inputs_known);
        try testing.expectEqual(reference.continued, resumed.continued);
        try testing.expect(resumed.eql(&reference));
    }

    fn logLen(t: *TestEnv, id: []const u8) !u64 {
        var path_buffer: [300]u8 = undefined;
        const path = try std.mem.print(&path_buffer, "{s}/log.jsonl", .{id});
        return (try t.tmp.dir.statFile(io, path, .{})).size;
    }

    test "an open of a snapshot an older fx wrote counts what it lacks once and writes it back, so later opens and list reads count nothing (D114)" {
        var t: TestEnv = undefined;
        // A snapshot after every batch, so every one is rewritten as older.
        t.init(.{ .snapshot_every_bytes = 1, .message_types = &.{ "user", "assistant", "steering" }, .continuation_types = &.{"turn_continued"} });
        defer t.deinit();
        const s = try newRoot(&t);
        _ = try s.append(&.{ .{ .input_accepted = .{ .id = 1, .text = "one" } }, .turn_started, item, .{ .input_delivered = .{ .id = 1 } }, .turn_committed });
        _ = try s.append(&.{ .turn_started, item });
        const id = try gpa.dupe(u8, s.id());
        defer gpa.free(id);
        crash(&t, s);
        // fx sends the cut-off turn again, and two more prompts come: one
        // withdrawn, one still open.
        const r = try resumeRoot(&t, id);
        _ = try r.append(&.{ .turn_started, .{ .item = .{ .type = "turn_continued", .data = "{}" } }, item, .turn_committed });
        _ = try r.append(&.{ .{ .input_accepted = .{ .id = 2, .text = "two" } }, .{ .input_withdrawn = .{ .id = 2 } }, .{ .input_accepted = .{ .id = 3, .text = "three" } } });
        try closeAndDestroy(r);
        try testing.expect(try asOlderFx(&t, id));

        // A list read counts the continued turns, as it did.
        const before = recounts();
        {
            var listed = try session_mod.readSummary(&t.env, id);
            defer listed.deinit(gpa);
            try testing.expectEqual(@as(u64, 1), listed.state.continued);
        }
        try testing.expectEqual(before + 1, recounts());

        // The first open counts both, in one read, and writes them back.
        const first = try resumeRoot(&t, id);
        try testing.expectEqual(before + 2, recounts());
        {
            var state = try first.stateCopy(gpa);
            defer state.deinit(gpa);
            try testing.expect(state.inputs_known);
            try testing.expectEqual(@as(usize, 1), state.open_inputs.items.len);
            try testing.expectEqual(@as(u64, 3), state.open_inputs.items[0].id);
            try testing.expectEqual(@as(u64, 1), state.continued);
            try expectFullFold(&t, id, &state);
        }
        try closeAndDestroy(first);
        {
            const kinds = try t.kinds(id);
            defer gpa.free(kinds);
            try testing.expectEqualSlices(schema.Kind, &.{ .closed, .snapshot, .closed }, kinds[kinds.len - 3 ..]);
        }

        // Neither a list read nor a reopen counts again, or writes again.
        {
            var listed = try session_mod.readSummary(&t.env, id);
            defer listed.deinit(gpa);
            try testing.expectEqual(@as(u64, 1), listed.state.continued);
        }
        const second = try resumeRoot(&t, id);
        try testing.expectEqual(before + 2, recounts());
        {
            var state = try second.stateCopy(gpa);
            defer state.deinit(gpa);
            try expectFullFold(&t, id, &state);
        }
        try closeAndDestroy(second);
        {
            const kinds = try t.kinds(id);
            defer gpa.free(kinds);
            try testing.expectEqualSlices(schema.Kind, &.{ .closed, .snapshot, .closed, .closed }, kinds[kinds.len - 4 ..]);
        }
        const verified = try session_mod.verifySession(&t.env, id, .{});
        try testing.expectEqual(@as(?u64, null), verified.damaged_at);
        try testing.expectEqual(@as(u64, 0), verified.bad_snapshots);
    }

    /// One random log, rewritten as an older fx left it, then opened twice:
    /// each open's state is a full fold's, and only the first counts.
    fn expectUpgradeIsFullFold(seed: u64) !void {
        var prng = std.Random.DefaultPrng.init(seed);
        const random = prng.random();
        var t: TestEnv = undefined;
        t.init(.{ .snapshot_every_bytes = random.uintAtMost(u64, 1024) + 1, .message_types = &.{ "user", "assistant", "steering" }, .continuation_types = &.{"turn_continued"} });
        defer t.deinit();
        var s = try newRoot(&t);
        const id = try gpa.dupe(u8, s.id());
        defer gpa.free(id);
        var next_id: u64 = 1;
        var open: std.ArrayList(u64) = .empty;
        defer open.deinit(gpa);
        var text_buffer: [32]u8 = undefined;
        for (0..30) |_| {
            switch (random.uintLessThan(u8, 10)) {
                0, 1, 2 => {
                    const text = try std.mem.print(&text_buffer, "prompt {d}", .{next_id});
                    _ = try s.append(&.{.{ .input_accepted = .{ .id = next_id, .text = text } }});
                    try open.append(gpa, next_id);
                    next_id += 1 + random.uintLessThan(u64, 3);
                },
                3, 4 => if (open.items.len > 0) {
                    const settled = open.swapRemove(random.uintLessThan(usize, open.items.len));
                    _ = try s.append(&.{if (random.boolean()) .{ .input_delivered = .{ .id = settled } } else .{ .input_withdrawn = .{ .id = settled } }});
                },
                5, 6 => _ = try s.append(&.{ .turn_started, item, .turn_committed }),
                7 => _ = try s.append(&.{ .turn_started, .{ .item = .{ .type = "turn_continued", .data = "{}" } }, item, if (random.boolean()) .turn_committed else .{ .turn_interrupted = .cancel } }),
                8 => {
                    // A turn a crash cuts off.
                    _ = try s.append(&.{ .turn_started, item });
                    crash(&t, s);
                    s = try resumeRoot(&t, id);
                },
                else => if (random.uintLessThan(u8, 4) == 0) {
                    // A settle of an id no line accepted: the fold gives up on
                    // the inputs, and a scan of the whole log reads them.
                    _ = try s.append(&.{.{ .input_withdrawn = .{ .id = next_id + 100 } }});
                },
            }
        }
        if (random.boolean()) try closeAndDestroy(s) else crash(&t, s);
        const older = try asOlderFx(&t, id);

        const before = recounts();
        const first = try resumeRoot(&t, id);
        const counted = recounts() - before;
        if (older) try testing.expectEqual(@as(u64, 1), counted) else try testing.expect(counted <= 1);
        {
            var state = try first.stateCopy(gpa);
            defer state.deinit(gpa);
            try expectFullFold(&t, id, &state);
        }
        try closeAndDestroy(first);
        const second = try resumeRoot(&t, id);
        try testing.expectEqual(before + counted, recounts());
        {
            var state = try second.stateCopy(gpa);
            defer state.deinit(gpa);
            try expectFullFold(&t, id, &state);
        }
        try closeAndDestroy(second);
    }

    test "an upgrading open keeps the open inputs and continued count a full fold gives, over random logs, and the next open counts nothing (D114)" {
        var seed: u64 = 0;
        while (seed < 48) : (seed += 1) expectUpgradeIsFullFold(seed) catch |err| {
            std.debug.print("seed {d}\n", .{seed});
            return err;
        };
    }

    test "a crash inside the upgrade's snapshot leaves a cut line, and the next open counts and writes it again (D114)" {
        var t: TestEnv = undefined;
        t.init(.{ .snapshot_every_bytes = 1, .message_types = &.{ "user", "assistant", "steering" }, .continuation_types = &.{"turn_continued"} });
        defer t.deinit();
        const s = try newRoot(&t);
        _ = try s.append(&.{ .{ .input_accepted = .{ .id = 1, .text = "one" } }, .turn_started, item, .turn_committed });
        _ = try s.append(&.{ .turn_started, .{ .item = .{ .type = "turn_continued", .data = "{}" } }, item, .turn_committed });
        const id = try gpa.dupe(u8, s.id());
        defer gpa.free(id);
        try closeAndDestroy(s);
        try testing.expect(try asOlderFx(&t, id));
        const closed_len = try logLen(&t, id);

        const before = recounts();
        const first = try resumeRoot(&t, id);
        crash(&t, first);
        // fx died inside the snapshot's write: half the line is on disk.
        const written = try logLen(&t, id);
        try testing.expect(written > closed_len);
        {
            var path_buffer: [300]u8 = undefined;
            const path = try std.mem.print(&path_buffer, "{s}/log.jsonl", .{id});
            const bytes = try t.tmp.dir.readFileAlloc(io, path, gpa, .limited(1 << 24));
            defer gpa.free(bytes);
            try t.tmp.dir.writeFile(io, .{ .sub_path = path, .data = bytes[0 .. closed_len + (written - closed_len) / 2] });
        }

        const second = try resumeRoot(&t, id);
        try testing.expectEqual(before + 2, recounts());
        {
            var state = try second.stateCopy(gpa);
            defer state.deinit(gpa);
            try testing.expect(state.inputs_known);
            try expectFullFold(&t, id, &state);
        }
        try closeAndDestroy(second);
        {
            const kinds = try t.kinds(id);
            defer gpa.free(kinds);
            try testing.expectEqualSlices(schema.Kind, &.{ .closed, .snapshot, .closed }, kinds[kinds.len - 3 ..]);
        }
        const third = try resumeRoot(&t, id);
        try testing.expectEqual(before + 2, recounts());
        try closeAndDestroy(third);
    }

    test "an open whose upgrade snapshot fails to write, on a full disk, a quota or an I/O error, cuts it back and goes on, and the next open writes it (D114)" {
        if (!hooks) return error.SkipZigTest;
        // A quota reads as NoSpace too (`storage.translate`).
        for ([_]storage.Error{ error.NoSpace, error.Io }) |cause| {
            var t: TestEnv = undefined;
            t.init(.{ .snapshot_every_bytes = 1, .message_types = &.{ "user", "assistant", "steering" }, .continuation_types = &.{"turn_continued"} });
            defer t.deinit();
            const s = try newRoot(&t);
            _ = try s.append(&.{ .{ .input_accepted = .{ .id = 1, .text = "one" } }, .turn_started, item, .turn_committed });
            _ = try s.append(&.{ .turn_started, .{ .item = .{ .type = "turn_continued", .data = "{}" } }, item, .turn_committed });
            _ = try s.append(&.{.{ .input_accepted = .{ .id = 2, .text = "two" } }});
            const id = try gpa.dupe(u8, s.id());
            defer gpa.free(id);
            try closeAndDestroy(s);
            try testing.expect(try asOlderFx(&t, id));
            const len = try logLen(&t, id);
            // No snapshot of the turn below, so only an open writes one.
            t.env.options.snapshot_every_bytes = 1 << 30;

            // The open's first write is the snapshot: half of it lands, then
            // the disk refuses the rest.
            t.fault.fail_error = cause;
            t.fault.next_write = .{ .keep = 40, .then = .fail };
            const before = recounts();
            const first = try resumeRoot(&t, id);
            try testing.expectEqual(@as(?storage.Fault.WritePlan, null), t.fault.next_write);
            try testing.expectEqual(before + 1, recounts());
            try testing.expectEqual(@as(usize, 1), t.recorder.count(.snapshot_write_failed));
            // Cut back: the log is as it was, with no torn bytes.
            try testing.expectEqual(len, try logLen(&t, id));
            {
                // The open keeps what it counted: the history and the open
                // inputs a full fold gives.
                var state = try first.stateCopy(gpa);
                defer state.deinit(gpa);
                try testing.expect(state.inputs_known);
                try testing.expectEqual(@as(usize, 2), state.open_inputs.items.len);
                try testing.expectEqual(@as(u64, 1), state.open_inputs.items[0].id);
                try testing.expectEqual(@as(u64, 2), state.open_inputs.items[1].id);
                try expectFullFold(&t, id, &state);
            }
            // The session still writes, and its close line is whole.
            _ = try first.append(&.{ .turn_started, item, .turn_committed });
            try closeAndDestroy(first);
            {
                var page = try session_mod.readPage(&t.env, gpa, id, .start, .forward, 1 << 20);
                defer page.deinit();
                try testing.expect(!page.damaged);
                try testing.expectEqual(schema.Kind.closed, page.entries[page.entries.len - 1].kind.?);
            }

            // The next open counts again and writes the snapshot.
            const second = try resumeRoot(&t, id);
            try testing.expectEqual(before + 2, recounts());
            try closeAndDestroy(second);
            const third = try resumeRoot(&t, id);
            try testing.expectEqual(before + 2, recounts());
            {
                var state = try third.stateCopy(gpa);
                defer state.deinit(gpa);
                try expectFullFold(&t, id, &state);
            }
            try closeAndDestroy(third);
        }
    }

    /// Whether all of `id`'s log would survive a power loss now.
    fn logDurable(t: *TestEnv, id: []const u8) !bool {
        var dir = try t.tmp.dir.openDir(io, id, .{});
        defer dir.close(io);
        return t.fault.isDurable(.{ .handle = dir }, "log.jsonl", try logLen(t, id));
    }

    test "a snapshot after an append's batch that fails to write, on a full disk, a quota or an I/O error, is cut back, and the batch stands, synced" {
        if (!hooks) return error.SkipZigTest;
        for ([_]storage.Error{ error.NoSpace, error.Io }) |cause| {
            var t: TestEnv = undefined;
            t.init(.{ .snapshot_every_bytes = 1 });
            defer t.deinit();
            const s = try newRoot(&t);
            _ = try s.append(&.{ .turn_started, item, .turn_committed });
            const id = try gpa.dupe(u8, s.id());
            defer gpa.free(id);
            const len = try logLen(&t, id);

            // The batch lands whole; half the snapshot after it does, then
            // the disk refuses the rest.
            t.fault.fail_error = cause;
            t.fault.next_write = .{ .after_calls = 1, .keep = 40, .then = .fail };
            _ = try s.append(&.{ .turn_started, item, .turn_committed });
            try testing.expectEqual(@as(?storage.Fault.WritePlan, null), t.fault.next_write);
            try testing.expectEqual(@as(usize, 1), t.recorder.count(.snapshot_write_failed));
            try testing.expectEqual(@as(?storage.IoFault, null), s.failedCause());
            // Cut back to the batch's end, which the append synced.
            try testing.expect(try logLen(&t, id) > len);
            try testing.expect(try logDurable(&t, id));
            {
                var page = try session_mod.readPage(&t.env, gpa, id, .start, .forward, 1 << 20);
                defer page.deinit();
                try testing.expect(!page.damaged);
                try testing.expectEqual(schema.Kind.turn_committed, page.entries[page.entries.len - 1].kind.?);
            }
            // The session still writes, and the next append writes the snapshot.
            _ = try s.append(&.{ .turn_started, item, .turn_committed });
            try closeAndDestroy(s);
            const kinds = try t.kinds(id);
            defer gpa.free(kinds);
            try testing.expectEqualSlices(schema.Kind, &.{ .turn_committed, .snapshot, .closed }, kinds[kinds.len - 3 ..]);
        }
    }

    test "after a snapshot that fails to write, the next try waits for snapshot_every_bytes more, so a full disk is not tried on every append" {
        if (!hooks) return error.SkipZigTest;
        const every: u64 = 2048;
        var t: TestEnv = undefined;
        t.init(.{ .snapshot_every_bytes = every });
        defer t.deinit();
        const s = try newRoot(&t);
        _ = try s.append(&.{.turn_started});
        const id = try gpa.dupe(u8, s.id());
        defer gpa.free(id);

        // Every append plans its snapshot to fail; a plan the append left
        // unused means it tried no snapshot.
        t.fault.fail_error = error.NoSpace;
        var tries: std.ArrayList(u64) = .empty;
        defer tries.deinit(gpa);
        var longest: u64 = 0;
        for (0..400) |_| {
            const before = try logLen(&t, id);
            t.fault.next_write = .{ .after_calls = 1, .keep = 10, .then = .fail };
            _ = try s.append(&.{item});
            const after = try logLen(&t, id);
            longest = @max(longest, after - before);
            if (t.fault.next_write == null) try tries.append(gpa, after) else t.fault.next_write = null;
        }
        try testing.expectEqual(tries.items.len, t.recorder.count(.snapshot_write_failed));
        try testing.expect(tries.items.len >= 3);
        // Each try waits as long as after a snapshot that was written.
        for (tries.items[1..], tries.items[0 .. tries.items.len - 1]) |next, prev| {
            try testing.expect(next - prev >= every);
            try testing.expect(next - prev < every + longest);
        }
        try testing.expectEqual(@as(?storage.IoFault, null), s.failedCause());
        _ = try s.append(&.{.turn_committed});
        try closeAndDestroy(s);
    }

    test "an import whose snapshot fails to write, on a full disk, a quota or an I/O error, is cut back, and the import is published" {
        if (!hooks) return error.SkipZigTest;
        for ([_]storage.Error{ error.NoSpace, error.Io }) |cause| {
            var t: TestEnv = undefined;
            t.init(.{ .snapshot_every_bytes = 1 });
            defer t.deinit();
            const s = try session_mod.openNew(&t.env, .{ .workspace = "/w", .host = .app, .import = true });
            _ = try s.append(&.{ .turn_started, item, .turn_committed });
            _ = try s.append(&.{ .turn_started, item, .turn_committed });
            const id = try gpa.dupe(u8, s.id());
            defer gpa.free(id);

            // The staged log lands whole; half the snapshot after it does.
            t.fault.fail_error = cause;
            t.fault.next_write = .{ .after_calls = 1, .keep = 40, .then = .fail };
            try s.publishImport();
            try testing.expectEqual(@as(?storage.Fault.WritePlan, null), t.fault.next_write);
            try testing.expectEqual(@as(usize, 1), t.recorder.count(.snapshot_write_failed));
            try testing.expectEqual(@as(?storage.IoFault, null), s.failedCause());
            try testing.expect(try logDurable(&t, id));
            {
                // Cut back to the staged log's end: both turns, whole.
                var page = try session_mod.readPage(&t.env, gpa, id, .start, .forward, 1 << 20);
                defer page.deinit();
                try testing.expect(!page.damaged);
                try testing.expectEqual(schema.Kind.turn_committed, page.entries[page.entries.len - 1].kind.?);
            }
            _ = try s.append(&.{ .turn_started, item, .turn_committed });
            try closeAndDestroy(s);
        }
    }

    test "a snapshot after an append's batch that fails to write and cannot be cut back fails the append and the session" {
        if (!hooks) return error.SkipZigTest;
        var t: TestEnv = undefined;
        t.init(.{ .snapshot_every_bytes = 1 });
        defer t.deinit();
        const s = try newRoot(&t);
        _ = try s.append(&.{ .turn_started, item, .turn_committed });
        t.fault.fail_error = error.NoSpace;
        t.fault.next_write = .{ .after_calls = 1, .keep = 40, .then = .fail };
        t.fault.fail_next_set_length = true;
        try testing.expectError(error.NoSpaceLeft, s.append(&.{ .turn_started, item, .turn_committed }));
        try testing.expect(!t.fault.fail_next_set_length);
        try testing.expectEqual(@as(?storage.IoFault, error.NoSpaceLeft), s.failedCause());
        try testing.expectEqual(@as(usize, 0), t.recorder.count(.snapshot_write_failed));
        // The torn snapshot stays on disk, so the session ends as a crash does.
        crash(&t, s);
    }

    test "an open whose count of the lines before an older snapshot finds one damaged leaves the inputs unknown and writes no snapshot (D114)" {
        var t: TestEnv = undefined;
        t.init(.{ .snapshot_every_bytes = 1, .message_types = &.{ "user", "assistant", "steering" }, .continuation_types = &.{"turn_continued"} });
        defer t.deinit();
        const s = try newRoot(&t);
        _ = try s.append(&.{ .{ .input_accepted = .{ .id = 1, .text = "one" } }, .turn_started, item, .turn_committed });
        _ = try s.append(&.{ .turn_started, .{ .item = .{ .type = "turn_continued", .data = "{}" } }, item, .turn_committed });
        const id = try gpa.dupe(u8, s.id());
        defer gpa.free(id);
        try closeAndDestroy(s);
        try testing.expect(try asOlderFx(&t, id));
        {
            // One byte of the input's line, before the newest snapshot, goes
            // bad: its CRC no longer matches.
            var path_buffer: [300]u8 = undefined;
            const path = try std.mem.print(&path_buffer, "{s}/log.jsonl", .{id});
            const bytes = try t.tmp.dir.readFileAlloc(io, path, gpa, .limited(1 << 24));
            defer gpa.free(bytes);
            const at = std.mem.find(u8, bytes, "\"text\":\"one\"").?;
            try testing.expect(at < std.mem.findLast(u8, bytes, "\"kind\":\"snapshot\"").?);
            bytes[at + "\"text\":\"o".len] = 'x';
            try t.tmp.dir.writeFile(io, .{ .sub_path = path, .data = bytes });
        }
        const len = try logLen(&t, id);
        t.env.options.snapshot_every_bytes = 1 << 30;

        const before = recounts();
        const opened = try resumeRoot(&t, id);
        try testing.expectEqual(before + 1, recounts());
        {
            var state = try opened.stateCopy(gpa);
            defer state.deinit(gpa);
            try testing.expect(!state.inputs_known);
        }
        // No snapshot written back, and none tried.
        try testing.expectEqual(len, try logLen(&t, id));
        try testing.expectEqual(@as(usize, 0), t.recorder.count(.snapshot_write_failed));
        try closeAndDestroy(opened);
        // So the next open counts again.
        const second = try resumeRoot(&t, id);
        try testing.expectEqual(before + 2, recounts());
        try closeAndDestroy(second);
    }

    test "an open whose upgrade snapshot fails to write and cannot be cut back gives up the open with the write's fault (D114)" {
        if (!hooks) return error.SkipZigTest;
        var t: TestEnv = undefined;
        t.init(.{ .snapshot_every_bytes = 1, .message_types = &.{ "user", "assistant", "steering" }, .continuation_types = &.{"turn_continued"} });
        defer t.deinit();
        const s = try newRoot(&t);
        _ = try s.append(&.{ .{ .input_accepted = .{ .id = 1, .text = "one" } }, .turn_started, item, .turn_committed });
        _ = try s.append(&.{ .turn_started, .{ .item = .{ .type = "turn_continued", .data = "{}" } }, item, .turn_committed });
        const id = try gpa.dupe(u8, s.id());
        defer gpa.free(id);
        try closeAndDestroy(s);
        try testing.expect(try asOlderFx(&t, id));
        const len = try logLen(&t, id);
        t.env.options.snapshot_every_bytes = 1 << 30;

        t.fault.fail_error = error.NoSpace;
        t.fault.next_write = .{ .keep = 40, .then = .fail };
        t.fault.fail_next_set_length = true;
        try testing.expectError(error.NoSpaceLeft, resumeRoot(&t, id));
        try testing.expect(!t.fault.fail_next_set_length);
        try testing.expectEqual(@as(usize, 0), t.recorder.count(.snapshot_write_failed));
        // The torn snapshot stays, as after a crash in its write.
        try testing.expectEqual(len + 40, try logLen(&t, id));
        t.crashed = true;
        // The next open cuts the torn bytes, counts again, and writes it.
        const before = recounts();
        const second = try resumeRoot(&t, id);
        try testing.expectEqual(before + 1, recounts());
        {
            var state = try second.stateCopy(gpa);
            defer state.deinit(gpa);
            try testing.expect(state.inputs_known);
            try expectFullFold(&t, id, &state);
        }
        try closeAndDestroy(second);
    }

    test "a fork whose newest snapshot it copied forgets those inputs, counts its own from its lines on its first open, and writes them back (D114)" {
        var t: TestEnv = undefined;
        t.init(.{ .snapshot_every_bytes = 1 });
        defer t.deinit();
        const s = try newRoot(&t);
        _ = try s.append(&.{ .{ .input_accepted = .{ .id = 1, .text = "one" } }, .turn_started, item, .{ .input_delivered = .{ .id = 1 } }, .turn_committed });
        _ = try s.append(&.{ .{ .input_accepted = .{ .id = 2, .text = "two" } }, .turn_started, item, .turn_committed });
        _ = try s.append(&.{ .{ .input_accepted = .{ .id = 3, .text = "three" } }, .turn_started, item, .turn_committed });
        const id = try gpa.dupe(u8, s.id());
        defer gpa.free(id);
        try closeAndDestroy(s);
        // The fork writes no snapshot of its own, so its newest is a copy.
        t.env.options.snapshot_every_bytes = 1 << 30;
        const f = try session_mod.openFork(&t.env, .{ .source = id, .at = .{ .turn = 2 }, .workspace = "/w", .host = .app });
        const fork_id = try gpa.dupe(u8, f.id());
        defer gpa.free(fork_id);
        try closeAndDestroy(f);

        const before = recounts();
        const first = try resumeRoot(&t, fork_id);
        try testing.expectEqual(before + 1, recounts());
        {
            var state = try first.stateCopy(gpa);
            defer state.deinit(gpa);
            try testing.expect(state.inputs_known);
            // Its offsets are the fork's own lines'.
            try expectFullFold(&t, fork_id, &state);
        }
        try closeAndDestroy(first);
        const second = try resumeRoot(&t, fork_id);
        try testing.expectEqual(before + 1, recounts());
        try closeAndDestroy(second);
    }

    test "while one open of an older snapshot holds the session, a second gets Busy, counts nothing and writes nothing (D114)" {
        var t: TestEnv = undefined;
        t.init(.{ .snapshot_every_bytes = 1, .continuation_types = &.{"turn_continued"} });
        defer t.deinit();
        const s = try newRoot(&t);
        _ = try s.append(&.{ .{ .input_accepted = .{ .id = 1, .text = "one" } }, .turn_started, item, .turn_committed });
        const id = try gpa.dupe(u8, s.id());
        defer gpa.free(id);
        try closeAndDestroy(s);
        try testing.expect(try asOlderFx(&t, id));
        const first = try resumeRoot(&t, id);
        const len = try logLen(&t, id);
        const before = recounts();
        try testing.expectError(error.Busy, session_mod.openResume(&t.env, .{ .id = id, .workspace = "/w", .host = .app, .lock_wait_ms = 0 }));
        try testing.expectEqual(before, recounts());
        try testing.expectEqual(len, try logLen(&t, id));
        try closeAndDestroy(first);
    }

    /// The place of the line `id`'s log holds at `seq`.
    fn lineAt(t: *TestEnv, id: []const u8, seq: u64) !session_mod.Cursor {
        var page = try session_mod.readPage(&t.env, gpa, id, .start, .forward, 1 << 20);
        defer page.deinit();
        for (page.entries) |entry| {
            if (entry.seq == seq) return .{ .offset = entry.offset, .seq = entry.seq };
        }
        return error.TestUnexpectedResult;
    }

    test "a kept place for the report lines is written once in a snapshot, read back by the next open, and not by a fork (D115)" {
        var t: TestEnv = undefined;
        t.init(.{ .snapshot_every_bytes = 1 << 30 });
        defer t.deinit();
        const s = try newRoot(&t);
        _ = try s.append(&.{ .turn_started, item, .turn_committed });
        _ = try s.append(&.{ .{ .child_spawned = .{ .child = "c", .work_id = "w" } }, .{ .child_finished = .{ .child = "c", .work_id = "w", .outcome = .ok } } });
        _ = try s.append(&.{ .turn_started, item, .turn_committed });
        const id = try gpa.dupe(u8, s.id());
        defer gpa.free(id);
        const finish = try lineAt(&t, id, 6);
        try s.keepReportsFrom(finish);
        try expectKinds(&t, id, &.{ .session_created, .turn_started, .item, .turn_committed, .child_spawned, .child_finished, .turn_started, .item, .turn_committed, .snapshot });
        // The same place, or one before it, writes nothing more.
        try s.keepReportsFrom(finish);
        try s.keepReportsFrom(try lineAt(&t, id, 5));
        {
            const kinds = try t.kinds(id);
            defer gpa.free(kinds);
            try testing.expectEqual(@as(usize, 10), kinds.len);
        }
        try closeAndDestroy(s);

        const r = try resumeRoot(&t, id);
        {
            var state = try r.stateCopy(gpa);
            defer state.deinit(gpa);
            try testing.expectEqual(fold.ReportsFrom{ .offset = finish.offset, .seq = finish.seq }, state.reports_from.?);
        }
        try closeAndDestroy(r);
        const verified = try session_mod.verifySession(&t.env, id, .{});
        try testing.expectEqual(@as(u64, 0), verified.bad_snapshots);

        // A fork's lines are its own: it keeps no place of its source's.
        const f = try session_mod.openFork(&t.env, .{ .source = id, .at = .{ .turn = 2 }, .workspace = "/w", .host = .app });
        const fork_id = try gpa.dupe(u8, f.id());
        defer gpa.free(fork_id);
        try closeAndDestroy(f);
        const fr = try resumeRoot(&t, fork_id);
        {
            var state = try fr.stateCopy(gpa);
            defer state.deinit(gpa);
            try testing.expectEqual(@as(?fold.ReportsFrom, null), state.reports_from);
        }
        try closeAndDestroy(fr);
    }

    test "a kept place for the report lines in a shape this fx can't read is dropped and reported, and the open goes on (D115)" {
        for ([_][]const u8{ "[1,0]", "[2]", "[-1,0]", "[18446744073709551616,0]", "\"bad\"", "null", "{}" }) |shape| {
            var t: TestEnv = undefined;
            t.init(.{ .snapshot_every_bytes = 1 << 30 });
            defer t.deinit();
            const s = try newRoot(&t);
            _ = try s.append(&.{ .turn_started, item, .turn_committed });
            _ = try s.append(&.{ .{ .child_spawned = .{ .child = "c", .work_id = "w" } }, .{ .child_finished = .{ .child = "c", .work_id = "w", .outcome = .ok } } });
            const id = try gpa.dupe(u8, s.id());
            defer gpa.free(id);
            const finish = try lineAt(&t, id, 6);
            try s.keepReportsFrom(finish);
            crash(&t, s);

            var path_buffer: [300]u8 = undefined;
            const path = try std.mem.print(&path_buffer, "{s}/log.jsonl", .{id});
            const bytes = try t.tmp.dir.readFileAlloc(io, path, gpa, .limited(1 << 20));
            defer gpa.free(bytes);
            var field_buffer: [64]u8 = undefined;
            var shape_buffer: [64]u8 = undefined;
            const edited = try session_mod.testLogWithNewestSnapshotEdited(
                gpa,
                bytes,
                try std.mem.print(&field_buffer, "\"reports_from\":[{d},{d}]", .{ finish.seq, finish.offset }),
                try std.mem.print(&shape_buffer, "\"reports_from\":{s}", .{shape}),
            );
            defer gpa.free(edited);
            try t.tmp.dir.writeFile(io, .{ .sub_path = path, .data = edited });

            const r = try resumeRoot(&t, id);
            {
                var state = try r.stateCopy(gpa);
                defer state.deinit(gpa);
                try testing.expectEqual(@as(?fold.ReportsFrom, null), state.reports_from);
                try expectFullFold(&t, id, &state);
            }
            try testing.expectEqual(@as(usize, 1), t.recorder.count(.reports_from_dropped));
            try closeAndDestroy(r);
        }
    }

    test "a fork keeps no place for the report lines at or before its fork point, only one past it (D115)" {
        var t: TestEnv = undefined;
        t.init(.{ .snapshot_every_bytes = 1 << 30 });
        defer t.deinit();
        const s = try newRoot(&t);
        _ = try s.append(&.{ .turn_started, item, .turn_committed });
        _ = try s.append(&.{ .{ .child_spawned = .{ .child = "c", .work_id = "w" } }, .{ .child_finished = .{ .child = "c", .work_id = "w", .outcome = .ok } } });
        _ = try s.append(&.{ .turn_started, item, .turn_committed });
        const id = try gpa.dupe(u8, s.id());
        defer gpa.free(id);
        try closeAndDestroy(s);

        const f = try session_mod.openFork(&t.env, .{ .source = id, .at = .{ .turn = 2 }, .workspace = "/w", .host = .app });
        const fork_id = try gpa.dupe(u8, f.id());
        defer gpa.free(fork_id);
        const before = try t.kinds(fork_id);
        defer gpa.free(before);
        // The source's finish line, which the fork's log holds before its fork point.
        try testing.expect(f.identity.forkSeq() >= 6);
        try f.keepReportsFrom(try lineAt(&t, fork_id, 6));
        {
            const kinds = try t.kinds(fork_id);
            defer gpa.free(kinds);
            try testing.expectEqual(before.len, kinds.len);
            try testing.expectEqual(@as(?fold.ReportsFrom, null), f.state.reports_from);
        }
        // A line of the fork's own is kept.
        _ = try f.append(&.{ .turn_started, item, .turn_committed });
        const own = try lineAt(&t, fork_id, f.state.last_seq);
        try f.keepReportsFrom(own);
        try testing.expectEqual(fold.ReportsFrom{ .offset = own.offset, .seq = own.seq }, f.state.reports_from.?);
        try closeAndDestroy(f);
    }

    test "a kept place whose snapshot fails to write, on a full disk or an I/O error, is cut back and the session goes on (D115)" {
        if (!hooks) return error.SkipZigTest;
        for ([_]storage.Error{ error.NoSpace, error.Io }) |cause| {
            var t: TestEnv = undefined;
            t.init(.{ .snapshot_every_bytes = 1 << 30 });
            defer t.deinit();
            const s = try newRoot(&t);
            _ = try s.append(&.{ .turn_started, item, .turn_committed });
            _ = try s.append(&.{ .{ .child_spawned = .{ .child = "c", .work_id = "w" } }, .{ .child_finished = .{ .child = "c", .work_id = "w", .outcome = .ok } } });
            const id = try gpa.dupe(u8, s.id());
            defer gpa.free(id);
            const len = try logLen(&t, id);
            t.fault.fail_error = cause;
            t.fault.next_write = .{ .keep = 40, .then = .fail };
            try s.keepReportsFrom(try lineAt(&t, id, 6));
            try testing.expectEqual(@as(?storage.Fault.WritePlan, null), t.fault.next_write);
            try testing.expectEqual(@as(usize, 1), t.recorder.count(.snapshot_write_failed));
            try testing.expectEqual(len, try logLen(&t, id));
            // The session still writes whole lines.
            _ = try s.append(&.{ .turn_started, item, .turn_committed });
            try closeAndDestroy(s);
            var page = try session_mod.readPage(&t.env, gpa, id, .start, .forward, 1 << 20);
            defer page.deinit();
            try testing.expect(!page.damaged);
            try testing.expectEqual(schema.Kind.closed, page.entries[page.entries.len - 1].kind.?);
        }
    }

    test "with no message types named, damage behind the snapshot still reads the created time (D110)" {
        if (!hooks) return error.SkipZigTest;
        var t: TestEnv = undefined;
        // A snapshot after every batch, and no message types.
        t.init(.{ .snapshot_every_bytes = 1 });
        defer t.deinit();
        const s = try newRoot(&t);
        try nextMillisecond();
        _ = try s.append(&.{ .turn_started, .{ .item = .{ .type = "tool_call", .data = "{\"name\":\"read\"}" } }, .turn_committed });
        try nextMillisecond();
        _ = try s.append(&.{ .turn_started, item, .turn_committed });
        const id = try gpa.dupe(u8, s.id());
        defer gpa.free(id);
        try closeAndDestroy(s);

        var path_buffer: [300]u8 = undefined;
        const path = try std.mem.print(&path_buffer, "{s}/log.jsonl", .{id});
        const bytes = try t.tmp.dir.readFileAlloc(io, path, gpa, .limited(1 << 20));
        defer gpa.free(bytes);
        const at = std.mem.find(u8, bytes, "\"tool_call\"").?;
        const dir = try t.env.s.openDir(t.env.root, id);
        defer t.env.s.closeDir(dir);
        try @import("storage_fault.zig").flipBit(io, dir, "log.jsonl", at + 3, 1);

        var listed = try session_mod.readSummary(&t.env, id);
        defer listed.deinit(gpa);
        try testing.expectEqual(listed.created_ms, listed.updated_ms);
    }

    test "fx doctor reads a snapshot an older fx wrote without the continued counts as whole (D111)" {
        var t: TestEnv = undefined;
        // A snapshot after every batch.
        t.init(.{ .snapshot_every_bytes = 1, .message_types = &.{ "user", "assistant", "steering" }, .continuation_types = &.{"turn_continued"} });
        defer t.deinit();
        const continued: fold.Event = .{ .item = .{ .type = "turn_continued", .data = "{}" } };
        const s = try newRoot(&t);
        _ = try s.append(&.{ .turn_started, item, .turn_committed });
        // An ended continued turn, then an open one.
        _ = try s.append(&.{ .turn_started, continued, item, .turn_committed });
        _ = try s.append(&.{ .turn_started, continued });
        const id = try gpa.dupe(u8, s.id());
        defer gpa.free(id);
        crash(&t, s);

        // Write every snapshot again as an older fx did, without the counts.
        var path_buffer: [300]u8 = undefined;
        const path = try std.mem.print(&path_buffer, "{s}/log.jsonl", .{id});
        const bytes = try t.tmp.dir.readFileAlloc(io, path, gpa, .limited(1 << 20));
        defer gpa.free(bytes);
        var rewritten: std.ArrayList(u8) = .empty;
        defer rewritten.deinit(gpa);
        var rewrote: usize = 0;
        var lines = std.mem.splitScalar(u8, bytes, '\n');
        while (lines.next()) |text| {
            if (text.len == 0) continue;
            if (std.mem.find(u8, text, "\"kind\":\"snapshot\"") == null) {
                try rewritten.appendSlice(gpa, text);
                try rewritten.append(gpa, '\n');
                continue;
            }
            const line = try std.mem.concat(gpa, u8, &.{ text, "\n" });
            defer gpa.free(line);
            var older = try gpa.dupe(u8, try log_mod.checkFrame(line));
            defer gpa.free(older);
            for ([_][]const u8{ ",\"continued\":0", ",\"continued\":1", ",\"open_turn_continues\":true" }) |field| {
                const next = try std.mem.replaceOwned(u8, gpa, older, field, "");
                gpa.free(older);
                older = next;
            }
            try testing.expect(std.mem.find(u8, older, "continue") == null);
            try log_mod.appendFramed(gpa, &rewritten, older);
            rewrote += 1;
        }
        try testing.expect(rewrote >= 3);
        try t.tmp.dir.writeFile(io, .{ .sub_path = path, .data = rewritten.items });

        const verified = try session_mod.verifySession(&t.env, id, .{});
        try testing.expectEqual(@as(?u64, null), verified.damaged_at);
        try testing.expectEqual(@as(u64, 0), verified.bad_snapshots);
    }

    test "fx doctor still finds a snapshot whose continued count is wrong or impossible (D111)" {
        for ([_][]const u8{ ",\"continued\":0", ",\"continued\":9" }) |wrong| {
            var t: TestEnv = undefined;
            // A snapshot after every batch.
            t.init(.{ .snapshot_every_bytes = 1, .message_types = &.{ "user", "assistant", "steering" }, .continuation_types = &.{"turn_continued"} });
            defer t.deinit();
            const s = try newRoot(&t);
            _ = try s.append(&.{ .turn_started, item, .turn_committed });
            _ = try s.append(&.{ .turn_started, .{ .item = .{ .type = "turn_continued", .data = "{}" } }, item, .turn_committed });
            const id = try gpa.dupe(u8, s.id());
            defer gpa.free(id);
            crash(&t, s);

            // The newest snapshot says 1; write it again with a wrong count.
            var path_buffer: [300]u8 = undefined;
            const path = try std.mem.print(&path_buffer, "{s}/log.jsonl", .{id});
            const bytes = try t.tmp.dir.readFileAlloc(io, path, gpa, .limited(1 << 20));
            defer gpa.free(bytes);
            const last_start = (std.mem.findScalarLast(u8, bytes[0 .. bytes.len - 1], '\n') orelse return error.TestUnexpectedResult) + 1;
            const payload = try log_mod.checkFrame(bytes[last_start..]);
            try testing.expect(std.mem.find(u8, payload, "\"kind\":\"snapshot\"") != null);
            const edited = try std.mem.replaceOwned(u8, gpa, payload, ",\"continued\":1", wrong);
            defer gpa.free(edited);
            try testing.expect(!std.mem.eql(u8, edited, payload));
            var rewritten: std.ArrayList(u8) = .empty;
            defer rewritten.deinit(gpa);
            try rewritten.appendSlice(gpa, bytes[0..last_start]);
            try log_mod.appendFramed(gpa, &rewritten, edited);
            try t.tmp.dir.writeFile(io, .{ .sub_path = path, .data = rewritten.items });

            const verified = try session_mod.verifySession(&t.env, id, .{});
            try testing.expectEqual(@as(u64, 1), verified.bad_snapshots);
        }
    }

    test "a resume of a snapshot whose last turn has no next number is damage, not a crash (RULES S6)" {
        var t: TestEnv = undefined;
        // A snapshot after every batch, so the last line is one.
        t.init(.{ .snapshot_every_bytes = 1 });
        defer t.deinit();
        const s = try newRoot(&t);
        _ = try s.append(&.{ .turn_started, item, .turn_committed });
        const id = try gpa.dupe(u8, s.id());
        defer gpa.free(id);
        crash(&t, s);

        var path_buffer: [300]u8 = undefined;
        const path = try std.mem.print(&path_buffer, "{s}/log.jsonl", .{id});
        const bytes = try t.tmp.dir.readFileAlloc(io, path, gpa, .limited(1 << 20));
        defer gpa.free(bytes);
        const last_start = (std.mem.findScalarLast(u8, bytes[0 .. bytes.len - 1], '\n') orelse return error.TestUnexpectedResult) + 1;
        const payload = try log_mod.checkFrame(bytes[last_start..]);
        try testing.expect(std.mem.find(u8, payload, "\"kind\":\"snapshot\"") != null);
        const edited = try std.mem.replaceOwned(u8, gpa, payload, "\"last_turn\":1,", "\"last_turn\":18446744073709551615,");
        defer gpa.free(edited);
        try testing.expect(!std.mem.eql(u8, edited, payload));
        var rewritten: std.ArrayList(u8) = .empty;
        defer rewritten.deinit(gpa);
        try rewritten.appendSlice(gpa, bytes[0..last_start]);
        try log_mod.appendFramed(gpa, &rewritten, edited);
        try t.tmp.dir.writeFile(io, .{ .sub_path = path, .data = rewritten.items });

        try testing.expectError(error.Corrupt, resumeRoot(&t, id));
    }

    test "a batch that ends a turn says so even when the counts sit at the top of the range (D104, RULES S6)" {
        var t: TestEnv = undefined;
        t.init(.{});
        defer t.deinit();
        const s = try newRoot(&t);
        defer closeAndDestroy(s) catch {};
        _ = try s.append(&.{ .turn_started, item, .turn_committed });
        s.state.committed = std.math.maxInt(u64);
        s.state.interrupted = std.math.maxInt(u64);
        _ = try s.append(&.{ .turn_started, item });
        const ended = try s.appendReport(&.{.turn_committed}, null);
        try testing.expect(ended.turn_ended);
        try testing.expectEqual(@as(u64, std.math.maxInt(u64)), s.state.committed);
        _ = try s.append(&.{.turn_started});
        const interrupted = try s.appendReport(&.{.{ .turn_interrupted = .cancel }}, null);
        try testing.expect(interrupted.turn_ended);
    }

    /// Writes session `id`'s log again as its first line, then `lines`, each
    /// a payload without its closing brace, framed and sealed.
    fn rewriteLog(t: *TestEnv, id: []const u8, lines: []const []const u8) !void {
        var path_buffer: [300]u8 = undefined;
        const path = try std.mem.print(&path_buffer, "{s}/log.jsonl", .{id});
        const bytes = try t.tmp.dir.readFileAlloc(io, path, gpa, .limited(1 << 20));
        defer gpa.free(bytes);
        const line1_end = std.mem.findScalar(u8, bytes, '\n').? + 1;
        var rewritten: std.ArrayList(u8) = .empty;
        defer rewritten.deinit(gpa);
        try rewritten.appendSlice(gpa, bytes[0..line1_end]);
        for (lines) |payload| try log_mod.appendFramed(gpa, &rewritten, payload);
        try t.tmp.dir.writeFile(io, .{ .sub_path = path, .data = rewritten.items });
    }

    test "a session at the largest turn number refuses the next turn and stays readable (RULES S6)" {
        var t: TestEnv = undefined;
        t.init(.{});
        defer t.deinit();
        const s = try newRoot(&t);
        _ = try s.append(&.{ .turn_started, item, .turn_committed });
        const id = try gpa.dupe(u8, s.id());
        defer gpa.free(id);
        try closeAndDestroy(s);
        var turn_buffer: [400]u8 = undefined;
        const snapshot = try std.mem.print(&turn_buffer, "{{\"v\":1,\"seq\":2,\"ts\":5,\"kind\":\"snapshot\",\"covers_seq\":1,\"state\":{{\"open_turn\":null,\"last_turn\":{d},\"committed\":1,\"interrupted\":0,\"continued\":0,\"last_interrupted\":null,\"children\":[],\"last_compaction_seq\":null,\"compaction_offset\":null}},\"compaction_offset\":null", .{schema.max_turn});
        try rewriteLog(&t, id, &.{ snapshot, "{\"v\":1,\"seq\":3,\"ts\":6,\"kind\":\"closed\"" });

        const r = try resumeRoot(&t, id);
        try testing.expectError(error.InvalidTransition, r.append(&.{ .turn_started, item }));
        try closeAndDestroy(r);
        // Nothing fx refuses to read was written.
        const again = try resumeRoot(&t, id);
        try closeAndDestroy(again);
        var listed = try session_mod.readSummary(&t.env, id);
        defer listed.deinit(gpa);
        try testing.expectEqual(schema.max_turn, listed.state.last_turn);
    }

    test "a log near the largest seq takes the lines that fit and refuses a batch that does not, staying readable (RULES S6)" {
        var t: TestEnv = undefined;
        t.init(.{});
        defer t.deinit();
        const s = try newRoot(&t);
        _ = try s.append(&.{ .turn_started, item, .turn_committed });
        const id = try gpa.dupe(u8, s.id());
        defer gpa.free(id);
        try closeAndDestroy(s);
        // The snapshot sits two below the top, so one more line fits.
        const top = schema.max_seq - 1;
        var buffers: [3][400]u8 = undefined;
        const started = try std.mem.print(&buffers[0], "{{\"v\":1,\"seq\":{d},\"ts\":5,\"kind\":\"turn_started\",\"turn\":1", .{top - 2});
        const committed = try std.mem.print(&buffers[1], "{{\"v\":1,\"seq\":{d},\"ts\":6,\"kind\":\"turn_committed\",\"turn\":1", .{top - 1});
        const snapshot = try std.mem.print(&buffers[2], "{{\"v\":1,\"seq\":{d},\"ts\":7,\"kind\":\"snapshot\",\"covers_seq\":{d},\"state\":{{\"open_turn\":null,\"last_turn\":1,\"committed\":1,\"interrupted\":0,\"continued\":0,\"last_interrupted\":null,\"children\":[],\"last_compaction_seq\":null,\"compaction_offset\":null}},\"compaction_offset\":null", .{ top, top - 1 });
        try rewriteLog(&t, id, &.{ started, committed, snapshot });

        const r = try resumeRoot(&t, id);
        try testing.expectError(error.TooLarge, r.append(&.{ .turn_started, item }));
        _ = try r.append(&.{.{ .set = .{ .key = .title, .value = "\"last\"" } }});
        try testing.expectError(error.TooLarge, r.append(&.{.{ .set = .{ .key = .title, .value = "\"past\"" } }}));
        crash(&t, r);
        var listed = try session_mod.readSummary(&t.env, id);
        defer listed.deinit(gpa);
        try testing.expectEqualStrings("\"last\"", listed.state.title.?);
    }

    test "a session whose ended turns sum to the top takes a turn and its next snapshot still reads (RULES S6)" {
        var t: TestEnv = undefined;
        // A snapshot after every batch.
        t.init(.{ .snapshot_every_bytes = 1 });
        defer t.deinit();
        const s = try newRoot(&t);
        _ = try s.append(&.{ .turn_started, item, .turn_committed });
        const id = try gpa.dupe(u8, s.id());
        defer gpa.free(id);
        try closeAndDestroy(s);
        var buffer: [400]u8 = undefined;
        const snapshot = try std.mem.print(&buffer, "{{\"v\":1,\"seq\":2,\"ts\":5,\"kind\":\"snapshot\",\"covers_seq\":1,\"state\":{{\"open_turn\":null,\"last_turn\":1,\"committed\":{d},\"interrupted\":1,\"continued\":0,\"last_interrupted\":null,\"children\":[],\"last_compaction_seq\":null,\"compaction_offset\":null}},\"compaction_offset\":null", .{std.math.maxInt(u64) - 1});
        try rewriteLog(&t, id, &.{ snapshot, "{\"v\":1,\"seq\":3,\"ts\":6,\"kind\":\"closed\"" });

        const r = try resumeRoot(&t, id);
        _ = try r.append(&.{ .turn_started, item, .turn_committed });
        try closeAndDestroy(r);
        // The snapshot that turn left reads, so the session opens again.
        const again = try resumeRoot(&t, id);
        try closeAndDestroy(again);
        var listed = try session_mod.readSummary(&t.env, id);
        defer listed.deinit(gpa);
        try testing.expectEqual(@as(u64, std.math.maxInt(u64) - 1), listed.state.committed);
        try testing.expectEqual(@as(u64, 1), listed.state.interrupted);
    }

    test "an older snapshot that disagrees with its lines on the continued count still writes snapshots that read (D111, RULES S6)" {
        var t: TestEnv = undefined;
        // A snapshot after every batch.
        t.init(.{ .snapshot_every_bytes = 1, .message_types = &.{ "user", "assistant", "steering" }, .continuation_types = &.{"turn_continued"} });
        defer t.deinit();
        const continued: fold.Event = .{ .item = .{ .type = "turn_continued", .data = "{}" } };
        const s = try newRoot(&t);
        _ = try s.append(&.{ .turn_started, continued, item, .turn_committed });
        _ = try s.append(&.{ .turn_started, continued, item, .turn_committed });
        const id = try gpa.dupe(u8, s.id());
        defer gpa.free(id);
        crash(&t, s);

        // The newest snapshot, written again as an older fx with no continued
        // count, and with ended counts that disagree with the lines before it.
        var path_buffer: [300]u8 = undefined;
        const path = try std.mem.print(&path_buffer, "{s}/log.jsonl", .{id});
        const bytes = try t.tmp.dir.readFileAlloc(io, path, gpa, .limited(1 << 20));
        defer gpa.free(bytes);
        const last_start = (std.mem.findScalarLast(u8, bytes[0 .. bytes.len - 1], '\n') orelse return error.TestUnexpectedResult) + 1;
        const payload = try log_mod.checkFrame(bytes[last_start..]);
        try testing.expect(std.mem.find(u8, payload, "\"kind\":\"snapshot\"") != null);
        const without = try std.mem.replaceOwned(u8, gpa, payload, ",\"continued\":2", "");
        defer gpa.free(without);
        const older = try std.mem.replaceOwned(u8, gpa, without, "\"committed\":2,", "\"committed\":0,");
        defer gpa.free(older);
        try testing.expect(older.len + ",\"continued\":2".len == payload.len);
        var rewritten: std.ArrayList(u8) = .empty;
        defer rewritten.deinit(gpa);
        try rewritten.appendSlice(gpa, bytes[0..last_start]);
        try log_mod.appendFramed(gpa, &rewritten, older);
        try t.tmp.dir.writeFile(io, .{ .sub_path = path, .data = rewritten.items });

        // A turn writes the next snapshot from what the open read.
        const r = try resumeRoot(&t, id);
        _ = try r.append(&.{ .turn_started, item, .turn_committed });
        try closeAndDestroy(r);
        // That snapshot reads, so the session opens again.
        const again = try resumeRoot(&t, id);
        try closeAndDestroy(again);
        var listed = try session_mod.readSummary(&t.env, id);
        defer listed.deinit(gpa);
        try testing.expect(listed.state.continued <= listed.state.committed + listed.state.interrupted);
    }

    test "an older snapshot with no open turn reads no open continued turn, whatever the lines before it say (D111, RULES S6)" {
        var t: TestEnv = undefined;
        // A snapshot after every batch.
        t.init(.{ .snapshot_every_bytes = 1, .message_types = &.{ "user", "assistant", "steering" }, .continuation_types = &.{"turn_continued"} });
        defer t.deinit();
        const s = try newRoot(&t);
        _ = try s.append(&.{ .turn_started, item, .turn_committed });
        // A continued turn starts, and fx dies in it.
        _ = try s.append(&.{ .turn_started, .{ .item = .{ .type = "turn_continued", .data = "{}" } } });
        const id = try gpa.dupe(u8, s.id());
        defer gpa.free(id);
        crash(&t, s);

        // The newest snapshot, written again as an older fx with no counts,
        // and saying no turn is open, against the lines before it.
        var path_buffer: [300]u8 = undefined;
        const path = try std.mem.print(&path_buffer, "{s}/log.jsonl", .{id});
        {
            const bytes = try t.tmp.dir.readFileAlloc(io, path, gpa, .limited(1 << 20));
            defer gpa.free(bytes);
            const last_start = (std.mem.findScalarLast(u8, bytes[0 .. bytes.len - 1], '\n') orelse return error.TestUnexpectedResult) + 1;
            var older = try gpa.dupe(u8, try log_mod.checkFrame(bytes[last_start..]));
            defer gpa.free(older);
            try testing.expect(std.mem.find(u8, older, "\"kind\":\"snapshot\"") != null);
            for ([_][2][]const u8{
                .{ "\"open_turn\":2,", "\"open_turn\":null," },
                .{ ",\"continued\":0", "" },
                .{ ",\"open_turn_continues\":true", "" },
            }) |edit| {
                const next = try std.mem.replaceOwned(u8, gpa, older, edit[0], edit[1]);
                try testing.expect(!std.mem.eql(u8, next, older));
                gpa.free(older);
                older = next;
            }
            var rewritten: std.ArrayList(u8) = .empty;
            defer rewritten.deinit(gpa);
            try rewritten.appendSlice(gpa, bytes[0..last_start]);
            try log_mod.appendFramed(gpa, &rewritten, older);
            try t.tmp.dir.writeFile(io, .{ .sub_path = path, .data = rewritten.items });
        }

        var listed = try session_mod.readSummary(&t.env, id);
        defer listed.deinit(gpa);
        try testing.expectEqual(@as(?u64, null), listed.state.open_turn);
        try testing.expect(!listed.state.open_turn_continues);

        // And the next snapshot fx writes says no open turn continues.
        const r = try resumeRoot(&t, id);
        _ = try r.append(&.{.{ .set = .{ .key = .title, .value = "\"after\"" } }});
        crash(&t, r);
        const after = try t.tmp.dir.readFileAlloc(io, path, gpa, .limited(1 << 20));
        defer gpa.free(after);
        const newest_start = (std.mem.findScalarLast(u8, after[0 .. after.len - 1], '\n') orelse return error.TestUnexpectedResult) + 1;
        const newest = after[newest_start..];
        try testing.expect(std.mem.find(u8, newest, "\"kind\":\"snapshot\"") != null);
        try testing.expect(std.mem.find(u8, newest, "open_turn_continues") == null);
    }

    test "a second writer gets Busy while the first holds the session" {
        var t: TestEnv = undefined;
        t.init(.{ .lock_wait_ms = 30 });
        defer t.deinit();
        const s = try newRoot(&t);
        defer closeAndDestroy(s) catch {};
        _ = try s.append(&.{ .turn_started, .turn_committed });
        try testing.expectError(error.Busy, resumeRoot(&t, s.id()));
        try testing.expectError(error.NotFound, resumeRoot(&t, "missing"));
    }

    test "close interrupts an open turn, and later calls get SessionClosed" {
        var t: TestEnv = undefined;
        t.init(.{});
        defer t.deinit();
        const s = try newRoot(&t);
        _ = try s.append(&.{ .turn_started, item });
        try s.close();
        try testing.expectError(error.SessionClosed, s.append(&.{item}));
        try s.close();
        try expectKinds(&t, s.id(), &.{ .session_created, .turn_started, .item, .turn_interrupted, .closed });
        const r = try resumeRoot(&t, s.id());
        var state = try r.stateCopy(gpa);
        defer state.deinit(gpa);
        try testing.expectEqual(schema.Reason.closed, state.last_interrupted.?.reason);
        try testing.expect(state.clean_exit);
        try closeAndDestroy(r);
        s.destroy();
    }

    test "resuming from another workspace records it once" {
        var t: TestEnv = undefined;
        t.init(.{});
        defer t.deinit();
        const s = try newRoot(&t);
        _ = try s.append(&.{ .turn_started, .turn_committed });
        const id = try gpa.dupe(u8, s.id());
        defer gpa.free(id);
        try closeAndDestroy(s);
        const moved = try session_mod.openResume(&t.env, .{ .id = id, .workspace = "/other \"place\"", .host = .app });
        try closeAndDestroy(moved);
        const again = try session_mod.openResume(&t.env, .{ .id = id, .workspace = "/other \"place\"", .host = .ask });
        var state = try again.stateCopy(gpa);
        defer state.deinit(gpa);
        try testing.expectEqualStrings("\"/other \\\"place\\\"\"", state.workspace.?);
        try closeAndDestroy(again);
        try expectKinds(&t, id, &.{ .session_created, .turn_started, .turn_committed, .closed, .set, .closed, .closed });
    }

    test "a child session resumes only with its parent" {
        var t: TestEnv = undefined;
        t.init(.{});
        defer t.deinit();
        const c = try session_mod.openNew(&t.env, .{ .workspace = "/w", .host = .child, .role = .child, .parent = "p1" });
        _ = try c.append(&.{ .turn_started, .turn_committed });
        const id = try gpa.dupe(u8, c.id());
        defer gpa.free(id);
        try closeAndDestroy(c);
        try testing.expectError(error.ChildSession, resumeRoot(&t, id));
        try testing.expectError(error.ChildSession, session_mod.openResume(&t.env, .{ .id = id, .workspace = "/w", .host = .child, .parent = "p2" }));
        const ok = try session_mod.openResume(&t.env, .{ .id = id, .workspace = "/w", .host = .child, .parent = "p1" });
        try closeAndDestroy(ok);
    }

    /// A full fold of every line, ignoring snapshots: the reference state.
    fn fullFold(t: *TestEnv, id: []const u8) !fold.State {
        var page = try session_mod.readPage(&t.env, gpa, id, .start, .forward, 1 << 20);
        defer page.deinit();
        var state: fold.State = .{};
        errdefer state.deinit(gpa);
        for (page.entries) |entry| {
            const body = entry.body.?;
            if (body == .snapshot) {
                state.last_seq = entry.seq;
                state.clean_exit = false;
                continue;
            }
            try fold.apply(gpa, &state, 0, .{ .seq = entry.seq, .offset = entry.offset, .body = body, .continues = continuesTurn(t.env.options.continuation_types, body) });
        }
        return state;
    }

    test "resume from snapshots equals a full fold" {
        var t: TestEnv = undefined;
        t.init(.{ .snapshot_every_bytes = 1024 });
        defer t.deinit();
        const s = try newRoot(&t);
        var prng = std.Random.DefaultPrng.init(3);
        const random = prng.random();
        var value_buffer: [32]u8 = undefined;
        for (0..60) |turn| {
            _ = try s.append(&.{ .turn_started, item, item });
            const value = try std.mem.print(&value_buffer, "{{\"model\":\"m{d}\"}}", .{turn});
            _ = try s.append(&.{.{ .set = .{ .key = .prefs, .value = value } }});
            if (random.boolean()) {
                _ = try s.append(&.{.turn_committed});
            } else {
                _ = try s.append(&.{.{ .turn_interrupted = .cancel }});
            }
            if (turn % 17 == 0) _ = try s.append(&.{.{ .compacted = "{\"summary\":\"...\"}" }});
        }
        _ = try s.append(&.{ .turn_started, item });
        const id = try gpa.dupe(u8, s.id());
        defer gpa.free(id);
        crash(&t, s);

        const r = try resumeRoot(&t, id);
        var resumed = try r.stateCopy(gpa);
        defer resumed.deinit(gpa);
        try closeAndDestroy(r);
        // Compare against a full fold of the log as it stood before the close.
        var reference = try fullFold(&t, id);
        defer reference.deinit(gpa);
        // The close added turn_interrupted? No: resume already interrupted the
        // open turn, then close appended `closed`. Undo only the close line.
        try testing.expect(reference.clean_exit);
        reference.clean_exit = false;
        reference.last_seq -= 1;
        try testing.expect(resumed.eql(&reference));
        try testing.expectEqualStrings("{\"model\":\"m59\"}", resumed.prefs.?);

        const all = try t.kinds(id);
        defer gpa.free(all);
        var snapshots: usize = 0;
        for (all) |k| {
            if (k == .snapshot) snapshots += 1;
        }
        try testing.expect(snapshots >= 5);
    }

    test "a compaction is followed by a snapshot" {
        var t: TestEnv = undefined;
        t.init(.{});
        defer t.deinit();
        const s = try newRoot(&t);
        defer closeAndDestroy(s) catch {};
        _ = try s.append(&.{ .turn_started, .{ .compacted = "{}" } });
        try expectKinds(&t, s.id(), &.{ .session_created, .turn_started, .compacted, .snapshot });
        var state = try s.stateCopy(gpa);
        defer state.deinit(gpa);
        try testing.expectEqual(@as(?u64, 3), state.last_compaction_seq);
    }

    const Worker = struct {
        session: *Session,
        count: usize,
        durable: bool,
        failed: bool = false,

        fn run(w: *Worker) void {
            for (0..w.count) |_| {
                if (w.durable) {
                    const seq = w.session.append(&.{.{ .set = .{ .key = .permissions, .value = "{\"allow\":[]}" } }}) catch {
                        w.failed = true;
                        return;
                    };
                    // A durable-class call returns only after its own sync.
                    w.session.sync_mutex.lockUncancelable(io);
                    const synced = w.session.synced_seq;
                    w.session.sync_mutex.unlock(io);
                    if (synced < seq) w.failed = true;
                } else {
                    _ = w.session.append(&.{item}) catch {
                        w.failed = true;
                        return;
                    };
                }
            }
        }
    };

    fn syncedSeqForTest(s: *Session) u64 {
        s.sync_mutex.lockUncancelable(io);
        defer s.sync_mutex.unlock(io);
        return s.synced_seq;
    }

    test "in-turn set usage skips sync; between-turn set usage, compacted, and close sync (D126)" {
        try testing.expect(!session_mod.needsSync(&.{.{ .set = .{ .key = .usage, .value = "{\"n\":1}" } }}));
        try testing.expect(session_mod.needsSync(&.{.{ .compacted = .{ .turn = 1, .data = "{}" } }}));

        var t: TestEnv = undefined;
        t.init(.{});
        defer t.deinit();
        const s = try newRoot(&t);
        _ = try s.append(&.{.turn_started});
        const usage_seq = try s.append(&.{.{ .set = .{ .key = .usage, .value = "{\"n\":1}" } }});
        try testing.expect(syncedSeqForTest(s) < usage_seq);
        const prefs_seq = try s.append(&.{.{ .set = .{ .key = .prefs, .value = "{}" } }});
        try testing.expect(syncedSeqForTest(s) < prefs_seq);
        const perm_seq = try s.append(&.{.{ .set = .{ .key = .permissions, .value = "{\"allow\":[]}" } }});
        try testing.expect(syncedSeqForTest(s) >= perm_seq);
        const compacted_seq = try s.append(&.{.{ .compacted = "{}" }});
        try testing.expect(syncedSeqForTest(s) >= compacted_seq);
        _ = try s.append(&.{.turn_committed});

        const between_seq = try s.append(&.{.{ .set = .{ .key = .usage, .value = "{\"n\":2}" } }});
        try testing.expect(syncedSeqForTest(s) >= between_seq);

        // Live batch that opens a turn alongside `set.usage` folds `open_turn != null` first.
        const live_start_seq = try s.append(&.{ .turn_started, .{ .set = .{ .key = .usage, .value = "{\"n\":3}" } } });
        try testing.expect(syncedSeqForTest(s) < live_start_seq);

        try s.close();
        defer s.destroy();
        try testing.expect(syncedSeqForTest(s) >= live_start_seq);
    }

    fn lastSeqForTest(s: *Session) u64 {
        s.mutex.lockUncancelable(io);
        defer s.mutex.unlock(io);
        return s.state.last_seq;
    }

    fn readLogBytes(t: *TestEnv, id: []const u8) ![]u8 {
        var path_buffer: [300]u8 = undefined;
        const path = try std.mem.print(&path_buffer, "{s}/log.jsonl", .{id});
        return t.tmp.dir.readFileAlloc(io, path, gpa, .limited(4 << 20));
    }

    fn byteEndOfSeq(bytes: []const u8, seq: u64) !u64 {
        if (seq == 0) return 0;
        var at: usize = 0;
        var count: u64 = 0;
        while (std.mem.findScalarPos(u8, bytes, at, '\n')) |nl| {
            const line_end = nl + 1;
            const header = try log_mod.checkLine(bytes[at..line_end]);
            count += 1;
            try testing.expectEqual(count, header.seq);
            if (count == seq) return @intCast(line_end);
            at = line_end;
        }
        return error.TestUnexpectedResult;
    }

    fn completeLinesAt(bytes: []const u8, cut: u64) u64 {
        const prefix = bytes[0..@intCast(cut)];
        var at: usize = 0;
        var count: u64 = 0;
        while (std.mem.findScalarPos(u8, prefix, at, '\n')) |nl| {
            at = nl + 1;
            count += 1;
        }
        return count;
    }

    fn truncateLogForTest(t: *TestEnv, id: []const u8, cut: u64) !void {
        const dir = try t.env.s.openDir(t.env.root, id);
        defer t.env.s.closeDir(dir);
        const file = try t.env.s.openFile(dir, "log.jsonl", .read_write);
        defer t.env.s.closeFile(file);
        try t.env.s.setLength(file, cut);
    }

    const FuzzItem = struct {
        seq: u64,
        committed: bool = false,
        kind: []const u8,
        data: []const u8,
    };

    const FuzzUsage = struct {
        seq: u64,
        value: []const u8,
    };

    fn usageAtOrBefore(usages: []const FuzzUsage, max_seq: u64) ?[]const u8 {
        var i = usages.len;
        while (i > 0) {
            i -= 1;
            if (usages[i].seq <= max_seq) return usages[i].value;
        }
        return null;
    }

    fn expectOptEqualStrings(expected: ?[]const u8, actual: ?[]const u8) !void {
        if (expected) |want| {
            const got = actual orelse return error.TestUnexpectedResult;
            try testing.expectEqualStrings(want, got);
        } else {
            try testing.expect(actual == null);
        }
    }

    fn expectRecordedThrough(
        page_entries: []const session_mod.Entry,
        items: []const FuzzItem,
        usages: []const FuzzUsage,
        max_seq: u64,
    ) !void {
        try testing.expect(page_entries.len >= @as(usize, @intCast(max_seq)));
        for (page_entries, 0..) |entry, i| {
            try testing.expectEqual(@as(u64, @intCast(i + 1)), entry.seq);
        }
        for (items) |rec| {
            if (rec.seq > max_seq) continue;
            const entry = page_entries[@intCast(rec.seq - 1)];
            try testing.expectEqual(@as(?schema.Kind, .item), entry.kind);
            const body = entry.body orelse return error.TestUnexpectedResult;
            try testing.expect(body == .item);
            try testing.expectEqualStrings(rec.kind, body.item.type);
            try testing.expectEqualStrings(rec.data, body.item.data);
        }
        for (usages) |rec| {
            if (rec.seq > max_seq) continue;
            const entry = page_entries[@intCast(rec.seq - 1)];
            try testing.expectEqual(@as(?schema.Kind, .set), entry.kind);
            const body = entry.body orelse return error.TestUnexpectedResult;
            try testing.expect(body == .set);
            try testing.expectEqual(schema.SetKey.usage, body.set.key);
            try testing.expectEqualStrings(rec.value, body.set.value);
        }
    }

    fn runUsageSyncFuzzSession(random: std.Random, session_idx: usize) !void {
        var t: TestEnv = undefined;
        t.init(.{
            .snapshot_every_bytes = if (session_idx % 2 == 0) 512 else session_mod.default_snapshot_every_bytes,
            .message_types = &.{ "user", "assistant" },
        });
        defer t.deinit();

        var hist_arena = std.heap.ArenaAllocator.init(gpa);
        defer hist_arena.deinit();
        const ha = hist_arena.allocator();

        var items: std.ArrayList(FuzzItem) = .empty;
        defer items.deinit(gpa);
        var usages: std.ArrayList(FuzzUsage) = .empty;
        defer usages.deinit(gpa);

        const s = try newRoot(&t);
        var owned: ?*Session = s;
        defer if (owned) |live| crash(&t, live);
        const id = try gpa.dupe(u8, s.id());
        defer gpa.free(id);

        var usage_counter: u64 = 0;
        var msg_counter: u64 = 0;
        var work_counter: u64 = 0;
        var turn_items_start: usize = 0;
        var cancelling = false;
        var synced_cancelling = false;
        var open_work: ?[]const u8 = null;

        // Exercise pre-publish held `set.usage` (D2), publish-batch `turn_started + set.usage`,
        // and plain `turn_started` before entering the randomized live loop.
        switch (session_idx % 4) {
            0 => {
                usage_counter += 1;
                const val = try ha.print("{{\"n\":{d}}}", .{usage_counter});
                const held_seq = try s.append(&.{.{ .set = .{ .key = .usage, .value = val } }});
                try testing.expectEqual(@as(u64, 2), held_seq);
                try testing.expectEqual(@as(u64, 0), syncedSeqForTest(s));
                try usages.append(gpa, .{ .seq = held_seq, .value = val });
                const pub_seq = try s.append(&.{.turn_started});
                try testing.expect(syncedSeqForTest(s) >= 3);
                try testing.expect(pub_seq >= 3);
            },
            1 => {
                usage_counter += 1;
                const val = try ha.print("{{\"n\":{d}}}", .{usage_counter});
                const pub_seq = try s.append(&.{ .turn_started, .{ .set = .{ .key = .usage, .value = val } } });
                // Publish syncs every line it frames, including the first turn's `set.usage`.
                try testing.expect(syncedSeqForTest(s) >= 3);
                try testing.expect(pub_seq >= 3);
                try usages.append(gpa, .{ .seq = 3, .value = val });
            },
            else => {
                const pub_seq = try s.append(&.{.turn_started});
                try testing.expect(syncedSeqForTest(s) >= 2);
                try testing.expect(pub_seq >= 2);
            },
        }
        var open_turn = true;

        const op_count = 20 + random.uintAtMost(usize, 20);
        for (0..op_count) |_| {
            const before_last = lastSeqForTest(s);
            const before_synced = syncedSeqForTest(s);
            if (open_turn) {
                switch (random.uintLessThan(u8, 24)) {
                    0...7 => {
                        const role: []const u8 = if (random.boolean()) "user" else "assistant";
                        msg_counter += 1;
                        const data = try ha.print("{{\"m\":{d},\"r\":\"{s}\"}}", .{ msg_counter, role });
                        const seq = try s.append(&.{.{ .item = .{ .type = role, .data = data } }});
                        try testing.expectEqual(before_synced, syncedSeqForTest(s));
                        try testing.expect(syncedSeqForTest(s) < seq);
                        try items.append(gpa, .{ .seq = before_last + 1, .kind = role, .data = data });
                    },
                    8...12 => {
                        usage_counter += 1;
                        const val = try ha.print("{{\"n\":{d}}}", .{usage_counter});
                        const usage_seq = try s.append(&.{.{ .set = .{ .key = .usage, .value = val } }});
                        try testing.expectEqual(before_synced, syncedSeqForTest(s));
                        try testing.expect(syncedSeqForTest(s) < usage_seq);
                        try usages.append(gpa, .{ .seq = before_last + 1, .value = val });
                    },
                    13, 14 => {
                        const seq = try s.append(&.{.{ .set = .{ .key = .prefs, .value = "{\"k\":1}" } }});
                        try testing.expectEqual(before_synced, syncedSeqForTest(s));
                        try testing.expect(syncedSeqForTest(s) < seq);
                    },
                    15 => {
                        const seq = try s.append(&.{.{ .set = .{ .key = .permissions, .value = "{\"allow\":[]}" } }});
                        try testing.expect(syncedSeqForTest(s) >= seq);
                    },
                    16 => {
                        const seq = try s.append(&.{.{ .set = .{ .key = .moved_files, .value = "{}" } }});
                        try testing.expect(syncedSeqForTest(s) >= seq);
                    },
                    17 => {
                        const seq = try s.append(&.{.{ .compacted = "{}" }});
                        try testing.expect(syncedSeqForTest(s) >= seq);
                    },
                    18 => {
                        try s.syncWritten();
                        try testing.expect(syncedSeqForTest(s) >= before_last);
                    },
                    19 => {
                        // Mirrors `Session.markClosing` in `src/core/session/session_adapter.zig`:
                        // append the closing marker item, then flush via `syncWritten`.
                        const seq = try s.append(&.{.{ .item = .{ .type = "turn_closing", .data = "{}" } }});
                        try testing.expectEqual(before_synced, syncedSeqForTest(s));
                        try s.syncWritten();
                        try testing.expect(syncedSeqForTest(s) >= seq);
                    },
                    20 => {
                        if (!cancelling) {
                            const seq = try s.append(&.{.turn_cancelling});
                            try testing.expect(syncedSeqForTest(s) >= seq);
                            cancelling = true;
                            synced_cancelling = true;
                        } else {
                            usage_counter += 1;
                            const val = try ha.print("{{\"n\":{d}}}", .{usage_counter});
                            const usage_seq = try s.append(&.{.{ .set = .{ .key = .usage, .value = val } }});
                            try testing.expectEqual(before_synced, syncedSeqForTest(s));
                            try testing.expect(syncedSeqForTest(s) < usage_seq);
                            try usages.append(gpa, .{ .seq = before_last + 1, .value = val });
                        }
                    },
                    21 => {
                        if (open_work) |work_id| {
                            const seq = try s.append(&.{.{ .child_finished = .{ .child = "kid", .work_id = work_id, .outcome = .ok } }});
                            try testing.expect(syncedSeqForTest(s) >= seq);
                            open_work = null;
                        } else {
                            work_counter += 1;
                            const work_id = try ha.print("w{d}", .{work_counter});
                            const seq = try s.append(&.{.{ .child_spawned = .{ .child = "kid", .work_id = work_id } }});
                            try testing.expect(syncedSeqForTest(s) >= seq);
                            open_work = work_id;
                        }
                    },
                    22 => {
                        if (random.boolean()) {
                            usage_counter += 1;
                            const val = try ha.print("{{\"n\":{d}}}", .{usage_counter});
                            const seq = try s.append(&.{ .{ .set = .{ .key = .usage, .value = val } }, .turn_committed });
                            try testing.expect(syncedSeqForTest(s) >= seq);
                            try usages.append(gpa, .{ .seq = before_last + 1, .value = val });
                        } else {
                            const seq = try s.append(&.{.turn_committed});
                            try testing.expect(syncedSeqForTest(s) >= seq);
                        }
                        for (items.items[turn_items_start..]) |*rec| rec.committed = true;
                        turn_items_start = items.items.len;
                        open_turn = false;
                        cancelling = false;
                        synced_cancelling = false;
                    },
                    else => {
                        const reason: schema.Reason = if (random.boolean()) .cancel else .failed;
                        const seq = try s.append(&.{.{ .turn_interrupted = reason }});
                        try testing.expect(syncedSeqForTest(s) >= seq);
                        turn_items_start = items.items.len;
                        open_turn = false;
                        cancelling = false;
                        synced_cancelling = false;
                    },
                }
            } else {
                switch (random.uintLessThan(u8, 10)) {
                    0...2 => {
                        const seq = try s.append(&.{.turn_started});
                        try testing.expectEqual(before_synced, syncedSeqForTest(s));
                        try testing.expect(syncedSeqForTest(s) < seq);
                        open_turn = true;
                        cancelling = false;
                    },
                    3, 4 => {
                        // Live batch opening a turn with `set.usage` folds `open_turn != null` first.
                        usage_counter += 1;
                        const val = try ha.print("{{\"n\":{d}}}", .{usage_counter});
                        const seq = try s.append(&.{ .turn_started, .{ .set = .{ .key = .usage, .value = val } } });
                        try testing.expectEqual(before_synced, syncedSeqForTest(s));
                        try testing.expect(syncedSeqForTest(s) < seq);
                        try usages.append(gpa, .{ .seq = before_last + 2, .value = val });
                        open_turn = true;
                        cancelling = false;
                    },
                    5, 6 => {
                        usage_counter += 1;
                        const val = try ha.print("{{\"n\":{d}}}", .{usage_counter});
                        const usage_seq = try s.append(&.{.{ .set = .{ .key = .usage, .value = val } }});
                        try testing.expect(syncedSeqForTest(s) >= usage_seq);
                        try usages.append(gpa, .{ .seq = before_last + 1, .value = val });
                    },
                    7 => {
                        const seq = try s.append(&.{.{ .set = .{ .key = .prefs, .value = "{\"k\":2}" } }});
                        try testing.expectEqual(before_synced, syncedSeqForTest(s));
                        try testing.expect(syncedSeqForTest(s) < seq);
                    },
                    8 => {
                        const seq = if (random.boolean())
                            try s.append(&.{.{ .set = .{ .key = .permissions, .value = "{\"allow\":[]}" } }})
                        else
                            try s.append(&.{.{ .set = .{ .key = .moved_files, .value = "{}" } }});
                        try testing.expect(syncedSeqForTest(s) >= seq);
                    },
                    else => switch (random.uintLessThan(u8, 3)) {
                        0 => {
                            const seq = try s.append(&.{.{ .compacted = "{}" }});
                            try testing.expect(syncedSeqForTest(s) >= seq);
                        },
                        1 => {
                            try s.syncWritten();
                            try testing.expect(syncedSeqForTest(s) >= before_last);
                        },
                        else => {
                            if (open_work) |work_id| {
                                const seq = try s.append(&.{.{ .child_finished = .{ .child = "kid", .work_id = work_id, .outcome = .cancelled } }});
                                try testing.expect(syncedSeqForTest(s) >= seq);
                                open_work = null;
                            } else {
                                work_counter += 1;
                                const work_id = try ha.print("w{d}", .{work_counter});
                                const seq = try s.append(&.{.{ .child_spawned = .{ .child = "kid", .work_id = work_id } }});
                                try testing.expect(syncedSeqForTest(s) >= seq);
                                open_work = work_id;
                            }
                        },
                    },
                }
            }
        }

        switch (session_idx % 3) {
            0 => {
                const expected_usage = usageAtOrBefore(usages.items, std.math.maxInt(u64));
                owned = null;
                {
                    defer s.destroy();
                    try s.close();
                    try testing.expectEqual(lastSeqForTest(s), syncedSeqForTest(s));
                }
                const r = try resumeRoot(&t, id);
                defer closeAndDestroy(r) catch {};
                var state = try r.stateCopy(gpa);
                defer state.deinit(gpa);
                try expectOptEqualStrings(expected_usage, state.usage);
                try expectFullFold(&t, id, &state);
                var page = try session_mod.readPage(&t.env, gpa, id, .start, .forward, 1 << 20);
                defer page.deinit();
                try testing.expect(!page.damaged);
                try expectRecordedThrough(page.entries, items.items, usages.items, lastSeqForTest(r));
                const verified = try session_mod.verifySession(&t.env, id, .{});
                try testing.expectEqual(@as(?u64, null), verified.damaged_at);
                try testing.expectEqual(@as(u64, 0), verified.bad_snapshots);
            },
            1 => {
                // Simulated SIGKILL on the same host: no `close()`, no truncation (page cache keeps written bytes).
                const written_seq = lastSeqForTest(s);
                const synced_seq = syncedSeqForTest(s);
                for (items.items) |rec| if (rec.committed) try testing.expect(rec.seq <= synced_seq);
                const expected_usage = usageAtOrBefore(usages.items, written_seq);
                const before_bytes = try readLogBytes(&t, id);
                defer gpa.free(before_bytes);
                owned = null;
                crash(&t, s);

                const r = try resumeRoot(&t, id);
                defer closeAndDestroy(r) catch {};
                const after_bytes = try readLogBytes(&t, id);
                defer gpa.free(after_bytes);
                try testing.expect(after_bytes.len >= before_bytes.len);
                try testing.expectEqualSlices(u8, before_bytes, after_bytes[0..before_bytes.len]);
                try testing.expectEqual(@as(usize, 0), t.recorder.count(.torn_tail_cut));

                var state = try r.stateCopy(gpa);
                defer state.deinit(gpa);
                try testing.expectEqual(@as(?u64, null), state.open_turn);
                if (synced_cancelling) try testing.expectEqual(@as(?schema.Reason, .cancel), if (state.last_interrupted) |li| li.reason else null);
                try expectOptEqualStrings(expected_usage, state.usage);
                try expectFullFold(&t, id, &state);

                var page = try session_mod.readPage(&t.env, gpa, id, .start, .forward, 1 << 20);
                defer page.deinit();
                try testing.expect(!page.damaged);
                try expectRecordedThrough(page.entries, items.items, usages.items, written_seq);
                const verified = try session_mod.verifySession(&t.env, id, .{});
                try testing.expectEqual(@as(?u64, null), verified.damaged_at);
                try testing.expectEqual(@as(u64, 0), verified.bad_snapshots);
            },
            else => {
                // Simulated power loss: guarantee a non-empty unsynced tail, crash without `close()`,
                // then truncate `log.jsonl` at boundary and random byte offsets >= `synced_byte_len`.
                if (syncedSeqForTest(s) == lastSeqForTest(s)) {
                    if (!open_turn) {
                        const prev = lastSeqForTest(s);
                        const before_sync = syncedSeqForTest(s);
                        const seq = try s.append(&.{.turn_started});
                        try testing.expectEqual(before_sync, syncedSeqForTest(s));
                        try testing.expect(seq >= prev + 1);
                    }
                    msg_counter += 1;
                    const data = try ha.print("{{\"m\":{d},\"r\":\"assistant\"}}", .{msg_counter});
                    const item_base = lastSeqForTest(s);
                    const item_seq = try s.append(&.{.{ .item = .{ .type = "assistant", .data = data } }});
                    try testing.expect(syncedSeqForTest(s) < item_seq);
                    try items.append(gpa, .{ .seq = item_base + 1, .kind = "assistant", .data = data });

                    usage_counter += 1;
                    const val = try ha.print("{{\"n\":{d}}}", .{usage_counter});
                    const usage_base = lastSeqForTest(s);
                    const usage_seq = try s.append(&.{.{ .set = .{ .key = .usage, .value = val } }});
                    try testing.expect(syncedSeqForTest(s) < usage_seq);
                    try usages.append(gpa, .{ .seq = usage_base + 1, .value = val });
                }

                const synced_seq = syncedSeqForTest(s);
                for (items.items) |rec| if (rec.committed) try testing.expect(rec.seq <= synced_seq);
                const before_bytes = try readLogBytes(&t, id);
                defer gpa.free(before_bytes);
                const synced_byte_len = try byteEndOfSeq(before_bytes, synced_seq);
                const file_len: u64 = @intCast(before_bytes.len);
                try testing.expect(file_len > synced_byte_len);

                const cut: u64 = switch (session_idx / 3) {
                    0 => synced_byte_len,
                    1 => synced_byte_len + 1,
                    2 => file_len - 1,
                    else => synced_byte_len + random.uintAtMost(u64, file_len - synced_byte_len),
                };
                const kept_seq = completeLinesAt(before_bytes, cut);
                try testing.expect(kept_seq >= synced_seq);
                const expected_torn: usize = if (cut == 0 or before_bytes[@intCast(cut - 1)] == '\n') 0 else 1;
                const expected_usage = usageAtOrBefore(usages.items, kept_seq);

                owned = null;
                crash(&t, s);
                try truncateLogForTest(&t, id, cut);

                const r = try resumeRoot(&t, id);
                defer closeAndDestroy(r) catch {};
                const after_bytes = try readLogBytes(&t, id);
                defer gpa.free(after_bytes);
                const synced_len_usize: usize = @intCast(synced_byte_len);
                try testing.expect(after_bytes.len >= synced_len_usize);
                try testing.expectEqualSlices(u8, before_bytes[0..synced_len_usize], after_bytes[0..synced_len_usize]);
                try testing.expectEqual(expected_torn, t.recorder.count(.torn_tail_cut));

                var state = try r.stateCopy(gpa);
                defer state.deinit(gpa);
                try testing.expectEqual(@as(?u64, null), state.open_turn);
                if (synced_cancelling) try testing.expectEqual(@as(?schema.Reason, .cancel), if (state.last_interrupted) |li| li.reason else null);
                try expectOptEqualStrings(expected_usage, state.usage);
                try expectFullFold(&t, id, &state);

                var page = try session_mod.readPage(&t.env, gpa, id, .start, .forward, 1 << 20);
                defer page.deinit();
                try testing.expect(!page.damaged);
                try expectRecordedThrough(page.entries, items.items, usages.items, kept_seq);
                const verified = try session_mod.verifySession(&t.env, id, .{});
                try testing.expectEqual(@as(?u64, null), verified.damaged_at);
                try testing.expectEqual(@as(u64, 0), verified.bad_snapshots);
            },
        }
    }

    test "fuzz: in-turn set usage durability and crash truncation preserve synced prefix (D126)" {
        var prng = std.Random.DefaultPrng.init(0x7340_c0de_2026);
        const random = prng.random();
        const non_sync_keys = [_]schema.SetKey{
            .title,
            .workspace,
            .language,
            .client_prompt,
            .tool_identities,
            .compaction_records,
            .v1_source,
        };
        for (0..512) |_| {
            const len = 1 + random.uintLessThan(usize, 4);
            var bodies: [4]schema.Body = undefined;
            var want_sync = false;
            var want_usage = false;
            for (bodies[0..len]) |*slot| {
                const pick = random.uintLessThan(u8, 14);
                slot.* = switch (pick) {
                    0 => .{ .turn_started = .{ .turn = 1 } },
                    1 => .{ .item = .{ .turn = 1, .type = "user", .data = "{}" } },
                    2 => .{ .set = .{ .key = .usage, .value = "{}" } },
                    3 => .{ .set = .{ .key = .prefs, .value = "{}" } },
                    4 => .{ .set = .{ .key = non_sync_keys[random.uintLessThan(usize, non_sync_keys.len)], .value = "\"v\"" } },
                    5 => .{ .set = .{ .key = .permissions, .value = "{}" } },
                    6 => .{ .set = .{ .key = .moved_files, .value = "{}" } },
                    7 => .{ .compacted = .{ .turn = 1, .data = "{}" } },
                    8 => .{ .turn_committed = .{ .turn = 1 } },
                    9 => .{ .turn_interrupted = .{ .turn = 1, .reason = .cancel } },
                    10 => .{ .turn_cancelling = .{ .turn = 1 } },
                    11 => .{ .child_spawned = .{ .child = "kid", .work_id = "w1" } },
                    12 => .{ .child_finished = .{ .child = "kid", .work_id = "w1", .outcome = .ok } },
                    else => .{ .input_accepted = .{ .id = 1, .text = "hi" } },
                };
                if (pick == 2) want_usage = true;
                if (pick >= 5 and pick <= 12) want_sync = true;
            }
            try testing.expectEqual(want_sync, session_mod.needsSync(bodies[0..len]));
            try testing.expectEqual(want_usage, session_mod.hasUsageSet(bodies[0..len]));
        }

        // Plain `fsync` costs ~1 ms on APFS, so 24 sessions (20 to 40 ops each,
        // ~380 fsyncs total across clean close, SIGKILL, and truncated tail)
        // keeps each `test-session-manager` run under 500 ms.
        const session_count = 24;
        for (0..session_count) |session_idx| {
            try runUsageSyncFuzzSession(random, session_idx);
        }
    }

    test "threads appending at once get contiguous seqs in file order" {
        var t: TestEnv = undefined;
        t.init(.{});
        defer t.deinit();
        const s = try newRoot(&t);
        _ = try s.append(&.{.turn_started});
        var workers: [8]Worker = undefined;
        var threads: [8]std.Thread = undefined;
        // Every worker joins once when this block ends, so a failing assertion
        // below cannot join one twice.
        {
            var started: usize = 0;
            defer for (threads[0..started]) |thread| thread.join();
            for (&workers, &threads, 0..) |*w, *thread, i| {
                w.* = .{ .session = s, .count = 50, .durable = i % 2 == 0 };
                thread.* = try std.Thread.spawn(.{}, Worker.run, .{w});
                started += 1;
            }
        }
        for (workers) |w| try testing.expect(!w.failed);
        _ = try s.append(&.{.turn_committed});
        const id = try gpa.dupe(u8, s.id());
        defer gpa.free(id);
        try closeAndDestroy(s);
        // readPage checks crc and that seq is contiguous from 1.
        const all = try t.kinds(id);
        defer gpa.free(all);
        var items: usize = 0;
        var sets: usize = 0;
        for (all) |k| switch (k) {
            .item => items += 1,
            .set => sets += 1,
            else => {},
        };
        try testing.expectEqual(@as(usize, 200), items);
        try testing.expectEqual(@as(usize, 200), sets);
    }

    test "paging backward and forward returns every line once, stable across appends" {
        var t: TestEnv = undefined;
        t.init(.{ .snapshot_every_bytes = 1 << 30 });
        defer t.deinit();
        const s = try newRoot(&t);
        defer closeAndDestroy(s) catch {};
        _ = try s.append(&.{.turn_started});
        for (0..20) |_| _ = try s.append(&.{item});
        // 22 lines. Page backward by 5 from the end.
        var seen: std.ArrayList(u64) = .empty;
        defer seen.deinit(gpa);
        var from: session_mod.From = .end;
        var first = true;
        while (true) {
            var page = try session_mod.readPage(&t.env, gpa, s.id(), from, .backward, 5);
            defer page.deinit();
            for (page.entries) |e| try seen.append(gpa, e.seq);
            if (first) {
                // Appends after the first page do not disturb older pages.
                _ = try s.append(&.{ item, item });
                first = false;
            }
            from = .{ .at = page.next orelse break };
        }
        try testing.expectEqual(@as(usize, 22), seen.items.len);
        for (seen.items, 0..) |seq, i| try testing.expectEqual(@as(u64, 22 - i), seq);

        var forward: std.ArrayList(u64) = .empty;
        defer forward.deinit(gpa);
        var at: session_mod.From = .start;
        while (true) {
            var page = try session_mod.readPage(&t.env, gpa, s.id(), at, .forward, 7);
            defer page.deinit();
            for (page.entries) |e| try forward.append(gpa, e.seq);
            at = .{ .at = page.next orelse break };
        }
        try testing.expectEqual(@as(usize, 24), forward.items.len);
        for (forward.items, 0..) |seq, i| try testing.expectEqual(@as(u64, i + 1), seq);
    }

    test "a torn tail is cut once and a damaged middle refuses to resume, each reported once" {
        if (!hooks) return error.SkipZigTest;
        var t: TestEnv = undefined;
        t.init(.{});
        defer t.deinit();
        const s = try newRoot(&t);
        _ = try s.append(&.{ .turn_started, item, .turn_committed });
        const id = try gpa.dupe(u8, s.id());
        defer gpa.free(id);
        // Die in the middle of the next line.
        _ = try s.append(&.{.turn_started});
        t.fault.next_write = .{ .keep = 20, .then = .die };
        try testing.expectError(error.Io, s.append(&.{item}));
        crash(&t, s);
        t.fault.restart();
        const r = try resumeRoot(&t, id);
        try closeAndDestroy(r);
        try testing.expectEqual(@as(usize, 1), t.recorder.count(.torn_tail_cut));

        // Now damage line 2 of the log.
        const dir = try t.env.s.openDir(t.env.root, id);
        defer t.env.s.closeDir(dir);
        var path_buffer: [300]u8 = undefined;
        const path = try std.mem.print(&path_buffer, "{s}/log.jsonl", .{id});
        const bytes = try t.tmp.dir.readFileAlloc(io, path, gpa, .limited(1 << 20));
        defer gpa.free(bytes);
        const line2 = std.mem.findScalar(u8, bytes, '\n').? + 1;
        try @import("storage_fault.zig").flipBit(io, dir, "log.jsonl", line2 + 4, 1);
        try testing.expectError(error.Corrupt, resumeRoot(&t, id));
        try testing.expectEqual(@as(usize, 1), t.recorder.count(.opened_read_only));
        // Reading still works up to the damage.
        var page = try session_mod.readPage(&t.env, gpa, id, .start, .forward, 100);
        defer page.deinit();
        try testing.expect(page.damaged);
        try testing.expectEqual(@as(usize, 1), page.entries.len);
    }

    test "a failed read of a log's last line reports its OS cause, not a corrupt session" {
        if (!hooks) return error.SkipZigTest;
        var t: TestEnv = undefined;
        t.init(.{});
        defer t.deinit();
        const s = try newRoot(&t);
        _ = try s.append(&.{ .turn_started, item, .turn_committed });
        const id = try gpa.dupe(u8, s.id());
        defer gpa.free(id);
        try closeAndDestroy(s);

        // In each reader, the first read is the one that finds where the
        // complete lines end.
        t.fault.fail_error = error.Refused;
        t.fault.fail_next_read = true;
        try testing.expectError(error.AccessDenied, session_mod.verifySession(&t.env, id, .{}));
        t.fault.fail_next_read = true;
        try testing.expectError(error.AccessDenied, session_mod.readSummary(&t.env, id));
        t.fault.fail_next_read = true;
        try testing.expectError(error.AccessDenied, session_mod.openFork(&t.env, .{ .source = id, .at = .last_good, .workspace = "/w", .host = .app }));
        // The fault was one read: the session reads back whole.
        const verified = try session_mod.verifySession(&t.env, id, .{});
        try testing.expect(verified.damaged_at == null);
    }

    test "a failed write or sync reports its OS cause, and every later call reports it too (D40)" {
        if (!hooks) return error.SkipZigTest;
        var t: TestEnv = undefined;
        t.init(.{});
        defer t.deinit();

        // A full disk on a log write (D29).
        const s = try newRoot(&t);
        _ = try s.append(&.{ .turn_started, item, .turn_committed });
        const id = try gpa.dupe(u8, s.id());
        defer gpa.free(id);
        t.fault.fail_error = error.NoSpace;
        t.fault.next_write = .{ .keep = 0, .then = .fail };
        try testing.expectError(error.NoSpaceLeft, s.append(&.{.turn_started}));
        // Durability is unknown after a failed write, so nothing more is
        // written; later calls still name the cause (D40).
        try testing.expectError(error.NoSpaceLeft, s.append(&.{.turn_started}));
        try testing.expectError(error.NoSpaceLeft, s.putBlob("after the full disk"));
        try closeAndDestroy(s);
        try expectKinds(&t, id, &.{ .session_created, .turn_started, .item, .turn_committed });

        // A read-only file system on the sync that ends a turn.
        const r = try resumeRoot(&t, id);
        _ = try r.append(&.{ .turn_started, item });
        t.fault.fail_error = error.ReadOnly;
        t.fault.fail_next_sync = true;
        try testing.expectError(error.ReadOnlyFileSystem, r.append(&.{.turn_committed}));
        try testing.expectError(error.ReadOnlyFileSystem, r.append(&.{.turn_started}));
        try closeAndDestroy(r);
        // The close does not sync again: the failed sync's bytes stay unknown.
        try testing.expectEqual(@as(usize, 1), t.fault.closed_unsynced);
        t.fault.closed_unsynced = 0;

        // A permission denial on the first turn, before the session exists.
        const n = try newRoot(&t);
        t.fault.fail_error = error.Refused;
        t.fault.next_write = .{ .keep = 0, .then = .fail };
        try testing.expectError(error.AccessDenied, n.append(&.{ .turn_started, item }));
        try testing.expectError(error.AccessDenied, n.append(&.{.turn_started}));
        try closeAndDestroy(n);
    }

    test "a close after a failed sync writes nothing and does not sync again (D40)" {
        if (!hooks) return error.SkipZigTest;
        var t: TestEnv = undefined;
        t.init(.{});
        defer t.deinit();

        const s = try newRoot(&t);
        const id = try gpa.dupe(u8, s.id());
        defer gpa.free(id);
        _ = try s.append(&.{ .turn_started, item });
        t.fault.fail_error = error.ReadOnly;
        t.fault.fail_next_sync = true;
        try testing.expectError(error.ReadOnlyFileSystem, s.append(&.{.turn_committed}));
        // The failed sync's bytes stay unknown, so the close neither adds a
        // line after them nor syncs them again, and it reports the session
        // as not live.
        const was_live = s.closeReport();
        s.destroy();
        const unsynced = t.fault.closed_unsynced;
        t.fault.closed_unsynced = 0;
        try testing.expect(!(try was_live));
        try testing.expectEqual(@as(usize, 1), unsynced);
        try expectKinds(&t, id, &.{ .session_created, .turn_started, .item, .turn_committed });
    }

    test "a sync after another call's failed sync reports that sync's cause (D40)" {
        if (!hooks) return error.SkipZigTest;
        var t: TestEnv = undefined;
        t.init(.{});
        defer t.deinit();

        const s = try newRoot(&t);
        defer {
            // Safe: the close of a failed session writes nothing and returns
            // no error; the catch only keeps this cleanup going when an
            // earlier check fails.
            closeAndDestroy(s) catch {};
            t.fault.closed_unsynced = 0;
        }
        _ = try s.append(&.{ .turn_started, item });
        t.fault.fail_error = error.ReadOnly;
        t.fault.fail_next_sync = true;
        try testing.expectError(error.ReadOnlyFileSystem, s.append(&.{.turn_committed}));
        // An append that waited for the sync mutex syncs next. The fault has
        // cleared, but the bytes the failed sync left stay unknown, so it
        // reports that sync's cause and does not sync them again.
        try testing.expectError(error.ReadOnlyFileSystem, s.syncThrough(s.state.last_seq));
        // A sequence the log already holds needs no sync, so it still
        // returns at once.
        try s.syncThrough(s.synced_seq);
        // The close then leaves the failed sync's bytes unsynced.
        try testing.expect(!(try s.closeReport()));
        try testing.expectEqual(@as(usize, 1), t.fault.closed_unsynced);
    }

    test "a blob stored after a failed sync reports the sync's cause and writes nothing (D40)" {
        if (!hooks) return error.SkipZigTest;
        var t: TestEnv = undefined;
        t.init(.{});
        defer t.deinit();

        const s = try newRoot(&t);
        defer {
            // Safe: the close of a failed session writes nothing and returns
            // no error; the catch only keeps this cleanup going when an
            // earlier check fails.
            closeAndDestroy(s) catch {};
            // The failed sync's bytes stay unknown, so the close does not
            // sync them again.
            t.fault.closed_unsynced = 0;
        }
        _ = try s.append(&.{ .turn_started, item });
        t.fault.fail_error = error.ReadOnly;
        t.fault.fail_next_sync = true;
        // The sync that ends the turn fails after the line is written, so
        // the session is still live with the sync's cause kept.
        try testing.expectError(error.ReadOnlyFileSystem, s.append(&.{.turn_committed}));
        const hash = schema.blobHash("after the failed sync");
        try testing.expectError(error.ReadOnlyFileSystem, s.putBlob("after the failed sync"));
        try testing.expectError(error.NotFound, session_mod.readBlob(&t.env, gpa, s.id(), &hash));
        try testing.expectError(error.ReadOnlyFileSystem, s.append(&.{.turn_started}));
    }

    test "failedCause names the fault of a failed session, and nothing once the session is closed (D40)" {
        if (!hooks) return error.SkipZigTest;
        var t: TestEnv = undefined;
        t.init(.{});
        defer t.deinit();

        const s = try newRoot(&t);
        _ = try s.append(&.{ .turn_started, item, .turn_committed });
        try testing.expectEqual(@as(?storage.IoFault, null), s.failedCause());
        t.fault.fail_error = error.NoSpace;
        t.fault.next_write = .{ .keep = 0, .then = .fail };
        try testing.expectError(error.NoSpaceLeft, s.append(&.{.turn_started}));
        try testing.expectEqual(@as(?storage.IoFault, error.NoSpaceLeft), s.failedCause());
        try closeAndDestroy(s);

        // A live session whose close fails its sync is closed, not failed:
        // later calls report `SessionClosed`, so no fault is left to name.
        const c = try newRoot(&t);
        defer {
            c.destroy();
            // The close's own sync failed, so its file closed unsynced.
            t.fault.closed_unsynced = 0;
        }
        _ = try c.append(&.{ .turn_started, item, .turn_committed });
        t.fault.fail_error = error.ReadOnly;
        t.fault.fail_next_sync = true;
        try testing.expectError(error.ReadOnlyFileSystem, c.close());
        try testing.expectError(error.SessionClosed, c.append(&.{.turn_started}));
        try testing.expectEqual(@as(?storage.IoFault, null), c.failedCause());
    }

    // ---------------------------------------------------------------------------
    // Blobs, fork, children, delete (plan checkpoint 4)

    /// `refs` must outlive the event: the caller owns the array.
    fn itemWith(refs: []const []const u8) fold.Event {
        return .{ .item = .{ .type = "tool_result", .data = "{\"tool\":\"read\"}", .blobs = refs } };
    }

    test "putBlobFile deduplicates before syncing and removes its temporary file" {
        var t: TestEnv = undefined;
        t.init(.{});
        defer t.deinit();
        const s = try newRoot(&t);
        defer closeAndDestroy(s) catch {};
        _ = try s.append(&.{.turn_started});

        var spool_dir = testing.tmpDir(.{});
        defer spool_dir.cleanup();
        const body = "duplicate-blob-from-spool";
        try spool_dir.dir.writeFile(io, .{ .sub_path = "spool", .data = body });
        var spool = try spool_dir.dir.openFile(io, "spool", .{});
        defer spool.close(io);

        const first = try s.putBlobFile(spool, body.len);
        if (hooks) t.fault.fail_next_sync = true;
        const second = try s.putBlobFile(spool, body.len);
        if (hooks) {
            // `fail_next_sync` remains armed because dedup returned before `s.sync`.
            try testing.expect(t.fault.fail_next_sync);
            t.fault.fail_next_sync = false;
            try testing.expectEqual(@as(usize, 0), t.fault.closed_unsynced);
        }
        try testing.expectEqualSlices(u8, &first, &second);

        var session_dir = try t.tmp.dir.openDir(io, s.id(), .{});
        defer session_dir.close(io);
        var blobs = try session_dir.openDir(io, "blobs", .{ .iterate = true });
        defer blobs.close(io);
        var it = blobs.iterate();
        var count: usize = 0;
        while (try it.next(io)) |entry| {
            try testing.expectEqualStrings(&first, entry.name);
            count += 1;
        }
        try testing.expectEqual(@as(usize, 1), count);
    }

    test "blobs: stored once, checked on read, required before a line refers to them" {
        var t: TestEnv = undefined;
        t.init(.{});
        defer t.deinit();
        const s = try newRoot(&t);
        defer closeAndDestroy(s) catch {};
        try testing.expectError(error.InvalidTransition, s.putBlob("too early"));
        _ = try s.append(&.{.turn_started});
        const hash = try s.putBlob("tool output");
        try testing.expectEqualSlices(u8, &hash, &(try s.putBlob("tool output")));
        const refs = [_][]const u8{&hash};
        _ = try s.append(&.{itemWith(&refs)});
        const missing = schema.blobHash("never stored");
        const missing_refs = [_][]const u8{&missing};
        try testing.expectError(error.InvalidTransition, s.append(&.{itemWith(&missing_refs)}));
        const bad_refs = [_][]const u8{"../../etc/passwd"};
        try testing.expectError(error.InvalidTransition, s.append(&.{itemWith(&bad_refs)}));

        const bytes = try session_mod.readBlob(&t.env, gpa, s.id(), &hash);
        defer gpa.free(bytes);
        try testing.expectEqualStrings("tool output", bytes);
        try testing.expectError(error.NotFound, session_mod.readBlob(&t.env, gpa, s.id(), &missing));

        if (hooks) {
            const dir = try t.env.s.openDir(t.env.root, s.id());
            defer t.env.s.closeDir(dir);
            const blobs = try t.env.s.openDir(dir, "blobs");
            defer t.env.s.closeDir(blobs);
            try @import("storage_fault.zig").flipBit(io, blobs, &hash, 3, 0);
            try testing.expectError(error.Corrupt, session_mod.readBlob(&t.env, gpa, s.id(), &hash));
        }
    }

    /// A source session with three committed turns, a blob in turn 2, and an
    /// open fourth turn.
    fn forkSource(t: *TestEnv) !struct { id: []u8, hash: [64]u8 } {
        const s = try newRoot(t);
        _ = try s.append(&.{ .turn_started, item, .turn_committed });
        _ = try s.append(&.{.turn_started});
        const hash = try s.putBlob("shared body");
        const refs = [_][]const u8{&hash};
        _ = try s.append(&.{ itemWith(&refs), .turn_committed });
        _ = try s.append(&.{ .turn_started, item, .turn_committed });
        _ = try s.append(&.{ .turn_started, item });
        const id = try gpa.dupe(u8, s.id());
        try closeAndDestroy(s);
        return .{ .id = id, .hash = hash };
    }

    test "fork at a turn boundary copies the prefix and survives its source" {
        var t: TestEnv = undefined;
        t.init(.{});
        defer t.deinit();
        const source = try forkSource(&t);
        defer gpa.free(source.id);
        const before = try t.kinds(source.id);
        defer gpa.free(before);

        const f = try session_mod.openFork(&t.env, .{ .source = source.id, .at = .{ .turn = 2 }, .workspace = "/w", .host = .app });
        var state = try f.stateCopy(gpa);
        defer state.deinit(gpa);
        try testing.expectEqual(@as(u64, 2), state.committed);
        try testing.expectEqual(@as(?u64, null), state.open_turn);
        try testing.expectEqualStrings(source.id, f.identity.forked_from.?.id);
        // The fork continues with turn 3 of its own.
        _ = try f.append(&.{ .turn_started, item, .turn_committed });
        const fork_id = try gpa.dupe(u8, f.id());
        defer gpa.free(fork_id);
        try closeAndDestroy(f);

        // Lines 2..S match the source's, and the source is unchanged.
        const fork_kinds = try t.kinds(fork_id);
        defer gpa.free(fork_kinds);
        try testing.expectEqualSlices(schema.Kind, before[1..7], fork_kinds[1..7]);
        const after = try t.kinds(source.id);
        defer gpa.free(after);
        try testing.expectEqualSlices(schema.Kind, before, after);

        // Delete the source: the fork still reads fully, blob included.
        try deleteWithoutIndex(&t.env, source.id);
        try testing.expectError(error.NotFound, session_mod.readPage(&t.env, gpa, source.id, .start, .forward, 10));
        const bytes = try session_mod.readBlob(&t.env, gpa, fork_id, &source.hash);
        defer gpa.free(bytes);
        try testing.expectEqualStrings("shared body", bytes);
        const r = try resumeRoot(&t, fork_id);
        try closeAndDestroy(r);
    }

    test "a fork after a compaction and snapshots verifies clean and resumes at its own offsets" {
        var t: TestEnv = undefined;
        t.init(.{ .snapshot_every_bytes = 256 });
        defer t.deinit();
        const s = try newRoot(&t);
        const big: fold.Event = .{ .item = .{ .type = "assistant", .data = "{\"text\":\"" ++ &@as([200]u8, @splat('x')) ++ "\"}" } };
        _ = try s.append(&.{ .turn_started, big, .turn_committed });
        _ = try s.append(&.{ .turn_started, .{ .compacted = "{}" }, big, .turn_committed });
        _ = try s.append(&.{ .turn_started, big, .turn_committed });
        const id = try gpa.dupe(u8, s.id());
        defer gpa.free(id);
        try closeAndDestroy(s);

        // The fork's line 1 is longer than the source's, so every copied line
        // moves; the copied snapshots must be encoded again with its offsets.
        const f = try session_mod.openFork(&t.env, .{ .source = id, .at = .{ .turn = 3 }, .workspace = "/w", .host = .app });
        const fork_id = try gpa.dupe(u8, f.id());
        defer gpa.free(fork_id);
        try closeAndDestroy(f);
        const verified = try session_mod.verifySession(&t.env, fork_id, .{});
        try testing.expectEqual(@as(?u64, null), verified.damaged_at);
        try testing.expectEqual(@as(u64, 0), verified.bad_snapshots);

        var page = try session_mod.readPage(&t.env, gpa, fork_id, .start, .forward, 100);
        defer page.deinit();
        var compacted_at: ?u64 = null;
        var snapshots: usize = 0;
        for (page.entries) |entry| {
            if (entry.kind == .compacted) compacted_at = entry.offset;
            if (entry.kind == .snapshot) snapshots += 1;
        }
        try testing.expect(snapshots >= 2);
        // Resume starts from the newest snapshot; the model's context must
        // start at the fork's own compacted line.
        const r = try resumeRoot(&t, fork_id);
        var state = try r.stateCopy(gpa);
        defer state.deinit(gpa);
        try testing.expectEqual(compacted_at, state.compaction_offset);
        try closeAndDestroy(r);
    }

    test "fork points: turn 0, and never inside a turn" {
        var t: TestEnv = undefined;
        t.init(.{});
        defer t.deinit();
        const source = try forkSource(&t);
        defer gpa.free(source.id);
        try testing.expectError(error.InvalidForkPoint, session_mod.openFork(&t.env, .{ .source = source.id, .at = .{ .turn = 5 }, .workspace = "/w", .host = .app }));
        // Turn 4 was left open by the close: its end line is an interrupt, a boundary.
        const four = try session_mod.openFork(&t.env, .{ .source = source.id, .at = .{ .turn = 4 }, .workspace = "/w", .host = .app });
        try closeAndDestroy(four);
        const zero = try session_mod.openFork(&t.env, .{ .source = source.id, .at = .{ .turn = 0 }, .workspace = "/w", .host = .app });
        const zero_id = try gpa.dupe(u8, zero.id());
        defer gpa.free(zero_id);
        try closeAndDestroy(zero);
        try expectKinds(&t, zero_id, &.{ .session_created, .closed });
        try testing.expectError(error.NotFound, session_mod.openFork(&t.env, .{ .source = "missing", .at = .last_good, .workspace = "/w", .host = .app }));
    }

    test "a fork takes the saved permissions its source has when it forks, and each keeps its own after (D116)" {
        var t: TestEnv = undefined;
        t.init(.{});
        defer t.deinit();
        const at_point = "{\"rules\":\"at the fork point\"}";
        const newest = "{\"rules\":\"newest\"}";
        const s = try newRoot(&t);
        _ = try s.append(&.{ .{ .set = .{ .key = .permissions, .value = at_point } }, .turn_started, item, .turn_committed });
        _ = try s.append(&.{ .turn_started, item, .turn_committed });
        _ = try s.append(&.{.{ .set = .{ .key = .permissions, .value = newest } }});

        const f = try session_mod.openFork(&t.env, .{ .source = s.id(), .at = .{ .turn = 1 }, .workspace = "/w", .host = .app });
        {
            var state = try f.stateCopy(gpa);
            defer state.deinit(gpa);
            try testing.expectEqual(@as(u64, 1), state.committed);
            try testing.expectEqualStrings(newest, state.permissions.?);
        }
        // From here each session writes only its own log.
        _ = try s.append(&.{.{ .set = .{ .key = .permissions, .value = "{\"rules\":\"saved in the source later\"}" } }});
        _ = try f.append(&.{.{ .set = .{ .key = .permissions, .value = "{\"rules\":\"revoked in the fork\"}" } }});
        const source_id = try gpa.dupe(u8, s.id());
        defer gpa.free(source_id);
        const fork_id = try gpa.dupe(u8, f.id());
        defer gpa.free(fork_id);
        try closeAndDestroy(s);
        try closeAndDestroy(f);

        const source = try resumeRoot(&t, source_id);
        var source_state = try source.stateCopy(gpa);
        defer source_state.deinit(gpa);
        try closeAndDestroy(source);
        try testing.expectEqualStrings("{\"rules\":\"saved in the source later\"}", source_state.permissions.?);
        const fork = try resumeRoot(&t, fork_id);
        var fork_state = try fork.stateCopy(gpa);
        defer fork_state.deinit(gpa);
        try closeAndDestroy(fork);
        try testing.expectEqualStrings("{\"rules\":\"revoked in the fork\"}", fork_state.permissions.?);
    }

    test "a fork whose source saved no permissions after its fork point writes no line for them (D116)" {
        var t: TestEnv = undefined;
        t.init(.{});
        defer t.deinit();
        const s = try newRoot(&t);
        _ = try s.append(&.{ .{ .set = .{ .key = .permissions, .value = "{\"rules\":\"kept\"}" } }, .turn_started, item, .turn_committed });
        _ = try s.append(&.{ .turn_started, item, .turn_committed });
        const source_id = try gpa.dupe(u8, s.id());
        defer gpa.free(source_id);
        try closeAndDestroy(s);

        const f = try session_mod.openFork(&t.env, .{ .source = source_id, .at = .{ .turn = 1 }, .workspace = "/w", .host = .app });
        const fork_id = try gpa.dupe(u8, f.id());
        defer gpa.free(fork_id);
        try closeAndDestroy(f);
        try expectKinds(&t, fork_id, &.{ .session_created, .set, .turn_started, .item, .turn_committed, .closed });
    }

    fn forkNowKinds(t: *TestEnv, source: []const u8) ![]schema.Kind {
        const f = try session_mod.openFork(&t.env, .{ .source = source, .at = .now, .workspace = "/w", .host = .app });
        const fork_id = try gpa.dupe(u8, f.id());
        defer gpa.free(fork_id);
        try closeAndDestroy(f);
        return t.kinds(fork_id);
    }

    test "a fork at line 1, which .now names while the first turn runs, holds no turn, also once the source grows, and line 0 is no end (D119)" {
        var t: TestEnv = undefined;
        t.init(.{});
        defer t.deinit();
        const s = try newRoot(&t);
        const id = try gpa.dupe(u8, s.id());
        defer gpa.free(id);
        _ = try s.append(&.{ .turn_started, item });
        try testing.expectEqual(@as(u64, 1), try session_mod.forkPointLine(&t.env, id, .now));

        var state = try session_mod.stateAt(&t.env, id, .{ .line = 1 });
        try testing.expectEqual(@as(u64, 0), state.committed);
        state.deinit(gpa);
        // The first turn ends and a second one runs: line 1 is still the end.
        _ = try s.append(&.{ .turn_committed, .turn_started });
        const f = try session_mod.openFork(&t.env, .{ .source = id, .at = .{ .line = 1 }, .workspace = "/w", .host = .app });
        const fork_id = try gpa.dupe(u8, f.id());
        defer gpa.free(fork_id);
        try closeAndDestroy(f);
        try expectKinds(&t, fork_id, &.{ .session_created, .closed });

        try testing.expectError(error.InvalidForkPoint, session_mod.openFork(&t.env, .{ .source = id, .at = .{ .line = 0 }, .workspace = "/w", .host = .app }));
        try closeAndDestroy(s);
    }

    test "a fork or a child copy that copies no line has folded its line 1, as a read of its log does" {
        var t: TestEnv = undefined;
        t.init(.{});
        defer t.deinit();
        const s = try newRoot(&t);
        const id = try gpa.dupe(u8, s.id());
        defer gpa.free(id);
        _ = try s.append(&.{ .turn_started, item });

        const f = try session_mod.openFork(&t.env, .{ .source = id, .at = .{ .line = 1 }, .workspace = "/w", .host = .app });
        try testing.expectEqual(@as(u64, 1), f.state.last_seq);
        const fork_id = try gpa.dupe(u8, f.id());
        defer gpa.free(fork_id);
        var read = try session_mod.readSummary(&t.env, fork_id);
        defer read.deinit(gpa);
        try testing.expectEqual(read.state.last_seq, f.state.last_seq);
        try closeAndDestroy(f);

        const k = try newChild(&t, s.id());
        _ = try k.append(&.{ .turn_started, item, .turn_committed });
        const kid = try gpa.dupe(u8, k.id());
        defer gpa.free(kid);
        try closeAndDestroy(k);
        // A cut before line 2 copies no line of the child.
        const copy = try openChildCopy(&t.env, .{ .source = kid, .parent = s.id(), .workspace = "/w", .cut_ms = 0 });
        try testing.expectEqual(@as(u64, 1), copy.state.last_seq);
        try closeAndDestroy(copy);
        try closeAndDestroy(s);
    }

    test "a fork at the line .now named keeps that end while its source grows, and a line in a turn or a close line is no end (D119)" {
        var t: TestEnv = undefined;
        t.init(.{});
        defer t.deinit();
        const s = try newRoot(&t);
        const id = try gpa.dupe(u8, s.id());
        defer gpa.free(id);
        _ = try s.append(&.{ .turn_started, item, .turn_committed });
        _ = try s.append(&.{.{ .set = .{ .key = .title, .value = "\"pinned here\"" } }});
        const line = try session_mod.forkPointLine(&t.env, id, .now);
        // The source grows: a turn runs, ends, and a setting follows.
        _ = try s.append(&.{ .turn_started, item });
        const in_turn = line + 2;
        _ = try s.append(&.{ .turn_committed, .{ .set = .{ .key = .title, .value = "\"later\"" } } });

        const f = try session_mod.openFork(&t.env, .{ .source = id, .at = .{ .line = line }, .workspace = "/w", .host = .app });
        const fork_id = try gpa.dupe(u8, f.id());
        defer gpa.free(fork_id);
        try closeAndDestroy(f);
        try expectKinds(&t, fork_id, &.{ .session_created, .turn_started, .item, .turn_committed, .set, .closed });

        try testing.expectError(error.InvalidForkPoint, session_mod.openFork(&t.env, .{ .source = id, .at = .{ .line = in_turn }, .workspace = "/w", .host = .app }));
        try testing.expectError(error.InvalidForkPoint, session_mod.openFork(&t.env, .{ .source = id, .at = .{ .line = 1000 }, .workspace = "/w", .host = .app }));
        try closeAndDestroy(s);
        const kinds = try t.kinds(id);
        defer gpa.free(kinds);
        try testing.expectEqual(schema.Kind.closed, kinds[kinds.len - 1]);
        try testing.expectError(error.InvalidForkPoint, session_mod.openFork(&t.env, .{ .source = id, .at = .{ .line = kinds.len }, .workspace = "/w", .host = .app }));
    }

    test "a fork now holds every line up to a running turn, and no close line of its source (D119)" {
        var t: TestEnv = undefined;
        t.init(.{});
        defer t.deinit();
        const s = try newRoot(&t);
        const id = try gpa.dupe(u8, s.id());
        defer gpa.free(id);
        _ = try s.append(&.{ .turn_started, item, .turn_committed });
        _ = try s.append(&.{.{ .set = .{ .key = .title, .value = "\"after the reply\"" } }});

        // Between turns: the setting written after the last turn comes too.
        const idle = try forkNowKinds(&t, id);
        defer gpa.free(idle);
        try testing.expectEqualSlices(schema.Kind, &.{ .session_created, .turn_started, .item, .turn_committed, .set, .closed }, idle);

        // A turn that runs stays out: the fork ends where it started.
        _ = try s.append(&.{ .turn_started, item });
        const running = try forkNowKinds(&t, id);
        defer gpa.free(running);
        try testing.expectEqualSlices(schema.Kind, idle, running);

        // A closed source: its close line is not the fork's, which has its own.
        _ = try s.append(&.{.turn_committed});
        try closeAndDestroy(s);
        const closed = try forkNowKinds(&t, id);
        defer gpa.free(closed);
        try testing.expectEqualSlices(schema.Kind, &.{ .session_created, .turn_started, .item, .turn_committed, .set, .turn_started, .item, .turn_committed, .closed }, closed);
    }

    test "recover: a damaged source forks up to its last good turn, untouched" {
        if (!hooks) return error.SkipZigTest;
        var t: TestEnv = undefined;
        t.init(.{});
        defer t.deinit();
        const source = try forkSource(&t);
        defer gpa.free(source.id);
        // Damage the item of turn 3 (line 9).
        var path_buffer: [300]u8 = undefined;
        const path = try std.mem.print(&path_buffer, "{s}/log.jsonl", .{source.id});
        const bytes = try t.tmp.dir.readFileAlloc(io, path, gpa, .limited(1 << 20));
        defer gpa.free(bytes);
        var line_start: usize = 0;
        for (0..8) |_| line_start = std.mem.findScalarPos(u8, bytes, line_start, '\n').? + 1;
        const dir = try t.env.s.openDir(t.env.root, source.id);
        defer t.env.s.closeDir(dir);
        try @import("storage_fault.zig").flipBit(io, dir, "log.jsonl", line_start + 10, 2);
        const damaged = try t.tmp.dir.readFileAlloc(io, path, gpa, .limited(1 << 20));
        defer gpa.free(damaged);

        try testing.expectError(error.Corrupt, resumeRoot(&t, source.id));
        const f = try session_mod.openFork(&t.env, .{ .source = source.id, .at = .last_good, .workspace = "/w", .host = .app });
        var state = try f.stateCopy(gpa);
        defer state.deinit(gpa);
        try testing.expectEqual(@as(u64, 2), state.committed);
        try closeAndDestroy(f);
        const unchanged = try t.tmp.dir.readFileAlloc(io, path, gpa, .limited(1 << 20));
        defer gpa.free(unchanged);
        try testing.expectEqualSlices(u8, damaged, unchanged);
    }

    fn childOf(t: *TestEnv, parent: []const u8) !*Session {
        return session_mod.openNew(&t.env, .{ .workspace = "/w", .host = .child, .role = .child, .parent = parent });
    }

    test "children: finished through the parent, and repaired as lost or interrupted" {
        var t: TestEnv = undefined;
        t.init(.{});
        defer t.deinit();
        const p = try newRoot(&t);
        _ = try p.append(&.{.turn_started});
        const parent_id = try gpa.dupe(u8, p.id());
        defer gpa.free(parent_id);

        // c1 runs to completion.
        const c1 = try childOf(&t, parent_id);
        _ = try p.append(&.{.{ .child_spawned = .{ .child = c1.id(), .work_id = "w1" } }});
        _ = try c1.append(&.{ .turn_started, item, .turn_committed });
        _ = try p.append(&.{.{ .child_finished = .{ .child = c1.id(), .work_id = "w1", .outcome = .ok } }});
        try closeAndDestroy(c1);
        // c2 publishes a log, c3 dies before its first turn; then the parent crashes.
        const c2 = try childOf(&t, parent_id);
        const c3 = try childOf(&t, parent_id);
        _ = try p.append(&.{ .{ .child_spawned = .{ .child = c2.id(), .work_id = "w1" } }, .{ .child_spawned = .{ .child = c3.id(), .work_id = "w1" } } });
        _ = try c2.append(&.{.turn_started});
        const c2_id = try gpa.dupe(u8, c2.id());
        defer gpa.free(c2_id);
        crash(&t, c2);
        try c3.close();
        c3.destroy();
        crash(&t, p);

        const r = try resumeRoot(&t, parent_id);
        var state = try r.stateCopy(gpa);
        defer state.deinit(gpa);
        // Every child stays listed with how its work ended; none is open.
        try testing.expectEqual(@as(usize, 3), state.children.items.len);
        const want = [_]schema.Outcome{ .ok, .interrupted, .lost };
        for (state.children.items, want) |child, outcome| {
            try testing.expect(!child.open);
            try testing.expectEqual(@as(?schema.Outcome, outcome), child.outcome);
        }
        try closeAndDestroy(r);
        var page = try session_mod.readPage(&t.env, gpa, parent_id, .start, .forward, 100);
        defer page.deinit();
        var outcomes: std.ArrayList(schema.Outcome) = .empty;
        defer outcomes.deinit(gpa);
        for (page.entries) |e| if (e.body) |body| switch (body) {
            .child_finished => |f| try outcomes.append(gpa, f.outcome),
            else => {},
        };
        try testing.expectEqualSlices(schema.Outcome, &.{ .ok, .interrupted, .lost }, outcomes.items);

        // A child resumes only through its parent; deleting the parent removes it.
        const again = try session_mod.openResume(&t.env, .{ .id = c2_id, .workspace = "/w", .host = .child, .parent = parent_id });
        try testing.expectError(error.Busy, deleteWithoutIndex(&t.env, parent_id));
        try closeAndDestroy(again);
        try deleteWithoutIndex(&t.env, parent_id);
        try testing.expectError(error.NotFound, session_mod.readPage(&t.env, gpa, c2_id, .start, .forward, 1));
        try testing.expectError(error.NotFound, deleteWithoutIndex(&t.env, parent_id));
        const trash = try t.env.s.openDir(t.env.root, ".trash");
        defer t.env.s.closeDir(trash);
        var listing = t.env.s.list(trash);
        try testing.expectEqual(@as(?storage.Entry, null), try listing.next());
    }

    test "a fork owns none of its source's children" {
        var t: TestEnv = undefined;
        t.init(.{});
        defer t.deinit();
        const p = try newRoot(&t);
        _ = try p.append(&.{ .turn_started, .{ .child_spawned = .{ .child = "kid", .work_id = "w" } }, .turn_committed });
        const id = try gpa.dupe(u8, p.id());
        defer gpa.free(id);
        try closeAndDestroy(p);
        const f = try session_mod.openFork(&t.env, .{ .source = id, .at = .{ .turn = 1 }, .workspace = "/w", .host = .app });
        const fork_id = try gpa.dupe(u8, f.id());
        defer gpa.free(fork_id);
        crash(&t, f);
        // Its reopen repairs nothing that belongs to the source.
        const r = try resumeRoot(&t, fork_id);
        var state = try r.stateCopy(gpa);
        defer state.deinit(gpa);
        try testing.expectEqual(@as(usize, 0), state.children.items.len);
        try closeAndDestroy(r);
        const kinds = try t.kinds(fork_id);
        defer gpa.free(kinds);
        for (kinds) |k| try testing.expect(k != .child_finished);
    }

    fn newChild(t: *TestEnv, parent: []const u8) !*Session {
        return session_mod.openNew(&t.env, .{ .workspace = "/w", .role = .child, .host = .child, .parent = parent });
    }

    /// Returns once the clock is past `ms`, so every later line is after it.
    fn waitPast(t: *TestEnv, ms: u64) void {
        while (t.env.nowMs() <= ms) std.atomic.spinLoopHint();
    }

    /// A parent whose first turn runs child `kid`'s first work to its end,
    /// and whose second turn sends it more; `kid`'s second turn starts after
    /// the parent's first ends. With `open`, kid's first turn is still open
    /// when the parent's first ends and goes on after it.
    const ParentWithChild = struct { parent: []u8, kid: []u8 };

    fn parentWithChild(t: *TestEnv, open: bool) !ParentWithChild {
        const p = try newRoot(t);
        _ = try p.append(&.{.turn_started});
        const k = try newChild(t, p.id());
        _ = try p.append(&.{.{ .child_spawned = .{ .child = k.id(), .work_id = "w1", .data = "{\"agent\":\"kid\"}" } }});
        _ = try k.append(&.{ .turn_started, item });
        if (!open) _ = try k.append(&.{.turn_committed});
        _ = try p.append(&.{ .{ .child_finished = .{ .child = k.id(), .work_id = "w1", .outcome = .ok } }, .turn_committed });
        waitPast(t, t.env.nowMs());
        if (open) _ = try k.append(&.{ item, .turn_committed });
        _ = try p.append(&.{ .turn_started, .{ .child_spawned = .{ .child = k.id(), .work_id = "w2" } } });
        _ = try k.append(&.{ .turn_started, item, .turn_committed });
        _ = try p.append(&.{ .{ .child_finished = .{ .child = k.id(), .work_id = "w2", .outcome = .failed } }, .turn_committed });
        const ids: ParentWithChild = .{ .parent = try gpa.dupe(u8, p.id()), .kid = try gpa.dupe(u8, k.id()) };
        try closeAndDestroy(k);
        try closeAndDestroy(p);
        return ids;
    }

    test "a fork copies each child it is given up to the fork point and registers the copies after it (D97)" {
        var t: TestEnv = undefined;
        t.init(.{});
        defer t.deinit();
        const made = try parentWithChild(&t, false);
        defer gpa.free(made.parent);
        defer gpa.free(made.kid);
        const kid_before = try t.kinds(made.kid);
        defer gpa.free(kid_before);

        // At the end of turn 1, kid's first work had ended; its second had not begun.
        var at = try session_mod.stateAt(&t.env, made.parent, .{ .turn = 1 });
        defer at.deinit(gpa);
        try testing.expectEqual(@as(usize, 1), at.children.items.len);
        const kid = at.children.items[0];
        try testing.expectEqualStrings("w1", kid.work_id);
        try testing.expect(!kid.open);
        try testing.expectEqual(@as(?schema.Outcome, .ok), kid.outcome);

        const forked = try session_mod.openForkWithChildren(&t.env, .{ .source = made.parent, .at = .{ .turn = 1 }, .workspace = "/w", .host = .app }, &.{
            .{ .id = kid.id, .work_id = kid.work_id, .outcome = kid.outcome.?, .spawn_data = kid.spawn_data },
        });
        defer gpa.free(forked.copies);
        try testing.expectEqual(@as(usize, 1), forked.copies.len);
        const copy = forked.copies[0];
        const copy_id = try gpa.dupe(u8, copy.id());
        defer gpa.free(copy_id);
        try testing.expectEqual(schema.Role.child, copy.identity.role);
        try testing.expectEqualStrings(forked.session.id(), copy.identity.parent.?);
        try testing.expectEqualStrings(made.kid, copy.identity.forked_from.?.id);
        try closeAndDestroy(copy);
        // Kid's lines to the end of its first turn, then the close.
        try expectKinds(&t, copy_id, &.{ .session_created, .turn_started, .item, .turn_committed, .closed });

        // The fork owns the copy, with its source's spawn data and newest outcome.
        var state = try forked.session.stateCopy(gpa);
        defer state.deinit(gpa);
        try testing.expectEqual(@as(usize, 1), state.children.items.len);
        const owned = state.children.items[0];
        try testing.expectEqualStrings(copy_id, owned.id);
        try testing.expect(!owned.open);
        try testing.expectEqual(@as(?schema.Outcome, .ok), owned.outcome);
        try testing.expectEqualStrings("{\"agent\":\"kid\"}", owned.spawn_data.?);
        const fork_id = try gpa.dupe(u8, forked.session.id());
        defer gpa.free(fork_id);
        try closeAndDestroy(forked.session);

        // Reopened, it repairs nothing, and the source's child is unchanged.
        const r = try resumeRoot(&t, fork_id);
        var reopened = try r.stateCopy(gpa);
        defer reopened.deinit(gpa);
        try testing.expectEqual(@as(usize, 1), reopened.children.items.len);
        try testing.expect(!reopened.children.items[0].open);
        try closeAndDestroy(r);
        const kid_after = try t.kinds(made.kid);
        defer gpa.free(kid_after);
        try testing.expectEqualSlices(schema.Kind, kid_before, kid_after);
    }

    test "deleting a fork deletes the child copies it owns and leaves its source's children" {
        var t: TestEnv = undefined;
        t.init(.{});
        defer t.deinit();
        const made = try parentWithChild(&t, false);
        defer gpa.free(made.parent);
        defer gpa.free(made.kid);

        // A fork without copies has its source's child lines and owns none of their children.
        const plain = try session_mod.openFork(&t.env, .{ .source = made.parent, .at = .{ .turn = 2 }, .workspace = "/w", .host = .app });
        const plain_id = try gpa.dupe(u8, plain.id());
        defer gpa.free(plain_id);
        try closeAndDestroy(plain);
        const none = try session_mod.childrenOf(&t.env, plain_id);
        defer {
            for (none) |c| gpa.free(c);
            gpa.free(none);
        }
        try testing.expectEqual(@as(usize, 0), none.len);
        try deleteWithoutIndex(&t.env, plain_id);
        _ = try session_mod.verifySession(&t.env, made.kid, .{});

        // A fork with a copy owns the copy, so its delete deletes the copy and not the source's child.
        var at = try session_mod.stateAt(&t.env, made.parent, .{ .turn = 1 });
        defer at.deinit(gpa);
        const kid = at.children.items[0];
        const forked = try session_mod.openForkWithChildren(&t.env, .{ .source = made.parent, .at = .{ .turn = 1 }, .workspace = "/w", .host = .app }, &.{
            .{ .id = kid.id, .work_id = kid.work_id, .outcome = kid.outcome.?, .spawn_data = kid.spawn_data },
        });
        defer gpa.free(forked.copies);
        const copy_id = try gpa.dupe(u8, forked.copies[0].id());
        defer gpa.free(copy_id);
        try closeAndDestroy(forked.copies[0]);
        const fork_id = try gpa.dupe(u8, forked.session.id());
        defer gpa.free(fork_id);
        try closeAndDestroy(forked.session);
        const owned = try session_mod.childrenOf(&t.env, fork_id);
        defer {
            for (owned) |c| gpa.free(c);
            gpa.free(owned);
        }
        try testing.expectEqual(@as(usize, 1), owned.len);
        try testing.expectEqualStrings(copy_id, owned[0]);
        try deleteWithoutIndex(&t.env, fork_id);
        try testing.expectError(error.NotFound, session_mod.verifySession(&t.env, copy_id, .{}));
        _ = try session_mod.verifySession(&t.env, made.kid, .{});
        _ = try session_mod.verifySession(&t.env, made.parent, .{});
    }

    const RawLine = struct { kind: schema.Kind, body: []const u8 };

    /// A closed root session with a turn, so its folder exists. The caller
    /// overwrites its log with `writeRawLog` and frees the id.
    fn closedRootId(t: *TestEnv) ![]u8 {
        const s = try newRoot(t);
        _ = try s.append(&.{ .turn_started, item, .turn_committed });
        const id = try gpa.dupe(u8, s.id());
        try closeAndDestroy(s);
        return id;
    }

    /// Replaces the log of session `id` with `lines`, numbered from 1, each with a valid checksum.
    fn writeRawLog(t: *TestEnv, id: []const u8, lines: []const RawLine) !void {
        var bytes: std.ArrayList(u8) = .empty;
        defer bytes.deinit(gpa);
        for (lines, 0..) |line, i| try log_mod.appendLine(gpa, &bytes, schema.first_version, i + 1, 1000 + i, line.kind, line.body);
        const path = try gpa.print("{s}/log.jsonl", .{id});
        defer gpa.free(path);
        try t.tmp.dir.writeFile(io, .{ .sub_path = path, .data = bytes.items });
    }

    test "a log whose line 1 is not session_created owns no children" {
        var t: TestEnv = undefined;
        t.init(.{});
        defer t.deinit();
        const id = try closedRootId(&t);
        defer gpa.free(id);
        try writeRawLog(&t, id, &.{
            .{ .kind = .turn_started, .body = ",\"turn\":1" },
            .{ .kind = .child_spawned, .body = ",\"child\":\"kid\",\"work_id\":\"w1\"" },
        });
        const children = try session_mod.childrenOf(&t.env, id);
        defer {
            for (children) |c| gpa.free(c);
            gpa.free(children);
        }
        try testing.expectEqual(@as(usize, 0), children.len);
    }

    test "a later session_created line does not move the fork point" {
        var t: TestEnv = undefined;
        t.init(.{});
        defer t.deinit();
        const id = try closedRootId(&t);
        defer gpa.free(id);
        try writeRawLog(&t, id, &.{
            .{ .kind = .session_created, .body = ",\"id\":\"fork\",\"workspace\":\"/w\",\"role\":\"root\",\"host\":\"app\",\"forked_from\":{\"id\":\"source\",\"seq\":5}" },
            .{ .kind = .session_created, .body = ",\"id\":\"fork\",\"workspace\":\"/w\",\"role\":\"root\",\"host\":\"app\",\"forked_from\":{\"id\":\"source\",\"seq\":0}" },
            .{ .kind = .child_spawned, .body = ",\"child\":\"kid\",\"work_id\":\"w1\"" },
        });
        const children = try session_mod.childrenOf(&t.env, id);
        defer {
            for (children) |c| gpa.free(c);
            gpa.free(children);
        }
        try testing.expectEqual(@as(usize, 0), children.len);
    }

    test "a fork whose session_created cannot be read owns no children" {
        var t: TestEnv = undefined;
        t.init(.{});
        defer t.deinit();
        const id = try closedRootId(&t);
        defer gpa.free(id);
        try writeRawLog(&t, id, &.{
            .{ .kind = .session_created, .body = ",\"id\":\"fork\"" },
            .{ .kind = .child_spawned, .body = ",\"child\":\"kid\",\"work_id\":\"w1\"" },
        });
        const children = try session_mod.childrenOf(&t.env, id);
        defer {
            for (children) |c| gpa.free(c);
            gpa.free(children);
        }
        try testing.expectEqual(@as(usize, 0), children.len);
    }

    test "stateAt takes the fork point from line 1, so a later session_created does not count the source's child as the fork's" {
        var t: TestEnv = undefined;
        t.init(.{});
        defer t.deinit();
        const id = try closedRootId(&t);
        defer gpa.free(id);
        try writeRawLog(&t, id, &.{
            .{ .kind = .session_created, .body = ",\"id\":\"fork\",\"workspace\":\"/w\",\"role\":\"root\",\"host\":\"app\",\"forked_from\":{\"id\":\"source\",\"seq\":5}" },
            .{ .kind = .session_created, .body = ",\"id\":\"fork\",\"workspace\":\"/w\",\"role\":\"root\",\"host\":\"app\",\"forked_from\":{\"id\":\"source\",\"seq\":0}" },
            .{ .kind = .turn_started, .body = ",\"turn\":1" },
            .{ .kind = .child_spawned, .body = ",\"child\":\"kid\",\"work_id\":\"w1\"" },
            .{ .kind = .turn_committed, .body = ",\"turn\":1" },
        });
        var state = try session_mod.stateAt(&t.env, id, .{ .turn = 1 });
        defer state.deinit(gpa);
        try testing.expectEqual(@as(usize, 0), state.children.items.len);
    }

    test "verifySession takes the fork point from line 1, so a later session_created does not move it" {
        var t: TestEnv = undefined;
        t.init(.{});
        defer t.deinit();
        const id = try closedRootId(&t);
        defer gpa.free(id);
        try writeRawLog(&t, id, &.{
            .{ .kind = .session_created, .body = ",\"id\":\"fork\",\"workspace\":\"/w\",\"role\":\"root\",\"host\":\"app\",\"forked_from\":{\"id\":\"source\",\"seq\":5}" },
            .{ .kind = .session_created, .body = ",\"id\":\"fork\",\"workspace\":\"/w\",\"role\":\"root\",\"host\":\"app\",\"forked_from\":{\"id\":\"source\",\"seq\":0}" },
            .{ .kind = .turn_started, .body = ",\"turn\":1" },
            .{ .kind = .child_spawned, .body = ",\"child\":\"kid\",\"work_id\":\"w1\"" },
            .{ .kind = .snapshot, .body = ",\"covers_seq\":4,\"state\":{\"open_turn\":1,\"last_turn\":1,\"committed\":0,\"interrupted\":0,\"last_interrupted\":null,\"children\":[],\"last_compaction_seq\":null,\"compaction_offset\":null}" },
        });
        const verified = try session_mod.verifySession(&t.env, id, .{});
        try testing.expectEqual(@as(?u64, null), verified.damaged_at);
        try testing.expectEqual(@as(u64, 0), verified.bad_snapshots);
    }

    test "a read fault while collecting a parent's children fails the delete, and orphans no child" {
        if (!hooks) return error.SkipZigTest;
        var t: TestEnv = undefined;
        t.init(.{});
        defer t.deinit();
        const made = try parentWithChild(&t, false);
        defer gpa.free(made.parent);
        defer gpa.free(made.kid);

        t.fault.fail_error = error.Refused;
        t.fault.fail_next_read = true;
        try testing.expectError(error.AccessDenied, deleteWithoutIndex(&t.env, made.parent));
        // The fault was one read: the parent and its child both still read back.
        const parent_kinds = try t.kinds(made.parent);
        defer gpa.free(parent_kinds);
        const kid_kinds = try t.kinds(made.kid);
        defer gpa.free(kid_kinds);
    }

    test "a fork point inside a fork's copied history offers the fork's copies, and a fork of the fork copies them again (D97)" {
        var t: TestEnv = undefined;
        t.init(.{});
        defer t.deinit();
        const made = try parentWithChild(&t, false);
        defer gpa.free(made.parent);
        defer gpa.free(made.kid);

        // F1 forks the parent after its second turn with a copy of kid.
        var at2 = try session_mod.stateAt(&t.env, made.parent, .{ .turn = 2 });
        defer at2.deinit(gpa);
        const kid = at2.children.items[0];
        const f1 = try session_mod.openForkWithChildren(&t.env, .{ .source = made.parent, .at = .{ .turn = 2 }, .workspace = "/w", .host = .app }, &.{
            .{ .id = kid.id, .work_id = kid.work_id, .outcome = kid.outcome.?, .spawn_data = kid.spawn_data },
        });
        defer gpa.free(f1.copies);
        const c1 = try gpa.dupe(u8, f1.copies[0].id());
        defer gpa.free(c1);
        try closeAndDestroy(f1.copies[0]);
        _ = try f1.session.append(&.{ .turn_started, item, .turn_committed });
        const f1_id = try gpa.dupe(u8, f1.session.id());
        defer gpa.free(f1_id);
        try closeAndDestroy(f1.session);

        // At its own fork point, F1 has its copy as kid stood there.
        var f1_at2 = try session_mod.stateAt(&t.env, f1_id, .{ .turn = 2 });
        defer f1_at2.deinit(gpa);
        try testing.expectEqual(@as(usize, 1), f1_at2.children.items.len);
        try testing.expectEqualStrings(c1, f1_at2.children.items[0].id);
        try testing.expectEqualStrings("w2", f1_at2.children.items[0].work_id);
        try testing.expectEqual(@as(?schema.Outcome, .failed), f1_at2.children.items[0].outcome);
        // Earlier in the copied history, the copy stands as kid did there.
        var f1_at1 = try session_mod.stateAt(&t.env, f1_id, .{ .turn = 1 });
        defer f1_at1.deinit(gpa);
        try testing.expectEqual(@as(usize, 1), f1_at1.children.items.len);
        const c1_at1 = f1_at1.children.items[0];
        try testing.expectEqualStrings(c1, c1_at1.id);
        try testing.expectEqualStrings("w1", c1_at1.work_id);
        try testing.expect(!c1_at1.open);
        try testing.expectEqual(@as(?schema.Outcome, .ok), c1_at1.outcome);
        try testing.expectEqualStrings("{\"agent\":\"kid\"}", c1_at1.spawn_data.?);
        // Before kid was spawned, F1 had no child.
        var f1_at0 = try session_mod.stateAt(&t.env, f1_id, .{ .turn = 0 });
        defer f1_at0.deinit(gpa);
        try testing.expectEqual(@as(usize, 0), f1_at0.children.items.len);

        // F2 forks F1 inside its copied history and copies c1 as it stood there.
        const f2 = try session_mod.openForkWithChildren(&t.env, .{ .source = f1_id, .at = .{ .turn = 1 }, .workspace = "/w", .host = .app }, &.{
            .{ .id = c1_at1.id, .work_id = c1_at1.work_id, .outcome = c1_at1.outcome.?, .spawn_data = c1_at1.spawn_data },
        });
        defer gpa.free(f2.copies);
        const c2 = try gpa.dupe(u8, f2.copies[0].id());
        defer gpa.free(c2);
        try testing.expectEqualStrings(c1, f2.copies[0].identity.forked_from.?.id);
        try closeAndDestroy(f2.copies[0]);
        // Kid's first turn, then the close.
        try expectKinds(&t, c2, &.{ .session_created, .turn_started, .item, .turn_committed, .closed });
        const f2_id = try gpa.dupe(u8, f2.session.id());
        defer gpa.free(f2_id);
        try closeAndDestroy(f2.session);

        // F2's own fork point finds c2 through c1 back to kid.
        var f2_at1 = try session_mod.stateAt(&t.env, f2_id, .{ .turn = 1 });
        defer f2_at1.deinit(gpa);
        try testing.expectEqual(@as(usize, 1), f2_at1.children.items.len);
        try testing.expectEqualStrings(c2, f2_at1.children.items[0].id);
        try testing.expectEqual(@as(?schema.Outcome, .ok), f2_at1.children.items[0].outcome);
    }

    /// An item whose text is `n` escaped `a`s, written into `buf`. Escaped
    /// text makes each read of the body allocate, and a long body needs a
    /// chunk the arena does not have yet.
    fn escapedItem(buf: []u8, n: usize) fold.Event {
        const head = "{\"text\":\"";
        const escaped_a = "\\u0061";
        @memcpy(buf[0..head.len], head);
        var len: usize = head.len;
        for (0..n) |_| {
            @memcpy(buf[len..][0..escaped_a.len], escaped_a);
            len += escaped_a.len;
        }
        @memcpy(buf[len..][0..2], "\"}");
        return .{ .item = .{ .type = "assistant", .data = buf[0 .. len + 2] } };
    }

    test "readSummary reports running out of memory while it reads the activity, snapshot and tail lines" {
        var t: TestEnv = undefined;
        // A snapshot once 4 KB has been written since the last one: the first
        // item makes one, and the second stays in the tail after it.
        t.init(.{ .snapshot_every_bytes = 4096 });
        defer t.deinit();
        const s = try newRoot(&t);
        // A long title makes the snapshot's body longer than any arena chunk
        // the read has yet, so reading the snapshot allocates.
        var title_buf: [6002]u8 = undefined;
        title_buf[0] = '"';
        @memset(title_buf[1..6001], 'a');
        title_buf[6001] = '"';
        var first_buf: [8192]u8 = undefined;
        _ = try s.append(&.{ .{ .set = .{ .key = .title, .value = title_buf[0..] } }, .turn_started, escapedItem(&first_buf, 800) });
        var tail_buf: [4096]u8 = undefined;
        _ = try s.append(&.{escapedItem(&tail_buf, 520)});
        const id = try gpa.dupe(u8, s.id());
        defer gpa.free(id);
        // The close interrupts the open turn.
        try closeAndDestroy(s);
        var listed = try session_mod.readSummary(&t.env, id);
        defer listed.deinit(gpa);

        const Case = struct {
            fn run(allocator: std.mem.Allocator, from: *const session_mod.Env, id_: []const u8, want: *const session_mod.Summary) !void {
                var env = from.*;
                env.gpa = allocator;
                var summary = try session_mod.readSummary(&env, id_);
                defer summary.deinit(allocator);
                try testing.expectEqualStrings(id_, summary.identity.id);
                try testing.expectEqualStrings("/w", summary.identity.workspace);
                try testing.expectEqual(want.created_ms, summary.created_ms);
                try testing.expectEqual(want.updated_ms, summary.updated_ms);
                try testing.expectEqual(@as(u64, 1), summary.state.last_turn);
                try testing.expectEqual(@as(?u64, null), summary.state.open_turn);
                try testing.expectEqual(@as(u64, 1), summary.state.interrupted);
                try testing.expectEqual(want.state.last_seq, summary.state.last_seq);
                try testing.expectEqual(want.state.clean_exit, summary.state.clean_exit);
                try testing.expectEqualStrings(want.state.title.?, summary.state.title.?);
            }
        };
        try testing_allocator.expectOutOfMemoryNotLost(testing_allocator.no_resize, Case.run, .{ &t.env, id, &listed });
    }

    test "verifySession reports running out of memory while it checks a snapshot" {
        var t: TestEnv = undefined;
        t.init(.{ .snapshot_every_bytes = 1 });
        defer t.deinit();
        const s = try newRoot(&t);
        _ = try s.append(&.{ .turn_started, item, .turn_committed });
        const id = try gpa.dupe(u8, s.id());
        defer gpa.free(id);
        try closeAndDestroy(s);
        const want = try session_mod.verifySession(&t.env, id, .{});

        const Case = struct {
            fn run(allocator: std.mem.Allocator, from: *const session_mod.Env, id_: []const u8, lines: u64) !void {
                var env = from.*;
                env.gpa = allocator;
                const verified = try session_mod.verifySession(&env, id_, .{});
                try testing.expectEqual(@as(?u64, null), verified.damaged_at);
                try testing.expectEqual(@as(u64, 0), verified.bad_snapshots);
                try testing.expectEqual(@as(u64, 0), verified.bad_blobs);
                try testing.expectEqual(@as(?u64, null), verified.stopped_at);
                try testing.expectEqual(lines, verified.lines);
            }
        };
        try testing_allocator.expectOutOfMemoryNotLost(testing_allocator.no_resize, Case.run, .{ &t.env, id, want.lines });
    }

    test "childrenOf reports running out of memory while it reads a parent's child lines" {
        var t: TestEnv = undefined;
        t.init(.{});
        defer t.deinit();
        const p = try newRoot(&t);
        _ = try p.append(&.{.turn_started});
        const k = try newChild(&t, p.id());
        _ = try p.append(&.{.{ .child_spawned = .{ .child = k.id(), .work_id = "w1", .data = "{\"agent\":\"kid\"}" } }});
        const kid = try gpa.dupe(u8, k.id());
        defer gpa.free(kid);
        try closeAndDestroy(k);
        const parent = try gpa.dupe(u8, p.id());
        defer gpa.free(parent);
        try closeAndDestroy(p);

        const Case = struct {
            fn run(allocator: std.mem.Allocator, from: *const session_mod.Env, id_: []const u8, child: []const u8) !void {
                var env = from.*;
                env.gpa = allocator;
                const children = try session_mod.childrenOf(&env, id_);
                defer {
                    for (children) |c| allocator.free(c);
                    allocator.free(children);
                }
                try testing.expectEqual(@as(usize, 1), children.len);
                try testing.expectEqualStrings(child, children[0]);
            }
        };
        try testing_allocator.expectOutOfMemoryNotLost(testing_allocator.no_resize, Case.run, .{ &t.env, parent, kid });
    }

    test "childrenOf reports running out of memory for a fork's copied child, with the copy's id" {
        var t: TestEnv = undefined;
        t.init(.{});
        defer t.deinit();
        const made = try parentWithChild(&t, false);
        defer gpa.free(made.parent);
        defer gpa.free(made.kid);
        var at = try session_mod.stateAt(&t.env, made.parent, .{ .turn = 1 });
        defer at.deinit(gpa);
        const kid = at.children.items[0];
        const forked = try session_mod.openForkWithChildren(&t.env, .{ .source = made.parent, .at = .{ .turn = 1 }, .workspace = "/w", .host = .app }, &.{
            .{ .id = kid.id, .work_id = kid.work_id, .outcome = kid.outcome.?, .spawn_data = kid.spawn_data },
        });
        defer gpa.free(forked.copies);
        const copy = try gpa.dupe(u8, forked.copies[0].id());
        defer gpa.free(copy);
        try closeAndDestroy(forked.copies[0]);
        const fork = try gpa.dupe(u8, forked.session.id());
        defer gpa.free(fork);
        try closeAndDestroy(forked.session);

        const Case = struct {
            fn run(allocator: std.mem.Allocator, from: *const session_mod.Env, id_: []const u8, want: []const u8) !void {
                var env = from.*;
                env.gpa = allocator;
                const children = try session_mod.childrenOf(&env, id_);
                defer {
                    for (children) |c| allocator.free(c);
                    allocator.free(children);
                }
                try testing.expectEqual(@as(usize, 1), children.len);
                try testing.expectEqualStrings(want, children[0]);
            }
        };
        try testing_allocator.expectOutOfMemoryNotLost(testing_allocator.no_resize, Case.run, .{ &t.env, fork, copy });
    }

    test "stateAt reports running out of memory at a fork point in a fork's copied history, with the fork's copies (D97)" {
        var t: TestEnv = undefined;
        t.init(.{});
        defer t.deinit();
        const made = try parentWithChild(&t, false);
        defer gpa.free(made.parent);
        defer gpa.free(made.kid);

        // F1 forks the parent after turn 2 with a copy of kid; F2 forks F1
        // after turn 1 with a copy of that copy.
        var at2 = try session_mod.stateAt(&t.env, made.parent, .{ .turn = 2 });
        defer at2.deinit(gpa);
        const kid = at2.children.items[0];
        const f1 = try session_mod.openForkWithChildren(&t.env, .{ .source = made.parent, .at = .{ .turn = 2 }, .workspace = "/w", .host = .app }, &.{
            .{ .id = kid.id, .work_id = kid.work_id, .outcome = kid.outcome.?, .spawn_data = kid.spawn_data },
        });
        defer gpa.free(f1.copies);
        try closeAndDestroy(f1.copies[0]);
        _ = try f1.session.append(&.{ .turn_started, item, .turn_committed });
        const f1_id = try gpa.dupe(u8, f1.session.id());
        defer gpa.free(f1_id);
        try closeAndDestroy(f1.session);

        var f1_at1 = try session_mod.stateAt(&t.env, f1_id, .{ .turn = 1 });
        defer f1_at1.deinit(gpa);
        const c1 = f1_at1.children.items[0];
        const f2 = try session_mod.openForkWithChildren(&t.env, .{ .source = f1_id, .at = .{ .turn = 1 }, .workspace = "/w", .host = .app }, &.{
            .{ .id = c1.id, .work_id = c1.work_id, .outcome = c1.outcome.?, .spawn_data = c1.spawn_data },
        });
        defer gpa.free(f2.copies);
        const f2_id = try gpa.dupe(u8, f2.session.id());
        defer gpa.free(f2_id);
        const c2 = try gpa.dupe(u8, f2.copies[0].id());
        defer gpa.free(c2);
        try closeAndDestroy(f2.copies[0]);
        try closeAndDestroy(f2.session);

        const Case = struct {
            fn run(allocator: std.mem.Allocator, from: *const session_mod.Env, source: []const u8, want: []const u8) !void {
                var env = from.*;
                env.gpa = allocator;
                var state = try session_mod.stateAt(&env, source, .{ .turn = 1 });
                defer state.deinit(allocator);
                try testing.expectEqual(@as(u64, 1), state.last_turn);
                try testing.expectEqual(@as(u64, 1), state.committed);
                try testing.expectEqual(@as(usize, 1), state.children.items.len);
                const child = state.children.items[0];
                try testing.expectEqualStrings(want, child.id);
                try testing.expectEqualStrings("w1", child.work_id);
                try testing.expect(!child.open);
                try testing.expectEqual(@as(?schema.Outcome, .ok), child.outcome);
            }
        };
        try testing_allocator.expectOutOfMemoryNotLost(testing_allocator.no_resize, Case.run, .{ &t.env, f2_id, c2 });
    }

    test "a fork reports running out of memory while it copies the source's lines and a child's lines (D97)" {
        var t: TestEnv = undefined;
        t.init(.{});
        defer t.deinit();
        const made = try parentWithChild(&t, false);
        defer gpa.free(made.parent);
        defer gpa.free(made.kid);
        var at1 = try session_mod.stateAt(&t.env, made.parent, .{ .turn = 1 });
        defer at1.deinit(gpa);
        const kid = at1.children.items[0];
        const kids = [_]session_mod.ChildCopy{.{ .id = kid.id, .work_id = kid.work_id, .outcome = kid.outcome.?, .spawn_data = kid.spawn_data }};

        const Case = struct {
            fn run(allocator: std.mem.Allocator, from: *const session_mod.Env, source: []const u8, children: []const session_mod.ChildCopy) !void {
                var env = from.*;
                env.gpa = allocator;
                const forked = try session_mod.openForkWithChildren(&env, .{ .source = source, .at = .{ .turn = 1 }, .workspace = "/w", .host = .app }, children);
                defer allocator.free(forked.copies);
                const checked = check(allocator, forked, source, children);
                // Closed whatever the check found, so a refused allocation in it leaves nothing open.
                for (forked.copies) |copy| try closeAndDestroy(copy);
                try closeAndDestroy(forked.session);
                try checked;
            }

            fn check(allocator: std.mem.Allocator, forked: session_mod.Forked, source: []const u8, children: []const session_mod.ChildCopy) !void {
                try testing.expectEqual(children.len, forked.copies.len);
                try testing.expectEqualStrings(source, forked.session.identity.forked_from.?.id);
                try testing.expectEqualStrings("/w", forked.session.identity.workspace);
                try testing.expectEqualStrings(children[0].id, forked.copies[0].identity.forked_from.?.id);
                var state = try forked.session.stateCopy(allocator);
                defer state.deinit(allocator);
                try testing.expectEqual(children.len, state.children.items.len);
                try testing.expectEqualStrings(forked.copies[0].id(), state.children.items[0].id);
                try testing.expectEqualStrings(children[0].work_id, state.children.items[0].work_id);
                try testing.expectEqual(@as(?schema.Outcome, children[0].outcome), state.children.items[0].outcome);
            }
        };
        try testing_allocator.expectOutOfMemoryNotLost(testing_allocator.no_resize, Case.run, .{ &t.env, made.parent, kids[0..] });

        const Plain = struct {
            fn run(allocator: std.mem.Allocator, from: *const session_mod.Env, source: []const u8) !void {
                var env = from.*;
                env.gpa = allocator;
                const forked = try session_mod.openFork(&env, .{ .source = source, .at = .{ .turn = 1 }, .workspace = "/w", .host = .app });
                try testing.expectEqualStrings(source, forked.identity.forked_from.?.id);
                try testing.expectEqualStrings("/w", forked.identity.workspace);
                try closeAndDestroy(forked);
            }
        };
        try testing_allocator.expectOutOfMemoryNotLost(testing_allocator.no_resize, Plain.run, .{ &t.env, made.parent });

        // A source with items before its fork point: the fork reads each item.
        const items_src = try newRoot(&t);
        _ = try items_src.append(&.{ .turn_started, item, .turn_committed });
        const items_id = try gpa.dupe(u8, items_src.id());
        defer gpa.free(items_id);
        try closeAndDestroy(items_src);
        try testing_allocator.expectOutOfMemoryNotLost(testing_allocator.no_resize, Plain.run, .{ &t.env, items_id });
    }

    test "a fork made without copies offers none inside its copied history (D97)" {
        var t: TestEnv = undefined;
        t.init(.{});
        defer t.deinit();
        const made = try parentWithChild(&t, false);
        defer gpa.free(made.parent);
        defer gpa.free(made.kid);
        const forked = try session_mod.openForkWithChildren(&t.env, .{ .source = made.parent, .at = .{ .turn = 2 }, .workspace = "/w", .host = .app }, &.{});
        defer gpa.free(forked.copies);
        const fork_id = try gpa.dupe(u8, forked.session.id());
        defer gpa.free(fork_id);
        try closeAndDestroy(forked.session);
        for ([_]u64{ 0, 1, 2 }) |turn| {
            var at = try session_mod.stateAt(&t.env, fork_id, .{ .turn = turn });
            defer at.deinit(gpa);
            try testing.expectEqual(@as(usize, 0), at.children.items.len);
        }
    }

    test "a copy cut inside a child's open turn ends that turn as cancelled (D97)" {
        var t: TestEnv = undefined;
        t.init(.{});
        defer t.deinit();
        const made = try parentWithChild(&t, true);
        defer gpa.free(made.parent);
        defer gpa.free(made.kid);
        const forked = try session_mod.openForkWithChildren(&t.env, .{ .source = made.parent, .at = .{ .turn = 1 }, .workspace = "/w", .host = .app }, &.{
            .{ .id = made.kid, .work_id = "w1", .outcome = .cancelled },
        });
        defer gpa.free(forked.copies);
        const copy = forked.copies[0];
        var copy_state = try copy.stateCopy(gpa);
        defer copy_state.deinit(gpa);
        try testing.expectEqual(@as(?u64, null), copy_state.open_turn);
        try testing.expectEqual(schema.Reason.cancel, copy_state.last_interrupted.?.reason);
        const copy_id = try gpa.dupe(u8, copy.id());
        defer gpa.free(copy_id);
        try closeAndDestroy(copy);
        try closeAndDestroy(forked.session);
        // The item written after the fork point is not in the copy.
        try expectKinds(&t, copy_id, &.{ .session_created, .turn_started, .item, .turn_interrupted, .closed });
    }

    /// The root sessions on disk other than `except`, by id; caller frees.
    fn otherRoots(t: *TestEnv, except: []const u8) ![][]u8 {
        var out: std.ArrayList([]u8) = .empty;
        errdefer {
            for (out.items) |id| gpa.free(id);
            out.deinit(gpa);
        }
        var it = t.tmp.dir.iterate();
        while (try it.next(io)) |entry| {
            if (entry.kind != .directory or entry.name[0] == '.' or std.mem.eql(u8, entry.name, except)) continue;
            var page = session_mod.readPage(&t.env, gpa, entry.name, .start, .forward, 1) catch continue;
            defer page.deinit();
            if (page.entries.len == 0) continue;
            if (page.entries[0].body.?.session_created.role == .root) try out.append(gpa, try gpa.dupe(u8, entry.name));
        }
        return out.toOwnedSlice(gpa);
    }

    /// Needs the storage's fault hooks, so only the hook build compiles it.
    const power_loss_tests = struct {
        test "a power loss at any step of a fork with a child copy leaves the source whole and the fork with all its copies or none (D97)" {
            var step: u64 = 1;
            while (true) : (step += 1) {
                var t: TestEnv = undefined;
                t.init(.{});
                defer t.deinit();
                // A power loss drops unsynced bytes by design.
                t.crashed = true;
                const made = try parentWithChild(&t, true);
                defer gpa.free(made.parent);
                defer gpa.free(made.kid);
                const parent_before = try t.kinds(made.parent);
                defer gpa.free(parent_before);
                const kid_before = try t.kinds(made.kid);
                defer gpa.free(kid_before);

                const base = t.fault.steps.load(.monotonic);
                t.fault.power_at_step = base + step;
                if (session_mod.openForkWithChildren(&t.env, .{ .source = made.parent, .at = .{ .turn = 1 }, .workspace = "/w", .host = .app }, &.{
                    .{ .id = made.kid, .work_id = "w1", .outcome = .cancelled },
                })) |forked| {
                    for (forked.copies) |copy| {
                        copy.close() catch {};
                        copy.destroy();
                    }
                    gpa.free(forked.copies);
                    forked.session.close() catch {};
                    forked.session.destroy();
                } else |_| {}
                const reached = t.fault.steps.load(.monotonic) >= base + step;
                t.fault.power_at_step = null;
                t.fault.reboot();

                // The source and its child are never written.
                const parent_after = try t.kinds(made.parent);
                defer gpa.free(parent_after);
                try testing.expectEqualSlices(schema.Kind, parent_before, parent_after);
                const kid_after = try t.kinds(made.kid);
                defer gpa.free(kid_after);
                try testing.expectEqualSlices(schema.Kind, kid_before, kid_after);
                // A fork that exists names one copy, and the copy is there.
                const forks = try otherRoots(&t, made.parent);
                defer {
                    for (forks) |id| gpa.free(id);
                    gpa.free(forks);
                }
                try testing.expect(forks.len <= 1);
                for (forks) |fork_id| {
                    var page = try session_mod.readPage(&t.env, gpa, fork_id, .start, .forward, 1 << 20);
                    defer page.deinit();
                    // Lines to the fork point are the source's, naming its own child.
                    const point = page.entries[0].body.?.session_created.forked_from.?.seq;
                    var named: usize = 0;
                    for (page.entries) |entry| if (entry.seq > point and entry.kind == .child_spawned) {
                        named += 1;
                        var copy = try session_mod.readPage(&t.env, gpa, entry.body.?.child_spawned.child, .start, .forward, 1);
                        copy.deinit();
                    };
                    try testing.expectEqual(@as(usize, 1), named);
                }
                if (!reached) break;
            }
            // The fork took more than a few steps, so the matrix cut inside it.
            try testing.expect(step > 5);
        }
    };

    test {
        if (hooks) _ = power_loss_tests;
    }

    const CopyLine = struct { kind: schema.Kind, ts: u64, reason: ?schema.Reason };

    fn copyLines(t: *TestEnv, id: []const u8) ![]CopyLine {
        var page = try session_mod.readPage(&t.env, gpa, id, .start, .forward, 1 << 20);
        defer page.deinit();
        const out = try gpa.alloc(CopyLine, page.entries.len);
        for (page.entries, out) |entry, *line| line.* = .{
            .kind = entry.kind.?,
            .ts = entry.ts_ms,
            .reason = if (entry.body.? == .turn_interrupted) entry.body.?.turn_interrupted.reason else null,
        };
        return out;
    }

    test "property: a fork's child copies are each child's log up to the fork point, for seeds 0 to 11 (D97)" {
        var seed: u64 = 0;
        while (seed < 12) : (seed += 1) {
            errdefer std.debug.print("fork child copy property failed at seed={d}\n", .{seed});
            var prng = std.Random.DefaultPrng.init(seed);
            const random = prng.random();
            var t: TestEnv = undefined;
            t.init(.{});
            defer t.deinit();
            const Kid = struct { s: *Session, id: []u8, turn_open: bool = false, work_open: bool = false, works: usize = 0 };
            var kids: std.ArrayList(Kid) = .empty;
            defer {
                for (kids.items) |kid| gpa.free(kid.id);
                kids.deinit(gpa);
            }
            var work_buf: [16]u8 = undefined;
            const p = try newRoot(&t);
            const parent = try gpa.dupe(u8, p.id());
            defer gpa.free(parent);
            var parent_open = true;
            // Turns that end before the closes below; a fork point is one of them.
            var ended: u64 = 0;
            _ = try p.append(&.{.turn_started});
            var op: usize = 0;
            while (op < 40) : (op += 1) {
                switch (random.uintLessThan(u8, 6)) {
                    0 => {
                        _ = try p.append(&.{if (parent_open) .turn_committed else .turn_started});
                        if (parent_open) ended += 1;
                        parent_open = !parent_open;
                    },
                    1, 2 => if (kids.items.len < 3 and parent_open and random.boolean()) {
                        const k = try newChild(&t, parent);
                        try kids.append(gpa, .{ .s = k, .id = try gpa.dupe(u8, k.id()) });
                    } else if (kids.items.len > 0) {
                        const kid = &kids.items[random.uintLessThan(usize, kids.items.len)];
                        if (!kid.work_open and parent_open) {
                            kid.works += 1;
                            const work = try std.mem.print(&work_buf, "w{d}", .{kid.works});
                            _ = try p.append(&.{.{ .child_spawned = .{ .child = kid.s.id(), .work_id = work } }});
                            kid.work_open = true;
                        }
                    },
                    3 => if (kids.items.len > 0) {
                        const kid = &kids.items[random.uintLessThan(usize, kids.items.len)];
                        if (!kid.turn_open) {
                            _ = try kid.s.append(&.{ .turn_started, item });
                            kid.turn_open = true;
                        } else if (random.boolean()) {
                            _ = try kid.s.append(&.{item});
                        } else {
                            _ = try kid.s.append(&.{.turn_committed});
                            kid.turn_open = false;
                        }
                    },
                    4 => if (kids.items.len > 0) {
                        const kid = &kids.items[random.uintLessThan(usize, kids.items.len)];
                        if (kid.work_open) {
                            const work = try std.mem.print(&work_buf, "w{d}", .{kid.works});
                            const outcomes = [_]schema.Outcome{ .ok, .failed, .cancelled };
                            _ = try p.append(&.{.{ .child_finished = .{ .child = kid.s.id(), .work_id = work, .outcome = outcomes[random.uintLessThan(usize, 3)] } }});
                            kid.work_open = false;
                        }
                    },
                    else => waitPast(&t, t.env.nowMs()),
                }
            }
            // The closes come after every line above, in a later millisecond.
            waitPast(&t, t.env.nowMs());
            for (kids.items) |kid| try closeAndDestroy(kid.s);
            try closeAndDestroy(p);
            if (ended == 0) continue;
            const at = 1 + random.uintLessThan(u64, ended);

            var state = try session_mod.stateAt(&t.env, parent, .{ .turn = at });
            defer state.deinit(gpa);
            var copies_asked: std.ArrayList(session_mod.ChildCopy) = .empty;
            defer copies_asked.deinit(gpa);
            for (state.children.items) |child| try copies_asked.append(gpa, .{
                .id = child.id,
                .work_id = child.work_id,
                .outcome = if (child.open) .cancelled else child.outcome orelse .cancelled,
            });
            const forked = try session_mod.openForkWithChildren(&t.env, .{ .source = parent, .at = .{ .turn = at }, .workspace = "/w", .host = .app }, copies_asked.items);
            defer gpa.free(forked.copies);
            const point_seq = forked.session.identity.forked_from.?.seq;
            try closeAndDestroy(forked.session);

            // The children offered are exactly those spawned by the fork point.
            const parent_lines = try copyLines(&t, parent);
            defer gpa.free(parent_lines);
            const point_ms = parent_lines[point_seq - 1].ts;
            var page = try session_mod.readPage(&t.env, gpa, parent, .start, .forward, 1 << 20);
            defer page.deinit();
            for (kids.items) |kid| {
                var spawned_by_point = false;
                for (page.entries) |entry| if (entry.seq <= point_seq and entry.kind == .child_spawned and std.mem.eql(u8, entry.body.?.child_spawned.child, kid.id)) {
                    spawned_by_point = true;
                };
                var offered = false;
                for (state.children.items) |child| if (std.mem.eql(u8, child.id, kid.id)) {
                    offered = true;
                };
                try testing.expectEqual(spawned_by_point, offered);
            }
            // Each copy is its child's prefix to the point's time, a turn open there ended as cancelled.
            for (forked.copies, copies_asked.items) |copy, asked| {
                const copy_id = try gpa.dupe(u8, copy.id());
                defer gpa.free(copy_id);
                try closeAndDestroy(copy);
                const theirs = try copyLines(&t, asked.id);
                defer gpa.free(theirs);
                const mine = try copyLines(&t, copy_id);
                defer gpa.free(mine);
                var k: usize = 1;
                while (k < mine.len and k < theirs.len and mine[k].kind == theirs[k].kind and mine[k].ts == theirs[k].ts and mine[k].kind != .closed) : (k += 1) {}
                for (mine[1..k]) |line| try testing.expect(line.ts <= point_ms);
                if (k < theirs.len) try testing.expect(theirs[k].ts >= point_ms);
                var starts: usize = 0;
                var ends: usize = 0;
                for (mine[1..k]) |line| switch (line.kind) {
                    .turn_started => starts += 1,
                    .turn_committed, .turn_interrupted => ends += 1,
                    else => {},
                };
                if (starts > ends) {
                    try testing.expectEqual(schema.Kind.turn_interrupted, mine[k].kind);
                    try testing.expectEqual(@as(?schema.Reason, .cancel), mine[k].reason);
                    k += 1;
                }
                try testing.expectEqual(schema.Kind.closed, mine[k].kind);
                try testing.expectEqual(mine.len, k + 1);
            }
        }
    }

    test "a child copy of a child log with arbitrary bytes after its lines never panics and copies whole lines (D97)" {
        try testing.fuzz({}, fuzzChildCopy, .{ .corpus = &(.{""} ++ @import("build_options").fuzz_corpus_session_child_copy.*) });
    }

    test "every saved input of the session_child_copy fuzz target starts with the length of the bytes it holds, within its buffer" {
        try testing_corpus.expectSavedSlicesWithin(@import("build_options").fuzz_corpus_session_child_copy, child_copy_buffer_bytes);
    }

    /// The most bytes of a saved child line `fuzzChildCopy` reads. A longer one reads as empty.
    const child_copy_buffer_bytes = 512;

    fn fuzzChildCopy(_: void, smith: *testing.Smith) anyerror!void {
        var buffer: [child_copy_buffer_bytes]u8 = undefined;
        const len = smith.slice(&buffer);
        const tail = buffer[0..len];
        var t: TestEnv = undefined;
        t.init(.{});
        defer t.deinit();
        const p = try newRoot(&t);
        defer closeAndDestroy(p) catch {};
        const k = try newChild(&t, p.id());
        _ = try k.append(&.{ .turn_started, item, .turn_committed });
        _ = try k.append(&.{ .turn_started, item });
        const kid = try gpa.dupe(u8, k.id());
        defer gpa.free(kid);
        try closeAndDestroy(k);
        // Arbitrary bytes after its lines: a torn tail, damage, or more lines.
        {
            const dir = try t.env.s.openDir(t.env.root, kid);
            defer t.env.s.closeDir(dir);
            const file = try t.env.s.openFile(dir, "log.jsonl", .read_write);
            defer t.env.s.closeFile(file);
            try t.env.s.writeAt(file, tail, try t.env.s.length(file));
            try t.env.s.sync(file);
        }
        // A cut before every line, after every line, or now.
        const cut: u64 = if (len == 0 or tail[0] < 64) 0 else if (tail[0] < 128) std.math.maxInt(u64) else t.env.nowMs();
        const copy = openChildCopy(&t.env, .{ .source = kid, .parent = p.id(), .workspace = "/w", .cut_ms = cut }) catch return;
        const copy_id = try gpa.dupe(u8, copy.id());
        defer gpa.free(copy_id);
        try closeAndDestroy(copy);
        var page = try session_mod.readPage(&t.env, gpa, copy_id, .start, .forward, 1 << 20);
        defer page.deinit();
        try testing.expect(!page.damaged);
        try testing.expectEqual(schema.Kind.closed, page.entries[page.entries.len - 1].kind.?);
    }

    test "a fork whose child copy fails is not made, so it never has some of its copies (D97)" {
        var t: TestEnv = undefined;
        t.init(.{});
        defer t.deinit();
        const made = try parentWithChild(&t, false);
        defer gpa.free(made.parent);
        defer gpa.free(made.kid);
        try testing.expectError(error.NotFound, session_mod.openForkWithChildren(&t.env, .{ .source = made.parent, .at = .{ .turn = 1 }, .workspace = "/w", .host = .app }, &.{
            .{ .id = made.kid, .work_id = "w1", .outcome = .ok },
            .{ .id = "missingchild", .work_id = "w9", .outcome = .ok },
        }));
        // Only the source and its child remain: the failure deleted the copy it made.
        var roots: usize = 0;
        var sessions: usize = 0;
        var it = t.tmp.dir.iterate();
        while (try it.next(io)) |entry| {
            if (entry.kind != .directory or entry.name[0] == '.') continue;
            sessions += 1;
            var page = try session_mod.readPage(&t.env, gpa, entry.name, .start, .forward, 1);
            defer page.deinit();
            if (page.entries[0].body.?.session_created.role == .root) roots += 1;
        }
        try testing.expectEqual(@as(usize, 1), roots);
        try testing.expectEqual(@as(usize, 2), sessions);
    }

    fn expectLockStatus(env: *const session_mod.Env, id: []const u8, want: LockStatus) !void {
        try testing.expectEqual(want, try lockStatus(env, id));
    }

    fn lockFileLength(t: *TestEnv, id: []const u8) !u64 {
        const dir = try t.env.s.openDir(t.env.root, id);
        defer t.env.s.closeDir(dir);
        const file = try t.env.s.openFile(dir, "lock", .read_only);
        defer t.env.s.closeFile(file);
        return t.env.s.length(file);
    }

    test "lockStatus names the writer's PID while a session is open, and is free after a close or a crash" {
        var t: TestEnv = undefined;
        t.init(.{});
        defer t.deinit();
        const writer = try newRoot(&t);
        _ = try writer.append(&.{ .turn_started, .turn_committed });
        const id = try gpa.dupe(u8, writer.id());
        defer gpa.free(id);
        try expectLockStatus(&t.env, id, .{ .busy = currentPid() });
        try closeAndDestroy(writer);
        try expectLockStatus(&t.env, id, .free);
        try testing.expectEqual(@as(u64, 0), try lockFileLength(&t, id));

        {
            const dir = try t.env.s.openDir(t.env.root, id);
            defer t.env.s.closeDir(dir);
            const holder = try t.env.s.openFile(dir, "lock", .read_write);
            defer t.env.s.closeFile(holder);
            try testing.expect(try t.env.s.tryLock(holder));
            try expectLockStatus(&t.env, id, .{ .busy = null });
            try t.env.s.writeAt(holder, "not-a-pid\n", 0);
            try t.env.s.sync(holder);
            try expectLockStatus(&t.env, id, .{ .busy = null });
            t.env.s.unlock(holder);
        }

        const again = try resumeRoot(&t, id);
        try expectLockStatus(&t.env, id, .{ .busy = currentPid() });
        crash(&t, again);
        try expectLockStatus(&t.env, id, .free);
        try testing.expect(try lockFileLength(&t, id) > 0);
    }

    test "raw log with input_accepted, input_delivered, and input_withdrawn lines reads as known kinds" {
        var t: TestEnv = undefined;
        t.init(.{});
        defer t.deinit();

        const id = "rawinputtest";
        const dir = try t.env.s.ensureDir(t.env.root, id);
        defer t.env.s.closeDir(dir);
        const blobs = try t.env.s.ensureDir(dir, "blobs");
        t.env.s.closeDir(blobs);

        var bytes: std.ArrayList(u8) = .empty;
        defer bytes.deinit(gpa);
        const payloads = [_][]const u8{
            "{\"v\":1,\"seq\":1,\"ts\":1,\"kind\":\"session_created\",\"id\":\"rawinputtest\",\"workspace\":\"/w\",\"role\":\"root\",\"host\":\"app\"",
            "{\"v\":1,\"seq\":2,\"ts\":2,\"kind\":\"input_accepted\",\"id\":1,\"text\":\"queued\"",
            "{\"v\":1,\"seq\":3,\"ts\":3,\"kind\":\"turn_started\",\"turn\":1",
            "{\"v\":1,\"seq\":4,\"ts\":4,\"kind\":\"item\",\"turn\":1,\"type\":\"user\",\"data\":{\"text\":\"hi\"}",
            "{\"v\":1,\"seq\":5,\"ts\":5,\"kind\":\"input_delivered\",\"id\":1",
            "{\"v\":1,\"seq\":6,\"ts\":6,\"kind\":\"input_withdrawn\",\"id\":2",
            "{\"v\":1,\"seq\":7,\"ts\":7,\"kind\":\"turn_committed\",\"turn\":1",
            "{\"v\":1,\"seq\":8,\"ts\":8,\"kind\":\"closed\"",
        };
        for (payloads) |p| try log_mod.appendFramed(gpa, &bytes, p);

        const log_file = try t.env.s.createFile(dir, "log.jsonl");
        try t.env.s.writeAt(log_file, bytes.items, 0);
        try t.env.s.sync(log_file);
        t.env.s.closeFile(log_file);
        const lock_file = try t.env.s.createFile(dir, "lock");
        t.env.s.closeFile(lock_file);

        const s = try resumeRoot(&t, id);
        try closeAndDestroy(s);
        var page = try session_mod.readPage(&t.env, gpa, id, .start, .forward, 20);
        defer page.deinit();
        try testing.expectEqual(@as(usize, 9), page.entries.len);
        for (page.entries) |entry| {
            try testing.expect(entry.kind != null);
            try testing.expect(entry.body != null);
        }
    }

    test "syncWritten makes every line written so far durable, and a held session has nothing to sync" {
        var t: TestEnv = undefined;
        t.init(.{});
        defer t.deinit();
        const s = try newRoot(&t);
        _ = try s.append(&.{.{ .input_accepted = .{ .id = 1, .text = "held" } }});
        try s.syncWritten();
        _ = try s.append(&.{ .turn_started, item, .turn_committed });
        // A prompt and its turn's start: written, not synced, until the
        // request that carries them is about to leave.
        _ = try s.append(&.{.{ .input_accepted = .{ .id = 2, .text = "next prompt" } }});
        const started = try s.append(&.{ .turn_started, item });
        s.sync_mutex.lockUncancelable(io);
        const before = s.synced_seq;
        s.sync_mutex.unlock(io);
        try testing.expect(before < started);
        try s.syncWritten();
        s.sync_mutex.lockUncancelable(io);
        const after = s.synced_seq;
        s.sync_mutex.unlock(io);
        try testing.expect(after >= started);
        // A closed session has no log to sync, and says so.
        try s.close();
        try testing.expectError(error.SessionClosed, s.syncWritten());
        s.destroy();
    }

    test "syncWritten does not sync lines already synced, and a failed session reports its fault without a sync (D40)" {
        if (!hooks) return error.SkipZigTest;
        var t: TestEnv = undefined;
        t.init(.{});
        defer t.deinit();

        const s = try newRoot(&t);
        _ = try s.append(&.{ .turn_started, item });
        try s.syncWritten();
        // Nothing new since: no sync runs, so an armed sync failure stays armed.
        t.fault.fail_next_sync = true;
        try s.syncWritten();
        try testing.expect(t.fault.fail_next_sync);
        // A line written since: its sync fails, and the session keeps the cause.
        _ = try s.append(&.{item});
        t.fault.fail_error = error.ReadOnly;
        try testing.expectError(error.ReadOnlyFileSystem, s.syncWritten());
        // The failed sync's bytes stay unknown, so the next call reports that
        // cause and does not sync them again.
        t.fault.fail_next_sync = true;
        try testing.expectError(error.ReadOnlyFileSystem, s.syncWritten());
        try testing.expect(t.fault.fail_next_sync);
        t.fault.fail_next_sync = false;
        try testing.expect(!(try s.closeReport()));
        s.destroy();
        try testing.expectEqual(@as(usize, 1), t.fault.closed_unsynced);
        t.fault.closed_unsynced = 0;

        // A failed write fails the session: its fault comes back, with no sync.
        const f = try newRoot(&t);
        _ = try f.append(&.{ .turn_started, item });
        t.fault.fail_error = error.NoSpace;
        t.fault.next_write = .{ .keep = 0, .then = .fail };
        try testing.expectError(error.NoSpaceLeft, f.append(&.{item}));
        try testing.expect(f.phase == .failed);
        t.fault.fail_next_sync = true;
        try testing.expectError(error.NoSpaceLeft, f.syncWritten());
        try testing.expect(t.fault.fail_next_sync);
        t.fault.fail_next_sync = false;
        try closeAndDestroy(f);
    }

    test "input records are held before turn 1, published on turn 1, and do not sync" {
        try testing.expect(!session_mod.needsSync(&.{.{ .input_accepted = .{ .id = 1, .text = "hi" } }}));
        try testing.expect(!session_mod.needsSync(&.{.{ .input_delivered = .{ .id = 1 } }}));
        try testing.expect(!session_mod.needsSync(&.{.{ .input_withdrawn = .{ .id = 2 } }}));

        var t: TestEnv = undefined;
        t.init(.{});
        defer t.deinit();
        const s = try newRoot(&t);
        _ = try s.append(&.{
            .{ .input_accepted = .{ .id = 1, .text = "before turn 1" } },
            .{ .input_withdrawn = .{ .id = 1 } },
            .{ .input_accepted = .{ .id = 2, .text = "for turn 1" } },
        });
        try testing.expectError(error.InvalidTransition, s.append(&.{item}));
        _ = try s.append(&.{ .turn_started, item, .{ .input_delivered = .{ .id = 2 } }, .turn_committed });

        const accepted_seq = try s.append(&.{.{ .input_accepted = .{ .id = 3, .text = "after turn 1" } }});
        const delivered_seq = try s.append(&.{.{ .input_delivered = .{ .id = 3 } }});
        const withdrawn_seq = try s.append(&.{.{ .input_withdrawn = .{ .id = 4 } }});
        s.sync_mutex.lockUncancelable(io);
        const synced = s.synced_seq;
        s.sync_mutex.unlock(io);
        try testing.expect(synced < accepted_seq);
        try testing.expect(synced < delivered_seq);
        try testing.expect(synced < withdrawn_seq);

        const id = try gpa.dupe(u8, s.id());
        defer gpa.free(id);
        try closeAndDestroy(s);
        try expectKinds(&t, id, &.{
            .session_created,
            .input_accepted,
            .input_withdrawn,
            .input_accepted,
            .turn_started,
            .item,
            .input_delivered,
            .turn_committed,
            .input_accepted,
            .input_delivered,
            .input_withdrawn,
            .closed,
        });
    }
};

test {
    _ = session_tests;
}

test "snapshot weight caps .item lines at every / 4 and keeps non-.item uncapped across resume, publish, import, fork and small thresholds" {
    const testing = std.testing;
    const gpa = testing.allocator;
    const H = struct {
        fn paddedItem(buf: []u8, payload_len: usize) fold.Event {
            const prefix = "{\"t\":\"";
            const suffix = "\"}";
            @memcpy(buf[0..prefix.len], prefix);
            @memset(buf[prefix.len..][0..payload_len], 'x');
            @memcpy(buf[prefix.len + payload_len ..][0..suffix.len], suffix);
            return .{ .item = .{ .type = "assistant", .data = buf[0 .. prefix.len + payload_len + suffix.len] } };
        }

        fn paddedTitle(buf: []u8, payload_len: usize) fold.Event {
            buf[0] = '"';
            @memset(buf[1..][0..payload_len], 't');
            buf[1 + payload_len] = '"';
            return .{ .set = .{ .key = .title, .value = buf[0 .. payload_len + 2] } };
        }

        fn advance(t: *session_tests.TestEnv, id: []const u8, from: u64, every: u64, ref: *u64) !struct { end: u64, snapshots: usize } {
            const dir = try t.env.s.openDir(t.env.root, id);
            defer t.env.s.closeDir(dir);
            const file = try t.env.s.openFile(dir, "log.jsonl", .read_only);
            defer t.env.s.closeFile(file);
            const end = try t.env.s.length(file);
            if (end == from) return .{ .end = end, .snapshots = 0 };
            const bytes = try gpa.alloc(u8, @intCast(end - from));
            defer gpa.free(bytes);
            try testing.expectEqual(bytes.len, try t.env.s.readAt(file, bytes, from));
            var snapshots: usize = 0;
            var at: usize = 0;
            while (std.mem.findScalarPos(u8, bytes, at, '\n')) |nl| : (at = nl + 1) {
                const line = bytes[at .. nl + 1];
                const header = try log_mod.checkLine(line);
                if (header.kind == .snapshot) {
                    try testing.expect(ref.* >= every);
                    ref.* = 0;
                    snapshots += 1;
                } else {
                    const len: u64 = @intCast(line.len);
                    ref.* +|= if (header.kind == .item) @min(len, @max(1, every / 4)) else len;
                }
            }
            return .{ .end = end, .snapshots = snapshots };
        }
    };

    var big_buf: [8192 + 16]u8 = undefined;
    const big_item = H.paddedItem(&big_buf, 8192);
    var set_buf: [4096 + 4]u8 = undefined;
    const every: u64 = 4096;

    // 1. Single oversized .item is capped at every / 4: 0 snapshots after 1..3, 1 after 4th.
    {
        var t: session_tests.TestEnv = undefined;
        t.init(.{ .snapshot_every_bytes = every });
        defer t.deinit();
        const s = try session_tests.newRoot(&t);
        _ = try s.append(&.{.turn_started});
        const id = try gpa.dupe(u8, s.id());
        defer gpa.free(id);
        var ref: u64 = 0;
        var total_snaps: usize = 0;
        var pos = (try H.advance(&t, id, 0, every, &ref)).end;
        for ([_]usize{ 0, 0, 0, 1 }) |want| {
            _ = try s.append(&.{big_item});
            const step = try H.advance(&t, id, pos, every, &ref);
            pos = step.end;
            total_snaps += step.snapshots;
            try testing.expectEqual(want, total_snaps);
            try testing.expectEqual(ref, s.snapshot_bytes);
        }
        try session_tests.closeAndDestroy(s);
    }

    // 2. Non-.item (.set) is uncapped: single 4 KiB title triggers snapshot immediately.
    {
        var t: session_tests.TestEnv = undefined;
        t.init(.{ .snapshot_every_bytes = every });
        defer t.deinit();
        const s = try session_tests.newRoot(&t);
        _ = try s.append(&.{ .turn_started, H.paddedTitle(&set_buf, 4096) });
        const id = try gpa.dupe(u8, s.id());
        defer gpa.free(id);
        var ref: u64 = 0;
        const step = try H.advance(&t, id, 0, every, &ref);
        try testing.expectEqual(@as(usize, 1), step.snapshots);
        try testing.expectEqual(@as(u64, 0), s.snapshot_bytes);
        try session_tests.closeAndDestroy(s);
    }

    // 3. openResume accumulates tail across reopen: 2 items before close, 2 more after.
    {
        var t: session_tests.TestEnv = undefined;
        t.init(.{ .snapshot_every_bytes = every });
        defer t.deinit();
        const s = try session_tests.newRoot(&t);
        _ = try s.append(&.{.turn_started});
        _ = try s.append(&.{big_item});
        _ = try s.append(&.{big_item});
        const id = try gpa.dupe(u8, s.id());
        defer gpa.free(id);
        try session_tests.closeAndDestroy(s);

        const r = try session_tests.resumeRoot(&t, id);
        var ref: u64 = 0;
        var total_snaps: usize = 0;
        const initial = try H.advance(&t, id, 0, every, &ref);
        var pos = initial.end;
        total_snaps += initial.snapshots;
        try testing.expectEqual(@as(usize, 0), total_snaps);
        try testing.expectEqual(ref, r.snapshot_bytes);
        _ = try r.append(&.{.turn_started});
        for ([_]usize{ 0, 1 }) |want| {
            _ = try r.append(&.{big_item});
            const step = try H.advance(&t, id, pos, every, &ref);
            pos = step.end;
            total_snaps += step.snapshots;
            try testing.expectEqual(want, total_snaps);
            try testing.expectEqual(ref, r.snapshot_bytes);
        }
        try session_tests.closeAndDestroy(r);
    }

    // 4. publish with held lines counts line 1 and all held lines before resetting held_lines.
    for ([_]struct { items: usize, want_snaps: usize }{ .{ .items = 1, .want_snaps = 0 }, .{ .items = 2, .want_snaps = 1 } }) |case| {
        var t: session_tests.TestEnv = undefined;
        t.init(.{ .snapshot_every_bytes = every });
        defer t.deinit();
        const s = try session_tests.newRoot(&t);
        _ = try s.append(&.{H.paddedTitle(&set_buf, 2000)});
        if (case.items == 1) {
            _ = try s.append(&.{ .turn_started, big_item });
        } else {
            _ = try s.append(&.{ .turn_started, big_item, big_item });
        }
        const id = try gpa.dupe(u8, s.id());
        defer gpa.free(id);
        var ref: u64 = 0;
        const step = try H.advance(&t, id, 0, every, &ref);
        try testing.expectEqual(case.want_snaps, step.snapshots);
        try testing.expectEqual(ref, s.snapshot_bytes);
        try session_tests.closeAndDestroy(s);
    }

    // 5. publishImport retry after failed checkBlobRefsIn does not double-count line 1.
    {
        var t: session_tests.TestEnv = undefined;
        t.init(.{ .snapshot_every_bytes = every });
        defer t.deinit();
        const s = try openNew(&t.env, .{ .workspace = "/w", .host = .app, .import = true });
        _ = try s.putBlob("present");
        const missing = schema.blobHash("missing");
        const refs = [_][]const u8{&missing};
        const bad_item: fold.Event = .{ .item = .{ .type = "tool_result", .data = "{}", .blobs = &refs } };
        try testing.expectError(error.InvalidTransition, s.append(&.{ .turn_started, bad_item }));
        const line1_bytes = s.snapshot_bytes;
        try testing.expectEqual(@as(u64, @intCast(s.bounds.items[0])), line1_bytes);
        try testing.expectError(error.InvalidTransition, s.append(&.{ .turn_started, bad_item }));
        try testing.expectEqual(line1_bytes, s.snapshot_bytes);
        _ = try s.append(&.{ .turn_started, big_item, big_item, big_item, .turn_committed });
        try s.publishImport();
        const id = try gpa.dupe(u8, s.id());
        defer gpa.free(id);
        var ref: u64 = 0;
        const step0 = try H.advance(&t, id, 0, every, &ref);
        try testing.expectEqual(@as(usize, 0), step0.snapshots);
        try testing.expectEqual(ref, s.snapshot_bytes);
        _ = try s.append(&.{ .turn_started, big_item, .turn_committed });
        const step1 = try H.advance(&t, id, step0.end, every, &ref);
        try testing.expectEqual(@as(usize, 1), step1.snapshots);
        try testing.expectEqual(ref, s.snapshot_bytes);
        try session_tests.closeAndDestroy(s);
    }

    // 6. openFork / copyFolded accumulates capped weights and resets on copied snapshots.
    {
        var t: session_tests.TestEnv = undefined;
        t.init(.{ .snapshot_every_bytes = every });
        defer t.deinit();
        const src = try session_tests.newRoot(&t);
        _ = try src.append(&.{ .turn_started, big_item, big_item, .turn_committed });
        _ = try src.append(&.{ .turn_started, big_item, big_item, .turn_committed });
        _ = try src.append(&.{ .turn_started, big_item, .turn_committed });
        const src_id = try gpa.dupe(u8, src.id());
        defer gpa.free(src_id);
        try session_tests.closeAndDestroy(src);

        for ([_]u64{ 1, 3 }) |fork_turn| {
            const f = try openFork(&t.env, .{ .source = src_id, .at = .{ .turn = fork_turn }, .workspace = "/w", .host = .app });
            const fid = try gpa.dupe(u8, f.id());
            defer gpa.free(fid);
            var ref: u64 = 0;
            _ = try H.advance(&t, fid, 0, every, &ref);
            try testing.expectEqual(ref, f.snapshot_bytes);
            try session_tests.closeAndDestroy(f);
        }
    }

    // 7. Small snapshot_every_bytes in {0, 1, 2, 3} never stall and keep 0/1 firing every write.
    for ([_]struct { every: u64, items_to_fire: usize }{
        .{ .every = 0, .items_to_fire = 1 },
        .{ .every = 1, .items_to_fire = 1 },
        .{ .every = 2, .items_to_fire = 2 },
        .{ .every = 3, .items_to_fire = 3 },
    }) |case| {
        var t: session_tests.TestEnv = undefined;
        t.init(.{ .snapshot_every_bytes = case.every });
        defer t.deinit();
        const s = try session_tests.newRoot(&t);
        _ = try s.append(&.{.turn_started});
        const id = try gpa.dupe(u8, s.id());
        defer gpa.free(id);
        var ref: u64 = 0;
        const start = try H.advance(&t, id, 0, case.every, &ref);
        try testing.expectEqual(@as(usize, 1), start.snapshots);
        var pos = start.end;
        for (1..case.items_to_fire + 1) |n| {
            _ = try s.append(&.{session_tests.item});
            const step = try H.advance(&t, id, pos, case.every, &ref);
            pos = step.end;
            try testing.expectEqual(@as(usize, if (n == case.items_to_fire) 1 else 0), step.snapshots);
        }
        try session_tests.closeAndDestroy(s);
    }

    // 8. Saturating addition and unknown kind weight (null -> full line_len).
    try testing.expectEqual(@as(u64, 5000), snapshotWeight(4096, null, 5000));
    try testing.expectEqual(@as(u64, 1024), snapshotWeight(4096, .item, 5000));
    try testing.expectEqual(@as(u64, 1), snapshotWeight(0, .item, 5000));
    {
        var t: session_tests.TestEnv = undefined;
        t.init(.{ .snapshot_every_bytes = std.math.maxInt(u64) });
        defer t.deinit();
        const s = try session_tests.newRoot(&t);
        defer {
            s.phase = .closed;
            s.destroy();
        }
        s.snapshot_bytes = std.math.maxInt(u64) - 5;
        s.addSnapshotBytes(.set, 100);
        try testing.expectEqual(std.math.maxInt(u64), s.snapshot_bytes);
    }
}

test "snapshot weight matches pure reference across fixed-seed randomized append sequences" {
    const testing = std.testing;
    const gpa = testing.allocator;
    const H = struct {
        fn advance(t: *session_tests.TestEnv, id: []const u8, from: u64, every: u64, ref: *u64) !u64 {
            const dir = try t.env.s.openDir(t.env.root, id);
            defer t.env.s.closeDir(dir);
            const file = try t.env.s.openFile(dir, "log.jsonl", .read_only);
            defer t.env.s.closeFile(file);
            const end = try t.env.s.length(file);
            if (end == from) return end;
            const bytes = try gpa.alloc(u8, @intCast(end - from));
            defer gpa.free(bytes);
            try testing.expectEqual(bytes.len, try t.env.s.readAt(file, bytes, from));
            var at: usize = 0;
            while (std.mem.findScalarPos(u8, bytes, at, '\n')) |nl| : (at = nl + 1) {
                const line = bytes[at .. nl + 1];
                const header = try log_mod.checkLine(line);
                if (header.kind == .snapshot) {
                    try testing.expect(ref.* >= every);
                    ref.* = 0;
                } else {
                    const len: u64 = @intCast(line.len);
                    ref.* +|= if (header.kind == .item) @min(len, @max(1, every / 4)) else len;
                }
            }
            return end;
        }
    };

    const buf = try gpa.alloc(u8, (128 << 10) + 16);
    defer gpa.free(buf);
    const seeds = [_]u64{ 0x1111_2222, 0x3333_4444, 0x5555_6666, 0x7777_8888 };
    const thresholds = [_]u64{ 0, 1, 2, 3, 256, 2048, 65536 };

    for (seeds) |seed| {
        var prng = std.Random.DefaultPrng.init(seed);
        const random = prng.random();
        for (thresholds) |every| {
            var t: session_tests.TestEnv = undefined;
            t.init(.{ .snapshot_every_bytes = every });
            defer t.deinit();
            var s = try session_tests.newRoot(&t);
            _ = try s.append(&.{.turn_started});
            const id = try gpa.dupe(u8, s.id());
            defer gpa.free(id);
            var ref: u64 = 0;
            var pos = try H.advance(&t, id, 0, every, &ref);
            try testing.expectEqual(ref, s.snapshot_bytes);

            for (0..32) |_| {
                const size: usize = switch (random.uintLessThan(u8, 4)) {
                    0 => 0,
                    1 => random.uintAtMost(usize, 64),
                    2 => random.uintAtMost(usize, 4096),
                    else => random.uintAtMost(usize, 128 << 10),
                };
                const ev: fold.Event = if (random.boolean()) blk: {
                    @memcpy(buf[0..6], "{\"t\":\"");
                    @memset(buf[6..][0..size], 'x');
                    @memcpy(buf[6 + size ..][0..2], "\"}");
                    break :blk .{ .item = .{ .type = "assistant", .data = buf[0 .. size + 8] } };
                } else blk: {
                    buf[0] = '"';
                    @memset(buf[1..][0..size], 't');
                    buf[1 + size] = '"';
                    break :blk .{ .set = .{ .key = .title, .value = buf[0 .. size + 2] } };
                };
                _ = try s.append(&.{ev});
                pos = try H.advance(&t, id, pos, every, &ref);
                try testing.expectEqual(ref, s.snapshot_bytes);
                if (every > 0) try testing.expect(s.snapshot_bytes < every);

                if (random.uintLessThan(u8, 12) == 0) {
                    try session_tests.closeAndDestroy(s);
                    s = try session_tests.resumeRoot(&t, id);
                    pos = try H.advance(&t, id, pos, every, &ref);
                    try testing.expectEqual(ref, s.snapshot_bytes);
                    _ = try s.append(&.{.turn_started});
                    pos = try H.advance(&t, id, pos, every, &ref);
                    try testing.expectEqual(ref, s.snapshot_bytes);
                }
            }
            try session_tests.closeAndDestroy(s);
        }
    }
}

const session_model_tests = struct {
    //! L2 against its four specs: every scenario here writes a trace that
    //! `zig build traces` checks with TLC, and every spec also gets one planted
    //! bug whose trace must be rejected.
    //!
    //! Each tracer is an Observer: the Session notifies what it just did, and
    //! the tracer names the spec action, reads the disk fields straight from the
    //! files (never through the session), and writes one trace line.

    const session_mod = @import("session.zig");
    const Fault = @import("storage_fault.zig").Fault;

    const testing = std.testing;
    const gpa = testing.allocator;
    const io = testing.io;
    const Io = std.Io;

    // ---------------------------------------------------------------------------
    // Disk helpers (direct reads, no fault layer, no session)

    fn readLog(root: Io.Dir, id: []const u8) !?[]u8 {
        var path: [300]u8 = undefined;
        const visible = try std.mem.print(&path, "{s}/log.jsonl", .{id});
        if (root.readFileAlloc(io, visible, gpa, .limited(8 << 20))) |bytes| return bytes else |_| {}
        const staged = try std.mem.print(&path, ".tmp/{s}/log.jsonl", .{id});
        if (root.readFileAlloc(io, staged, gpa, .limited(8 << 20))) |bytes| return bytes else |_| {}
        return null;
    }

    /// Every complete line's header and body, parsed from the file bytes.
    const DiskLine = struct { seq: u64, kind: ?schema.Kind, body: ?schema.Body };

    fn diskLines(arena: std.mem.Allocator, bytes: []const u8) ![]DiskLine {
        var out: std.ArrayList(DiskLine) = .empty;
        var at: usize = 0;
        while (std.mem.findScalarPos(u8, bytes, at, '\n')) |nl| : (at = nl + 1) {
            const line = bytes[at .. nl + 1];
            const header = log_mod.checkLine(line) catch {
                try out.append(arena, .{ .seq = 0, .kind = null, .body = null });
                continue;
            };
            const body: ?schema.Body = if (header.kind) |k|
                schema.parseBody(arena, k, log_mod.lineBody(line, header)) catch null
            else
                null;
            try out.append(arena, .{ .seq = header.seq, .kind = header.kind, .body = body });
        }
        return out.items;
    }

    fn exists(root: Io.Dir, path: []const u8) bool {
        _ = root.statFile(io, path, .{ .follow_symlinks = false }) catch return false;
        return true;
    }

    fn testEnv(tmp: *testing.TmpDir, fault: *Fault, options: session_mod.Options) session_mod.Env {
        return .{
            .gpa = gpa,
            .s = .{ .io = io, .fault = fault },
            .root = .{ .handle = tmp.dir },
            .options = options,
        };
    }

    // ---------------------------------------------------------------------------
    // TurnLifecycle

    fn runTurnTrace(case: []const u8, planted: trace.Planted) !void {
        var tmp = testing.tmpDir(.{ .iterate = true });
        defer tmp.cleanup();
        var fault = Fault.init(gpa, io, 1);
        defer fault.deinit();
        var tracer: trace.TurnTraces = .{ .gpa = gpa, .io = io, .root = tmp.dir, .dir = trace.default_dir, .case = case };
        defer tracer.deinit();
        var env = testEnv(&tmp, &fault, .{});
        env.observer = tracer.observer();
        env.planted = planted;
        const item: fold.Event = .{ .item = .{ .type = "assistant", .data = "{}" } };

        const s = try session_mod.openNew(&env, .{ .workspace = "/w", .host = .app });
        _ = try s.append(&.{.{ .set = .{ .key = .title, .value = "\"t\"" } }});
        _ = try s.append(&.{ .turn_started, item, item });
        try testing.expectError(error.InvalidTransition, s.append(&.{.turn_started}));
        _ = try s.append(&.{ .{ .compacted = "{}" }, .turn_committed });
        if (planted == .accept_item_outside_turn) _ = try s.append(&.{item});
        _ = try s.append(&.{ .turn_started, item });
        const id = try gpa.dupe(u8, s.id());
        defer gpa.free(id);
        s.abandon();
        tracer.crash(id);

        const r = try session_mod.openResume(&env, .{ .id = id, .workspace = "/moved", .host = .app });
        _ = try r.append(&.{ .turn_started, item });
        try r.close();
        r.destroy();

        const again = try session_mod.openResume(&env, .{ .id = id, .workspace = "/moved", .host = .ask });
        _ = try again.append(&.{ .{ .set = .{ .key = .prefs, .value = "{}" } }, .turn_started, .{ .turn_interrupted = .cancel } });
        try again.close();
        again.destroy();
        try testing.expectEqual(@as(usize, 1), tracer.traced().len);
        try tracer.finish();
    }

    test "TurnLifecycle trace: turns, a refusal, a crash, reopen, close" {
        try runTurnTrace("turns-crash-reopen-close", .none);
    }

    test "TurnLifecycle trace: planted bug, an item outside a turn" {
        try runTurnTrace("planted-accept_item_outside_turn", .accept_item_outside_turn);
    }

    // ---------------------------------------------------------------------------
    // Lifecycle

    const LifecycleTracer = struct {
        trace: trace.Trace,
        root: Io.Dir,
        fault: *Fault,
        ids: [2]?[]u8 = .{ null, null },
        step: [2][]const u8 = .{ "idle", "idle" },
        acked: [2]bool = .{ false, false },

        const labels = [2][]const u8{ "s1", "s2" };

        fn observer(t: *LifecycleTracer) session_mod.Observer {
            return .{ .context = t, .notify = notify };
        }

        fn deinit(t: *LifecycleTracer) void {
            for (t.ids) |maybe| if (maybe) |id| gpa.free(id);
        }

        fn slot(t: *LifecycleTracer, id: []const u8) usize {
            for (t.ids, 0..) |maybe, i| {
                if (maybe) |known| if (std.mem.eql(u8, known, id)) return i;
            }
            for (&t.ids, 0..) |*maybe, i| if (maybe.* == null) {
                maybe.* = gpa.dupe(u8, id) catch @panic("oom");
                return i;
            };
            @panic("more than two traced sessions");
        }

        fn notify(context: *anyopaque, session: *Session, what: session_mod.Observed) void {
            const t: *LifecycleTracer = @ptrCast(@alignCast(context));
            const i = t.slot(session.id());
            const move: ?struct { []const u8, []const u8 } = switch (what) {
                .opened_new => .{ "mem", "OpenNew" },
                .made_tmp => .{ "tmpdir", "MkTmp" },
                .wrote_line => |w| if (w.seq == 1) .{ "written", "WriteLine1" } else null,
                .publish_synced => .{ "synced", "FsyncLog" },
                .renamed => .{ "renamed", "Rename" },
                .published => .{ "done", "FsyncDirAndAck" },
                else => null,
            };
            const m = move orelse return;
            t.step[i] = m[0];
            if (std.mem.eql(u8, m[0], "done")) t.acked[i] = true;
            t.emit(m[1], labels[i]);
        }

        /// fx dies: every unfinished publish stops for good.
        fn crashed(t: *LifecycleTracer, event: []const u8) void {
            for (&t.step) |*step| {
                if (!std.mem.eql(u8, step.*, "idle") and !std.mem.eql(u8, step.*, "done")) step.* = "dead";
            }
            t.emit(event, null);
        }

        fn sweep(t: *LifecycleTracer, s: storage.Storage, i: usize) !void {
            const tmp = try s.openDir(.{ .handle = t.root }, ".tmp");
            defer s.closeDir(tmp);
            try s.deleteTree(tmp, t.ids[i].?);
            t.emit("Sweep", labels[i]);
        }

        fn where(t: *LifecycleTracer, i: usize) []const u8 {
            const id = t.ids[i] orelse return "none";
            var path: [300]u8 = undefined;
            if (exists(t.root, id)) return "visible";
            if (exists(t.root, std.mem.print(&path, ".tmp/{s}", .{id}) catch return "none")) return "tmp";
            return "none";
        }

        fn line1(t: *LifecycleTracer, i: usize) []const u8 {
            const id = t.ids[i] orelse return "none";
            const folder = t.where(i);
            if (std.mem.eql(u8, folder, "none")) return "none";
            var path: [300]u8 = undefined;
            const dir_path = if (std.mem.eql(u8, folder, "visible")) id else std.mem.print(&path, ".tmp/{s}", .{id}) catch return "none";
            var dir = t.root.openDir(io, dir_path, .{}) catch return "none";
            defer dir.close(io);
            const bytes = dir.readFileAlloc(io, "log.jsonl", gpa, .limited(1 << 20)) catch return "none";
            defer gpa.free(bytes);
            const nl = std.mem.findScalar(u8, bytes, '\n') orelse return "none";
            return if (t.fault.isDurable(.{ .handle = dir }, "log.jsonl", nl + 1)) "durable" else "cached";
        }

        fn emit(t: *LifecycleTracer, event: []const u8, s: ?[]const u8) void {
            const Per = struct { s1: []const u8, s2: []const u8 };
            const PerBool = struct { s1: bool, s2: bool };
            const step: Per = .{ .s1 = t.step[0], .s2 = t.step[1] };
            const where_: Per = .{ .s1 = t.where(0), .s2 = t.where(1) };
            const line1_: Per = .{ .s1 = t.line1(0), .s2 = t.line1(1) };
            const acked: PerBool = .{ .s1 = t.acked[0], .s2 = t.acked[1] };
            if (s) |label| {
                t.trace.write(.{ .event = event, .s = label, .step = step, .where = where_, .line1 = line1_, .acked = acked });
            } else {
                t.trace.write(.{ .event = event, .step = step, .where = where_, .line1 = line1_, .acked = acked });
            }
        }
    };

    /// Kills the process when the Session reaches `at`.
    const KillAt = struct {
        inner: session_mod.Observer,
        fault: *Fault,
        at: std.meta.Tag(session_mod.Observed),
        fired: bool = false,

        fn observer(k: *KillAt) session_mod.Observer {
            return .{ .context = k, .notify = notify };
        }

        fn notify(context: *anyopaque, session: *Session, what: session_mod.Observed) void {
            const k: *KillAt = @ptrCast(@alignCast(context));
            k.inner.notify(k.inner.context, session, what);
            if (!k.fired and what == k.at) {
                k.fired = true;
                k.fault.kill();
            }
        }
    };

    fn runLifecycleTrace(case: []const u8, planted: trace.Planted, power_loss: bool) !void {
        var tmp = testing.tmpDir(.{ .iterate = true });
        defer tmp.cleanup();
        var fault = Fault.init(gpa, io, 5);
        defer fault.deinit();
        var tracer: LifecycleTracer = .{ .trace = try trace.Trace.create(gpa, io, "Lifecycle", case), .root = tmp.dir, .fault = &fault };
        defer tracer.deinit();
        var killer: KillAt = .{ .inner = tracer.observer(), .fault = &fault, .at = .renamed };
        var env = testEnv(&tmp, &fault, .{});
        env.observer = killer.observer();
        env.planted = planted;

        // s1: dies right after its rename, before the root folder is synced.
        const s1 = try session_mod.openNew(&env, .{ .workspace = "/w", .host = .app });
        _ = try s1.append(&.{.{ .set = .{ .key = .title, .value = "\"one\"" } }});
        try testing.expectError(error.Io, s1.append(&.{.turn_started}));
        s1.abandon();
        if (power_loss) {
            _ = fault.powerLoss();
            tracer.crashed("PowerLoss");
            fault.reboot();
        } else {
            tracer.crashed("ProcessCrash");
            fault.restart();
        }
        if (std.mem.eql(u8, tracer.where(0), "tmp")) try tracer.sweep(env.s, 0);

        // s2: a complete first turn after the restart.
        killer.fired = true;
        const s2 = try session_mod.openNew(&env, .{ .workspace = "/w", .host = .app });
        _ = try s2.append(&.{ .turn_started, .turn_committed });
        try s2.close();
        s2.destroy();
        try tracer.trace.finish();
    }

    test "Lifecycle trace: a crash mid-publish, a sweep, then a full publish" {
        try runLifecycleTrace("crash-after-rename", .none, false);
    }

    test "Lifecycle trace: a power loss mid-publish" {
        try runLifecycleTrace("power-loss-after-rename", .none, true);
    }

    test "Lifecycle trace: planted bug, rename before the log sync" {
        try runLifecycleTrace("planted-rename_before_fsync", .rename_before_fsync, false);
    }

    // ---------------------------------------------------------------------------
    // ResumeSnapshot

    const SnapTracer = struct {
        trace: trace.Trace,
        root: Io.Dir,

        fn observer(t: *SnapTracer) session_mod.Observer {
            return .{ .context = t, .notify = notify };
        }

        fn notify(context: *anyopaque, session: *Session, what: session_mod.Observed) void {
            const t: *SnapTracer = @ptrCast(@alignCast(context));
            const w = switch (what) {
                .wrote_line => |w| w,
                else => return,
            };
            const event: []const u8 = switch (w.kind) {
                .set => "Set",
                .turn_started => "Start",
                .turn_committed => "Commit",
                .snapshot => "Snapshot",
                .input_accepted => "Accept",
                .input_delivered, .input_withdrawn => "Settle",
                else => return,
            };
            t.emit(session.id(), event, w.seq);
        }

        /// A TLA+ set, as `to_tla.py` reads it.
        const Ids = struct { @"$set": []const u64 };
        const St = struct { pref: []const u8, turns: u64, open: bool, inputs: Ids, known: bool };
        const TestEntry = struct { k: []const u8, v: std.json.Value, st: St };
        const empty: St = .{ .pref = "none", .turns = 0, .open = false, .inputs = .{ .@"$set" = &.{} }, .known = true };
        const none: std.json.Value = .{ .string = "none" };

        /// The disk view holds the lines up to `upto_seq` (one batch, one write).
        fn emit(t: *SnapTracer, id: []const u8, event: []const u8, upto_seq: u64) void {
            var arena_state = std.heap.ArenaAllocator.init(gpa);
            defer arena_state.deinit();
            const arena = arena_state.allocator();
            const bytes = (readLog(t.root, id) catch null) orelse return;
            defer gpa.free(bytes);
            const lines = diskLines(arena, bytes) catch return;
            var entries: std.ArrayList(TestEntry) = .empty;
            for (lines) |line| {
                if (line.seq > upto_seq) break;
                const body = line.body orelse continue;
                const entry: TestEntry = switch (body) {
                    .set => |s| .{ .k = "set", .v = .{ .string = unquote(s.value) }, .st = empty },
                    .turn_started => .{ .k = "start", .v = none, .st = empty },
                    .turn_committed => .{ .k = "commit", .v = none, .st = empty },
                    .input_accepted => |a| .{ .k = "accept", .v = .{ .integer = @intCast(a.id) }, .st = empty },
                    .input_delivered, .input_withdrawn => |r| .{ .k = "settle", .v = .{ .integer = @intCast(r.id) }, .st = empty },
                    .snapshot => |snap| blk: {
                        var state = (fold.decodeSnapshotState(gpa, arena, snap.state) catch return).state;
                        defer state.deinit(gpa);
                        const pref = if (state.prefs) |p| arena.dupe(u8, unquote(p)) catch return else "none";
                        const ids = arena.alloc(u64, state.open_inputs.items.len) catch return;
                        for (state.open_inputs.items, ids) |input, *slot| slot.* = input.id;
                        break :blk .{ .k = "snap", .v = none, .st = .{
                            .pref = pref,
                            .turns = state.committed,
                            .open = state.open_turn != null,
                            .inputs = .{ .@"$set" = ids },
                            .known = state.inputs_known,
                        } };
                    },
                    else => continue,
                };
                entries.append(arena, entry) catch return;
            }
            const last = entries.items[entries.items.len - 1];
            if (std.mem.eql(u8, event, "Set") or std.mem.eql(u8, event, "Accept") or std.mem.eql(u8, event, "Settle")) {
                t.trace.write(.{ .event = event, .v = last.v, .log = entries.items });
            } else {
                t.trace.write(.{ .event = event, .log = entries.items });
            }
        }

        fn unquote(raw: []const u8) []const u8 {
            return if (raw.len >= 2 and raw[0] == '"') raw[1 .. raw.len - 1] else raw;
        }
    };

    fn runSnapshotTrace(case: []const u8, planted: trace.Planted) !void {
        var tmp = testing.tmpDir(.{ .iterate = true });
        defer tmp.cleanup();
        var fault = Fault.init(gpa, io, 1);
        defer fault.deinit();
        var tracer: SnapTracer = .{ .trace = try trace.Trace.create(gpa, io, "ResumeSnapshot", case), .root = tmp.dir };
        // A snapshot after every batch.
        var env = testEnv(&tmp, &fault, .{ .snapshot_every_bytes = 1 });
        env.observer = tracer.observer();
        env.planted = planted;
        const v1: fold.Event = .{ .set = .{ .key = .prefs, .value = "\"v1\"" } };
        const v2: fold.Event = .{ .set = .{ .key = .prefs, .value = "\"v2\"" } };

        const s = try session_mod.openNew(&env, .{ .workspace = "/w", .host = .app });
        _ = try s.append(&.{ v1, .turn_started });
        _ = try s.append(&.{ v2, .{ .input_accepted = .{ .id = 1, .text = "next" } } });
        _ = try s.append(&.{ .turn_committed, .{ .input_accepted = .{ .id = 2, .text = "later" } } });
        _ = try s.append(&.{ .{ .input_delivered = .{ .id = 1 } }, .turn_started, v1 });
        _ = try s.append(&.{ .turn_committed, .turn_started });
        const id = try gpa.dupe(u8, s.id());
        defer gpa.free(id);
        s.abandon();
        // Resume must see exactly the state the log implies.
        env.observer = null;
        const r = try session_mod.openResume(&env, .{ .id = id, .workspace = "/w", .host = .app });
        var state = try r.stateCopy(gpa);
        defer state.deinit(gpa);
        try r.close();
        r.destroy();
        if (planted == .none) {
            try testing.expectEqualStrings("\"v1\"", state.prefs.?);
            try testing.expectEqual(@as(u64, 2), state.committed);
            try testing.expectEqual(@as(usize, 1), state.open_inputs.items.len);
            try testing.expectEqual(@as(u64, 2), state.open_inputs.items[0].id);
        }
        try tracer.trace.finish();
    }

    test "ResumeSnapshot trace: a snapshot after every batch" {
        try runSnapshotTrace("snapshot-every-batch", .none);
    }

    test "ResumeSnapshot trace: planted bug, snapshots drop prefs" {
        try runSnapshotTrace("planted-snapshot_drops_field", .snapshot_drops_field);
    }

    // ---------------------------------------------------------------------------
    // WriterLock

    threadlocal var thread_label: []const u8 = "t1";

    const LockTracer = struct {
        trace: trace.Trace,
        root: Io.Dir,
        id: []const u8,
        /// Lines on disk before the trace began.
        base: u64,
        mutex: Io.Mutex = .init,
        holder: []const u8 = "none",
        alive: [2]bool = .{ true, true },
        opened: [2]bool = .{ false, false },
        next_seq: [2]u64 = .{ 1, 1 },
        inside: [2][]const u8 = .{ "none", "none" },

        const labels = [2][]const u8{ "p1", "p2" };

        const Proc = struct {
            tracer: *LockTracer,
            p: usize,

            fn observer(proc: *Proc) session_mod.Observer {
                return .{ .context = proc, .notify = notify };
            }

            fn notify(context: *anyopaque, session: *Session, what: session_mod.Observed) void {
                const proc: *Proc = @ptrCast(@alignCast(context));
                const t = proc.tracer;
                t.mutex.lockUncancelable(io);
                defer t.mutex.unlock(io);
                switch (what) {
                    .mutex_acquired => {
                        t.inside[proc.p] = thread_label;
                        t.emitLocked("Acquire", proc.p, thread_label);
                    },
                    .mutex_releasing => {
                        t.inside[proc.p] = "none";
                        t.next_seq[proc.p] = t.relative(session.state.last_seq + 1);
                        t.emitLocked("WriteAndRelease", proc.p, thread_label);
                    },
                    else => {},
                }
            }
        };

        /// Seq relative to the trace start, with `closed` lines left out.
        fn relative(t: *LockTracer, seq: u64) u64 {
            const bytes = (readLog(t.root, t.id) catch null) orelse return 0;
            defer gpa.free(bytes);
            var arena_state = std.heap.ArenaAllocator.init(gpa);
            defer arena_state.deinit();
            const lines = diskLines(arena_state.allocator(), bytes) catch return 0;
            var skipped: u64 = 0;
            for (lines) |line| {
                if (line.seq > t.base and line.seq < seq and line.kind == .closed) skipped += 1;
            }
            return seq - t.base - skipped;
        }

        fn event(t: *LockTracer, name: []const u8, p: usize, session: ?*Session) void {
            t.mutex.lockUncancelable(io);
            defer t.mutex.unlock(io);
            if (std.mem.eql(u8, name, "Open")) {
                t.holder = labels[p];
                t.opened[p] = true;
                t.next_seq[p] = t.relative(session.?.state.last_seq + 1);
            } else if (std.mem.eql(u8, name, "Close")) {
                t.holder = "none";
                t.opened[p] = false;
            } else if (std.mem.eql(u8, name, "Crash")) {
                t.alive[p] = false;
                t.opened[p] = false;
                t.inside[p] = "none";
                if (std.mem.eql(u8, t.holder, labels[p])) t.holder = "none";
            } else if (std.mem.eql(u8, name, "Restart")) {
                t.alive[p] = true;
            }
            t.emitLocked(name, p, null);
        }

        fn emitLocked(t: *LockTracer, name: []const u8, p: usize, thread: ?[]const u8) void {
            var arena_state = std.heap.ArenaAllocator.init(gpa);
            defer arena_state.deinit();
            const arena = arena_state.allocator();
            const Line = struct { seq: u64, by: []const u8 };
            var file: std.ArrayList(Line) = .empty;
            if (readLog(t.root, t.id) catch null) |bytes| {
                defer gpa.free(bytes);
                const lines = diskLines(arena, bytes) catch return;
                var skipped: u64 = 0;
                for (lines) |line| {
                    if (line.seq <= t.base) continue;
                    if (line.kind == .closed) {
                        skipped += 1;
                        continue;
                    }
                    const by: []const u8 = if (line.body) |body| switch (body) {
                        .set => |s| byOf(arena, s.value),
                        else => "?",
                    } else "?";
                    file.append(arena, .{ .seq = line.seq - t.base - skipped, .by = by }) catch return;
                }
            }
            const Bools = struct { p1: bool, p2: bool };
            const Nums = struct { p1: u64, p2: u64 };
            const Names = struct { p1: []const u8, p2: []const u8 };
            const state = .{
                .holder = t.holder,
                .alive = Bools{ .p1 = t.alive[0], .p2 = t.alive[1] },
                .opened = Bools{ .p1 = t.opened[0], .p2 = t.opened[1] },
                .nextSeq = Nums{ .p1 = t.next_seq[0], .p2 = t.next_seq[1] },
                .mutex = Names{ .p1 = t.inside[0], .p2 = t.inside[1] },
            };
            if (thread) |label| {
                t.trace.write(.{ .event = name, .p = labels[p], .t = label, .holder = state.holder, .alive = state.alive, .opened = state.opened, .nextSeq = state.nextSeq, .mutex = state.mutex, .file = file.items });
            } else {
                t.trace.write(.{ .event = name, .p = labels[p], .holder = state.holder, .alive = state.alive, .opened = state.opened, .nextSeq = state.nextSeq, .mutex = state.mutex, .file = file.items });
            }
        }

        fn byOf(arena: std.mem.Allocator, value: []const u8) []const u8 {
            const Parsed = struct { by: []const u8 };
            const parsed = std.json.parseFromSliceLeaky(Parsed, arena, value, .{}) catch return "?";
            return parsed.by;
        }
    };

    const LockWorker = struct {
        session: *Session,
        label: []const u8,
        value: []const u8,
        count: usize,
        failed: bool = false,

        fn run(w: *LockWorker) void {
            thread_label = w.label;
            for (0..w.count) |_| {
                _ = w.session.append(&.{.{ .set = .{ .key = .prefs, .value = w.value } }}) catch {
                    w.failed = true;
                    return;
                };
            }
        }
    };

    fn writeFromTwoThreads(s: *Session, value: []const u8) !void {
        var workers = [_]LockWorker{
            .{ .session = s, .label = "t1", .value = value, .count = 3 },
            .{ .session = s, .label = "t2", .value = value, .count = 3 },
        };
        var threads: [2]std.Thread = undefined;
        // Both workers join once when this block ends, so a failing assertion
        // below cannot join one twice.
        {
            var started: usize = 0;
            defer for (threads[0..started]) |thread| thread.join();
            for (&workers, &threads) |*w, *thread| {
                thread.* = try std.Thread.spawn(.{}, LockWorker.run, .{w});
                started += 1;
            }
        }
        for (workers) |w| try testing.expect(!w.failed);
    }

    fn runLockTrace(case: []const u8, planted: trace.Planted) !void {
        var tmp = testing.tmpDir(.{ .iterate = true });
        defer tmp.cleanup();
        var fault1 = Fault.init(gpa, io, 1);
        defer fault1.deinit();
        var fault2 = Fault.init(gpa, io, 2);
        defer fault2.deinit();
        // Two processes: two managers over the same root, each with its own flock.
        var env1 = testEnv(&tmp, &fault1, .{ .lock_wait_ms = 20 });
        var env2 = testEnv(&tmp, &fault2, .{ .lock_wait_ms = 20 });
        env2.planted = planted;

        // The session exists before the trace begins.
        const setup = try session_mod.openNew(&env1, .{ .workspace = "/w", .host = .app });
        _ = try setup.append(&.{ .turn_started, .turn_committed });
        const id = try gpa.dupe(u8, setup.id());
        defer gpa.free(id);
        try setup.close();
        const base = setup.state.last_seq;
        setup.destroy();

        var tracer: LockTracer = .{ .trace = try trace.Trace.create(gpa, io, "WriterLock", case), .root = tmp.dir, .id = id, .base = base };
        var proc1: LockTracer.Proc = .{ .tracer = &tracer, .p = 0 };
        var proc2: LockTracer.Proc = .{ .tracer = &tracer, .p = 1 };
        env1.observer = proc1.observer();
        env2.observer = proc2.observer();
        const options: session_mod.ResumeOptions = .{ .id = id, .workspace = "/w", .host = .app };

        // p1 opens and writes from two threads; p2 is refused meanwhile.
        const a = try session_mod.openResume(&env1, options);
        tracer.event("Open", 0, a);
        if (planted == .skip_flock) {
            const b = try session_mod.openResume(&env2, options);
            tracer.event("Open", 1, b);
            b.abandon();
        } else {
            try testing.expectError(error.Busy, session_mod.openResume(&env2, options));
        }
        try writeFromTwoThreads(a, "{\"by\":\"p1\"}");
        // p1 crashes; the kernel frees the flock.
        a.abandon();
        tracer.event("Crash", 0, null);

        // p2 takes over, writes, and closes cleanly.
        const b = try session_mod.openResume(&env2, options);
        tracer.event("Open", 1, b);
        try writeFromTwoThreads(b, "{\"by\":\"p2\"}");
        try b.close();
        tracer.event("Close", 1, null);
        b.destroy();

        // p1 restarts and continues where the log ends.
        tracer.event("Restart", 0, null);
        const c = try session_mod.openResume(&env1, options);
        tracer.event("Open", 0, c);
        try writeFromTwoThreads(c, "{\"by\":\"p1\"}");
        try c.close();
        tracer.event("Close", 0, null);
        c.destroy();
        try tracer.trace.finish();
    }

    test "WriterLock trace: two processes, two threads each, a crash and a takeover" {
        try runLockTrace("two-processes-two-threads", .none);
    }

    test "WriterLock trace: planted bug, resume skips the flock" {
        try runLockTrace("planted-skip_flock", .skip_flock);
    }

    // ---------------------------------------------------------------------------
    // Fork

    const ForkTracer = struct {
        trace: trace.Trace,
        root: Io.Dir,
        ids: [3]?[]u8 = .{ null, null, null },
        st: [3][]const u8 = .{ "none", "none", "none" },
        /// A fork's staging writes are part of its Fork action; its writes
        /// after the publish are ordinary host writes.
        published: [3]bool = .{ false, false, false },
        /// Ghost: the prefix each fork copied, as the code copied it.
        base: [3][]const Lg = .{ &.{}, &.{}, &.{} },
        base_arena: std.heap.ArenaAllocator,
        blob_hashes: [2][64]u8,
        /// During a line's notify: that session's disk view ends at the line
        /// (a batch is one write, observed line by line after it).
        horizon: ?struct { id: []const u8, seq: u64 } = null,

        const labels = [3][]const u8{ "s1", "s2", "s3" };
        const blob_labels = [2][]const u8{ "b1", "b2" };
        const Lg = struct { k: []const u8, b: []const u8 };

        fn init(t: *ForkTracer, case: []const u8, root: Io.Dir) !void {
            t.* = .{
                .trace = try trace.Trace.create(gpa, io, "Fork", case),
                .root = root,
                .base_arena = .init(gpa),
                .blob_hashes = .{ schema.blobHash("b1"), schema.blobHash("b2") },
            };
        }

        fn deinit(t: *ForkTracer) void {
            for (t.ids) |maybe| if (maybe) |id| gpa.free(id);
            t.base_arena.deinit();
        }

        fn observer(t: *ForkTracer) session_mod.Observer {
            return .{ .context = t, .notify = notify };
        }

        fn slot(t: *ForkTracer, id: []const u8) usize {
            for (t.ids, 0..) |maybe, i| {
                if (maybe) |known| if (std.mem.eql(u8, known, id)) return i;
            }
            for (&t.ids, 0..) |*maybe, i| if (maybe.* == null) {
                maybe.* = gpa.dupe(u8, id) catch @panic("oom");
                return i;
            };
            @panic("more than three traced sessions");
        }

        fn notify(context: *anyopaque, session: *Session, what: session_mod.Observed) void {
            const t: *ForkTracer = @ptrCast(@alignCast(context));
            const i = t.slot(session.id());
            if (session.identity.forked_from != null and !t.published[i]) {
                const origin = session.identity.forked_from.?;
                // A fork is one action: its staging writes are not host writes.
                if (what != .published) return;
                t.published[i] = true;
                const src = t.slot(origin.id);
                var arena_state = std.heap.ArenaAllocator.init(gpa);
                defer arena_state.deinit();
                const source_lg = t.lgOf(arena_state.allocator(), src) catch return;
                const copied = source_lg[1..@intCast(origin.seq)];
                const kept = t.base_arena.allocator().alloc(Lg, copied.len) catch return;
                for (copied, kept) |from, *to| to.* = .{
                    .k = t.base_arena.allocator().dupe(u8, from.k) catch return,
                    .b = t.base_arena.allocator().dupe(u8, from.b) catch return,
                };
                t.base[i] = kept;
                t.st[i] = "live";
                t.emit("Fork", .{ .src = labels[src], .f = labels[i], .at = origin.seq });
                return;
            }
            const w = switch (what) {
                .wrote_line => |w| w,
                else => return,
            };
            t.horizon = .{ .id = session.id(), .seq = w.seq };
            defer t.horizon = null;
            switch (w.kind) {
                .session_created => {
                    t.st[i] = "live";
                    t.emit("Create", .{ .s = labels[i] });
                },
                .turn_started => t.emit("Start", .{ .s = labels[i] }),
                .turn_committed => t.emit("Commit", .{ .s = labels[i] }),
                .item => {
                    var arena_state = std.heap.ArenaAllocator.init(gpa);
                    defer arena_state.deinit();
                    const lg = t.lgOf(arena_state.allocator(), i) catch return;
                    t.emit("Item", .{ .s = labels[i], .b = lg[lg.len - 1].b });
                },
                else => {},
            }
        }

        fn putBlob(t: *ForkTracer, s: *Session, content: []const u8) ![64]u8 {
            const hash = try s.putBlob(content);
            t.emit("PutBlob", .{ .s = labels[t.slot(s.id())], .b = t.blobLabel(&hash) });
            return hash;
        }

        fn deleted(t: *ForkTracer, id: []const u8) void {
            const i = t.slot(id);
            t.st[i] = "deleted";
            t.emit("Delete", .{ .s = labels[i] });
        }

        fn blobLabel(t: *ForkTracer, hash: []const u8) []const u8 {
            for (t.blob_hashes, blob_labels) |known, label| {
                if (std.mem.eql(u8, &known, hash)) return label;
            }
            return "?";
        }

        fn folder(t: *ForkTracer, buffer: []u8, i: usize) ?[]const u8 {
            const id = t.ids[i] orelse return null;
            if (exists(t.root, id)) return id;
            const staged = std.mem.print(buffer, ".tmp/{s}", .{id}) catch return null;
            return if (exists(t.root, staged)) staged else null;
        }

        fn lgOf(t: *ForkTracer, arena: std.mem.Allocator, i: usize) ![]Lg {
            var out: std.ArrayList(Lg) = .empty;
            const id = t.ids[i] orelse return out.items;
            const bytes = (try readLog(t.root, id)) orelse return out.items;
            defer gpa.free(bytes);
            for (try diskLines(arena, bytes)) |line| {
                if (t.horizon) |h| if (std.mem.eql(u8, h.id, id) and line.seq > h.seq) break;
                const body = line.body orelse continue;
                const entry: Lg = switch (body) {
                    .session_created => .{ .k = "created", .b = "none" },
                    .turn_started => .{ .k = "start", .b = "none" },
                    .turn_committed => .{ .k = "commit", .b = "none" },
                    .item => |piece| .{ .k = "item", .b = if (piece.blobs.len > 0) t.blobLabel(piece.blobs[0]) else "none" },
                    else => continue,
                };
                try out.append(arena, entry);
            }
            return out.items;
        }

        fn linksOf(t: *ForkTracer, arena: std.mem.Allocator, i: usize) ![]const []const u8 {
            var out: std.ArrayList([]const u8) = .empty;
            var buffer: [300]u8 = undefined;
            const path = t.folder(&buffer, i) orelse return out.items;
            var dir = t.root.openDir(io, path, .{}) catch return out.items;
            defer dir.close(io);
            var blobs = dir.openDir(io, "blobs", .{ .iterate = true }) catch return out.items;
            defer blobs.close(io);
            var it = blobs.iterate();
            while (try it.next(io)) |entry| {
                if (!schema.validBlobHash(entry.name)) continue;
                try out.append(arena, t.blobLabel(entry.name));
            }
            std.mem.sort([]const u8, out.items, {}, lessString);
            return out.items;
        }

        fn lessString(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.lessThan(u8, a, b);
        }

        fn emit(t: *ForkTracer, event: []const u8, args: anytype) void {
            var arena_state = std.heap.ArenaAllocator.init(gpa);
            defer arena_state.deinit();
            const arena = arena_state.allocator();
            const Set = struct { @"$set": []const []const u8 };
            const PerLg = struct { s1: []const Lg, s2: []const Lg, s3: []const Lg };
            const PerSet = struct { s1: Set, s2: Set, s3: Set };
            const PerSt = struct { s1: []const u8, s2: []const u8, s3: []const u8 };
            var lg: [3][]const Lg = undefined;
            var links: [3]Set = undefined;
            for (0..3) |i| {
                lg[i] = t.lgOf(arena, i) catch return;
                links[i] = .{ .@"$set" = t.linksOf(arena, i) catch return };
            }
            const state = .{
                .st = PerSt{ .s1 = t.st[0], .s2 = t.st[1], .s3 = t.st[2] },
                .lg = PerLg{ .s1 = lg[0], .s2 = lg[1], .s3 = lg[2] },
                .links = PerSet{ .s1 = links[0], .s2 = links[1], .s3 = links[2] },
                .base = PerLg{ .s1 = t.base[0], .s2 = t.base[1], .s3 = t.base[2] },
            };
            const Args = @TypeOf(args);
            if (@hasField(Args, "src")) {
                t.trace.write(.{ .event = event, .src = args.src, .f = args.f, .at = args.at, .st = state.st, .lg = state.lg, .links = state.links, .base = state.base });
            } else if (@hasField(Args, "b")) {
                t.trace.write(.{ .event = event, .s = args.s, .b = args.b, .st = state.st, .lg = state.lg, .links = state.links, .base = state.base });
            } else {
                t.trace.write(.{ .event = event, .s = args.s, .st = state.st, .lg = state.lg, .links = state.links, .base = state.base });
            }
        }
    };

    fn runForkTrace(case: []const u8, planted: trace.Planted) !void {
        var tmp = testing.tmpDir(.{ .iterate = true });
        defer tmp.cleanup();
        var fault = Fault.init(gpa, io, 1);
        defer fault.deinit();
        var tracer: ForkTracer = undefined;
        try tracer.init(case, tmp.dir);
        defer tracer.deinit();
        var env = testEnv(&tmp, &fault, .{});
        env.observer = tracer.observer();
        env.planted = planted;

        const s1 = try session_mod.openNew(&env, .{ .workspace = "/w", .host = .app });
        _ = try s1.append(&.{.turn_started});
        const b1 = try tracer.putBlob(s1, "b1");
        const r1 = [_][]const u8{&b1};
        _ = try s1.append(&.{ .{ .item = .{ .type = "tool_result", .data = "{}", .blobs = &r1 } }, .turn_committed });
        _ = try s1.append(&.{.turn_started});
        const b2 = try tracer.putBlob(s1, "b2");
        const r2 = [_][]const u8{&b2};
        _ = try s1.append(&.{ .{ .item = .{ .type = "tool_result", .data = "{}", .blobs = &r2 } }, .turn_committed });

        // Fork s1 at the end of turn 1, while s1 is still open elsewhere.
        const s2 = try session_mod.openFork(&env, .{ .source = s1.id(), .at = .{ .turn = 1 }, .workspace = "/w", .host = .app });
        if (planted == .fork_skips_blob_link) {
            // The code notices too: one source blob is missing from the fork.
            var missing: usize = 0;
            for ([_][]const u8{ &b1, &b2 }) |hash| {
                if (session_mod.readBlob(&env, gpa, s2.id(), hash)) |bytes| gpa.free(bytes) else |err| {
                    try testing.expectEqual(error.NotFound, err);
                    missing += 1;
                }
            }
            try testing.expectEqual(@as(usize, 1), missing);
            s1.abandon();
            s2.abandon();
            return tracer.trace.finish();
        }
        _ = try s2.append(&.{.turn_started});
        _ = try s2.append(&.{ .{ .item = .{ .type = "tool_result", .data = "{}", .blobs = &r2 } }, .turn_committed });

        // The source goes away; the fork keeps its prefix and its blobs.
        const s1_id = try gpa.dupe(u8, s1.id());
        defer gpa.free(s1_id);
        s1.abandon();
        try session_tests.deleteWithoutIndex(&env, s1_id);
        tracer.deleted(s1_id);
        _ = try s2.append(&.{ .turn_started, .{ .item = .{ .type = "tool_result", .data = "{}", .blobs = &r1 } }, .turn_committed });

        // A fork of the fork.
        const s3 = try session_mod.openFork(&env, .{ .source = s2.id(), .at = .{ .turn = 2 }, .workspace = "/w", .host = .app });
        _ = try s3.append(&.{ .turn_started, .turn_committed });
        s2.abandon();
        s3.abandon();
        try tracer.trace.finish();
    }

    test "Fork trace: fork, delete the source, fork the fork" {
        try runForkTrace("fork-delete-source-fork-again", .none);
    }

    test "Fork trace: planted bug, a fork skips a blob link" {
        try runForkTrace("planted-fork_skips_blob_link", .fork_skips_blob_link);
    }

    // ---------------------------------------------------------------------------
    // Subagents

    const SubTracer = struct {
        trace: trace.Trace,
        root: Io.Dir,
        parent: ?[]u8 = null,
        children: [2]?[]u8 = .{ null, null },
        /// The child's log has been published.
        published: [2]bool = .{ false, false },
        thread: [2][]const u8 = .{ "none", "none" },
        up: bool = true,
        repairing: bool = false,
        /// During a parent line's notify: the parent's disk view ends at it.
        horizon: ?u64 = null,

        const labels = [2][]const u8{ "c1", "c2" };
        const Plog = struct { k: []const u8, c: []const u8, w: u64, o: []const u8 };

        fn deinit(t: *SubTracer) void {
            if (t.parent) |p| gpa.free(p);
            for (t.children) |maybe| if (maybe) |c| gpa.free(c);
        }

        fn observer(t: *SubTracer) session_mod.Observer {
            return .{ .context = t, .notify = notify };
        }

        fn slot(t: *SubTracer, child: []const u8) usize {
            for (t.children, 0..) |maybe, i| {
                if (maybe) |known| if (std.mem.eql(u8, known, child)) return i;
            }
            for (&t.children, 0..) |*maybe, i| if (maybe.* == null) {
                maybe.* = gpa.dupe(u8, child) catch @panic("oom");
                return i;
            };
            @panic("more than two traced children");
        }

        fn notify(context: *anyopaque, session: *Session, what: session_mod.Observed) void {
            const t: *SubTracer = @ptrCast(@alignCast(context));
            if (session.identity.role == .child) {
                const i = t.slot(session.id());
                switch (what) {
                    // The first work's turn publishes the child's log.
                    .published => {
                        t.published[i] = true;
                        t.thread[i] = "running";
                        t.emit("ChildStart", labels[i]);
                    },
                    // Later work runs in the published log.
                    .wrote_line => |w| if (w.kind == .turn_started and t.published[i] and
                        std.mem.eql(u8, t.thread[i], "starting"))
                    {
                        t.thread[i] = "running";
                        t.emit("ChildStart", labels[i]);
                    },
                    else => {},
                }
                return;
            }
            if (t.parent == null) t.parent = gpa.dupe(u8, session.id()) catch @panic("oom");
            switch (what) {
                .reopened => {
                    t.up = true;
                    t.repairing = true;
                    t.emit("Reopen", null);
                },
                .wrote_line => |w| {
                    if (w.kind != .child_spawned and w.kind != .child_finished) return;
                    t.horizon = w.seq;
                    defer t.horizon = null;
                    var arena_state = std.heap.ArenaAllocator.init(gpa);
                    defer arena_state.deinit();
                    const plog = t.plogOf(arena_state.allocator()) catch return;
                    const last = plog[plog.len - 1];
                    const i = t.slot(t.children[labelIndex(last.c)].?);
                    switch (w.kind) {
                        .child_spawned => {
                            t.thread[i] = "starting";
                            t.emit("Spawn", labels[i]);
                        },
                        else => if (w.cause == .child_repair) {
                            t.emit("RepairChild", labels[i]);
                        } else {
                            t.thread[i] = "none";
                            t.emit(if (std.mem.eql(u8, last.o, "cancelled")) "Cancel" else "ChildFinish", labels[i]);
                        },
                    }
                },
                else => {},
            }
        }

        fn labelIndex(label: []const u8) usize {
            return if (std.mem.eql(u8, label, "c1")) 0 else 1;
        }

        fn spawnable(t: *SubTracer, child: []const u8) void {
            _ = t.slot(child);
        }

        fn crash(t: *SubTracer) void {
            t.up = false;
            t.repairing = false;
            t.thread = .{ "none", "none" };
            t.emit("Crash", null);
        }

        fn repairDone(t: *SubTracer) void {
            t.repairing = false;
            t.emit("RepairDone", null);
        }

        fn plogOf(t: *SubTracer, arena: std.mem.Allocator) ![]Plog {
            var out: std.ArrayList(Plog) = .empty;
            const parent = t.parent orelse return out.items;
            const bytes = (try readLog(t.root, parent)) orelse return out.items;
            defer gpa.free(bytes);
            // A child's work number counts its spawn lines
            // (`tests/tla/session_manager/Subagents.tla`).
            var works: [2]u64 = .{ 0, 0 };
            for (try diskLines(arena, bytes)) |line| {
                if (t.horizon) |h| if (line.seq > h) break;
                const body = line.body orelse continue;
                switch (body) {
                    .child_spawned => |c| {
                        const i = t.slot(c.child);
                        works[i] += 1;
                        try out.append(arena, .{ .k = "spawned", .c = labels[i], .w = works[i], .o = "none" });
                    },
                    .child_finished => |c| {
                        const i = t.slot(c.child);
                        try out.append(arena, .{ .k = "finished", .c = labels[i], .w = works[i], .o = @tagName(c.outcome) });
                    },
                    else => {},
                }
            }
            return out.items;
        }

        fn emit(t: *SubTracer, event: []const u8, c: ?[]const u8) void {
            var arena_state = std.heap.ArenaAllocator.init(gpa);
            defer arena_state.deinit();
            const plog = t.plogOf(arena_state.allocator()) catch return;
            var path: [300]u8 = undefined;
            var has_log: [2]bool = .{ false, false };
            for (t.children, 0..) |maybe, i| if (maybe) |child| {
                has_log[i] = exists(t.root, std.mem.print(&path, "{s}/log.jsonl", .{child}) catch continue);
            };
            const Bools = struct { c1: bool, c2: bool };
            const Names = struct { c1: []const u8, c2: []const u8 };
            const child_log: Bools = .{ .c1 = has_log[0], .c2 = has_log[1] };
            const thread: Names = .{ .c1 = t.thread[0], .c2 = t.thread[1] };
            if (c) |label| {
                t.trace.write(.{ .event = event, .c = label, .plog = plog, .childLog = child_log, .thread = thread, .up = t.up, .repairing = t.repairing });
            } else {
                t.trace.write(.{ .event = event, .plog = plog, .childLog = child_log, .thread = thread, .up = t.up, .repairing = t.repairing });
            }
        }
    };

    fn runSubagentsTrace(case: []const u8, planted: trace.Planted, finish_first: bool) !void {
        var tmp = testing.tmpDir(.{ .iterate = true });
        defer tmp.cleanup();
        var fault = Fault.init(gpa, io, 1);
        defer fault.deinit();
        var tracer: SubTracer = .{ .trace = try trace.Trace.create(gpa, io, "Subagents", case), .root = tmp.dir };
        defer tracer.deinit();
        var env = testEnv(&tmp, &fault, .{});
        env.observer = tracer.observer();
        env.planted = planted;

        const p = try session_mod.openNew(&env, .{ .workspace = "/w", .host = .app });
        _ = try p.append(&.{.turn_started});
        const parent_id = try gpa.dupe(u8, p.id());
        defer gpa.free(parent_id);

        const c1 = try session_mod.openNew(&env, .{ .workspace = "/w", .host = .child, .role = .child, .parent = parent_id });
        tracer.spawnable(c1.id());
        _ = try p.append(&.{.{ .child_spawned = .{ .child = c1.id(), .work_id = "w1" } }});
        _ = try c1.append(&.{ .turn_started, .turn_committed });
        if (finish_first) {
            _ = try p.append(&.{.{ .child_finished = .{ .child = c1.id(), .work_id = "w1", .outcome = .ok } }});
        }
        const c2 = try session_mod.openNew(&env, .{ .workspace = "/w", .host = .child, .role = .child, .parent = parent_id });
        tracer.spawnable(c2.id());
        _ = try p.append(&.{.{ .child_spawned = .{ .child = c2.id(), .work_id = "w1" } }});

        // The process dies with c2 never started (and c1 still running unless finished).
        c1.abandon();
        c2.abandon();
        p.abandon();
        tracer.crash();

        const r = try session_mod.openResume(&env, .{ .id = parent_id, .workspace = "/w", .host = .app });
        tracer.repairDone();
        r.abandon();
        try tracer.trace.finish();
    }

    test "Subagents trace: one child finishes, one is lost in a crash" {
        try runSubagentsTrace("finish-then-lost", .none, true);
    }

    test "Subagents trace: a crash leaves one child interrupted and one lost" {
        try runSubagentsTrace("interrupted-and-lost", .none, false);
    }

    test "Subagents trace: planted bug, repair finishes a child twice" {
        try runSubagentsTrace("planted-repair_marks_child_twice", .repair_marks_child_twice, false);
    }

    test "Subagents trace: a named child fails, works again, is cancelled; a crash interrupts another" {
        var tmp = testing.tmpDir(.{ .iterate = true });
        defer tmp.cleanup();
        var fault = Fault.init(gpa, io, 1);
        defer fault.deinit();
        var tracer: SubTracer = .{ .trace = try trace.Trace.create(gpa, io, "Subagents", "second-work-cancel-interrupt"), .root = tmp.dir };
        defer tracer.deinit();
        var env = testEnv(&tmp, &fault, .{});
        env.observer = tracer.observer();

        const p = try session_mod.openNew(&env, .{ .workspace = "/w", .host = .app });
        _ = try p.append(&.{.turn_started});
        const parent_id = try gpa.dupe(u8, p.id());
        defer gpa.free(parent_id);

        // c1's first work fails; its second runs in the same log and is cancelled.
        const c1 = try session_mod.openNew(&env, .{ .workspace = "/w", .host = .child, .role = .child, .parent = parent_id });
        tracer.spawnable(c1.id());
        _ = try p.append(&.{.{ .child_spawned = .{ .child = c1.id(), .work_id = "w1", .data = "{\"name\":\"reviewer\"}" } }});
        _ = try c1.append(&.{ .turn_started, .turn_committed });
        _ = try p.append(&.{.{ .child_finished = .{ .child = c1.id(), .work_id = "w1", .outcome = .failed, .data = "{\"error\":\"e\"}" } }});
        _ = try p.append(&.{.{ .child_spawned = .{ .child = c1.id(), .work_id = "w2" } }});
        _ = try c1.append(&.{.turn_started});
        _ = try p.append(&.{.{ .child_finished = .{ .child = c1.id(), .work_id = "w2", .outcome = .cancelled } }});
        _ = try c1.append(&.{.{ .turn_interrupted = .cancel }});

        // c2 is running when the process dies.
        const c2 = try session_mod.openNew(&env, .{ .workspace = "/w", .host = .child, .role = .child, .parent = parent_id });
        tracer.spawnable(c2.id());
        _ = try p.append(&.{.{ .child_spawned = .{ .child = c2.id(), .work_id = "w1" } }});
        _ = try c2.append(&.{.turn_started});
        c1.abandon();
        c2.abandon();
        p.abandon();
        tracer.crash();

        const r = try session_mod.openResume(&env, .{ .id = parent_id, .workspace = "/w", .host = .app });
        tracer.repairDone();
        var state = try r.stateCopy(gpa);
        defer state.deinit(gpa);
        r.abandon();
        try tracer.trace.finish();

        try testing.expectEqual(@as(usize, 2), state.children.items.len);
        const named = state.children.items[0];
        try testing.expectEqualStrings("w2", named.work_id);
        try testing.expectEqual(@as(?schema.Outcome, .cancelled), named.outcome);
        try testing.expectEqual(@as(?[]u8, null), named.spawn_data);
        try testing.expectEqual(@as(?[]u8, null), named.finish_data);
        try testing.expectEqual(@as(?schema.Outcome, .interrupted), state.children.items[1].outcome);
        try testing.expect(!state.children.items[1].open);
    }
};

test {
    if (@import("storage.zig").hooks) _ = session_model_tests;
}
