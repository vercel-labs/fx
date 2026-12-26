//! History pages. A `session/load` whose params carry
//! `_meta.fx.historyPages: true` sends only the newest page of the replayed
//! history, then a `session_info_update` marked `_meta.fx.historyNewestEnd`,
//! and its reply's `_meta.fx.historyCursor` names the page above.
//! `_fx/session/history` answers the page above a cursor.
//!
//! A page is a run of the updates a whole replay sends, read from the log
//! back from the page's end only to a turn start that replay carries nothing
//! across (`Session.historyPageStart`), so the pages joined from the top are
//! the whole replay, update for update. A read row titles itself by the call
//! that saved the output it reads, which can be in an older page: the newest
//! page renames such a row once fx finds the call, and an older page holds
//! the right title. Every cursor names the log's newest line at the load, so
//! lines written since change no page, and a log rewritten since answers
//! damaged.

const std = @import("std");
const jsonrpc = @import("jsonrpc.zig");
const acp_types = @import("types.zig");
const server = @import("server.zig");
const sessions = @import("sessions.zig");
const tool_call_presentation = @import("tool_call_presentation.zig");
const session_adapter = @import("../core/session/session_adapter.zig");
const session_sink = @import("../core/session/session_sink.zig");
const runtime_tool_presentation = @import("../core/agent/runtime/tool_presentation.zig");
const types = @import("../core/shared/types.zig");
const debug_trace = @import("../core/shared/debug_trace.zig");

const Allocator = std.mem.Allocator;
const LogCursor = session_adapter.LogCursor;
const Session = session_adapter.Session;
const Sources = runtime_tool_presentation.ReplayedSavedOutputSources;
const writeJsonStr = jsonrpc.writeJsonStr;

/// Updates in one page: more than one screen of a chat, which averages about
/// ten updates a turn, so the newest page fills the window at once, while
/// building it stays a small share of a load.
const page_updates: usize = 256;

/// The longest cursor fx sends: the client keeps it and sends it back.
const max_cursor_bytes = 1024;

/// The updates a part of the history replays to, in order, each kept as the
/// params of its `session/update`. Owns its copies.
pub const Updates = struct {
    alloc: Allocator,
    items: std.ArrayList(Update) = .empty,
    /// Read rows titled without the call that saved their output.
    misses: std.ArrayList(Miss) = .empty,
    /// The message id of the newest update, while the next may continue it.
    last_message: ?[]u8 = null,

    pub const Update = struct {
        params: []u8,
        /// The next update is a chunk of the same message.
        joins_next: bool = false,
    };

    pub const Miss = struct {
        /// The index of the row's `tool_call` update.
        index: usize,
        handle: []u8,
        call: types.ToolCall,
    };

    pub fn add(self: *Updates, params: []const u8, message_id: ?[]const u8) !void {
        const copy = try self.alloc.dupe(u8, params);
        errdefer self.alloc.free(copy);
        try self.items.append(self.alloc, .{ .params = copy });
        const joins = if (self.last_message) |last| if (message_id) |id| std.mem.eql(u8, last, id) else false else false;
        if (joins) self.items.items[self.items.items.len - 2].joins_next = true;
        if (self.last_message) |last| self.alloc.free(last);
        self.last_message = null;
        if (message_id) |id| self.last_message = try self.alloc.dupe(u8, id);
    }

    /// Notes that the next update is a read row titled without its saving call.
    pub fn noteReadMiss(self: *Updates, miss: sessions.ReadMiss) !void {
        const handle = try self.alloc.dupe(u8, miss.handle);
        errdefer self.alloc.free(handle);
        const call = try types.dupeToolCall(self.alloc, miss.call);
        errdefer types.freeToolCall(self.alloc, call);
        try self.misses.append(self.alloc, .{ .index = self.items.items.len, .handle = handle, .call = call });
    }
};

/// Where a page starts and how much of what follows the start lies above
/// the newer page: `part` updates of the replay from `start`, read up to the
/// load's newest line, `end`. A null start is the log's start.
pub const Cursor = struct {
    start: ?LogCursor,
    part: u64,
    end: LogCursor,

    /// The cursor as the client gets it. The log's start is offset 0, seq 1.
    pub fn write(self: Cursor, w: *std.Io.Writer) !void {
        const start = self.start orelse LogCursor{ .offset = 0, .seq = 1 };
        try w.print("{{\"offset\":{d},\"seq\":{d},\"part\":{d},\"end\":{d},\"endSeq\":{d}}}", .{ start.offset, start.seq, self.part, self.end.offset, self.end.seq });
    }

    /// A cursor the client sent back, or null for one fx never wrote.
    pub fn parse(value: std.json.Value) ?Cursor {
        if (value != .object or value.object.count() != 5) return null;
        const fields = value.object;
        const offset = number(fields.get("offset")) orelse return null;
        const seq = number(fields.get("seq")) orelse return null;
        const part = number(fields.get("part")) orelse return null;
        const end_offset = number(fields.get("end")) orelse return null;
        const end_seq = number(fields.get("endSeq")) orelse return null;
        if (seq == 0 or end_seq < seq or end_offset < offset) return null;
        const start: ?LogCursor = if (offset == 0 and seq == 1) null else .{ .offset = offset, .seq = seq };
        return .{ .start = start, .part = part, .end = .{ .offset = end_offset, .seq = end_seq } };
    }

    fn number(value: ?std.json.Value) ?u64 {
        const present = value orelse return null;
        if (present != .integer or present.integer < 0) return null;
        return @intCast(present.integer);
    }
};

/// What a paged load's reply says of the history above the newest page.
pub const LoadPages = struct {
    cursor: ?Cursor = null,
    /// The newest page reached a damaged line: nothing above it can be shown.
    damaged: bool = false,

    /// Its fields of the reply's `_meta.fx`; `after_field` when another
    /// field comes before them.
    pub fn writeMetaFields(self: LoadPages, w: *std.Io.Writer, after_field: bool) !void {
        var comma = after_field;
        if (self.cursor) |cursor| {
            try w.writeAll(if (comma) ",\"historyCursor\":" else "\"historyCursor\":");
            try cursor.write(w);
            comma = true;
        }
        if (self.damaged) try w.writeAll(if (comma) ",\"historyDamaged\":true" else "\"historyDamaged\":true");
    }
};

/// A part of the history between two page starts, as one replay of it sends.
const Region = struct {
    start: ?Session.PageTurn,
    updates: Updates,
    sources: Sources = .{},
};

/// One page and what lies above it. Its memory is the arena it was built in.
const Page = struct {
    /// Oldest first.
    updates: []const []const u8 = &.{},
    above: ?Cursor = null,
    damaged: bool = false,
    /// The page's last update and the next newer page's first are chunks of
    /// one message.
    continues: bool = false,
    /// Rows of the page titled without their saving call, which the page
    /// itself could not title, each with its index into `updates`.
    misses: []const Updates.Miss = &.{},
};

/// The scope a page is built in: the active session and its client.
const Context = struct {
    state: *server.ServerState,
    session_id: []const u8,
    sink: session_sink.SessionSink,
    limit: usize,
};

/// What a page is read from: the newest page reads back from the load's end;
/// an older one from its cursor.
const Request = union(enum) {
    newest: LogCursor,
    older: Cursor,
};

const PageError = error{HistoryPageFull};

/// Replays the history from `region.start` to the line at `stop`, or until
/// the replay has sent `limit` updates. Says whether a damaged line came first.
/// The region's updates and sources are copied into `alloc`; the turns read
/// for them are freed when the replay ends.
fn replayRegion(ctx: Context, alloc: Allocator, region: *Region, stop: u64, limit: ?usize) !bool {
    const Visitor = struct {
        ctx: Context,
        alloc: Allocator,
        region: *Region,
        limit: ?usize,
        scratch: *std.heap.ArenaAllocator,

        pub fn append(self: *@This(), turn: types.HistoryTurn) !void {
            try sessions.sendHistoryTurnAsUpdates(
                .{ .state = self.ctx.state, .page = &self.region.updates, .scratch = self.scratch },
                self.alloc,
                self.ctx.session_id,
                &self.region.sources,
                turn,
            );
            if (self.limit) |most| if (self.region.updates.items.items.len >= most) return PageError.HistoryPageFull;
        }

        pub fn compaction(self: *@This(), number: usize) !void {
            try sessions.sendCompactionHistory(
                .{ .state = self.ctx.state, .page = &self.region.updates, .scratch = self.scratch },
                self.alloc,
                self.ctx.session_id,
                number,
            );
            if (self.limit) |most| if (self.region.updates.items.items.len >= most) return PageError.HistoryPageFull;
        }
    };
    // Each turn's replay frames, cleared after the turn: the page arena keeps
    // only the updates they make.
    var scratch = std.heap.ArenaAllocator.init(ctx.state.alloc);
    defer scratch.deinit();
    var visitor: Visitor = .{ .ctx = ctx, .alloc = alloc, .region = region, .limit = limit, .scratch = &scratch };
    const from: ?LogCursor = if (region.start) |turn| turn.cursor else null;
    var turns = std.heap.ArenaAllocator.init(ctx.state.alloc);
    defer turns.deinit();
    return ctx.sink.visitHistoryRange(turns.allocator(), from, stop, &visitor) catch |err| switch (err) {
        PageError.HistoryPageFull => false,
        else => |other| return other,
    };
}

