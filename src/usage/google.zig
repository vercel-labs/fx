//! A Google AI Ultra plan's monthly allowance as Google's
//! `GET /v1alpha:getUsagePerUserQuota` endpoint reports it: the remaining
//! allowance percentage, its derived used percentage, the optional RFC 3339
//! reset time, and per-model usage shares. Pure; the caller owns all I/O.

const std = @import("std");
const fmt_rt = @import("../core/shared/fmt_rt.zig");
const collections = @import("../core/shared/collections.zig");
const report = @import("report.zig");
const sort_utils = @import("../core/shared/sort_utils.zig");
const text_utils = @import("../core/shared/text_utils.zig");

const Allocator = std.mem.Allocator;

pub const path = "/v1alpha:getUsagePerUserQuota";

pub const max_body_bytes: usize = 256 * 1024;
pub const max_models: usize = 64;
pub const max_model_id_bytes: usize = 128;
const max_reset_time_bytes: usize = 64;

const ModelUsage = struct {
    model_id: []const u8,
    used_percent: f64,
};

pub const Usage = struct {
    remaining_percent: f64,
    used_percent: f64,
    reset_time: ?[]const u8 = null,
    models: []const ModelUsage = &.{},

    /// When the monthly allowance resets in milliseconds since the Unix epoch,
    /// or null when `reset_time` is absent or invalid.
    pub fn resetsAtMs(self: Usage) ?i64 {
        const raw = self.reset_time orelse return null;
        return parseRfc3339Ms(raw);
    }

    /// A deep copy into `alloc`.
    pub fn clone(self: Usage, alloc: Allocator) Allocator.Error!Usage {
        const models = try alloc.alloc(ModelUsage, self.models.len);
        for (models, self.models) |*to, from| {
            to.* = .{
                .model_id = try alloc.dupe(u8, from.model_id),
                .used_percent = from.used_percent,
            };
        }
        return .{
            .remaining_percent = self.remaining_percent,
            .used_percent = self.used_percent,
            .reset_time = if (self.reset_time) |t| try alloc.dupe(u8, t) else null,
            .models = models,
        };
    }

    /// Whether every field is finite, bounded, and consistent, for parsed
    /// responses and data read back from disk.
    pub fn valid(self: Usage) bool {
        if (!validPercent(self.remaining_percent) or !validPercent(self.used_percent)) return false;
        if (@abs((self.remaining_percent + self.used_percent) - 100.0) > 1e-3) return false;
        if (self.reset_time) |t| {
            if (t.len == 0 or t.len > max_reset_time_bytes) return false;
            if (parseRfc3339Ms(t) == null) return false;
        }
        if (self.models.len > max_models) return false;
        for (self.models) |model| {
            if (model.model_id.len == 0 or model.model_id.len > max_model_id_bytes) return false;
            if (!std.unicode.utf8ValidateSlice(model.model_id)) return false;
            if (!validPercent(model.used_percent)) return false;
        }
        return true;
    }
};

pub const Owned = struct {
    arena: std.heap.ArenaAllocator,
    usage: Usage,

    pub fn deinit(self: *Owned) void {
        self.arena.deinit();
    }
};

pub const ParseError = error{ InvalidResponse, OutOfMemory };

pub fn validPercent(value: f64) bool {
    return std.math.isFinite(value) and value >= 0.0 and value <= 100.0;
}

/// Derives `used_percent` from a validated `remaining_percent` in `[0, 100]`,
/// avoiding IEEE 754 drift such as `100.0 - 94.9 = 5.099999999999994`.
fn usedPercentFromRemaining(remaining: f64) f64 {
    const raw = std.math.clamp(100.0 - remaining, 0.0, 100.0);
    const rounded = @round(raw * 1_000_000.0) / 1_000_000.0;
    return if (rounded == 0) 0 else std.math.clamp(rounded, 0.0, 100.0);
}

