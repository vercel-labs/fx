//! A saved session's history a page at a time, for a client that asks for
//! it with `_meta.fx.historyPages`: `session/load` sends the newest page,
//! which holds the bottom screen, and `_fx/session/history` sends each older
//! one. A page holds whole turns, newest first back to a budget of update
//! bytes, except a turn that alone passes the budget: its final reply is cut
//! at a paragraph start near the budget, or else at the budget on a character
//! boundary, and the cursor's `part` says where. So a page stays near the
//! budget whatever the size of the chat or of one reply.
//! `tests/tla/session/HistoryLoad.tla` models it (BottomBounded, LoadBounded,
//! TranscriptExact).

const std = @import("std");
const Allocator = std.mem.Allocator;
const debug_trace = @import("../core/shared/debug_trace.zig");
const types = @import("../core/shared/types.zig");
const session_adapter = @import("../core/session/session_adapter.zig");
const runtime_tool_presentation = @import("../core/agent/runtime/tool_presentation.zig");
const server = @import("server.zig");
const sessions = @import("sessions.zig");

const LogCursor = std.meta.Elem(@FieldType(session_adapter.Session.HistoryPage, "turns"));

/// Update bytes in the newest page, which holds the bottom screen.
pub const newest_budget: usize = 64 << 10;
/// Update bytes in each older page.
pub const older_budget: usize = 256 << 10;

/// Where a page ends: before the turn whose first line is at `offset`, or,
/// when `part` is above 0, inside that turn, before byte `part` of its final
/// reply.
pub const Cursor = struct {
    offset: u64,
    seq: u64,
    part: u64 = 0,
};

/// While a page is built, the updates the history senders write, as
/// `session/update` params, instead of the client (`ServerState.history_capture`).
/// Only the thread that builds the page sets it.
pub const Capture = struct {
    arena: Allocator,
    updates: std.ArrayList([]const u8) = .empty,

    pub fn add(self: *Capture, params: []const u8) Allocator.Error!void {
        try self.updates.append(self.arena, try self.arena.dupe(u8, params));
    }
};

/// A page, ready to send.
pub const Page = struct {
    /// `session/update` params, oldest first.
    updates: []const []const u8,
    /// Where the next older page ends, or null at the log's start or at a
    /// damaged line.
    next: ?Cursor,
    /// A damaged line stopped the read: older history can't be read.
    damaged: bool,
    /// The read rows whose titles the client gets after the restore: those at or
    /// after `title_from`, and before `title_until` when it is set. A cut turn's
    /// head goes with the older page that sends its reply's start, so its rows are
    /// left out here.
    title_from: u64 = 0,
    title_until: ?u64 = null,
    /// Its last update continues the message the client shows right below.
    continues: bool,
};

/// One encoded turn of a page.
const Turn = struct {
    /// Every update of the turn, as a whole load sends it.
    whole: []const []const u8,
    /// For a turn that ends with a reply a cut can shorten: the updates
    /// before the reply, and the reply. Kept for a turn past the budget, and for
    /// the turn a cursor's `part` cuts.
    head: []const []const u8 = &.{},
    reply: ?[]const u8 = null,
};

