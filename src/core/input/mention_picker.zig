//! Flat-list agent and peer mention rows beside the composer's `@` file rows:
//! inline `MatchClass` ranking, tie-breaking, capping beside files, and
//! highlight movement across both parts. Pure: no I/O and no allocation.

const std = @import("std");
const agent_mentions = @import("../agent_mentions/agent_mentions.zig");
const sort_utils = @import("../shared/sort_utils.zig");
const types = @import("../shared/types.zig");

/// Maximum mention rows shown beside file rows when at least one file matches,
/// so files keep most of the 10-row list. When zero files match, all matching
/// mention rows are returned and scrolled with the persisted `window_start`.
const max_agent_rows_beside_files: usize = 3;
/// The longest agent or session id a highlight keeps.
const max_agent_id_bytes: usize = agent_mentions.max_id_bytes;

/// How well a mention handle or a file's last path component matches the typed
/// query, best first.
const MatchClass = enum(u2) {
    exact = 3,
    prefix = 2,
    other = 1,
    none = 0,

    pub fn atLeast(self: MatchClass, other_class: MatchClass) bool {
        return @backingInt(self) >= @backingInt(other_class);
    }
};

fn stripQuotes(name: []const u8) []const u8 {
    return if (name.len >= 2 and name[0] == '"' and name[name.len - 1] == '"') name[1 .. name.len - 1] else name;
}

/// How `name` matches `query`, ignoring ASCII case and matching surrounding `"`
/// quotes. An empty query matches every name as a prefix.
fn matchClass(name: []const u8, query: []const u8) MatchClass {
    if (query.len == 0) return .prefix;
    const unquoted = stripQuotes(name);
    if (std.ascii.eqlIgnoreCase(unquoted, query)) return .exact;
    if (std.ascii.startsWithIgnoreCase(unquoted, query)) return .prefix;
    if (isSubsequenceIgnoreCase(unquoted, query)) return .other;
    return .none;
}

fn isSubsequenceIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    var at: usize = 0;
    for (haystack) |byte| {
        if (at == needle.len) break;
        if (std.ascii.toLower(byte) == std.ascii.toLower(needle[at])) at += 1;
    }
    return at == needle.len;
}

/// Whether mention rows of `agent_class` list above the file rows whose best
/// match is `best_file_class`: only when the mention matches at least as well,
/// so a weak mention never pushes an exact file match down.
fn agentListsBeforeFiles(agent_class: MatchClass, best_file_class: MatchClass) bool {
    return agent_class.atLeast(best_file_class);
}

/// Whether a peer row shows the `full access` mismatch badge: only when the
/// peer runs in full access while the viewer runs in `ask` or `auto`.
pub fn isFullAccessMismatch(peer_mode: ?types.PermissionMode, viewer_mode: types.PermissionMode) bool {
    return peer_mode == .yolo and viewer_mode != .yolo;
}

/// Origin of a mention row in the flat `@` list.
pub const Kind = enum {
    child,
    sibling,
    parent,
    peer,

    pub fn isPeer(self: Kind) bool {
        return self == .peer;
    }
};

/// One subagent or live Intercom peer row. Every slice borrows its owner for
/// the current main-loop turn.
pub const AgentRow = struct {
    id: []const u8,
    /// Text after `@` inserted when picking the row (quoted with `"` when needed).
    mention: []const u8,
    /// Deterministic handle (without `@`) shown beside a mutable peer title.
    /// Empty for subagents and when `mention` is already the handle.
    handle: []const u8 = "",
    kind: Kind,
    /// Short folder label for peers; empty for subagents.
    folder: []const u8 = "",
    /// Whether a peer shares the viewer's workspace folder.
    same_folder: bool = false,
    /// Human-readable activity state such as `working` or `idle`.
    state: []const u8,
    /// True only when the peer runs in full access and the viewer does not.
    full_access_mismatch: bool = false,
    /// Peer title or subagent purpose; untrusted, sanitized before drawing.
    title: []const u8 = "",
    /// Last activity timestamp in Unix milliseconds for peers; 0 otherwise.
    activity_ms: i64 = 0,
};