/// Builds the page `request` names, `ctx.limit` updates at most, in `alloc`,
/// an arena the caller frees.
fn buildPage(ctx: Context, alloc: Allocator, request: Request) !Page {
    var page: Page = .{};
    // Newest first.
    var regions: std.ArrayList(Region) = .empty;
    const end = switch (request) {
        .newest => |end| end,
        .older => |cursor| cursor.end,
    };
    var total: usize = 0;
    // The start of the oldest region read, or null before the first.
    var above: ?Session.PageTurn = null;
    var stop = end.offset + 1;
    var reached_top = false;
    switch (request) {
        .newest => {},
        .older => |cursor| {
            const start: ?Session.PageTurn = if (cursor.start) |start| .{ .cursor = start, .turn = 0 } else null;
            if (cursor.part > 0) {
                try regions.append(alloc, .{ .start = start, .updates = .{ .alloc = alloc } });
                const region = &regions.items[regions.items.len - 1];
                const part = std.math.cast(usize, cursor.part) orelse return .{ .damaged = true };
                if (try replayRegion(ctx, alloc, region, stop, part) or region.updates.items.items.len < part) return .{ .damaged = true };
                // The updates from `part` on are the newer page's.
                region.updates.items.items.len = part;
                total = part;
            }
            above = start;
            if (start) |turn| stop = turn.cursor.offset else reached_top = true;
        },
    }
    while (!reached_top and total < ctx.limit) {
        const before: ?LogCursor = if (above) |turn| turn.cursor else null;
        const start: ?Session.PageTurn = switch (try ctx.sink.historyPageStart(before)) {
            .start => null,
            .at => |turn| turn,
            .damaged => {
                page.damaged = true;
                break;
            },
        };
        try regions.append(alloc, .{ .start = start, .updates = .{ .alloc = alloc } });
        const region = &regions.items[regions.items.len - 1];
        if (try replayRegion(ctx, alloc, region, stop, null)) {
            // A line in this region broke after its start was found: show none of it.
            regions.items.len -= 1;
            page.damaged = true;
            break;
        }
        total += region.updates.items.items.len;
        // A region that sent nothing adds nothing to the page, so a read
        // back past many turns that send nothing keeps none of them.
        if (region.updates.items.items.len == 0 and region.updates.misses.items.len == 0 and region.sources.map.count() == 0) regions.items.len -= 1;
        above = start;
        if (start) |turn| stop = turn.cursor.offset else reached_top = true;
    }

    // Oldest first, each region's first update's place among them.
    const offsets = try alloc.alloc(usize, regions.items.len);
    var all: std.ArrayList(Updates.Update) = .empty;
    var region_index = regions.items.len;
    while (region_index > 0) {
        region_index -= 1;
        offsets[region_index] = all.items.len;
        try all.appendSlice(alloc, regions.items[region_index].updates.items.items);
    }
    const cut = all.items.len -| ctx.limit;

    // Read rows an older region of the page holds the saving call for get
    // its title; the page's other misses stay for the caller.
    var misses: std.ArrayList(Updates.Miss) = .empty;
    for (regions.items, 0..) |*region, index| {
        for (region.updates.misses.items) |miss| {
            if (miss.index >= region.updates.items.items.len) continue;
            const position = offsets[index] + miss.index;
            if (position < cut) continue;
            const label = for (regions.items[index + 1 ..]) |*older| {
                if (try older.sources.find(alloc, miss.handle)) |found| break found;
            } else null;
            if (label) |name| {
                all.items[position].params = try retitledParams(ctx, alloc, miss, name);
            } else {
                var placed = miss;
                placed.index = position - cut;
                try misses.append(alloc, placed);
            }
        }
    }

    const shown = all.items[cut..];
    const updates = try alloc.alloc([]const u8, shown.len);
    for (shown, updates) |item, *slot| slot.* = item.params;
    page.updates = updates;
    page.misses = misses.items;
    page.continues = shown.len > 0 and shown[shown.len - 1].joins_next;
    // Above the page: the rest of the oldest region, or the region above it.
    const oldest_start: ?LogCursor = if (above) |turn| turn.cursor else null;
    if (cut > 0) {
        page.above = .{ .start = oldest_start, .part = cut, .end = end };
    } else if (!page.damaged and !reached_top) {
        page.above = .{ .start = oldest_start, .part = 0, .end = end };
    }
    return page;
}

/// The `tool_call` update of `miss`'s row, titled by `label`, the call that
/// saved the output it reads.
fn retitledParams(ctx: Context, alloc: Allocator, miss: Updates.Miss, label: []const u8) ![]u8 {
    var seeded: Sources = .{};
    defer seeded.deinit(alloc);
    try seeded.map.put(alloc, try alloc.dupe(u8, miss.handle), try alloc.dupe(u8, label));
    const frame = try sessions.planToolCallFrame(
        alloc,
        tool_call_presentation.activeToolRegistry(ctx.state),
        sessions.activeSessionHost(ctx.state),
        if (ctx.state.active_session) |*active| &active.tool_identities else null,
        .{
            .alloc = alloc,
            .workspace_root = if (ctx.state.active_session) |*active| active.workspace_root else ctx.state.workspace_root,
            .sources = &seeded,
        },
        miss.call,
        null,
    );
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();
    try sessions.writeHistoryToolCallParams(&out.writer, ctx.session_id, frame);
    return out.toOwnedSlice();
}

/// The call that saved each of `misses`' outputs, read back from `before`,
/// the page's start, one region at a time until each is found or the log's
/// start: the newest label for each handle, as a whole replay keeps it.
/// Returns one label for each miss, null when none was found.
fn findSources(ctx: Context, alloc: Allocator, before: ?LogCursor, misses: []const Updates.Miss) ![]?[]const u8 {
    const labels = try alloc.alloc(?[]const u8, misses.len);
    @memset(labels, null);
    var missing = misses.len;
    var above = before orelse return labels;
    while (missing > 0) {
        // Each step back in its own arena: the region's replay and what it
        // sends. Only the labels found outlive it, so a scan to line 1 holds
        // one region at a time.
        var scratch = std.heap.ArenaAllocator.init(ctx.state.alloc);
        defer scratch.deinit();
        const start: ?Session.PageTurn = switch (try ctx.sink.historyPageStart(above)) {
            .start => null,
            .at => |turn| turn,
            .damaged => break,
        };
        var region: Region = .{ .start = start, .updates = .{ .alloc = scratch.allocator() } };
        if (try replayRegion(ctx, scratch.allocator(), &region, above.offset, null)) break;
        for (misses, labels) |miss, *label| {
            if (label.* != null) continue;
            if (try region.sources.find(scratch.allocator(), miss.handle)) |found| {
                label.* = try alloc.dupe(u8, found);
                missing -= 1;
            }
        }
        above = (start orelse break).cursor;
    }
    return labels;
}

/// Sends the newest page of the active session's history, the marker that
/// ends it, and then the titles of its read rows whose saving calls are on
/// older pages. Returns what the load's reply says is above the page.
pub fn sendNewestPage(state: *server.ServerState, alloc: Allocator, session_id: []const u8, sink: session_sink.SessionSink) !LoadPages {
    return sendNewestPageWithLimit(state, alloc, session_id, sink, page_updates);
}

fn sendNewestPageWithLimit(state: *server.ServerState, alloc: Allocator, session_id: []const u8, sink: session_sink.SessionSink, limit: usize) !LoadPages {
    const ctx: Context = .{ .state = state, .session_id = session_id, .sink = sink, .limit = limit };
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const end = switch (try sink.historyEnd()) {
        .at => |cursor| cursor,
        // A new session no turn has written holds no history: nothing above.
        .empty => {
            try sendNewestEnd(state, alloc, session_id);
            return .{};
        },
        .damaged => {
            try sendNewestEnd(state, alloc, session_id);
            return .{ .damaged = true };
        },
    };
    const page = try buildPage(ctx, arena, .{ .newest = end });
    for (page.updates) |params| try state.writer.writeNotification(alloc, "session/update", params);
    try sendNewestEnd(state, alloc, session_id);
    debug_trace.logf("acp", "event=history_newest_page updates={d} above={} damaged={} read_misses={d}", .{ page.updates.len, page.above != null, page.damaged, page.misses.len });
    if (page.misses.len > 0) {
        const start = if (page.above) |above| above.start else null;
        const labels = try findSources(ctx, arena, start, page.misses);
        for (page.misses, labels) |miss, label| {
            const name = label orelse continue;
            try sendRename(ctx, arena, miss, name);
        }
    }
    return .{ .cursor = page.above, .damaged = page.damaged };
}

/// Renames a newest-page read row: a `tool_call_update` with only its title.
fn sendRename(ctx: Context, alloc: Allocator, miss: Updates.Miss, label: []const u8) !void {
    var seeded: Sources = .{};
    defer seeded.deinit(alloc);
    try seeded.map.put(alloc, try alloc.dupe(u8, miss.handle), try alloc.dupe(u8, label));
    const frame = try sessions.planToolCallFrame(
        alloc,
        tool_call_presentation.activeToolRegistry(ctx.state),
        sessions.activeSessionHost(ctx.state),
        if (ctx.state.active_session) |*active| &active.tool_identities else null,
        .{
            .alloc = alloc,
            .workspace_root = if (ctx.state.active_session) |*active| active.workspace_root else ctx.state.workspace_root,
            .sources = &seeded,
        },
        miss.call,
        null,
    );
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    try out.writer.writeAll("{\"sessionId\":");
    try writeJsonStr(ctx.session_id, &out.writer);
    try out.writer.writeAll(",\"update\":");
    try acp_types.writeToolCallTitleUpdate(&out.writer, frame.id, frame.title);
    try out.writer.writeAll("}");
    try ctx.state.writer.writeNotification(alloc, "session/update", out.writer.buffered());
}

/// The marker after the newest page: the client can show the chat's bottom.
fn sendNewestEnd(state: *server.ServerState, alloc: Allocator, session_id: []const u8) !void {
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    try out.writer.writeAll("{\"sessionId\":");
    try writeJsonStr(session_id, &out.writer);
    try out.writer.writeAll(",\"update\":{\"sessionUpdate\":\"session_info_update\"},\"_meta\":{\"fx\":{\"historyNewestEnd\":true}}}");
    try state.writer.writeNotification(alloc, "session/update", out.writer.buffered());
}

/// `_fx/session/history`: the page above `params.cursor` in the active
/// session `params.sessionId`.
pub fn handleHistory(state: *server.ServerState, alloc: Allocator, msg: *jsonrpc.Message) !void {
    return handleHistoryWithLimit(state, alloc, msg, page_updates);
}

