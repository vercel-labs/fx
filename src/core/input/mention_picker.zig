//! The agent rows of the composer's `@` list and how they sit beside its file
//! rows: the filter Tab cycles, the order of rows across kinds, and how the
//! highlight moves between the two kinds. Pure: no I/O and no allocation.
//! The file rows keep their own state (`file_completion_state`).

const std = @import("std");
const agent_mentions = @import("../agent_mentions/agent_mentions.zig");

/// Which kinds the open `@` list shows. Tab cycles it; the next `@` starts
/// at `all` again.
pub const Filter = enum {
    all,
    agents,
    files,

    pub fn next(self: Filter) Filter {
        return switch (self) {
            .all => .agents,
            .agents => .files,
            .files => .all,
        };
    }

    pub fn prev(self: Filter) Filter {
        return switch (self) {
            .all => .files,
            .agents => .all,
            .files => .agents,
        };
    }

    pub fn label(self: Filter) []const u8 {
        return switch (self) {
            .all => "All",
            .agents => "Agents",
            .files => "Files",
        };
    }

    pub fn showsAgents(self: Filter) bool {
        return self != .files;
    }

    pub fn showsFiles(self: Filter) bool {
        return self != .agents;
    }
};

/// The most agent rows the `all` list shows beside its files, so files keep
/// most of the list.
pub const max_agent_rows_beside_files: usize = 3;
/// The longest agent id a highlight keeps.
pub const max_agent_id_bytes: usize = 128;

/// One agent the list can mention: an existing subagent related to the agent
/// on screen. Every slice is borrowed from the agent's owner for one frame.
pub const AgentRow = struct {
    child_id: []const u8,
    /// The text after `@` that picking the row inserts.
    mention: []const u8,
    relation: agent_mentions.Relation,
    /// The agent list's word for what it is doing, such as `working`.
    state: []const u8,
    /// What it is for, model-written; make it terminal-safe before drawing.
    purpose: []const u8 = "",
};

/// The highlighted agent row, kept by the agent's id and relation, never its
/// row number or name, so a list that changes under it never moves the
/// highlight to another agent.
pub const AgentKey = struct {
    id: [max_agent_id_bytes]u8 = undefined,
    id_len: usize = 0,
    relation: agent_mentions.Relation = .child,

    pub fn of(row: AgentRow) ?AgentKey {
        if (row.child_id.len == 0 or row.child_id.len > max_agent_id_bytes) return null;
        var key: AgentKey = .{ .id_len = row.child_id.len, .relation = row.relation };
        @memcpy(key.id[0..row.child_id.len], row.child_id);
        return key;
    }

    pub fn matches(self: *const AgentKey, row: AgentRow) bool {
        return self.relation == row.relation and std.mem.eql(u8, self.id[0..self.id_len], row.child_id);
    }
};

/// Where the highlight is: on the list's first row, which is an agent row
/// when agents list above the files; on the file rows, whose own state says
/// which one; or on one agent's row.
pub const Highlight = union(enum) {
    top,
    files,
    agent: AgentKey,
};

/// The agent rows the list shows, by index into the roster, split by where
/// they list: above the files or below them.
pub const Order = struct {
    before: []const usize,
    after: []const usize,

    pub fn count(self: Order) usize {
        return self.before.len + self.after.len;
    }

    /// The roster index at place `place` across both parts.
    pub fn at(self: Order, place: usize) usize {
        return if (place < self.before.len) self.before[place] else self.after[place - self.before.len];
    }

    /// The place of the row `key` names, or null when it is not shown.
    pub fn placeOf(self: Order, rows: []const AgentRow, key: *const AgentKey) ?usize {
        for (0..self.count()) |place| if (key.matches(rows[self.at(place)])) return place;
        return null;
    }
};

