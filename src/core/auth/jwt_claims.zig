//! Reads the claims of a JSON Web Token without checking its signature. fx
//! reads claims only from a token it already holds, to schedule its renewal
//! or to name what it belongs to; the issuer checks the signature when fx
//! sends the token.
const std = @import("std");
const base64_decode = @import("../shared/base64_decode.zig");
const secret = @import("secret.zig");

pub const Error = error{ InvalidJwt, OutOfMemory };

/// The claims of `token`, a JWT of exactly three dot-separated parts, as a
/// JSON object. The claims are a credential's, so every copy is allocated
/// through `wiping` and wiped when it is given back; `wiping` must outlive
/// the result. Caller owns the result and calls `deinit`.
pub fn parse(wiping: *secret.Wiping, token: []const u8) Error!std.json.Parsed(std.json.Value) {
    var parts = std.mem.splitScalar(u8, token, '.');
    _ = parts.next() orelse return error.InvalidJwt;
    const payload = parts.next() orelse return error.InvalidJwt;
    _ = parts.next() orelse return error.InvalidJwt;
    if (parts.next() != null) return error.InvalidJwt;

    const alloc = wiping.allocator();
    const decoded_len = base64_decode.calcSizeForSliceUrlSafeNoPad(payload) catch return error.InvalidJwt;
    const decoded = try alloc.alloc(u8, decoded_len);
    defer secret.zeroAndFree(alloc, decoded);
    base64_decode.decodeUrlSafeNoPad(decoded, payload) catch return error.InvalidJwt;

    var parsed = std.json.parseFromSlice(std.json.Value, alloc, decoded, .{ .allocate = .alloc_always }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidJwt,
    };
    errdefer parsed.deinit();
    if (parsed.value != .object) return error.InvalidJwt;
    return parsed;
}

fn testToken(buf: []u8, claims: []const u8) []const u8 {
    const encoder = std.base64.Base64Encoder.init(std.base64.url_safe_alphabet_chars, null);
    const header = "eyJhbGciOiJSUzI1NiJ9.";
    @memcpy(buf[0..header.len], header);
    const payload = encoder.encode(buf[header.len..][0..encoder.calcSize(claims.len)], claims);
    const signature = ".c2lnbmF0dXJl";
    @memcpy(buf[header.len + payload.len ..][0..signature.len], signature);
    return buf[0 .. header.len + payload.len + signature.len];
}

test "jwt claims: a three-part token yields its claims, and anything else is refused" {
    var wiping: secret.Wiping = .init(std.testing.allocator);
    var buf: [256]u8 = undefined;
    var claims = try parse(&wiping, testToken(&buf, "{\"sub\":\"account_example\",\"exp\":1700000000}"));
    defer claims.deinit();
    try std.testing.expectEqualStrings("account_example", claims.value.object.get("sub").?.string);
    try std.testing.expectEqual(@as(i64, 1700000000), claims.value.object.get("exp").?.integer);

    var array_buf: [256]u8 = undefined;
    for ([_][]const u8{
        "",
        "only-one-part",
        "two.parts",
        "four.parts.in.all",
        "header.%%%.signature",
        testToken(&array_buf, "[\"not\",\"an\",\"object\"]"),
    }) |token| {
        try std.testing.expectError(error.InvalidJwt, parse(&wiping, token));
    }
}

fn fuzzJwtClaimsParse(_: void, smith: *std.testing.Smith) anyerror!void {
    var buffer: [4096]u8 = undefined;
    const len: usize = @intCast(smith.slice(&buffer));
    var wiping: secret.Wiping = .init(std.testing.allocator);
    var parsed = parse(&wiping, buffer[0..len]) catch |err| switch (err) {
        error.OutOfMemory => return err,
        error.InvalidJwt => return,
    };
    defer parsed.deinit();
    try std.testing.expect(parsed.value == .object);
}

test "jwt_claims_parse: JWT claims parser decodes or refuses fuzzed tokens cleanly" {
    try std.testing.fuzz({}, fuzzJwtClaimsParse, .{
        .corpus = &(@import("fuzz_seed").slices(.{
            "",
            "a.b",
            "a.b.c",
            "a.b.c.d",
            "eyJhbGciOiJSUzI1NiJ9.eyJzdWIiOiJhY2N0XzEifQ.sig",
            "eyJhbGciOiJSUzI1NiJ9.W10.sig",
        }) ++ @import("fuzz_corpus").jwt_claims_parse.*),
    });
}
