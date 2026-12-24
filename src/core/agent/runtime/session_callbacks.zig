//! The callbacks that save a turn's facts as the runtime reaches them:
//! `AgentRuntimeDeps.append_turn_piece`, `save_recovery_record`,
//! `recovery_checkpoint`, `record_usage`, `save_route_recovery_status` and
//! `save_prompt_images`.
//! Every native host (`fx acp`, `fx ask` and the TUI) saves them the same
//! way, under its session's write lock and through the session's sink, so a
//! host names only where its lock and its sink are. A host that keeps no
//! session wires none of them. The last test in this file keeps every other
//! production file from writing these facts to a session log itself.

const std = @import("std");
const types = @import("../../shared/types.zig");
const session_usage = @import("../../session_usage/session_usage.zig");
const deps = @import("deps.zig");
const session_sink = @import("../../session/session_sink.zig");
const debug_trace = @import("../../shared/debug_trace.zig");
const io_mod = @import("../../shared/io.zig");
const session_codec = @import("../../session/session_codec.zig");

const Allocator = std.mem.Allocator;
const SessionSink = session_sink.SessionSink;

/// Traces a store the host did not keep, as `event`. A cancel that refuses
/// the store is not a failed save, so it is not traced.
fn traceStoreFailed(sink: SessionSink, comptime event: []const u8, err: anyerror) void {
    if (err == error.Cancelled) return;
    debug_trace.logf("session", "event=" ++ event ++ " store={s} session={s} err={s}", .{ @tagName(sink), sink.traceId(), @errorName(err) });
}

