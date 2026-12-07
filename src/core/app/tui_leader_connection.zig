//! One connection to the TUI's leader socket. It serves `initialize` and `session/load` of the
//! session the TUI leads, and answers every other request with `-32601`: until S14b a joiner of a
//! TUI session only reads it (`src/protocol/spec/sh-fx.md`, the TUI leader's known limit).
//!
//! The connection reads only what `Served` points at: the served session, which the UI thread
//! publishes into, and the model cache, through the cache's own lock. Neither lives in the app,
//! which moves by value. A load builds its answer before the join takes the audience lock, so no
//! lock is held across a catalog read and a replay at once.
const std = @import("std");
const image_snapshots = @import("../../builtins/image_snapshots.zig");
const jsonrpc = @import("../../protocol/jsonrpc.zig");
const acp_types = @import("../../protocol/acp/types.zig");
const sh_fx = @import("../../protocol/fx/sh_fx.zig");
const connection = @import("../../protocol/libfx/connection.zig");
const frame_writer = @import("../../protocol/libfx/writer.zig");
const history_replay = @import("../../protocol/libfx/history_replay.zig");
const session_info = @import("../../protocol/libfx/session_info.zig");
const fx_messages = @import("../../protocol/libfx/fx_messages.zig");
const frame_loop = @import("../../acp/frame_loop.zig");
const leader_mod = @import("../../acp/leader.zig");
const leader_start = @import("../../acp/leader_start.zig");
const session_join = @import("../../acp/session_join.zig");
const transport = @import("../../acp/transport.zig");
const libfx = @import("../../libfx/lib.zig");
const image_attachments = @import("../images/image_attachments.zig");
const builtin_tools = @import("../../builtins/tools.zig");
const builtin_modes = @import("../../builtins/modes.zig");
const build_options = @import("build_options");
const model_cache_runtime = @import("model_cache_runtime.zig");
const tui_served_session = @import("tui_served_session.zig");

const Allocator = std.mem.Allocator;
const ErrorCode = jsonrpc.ErrorCode;
const io_mod = libfx.io_mod;
const debug_trace = libfx.debug_trace;
const types = libfx.types;
const tool_dispatch = libfx.tool_dispatch;
const catalog_state = libfx.catalog_state;
const agent_tool_presentation = libfx.agent_tool_presentation;
const session_adapter = libfx.session_adapter;
const ServedSession = tui_served_session.ServedSession;

/// The extensions a TUI leader serves now (R-S14a3-init). Each capability it leaves out comes
/// with a later slice: `sh.fx/sessionClients` with S14a-4, which sends the clients list as fx acp
/// does; `sessionCapabilities.list` and `.status` and `sh.fx/listChanges` with S14e,
/// `sh.fx/hooks` and `keepTurnOnDisconnect` with S14b; `session/new` and MCP servers are not
/// served on a leader socket.
pub const served_extensions: sh_fx.Set = .initMany(&.{.session_state});

/// What every connection of the socket reads. Made by the leader runtime before the socket
/// starts, freed after it stops.
pub const Served = struct {
    session: *ServedSession,
    model_cache: *model_cache_runtime.Runtime,
    leader_info: leader_start.LeaderInfo,

    pub fn runner(self: *Served) leader_mod.ConnectionRunner {
        return .{ .context = self, .run = runConnection };
    }
};

fn runConnection(context: ?*anyopaque, reader: transport.Reader, writer: frame_writer.Writer) void {
    const served: *Served = @ptrCast(@alignCast(context.?));
    var state = Connection{ .served = served, .writer = writer, .connection_id = connection.newConnectionId() };
    frame_loop.run(Handlers, &state, std.heap.c_allocator, reader);
    // Before `writer` goes: no audience writes to it after this (R-S14a3-member).
    served.session.leave(state.connection_id);
}

const Connection = struct {
    served: *Served,
    writer: frame_writer.Writer,
    connection_id: connection.ConnectionId,
    initialized: bool = false,
    extensions: sh_fx.Set = .empty,
    client_notices: bool = false,
    client_compaction: bool = false,
    terminate_connection: bool = false,
};

// The frame answers match fx acp's frame loop (`src/acp/server.zig` answerTooDeepFrame).
const Handlers = struct {
    pub fn reap(_: *Connection) void {}

    pub fn tooDeep(state: *Connection, alloc: Allocator, too_deep: jsonrpc.TooDeep, _: usize) !void {
        switch (too_deep) {
            .notification => {},
            .answer => |id| try state.writer.writeError(alloc, id, .{
                .code = ErrorCode.invalid_request,
                .message = "Frame nests too deeply",
            }),
        }
    }

    pub fn response(_: *Connection, _: Allocator, _: *jsonrpc.Message) void {}

    pub fn notification(_: *Connection, _: Allocator, _: *jsonrpc.Message) !void {}

    pub fn request(state: *Connection, alloc: Allocator, msg: *jsonrpc.Message) !void {
        if (std.mem.eql(u8, msg.method, "initialize")) return handleInitialize(state, alloc, msg);
        if (!isServed(msg.method)) return state.writer.writeError(alloc, msg.id, .{
            .code = ErrorCode.method_not_found,
            .message = "Method not found",
        });
        if (!state.initialized) return state.writer.writeError(alloc, msg.id, .{
            .code = ErrorCode.invalid_request,
            .message = "Not initialized. Call initialize first.",
        });
        return handleLoad(state, alloc, msg);
    }

    pub fn requestFailed(err: anyerror) jsonrpc.RpcError {
        return .{ .code = ErrorCode.internal_error, .message = @errorName(err) };
    }
};

/// The methods besides `initialize` that this socket serves.
fn isServed(method: []const u8) bool {
    return std.mem.eql(u8, method, "session/load");
}

fn handleInitialize(state: *Connection, alloc: Allocator, msg: *jsonrpc.Message) !void {
    if (state.initialized) return state.writer.writeError(alloc, msg.id, .{
        .code = ErrorCode.invalid_request,
        .message = "Already initialized",
    });
    const client = parseClient(alloc, msg.params_raw) catch return state.writer.writeError(alloc, msg.id, .{
        .code = ErrorCode.invalid_params,
        .message = "Invalid initialize params",
    });
    state.extensions = client.extensions;
    state.client_notices = client.notices;
    state.client_compaction = client.compaction;
    var arena_state: std.heap.ArenaAllocator = .init(alloc);
    defer arena_state.deinit();
    const leader = (try leader_start.leaderMeta(arena_state.allocator(), state.served.leader_info)) orelse {
        debug_trace.logf("acp", "event=leader_sessions_unlisted", .{});
        return state.writer.writeError(alloc, msg.id, .{
            .code = ErrorCode.internal_error,
            .message = "Could not list the sessions this process leads",
        });
    };
    try writeInitializeAnswer(alloc, &state.writer, msg.id, leader, answerClientId(state.extensions, state.connection_id));
    state.initialized = true;
}