/// Formats a percentage for display: `75%` for whole values, `94.9%` with one
/// decimal place, `<0.1%` for a tiny positive sliver, and `99.9%` just under
/// 100% so an active allowance never rounds into 0% or 100%.
pub fn formatPercent(buf: *[16]u8, value: f64) []const u8 {
    if (!validPercent(value)) return "-";
    if (value == 0) return "0%";
    if (value == 100) return "100%";
    if (value < 0.05) return "<0.1%";
    if (value >= 99.95) return "99.9%";
    const tenths: u64 = @intFromFloat(@round(value * 10.0));
    const whole = tenths / 10;
    const frac = tenths % 10;
    if (frac == 0) return fmt_rt.bufPrint(buf, "{d}%", .{whole}) catch "-";
    return fmt_rt.bufPrint(buf, "{d}.{d}%", .{ whole, frac }) catch "-";
}

/// Parses a `GET /v1alpha:getUsagePerUserQuota` JSON body. Rejects empty,
/// absent, out-of-range, or non-finite remaining percentages. Caller owns the
/// result; it copies every string.
pub fn parse(gpa: Allocator, body: []const u8) ParseError!Owned {
    if (body.len > max_body_bytes) return error.InvalidResponse;
    var arena = std.heap.ArenaAllocator.init(gpa);
    errdefer arena.deinit();
    const alloc = arena.allocator();

    const root_val = std.json.parseFromSliceLeaky(std.json.Value, alloc, body, .{ .allocate = .alloc_always }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidResponse,
    };
    if (root_val != .object) return error.InvalidResponse;
    const root = root_val.object;

    const remaining = try requiredPercent(root.get("remainingPercentage"));
    const used = usedPercentFromRemaining(remaining);

    const reset_time: ?[]const u8 = if (root.get("resetTime")) |value| switch (value) {
        .null => null,
        .string => |s| blk: {
            if (s.len == 0) break :blk null;
            if (s.len > max_reset_time_bytes or parseRfc3339Ms(s) == null) return error.InvalidResponse;
            break :blk s;
        },
        else => return error.InvalidResponse,
    } else null;

    var models: collections.List(ModelUsage) = .empty;
    if (root.get("modelUsages")) |value| switch (value) {
        .null => {},
        .array => |items| {
            for (items.items) |item| {
                if (item != .object) return error.InvalidResponse;
                if (models.items.len == max_models) break;
                const id_val = item.object.get("modelId") orelse return error.InvalidResponse;
                if (id_val != .string) return error.InvalidResponse;
                const model_id = id_val.string;
                if (model_id.len == 0 or model_id.len > max_model_id_bytes or !std.unicode.utf8ValidateSlice(model_id)) {
                    return error.InvalidResponse;
                }
                // proto3 omits 0.0 for scalar doubles, while explicit null or non-number is malformed.
                const share: f64 = if (item.object.get("usedPercentage")) |pct_val|
                    try requiredPercent(pct_val)
                else
                    0.0;
                try models.append(alloc, .{
                    .model_id = model_id,
                    .used_percent = share,
                });
            }
            sort_utils.sort(ModelUsage, models.items, {}, modelShareDescending);
        },
        else => return error.InvalidResponse,
    };

    const result: Usage = .{
        .remaining_percent = remaining,
        .used_percent = used,
        .reset_time = reset_time,
        .models = models.items,
    };
    if (!result.valid()) return error.InvalidResponse;
    return .{ .arena = arena, .usage = result };
}

fn requiredPercent(value: ?std.json.Value) ParseError!f64 {
    const v = value orelse return error.InvalidResponse;
    const f: f64 = switch (v) {
        .integer => |i| @floatFromInt(i),
        .float => |f| f,
        else => return error.InvalidResponse,
    };
    if (!validPercent(f)) return error.InvalidResponse;
    return if (f == 0) 0 else f;
}

fn modelShareDescending(_: void, a: ModelUsage, b: ModelUsage) bool {
    if (a.used_percent != b.used_percent) return a.used_percent > b.used_percent;
    return std.mem.lessThan(u8, a.model_id, b.model_id);
}

