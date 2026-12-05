//! A session's sink: every fact a host saves about a session, and every read
//! of what was saved, goes through it, whichever store keeps the session.
//! The calls name facts, not storage steps. A fact that a later step depends
//! on, such as the tools a turn is about to run, returns an `Unstored` mark,
//! and the caller passes it to `store` before that step.
//!
//! Each store is one case of the union, and every call switches over all of
//! them, so a store added here does not compile until it answers every fact.
//! Today the sink has the native session log; the libfx journal and the
//! snapshot store come next, and keep their own formats
//! (`tests/tla/session_manager/system-design.md` D63). `src/acp` reaches the
//! session log only through here (the last test in this file).

const std = @import("std");
const types = @import("../shared/types.zig");
const session_adapter = @import("session_adapter.zig");
const session_codec = @import("session_codec.zig");
const session_child_store = @import("session_child_store.zig");
const tool_call_identities = @import("../mcp/tool_call_identities.zig");

const Allocator = std.mem.Allocator;
const Session = session_adapter.Session;

/// A fact that a later step depends on, written but perhaps not stored yet.
/// The caller passes it to `store` before that step, and Zig refuses to leave
/// it unused. The session log has written such a fact before its call
/// returns, and a process that dies keeps what it wrote, so its marks are
/// stored already.
pub const Unstored = enum { stored };

/// A kind of fact that a store may keep.
pub const Fact = enum {
    /// The turn: it opens before the model is asked, its pieces and the
    /// record of each send are kept as they finish, and its end is kept.
    turns,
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
};