/// The TUI's `initialize` answer: only what it serves (`served_extensions`), the leader entry,
/// and the client id when it serves `sh.fx/sessionClients` and the client lists it.
fn writeInitializeAnswer(alloc: Allocator, writer: *frame_writer.Writer, id: ?jsonrpc.RequestId, leader: acp_types.LeaderMeta, client_id: ?u64) !void {
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    try acp_types.writeInitializeResponse(&out.writer, build_options.app_version, acp_types.answerCapabilities(.{
        .extensions = served_extensions,
    }, leader, client_id));
    try writer.writeResponse(alloc, id, out.writer.buffered());
}

/// As fx acp gives it (`src/acp/server.zig` answerClientId), and only while the TUI serves the
/// extension that the id belongs to.
fn answerClientId(extensions: sh_fx.Set, id: connection.ConnectionId) ?u64 {
    if (!served_extensions.contains(.session_clients)) return null;
    if (!extensions.contains(.session_clients)) return null;
    return connection.clientNumber(id);
}

const Client = struct {
    extensions: sh_fx.Set = .empty,
    notices: bool = false,
    compaction: bool = false,
};

/// What a joiner's replay reads of its `initialize` params, by fx acp's rules
/// (`src/acp/server.zig` parseInitializeRequest).
fn parseClient(alloc: Allocator, params: ?[]const u8) !Client {
    const raw = params orelse return error.InvalidInitializeParams;
    const parsed = std.json.parseFromSlice(std.json.Value, alloc, raw, .{}) catch return error.InvalidInitializeParams;
    defer parsed.deinit();
    if (parsed.value != .object) return error.InvalidInitializeParams;
    const version = parsed.value.object.get("protocolVersion") orelse return error.InvalidInitializeParams;
    if (version != .integer or version.integer < 0 or version.integer > std.math.maxInt(u16)) return error.InvalidInitializeParams;
    var client: Client = .{};
    const capabilities = parsed.value.object.get("clientCapabilities") orelse return client;
    if (capabilities != .object) return client;
    if (capabilities.object.get("session")) |session| if (session == .object) {
        if (session.object.get("notices")) |notices| client.notices = notices == .object;
        if (session.object.get("compaction")) |compaction| client.compaction = compaction == .object;
    };
    client.extensions = sh_fx.clientList(capabilities.object);
    return client;
}

fn handleLoad(state: *Connection, alloc: Allocator, msg: *jsonrpc.Message) !void {
    const params = msg.params_raw orelse return state.writer.writeError(alloc, msg.id, .{
        .code = ErrorCode.invalid_params,
        .message = "Missing params",
    });
    const parsed = std.json.parseFromSlice(std.json.Value, alloc, params, .{}) catch
        return state.writer.writeError(alloc, msg.id, .{ .code = ErrorCode.invalid_params, .message = "Invalid params" });
    defer parsed.deinit();
    const session_id = id: {
        if (parsed.value == .object) if (parsed.value.object.get("sessionId")) |value| if (value == .string) break :id value.string;
        return state.writer.writeError(alloc, msg.id, .{ .code = ErrorCode.invalid_params, .message = "Missing sessionId" });
    };
    const served = state.served.session;
    const entry = switch (served.pin(session_id)) {
        .pinned => |entry| entry,
        .closing => return state.writer.writeError(alloc, msg.id, session_join.closingSessionRefused(session_id)),
        .not_served => return state.writer.writeError(alloc, msg.id, jsonrpc.sessionNotFound("Session not found", session_id)),
    };
    defer served.unpin(entry);
    // The joiner reads the session, never its cwd or MCP servers, as a follower in fx acp does.
    const answer = try buildAnswer(state, alloc, entry);
    defer alloc.free(answer);
    // Copied before the join's audience hold: no code takes the served-session lock under it.
    var join: Join = .{ .entry = entry, .connection = state, .state = served.copyState() };
    try session_join.joinSession(join.view(), alloc, msg.id, .load, answer);
}

/// The `session/load` answer from the settings the UI thread published and the catalog, read
/// through the cache's own lock. The caller frees the bytes.
fn buildAnswer(state: *Connection, alloc: Allocator, entry: *ServedSession.Entry) ![]u8 {
    var arena_state: std.heap.ArenaAllocator = .init(alloc);
    defer arena_state.deinit();
    const settings = try state.served.session.copySettings(arena_state.allocator());
    const catalog = state.served.model_cache.lockCatalog();
    defer state.served.model_cache.unlockCatalog();
    return session_join.writeAnswer(alloc, .{
        .mode_id = settings.mode_id,
        .provider = settings.provider,
        // The TUI's custom providers are not served to a joiner yet.
        .provider_definitions = null,
        .model = settings.model,
        .model_catalog = catalog.entries,
        .mode_registry = builtin_modes.registry,
        .permission_mode = state.extensions.contains(.permission_mode),
        .effort = settings.effort,
        .fast = settings.fast,
        .ultrafast = settings.ultrafast,
    }, entry.folder);
}

