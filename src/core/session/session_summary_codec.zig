const std = @import("std");
const types = @import("session_store_types.zig");
const sort_utils = @import("../shared/sort_utils.zig");
const session_layout = @import("session_layout.zig");

const Allocator = std.mem.Allocator;
const SessionSummary = types.SessionSummary;
const ResumableSessionContinuation = types.ResumableSessionContinuation;

pub fn cloneSessionSummary(
    alloc: Allocator,
    source: SessionSummary,
) !SessionSummary {
    const id = try alloc.dupe(u8, source.id);
    errdefer alloc.free(id);
    const workspace_root = if (source.workspace_root) |value|
        try alloc.dupe(u8, value)
    else
        null;
    errdefer if (workspace_root) |value| alloc.free(value);
    const origin_workspace_root = if (source.origin_workspace_root) |value|
        try alloc.dupe(u8, value)
    else
        null;
    errdefer if (origin_workspace_root) |value| alloc.free(value);
    const title = if (source.title) |value| try alloc.dupe(u8, value) else null;
    errdefer if (title) |value| alloc.free(value);
    const preview = if (source.preview) |value| try alloc.dupe(u8, value) else null;
    errdefer if (preview) |value| alloc.free(value);
    return .{
        .id = id,
        .workspace_root = workspace_root,
        .origin_workspace_root = origin_workspace_root,
        .title = title,
        .preview = preview,
        .display_metadata_present = source.display_metadata_present,
        .created_at_ms = source.created_at_ms,
        .updated_at_ms = source.updated_at_ms,
        .conversation_language = source.conversation_language,
        .history_len = source.history_len,
        .has_checkpoint = source.has_checkpoint,
        .has_managed_children = source.has_managed_children,
        .busy = source.busy,
    };
}

pub fn sessionListPageFromSummaries(
    alloc: Allocator,
    summaries: []const SessionSummary,
    workspace_root: ?[]const u8,
    continuation: ?ResumableSessionContinuation,
    limit: usize,
) !types.SessionListPage {
    var page: types.SessionListPage = .{};
    errdefer page.deinit(alloc);
    for (summaries) |summary| {
        if (workspace_root) |root| {
            const summary_workspace = summary.workspace_root orelse continue;
            if (!std.mem.eql(u8, summary_workspace, root)) continue;
        }
        if (continuation) |position| {
            if (!summaryFollowsContinuation(summary, position)) continue;
        }
        if (page.summaries.items.len == limit) {
            page.has_more = true;
            break;
        }
        var copied = try cloneSessionSummary(alloc, summary);
        page.summaries.append(alloc, copied) catch |err| {
            copied.deinit(alloc);
            return err;
        };
    }
    return page;
}

pub fn summaryFollowsContinuation(
    summary: SessionSummary,
    continuation: ResumableSessionContinuation,
) bool {
    if (summary.updated_at_ms != continuation.updated_at_ms) {
        return summary.updated_at_ms < continuation.updated_at_ms;
    }
    return std.mem.order(u8, summary.id, continuation.id) == .lt;
}

/// The longest list cursor, in bytes: `v1:`, an i64 with its sign, `:`,
/// and the longest session id.
pub const list_cursor_max_bytes = "v1:".len + "-9223372036854775808".len + ":".len + session_layout.max_session_id_bytes;

/// The cursor of a session list, the text `fx sessions --cursor` and ACP
/// `session/list` take, for the page after `position`:
/// `v1:<updated_at_ms>:<id>`, in `buffer`. `parseListCursor` reads it back
/// for every time and every valid id.
pub fn formatListCursor(buffer: *[list_cursor_max_bytes]u8, position: ResumableSessionContinuation) error{NoSpaceLeft}![]const u8 {
    return std.mem.print(buffer, "v1:{d}:{s}", .{ position.updated_at_ms, position.id });
}

