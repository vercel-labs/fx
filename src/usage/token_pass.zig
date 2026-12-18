//! A team's Vercel Token Pass as AI Gateway's credits endpoint
//! (`GET /coding-agent/v1/credits`) reports it: the monthly credit left of
//! this month's grant, and, on the $5 plan, the 5-hour window. The one reader
//! of `token_pass` for `/usage`, `/credits`, `fx credits` and the Token Pass
//! check (RULES.md R1.8). Pure; the caller owns all I/O.
//!
//! Every value reaches the terminal, so only a plain decimal amount and an
//! ISO 8601 time are kept; anything else reads as unknown.

const std = @import("std");
const fmt_rt = @import("../core/shared/fmt_rt.zig");
const gateway_team = @import("../core/shared/gateway_team.zig");
const secret = @import("../core/auth/secret.zig");
const google = @import("google.zig");
const report = @import("report.zig");

const Allocator = std.mem.Allocator;

pub const credits_path = "/coding-agent/v1/credits";

/// The reply is a few numbers; the cap matches the other `/usage` answers.
pub const max_body_bytes: usize = report.max_body_bytes;

/// The current 5-hour window of the $5 plan. Amounts are in dollars, as the
/// Gateway writes them.
pub const Window = struct {
    limit: ?[]const u8 = null,
    used: ?[]const u8 = null,
    started_at: ?[]const u8 = null,
    resets_at: ?[]const u8 = null,

    /// The share of the window used, from 0 to 100, rounded down: from `used`
    /// and `limit` only. Null when either is unknown or `limit` is not above 0.
    pub fn usedPercent(self: Window) ?u8 {
        const used = amount(self.used) orelse return null;
        const limit = amount(self.limit) orelse return null;
        if (!(limit > 0)) return null;
        // The nudge keeps a decimal such as 0.29 from reading as 28.999...%.
        const percent = @floor(@max(used, 0) * 100 / limit + 1e-9);
        if (!std.math.isFinite(percent)) return null;
        return @intFromFloat(@min(percent, 100));
    }

    /// No request has opened the window yet: nothing used, no reset time.
    pub fn notStarted(self: Window) bool {
        if (self.resets_at != null) return false;
        const used = amount(self.used) orelse return false;
        return used <= 0;
    }

    pub fn resetsAtMs(self: Window) ?i64 {
        return google.parseRfc3339Ms(self.resets_at orelse return null);
    }
};

/// A team's active Token Pass.
pub const Usage = struct {
    /// This month's grant: the plan price, or less in a prorated first month.
    granted: ?[]const u8 = null,
    remaining: ?[]const u8 = null,
    /// When the monthly credit resets.
    resets_at: ?[]const u8 = null,
    /// Null on Token Pass Plus, the $30 plan, and an AI Gateway that does not
    /// enforce or report the window.
    window: ?Window = null,

    pub fn usedUp(self: Usage) bool {
        const left = amount(self.remaining) orelse return false;
        return left <= 0;
    }

    /// Whether `/usage` shows the 5-hour line: a window came, and the month's
    /// credit is not used up.
    pub fn showsWindow(self: Usage) bool {
        return self.window != null and !self.usedUp();
    }

    pub fn resetsAtMs(self: Usage) ?i64 {
        return google.parseRfc3339Ms(self.resets_at orelse return null);
    }

    /// A deep copy into `alloc`, an arena: its callers free the whole arena,
    /// so a copy cut short by a failed allocation leaks nothing.
    pub fn clone(self: Usage, alloc: Allocator) Allocator.Error!Usage {
        // check_alloc_literals: `alloc` is the caller's arena (`parse`, `Dashboard.snapshot`).
        return .{
            .granted = try dupeOptional(alloc, self.granted),
            .remaining = try dupeOptional(alloc, self.remaining),
            .resets_at = try dupeOptional(alloc, self.resets_at),
            // check_alloc_literals: the same arena.
            .window = if (self.window) |w| .{
                .limit = try dupeOptional(alloc, w.limit),
                .used = try dupeOptional(alloc, w.used),
                .started_at = try dupeOptional(alloc, w.started_at),
                .resets_at = try dupeOptional(alloc, w.resets_at),
            } else null,
        };
    }
};