/// Builds the page that ends at `end`, or at the log's end when it is null,
/// in `arena`. `error.InvalidCursor` when `end` isn't where a page of this
/// session ends.
pub fn build(
    state: *server.ServerState,
    arena: Allocator,
    session_id: []const u8,
    end: ?Cursor,
    budget: usize,
) !Page {
    const v2 = state.active_session.?.v2.?;
    // The newest turn of the page: the one the cursor ends inside, or the
    // one before it. `turnAfter` also checks the cursor names a turn start.
    const before: ?LogCursor = if (end) |c| blk: {
        const at: LogCursor = .{ .offset = c.offset, .seq = c.seq };
        const after = try v2.turnAfter(arena, at);
        break :blk if (c.part > 0) after else at;
    } else null;
    const found = try v2.historyPage(arena, before, budget);
    const continues = if (end) |c| c.part > 0 else false;
    if (found.turns.len == 0) return .{ .updates = &.{}, .next = null, .damaged = found.damaged, .continues = false, .title_until = 0 };

    var capture: Capture = .{ .arena = arena };
    var sources: runtime_tool_presentation.ReplayedSavedOutputSources = .{};
    // A cut turn is the page's newest: `before` is the turn after it.
    const cut_turn: ?usize = if (end) |c| (if (c.part > 0) found.turns.len - 1 else null) else null;
    var collector: Collector = .{ .state = state, .arena = arena, .session_id = session_id, .sources = &sources, .capture = &capture, .budget = budget, .cut_turn = cut_turn };
    state.history_capture = &capture;
    defer state.history_capture = null;
    try v2.visitHistoryRange(arena, found.turns[0], if (before) |c| c.offset else null, &collector);
    const turns = collector.turns.items;

    if (turns.len != found.turns.len) {
        // Each turn start the scan found is one turn of the replay; when they
        // don't pair up, the page goes whole, with no cut, so a cursor's `part` can't be honored.
        debug_trace.logf("acp", "event=history_page_unpaired starts={d} turns={d}", .{ found.turns.len, turns.len });
        if (end) |c| if (c.part > 0) return error.InvalidCursor;
        var all: std.ArrayList([]const u8) = .empty;
        for (turns) |turn| try all.appendSlice(arena, turn.whole);
        const next: ?Cursor = if (found.older) .{ .offset = found.turns[0].offset, .seq = found.turns[0].seq } else null;
        return .{ .updates = all.items, .next = next, .damaged = found.damaged, .continues = continues, .title_from = found.turns[0].offset };
    }

    // The newest turn may be cut short by the cursor's `part`: only inside its reply, and
    // only a turn whose reply was kept apart can be cut.
    const newest = turns[turns.len - 1];
    const limit: ?usize = if (end) |c| (if (c.part > 0) @intCast(c.part) else null) else null;
    if (limit) |part| {
        const reply = newest.reply orelse return error.InvalidCursor;
        if (part > reply.len) return error.InvalidCursor;
    }
    var sizes = try arena.alloc(usize, turns.len);
    for (turns, sizes) |turn, *size| size.* = bytesOf(turn.whole);
    if (limit) |part| sizes[turns.len - 1] = bytesOf(newest.head) + part;

    const count = fitting(sizes, budget);
    var out: std.ArrayList([]const u8) = .empty;
    const first = turns.len - count;
    for (turns[first .. turns.len - 1]) |turn| try out.appendSlice(arena, turn.whole);
    var next: ?Cursor = if (first > 0 or found.older) .{ .offset = found.turns[first].offset, .seq = found.turns[first].seq } else null;

    const newest_start = found.turns[turns.len - 1];
    var title_until: ?u64 = null;
    if (newest.reply) |reply| {
        const reply_end = limit orelse reply.len;
        const cut = if (sizes[turns.len - 1] > budget) paragraphCut(reply, reply_end, budget) else 0;
        if (cut > 0) {
            // Only the end of the reply fits: the rest of the turn goes in
            // the next page.
            try out.appendSlice(arena, try collector.chunk(reply[cut..reply_end]));
            next = .{ .offset = newest_start.offset, .seq = newest_start.seq, .part = cut };
            title_until = newest_start.offset;
        } else if (limit != null) {
            try out.appendSlice(arena, newest.head);
            try out.appendSlice(arena, try collector.chunk(reply[0..reply_end]));
        } else try out.appendSlice(arena, newest.whole);
    } else try out.appendSlice(arena, newest.whole);
    return .{
        .updates = out.items,
        .next = next,
        .damaged = found.damaged,
        .continues = continues,
        .title_from = found.turns[first].offset,
        .title_until = title_until,
    };
}