/// The position a list cursor names, its id borrowed from `text`. Only the
/// text `formatListCursor` writes is a cursor, at any time from
/// `minInt(i64)` to `maxInt(i64)`, so each surface reads back every cursor
/// it gives, and every surface takes the same ones.
pub fn parseListCursor(text: []const u8) error{InvalidListCursor}!ResumableSessionContinuation {
    if (text.len > list_cursor_max_bytes) return error.InvalidListCursor;
    var fields = std.mem.splitScalar(u8, text, ':');
    if (!std.mem.eql(u8, fields.first(), "v1")) return error.InvalidListCursor;
    const time_text = fields.next() orelse return error.InvalidListCursor;
    const id = fields.next() orelse return error.InvalidListCursor;
    if (fields.next() != null) return error.InvalidListCursor;
    session_layout.validateSessionId(id) catch return error.InvalidListCursor;
    const position: ResumableSessionContinuation = .{
        .updated_at_ms = std.fmt.parseInt(i64, time_text, 10) catch return error.InvalidListCursor,
        .id = id,
    };
    var canonical: [list_cursor_max_bytes]u8 = undefined;
    const written = formatListCursor(&canonical, position) catch return error.InvalidListCursor;
    if (!std.mem.eql(u8, written, text)) return error.InvalidListCursor;
    return position;
}

pub fn sortSummariesNewestFirst(items: []SessionSummary) void {
    sort_utils.sort(SessionSummary, items, {}, lessSummaryNewerFirst);
}

fn lessSummaryNewerFirst(_: void, a: SessionSummary, b: SessionSummary) bool {
    if (a.updated_at_ms != b.updated_at_ms) return a.updated_at_ms > b.updated_at_ms;
    return std.mem.order(u8, a.id, b.id) == .gt;
}

test "a list cursor reads back as the position it was written for, at every time from minInt(i64) to maxInt(i64)" {
    const longest_id: [session_layout.max_session_id_bytes]u8 = @splat('b');
    const ids = [_][]const u8{ "a", "cb1PK0RGxCmY", "v1-tie_b.c", "22222222222222222222222222222222", &longest_id };
    const ends = [_]i64{ std.math.minInt(i64), std.math.minInt(i64) + 1, -1_000_000, -1, 0, 1, 1_792_257_545_742, std.math.maxInt(i64) - 1, std.math.maxInt(i64) };
    var times: [ends.len + 64]i64 = undefined;
    @memcpy(times[0..ends.len], &ends);
    var prng: std.Random.DefaultPrng = .init(0x5401);
    for (times[ends.len..]) |*time| time.* = prng.random().int(i64);
    for (times) |time| for (ids) |id| {
        var buffer: [list_cursor_max_bytes]u8 = undefined;
        const cursor = try formatListCursor(&buffer, .{ .updated_at_ms = time, .id = id });
        const position = try parseListCursor(cursor);
        try std.testing.expectEqual(time, position.updated_at_ms);
        try std.testing.expectEqualStrings(id, position.id);
    };
}

test "a list cursor is only the text formatListCursor writes" {
    const too_long_id: [session_layout.max_session_id_bytes + 1]u8 = @splat('b');
    const refused = [_][]const u8{
        "",                          "v1",        "v1:5",         "v1:5:",
        "v2:5:a",                    "V1:5:a",    "v1:5:a:b",     "v1:05:a",
        "v1:+5:a",                   "v1:-0:a",   "v1: 5:a",      "v1:5 :a",
        "v1::a",                     "v1:5:../a", "v1:5:v2",      "v1:9223372036854775808:a",
        "v1:-9223372036854775809:a", "v1:0x10:a", "not-a-cursor", "v1:1_000:a",
        "v1:5:" ++ too_long_id,
    };
    for (refused) |text| try std.testing.expectError(error.InvalidListCursor, parseListCursor(text));
}

/// The longest input the cursor fuzz test reads, in bytes: room for cursors past the longest one that parses.
const fuzz_cursor_bytes = 2 * list_cursor_max_bytes;

/// Every byte a session id may hold (`session_layout.validateSessionId`).
const session_id_alphabet = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789._-";

