//! A session's sink: every fact a host saves about a session, and every read
//! of what was saved, goes through it, whichever store keeps the session.
//! The calls name facts, not storage steps. A fact that a later step depends
//! on, such as the tools a turn is about to run, returns an `Unstored` mark,
//! and the caller passes it to `store` before that step.
//!
//! Each store is one case of the union, and every call switches over all of
//! them, so a store added here does not compile until it answers every fact.
//! The sink has the native session log, the libfx journal, and a wasm host's
//! snapshot store, and each keeps its own format
//! (`tests/tla/session_manager/system-design.md` D63). `src/acp` reaches the
//! session log only through here (the tests at the end of this file). It
//! never holds a store: what only a journal keeps, such as the turn a stop
//! left, the turn's clock, image names, snapshots, and where inputs go, and
//! the whole session a snapshot store saves, are reached through calls here
//! too. The journal's and the snapshot store's cases are opaque handles that
//! only this file opens, so code elsewhere that takes one can do nothing
//! with it, and `scripts/check-session-store-boundary.sh` refuses an import
//! of either store's file in `src/acp`.

const std = @import("std");
const builtin = @import("builtin");
const types = @import("../shared/types.zig");
const session_adapter = @import("session_adapter.zig");
const session_codec = @import("session_codec.zig");
const session_child_store = @import("session_child_store.zig");
const tool_call_identities = @import("../mcp/tool_call_identities.zig");
const libfx_journal = @import("libfx_journal.zig");
const journal_events = @import("../agent/runtime/journal.zig");
const session_runtime = @import("session.zig");
const checkpoint_codec = @import("../agent/runtime/checkpoint.zig");
const debug_trace = @import("../shared/debug_trace.zig");
const js_host_session_store = @import("js_host_session_store.zig");
const model_provider = @import("../config/model_provider.zig");
const runtime_profile = @import("../hosts/runtime_profile.zig");
const sort_utils = @import("../shared/sort_utils.zig");

const Allocator = std.mem.Allocator;
const Session = session_adapter.Session;

/// How a libfx journal reaches its host: the connection gives it
/// (`src/acp/prompt.zig` `journalWire`).
pub const JournalWire = libfx_journal.Wire;
/// What a journal's open found (`SessionSink.openJournal`).
pub const JournalOpened = libfx_journal.Opened;
/// The most bytes of events a journal opens from.
pub const max_journal_load_bytes = libfx_journal.max_load_bytes;
/// A snapshot of a session for its host to store (`SessionSink.snapshot`).
pub const Snapshot = libfx_journal.Journal.Snapshot;
pub const SnapshotSkip = libfx_journal.Journal.SnapshotSkip;
/// Runs again, before a resumed turn goes on, the calls a stop left running
/// that the host asked to run again (`libfx_journal.rerunCalls`).
pub const rerunCalls = libfx_journal.rerunCalls;

/// A fact that a later step depends on, written but perhaps not stored yet.
/// The caller passes it to `store` before that step, after it released the
/// session's write lock, and Zig refuses to leave it unused (a test below
/// refuses `_ =` of it too).
pub const Unstored = union(enum) {
    /// The session log has written the fact before its call returns, and a
    /// process that dies keeps what it wrote.
    stored,
    /// The journal sent the fact to its host as the event with this `seq`;
    /// storing it stores every event before it too.
    journal: u64,

    /// The later of two marks, the one whose store covers both. Both come
    /// from the same store.
    pub fn later(a: ?Unstored, b: ?Unstored) ?Unstored {
        const first = a orelse return b;
        const second = b orelse return first;
        return switch (first) {
            .stored => second,
            .journal => |seq| switch (second) {
                .stored => first,
                .journal => |next| if (next > seq) second else first,
            },
        };
    }
};

/// A libfx session's journal, with what its facts need from the session.
/// Only this file names it: the sink's case holds a `JournalHandle`.
const Journaled = struct {
    log: libfx_journal.Journal,
    /// The session's allocator, which owns this, the journal, and its state.
    alloc: Allocator,
    /// The session's id, which the session keeps as long as the journal.
    session_id: []const u8,
};

/// The sink's journal case: a pointer with no fields, whose methods only
/// this file can call, so code elsewhere that takes the case can do nothing
/// with it. A cast needs `Journaled` or the journal's type, and `src/acp`
/// can import neither (`scripts/check-session-store-boundary.sh`).
const JournalHandle = opaque {
    fn journaled(self: *JournalHandle) *Journaled {
        return @ptrCast(@alignCast(self));
    }

    fn log(self: *JournalHandle) *libfx_journal.Journal {
        return &self.journaled().log;
    }

    fn alloc(self: *JournalHandle) Allocator {
        return self.journaled().alloc;
    }

    fn sessionId(self: *JournalHandle) []const u8 {
        return self.journaled().session_id;
    }

    fn of(journaled_value: *Journaled) *JournalHandle {
        return @ptrCast(journaled_value);
    }
};

/// An input's id in its store: the session log numbers the inputs it keeps,
/// and a libfx host names its own.
pub const InputId = union(enum) {
    numbered: u64,
    named: []const u8,
};

/// A kind of fact that a store may keep.
pub const Fact = enum {
    /// The turn: it opens before the model is asked, and its end is kept.
    turns,
    /// The calls a turn is about to run, before they run, and the open
    /// turn's other pieces as they finish (`turnProgress`). A journal keeps
    /// only the calls: its checkpoints carry the rest.
    turn_pieces,
    /// The record of each model request, which a crash or a close continues
    /// that request from (`requestRecord`, `interruptedRequest`).
    request_records,
    /// The turn so far, whole, before each model request, which a resume
    /// continues from (`requestCheckpoint`).
    checkpoints,
    /// The saved history, which a read visits turn by turn
    /// (`visitHistoryWithHeld`). A journal folds its events into the session's
    /// history when it opens, and keeps no history a read visits.
    saved_history,
    /// Each reply's usage.
    usage,
    /// A prompt's images, kept once by name.
    prompt_images,
    /// The workspace's state at each step of a turn.
    workspace_captures,
    /// The session's preferences: provider, model, effort, and modes.
    preferences,
    /// The inputs the host accepted, and those it took back.
    inputs,
    /// Where each input the host named goes in its turn: the request that
    /// places it, so a resume places it once, and the turn's end, which
    /// hands back the ones it never placed (`inputsPlaced`).
    input_placement,
    /// The session's title, which the person may choose (`rename`).
    title,
    /// The whole session, as one snapshot that each save writes again whole
    /// (`wholeSessionChanged`). A store that keeps it keeps no other fact
    /// one by one.
    whole_session,
};

/// A session that a wasm host keeps as one snapshot, with the revision its
/// last save returned. Each save names that revision, so a host whose copy
/// is newer refuses it. Only this file names it: the sink's case holds a
/// `SnapshotHandle`.
const SnapshotStored = struct {
    /// The session as its last save wrote it.
    state: session_codec.DurableSessionState,
    /// Null only before a test session's first save.
    revision: ?[]u8,
    /// Owns `state`, `revision`, and this struct.
    alloc: Allocator,
    /// The host's store, which each save goes to.
    door: *const SnapshotDoor,
};

/// The way to a wasm host's snapshot store, which the connection's edge
/// gives (`src/wasm_core_main.zig`, as `snapshotDoor`), as `JournalWire`
/// reaches a journal's host. It is opaque, as the cases are, and the wire's
/// type is not exported here, so code that holds a door can only hand it to
/// the sink, and no build but fx-core.wasm links the host's imports.
pub const SnapshotDoor = opaque {
    fn wire(self: *const SnapshotDoor) *const js_host_session_store.Wire {
        return @ptrCast(@alignCast(self));
    }
};

/// The door to the snapshot store `wire` reaches, for the connection's edge.
pub fn snapshotDoor(wire: *const js_host_session_store.Wire) *const SnapshotDoor {
    return @ptrCast(wire);
}

/// What a test's snapshot store does with a save (`snapshotDoorForTest`).
pub const TestCommit = *const fn (alloc: Allocator, state: session_codec.DurableSessionState, expected_revision: ?[]const u8) anyerror![]u8;

var test_snapshot_wire: js_host_session_store.Wire = undefined;

/// A door to a snapshot store whose saves go to `commit`, for the host
/// connection's tests; it lasts until the next call. Its other calls fail.
pub fn snapshotDoorForTest(commit: TestCommit) *const SnapshotDoor {
    if (comptime !builtin.is_test) @compileError("snapshotDoorForTest is for tests only");
    const Unavailable = struct {
        fn load(_: Allocator, _: []const u8) anyerror!?js_host_session_store.Loaded {
            return error.SessionStoreUnavailable;
        }
        fn list(_: Allocator) anyerror![]SnapshotListed {
            return error.SessionStoreUnavailable;
        }
        fn remove(_: []const u8) anyerror!void {
            return error.SessionStoreUnavailable;
        }
    };
    test_snapshot_wire = .{ .load_fn = Unavailable.load, .commit_fn = commit, .list_fn = Unavailable.list, .remove_fn = Unavailable.remove };
    return snapshotDoor(&test_snapshot_wire);
}

/// Whether this host's sessions read their history back a page at a time
/// (`SessionSink.readsHistoryPages`): only the native session log does, and
/// a host with no session logs has none. The build target is chosen here, as
/// in the sink's case types.
pub fn hostReadsHistoryPages() bool {
    return runtime_profile.host.durable_sessions;
}

/// The native session log store, in `home` or the environment's fx home, or
/// null when it does not open. A host with no session logs has none: the
/// build target is chosen here, as in the sink's case types.
pub fn openLogStore(alloc: Allocator, home: ?[]const u8) ?session_adapter.Store {
    if (comptime !runtime_profile.host.durable_sessions) return null;
    return (if (home) |path|
        session_adapter.Store.open(alloc, path)
    else
        session_adapter.Store.openFromEnv(alloc)) catch |err| {
        debug_trace.logf("acp", "event=sessions_v2_store_unavailable err={s}", .{@errorName(err)});
        return null;
    };
}

/// The sink's snapshot store case, opaque as `JournalHandle` is.
const SnapshotHandle = opaque {
    fn stored(self: *SnapshotHandle) *SnapshotStored {
        return @ptrCast(@alignCast(self));
    }

    fn of(stored_value: *SnapshotStored) *SnapshotHandle {
        return @ptrCast(stored_value);
    }
};

/// What a save of the whole session takes from the live session beside its
/// history: its provider, its model and speeds, each with where it came
/// from, and the time. The save keeps a value only when it is the session's
/// own choice (`session_codec.runChoices`), so an environment value, which
/// applies to every run of the process, is never kept.
pub const LiveSession = struct {
    /// The provider the session runs on: what it saved, or the
    /// environment's. A snapshot session never changes it.
    provider: session_codec.Sourced(model_provider.ProviderId),
    model: session_codec.Sourced([]const u8),
    effort: session_codec.Sourced(types.ReasoningEffort),
    fast_mode: session_codec.Sourced(bool),
    ultrafast_mode: session_codec.Sourced(bool),
    now_ms: i64,
};

/// A preference the client chose for the session (`preferenceChosen`).
pub const PreferenceChange = union(enum) {
    /// A provider, with the model the session runs on it.
    provider: struct { id: model_provider.ProviderId, model: []const u8 },
    model: []const u8,
    effort: types.ReasoningEffort,
    fast_mode: bool,
    ultrafast_mode: bool,
};

/// A session a wasm host's snapshot store keeps, as its list gives it.
pub const SnapshotListed = js_host_session_store.Metadata;