/// One join of the pinned entry by one connection: the ops of `session_join.View`.
const Join = struct {
    entry: *ServedSession.Entry,
    connection: *Connection,
    /// The session's state when the join began, for a joiner that lists `sh.fx/sessionState`.
    state: sh_fx.SessionState,

    fn view(self: *Join) session_join.View {
        return .{
            .context = self,
            .ops = &join_ops,
            .session_id = self.entry.id,
            .running_copy = &self.entry.running_copy,
            .writer = &self.connection.writer,
            .member_alloc = self.connection.served.session.alloc,
        };
    }

    fn of(ctx: *anyopaque) *Join {
        return @ptrCast(@alignCast(ctx));
    }

    fn lockAudience(ctx: *anyopaque) void {
        of(ctx).entry.audience.lockUncancelable(io_mod.getIo());
    }

    fn unlockAudience(ctx: *anyopaque) void {
        of(ctx).entry.audience.unlock(io_mod.getIo());
    }

    fn closeDecided(ctx: *anyopaque) bool {
        return of(ctx).entry.closing.load(.acquire);
    }

    fn memberOf(joiner: session_join.Joiner) *tui_served_session.Member {
        return @ptrCast(@alignCast(joiner.handle.?));
    }

    fn reserveMember(ctx: *anyopaque) Allocator.Error!void {
        const self = of(ctx);
        return self.entry.joiners.members.ensureUnusedCapacity(self.connection.served.session.alloc, 1);
    }

    /// The joiner's record, which the entry's audience owns once it is listed.
    fn makeJoiner(ctx: *anyopaque, alloc: Allocator) anyerror!session_join.Joiner {
        const state = of(ctx).connection;
        const member = try alloc.create(tui_served_session.Member);
        member.* = .{
            .connection_id = state.connection_id,
            .writer = &state.writer,
            .extensions = state.extensions,
            .client_notices = state.client_notices,
            .client_compaction = state.client_compaction,
        };
        return member.joiner();
    }

    fn destroyJoiner(ctx: *anyopaque, joiner: session_join.Joiner) void {
        memberOf(joiner).destroy(of(ctx).connection.served.session.alloc);
    }

    fn listPending(ctx: *anyopaque, joiner: session_join.Joiner) bool {
        const member = memberOf(joiner);
        member.pending = .{ .alloc = of(ctx).connection.served.session.alloc };
        return of(ctx).entry.joiners.listLocked(member);
    }

    /// The TUI's commit saves the turn in a hold of this audience lock (`ServedSession.holdForCommit`),
    /// so the count read here falls between saved turns.
    fn recordPosition(ctx: *anyopaque) u64 {
        return of(ctx).entry.handle.recordCount();
    }

    fn captureState(ctx: *anyopaque) sh_fx.SessionState {
        return of(ctx).state;
    }

    // The TUI sends no list of clients until it serves `sh.fx/sessionClients` (S14a-4).
    fn captureClientsList(_: *anyopaque, _: session_join.Joiner, _: Allocator) anyerror!?[]u8 {
        return null;
    }

    fn goLive(ctx: *anyopaque, joiner: session_join.Joiner) bool {
        const self = of(ctx);
        return self.entry.joiners.goLiveLocked(self.connection.served.session.alloc, self.entry.id, joiner.connection_id);
    }

    fn unlistJoiner(ctx: *anyopaque, connection_id: connection.ConnectionId) void {
        const self = of(ctx);
        _ = self.entry.joiners.removeLocked(self.connection.served.session.alloc, connection_id);
    }

    // The connection finds its records at its end through `ServedSession.leave`, so it keeps no
    // list of its own.
    fn addMembership(_: *anyopaque, _: session_join.Joiner) void {}

    // A joiner answers no permission question of the TUI's (S12).
    fn dropOpenPermission(_: *anyopaque, _: connection.ConnectionId) void {}

    fn claimOpenPermission(_: *anyopaque, _: session_join.Joiner, _: Allocator) anyerror!?session_join.ClaimedQuestion {
        return null;
    }

    fn writeOpenPermission(_: *anyopaque, _: session_join.Joiner, _: Allocator, _: session_join.ClaimedQuestion) anyerror!void {}

    fn flushClientsList(_: *anyopaque) void {}

    fn sendSavedHistory(ctx: *anyopaque, joiner: session_join.Joiner, alloc: Allocator, position: u64) anyerror!void {
        const self = of(ctx);
        var sources: agent_tool_presentation.ReplayedSavedOutputSources = .{};
        defer sources.deinit(alloc);
        var host: ReplayHost = .{ .alloc = alloc, .saved = self.entry.handle, .position = position, .workspace_root = self.entry.folder, .sources = &sources };
        return history_replay.sendSavedHistory(host.view(self.entry.id, joiner), alloc);
    }

    /// The saved title and time, as fx acp sends them to a follower; nothing when the session has
    /// no saved title yet.
    fn sendSessionInfo(ctx: *anyopaque, joiner: session_join.Joiner, alloc: Allocator) anyerror!void {
        const self = of(ctx);
        const info = try self.entry.handle.info(alloc);
        defer if (info.title) |title| alloc.free(title);
        const title = info.title orelse return;
        const updated_at_ms = if (info.updated_ms > 0) info.updated_ms else io_mod.milliTimestamp();
        const updated_at = (try fx_messages.formatIso8601(alloc, std.math.clamp(updated_at_ms, 0, libfx.local_time.max_timestamp_ms))) orelse return error.TimestampOutOfRange;
        defer alloc.free(updated_at);
        const params = try session_info.sessionInfoParams(alloc, self.entry.id, title, updated_at);
        defer alloc.free(params);
        try joiner.writer.writeNotification(alloc, "session/update", params);
    }
};

const join_ops: session_join.View.Ops = .{
    .lock_audience = Join.lockAudience,
    .unlock_audience = Join.unlockAudience,
    .close_decided = Join.closeDecided,
    .reserve_member = Join.reserveMember,
    .make_joiner = Join.makeJoiner,
    .destroy_joiner = Join.destroyJoiner,
    .list_pending = Join.listPending,
    .unlist_joiner = Join.unlistJoiner,
    .record_position = Join.recordPosition,
    .capture_state = Join.captureState,
    .claim_open_permission = Join.claimOpenPermission,
    .write_open_permission = Join.writeOpenPermission,
    .drop_open_permission = Join.dropOpenPermission,
    .go_live = Join.goLive,
    .capture_clients_list = Join.captureClientsList,
    .add_membership = Join.addMembership,
    .flush_clients_list = Join.flushClientsList,
    .send_saved_history = Join.sendSavedHistory,
    .send_session_info = Join.sendSessionInfo,
};

