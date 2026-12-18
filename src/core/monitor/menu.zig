//! Pure state and formatting for the inline `/monitor` menu.

const std = @import("std");
const fmt_rt = @import("../shared/fmt_rt.zig");
const monitor = @import("monitor.zig");

const Allocator = std.mem.Allocator;

pub const max_list_rows: u16 = 8;

pub const Screen = enum { list, detail };

pub const Row = struct {
    id: []u8,
    label: []u8,
    explicit_label: bool = false,
    started_ms: i64 = 0,
    exec_active: bool = false,
    next_run_ms: i64 = 0,
    kind: monitor.SourceKind,
    /// Command text for `.stream` / `.scheduled_command`, or prompt text for `.reminder`.
    body: []u8,
    every: ?[]u8 = null,
    until: ?[]u8 = null,
    events_emitted: u32 = 0,
    log_path: ?[]u8 = null,

    pub fn deinit(self: Row, alloc: Allocator) void {
        alloc.free(self.id);
        alloc.free(self.label);
        alloc.free(self.body);
        if (self.every) |v| alloc.free(v);
        if (self.until) |v| alloc.free(v);
        if (self.log_path) |v| alloc.free(v);
    }
};

pub const State = struct {
    active: bool = false,
    screen: Screen = .list,
    selected: usize = 0,
    window_start: usize = 0,
    open_id: ?[]u8 = null,
    detail_scroll: usize = 0,
    rows: []Row = &.{},

    pub fn deinit(self: *State, alloc: Allocator) void {
        self.clearRows(alloc);
        self.clearOpenId(alloc);
        self.* = .{};
    }

    pub fn clearRows(self: *State, alloc: Allocator) void {
        for (self.rows) |row| row.deinit(alloc);
        if (self.rows.len > 0) alloc.free(self.rows);
        self.rows = &.{};
    }

    pub fn clearOpenId(self: *State, alloc: Allocator) void {
        if (self.open_id) |id| alloc.free(id);
        self.open_id = null;
    }

    pub fn openRow(self: State) ?Row {
        const id = self.open_id orelse return null;
        for (self.rows) |row| {
            if (std.mem.eql(u8, row.id, id)) return row;
        }
        return null;
    }

    /// Replaces the cached rows while keeping selection pinned to the same
    /// monitor id (and keeping an open detail screen on its monitor while it
    /// still exists).
    pub fn replaceRows(self: *State, alloc: Allocator, next: []Row) void {
        var prev_id_buf: [64]u8 = undefined;
        const prev_selected_id: ?[]const u8 = if (self.selected < self.rows.len and self.rows[self.selected].id.len <= prev_id_buf.len) blk: {
            const id = self.rows[self.selected].id;
            @memcpy(prev_id_buf[0..id.len], id);
            break :blk prev_id_buf[0..id.len];
        } else null;

        self.clearRows(alloc);
        self.rows = next;
        if (self.screen == .detail and self.openRow() == null) {
            self.screen = .list;
            self.clearOpenId(alloc);
            self.detail_scroll = 0;
        }
        if (self.rows.len == 0) {
            self.selected = 0;
            self.window_start = 0;
            return;
        }
        if (prev_selected_id) |id| {
            for (self.rows, 0..) |row, idx| {
                if (std.mem.eql(u8, row.id, id)) {
                    self.selected = idx;
                    if (self.window_start > idx) self.window_start = idx;
                    return;
                }
            }
        }
        if (self.selected >= self.rows.len) {
            self.selected = self.rows.len - 1;
        }
        if (self.window_start > self.selected) self.window_start = self.selected;
    }

    pub fn openDetail(self: *State, alloc: Allocator, id: []const u8) Allocator.Error!void {
        const copy = try alloc.dupe(u8, id);
        self.clearOpenId(alloc);
        self.open_id = copy;
        self.screen = .detail;
        self.detail_scroll = 0;
    }

    pub fn closeDetail(self: *State, alloc: Allocator) void {
        self.screen = .list;
        self.clearOpenId(alloc);
        self.detail_scroll = 0;
    }

    pub fn close(self: *State, alloc: Allocator) void {
        self.active = false;
        self.screen = .list;
        self.selected = 0;
        self.window_start = 0;
        self.detail_scroll = 0;
        self.clearOpenId(alloc);
        self.clearRows(alloc);
    }
};

pub fn kindLabel(kind: monitor.SourceKind) []const u8 {
    return switch (kind) {
        .stream => "watch",
        .scheduled_command => "schedule",
        .reminder => "reminder",
    };
}

/// Builds the short list-row summary: `[every <cadence> · ][until <pattern> · ]<N>/100`.
pub fn formatSummary(buf: []u8, row: Row) []const u8 {
    var writer = std.Io.Writer.fixed(buf);
    var has_prefix = false;
    if (row.every) |every| {
        if (every.len > 0) {
            fmt_rt.print(&writer, "every {s}", .{every}) catch return writer.buffered();
            has_prefix = true;
        }
    }
    if (row.until) |until| {
        if (until.len > 0) {
            if (has_prefix) writer.writeAll(" · ") catch return writer.buffered();
            fmt_rt.print(&writer, "until {s}", .{until}) catch return writer.buffered();
            has_prefix = true;
        }
    }
    if (has_prefix) writer.writeAll(" · ") catch return writer.buffered();
    fmt_rt.print(&writer, "{d}/{d}", .{ row.events_emitted, monitor.max_events }) catch return writer.buffered();
    return writer.buffered();
}