/// Orders the agent rows that match `query` for `filter`: none for `files`;
/// for `all`, rows matching at least as well as `best_file_class` above the
/// files and the rest below, at most `max_agent_rows_beside_files` in all;
/// for `agents`, every match. Better matches first, roster order otherwise.
/// Writes indexes into `storage`, which must hold `rows.len`.
pub fn order(
    rows: []const AgentRow,
    query: []const u8,
    filter: Filter,
    best_file_class: agent_mentions.MatchClass,
    storage: []usize,
) Order {
    std.debug.assert(storage.len >= rows.len);
    if (!filter.showsAgents()) return .{ .before = &.{}, .after = &.{} };
    var before_len: usize = 0;
    const classes = [_]agent_mentions.MatchClass{ .exact, .prefix, .other };
    for (classes) |class| {
        if (filter == .all and !agent_mentions.agentListsBeforeFiles(class, best_file_class)) continue;
        for (rows, 0..) |row, index| {
            if (agent_mentions.matchClass(row.mention, query) != class) continue;
            storage[before_len] = index;
            before_len += 1;
        }
    }
    var after_len: usize = 0;
    if (filter == .all) {
        for (classes) |class| {
            if (agent_mentions.agentListsBeforeFiles(class, best_file_class)) continue;
            for (rows, 0..) |row, index| {
                if (agent_mentions.matchClass(row.mention, query) != class) continue;
                storage[before_len + after_len] = index;
                after_len += 1;
            }
        }
        const shown = @min(before_len + after_len, max_agent_rows_beside_files);
        const kept_before = @min(before_len, shown);
        // Rows below the files fill what the rows above leave, so the part
        // above keeps its best matches.
        const kept_after = shown - kept_before;
        return .{ .before = storage[0..kept_before], .after = storage[before_len .. before_len + kept_after] };
    }
    return .{ .before = storage[0..before_len], .after = &.{} };
}

/// Where a highlight move of one row goes across the list's parts: agent
/// rows above, file rows, agent rows below, wrapping at the ends.
pub const Move = union(enum) {
    /// To the agent row at this place across both agent parts.
    agent: usize,
    /// Within the file rows, which move themselves.
    within_files,
    /// To the first file row.
    first_file,
    /// To the last file row.
    last_file,
};

/// The place a move of `delta` (+1 down, -1 up) leads from `from`, an agent
/// place or null for a file row at `file_index` of `file_count`.
pub fn step(listed: Order, file_count: usize, from: ?usize, file_index: usize, delta: i32) Move {
    const before = listed.before.len;
    const after = listed.after.len;
    const down = delta > 0;
    if (from) |place| {
        const in_before = place < before;
        if (down) {
            if (in_before) {
                if (place + 1 < before) return .{ .agent = place + 1 };
                if (file_count > 0) return .first_file;
                if (after > 0) return .{ .agent = before };
                return .{ .agent = 0 };
            }
            if (place + 1 < before + after) return .{ .agent = place + 1 };
            if (before > 0) return .{ .agent = 0 };
            if (file_count > 0) return .first_file;
            return .{ .agent = before };
        }
        if (in_before) {
            if (place > 0) return .{ .agent = place - 1 };
            if (after > 0) return .{ .agent = before + after - 1 };
            if (file_count > 0) return .last_file;
            return .{ .agent = before - 1 };
        }
        if (place > before) return .{ .agent = place - 1 };
        if (file_count > 0) return .last_file;
        if (before > 0) return .{ .agent = before - 1 };
        return .{ .agent = before + after - 1 };
    }
    if (down) {
        if (file_index + 1 < file_count) return .within_files;
        if (after > 0) return .{ .agent = before };
        if (before > 0) return .{ .agent = 0 };
        return .within_files;
    }
    if (file_index > 0) return .within_files;
    if (before > 0) return .{ .agent = before - 1 };
    if (after > 0) return .{ .agent = before + after - 1 };
    return .within_files;
}

/// How well the best of the file rows matches `query`, by each row's last
/// path component.
pub fn bestFileClass(paths: []const []const u8, query: []const u8) agent_mentions.MatchClass {
    var best: agent_mentions.MatchClass = .none;
    const wanted = std.mem.trimEnd(u8, lastComponent(query), "/");
    for (paths) |path| {
        const class = agent_mentions.matchClass(std.mem.trimEnd(u8, lastComponent(path), "/"), wanted);
        if (!best.atLeast(class)) best = class;
    }
    return best;
}

fn lastComponent(path: []const u8) []const u8 {
    const trimmed = std.mem.trimEnd(u8, path, "/");
    const slash = std.mem.findScalarLast(u8, trimmed, '/') orelse return trimmed;
    return trimmed[slash + 1 ..];
}

fn testRow(id: []const u8, mention: []const u8) AgentRow {
    return .{ .child_id = id, .mention = mention, .relation = .child, .state = "idle" };
}

test "subagent mention filter cycles all, agents, files, then all" {
    try std.testing.expectEqual(Filter.agents, Filter.all.next());
    try std.testing.expectEqual(Filter.files, Filter.agents.next());
    try std.testing.expectEqual(Filter.all, Filter.files.next());
}