fn handleHistoryWithLimit(state: *server.ServerState, alloc: Allocator, msg: *jsonrpc.Message, limit: usize) !void {
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const request = (try parseHistoryRequest(arena, msg.params_raw orelse "")) orelse
        return state.writer.writeError(alloc, msg.id, .{ .code = jsonrpc.ErrorCode.invalid_params, .message = "Invalid history request" });
    const not_loaded: jsonrpc.RpcError = .{ .code = jsonrpc.ErrorCode.invalid_params, .message = "Session is not loaded" };
    const active = if (state.active_session) |*value| value else return state.writer.writeError(alloc, msg.id, not_loaded);
    if (!std.mem.eql(u8, active.session_id, request.session_id)) return state.writer.writeError(alloc, msg.id, not_loaded);
    if (!active.sink.readsHistoryPages()) return state.writer.writeError(alloc, msg.id, .{ .code = jsonrpc.ErrorCode.invalid_params, .message = "Session has no history pages" });
    const ctx: Context = .{ .state = state, .session_id = active.session_id, .sink = active.sink, .limit = limit };
    const page = try olderPage(ctx, arena, request.cursor);
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    try writeHistoryResult(&out.writer, page);
    try state.writer.writeResponse(alloc, msg.id, out.writer.buffered());
}

/// A `_fx/session/history` request's params.
const HistoryRequest = struct {
    session_id: []const u8,
    cursor: Cursor,
};