/// Parses an RFC 3339 timestamp (`2027-01-01T08:00:00Z`, with optional
/// fractional seconds and UTC offset) into milliseconds since the Unix epoch.
pub fn parseRfc3339Ms(t: []const u8) ?i64 {
    if (t.len < 20 or t.len > max_reset_time_bytes) return null;
    if (t[4] != '-' or t[7] != '-' or (t[10] != 'T' and t[10] != 't') or t[13] != ':' or t[16] != ':') return null;
    const y = digits(t[0..4]) orelse return null;
    const m = digits(t[5..7]) orelse return null;
    const d = digits(t[8..10]) orelse return null;
    const hh = digits(t[11..13]) orelse return null;
    const mm = digits(t[14..16]) orelse return null;
    const ss = digits(t[17..19]) orelse return null;
    if (y < 1970 or y > 9999 or m < 1 or m > 12) return null;
    if (d < 1 or d > daysInMonth(y, m)) return null;
    if (hh > 23 or mm > 59 or ss > 59) return null;

    var i: usize = 19;
    var ms: i64 = 0;
    if (t[i] == '.') {
        i += 1;
        var places: usize = 0;
        while (i < t.len and std.ascii.isDigit(t[i])) : (i += 1) {
            if (places < 3) {
                ms = ms * 10 + (t[i] - '0');
                places += 1;
            }
        }
        if (places == 0) return null;
        while (places < 3) : (places += 1) ms *= 10;
    }
    if (i >= t.len) return null;

    var offset_minutes: i64 = 0;
    switch (t[i]) {
        'Z', 'z' => if (i + 1 != t.len) return null,
        '+', '-' => {
            if (t.len != i + 6 or t[i + 3] != ':') return null;
            const oh = digits(t[i + 1 .. i + 3]) orelse return null;
            const om = digits(t[i + 4 .. i + 6]) orelse return null;
            if (oh > 23 or om > 59) return null;
            offset_minutes = oh * 60 + om;
            if (t[i] == '-') offset_minutes = -offset_minutes;
        },
        else => return null,
    }

    const seconds = report.civilDay(y, m, d) * std.time.s_per_day + hh * 3600 + mm * 60 + ss - offset_minutes * 60;
    return seconds * std.time.ms_per_s + ms;
}

fn daysInMonth(y: i64, m: i64) i64 {
    return switch (m) {
        1, 3, 5, 7, 8, 10, 12 => 31,
        4, 6, 9, 11 => 30,
        2 => if ((@mod(y, 4) == 0 and @mod(y, 100) != 0) or @mod(y, 400) == 0) 29 else 28,
        else => 0,
    };
}

fn digits(s: []const u8) ?i64 {
    for (s) |c| if (!std.ascii.isDigit(c)) return null;
    return std.fmt.parseInt(i64, s, 10) catch null;
}

// ---------------------------------------------------------------------------
// Tests

const testing = std.testing;

fn encodePartnerJsonForTest(alloc: Allocator, u: Usage) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();
    const w = &out.writer;
    try w.writeAll("{\"remainingPercentage\":");
    try std.json.Stringify.value(u.remaining_percent, .{}, w);
    if (u.reset_time) |rt| {
        try w.writeAll(",\"resetTime\":");
        try text_utils.writeJsonCompact(rt, w);
    }
    try w.writeAll(",\"modelUsages\":[");
    for (u.models, 0..) |m, i| {
        if (i > 0) try w.writeByte(',');
        try w.writeAll("{\"modelId\":");
        try text_utils.writeJsonCompact(m.model_id, w);
        try w.writeAll(",\"usedPercentage\":");
        try std.json.Stringify.value(m.used_percent, .{}, w);
        try w.writeByte('}');
    }
    try w.writeAll("]}");
    return out.toOwnedSlice();
}