pub const SessionSink = union(enum) {
    /// No store keeps the session: a libfx session before its journal
    /// opens, or a session that only memory keeps.
    none,
    /// The native session log. The sink owns it: `close` closes it. A host
    /// with no session logs (`runtime_profile.host.durable_sessions`, every
    /// wasm build) has the case as `noreturn`. Zig does not analyze a switch
    /// prong whose payload is `noreturn`, though the prong must still be
    /// named, so there each call's `.v2` prong drops out of the build: the
    /// build target is chosen here, once, and no caller gates a call on it.
    v2: if (runtime_profile.host.durable_sessions) *Session else noreturn,
    /// The libfx journal a host keeps. The sink owns it: `close` frees it.
    journal: *JournalHandle,
    /// The snapshot a wasm host keeps of the whole session (`fx-core.wasm`'s
    /// `session/*`). The sink owns it: `close` frees it.
    snapshot_store: *SnapshotHandle,

    /// The sink of a session that `maybe_log` keeps, or `.none` with no
    /// log. A host with no session logs has none.
    pub fn ofLog(maybe_log: ?*Session) SessionSink {
        if (comptime !runtime_profile.host.durable_sessions) return .none;
        const log = maybe_log orelse return .none;
        return .{ .v2 = log };
    }

    /// A new session in the native session log of `log_store`, first written
    /// with `seed`, as its sink, which owns the log. A host with no session
    /// logs has none.
    pub fn createLog(alloc: Allocator, log_store: *session_adapter.Store, workspace: []const u8, host: session_adapter.Host, seed: session_adapter.Seed) !SessionSink {
        if (comptime !runtime_profile.host.durable_sessions) return error.SessionPersistenceUnavailable;
        return .{ .v2 = try Session.create(alloc, log_store, workspace, host, seed) };
    }

    /// The session `session_id` from the native session log of `log_store`, as
    /// its sink, which owns the log, on one try of the writer lock
    /// (`Session.resumeSessionWithoutWaiting`). A host with no session logs
    /// has none.
    pub fn openLog(alloc: Allocator, log_store: *session_adapter.Store, session_id: []const u8, workspace: []const u8, host: session_adapter.Host) !SessionSink {
        if (comptime !runtime_profile.host.durable_sessions) return error.SessionPersistenceUnavailable;
        return .{ .v2 = try Session.resumeSessionWithoutWaiting(alloc, log_store, .{ .id = session_id }, workspace, host) };
    }

    /// Whether the store keeps facts of `fact`'s kind. A fact of a kind it
    /// does not keep is not written.
    pub fn keeps(self: SessionSink, fact: Fact) bool {
        return switch (self) {
            .none => false,
            .v2 => switch (fact) {
                .turns, .turn_pieces, .request_records, .saved_history, .usage, .prompt_images, .workspace_captures, .preferences, .inputs, .title => true,
                .checkpoints, .input_placement, .whole_session => false,
            },
            .journal => switch (fact) {
                .turns, .turn_pieces, .checkpoints, .inputs, .input_placement => true,
                .request_records, .saved_history, .usage, .prompt_images, .workspace_captures, .preferences, .whole_session, .title => false,
            },
            .snapshot_store => fact == .whole_session,
        };
    }

    /// Whether a store keeps the session. A session takes one store, once.
    pub fn hasStore(self: SessionSink) bool {
        return switch (self) {
            .none => false,
            .v2, .journal, .snapshot_store => true,
        };
    }

    /// The id the store gave the session, or null when it gave none: a
    /// journal keeps the session under its host's id, and a snapshot under
    /// the id fx made for it.
    pub fn id(self: SessionSink) ?[]const u8 {
        return switch (self) {
            .none, .snapshot_store, .journal => null,
            .v2 => |log| log.id(),
        };
    }

    /// The session's id for a trace line: the store's id, or the id the
    /// host gave a journal's session or fx a snapshot's.
    pub fn traceId(self: SessionSink) []const u8 {
        return switch (self) {
            .none => "none",
            .v2 => |log| log.id(),
            .journal => |journaled| journaled.sessionId(),
            .snapshot_store => |handle| handle.stored().state.id,
        };
    }

    /// Ends the session's hold on its store.
    pub fn close(self: SessionSink) void {
        switch (self) {
            .none => {},
            .v2 => |log| log.close(),
            .journal => |journaled| {
                const alloc = journaled.alloc();
                journaled.log().deinit(alloc);
                alloc.destroy(journaled.journaled());
            },
            .snapshot_store => |handle| {
                const stored = handle.stored();
                const alloc = stored.alloc;
                stored.state.deinit(alloc);
                if (stored.revision) |revision| alloc.free(revision);
                alloc.destroy(stored);
            },
        }
    }

    /// Waits until the store holds `mark` and every fact before it. The
    /// caller does not hold the session's write lock.
    pub fn store(self: SessionSink, mark: Unstored) !void {
        switch (mark) {
            .stored => {},
            .journal => |seq| switch (self) {
                .journal => |journaled| try journaled.log().store(journaled.alloc(), journaled.sessionId(), seq),
                // Only a journal makes a journal mark.
                .none, .snapshot_store, .v2 => unreachable,
            },
        }
    }

    // -- the turn -----------------------------------------------------------

    /// The turn opens, before the model is asked, so a full store refuses
    /// the prompt before anything runs. A journal stores the turn's first
    /// progress, which carries the prompt, before the model sees it.
    pub fn openTurn(self: SessionSink) !void {
        switch (self) {
            .none, .snapshot_store => {},
            .v2 => |log| try log.beginTurn(),
            .journal => |journaled| journaled.log().startTurn(),
        }
    }

    /// The calls a turn is about to run, and the text of the message that
    /// issued them (`turnProgress`).
    pub const Running = struct {
        calls: []const types.ToolCall = &.{},
        assistant: ?[]const u8 = null,
        /// Whether a call must not start before the store holds its intent:
        /// one with effects. A journal waits for its host only then; the
        /// session log has written every intent before its call returns.
        waits: bool = true,
    };

    /// The pieces of the open turn that finished so far and the calls that
    /// run now, with the record for the send that follows: the calls'
    /// intent is a fact their effects depend on. A journal keeps only the
    /// calls, as `tool_intent`; its checkpoints carry the finished pieces.
    pub fn turnProgress(
        self: SessionSink,
        user: types.UserTurn,
        execution: types.ExecutionMemory,
        saved_execution: ?types.ExecutionMemory,
        running: Running,
        record: types.RecoveryRecordWrite,
    ) !Unstored {
        switch (self) {
            .none, .snapshot_store => {},
            .v2 => |log| try log.appendProgressWithRecord(user, execution, saved_execution, .{ .calls = running.calls, .assistant = running.assistant }, record),
            .journal => |journaled| {
                if (running.calls.len == 0) return .stored;
                const intent: journal_events.Event = .{ .tool_intent = running.calls };
                if (!running.waits) {
                    try journaled.log().append(journaled.alloc(), journaled.sessionId(), intent);
                    return .stored;
                }
                return journaled.log().appendBarrier(journaled.alloc(), journaled.sessionId(), intent);
            },
        }
        return .stored;
    }

    /// What a turn saved before its next model request (`requestCheckpoint`).
    pub const Checkpointed = struct {
        /// The save's mark, which the caller stores before the request.
        mark: ?Unstored = null,
        /// The turn stops here for its host, and no request goes out.
        yields: bool = false,
    };

    /// The turn so far, whole, before a model request to `model`, as a store
    /// that keeps `checkpoints` keeps it. `stop_requested` says the host
    /// asked the turn to stop at its next safe point, and the store checks
    /// it and the host's time against `now_ms` (`src/core/quiesce/`): a turn
    /// that stops records its yield with the checkpoint. The session log
    /// keeps the turn's pieces as they finish instead. The caller holds the
    /// session's write lock.
    pub fn requestCheckpoint(
        self: SessionSink,
        checkpoint: session_codec.RecoveryCheckpoint,
        model: []const u8,
        stop_requested: bool,
        now_ms: i64,
    ) !Checkpointed {
        switch (self) {
            .none, .snapshot_store, .v2 => return .{},
            .journal => |journaled| {
                const log = journaled.log();
                const progress_mark = try log.appendProgress(journaled.alloc(), journaled.alloc(), journaled.sessionId(), checkpoint, model);
                // Only the save right before a request can yield; a
                // compaction or a paused retry finishes where it is.
                const kind: libfx_journal.QuiesceKind = if (!checkpoint.outstanding_reservation)
                    .other
                else if (checkpoint.cause == .compaction_prepared)
                    .compaction
                else
                    .request;
                if (!log.yieldsAt(now_ms, kind, stop_requested)) return .{ .mark = progress_mark };
                const yielded = try log.appendBarrier(journaled.alloc(), journaled.sessionId(), .turn_yielded);
                return .{ .mark = Unstored.later(progress_mark, yielded), .yields = true };
            },
        }
    }

    /// A cancel refused the store of `checkpoint`: the turn commits from it
    /// as interrupted. Copies what it keeps. The caller holds the session's
    /// write lock.
    pub fn checkpointCancelled(self: SessionSink, checkpoint: session_codec.RecoveryCheckpoint) !void {
        switch (self) {
            .none, .snapshot_store, .v2 => {},
            .journal => |journaled| try journaled.log().keepCancelledProgress(journaled.alloc(), checkpoint),
        }
    }

    /// The turn stopped at `checkpoint` for its host, which continues it
    /// later, here or in another process. Copies what it keeps. The caller
    /// holds the session's write lock.
    pub fn turnYielded(self: SessionSink, checkpoint: session_codec.RecoveryCheckpoint) !void {
        switch (self) {
            .none, .snapshot_store, .v2 => {},
            .journal => |journaled| try journaled.log().keepYielded(journaled.alloc(), checkpoint),
        }
    }

    /// A call's result, which a store that keeps `checkpoints` keeps so a
    /// crash before the next checkpoint answers the call with it. The
    /// session log keeps it with the turn's next piece. The caller holds
    /// the session's write lock.
    pub fn toolResult(self: SessionSink, result: journal_events.ToolResult) !void {
        switch (self) {
            .none, .snapshot_store, .v2 => {},
            .journal => |journaled| try journaled.log().recordToolResult(journaled.alloc(), journaled.sessionId(), result),
        }
    }

    /// The recovery record of the send that comes next, or its removal.
    /// Null when the store kept nothing.
    pub fn requestRecord(self: SessionSink, record: types.RecoveryRecordWrite) !?Unstored {
        return switch (self) {
            .none, .snapshot_store, .journal => null,
            .v2 => |log| if (try log.saveRecovery(record)) .stored else null,
        };
    }

    /// The next turn continues the turn that stopped before it, whose
    /// execution `base` holds, after `crashes` abrupt deaths; null continues
    /// nothing. The crash count is a fact every later step depends on. The
    /// caller holds the session's write lock.
    pub fn continueTurn(self: SessionSink, base: ?*const types.ExecutionMemory, crashes: u8) !Unstored {
        switch (self) {
            .none, .snapshot_store => {},
            .v2 => |log| log.setContinuesYielded(base, crashes),
            .journal => |journaled| return journaled.log().noteResumed(journaled.alloc(), journaled.sessionId(), crashes),
        }
        return .stored;
    }

    /// The person cancelled the open turn: the store marks it cancelling
    /// before fx says it is cancelled (D108). For the session log, the host
    /// asked for the turn's mark in the record `watchTurns` gave it, and this
    /// wakes the cancel marker, which marks that turn's log turn. A
    /// journal sends its mark, `turn_cancelling`, now, before the cancel
    /// flag is set, so the turn's end comes after it
    /// (`tests/tla/sdk/CancelMark.tla` `CancelledTurnNeverSent`). The caller
    /// holds the session's write lock.
    pub fn turnCancelling(self: SessionSink) !void {
        switch (self) {
            .none, .snapshot_store, .v2 => session_adapter.wakeCancelMarker(),
            .journal => |journaled| try journaled.log().noteCancelling(journaled.alloc(), journaled.sessionId()),
        }
    }

    /// Gives the store the host's record of its turns' cancels
    /// (`turnCancelling`, `Session.watchTurns`). `marks` outlives the session.
    pub fn watchTurns(self: SessionSink, marks: *session_adapter.TurnMarks) void {
        switch (self) {
            .none, .snapshot_store, .journal => {},
            .v2 => |log| log.watchTurns(marks),
        }
    }

    /// The writes that come from now on are host turn `turn`'s
    /// (`Session.turnBegins`).
    pub fn turnBegins(self: SessionSink, turn: u64) void {
        switch (self) {
            .none, .snapshot_store, .journal => {},
            .v2 => |log| log.turnBegins(turn),
        }
    }

    /// Readies a turn's commit: what the store needs from `turn` first.
    pub fn prepareTurn(self: SessionSink, turn: *types.HistoryTurn) !void {
        switch (self) {
            .none, .snapshot_store, .journal => {},
            .v2 => |log| try log.prepareTurn(turn),
        }
    }

    /// The turn ended as `turn` says.
    pub fn commitTurn(self: SessionSink, turn: types.HistoryTurn, language: types.ConversationLanguage) !void {
        switch (self) {
            .none, .snapshot_store => {},
            .v2 => |log| try log.commitTurn(turn, language),
            .journal => |journaled| try journaled.log().append(journaled.alloc(), journaled.sessionId(), .{ .turn_committed = turn }),
        }
    }

    /// `commitTurn`, with the workspace captures the turn took.
    pub fn commitTurnWithCaptures(self: SessionSink, turn: types.HistoryTurn, language: types.ConversationLanguage, capture: Session.CaptureTurn) !void {
        switch (self) {
            .none, .snapshot_store => {},
            .v2 => |log| try log.commitTurnWithCaptures(turn, language, capture),
            // A journal keeps no workspace captures.
            .journal => try self.commitTurn(turn, language),
        }
    }

    /// Whether a commit that failed with `err` may still have reached the
    /// store, so the caller keeps what the commit named.
    pub fn writeMayHaveLanded(self: SessionSink, err: anyerror) bool {
        return switch (self) {
            .none, .snapshot_store, .journal => false,
            .v2 => session_adapter.writeMayHaveLanded(err),
        };
    }

    /// The history was compacted: it now starts with `summary`, and reads
    /// as `history`, which a journal keeps whole.
    pub fn commitCompaction(
        self: SessionSink,
        summary: types.CompactedSummaryHistoryTurn,
        active_prefix: bool,
        retained_from: ?types.ContextHistoryCut,
        history: []const types.HistoryTurn,
    ) !void {
        switch (self) {
            .none, .snapshot_store => {},
            .v2 => |log| try log.commitCompaction(summary, active_prefix, retained_from),
            .journal => |journaled| try journaled.log().append(journaled.alloc(), journaled.sessionId(), .{ .history_replaced = history }),
        }
    }

    /// The open turn is dropped, for `reason`: a host left it out. A
    /// journal with no progress on record has nothing to drop.
    pub fn dropOpenTurn(self: SessionSink, reason: []const u8) !void {
        switch (self) {
            .none, .snapshot_store => {},
            .v2 => |log| try log.dropOpenTurn(reason),
            .journal => |journaled| try journaled.log().clearProgress(journaled.alloc(), journaled.sessionId()),
        }
    }

    /// A continued turn failed before it wrote anything of its own.
    pub fn endFailedContinuation(self: SessionSink) void {
        switch (self) {
            .none, .snapshot_store, .journal => {},
            .v2 => |log| log.endFailedContinuation(),
        }
    }

    /// The request a crash or a close left unfinished, to continue, or
    /// null when there is none. A journal keeps the turn a stop left
    /// instead (`takeLeftTurn`).
    pub fn interruptedRequest(self: SessionSink) !?Session.InterruptedRequest {
        return switch (self) {
            .none, .snapshot_store, .journal => null,
            .v2 => |log| try log.interruptedRequest(),
        };
    }

    // -- the session's facts ------------------------------------------------

    /// A reply's usage.
    pub fn replyUsage(self: SessionSink, usage: types.Usage) !void {
        switch (self) {
            .none, .snapshot_store, .journal => {},
            .v2 => |log| try log.recordUsage(usage),
        }
    }

    /// The status a model request's recovery shows.
    pub fn routeRecoveryStatus(self: SessionSink, status: types.RouteRecoveryStatus) !void {
        switch (self) {
            .none, .snapshot_store, .journal => {},
            .v2 => |log| try log.saveModelRecovery(status),
        }
    }

    /// A prompt's images, which the store keeps once by name.
    pub fn promptImages(self: SessionSink, alloc: Allocator, images: []types.ImageAttachment) !void {
        switch (self) {
            .none, .snapshot_store, .journal => {},
            .v2 => |log| try log.savePromptImages(alloc, images),
        }
    }

    /// The title fx generated for the session, for `history`. Whether the
    /// store took it, which it does only while no title is set.
    pub fn generatedTitle(self: SessionSink, history: []const types.HistoryTurn, title: []const u8) !bool {
        return switch (self) {
            .none, .snapshot_store, .journal => false,
            .v2 => |log| try log.installGeneratedTitle(history, title),
        };
    }

    /// A title the person chose. A generated title never replaces it.
    pub fn rename(self: SessionSink, title: []const u8) !void {
        switch (self) {
            .none, .snapshot_store, .journal => return error.SessionPersistenceUnavailable,
            .v2 => |log| try log.rename(title),
        }
    }

    /// The client's own system prompt for the session.
    pub fn clientSystemPrompt(self: SessionSink, text: []const u8) !void {
        switch (self) {
            .none, .snapshot_store, .journal => {},
            .v2 => |log| try log.setClientPrompt(text),
        }
    }

    /// The client's system prompt as the store keeps it, owned by `alloc`,
    /// or null when it has none.
    pub fn savedClientPrompt(self: SessionSink, alloc: Allocator) !?[]u8 {
        return switch (self) {
            .none, .snapshot_store, .journal => null,
            .v2 => |log| try log.clientPrompt(alloc),
        };
    }

    /// The session's preferences changed to `preferences`.
    pub fn preferencesChanged(self: SessionSink, preferences: session_codec.DurableSessionPreferences) !void {
        switch (self) {
            .none, .snapshot_store, .journal => {},
            .v2 => |log| try log.setPreferences(preferences),
        }
    }

    /// The session's preferences as the store keeps them, owned by `alloc`.
    pub fn currentPreferences(self: SessionSink, alloc: Allocator) !session_codec.DurableSessionPreferences {
        return switch (self) {
            .none, .snapshot_store, .journal => error.SessionPersistenceUnavailable,
            .v2 => |log| try log.currentPreferences(alloc),
        };
    }

    /// The client chose `change` for the session, which runs as `live`
    /// before it, and the store keeps it as the session's own choice: the
    /// session log writes it over the preferences it keeps, and a snapshot
    /// store saves the whole session with `runtime` (`takeLive`). Neither
    /// keeps a value of `live` that is not the session's own, such as the
    /// environment's model (`session_codec.runChoices`). A snapshot session
    /// never changes its provider, and a journal or no store keeps no
    /// preferences. The caller holds the session's write lock and sets the
    /// live value only once this returns, on every host.
    pub fn preferenceChosen(
        self: SessionSink,
        alloc: Allocator,
        runtime: *session_runtime.SessionRuntime,
        live: LiveSession,
        change: PreferenceChange,
    ) !void {
        switch (self) {
            .none, .journal => return error.SessionPersistenceUnavailable,
            .v2 => |log| {
                var stored = try log.currentPreferences(alloc);
                defer stored.deinit(alloc);
                // Each change writes only its own field of what the log
                // keeps, and a model only as the pair that runs: with the
                // provider the session runs on, when that provider is the
                // session's own and not the environment's. A speed writes
                // both speeds, as one fact (`withSpeedChoice`).
                var next = stored;
                switch (change) {
                    .provider => |chosen| {
                        next.provider = chosen.id;
                        next.model = @constCast(chosen.model);
                    },
                    .model => |model| next = stored.withRunChoices(session_codec.runChoices(.{
                        .provider = live.provider,
                        .model = .{ .value = model, .source = .flag },
                    })),
                    .effort => |effort| next.effort = effort,
                    .fast_mode => |fast| next = stored.withSpeedChoice(.{ .fast_mode = fast }),
                    .ultrafast_mode => |ultrafast| next = stored.withSpeedChoice(.{ .ultrafast_mode = ultrafast }),
                }
                try log.setPreferences(next);
            },
            .snapshot_store => |handle| {
                var next = live;
                switch (change) {
                    .provider => return error.SessionPersistenceUnavailable,
                    .model => |model| next.model = .{ .value = model, .source = .flag },
                    .effort => |effort| next.effort = .{ .value = effort, .source = .flag },
                    .fast_mode => |fast| next.fast_mode = .{ .value = fast, .source = .flag },
                    .ultrafast_mode => |ultrafast| next.ultrafast_mode = .{ .value = ultrafast, .source = .flag },
                }
                const speed: ?session_codec.SpeedChoice = switch (change) {
                    .fast_mode => |fast| .{ .fast_mode = fast },
                    .ultrafast_mode => |ultrafast| .{ .ultrafast_mode = ultrafast },
                    .provider, .model, .effort => null,
                };
                try saveWholeSession(handle.stored(), runtime, next, speed);
            },
        }
    }

    // -- inputs -------------------------------------------------------------

    /// The host accepted `text` as an input of `kind`, which a libfx host
    /// names `name`. The session log numbers an input with no name and
    /// returns its number. A journal keeps an input by the host's name and
    /// returns null, and keeps one with no name not at all.
    pub fn inputAccepted(self: SessionSink, text: []const u8, name: ?[]const u8, kind: journal_events.InputKind) !?u64 {
        return switch (self) {
            .none, .snapshot_store => error.SessionPersistenceUnavailable,
            // An input a libfx host names is a journal's to keep.
            .v2 => |log| if (name != null) null else try log.recordInputAccepted(text),
            .journal => |journaled| accepted: {
                const input_name = name orelse break :accepted null;
                try journaled.log().append(journaled.alloc(), journaled.sessionId(), .{ .input_accepted = .{ .id = input_name, .text = text, .kind = kind } });
                break :accepted null;
            },
        };
    }

    /// The host took back the input `input_id`. A store has nothing to take
    /// back for an id it never gave.
    pub fn inputWithdrawn(self: SessionSink, input_id: InputId) !void {
        switch (self) {
            .none, .snapshot_store => {},
            .v2 => |log| switch (input_id) {
                .numbered => |number| try log.recordInputWithdrawn(number),
                .named => {},
            },
            .journal => |journaled| switch (input_id) {
                .numbered => {},
                .named => |name| try journaled.log().append(journaled.alloc(), journaled.sessionId(), .{ .input_withdrawn = name }),
            },
        }
    }

    /// The host took back each numbered input in `ids`.
    pub fn inputsWithdrawn(self: SessionSink, ids: []const u64) !void {
        switch (self) {
            .none, .snapshot_store, .journal => {},
            .v2 => |log| try log.recordInputsWithdrawn(ids),
        }
    }

    /// Reads the numbered pending inputs page by page, or null when nothing
    /// keeps them. A journal hands its pending inputs over at its open.
    pub fn pendingInputsReader(self: SessionSink) ?session_adapter.PendingInputsReader {
        return switch (self) {
            .none, .snapshot_store, .journal => null,
            .v2 => |log| log.pendingInputsReader(),
        };
    }

    /// The next model request places the inputs named `ids`, in a store that
    /// keeps `input_placement`. The caller holds the session's write lock.
    pub fn inputsPlaced(self: SessionSink, ids: []const []const u8) !void {
        switch (self) {
            .none, .snapshot_store, .v2 => {},
            .journal => |journaled| try journaled.log().notePlaced(journaled.alloc(), ids),
        }
    }

    /// The starting turn runs the follow-up named `name`, and its first
    /// progress places it. The caller holds the session's write lock.
    pub fn followUpPlaced(self: SessionSink, name: []const u8) !void {
        switch (self) {
            .none, .snapshot_store, .v2 => {},
            .journal => |journaled| try journaled.log().placeFollowUp(journaled.alloc(), name),
        }
    }

    /// Settles the inputs the last turn took for a request that never went
    /// out, since the turn ended first. The caller holds the session's write
    /// lock; `alloc` is for scratch.
    pub fn unplacedInputsEnd(self: SessionSink, alloc: Allocator) !void {
        switch (self) {
            .none, .snapshot_store, .v2 => {},
            .journal => |journaled| try journaled.log().endUnplaced(alloc, journaled.alloc(), journaled.sessionId()),
        }
    }

    /// The follow-ups a journal held when it opened, which its host runs
    /// after any resume. The caller owns them, in the session's allocator.
    pub fn takeHeldFollowUps(self: SessionSink) []journal_events.PendingInput {
        return switch (self) {
            .none, .snapshot_store, .v2 => &.{},
            .journal => |journaled| journaled.log().takeFollowUps(),
        };
    }

    // -- the turn a stop left -------------------------------------------------
    //
    // A store that keeps `checkpoints` holds the turn a crash, a close, or a
    // yield left open until a resume takes it or a new prompt ends it. The
    // session log keeps its own (`interruptedRequest`).

    /// The turn a stop left, as the history holds it interrupted, or null.
    /// It points into the store until `dropLeftTurn`.
    pub fn leftTurn(self: SessionSink) ?types.HistoryTurn {
        return switch (self) {
            .none, .snapshot_store, .v2 => null,
            .journal => |journaled| if (journaled.log().pending_resume) |pending| pending.interruptedTurn() else null,
        };
    }

    /// Whether the host cancelled the turn a stop left: a resume ends it as
    /// cancelled and never continues it (D108).
    pub fn leftTurnCancelled(self: SessionSink) bool {
        return switch (self) {
            .none, .snapshot_store, .v2 => false,
            .journal => |journaled| journaled.log().cancel_marked,
        };
    }

    /// The turn a stop left as a new prompt in its place ends it:
    /// interrupted, or cancelled when its host cancelled it. It points into
    /// the store until `dropLeftTurn`.
    pub fn leftTurnEnded(self: SessionSink) ?types.HistoryTurn {
        var turn = self.leftTurn() orelse return null;
        if (self.leftTurnCancelled()) turn.interrupted.terminal_reason = .cancelled;
        return turn;
    }

    /// The calls the turn a stop left had running and recorded no result
    /// for, which its host may have the resume run again. Borrowed from the
    /// store.
    pub fn leftRunningCalls(self: SessionSink) []const types.ToolCall {
        return switch (self) {
            .none, .snapshot_store, .v2 => &.{},
            .journal => |journaled| journaled.log().ambiguousCalls(),
        };
    }

    /// What a resume of the turn a stop left continues from (`takeLeftTurn`).
    pub const LeftTurn = struct {
        /// Owned by the allocator `takeLeftTurn` was given.
        checkpoint: session_codec.RecoveryCheckpoint,
        /// The step whose calls a rerun answers, when the stop left calls
        /// running.
        answered_step: ?usize,
        /// The turn stopped for its host, not in a crash.
        yielded: bool,
        /// The deaths the turn counted before this stop.
        crashes: u8,
    };

    /// Takes the turn a stop left, to resume it: the checkpoint it continues
    /// from, with the inputs it accepted and never placed, which its first
    /// progress places. Null when no turn was left. The caller holds the
    /// session's write lock.
    pub fn takeLeftTurn(self: SessionSink, alloc: Allocator) !?LeftTurn {
        switch (self) {
            .none, .snapshot_store, .v2 => return null,
            .journal => |journaled| {
                const log = journaled.log();
                const pending = log.pending_resume orelse return null;
                const inputs = log.takePendingInputs();
                defer journal_events.freePendingInputs(journaled.alloc(), inputs);
                var checkpoint = try libfx_journal.resumeCheckpoint(alloc, pending, inputs, log.pending_resume_yielded);
                errdefer checkpoint.deinit(alloc);
                const ids = try alloc.alloc([]const u8, inputs.len);
                defer alloc.free(ids);
                for (inputs, ids) |input, *name| name.* = input.id;
                try log.notePlaced(journaled.alloc(), ids);
                return .{
                    .checkpoint = checkpoint,
                    .answered_step = log.pending_resume_answered,
                    .yielded = log.pending_resume_yielded,
                    .crashes = log.pending_resume_crashes,
                };
            },
        }
    }

    /// A cancel refused the store of the resume's mark (`continueTurn`): the
    /// resume's count is stored with the turn's next progress instead. The
    /// caller holds the session's write lock.
    pub fn resumeStoreRefused(self: SessionSink) void {
        switch (self) {
            .none, .snapshot_store, .v2 => {},
            .journal => |journaled| journaled.log().storeResumedWithNextProgress(),
        }
    }

    /// Withdraws the inputs the turn a stop left accepted and never placed,
    /// as a cancel hands back a running turn's, and returns how many. The
    /// caller holds the session's write lock.
    pub fn withdrawLeftInputs(self: SessionSink) !usize {
        switch (self) {
            .none, .snapshot_store, .v2 => return 0,
            .journal => |journaled| {
                const inputs = journaled.log().takePendingInputs();
                defer journal_events.freePendingInputs(journaled.alloc(), inputs);
                for (inputs) |input| try self.inputWithdrawn(.{ .named = input.id });
                return inputs.len;
            },
        }
    }

    /// Forgets the turn a stop left, once a resume took it or a new prompt
    /// ended it.
    pub fn dropLeftTurn(self: SessionSink) void {
        switch (self) {
            .none, .snapshot_store, .v2 => {},
            .journal => |journaled| journaled.log().dropPendingResume(journaled.alloc()),
        }
    }

    // -- what a store that keeps checkpoints holds of the running turn --------

    /// The next turn's clock stops it at `yield_at_ms`, and its first
    /// progress records the host's `turn_id` for it; a resumed turn keeps the
    /// id it started with. The caller holds the session's write lock.
    pub fn turnStarting(self: SessionSink, turn_id: ?[]const u8, yield_at_ms: ?i64) void {
        switch (self) {
            .none, .snapshot_store, .v2 => {},
            .journal => |journaled| {
                journaled.log().startYieldClock(yield_at_ms);
                journaled.log().nameNextTurn(turn_id);
            },
        }
    }

    /// The host's id for the open turn, or null. Borrowed from the store.
    pub fn openTurnId(self: SessionSink) ?[]const u8 {
        return switch (self) {
            .none, .snapshot_store, .v2 => null,
            .journal => |journaled| journaled.log().open_turn_id.slice(),
        };
    }

    /// The running turn ended with no history entry: its progress is
    /// cleared, since a resume is for turns a stopped process left open, and
    /// the inputs it took and never placed are settled. The caller holds the
    /// session's write lock; `alloc` is for scratch.
    pub fn turnEndedUncommitted(self: SessionSink, alloc: Allocator) !void {
        switch (self) {
            .none, .snapshot_store, .v2 => {},
            .journal => |journaled| {
                const log = journaled.log();
                if (log.progress_open) {
                    debug_trace.logf("session", "event=libfx_journal_turn_closed reason=ended_without_commit", .{});
                    try self.dropOpenTurn("ended_without_commit");
                }
                try log.endUnplaced(alloc, journaled.alloc(), journaled.sessionId());
                if (log.takeCancelledProgress()) |checkpoint| {
                    var unused = checkpoint;
                    unused.deinit(journaled.alloc());
                }
            },
        }
    }

    /// The checkpoint whose store a cancel refused, while the turn it holds
    /// is still open: the turn commits from it as interrupted. Owned by the
    /// session's allocator. The caller holds the session's write lock.
    pub fn takeCancelledCheckpoint(self: SessionSink) ?session_codec.RecoveryCheckpoint {
        switch (self) {
            .none, .snapshot_store, .v2 => return null,
            .journal => |journaled| {
                var checkpoint = journaled.log().takeCancelledProgress() orelse return null;
                if (!journaled.log().progress_open) {
                    checkpoint.deinit(journaled.alloc());
                    return null;
                }
                return checkpoint;
            },
        }
    }

    /// The host stored the prompt image `image` under `name` before it sent
    /// it, so the store's events name it instead of holding its bytes.
    pub fn promptImageStored(self: SessionSink, image: types.ImageAttachment, name: session_codec.ImageName) Allocator.Error!void {
        switch (self) {
            .none, .snapshot_store, .v2 => {},
            .journal => |journaled| try journaled.log().noteStoredImage(journaled.alloc(), image, name),
        }
    }

    /// A turn entered `history` (owned by `alloc`), so the session's images
    /// older than its image window give up their bytes and keep their names.
    pub fn historyWindowMoved(self: SessionSink, alloc: Allocator, history: []types.HistoryTurn) Allocator.Error!void {
        switch (self) {
            .none, .snapshot_store, .v2 => {},
            .journal => |journaled| try journaled.log().dropOutsideWindow(alloc, alloc, history),
        }
    }

    /// A snapshot of the session for its host to store, when it is at a
    /// point one can stand for; `.none` for a store that takes none. The
    /// caller holds the session's write lock.
    pub fn snapshot(self: SessionSink, alloc: Allocator, runtime: *const session_runtime.SessionRuntime, meta: checkpoint_codec.Meta) !Snapshot {
        return switch (self) {
            .none, .snapshot_store, .v2 => .none,
            .journal => |journaled| try journaled.log().snapshot(alloc, runtime, meta),
        };
    }

    /// The host has a snapshot that carries the open turn (`snapshot`). The
    /// caller holds the session's write lock.
    pub fn snapshotSent(self: SessionSink) void {
        switch (self) {
            .none, .snapshot_store, .v2 => {},
            .journal => |journaled| journaled.log().noteOpenTurnSnapshot(),
        }
    }

    /// Opens a libfx journal from the events and snapshot its host stored,
    /// as this session's store, which owns it from then on. A session with a
    /// store takes none: a libfx session has none until its journal opens,
    /// and opens one. `session_alloc` owns the journal; `session_id` lives as
    /// long as the session. The caller owns the result's `checkpoint_meta`
    /// in `alloc`.
    pub fn openJournal(
        self: *SessionSink,
        alloc: Allocator,
        session_alloc: Allocator,
        session_id: []const u8,
        wire: JournalWire,
        runtime: *session_runtime.SessionRuntime,
        events_json: []const u8,
        snapshot_json: ?[]const u8,
        inputs_durable: bool,
        images: *session_codec.ImageResolver,
        image_store: bool,
        window: session_codec.ImageWindow,
    ) !JournalOpened {
        if (self.hasStore()) return error.SessionHasStore;
        var opened_journal, const opened = try libfx_journal.open(alloc, session_alloc, wire, runtime, events_json, snapshot_json, inputs_durable, images, image_store, window);
        const journaled = session_alloc.create(Journaled) catch |err| {
            opened_journal.deinit(session_alloc);
            opened.checkpoint_meta.free(alloc);
            return err;
        };
        journaled.* = .{ .log = opened_journal, .alloc = session_alloc, .session_id = session_id };
        self.* = .{ .journal = JournalHandle.of(journaled) };
        return opened;
    }

    /// A new journal with no events on `wire`, as this session's store, for
    /// the host connection's tests.
    pub fn openJournalForTest(self: *SessionSink, session_alloc: Allocator, session_id: []const u8, wire: JournalWire, inputs_durable: bool) !void {
        if (self.hasStore()) return error.SessionHasStore;
        const journaled = try session_alloc.create(Journaled);
        journaled.* = .{ .log = .{ .wire = wire, .inputs_durable = inputs_durable }, .alloc = session_alloc, .session_id = session_id };
        self.* = .{ .journal = JournalHandle.of(journaled) };
    }

    /// The journal of a journal case, untyped, for a test host in `src/core`
    /// that checks the journal's own state: only a file that imports
    /// `libfx_journal.zig` can use it, and only a test build can call it.
    pub fn journalForTest(self: SessionSink) *anyopaque {
        if (comptime !builtin.is_test) @compileError("journalForTest is for tests only");
        return switch (self) {
            .journal => |journaled| journaled.log(),
            .none, .v2, .snapshot_store => unreachable,
        };
    }

    // -- the whole session ----------------------------------------------------
    //
    // A wasm host's snapshot store keeps a session as one snapshot, which each
    // save writes again whole and names the revision the last save returned.
    // These calls reach the host through the door its connection gives, and
    // fail with no door: only fx-core.wasm's entry gives one.

    /// A new session in a wasm host's snapshot store, saved first as `state`,
    /// as its sink. The sink owns `state` once this returns; on an error the
    /// caller still does. `alloc` owns the store's state from then on.
    pub fn createSnapshot(alloc: Allocator, door: ?*const SnapshotDoor, state: session_codec.DurableSessionState) !SessionSink {
        const host = door orelse return error.SessionStoreUnavailable;
        const stored = try alloc.create(SnapshotStored);
        errdefer alloc.destroy(stored);
        const revision = try host.wire().commit_fn(alloc, state, null);
        stored.* = .{ .state = state, .revision = revision, .alloc = alloc, .door = host };
        return .{ .snapshot_store = SnapshotHandle.of(stored) };
    }

    /// The session `session_id` from a wasm host's snapshot store, as its
    /// sink, or null when the host has no such session.
    pub fn loadSnapshot(alloc: Allocator, door: ?*const SnapshotDoor, session_id: []const u8) !?SessionSink {
        const host = door orelse return error.SessionStoreUnavailable;
        var loaded = (try host.wire().load_fn(alloc, session_id)) orelse return null;
        errdefer loaded.deinit(alloc);
        const stored = try alloc.create(SnapshotStored);
        stored.* = .{ .state = loaded.state, .revision = loaded.revision, .alloc = alloc, .door = host };
        return .{ .snapshot_store = SnapshotHandle.of(stored) };
    }

    /// A session in the snapshot store behind `door` that no save wrote yet,
    /// as its sink, for the host connection's tests. The sink owns `state`
    /// once this returns; on an error the caller still does.
    pub fn snapshotForTest(alloc: Allocator, door: *const SnapshotDoor, state: session_codec.DurableSessionState) !SessionSink {
        const stored = try alloc.create(SnapshotStored);
        stored.* = .{ .state = state, .revision = null, .alloc = alloc, .door = door };
        return .{ .snapshot_store = SnapshotHandle.of(stored) };
    }

    /// The sessions a wasm host's snapshot store keeps, owned by `alloc`.
    pub fn listSnapshots(alloc: Allocator, door: ?*const SnapshotDoor) ![]SnapshotListed {
        const host = door orelse return error.SessionStoreUnavailable;
        return host.wire().list_fn(alloc);
    }

    /// Removes the session `session_id` from a wasm host's snapshot store.
    pub fn removeSnapshot(door: ?*const SnapshotDoor, session_id: []const u8) !void {
        const host = door orelse return error.SessionStoreUnavailable;
        return host.wire().remove_fn(session_id);
    }

    /// The session as a snapshot store's last save wrote it, or null for
    /// another store. It points into the store until the next save.
    pub fn savedSnapshot(self: SessionSink) ?*const session_codec.DurableSessionState {
        return switch (self) {
            .none, .v2, .journal => null,
            .snapshot_store => |handle| &handle.stored().state,
        };
    }

    /// When a snapshot store's last save says the session changed, or null
    /// for another store.
    pub fn wholeSessionSavedMs(self: SessionSink) ?i64 {
        return switch (self) {
            .none, .v2, .journal => null,
            .snapshot_store => |handle| handle.stored().state.updated_at_ms,
        };
    }

    /// The session changed: a snapshot store saves it again whole, with
    /// `runtime`'s history, permissions, and language, and the preferences
    /// it keeps after `live`'s choices (`takeLive`). Another store keeps no
    /// whole session. The caller holds the session's write lock.
    pub fn wholeSessionChanged(self: SessionSink, runtime: *session_runtime.SessionRuntime, live: LiveSession) !void {
        const stored = switch (self) {
            .none, .v2, .journal => return error.SessionPersistenceUnavailable,
            .snapshot_store => |handle| handle.stored(),
        };
        try saveWholeSession(stored, runtime, live, null);
    }

    /// The history was compacted to `history`, which `runtime` takes after
    /// this: a snapshot store saves the session again whole with it, as
    /// `wholeSessionChanged` does. Another store keeps no whole session and
    /// saves nothing. The caller holds the session's write lock.
    pub fn wholeSessionCompacted(
        self: SessionSink,
        runtime: *session_runtime.SessionRuntime,
        history: []const types.HistoryTurn,
        live: LiveSession,
    ) !void {
        const stored = switch (self) {
            .none, .v2, .journal => return,
            .snapshot_store => |handle| handle.stored(),
        };
        const alloc = stored.alloc;
        var next = try stored.state.dupe(alloc);
        var next_owned = true;
        defer if (next_owned) next.deinit(alloc);
        const compacted = try session_runtime.snapshotOwnedContextHistory(alloc, history, 0, 0);
        types.freeHistoryTurnSlice(alloc, next.history);
        next.history = compacted;
        try takeLive(alloc, &next, runtime, live);
        try saveWhole(stored, next);
        next_owned = false;
    }

    // -- reads --------------------------------------------------------------

    /// Visits the saved history, oldest turn first. When a damaged line
    /// stops the read, the turns of `held`, the history in memory, that come
    /// after it follow, and it returns true
    /// (`session_adapter.Session.visitHistoryWithHeld`).
    pub fn visitHistoryWithHeld(self: SessionSink, alloc: Allocator, held: []const types.HistoryTurn, visitor: anytype) !bool {
        return switch (self) {
            .none, .snapshot_store, .journal => error.SessionPersistenceUnavailable,
            .v2 => |log| try log.visitHistoryWithHeld(alloc, held, visitor),
        };
    }

    // -- history pages (`src/acp/history_pages.zig`) ------------------------

    /// Whether the store reads its history back a page at a time.
    pub fn readsHistoryPages(self: SessionSink) bool {
        return switch (self) {
            .none, .journal, .snapshot_store => false,
            .v2 => true,
        };
    }

    /// Where the history page that ends before `before`, or at the newest
    /// line when null, begins.
    pub fn historyPageStart(self: SessionSink, before: ?session_adapter.LogCursor) !Session.PageStart {
        return switch (self) {
            .none, .journal, .snapshot_store => error.SessionPersistenceUnavailable,
            .v2 => |log| try log.historyPageStart(before),
        };
    }

    /// Whether `at` is a line a history page can begin at.
    pub fn isHistoryPageStart(self: SessionSink, at: session_adapter.LogCursor) !bool {
        return switch (self) {
            .none, .journal, .snapshot_store => error.SessionPersistenceUnavailable,
            .v2 => |log| try log.isHistoryPageStart(at),
        };
    }

    /// Visits the saved history from `from`, or from the start when null, up
    /// to the line at `stop_offset`. Returns whether a damaged line stopped
    /// it first.
    pub fn visitHistoryRange(self: SessionSink, alloc: Allocator, from: ?session_adapter.LogCursor, stop_offset: ?u64, visitor: anytype) !bool {
        return switch (self) {
            .none, .journal, .snapshot_store => error.SessionPersistenceUnavailable,
            .v2 => |log| try log.visitHistoryRange(alloc, from, stop_offset, visitor),
        };
    }

    /// The newest line, where a paged load's pages end: none yet for a new
    /// session no turn has written, or damaged when it can't be read.
    pub fn historyEnd(self: SessionSink) !Session.HistoryEnd {
        return switch (self) {
            .none, .journal, .snapshot_store => error.SessionPersistenceUnavailable,
            .v2 => |log| try log.historyEnd(),
        };
    }

    /// Whether the line `at` names is still there, with its seq.
    pub fn hasHistoryLine(self: SessionSink, at: session_adapter.LogCursor) !bool {
        return switch (self) {
            .none, .journal, .snapshot_store => error.SessionPersistenceUnavailable,
            .v2 => |log| try log.hasHistoryLine(at),
        };
    }

    /// What the store says of the session, or null when nothing keeps it.
    pub fn info(self: SessionSink, alloc: Allocator) !?Session.Info {
        return switch (self) {
            .none, .snapshot_store, .journal => null,
            .v2 => |log| try log.info(alloc),
        };
    }

    /// The session as a reopen restores it.
    pub fn durableState(self: SessionSink, alloc: Allocator, workspace: []const u8) !session_adapter.Resumed {
        return switch (self) {
            .none, .snapshot_store, .journal => error.SessionPersistenceUnavailable,
            .v2 => |log| try log.durableState(alloc, workspace),
        };
    }

    /// The capability that lets the session's children and artifacts reach
    /// its folder.
    pub fn childCapability(self: SessionSink) !*session_child_store.SessionChildCapability {
        return switch (self) {
            .none, .snapshot_store, .journal => error.SessionPersistenceUnavailable,
            .v2 => |log| try log.childCapability(),
        };
    }

    // -- what other modules keep in the store -------------------------------

    /// The tool identities shown for replay, as the store keeps them (D46),
    /// owned by `alloc`; empty when it keeps none.
    pub fn restoreToolIdentities(self: SessionSink, alloc: Allocator) Allocator.Error!tool_call_identities.Record {
        return switch (self) {
            .none, .snapshot_store, .journal => .{},
            .v2 => |log| try tool_call_identities.restore(alloc, log),
        };
    }

    /// Where the tool identities shown for replay are kept (D46).
    pub fn toolIdentityTarget(self: SessionSink) tool_call_identities.Target {
        return switch (self) {
            .none, .snapshot_store, .journal => .none,
            .v2 => |log| .{ .v2 = log },
        };
    }

    /// The log a workspace capture writes into, or null when the store
    /// keeps no captures.
    pub fn captureLog(self: SessionSink) ?*Session {
        return switch (self) {
            .none, .snapshot_store, .journal => null,
            .v2 => |log| log,
        };
    }

    /// The log that keeps the session's subagents (D22), or null when the
    /// store keeps none.
    pub fn childLog(self: SessionSink) ?*Session {
        return switch (self) {
            .none, .snapshot_store, .journal => null,
            .v2 => |log| log,
        };
    }
};