/// The callbacks for a host whose runtime context is a `*Host`. `Access`
/// declares:
/// - `fn writeMutex(host: *Host) ?*std.Io.Mutex`: the lock that orders the
///   session's writes, or null while the host has no session.
/// - `fn sink(host: *Host) SessionSink`: the session's sink, read under that
///   lock.
/// - optionally `fn turnPieceSaved(host: *Host) void`, called under the lock
///   after the store holds a turn's piece.
/// - optionally `fn intentWaits(host: *Host, calls: []const types.ToolCall) bool`:
///   whether a call in `calls` must not start before the store holds its
///   intent. Without it, every batch waits.
/// - for `requestCheckpoint` and `checkpointCleared`: `fn model(host: *Host)
///   []const u8`, the model the turn's next request goes to, read under the
///   lock; `fn yieldRequested(host: *Host) bool`, whether the host asked the
///   turn to stop at its next safe point; and `fn turnEnding(host: *Host) !void`,
///   called under the lock before a cleared checkpoint ends the open turn.
pub fn SessionCallbacks(comptime Host: type, comptime Access: type) type {
    return struct {
        fn hostOf(raw: *anyopaque) *Host {
            return @ptrCast(@alignCast(raw));
        }

        /// `append_turn_piece`: the pieces finished so far, and the tool
        /// calls about to run, reach the store before the next request. A
        /// failed write goes back to the runtime, which decides: a failed
        /// prompt write at the turn's start is left to the turn's later
        /// writes, and a failed write of a step's tool calls or of the record
        /// before a request ends the turn, so no tool runs and no request
        /// goes out without its saved fact (`orchestrator.zig` test "running
        /// tool calls reach append_turn_piece before they run").
        pub fn turnProgress(raw: *anyopaque, progress: deps.TurnProgress) !void {
            const host = hostOf(raw);
            const mutex = Access.writeMutex(host) orelse return;
            const waits = if (comptime @hasDecl(Access, "intentWaits")) progress.running_calls.len != 0 and Access.intentWaits(host, progress.running_calls) else true;
            const sink, const intent = written: {
                mutex.lockUncancelable(io_mod.getIo());
                defer mutex.unlock(io_mod.getIo());
                const sink = Access.sink(host);
                if (!sink.keeps(.turn_pieces)) return;
                const intent = sink.turnProgress(
                    progress.user,
                    progress.execution,
                    progress.saved_execution,
                    .{ .calls = progress.running_calls, .assistant = progress.running_assistant, .waits = waits },
                    progress.recovery_record,
                ) catch |err| {
                    traceStoreFailed(sink, "turn_progress_save_failed", err);
                    return err;
                };
                if (intent == .stored) {
                    if (comptime @hasDecl(Access, "turnPieceSaved")) Access.turnPieceSaved(host);
                    return;
                }
                break :written .{ sink, intent };
            };
            // A journal's host answers on the reader thread, which takes the
            // lock too, so the wait runs outside it.
            sink.store(intent) catch |err| {
                traceStoreFailed(sink, "turn_progress_save_failed", err);
                return err;
            };
            if (comptime @hasDecl(Access, "turnPieceSaved")) {
                mutex.lockUncancelable(io_mod.getIo());
                defer mutex.unlock(io_mod.getIo());
                Access.turnPieceSaved(host);
            }
        }

        /// `recovery_checkpoint.set`: the turn so far reaches a store that
        /// keeps `checkpoints` before each model request, and its mark is
        /// stored before the request goes out. A turn whose host asked it to
        /// stop, or whose time to stop passed, stops at the save right before
        /// a request: the store records the yield with the checkpoint, and the
        /// request never goes out (`error.TurnYielded`). A cancel that refuses
        /// the store leaves the turn to commit from this checkpoint as
        /// interrupted.
        pub fn requestCheckpoint(raw: *anyopaque, checkpoint: session_codec.RecoveryCheckpoint) !void {
            const host = hostOf(raw);
            const mutex = Access.writeMutex(host) orelse return error.SessionPersistenceUnavailable;
            const stop_requested = Access.yieldRequested(host);
            const sink, const saved = saved: {
                mutex.lockUncancelable(io_mod.getIo());
                defer mutex.unlock(io_mod.getIo());
                const sink = Access.sink(host);
                if (!sink.keeps(.checkpoints)) return error.SessionPersistenceUnavailable;
                const saved = sink.requestCheckpoint(checkpoint, Access.model(host), stop_requested, io_mod.milliTimestamp()) catch |err| {
                    traceStoreFailed(sink, "checkpoint_save_failed", err);
                    return err;
                };
                break :saved .{ sink, saved };
            };
            // A journal's host answers on the reader thread, which takes the
            // lock too, so the wait runs outside it.
            if (saved.mark) |mark| sink.store(mark) catch |err| {
                traceStoreFailed(sink, "checkpoint_save_failed", err);
                if (err == error.Cancelled) {
                    mutex.lockUncancelable(io_mod.getIo());
                    defer mutex.unlock(io_mod.getIo());
                    try sink.checkpointCancelled(checkpoint);
                }
                return err;
            };
            if (!saved.yields) return;
            {
                mutex.lockUncancelable(io_mod.getIo());
                defer mutex.unlock(io_mod.getIo());
                try sink.turnYielded(checkpoint);
            }
            debug_trace.logf("session", "event=libfx_journal_turn_yielded session={s} requested={s}", .{ sink.traceId(), if (stop_requested) "host" else "deadline" });
            return error.TurnYielded;
        }

        /// `recovery_checkpoint.clear`: the open turn ends here, cancelled or
        /// stopped, so no resume continues it.
        pub fn checkpointCleared(raw: *anyopaque) !void {
            const host = hostOf(raw);
            const mutex = Access.writeMutex(host) orelse return error.SessionPersistenceUnavailable;
            mutex.lockUncancelable(io_mod.getIo());
            defer mutex.unlock(io_mod.getIo());
            const sink = Access.sink(host);
            if (!sink.keeps(.checkpoints)) return error.SessionPersistenceUnavailable;
            try Access.turnEnding(host);
            try sink.dropOpenTurn("cleared");
        }

        /// `save_recovery_record`: writes or clears the recovery record on
        /// the open turn, so a close saves it clean and a launch that
        /// continues the turn counts only real crashes
        /// (`tests/tla/recovery/HeadlessClose.tla` KillCounts). False when
        /// the store kept nothing.
        pub fn requestRecord(raw: *anyopaque, record: types.RecoveryRecordWrite) !bool {
            const host = hostOf(raw);
            const mutex = Access.writeMutex(host) orelse return false;
            mutex.lockUncancelable(io_mod.getIo());
            defer mutex.unlock(io_mod.getIo());
            const sink = Access.sink(host);
            const saved = (try sink.requestRecord(record)) orelse return false;
            try sink.store(saved);
            return true;
        }

        /// `sync_session_log`: what the turn wrote, its prompt first, is on
        /// disk before its request leaves fx, so a hard stop after the model
        /// has the prompt loses nothing (`RULES.md` R3.4). Held under the
        /// write lock, as a commit's sync is.
        pub fn syncWritten(raw: *anyopaque) !void {
            const host = hostOf(raw);
            const mutex = Access.writeMutex(host) orelse return;
            mutex.lockUncancelable(io_mod.getIo());
            defer mutex.unlock(io_mod.getIo());
            try Access.sink(host).syncWritten();
        }

        /// `record_usage`: each reply's usage reaches the log as it arrives,
        /// so a killed run keeps it (D92).
        pub fn replyUsage(raw: *anyopaque, reply: session_usage.Reply, _: deps.AgentRuntimeDeps.UsageScope) !void {
            const host = hostOf(raw);
            const mutex = Access.writeMutex(host) orelse return;
            mutex.lockUncancelable(io_mod.getIo());
            defer mutex.unlock(io_mod.getIo());
            try Access.sink(host).replyUsage(reply);
        }

        /// `save_route_recovery_status`: a recovery status reaches the log
        /// as a `model_recovery` item.
        pub fn routeRecoveryStatus(raw: *anyopaque, status: types.RouteRecoveryStatus) !void {
            const host = hostOf(raw);
            const mutex = Access.writeMutex(host) orelse return;
            mutex.lockUncancelable(io_mod.getIo());
            defer mutex.unlock(io_mod.getIo());
            try Access.sink(host).routeRecoveryStatus(status);
        }

        /// `save_prompt_images`: the prompt's images become the session's
        /// blobs before its first request (D89). A failed save is traced and
        /// keeps the rest inline, with no path, as D89 keeps an image the
        /// store does not save, so the turn goes on.
        pub fn promptImages(raw: *anyopaque, alloc: Allocator, images: []types.ImageAttachment) !void {
            const host = hostOf(raw);
            const mutex = Access.writeMutex(host) orelse return;
            mutex.lockUncancelable(io_mod.getIo());
            defer mutex.unlock(io_mod.getIo());
            const sink = Access.sink(host);
            const stored_id = sink.id() orelse return;
            sink.promptImages(alloc, images) catch |err| {
                debug_trace.logf("session", "event=sessions_v2_prompt_images_inline session={s} err={s}", .{ stored_id, @errorName(err) });
            };
        }
    };
}