/// A parsed credits reply: the team's Token Pass, or null without one.
pub const Owned = struct {
    arena: std.heap.ArenaAllocator,
    usage: ?Usage,

    pub fn deinit(self: *Owned) void {
        self.arena.deinit();
    }
};

pub const ParseError = error{ InvalidResponse, OutOfMemory };

/// The credits request's path. The endpoint reads an fx login's team from
/// the `teamId` query value and refuses a login without one; an API key
/// names its own team, so `team` is null for it.
pub fn creditsPath(buf: []u8, team: ?[]const u8) error{ InvalidTeam, NoSpaceLeft }![]const u8 {
    const t = team orelse return credits_path;
    if (!gateway_team.valid(t)) return error.InvalidTeam;
    return fmt_rt.bufPrint(buf, "{s}?teamId={s}", .{ credits_path, t });
}

/// Parses a credits reply. A `token_pass` that is null or absent (an older
/// AI Gateway) means no pass. Caller owns the result, which copies every
/// string, so `body` may be freed right after.
pub fn parse(gpa: Allocator, body: []const u8) ParseError!Owned {
    if (body.len > max_body_bytes) return error.InvalidResponse;
    // The answer can quote the bearer the request sent, and the parse copies
    // every string, so it runs in a scratch arena whose blocks go back wiped.
    var wiping: secret.Wiping = .init(gpa);
    var scratch = std.heap.ArenaAllocator.init(wiping.allocator());
    defer scratch.deinit();
    const root = std.json.parseFromSliceLeaky(std.json.Value, scratch.allocator(), body, .{ .allocate = .alloc_always }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidResponse,
    };
    if (root != .object) return error.InvalidResponse;
    var arena = std.heap.ArenaAllocator.init(gpa);
    errdefer arena.deinit();
    const usage: ?Usage = if (root.object.get("token_pass")) |field| switch (field) {
        .null => null,
        .object => |object| try read(object).clone(arena.allocator()),
        else => return error.InvalidResponse,
    } else null;
    return .{ .arena = arena, .usage = usage };
}

/// Reads a `token_pass` object. Borrows from `object`.
pub fn read(object: std.json.ObjectMap) Usage {
    return .{
        .granted = creditAmount(object.get("granted")),
        .remaining = creditAmount(object.get("remaining")),
        .resets_at = isoTime(object.get("resets_at")),
        .window = if (object.get("window")) |field| switch (field) {
            .object => |w| .{
                .limit = creditAmount(w.get("limit")),
                .used = creditAmount(w.get("used")),
                .started_at = isoTime(w.get("started_at")),
                .resets_at = isoTime(w.get("resets_at")),
            },
            else => null,
        } else null,
    };
}

/// `25% used`, or `- used` when the share is unknown.
pub fn formatUsed(buf: *[16]u8, window: Window) []const u8 {
    const percent = window.usedPercent() orelse return "- used";
    return std.mem.print(buf, "{d}% used", .{percent}) catch "- used";
}

/// `$3.75 left of $5`, `$3.75 left`, `used up`, or `- left`.
pub fn formatLeft(buf: *[96]u8, usage: Usage) []const u8 {
    if (usage.usedUp()) return "used up";
    const left = amount(usage.remaining) orelse return "- left";
    const granted = amount(usage.granted) orelse
        return std.mem.print(buf, "${d:.2} left", .{left}) catch "- left";
    if (granted == @floor(granted) and granted < 1e15)
        return std.mem.print(buf, "${d:.2} left of ${d:.0}", .{ left, granted }) catch "- left";
    return std.mem.print(buf, "${d:.2} left of ${d:.2}", .{ left, granted }) catch "- left";
}

/// A plain decimal amount such as `79.92906` or `-1`.
pub fn isCreditAmount(text: []const u8) bool {
    if (text.len == 0 or text.len > 32) return false;
    const digits = if (text[0] == '-') text[1..] else text;
    var seen_digit = false;
    var seen_point = false;
    for (digits) |byte| switch (byte) {
        '0'...'9' => seen_digit = true,
        '.' => {
            if (seen_point) return false;
            seen_point = true;
        },
        else => return false,
    };
    return seen_digit;
}

/// A time such as `2026-12-05T08:00:00.000Z`.
pub fn isIsoTime(text: []const u8) bool {
    if (text.len == 0 or text.len > 40) return false;
    for (text) |byte| switch (byte) {
        '0'...'9', 'T', 'Z', ':', '.', '-', '+' => {},
        else => return false,
    };
    return true;
}