/// Puts into `next`, a whole session about to be saved, what the live session
/// holds beside its history: `runtime`'s permissions and language, the time,
/// and the preferences the session keeps after `live`'s own choices, through
/// the same rule every host keeps a run's choices by
/// (`session_codec.runChoices`). Its history starts the context.
fn takeLive(alloc: Allocator, next: *session_codec.DurableSessionState, runtime: *session_runtime.SessionRuntime, live: LiveSession) !void {
    const permission_state = try runtime.snapshotPermissionState(alloc);
    next.permission_state.deinit(alloc);
    next.permission_state = permission_state;
    next.context_history_start = 0;
    next.conversation_language = runtime.languageSnapshot();
    next.updated_at_ms = live.now_ms;
    const choices = session_codec.runChoices(.{
        // A model the session chose is kept only with a provider that
        // outlives the run: not the environment's.
        .provider = live.provider,
        .model = live.model,
        .effort = live.effort,
        .fast_mode = live.fast_mode,
        .ultrafast_mode = live.ultrafast_mode,
    });
    // Borrows a chosen model from `live` until it is copied.
    const kept = next.preferences.withRunChoices(choices);
    const model = try alloc.dupe(u8, kept.model);
    alloc.free(next.preferences.model);
    next.preferences = kept;
    next.preferences.model = model;
}

