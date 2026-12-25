//! Why each MCP login fx dropped is gone: a refused renewal or a refused login,
//! its error, its HTTP status, and when. The credential store keeps the records
//! in their own file, `dropped-v1.json`, beside `credentials-v3.json`, so a new
//! fx, `fx mcp list`, and `fx mcp show` say why a server needs a login after the
//! process that saw the refusal has ended. A record exists only while no login
//! is saved under its key (`tests/tla/mcp_host/SharedLogins.tla`
//! `DroppedOnlyWhileNoLogin`): `credentials.Store` writes one in the step that
//! drops the login and clears it in the step that saves, removes, or signs out
//! of one.
//!
//! Not inside `credentials-v3.json`: an older build that reads an entry with no
//! tokens there takes the whole store as unreadable and refuses to write it.
//!
//! No secret goes in: a record names its login by the digest of the key the
//! store saves it under (`credentials.keyDigest`). Pure: this file reads and
//! writes bytes the store hands it, and does no I/O.
const std = @import("std");
const fmt_rt = @import("../shared/fmt_rt.zig");
const login_words = @import("login_words.zig");
const json_decode = @import("../shared/json_decode.zig");
const text_utils = @import("../shared/text_utils.zig");

const Allocator = std.mem.Allocator;

pub const file_name = "dropped-v1.json";
/// The format this fx writes. A file with another version is a newer fx's: it
/// reads as unreadable, and is never written over.
const version = 1;
/// The most records kept; a new one past it pushes out the oldest.
pub const max_records = 64;
/// The largest file read: `max_records` records with room to spare.
pub const max_file_bytes: usize = 64 * 1024;

/// A key's digest in hex, as the file names it.
const KeyHex = [64]u8;

pub const Error = error{ OutOfMemory, DroppedLoginsUnreadable };

/// Why one login was dropped.
pub const Record = struct {
    key: KeyHex,
    kind: Kind,
    code_len: u8 = 0,
    code: [login_words.max_code_bytes]u8 = undefined,
    status: u16 = 0,
    at_ms: i64,

    /// The reasons a login is dropped for; the others never drop one.
    pub const Kind = enum { login_refused, refresh_refused };

    /// A record of `reason` for the login under `key`; null for a reason that
    /// drops no login, or one with no time. The code is cut at its bound.
    pub fn of(key: KeyHex, why: login_words.Reason) ?Record {
        const kind: Kind = switch (why.kind) {
            .login_refused => .login_refused,
            .refresh_refused => .refresh_refused,
            .none, .more_scopes => return null,
        };
        var r: Record = .{ .key = key, .kind = kind, .status = why.status, .at_ms = why.at_ms orelse return null };
        if (why.code) |text| {
            r.code_len = @intCast(@min(text.len, r.code.len));
            @memcpy(r.code[0..r.code_len], text[0..r.code_len]);
        }
        return r;
    }

    /// The reason, borrowing `r`.
    pub fn reason(r: *const Record) login_words.Reason {
        return .{
            .kind = switch (r.kind) {
                .login_refused => .login_refused,
                .refresh_refused => .refresh_refused,
            },
            .code = if (r.code_len > 0) r.code[0..r.code_len] else null,
            .status = r.status,
            .at_ms = r.at_ms,
        };
    }
};