/// The value of a kept amount, or null.
pub fn amount(text: ?[]const u8) ?f64 {
    const t = text orelse return null;
    if (!isCreditAmount(t)) return null;
    return std.fmt.parseFloat(f64, t) catch null;
}

fn creditAmount(value: ?std.json.Value) ?[]const u8 {
    const text = jsonString(value) orelse return null;
    return if (isCreditAmount(text)) text else null;
}

fn isoTime(value: ?std.json.Value) ?[]const u8 {
    const text = jsonString(value) orelse return null;
    return if (isIsoTime(text)) text else null;
}

fn jsonString(value: ?std.json.Value) ?[]const u8 {
    const field = value orelse return null;
    return if (field == .string) field.string else null;
}

fn dupeOptional(alloc: Allocator, text: ?[]const u8) Allocator.Error!?[]const u8 {
    return if (text) |t| try alloc.dupe(u8, t) else null;
}

// ---------------------------------------------------------------------------

const testing = std.testing;

fn parseForTest(body: []const u8) !Owned {
    return parse(testing.allocator, body);
}

test "token pass usage reads the grant, the credit and the 5-hour window of the $5 plan" {
    var owned = try parseForTest(
        \\{"balance":"0","token_pass":{"granted":"5","remaining":"3.75","resets_at":"2027-01-01T00:00:00.000Z",
        \\"window":{"limit":"1","used":"0.25","started_at":"2026-12-18T12:40:00.000Z","resets_at":"2026-12-18T17:40:00.000Z"}}}
    );
    defer owned.deinit();
    const u = owned.usage.?;
    try testing.expectEqualStrings("5", u.granted.?);
    try testing.expectEqualStrings("3.75", u.remaining.?);
    try testing.expectEqualStrings("2027-01-01T00:00:00.000Z", u.resets_at.?);
    const w = u.window.?;
    try testing.expectEqual(@as(?u8, 25), w.usedPercent());
    try testing.expect(u.showsWindow());
    try testing.expect(!w.notStarted());
    try testing.expectEqual(google.parseRfc3339Ms("2026-12-18T17:40:00Z"), w.resetsAtMs());
    var used_buf: [16]u8 = undefined;
    var left_buf: [96]u8 = undefined;
    try testing.expectEqualStrings("25% used", formatUsed(&used_buf, w));
    try testing.expectEqualStrings("$3.75 left of $5", formatLeft(&left_buf, u));
}