/// The request in `raw`, or null for params fx doesn't read: a session id
/// and a cursor fx wrote. Strings live in `arena`.
fn parseHistoryRequest(arena: Allocator, raw: []const u8) Allocator.Error!?HistoryRequest {
    const value = std.json.parseFromSliceLeaky(std.json.Value, arena, raw, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    if (value != .object) return null;
    const session_id = value.object.get("sessionId") orelse return null;
    if (session_id != .string) return null;
    const cursor = Cursor.parse(value.object.get("cursor") orelse return null) orelse return null;
    return .{ .session_id = session_id.string, .cursor = cursor };
}

/// The page above `cursor`, with its read rows titled, in `alloc`, an arena.
/// A cursor whose lines the log no longer holds as they were gives a
/// damaged page.
fn olderPage(ctx: Context, alloc: Allocator, cursor: Cursor) !Page {
    if (!try validCursor(ctx, cursor)) {
        debug_trace.logf("acp", "event=history_page_damaged reason=cursor_lines_changed offset={d} end={d}", .{ if (cursor.start) |start| start.offset else 0, cursor.end.offset });
        return .{ .damaged = true };
    }
    var page = try buildPage(ctx, alloc, .{ .older = cursor });
    if (page.misses.len > 0) {
        const start = if (page.above) |above| above.start else null;
        const labels = try findSources(ctx, alloc, start, page.misses);
        const updates = try alloc.dupe([]const u8, page.updates);
        for (page.misses, labels) |miss, label| {
            const name = label orelse continue;
            updates[miss.index] = try retitledParams(ctx, alloc, miss, name);
        }
        page.updates = updates;
    }
    return page;
}

/// Whether the log still holds the lines `cursor` names: its end line, and
/// a page start at its start.
fn validCursor(ctx: Context, cursor: Cursor) !bool {
    if (!try ctx.sink.hasHistoryLine(cursor.end)) return false;
    const start = cursor.start orelse return true;
    if (start.offset > cursor.end.offset) return false;
    return ctx.sink.isHistoryPageStart(start);
}

fn writeHistoryResult(w: *std.Io.Writer, page: Page) !void {
    try w.writeAll("{\"updates\":[");
    for (page.updates, 0..) |params, index| {
        if (index > 0) try w.writeByte(',');
        try w.writeAll(params);
    }
    try w.writeAll("],\"cursor\":");
    if (page.above) |above| try above.write(w) else try w.writeAll("null");
    try w.print(",\"damaged\":{},\"continues\":{}}}", .{ page.damaged, page.continues });
}

// ---------------------------------------------------------------------------
// Tests

const testing = std.testing;
const io_mod = @import("../core/shared/io.zig");
const testing_allocator = @import("../core/shared/testing_allocator.zig");
const host_target = @import("../core/hosts/target.zig");

/// A shell step whose output fx saved as command replay `number`, which a
/// later read row names.
fn shellStep(a: Allocator, number: usize) !types.ToolExecutionStep {
    const id = try a.print("run_{d}", .{number});
    const calls = try a.dupe(types.ToolCall, &.{.{ .id = id, .name = "shell", .arguments_json = try a.print("{{\"action\":\"run\",\"command\":\"make test {d}\"}}", .{number}) }});
    const results = try a.dupe(types.PersistedToolResult, &.{.{
        .tool_call_id = id,
        .tool_name = @constCast("shell"),
        .status = .success,
        .output = try a.print("{{\"exit_code\":0,\"run\":{d}}}", .{number}),
        .output_handle = try a.print("result-run-{d}.txt", .{number}),
        .output_bytes = 24,
        .stored_output_bytes = 24,
        .command_output_replay = .{ .available = .{ .handle = try replayHandle(a, number), .framed_bytes = 64 } },
    }});
    return .{ .assistant = try a.print("running {d}", .{number}), .tool_calls = calls, .tool_results = results };
}

fn replayHandle(a: Allocator, number: usize) ![]u8 {
    return a.print("fx-command-replay-{d:0>4}.bin", .{number});
}

/// A step that reads more of command replay `number`'s output.
fn readStep(a: Allocator, id_number: usize, number: usize) !types.ToolExecutionStep {
    const id = try a.print("read_{d}", .{id_number});
    const args = try a.print("{{\"request\":{{\"handle\":\"{s}\",\"query\":\"error:\"}}}}", .{try replayHandle(a, number)});
    const calls = try a.dupe(types.ToolCall, &.{.{ .id = id, .name = "read_tool_result", .arguments_json = args }});
    const results = try a.dupe(types.PersistedToolResult, &.{.{
        .tool_call_id = id,
        .tool_name = @constCast("read_tool_result"),
        .status = .success,
        .output = @constCast("error: found"),
        .output_handle = try a.print("result-read-{d}.txt", .{id_number}),
        .output_bytes = 12,
        .stored_output_bytes = 12,
    }});
    return .{ .tool_calls = calls, .tool_results = results };
}

/// Writes a chat chosen by `seed`: plain, tool, cancelled, and steered
/// turns, read rows whose saving call is in an earlier turn or in no turn,
/// a turn a closed window stopped, yielded and continued turns, and
/// compactions. Returns its id, in `a`.
fn writeChat(store: *session_adapter.Store, a: Allocator, workspace: []const u8, seed: u64, count: usize) ![]const u8 {
    var prng = std.Random.DefaultPrng.init(seed);
    const random = prng.random();
    var model = "m".*;
    const seed_value: session_adapter.Seed = .{
        .preferences = .{ .model = &model, .effort = .auto, .fast_mode = false },
        .language = types.ConversationLanguage.default(),
        .permission_state = .{},
    };
    var s = try Session.create(testing.allocator, store, workspace, .acp, seed_value);
    defer s.close();
    const id = try a.dupe(u8, s.id());
    const language = types.ConversationLanguage.default();
    try s.commitTurn(.{ .assistant = .{ .user = .{ .text = @constCast("first") }, .assistant = @constCast("hello") } }, language);
    var shells: usize = 0;
    for (0..count) |index| {
        const user: types.UserTurn = .{ .text = try a.print("prompt {d}", .{index}) };
        switch (random.uintLessThan(u8, 9)) {
            0 => try s.commitTurn(.{ .assistant = .{ .user = user, .assistant = try a.print("reply {d}", .{index}) } }, language),
            8 => {
                // Images whose files are gone replay as notices under the
                // prompt's message id: one message in several updates, which
                // a page can cut.
                const images = try a.alloc(types.ImageAttachment, 1 + random.uintLessThan(usize, 3));
                for (images, 1..) |*image, number| image.* = .{ .id = number, .path = try a.print("/Users/example/gone-{d}.png", .{number}), .media_type = @constCast("image/png") };
                var pictured = user;
                pictured.images = images;
                try s.commitTurn(.{ .assistant = .{ .user = pictured, .assistant = try a.print("seen {d}", .{index}) } }, language);
            },
            1, 2 => {
                var steps: std.ArrayList(types.ToolExecutionStep) = .empty;
                for (0..1 + random.uintLessThan(usize, 3)) |_| {
                    if (shells > 0 and random.boolean()) {
                        // An earlier turn's output, or one no call saved.
                        const read = if (random.uintLessThan(u8, 4) == 0) shells + 100 else random.uintLessThan(usize, shells);
                        try steps.append(a, try readStep(a, index * 10 + steps.items.len, read));
                    } else {
                        try steps.append(a, try shellStep(a, shells));
                        shells += 1;
                    }
                }
                const steering = try a.dupe(types.PersistedSteering, &.{.{ .text = try a.print("also check {d}", .{index}), .after_tool_step_count = 1 }});
                try s.commitTurn(.{ .assistant = .{
                    .user = user,
                    .assistant = try a.print("done {d}", .{index}),
                    .execution = .{ .tool_steps = steps.items, .steering = if (random.boolean()) steering else &.{} },
                } }, language);
            },
            3 => try s.commitTurn(.{ .interrupted = .{
                .user = user,
                .execution = .{ .tool_steps = try a.dupe(types.ToolExecutionStep, &.{try shellStep(a, shells)}) },
                .terminal_reason = .cancelled,
            } }, language),
            4 => {
                // The window closed: replay holds the turn until the next one shows it isn't continued.
                try s.appendProgress(user, .{ .tool_steps = try a.dupe(types.ToolExecutionStep, &.{try shellStep(a, shells)}) }, .{});
                shells += 1;
                s.close();
                s = try Session.resumeSession(testing.allocator, store, .{ .id = id }, workspace, .acp);
            },
            5 => {
                const first = try a.dupe(types.ToolExecutionStep, &.{try shellStep(a, shells)});
                const both = try a.dupe(types.ToolExecutionStep, &.{ first[0], try shellStep(a, shells + 1) });
                shells += 2;
                try s.appendProgress(user, .{ .tool_steps = first }, .{});
                _ = try s.markYielded();
                s.close();
                s = try Session.resumeSession(testing.allocator, store, .{ .id = id }, workspace, .acp);
                const base: types.ExecutionMemory = .{ .tool_steps = first };
                s.setContinuesYielded(&base, 0);
                try s.appendProgress(user, .{ .tool_steps = both }, .{});
                try s.commitTurn(.{ .assistant = .{ .user = user, .assistant = @constCast("continued"), .execution = .{ .tool_steps = both } } }, language);
            },
            else => try s.commitCompaction(.{ .summary = try a.print("summary {d}", .{index}), .removed_turn_count = 1, .compaction_count = 1 }, false, null),
        }
    }
    // The newest turn reads the oldest output, so the newest page holds a
    // read row whose saving call is on a page above it.
    const steps = try a.dupe(types.ToolExecutionStep, &.{ try shellStep(a, shells), try readStep(a, 99_999, 0) });
    try s.commitTurn(.{ .assistant = .{ .user = .{ .text = @constCast("last") }, .assistant = @constCast("read"), .execution = .{ .tool_steps = steps } } }, language);
    return id;
}

/// The params of each `session/update` in `bytes`, a capture of what fx
/// sent, up to its first reply, leaving out `skip` kinds.
fn capturedUpdates(a: Allocator, bytes: []const u8, skip: []const []const u8) ![]std.json.Value {
    var updates: std.ArrayList(std.json.Value) = .empty;
    var lines = std.mem.splitScalar(u8, bytes, '\n');
    while (lines.next()) |line| {
        if (line.len == 0) continue;
        const value = try std.json.parseFromSliceLeaky(std.json.Value, a, line, .{});
        if (value.object.get("id") != null) break;
        const params = value.object.get("params").?;
        const kind = params.object.get("update").?.object.get("sessionUpdate").?.string;
        for (skip) |name| {
            if (std.mem.eql(u8, name, kind)) break;
        } else try updates.append(a, params);
    }
    return updates.items;
}

/// The result of the first reply in `bytes`.
fn capturedResult(a: Allocator, bytes: []const u8) !std.json.Value {
    var lines = std.mem.splitScalar(u8, bytes, '\n');
    while (lines.next()) |line| {
        if (line.len == 0) continue;
        const value = try std.json.parseFromSliceLeaky(std.json.Value, a, line, .{});
        if (value.object.get("id") != null) return value.object.get("result").?;
    }
    return error.TestExpectedReply;
}

/// Each update as JSON, its message ids numbered in order of appearance:
/// every replay names each message afresh.
fn normalized(a: Allocator, updates: []const std.json.Value) ![]const []const u8 {
    var ids: std.StringHashMapUnmanaged(usize) = .empty;
    const out = try a.alloc([]const u8, updates.len);
    for (updates, out) |params, *slot| {
        const update = params.object.get("update").?;
        if (update.object.getPtr("messageId")) |message_id| {
            const gop = try ids.getOrPut(a, message_id.string);
            if (!gop.found_existing) gop.value_ptr.* = ids.count() - 1;
            message_id.* = .{ .integer = @intCast(gop.value_ptr.*) };
        }
        slot.* = try std.json.Stringify.valueAlloc(a, params, .{});
    }
    return out;
}

const Paged = struct {
    /// Oldest first, with the renames applied.
    updates: []std.json.Value,
    pages: usize,
    renames: usize,
};

/// What fx sends now into a fresh capture file in `dir`, for `run`.
fn capture(state: *server.ServerState, a: Allocator, dir: std.Io.Dir, name: []const u8, run: anytype) ![]u8 {
    var file = try dir.createFile(io_mod.getIo(), name, .{ .read = true });
    defer file.close(io_mod.getIo());
    state.writer = .{ .stdout = file };
    try run.call(state, a);
    try file.sync(io_mod.getIo());
    var reader = try dir.openFile(io_mod.getIo(), name, .{});
    defer reader.close(io_mod.getIo());
    return io_mod.readFileToEnd(a, &reader, 64 << 20);
}

/// Pages the loaded session to its top, `limit` updates a page, as a client
/// that scrolls up does, and joins the pages from the top.
fn pageToTop(state: *server.ServerState, a: Allocator, dir: std.Io.Dir, limit: usize) !Paged {
    const session_id = state.active_session.?.session_id;
    const Newest = struct {
        limit: usize,
        pages: LoadPages = .{},
        fn call(self: *@This(), s: *server.ServerState, alloc: Allocator) !void {
            self.pages = try sendNewestPageWithLimit(s, alloc, s.active_session.?.session_id, s.active_session.?.sink, self.limit);
        }
    };
    var newest: Newest = .{ .limit = limit };
    const newest_bytes = try capture(state, a, dir, "newest.jsonl", &newest);
    // The newest page, then its end marker, then the renames.
    var newest_updates: std.ArrayList(std.json.Value) = .empty;
    var renames: std.ArrayList(std.json.Value) = .empty;
    var marked = false;
    for (try capturedUpdates(a, newest_bytes, &.{})) |params| {
        if (params.object.get("_meta")) |meta| {
            try testing.expect(meta.object.get("fx").?.object.get("historyNewestEnd").?.bool);
            try testing.expect(!marked);
            marked = true;
            continue;
        }
        try (if (marked) &renames else &newest_updates).append(a, params);
    }
    try testing.expect(marked);
    try testing.expect(newest_updates.items.len <= limit);
    try testing.expect(!newest.pages.damaged);
    // Newest first, each with whether its last message goes on in the page below it.
    var pages: std.ArrayList([]std.json.Value) = .empty;
    var continues: std.ArrayList(bool) = .empty;
    try pages.append(a, newest_updates.items);
    try continues.append(a, false);
    var cursor = newest.pages.cursor;
    var number: usize = 0;
    while (cursor) |above| : (number += 1) {
        var cursor_text: std.Io.Writer.Allocating = .init(a);
        try above.write(&cursor_text.writer);
        try testing.expect(cursor_text.writer.buffered().len <= max_cursor_bytes);
        var msg = jsonrpc.Message{
            .id = .{ .integer = @intCast(10 + number) },
            .method = "_fx/session/history",
            .params_raw = try a.print("{{\"sessionId\":\"{s}\",\"cursor\":{s}}}", .{ session_id, cursor_text.writer.buffered() }),
        };
        const Older = struct {
            msg: *jsonrpc.Message,
            limit: usize,
            fn call(self: *@This(), s: *server.ServerState, alloc: Allocator) !void {
                try handleHistoryWithLimit(s, alloc, self.msg, self.limit);
            }
        };
        var older: Older = .{ .msg = &msg, .limit = limit };
        const name = try a.print("older-{d}.jsonl", .{number});
        const result = try capturedResult(a, try capture(state, a, dir, name, &older));
        try testing.expect(!result.object.get("damaged").?.bool);
        const items = result.object.get("updates").?.array.items;
        try testing.expect(items.len <= limit);
        try testing.expect(items.len > 0);
        try pages.append(a, items);
        try continues.append(a, result.object.get("continues").?.bool);
        const next = result.object.get("cursor").?;
        cursor = if (next == .null) null else Cursor.parse(next) orelse return error.TestUnexpectedResult;
    }
    // A cut message is one message: its newer part takes the older part's id,
    // as the client joins them.
    // From the top down, so a message cut more than once keeps its first id.
    var older_index = pages.items.len - 1;
    while (older_index > 0) : (older_index -= 1) {
        if (!continues.items[older_index]) continue;
        const older = pages.items[older_index];
        const head = older[older.len - 1].object.get("update").?.object.get("messageId").?;
        // Every chunk of the newer page's first message, which the client shows as one row.
        const newer = pages.items[older_index - 1];
        const first = newer[0].object.get("update").?.object.get("messageId").?.string;
        for (newer) |*item| {
            const id = item.object.getPtr("update").?.object.getPtr("messageId") orelse break;
            if (id.* != .string or !std.mem.eql(u8, id.string, first)) break;
            id.* = head;
        }
    }
    var joined: std.ArrayList(std.json.Value) = .empty;
    var index = pages.items.len;
    while (index > 0) {
        index -= 1;
        try joined.appendSlice(a, pages.items[index]);
    }
    for (renames.items) |params| {
        const rename = params.object.get("update").?.object;
        try testing.expectEqualStrings("tool_call_update", rename.get("sessionUpdate").?.string);
        try testing.expectEqual(@as(usize, 3), rename.count());
        const id = rename.get("toolCallId").?.string;
        for (joined.items) |*item| {
            const update = item.object.getPtr("update").?;
            if (!std.mem.eql(u8, update.object.get("sessionUpdate").?.string, "tool_call")) continue;
            if (!std.mem.eql(u8, update.object.get("toolCallId").?.string, id)) continue;
            try update.object.put(a, "title", rename.get("title").?);
        }
    }
    return .{ .updates = joined.items, .pages = pages.items.len, .renames = renames.items.len };
}

test "history pages joined from the top are a whole load's updates, at every page size" {
    if (comptime host_target.is_wasm) return error.SkipZigTest;
    const alloc = testing.allocator;
    const io = io_mod.getIo();
    // Newest pages of three updates whose read row was renamed.
    var renamed: usize = 0;
    for (0..12) |seed| {
        var tmp = testing.tmpDir(.{ .iterate = true });
        defer tmp.cleanup();
        try tmp.dir.createDirPath(io, "home/.fx");
        try tmp.dir.createDirPath(io, "workspace");
        var arena_state = std.heap.ArenaAllocator.init(alloc);
        defer arena_state.deinit();
        const a = arena_state.allocator();
        const home = try io_mod.dirRealpathAlloc(a, tmp.dir, "home");
        const workspace = try io_mod.dirRealpathAlloc(a, tmp.dir, "workspace");
        var first = try tmp.dir.createFile(io, "first.jsonl", .{ .read = true });
        defer first.close(io);
        var state = try sessions.initAcpSessionTestState(a, workspace, first);
        defer state.deinit();
        state.cfg.auth_mode = .host_managed;
        state.credential_source = .host_managed;
        state.cfg.allow_acp_mcp = false;
        state.cfg.home_override = home;
        state.sessions_v2 = try session_adapter.Store.open(a, home);
        const id = try writeChat(&state.sessions_v2.?, a, workspace, seed, 4 + seed * 3);

        // The whole load, as a client without pages gets it.
        var load_msg = jsonrpc.Message{
            .id = .{ .integer = 2 },
            .method = "session/load",
            .params_raw = try a.print("{{\"sessionId\":\"{s}\",\"cwd\":\"{s}\",\"mcpServers\":[]}}", .{ id, workspace }),
        };
        const Load = struct {
            msg: *jsonrpc.Message,
            fn call(self: *@This(), s: *server.ServerState, arena: Allocator) !void {
                try sessions.handleLoadSession(s, arena, self.msg);
            }
        };
        var load: Load = .{ .msg = &load_msg };
        const whole_bytes = try capture(&state, a, tmp.dir, "whole.jsonl", &load);
        const whole = try normalized(a, try capturedUpdates(a, whole_bytes, &.{ "session_info_update", "available_commands_update" }));
        try testing.expect(whole.len > 0);

        for ([_]usize{ 1, 2, 3, 5, 8, 13, 40, page_updates }) |limit| {
            const paged = try pageToTop(&state, a, tmp.dir, limit);
            const joined = try normalized(a, paged.updates);
            try testing.expectEqual(whole.len, joined.len);
            for (whole, joined) |want, got| try testing.expectEqualStrings(want, got);
            if (limit == 1) try testing.expectEqual(whole.len, paged.pages);
            if (limit == 3) renamed += paged.renames;
        }
    }
    try testing.expect(renamed > 0);
}

/// A server state with a saved chat from `seed` loaded whole, and that
/// load's updates, for the tests below. The state lives in `a` and never
/// moves: the loaded session keeps a pointer to its store.
const LoadedChat = struct {
    state: *server.ServerState,
    whole: []const []const u8,
    id: []const u8,
    home: []const u8,
};

fn loadChat(tmp: *testing.TmpDir, a: Allocator, first: std.Io.File, seed: u64, count: usize) !LoadedChat {
    const io = io_mod.getIo();
    try tmp.dir.createDirPath(io, "home/.fx");
    try tmp.dir.createDirPath(io, "workspace");
    const home = try io_mod.dirRealpathAlloc(a, tmp.dir, "home");
    const workspace = try io_mod.dirRealpathAlloc(a, tmp.dir, "workspace");
    const state = try a.create(server.ServerState);
    state.* = try sessions.initAcpSessionTestState(a, workspace, first);
    errdefer state.deinit();
    state.cfg.auth_mode = .host_managed;
    state.credential_source = .host_managed;
    state.cfg.allow_acp_mcp = false;
    state.cfg.home_override = home;
    state.sessions_v2 = try session_adapter.Store.open(a, home);
    const id = try writeChat(&state.sessions_v2.?, a, workspace, seed, count);
    var load_msg = jsonrpc.Message{
        .id = .{ .integer = 2 },
        .method = "session/load",
        .params_raw = try a.print("{{\"sessionId\":\"{s}\",\"cwd\":\"{s}\",\"mcpServers\":[]}}", .{ id, workspace }),
    };
    const Load = struct {
        msg: *jsonrpc.Message,
        fn call(self: *@This(), s: *server.ServerState, arena: Allocator) !void {
            try sessions.handleLoadSession(s, arena, self.msg);
        }
    };
    var load: Load = .{ .msg = &load_msg };
    const whole_bytes = try capture(state, a, tmp.dir, "whole.jsonl", &load);
    const whole = try normalized(a, try capturedUpdates(a, whole_bytes, &.{ "session_info_update", "available_commands_update" }));
    return .{ .state = state, .whole = whole, .id = id, .home = home };
}

test "a history cursor keeps naming the same page while the chat grows" {
    if (comptime host_target.is_wasm) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var first = try tmp.dir.createFile(io_mod.getIo(), "first.jsonl", .{ .read = true });
    defer first.close(io_mod.getIo());
    var chat = try loadChat(&tmp, a, first, 5, 20);
    defer chat.state.deinit();
    // The loaded session reads its log through the store of the state the
    // test holds, so a page read after the chat grows still finds it.
    try testing.expect(chat.state.active_session.?.sink.v2.store == &chat.state.sessions_v2.?);
    const ctx: Context = .{ .state = chat.state, .session_id = chat.state.active_session.?.session_id, .sink = chat.state.active_session.?.sink, .limit = 4 };
    const end = (try ctx.sink.historyEnd()).at;
    const newest = try buildPage(ctx, a, .{ .newest = end });
    const above = newest.above.?;
    const before = try buildPage(ctx, a, .{ .older = above });
    // New turns go at the log's end, as they do while the chat is open.
    const language = types.ConversationLanguage.default();
    for (0..3) |index| try ctx.sink.commitTurn(.{ .assistant = .{ .user = .{ .text = try a.print("later {d}", .{index}) }, .assistant = @constCast("more") } }, language);
    try testing.expect(try validCursor(ctx, above));
    const after = try buildPage(ctx, a, .{ .older = above });
    try testing.expect(!after.damaged);
    try testing.expectEqual(before.updates.len, after.updates.len);
    try testing.expectEqual(before.continues, after.continues);
    try testing.expectEqual(before.above.?.part, after.above.?.part);
    const want = try normalizedText(a, before.updates);
    const got = try normalizedText(a, after.updates);
    for (want, got) |w, g| try testing.expectEqualStrings(w, g);
}

test "a history cursor on a log rewritten since answers damaged, never other lines" {
    if (comptime host_target.is_wasm) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var first = try tmp.dir.createFile(io_mod.getIo(), "first.jsonl", .{ .read = true });
    defer first.close(io_mod.getIo());
    var chat = try loadChat(&tmp, a, first, 9, 20);
    defer chat.state.deinit();
    const ctx: Context = .{ .state = chat.state, .session_id = chat.state.active_session.?.session_id, .sink = chat.state.active_session.?.sink, .limit = 4 };
    const end = (try ctx.sink.historyEnd()).at;
    const newest = try buildPage(ctx, a, .{ .newest = end });
    const above = newest.above.?;

    // A cursor whose end line is gone, and one whose start isn't a page start.
    var shorter = above;
    shorter.end.seq += 1;
    try testing.expect((try olderPage(ctx, a, shorter)).damaged);
    var moved = above;
    if (moved.start) |*start| start.offset += 1;
    try testing.expect((try olderPage(ctx, a, moved)).damaged);

    // The log rewritten under the open session: every line one byte further on.
    const io = io_mod.getIo();
    const path = try a.print(".fx/sessions/v2/{s}/log.jsonl", .{chat.id});
    var home_dir = try tmp.dir.openDir(io, "home", .{});
    defer home_dir.close(io);
    const bytes = try home_dir.readFileAlloc(io, path, a, .limited(1 << 26));
    const shifted = try std.mem.concat(a, u8, &.{ " ", bytes });
    try home_dir.writeFile(io, .{ .sub_path = path, .data = shifted });
    const page = try olderPage(ctx, a, above);
    try testing.expect(page.damaged);
    try testing.expectEqual(@as(usize, 0), page.updates.len);
    try testing.expect(page.above == null);
}

fn normalizedText(a: Allocator, updates: []const []const u8) ![]const []const u8 {
    const values = try a.alloc(std.json.Value, updates.len);
    for (updates, values) |text, *value| value.* = try std.json.parseFromSliceLeaky(std.json.Value, a, text, .{});
    return normalized(a, values);
}

/// A state with an open session store under `tmp`, for the tests that
/// write their own chat. Its memory is `a`'s.
fn storeState(tmp: *testing.TmpDir, a: Allocator, first: std.Io.File) !struct { state: server.ServerState, workspace: []const u8 } {
    const io = io_mod.getIo();
    try tmp.dir.createDirPath(io, "home/.fx");
    try tmp.dir.createDirPath(io, "workspace");
    const home = try io_mod.dirRealpathAlloc(a, tmp.dir, "home");
    const workspace = try io_mod.dirRealpathAlloc(a, tmp.dir, "workspace");
    var state = try sessions.initAcpSessionTestState(a, workspace, first);
    errdefer state.deinit();
    state.cfg.auth_mode = .host_managed;
    state.credential_source = .host_managed;
    state.cfg.allow_acp_mcp = false;
    state.cfg.home_override = home;
    state.sessions_v2 = try session_adapter.Store.open(a, home);
    return .{ .state = state, .workspace = workspace };
}

fn newSession(state: *server.ServerState, workspace: []const u8) !*Session {
    var model = "m".*;
    return Session.create(testing.allocator, &state.sessions_v2.?, workspace, .acp, .{
        .preferences = .{ .model = &model, .effort = .auto, .fast_mode = false },
        .language = types.ConversationLanguage.default(),
        .permission_state = .{},
    });
}

test "a paged load of a new session no turn has written sends the marker and says nothing is damaged" {
    if (comptime host_target.is_wasm) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var first = try tmp.dir.createFile(io_mod.getIo(), "first.jsonl", .{ .read = true });
    defer first.close(io_mod.getIo());
    var opened = try storeState(&tmp, a, first);
    defer opened.state.deinit();
    const s = try newSession(&opened.state, opened.workspace);
    defer s.close();
    const Newest = struct {
        s: *Session,
        pages: LoadPages = .{ .damaged = true },
        fn call(self: *@This(), state: *server.ServerState, alloc: Allocator) !void {
            self.pages = try sendNewestPageWithLimit(state, alloc, self.s.id(), .{ .v2 = self.s }, page_updates);
        }
    };
    var newest: Newest = .{ .s = s };
    const bytes = try capture(&opened.state, a, tmp.dir, "newest.jsonl", &newest);
    try testing.expect(std.mem.find(u8, bytes, "\"historyNewestEnd\":true") != null);
    try testing.expect(!newest.pages.damaged);
    try testing.expect(newest.pages.cursor == null);
    var meta: std.Io.Writer.Allocating = .init(a);
    try newest.pages.writeMetaFields(&meta.writer, false);
    try testing.expectEqualStrings("", meta.written());
}

/// The most bytes a scan back to line 1 for a read row's saving call holds
/// at once, over a chat of `turns` turns, each a page start, where no turn
/// saved the output the row reads.
fn sourceScanPeak(turns: usize) !usize {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var first = try tmp.dir.createFile(io_mod.getIo(), "first.jsonl", .{ .read = true });
    defer first.close(io_mod.getIo());
    var opened = try storeState(&tmp, a, first);
    defer opened.state.deinit();
    const s = try newSession(&opened.state, opened.workspace);
    defer s.close();
    const language = types.ConversationLanguage.default();
    for (0..turns) |index| {
        try s.commitTurn(.{ .assistant = .{ .user = .{ .text = try a.print("prompt {d}", .{index}) }, .assistant = @constCast("reply") } }, language);
    }
    const end = (try s.historyEnd()).at;
    var handle = "fx-command-replay-never-saved.bin".*;
    const misses = [_]Updates.Miss{.{
        .index = 0,
        .handle = &handle,
        .call = .{ .id = @constCast("read_last"), .name = @constCast("read_tool_result"), .arguments_json = @constCast("{}") },
    }};
    // Every byte the scan takes, from the state and from the caller's arena.
    var live: testing_allocator.LiveBytes = .{ .child = testing.allocator };
    const kept = opened.state.alloc;
    opened.state.alloc = live.allocator();
    defer opened.state.alloc = kept;
    var outer = std.heap.ArenaAllocator.init(live.allocator());
    defer outer.deinit();
    const ctx: Context = .{ .state = &opened.state, .session_id = s.id(), .sink = .{ .v2 = s }, .limit = page_updates };
    const labels = try findSources(ctx, outer.allocator(), end, &misses);
    try testing.expectEqual(@as(?[]const u8, null), labels[0]);
    return live.peak;
}

test "a scan back for a read row's saving call holds one region at a time, however long the chat" {
    if (comptime host_target.is_wasm) return error.SkipZigTest;
    // Both chats fill a whole page of the backward read, so what one step
    // holds is the same; four times the regions must not add to it.
    const short = try sourceScanPeak(300);
    const long = try sourceScanPeak(1200);
    if (long >= short * 2) {
        std.debug.print("source scan peak: {d} bytes over 300 turns, {d} over 1200\n", .{ short, long });
        return error.TestUnexpectedResult;
    }
}

/// A chat written by `write(session, a)` and opened again with every byte the
/// session, the state, and a request take counted, for the tests that bound
/// what one read holds.
const CountedChat = struct {
    tmp: testing.TmpDir,
    arena: std.heap.ArenaAllocator,
    first: std.Io.File,
    state: server.ServerState,
    live: testing_allocator.LiveBytes,
    kept_alloc: Allocator,
    session: *Session,

    fn open(self: *CountedChat, write: anytype) !void {
        self.tmp = testing.tmpDir(.{ .iterate = true });
        self.arena = std.heap.ArenaAllocator.init(testing.allocator);
        const a = self.arena.allocator();
        self.first = try self.tmp.dir.createFile(io_mod.getIo(), "first.jsonl", .{ .read = true });
        const opened = try storeState(&self.tmp, a, self.first);
        self.state = opened.state;
        const id = blk: {
            const s = try newSession(&self.state, opened.workspace);
            defer s.close();
            try write.call(s, a);
            break :blk try a.dupe(u8, s.id());
        };
        self.live = .{ .child = testing.allocator };
        self.session = try Session.resumeSession(self.live.allocator(), &self.state.sessions_v2.?, .{ .id = id }, opened.workspace, .acp);
        self.kept_alloc = self.state.alloc;
        self.state.alloc = self.live.allocator();
    }

    fn deinit(self: *CountedChat) void {
        self.state.alloc = self.kept_alloc;
        self.session.close();
        self.state.deinit();
        self.first.close(io_mod.getIo());
        self.arena.deinit();
        self.tmp.cleanup();
    }

    fn context(self: *CountedChat) Context {
        return .{ .state = &self.state, .session_id = self.session.id(), .sink = .{ .v2 = self.session }, .limit = page_updates };
    }

    /// Starts counting the bytes one read adds.
    fn mark(self: *CountedChat) usize {
        self.live.peak = self.live.live;
        return self.live.live;
    }
};

/// The most bytes building the newest page adds, in a chat of 200 turns of
/// updates and then `empty_turns` turns that send none (a subagent's report
/// with no reply), so the page reads back past every one before it fills.
fn newestPagePeak(empty_turns: usize) !usize {
    const Write = struct {
        empty_turns: usize,
        fn call(self: @This(), s: *Session, a: Allocator) !void {
            const language = types.ConversationLanguage.default();
            for (0..200) |index| {
                try s.commitTurn(.{ .assistant = .{ .user = .{ .text = try a.print("prompt {d}", .{index}) }, .assistant = @constCast("reply") } }, language);
            }
            for (0..self.empty_turns) |_| {
                try s.commitTurn(.{ .assistant = .{ .user = .{ .text = @constCast("report"), .author = .child }, .assistant = @constCast("") } }, language);
            }
        }
    };
    var chat: CountedChat = undefined;
    try chat.open(Write{ .empty_turns = empty_turns });
    defer chat.deinit();
    const end = (try chat.session.historyEnd()).at;
    const before = chat.mark();
    var request = std.heap.ArenaAllocator.init(chat.live.allocator());
    defer request.deinit();
    const page = try buildPage(chat.context(), request.allocator(), .{ .newest = end });
    try testing.expectEqual(page_updates, page.updates.len);
    return chat.live.peak - before;
}

test "the newest page holds one read back at a time, however many turns that send nothing come after its updates" {
    if (comptime host_target.is_wasm) return error.SkipZigTest;
    const short = try newestPagePeak(300);
    const long = try newestPagePeak(1200);
    if (long >= short * 2) {
        std.debug.print("newest page peak: {d} bytes past 300 empty turns, {d} past 1200\n", .{ short, long });
        return error.TestUnexpectedResult;
    }
}

/// The most bytes checking a cursor adds, when its start is a turn whose
/// turn before it lies behind `compactions` compaction lines.
fn cursorCheckPeak(compactions: usize) !usize {
    const Write = struct {
        compactions: usize,
        fn call(self: @This(), s: *Session, a: Allocator) !void {
            const language = types.ConversationLanguage.default();
            try s.commitTurn(.{ .assistant = .{ .user = .{ .text = @constCast("first") }, .assistant = @constCast("hello") } }, language);
            for (0..self.compactions) |index| {
                try s.commitCompaction(.{ .summary = try a.print("summary {d}", .{index}), .removed_turn_count = 1, .compaction_count = 1 }, false, null);
            }
            try s.commitTurn(.{ .assistant = .{ .user = .{ .text = @constCast("last") }, .assistant = @constCast("bye") } }, language);
        }
    };
    var chat: CountedChat = undefined;
    try chat.open(Write{ .compactions = compactions });
    defer chat.deinit();
    const start = (try chat.session.historyPageStart(null)).at;
    const end = (try chat.session.historyEnd()).at;
    const before = chat.mark();
    try testing.expect(try validCursor(chat.context(), .{ .start = start.cursor, .part = 0, .end = end }));
    return chat.live.peak - before;
}

test "checking a history cursor holds one read back at a time, however far back its start's turn before it lies" {
    if (comptime host_target.is_wasm) return error.SkipZigTest;
    const short = try cursorCheckPeak(300);
    const long = try cursorCheckPeak(1200);
    if (long >= short * 2) {
        std.debug.print("cursor check peak: {d} bytes past 300 compactions, {d} past 1200\n", .{ short, long });
        return error.TestUnexpectedResult;
    }
}

test "a page cut from a stopped turn stays as the load saw it when a later turn continues that turn" {
    if (comptime host_target.is_wasm) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const io = io_mod.getIo();
    try tmp.dir.createDirPath(io, "home/.fx");
    try tmp.dir.createDirPath(io, "workspace");
    const home = try io_mod.dirRealpathAlloc(a, tmp.dir, "home");
    const workspace = try io_mod.dirRealpathAlloc(a, tmp.dir, "workspace");
    var first = try tmp.dir.createFile(io, "first.jsonl", .{ .read = true });
    defer first.close(io);
    var state = try sessions.initAcpSessionTestState(a, workspace, first);
    defer state.deinit();
    state.cfg.auth_mode = .host_managed;
    state.credential_source = .host_managed;
    state.cfg.allow_acp_mcp = false;
    state.cfg.home_override = home;
    state.sessions_v2 = try session_adapter.Store.open(a, home);
    const language = types.ConversationLanguage.default();
    const user: types.UserTurn = .{ .text = @constCast("work") };
    const steps = try a.dupe(types.ToolExecutionStep, &.{ try shellStep(a, 0), try shellStep(a, 1) });
    const id = blk: {
        var model = "m".*;
        const s = try Session.create(testing.allocator, &state.sessions_v2.?, workspace, .acp, .{
            .preferences = .{ .model = &model, .effort = .auto, .fast_mode = false },
            .language = language,
            .permission_state = .{},
        });
        defer s.close();
        try s.commitTurn(.{ .assistant = .{ .user = .{ .text = @constCast("first") }, .assistant = @constCast("hello") } }, language);
        // The window closes while the turn runs: the log ends with it stopped.
        try s.appendProgress(user, .{ .tool_steps = steps }, .{});
        break :blk try a.dupe(u8, s.id());
    };
    var load_msg = jsonrpc.Message{
        .id = .{ .integer = 2 },
        .method = "session/load",
        .params_raw = try a.print("{{\"sessionId\":\"{s}\",\"cwd\":\"{s}\",\"mcpServers\":[]}}", .{ id, workspace }),
    };
    try sessions.handleLoadSession(&state, a, &load_msg);
    const v2 = state.active_session.?.sink.v2;
    const ctx: Context = .{ .state = &state, .session_id = state.active_session.?.session_id, .sink = state.active_session.?.sink, .limit = 2 };
    const newest = try buildPage(ctx, a, .{ .newest = (try v2.historyEnd()).at });
    const above = newest.above.?;
    try testing.expect(above.part > 0);
    const before = try normalizedText(a, (try olderPage(ctx, a, above)).updates);

    // The next turn continues the stopped one: a whole replay now joins them.
    const more = try a.dupe(types.ToolExecutionStep, &.{ steps[0], steps[1], try shellStep(a, 2) });
    const base: types.ExecutionMemory = .{ .tool_steps = steps };
    v2.setContinuesYielded(&base, 0);
    try v2.appendProgress(user, .{ .tool_steps = more }, .{});
    try v2.commitTurn(.{ .assistant = .{ .user = user, .assistant = @constCast("done"), .execution = .{ .tool_steps = more } } }, language);
    const after = try normalizedText(a, (try olderPage(ctx, a, above)).updates);
    try testing.expectEqual(before.len, after.len);
    for (before, after) |want, got| try testing.expectEqualStrings(want, got);
}

/// What fx sent for a whole load, up to and with its reply, as lines that
/// hold no random value: each message id numbered in order of appearance,
/// the session id and the time a session info names left out.
fn goldenLines(a: Allocator, bytes: []const u8) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(a);
    var ids: std.StringHashMapUnmanaged(usize) = .empty;
    var lines = std.mem.splitScalar(u8, bytes, '\n');
    while (lines.next()) |line| {
        if (line.len == 0) continue;
        var value = try std.json.parseFromSliceLeaky(std.json.Value, a, line, .{});
        const reply = value.object.get("id") != null;
        if (value.object.getPtr("params")) |params| {
            if (params.object.getPtr("sessionId")) |id| id.* = .{ .string = "S" };
            if (params.object.getPtr("update")) |update| {
                if (update.object.getPtr("messageId")) |message_id| {
                    const gop = try ids.getOrPut(a, message_id.string);
                    if (!gop.found_existing) gop.value_ptr.* = ids.count() - 1;
                    message_id.* = .{ .integer = @intCast(gop.value_ptr.*) };
                }
                if (update.object.getPtr("updatedAt")) |at| at.* = .{ .string = "T" };
            }
        }
        try std.json.Stringify.value(value, .{}, &out.writer);
        try out.writer.writeByte('\n');
        if (reply) break;
    }
    return out.written();
}

