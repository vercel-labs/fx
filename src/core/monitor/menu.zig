//! Pure state and formatting for the inline `/monitor` menu.

const std = @import("std");
const fmt_rt = @import("../shared/fmt_rt.zig");
const local_time = @import("../shared/local_time.zig");
const monitor = @import("monitor.zig");

const Allocator = std.mem.Allocator;

pub const max_list_rows: u16 = 8;
pub const max_actions: usize = 5;
/// Live clock refresh cadence while the `/monitor` menu is open.
pub const live_refresh_interval_ms: i64 = 1_000;

pub const Screen = enum { list, detail, edit_interval, log_view };

pub const Tab = enum { active, recent };

pub const Action = enum {
    stop,
    pause,
    @"resume",
    check_now,
    change_interval,
    restart,
    view_log,

    pub fn label(self: Action, kind: monitor.SourceKind) []const u8 {
        return switch (self) {
            .stop => "Stop monitor",
            .pause => "Pause monitor",
            .@"resume" => "Resume monitor",
            .check_now => "Check now",
            .change_interval => "Change interval",
            .restart => switch (kind) {
                .stream => "Restart watch",
                .scheduled_command => "Restart schedule",
                .reminder => "Restart reminder",
            },
            .view_log => "View log",
        };
    }
};

pub const LiveState = enum {
    watching,
    checking,
    waiting,
    reminder,
};

pub const RowWarning = union(enum) {
    timed_out,
    failed: i64,
    low_events: u32,
};

pub const Row = struct {
    id: []u8,
    label: []u8,
    kind: monitor.SourceKind,
    live_state: ?LiveState = null,
    /// Command text for `.stream` / `.scheduled_command`, or prompt text for `.reminder`.
    body: []u8,
    every: ?[]u8 = null,
    until: ?[]u8 = null,
    events_emitted: u32 = 0,
    started_at_ms: i64 = 0,
    last_check_ms: ?i64 = null,
    last_exit_code: ?i64 = null,
    last_timed_out: bool = false,
    next_run_ms: ?i64 = null,
    latest_output: ?[]u8 = null,
    log_path: ?[]u8 = null,
    has_log_file: bool = false,
    status: monitor.Status = .running,
    stop_reason: ?monitor.StopReason = null,
    stop_detail: ?[]u8 = null,
    run_active: bool = false,

    pub fn deinit(self: Row, alloc: Allocator) void {
        alloc.free(self.id);
        alloc.free(self.label);
        alloc.free(self.body);
        if (self.every) |v| alloc.free(v);
        if (self.until) |v| alloc.free(v);
        if (self.latest_output) |v| alloc.free(v);
        if (self.log_path) |v| alloc.free(v);
        if (self.stop_detail) |v| alloc.free(v);
    }
};

/// Returns the keyboard actions available for `row`. Running monitors keep
/// `.stop` first to preserve Enter-to-stop; stopping allows `.stop` only;
/// paused puts `.resume` first; ended offers `.restart`.
pub fn actionsFor(row: Row, out: *[max_actions]Action) []const Action {
    var n: usize = 0;
    switch (row.status) {
        .running => {
            out[n] = .stop;
            n += 1;
            out[n] = .pause;
            n += 1;
            if (row.kind == .scheduled_command) {
                out[n] = .check_now;
                n += 1;
            }
            if (row.kind != .stream) {
                out[n] = .change_interval;
                n += 1;
            }
        },
        .stopping => {
            out[n] = .stop;
            n += 1;
        },
        .paused => {
            out[n] = .@"resume";
            n += 1;
            if (row.kind != .stream) {
                out[n] = .change_interval;
                n += 1;
            }
            out[n] = .stop;
            n += 1;
        },
        .ended => {
            out[n] = .restart;
            n += 1;
        },
    }
    if (row.kind != .reminder and row.has_log_file) {
        out[n] = .view_log;
        n += 1;
    }
    return out[0..n];
}

pub fn actionIndex(row: Row, action: ?Action) ?usize {
    const wanted = action orelse return null;
    var buf: [max_actions]Action = undefined;
    const actions = actionsFor(row, &buf);
    for (actions, 0..) |act, idx| {
        if (act == wanted) return idx;
    }
    return null;
}

pub const LogView = struct {
    request_id: u64 = 0,
    session_id: ?[]u8 = null,
    loading: bool = false,
    error_message: ?[]u8 = null,
    bytes: ?[]u8 = null,
    window_start: u64 = 0,
    window_end: u64 = 0,
    total_bytes: u64 = 0,
    older_bytes: u64 = 0,
    current_bytes: u64 = 0,
    scroll: usize = 0,
    anchor: monitor.LogAnchor = .tail,
    anchor_pending: bool = false,

    pub fn deinit(self: *LogView, alloc: Allocator) void {
        if (self.session_id) |sid| alloc.free(sid);
        if (self.error_message) |msg| alloc.free(msg);
        if (self.bytes) |b| alloc.free(b);
        self.* = .{};
    }

    pub fn hasEarlier(self: LogView) bool {
        return self.window_start > 0;
    }

    pub fn hasLater(self: LogView) bool {
        return self.window_end < self.total_bytes;
    }

    pub fn hasRolled(self: LogView) bool {
        return self.older_bytes > 0;
    }
};