/// Saves the whole session with `runtime`'s history and `live`'s choices.
/// For a speed the client chose (`speed`), the saved speeds are first the
/// session's own pair with that choice (`withSpeedChoice`), so both change
/// together, as the session log saves them.
fn saveWholeSession(stored: *SnapshotStored, runtime: *session_runtime.SessionRuntime, live: LiveSession, speed: ?session_codec.SpeedChoice) !void {
    const alloc = stored.alloc;
    var next = try stored.state.dupe(alloc);
    var next_owned = true;
    defer if (next_owned) next.deinit(alloc);
    const history = try runtime.snapshotHistory(alloc);
    types.freeHistoryTurnSlice(alloc, next.history);
    next.history = history;
    if (speed) |choice| next.preferences = next.preferences.withSpeedChoice(choice);
    try takeLive(alloc, &next, runtime, live);
    try saveWhole(stored, next);
    next_owned = false;
}

/// Saves `next` as the whole session in place of `stored`'s last save, naming
/// that save's revision. `stored` owns `next` once this returns; on an error
/// it keeps its last save, and the caller still owns `next`.
fn saveWhole(stored: *SnapshotStored, next: session_codec.DurableSessionState) !void {
    const alloc = stored.alloc;
    const revision = try stored.door.wire().commit_fn(alloc, next, stored.revision);
    if (stored.revision) |old| alloc.free(old);
    stored.revision = revision;
    stored.state.deinit(alloc);
    stored.state = next;
}