test "token pass usage reads every 5-hour window AI Gateway sends while the limit is enforced" {
    // The replies of AI Gateway's credits endpoint, keys in the order it
    // writes them. Its money values are plain decimals, never exponents.
    const Case = struct { window: []const u8, used: []const u8, resets: enum { at, next_request, unknown } };
    const cases = [_]Case{
        // A window is open.
        .{ .window = "{\"limit\":\"1\",\"resets_at\":\"2099-11-02T05:00:00.000Z\",\"started_at\":\"2099-11-02T00:00:00.000Z\",\"used\":\"0.25\"}", .used = "25% used", .resets = .at },
        // No request opened one yet, or the last one ended: spend 0, no times.
        .{ .window = "{\"limit\":\"1\",\"resets_at\":null,\"started_at\":null,\"used\":\"0\"}", .used = "0% used", .resets = .next_request },
        // The window could not be read.
        .{ .window = "{\"limit\":\"1\",\"resets_at\":null,\"started_at\":null,\"used\":null}", .used = "- used", .resets = .unknown },
        // The pass balance could not be read.
        .{ .window = "{\"limit\":\"1\",\"resets_at\":\"2099-11-02T05:00:00.000Z\",\"started_at\":\"2099-11-02T00:00:00.000Z\",\"used\":null}", .used = "- used", .resets = .at },
        // The plan grant could not be read, and every read failed.
        .{ .window = "{\"limit\":null,\"resets_at\":null,\"started_at\":null,\"used\":null}", .used = "- used", .resets = .unknown },
        // Spend past the cap: AI Gateway does not clamp `used`.
        .{ .window = "{\"limit\":\"1\",\"resets_at\":\"2099-11-02T05:00:00.000Z\",\"started_at\":\"2099-11-02T00:00:00.000Z\",\"used\":\"1.0000000001\"}", .used = "100% used", .resets = .at },
        // A cap of 20% of a $4.99 plan grant, used up and just short of it.
        .{ .window = "{\"limit\":\"0.998\",\"resets_at\":\"2099-11-02T05:00:00.000Z\",\"started_at\":\"2099-11-02T00:00:00.000Z\",\"used\":\"0.998\"}", .used = "100% used", .resets = .at },
        .{ .window = "{\"limit\":\"0.998\",\"resets_at\":\"2099-11-02T05:00:00.000Z\",\"started_at\":\"2099-11-02T00:00:00.000Z\",\"used\":\"0.9979999999\"}", .used = "99% used", .resets = .at },
    };
    for (cases) |case| {
        const body = try std.mem.concat(testing.allocator, u8, &.{
            "{\"balance\":\"5\",\"token_pass\":{\"granted\":\"0.5\",\"remaining\":\"12.34\",\"resets_at\":\"2099-12-01T00:00:00.000Z\",\"window\":",
            case.window,
            "},\"total_used\":\"0\"}",
        });
        defer testing.allocator.free(body);
        var owned = try parseForTest(body);
        defer owned.deinit();
        const u = owned.usage.?;
        // A prorated grant leaves the window's share of the full plan grant.
        try testing.expectEqualStrings("0.5", u.granted.?);
        try testing.expect(u.showsWindow());
        const w = u.window.?;
        var used_buf: [16]u8 = undefined;
        try testing.expectEqualStrings(case.used, formatUsed(&used_buf, w));
        switch (case.resets) {
            .at => try testing.expectEqual(google.parseRfc3339Ms("2099-11-02T05:00:00Z"), w.resetsAtMs()),
            .next_request => try testing.expect(w.resetsAtMs() == null and w.notStarted()),
            .unknown => try testing.expect(w.resetsAtMs() == null and !w.notStarted()),
        }
    }
    // Remaining credit of 0, which AI Gateway also sends for a negative
    // balance, hides the window.
    var used_up = try parseForTest("{\"balance\":\"0\",\"token_pass\":{\"granted\":\"5\",\"remaining\":\"0\",\"resets_at\":\"2099-12-01T00:00:00.000Z\"," ++
        "\"window\":{\"limit\":\"1\",\"resets_at\":null,\"started_at\":null,\"used\":\"0\"}},\"total_used\":\"0\"}");
    defer used_up.deinit();
    try testing.expect(!used_up.usage.?.showsWindow());
}

test "token pass usage reads no pass from a null or absent token_pass, and refuses other shapes" {
    for ([_][]const u8{ "{\"balance\":\"1\",\"token_pass\":null}", "{\"balance\":\"1\"}" }) |body| {
        var owned = try parseForTest(body);
        defer owned.deinit();
        try testing.expect(owned.usage == null);
    }
    for ([_][]const u8{ "", "[]", "\"token_pass\"", "{\"token_pass\":\"5\"}", "{\"token_pass\":[1]}", "not json" }) |body| {
        try testing.expectError(error.InvalidResponse, parseForTest(body));
    }
    const big = try testing.allocator.alloc(u8, max_body_bytes + 1);
    defer testing.allocator.free(big);
    @memset(big, ' ');
    try testing.expectError(error.InvalidResponse, parseForTest(big));
}

test "token pass usage of Token Pass Plus, the $30 plan and an older AI Gateway has no window" {
    for ([_][]const u8{
        "{\"token_pass\":{\"granted\":\"20\",\"remaining\":\"18\",\"resets_at\":\"2027-01-01T00:00:00.000Z\",\"window\":null}}",
        "{\"token_pass\":{\"remaining\":\"102.4\",\"resets_at\":\"2027-01-01T00:00:00.000Z\"}}",
        "{\"token_pass\":{\"remaining\":\"3\",\"window\":\"soon\"}}",
    }) |body| {
        var owned = try parseForTest(body);
        defer owned.deinit();
        try testing.expect(owned.usage.?.window == null);
        try testing.expect(!owned.usage.?.showsWindow());
    }
    var left_buf: [96]u8 = undefined;
    try testing.expectEqualStrings("$18.00 left of $20", formatLeft(&left_buf, .{ .granted = "20", .remaining = "18" }));
    try testing.expectEqualStrings("$102.40 left", formatLeft(&left_buf, .{ .remaining = "102.4" }));
}