/// The records, oldest first.
pub const Doc = struct {
    records: std.ArrayList(Record) = .empty,

    pub fn deinit(d: *Doc, alloc: Allocator) void {
        d.records.deinit(alloc);
    }

    pub fn find(d: *const Doc, key: KeyHex) ?*const Record {
        for (d.records.items) |*r| if (std.mem.eql(u8, &r.key, &key)) return r;
        return null;
    }

    /// Keeps `record` as the newest, in place of one of its key; past
    /// `max_records` the oldest goes.
    pub fn put(d: *Doc, alloc: Allocator, record: Record) Allocator.Error!void {
        _ = d.clear(record.key);
        try d.records.append(alloc, record);
        if (d.records.items.len > max_records) _ = d.records.orderedRemove(0);
    }

    /// Drops every record of `key`; false when there was none. A file that
    /// names a key twice still reads: unreadable, it would never be written
    /// over, and its record would outlive every logout.
    pub fn clear(d: *Doc, key: KeyHex) bool {
        var kept: usize = 0;
        for (d.records.items) |r| {
            if (std.mem.eql(u8, &r.key, &key)) continue;
            d.records.items[kept] = r;
            kept += 1;
        }
        const cleared = kept < d.records.items.len;
        d.records.shrinkRetainingCapacity(kept);
        return cleared;
    }

    pub fn encode(d: *const Doc, w: *std.Io.Writer) std.Io.Writer.Error!void {
        try fmt_rt.print(w, "{{\"version\":{d},\"dropped\":[", .{version});
        for (d.records.items, 0..) |*r, i| {
            if (i > 0) try w.writeByte(',');
            try fmt_rt.print(w, "{{\"key\":\"{s}\",\"kind\":\"{s}\",\"code\":", .{ &r.key, @tagName(r.kind) });
            try text_utils.writeJsonCompact(if (r.code_len > 0) @as(?[]const u8, r.code[0..r.code_len]) else null, w);
            try fmt_rt.print(w, ",\"status\":{d},\"at_ms\":{d}}}", .{ r.status, r.at_ms });
        }
        try w.writeAll("]}");
    }

    /// The records `bytes` hold. A file that doesn't parse, has another
    /// version, more records than `max_records`, or a record this fx can't
    /// read fails with `error.DroppedLoginsUnreadable`.
    pub fn parse(alloc: Allocator, bytes: []const u8) Error!Doc {
        const Saved = struct {
            version: u32,
            dropped: []const struct { key: []const u8, kind: []const u8, code: ?[]const u8 = null, status: u16 = 0, at_ms: i64 },
        };
        var arena: std.heap.ArenaAllocator = .init(alloc);
        defer arena.deinit();
        const saved = json_decode.parseFromSliceLeaky(Saved, arena.allocator(), bytes, .{ .ignore_unknown_fields = true }) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.DroppedLoginsUnreadable,
        };
        if (saved.version != version or saved.dropped.len > max_records) return error.DroppedLoginsUnreadable;
        var doc: Doc = .{};
        errdefer doc.deinit(alloc);
        try doc.records.ensureTotalCapacity(alloc, saved.dropped.len);
        for (saved.dropped) |entry| {
            const key = keyFrom(entry.key) orelse return error.DroppedLoginsUnreadable;
            const kind = std.meta.stringToEnum(Record.Kind, entry.kind) orelse return error.DroppedLoginsUnreadable;
            const code = entry.code orelse "";
            if (code.len > login_words.max_code_bytes) return error.DroppedLoginsUnreadable;
            var r: Record = .{ .key = key, .kind = kind, .code_len = @intCast(code.len), .status = entry.status, .at_ms = entry.at_ms };
            @memcpy(r.code[0..code.len], code);
            doc.records.appendAssumeCapacity(r);
        }
        return doc;
    }
};

/// The 64 lowercase hex digits of a key's digest; null for anything else.
fn keyFrom(text: []const u8) ?KeyHex {
    if (text.len != 64) return null;
    for (text) |c| if (!std.ascii.isDigit(c) and !(c >= 'a' and c <= 'f')) return null;
    return text[0..64].*;
}

/// `digest` in the hex the file names keys by.
pub fn keyHex(digest: [32]u8) KeyHex {
    return std.fmt.bytesToHex(digest, .lower);
}

const testing = std.testing;

fn testKey(n: u8) KeyHex {
    var digest: [32]u8 = @splat(0);
    digest[0] = n;
    return keyHex(digest);
}

test "a record keeps the reason a login was dropped for, and only such a reason" {
    const at: i64 = 1_765_000_000_000;
    const kept = Record.of(testKey(1), .{ .kind = .refresh_refused, .code = "invalid_grant", .status = 400, .at_ms = at }).?;
    const back = kept.reason();
    try testing.expectEqual(login_words.Reason.Kind.refresh_refused, back.kind);
    try testing.expectEqualStrings("invalid_grant", back.code.?);
    try testing.expectEqual(@as(u16, 400), back.status);
    try testing.expectEqual(@as(?i64, at), back.at_ms);
    // The server's prose never goes in: a refused login keeps only its error.
    const login = Record.of(testKey(2), .{ .kind = .login_refused, .code = "invalid_token", .description = "No authorization provided", .status = 401, .at_ms = at }).?;
    try testing.expectEqual(@as(?[]const u8, null), login.reason().description);
    // More access asked for drops no login, and a reason with no time has nothing to say when.
    try testing.expect(Record.of(testKey(3), .{ .kind = .more_scopes, .at_ms = at }) == null);
    try testing.expect(Record.of(testKey(3), .{ .kind = .none, .at_ms = at }) == null);
    try testing.expect(Record.of(testKey(3), .{ .kind = .refresh_refused }) == null);
    const long = Record.of(testKey(4), .{ .kind = .refresh_refused, .code = text_utils.repeat("x", 200), .at_ms = at }).?;
    try testing.expectEqual(@as(usize, login_words.max_code_bytes), long.reason().code.?.len);
}