/// A journal wire for the tests: keeps the params of every append, and counts
/// each wait for the host's store.
const TestWire = struct {
    appended: std.ArrayList(u8) = .empty,
    stores: usize = 0,

    fn wire(self: *TestWire) libfx_journal.Wire {
        return .{ .context = self, .append_fn = append, .flush_fn = flush };
    }

    fn append(raw: *anyopaque, _: Allocator, params_json: []const u8) !void {
        const self: *TestWire = @ptrCast(@alignCast(raw));
        try self.appended.appendSlice(std.testing.allocator, params_json);
        try self.appended.append(std.testing.allocator, '\n');
    }

    fn flush(raw: *anyopaque, _: Allocator, session_id: []const u8) !void {
        const self: *TestWire = @ptrCast(@alignCast(raw));
        try std.testing.expectEqualStrings("session-1", session_id);
        self.stores += 1;
    }

    /// How many appended events have the type `kind`.
    fn count(self: *const TestWire, comptime kind: []const u8) usize {
        return std.mem.count(u8, self.appended.items, "\"type\":\"" ++ kind ++ "\"");
    }
};

fn testJournalSink(alloc: Allocator, wire: *TestWire) !SessionSink {
    const journaled = try alloc.create(Journaled);
    journaled.* = .{ .log = .{ .wire = wire.wire() }, .alloc = alloc, .session_id = "session-1" };
    return .{ .journal = JournalHandle.of(journaled) };
}

test "a journal sink keeps turns, their calls and checkpoints, and inputs and their places, and gives no id of its own" {
    const alloc = std.testing.allocator;
    var wire: TestWire = .{};
    defer wire.appended.deinit(alloc);
    const sink = try testJournalSink(alloc, &wire);
    defer sink.close();
    for (std.enums.values(Fact)) |fact| {
        try std.testing.expectEqual(fact == .turns or fact == .turn_pieces or fact == .checkpoints or fact == .inputs or fact == .input_placement, sink.keeps(fact));
    }
    try std.testing.expectEqual(@as(?[]const u8, null), sink.id());
    try std.testing.expect(sink.hasStore());
    try std.testing.expect(!(SessionSink{ .none = {} }).hasStore());
}