pub const State = struct {
    active: bool = false,
    screen: Screen = .list,
    tab: Tab = .active,
    selected: usize = 0,
    window_start: usize = 0,
    open_id: ?[]u8 = null,
    open_status: ?monitor.Status = null,
    selected_action: ?Action = null,
    detail_action_visible: bool = true,
    detail_scroll: usize = 0,
    feedback: ?[]u8 = null,
    feedback_is_error: bool = false,
    log_view: LogView = .{},
    /// Reference wall-clock ms for live elapsed/countdown rendering while open.
    now_ms: i64 = 0,
    /// Wall-clock ms of the last 1-second live-time redraw tick.
    last_time_refresh_ms: i64 = 0,
    rows: []Row = &.{},

    pub fn deinit(self: *State, alloc: Allocator) void {
        self.clearRows(alloc);
        self.clearOpenId(alloc);
        self.clearFeedback(alloc);
        self.log_view.deinit(alloc);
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
        self.open_status = null;
    }

    pub fn clearFeedback(self: *State, alloc: Allocator) void {
        if (self.feedback) |msg| alloc.free(msg);
        self.feedback = null;
        self.feedback_is_error = false;
    }

    pub fn setFeedback(self: *State, alloc: Allocator, text: []const u8, is_error: bool) Allocator.Error!void {
        const copy = try alloc.dupe(u8, text);
        self.clearFeedback(alloc);
        self.feedback = copy;
        self.feedback_is_error = is_error;
    }

    pub fn openRow(self: State) ?Row {
        const id = self.open_id orelse return null;
        for (self.rows) |row| {
            if (std.mem.eql(u8, row.id, id)) return row;
        }
        return null;
    }

    pub fn hasRecentRows(self: State) bool {
        for (self.rows) |row| {
            if (row.status == .ended) return true;
        }
        return false;
    }

    /// Replaces cached rows while keeping selection pinned to the same monitor
    /// ID within the active filtered list. Keep the selected action by value.
    /// Only a completed pause selects its inverse. In particular, Stop must
    /// never become Restart when a monitor ends.
    pub fn replaceRows(self: *State, alloc: Allocator, next: []Row, filter: []const u8) void {
        var prev_id_buf: [64]u8 = undefined;
        var tab_buf: [monitor.max_menu_rows]Row = undefined;
        const prev_rows = filterTabRows(self.rows, self.tab, filter, &tab_buf);
        const prev_selected_id: ?[]const u8 = if (self.selected < prev_rows.len and prev_rows[self.selected].id.len <= prev_id_buf.len) blk: {
            const id = prev_rows[self.selected].id;
            @memcpy(prev_id_buf[0..id.len], id);
            break :blk prev_id_buf[0..id.len];
        } else null;

        self.clearRows(alloc);
        self.rows = next;
        if (self.tab == .recent and !self.hasRecentRows()) {
            self.tab = .active;
        }
        if (self.screen != .list) {
            if (self.openRow()) |row| {
                // A running process can pass through stopping before the next refresh.
                const waiting_for_pause = self.selected_action == .pause or
                    (self.open_status == .stopping and self.selected_action == null);
                if (row.status == .paused and waiting_for_pause) {
                    self.selected_action = .@"resume";
                } else if (actionIndex(row, self.selected_action) == null) {
                    self.selected_action = null;
                }
                self.open_status = row.status;
                if (self.screen == .edit_interval and (row.status == .ended or row.status == .stopping or row.kind == .stream)) {
                    self.screen = .detail;
                }
            } else {
                self.screen = .list;
                self.clearOpenId(alloc);
                self.selected_action = null;
                self.detail_scroll = 0;
                self.clearFeedback(alloc);
                self.log_view.deinit(alloc);
            }
        }
        const next_rows = filterTabRows(self.rows, self.tab, filter, &tab_buf);
        if (next_rows.len == 0) {
            self.selected = 0;
            self.window_start = 0;
            return;
        }
        if (prev_selected_id) |id| {
            for (next_rows, 0..) |row, idx| {
                if (std.mem.eql(u8, row.id, id)) {
                    self.selected = idx;
                    if (self.window_start > idx) self.window_start = idx;
                    return;
                }
            }
        }
        if (self.selected >= next_rows.len) {
            self.selected = next_rows.len - 1;
        }
        if (self.window_start > self.selected) self.window_start = self.selected;
    }

    pub fn openDetail(self: *State, alloc: Allocator, row: Row) Allocator.Error!void {
        const copy = try alloc.dupe(u8, row.id);
        self.clearOpenId(alloc);
        self.clearFeedback(alloc);
        self.log_view.deinit(alloc);
        self.open_id = copy;
        self.open_status = row.status;
        self.screen = .detail;
        self.detail_scroll = 0;
        self.detail_action_visible = true;
        var act_buf: [max_actions]Action = undefined;
        const actions = actionsFor(row, &act_buf);
        self.selected_action = if (actions.len > 0) actions[0] else null;
    }

    pub fn syncOpenSelection(self: *State, row: Row, preferred: ?Action) void {
        self.open_status = row.status;
        self.selected_action = if (actionIndex(row, preferred) != null) preferred else null;
    }

    pub fn closeDetail(self: *State, alloc: Allocator) void {
        self.screen = .list;
        self.clearOpenId(alloc);
        self.clearFeedback(alloc);
        self.log_view.deinit(alloc);
        self.selected_action = null;
        self.detail_action_visible = true;
        self.detail_scroll = 0;
    }

    pub fn beginLogView(
        self: *State,
        alloc: Allocator,
        request_id: u64,
        session_id: []const u8,
        anchor: monitor.LogAnchor,
        keep_existing_bytes: bool,
    ) Allocator.Error!void {
        const sid_copy = try alloc.dupe(u8, session_id);
        errdefer alloc.free(sid_copy);
        if (!keep_existing_bytes) {
            self.log_view.deinit(alloc);
        } else {
            if (self.log_view.session_id) |old| alloc.free(old);
            self.log_view.session_id = null;
            if (self.log_view.error_message) |msg| alloc.free(msg);
            self.log_view.error_message = null;
        }
        self.log_view.session_id = sid_copy;
        self.log_view.request_id = request_id;
        self.log_view.loading = true;
        self.log_view.anchor = anchor;
        self.log_view.anchor_pending = false;
        self.screen = .log_view;
    }

    /// Applies a completed background log-page load iff `self.screen == .log_view`
    /// and `load.request_id` matches the active viewer token. Returns true when
    /// the viewer state changed.
    pub fn applyLogLoad(self: *State, alloc: Allocator, load: monitor.CompletedLogLoad) Allocator.Error!bool {
        if (!self.active or self.screen != .log_view or self.log_view.request_id != load.request_id) {
            return false;
        }
        if (self.log_view.error_message) |msg| {
            alloc.free(msg);
            self.log_view.error_message = null;
        }
        if (self.log_view.bytes) |b| {
            alloc.free(b);
            self.log_view.bytes = null;
        }
        self.log_view.loading = false;
        switch (load.result) {
            .loaded => |page| {
                self.log_view.bytes = if (page.bytes.len > 0) try alloc.dupe(u8, page.bytes) else null;
                self.log_view.window_start = page.window_start;
                self.log_view.window_end = page.window_end;
                self.log_view.total_bytes = page.total_bytes;
                self.log_view.older_bytes = page.older_bytes;
                self.log_view.current_bytes = page.current_bytes;
                self.log_view.anchor = load.anchor;
                self.log_view.anchor_pending = true;
                self.log_view.scroll = 0;
            },
            .missing => {
                self.log_view.window_start = 0;
                self.log_view.window_end = 0;
                self.log_view.total_bytes = 0;
                self.log_view.older_bytes = 0;
                self.log_view.current_bytes = 0;
                self.log_view.error_message = try alloc.dupe(u8, "No log output available yet.");
            },
            .unsafe_path => {
                self.log_view.window_start = 0;
                self.log_view.window_end = 0;
                self.log_view.total_bytes = 0;
                self.log_view.older_bytes = 0;
                self.log_view.current_bytes = 0;
                self.log_view.error_message = try alloc.dupe(u8, "Log file could not be opened safely (only regular log files are readable).");
            },
            .unreadable => {
                self.log_view.window_start = 0;
                self.log_view.window_end = 0;
                self.log_view.total_bytes = 0;
                self.log_view.older_bytes = 0;
                self.log_view.current_bytes = 0;
                self.log_view.error_message = try alloc.dupe(u8, "Log file could not be read.");
            },
        }
        return true;
    }

    pub fn closeLogView(self: *State, alloc: Allocator) void {
        self.log_view.deinit(alloc);
        self.screen = .detail;
    }

    pub fn beginEditInterval(self: *State, alloc: Allocator) void {
        self.screen = .edit_interval;
        self.clearFeedback(alloc);
    }

    pub fn cancelEditInterval(self: *State, alloc: Allocator) void {
        self.screen = .detail;
        self.clearFeedback(alloc);
    }

    pub fn close(self: *State, alloc: Allocator) void {
        self.deinit(alloc);
    }
};