test "a load without history pages sends what fx sent before pages, line for line" {
    if (comptime host_target.is_wasm) return error.SkipZigTest;
    var golden: std.Io.Writer.Allocating = .init(testing.allocator);
    defer golden.deinit();
    for ([_]u64{ 1, 4, 10 }) |seed| {
        var tmp = testing.tmpDir(.{ .iterate = true });
        defer tmp.cleanup();
        var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena_state.deinit();
        const a = arena_state.allocator();
        var first = try tmp.dir.createFile(io_mod.getIo(), "first.jsonl", .{ .read = true });
        defer first.close(io_mod.getIo());
        var chat = try loadChat(&tmp, a, first, seed, 10);
        defer chat.state.deinit();
        const bytes = try readBack(tmp.dir, a, "whole.jsonl");
        try golden.writer.writeAll(try goldenLines(a, bytes));
    }
    try testing.expectEqualStrings(@embedFile("testdata/history_load_golden.jsonl"), golden.written());
}

fn readBack(dir: std.Io.Dir, a: Allocator, name: []const u8) ![]u8 {
    var file = try dir.openFile(io_mod.getIo(), name, .{});
    defer file.close(io_mod.getIo());
    return io_mod.readFileToEnd(a, &file, 64 << 20);
}

/// The bytes the history request fuzz target reads one input into.
const fuzz_request_bytes = 2048;