/// The TUI's facts for the shared history walk (`history_replay.ReplayView`), as fx acp's
/// `FxReplayHost` (`src/acp/sessions.zig`) gives them, from the saved log alone. The TUI's MCP host
/// and the identities it recorded move with the app, so a joiner's replay of an MCP call carries
/// no identity: the drift golden names that difference.
const ReplayHost = struct {
    /// Owns the entries `sources` records.
    alloc: Allocator,
    saved: *session_adapter.Session,
    /// The log's record count the join recorded: the walk reads no record after it.
    position: u64,
    workspace_root: []const u8,
    sources: *agent_tool_presentation.ReplayedSavedOutputSources,

    fn view(self: *ReplayHost, session_id: []const u8, joiner: session_join.Joiner) history_replay.ReplayView {
        return .{
            .context = self,
            .ops = &replay_ops,
            .session_id = session_id,
            // A TUI joiner gives no host tools, so it gets the default set.
            .registry = builtin_tools.advertisement_set.registry,
            .client = .{
                .writer = joiner.writer,
                .extensions = joiner.extensions,
                .client_compaction = joiner.client_compaction,
                .steer_input = joiner.sendsSteerInput(),
            },
        };
    }

    fn of(ctx: *anyopaque) *ReplayHost {
        return @ptrCast(@alignCast(ctx));
    }

    fn visitHistory(ctx: *anyopaque, alloc: Allocator, walk: *history_replay.HistoryWalk) anyerror!void {
        const self = of(ctx);
        return self.saved.visitHistoryUpTo(alloc, self.position, walk);
    }

    fn displayTarget(ctx: *anyopaque, arena: Allocator, registry: tool_dispatch.Registry, call: types.ToolCall) anyerror!?[]const u8 {
        return agent_tool_presentation.readToolResultDisplayTarget(arena, registry, call, of(ctx).sources);
    }

    fn recordSource(ctx: *anyopaque, registry: tool_dispatch.Registry, call: types.ToolCall, result: types.PersistedToolResult) Allocator.Error!void {
        const self = of(ctx);
        return self.sources.record(self.alloc, registry, self.workspace_root, call, result);
    }

    fn mcpIdentity(_: *anyopaque, _: Allocator, _: []const u8) Allocator.Error!?catalog_state.ToolIdentity {
        return null;
    }

    fn loadImage(_: *anyopaque, alloc: Allocator, attachment: types.ImageAttachment) anyerror!history_replay.ReplayImage {
        const snapshot = try image_attachments.loadVerifiedSnapshot(alloc, attachment, .{});
        return .{ .media_type = snapshot.media_type, .bytes = snapshot.bytes };
    }
};

const replay_ops: history_replay.ReplayView.Ops = .{
    .visit_history = ReplayHost.visitHistory,
    .display_target = ReplayHost.displayTarget,
    .record_source = ReplayHost.recordSource,
    .mcp_identity = ReplayHost.mcpIdentity,
    .load_image = ReplayHost.loadImage,
};

const TestFeed = struct {
    bytes: []const u8,
    sent: bool = false,

    fn read(raw: ?*anyopaque, buf: []u8) usize {
        const self: *@This() = @ptrCast(@alignCast(raw.?));
        if (self.sent) return 0;
        self.sent = true;
        @memcpy(buf[0..self.bytes.len], self.bytes);
        return self.bytes.len;
    }
};

const TestCapture = struct {
    bytes: std.ArrayList(u8) = .empty,

    fn write(raw: ?*anyopaque, frame: []const u8) !void {
        const self: *@This() = @ptrCast(@alignCast(raw.?));
        try self.bytes.appendSlice(std.testing.allocator, frame);
    }

    fn writer(self: *TestCapture) frame_writer.Writer {
        return frame_writer.Writer.initCallback(self, write);
    }

    fn deinit(self: *TestCapture) void {
        self.bytes.deinit(std.testing.allocator);
    }
};

/// A served TUI session in a temporary store, as the leader runtime serves one.
const TestServed = struct {
    tmp: std.testing.TmpDir,
    /// The store's and the session's memory, as fx acp's replay tests give them: a saved turn's
    /// prepared previews belong to the session's allocator.
    session_arena: std.heap.ArenaAllocator,
    root: []u8,
    store: session_adapter.Store,
    v2: *session_adapter.Session,
    session: *ServedSession,
    model_cache: *model_cache_runtime.Runtime,
    served: Served,

    fn init(self: *TestServed) !void {
        const alloc = std.testing.allocator;
        self.tmp = std.testing.tmpDir(.{});
        errdefer self.tmp.cleanup();
        self.root = try io_mod.dirRealpathAlloc(alloc, self.tmp.dir, ".");
        errdefer alloc.free(self.root);
        self.session_arena = .init(alloc);
        errdefer self.session_arena.deinit();
        const session_alloc = self.session_arena.allocator();
        self.store = try session_adapter.Store.open(session_alloc, self.root, image_snapshots.host);
        errdefer self.store.deinit(session_alloc);
        self.v2 = try session_adapter.Session.create(session_alloc, &self.store, self.root, .app, .{
            .preferences = .{ .provider = .gateway, .model = @constCast("m"), .effort = .auto, .fast_mode = false },
            .language = types.ConversationLanguage.default(),
            .permission_state = .{},
        });
        errdefer self.v2.close();
        self.session = try ServedSession.create(alloc);
        errdefer self.session.destroy();
        self.model_cache = try model_cache_runtime.Runtime.create(alloc, "/v1/models");
        errdefer self.model_cache.destroy();
        try self.session.publishSession(self.v2, self.v2.id(), self.root);
        _ = try self.session.publishSettings(.{ .model = "m", .mode_id = builtin_modes.registry.startingModeId(.ask), .state = .running });
        self.served = .{ .session = self.session, .model_cache = self.model_cache, .leader_info = .{
            .pid = 4242,
            .sessions = .{ .context = self, .copy_ids = copyIds },
        } };
    }

    fn copyIds(context: ?*anyopaque, alloc: Allocator) error{OutOfMemory}![][]u8 {
        const self: *TestServed = @ptrCast(@alignCast(context.?));
        const ids = try alloc.alloc([]u8, 1);
        errdefer alloc.free(ids);
        ids[0] = try alloc.dupe(u8, self.v2.id());
        return ids;
    }

    fn deinit(self: *TestServed) void {
        const alloc = std.testing.allocator;
        _ = self.session.retireSession(self.v2);
        self.session.destroy();
        self.model_cache.destroy();
        self.v2.close();
        self.store.deinit(self.session_arena.allocator());
        self.session_arena.deinit();
        alloc.free(self.root);
        self.tmp.cleanup();
    }

    /// Runs one connection that sends `lines` and returns what it was answered. The caller frees it.
    fn talk(self: *TestServed, lines: []const u8) ![]u8 {
        var feed: TestFeed = .{ .bytes = lines };
        var capture: TestCapture = .{};
        errdefer capture.deinit();
        runConnection(&self.served, transport.Reader.initCallback(&feed, TestFeed.read), capture.writer());
        return capture.bytes.toOwnedSlice(std.testing.allocator);
    }
};

fn initializeLine(comptime extensions: []const u8) []const u8 {
    return "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{\"protocolVersion\":1,\"clientCapabilities\":{\"_meta\":{" ++ extensions ++ "}}}}\n";
}

fn loadLine(alloc: Allocator, session_id: []const u8) ![]u8 {
    return alloc.print("{{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"session/load\",\"params\":{{\"sessionId\":\"{s}\",\"cwd\":\"/\",\"mcpServers\":[]}}}}\n", .{session_id});
}