pub fn kindLabel(kind: monitor.SourceKind) []const u8 {
    return switch (kind) {
        .stream => "watch",
        .scheduled_command => "schedule",
        .reminder => "reminder",
    };
}

fn statusWord(status: monitor.Status) []const u8 {
    return switch (status) {
        .running => "running",
        .stopping => "stopping",
        .paused => "paused",
        .ended => "ended",
    };
}

pub fn formatStopReason(buf: []u8, row: Row) []const u8 {
    const reason = row.stop_reason orelse return "ended";
    var writer = std.Io.Writer.fixed(buf);
    writer.writeAll(reason.label()) catch return writer.buffered();
    if (row.stop_detail) |detail| {
        if (detail.len > 0) {
            fmt_rt.print(&writer, " ({s})", .{detail}) catch return writer.buffered();
        }
    }
    return writer.buffered();
}

pub fn effectiveLiveState(row: Row) LiveState {
    if (row.live_state) |state| return state;
    return switch (row.kind) {
        .stream => .watching,
        .scheduled_command => .waiting,
        .reminder => .reminder,
    };
}

pub fn liveStateLabel(state: LiveState) []const u8 {
    return switch (state) {
        .watching => "watching",
        .checking => "checking",
        .waiting => "waiting",
        .reminder => "reminder",
    };
}

pub fn remainingEvents(events_emitted: u32) u32 {
    return monitor.max_events -| events_emitted;
}

/// Highest-priority active warning for a live monitor row:
/// timeout > failure > low events (<= 10/100 remaining).
pub fn primaryWarning(row: Row) ?RowWarning {
    if (row.last_timed_out) return .timed_out;
    if (row.last_exit_code) |code| {
        if (code != 0) return .{ .failed = code };
    }
    const rem = remainingEvents(row.events_emitted);
    if (rem <= monitor.low_events_warning_remaining) return .{ .low_events = rem };
    return null;
}

/// Compact human duration (clamping negative clock jumps to `0s`).
pub fn formatDuration(buf: []u8, ms: i64) []const u8 {
    const clamped: u64 = if (ms <= 0) 0 else @intCast(@divTrunc(ms, std.time.ms_per_s));
    if (clamped < 60) {
        return std.mem.print(buf, "{d}s", .{clamped}) catch "0s";
    }
    if (clamped < 3600) {
        const mins = clamped / 60;
        const secs = clamped % 60;
        if (secs == 0) return std.mem.print(buf, "{d}m", .{mins}) catch "0m";
        return std.mem.print(buf, "{d}m {d}s", .{ mins, secs }) catch "0m";
    }
    if (clamped < 86_400) {
        const hours = clamped / 3600;
        const mins = (clamped % 3600) / 60;
        if (mins == 0) return std.mem.print(buf, "{d}h", .{hours}) catch "0h";
        return std.mem.print(buf, "{d}h {d}m", .{ hours, mins }) catch "0h";
    }
    const days = clamped / 86_400;
    const hours = (clamped % 86_400) / 3600;
    if (hours == 0) return std.mem.print(buf, "{d}d", .{days}) catch "0d";
    return std.mem.print(buf, "{d}d {d}h", .{ days, hours }) catch "0d";
}