fn fuzzHistoryRequest(_: void, smith: *std.testing.Smith) !void {
    var buffer: [fuzz_request_bytes]u8 = undefined;
    const len: usize = @intCast(smith.slice(&buffer));
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const request = (try parseHistoryRequest(a, buffer[0..len])) orelse return;
    // A cursor fx reads writes back, within its bound, to one it reads the same.
    var out: std.Io.Writer.Allocating = .init(a);
    try request.cursor.write(&out.writer);
    try testing.expect(out.written().len <= max_cursor_bytes);
    const again = (try parseHistoryRequest(a, try a.print("{{\"sessionId\":\"s\",\"cursor\":{s}}}", .{out.written()}))) orelse return error.TestUnexpectedResult;
    try testing.expectEqualDeep(request.cursor, again.cursor);
}

test "a history request parses or is refused on fuzzed bytes, and its cursor writes back the same" {
    try std.testing.fuzz({}, fuzzHistoryRequest, .{
        .corpus = &(@import("fuzz_seed").slices(.{
            "",
            "{}",
            "{\"sessionId\":\"s\"}",
            "{\"sessionId\":\"s\",\"cursor\":null}",
            "{\"sessionId\":\"s\",\"cursor\":{\"offset\":0,\"seq\":1,\"part\":4,\"end\":900,\"endSeq\":12}}",
            "{\"sessionId\":\"s\",\"cursor\":{\"offset\":310,\"seq\":6,\"part\":0,\"end\":900,\"endSeq\":12}}",
            "{\"sessionId\":\"s\",\"cursor\":{\"offset\":-1,\"seq\":6,\"part\":0,\"end\":900,\"endSeq\":12}}",
            "{\"sessionId\":\"s\",\"cursor\":{\"offset\":10,\"seq\":6,\"part\":0,\"end\":9,\"endSeq\":12,\"x\":1}}",
        }) ++ @import("fuzz_corpus").acp_history_request.*),
    });
}

