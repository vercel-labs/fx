//! Why an MCP server needs a login, and the words for it. Every surface that
//! says it, the status row (`status_words`), `fx mcp show` and its JSON, `/trace`,
//! the model's `capability_search` answer, and the sign-in's own report, gets
//! the words from here, so they can't drift apart.
//!
//! The reason is the server's own answer, so its text is untrusted: it is
//! made terminal-safe and cut where it is written, never earlier. Its words
//! go in double quotes inside fx's sentence, with any quote or backslash in
//! them escaped, so they can't end the sentence or begin one of fx's own, and
//! its error shows only when it is a plain token. Pure: it imports only
//! the standard library, `text_utils`, the bounds of the engine's challenge
//! parser, and the type of a local time reading, which the caller reads.
//!
//! `tests/tla/mcp_host/SignIn.tla` says when each reason can happen.
const std = @import("std");
const fmt_rt = @import("../shared/fmt_rt.zig");
const text_utils = @import("../shared/text_utils.zig");
const discovery = @import("../../mcp/auth/discovery.zig");
const local_time = @import("../shared/local_time.zig");

const Allocator = std.mem.Allocator;

/// The longest `error` the server names that fx keeps, and the longest
/// `error_description`: the engine's own bounds, so what the engine keeps is
/// what fits here (`src/mcp/auth/discovery.zig`).
pub const max_code_bytes = discovery.max_error_bytes;
const max_description_bytes = discovery.max_description_bytes;

/// The most bytes of a failed sign-in's text that a surface shows: the
/// refusal's words, which carry the server's own, with fx's sentence around
/// them.
pub const max_failure_bytes = 600;

pub const Reason = struct {
    kind: Kind = .none,
    /// `login_refused`: the `error` and `error_description` the server's
    /// 401 named, or null when it named none. `refresh_refused`: the
    /// authorization server's error. Borrowed from whoever made the reason.
    code: ?[]const u8 = null,
    description: ?[]const u8 = null,
    /// The HTTP status of the answer that refused, 0 when none is known.
    status: u16 = 0,
    /// When fx saw it, in UTC milliseconds; null when not known.
    at_ms: ?i64 = null,

    pub const Kind = enum {
        /// No login is held, or nothing more is known: the words say `needs login`.
        none,
        /// The server refused the login fx sent: a 401 to a request that
        /// carried its token, which no refresh could fix.
        login_refused,
        /// The authorization server refused the refresh that would have
        /// kept the login.
        refresh_refused,
        /// The server wants more scopes than the login has.
        more_scopes,

        /// Whether the login fx held is gone for this reason: a refused
        /// renewal or a refused saved login. Only a new login fixes it.
        pub fn dropped(kind: Kind) bool {
            return kind == .refresh_refused or kind == .login_refused;
        }
    };
};

/// A reason kept in place, so a server's flags hold it without an
/// allocation: the text is cut at the bounds.
pub const Held = struct {
    kind: Reason.Kind = .none,
    code_len: u8 = 0,
    code: [max_code_bytes]u8 = undefined,
    description_len: u16 = 0,
    description: [max_description_bytes]u8 = undefined,
    status: u16 = 0,
    at_ms: ?i64 = null,

    pub fn set(h: *Held, reason: Reason) void {
        h.* = .{ .kind = reason.kind, .status = reason.status, .at_ms = reason.at_ms };
        if (reason.code) |text| {
            h.code_len = @intCast(@min(text.len, h.code.len));
            @memcpy(h.code[0..h.code_len], text[0..h.code_len]);
        }
        if (reason.description) |text| {
            h.description_len = @intCast(@min(text.len, h.description.len));
            @memcpy(h.description[0..h.description_len], text[0..h.description_len]);
        }
    }

    pub fn clear(h: *Held) void {
        h.* = .{};
    }

    /// The reason, borrowing `h`.
    pub fn view(h: *const Held) Reason {
        return .{
            .kind = h.kind,
            .code = if (h.code_len > 0) h.code[0..h.code_len] else null,
            .description = if (h.description_len > 0) h.description[0..h.description_len] else null,
            .status = h.status,
            .at_ms = h.at_ms,
        };
    }
};