/// Countdown to `next_run_ms` relative to `now_ms`, or empty when `now_ms <= 0`.
pub fn formatCountdown(buf: []u8, next_run_ms: i64, now_ms: i64) []const u8 {
    if (now_ms <= 0) return "";
    const diff = next_run_ms -| now_ms;
    if (diff <= 0) return "due now";
    const ceil_secs: i64 = @divCeil(diff, std.time.ms_per_s);
    var dur_buf: [32]u8 = undefined;
    const dur = formatDuration(&dur_buf, ceil_secs *| std.time.ms_per_s);
    return std.mem.print(buf, "in {s}", .{dur}) catch "";
}

/// Local wall-clock time (`HH:MM:SS` on the same local date as `now_ms`, or
/// `YYYY-MM-DD HH:MM:SS` on a different date). Returns null outside 1970..9999.
pub fn formatClockTime(buf: []u8, timestamp_ms: i64, now_ms: i64) ?[]const u8 {
    if (timestamp_ms <= 0) return null;
    const reading = local_time.local(timestamp_ms) orelse return null;
    const same_day = blk: {
        if (now_ms <= 0) break :blk true;
        const now_reading = local_time.local(now_ms) orelse break :blk true;
        break :blk reading.year == now_reading.year and
            reading.month == now_reading.month and
            reading.day == now_reading.day;
    };
    if (same_day) {
        return std.mem.print(buf, "{d:0>2}:{d:0>2}:{d:0>2}", .{
            reading.hour,
            reading.minute,
            reading.second,
        }) catch null;
    }
    return std.mem.print(buf, "{d:0>4}-{d:0>2}-{d:0>2} {d:0>2}:{d:0>2}:{d:0>2}", .{
        reading.year,
        reading.month.numeric(),
        reading.day,
        reading.hour,
        reading.minute,
        reading.second,
    }) catch null;
}

fn copyInto(buf: []u8, src: []const u8) []const u8 {
    if (src.len > buf.len) return "";
    @memcpy(buf[0..src.len], src);
    return buf[0..src.len];
}

/// Formats `started` fact value: `<HH:MM:SS> · <elapsed>` (or `<HH:MM:SS>` when
/// `now_ms <= 0` or `buf` only fits the clock time). Always returns a slice of
/// `buf` or empty.
pub fn formatStarted(buf: []u8, started_at_ms: i64, now_ms: i64) []const u8 {
    var clock_buf: [32]u8 = undefined;
    const clock = formatClockTime(&clock_buf, started_at_ms, now_ms) orelse return "";
    if (now_ms <= 0) return copyInto(buf, clock);
    var dur_buf: [32]u8 = undefined;
    const elapsed = formatDuration(&dur_buf, now_ms -| started_at_ms);
    return std.mem.print(buf, "{s} · {s}", .{ clock, elapsed }) catch copyInto(buf, clock);
}

/// Formats the `last` check/output/firing fact value with outcome and timing.
pub fn formatLastCheck(buf: []u8, row: Row, now_ms: i64, compact: bool) []const u8 {
    var writer = std.Io.Writer.fixed(buf);
    const state = effectiveLiveState(row);
    const check_ms = row.last_check_ms orelse {
        return switch (row.kind) {
            .scheduled_command => if (state == .checking)
                (if (compact) "checking…" else "running first check")
            else
                "none yet",
            .stream => "no output yet",
            .reminder => "not fired yet",
        };
    };
    switch (row.kind) {
        .scheduled_command => {
            if (row.last_timed_out) {
                writer.writeAll(if (compact) "timed out" else "check timed out") catch return writer.buffered();
            } else if (row.last_exit_code) |code| {
                if (code == 0) {
                    writer.writeAll(if (compact) "exit 0" else "check ok (exit 0)") catch return writer.buffered();
                } else {
                    if (compact) {
                        fmt_rt.print(&writer, "exit {d}", .{code}) catch return writer.buffered();
                    } else {
                        fmt_rt.print(&writer, "check failed (exit {d})", .{code}) catch return writer.buffered();
                    }
                }
            } else {
                writer.writeAll("checked") catch return writer.buffered();
            }
        },
        .stream => writer.writeAll("output") catch return writer.buffered(),
        .reminder => writer.writeAll("fired") catch return writer.buffered(),
    }
    if (now_ms > 0) {
        const diff = now_ms -| check_ms;
        if (diff < std.time.ms_per_s) {
            writer.writeAll(" · just now") catch return writer.buffered();
        } else {
            var ago_buf: [32]u8 = undefined;
            const ago = formatDuration(&ago_buf, diff);
            fmt_rt.print(&writer, " · {s} ago", .{ago}) catch return writer.buffered();
        }
    }
    if (!compact) {
        var clock_buf: [32]u8 = undefined;
        if (formatClockTime(&clock_buf, check_ms, now_ms)) |clock| {
            fmt_rt.print(&writer, " ({s})", .{clock}) catch return writer.buffered();
        }
    }
    return writer.buffered();
}