test "partner schema parses remaining, derived used, resetTime, and sorted modelUsages" {
    const body =
        \\{"remainingPercentage":94.9,"resetTime":"2027-01-01T08:00:00Z",
        \\"modelUsages":[{"modelId":"gemini-4-hydrogen","usedPercentage":30.0},
        \\{"modelId":"gemini-4-neon","usedPercentage":70.0}]}
    ;
    var owned = try parse(testing.allocator, body);
    defer owned.deinit();
    const u = owned.usage;
    try testing.expectEqual(@as(f64, 94.9), u.remaining_percent);
    try testing.expectEqual(@as(f64, 5.1), u.used_percent);
    try testing.expectEqualStrings("2027-01-01T08:00:00Z", u.reset_time.?);
    try testing.expectEqual(@as(?i64, report.civilDay(2027, 1, 1) * std.time.ms_per_day + 8 * std.time.ms_per_hour), u.resetsAtMs());
    try testing.expectEqual(@as(usize, 2), u.models.len);
    try testing.expectEqualStrings("gemini-4-neon", u.models[0].model_id);
    try testing.expectEqual(@as(f64, 70.0), u.models[0].used_percent);
    try testing.expectEqualStrings("gemini-4-hydrogen", u.models[1].model_id);
    try testing.expectEqual(@as(f64, 30.0), u.models[1].used_percent);
}

test "empty report, missing remaining, out-of-range, and malformed responses are rejected" {
    const bad_bodies = [_][]const u8{
        "",
        "{}",
        "[]",
        "null",
        "{\"remainingPercentage\":null}",
        "{\"remainingPercentage\":\"94.9\"}",
        "{\"remainingPercentage\":-0.1}",
        "{\"remainingPercentage\":100.1}",
        "{\"remainingPercentage\":1e309}",
        "{\"resetTime\":\"2027-01-01T08:00:00Z\"}",
        "{\"remainingPercentage\":50,\"resetTime\":\"not-a-timestamp\"}",
        "{\"remainingPercentage\":50,\"resetTime\":\"2027-02-29T00:00:00Z\"}",
        "{\"remainingPercentage\":50,\"resetTime\":12345}",
        "{\"remainingPercentage\":50,\"modelUsages\":\"bad\"}",
        "{\"remainingPercentage\":50,\"modelUsages\":[{}]}",
        "{\"remainingPercentage\":50,\"modelUsages\":[{\"modelId\":\"\"}]}",
        "{\"remainingPercentage\":50,\"modelUsages\":[{\"modelId\":\"gemini-4-neon\",\"usedPercentage\":-1}]}",
        "{\"remainingPercentage\":50,\"modelUsages\":[{\"modelId\":\"gemini-4-neon\",\"usedPercentage\":101}]}",
        "{\"remainingPercentage\":50,\"modelUsages\":[{\"modelId\":\"gemini-4-neon\",\"usedPercentage\":null}]}",
    };
    for (bad_bodies) |body| {
        try testing.expectError(error.InvalidResponse, parse(testing.allocator, body));
    }
}

test "explicit zero remaining, absent optional fields, and proto3 omitted model zero parse cleanly" {
    var zero = try parse(testing.allocator, "{\"remainingPercentage\":0}");
    defer zero.deinit();
    try testing.expectEqual(@as(f64, 0.0), zero.usage.remaining_percent);
    try testing.expectEqual(@as(f64, 100.0), zero.usage.used_percent);
    try testing.expectEqual(@as(?[]const u8, null), zero.usage.reset_time);
    try testing.expectEqual(@as(usize, 0), zero.usage.models.len);

    var proto3_zero = try parse(
        testing.allocator,
        "{\"remainingPercentage\":100,\"resetTime\":\"\",\"modelUsages\":[{\"modelId\":\"gemini-4-hydrogen\"}]}",
    );
    defer proto3_zero.deinit();
    try testing.expectEqual(@as(f64, 100.0), proto3_zero.usage.remaining_percent);
    try testing.expectEqual(@as(f64, 0.0), proto3_zero.usage.used_percent);
    try testing.expectEqual(@as(?[]const u8, null), proto3_zero.usage.reset_time);
    try testing.expectEqual(@as(usize, 1), proto3_zero.usage.models.len);
    try testing.expectEqual(@as(f64, 0.0), proto3_zero.usage.models[0].used_percent);
}