const session_adapter = @import("../../session/session_adapter.zig");

const TestHost = struct {
    mutex: std.Io.Mutex = .init,
    has_session: bool = true,
    log: ?*session_adapter.Session = null,
    pieces_saved: usize = 0,

    const Callbacks = SessionCallbacks(TestHost, struct {
        pub fn writeMutex(host: *TestHost) ?*std.Io.Mutex {
            return if (host.has_session) &host.mutex else null;
        }

        pub fn sink(host: *TestHost) SessionSink {
            return .ofLog(host.log);
        }

        pub fn turnPieceSaved(host: *TestHost) void {
            host.pieces_saved += 1;
        }
    });
};

test "a host with no session, or with one no store keeps, saves nothing and runs no hook" {
    for ([_]bool{ false, true }) |has_session| {
        var host: TestHost = .{ .has_session = has_session };
        try TestHost.Callbacks.turnProgress(&host, .{ .user = .{ .text = @constCast("work") }, .execution = .{} });
        try std.testing.expect(!try TestHost.Callbacks.requestRecord(&host, .clear));
        try TestHost.Callbacks.replyUsage(&host, .{ .usage = .{ .input_tokens = 3 } }, .conversation);
        try TestHost.Callbacks.routeRecoveryStatus(&host, .{ .kind = .waiting, .attempt = 1, .failure = .rate_limited });
        var images = [_]types.ImageAttachment{};
        try TestHost.Callbacks.promptImages(&host, std.testing.allocator, &images);
        try std.testing.expectEqual(@as(usize, 0), host.pieces_saved);
    }
}