test "a snapshot sink keeps only the whole session, as the session's one store, and reads what its last save wrote" {
    const alloc = std.testing.allocator;
    const state: session_codec.DurableSessionState = .{
        .id = try alloc.dupe(u8, "snapshot-1"),
        .origin_workspace_root = try alloc.dupe(u8, "/workspace"),
        .workspace_root = try alloc.dupe(u8, "/workspace"),
        .created_at_ms = 1,
        .updated_at_ms = 2,
        .conversation_language = types.ConversationLanguage.default(),
        .preferences = .{ .model = try alloc.dupe(u8, "openai/test"), .effort = .auto, .fast_mode = false },
        .history = try alloc.alloc(types.HistoryTurn, 0),
        .total_input_tokens = 0,
        .total_output_tokens = 0,
    };
    const NoSaves = struct {
        fn commit(_: Allocator, _: session_codec.DurableSessionState, _: ?[]const u8) anyerror![]u8 {
            return error.TestUnexpectedResult;
        }
    };
    var sink = try SessionSink.snapshotForTest(alloc, snapshotDoorForTest(NoSaves.commit), state);
    defer sink.close();
    for (std.enums.values(Fact)) |fact| {
        try std.testing.expectEqual(fact == .whole_session, sink.keeps(fact));
    }
    try std.testing.expectEqual(@as(?[]const u8, null), sink.id());
    try std.testing.expectEqualStrings("snapshot-1", sink.traceId());
    try std.testing.expectEqual(@as(?i64, 2), sink.wholeSessionSavedMs());
    try std.testing.expectEqualStrings("openai/test", sink.savedSnapshot().?.preferences.model);
    // A session takes one store: no journal opens beside its snapshot.
    try std.testing.expect(sink.hasStore());
    var wire: TestWire = .{};
    defer wire.appended.deinit(alloc);
    try std.testing.expectError(error.SessionHasStore, sink.openJournalForTest(alloc, "snapshot-1", wire.wire(), false));
    try std.testing.expect(sink.keeps(.whole_session));
    // Another store keeps no whole session, and reads none.
    const none: SessionSink = .none;
    try std.testing.expectEqual(@as(?*const session_codec.DurableSessionState, null), none.savedSnapshot());
    try std.testing.expectEqual(@as(?i64, null), none.wholeSessionSavedMs());
}

test "a session log keeps each preference the client chose, and never the environment's model or provider beside it" {
    if (comptime !runtime_profile.host.durable_sessions) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const home = try @import("../shared/io.zig").dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    var store = try session_adapter.Store.open(alloc, home);
    defer store.deinit(alloc);
    var settings_model = "openai/settings-model".*;
    const sink = try SessionSink.createLog(alloc, &store, "/w", .acp, .{
        .preferences = .{ .model = &settings_model, .effort = .auto, .fast_mode = false },
        .language = types.ConversationLanguage.default(),
        .permission_state = .{},
    });
    defer sink.close();
    var runtime = session_runtime.SessionRuntime.init(4);
    defer runtime.deinit(alloc);
    const Kept = struct {
        fn expect(log: SessionSink, provider: model_provider.ProviderId, model: []const u8, effort: types.ReasoningEffort) !void {
            var kept = try log.currentPreferences(std.testing.allocator);
            defer kept.deinit(std.testing.allocator);
            try std.testing.expect(kept.provider.eql(provider));
            try std.testing.expectEqualStrings(model, kept.model);
            try std.testing.expect(kept.effort.eql(effort));
        }
    };
    // The session runs on FX_MODEL, which an effort change does not keep.
    var live: LiveSession = .{
        .provider = .{ .value = .gateway, .source = .session },
        .model = .{ .value = "openai/env-model", .source = .env },
        .effort = .{ .value = .auto, .source = .session },
        .fast_mode = .{ .value = false, .source = .session },
        .ultrafast_mode = .{ .value = false, .source = .session },
        .now_ms = 1,
    };
    try sink.preferenceChosen(alloc, &runtime, live, .{ .effort = .literal("high") });
    try Kept.expect(sink, .gateway, "openai/settings-model", .literal("high"));
    // A model the client picks on the session's own provider is kept.
    try sink.preferenceChosen(alloc, &runtime, live, .{ .model = "openai/picked" });
    try Kept.expect(sink, .gateway, "openai/picked", .literal("high"));
    // On FX_PROVIDER's provider it is not: the log keeps the pair it had.
    live.provider = .{ .value = .codex, .source = .env };
    try sink.preferenceChosen(alloc, &runtime, live, .{ .model = "gpt-env-provider" });
    try Kept.expect(sink, .gateway, "openai/picked", .literal("high"));
    // A provider the client picks is kept with its model.
    try sink.preferenceChosen(alloc, &runtime, live, .{ .provider = .{ .id = .codex, .model = "gpt-chosen" } });
    try Kept.expect(sink, .codex, "gpt-chosen", .literal("high"));
}

test "a session log keeps Fast and Ultrafast as their own field, and never the environment's model beside them" {
    if (comptime !runtime_profile.host.durable_sessions) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const home = try @import("../shared/io.zig").dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    var store = try session_adapter.Store.open(alloc, home);
    defer store.deinit(alloc);
    var settings_model = "openai/settings-model".*;
    const sink = try SessionSink.createLog(alloc, &store, "/w", .acp, .{
        .preferences = .{ .model = &settings_model, .effort = .auto, .fast_mode = false },
        .language = types.ConversationLanguage.default(),
        .permission_state = .{},
    });
    defer sink.close();
    var runtime = session_runtime.SessionRuntime.init(4);
    defer runtime.deinit(alloc);
    // The session runs on FX_MODEL, with an effort the log does not keep.
    const live: LiveSession = .{
        .provider = .{ .value = .gateway, .source = .session },
        .model = .{ .value = "openai/env-model", .source = .env },
        .effort = .{ .value = .literal("high"), .source = .session },
        .fast_mode = .{ .value = false, .source = .session },
        .ultrafast_mode = .{ .value = false, .source = .session },
        .now_ms = 1,
    };
    try sink.preferenceChosen(alloc, &runtime, live, .{ .fast_mode = true });
    {
        var kept = try sink.currentPreferences(alloc);
        defer kept.deinit(alloc);
        try std.testing.expectEqualStrings("openai/settings-model", kept.model);
        try std.testing.expect(kept.effort.eql(.auto));
        try std.testing.expect(kept.fast_mode);
    }
    try sink.preferenceChosen(alloc, &runtime, live, .{ .ultrafast_mode = true });
    var kept = try sink.currentPreferences(alloc);
    defer kept.deinit(alloc);
    try std.testing.expectEqualStrings("openai/settings-model", kept.model);
    try std.testing.expect(kept.effort.eql(.auto));
    try std.testing.expect(kept.ultrafast_mode);
}

test "a journal sink writes each fact as its journal event, and its store waits for the host" {
    const alloc = std.testing.allocator;
    var wire: TestWire = .{};
    defer wire.appended.deinit(alloc);
    const sink = try testJournalSink(alloc, &wire);
    defer sink.close();
    const journal = sink.journal.log();

    // Inputs: the host's names, and nothing for an input with none.
    try std.testing.expectEqual(@as(?u64, null), try sink.inputAccepted("steer", "in-1", .steer));
    try std.testing.expectEqual(@as(?u64, null), try sink.inputAccepted("unnamed", null, .steer));
    try sink.inputWithdrawn(.{ .named = "in-1" });
    try sink.inputWithdrawn(.{ .numbered = 7 });
    try std.testing.expectEqual(@as(usize, 1), wire.count("input_accepted"));
    try std.testing.expectEqual(@as(usize, 1), wire.count("input_withdrawn"));
    try std.testing.expect(std.mem.find(u8, wire.appended.items, "unnamed") == null);

    // The crash count is a barrier: its mark waits for the host's store.
    const mark = try sink.continueTurn(null, 2);
    try std.testing.expectEqual(Unstored{ .journal = 3 }, mark);
    try std.testing.expectEqual(@as(usize, 0), wire.stores);
    try sink.store(mark);
    try std.testing.expectEqual(@as(usize, 1), wire.stores);
    try sink.store(.stored);
    try std.testing.expectEqual(@as(usize, 1), wire.stores);

    // The cancel mark goes only while a progress is on record.
    try sink.turnCancelling();
    try std.testing.expectEqual(@as(usize, 0), wire.count("turn_cancelling"));
    journal.progress_open = true;
    try sink.turnCancelling();
    try std.testing.expectEqual(@as(usize, 1), wire.count("turn_cancelling"));
    try std.testing.expect(journal.cancel_marked);

    // The turn's end, a compaction, and a dropped turn.
    var summary = "summary".*;
    const turn: types.HistoryTurn = .{ .compacted_summary = .{ .summary = &summary, .removed_turn_count = 0, .compaction_count = 1 } };
    try sink.commitTurn(turn, types.ConversationLanguage.default());
    try std.testing.expectEqual(@as(usize, 1), wire.count("turn_committed"));
    try std.testing.expect(!journal.cancel_marked);
    try sink.commitCompaction(turn.compacted_summary, false, null, &.{turn});
    try std.testing.expectEqual(@as(usize, 1), wire.count("history_replaced"));
    try sink.dropOpenTurn("ended_without_commit");
    try std.testing.expectEqual(@as(usize, 0), wire.count("turn_progress_cleared"));
    journal.progress_open = true;
    try sink.dropOpenTurn("ended_without_commit");
    try std.testing.expectEqual(@as(usize, 1), wire.count("turn_progress_cleared"));

    // A fact the journal does not keep writes nothing.
    const before = wire.appended.items.len;
    var model = "m".*;
    try sink.replyUsage(.{});
    try sink.preferencesChanged(.{ .model = &model, .effort = .auto, .fast_mode = false });
    try std.testing.expectEqual(before, wire.appended.items.len);
}

test "the later of two marks is the one whose store covers both" {
    try std.testing.expectEqual(@as(?Unstored, null), Unstored.later(null, null));
    try std.testing.expectEqual(@as(?Unstored, .{ .journal = 4 }), Unstored.later(.{ .journal = 4 }, .{ .journal = 2 }));
    try std.testing.expectEqual(@as(?Unstored, .{ .journal = 4 }), Unstored.later(.{ .journal = 2 }, .{ .journal = 4 }));
    try std.testing.expectEqual(@as(?Unstored, .{ .journal = 2 }), Unstored.later(null, .{ .journal = 2 }));
    try std.testing.expectEqual(@as(?Unstored, .stored), Unstored.later(.stored, null));
}

/// The lines of `source` above its top-level tests that name a field `.v2`:
/// a read, a write or its address. A struct literal that sets the field
/// (`.{ .v2 = log }`) makes a sink, so it is not counted. Zig's own parser
/// reads the file, so a test between two functions is skipped and a
/// comment is never counted.
fn namedLogFields(alloc: Allocator, source: [:0]const u8, found: *std.ArrayList(usize)) !void {
    var tree = try std.zig.Ast.parse(alloc, source, .{ .mode = .zig });
    defer tree.deinit(alloc);
    for (tree.rootDecls()) |decl| {
        if (tree.nodeTag(decl) == .test_decl) continue;
        var token = tree.firstToken(decl);
        while (token < tree.lastToken(decl)) : (token += 1) {
            if (tree.tokenTag(token) != .period or tree.tokenTag(token + 1) != .identifier) continue;
            if (!std.mem.eql(u8, tree.tokenSlice(token + 1), "v2")) continue;
            if (setsLiteralField(tree, token)) continue;
            try found.append(alloc, tree.tokenLocation(0, token).line + 1);
        }
    }
}

/// Whether the field name at `period` is set in a struct literal: it opens
/// the literal or follows a comma in it, and `=` follows it.
fn setsLiteralField(tree: std.zig.Ast, period: std.zig.Ast.TokenIndex) bool {
    if (period == 0 or tree.tokenTag(period + 2) != .equal) return false;
    return switch (tree.tokenTag(period - 1)) {
        .l_brace, .comma => true,
        else => false,
    };
}

test "a field named v2 is found above the tests when it is read, written or taken, but not in a literal that sets it" {
    const alloc = std.testing.allocator;
    var found: std.ArrayList(usize) = .empty;
    defer found.deinit(alloc);
    try namedLogFields(alloc,
        \\fn a(s: anytype) void {
        \\    s.sink.v2.close();
        \\    // s.v2.close();
        \\    _ = .{ .v2 = s };
        \\    _ = .{ .id = 1, .v2 = s };
        \\}
        \\test "x" {
        \\    s.v2.close();
        \\}
        \\fn b(s: anytype, other: anytype) void {
        \\    if (s.v2) |log| log.close();
        \\    s.sink.v2 = other;
        \\    const held = &s.sink.v2;
        \\    _ = held;
        \\    s.sink = .{
        \\        .v2 = other,
        \\    };
        \\}
    , &found);
    try std.testing.expectEqualSlices(usize, &.{ 2, 11, 12, 13 }, found.items);
}