test "modelUsages and body size stay bounded" {
    const oversized = try testing.allocator.alloc(u8, max_body_bytes + 1);
    defer testing.allocator.free(oversized);
    @memset(oversized, ' ');
    try testing.expectError(error.InvalidResponse, parse(testing.allocator, oversized));

    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try out.writer.writeAll("{\"remainingPercentage\":50,\"modelUsages\":[");
    for (0..max_models + 10) |i| {
        if (i > 0) try out.writer.writeByte(',');
        try out.writer.print("{{\"modelId\":\"gemini-{d}\",\"usedPercentage\":1}}", .{i});
    }
    try out.writer.writeAll("]}");
    var capped = try parse(testing.allocator, out.written());
    defer capped.deinit();
    try testing.expectEqual(max_models, capped.usage.models.len);
}

test "formatPercent formats whole numbers, tenths, and edge slivers without rounding into 0% or 100%" {
    var buf: [16]u8 = undefined;
    try testing.expectEqualStrings("0%", formatPercent(&buf, 0.0));
    try testing.expectEqualStrings("100%", formatPercent(&buf, 100.0));
    try testing.expectEqualStrings("25%", formatPercent(&buf, 25.0));
    try testing.expectEqualStrings("75%", formatPercent(&buf, 75.0));
    try testing.expectEqualStrings("5.1%", formatPercent(&buf, 5.1));
    try testing.expectEqualStrings("94.9%", formatPercent(&buf, 94.9));
    try testing.expectEqualStrings("<0.1%", formatPercent(&buf, 0.02));
    try testing.expectEqualStrings("99.9%", formatPercent(&buf, 99.95));
    try testing.expectEqualStrings("99.9%", formatPercent(&buf, 99.98));
    try testing.expectEqualStrings("-", formatPercent(&buf, std.math.nan(f64)));
}

const fuzz_input_buffer_bytes = 8192;

fn fuzzParse(_: void, smith: *testing.Smith) !void {
    var buffer: [fuzz_input_buffer_bytes]u8 = undefined;
    const len: usize = @intCast(smith.slice(&buffer));
    var owned = parse(testing.allocator, buffer[0..len]) catch |err| switch (err) {
        error.InvalidResponse => return,
        error.OutOfMemory => return err,
    };
    defer owned.deinit();
    try testing.expect(owned.usage.valid());
    try testing.expectEqual(usedPercentFromRemaining(owned.usage.remaining_percent), owned.usage.used_percent);
    const reencoded = try encodePartnerJsonForTest(testing.allocator, owned.usage);
    defer testing.allocator.free(reencoded);
    var again = try parse(testing.allocator, reencoded);
    defer again.deinit();
    try testing.expectEqualDeep(owned.usage, again.usage);
}

test "google usage response parses or is refused on fuzzed bytes, and what parses round-trips" {
    try testing.fuzz({}, fuzzParse, .{
        .corpus = &(@import("fuzz_seed").slices(.{
            "",
            "{}",
            "{\"remainingPercentage\":94.9,\"resetTime\":\"2027-01-01T08:00:00Z\",\"modelUsages\":[{\"modelId\":\"gemini-4-hydrogen\",\"usedPercentage\":30.0},{\"modelId\":\"gemini-4-neon\",\"usedPercentage\":70.0}]}",
            "{\"remainingPercentage\":0}",
            "{\"remainingPercentage\":100,\"resetTime\":\"2028-02-29T23:59:59.500+05:30\",\"modelUsages\":[]}",
            "{\"remainingPercentage\":-1}",
            "{\"remainingPercentage\":101}",
            "{\"remainingPercentage\":50,\"resetTime\":\"2027-99-01T00:00:00Z\"}",
        }) ++ @import("fuzz_corpus").google_usage.*),
    });
}

test "every saved input of the google_usage fuzz target starts with the length of the bytes it holds, within its buffer" {
    try @import("fuzz_seed").expectSavedSlicesWithin(@import("fuzz_corpus").google_usage, fuzz_input_buffer_bytes);
}