test "TUI leader: initialize answers fixed bytes: what the TUI serves, and the leader" {
    const alloc = std.testing.allocator;
    var capture: TestCapture = .{};
    defer capture.deinit();
    var writer = capture.writer();
    const ids = [_][]const u8{"s1"};
    try writeInitializeAnswer(alloc, &writer, .{ .integer = 1 }, .{ .pid = 4242, .sessions = &ids }, null);
    const golden =
        \\{"jsonrpc":"2.0","id":1,"result":{"protocolVersion":1,"agentCapabilities":{"loadSession":true,"_meta":{"sh.fx/sessionState":{}}},"agentInfo":{"name":"fx","title":"fx","version":"@VERSION@"},"authMethods":[],"_meta":{"sh.fx/leader":{"pid":4242,"sessions":["s1"]}}}}
        \\
    ;
    const expected = try std.mem.replaceOwned(u8, alloc, golden, "@VERSION@", build_options.app_version);
    defer alloc.free(expected);
    try std.testing.expectEqualStrings(expected, capture.bytes.items);
}

test "TUI leader: each capability its initialize answer lists is served" {
    const alloc = std.testing.allocator;
    var served: TestServed = undefined;
    try served.init();
    defer served.deinit();
    const load = try loadLine(alloc, served.v2.id());
    defer alloc.free(load);
    const lines = try std.mem.concat(alloc, u8, &.{ initializeLine("\"sh.fx/sessionClients\":{},\"sh.fx/sessionState\":{}"), load });
    defer alloc.free(lines);
    const out = try served.talk(lines);
    defer alloc.free(out);

    // `loadSession`: the load is answered with a result, not -32601.
    try std.testing.expect(std.mem.find(u8, out, "\"id\":2,\"result\":{\"configOptions\":") != null);
    try std.testing.expect(std.mem.find(u8, out, "-32601") == null);
    // Each listed extension has a check here; one that is listed and not served fails.
    var listed = served_extensions.iterator();
    while (listed.next()) |extension| switch (extension) {
        // The joiner is told the session's state before its answer.
        .session_state => {
            const state_at = std.mem.find(u8, out, "\"state\":\"running\"") orelse return error.StateNotSent;
            const answer_at = std.mem.find(u8, out, "\"id\":2,\"result\"").?;
            try std.testing.expect(state_at < answer_at);
        },
        else => {
            std.debug.print("the TUI leader lists {t} but no check shows it is served\n", .{extension});
            return error.UnservedCapabilityListed;
        },
    };
}

// R-S14a3 (part 6): the TUI sends no clients list until S14a-4, so it does not list the extension,
// and a client that lists it is answered as one that does not.
test "TUI leader: initialize does not list sh.fx/sessionClients, and a client that lists it gets no client id" {
    const alloc = std.testing.allocator;
    var served: TestServed = undefined;
    try served.init();
    defer served.deinit();
    const out = try served.talk(initializeLine("\"sh.fx/sessionClients\":{},\"sh.fx/sessionState\":{}"));
    defer alloc.free(out);
    try std.testing.expect(std.mem.find(u8, out, "\"id\":1,\"result\"") != null);
    try std.testing.expect(std.mem.find(u8, out, "sh.fx/sessionClients") == null);
    try std.testing.expect(std.mem.find(u8, out, "sh.fx/clientId") == null);
    try std.testing.expect(!served_extensions.contains(.session_clients));
}

test "TUI leader: a request it does not serve gets -32601, a load before initialize is refused, and an unknown id is not found" {
    const alloc = std.testing.allocator;
    var served: TestServed = undefined;
    try served.init();
    defer served.deinit();
    const before = try served.talk("{\"jsonrpc\":\"2.0\",\"id\":7,\"method\":\"session/load\",\"params\":{\"sessionId\":\"x\"}}\n");
    defer alloc.free(before);
    try std.testing.expect(std.mem.find(u8, before, "Not initialized") != null);

    const lines = comptime initializeLine("") ++
        "{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"session/new\",\"params\":{\"cwd\":\"/\",\"mcpServers\":[]}}\n" ++
        "{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"session/prompt\",\"params\":{\"sessionId\":\"x\",\"prompt\":[]}}\n" ++
        "{\"jsonrpc\":\"2.0\",\"id\":5,\"method\":\"session/load\",\"params\":{\"sessionId\":\"not-served\"}}\n" ++
        "{\"jsonrpc\":\"2.0\",\"id\":6,\"method\":\"initialize\",\"params\":{\"protocolVersion\":1}}\n";
    const out = try served.talk(lines);
    defer alloc.free(out);
    try std.testing.expect(std.mem.find(u8, out, "\"id\":3,\"error\":{\"code\":-32601") != null);
    try std.testing.expect(std.mem.find(u8, out, "\"id\":4,\"error\":{\"code\":-32601") != null);
    try std.testing.expect(std.mem.find(u8, out, "\"id\":5,\"error\":{\"code\":-32002,\"message\":\"Session not found\"") != null);
    try std.testing.expect(std.mem.find(u8, out, "\"id\":6,\"error\":{\"code\":-32600,\"message\":\"Already initialized\"") != null);
    // A client that does not list `sh.fx/sessionClients` gets no id.
    try std.testing.expect(std.mem.find(u8, out, "sh.fx/clientId") == null);
}

test "TUI leader: a load of a session being retired gets the closing answer" {
    const alloc = std.testing.allocator;
    var served: TestServed = undefined;
    try served.init();
    defer served.deinit();
    const held = served.session.pin(served.v2.id()).pinned;
    try std.testing.expectEqual(ServedSession.Retire.kept, served.session.retireSession(served.v2));
    const load = try loadLine(alloc, served.v2.id());
    defer alloc.free(load);
    const lines = try std.mem.concat(alloc, u8, &.{ initializeLine(""), load });
    defer alloc.free(lines);
    const out = try served.talk(lines);
    defer alloc.free(out);
    try std.testing.expect(std.mem.find(u8, out, "Session is closing; load it again") != null);
    // The test's own close of the handle comes after this hold ends; the entry keeps it till then.
    held.owns_handle = false;
    served.session.unpin(held);
}

