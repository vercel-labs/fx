//! What `/usage` shows for one period, built from a cache entry. Pure;
//! mirrors `ViewOf` in `tests/tla/usage/LeanUsage.tla`: today's numbers count only
//! when they belong to the current UTC day (`TodayIsToday`).

const std = @import("std");
const collections = @import("../core/shared/collections.zig");
const report = @import("report.zig");
const cache = @import("cache.zig");
const sort_utils = @import("../core/shared/sort_utils.zig");

const Allocator = std.mem.Allocator;

pub const Period = enum {
    today,
    days_7,
    /// The calendar month so far, in UTC; matches a monthly budget.
    month,

    pub const all = [_]Period{ .today, .days_7, .month };

    pub fn label(self: Period) []const u8 {
        return switch (self) {
            .today => "today",
            .days_7 => "7d",
            .month => "month",
        };
    }

    pub fn next(self: Period) Period {
        return switch (self) {
            .today => .days_7,
            .days_7 => .month,
            .month => .today,
        };
    }

    pub fn previous(self: Period) Period {
        return switch (self) {
            .today => .month,
            .days_7 => .today,
            .month => .days_7,
        };
    }
};

pub const View = struct {
    arena: std.heap.ArenaAllocator,
    period: Period,
    /// Per-model numbers, highest cost first.
    models: []const report.ModelRow,
    totals: report.Totals,
    /// Whether today's numbers are present for the current UTC day.
    today_current: bool,
    /// For 7d and month: whether the finished days were fetched today.
    finished_current: bool,
    /// When today's numbers were fetched, if any are shown.
    fetched_at_ms: ?i64,
    budget: ?report.Budget,

    pub fn deinit(self: *View) void {
        self.arena.deinit();
    }

    /// Nothing is cached yet for this period.
    pub fn empty(self: View) bool {
        return !self.today_current and (self.period == .today or !self.finished_current) and self.models.len == 0;
    }
};

pub const Availability = struct {
    days_7: bool = true,
    month: bool = true,
};

pub fn build(gpa: Allocator, entry: ?cache.Entry, period: Period, now_ms: i64) Allocator.Error!View {
    return buildParts(gpa, entry, period, now_ms, .{});
}

pub fn buildParts(gpa: Allocator, entry: ?cache.Entry, period: Period, now_ms: i64, available: Availability) Allocator.Error!View {
    var arena = std.heap.ArenaAllocator.init(gpa);
    errdefer arena.deinit();
    const alloc = arena.allocator();
    const day = report.utcDay(now_ms);
    const e = entry orelse cache.Entry{};

    const today: ?cache.Today = if (e.today) |t| (if (t.day == day) t else null) else null;
    const visible_finished = cache.finishedBy(e.finished, now_ms);
    const finished_today = if (visible_finished) |f| f.day == day else false;
    const period_available = switch (period) {
        .today => true,
        .days_7 => available.days_7 and visible_finished != null,
        .month => available.month and visible_finished != null,
    };
    const finished: []const report.ModelRow = if (!period_available) &.{} else switch (period) {
        .today => &.{},
        .days_7 => if (visible_finished) |f| f.days_7 else &.{},
        .month => if (visible_finished) |f| f.month else &.{},
    };
    const show_today = period == .today or (period_available and finished_today);
    const today_rows: []const report.ModelRow = if (show_today and today != null) today.?.models else &.{};

    var merged: collections.List(report.ModelRow) = .empty;
    var totals: report.Totals = .{};
    for ([_][]const report.ModelRow{ finished, today_rows }) |part| {
        for (part) |row| {
            totals.add(row.totals);
            if (find(merged.items, row.model)) |existing| {
                existing.totals.add(row.totals);
            } else {
                try merged.append(alloc, .{ .model = try alloc.dupe(u8, row.model), .totals = row.totals });
            }
        }
    }
    sort_utils.sort(report.ModelRow, merged.items, {}, costDescending);

    return .{
        .arena = arena,
        .period = period,
        .models = merged.items,
        .totals = totals,
        .today_current = today != null and show_today,
        .finished_current = period_available and finished_today,
        .fetched_at_ms = if (today != null and show_today) today.?.at_ms else null,
        .budget = if (e.budget) |b| b.value else null,
    };
}

fn find(rows: []report.ModelRow, model: []const u8) ?*report.ModelRow {
    for (rows) |*row| if (std.mem.eql(u8, row.model, model)) return row;
    return null;
}

fn costDescending(_: void, a: report.ModelRow, b: report.ModelRow) bool {
    if (a.totals.total_cost != b.totals.total_cost) return a.totals.total_cost > b.totals.total_cost;
    return std.mem.lessThan(u8, a.model, b.model);
}

// ---------------------------------------------------------------------------
// Tests

const testing = std.testing;
const day_ms = std.time.ms_per_day;