pub const SessionSink = union(enum) {
    /// No store keeps the session: a libfx session before its journal
    /// opens, or one in a host's snapshot store, which `src/acp` still
    /// writes beside the sink.
    none,
    /// The native session log. The sink owns it: `close` closes it.
    v2: *Session,

    /// Whether the store keeps facts of `fact`'s kind. A fact of a kind it
    /// does not keep is not written.
    pub fn keeps(self: SessionSink, fact: Fact) bool {
        return switch (self) {
            .none => false,
            .v2 => switch (fact) {
                .turns, .usage, .prompt_images, .workspace_captures, .preferences, .inputs => true,
            },
        };
    }

    /// The session's id in its store, or null when nothing keeps it.
    pub fn id(self: SessionSink) ?[]const u8 {
        return switch (self) {
            .none => null,
            .v2 => |log| log.id(),
        };
    }

    /// Ends the session's hold on its store.
    pub fn close(self: SessionSink) void {
        switch (self) {
            .none => {},
            .v2 => |log| log.close(),
        }
    }

    /// Waits until the store holds `mark` and every fact before it.
    pub fn store(self: SessionSink, mark: Unstored) !void {
        switch (self) {
            .none, .v2 => switch (mark) {
                .stored => {},
            },
        }
    }

    // -- the turn -----------------------------------------------------------

    /// The turn opens, before the model is asked, so a full store refuses
    /// the prompt before anything runs.
    pub fn openTurn(self: SessionSink) !void {
        switch (self) {
            .none => {},
            .v2 => |log| try log.beginTurn(),
        }
    }

    /// The pieces of the open turn that finished so far and the calls that
    /// run now, with the record for the send that follows: the calls'
    /// intent is a fact their effects depend on.
    pub fn turnProgress(
        self: SessionSink,
        user: types.UserTurn,
        execution: types.ExecutionMemory,
        saved_execution: ?types.ExecutionMemory,
        running: Session.Running,
        record: types.RecoveryRecordWrite,
    ) !Unstored {
        switch (self) {
            .none => {},
            .v2 => |log| try log.appendProgressWithRecord(user, execution, saved_execution, running, record),
        }
        return .stored;
    }

    /// The recovery record of the send that comes next, or its removal.
    /// Null when the store kept nothing.
    pub fn requestRecord(self: SessionSink, record: types.RecoveryRecordWrite) !?Unstored {
        return switch (self) {
            .none => null,
            .v2 => |log| if (try log.saveRecovery(record)) .stored else null,
        };
    }

    /// The next turn continues the turn that stopped before it, whose
    /// execution `base` holds, after `crashes` abrupt deaths; null continues
    /// nothing. The crash count is a fact every later step depends on.
    pub fn continueTurn(self: SessionSink, base: ?*const types.ExecutionMemory, crashes: u8) Unstored {
        switch (self) {
            .none => {},
            .v2 => |log| log.setContinuesYielded(base, crashes),
        }
        return .stored;
    }

    /// The person cancelled the open turn: the store marks it cancelling
    /// before fx says it is cancelled (D108). The host set the flag that
    /// `watchCancel` gave the store; this wakes the cancel marker, which
    /// marks every watched session whose flag is set.
    pub fn turnCancelling(self: SessionSink) void {
        switch (self) {
            .none, .v2 => session_adapter.wakeCancelMarker(),
        }
    }

    /// Gives the store the host's flag that says the person cancelled the
    /// open turn (`turnCancelling`). `flag` outlives the session.
    pub fn watchCancel(self: SessionSink, flag: *const std.atomic.Value(bool)) void {
        switch (self) {
            .none => {},
            .v2 => |log| log.watchCancel(flag),
        }
    }

    /// Readies a turn's commit: what the store needs from `turn` first.
    pub fn prepareTurn(self: SessionSink, turn: *types.HistoryTurn) !void {
        switch (self) {
            .none => {},
            .v2 => |log| try log.prepareTurn(turn),
        }
    }

    /// The turn ended as `turn` says.
    pub fn commitTurn(self: SessionSink, turn: types.HistoryTurn, language: types.ConversationLanguage) !void {
        switch (self) {
            .none => {},
            .v2 => |log| try log.commitTurn(turn, language),
        }
    }

    /// `commitTurn`, with the workspace captures the turn took.
    pub fn commitTurnWithCaptures(self: SessionSink, turn: types.HistoryTurn, language: types.ConversationLanguage, capture: Session.CaptureTurn) !void {
        switch (self) {
            .none => {},
            .v2 => |log| try log.commitTurnWithCaptures(turn, language, capture),
        }
    }

    /// The history was compacted: it now starts with `summary`.
    pub fn commitCompaction(
        self: SessionSink,
        summary: types.CompactedSummaryHistoryTurn,
        active_prefix: bool,
        retained_from: ?types.ContextHistoryCut,
    ) !void {
        switch (self) {
            .none => {},
            .v2 => |log| try log.commitCompaction(summary, active_prefix, retained_from),
        }
    }

    /// The open turn is dropped, for `reason`: a host left it out.
    pub fn dropOpenTurn(self: SessionSink, reason: []const u8) !void {
        switch (self) {
            .none => {},
            .v2 => |log| try log.dropOpenTurn(reason),
        }
    }

    /// A continued turn failed before it wrote anything of its own.
    pub fn endFailedContinuation(self: SessionSink) void {
        switch (self) {
            .none => {},
            .v2 => |log| log.endFailedContinuation(),
        }
    }

    /// The request a crash or a close left unfinished, to continue, or
    /// null when there is none.
    pub fn interruptedRequest(self: SessionSink) !?Session.InterruptedRequest {
        return switch (self) {
            .none => null,
            .v2 => |log| try log.interruptedRequest(),
        };
    }

    // -- the session's facts ------------------------------------------------

    /// A reply's usage.
    pub fn replyUsage(self: SessionSink, usage: types.Usage) !void {
        switch (self) {
            .none => {},
            .v2 => |log| try log.recordUsage(usage),
        }
    }

    /// The status a model request's recovery shows.
    pub fn routeRecoveryStatus(self: SessionSink, status: types.RouteRecoveryStatus) !void {
        switch (self) {
            .none => {},
            .v2 => |log| try log.saveModelRecovery(status),
        }
    }

    /// A prompt's images, which the store keeps once by name.
    pub fn promptImages(self: SessionSink, alloc: Allocator, images: []types.ImageAttachment) !void {
        switch (self) {
            .none => {},
            .v2 => |log| try log.savePromptImages(alloc, images),
        }
    }

    /// The title fx generated for the session, for `history`. Whether the
    /// store took it, which it does only while no title is set.
    pub fn generatedTitle(self: SessionSink, history: []const types.HistoryTurn, title: []const u8) !bool {
        return switch (self) {
            .none => false,
            .v2 => |log| try log.installGeneratedTitle(history, title),
        };
    }

    /// The client's own system prompt for the session.
    pub fn clientSystemPrompt(self: SessionSink, text: []const u8) !void {
        switch (self) {
            .none => {},
            .v2 => |log| try log.setClientPrompt(text),
        }
    }

    /// The client's system prompt as the store keeps it, owned by `alloc`,
    /// or null when it has none.
    pub fn savedClientPrompt(self: SessionSink, alloc: Allocator) !?[]u8 {
        return switch (self) {
            .none => null,
            .v2 => |log| try log.clientPrompt(alloc),
        };
    }

    /// The session's preferences changed to `preferences`.
    pub fn preferencesChanged(self: SessionSink, preferences: session_codec.DurableSessionPreferences) !void {
        switch (self) {
            .none => {},
            .v2 => |log| try log.setPreferences(preferences),
        }
    }

    /// The session's preferences as the store keeps them, owned by `alloc`.
    pub fn currentPreferences(self: SessionSink, alloc: Allocator) !session_codec.DurableSessionPreferences {
        return switch (self) {
            .none => error.SessionPersistenceUnavailable,
            .v2 => |log| try log.currentPreferences(alloc),
        };
    }

    // -- inputs -------------------------------------------------------------

    /// The host accepted `text` as an input; its id.
    pub fn inputAccepted(self: SessionSink, text: []const u8) !u64 {
        return switch (self) {
            .none => error.SessionPersistenceUnavailable,
            .v2 => |log| try log.recordInputAccepted(text),
        };
    }

    /// The host took back the input `input_id`.
    pub fn inputWithdrawn(self: SessionSink, input_id: u64) !void {
        switch (self) {
            .none => {},
            .v2 => |log| try log.recordInputWithdrawn(input_id),
        }
    }

    /// The host took back each input in `ids`.
    pub fn inputsWithdrawn(self: SessionSink, ids: []const u64) !void {
        switch (self) {
            .none => {},
            .v2 => |log| try log.recordInputsWithdrawn(ids),
        }
    }

    /// The inputs accepted and neither delivered nor taken back, in order.
    pub fn pendingAcceptedInputs(self: SessionSink, alloc: Allocator) !Session.PendingAcceptedInputs {
        return switch (self) {
            .none => error.SessionPersistenceUnavailable,
            .v2 => |log| try log.pendingAcceptedInputs(alloc),
        };
    }

    /// Reads the pending inputs page by page, or null when nothing keeps
    /// them.
    pub fn pendingInputsReader(self: SessionSink) ?session_adapter.PendingInputsReader {
        return switch (self) {
            .none => null,
            .v2 => |log| log.pendingInputsReader(),
        };
    }

    // -- reads --------------------------------------------------------------

    /// Visits the saved history, oldest turn first.
    pub fn visitHistory(self: SessionSink, alloc: Allocator, visitor: anytype) !void {
        switch (self) {
            .none => return error.SessionPersistenceUnavailable,
            .v2 => |log| try log.visitHistory(alloc, visitor),
        }
    }

    // -- history pages (`src/acp/history_pages.zig`) ------------------------

    /// Whether the store reads its history back a page at a time.
    pub fn readsHistoryPages(self: SessionSink) bool {
        return switch (self) {
            .none => false,
            .v2 => true,
        };
    }

    /// Where the history page that ends before `before`, or at the newest
    /// line when null, begins.
    pub fn historyPageStart(self: SessionSink, alloc: Allocator, before: ?session_adapter.LogCursor) !Session.PageStart {
        return switch (self) {
            .none => error.SessionPersistenceUnavailable,
            .v2 => |log| try log.historyPageStart(alloc, before),
        };
    }

    /// Whether `at` is a line a history page can begin at.
    pub fn isHistoryPageStart(self: SessionSink, alloc: Allocator, at: session_adapter.LogCursor) !bool {
        return switch (self) {
            .none => error.SessionPersistenceUnavailable,
            .v2 => |log| try log.isHistoryPageStart(alloc, at),
        };
    }

    /// Visits the saved history from `from`, or from the start when null, up
    /// to the line at `stop_offset`. Returns whether a damaged line stopped
    /// it first.
    pub fn visitHistoryRange(self: SessionSink, alloc: Allocator, from: ?session_adapter.LogCursor, stop_offset: ?u64, visitor: anytype) !bool {
        return switch (self) {
            .none => error.SessionPersistenceUnavailable,
            .v2 => |log| try log.visitHistoryRange(alloc, from, stop_offset, visitor),
        };
    }

    /// The newest line, where a paged load's pages end; null when it can't
    /// be read.
    pub fn historyEnd(self: SessionSink, alloc: Allocator) !?session_adapter.LogCursor {
        return switch (self) {
            .none => error.SessionPersistenceUnavailable,
            .v2 => |log| try log.historyEnd(alloc),
        };
    }

    /// Whether the line `at` names is still there, with its seq.
    pub fn hasHistoryLine(self: SessionSink, alloc: Allocator, at: session_adapter.LogCursor) !bool {
        return switch (self) {
            .none => error.SessionPersistenceUnavailable,
            .v2 => |log| try log.hasHistoryLine(alloc, at),
        };
    }

    /// What the store says of the session, or null when nothing keeps it.
    pub fn info(self: SessionSink, alloc: Allocator) !?Session.Info {
        return switch (self) {
            .none => null,
            .v2 => |log| try log.info(alloc),
        };
    }

    /// The session as a reopen restores it.
    pub fn durableState(self: SessionSink, alloc: Allocator, workspace: []const u8) !session_adapter.Resumed {
        return switch (self) {
            .none => error.SessionPersistenceUnavailable,
            .v2 => |log| try log.durableState(alloc, workspace),
        };
    }

    /// The capability that lets the session's children and artifacts reach
    /// its folder.
    pub fn childCapability(self: SessionSink) !*session_child_store.SessionChildCapability {
        return switch (self) {
            .none => error.SessionPersistenceUnavailable,
            .v2 => |log| try log.childCapability(),
        };
    }

    // -- what other modules keep in the store -------------------------------

    /// The tool identities shown for replay, as the store keeps them (D46),
    /// owned by `alloc`; empty when it keeps none.
    pub fn restoreToolIdentities(self: SessionSink, alloc: Allocator) Allocator.Error!tool_call_identities.Record {
        return switch (self) {
            .none => .{},
            .v2 => |log| try tool_call_identities.restore(alloc, log),
        };
    }

    /// Where the tool identities shown for replay are kept (D46).
    pub fn toolIdentityTarget(self: SessionSink) tool_call_identities.Target {
        return switch (self) {
            .none => .none,
            .v2 => |log| .{ .v2 = log },
        };
    }

    /// The log a workspace capture writes into, or null when the store
    /// keeps no captures.
    pub fn captureLog(self: SessionSink) ?*Session {
        return switch (self) {
            .none => null,
            .v2 => |log| log,
        };
    }

    /// The log that keeps the session's subagents (D22), or null when the
    /// store keeps none.
    pub fn childLog(self: SessionSink) ?*Session {
        return switch (self) {
            .none => null,
            .v2 => |log| log,
        };
    }
};

