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
//! session log only through here, and writes the facts below to a journal
//! only through here (the tests at the end of this file). It never holds a
//! store: what only a journal keeps, such as the turn a stop left, the
//! turn's clock, image names, snapshots, and where inputs go, and the whole
//! session a snapshot store saves, are reached through calls here too, and
//! `scripts/check-session-store-boundary.sh` refuses a store's file, field,
//! or case in `src/acp`.

const std = @import("std");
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
pub const Journaled = struct {
    /// Owned by the sink: `close` frees it.
    log: *libfx_journal.Journal,
    /// The session's allocator, which owns the journal and its state.
    alloc: Allocator,
    /// The session's id, which the session keeps as long as the journal.
    session_id: []const u8,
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
    /// (`visitHistory`). A journal folds its events into the session's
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
    /// The whole session, as one snapshot that each save writes again whole
    /// (`wholeSessionChanged`). A store that keeps it keeps no other fact
    /// one by one.
    whole_session,
};

/// A session that a wasm host keeps as one snapshot, with the revision its
/// last save returned. Each save names that revision, so a host whose copy
/// is newer refuses it.
pub const SnapshotStored = struct {
    /// The session as its last save wrote it.
    state: session_codec.DurableSessionState,
    /// Null only before a test session's first save.
    revision: ?[]u8,
    /// Owns `state`, `revision`, and this struct.
    alloc: Allocator,
};

/// What a save of the whole session takes from the live session beside its
/// history: its preferences and the time.
pub const LiveSession = struct {
    model: []const u8,
    provider: model_provider.ProviderId,
    effort: types.ReasoningEffort,
    fast_mode: bool,
    now_ms: i64,
};

/// A session a wasm host's snapshot store keeps, as its list gives it.
pub const SnapshotListed = js_host_session_store.Metadata;

