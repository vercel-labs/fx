const std = @import("std");
const text_utils = @import("text_utils.zig");

pub const max_query_bytes: usize = 4 * 1024;
// Distinct tokens require at least one byte each and a separator between them.
pub const max_query_tokens: usize = (max_query_bytes + 1) / 2;

pub const PrepareError = error{
    QueryTooLong,
};

pub const PreparedQuery = struct {
    const TokenRange = struct {
        start: u16,
        end: u16,
    };

    raw: []const u8,
    tokens: [max_query_tokens]TokenRange,
    token_count: usize,

    pub fn tokenAt(self: *const PreparedQuery, index: usize) []const u8 {
        std.debug.assert(index < self.token_count);
        const token = self.tokens[index];
        return self.raw[token.start..token.end];
    }
};

inline fn failPreparedQuery(err: anytype) @TypeOf(err)!PreparedQuery {
    return @errorCast(failPreparedQueryDynamic(err));
}

noinline fn failPreparedQueryDynamic(err: anyerror) anyerror!PreparedQuery {
    return err;
}

test "prepared query failures preserve exact error types and identities" {
    const too_long = failPreparedQuery(error.QueryTooLong);
    try std.testing.expect(@TypeOf(too_long) == error{QueryTooLong}!PreparedQuery);
    try std.testing.expectError(error.QueryTooLong, too_long);
}

pub fn prepare(query: []const u8) PrepareError!PreparedQuery {
    if (query.len > max_query_bytes) return failPreparedQuery(error.QueryTooLong);

    var prepared = PreparedQuery{
        .raw = query,
        .tokens = undefined,
        .token_count = 0,
    };
    var start: ?usize = null;
    for (query, 0..) |byte, index| {
        if (std.ascii.isAlphanumeric(byte)) {
            if (start == null) start = index;
            continue;
        }
        if (start) |token_start| {
            appendToken(&prepared, token_start, index);
            start = null;
        }
    }
    if (start) |token_start| {
        appendToken(&prepared, token_start, query.len);
    }
    return prepared;
}

fn appendToken(
    prepared: *PreparedQuery,
    start: usize,
    end: usize,
) void {
    const token = prepared.raw[start..end];
    for (0..prepared.token_count) |index| {
        const existing = prepared.tokenAt(index);
        if (std.ascii.eqlIgnoreCase(existing, token)) return;
    }
    std.debug.assert(prepared.token_count < max_query_tokens);
    prepared.tokens[prepared.token_count] = .{
        .start = @intCast(start),
        .end = @intCast(end),
    };
    prepared.token_count += 1;
}

pub fn containsCompleteIdentity(raw: []const u8, identities: []const []const u8) bool {
    for (raw, 0..) |_, start| {
        for (identities) |identity| {
            if (identity.len == 0 or identity.len > raw.len - start) continue;
            const end = start + identity.len;
            if (!std.ascii.eqlIgnoreCase(raw[start..end], identity)) continue;
            if (start > 0 and isIdentityByte(raw[start - 1])) continue;
            if (end < raw.len and isIdentityByte(raw[end])) continue;
            return true;
        }
    }
    return false;
}

fn isIdentityByte(byte: u8) bool {
    return std.ascii.isAlphanumeric(byte) or byte == '_' or byte == '-';
}

test "prepared queries accept long requests within the byte bound" {
    const query = text_utils.repeat("workflow ", 100);
    const prepared = try prepare(query);
    try std.testing.expectEqualStrings(query, prepared.raw);
    try std.testing.expectEqual(@as(usize, 1), prepared.token_count);
}

test "prepared queries enforce bounds and deduplicate case-insensitively" {
    const prepared = try prepare("GitHub github GITHUB issue");
    try std.testing.expectEqual(@as(usize, 2), prepared.token_count);
    try std.testing.expectEqualStrings("GitHub", prepared.tokenAt(0));
    try std.testing.expectEqualStrings("issue", prepared.tokenAt(1));

    const maximum = try prepare(text_utils.repeat("a", max_query_bytes));
    try std.testing.expectEqualStrings(text_utils.repeat("a", max_query_bytes), maximum.tokenAt(0));
    try std.testing.expectError(error.QueryTooLong, prepare(text_utils.repeat("a", max_query_bytes + 1)));

    const max_tokens = text_utils.repeat("a ", max_query_tokens);
    _ = try prepare(max_tokens);
    try std.testing.expectError(error.QueryTooLong, prepare(max_tokens ++ "a"));
}

test "an identity counts only whole, with its punctuation" {
    const identities = [_][]const u8{"read/file"};
    try std.testing.expect(containsCompleteIdentity("please use read/file now", &identities));
    try std.testing.expect(!containsCompleteIdentity("please use read file now", &identities));
    try std.testing.expect(!containsCompleteIdentity("please use read/files now", &identities));
    try std.testing.expect(!containsCompleteIdentity("please use my_read/file now", &identities));
}