/// Highlighted mention row tracked by id and kind, never row index or name, so
/// a list refresh never silently shifts the highlight onto another target.
pub const AgentKey = struct {
    id: [max_agent_id_bytes]u8 = undefined,
    id_len: usize = 0,
    kind: Kind = .child,

    pub fn of(row: AgentRow) ?AgentKey {
        if (row.id.len == 0 or row.id.len > max_agent_id_bytes) return null;
        var key: AgentKey = .{ .id_len = row.id.len, .kind = row.kind };
        @memcpy(key.id[0..row.id.len], row.id);
        return key;
    }

    pub fn matches(self: *const AgentKey, row: AgentRow) bool {
        return self.kind == row.kind and std.mem.eql(u8, self.id[0..self.id_len], row.id);
    }
};

/// Where the highlight sits in the flat `@` list.
pub const Highlight = union(enum) {
    top,
    files,
    agent: AgentKey,
};

/// Indices into the caller's `rows`, split around the file rows.
pub const Order = struct {
    before: []const usize,
    after: []const usize,

    pub fn count(self: Order) usize {
        return self.before.len + self.after.len;
    }

    /// Roster index at flat mention `place` across `before` then `after`.
    pub fn at(self: Order, place: usize) usize {
        return if (place < self.before.len) self.before[place] else self.after[place - self.before.len];
    }

    /// Flat mention place of `key`, or null when not listed.
    pub fn placeOf(self: Order, rows: []const AgentRow, key: *const AgentKey) ?usize {
        for (0..self.count()) |place| if (key.matches(rows[self.at(place)])) return place;
        return null;
    }
};

const SortContext = struct {
    rows: []const AgentRow,
    query: []const u8,
};

fn lessThanIndex(ctx: SortContext, a_idx: usize, b_idx: usize) bool {
    const a = ctx.rows[a_idx];
    const b = ctx.rows[b_idx];
    const a_class = matchClass(a.mention, ctx.query);
    const b_class = matchClass(b.mention, ctx.query);
    if (a_class != b_class) return @backingInt(a_class) > @backingInt(b_class);
    const a_peer = a.kind.isPeer();
    const b_peer = b.kind.isPeer();
    if (a_peer != b_peer) return !a_peer;
    if (a_peer) {
        if (a.same_folder != b.same_folder) return a.same_folder;
        if (a.activity_ms != b.activity_ms) return a.activity_ms > b.activity_ms;
        const mention_ord = std.mem.order(u8, stripQuotes(a.mention), stripQuotes(b.mention));
        if (mention_ord != .eq) return mention_ord == .lt;
        const id_ord = std.mem.order(u8, a.id, b.id);
        if (id_ord != .eq) return id_ord == .lt;
    }
    return a_idx < b_idx;
}