test "a saved session keeps the turn's piece and its record, and the hook runs after the piece" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "home");
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home);
    const second: [32]u8 = @splat(0x22);
    var session_id: []u8 = &.{};
    defer alloc.free(session_id);
    {
        var store = try session_adapter.Store.open(alloc, home);
        defer store.deinit(alloc);
        var model = "model".*;
        const log = try session_adapter.Session.create(alloc, &store, "/w", .ask, .{
            .preferences = .{ .model = &model, .effort = .auto, .fast_mode = false },
            .language = types.ConversationLanguage.default(),
            .permission_state = .{},
        });
        defer log.close();
        session_id = try alloc.dupe(u8, log.id());

        var host: TestHost = .{ .log = log };
        const first: [32]u8 = @splat(0x11);
        try TestHost.Callbacks.turnProgress(&host, .{
            .user = .{ .text = @constCast("resume me") },
            .execution = .{},
            .recovery_record = .{ .save = .{ .record = first } },
        });
        try std.testing.expectEqual(@as(usize, 1), host.pieces_saved);
        try std.testing.expect(try TestHost.Callbacks.requestRecord(&host, .clear));
        try std.testing.expect(try TestHost.Callbacks.requestRecord(&host, .{ .save = .{ .record = second } }));
        try TestHost.Callbacks.replyUsage(&host, .{ .usage = .{ .input_tokens = 3 } }, .conversation);
        try TestHost.Callbacks.routeRecoveryStatus(&host, .{ .kind = .waiting, .attempt = 1, .failure = .rate_limited });
        try std.testing.expectEqual(@as(usize, 1), host.pieces_saved);
    }

    // The turn stopped open: a launch that continues it sends its record.
    var reopened_store = try session_adapter.Store.open(alloc, home);
    defer reopened_store.deinit(alloc);
    const reopened = try session_adapter.Session.resumeSession(alloc, &reopened_store, .{ .id = session_id }, "/w", .ask);
    defer reopened.close();
    const interrupted = (try reopened.interruptedRequest()) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualSlices(u8, &second, &(interrupted.record orelse return error.TestUnexpectedResult));
}

const libfx_journal = @import("../../session/libfx_journal.zig");

/// A host whose session a libfx journal keeps, on a wire that keeps each
/// append's params and can refuse a store as a cancel does.
const JournalHost = struct {
    mutex: std.Io.Mutex = .init,
    /// The session's sink, which owns the journal.
    session: SessionSink = .none,
    appended: std.ArrayList(u8) = .empty,
    stores: usize = 0,
    stores_under_lock: usize = 0,
    cancel_stores: bool = false,
    fail_appends: bool = false,
    fail_stores: bool = false,
    stop_requested: bool = false,
    waits: bool = true,
    ends: usize = 0,

    fn init(self: *JournalHost) !void {
        try self.session.openJournalForTest(std.testing.allocator, "session", .{ .context = self, .append_fn = append, .flush_fn = flush }, false);
    }

    fn deinit(self: *JournalHost) void {
        self.session.close();
        self.appended.deinit(std.testing.allocator);
    }

    /// The session's journal, whose state the tests check.
    fn journal(self: *JournalHost) *libfx_journal.Journal {
        return @ptrCast(@alignCast(self.session.journalForTest()));
    }

    fn append(raw: *anyopaque, _: Allocator, params_json: []const u8) !void {
        const self: *JournalHost = @ptrCast(@alignCast(raw));
        if (self.fail_appends) return error.BrokenPipe;
        try self.appended.appendSlice(std.testing.allocator, params_json);
        try self.appended.append(std.testing.allocator, '\n');
    }

    fn flush(raw: *anyopaque, _: Allocator, _: []const u8) !void {
        const self: *JournalHost = @ptrCast(@alignCast(raw));
        // The host answers on the reader thread, which takes the lock too.
        if (self.mutex.tryLock()) self.mutex.unlock(io_mod.getIo()) else self.stores_under_lock += 1;
        self.stores += 1;
        if (self.cancel_stores) return error.Cancelled;
        if (self.fail_stores) return error.JournalFlushFailed;
    }

    fn count(self: *const JournalHost, comptime kind: []const u8) usize {
        return std.mem.count(u8, self.appended.items, "\"type\":\"" ++ kind ++ "\"");
    }

    const Callbacks = SessionCallbacks(JournalHost, struct {
        pub fn writeMutex(host: *JournalHost) ?*std.Io.Mutex {
            return &host.mutex;
        }

        pub fn sink(host: *JournalHost) SessionSink {
            return host.session;
        }

        pub fn intentWaits(host: *JournalHost, _: []const types.ToolCall) bool {
            return host.waits;
        }

        pub fn model(_: *JournalHost) []const u8 {
            return "fake/model";
        }

        pub fn yieldRequested(host: *JournalHost) bool {
            return host.stop_requested;
        }

        pub fn turnEnding(host: *JournalHost) !void {
            host.ends += 1;
        }
    });
};