pub const SessionSink = union(enum) {
    /// No store keeps the session: a libfx session before its journal
    /// opens, or a session that only memory keeps.
    none,
    /// The native session log. The sink owns it: `close` closes it.
    v2: *Session,
    /// The libfx journal a host keeps. The sink owns it: `close` frees it.
    journal: Journaled,
    /// The snapshot a wasm host keeps of the whole session (`fx-core.wasm`'s
    /// `session/*`). The sink owns it: `close` frees it.
    snapshot_store: *SnapshotStored,

    /// Whether the store keeps facts of `fact`'s kind. A fact of a kind it
    /// does not keep is not written.
    pub fn keeps(self: SessionSink, fact: Fact) bool {
        return switch (self) {
            .none => false,
            .v2 => switch (fact) {
                .turns, .turn_pieces, .request_records, .saved_history, .usage, .prompt_images, .workspace_captures, .preferences, .inputs => true,
                .checkpoints, .input_placement, .whole_session => false,
            },
            .journal => switch (fact) {
                .turns, .turn_pieces, .checkpoints, .inputs, .input_placement => true,
                .request_records, .saved_history, .usage, .prompt_images, .workspace_captures, .preferences, .whole_session => false,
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
            .journal => |journaled| journaled.session_id,
            .snapshot_store => |stored| stored.state.id,
        };
    }

    /// Ends the session's hold on its store.
    pub fn close(self: SessionSink) void {
        switch (self) {
            .none => {},
            .v2 => |log| log.close(),
            .journal => |journaled| {
                journaled.log.deinit(journaled.alloc);
                journaled.alloc.destroy(journaled.log);
            },
            .snapshot_store => |stored| {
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
                .journal => |journaled| try journaled.log.store(journaled.alloc, journaled.session_id, seq),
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
            .journal => |journaled| journaled.log.startTurn(),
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
                    try journaled.log.append(journaled.alloc, journaled.session_id, intent);
                    return .stored;
                }
                return journaled.log.appendBarrier(journaled.alloc, journaled.session_id, intent);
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
                const log = journaled.log;
                const progress_mark = try log.appendProgress(journaled.alloc, journaled.alloc, journaled.session_id, checkpoint, model);
                // Only the save right before a request can yield; a
                // compaction or a paused retry finishes where it is.
                const kind: libfx_journal.QuiesceKind = if (!checkpoint.outstanding_reservation)
                    .other
                else if (checkpoint.cause == .compaction_prepared)
                    .compaction
                else
                    .request;
                if (!log.yieldsAt(now_ms, kind, stop_requested)) return .{ .mark = progress_mark };
                const yielded = try log.appendBarrier(journaled.alloc, journaled.session_id, .turn_yielded);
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
            .journal => |journaled| try journaled.log.keepCancelledProgress(journaled.alloc, checkpoint),
        }
    }

    /// The turn stopped at `checkpoint` for its host, which continues it
    /// later, here or in another process. Copies what it keeps. The caller
    /// holds the session's write lock.
    pub fn turnYielded(self: SessionSink, checkpoint: session_codec.RecoveryCheckpoint) !void {
        switch (self) {
            .none, .snapshot_store, .v2 => {},
            .journal => |journaled| try journaled.log.keepYielded(journaled.alloc, checkpoint),
        }
    }

    /// A call's result, which a store that keeps `checkpoints` keeps so a
    /// crash before the next checkpoint answers the call with it. The
    /// session log keeps it with the turn's next piece. The caller holds
    /// the session's write lock.
    pub fn toolResult(self: SessionSink, result: journal_events.ToolResult) !void {
        switch (self) {
            .none, .snapshot_store, .v2 => {},
            .journal => |journaled| try journaled.log.recordToolResult(journaled.alloc, journaled.session_id, result),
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
            .journal => |journaled| return journaled.log.noteResumed(journaled.alloc, journaled.session_id, crashes),
        }
        return .stored;
    }

    /// The person cancelled the open turn: the store marks it cancelling
    /// before fx says it is cancelled (D108). For the session log, the host
    /// set the flag that `watchCancel` gave it, and this wakes the cancel
    /// marker, which marks every watched session whose flag is set. A
    /// journal sends its mark, `turn_cancelling`, now, before the cancel
    /// flag is set, so the turn's end comes after it
    /// (`tests/tla/sdk/CancelMark.tla` `CancelledTurnNeverSent`). The caller
    /// holds the session's write lock.
    pub fn turnCancelling(self: SessionSink) !void {
        switch (self) {
            .none, .snapshot_store, .v2 => session_adapter.wakeCancelMarker(),
            .journal => |journaled| try journaled.log.noteCancelling(journaled.alloc, journaled.session_id),
        }
    }

    /// Gives the store the host's flag that says the person cancelled the
    /// open turn (`turnCancelling`). `flag` outlives the session.
    pub fn watchCancel(self: SessionSink, flag: *const std.atomic.Value(bool)) void {
        switch (self) {
            .none, .snapshot_store, .journal => {},
            .v2 => |log| log.watchCancel(flag),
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
            .journal => |journaled| try journaled.log.append(journaled.alloc, journaled.session_id, .{ .turn_committed = turn }),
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
            .journal => |journaled| try journaled.log.append(journaled.alloc, journaled.session_id, .{ .history_replaced = history }),
        }
    }

    /// The open turn is dropped, for `reason`: a host left it out. A
    /// journal with no progress on record has nothing to drop.
    pub fn dropOpenTurn(self: SessionSink, reason: []const u8) !void {
        switch (self) {
            .none, .snapshot_store => {},
            .v2 => |log| try log.dropOpenTurn(reason),
            .journal => |journaled| try journaled.log.clearProgress(journaled.alloc, journaled.session_id),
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
                try journaled.log.append(journaled.alloc, journaled.session_id, .{ .input_accepted = .{ .id = input_name, .text = text, .kind = kind } });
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
                .named => |name| try journaled.log.append(journaled.alloc, journaled.session_id, .{ .input_withdrawn = name }),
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
            .journal => |journaled| try journaled.log.notePlaced(journaled.alloc, ids),
        }
    }

    /// The starting turn runs the follow-up named `name`, and its first
    /// progress places it. The caller holds the session's write lock.
    pub fn followUpPlaced(self: SessionSink, name: []const u8) !void {
        switch (self) {
            .none, .snapshot_store, .v2 => {},
            .journal => |journaled| try journaled.log.placeFollowUp(journaled.alloc, name),
        }
    }

    /// Settles the inputs the last turn took for a request that never went
    /// out, since the turn ended first. The caller holds the session's write
    /// lock; `alloc` is for scratch.
    pub fn unplacedInputsEnd(self: SessionSink, alloc: Allocator) !void {
        switch (self) {
            .none, .snapshot_store, .v2 => {},
            .journal => |journaled| try journaled.log.endUnplaced(alloc, journaled.alloc, journaled.session_id),
        }
    }

    /// The follow-ups a journal held when it opened, which its host runs
    /// after any resume. The caller owns them, in the session's allocator.
    pub fn takeHeldFollowUps(self: SessionSink) []journal_events.PendingInput {
        return switch (self) {
            .none, .snapshot_store, .v2 => &.{},
            .journal => |journaled| journaled.log.takeFollowUps(),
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
            .journal => |journaled| if (journaled.log.pending_resume) |pending| pending.interruptedTurn() else null,
        };
    }

    /// Whether the host cancelled the turn a stop left: a resume ends it as
    /// cancelled and never continues it (D108).
    pub fn leftTurnCancelled(self: SessionSink) bool {
        return switch (self) {
            .none, .snapshot_store, .v2 => false,
            .journal => |journaled| journaled.log.cancel_marked,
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
            .journal => |journaled| journaled.log.ambiguousCalls(),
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
                const log = journaled.log;
                const pending = log.pending_resume orelse return null;
                const inputs = log.takePendingInputs();
                defer journal_events.freePendingInputs(journaled.alloc, inputs);
                var checkpoint = try libfx_journal.resumeCheckpoint(alloc, pending, inputs, log.pending_resume_yielded);
                errdefer checkpoint.deinit(alloc);
                const ids = try alloc.alloc([]const u8, inputs.len);
                defer alloc.free(ids);
                for (inputs, ids) |input, *name| name.* = input.id;
                try log.notePlaced(journaled.alloc, ids);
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
            .journal => |journaled| journaled.log.storeResumedWithNextProgress(),
        }
    }

    /// Withdraws the inputs the turn a stop left accepted and never placed,
    /// as a cancel hands back a running turn's, and returns how many. The
    /// caller holds the session's write lock.
    pub fn withdrawLeftInputs(self: SessionSink) !usize {
        switch (self) {
            .none, .snapshot_store, .v2 => return 0,
            .journal => |journaled| {
                const inputs = journaled.log.takePendingInputs();
                defer journal_events.freePendingInputs(journaled.alloc, inputs);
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
            .journal => |journaled| journaled.log.dropPendingResume(journaled.alloc),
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
                journaled.log.startYieldClock(yield_at_ms);
                journaled.log.nameNextTurn(turn_id);
            },
        }
    }

    /// The host's id for the open turn, or null. Borrowed from the store.
    pub fn openTurnId(self: SessionSink) ?[]const u8 {
        return switch (self) {
            .none, .snapshot_store, .v2 => null,
            .journal => |journaled| journaled.log.open_turn_id.slice(),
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
                const log = journaled.log;
                if (log.progress_open) {
                    debug_trace.logf("session", "event=libfx_journal_turn_closed reason=ended_without_commit", .{});
                    try self.dropOpenTurn("ended_without_commit");
                }
                try log.endUnplaced(alloc, journaled.alloc, journaled.session_id);
                if (log.takeCancelledProgress()) |checkpoint| {
                    var unused = checkpoint;
                    unused.deinit(journaled.alloc);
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
                var checkpoint = journaled.log.takeCancelledProgress() orelse return null;
                if (!journaled.log.progress_open) {
                    checkpoint.deinit(journaled.alloc);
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
            .journal => |journaled| try journaled.log.noteStoredImage(journaled.alloc, image, name),
        }
    }

    /// A turn entered `history` (owned by `alloc`), so the session's images
    /// older than its image window give up their bytes and keep their names.
    pub fn historyWindowMoved(self: SessionSink, alloc: Allocator, history: []types.HistoryTurn) Allocator.Error!void {
        switch (self) {
            .none, .snapshot_store, .v2 => {},
            .journal => |journaled| try journaled.log.dropOutsideWindow(alloc, alloc, history),
        }
    }

    /// A snapshot of the session for its host to store, when it is at a
    /// point one can stand for; `.none` for a store that takes none. The
    /// caller holds the session's write lock.
    pub fn snapshot(self: SessionSink, alloc: Allocator, runtime: *const session_runtime.SessionRuntime, meta: checkpoint_codec.Meta) !Snapshot {
        return switch (self) {
            .none, .snapshot_store, .v2 => .none,
            .journal => |journaled| try journaled.log.snapshot(alloc, runtime, meta),
        };
    }

    /// The host has a snapshot that carries the open turn (`snapshot`). The
    /// caller holds the session's write lock.
    pub fn snapshotSent(self: SessionSink) void {
        switch (self) {
            .none, .snapshot_store, .v2 => {},
            .journal => |journaled| journaled.log.noteOpenTurnSnapshot(),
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
        const log = session_alloc.create(libfx_journal.Journal) catch |err| {
            opened_journal.deinit(session_alloc);
            opened.checkpoint_meta.free(alloc);
            return err;
        };
        log.* = opened_journal;
        self.* = .{ .journal = .{ .log = log, .alloc = session_alloc, .session_id = session_id } };
        return opened;
    }

    /// A new journal with no events on `wire`, as this session's store, for
    /// the host connection's tests.
    pub fn openJournalForTest(self: *SessionSink, session_alloc: Allocator, session_id: []const u8, wire: JournalWire, inputs_durable: bool) !void {
        if (self.hasStore()) return error.SessionHasStore;
        const log = try session_alloc.create(libfx_journal.Journal);
        log.* = .{ .wire = wire, .inputs_durable = inputs_durable };
        self.* = .{ .journal = .{ .log = log, .alloc = session_alloc, .session_id = session_id } };
    }

    // -- the whole session ----------------------------------------------------
    //
    // A wasm host's snapshot store keeps a session as one snapshot, which each
    // save writes again whole and names the revision the last save returned.
    // These calls reach the host's imports, so only a wasm build calls them,
    // or a test that gives the commit import.

    /// A new session in a wasm host's snapshot store, saved first as `state`,
    /// as its sink. The sink owns `state` once this returns; on an error the
    /// caller still does. `alloc` owns the store's state from then on.
    pub fn createSnapshot(alloc: Allocator, state: session_codec.DurableSessionState) !SessionSink {
        const stored = try alloc.create(SnapshotStored);
        errdefer alloc.destroy(stored);
        const revision = try js_host_session_store.commit(alloc, state, null);
        stored.* = .{ .state = state, .revision = revision, .alloc = alloc };
        return .{ .snapshot_store = stored };
    }

    /// The session `session_id` from a wasm host's snapshot store, as its
    /// sink, or null when the host has no such session.
    pub fn loadSnapshot(alloc: Allocator, session_id: []const u8) !?SessionSink {
        var loaded = (try js_host_session_store.load(alloc, session_id)) orelse return null;
        errdefer loaded.deinit(alloc);
        const stored = try alloc.create(SnapshotStored);
        stored.* = .{ .state = loaded.state, .revision = loaded.revision, .alloc = alloc };
        return .{ .snapshot_store = stored };
    }

    /// A session in a wasm host's snapshot store that no save wrote yet, as
    /// its sink, for the host connection's tests. The sink owns `state` once
    /// this returns; on an error the caller still does.
    pub fn snapshotForTest(alloc: Allocator, state: session_codec.DurableSessionState) !SessionSink {
        const stored = try alloc.create(SnapshotStored);
        stored.* = .{ .state = state, .revision = null, .alloc = alloc };
        return .{ .snapshot_store = stored };
    }

    /// The sessions a wasm host's snapshot store keeps, owned by `alloc`.
    pub fn listSnapshots(alloc: Allocator) ![]SnapshotListed {
        return js_host_session_store.list(alloc);
    }

    /// Removes the session `session_id` from a wasm host's snapshot store.
    pub fn removeSnapshot(session_id: []const u8) !void {
        return js_host_session_store.remove(session_id);
    }

    /// The session as a snapshot store's last save wrote it, or null for
    /// another store. It points into the store until the next save.
    pub fn savedSnapshot(self: SessionSink) ?*const session_codec.DurableSessionState {
        return switch (self) {
            .none, .v2, .journal => null,
            .snapshot_store => |stored| &stored.state,
        };
    }

    /// When a snapshot store's last save says the session changed, or null
    /// for another store.
    pub fn wholeSessionSavedMs(self: SessionSink) ?i64 {
        return switch (self) {
            .none, .v2, .journal => null,
            .snapshot_store => |stored| stored.state.updated_at_ms,
        };
    }

    /// The session changed: a snapshot store saves it again whole, with
    /// `runtime`'s history, permissions, and language and `live`'s
    /// preferences. Ultrafast keeps the snapshot's own setting, not the
    /// process-local one (`ultrafastChanged` changes it). Another store
    /// keeps no whole session. The caller holds the session's write lock.
    pub fn wholeSessionChanged(self: SessionSink, runtime: *session_runtime.SessionRuntime, live: LiveSession) !void {
        const stored = switch (self) {
            .none, .v2, .journal => return error.SessionPersistenceUnavailable,
            .snapshot_store => |stored| stored,
        };
        const alloc = stored.alloc;
        var next = try stored.state.dupe(alloc);
        var next_owned = true;
        defer if (next_owned) next.deinit(alloc);
        const history = try runtime.snapshotHistory(alloc);
        types.freeHistoryTurnSlice(alloc, next.history);
        next.history = history;
        try takeLive(alloc, &next, runtime, live);
        try saveWhole(stored, next);
        next_owned = false;
    }

    /// The history was compacted to `history`, which `runtime` takes after
    /// this: a snapshot store saves the session again whole with it. Unlike
    /// `wholeSessionChanged`, the save takes Ultrafast from `ultrafast`, the
    /// live session's own setting. Another store keeps no whole session and
    /// saves nothing. The caller holds the session's write lock.
    pub fn wholeSessionCompacted(
        self: SessionSink,
        runtime: *session_runtime.SessionRuntime,
        history: []const types.HistoryTurn,
        live: LiveSession,
        ultrafast: bool,
    ) !void {
        const stored = switch (self) {
            .none, .v2, .journal => return,
            .snapshot_store => |stored| stored,
        };
        const alloc = stored.alloc;
        var next = try stored.state.dupe(alloc);
        var next_owned = true;
        defer if (next_owned) next.deinit(alloc);
        const compacted = try session_runtime.snapshotOwnedContextHistory(alloc, history, 0, 0);
        types.freeHistoryTurnSlice(alloc, next.history);
        next.history = compacted;
        try takeLive(alloc, &next, runtime, live);
        next.preferences.ultrafast_mode = ultrafast;
        try saveWhole(stored, next);
        next_owned = false;
    }

    /// The person turned Ultrafast to `ultrafast`: a snapshot store saves
    /// the session again whole with it as the snapshot's own setting
    /// (`wholeSessionChanged`), and keeps the old one when the save fails.
    /// The caller holds the session's write lock.
    pub fn ultrafastChanged(self: SessionSink, runtime: *session_runtime.SessionRuntime, live: LiveSession, ultrafast: bool) !void {
        const stored = switch (self) {
            .none, .v2, .journal => return error.SessionPersistenceUnavailable,
            .snapshot_store => |stored| stored,
        };
        const previous = stored.state.preferences.ultrafast_mode;
        stored.state.preferences.ultrafast_mode = ultrafast;
        self.wholeSessionChanged(runtime, live) catch |err| {
            stored.state.preferences.ultrafast_mode = previous;
            return err;
        };
    }

    // -- reads --------------------------------------------------------------

    /// Visits the saved history, oldest turn first.
    pub fn visitHistory(self: SessionSink, alloc: Allocator, visitor: anytype) !void {
        switch (self) {
            .none, .snapshot_store, .journal => return error.SessionPersistenceUnavailable,
            .v2 => |log| try log.visitHistory(alloc, visitor),
        }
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
/// holds beside its history: `runtime`'s permissions and language, and
/// `live`'s preferences and time. Its history starts the context.
fn takeLive(alloc: Allocator, next: *session_codec.DurableSessionState, runtime: *session_runtime.SessionRuntime, live: LiveSession) !void {
    const permission_state = try runtime.snapshotPermissionState(alloc);
    next.permission_state.deinit(alloc);
    next.permission_state = permission_state;
    next.context_history_start = 0;
    next.conversation_language = runtime.languageSnapshot();
    next.updated_at_ms = live.now_ms;
    const model = try alloc.dupe(u8, live.model);
    alloc.free(next.preferences.model);
    next.preferences.model = model;
    next.preferences.provider = live.provider;
    next.preferences.effort = live.effort;
    next.preferences.fast_mode = live.fast_mode;
}

/// Saves `next` as the whole session in place of `stored`'s last save, naming
/// that save's revision. `stored` owns `next` once this returns; on an error
/// it keeps its last save, and the caller still owns `next`.
fn saveWhole(stored: *SnapshotStored, next: session_codec.DurableSessionState) !void {
    const alloc = stored.alloc;
    const revision = try js_host_session_store.commit(alloc, next, stored.revision);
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
    const log = try alloc.create(libfx_journal.Journal);
    log.* = .{ .wire = wire.wire() };
    return .{ .journal = .{ .log = log, .alloc = alloc, .session_id = "session-1" } };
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
    var sink = try SessionSink.snapshotForTest(alloc, state);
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

test "a journal sink writes each fact as its journal event, and its store waits for the host" {
    const alloc = std.testing.allocator;
    var wire: TestWire = .{};
    defer wire.appended.deinit(alloc);
    const sink = try testJournalSink(alloc, &wire);
    defer sink.close();
    const journal = sink.journal.log;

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

/// The journal events that carry the sink's facts, and the journal calls
/// that write them: only the sink's journal case writes them.
const journal_facts = [_][]const u8{ "turn_committed", "history_replaced", "input_accepted", "input_withdrawn", "turn_cancelling", "turn_resumed", "turn_progress_cleared", "tool_intent", "turn_yielded" };
const journal_fact_calls = [_][]const u8{ "noteCancelling", "noteResumed", "clearProgress", "appendProgress", "recordToolResult", "keepYielded", "keepCancelledProgress" };

fn isOneOf(name: []const u8, names: []const []const u8) bool {
    for (names) |candidate| if (std.mem.eql(u8, name, candidate)) return true;
    return false;
}

/// The lines of `source` above its top-level tests that write one of the
/// sink's facts to a journal: a call of `journal_fact_calls`, or an
/// `append` or `appendBarrier` whose arguments name one of `journal_facts`.
/// Zig's own tokenizer reads the file, so a comment or a string is never
/// counted.
fn journalFactWrites(alloc: Allocator, source: [:0]const u8, found: *std.ArrayList(usize)) !void {
    var tree = try std.zig.Ast.parse(alloc, source, .{ .mode = .zig });
    defer tree.deinit(alloc);
    for (tree.rootDecls()) |decl| {
        if (tree.nodeTag(decl) == .test_decl) continue;
        var token = tree.firstToken(decl);
        const last = tree.lastToken(decl);
        while (token + 2 <= last) : (token += 1) {
            if (tree.tokenTag(token) != .period or tree.tokenTag(token + 1) != .identifier or tree.tokenTag(token + 2) != .l_paren) continue;
            const name = tree.tokenSlice(token + 1);
            const line = tree.tokenLocation(0, token).line + 1;
            if (isOneOf(name, &journal_fact_calls)) {
                try found.append(alloc, line);
                continue;
            }
            if (!std.mem.eql(u8, name, "append") and !std.mem.eql(u8, name, "appendBarrier")) continue;
            var depth: usize = 0;
            var argument = token + 2;
            while (argument <= last) : (argument += 1) {
                switch (tree.tokenTag(argument)) {
                    .l_paren => depth += 1,
                    .r_paren => {
                        depth -= 1;
                        if (depth == 0) break;
                    },
                    .period => if (tree.tokenTag(argument + 1) == .identifier and isOneOf(tree.tokenSlice(argument + 1), &journal_facts)) {
                        try found.append(alloc, line);
                        break;
                    },
                    else => {},
                }
            }
        }
    }
}

test "a journal fact write is found above the tests, but not in a comment, a string, or another append" {
    const alloc = std.testing.allocator;
    var found: std.ArrayList(usize) = .empty;
    defer found.deinit(alloc);
    try journalFactWrites(alloc,
        \\fn a(j: anytype, s: anytype) !void {
        \\    try j.append(s.alloc, s.id, .{ .turn_committed = s.turn });
        \\    // try j.append(s.alloc, s.id, .turn_progress_cleared);
        \\    try j.append(s.alloc, s.id, .{ .tool_result = s.result });
        \\    const text = "j.noteCancelling(a, b)";
        \\    _ = text;
        \\    try list.append(s.alloc, .{ .turn = 1 });
        \\    try j.noteCancelling(s.alloc, s.id);
        \\}
        \\test "x" {
        \\    try j.append(s.alloc, s.id, .{ .input_accepted = s.input });
        \\}
        \\fn b(j: anytype, s: anytype) !void {
        \\    const mark = try j.appendBarrier(
        \\        s.alloc,
        \\        s.id,
        \\        .{ .turn_resumed = 2 },
        \\    );
        \\    _ = mark;
        \\    try j.clearProgress(s.alloc, s.id);
        \\}
    , &found);
    try std.testing.expectEqualSlices(usize, &.{ 2, 8, 14, 20 }, found.items);
}

const JournalFactCheck = struct {
    alloc: Allocator,
    found: *std.ArrayList(usize),

    fn visit(self: JournalFactCheck, path: []const u8, source: [:0]const u8) !void {
        self.found.clearRetainingCapacity();
        try journalFactWrites(self.alloc, source, self.found);
        for (self.found.items) |line| std.debug.print("src/acp/{s}:{d} writes a session fact to the journal past the sink; call SessionSink instead\n", .{ path, line });
        if (self.found.items.len != 0) return error.BoundaryViolation;
    }
};

test "src/acp writes the sink's facts to a journal only through the sink" {
    const alloc = std.testing.allocator;
    var found: std.ArrayList(usize) = .empty;
    defer found.deinit(alloc);
    const checked = try visitSources(alloc, "acp", JournalFactCheck{ .alloc = alloc, .found = &found }, JournalFactCheck.visit);
    try std.testing.expect(checked > 10);
}

/// The calls that return an `Unstored` mark.
const marking_calls = [_][]const u8{ "appendBarrier", "noteResumed", "appendProgress", "continueTurn", "turnProgress", "requestRecord" };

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
        \\    // _ = try j.noteResumed(alloc, id, 1);
        \\    _ = "_ = j.appendProgress(";
        \\}
    , &found);
    try std.testing.expectEqualSlices(usize, &.{ 2, 5 }, found.items);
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