/// `reason` with its text copied into `alloc`.
pub fn copy(alloc: Allocator, reason: Reason) Allocator.Error!Reason {
    const code = if (reason.code) |text| try alloc.dupe(u8, text) else null;
    errdefer if (code) |text| alloc.free(text);
    const description = if (reason.description) |text| try alloc.dupe(u8, text) else null;
    return .{
        .kind = reason.kind,
        .code = code,
        .description = description,
        .status = reason.status,
        .at_ms = reason.at_ms,
    };
}

/// The reason in a few words, after `needs login · ` in a server's status row
/// (`status_words`): null when nothing is known.
pub fn rowWords(kind: Reason.Kind) ?[]const u8 {
    return switch (kind) {
        .none => null,
        .login_refused => "login refused",
        .refresh_refused => "renewal refused",
        .more_scopes => "more access needed",
    };
}

/// Which login the server refused.
const Which = enum { saved, new };

/// `NAME refused the saved login (invalid_token: "No authorization provided")`,
/// with no closing period, so a caller puts it in a sentence. Without the
/// server's words it is `NAME refused the saved login`. Null when the
/// reason isn't a refused login. The description is the server's and goes in
/// quotes, terminal-safe and cut at its bound, so it can't close the sentence.
/// The error shows only when it is a plain token (RFC 6750 allows only a few
/// characters); any other is left out.
pub fn refusal(arena: Allocator, name: []const u8, reason: Reason, which: Which) Allocator.Error!?[]const u8 {
    if (reason.kind != .login_refused) return null;
    const server = try safe(arena, name, 160);
    const what = switch (which) {
        .saved => "saved",
        .new => "new",
    };
    const code = if (reason.code) |text| (if (isLogSafeCode(text)) text else "") else "";
    const description = if (reason.description) |text| try quoted(arena, text, max_description_bytes) else "";
    if (code.len > 0 and description.len > 0) return try fmt_rt.allocPrint(arena, "{s} refused the {s} login ({s}: {s})", .{ server, what, code, description });
    if (code.len > 0 or description.len > 0) return try fmt_rt.allocPrint(arena, "{s} refused the {s} login ({s})", .{ server, what, if (code.len > 0) code else description });
    return try fmt_rt.allocPrint(arena, "{s} refused the {s} login", .{ server, what });
}

/// Why server `name` needs a login, as a sentence with no closing period:
/// the refusal of the saved login (`refusal`), the refused renewal with its
/// error and the HTTP status when it isn't the usual 400, or the access asked
/// for. Null when nothing is known.
fn cause(arena: Allocator, name: []const u8, reason: Reason) Allocator.Error!?[]const u8 {
    return switch (reason.kind) {
        .none => null,
        .login_refused => try refusal(arena, name, reason, .saved),
        .refresh_refused => try fmt_rt.allocPrint(arena, "The sign-in server refused to renew the saved login{s}", .{try renewalDetail(arena, reason)}),
        .more_scopes => try fmt_rt.allocPrint(arena, "{s} asks for more access", .{try safe(arena, name, 160)}),
    };
}

/// ` (invalid_grant)`, ` (HTTP 401, invalid_grant)`, ` (HTTP 401)`, or nothing.
fn renewalDetail(arena: Allocator, reason: Reason) Allocator.Error![]const u8 {
    const code = if (reason.code) |text| (if (isLogSafeCode(text)) text else "") else "";
    const status = reason.status != 0 and reason.status != usual_refusal_status;
    if (status and code.len > 0) return fmt_rt.allocPrint(arena, " (HTTP {d}, {s})", .{ reason.status, code });
    if (status) return fmt_rt.allocPrint(arena, " (HTTP {d})", .{reason.status});
    if (code.len > 0) return fmt_rt.allocPrint(arena, " ({s})", .{code});
    return "";
}