/// Commits a saved log with each kind of item a TUI session saves: text, a shell call and its
/// output, steering, an MCP call, a compaction, and a second turn.
fn commitDriftLog(arena: Allocator, v2: *session_adapter.Session) !void {
    var calls_one = [_]types.ToolCall{.{ .id = "call_run", .name = "shell", .arguments_json = "{\"action\":\"run\",\"command\":\"printf ok\"}" }};
    var results_one = [_]types.PersistedToolResult{.{
        .tool_call_id = try arena.dupe(u8, "call_run"),
        .tool_name = try arena.dupe(u8, "shell"),
        .status = .success,
        .output = try arena.dupe(u8, "exit_code=0\n<stdout>\nok\n</stdout>\n"),
        .output_bytes = 31,
        .stored_output_bytes = 31,
    }};
    var calls_two = [_]types.ToolCall{.{ .id = "call_docs", .name = "mcp_docs_search", .arguments_json = "{\"query\":\"replay\"}" }};
    var results_two = [_]types.PersistedToolResult{.{
        .tool_call_id = try arena.dupe(u8, "call_docs"),
        .tool_name = try arena.dupe(u8, "mcp_docs_search"),
        .status = .success,
        .output = try arena.dupe(u8, "Found 3 pages."),
        .output_bytes = 14,
        .stored_output_bytes = 14,
    }};
    var steps = [_]types.ToolExecutionStep{
        .{ .assistant = try arena.dupe(u8, "Running the build."), .tool_calls = &calls_one, .tool_results = &results_one },
        .{ .tool_calls = &calls_two, .tool_results = &results_two },
    };
    var steering = [_]types.PersistedSteering{.{
        .text = try arena.dupe(u8, "Also check the docs."),
        .assistant_prefix = try arena.dupe(u8, "The build passed."),
        .after_tool_step_count = 1,
    }};
    var first_turn: types.HistoryTurn = .{ .assistant = .{
        .user = .{ .text = try arena.dupe(u8, "Build it.") },
        .assistant = try arena.dupe(u8, "Done."),
        .execution = .{ .tool_steps = &steps, .steering = &steering },
    } };
    try v2.prepareTurn(&first_turn);
    try v2.commitTurn(first_turn, types.ConversationLanguage.default());
    try v2.commitCompaction(.{ .summary = try arena.dupe(u8, "The build passed."), .removed_turn_count = 1, .compaction_count = 1 }, false, null);
    try v2.commitTurn(.{ .assistant = .{
        .user = .{ .text = try arena.dupe(u8, "Anything else?") },
        .assistant = try arena.dupe(u8, "No."),
    } }, types.ConversationLanguage.default());
}

test "TUI leader: a saved log replays to a joiner with the same bytes as fx acp's replay of it" {
    const alloc = std.testing.allocator;
    const fx_acp_sessions = @import("../../acp/sessions.zig");
    var served: TestServed = undefined;
    try served.init();
    defer served.deinit();
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    try commitDriftLog(arena_state.allocator(), served.v2);

    const clients = [_]struct { extensions: sh_fx.Set, compaction: bool }{
        .{ .extensions = .initMany(&.{ .tool_call, .prompt_delivery }), .compaction = true },
        .{ .extensions = .empty, .compaction = false },
    };
    for (clients) |client| {
        var tui_capture: TestCapture = .{};
        defer tui_capture.deinit();
        var tui_writer = tui_capture.writer();
        const joiner: session_join.Joiner = .{
            .connection_id = connection.newConnectionId(),
            .writer = &tui_writer,
            .extensions = client.extensions,
            .client_notices = false,
            .client_compaction = client.compaction,
        };
        var sources: agent_tool_presentation.ReplayedSavedOutputSources = .{};
        defer sources.deinit(alloc);
        var host: ReplayHost = .{ .alloc = alloc, .saved = served.v2, .position = served.v2.recordCount(), .workspace_root = served.root, .sources = &sources };
        try history_replay.sendSavedHistory(host.view(served.v2.id(), joiner), alloc);

        var acp_capture: TestCapture = .{};
        defer acp_capture.deinit();
        var acp_writer = acp_capture.writer();
        try fx_acp_sessions.replaySavedLog(alloc, served.v2, served.v2.id(), served.root, builtin_tools.advertisement_set.registry, .{
            .writer = &acp_writer,
            .extensions = client.extensions,
            .client_compaction = client.compaction,
            .steer_input = session_join.sendsSteerInputFor(client.extensions),
        });
        try std.testing.expect(acp_capture.bytes.items.len > 0);
        try std.testing.expectEqualStrings(acp_capture.bytes.items, tui_capture.bytes.items);
    }
}

/// Holds a joiner's first replayed update until `open` is set, so a test can act while the join
/// holds the audience lock.
const GateCapture = struct {
    open: std.atomic.Value(bool) = .init(false),
    reached: std.atomic.Value(bool) = .init(false),

    fn write(raw: ?*anyopaque, frame: []const u8) !void {
        const self: *@This() = @ptrCast(@alignCast(raw.?));
        if (std.mem.find(u8, frame, "session/update") == null) return;
        self.reached.store(true, .release);
        while (!self.open.load(.acquire)) io_mod.sleep(std.time.ns_per_ms);
    }
};

const GatedJoin = struct {
    served: *Served,
    gate: *GateCapture,
    lines: []const u8,

    fn run(self: *GatedJoin) void {
        var feed: TestFeed = .{ .bytes = self.lines };
        runConnection(self.served, transport.Reader.initCallback(&feed, TestFeed.read), frame_writer.Writer.initCallback(self.gate, GateCapture.write));
    }
};

fn leaveAsAnotherConnection(session: *ServedSession) void {
    session.leave(connection.newConnectionId());
}

test "TUI leader: a connection that ends while another joins does not deadlock with the join" {
    const alloc = std.testing.allocator;
    var served: TestServed = undefined;
    try served.init();
    defer served.deinit();
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    try commitDriftLog(arena_state.allocator(), served.v2);
    const load = try loadLine(alloc, served.v2.id());
    defer alloc.free(load);
    // `sh.fx/sessionState` makes the join write the state inside its audience hold.
    const lines = try std.mem.concat(alloc, u8, &.{ initializeLine("\"sh.fx/sessionState\":{}"), load });
    defer alloc.free(lines);
    var gate: GateCapture = .{};
    var join: GatedJoin = .{ .served = &served.served, .gate = &gate, .lines = lines };
    const join_thread = try std.Thread.spawn(.{}, GatedJoin.run, .{&join});
    while (!gate.reached.load(.acquire)) io_mod.sleep(std.time.ns_per_ms);
    // The join holds the audience lock. Another connection ends, and waits for the audience lock.
    const leave_thread = try std.Thread.spawn(.{}, leaveAsAnotherConnection, .{served.session});
    // A leave that holds the served-session lock while it waits shows here as a held lock.
    var probes: usize = 0;
    while (probes < 200) : (probes += 1) {
        if (!served.session.mutex.tryLock()) break;
        served.session.mutex.unlock(io_mod.getIo());
        io_mod.sleep(std.time.ns_per_ms);
    }
    const opened = io_mod.milliTimestamp();
    gate.open.store(true, .release);
    join_thread.join();
    leave_thread.join();
    try std.testing.expect(io_mod.milliTimestamp() - opened < 1000);
}