/// Formats the detail `warning` fact value in priority order (timeout > failure > low events),
/// making failed/timed-out scheduled checks clearly distinct from stopped watches,
/// and noting low remaining events when a higher-priority warning is also active.
pub fn formatWarning(buf: []u8, row: Row, compact: bool) []const u8 {
    const primary = primaryWarning(row) orelse return "";
    var writer = std.Io.Writer.fixed(buf);
    const rem = remainingEvents(row.events_emitted);
    switch (primary) {
        .timed_out => {
            if (compact) {
                writer.writeAll(if (rem <= monitor.low_events_warning_remaining) "timed out" else "timed out · retrying") catch return writer.buffered();
            } else {
                writer.writeAll("last check timed out (retrying)") catch return writer.buffered();
            }
            if (rem <= monitor.low_events_warning_remaining) {
                fmt_rt.print(&writer, " · {d} left", .{rem}) catch return writer.buffered();
            }
        },
        .failed => |code| {
            if (compact) {
                if (rem <= monitor.low_events_warning_remaining) {
                    fmt_rt.print(&writer, "exit {d}", .{code}) catch return writer.buffered();
                } else {
                    fmt_rt.print(&writer, "exit {d} · retrying", .{code}) catch return writer.buffered();
                }
            } else {
                fmt_rt.print(&writer, "last check failed (exit {d}; retrying)", .{code}) catch return writer.buffered();
            }
            if (rem <= monitor.low_events_warning_remaining) {
                fmt_rt.print(&writer, " · {d} left", .{rem}) catch return writer.buffered();
            }
        },
        .low_events => |left| {
            if (compact) {
                fmt_rt.print(&writer, "{d}/{d} left", .{ left, monitor.max_events }) catch return writer.buffered();
            } else {
                fmt_rt.print(&writer, "{d}/{d} events remaining", .{ left, monitor.max_events }) catch return writer.buffered();
            }
        },
    }
    return writer.buffered();
}