/// Calls `visit` with each Zig file under `sub_path` of the source tree, in
/// its folders too, and returns how many it visited. Set by `zig build test`.
fn visitSources(alloc: Allocator, sub_path: []const u8, context: anytype, comptime visit: fn (@TypeOf(context), []const u8, [:0]const u8) anyerror!void) !usize {
    const root = @import("test_paths").source_root;
    const io = std.testing.io;
    var src = try std.Io.Dir.cwd().openDir(io, root, .{});
    defer src.close(io);
    var dir = try src.openDir(io, sub_path, .{ .iterate = true });
    defer dir.close(io);
    var walker = try dir.walk(alloc);
    defer walker.deinit();
    var visited: usize = 0;
    while (try walker.next(io)) |entry| {
        if (entry.kind != .file or !std.mem.endsWith(u8, entry.path, ".zig")) continue;
        const source = try dir.readFileAllocOptions(io, entry.path, alloc, .limited(16 << 20), .of(u8), 0);
        defer alloc.free(source);
        try visit(context, entry.path, source);
        visited += 1;
    }
    return visited;
}

const LogFieldCheck = struct {
    alloc: Allocator,
    found: *std.ArrayList(usize),

    fn visit(self: LogFieldCheck, path: []const u8, source: [:0]const u8) !void {
        self.found.clearRetainingCapacity();
        try namedLogFields(self.alloc, source, self.found);
        for (self.found.items) |line| std.debug.print("src/acp/{s}:{d} reaches the session log past the sink; call SessionSink instead\n", .{ path, line });
        if (self.found.items.len != 0) return error.BoundaryViolation;
    }
};

test "src/acp reaches the session log only through the sink" {
    const alloc = std.testing.allocator;
    var found: std.ArrayList(usize) = .empty;
    defer found.deinit(alloc);
    const checked = try visitSources(alloc, "acp", LogFieldCheck{ .alloc = alloc, .found = &found }, LogFieldCheck.visit);
    try std.testing.expect(checked > 10);
}

fn isOneOf(name: []const u8, names: []const []const u8) bool {
    for (names) |candidate| if (std.mem.eql(u8, name, candidate)) return true;
    return false;
}

/// The sink's calls, the stores' constructors and doors, and the `session/*`
/// handlers whose store depends on the build target: a whole session's
/// save, a store's open, a preference the store keeps, a journal's wait for
/// its host, and fx-core.wasm's own session handlers. `Store.open`, the
/// session log store's constructor, is matched as the pair of names.
const target_store_calls = [_][]const u8{
    "wholeSessionChanged",   "wholeSessionCompacted",  "commitWasmSessionLocked", "createSnapshot",
    "loadSnapshot",          "listSnapshots",          "removeSnapshot",          "createLog",
    "openLog",               "openLogStore",           "openFromEnv",             "preferenceChosen",
    "snapshot_door",         "journal_flush",          "js_host_journal",         "handleNewWasmSession",
    "handleLoadWasmSession", "handleListWasmSessions", "handleRemoveWasmSession",
};

/// The names that pick the build target: `host_target.is_wasm`, a wasm
/// architecture check, such as `builtin.target.cpu.arch.isWasm()` or
/// `.wasm32`, and the session log's host capability.
const target_pick_names = [_][]const u8{ "is_wasm", "isWasm", "wasm32", "wasm64", "durable_sessions" };

/// Whether `token` names a store call: one of `target_store_calls`, or the
/// `open` of `Store.open`, each as Zig reads the name (`tokenName`).
fn namesStoreCall(tree: *const std.zig.Ast, names: *const DecodedNames, token: std.zig.Ast.TokenIndex) bool {
    const name = tokenName(tree, names, token) orelse return false;
    if (isOneOf(name, &target_store_calls)) return true;
    if (!std.mem.eql(u8, name, "open") or token < 2 or tree.tokenTag(token - 1) != .period) return false;
    const object = tokenName(tree, names, token - 2) orelse return false;
    return std.mem.eql(u8, object, "Store");
}

/// The names Zig reads for the tokens whose text is not their name: each
/// quoted identifier, `@"is_wasm"` read as `is_wasm`, and each string that
/// is an `@field` call's field name, `"is_wasm"` in
/// `@field(host_target, "is_wasm")`, its escapes decoded. Another string is
/// text, not a name. A quoted name or a string that Zig rejects is left
/// out, since the build fails on it.
const DecodedNames = struct {
    names: std.AutoHashMapUnmanaged(std.zig.Ast.TokenIndex, []const u8) = .empty,

    fn deinit(self: *DecodedNames, alloc: Allocator) void {
        var values = self.names.valueIterator();
        while (values.next()) |name| alloc.free(name.*);
        self.names.deinit(alloc);
    }

    fn put(self: *DecodedNames, alloc: Allocator, token: std.zig.Ast.TokenIndex, literal: []const u8) !void {
        const name = std.zig.string_literal.parseAlloc(alloc, literal) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.InvalidLiteral => return,
        };
        errdefer alloc.free(name);
        const entry = try self.names.getOrPut(alloc, token);
        if (entry.found_existing) alloc.free(entry.value_ptr.*);
        entry.value_ptr.* = name;
    }
};

fn decodeNames(alloc: Allocator, tree: *const std.zig.Ast, names: *DecodedNames) !void {
    for (0..tree.tokens.len) |index| {
        const token: std.zig.Ast.TokenIndex = @intCast(index);
        if (tree.tokenTag(token) != .identifier) continue;
        const slice = tree.tokenSlice(token);
        if (slice.len >= 2 and slice[0] == '@') try names.put(alloc, token, slice[1..]);
    }
    for (0..tree.nodes.len) |index| {
        const node: std.zig.Ast.Node.Index = @fromBackingInt(@intCast(@as(u32, @intCast(index))));
        switch (tree.nodeTag(node)) {
            .builtin_call_two, .builtin_call_two_comma, .builtin_call, .builtin_call_comma => {},
            else => continue,
        }
        if (!std.mem.eql(u8, tree.tokenSlice(tree.nodeMainToken(node)), "@field")) continue;
        var buffer: [2]std.zig.Ast.Node.Index = undefined;
        const params = tree.builtinCallParams(&buffer, node) orelse continue;
        if (params.len != 2 or tree.nodeTag(params[1]) != .string_literal) continue;
        const token = tree.nodeMainToken(params[1]);
        try names.put(alloc, token, tree.tokenSlice(token));
    }
}

/// The name `token` spells as Zig reads it (`DecodedNames`), a plain
/// identifier's own text, or null for a token that names nothing.
fn tokenName(tree: *const std.zig.Ast, names: *const DecodedNames, token: std.zig.Ast.TokenIndex) ?[]const u8 {
    if (names.names.get(token)) |name| return name;
    return if (tree.tokenTag(token) == .identifier) tree.tokenSlice(token) else null;
}

/// Whether `token` picks the build target: its name (`tokenName`) is in
/// `picks`.
fn namesPick(tree: *const std.zig.Ast, names: *const DecodedNames, token: std.zig.Ast.TokenIndex, picks: []const []const u8) bool {
    const name = tokenName(tree, names, token) orelse return false;
    return isOneOf(name, picks);
}

/// Whether `node` lies in one of `source`'s tests.
fn inTest(tree: *const std.zig.Ast, tests: []const [2]std.zig.Ast.TokenIndex, node: std.zig.Ast.Node.Index) bool {
    const first = tree.firstToken(node);
    for (tests) |range| if (first >= range[0] and first <= range[1]) return true;
    return false;
}

/// Adds to `picks` each name a declaration outside the tests gives a pick
/// of the build target, such as `const on_wasm = host_target.is_wasm;`,
/// `const on_wasm = @field(host_target, "is_wasm");`, or
/// `const logs = !on_wasm;`, until no new name comes. A declaration whose
/// value only depends on the pick, such as an import that `if` chooses, is
/// no alias, nor is one bound to a builtin call other than `@field`, such
/// as `@as(type, if (on_wasm) A else B)` or `@TypeOf(on_wasm)`.
fn addPickAliases(alloc: Allocator, tree: *const std.zig.Ast, tests: []const [2]std.zig.Ast.TokenIndex, names: *const DecodedNames, picks: *std.ArrayList([]const u8)) !void {
    var added = true;
    while (added) {
        added = false;
        for (0..tree.nodes.len) |index| {
            const node: std.zig.Ast.Node.Index = @fromBackingInt(@intCast(@as(u32, @intCast(index))));
            const decl = tree.fullVarDecl(node) orelse continue;
            if (inTest(tree, tests, node)) continue;
            const value = decl.ast.init_node.unwrap() orelse continue;
            switch (tree.nodeTag(value)) {
                .identifier, .field_access, .bool_not, .bool_and, .bool_or, .equal_equal, .bang_equal, .grouped_expression, .@"comptime", .call_one, .call_one_comma, .call, .call_comma => {},
                // `@field(host_target, "is_wasm")` is the pick itself; another
                // builtin, such as `@as` or `@TypeOf`, only takes it in.
                .builtin_call_two, .builtin_call_two_comma, .builtin_call, .builtin_call_comma => {
                    if (!std.mem.eql(u8, tree.tokenSlice(tree.nodeMainToken(value)), "@field")) continue;
                },
                else => continue,
            }
            const name = tokenName(tree, names, decl.ast.mut_token + 1) orelse continue;
            if (isOneOf(name, picks.items)) continue;
            var token = tree.firstToken(value);
            while (token <= tree.lastToken(value)) : (token += 1) {
                if (namesPick(tree, names, token, picks.items)) {
                    try picks.append(alloc, name);
                    added = true;
                    break;
                }
            }
        }
    }
}

/// The lines of the functions outside `source`'s tests, a container's
/// members too, that pick the build target beside one of
/// `target_store_calls`, but `allowed_function`'s: each picks the build
/// target beside store work, which the sink picks once instead. A pick is
/// a name in `target_pick_names` or a name that a declaration gives one
/// (`addPickAliases`). Each name and each store call is read as Zig reads
/// it (`tokenName`): a quoted name, and an `@field` call's field name, are
/// decoded. Zig's own parser reads the file, so a comment or another string
/// is never counted.
fn targetPicksBesideStore(alloc: Allocator, source: [:0]const u8, allowed_function: ?[]const u8, found: *std.ArrayList(usize)) !void {
    var tree = try std.zig.Ast.parse(alloc, source, .{ .mode = .zig });
    defer tree.deinit(alloc);
    var tests: std.ArrayList([2]std.zig.Ast.TokenIndex) = .empty;
    defer tests.deinit(alloc);
    for (0..tree.nodes.len) |index| {
        const node: std.zig.Ast.Node.Index = @fromBackingInt(@intCast(@as(u32, @intCast(index))));
        if (tree.nodeTag(node) == .test_decl) try tests.append(alloc, .{ tree.firstToken(node), tree.lastToken(node) });
    }
    var names: DecodedNames = .{};
    defer names.deinit(alloc);
    try decodeNames(alloc, &tree, &names);
    var picks: std.ArrayList([]const u8) = .empty;
    defer picks.deinit(alloc);
    try picks.appendSlice(alloc, &target_pick_names);
    try addPickAliases(alloc, &tree, tests.items, &names, &picks);
    for (0..tree.nodes.len) |index| {
        const decl: std.zig.Ast.Node.Index = @fromBackingInt(@intCast(@as(u32, @intCast(index))));
        if (tree.nodeTag(decl) != .fn_decl or inTest(&tree, tests.items, decl)) continue;
        var buffer: [1]std.zig.Ast.Node.Index = undefined;
        const proto = tree.fullFnProto(&buffer, decl) orelse continue;
        const name_token = proto.name_token orelse continue;
        if (allowed_function) |allowed| if (std.mem.eql(u8, tree.tokenSlice(name_token), allowed)) continue;
        var picked = false;
        var stores = false;
        var token = tree.firstToken(decl);
        while (token <= tree.lastToken(decl)) : (token += 1) {
            if (namesPick(&tree, &names, token, picks.items)) picked = true;
            if (namesStoreCall(&tree, &names, token)) stores = true;
        }
        if (picked and stores) try found.append(alloc, tree.tokenLocation(0, name_token).line + 1);
    }
    sort_utils.sort(usize, found.items, {}, std.sort.asc(usize));
}