/// The status RFC 6749 refuses a token request with, which the words leave out.
const usual_refusal_status = 400;

/// The line `fx mcp show` and its JSON `error` carry for a server that needs
/// a login, or null when nothing is known. It says only what happened: what
/// to do is each surface's own (`show`'s next line, the `/mcp` screen's Log in,
/// the model's step). A refused saved login is the server's refusal with a
/// closing period. A refused renewal says when, and access asked for since
/// when, at `at`, the local reading of `reason.at_ms` the caller made.
pub fn errorText(arena: Allocator, name: []const u8, reason: Reason, at: ?local_time.Reading) Allocator.Error!?[]const u8 {
    const reading = at orelse return modelText(arena, name, reason);
    const when = try fmt_rt.allocPrint(arena, "{s} {d} at {d:0>2}:{d:0>2}", .{ monthName(reading.month), reading.day, reading.hour, reading.minute });
    return switch (reason.kind) {
        .none, .login_refused => try modelText(arena, name, reason),
        .refresh_refused => try fmt_rt.allocPrint(arena, "{s} on {s}.", .{ (try cause(arena, name, reason)).?, when }),
        .more_scopes => try fmt_rt.allocPrint(arena, "{s} has asked for more access since {s}.", .{ try safe(arena, name, 160), when }),
    };
}

/// What the model is told of why server `name` needs a login: the cause with
/// a closing period, or null when nothing is known. The caller says how to
/// log in on its own surface.
pub fn modelText(arena: Allocator, name: []const u8, reason: Reason) Allocator.Error!?[]const u8 {
    const sentence = try cause(arena, name, reason) orelse return null;
    return try fmt_rt.allocPrint(arena, "{s}.", .{sentence});
}

/// Where the user signs in: fx's shell takes `/mcp login`; `fx ask` and an
/// editor have no slash commands, so it's a terminal. A server the editor
/// supplied isn't in fx's config, so its credentials go in the editor's.
pub const SignIn = enum { shell, terminal, editor };

/// What the user does to log in, as the rest of a sentence. Caller owns the text.
pub fn signInStep(alloc: Allocator, server: []const u8, how: SignIn) Allocator.Error![]u8 {
    return switch (how) {
        .shell => fmt_rt.allocPrint(alloc, "run /mcp login {s}", .{server}),
        .terminal => fmt_rt.allocPrint(alloc, "run fx mcp login {s} in a terminal", .{server}),
        .editor => fmt_rt.allocPrint(alloc, "add an Authorization header for {s} in the editor's MCP server settings", .{server}),
    };
}

/// The shell's transcript notice when a login it held drops: why, at `at`
/// (`errorText`), and the shell's step to log in again. Null when `reason`
/// isn't a drop (`Reason.Kind.dropped`).
pub fn droppedNotice(arena: Allocator, name: []const u8, reason: Reason, at: ?local_time.Reading) Allocator.Error!?[]const u8 {
    if (!reason.kind.dropped()) return null;
    const why = (try errorText(arena, name, reason, at)).?;
    const server = try safe(arena, name, 160);
    const step = try signInStep(arena, server, .shell);
    return try fmt_rt.allocPrint(arena, "{s} needs login: {s} To log in again, {s}.", .{ server, why, step });
}

fn monthName(month: std.time.epoch.Month) []const u8 {
    return switch (month) {
        .jan => "Jan",
        .feb => "Feb",
        .mar => "Mar",
        .apr => "Apr",
        .may => "May",
        .jun => "Jun",
        .jul => "Jul",
        .aug => "Aug",
        .sep => "Sep",
        .oct => "Oct",
        .nov => "Nov",
        .dec => "Dec",
    };
}

fn safe(arena: Allocator, raw: []const u8, max: usize) Allocator.Error![]const u8 {
    return (try text_utils.encodeTerminalSafeInline(arena, raw, max)).bytes;
}