test "every saved input of the acp_history_request fuzz target fits the bytes it reads" {
    try @import("fuzz_seed").expectSavedSlicesWithin(@import("fuzz_corpus").acp_history_request, fuzz_request_bytes);
}

/// The reports the active session's host queued for its next prompt, as
/// `child:work:outcome` lines.
fn queuedReports(state: *server.ServerState, a: Allocator) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(a);
    for (state.report_calls.items) |call| try out.writer.print("{s}:{s}:{s}\n", .{ call.child_id, call.work_id, if (call.outcome) |outcome| @tagName(outcome) else "message" });
    try out.writer.print("queued={d}\n", .{state.worker.queuedPromptCount()});
    return out.written();
}

test "a paged load posts the owed reports a whole load posts, and they change no update of its page" {
    if (comptime host_target.is_wasm) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const io = io_mod.getIo();
    try tmp.dir.createDirPath(io, "home/.fx");
    try tmp.dir.createDirPath(io, "workspace");
    const home = try io_mod.dirRealpathAlloc(a, tmp.dir, "home");
    const workspace = try io_mod.dirRealpathAlloc(a, tmp.dir, "workspace");
    var first = try tmp.dir.createFile(io, "first.jsonl", .{ .read = true });
    defer first.close(io);
    var state = try sessions.initAcpSessionTestState(a, workspace, first);
    defer state.deinit();
    state.cfg.auth_mode = .host_managed;
    state.credential_source = .host_managed;
    state.cfg.allow_acp_mcp = false;
    state.cfg.home_override = home;
    state.sessions_v2 = try session_adapter.Store.open(a, home);
    const language = types.ConversationLanguage.default();
    const id = blk: {
        var model = "m".*;
        const s = try Session.create(testing.allocator, &state.sessions_v2.?, workspace, .acp, .{
            .preferences = .{ .model = &model, .effort = .auto, .fast_mode = false },
            .language = language,
            .permission_state = .{},
        });
        defer s.close();
        for (0..12) |index| try s.commitTurn(.{ .assistant = .{ .user = .{ .text = try a.print("prompt {d}", .{index}) }, .assistant = try a.print("reply {d}", .{index}) } }, language);
        // A child's work ended owing its report, and fx stopped before the parent took it.
        try s.appendChildLines(&.{
            .{ .spawned = .{ .child = "child-1", .work_id = "work-1" } },
            .{ .finished = .{ .child = "child-1", .work_id = "work-1", .outcome = .ok, .data = "{\"report\":true}" } },
        });
        for (12..16) |index| try s.commitTurn(.{ .assistant = .{ .user = .{ .text = try a.print("prompt {d}", .{index}) }, .assistant = try a.print("reply {d}", .{index}) } }, language);
        break :blk try a.dupe(u8, s.id());
    };
    const Load = struct {
        msg: *jsonrpc.Message,
        fn call(self: *@This(), s: *server.ServerState, arena: Allocator) !void {
            try sessions.handleLoadSession(s, arena, self.msg);
        }
    };

    var whole_msg = jsonrpc.Message{
        .id = .{ .integer = 2 },
        .method = "session/load",
        .params_raw = try a.print("{{\"sessionId\":\"{s}\",\"cwd\":\"{s}\",\"mcpServers\":[]}}", .{ id, workspace }),
    };
    var whole_load: Load = .{ .msg = &whole_msg };
    const whole_bytes = try capture(&state, a, tmp.dir, "whole.jsonl", &whole_load);
    const whole_reports = try queuedReports(&state, a);
    try testing.expect(std.mem.find(u8, whole_reports, "child-1:work-1:completed\n") != null);
    const whole = try capturedUpdates(a, whole_bytes, &.{ "session_info_update", "available_commands_update" });
    server.stopSubagentsForSwitch(&state);
    try server.releaseActiveSession(&state);

    var paged_msg = jsonrpc.Message{
        .id = .{ .integer = 3 },
        .method = "session/load",
        .params_raw = try a.print("{{\"sessionId\":\"{s}\",\"cwd\":\"{s}\",\"mcpServers\":[],\"_meta\":{{\"fx\":{{\"historyPages\":true}}}}}}", .{ id, workspace }),
    };
    var paged_load: Load = .{ .msg = &paged_msg };
    const paged_bytes = try capture(&state, a, tmp.dir, "paged.jsonl", &paged_load);
    try testing.expectEqualStrings(whole_reports, try queuedReports(&state, a));
    const sent = try capturedUpdates(a, paged_bytes, &.{ "session_info_update", "available_commands_update" });
    // With no read row in it, the page is the whole load's newest updates as they are.
    try testing.expect(sent.len > 0 and sent.len <= whole.len);
    const want = try normalized(a, whole[whole.len - sent.len ..]);
    const got = try normalized(a, sent);
    for (want, got) |w, g| try testing.expectEqualStrings(w, g);
    server.stopSubagentsForSwitch(&state);
}