/// Orders `rows` matching `query` into `before` (at least as strong as
/// `best_file_class`) and `after` (weaker than `best_file_class`). Queries
/// containing `/` skip mention rows entirely. Within each `MatchClass`,
/// subagents/parent precede live peers, and peers rank same-folder first, then
/// newest `activity_ms`. When `has_files` is true, total listed rows are capped
/// at `max_agent_rows_beside_files` (`before` kept first). `storage` must hold
/// at least `rows.len` entries.
pub fn order(
    rows: []const AgentRow,
    query: []const u8,
    has_files: bool,
    best_file_class: MatchClass,
    storage: []usize,
) Order {
    std.debug.assert(storage.len >= rows.len);
    if (std.mem.findScalar(u8, query, '/') != null) return .{ .before = &.{}, .after = &.{} };
    const effective_best: MatchClass = if (has_files) best_file_class else .none;
    var before_len: usize = 0;
    for (rows, 0..) |row, index| {
        const class = matchClass(row.mention, query);
        if (class == .none or !agentListsBeforeFiles(class, effective_best)) continue;
        storage[before_len] = index;
        before_len += 1;
    }
    var after_len: usize = 0;
    if (has_files) {
        for (rows, 0..) |row, index| {
            const class = matchClass(row.mention, query);
            if (class == .none or agentListsBeforeFiles(class, effective_best)) continue;
            storage[before_len + after_len] = index;
            after_len += 1;
        }
    }
    const ctx: SortContext = .{ .rows = rows, .query = query };
    sort_utils.sort(usize, storage[0..before_len], ctx, lessThanIndex);
    sort_utils.sort(usize, storage[before_len .. before_len + after_len], ctx, lessThanIndex);
    if (has_files) {
        const shown = @min(before_len + after_len, max_agent_rows_beside_files);
        const kept_before = @min(before_len, shown);
        const kept_after = shown - kept_before;
        return .{
            .before = storage[0..kept_before],
            .after = storage[before_len .. before_len + kept_after],
        };
    }
    return .{ .before = storage[0..before_len], .after = &.{} };
}

/// Result of moving the highlight one step across `before`, files, and `after`.
const Move = union(enum) {
    agent: usize,
    within_files,
    first_file,
    last_file,
};

/// Moves from `from` (flat mention place, or null for file row `file_index` of
/// `file_count`) by `delta` (`> 0` down, `<= 0` up), wrapping at both ends.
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

/// Best `MatchClass` among `paths`, scored by each path's last component.
pub fn bestFileClass(paths: []const []const u8, query: []const u8) MatchClass {
    var best: MatchClass = .none;
    const wanted = std.mem.trimEnd(u8, lastComponent(query), "/");
    for (paths) |path| {
        const class = matchClass(std.mem.trimEnd(u8, lastComponent(path), "/"), wanted);
        if (!best.atLeast(class)) best = class;
    }
    return best;
}

fn lastComponent(path: []const u8) []const u8 {
    const trimmed = std.mem.trimEnd(u8, path, "/");
    const slash = std.mem.findScalarLast(u8, trimmed, '/') orelse return trimmed;
    return trimmed[slash + 1 ..];
}

test "matchClass and agentListsBeforeFiles rank exact over prefix over other" {
    try std.testing.expectEqual(MatchClass.exact, matchClass("reviewer", "Reviewer"));
    try std.testing.expectEqual(MatchClass.prefix, matchClass("reviewer", "rev"));
    try std.testing.expectEqual(MatchClass.other, matchClass("reviewer", "rvw"));
    try std.testing.expectEqual(MatchClass.none, matchClass("reviewer", "zz"));
    try std.testing.expectEqual(MatchClass.prefix, matchClass("reviewer", ""));
    try std.testing.expectEqual(MatchClass.prefix, matchClass("\"release notes\"", "rel"));
    try std.testing.expectEqual(MatchClass.exact, matchClass("\"release notes\"", "Release Notes"));
    try std.testing.expect(!agentListsBeforeFiles(matchClass("notes-bot", "notes"), .exact));
    try std.testing.expect(agentListsBeforeFiles(matchClass("notes", "notes"), .exact));
    try std.testing.expect(agentListsBeforeFiles(.prefix, .prefix));
    try std.testing.expect(agentListsBeforeFiles(.other, .none));
}