test "the records round-trip, a key has one, a clear takes it, and past the cap the oldest goes" {
    const alloc = testing.allocator;
    var doc: Doc = .{};
    defer doc.deinit(alloc);
    try doc.put(alloc, Record.of(testKey(1), .{ .kind = .refresh_refused, .code = "invalid_grant", .status = 400, .at_ms = 10 }).?);
    try doc.put(alloc, Record.of(testKey(2), .{ .kind = .login_refused, .status = 401, .at_ms = 20 }).?);
    // A newer drop of the same login replaces its record.
    try doc.put(alloc, Record.of(testKey(1), .{ .kind = .refresh_refused, .code = "invalid_client", .status = 401, .at_ms = 30 }).?);
    try testing.expectEqual(@as(usize, 2), doc.records.items.len);
    try testing.expectEqualStrings("invalid_client", doc.find(testKey(1)).?.reason().code.?);

    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    try doc.encode(&out.writer);
    var back = try Doc.parse(alloc, out.written());
    defer back.deinit(alloc);
    try testing.expectEqual(@as(usize, 2), back.records.items.len);
    try testing.expectEqual(@as(i64, 30), back.find(testKey(1)).?.at_ms);
    try testing.expectEqual(@as(?[]const u8, null), back.find(testKey(2)).?.reason().code);
    try testing.expectEqual(@as(u16, 401), back.find(testKey(2)).?.status);

    try testing.expect(back.clear(testKey(2)));
    try testing.expect(!back.clear(testKey(2)));
    try testing.expect(back.find(testKey(2)) == null);

    var full: Doc = .{};
    defer full.deinit(alloc);
    for (0..max_records + 3) |n| try full.put(alloc, Record.of(testKey(@intCast(n)), .{ .kind = .refresh_refused, .at_ms = @intCast(n) }).?);
    try testing.expectEqual(@as(usize, max_records), full.records.items.len);
    try testing.expect(full.find(testKey(0)) == null);
    try testing.expect(full.find(testKey(2)) == null);
    try testing.expect(full.find(testKey(3)) != null);
    try testing.expect(full.find(testKey(max_records + 2)) != null);
}

test "a file that names a key twice still reads, and a clear takes every record of the key" {
    const alloc = testing.allocator;
    const key = text_utils.repeat("a", 64);
    const other = text_utils.repeat("b", 64);
    const twice = "{\"version\":1,\"dropped\":[" ++
        "{\"key\":\"" ++ key ++ "\",\"kind\":\"refresh_refused\",\"code\":\"invalid_grant\",\"status\":400,\"at_ms\":1}," ++
        "{\"key\":\"" ++ other ++ "\",\"kind\":\"login_refused\",\"status\":401,\"at_ms\":2}," ++
        "{\"key\":\"" ++ key ++ "\",\"kind\":\"refresh_refused\",\"code\":\"invalid_client\",\"status\":401,\"at_ms\":3}]}";
    // Read as unreadable, it could never be written over (`credentials.zig`), and the record would outlive a logout.
    var doc = try Doc.parse(alloc, twice);
    defer doc.deinit(alloc);
    try testing.expectEqual(@as(usize, 3), doc.records.items.len);
    try testing.expect(doc.clear(key[0..64].*));
    try testing.expect(doc.find(key[0..64].*) == null);
    try testing.expect(!doc.clear(key[0..64].*));
    try testing.expectEqual(@as(usize, 1), doc.records.items.len);
    try testing.expect(doc.find(other[0..64].*) != null);
    // A put leaves one record of its key.
    var again = try Doc.parse(alloc, twice);
    defer again.deinit(alloc);
    try again.put(alloc, Record.of(key[0..64].*, .{ .kind = .login_refused, .at_ms = 4 }).?);
    var n: usize = 0;
    for (again.records.items) |r| n += @intFromBool(std.mem.eql(u8, &r.key, key));
    try testing.expectEqual(@as(usize, 1), n);
}