test "a paged load of a chat an older fx snapshotted reads its whole log twice the first time and not at all after (D114, D115)" {
    if (comptime host_target.is_wasm) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const io = io_mod.getIo();
    try tmp.dir.createDirPath(io, "home/.fx");
    try tmp.dir.createDirPath(io, "workspace");
    const home = try io_mod.dirRealpathAlloc(a, tmp.dir, "home");
    const workspace = try io_mod.dirRealpathAlloc(a, tmp.dir, "workspace");
    var first = try tmp.dir.createFile(io, "first.jsonl", .{ .read = true });
    defer first.close(io);
    var state = try sessions.initAcpSessionTestState(a, workspace, first);
    defer state.deinit();
    state.cfg.auth_mode = .host_managed;
    state.credential_source = .host_managed;
    state.cfg.allow_acp_mcp = false;
    state.cfg.home_override = home;
    state.sessions_v2 = try session_adapter.Store.open(a, home);
    const language = types.ConversationLanguage.default();
    var reply: [400]u8 = @splat('r');
    const id = blk: {
        var model = "m".*;
        const s = try Session.create(testing.allocator, &state.sessions_v2.?, workspace, .acp, .{
            .preferences = .{ .model = &model, .effort = .auto, .fast_mode = false },
            .language = language,
            .permission_state = .{},
        });
        defer s.close();
        // Long enough for snapshots, with a child's report still owed.
        for (0..200) |index| try s.commitTurn(.{ .assistant = .{ .user = .{ .text = try a.print("prompt {d}", .{index}) }, .assistant = &reply } }, language);
        try s.appendChildLines(&.{
            .{ .spawned = .{ .child = "child-1", .work_id = "work-1" } },
            .{ .finished = .{ .child = "child-1", .work_id = "work-1", .outcome = .ok, .data = "{\"report\":true}" } },
        });
        // A compaction, as every long chat has: the model's context reads
        // back only to it.
        try s.commitCompaction(.{ .summary = @constCast("summary"), .removed_turn_count = 200, .compaction_count = 1 }, false, null);
        for (200..240) |index| try s.commitTurn(.{ .assistant = .{ .user = .{ .text = try a.print("prompt {d}", .{index}) }, .assistant = &reply } }, language);
        break :blk try a.dupe(u8, s.id());
    };
    // Its snapshots as an fx from before the continued count and the open
    // inputs wrote them.
    const path = try a.print("home/.fx/sessions/v2/{s}/log.jsonl", .{id});
    {
        const bytes = try tmp.dir.readFileAlloc(io, path, testing.allocator, .limited(1 << 24));
        defer testing.allocator.free(bytes);
        try testing.expect(std.mem.find(u8, bytes, "\"kind\":\"snapshot\"") != null);
        const older = try session_adapter.testLogWithOlderSnapshots(testing.allocator, bytes);
        defer testing.allocator.free(older);
        try tmp.dir.writeFile(io, .{ .sub_path = path, .data = older });
    }
    const Load = struct {
        msg: *jsonrpc.Message,
        fn call(self: *@This(), s: *server.ServerState, arena: Allocator) !void {
            try sessions.handleLoadSession(s, arena, self.msg);
        }
    };
    var reads: [3]u64 = undefined;
    for (&reads, 0..) |*count, index| {
        var msg = jsonrpc.Message{
            .id = .{ .integer = @intCast(index + 2) },
            .method = "session/load",
            .params_raw = try a.print("{{\"sessionId\":\"{s}\",\"cwd\":\"{s}\",\"mcpServers\":[],\"_meta\":{{\"fx\":{{\"historyPages\":true}}}}}}", .{ id, workspace }),
        };
        var load: Load = .{ .msg = &msg };
        const before = session_adapter.testWholeLogReads(id);
        _ = try capture(&state, a, tmp.dir, try a.print("paged-{d}.jsonl", .{index}), &load);
        count.* = session_adapter.testWholeLogReads(id) - before;
        try testing.expect(std.mem.find(u8, try queuedReports(&state, a), "child-1:work-1:completed\n") != null);
        server.stopSubagentsForSwitch(&state);
        try server.releaseActiveSession(&state);
    }
    // The first counts the continued turns and the open inputs in one read
    // and writes them back, and its owed reports read from line 1 and keep
    // where the owed one's work began; later ones read none of it again.
    try testing.expectEqualSlices(u64, &.{ 2, 0, 0 }, &reads);
}

test "paged and whole session/load replay the same compaction_update sequence only when session.compaction is advertised" {
    if (comptime host_target.is_wasm) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const io = io_mod.getIo();
    try tmp.dir.createDirPath(io, "home/.fx");
    try tmp.dir.createDirPath(io, "workspace");
    const home = try io_mod.dirRealpathAlloc(a, tmp.dir, "home");
    const workspace = try io_mod.dirRealpathAlloc(a, tmp.dir, "workspace");
    var first = try tmp.dir.createFile(io, "first.jsonl", .{ .read = true });
    defer first.close(io);
    var state = try sessions.initAcpSessionTestState(a, workspace, first);
    defer state.deinit();
    state.cfg.auth_mode = .host_managed;
    state.credential_source = .host_managed;
    state.cfg.allow_acp_mcp = false;
    state.cfg.home_override = home;
    state.sessions_v2 = try session_adapter.Store.open(a, home);
    const language = types.ConversationLanguage.default();
    const id = blk: {
        var model = "m".*;
        const s = try Session.create(testing.allocator, &state.sessions_v2.?, workspace, .acp, .{
            .preferences = .{ .model = &model, .effort = .auto, .fast_mode = false },
            .language = language,
            .permission_state = .{},
        });
        defer s.close();
        try s.commitTurn(.{ .assistant = .{ .user = .{ .text = @constCast("p1") }, .assistant = @constCast("r1") } }, language);
        try s.commitCompaction(.{ .summary = @constCast("hidden summary 1"), .removed_turn_count = 1, .compaction_count = 1 }, false, null);
        try s.commitTurn(.{ .assistant = .{ .user = .{ .text = @constCast("p2") }, .assistant = @constCast("r2") } }, language);
        try s.commitCompaction(.{ .summary = @constCast("hidden summary 2"), .removed_turn_count = 2, .compaction_count = 2 }, false, null);
        try s.commitTurn(.{ .assistant = .{ .user = .{ .text = @constCast("p3") }, .assistant = @constCast("r3") } }, language);
        break :blk try a.dupe(u8, s.id());
    };
    const Load = struct {
        msg: *jsonrpc.Message,
        fn call(self: *@This(), s: *server.ServerState, arena: Allocator) !void {
            try sessions.handleLoadSession(s, arena, self.msg);
        }
    };

    for ([_]bool{ true, false }) |lists_compaction| {
        state.client_compaction = lists_compaction;
        var whole_msg = jsonrpc.Message{
            .id = .{ .integer = 2 },
            .method = "session/load",
            .params_raw = try a.print("{{\"sessionId\":\"{s}\",\"cwd\":\"{s}\",\"mcpServers\":[]}}", .{ id, workspace }),
        };
        var whole_load: Load = .{ .msg = &whole_msg };
        const whole_bytes = try capture(&state, a, tmp.dir, try a.print("whole-{}.jsonl", .{lists_compaction}), &whole_load);
        const whole = try capturedUpdates(a, whole_bytes, &.{ "session_info_update", "available_commands_update" });
        try testing.expect(std.mem.find(u8, whole_bytes, "hidden summary") == null);
        if (lists_compaction) {
            try testing.expect(std.mem.find(u8, whole_bytes, "\"compactionId\":\"compaction-1\",\"status\":\"completed\"") != null);
            try testing.expect(std.mem.find(u8, whole_bytes, "\"compactionId\":\"compaction-2\",\"status\":\"completed\"") != null);
        } else {
            try testing.expect(std.mem.find(u8, whole_bytes, "\"compaction_update\"") == null);
        }
        server.stopSubagentsForSwitch(&state);
        try server.releaseActiveSession(&state);

        // The default page fits this entire session.
        var paged_msg = jsonrpc.Message{
            .id = .{ .integer = 3 },
            .method = "session/load",
            .params_raw = try a.print("{{\"sessionId\":\"{s}\",\"cwd\":\"{s}\",\"mcpServers\":[],\"_meta\":{{\"fx\":{{\"historyPages\":true}}}}}}", .{ id, workspace }),
        };
        var paged_load: Load = .{ .msg = &paged_msg };
        const paged_bytes = try capture(&state, a, tmp.dir, try a.print("paged-{}.jsonl", .{lists_compaction}), &paged_load);
        const paged = try capturedUpdates(a, paged_bytes, &.{ "session_info_update", "available_commands_update" });
        const want = try normalized(a, whole);
        const got = try normalized(a, paged);
        try testing.expectEqual(want.len, got.len);
        for (want, got) |w, g| try testing.expectEqualStrings(w, g);

        // Walk every page with limit = 2 so the two compactions span multiple
        // pages and `visitHistoryRange` starts after the first compaction.
        const page_ctx: Context = .{
            .state = &state,
            .session_id = state.active_session.?.session_id,
            .sink = state.active_session.?.sink,
            .limit = 2,
        };
        const end = (try page_ctx.sink.historyEnd()).at;
        var pages: std.ArrayList([]const []const u8) = .empty;
        var current = try buildPage(page_ctx, a, .{ .newest = end });
        try testing.expect(!current.damaged);
        try pages.append(a, current.updates);
        while (current.above) |cursor| {
            current = try olderPage(page_ctx, a, cursor);
            try testing.expect(!current.damaged);
            try pages.append(a, current.updates);
        }
        try testing.expect(pages.items.len >= 3);
        var joined: std.ArrayList([]const u8) = .empty;
        var idx = pages.items.len;
        while (idx > 0) {
            idx -= 1;
            try joined.appendSlice(a, pages.items[idx]);
        }
        const multi_got = try normalizedText(a, joined.items);
        try testing.expectEqual(want.len, multi_got.len);
        for (want, multi_got) |w, g| try testing.expectEqualStrings(w, g);
        server.stopSubagentsForSwitch(&state);
        try server.releaseActiveSession(&state);
    }
}