/// Builds the short list-row summary for active, stopping, paused, and ended rows.
pub fn formatSummary(buf: []u8, row: Row) []const u8 {
    var writer = std.Io.Writer.fixed(buf);
    if (row.status == .ended) {
        var reason_buf: [128]u8 = undefined;
        const reason = formatStopReason(&reason_buf, row);
        fmt_rt.print(&writer, "{s} · {d}/{d}", .{ reason, row.events_emitted, monitor.max_events }) catch return writer.buffered();
        return writer.buffered();
    }
    var has_prefix = false;
    if (row.status == .stopping) {
        if (row.stop_detail) |detail| {
            if (detail.len > 0) {
                fmt_rt.print(&writer, "stopping ({s})", .{detail}) catch return writer.buffered();
            } else {
                writer.writeAll("stopping") catch return writer.buffered();
            }
        } else {
            writer.writeAll("stopping") catch return writer.buffered();
        }
        has_prefix = true;
    } else if (row.status == .paused) {
        writer.writeAll("paused") catch return writer.buffered();
        has_prefix = true;
    }
    if (row.every) |every| {
        if (every.len > 0) {
            if (has_prefix) writer.writeAll(" · ") catch return writer.buffered();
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

/// Builds the list-row summary: paused/stopping/ended use controls' concise
/// status summary, while running monitors include priority warning, live state,
/// cadence, next countdown (including reminders) or elapsed time, event usage,
/// and `until`.
pub fn formatListSummary(buf: []u8, row: Row, now_ms: i64) []const u8 {
    if (row.status != .running) return formatSummary(buf, row);
    var writer = std.Io.Writer.fixed(buf);
    var has_prefix = false;
    if (primaryWarning(row)) |warn| {
        switch (warn) {
            .timed_out => writer.writeAll("! timed out") catch return writer.buffered(),
            .failed => |code| fmt_rt.print(&writer, "! exit {d}", .{code}) catch return writer.buffered(),
            .low_events => |rem| fmt_rt.print(&writer, "! {d} left", .{rem}) catch return writer.buffered(),
        }
        has_prefix = true;
    }
    const state = effectiveLiveState(row);
    if (state != .reminder) {
        if (has_prefix) writer.writeAll(" · ") catch return writer.buffered();
        writer.writeAll(liveStateLabel(state)) catch return writer.buffered();
        has_prefix = true;
    }
    if (row.every) |every| {
        if (every.len > 0) {
            if (has_prefix) writer.writeAll(" · ") catch return writer.buffered();
            fmt_rt.print(&writer, "every {s}", .{every}) catch return writer.buffered();
            has_prefix = true;
        }
    }
    if (row.next_run_ms) |next_ms| {
        var cd_buf: [40]u8 = undefined;
        const cd = formatCountdown(&cd_buf, next_ms, now_ms);
        if (cd.len > 0) {
            if (has_prefix) writer.writeAll(" · ") catch return writer.buffered();
            writer.writeAll(cd) catch return writer.buffered();
            has_prefix = true;
        }
    } else if (row.started_at_ms > 0 and now_ms > 0) {
        var el_buf: [32]u8 = undefined;
        const elapsed = formatDuration(&el_buf, now_ms -| row.started_at_ms);
        if (has_prefix) writer.writeAll(" · ") catch return writer.buffered();
        writer.writeAll(elapsed) catch return writer.buffered();
        has_prefix = true;
    }
    if (has_prefix) writer.writeAll(" · ") catch return writer.buffered();
    fmt_rt.print(&writer, "{d}/{d}", .{ row.events_emitted, monitor.max_events }) catch return writer.buffered();
    if (row.until) |until| {
        if (until.len > 0) {
            fmt_rt.print(&writer, " · until {s}", .{until}) catch return writer.buffered();
        }
    }
    return writer.buffered();
}

pub fn matchesFilter(row: Row, query: []const u8) bool {
    const trimmed = std.mem.trim(u8, query, " \t\r\n");
    if (trimmed.len == 0) return true;
    var reason_buf: [128]u8 = undefined;
    const reason = if (row.status == .ended) formatStopReason(&reason_buf, row) else (row.stop_detail orelse "");
    var warn_buf: [64]u8 = undefined;
    const warn_text = if (row.status == .running) formatWarning(&warn_buf, row, false) else "";
    var tokens = std.mem.tokenizeAny(u8, trimmed, " \t\r\n");
    while (tokens.next()) |token| {
        const hit = containsIgnoreCase(row.id, token) or
            containsIgnoreCase(row.label, token) or
            containsIgnoreCase(kindLabel(row.kind), token) or
            containsIgnoreCase(statusWord(row.status), token) or
            containsIgnoreCase(reason, token) or
            (row.status == .running and containsIgnoreCase(liveStateLabel(effectiveLiveState(row)), token)) or
            containsIgnoreCase(row.body, token) or
            (if (row.every) |e| containsIgnoreCase(e, token) else false) or
            (if (row.until) |u| containsIgnoreCase(u, token) else false) or
            (if (warn_text.len > 0) containsIgnoreCase(warn_text, token) else false);
        if (!hit) return false;
    }
    return true;
}

pub fn filterTabRows(rows: []const Row, tab: Tab, query: []const u8, out: []Row) []const Row {
    const trimmed = std.mem.trim(u8, query, " \t\r\n");
    var count: usize = 0;
    for (rows) |row| {
        if (count >= out.len) break;
        const in_tab = switch (tab) {
            .active => row.status != .ended,
            .recent => row.status == .ended,
        };
        if (!in_tab) continue;
        if (trimmed.len == 0 or matchesFilter(row, trimmed)) {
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

fn testRow(alloc: Allocator, id: []const u8, label: []const u8, kind: monitor.SourceKind, status: monitor.Status) !Row {
    return .{
        .id = try alloc.dupe(u8, id),
        .label = try alloc.dupe(u8, label),
        .kind = kind,
        .body = try alloc.dupe(u8, "cmd"),
        .status = status,
    };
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
    first[0] = try testRow(alloc, "mon-1", "a", .stream, .running);
    first[1] = try testRow(alloc, "mon-2", "b", .stream, .running);
    state.rows = first;

    const next = try alloc.alloc(Row, 2);
    next[0] = try testRow(alloc, "mon-2", "b", .stream, .running);
    next[1] = try testRow(alloc, "mon-3", "c", .stream, .running);
    state.replaceRows(alloc, next, "");

    try std.testing.expectEqual(@as(usize, 0), state.selected);
    try std.testing.expectEqualStrings("mon-2", state.rows[state.selected].id);
}

test "monitor controls: menu actions, stopping state, filtered selection preservation, and anti-stale-action safety" {
    const alloc = std.testing.allocator;
    var act_buf: [max_actions]Action = undefined;
    var sum_buf: [256]u8 = undefined;

    const stopping_watch = Row{
        .id = @constCast("mon-1"),
        .label = @constCast("watch"),
        .kind = .stream,
        .body = @constCast("tail -f log"),
        .status = .stopping,
        .stop_detail = @constCast("StopTimedOut"),
    };
    try std.testing.expectEqualSlices(Action, &.{.stop}, actionsFor(stopping_watch, &act_buf));
    try std.testing.expectEqualStrings("stopping (StopTimedOut) · 0/100", formatSummary(&sum_buf, stopping_watch));

    // Preserve selection inside filtered rows when searching.
    var state: State = .{ .active = true, .screen = .list, .selected = 1 };
    defer state.deinit(alloc);
    const initial = try alloc.alloc(Row, 3);
    initial[0] = try testRow(alloc, "mon-1", "alpha", .stream, .running);
    initial[1] = try testRow(alloc, "mon-2", "beta prod", .stream, .running);
    initial[2] = try testRow(alloc, "mon-3", "gamma prod", .stream, .running);
    state.rows = initial;

    // Under filter "prod", index 1 is mon-3 (gamma prod). When mon-2 disappears, selection stays on mon-3 (now index 0).
    const after_filter_update = try alloc.alloc(Row, 2);
    after_filter_update[0] = try testRow(alloc, "mon-1", "alpha", .stream, .running);
    after_filter_update[1] = try testRow(alloc, "mon-3", "gamma prod", .stream, .running);
    state.replaceRows(alloc, after_filter_update, "prod");
    try std.testing.expectEqual(@as(usize, 0), state.selected);
    var fbuf: [monitor.max_menu_rows]Row = undefined;
    const kept = filterTabRows(state.rows, .active, "prod", &fbuf);
    try std.testing.expectEqualStrings("mon-3", kept[state.selected].id);

    // Anti-stale-action: Stop selected on running mon-3 must NOT turn into Restart if mon-3 ends in background.
    try state.openDetail(alloc, kept[0]);
    try std.testing.expectEqual(@as(?Action, .stop), state.selected_action);

    const ended_update = try alloc.alloc(Row, 2);
    ended_update[0] = try testRow(alloc, "mon-1", "alpha", .stream, .running);
    ended_update[1] = try testRow(alloc, "mon-3", "gamma prod", .stream, .ended);
    ended_update[1].stop_reason = .command_ended;
    state.replaceRows(alloc, ended_update, "prod");
    try std.testing.expectEqual(Screen.detail, state.screen);
    try std.testing.expectEqual(@as(?Action, null), state.selected_action);

    // If mon-1 had Stop selected while running and becomes paused, Stop stays Stop (never becomes Resume).
    try state.openDetail(alloc, state.rows[0]);
    try std.testing.expectEqual(@as(?Action, .stop), state.selected_action);
    const paused_update = try alloc.alloc(Row, 1);
    paused_update[0] = try testRow(alloc, "mon-1", "alpha", .stream, .paused);
    state.replaceRows(alloc, paused_update, "");
    try std.testing.expectEqual(@as(?Action, .stop), state.selected_action);
}

test "monitor pause selects Resume on completion unless the user moved to another control" {
    const alloc = std.testing.allocator;
    var state: State = .{ .active = true };
    defer state.deinit(alloc);
    state.rows = try alloc.alloc(Row, 1);
    state.rows[0] = try testRow(alloc, "mon-1", "logs", .stream, .running);
    try state.openDetail(alloc, state.rows[0]);
    state.selected_action = .pause;

    // A fast stop can finish before the first refresh.
    const paused = try alloc.alloc(Row, 1);
    paused[0] = try testRow(alloc, "mon-1", "logs", .stream, .paused);
    state.replaceRows(alloc, paused, "");
    try std.testing.expectEqual(@as(?Action, .@"resume"), state.selected_action);

    const stopping = try alloc.alloc(Row, 1);
    stopping[0] = try testRow(alloc, "mon-1", "logs", .stream, .stopping);
    state.replaceRows(alloc, stopping, "");
    state.selected_action = .stop;
    const completed = try alloc.alloc(Row, 1);
    completed[0] = try testRow(alloc, "mon-1", "logs", .stream, .paused);
    state.replaceRows(alloc, completed, "");
    try std.testing.expectEqual(@as(?Action, .stop), state.selected_action);
}

test "monitor details: duration, clock time, countdown, and backward clock jump safety" {
    var buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings("0s", formatDuration(&buf, -5_000));
    try std.testing.expectEqualStrings("0s", formatDuration(&buf, 0));
    try std.testing.expectEqualStrings("42s", formatDuration(&buf, 42_500));
    try std.testing.expectEqualStrings("5m", formatDuration(&buf, 300_000));
    try std.testing.expectEqualStrings("4m 52s", formatDuration(&buf, 292_000));
    try std.testing.expectEqualStrings("2h 15m", formatDuration(&buf, (2 * 3600 + 15 * 60) * 1000));
    try std.testing.expectEqualStrings("1d 3h", formatDuration(&buf, 27 * 3600 * 1000));

    // Countdown rounds sub-second remainders up and clamps past due to `due now`.
    try std.testing.expectEqualStrings("", formatCountdown(&buf, 10_000, 0));
    try std.testing.expectEqualStrings("due now", formatCountdown(&buf, 10_000, 10_000));
    try std.testing.expectEqualStrings("due now", formatCountdown(&buf, 10_000, 12_000));
    try std.testing.expectEqualStrings("in 1s", formatCountdown(&buf, 10_400, 10_000));
    try std.testing.expectEqualStrings("in 4m 52s", formatCountdown(&buf, 302_000, 10_000));

    // Local clock formatting uses UTC in test builds (`local_time.test_zone`).
    const day1_ms: i64 = 1_765_890_000_000; // 2025-12-16 13:00:00 UTC
    const same_day_later = day1_ms + 125_000;
    const next_day_ms = day1_ms + 86_400_000;
    try std.testing.expectEqualStrings("13:00:00", formatClockTime(&buf, day1_ms, same_day_later).?);
    try std.testing.expectEqualStrings("2025-12-16 13:00:00", formatClockTime(&buf, day1_ms, next_day_ms).?);
    try std.testing.expectEqualStrings("13:00:00 · 2m 5s", formatStarted(&buf, day1_ms, same_day_later));
    // Backward clock jump clamps elapsed to 0s instead of negative.
    try std.testing.expectEqualStrings("13:00:00 · 0s", formatStarted(&buf, day1_ms, day1_ms - 5_000));

    // Short buffers never return a slice of formatStarted's local stack buffer.
    var exact_clock: [8]u8 = @splat(0);
    const short8 = formatStarted(&exact_clock, day1_ms, same_day_later);
    try std.testing.expectEqualStrings("13:00:00", short8);
    try std.testing.expect(@intFromPtr(short8.ptr) >= @intFromPtr(&exact_clock[0]) and
        @intFromPtr(short8.ptr) + short8.len <= @intFromPtr(&exact_clock[0]) + exact_clock.len);

    var partial_buf: [10]u8 = @splat(0);
    const short10 = formatStarted(&partial_buf, day1_ms, same_day_later);
    try std.testing.expectEqualStrings("13:00:00", short10);
    try std.testing.expect(@intFromPtr(short10.ptr) >= @intFromPtr(&partial_buf[0]) and
        @intFromPtr(short10.ptr) + short10.len <= @intFromPtr(&partial_buf[0]) + partial_buf.len);

    var tiny_buf: [3]u8 = @splat(0);
    try std.testing.expectEqualStrings("", formatStarted(&tiny_buf, day1_ms, same_day_later));
    var empty_buf: [0]u8 = .{};
    try std.testing.expectEqualStrings("", formatStarted(&empty_buf, day1_ms, same_day_later));
}

test "monitor details: warning priority ranks timeout over failure over 10/100 remaining" {
    var buf: [128]u8 = undefined;
    var row = Row{
        .id = @constCast("mon-1"),
        .label = @constCast("ci"),
        .kind = .scheduled_command,
        .live_state = .waiting,
        .body = @constCast("echo ok"),
        .every = @constCast("1m"),
        .events_emitted = 89,
    };
    try std.testing.expectEqual(@as(u32, 11), remainingEvents(row.events_emitted));
    try std.testing.expect(primaryWarning(row) == null);

    // Exactly 10/100 remaining triggers low_events warning.
    row.events_emitted = 90;
    try std.testing.expectEqual(RowWarning{ .low_events = 10 }, primaryWarning(row).?);
    try std.testing.expectEqualStrings("10/100 events remaining", formatWarning(&buf, row, false));

    // Non-zero exit beats low_events in priority, clearly states retrying, and notes remaining count.
    row.last_exit_code = 7;
    try std.testing.expectEqual(RowWarning{ .failed = 7 }, primaryWarning(row).?);
    try std.testing.expectEqualStrings("last check failed (exit 7; retrying) · 10 left", formatWarning(&buf, row, false));

    // Timeout beats both failure and low_events and clearly states retrying.
    row.last_timed_out = true;
    try std.testing.expectEqual(RowWarning.timed_out, primaryWarning(row).?);
    try std.testing.expectEqualStrings("last check timed out (retrying) · 10 left", formatWarning(&buf, row, false));
}

test "monitor details: formatListSummary and matchesFilter expose live states, countdowns, and warnings" {
    var buf: [256]u8 = undefined;
    const now_ms: i64 = 1_765_890_100_000;
    const sched = Row{
        .id = @constCast("mon-1"),
        .label = @constCast("ci"),
        .kind = .scheduled_command,
        .live_state = .checking,
        .body = @constCast("echo ok"),
        .every = @constCast("5m"),
        .until = @constCast("^GREEN$"),
        .events_emitted = 2,
        .started_at_ms = now_ms - 65_000,
        .next_run_ms = now_ms + 235_000,
    };
    try std.testing.expectEqualStrings("checking · every 5m · in 3m 55s · 2/100 · until ^GREEN$", formatListSummary(&buf, sched, now_ms));
    try std.testing.expect(matchesFilter(sched, "checking"));

    const reminder = Row{
        .id = @constCast("mon-2"),
        .label = @constCast("standup"),
        .kind = .reminder,
        .live_state = .reminder,
        .body = @constCast("Check PRs"),
        .every = @constCast("1d"),
        .events_emitted = 1,
        .next_run_ms = now_ms + 3600_000,
    };
    try std.testing.expectEqualStrings("every 1d · in 1h · 1/100", formatListSummary(&buf, reminder, now_ms));

    const stream = Row{
        .id = @constCast("mon-3"),
        .label = @constCast("logs"),
        .kind = .stream,
        .live_state = .watching,
        .body = @constCast("tail -f app.log"),
        .events_emitted = 90,
        .started_at_ms = now_ms - 12_000,
    };
    try std.testing.expectEqualStrings("! 10 left · watching · 12s · 90/100", formatListSummary(&buf, stream, now_ms));
    try std.testing.expect(matchesFilter(stream, "watching"));
}

test "monitor log: View log appears after existing actions for live, paused, stopping, and ended watches with logs, never reminders" {
    const alloc = std.testing.allocator;
    var act_buf: [max_actions]Action = undefined;

    const live_sched = Row{
        .id = @constCast("mon-1"),
        .label = @constCast("ci"),
        .kind = .scheduled_command,
        .body = @constCast("echo ok"),
        .status = .running,
        .has_log_file = true,
    };
    try std.testing.expectEqualSlices(Action, &.{ .stop, .pause, .check_now, .change_interval, .view_log }, actionsFor(live_sched, &act_buf));

    const live_stream = Row{
        .id = @constCast("mon-2"),
        .label = @constCast("watch"),
        .kind = .stream,
        .body = @constCast("tail -f log"),
        .status = .running,
        .has_log_file = true,
    };
    try std.testing.expectEqualSlices(Action, &.{ .stop, .pause, .view_log }, actionsFor(live_stream, &act_buf));

    const paused_stream = Row{
        .id = @constCast("mon-2"),
        .label = @constCast("watch"),
        .kind = .stream,
        .body = @constCast("tail -f log"),
        .status = .paused,
        .has_log_file = true,
    };
    try std.testing.expectEqualSlices(Action, &.{ .@"resume", .stop, .view_log }, actionsFor(paused_stream, &act_buf));

    const ended_stream = Row{
        .id = @constCast("mon-2"),
        .label = @constCast("watch"),
        .kind = .stream,
        .body = @constCast("tail -f log"),
        .status = .ended,
        .has_log_file = true,
    };
    try std.testing.expectEqualSlices(Action, &.{ .restart, .view_log }, actionsFor(ended_stream, &act_buf));

    const reminder_row = Row{
        .id = @constCast("mon-3"),
        .label = @constCast("rem"),
        .kind = .reminder,
        .body = @constCast("ping"),
        .status = .running,
        .has_log_file = true,
    };
    try std.testing.expectEqualSlices(Action, &.{ .stop, .pause, .change_interval }, actionsFor(reminder_row, &act_buf));

    // Stale request ID is ignored by applyLogLoad and closeLogView frees bytes cleanly.
    var state: State = .{ .active = true, .screen = .detail };
    defer state.deinit(alloc);
    try state.beginLogView(alloc, 7, "sess-1", .tail, false);
    const stale_bytes = try alloc.dupe(u8, "stale");
    const stale_load: monitor.CompletedLogLoad = .{
        .request_id = 6,
        .anchor = .tail,
        .result = .{ .loaded = .{
            .bytes = stale_bytes,
            .window_start = 0,
            .window_end = stale_bytes.len,
            .total_bytes = stale_bytes.len,
            .older_bytes = 0,
            .current_bytes = stale_bytes.len,
        } },
    };
    defer stale_load.deinit(alloc);
    try std.testing.expect(!(try state.applyLogLoad(alloc, stale_load)));
    try std.testing.expect(state.log_view.loading);
    try std.testing.expect(state.log_view.bytes == null);

    const fresh_bytes = try alloc.dupe(u8, "fresh\n");
    const fresh_load: monitor.CompletedLogLoad = .{
        .request_id = 7,
        .anchor = .tail,
        .result = .{ .loaded = .{
            .bytes = fresh_bytes,
            .window_start = 0,
            .window_end = fresh_bytes.len,
            .total_bytes = fresh_bytes.len,
            .older_bytes = 0,
            .current_bytes = fresh_bytes.len,
        } },
    };
    defer fresh_load.deinit(alloc);
    try std.testing.expect(try state.applyLogLoad(alloc, fresh_load));
    try std.testing.expect(!state.log_view.loading);
    try std.testing.expectEqualStrings("fresh\n", state.log_view.bytes.?);
    state.closeLogView(alloc);
    try std.testing.expectEqual(Screen.detail, state.screen);
    try std.testing.expect(state.log_view.bytes == null);
}