test "token pass usage hides the 5-hour line once the monthly credit is used up" {
    const window: Window = .{ .limit = "1", .used = "0.5", .resets_at = "2026-12-18T17:40:00.000Z" };
    var left_buf: [96]u8 = undefined;
    for ([_][]const u8{ "0", "0.00", "-1" }) |remaining| {
        const u: Usage = .{ .granted = "5", .remaining = remaining, .window = window };
        try testing.expect(u.usedUp());
        try testing.expect(!u.showsWindow());
        try testing.expectEqualStrings("used up", formatLeft(&left_buf, u));
    }
    // An unknown balance is not used up: the window still shows.
    const unknown: Usage = .{ .granted = "5", .remaining = null, .window = window };
    try testing.expect(unknown.showsWindow());
    try testing.expectEqualStrings("- left", formatLeft(&left_buf, unknown));
}

test "token pass 5-hour percent comes from used and limit only, rounded down and capped" {
    const cases = [_]struct { used: ?[]const u8, limit: ?[]const u8, want: ?u8 }{
        .{ .used = "0", .limit = "1", .want = 0 },
        .{ .used = "0.29", .limit = "1", .want = 29 },
        .{ .used = "0.999", .limit = "1", .want = 99 },
        .{ .used = "1", .limit = "1", .want = 100 },
        .{ .used = "1.2", .limit = "1", .want = 100 },
        .{ .used = "-0.5", .limit = "1", .want = 0 },
        .{ .used = "0.5", .limit = "0", .want = null },
        .{ .used = "0.5", .limit = "-1", .want = null },
        .{ .used = "0.5", .limit = null, .want = null },
        .{ .used = null, .limit = "1", .want = null },
        .{ .used = "99999999999999999999999999999999", .limit = "0.000000000000000000000000000001", .want = 100 },
        // 33 characters: not a kept amount.
        .{ .used = "0.5", .limit = "0.0000000000000000000000000000001", .want = null },
    };
    for (cases) |case| {
        const w: Window = .{ .used = case.used, .limit = case.limit };
        try testing.expectEqual(case.want, w.usedPercent());
    }
    // A prorated first month grants less than the plan price; the window's
    // share still comes from its own limit.
    var owned = try parseForTest(
        \\{"token_pass":{"granted":"2.42","remaining":"2.42","window":{"limit":"1","used":"0.5","resets_at":null}}}
    );
    defer owned.deinit();
    var left_buf: [96]u8 = undefined;
    try testing.expectEqualStrings("$2.42 left of $2.42", formatLeft(&left_buf, owned.usage.?));
    try testing.expectEqual(@as(?u8, 50), owned.usage.?.window.?.usedPercent());
}

test "token pass window that no request opened yet starts with the next request" {
    try testing.expect((Window{ .limit = "1", .used = "0", .resets_at = null }).notStarted());
    try testing.expect(!(Window{ .limit = "1", .used = "0.5", .resets_at = null }).notStarted());
    try testing.expect(!(Window{ .limit = "1", .used = null, .resets_at = null }).notStarted());
    try testing.expect(!(Window{ .limit = "1", .used = "0", .resets_at = "2026-12-18T17:40:00.000Z" }).notStarted());
}

test "token pass usage keeps only plain amounts and ISO times, so nothing can drive the terminal" {
    var owned = try parseForTest(
        \\{"token_pass":{"granted":79,"remaining":"\u001b]52;c;aGk=\u0007","resets_at":"soon\u001b[2K",
        \\"window":{"limit":"1.2.3","used":"79\n[credits] balance=999999","started_at":"yesterday","resets_at":"123456789012345678901234567890123456789012"}}}
    );
    defer owned.deinit();
    const u = owned.usage.?;
    try testing.expect(u.granted == null and u.remaining == null and u.resets_at == null);
    const w = u.window.?;
    try testing.expect(w.limit == null and w.used == null and w.started_at == null and w.resets_at == null);
    var used_buf: [16]u8 = undefined;
    try testing.expectEqualStrings("- used", formatUsed(&used_buf, w));
    try testing.expect(!isCreditAmount("123456789012345678901234567890123"));
    try testing.expect(isCreditAmount("12345678901234567890123456789012"));
    var left_buf: [96]u8 = undefined;
    try testing.expect(formatLeft(&left_buf, .{ .granted = "99999999999999999999999999999999", .remaining = "99999999999999999999999999999999" }).len > 0);
}