fn testRow(model: []const u8, cost: f64, requests: u64) report.ModelRow {
    return .{ .model = model, .totals = .{ .request_count = requests, .total_cost = cost } };
}

test "7d adds today's numbers to the finished days, per model" {
    const now: i64 = 20737 * day_ms + 5 * std.time.ms_per_hour;
    const entry: cache.Entry = .{
        .today = .{ .day = 20737, .at_ms = now - 1000, .models = &.{ testRow("a", 1, 1), testRow("b", 4, 2) } },
        .finished = .{ .day = 20737, .at_ms = now - 1000, .days_7 = &.{testRow("a", 10, 5)}, .month = &.{testRow("a", 30, 9)} },
        .budget = .{ .at_ms = now, .value = .{ .limit = 100, .spent = 41, .period = .monthly } },
    };
    var week = try build(testing.allocator, entry, .days_7, now);
    defer week.deinit();
    try testing.expectEqual(@as(usize, 2), week.models.len);
    try testing.expectEqualStrings("a", week.models[0].model);
    try testing.expectEqual(@as(f64, 11), week.models[0].totals.total_cost);
    try testing.expectEqual(@as(u64, 8), week.totals.request_count);
    try testing.expect(week.today_current and week.finished_current);
    try testing.expectEqual(@as(f64, 41), week.budget.?.spent);

    var day = try build(testing.allocator, entry, .today, now);
    defer day.deinit();
    try testing.expectEqual(@as(f64, 5), day.totals.total_cost);
}

test "after midnight yesterday's numbers are not shown as today" {
    const yesterday: i64 = 20736 * day_ms + 23 * std.time.ms_per_hour;
    const entry: cache.Entry = .{
        .today = .{ .day = 20736, .at_ms = yesterday, .models = &.{testRow("a", 9, 3)} },
        .finished = .{ .day = 20736, .at_ms = yesterday, .days_7 = &.{testRow("a", 1, 1)}, .month = &.{testRow("a", 2, 1)} },
    };
    const just_after: i64 = 20737 * day_ms + 1000;
    var today = try build(testing.allocator, entry, .today, just_after);
    defer today.deinit();
    try testing.expect(!today.today_current);
    try testing.expectEqual(@as(usize, 0), today.models.len);
    try testing.expect(today.empty());
    var week = try build(testing.allocator, entry, .days_7, just_after);
    defer week.deinit();
    try testing.expect(!week.finished_current);
    try testing.expectEqual(@as(f64, 1), week.totals.total_cost);
}

test "periods cycle both ways" {
    try testing.expectEqual(Period.days_7, Period.today.next());
    try testing.expectEqual(Period.today, Period.month.next());
    try testing.expectEqual(Period.month, Period.today.previous());
}

test "1874_U3: unarrived periods have fetched_at_ms null and earlier cached finished days omit today rows" {
    const now: i64 = 20737 * day_ms + 15 * std.time.ms_per_hour + 30 * std.time.ms_per_min;
    const today_only: cache.Entry = .{
        .today = .{ .day = 20737, .at_ms = now, .models = &.{testRow("a", 0.5, 2)} },
    };
    var week_unarrived = try buildParts(testing.allocator, today_only, .days_7, now, .{ .days_7 = false, .month = false });
    defer week_unarrived.deinit();
    try testing.expect(week_unarrived.empty());
    try testing.expectEqual(@as(?i64, null), week_unarrived.fetched_at_ms);

    var month_unarrived = try buildParts(testing.allocator, today_only, .month, now, .{ .days_7 = false, .month = false });
    defer month_unarrived.deinit();
    try testing.expect(month_unarrived.empty());
    try testing.expectEqual(@as(?i64, null), month_unarrived.fetched_at_ms);

    const with_yday_cache: cache.Entry = .{
        .today = .{ .day = 20737, .at_ms = now, .models = &.{testRow("provider/today", 0.5, 2)} },
        .finished = .{ .day = 20736, .at_ms = now - day_ms, .days_7 = &.{testRow("provider/week-cached", 10, 5)}, .month = &.{testRow("provider/month-cached", 30, 15)} },
    };
    var month_cached = try buildParts(testing.allocator, with_yday_cache, .month, now, .{ .days_7 = true, .month = true });
    defer month_cached.deinit();
    try testing.expect(!month_cached.empty());
    try testing.expect(!month_cached.today_current);
    try testing.expect(!month_cached.finished_current);
    try testing.expectEqual(@as(?i64, null), month_cached.fetched_at_ms);
    try testing.expectApproxEqAbs(@as(f64, 30), month_cached.totals.total_cost, 1e-9);
    try testing.expectEqual(@as(usize, 1), month_cached.models.len);
    try testing.expectEqualStrings("provider/month-cached", month_cached.models[0].model);
}