/// The lines of `source` above its top-level tests that name a field `.v2`,
/// but in a struct literal that sets it (`.{ .v2 = log }`). Zig's own parser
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
            if (tree.tokenTag(token + 2) == .equal) continue;
            try found.append(alloc, tree.tokenLocation(0, token).line + 1);
        }
    }
}

test "a field named v2 is found above the tests, but not in a literal that sets it or in a test" {
    const alloc = std.testing.allocator;
    var found: std.ArrayList(usize) = .empty;
    defer found.deinit(alloc);
    try namedLogFields(alloc,
        \\fn a(s: anytype) void {
        \\    s.sink.v2.close();
        \\    // s.v2.close();
        \\    _ = .{ .v2 = s };
        \\}
        \\test "x" {
        \\    s.v2.close();
        \\}
        \\fn b(s: anytype) void {
        \\    if (s.v2) |log| log.close();
        \\}
    , &found);
    try std.testing.expectEqualSlices(usize, &.{ 2, 10 }, found.items);
}

test "src/acp reaches the session log only through the sink" {
    const alloc = std.testing.allocator;
    // Set by `zig build test`.
    const root = @import("test_paths").source_root;
    const io = std.testing.io;
    var src = try std.Io.Dir.cwd().openDir(io, root, .{});
    defer src.close(io);
    var dir = try src.openDir(io, "acp", .{ .iterate = true });
    defer dir.close(io);
    var it = dir.iterate();
    var checked: usize = 0;
    var found: std.ArrayList(usize) = .empty;
    defer found.deinit(alloc);
    while (try it.next(io)) |entry| {
        if (entry.kind != .file or !std.mem.endsWith(u8, entry.name, ".zig")) continue;
        const source = try dir.readFileAllocOptions(io, entry.name, alloc, .limited(16 << 20), .of(u8), 0);
        defer alloc.free(source);
        found.clearRetainingCapacity();
        try namedLogFields(alloc, source, &found);
        for (found.items) |line| std.debug.print("src/acp/{s}:{d} reaches the session log past the sink; call SessionSink instead\n", .{ entry.name, line });
        if (found.items.len != 0) return error.BoundaryViolation;
        checked += 1;
    }
    try std.testing.expect(checked > 10);
}