/// Encodes each turn of a page as it is replayed.
const Collector = struct {
    state: *server.ServerState,
    arena: Allocator,
    session_id: []const u8,
    sources: *runtime_tool_presentation.ReplayedSavedOutputSources,
    capture: *Capture,
    budget: usize,
    /// Index in `turns` of the turn a cursor's `part` cuts, if any.
    cut_turn: ?usize = null,
    turns: std.ArrayList(Turn) = .empty,

    pub fn append(self: *Collector, turn: types.HistoryTurn) !void {
        // A compaction's summary sends nothing, so it is no turn of a page.
        if (turn == .compacted_summary) return;
        try sessions.sendHistoryTurnAsUpdates(self.state, self.arena, self.session_id, self.sources, turn);
        const whole = try self.take();
        var entry: Turn = .{ .whole = whole };
        const index = self.turns.items.len;
        const cut = self.cut_turn == index;
        if (turn == .assistant and (bytesOf(whole) > self.budget or cut)) {
            const assistant = turn.assistant;
            try sessions.sendUserHistoryTurn(self.state, self.arena, self.session_id, assistant.user);
            try sessions.sendExecutionHistory(self.state, self.arena, self.session_id, self.sources, assistant.execution);
            entry.head = try self.take();
            entry.reply = try self.arena.dupe(u8, assistant.assistant);
        }
        try self.turns.append(self.arena, entry);
    }

    /// One agent message with `text`, as a reply's part.
    fn chunk(self: *Collector, text: []const u8) ![]const []const u8 {
        self.state.history_capture = self.capture;
        defer self.state.history_capture = null;
        try sessions.sendAgentHistoryChunk(self.state, self.arena, self.session_id, text);
        return self.take();
    }

    /// The updates captured since the last take.
    fn take(self: *Collector) ![]const []const u8 {
        const updates = try self.arena.dupe([]const u8, self.capture.updates.items);
        self.capture.updates.clearRetainingCapacity();
        return updates;
    }
};

fn bytesOf(updates: []const []const u8) usize {
    var total: usize = 0;
    for (updates) |update| total += update.len;
    return total;
}

/// How many of a page's turns, newest first, fit `budget` together: always
/// at least one, so a turn past the budget still goes in a page of its own.
pub fn fitting(sizes: []const usize, budget: usize) usize {
    var used: usize = 0;
    var count: usize = 0;
    var index = sizes.len;
    while (index > 0) {
        index -= 1;
        if (count > 0 and used + sizes[index] > budget) break;
        used += sizes[index];
        count += 1;
    }
    return count;
}

/// Where to cut `text[0..end]` so at most `budget` bytes follow the cut: the
/// first paragraph start at or past `end - budget`, else the first character
/// start at or past it, so a long paragraph is cut inside it and the tail
/// still fits. 0, no cut, when `end` fits.
pub fn paragraphCut(text: []const u8, end: usize, budget: usize) usize {
    if (end <= budget) return 0;
    const lowest = end - budget;
    var from: usize = 0;
    while (std.mem.findPos(u8, text[0..end], from, "\n\n")) |at| {
        const start = at + 2;
        if (start >= end) break;
        if (start >= lowest) return start;
        from = at + 1;
    }
    return characterAtOrAfter(text, lowest, end);
}

/// The first byte at or after `at` that starts a UTF-8 character, or 0 (no
/// cut) when no such byte is before `end`.
fn characterAtOrAfter(text: []const u8, at: usize, end: usize) usize {
    var index = at;
    while (index < end and text[index] & 0xC0 == 0x80) index += 1;
    return if (index < end) index else 0;
}

test "fitting takes the newest turns that fit, and at least one" {
    try std.testing.expectEqual(@as(usize, 2), fitting(&.{ 50, 40, 30 }, 80));
    try std.testing.expectEqual(@as(usize, 3), fitting(&.{ 10, 20, 30 }, 60));
    try std.testing.expectEqual(@as(usize, 1), fitting(&.{ 10, 500 }, 100));
    try std.testing.expectEqual(@as(usize, 0), fitting(&.{}, 100));
}