/// The longest the UI thread may wait for an audience hold while a joiner is slow. A hold only
/// touches memory (s14a3 part 4), so tens of ms leave room for a loaded scheduler and stay far
/// below the per-frame send limit that a client write under the hold would wait for.
const max_ui_hold_wait_ms = 50;

/// Commits `turns` text turns, each with an assistant reply of `reply_bytes`, so a replay of the
/// log is larger than the connection's queue and the socket's buffers together.
fn commitLargeLog(arena: Allocator, v2: *session_adapter.Session, turns: usize, reply_bytes: usize) !void {
    const reply = try arena.alloc(u8, reply_bytes);
    @memset(reply, 'a');
    for (0..turns) |_| try v2.commitTurn(.{ .assistant = .{
        .user = .{ .text = try arena.dupe(u8, "Go.") },
        .assistant = reply,
    } }, types.ConversationLanguage.default());
}

/// Connects to `leader`, sends initialize and a load of `session_id`, and reads until the first
/// replayed update arrived, so the join is in its replay.
fn startStalledJoin(io: std.Io, alloc: Allocator, leader: *leader_mod.Leader, session_id: []const u8) !std.Io.net.Stream {
    const address = try std.Io.net.UnixAddress.init(leader.socket_path);
    const client = try address.connect(io);
    errdefer client.close(io);
    const load = try loadLine(alloc, session_id);
    defer alloc.free(load);
    const lines = try std.mem.concat(alloc, u8, &.{ initializeLine(""), load });
    defer alloc.free(lines);
    var send_buffer: [1024]u8 = undefined;
    var send = client.writer(io, &send_buffer);
    try send.interface.writeAll(lines);
    try send.interface.flush();
    var seen: std.ArrayList(u8) = .empty;
    defer seen.deinit(alloc);
    var buffer: [4096]u8 = undefined;
    while (std.mem.find(u8, seen.items, "session/update") == null) {
        const n = try std.posix.read(client.socket.handle, &buffer);
        if (n == 0) return error.EndOfStream;
        try seen.appendSlice(alloc, buffer[0..n]);
    }
    return client;
}

/// The UI thread's two audience holds, a delivery of one large turn update and a commit's hold,
/// and the longer of their waits in ms. The update is larger than any replayed frame, so it never
/// fits into a queue that a replay has filled.
fn uiHoldWait(served: *TestServed) !i64 {
    const alloc = std.testing.allocator;
    const params = try alloc.alloc(u8, 256 * 1024);
    defer alloc.free(params);
    @memset(params, ' ');
    params[0] = '{';
    params[params.len - 1] = '}';
    const entry = served.session.current.?;
    const started = io_mod.milliTimestamp();
    served.session.deliver(entry, alloc, "session/update", .none, params, null);
    const delivered = io_mod.milliTimestamp();
    const hold = served.session.holdForCommit(served.v2);
    const held = io_mod.milliTimestamp();
    hold.finish(false);
    return @max(delivered - started, held - delivered);
}

/// Measures the UI thread's holds in `rounds` rounds paced `gap_ms` apart, while the joiner is slow,
/// and fails on the first one past `max_ui_hold_wait_ms`.
fn expectShortUiHolds(served: *TestServed, rounds: usize, gap_ms: u64) !void {
    for (0..rounds) |_| {
        const waited = try uiHoldWait(served);
        if (waited >= max_ui_hold_wait_ms) {
            std.debug.print("the UI thread waited {d} ms for an audience hold\n", .{waited});
            return error.UiWaitedOnJoiner;
        }
        io_mod.sleep(gap_ms * std.time.ns_per_ms);
    }
}

test "TUI leader: while a joiner stops reading mid-replay, the UI thread's holds wait less than max_ui_hold_wait_ms" {
    const io = std.testing.io;
    const alloc = std.testing.allocator;
    var served: TestServed = undefined;
    try served.init();
    defer served.deinit();
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    try commitLargeLog(arena_state.allocator(), served.v2, 400, 16 * 1024);
    const leader = try leader_mod.Leader.start(alloc, io, null, served.served.runner());
    defer leader.stop(io);
    const client = try startStalledJoin(io, alloc, leader, served.v2.id());
    defer client.close(io);
    // The client reads nothing more: the join's writes fill its queue and wait for room.
    try expectShortUiHolds(&served, 8, 100);
}

const TrickleReader = struct {
    fd: std.posix.socket_t,
    stop: std.atomic.Value(bool) = .init(false),

    /// Reads 16 KiB every 400 ms: each frame still leaves inside its send limit.
    fn run(self: *TrickleReader) void {
        var buffer: [16 * 1024]u8 = undefined;
        while (!self.stop.load(.acquire)) {
            const n = std.posix.read(self.fd, &buffer) catch return;
            if (n == 0) return;
            io_mod.sleep(400 * std.time.ns_per_ms);
        }
    }
};

test "TUI leader: while a joiner reads slowly mid-replay, the UI thread's holds wait less than max_ui_hold_wait_ms" {
    const io = std.testing.io;
    const alloc = std.testing.allocator;
    var served: TestServed = undefined;
    try served.init();
    defer served.deinit();
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    try commitLargeLog(arena_state.allocator(), served.v2, 400, 16 * 1024);
    const leader = try leader_mod.Leader.start(alloc, io, null, served.served.runner());
    defer leader.stop(io);
    const client = try startStalledJoin(io, alloc, leader, served.v2.id());
    defer client.close(io);
    var trickle: TrickleReader = .{ .fd = client.socket.handle };
    const reader = try std.Thread.spawn(.{}, TrickleReader.run, .{&trickle});
    defer {
        trickle.stop.store(true, .release);
        // A failed shutdown means the socket is gone already, and the reader's read ends anyway.
        _ = std.c.shutdown(client.socket.handle, std.c.SHUT.RDWR);
        reader.join();
    }
    try expectShortUiHolds(&served, 8, 200);
}