test "a damaged file, or a newer fx's, reads as unreadable" {
    const alloc = testing.allocator;
    const key = text_utils.repeat("a", 64);
    var ok = try Doc.parse(alloc, "{\"version\":1,\"dropped\":[{\"key\":\"" ++ key ++ "\",\"kind\":\"refresh_refused\",\"code\":\"invalid_grant\",\"status\":400,\"at_ms\":1}]}");
    defer ok.deinit(alloc);
    try testing.expectEqual(@as(usize, 1), ok.records.items.len);
    const bad = [_][]const u8{
        "",
        "not json",
        "{\"version\":2,\"dropped\":[]}",
        "{\"dropped\":[]}",
        "{\"version\":1,\"dropped\":[{\"key\":\"short\",\"kind\":\"refresh_refused\",\"at_ms\":1}]}",
        "{\"version\":1,\"dropped\":[{\"key\":\"" ++ text_utils.repeat("G", 64) ++ "\",\"kind\":\"refresh_refused\",\"at_ms\":1}]}",
        "{\"version\":1,\"dropped\":[{\"key\":\"" ++ key ++ "\",\"kind\":\"more_scopes\",\"at_ms\":1}]}",
        "{\"version\":1,\"dropped\":[{\"key\":\"" ++ key ++ "\",\"kind\":\"refresh_refused\",\"code\":\"" ++ text_utils.repeat("c", 200) ++ "\",\"at_ms\":1}]}",
        "{\"version\":1,\"dropped\":[{\"key\":\"" ++ key ++ "\",\"kind\":\"refresh_refused\"}]}",
    };
    for (bad) |bytes| try testing.expectError(error.DroppedLoginsUnreadable, Doc.parse(alloc, bytes));
}

/// The most bytes a fuzzed file holds: the size of the buffer `smith.slice` reads into.
const fuzz_buffer_bytes = 4096;

fn fuzzParse(_: void, smith: *testing.Smith) anyerror!void {
    var buffer: [fuzz_buffer_bytes]u8 = undefined;
    const len: usize = @intCast(smith.slice(&buffer));
    const alloc = testing.allocator;
    var doc = Doc.parse(alloc, buffer[0..len]) catch |err| switch (err) {
        error.OutOfMemory => return err,
        error.DroppedLoginsUnreadable => return,
    };
    defer doc.deinit(alloc);
    try testing.expect(doc.records.items.len <= max_records);
    // What parses writes back the same.
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    try doc.encode(&out.writer);
    var again = try Doc.parse(alloc, out.written());
    defer again.deinit(alloc);
    try testing.expectEqual(doc.records.items.len, again.records.items.len);
    // A clear leaves no record of its key, however many the file named.
    if (doc.records.items.len > 0) {
        const key = doc.records.items[0].key;
        var cleared = try Doc.parse(alloc, out.written());
        defer cleared.deinit(alloc);
        _ = cleared.clear(key);
        try testing.expect(cleared.find(key) == null);
    }
    for (doc.records.items, again.records.items) |*want, *got| {
        try testing.expectEqualSlices(u8, &want.key, &got.key);
        try testing.expectEqual(want.kind, got.kind);
        try testing.expectEqualStrings(want.code[0..want.code_len], got.code[0..got.code_len]);
        try testing.expectEqual(want.status, got.status);
        try testing.expectEqual(want.at_ms, got.at_ms);
    }
}

test "a dropped logins file parses or is refused on fuzzed bytes, and what parses writes back the same" {
    try testing.fuzz({}, fuzzParse, .{
        .corpus = &(@import("fuzz_seed").slices(.{
            "",
            "{\"version\":1,\"dropped\":[]}",
            "{\"version\":1,\"dropped\":[{\"key\":\"" ++ text_utils.repeat("a", 64) ++ "\",\"kind\":\"refresh_refused\",\"code\":\"invalid_grant\",\"status\":400,\"at_ms\":1}]}",
            "{\"version\":1,\"dropped\":[{\"key\":\"" ++ text_utils.repeat("a", 64) ++ "\",\"kind\":\"login_refused\",\"code\":\"\\u0000\\ud800\",\"at_ms\":-9223372036854775808}]}",
            "{\"version\":1,\"dropped\":[{\"key\":\"" ++ text_utils.repeat("a", 64) ++ "\",\"kind\":\"refresh_refused\",\"status\":70000,\"at_ms\":1}]}",
            "{\"version\":2,\"dropped\":[]}",
            "[1,2,3]",
        }) ++ @import("fuzz_corpus").dropped_logins.*),
    });
}

test "every saved input of the dropped_logins fuzz target starts with the length of the bytes it holds" {
    try @import("fuzz_seed").expectSavedSlicesWithin(@import("fuzz_corpus").dropped_logins, fuzz_buffer_bytes);
}