fn testCheckpoint(alloc: Allocator) !session_codec.RecoveryCheckpoint {
    return .{
        .turn_id = 1,
        .user = .{ .text = try alloc.dupe(u8, "prompt") },
        .assistant_source = try alloc.dupe(u8, ""),
        .cause = .network_interrupted,
        .action = .retrying_request,
        .authority = .{ .provider = .gateway, .model = try alloc.dupe(u8, "fake/model") },
        .requested_fast_mode = false,
        .fast_mode = false,
        .max_provider_attempts = 3,
        .consumed_provider_attempts = 0,
        .outstanding_reservation = true,
    };
}

test "a journaled turn's calls reach the host before they run, and only a batch with effects waits for it" {
    var host: JournalHost = .{};
    try host.init();
    defer host.deinit();
    var calls = [_]types.ToolCall{.{ .id = @constCast("call-1"), .name = @constCast("lookup"), .arguments_json = @constCast("{}") }};
    // No running call: nothing to keep.
    try JournalHost.Callbacks.turnProgress(&host, .{ .user = .{ .text = @constCast("work") }, .execution = .{} });
    try std.testing.expectEqual(@as(usize, 0), host.appended.items.len);
    // A batch with effects waits for the host's store, outside the lock.
    try JournalHost.Callbacks.turnProgress(&host, .{ .user = .{ .text = @constCast("work") }, .execution = .{}, .running_calls = &calls });
    try std.testing.expectEqual(@as(usize, 1), host.count("tool_intent"));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, host.appended.items, "\"barrier\":true"));
    try std.testing.expectEqual(@as(usize, 1), host.stores);
    try std.testing.expectEqual(@as(usize, 0), host.stores_under_lock);
    // One that runs ahead of its intent sends it and does not wait.
    host.waits = false;
    try JournalHost.Callbacks.turnProgress(&host, .{ .user = .{ .text = @constCast("work") }, .execution = .{}, .running_calls = &calls });
    try std.testing.expectEqual(@as(usize, 2), host.count("tool_intent"));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, host.appended.items, "\"barrier\":true"));
    try std.testing.expectEqual(@as(usize, 1), host.stores);
}

test "a turn piece the store fails to save is traced with the store's name" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(dir);
    const trace_path = try std.Io.Dir.path.join(alloc, &.{ dir, "trace.log" });
    defer alloc.free(trace_path);
    debug_trace.resetForTest();
    defer debug_trace.resetForTest();
    try debug_trace.configureForTest(alloc, trace_path);
    var host: JournalHost = .{};
    try host.init();
    defer host.deinit();
    host.fail_appends = true;
    var calls = [_]types.ToolCall{.{ .id = @constCast("call-1"), .name = @constCast("lookup"), .arguments_json = @constCast("{}") }};
    if (JournalHost.Callbacks.turnProgress(&host, .{ .user = .{ .text = @constCast("work") }, .execution = .{}, .running_calls = &calls })) |_| {
        return error.TestUnexpectedResult;
    } else |_| {}
    debug_trace.resetForTest();
    var file = try std.Io.Dir.openFileAbsolute(io_mod.getIo(), trace_path, .{});
    defer file.close(io_mod.getIo());
    const trace = try io_mod.readFileToEnd(alloc, &file, 64 * 1024);
    defer alloc.free(trace);
    try std.testing.expect(std.mem.find(u8, trace, "event=turn_progress_save_failed store=journal session=session err=") != null);
}