/// Connects to `leader`, joins `session_id` with a load, and reads until the join's answer came,
/// then waits until the joiner is live: the turn's next update goes to its connection's queue.
fn startLiveJoin(io: std.Io, alloc: Allocator, leader: *leader_mod.Leader, served: *TestServed) !std.Io.net.Stream {
    const address = try std.Io.net.UnixAddress.init(leader.socket_path);
    const client = try address.connect(io);
    errdefer client.close(io);
    const load = try loadLine(alloc, served.v2.id());
    defer alloc.free(load);
    const lines = try std.mem.concat(alloc, u8, &.{ initializeLine(""), load });
    defer alloc.free(lines);
    var send_buffer: [1024]u8 = undefined;
    var send = client.writer(io, &send_buffer);
    try send.interface.writeAll(lines);
    try send.interface.flush();
    var seen: std.ArrayList(u8) = .empty;
    defer seen.deinit(alloc);
    var buffer: [4096]u8 = undefined;
    while (std.mem.find(u8, seen.items, "\"id\":2,\"result\"") == null) {
        const n = try std.posix.read(client.socket.handle, &buffer);
        if (n == 0) return error.EndOfStream;
        try seen.appendSlice(alloc, buffer[0..n]);
    }
    const entry = served.session.current.?;
    while (true) {
        entry.audience.lockUncancelable(io_mod.getIo());
        const live = entry.joiners.members.items.len == 1 and entry.joiners.members.items[0].pending == null;
        entry.audience.unlock(io_mod.getIo());
        if (live) return client;
        io_mod.sleep(std.time.ns_per_ms);
    }
}

/// One live update of `frame_bytes` from the UI thread, as the TUI's turn sends it, and how long
/// the delivery took in ms.
fn timedLiveDelivery(served: *TestServed, params: []const u8) i64 {
    const started = io_mod.milliTimestamp();
    served.session.deliver(served.session.current.?, std.testing.allocator, "session/update", .none, params, null);
    return io_mod.milliTimestamp() - started;
}

fn testParams(alloc: Allocator, bytes: usize) ![]u8 {
    const params = try alloc.alloc(u8, bytes);
    @memset(params, ' ');
    params[0] = '{';
    params[params.len - 1] = '}';
    return params;
}

fn joinerListed(served: *TestServed) bool {
    const entry = served.session.current.?;
    entry.audience.lockUncancelable(io_mod.getIo());
    defer entry.audience.unlock(io_mod.getIo());
    return entry.joiners.members.items.len > 0;
}

/// Fails on the first delivery past `max_ui_hold_wait_ms`.
fn expectShortDelivery(waited: i64) !void {
    if (waited < max_ui_hold_wait_ms) return;
    std.debug.print("a live delivery from the UI thread waited {d} ms\n", .{waited});
    return error.UiWaitedOnJoiner;
}

/// A trace file for one test, and the trace it holds once `read` ends the trace.
const TestTrace = struct {
    tmp: std.testing.TmpDir,
    path: []u8,

    fn start(self: *TestTrace) !void {
        const alloc = std.testing.allocator;
        self.tmp = std.testing.tmpDir(.{});
        errdefer self.tmp.cleanup();
        const root = try io_mod.dirRealpathAlloc(alloc, self.tmp.dir, ".");
        defer alloc.free(root);
        self.path = try std.Io.Dir.path.join(alloc, &.{ root, "trace.log" });
        errdefer alloc.free(self.path);
        debug_trace.resetForTest();
        try debug_trace.configureForTest(alloc, self.path);
    }

    /// The caller frees the trace.
    fn read(self: *TestTrace) ![]u8 {
        debug_trace.shutdown();
        var file = try std.Io.Dir.openFileAbsolute(std.testing.io, self.path, .{});
        defer file.close(std.testing.io);
        return io_mod.readFileToEnd(std.testing.allocator, &file, 1024 * 1024);
    }

    fn deinit(self: *TestTrace) void {
        debug_trace.resetForTest();
        std.testing.allocator.free(self.path);
        self.tmp.cleanup();
    }
};

/// Delivers live updates of `frame_bytes` from the UI thread, as fast as it can, until the joiner
/// is dropped. Each delivery must wait less than `max_ui_hold_wait_ms`, and the joiner must be cut
/// at its connection's byte cap, with its trace line.
fn expectCutAtCap(served: *TestServed, trace: *TestTrace, frame_bytes: usize) !void {
    const alloc = std.testing.allocator;
    const params = try testParams(alloc, frame_bytes);
    defer alloc.free(params);
    // The queue's cap, the socket's buffers and the frame on the wire, with room to spare.
    const max_frames = 4 * session_join.RunningCopy.outbox_limit_bytes / frame_bytes;
    var delivered: usize = 0;
    while (joinerListed(served)) : (delivered += 1) {
        if (delivered == max_frames) return error.TestJoinerNotCut;
        try expectShortDelivery(timedLiveDelivery(served, params));
    }
    try std.testing.expect(delivered >= session_join.RunningCopy.outbox_limit_bytes / frame_bytes);
    const text = try trace.read();
    defer alloc.free(text);
    if (!build_options.trace_log) return;
    const line = try alloc.print("event=follower_dropped session={s} connection=", .{served.v2.id()});
    defer alloc.free(line);
    try std.testing.expect(std.mem.find(u8, text, line) != null);
    try std.testing.expect(std.mem.find(u8, text, "reason=outbox_full") != null);
}

test "TUI leader: while a live joiner stops reading, each delivery from the UI thread waits less than max_ui_hold_wait_ms, and the joiner is cut at its byte cap with a trace line" {
    const io = std.testing.io;
    const alloc = std.testing.allocator;
    var trace: TestTrace = undefined;
    try trace.start();
    defer trace.deinit();
    var served: TestServed = undefined;
    try served.init();
    defer served.deinit();
    const leader = try leader_mod.Leader.start(alloc, io, null, served.served.runner());
    defer leader.stop(io);
    const client = try startLiveJoin(io, alloc, leader, &served);
    defer client.close(io);
    // The client reads nothing more: the turn's updates fill its connection's queue.
    try expectCutAtCap(&served, &trace, 64 * 1024);
}

test "TUI leader: while a live joiner reads slowly, each delivery from the UI thread waits less than max_ui_hold_wait_ms, and the joiner is cut at its byte cap with a trace line" {
    const io = std.testing.io;
    const alloc = std.testing.allocator;
    var trace: TestTrace = undefined;
    try trace.start();
    defer trace.deinit();
    var served: TestServed = undefined;
    try served.init();
    defer served.deinit();
    const leader = try leader_mod.Leader.start(alloc, io, null, served.served.runner());
    defer leader.stop(io);
    const client = try startLiveJoin(io, alloc, leader, &served);
    defer client.close(io);
    var trickle: TrickleReader = .{ .fd = client.socket.handle };
    const reader = try std.Thread.spawn(.{}, TrickleReader.run, .{&trickle});
    defer {
        trickle.stop.store(true, .release);
        // A failed shutdown means the socket is gone already, and the reader's read ends anyway.
        _ = std.c.shutdown(client.socket.handle, std.c.SHUT.RDWR);
        reader.join();
    }
    // Frames of 16 KiB, which the reader takes inside the per-frame send limit, so only the cap
    // cuts it: the turn sends faster than it reads.
    try expectCutAtCap(&served, &trace, 16 * 1024);
}