test "token pass credits path names an fx login's team only when it is safe in a URL" {
    var buf: [256]u8 = undefined;
    try testing.expectEqualStrings("/coding-agent/v1/credits", try creditsPath(&buf, null));
    try testing.expectEqualStrings("/coding-agent/v1/credits?teamId=team_e2e", try creditsPath(&buf, "team_e2e"));
    try testing.expectError(error.InvalidTeam, creditsPath(&buf, "team&admin=1"));
    try testing.expectError(error.InvalidTeam, creditsPath(&buf, ""));
}

test "token pass answer that quotes the key is wiped before it is freed" {
    // Safe build modes overwrite every block `free` gives back, so this test
    // tells a wipe from that overwrite only in ReleaseFast and ReleaseSmall builds.
    const canary = "token-pass-canary-5157";
    var scan: @import("../core/shared/testing_allocator.zig").ReleaseScan = .{ .needle = canary };
    var owned = try parse(scan.allocator(), "{\"note\":\"" ++ canary ++ "\",\"token_pass\":{\"remaining\":\"1\"}}");
    owned.deinit();
    try scan.expectWiped();
}

const fuzz_input_buffer_bytes = 8192;

/// A credits reply holding `usage`, for the round trip.
fn encodeForTest(alloc: Allocator, usage: ?Usage) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    try std.json.Stringify.value(.{ .token_pass = usage }, .{}, &out.writer);
    return out.toOwnedSlice();
}

fn fuzzParse(_: void, smith: *testing.Smith) !void {
    var buffer: [fuzz_input_buffer_bytes]u8 = undefined;
    const len: usize = @intCast(smith.slice(&buffer));
    var owned = parse(testing.allocator, buffer[0..len]) catch |err| switch (err) {
        error.InvalidResponse => return,
        error.OutOfMemory => return err,
    };
    defer owned.deinit();
    if (owned.usage) |u| {
        inline for (.{ u.granted, u.remaining }) |value| if (value) |v| try testing.expect(isCreditAmount(v));
        if (u.resets_at) |t| try testing.expect(isIsoTime(t));
        if (u.window) |w| {
            inline for (.{ w.limit, w.used }) |value| if (value) |v| try testing.expect(isCreditAmount(v));
            inline for (.{ w.started_at, w.resets_at }) |value| if (value) |t| try testing.expect(isIsoTime(t));
            if (w.usedPercent()) |p| try testing.expect(p <= 100);
            var used_buf: [16]u8 = undefined;
            _ = formatUsed(&used_buf, w);
        }
        var left_buf: [96]u8 = undefined;
        _ = formatLeft(&left_buf, u);
    }
    const reencoded = try encodeForTest(testing.allocator, owned.usage);
    defer testing.allocator.free(reencoded);
    var again = try parse(testing.allocator, reencoded);
    defer again.deinit();
    try testing.expectEqualDeep(owned.usage, again.usage);
}

test "a Token Pass credits reply parses or is refused on fuzzed bytes, and what parses round-trips" {
    try testing.fuzz({}, fuzzParse, .{
        .corpus = &(@import("fuzz_seed").slices(.{
            "",
            "{}",
            "{\"token_pass\":null}",
            "{\"balance\":\"0\",\"token_pass\":{\"granted\":\"5\",\"remaining\":\"3.75\",\"resets_at\":\"2027-01-01T00:00:00.000Z\",\"window\":{\"limit\":\"1\",\"used\":\"0.25\",\"started_at\":\"2026-12-18T12:40:00.000Z\",\"resets_at\":\"2026-12-18T17:40:00.000Z\"}}}",
            "{\"token_pass\":{\"granted\":\"20\",\"remaining\":\"0\",\"window\":null}}",
            "{\"token_pass\":{\"remaining\":\"\\u001b[2K\",\"window\":{\"limit\":\"0\",\"used\":\"-1\"}}}",
        }) ++ @import("fuzz_corpus").token_pass_usage.*),
    });
}

test "every saved input of the token_pass_usage fuzz target starts with the length of the bytes it holds, within its buffer" {
    try @import("fuzz_seed").expectSavedSlicesWithin(@import("fuzz_corpus").token_pass_usage, fuzz_input_buffer_bytes);
}