test "a store the host fails is traced with the store's name, and a cancel's refusal is not" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(dir);
    const trace_path = try std.Io.Dir.path.join(alloc, &.{ dir, "trace.log" });
    defer alloc.free(trace_path);
    debug_trace.resetForTest();
    defer debug_trace.resetForTest();
    try debug_trace.configureForTest(alloc, trace_path);
    var calls = [_]types.ToolCall{.{ .id = @constCast("call-1"), .name = @constCast("lookup"), .arguments_json = @constCast("{}") }};
    var checkpoint = try testCheckpoint(alloc);
    defer checkpoint.deinit(alloc);
    {
        // A batch with effects waits for the host's store, which fails.
        var host: JournalHost = .{};
        try host.init();
        defer host.deinit();
        host.fail_stores = true;
        try std.testing.expectError(error.JournalFlushFailed, JournalHost.Callbacks.turnProgress(&host, .{ .user = .{ .text = @constCast("work") }, .execution = .{}, .running_calls = &calls }));
    }
    {
        var host: JournalHost = .{};
        try host.init();
        defer host.deinit();
        host.fail_stores = true;
        host.journal().startTurn();
        try std.testing.expectError(error.JournalFlushFailed, JournalHost.Callbacks.requestCheckpoint(&host, checkpoint));
    }
    {
        // A cancel that refuses the store is not a failed save.
        var host: JournalHost = .{};
        try host.init();
        defer host.deinit();
        host.cancel_stores = true;
        try std.testing.expectError(error.Cancelled, JournalHost.Callbacks.turnProgress(&host, .{ .user = .{ .text = @constCast("work") }, .execution = .{}, .running_calls = &calls }));
    }
    {
        // A checkpoint the journal fails to append.
        var host: JournalHost = .{};
        try host.init();
        defer host.deinit();
        host.fail_appends = true;
        host.journal().startTurn();
        try std.testing.expectError(error.BrokenPipe, JournalHost.Callbacks.requestCheckpoint(&host, checkpoint));
    }
    {
        // Nor is a cancel that refuses a checkpoint's store.
        var host: JournalHost = .{};
        try host.init();
        defer host.deinit();
        host.cancel_stores = true;
        host.journal().startTurn();
        try std.testing.expectError(error.Cancelled, JournalHost.Callbacks.requestCheckpoint(&host, checkpoint));
    }
    debug_trace.resetForTest();
    var file = try std.Io.Dir.openFileAbsolute(io_mod.getIo(), trace_path, .{});
    defer file.close(io_mod.getIo());
    const trace = try io_mod.readFileToEnd(alloc, &file, 64 * 1024);
    defer alloc.free(trace);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, trace, "event=turn_progress_save_failed store=journal session=session err=JournalFlushFailed"));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, trace, "event=checkpoint_save_failed store=journal session=session err=JournalFlushFailed"));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, trace, "event=checkpoint_save_failed store=journal session=session err=BrokenPipe"));
    try std.testing.expectEqual(@as(usize, 0), std.mem.count(u8, trace, "err=Cancelled"));
}

test "a journaled checkpoint is stored before the request, and a yield stops the turn there with its barrier stored" {
    const alloc = std.testing.allocator;
    var host: JournalHost = .{};
    try host.init();
    defer host.deinit();
    var checkpoint = try testCheckpoint(alloc);
    defer checkpoint.deinit(alloc);
    // The turn's first checkpoint carries the prompt: a barrier.
    host.journal().startTurn();
    try JournalHost.Callbacks.requestCheckpoint(&host, checkpoint);
    try std.testing.expectEqual(@as(usize, 1), host.count("turn_progress"));
    try std.testing.expectEqual(@as(usize, 1), host.stores);
    try std.testing.expectEqual(@as(usize, 0), host.stores_under_lock);
    // Once a request went out, a host's stop request stops the turn at the
    // save before the next one.
    host.journal().quiesce.sent = true;
    host.stop_requested = true;
    try std.testing.expectError(error.TurnYielded, JournalHost.Callbacks.requestCheckpoint(&host, checkpoint));
    try std.testing.expectEqual(@as(usize, 1), host.count("turn_yielded"));
    try std.testing.expectEqual(@as(usize, 2), host.stores);
    try std.testing.expect(host.journal().pending_resume != null);
    try std.testing.expect(host.journal().pending_resume_yielded);
}

test "a cancel that refuses a journaled checkpoint's store keeps it for the interrupted commit, and a clear ends the turn after the host's steers" {
    const alloc = std.testing.allocator;
    var host: JournalHost = .{};
    try host.init();
    defer host.deinit();
    var checkpoint = try testCheckpoint(alloc);
    defer checkpoint.deinit(alloc);
    host.journal().startTurn();
    host.cancel_stores = true;
    try std.testing.expectError(error.Cancelled, JournalHost.Callbacks.requestCheckpoint(&host, checkpoint));
    var kept = host.journal().takeCancelledProgress() orelse return error.TestUnexpectedResult;
    kept.deinit(alloc);
    try std.testing.expect(host.journal().progress_open);
    try JournalHost.Callbacks.checkpointCleared(&host);
    try std.testing.expectEqual(@as(usize, 1), host.ends);
    try std.testing.expectEqual(@as(usize, 1), host.count("turn_progress_cleared"));
}