test "order breaks ties by subagents, same-folder newest peers, then files" {
    const rows = [_]AgentRow{
        .{ .id = "p-other-new", .mention = "r-other-new", .kind = .peer, .same_folder = false, .state = "idle", .activity_ms = 500 },
        .{ .id = "p-same-old", .mention = "r-same-old", .kind = .peer, .same_folder = true, .state = "idle", .activity_ms = 100 },
        .{ .id = "c-first", .mention = "r-sub-1", .kind = .child, .state = "working" },
        .{ .id = "p-same-new", .mention = "r-same-new", .kind = .peer, .same_folder = true, .state = "idle", .activity_ms = 300 },
        .{ .id = "p-exact", .mention = "r", .kind = .peer, .same_folder = false, .state = "idle", .activity_ms = 10 },
        .{ .id = "c-second", .mention = "r-sub-2", .kind = .sibling, .state = "idle" },
        .{ .id = "p-subseq", .mention = "xrx", .kind = .peer, .same_folder = true, .state = "idle", .activity_ms = 999 },
    };
    var storage: [rows.len]usize = undefined;
    // Zero files: uncapped, all in `before` ordered by exact > prefix > other,
    // then subagents (roster order) -> same-folder newest peers -> other-folder peers.
    const all = order(&rows, "r", false, .none, &storage);
    try std.testing.expectEqual(@as(usize, 0), all.after.len);
    try std.testing.expectEqualSlices(usize, &.{ 4, 2, 5, 3, 1, 0, 6 }, all.before);

    // Beside files with exact best file match: exact peer above files, then
    // top 2 prefix rows below files, capped at `max_agent_rows_beside_files` (3).
    const beside = order(&rows, "r", true, .exact, &storage);
    try std.testing.expectEqual(max_agent_rows_beside_files, beside.count());
    try std.testing.expectEqualSlices(usize, &.{4}, beside.before);
    try std.testing.expectEqualSlices(usize, &.{ 2, 5 }, beside.after);

    // Slash queries skip all mention rows.
    const slash = order(&rows, "src/r", true, .prefix, &storage);
    try std.testing.expectEqual(@as(usize, 0), slash.count());
}

test "isFullAccessMismatch is true only when peer is full access and viewer is ask or auto" {
    try std.testing.expect(isFullAccessMismatch(.yolo, .ask));
    try std.testing.expect(isFullAccessMismatch(.yolo, .auto));
    try std.testing.expect(!isFullAccessMismatch(.yolo, .yolo));
    try std.testing.expect(!isFullAccessMismatch(.ask, .ask));
    try std.testing.expect(!isFullAccessMismatch(.auto, .ask));
    try std.testing.expect(!isFullAccessMismatch(.ask, .yolo));
    try std.testing.expect(!isFullAccessMismatch(null, .ask));
}

test "highlight key tracks id and kind and step wraps across parts" {
    const sub: AgentRow = .{ .id = "shared", .mention = "reviewer", .kind = .child, .state = "idle" };
    const peer: AgentRow = .{ .id = "shared", .mention = "reviewer", .kind = .peer, .state = "idle" };
    const peer_key = AgentKey.of(peer).?;
    const rows = [_]AgentRow{ sub, peer };
    var storage: [rows.len]usize = undefined;
    const listed = order(&rows, "", false, .none, &storage);
    try std.testing.expectEqual(@as(?usize, 1), listed.placeOf(&rows, &peer_key));

    const split: Order = .{ .before = &.{0}, .after = &.{1} };
    try std.testing.expectEqual(Move.first_file, step(split, 2, 0, 0, 1));
    try std.testing.expectEqual(Move.within_files, step(split, 2, null, 0, 1));
    try std.testing.expectEqual(Move{ .agent = 1 }, step(split, 2, null, 1, 1));
    try std.testing.expectEqual(Move{ .agent = 0 }, step(split, 2, 1, 0, 1));
    try std.testing.expectEqual(Move{ .agent = 1 }, step(split, 2, 0, 0, -1));
    try std.testing.expectEqual(Move.last_file, step(split, 2, 1, 0, -1));
    try std.testing.expectEqual(Move{ .agent = 0 }, step(split, 2, null, 0, -1));

    try std.testing.expectEqual(MatchClass.exact, bestFileClass(&.{ "src/notes", "docs/a.md" }, "notes"));
    try std.testing.expectEqual(MatchClass.none, bestFileClass(&.{}, "notes"));
}