test "paragraphCut leaves about the budget after the cut, at a paragraph start" {
    const text = "aaaa\n\nbbbb\n\ncccc\n\ndddd";
    // Everything fits: no cut.
    try std.testing.expectEqual(@as(usize, 0), paragraphCut(text, text.len, 100));
    // The first paragraph start at or past end - 10 is the one before "cccc".
    try std.testing.expectEqual(@as(usize, 12), paragraphCut(text, text.len, 10));
    try std.testing.expectEqualStrings("cccc\n\ndddd", text[paragraphCut(text, text.len, 10)..]);
    // Inside a long paragraph: no start at or past the budget, so the cut is
    // in the paragraph, at the budget, and the tail fits it.
    const long = "aa\n\nbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb";
    try std.testing.expectEqual(long.len - 5, paragraphCut(long, long.len, 5));
    try std.testing.expectEqualStrings("bbbbb", long[long.len - 5 ..]);
    // No paragraph start at all: the cut is at the budget too.
    const one_paragraph: [64]u8 = @splat('x');
    try std.testing.expectEqual(@as(usize, 56), paragraphCut(&one_paragraph, 64, 8));
    // A cut never splits a UTF-8 character: each "é" is two bytes, and the budget
    // point (13) is inside one, so the cut moves to the next character start.
    const accents = "\u{e9}\u{e9}\u{e9}\u{e9}\u{e9}\u{e9}\u{e9}\u{e9}\u{e9}\u{e9}";
    const cut = paragraphCut(accents, accents.len, 7);
    try std.testing.expectEqual(@as(usize, 14), cut);
    try std.testing.expect(std.unicode.utf8ValidateSlice(accents[cut..]));
    try std.testing.expect(accents.len - cut <= 7);
    // A cut inside an earlier part, as a cursor's `part` makes.
    try std.testing.expectEqual(@as(usize, 6), paragraphCut(text, 12, 6));
}

/// A message as a client shows it: its kind and its text.
const Shown = struct { kind: []const u8, text: []const u8 };

/// The messages a client shows for `updates`, with the chunks of one message
/// joined, so neither the random message ids nor a reply cut across two pages
/// count.
fn shownMessages(arena: Allocator, updates: []const []const u8) ![]const Shown {
    var shown: std.ArrayList(Shown) = .empty;
    for (updates) |params| {
        const value = try std.json.parseFromSliceLeaky(std.json.Value, arena, params, .{});
        const update = (value.object.get("update") orelse return error.TestUnexpectedUpdate).object;
        const kind = (update.get("sessionUpdate") orelse return error.TestUnexpectedUpdate).string;
        const text = if (update.get("content")) |content| (content.object.get("text") orelse return error.TestUnexpectedUpdate).string else "";
        if (shown.items.len > 0 and std.mem.eql(u8, shown.items[shown.items.len - 1].kind, kind)) {
            const last = &shown.items[shown.items.len - 1];
            last.text = try std.mem.concat(arena, u8, &.{ last.text, text });
        } else try shown.append(arena, .{ .kind = kind, .text = text });
    }
    return shown.items;
}

fn expectShown(want: []const Shown, got: []const Shown) !void {
    try std.testing.expectEqual(want.len, got.len);
    for (want, got) |w, g| {
        try std.testing.expectEqualStrings(w.kind, g.kind);
        try std.testing.expectEqualStrings(w.text, g.text);
    }
}

