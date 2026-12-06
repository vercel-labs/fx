//! The callbacks that save a turn's facts as the runtime reaches them:
//! `AgentRuntimeDeps.append_turn_piece`, `save_recovery_record`,
//! `record_usage`, `save_route_recovery_status` and `save_prompt_images`.
//! Every native host (`fx acp`, `fx ask` and the TUI) saves them the same
//! way, under its session's write lock and through the session's sink, so a
//! host names only where its lock and its sink are. A host that keeps no
//! session wires none of them. The last test in this file keeps every other
//! production file from writing these facts to a session log itself.

const std = @import("std");
const types = @import("../../shared/types.zig");
const deps = @import("deps.zig");
const session_sink = @import("../../session/session_sink.zig");
const debug_trace = @import("../../shared/debug_trace.zig");
const io_mod = @import("../../shared/io.zig");

const Allocator = std.mem.Allocator;
const SessionSink = session_sink.SessionSink;

/// The callbacks for a host whose runtime context is a `*Host`. `Access`
/// declares:
/// - `fn writeMutex(host: *Host) ?*std.Io.Mutex`: the lock that orders the
///   session's writes, or null while the host has no session.
/// - `fn sink(host: *Host) SessionSink`: the session's sink, read under that
///   lock.
/// - optionally `fn turnPieceSaved(host: *Host) void`, called under the lock
///   after the store holds a turn's piece.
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
            mutex.lockUncancelable(io_mod.getIo());
            defer mutex.unlock(io_mod.getIo());
            const sink = Access.sink(host);
            const stored_id = sink.id() orelse return;
            const intent = sink.turnProgress(
                progress.user,
                progress.execution,
                progress.saved_execution,
                .{ .calls = progress.running_calls, .assistant = progress.running_assistant },
                progress.recovery_record,
            ) catch |err| {
                debug_trace.logf("session", "event=sessions_v2_stream_failed session={s} err={s}", .{ stored_id, @errorName(err) });
                return err;
            };
            try sink.store(intent);
            if (comptime @hasDecl(Access, "turnPieceSaved")) Access.turnPieceSaved(host);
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

        /// `record_usage`: each reply's usage reaches the log as it arrives,
        /// so a killed run keeps it (D92).
        pub fn replyUsage(raw: *anyopaque, usage: types.Usage) !void {
            const host = hostOf(raw);
            const mutex = Access.writeMutex(host) orelse return;
            mutex.lockUncancelable(io_mod.getIo());
            defer mutex.unlock(io_mod.getIo());
            try Access.sink(host).replyUsage(usage);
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
            return if (host.log) |log| .{ .v2 = log } else .none;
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
        try TestHost.Callbacks.replyUsage(&host, .{ .input_tokens = 3 });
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
        try TestHost.Callbacks.replyUsage(&host, .{ .input_tokens = 3 });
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
            if (std.mem.indexOf(u8, source, write) != null) break true;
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