test "subagent mention rows list a weak agent match after an exact file match" {
    const rows = [_]AgentRow{ testRow("c1", "notes-bot"), testRow("c2", "notes") };
    var storage: [rows.len]usize = undefined;
    const listed = order(&rows, "notes", .all, .exact, &storage);
    try std.testing.expectEqualSlices(usize, &.{1}, listed.before);
    try std.testing.expectEqualSlices(usize, &.{0}, listed.after);
}

test "subagent mention rows with an empty query list above the files" {
    const rows = [_]AgentRow{ testRow("c1", "reviewer"), testRow("c2", "scout") };
    var storage: [rows.len]usize = undefined;
    const listed = order(&rows, "", .all, .prefix, &storage);
    try std.testing.expectEqualSlices(usize, &.{ 0, 1 }, listed.before);
    try std.testing.expectEqual(@as(usize, 0), listed.after.len);
}

test "subagent mention rows beside files stop at their limit, keeping the best" {
    const rows = [_]AgentRow{ testRow("c1", "ra"), testRow("c2", "rb"), testRow("c3", "rc"), testRow("c4", "rd"), testRow("c5", "xrx") };
    var storage: [rows.len]usize = undefined;
    const listed = order(&rows, "r", .all, .none, &storage);
    try std.testing.expectEqual(max_agent_rows_beside_files, listed.count());
    try std.testing.expectEqualSlices(usize, &.{ 0, 1, 2 }, listed.before);
}

test "subagent mention rows in the agents filter list every match, none in files" {
    const rows = [_]AgentRow{ testRow("c1", "ra"), testRow("c2", "rb"), testRow("c3", "rc"), testRow("c4", "rd"), testRow("c5", "zz") };
    var storage: [rows.len]usize = undefined;
    try std.testing.expectEqual(@as(usize, 4), order(&rows, "r", .agents, .exact, &storage).count());
    try std.testing.expectEqual(@as(usize, 0), order(&rows, "r", .files, .none, &storage).count());
}

test "subagent mention highlight follows the agent's id, not its name or row" {
    const rows = [_]AgentRow{ testRow("c2", "reviewer"), testRow("c1", "reviewer") };
    const key = AgentKey.of(testRow("c1", "reviewer")).?;
    var storage: [rows.len]usize = undefined;
    const listed = order(&rows, "", .agents, .none, &storage);
    try std.testing.expectEqual(@as(?usize, 1), listed.placeOf(&rows, &key));
    const replaced = [_]AgentRow{testRow("c3", "reviewer")};
    const relisted = order(&replaced, "", .agents, .none, storage[0..1]);
    try std.testing.expectEqual(@as(?usize, null), relisted.placeOf(&replaced, &key));
}

test "subagent mention highlight moves through agents above, files, and agents below" {
    const listed: Order = .{ .before = &.{ 0, 1 }, .after = &.{2} };
    try std.testing.expectEqual(Move{ .agent = 1 }, step(listed, 3, 0, 0, 1));
    try std.testing.expectEqual(Move.first_file, step(listed, 3, 1, 0, 1));
    try std.testing.expectEqual(Move.within_files, step(listed, 3, null, 0, 1));
    try std.testing.expectEqual(Move{ .agent = 2 }, step(listed, 3, null, 2, 1));
    try std.testing.expectEqual(Move{ .agent = 0 }, step(listed, 3, 2, 0, 1));
    try std.testing.expectEqual(Move{ .agent = 1 }, step(listed, 3, null, 0, -1));
    try std.testing.expectEqual(Move.last_file, step(listed, 3, 2, 0, -1));
    try std.testing.expectEqual(Move{ .agent = 2 }, step(listed, 3, 0, 0, -1));
}

test "subagent mention highlight with no files wraps among agents" {
    const listed: Order = .{ .before = &.{ 0, 1 }, .after = &.{} };
    try std.testing.expectEqual(Move{ .agent = 0 }, step(listed, 0, 1, 0, 1));
    try std.testing.expectEqual(Move{ .agent = 1 }, step(listed, 0, 0, 0, -1));
}

test "subagent mention best file class reads each path's last component" {
    const paths = [_][]const u8{ "src/review/", "docs/notes.md", "notes" };
    try std.testing.expectEqual(agent_mentions.MatchClass.exact, bestFileClass(&paths, "notes"));
    try std.testing.expectEqual(agent_mentions.MatchClass.prefix, bestFileClass(&paths, "rev"));
    try std.testing.expectEqual(agent_mentions.MatchClass.none, bestFileClass(&.{}, "rev"));
}