test "paging to the top at small budgets shows what a whole load shows, each turn once, and the bottom page stops at the compaction" {
    const io_mod = @import("../core/shared/io.zig");
    const session_runtime = @import("../core/session/session.zig");
    const alloc = std.testing.allocator;
    const io = io_mod.getIo();
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    var store = try session_adapter.Store.open(alloc, home);
    defer store.deinit(alloc);
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var model = "m".*;
    const v2 = try session_adapter.Session.create(alloc, &store, "/w", .acp, .{
        .preferences = .{ .model = &model, .effort = .auto, .fast_mode = false },
        .language = types.ConversationLanguage.default(),
        .permission_state = .{},
    });
    defer v2.close();
    // Twelve turns of different sizes, whose text is much larger than their log
    // and update framing. A compaction after the eighth summarizes five and keeps three.
    const turn_count = 12;
    const filler: [2048]u8 = @splat('x');
    for (1..turn_count + 1) |n| {
        const user = try arena.print("question {d} {s}", .{ n, filler[0 .. 100 + 37 * n] });
        const reply = try arena.print("answer {d} {s}", .{ n, filler[0 .. 700 + 251 * (n % 4)] });
        try v2.commitTurn(.{ .assistant = .{ .user = .{ .text = user }, .assistant = reply } }, types.ConversationLanguage.default());
        if (n == 8) {
            var summary = "turns one to five".*;
            try v2.commitCompaction(.{ .summary = &summary, .removed_turn_count = 5, .compaction_count = 1 }, false, .{ .turns = 5 });
        }
    }

    var updates_file = try tmp.dir.createFile(io, "updates.jsonl", .{ .read = true });
    defer updates_file.close(io);
    var state = server.ServerState{ .alloc = alloc, .cfg = undefined, .writer = .{ .stdout = updates_file } };
    state.cfg.minimal_kernel = false;
    state.active_session = .{
        .session_id = try arena.dupe(u8, v2.id()),
        .v2 = v2,
        .model = try arena.dupe(u8, "m"),
        .mode = "default",
        .workspace_root = "/w",
        .api_key = &.{},
        .agent_step_limit = 1,
        .max_tool_result_bytes = 1024,
        .fast_mode = false,
        .effort = .auto,
        .first_call_tool_choice = .auto,
        .permission_mode = .ask,
        .permission_rules = .{},
        .session_rt = session_runtime.SessionRuntime.init(10),
        .cancel_flag = std.atomic.Value(bool).init(false),
        .pending_prompt_id = null,
    };
    const session_id = state.active_session.?.session_id;

    // What a whole load shows, and each turn's update bytes there, by which a page fits turns.
    const Whole = struct {
        state: *server.ServerState,
        arena: Allocator,
        session_id: []const u8,
        sources: *runtime_tool_presentation.ReplayedSavedOutputSources,
        capture: *Capture,
        largest: usize = 0,
        total: usize = 0,

        pub fn append(self: *@This(), turn: types.HistoryTurn) !void {
            const before = bytesOf(self.capture.updates.items);
            try sessions.sendHistoryTurnAsUpdates(self.state, self.arena, self.session_id, self.sources, turn);
            const size = bytesOf(self.capture.updates.items) - before;
            self.largest = @max(self.largest, size);
            self.total += size;
        }
    };
    var sources: runtime_tool_presentation.ReplayedSavedOutputSources = .{};
    var whole_capture: Capture = .{ .arena = arena };
    var whole: Whole = .{ .state = &state, .arena = arena, .session_id = session_id, .sources = &sources, .capture = &whole_capture };
    state.history_capture = &whole_capture;
    try v2.visitHistory(arena, &whole);
    state.history_capture = null;
    const want = try shownMessages(arena, whole_capture.updates.items);
    try std.testing.expectEqual(@as(usize, 2 * turn_count), want.len);

    // The bottom page holds the four turns after the compaction, whatever the budget.
    const bottom = try build(&state, arena, session_id, null, std.math.maxInt(usize));
    try std.testing.expect(bottom.next != null);
    try expectShown(want[want.len - 8 ..], try shownMessages(arena, bottom.updates));

    // Budgets from the largest turn's size, so no reply is cut, to the whole
    // session's: the page edges fall at every turn, on both sides of the compaction.
    var page_arena_state = std.heap.ArenaAllocator.init(alloc);
    defer page_arena_state.deinit();
    // Pages whose turns, by update bytes, are fewer than their scan found, so
    // the next page must end right after them, not after the scan's oldest turn.
    var narrower_pages: usize = 0;
    var budget = whole.largest;
    while (budget <= whole.total) : (budget += 97) {
        _ = page_arena_state.reset(.retain_capacity);
        const page_arena = page_arena_state.allocator();
        var newest_first: std.ArrayList([]const []const u8) = .empty;
        var end: ?Cursor = null;
        while (true) {
            const page = try build(&state, page_arena, session_id, end, budget);
            try newest_first.append(page_arena, page.updates);
            const next = page.next orelse break;
            if (newest_first.items.len > 2 * turn_count) return error.TestPagingMadeNoProgress;
            const scan_end: ?LogCursor = if (end) |c| .{ .offset = c.offset, .seq = c.seq } else null;
            const found = try v2.historyPage(page_arena, scan_end, budget);
            if (next.offset != found.turns[0].offset) narrower_pages += 1;
            end = next;
        }
        // At the smallest budget the chat crosses at least two older pages.
        if (budget == whole.largest) try std.testing.expect(newest_first.items.len >= 3);
        var paged: std.ArrayList([]const u8) = .empty;
        var index = newest_first.items.len;
        while (index > 0) {
            index -= 1;
            try paged.appendSlice(page_arena, newest_first.items[index]);
        }
        try expectShown(want, try shownMessages(page_arena, paged.items));
    }
    try std.testing.expect(narrower_pages > 0);
}