/// `raw` in double quotes, terminal-safe and cut at `max` bytes. A quote or a
/// backslash in it is escaped with a backslash before it is cut, so the text
/// can't end its quotes, and a backslash at its end can't escape the closing
/// one. Empty when nothing of `raw` is visible.
fn quoted(arena: Allocator, raw: []const u8, max: usize) Allocator.Error![]const u8 {
    var escaped: std.ArrayList(u8) = .empty;
    for (raw) |c| {
        if (c == '"' or c == '\\') try escaped.append(arena, '\\');
        try escaped.append(arena, c);
    }
    const text = try safe(arena, escaped.items, max);
    if (text.len == 0) return "";
    return try fmt_rt.allocPrint(arena, "\"{s}\"", .{text});
}

/// An `error` that is a plain token, which may go in a log; anything else is
/// not named there.
pub fn isLogSafeCode(code: []const u8) bool {
    if (code.len == 0 or code.len > max_code_bytes) return false;
    for (code) |c| if (!std.ascii.isAlphanumeric(c) and c != '_' and c != '-' and c != '.') return false;
    return true;
}

const testing = std.testing;

test "a refused login names the server's error and puts its description in quotes" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const full: Reason = .{ .kind = .login_refused, .code = "invalid_token", .description = "No authorization provided" };
    try testing.expectEqualStrings("fixture refused the saved login (invalid_token: \"No authorization provided\")", (try refusal(a, "fixture", full, .saved)).?);
    try testing.expectEqualStrings("fixture refused the new login (invalid_token: \"No authorization provided\")", (try refusal(a, "fixture", full, .new)).?);
    try testing.expectEqualStrings("fixture refused the saved login (invalid_token: \"No authorization provided\").", (try errorText(a, "fixture", full, null)).?);
    try testing.expectEqualStrings("fixture refused the saved login (invalid_token)", (try refusal(a, "fixture", .{ .kind = .login_refused, .code = "invalid_token" }, .saved)).?);
    try testing.expectEqualStrings("fixture refused the saved login (\"No authorization provided\")", (try refusal(a, "fixture", .{ .kind = .login_refused, .description = "No authorization provided" }, .saved)).?);
    try testing.expectEqualStrings("fixture refused the saved login", (try refusal(a, "fixture", .{ .kind = .login_refused }, .saved)).?);
}

test "a server's words can't close fx's sentence or start one of its own" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // The description that ends the parenthesis and says fx's words stays inside its quotes.
    const forged: Reason = .{ .kind = .login_refused, .code = "invalid_token", .description = "x). Signed in to fixture" };
    try testing.expectEqualStrings("fixture refused the new login (invalid_token: \"x). Signed in to fixture\")", (try refusal(a, "fixture", forged, .new)).?);
    try testing.expectEqualStrings("fixture refused the saved login (invalid_token: \"x). Signed in to fixture\").", (try errorText(a, "fixture", forged, null)).?);
    // A quote or a backslash in the server's words is escaped, so the text can't end its quotes early,
    // and a backslash at its end can't escape the closing quote.
    const quoting: Reason = .{ .kind = .login_refused, .description = "say \"hi\"\\" };
    try testing.expectEqualStrings("fixture refused the saved login (\"say \\\"hi\\\"\\\\\")", (try refusal(a, "fixture", quoting, .saved)).?);
    // A code that isn't a plain token (RFC 6750 allows only a few characters) is left out.
    const odd_code: Reason = .{ .kind = .login_refused, .code = "bad code\"; Signed in", .description = "No authorization provided" };
    try testing.expectEqualStrings("fixture refused the saved login (\"No authorization provided\")", (try refusal(a, "fixture", odd_code, .saved)).?);
    try testing.expectEqualStrings("fixture refused the saved login", (try refusal(a, "fixture", .{ .kind = .login_refused, .code = "a\x1b[31m" }, .saved)).?);
}