/// The session log's calls that write the facts these callbacks save.
const log_writes = [_][]const u8{ "appendProgressWithRecord", "saveRecovery", "recordUsage", "saveModelRecovery", "savePromptImages" };

/// The files that may make those calls: the log itself, the sink's backend
/// for it, and a subagent's run, which writes its usage and recovery status
/// to its own child log, a log no host lock guards.
const log_writers = [_][]const u8{ "core/session/session_adapter.zig", "core/session/session_sink.zig", "core/subagent/agent_adapter.zig" };

/// The lines of `source` above its top-level tests that call one of
/// `log_writes` as a method. Zig's own parser reads the file, so a comment
/// or a string is never counted.
fn logWriteCalls(alloc: Allocator, source: [:0]const u8, found: *std.ArrayList(usize)) !void {
    var tree = try std.zig.Ast.parse(alloc, source, .{ .mode = .zig });
    defer tree.deinit(alloc);
    for (tree.rootDecls()) |decl| {
        if (tree.nodeTag(decl) == .test_decl) continue;
        var token = tree.firstToken(decl);
        while (token + 2 <= tree.lastToken(decl)) : (token += 1) {
            if (tree.tokenTag(token) != .period or tree.tokenTag(token + 1) != .identifier or tree.tokenTag(token + 2) != .l_paren) continue;
            const name = tree.tokenSlice(token + 1);
            for (log_writes) |write| {
                if (!std.mem.eql(u8, name, write)) continue;
                try found.append(alloc, tree.tokenLocation(0, token).line + 1);
                break;
            }
        }
    }
}

test "a call that writes one of these facts to a session log is found above the tests" {
    const alloc = std.testing.allocator;
    var found: std.ArrayList(usize) = .empty;
    defer found.deinit(alloc);
    try logWriteCalls(alloc,
        \\fn a(ctx: anytype) !void {
        \\    try ctx.v2.?.appendProgressWithRecord(u, e, null, .{}, .keep);
        \\    // ctx.v2.?.recordUsage(usage);
        \\    _ = "x.saveRecovery(record)";
        \\    _ = try agent.session_persistence.v2.?.saveRecovery(record);
        \\}
        \\test "x" {
        \\    try log.recordUsage(usage);
        \\}
        \\fn b(log: anytype) !void {
        \\    try log.saveModelRecovery(status);
        \\    log.savePromptImages(alloc, images) catch |err| return err;
        \\    try log.recordUsage(usage);
        \\    const recordUsage = 1;
        \\    _ = recordUsage;
        \\}
    , &found);
    try std.testing.expectEqualSlices(usize, &.{ 2, 5, 11, 12, 13 }, found.items);
}

test "no host writes a turn's facts to a session log past these callbacks" {
    const alloc = std.testing.allocator;
    // Set by `zig build test`.
    const root = @import("test_paths").source_root;
    const io = std.testing.io;
    var src = try std.Io.Dir.cwd().openDir(io, root, .{ .iterate = true });
    defer src.close(io);
    var walker = try src.walk(alloc);
    defer walker.deinit();
    var checked: usize = 0;
    var violations: usize = 0;
    var found: std.ArrayList(usize) = .empty;
    defer found.deinit(alloc);
    files: while (try walker.next(io)) |entry| {
        if (entry.kind != .file or !std.mem.endsWith(u8, entry.path, ".zig")) continue;
        for (log_writers) |writer| if (std.mem.eql(u8, entry.path, writer)) continue :files;
        checked += 1;
        const source = try src.readFileAllocOptions(io, entry.path, alloc, .limited(64 << 20), .of(u8), 0);
        defer alloc.free(source);
        const named = for (log_writes) |write| {
            if (std.mem.find(u8, source, write) != null) break true;
        } else false;
        if (!named) continue;
        found.clearRetainingCapacity();
        try logWriteCalls(alloc, source, &found);
        for (found.items) |line| std.debug.print("src/{s}:{d} writes a turn's fact to the session log itself; wire `SessionCallbacks` instead\n", .{ entry.path, line });
        violations += found.items.len;
    }
    try std.testing.expectEqual(@as(usize, 0), violations);
    try std.testing.expect(checked > 500);
}