test "a build target pick beside store work is found in a function, a member, by an alias, an architecture check, or an @field name, but not in the allowed one, a test, a comment, or a string" {
    const alloc = std.testing.allocator;
    var found: std.ArrayList(usize) = .empty;
    defer found.deinit(alloc);
    try targetPicksBesideStore(alloc,
        \\fn save(session: anytype) !void {
        \\    if (comptime host_target.is_wasm) try sessions.commitWasmSessionLocked(session);
        \\}
        \\fn dispatch(method: anytype) void {
        \\    if (comptime host_target.is_wasm) return handleNewWasmSession(method);
        \\}
        \\fn hostKind() bool {
        \\    return host_target.is_wasm;
        \\}
        \\fn store(sink: anytype) !void {
        \\    // host_target.is_wasm
        \\    _ = "is_wasm";
        \\    try sink.wholeSessionChanged(undefined, undefined);
        \\}
        \\test "x" {
        \\    if (host_target.is_wasm) try sink.createSnapshot(undefined, undefined, undefined);
        \\}
        \\const Nested = struct {
        \\    fn openStore(alloc: anytype) void {
        \\        if (comptime !host_target.is_wasm) _ = session_adapter.Store.open(alloc, "/h");
        \\    }
        \\};
        \\const gate_on_wasm = host_target.is_wasm;
        \\const no_logs = !gate_on_wasm;
        \\fn flush(state: anytype) !void {
        \\    if (comptime no_logs) return state.cfg.journal_flush.?();
        \\}
        \\fn arch(state: anytype) void {
        \\    if (comptime @import("builtin").target.cpu.arch.isWasm()) state.store = openLogStore(state.alloc, null);
        \\}
        \\const tools = if (host_target.is_wasm) @import("tools.zig") else struct {};
        \\fn useTools(sink: anytype) !void {
        \\    tools.run();
        \\    try sink.preferenceChosen(undefined, undefined, undefined, undefined);
        \\}
        \\fn open(file: anytype) void {
        \\    if (host_target.is_wasm) file.open();
        \\}
        \\fn byField(sink: anytype) !void {
        \\    if (comptime @field(host_target, "is_wasm")) try sink.wholeSessionChanged(undefined, undefined);
        \\}
        \\const field_pick = @field(host_target, "isW\x61sm");
        \\fn byFieldAlias(state: anytype) !void {
        \\    if (comptime field_pick) return state.cfg.journal_flush.?();
        \\}
        \\fn byOtherField(sink: anytype) !void {
        \\    _ = @field(sink, "name");
        \\    try sink.wholeSessionChanged(undefined, undefined);
        \\}
    , "dispatch", &found);
    try std.testing.expectEqualSlices(usize, &.{ 1, 19, 25, 28, 39, 43 }, found.items);
}

test "a quoted name and a store call named by @field count as Zig reads them" {
    const alloc = std.testing.allocator;
    var found: std.ArrayList(usize) = .empty;
    defer found.deinit(alloc);
    try targetPicksBesideStore(alloc,
        \\fn quoted(sink: anytype) !void {
        \\    if (comptime host_target.@"is_wasm") try sink.wholeSessionChanged(undefined, undefined);
        \\}
        \\fn byFieldStore(sink: anytype) !void {
        \\    if (comptime host_target.is_wasm) try @field(sink, "wholeSessionChanged")(undefined, undefined);
        \\}
        \\const @"quoted_pick" = host_target.is_wasm;
        \\fn quotedAlias(sink: anytype) !void {
        \\    if (comptime quoted_pick) try sink.createSnapshot(undefined, undefined, undefined);
        \\}
        \\fn otherField(sink: anytype) void {
        \\    if (comptime host_target.is_wasm) _ = @field(sink, "name");
        \\}
    , null, &found);
    try std.testing.expectEqualSlices(usize, &.{ 1, 4, 8 }, found.items);
}

test "a builtin call is a build target alias only when it is an @field call" {
    const alloc = std.testing.allocator;
    var found: std.ArrayList(usize) = .empty;
    defer found.deinit(alloc);
    try targetPicksBesideStore(alloc,
        \\const Chosen = @as(type, if (host_target.is_wasm) struct {} else struct {});
        \\fn useChosen(sink: anytype) !void {
        \\    _ = Chosen;
        \\    try sink.wholeSessionChanged(undefined, undefined);
        \\}
        \\const PickType = @TypeOf(host_target.is_wasm);
        \\fn useType(sink: anytype) !void {
        \\    _ = PickType;
        \\    try sink.wholeSessionChanged(undefined, undefined);
        \\}
        \\const by_field = @field(host_target, "is_wasm");
        \\fn useField(sink: anytype) !void {
        \\    if (comptime by_field) try sink.wholeSessionChanged(undefined, undefined);
        \\}
    , null, &found);
    try std.testing.expectEqualSlices(usize, &.{12}, found.items);
}

const TargetPickCheck = struct {
    alloc: Allocator,
    found: *std.ArrayList(usize),

    fn visit(self: TargetPickCheck, path: []const u8, source: [:0]const u8) !void {
        self.found.clearRetainingCapacity();
        // The `session/*` dispatch picks fx-core.wasm's handler set, which
        // differs from the native one in far more than the store (hooks,
        // MCP, the client's system prompt, catalogs): host kind.
        const allowed: ?[]const u8 = if (std.mem.eql(u8, path, "server.zig")) "dispatch" else null;
        try targetPicksBesideStore(self.alloc, source, allowed, self.found);
        for (self.found.items) |line| std.debug.print("src/acp/{s}:{d} picks the build target beside store work; the sink picks it once\n", .{ path, line });
        if (self.found.items.len != 0) return error.BoundaryViolation;
    }
};

test "src/acp picks the build target beside store work only in its session dispatch" {
    const alloc = std.testing.allocator;
    var found: std.ArrayList(usize) = .empty;
    defer found.deinit(alloc);
    const checked = try visitSources(alloc, "acp", TargetPickCheck{ .alloc = alloc, .found = &found }, TargetPickCheck.visit);
    try std.testing.expect(checked > 10);
}

/// The calls that return an `Unstored` mark, alone or in `Checkpointed`.
const marking_calls = [_][]const u8{ "appendBarrier", "noteResumed", "appendProgress", "continueTurn", "turnProgress", "requestRecord", "requestCheckpoint" };

/// The lines of `source` that discard a mark: `_ =` before a call of
/// `marking_calls` in the same statement.
fn droppedMarks(alloc: Allocator, source: [:0]const u8, found: *std.ArrayList(usize)) !void {
    var tokens = std.zig.Tokenizer.init(source);
    var discarding: ?usize = null;
    var previous: std.zig.Token.Tag = .invalid;
    var previous_was_underscore = false;
    while (true) {
        const token = tokens.next();
        switch (token.tag) {
            .eof => return,
            .semicolon => discarding = null,
            .equal => if (previous_was_underscore) {
                discarding = std.mem.count(u8, source[0..token.loc.start], "\n") + 1;
            },
            .identifier => if (discarding) |line| {
                if (previous == .period and isOneOf(source[token.loc.start..token.loc.end], &marking_calls)) {
                    try found.append(alloc, line);
                    discarding = null;
                }
            },
            else => {},
        }
        previous_was_underscore = token.tag == .identifier and std.mem.eql(u8, source[token.loc.start..token.loc.end], "_");
        previous = token.tag;
    }
}

test "a dropped mark is found, over lines too, but not a kept one" {
    const alloc = std.testing.allocator;
    var found: std.ArrayList(usize) = .empty;
    defer found.deinit(alloc);
    try droppedMarks(alloc,
        \\fn a(j: anytype, sink: anytype) !void {
        \\    _ = try j.appendBarrier(alloc, id, .turn_yielded);
        \\    const mark = try sink.continueTurn(null, 0);
        \\    _ = mark;
        \\    _ = try sink
        \\        .turnProgress(user, execution, null, running, record);
        \\    _ = try sink.requestCheckpoint(checkpoint, model, false, 0);
        \\    // _ = try j.noteResumed(alloc, id, 1);
        \\    _ = "_ = j.appendProgress(";
        \\}
    , &found);
    try std.testing.expectEqualSlices(usize, &.{ 2, 5, 7 }, found.items);
}

const DroppedMarkCheck = struct {
    alloc: Allocator,
    folder: []const u8,
    found: *std.ArrayList(usize),

    fn visit(self: DroppedMarkCheck, path: []const u8, source: [:0]const u8) !void {
        self.found.clearRetainingCapacity();
        try droppedMarks(self.alloc, source, self.found);
        for (self.found.items) |line| std.debug.print("src/{s}/{s}:{d} drops a mark without storing it\n", .{ self.folder, path, line });
        if (self.found.items.len != 0) return error.TestUnexpectedResult;
    }
};

test "no caller drops a store's mark without storing it" {
    // A mark reaches `SessionSink.store` (`Unstored`). Zig refuses an unused
    // result; this refuses the explicit discard.
    const alloc = std.testing.allocator;
    var found: std.ArrayList(usize) = .empty;
    defer found.deinit(alloc);
    for ([_][]const u8{ "acp", "core/session", "core/agent/runtime" }) |folder| {
        const checked = try visitSources(alloc, folder, DroppedMarkCheck{ .alloc = alloc, .folder = folder, .found = &found }, DroppedMarkCheck.visit);
        try std.testing.expect(checked > 3);
    }
}

/// The lines of `source` that import a file under `src/acp/`, other than
/// for its JSON string writer alone (`@import("../../acp/jsonrpc.zig").writeJsonStr`,
/// as `src/core/app/crash_panic.zig` takes it). Zig's own tokenizer reads
/// the file, so a comment or a string is never counted.
fn acpImports(alloc: Allocator, source: [:0]const u8, found: *std.ArrayList(usize)) !void {
    var tokens: std.ArrayList(std.zig.Token) = .empty;
    defer tokens.deinit(alloc);
    var tokenizer = std.zig.Tokenizer.init(source);
    while (true) {
        const token = tokenizer.next();
        try tokens.append(alloc, token);
        if (token.tag == .eof) break;
    }
    const all = tokens.items;
    for (all, 0..) |token, index| {
        if (token.tag != .builtin or !std.mem.eql(u8, source[token.loc.start..token.loc.end], "@import")) continue;
        if (index + 2 >= all.len or all[index + 1].tag != .l_paren or all[index + 2].tag != .string_literal) continue;
        const path = source[all[index + 2].loc.start..all[index + 2].loc.end];
        if (std.mem.find(u8, path, "acp/") == null) continue;
        const writer_alone = std.mem.endsWith(u8, path, "/acp/jsonrpc.zig\"") and index + 5 < all.len and
            all[index + 3].tag == .r_paren and all[index + 4].tag == .period and all[index + 5].tag == .identifier and
            std.mem.eql(u8, source[all[index + 5].loc.start..all[index + 5].loc.end], "writeJsonStr");
        if (writer_alone) continue;
        try found.append(alloc, std.mem.count(u8, source[0..token.loc.start], "\n") + 1);
    }
}

test "an import of src/acp is found, but not of its JSON string writer alone" {
    const alloc = std.testing.allocator;
    var found: std.ArrayList(usize) = .empty;
    defer found.deinit(alloc);
    try acpImports(alloc,
        \\const writeJsonStr = @import("../../acp/jsonrpc.zig").writeJsonStr;
        \\const jsonrpc = @import("../../acp/jsonrpc.zig");
        \\const writer = @import("../../acp/jsonrpc.zig").Writer;
        \\const other = @import("../../acp/jsonrpc.zig").writeJsonStrings;
        \\// const server = @import("../../acp/server.zig");
        \\const text = "@import(\"../../acp/server.zig\")";
        \\const server = @import("../../acp/server.zig");
    , &found);
    try std.testing.expectEqualSlices(usize, &.{ 2, 3, 4, 7 }, found.items);
}

const AcpImportCheck = struct {
    alloc: Allocator,
    found: *std.ArrayList(usize),

    fn visit(self: AcpImportCheck, path: []const u8, source: [:0]const u8) !void {
        self.found.clearRetainingCapacity();
        try acpImports(self.alloc, source, self.found);
        for (self.found.items) |line| std.debug.print("src/core/session/{s}:{d} imports src/acp; the host connection hands the store what it needs (libfx_journal.Wire)\n", .{ path, line });
        if (self.found.items.len != 0) return error.BoundaryViolation;
    }
};

test "the session store imports nothing from src/acp" {
    const alloc = std.testing.allocator;
    var found: std.ArrayList(usize) = .empty;
    defer found.deinit(alloc);
    const checked = try visitSources(alloc, "core/session", AcpImportCheck{ .alloc = alloc, .found = &found }, AcpImportCheck.visit);
    try std.testing.expect(checked > 10);
}