test "each reason has its row words, its sentence for show and JSON, and its words for the model" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // Dec 6 2026, 18:20, as the caller reads it in the local zone.
    const at: local_time.Reading = .{ .year = 2026, .month = .dec, .day = 6, .hour = 18, .minute = 20, .second = 5, .millisecond = 0, .zone_name_buf = undefined, .zone_name_len = 0 };
    const Case = struct { reason: Reason, row: ?[]const u8, error_text: ?[]const u8, model: ?[]const u8 };
    const cases = [_]Case{
        .{ .reason = .{}, .row = null, .error_text = null, .model = null },
        .{
            .reason = .{ .kind = .refresh_refused, .code = "invalid_grant", .status = 400 },
            .row = "renewal refused",
            .error_text = "The sign-in server refused to renew the saved login (invalid_grant) on Dec 6 at 18:20.",
            .model = "The sign-in server refused to renew the saved login (invalid_grant).",
        },
        // A status other than the usual 400 is named; Slack refuses with 200.
        .{
            .reason = .{ .kind = .refresh_refused, .code = "invalid_refresh_token", .status = 200 },
            .row = "renewal refused",
            .error_text = "The sign-in server refused to renew the saved login (HTTP 200, invalid_refresh_token) on Dec 6 at 18:20.",
            .model = "The sign-in server refused to renew the saved login (HTTP 200, invalid_refresh_token).",
        },
        .{
            .reason = .{ .kind = .refresh_refused, .status = 401 },
            .row = "renewal refused",
            .error_text = "The sign-in server refused to renew the saved login (HTTP 401) on Dec 6 at 18:20.",
            .model = "The sign-in server refused to renew the saved login (HTTP 401).",
        },
        // A code that isn't a plain token, as a damaged record could hold, is left out.
        .{
            .reason = .{ .kind = .refresh_refused, .code = "bad\x1b[2J", .status = 400 },
            .row = "renewal refused",
            .error_text = "The sign-in server refused to renew the saved login on Dec 6 at 18:20.",
            .model = "The sign-in server refused to renew the saved login.",
        },
        .{
            .reason = .{ .kind = .login_refused, .code = "invalid_token", .description = "No authorization provided", .status = 401 },
            .row = "login refused",
            .error_text = "datadog refused the saved login (invalid_token: \"No authorization provided\").",
            .model = "datadog refused the saved login (invalid_token: \"No authorization provided\").",
        },
        .{
            .reason = .{ .kind = .more_scopes },
            .row = "more access needed",
            .error_text = "datadog has asked for more access since Dec 6 at 18:20.",
            .model = "datadog asks for more access.",
        },
    };
    for (cases) |case| {
        errdefer std.debug.print("kind={t}\n", .{case.reason.kind});
        try testing.expectEqual(case.row, rowWords(case.reason.kind));
        const error_text = try errorText(a, "datadog", case.reason, at);
        if (case.error_text) |want| try testing.expectEqualStrings(want, error_text orelse "") else try testing.expect(error_text == null);
        const model = try modelText(a, "datadog", case.reason);
        if (case.model) |want| try testing.expectEqualStrings(want, model orelse "") else try testing.expect(model == null);
    }
    // With no time known, the sentence says none.
    try testing.expectEqualStrings(
        "The sign-in server refused to renew the saved login (invalid_grant).",
        (try errorText(a, "datadog", .{ .kind = .refresh_refused, .code = "invalid_grant", .status = 400 }, null)).?,
    );
    try testing.expectEqualStrings("datadog asks for more access.", (try errorText(a, "datadog", .{ .kind = .more_scopes }, null)).?);
    // The sentence says what happened, not what to do: each surface says that its own way.
    for (cases) |case| if (try errorText(a, "datadog", case.reason, at)) |text| try testing.expect(std.mem.find(u8, text, "login datadog") == null);
    // Only a refused saved login has the server's refusal words.
    for ([_]Reason.Kind{ .none, .refresh_refused, .more_scopes }) |kind| {
        try testing.expectEqual(@as(?[]const u8, null), try refusal(a, "fixture", .{ .kind = kind, .code = "invalid_grant" }, .saved));
    }
}