pub fn matchesFilter(row: Row, query: []const u8) bool {
    const trimmed = std.mem.trim(u8, query, " \t\r\n");
    if (trimmed.len == 0) return true;
    var tokens = std.mem.tokenizeAny(u8, trimmed, " \t\r\n");
    while (tokens.next()) |token| {
        const hit = containsIgnoreCase(row.id, token) or
            containsIgnoreCase(row.label, token) or
            containsIgnoreCase(kindLabel(row.kind), token) or
            containsIgnoreCase(row.body, token) or
            (if (row.every) |e| containsIgnoreCase(e, token) else false) or
            (if (row.until) |u| containsIgnoreCase(u, token) else false);
        if (!hit) return false;
    }
    return true;
}

pub fn filterRows(rows: []const Row, query: []const u8, out: []Row) []const Row {
    const trimmed = std.mem.trim(u8, query, " \t\r\n");
    if (trimmed.len == 0) return rows;
    var count: usize = 0;
    for (rows) |row| {
        if (count >= out.len) break;
        if (matchesFilter(row, trimmed)) {
            out[count] = row;
            count += 1;
        }
    }
    return out[0..count];
}

fn containsIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0) return true;
    if (needle.len > haystack.len) return false;
    const end = haystack.len - needle.len + 1;
    for (0..end) |start| {
        if (std.ascii.eqlIgnoreCase(haystack[start .. start + needle.len], needle)) return true;
    }
    return false;
}

test "kindLabel maps stream, scheduled_command, and reminder to short words" {
    try std.testing.expectEqualStrings("watch", kindLabel(.stream));
    try std.testing.expectEqualStrings("schedule", kindLabel(.scheduled_command));
    try std.testing.expectEqualStrings("reminder", kindLabel(.reminder));
}

test "formatSummary combines every, until, and event count without stray separators" {
    var buf: [256]u8 = undefined;
    const sched = Row{
        .id = @constCast("mon-1"),
        .label = @constCast("ci"),
        .kind = .scheduled_command,
        .body = @constCast("gh api ..."),
        .every = @constCast("5m"),
        .until = @constCast("^MAIN GREEN$"),
        .events_emitted = 4,
    };
    try std.testing.expectEqualStrings("every 5m · until ^MAIN GREEN$ · 4/100", formatSummary(&buf, sched));

    const plain_watch = Row{
        .id = @constCast("mon-2"),
        .label = @constCast("logs"),
        .kind = .stream,
        .body = @constCast("tail -f app.log"),
        .events_emitted = 0,
    };
    try std.testing.expectEqualStrings("0/100", formatSummary(&buf, plain_watch));

    const reminder = Row{
        .id = @constCast("mon-3"),
        .label = @constCast("standup"),
        .kind = .reminder,
        .body = @constCast("Check PRs"),
        .every = @constCast("1d"),
        .events_emitted = 2,
    };
    try std.testing.expectEqualStrings("every 1d · 2/100", formatSummary(&buf, reminder));
}

test "matchesFilter matches id, label, kind, schedule, and body case-insensitively" {
    const row = Row{
        .id = @constCast("mon-7"),
        .label = @constCast("fx main CI"),
        .kind = .scheduled_command,
        .body = @constCast("gh api repos/vercel-labs/fx"),
        .every = @constCast("5m"),
        .until = @constCast("^MAIN GREEN$"),
        .events_emitted = 1,
    };
    try std.testing.expect(matchesFilter(row, ""));
    try std.testing.expect(matchesFilter(row, "mon-7"));
    try std.testing.expect(matchesFilter(row, "MAIN ci"));
    try std.testing.expect(matchesFilter(row, "schedule"));
    try std.testing.expect(matchesFilter(row, "5m"));
    try std.testing.expect(matchesFilter(row, "vercel-labs"));
    try std.testing.expect(!matchesFilter(row, "nonexistent"));
}

test "replaceRows keeps selection on the same monitor id when an earlier monitor ends" {
    const alloc = std.testing.allocator;
    var state: State = .{ .active = true, .screen = .list, .selected = 1 };
    defer state.deinit(alloc);

    const first = try alloc.alloc(Row, 2);
    first[0] = .{ .id = try alloc.dupe(u8, "mon-1"), .label = try alloc.dupe(u8, "a"), .kind = .stream, .body = try alloc.dupe(u8, "x") };
    first[1] = .{ .id = try alloc.dupe(u8, "mon-2"), .label = try alloc.dupe(u8, "b"), .kind = .stream, .body = try alloc.dupe(u8, "y") };
    state.rows = first;

    const next = try alloc.alloc(Row, 2);
    next[0] = .{ .id = try alloc.dupe(u8, "mon-2"), .label = try alloc.dupe(u8, "b"), .kind = .stream, .body = try alloc.dupe(u8, "y"), .events_emitted = 1 };
    next[1] = .{ .id = try alloc.dupe(u8, "mon-3"), .label = try alloc.dupe(u8, "c"), .kind = .stream, .body = try alloc.dupe(u8, "z") };
    state.replaceRows(alloc, next);

    try std.testing.expectEqual(@as(usize, 0), state.selected);
    try std.testing.expectEqualStrings("mon-2", state.rows[state.selected].id);
}