fn fuzzListCursor(_: void, smith: *std.testing.Smith) !void {
    // An ACP client's `cursor` or a `--cursor` argument: refused, or exactly the text the writer gives for the
    // position it names.
    var text_buf: [fuzz_cursor_bytes]u8 = undefined;
    const text = text_buf[0..smith.slice(&text_buf)];
    var written_buf: [list_cursor_max_bytes]u8 = undefined;
    if (parseListCursor(text)) |position| {
        try std.testing.expectEqualStrings(text, try formatListCursor(&written_buf, position));
    } else |err| switch (err) {
        error.InvalidListCursor => {},
    }

    // A position the writer gives, at any time and for any session id, reads back as itself. The id bytes map
    // into the id alphabet, and an id the store refuses (empty, `.`, `..`, `v2`) starts with `s` instead, so
    // this check runs on every input.
    const time = smith.value(i64);
    var id_buf: [session_layout.max_session_id_bytes]u8 = undefined;
    var id = id_buf[0..smith.slice(&id_buf)];
    for (id) |*byte| byte.* = session_id_alphabet[byte.* % session_id_alphabet.len];
    if (session_layout.validateSessionId(id)) |_| {} else |_| {
        id_buf[0] = 's';
        id = id_buf[0..@max(id.len, 1)];
    }
    const position = try parseListCursor(try formatListCursor(&written_buf, .{ .updated_at_ms = time, .id = id }));
    try std.testing.expectEqual(time, position.updated_at_ms);
    try std.testing.expectEqualStrings(id, position.id);
}

/// Inline seeds: each cursor text, then a position at each end of i64, at -1, and at 0, so the read-back runs on
/// those times in every replay.
const fuzz_list_cursor_seeds = blk: {
    const fuzz_seed = @import("fuzz_seed");
    const longest_id: [session_layout.max_session_id_bytes]u8 = @splat('b');
    break :blk fuzz_seed.slicesThen(.{ "", "v1:1792257545742:cb1PK0RGxCmY" }, &.{
        &.{ fuzz_seed.value(i64, std.math.minInt(i64)), .{ .bytes = "a" } },
        &.{ fuzz_seed.value(i64, std.math.maxInt(i64)), .{ .bytes = &longest_id } },
        &.{ fuzz_seed.value(i64, -1), .{ .bytes = "cb1PK0RGxCmY" } },
        &.{ fuzz_seed.value(i64, 0), .{ .bytes = "" } },
    });
};

test "a session list cursor parses or is refused on fuzzed bytes, a parsed one writes back the same, and every written one reads back" {
    try std.testing.fuzz({}, fuzzListCursor, .{
        .corpus = &(fuzz_list_cursor_seeds ++ @import("fuzz_corpus").session_list_cursor.*),
    });
}

test "every inline seed of the session_list_cursor fuzz target is read to its end" {
    try @import("fuzz_seed").expectSeedsReadWhole({}, fuzzListCursor, &fuzz_list_cursor_seeds);
}

test "every saved input of the session_list_cursor fuzz target starts with the length of the bytes it holds, within its buffer" {
    try @import("fuzz_seed").expectSavedSlicesWithin(@import("fuzz_corpus").session_list_cursor, fuzz_cursor_bytes);
}

test "summary clone owns every string" {
    const alloc = std.testing.allocator;
    var clone = try cloneSessionSummary(alloc, .{
        .id = @constCast("session"),
        .workspace_root = @constCast("/workspace"),
        .origin_workspace_root = @constCast("/origin"),
        .title = @constCast("Title"),
        .preview = @constCast("Preview"),
        .display_metadata_present = true,
        .created_at_ms = 1,
        .updated_at_ms = 2,
        .conversation_language = .literal("en"),
        .history_len = 3,
        .busy = true,
    });
    defer clone.deinit(alloc);
    try std.testing.expect(clone.busy);
    try std.testing.expectEqualStrings("session", clone.id);
    try std.testing.expectEqualStrings("Title", clone.title.?);
    try std.testing.expectEqualStrings("Preview", clone.preview.?);
}