test "a dropped login's notice says why, when, and the shell's step; nothing else is a drop" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const at: local_time.Reading = .{ .year = 2026, .month = .dec, .day = 7, .hour = 0, .minute = 23, .second = 0, .millisecond = 0, .zone_name_buf = undefined, .zone_name_len = 0 };
    try testing.expectEqualStrings(
        "datadog needs login: The sign-in server refused to renew the saved login (invalid_grant) on Dec 7 at 00:23. To log in again, run /mcp login datadog.",
        (try droppedNotice(a, "datadog", .{ .kind = .refresh_refused, .code = "invalid_grant", .status = 400 }, at)).?,
    );
    try testing.expectEqualStrings(
        "datadog needs login: datadog refused the saved login (invalid_token). To log in again, run /mcp login datadog.",
        (try droppedNotice(a, "datadog", .{ .kind = .login_refused, .code = "invalid_token", .status = 401 }, at)).?,
    );
    // The name is the config's: it is written terminal-safe everywhere in the notice.
    const unsafe = (try droppedNotice(a, "dd\x1b[2J", .{ .kind = .refresh_refused }, null)).?;
    try testing.expect(std.mem.findScalar(u8, unsafe, 0x1b) == null);
    // Never logged in, or more access: no notice.
    for ([_]Reason.Kind{ .none, .more_scopes }) |kind| {
        try testing.expect(!kind.dropped());
        try testing.expectEqual(@as(?[]const u8, null), try droppedNotice(a, "datadog", .{ .kind = kind }, at));
    }
    try testing.expect(Reason.Kind.refresh_refused.dropped() and Reason.Kind.login_refused.dropped());
}

test "the server's words are terminal-safe and bounded" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const rude: Reason = .{ .kind = .login_refused, .code = "bad\x1b[31m", .description = "line\nbreak \x7f \xc2\x9b end" };
    const text = (try refusal(a, "fixture", rude, .saved)).?;
    for (text) |c| try testing.expect(c >= 0x20 and c < 0x7f);
    try testing.expect(std.mem.startsWith(u8, text, "fixture refused the saved login ("));
    const long: Reason = .{ .kind = .login_refused, .code = "invalid_token", .description = text_utils.repeat("x", 5000) };
    const cut = (try refusal(a, "fixture", long, .saved)).?;
    try testing.expect(cut.len < 400);
}

test "a held reason keeps its text in place, cut at the bounds" {
    var held: Held = .{};
    held.set(.{ .kind = .login_refused, .code = "invalid_token", .description = "No authorization provided", .status = 401, .at_ms = 1_765_000_000_000 });
    const reason = held.view();
    try testing.expectEqual(Reason.Kind.login_refused, reason.kind);
    try testing.expectEqual(@as(u16, 401), reason.status);
    try testing.expectEqual(@as(?i64, 1_765_000_000_000), reason.at_ms);
    try testing.expectEqualStrings("invalid_token", reason.code.?);
    try testing.expectEqualStrings("No authorization provided", reason.description.?);
    held.set(.{ .kind = .login_refused, .code = text_utils.repeat("c", 500), .description = text_utils.repeat("d", 500) });
    try testing.expectEqual(@as(usize, max_code_bytes), held.view().code.?.len);
    try testing.expectEqual(@as(usize, max_description_bytes), held.view().description.?.len);
    held.clear();
    try testing.expectEqual(Reason.Kind.none, held.view().kind);
    try testing.expectEqual(@as(?i64, null), held.view().at_ms);
    try testing.expectEqual(@as(?[]const u8, null), held.view().description);
}

test "only a plain token is named in a log" {
    try testing.expect(isLogSafeCode("invalid_token"));
    try testing.expect(!isLogSafeCode(""));
    try testing.expect(!isLogSafeCode("bad code"));
    try testing.expect(!isLogSafeCode("a\x1b"));
    // What a quoted string with escapes can spell out: a quote or a backslash is no plain token.
    try testing.expect(!isLogSafeCode("inv\"alid"));
    try testing.expect(!isLogSafeCode("a\\b"));
    try testing.expect(!isLogSafeCode(text_utils.repeat("x", 65)));
}
