//! The authorization code flow's data, pure: PKCE and state, the
//! authorization request, reading and checking
//! the authorization response, registration,
//! token requests with each client authentication method, token responses,
//! and scope sets as the bits `core/auth.zig` keeps.

const std = @import("std");
const wire = @import("../protocol/wire.zig");
const http_headers = @import("../protocol/http_headers.zig");
const discovery = @import("discovery.zig");
const core = @import("../core/auth.zig");

const Allocator = std.mem.Allocator;
const b64 = std.base64.Base64Encoder.init(std.base64.url_safe_alphabet_chars, null);

/// PKCE with S256 (RFC 7636): the verifier is 32 random bytes in base64url,
/// and the challenge the base64url SHA-256 of it.
pub const Pkce = struct {
    verifier: [43]u8,
    challenge: [43]u8,

    pub fn init(random: [32]u8) Pkce {
        var p: Pkce = undefined;
        _ = b64.encode(&p.verifier, &random);
        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(&p.verifier, &digest, .{});
        _ = b64.encode(&p.challenge, &digest);
        return p;
    }
};

/// The state: 32 random bytes in base64url, as long as the PKCE verifier;
/// a bridge such as fx.sh's Slack sign-in takes no shorter one.
pub fn state(random: [32]u8) [43]u8 {
    var out: [43]u8 = undefined;
    _ = b64.encode(&out, &random);
    return out;
}

// ---- Form encoding ----

fn writeEscaped(w: *std.Io.Writer, value: []const u8) std.Io.Writer.Error!void {
    for (value) |c| {
        if (std.ascii.isAlphanumeric(c) or c == '-' or c == '.' or c == '_' or c == '~') {
            try w.writeByte(c);
        } else try w.print("%{X:0>2}", .{c});
    }
}

/// One `name=value` pair of a form or query, with `&` before all but the first.
pub fn writeParam(w: *std.Io.Writer, first: *bool, name: []const u8, value: []const u8) std.Io.Writer.Error!void {
    if (!first.*) try w.writeByte('&');
    first.* = false;
    try writeEscaped(w, name);
    try w.writeByte('=');
    try writeEscaped(w, value);
}

/// Decodes a form or query component: `+` is a space, and `%XX` a byte.
fn unescape(a: Allocator, value: []const u8) error{ OutOfMemory, Malformed }![]const u8 {
    if (std.mem.findAny(u8, value, "%+") == null) return value;
    const out = try a.alloc(u8, value.len);
    var n: usize = 0;
    var i: usize = 0;
    while (i < value.len) : (i += 1) {
        out[n] = switch (value[i]) {
            '+' => ' ',
            '%' => blk: {
                if (i + 2 >= value.len) return error.Malformed;
                const byte = std.fmt.parseInt(u8, value[i + 1 .. i + 3], 16) catch return error.Malformed;
                i += 2;
                break :blk byte;
            },
            else => |c| c,
        };
        n += 1;
    }
    return out[0..n];
}

// ---- The authorization request ----

pub const AuthorizationRequest = struct {
    endpoint: []const u8,
    client_id: []const u8,
    redirect_uri: []const u8,
    /// Space-separated; left out when null.
    scope: ?[]const u8,
    state: []const u8,
    challenge: []const u8,
    /// The canonical server URI.
    resource: []const u8,
};

pub fn writeAuthorizationUrl(w: *std.Io.Writer, r: AuthorizationRequest) std.Io.Writer.Error!void {
    try w.writeAll(r.endpoint);
    try w.writeByte(if (std.mem.findScalar(u8, r.endpoint, '?') == null) '?' else '&');
    var first = true;
    try writeParam(w, &first, "response_type", "code");
    try writeParam(w, &first, "client_id", r.client_id);
    try writeParam(w, &first, "redirect_uri", r.redirect_uri);
    if (r.scope) |s| try writeParam(w, &first, "scope", s);
    try writeParam(w, &first, "state", r.state);
    try writeParam(w, &first, "code_challenge", r.challenge);
    try writeParam(w, &first, "code_challenge_method", "S256");
    try writeParam(w, &first, "resource", r.resource);
}

// ---- The authorization response ----

pub const Response = struct {
    code: ?[]const u8 = null,
    state: ?[]const u8 = null,
    iss: ?[]const u8 = null,
    /// `error`, `error_description`: shown only after the checks pass.
    err: ?[]const u8 = null,
    err_description: ?[]const u8 = null,
};

/// Reads the URL the authorization server redirected to. Its scheme, host,
/// port, and path must be the redirect URI's.
pub fn parseResponse(a: Allocator, callback: []const u8, redirect_uri: []const u8) error{ OutOfMemory, WrongRedirect, Malformed }!Response {
    const got = discovery.parseUrl(callback) orelse return error.WrongRedirect;
    const want = discovery.parseUrl(redirect_uri) orelse return error.WrongRedirect;
    if (!discovery.sameOrigin(got, want) or !std.mem.eql(u8, got.path, want.path)) return error.WrongRedirect;
    var r: Response = .{};
    const q = std.mem.findScalar(u8, got.rest, '?') orelse return r;
    var it = std.mem.splitScalar(u8, got.rest[q + 1 ..], '&');
    while (it.next()) |pair| {
        const eq = std.mem.findScalar(u8, pair, '=') orelse continue;
        const name = try unescape(a, pair[0..eq]);
        const value = try unescape(a, pair[eq + 1 ..]);
        const slot: *?[]const u8 = if (std.mem.eql(u8, name, "code"))
            &r.code
        else if (std.mem.eql(u8, name, "state"))
            &r.state
        else if (std.mem.eql(u8, name, "iss"))
            &r.iss
        else if (std.mem.eql(u8, name, "error"))
            &r.err
        else if (std.mem.eql(u8, name, "error_description"))
            &r.err_description
        else
            continue;
        // A parameter given twice can't be trusted (RFC 6749 §3.1).
        if (slot.* != null) return error.Malformed;
        slot.* = value;
    }
    return r;
}

/// The facts the flow core checks before anything in the response is used:
/// the state against the flow's, and iss against the issuer recorded, both as
/// exact strings.
pub fn checkResponse(r: Response, expected_state: []const u8, issuer: []const u8, advertised: bool) @FieldType(core.FlowEvent, "responded") {
    return .{
        .state_ok = if (r.state) |s| std.mem.eql(u8, s, expected_state) else false,
        .iss = if (r.iss) |i| (if (std.mem.eql(u8, i, issuer)) .match else .wrong) else .none,
        .advertised = advertised,
        .err = r.err != null or r.code == null,
    };
}

// ---- Registration ----

pub const Method = enum { none, client_secret_basic, client_secret_post };

/// A Dynamic Client Registration request for a native public client,
/// asking for refresh tokens.
pub fn writeRegistration(w: *std.Io.Writer, client_name: []const u8, redirect_uri: []const u8) std.Io.Writer.Error!void {
    var json: std.json.Stringify = .{ .writer = w };
    try json.write(.{
        .client_name = client_name,
        .redirect_uris = &[_][]const u8{redirect_uri},
        .grant_types = &[_][]const u8{ "authorization_code", "refresh_token" },
        .response_types = &[_][]const u8{"code"},
        .token_endpoint_auth_method = "none",
        .application_type = "native",
    });
}

pub const Registration = struct {
    client_id: []const u8,
    client_secret: ?[]const u8 = null,
    method: ?Method = null,
};

pub fn parseRegistration(a: Allocator, raw: []const u8) error{ OutOfMemory, Malformed }!Registration {
    var f: [3]?[]const u8 = undefined;
    wire.objectFields(raw, &.{ "client_id", "client_secret", "token_endpoint_auth_method" }, &f) catch return error.Malformed;
    var r: Registration = .{ .client_id = (try wire.decodeString(a, f[0] orelse return error.Malformed)) orelse return error.Malformed };
    if (f[1]) |v| r.client_secret = try wire.decodeString(a, v);
    if (f[2]) |v| r.method = std.meta.stringToEnum(Method, (try wire.decodeString(a, v)) orelse "") orelse return error.Malformed;
    return r;
}

/// The token endpoint's client authentication: the registration's when it
/// named one; else none without a secret; else basic or post, as the server
/// lists them, basic when it lists neither (RFC 8414 §2).
pub fn chooseMethod(registered: ?Method, has_secret: bool, supported: ?[]const u8) Method {
    if (registered) |m| return m;
    if (!has_secret) return .none;
    const list = supported orelse return .client_secret_basic;
    if (wire.arrayHasString(list, "client_secret_basic") catch false) return .client_secret_basic;
    if (wire.arrayHasString(list, "client_secret_post") catch false) return .client_secret_post;
    return .client_secret_basic;
}

// ---- Token requests and responses ----

pub const Client = struct {
    id: []const u8,
    secret: ?[]const u8 = null,
    method: Method = .none,
};

pub const Grant = union(enum) {
    code: struct { code: []const u8, verifier: []const u8, redirect_uri: []const u8 },
    refresh: []const u8,
    /// RFC 7009 revocation: the token, and which kind it is.
    revoke: struct { token: []const u8, hint: []const u8 },
};

/// A token request's form body, with `resource` and the client's
/// id and secret as its method puts them in the body.
pub fn writeTokenRequest(w: *std.Io.Writer, grant: Grant, resource: []const u8, client: Client) std.Io.Writer.Error!void {
    var first = true;
    switch (grant) {
        .code => |c| {
            try writeParam(w, &first, "grant_type", "authorization_code");
            try writeParam(w, &first, "code", c.code);
            try writeParam(w, &first, "redirect_uri", c.redirect_uri);
            try writeParam(w, &first, "code_verifier", c.verifier);
        },
        .refresh => |token| {
            try writeParam(w, &first, "grant_type", "refresh_token");
            try writeParam(w, &first, "refresh_token", token);
        },
        .revoke => |r| {
            try writeParam(w, &first, "token", r.token);
            try writeParam(w, &first, "token_type_hint", r.hint);
        },
    }
    if (grant != .revoke) try writeParam(w, &first, "resource", resource);
    switch (client.method) {
        .none => try writeParam(w, &first, "client_id", client.id),
        .client_secret_post => {
            try writeParam(w, &first, "client_id", client.id);
            try writeParam(w, &first, "client_secret", client.secret orelse "");
        },
        .client_secret_basic => {},
    }
}

/// `Authorization: Basic`, with the id and secret form-encoded first (RFC 6749
/// §2.3.1). Null unless the method is basic.
pub fn basicAuthorization(a: Allocator, client: Client) Allocator.Error!?[]const u8 {
    if (client.method != .client_secret_basic) return null;
    var pair: std.Io.Writer.Allocating = .init(a);
    writeEscaped(&pair.writer, client.id) catch return error.OutOfMemory;
    pair.writer.writeByte(':') catch return error.OutOfMemory;
    writeEscaped(&pair.writer, client.secret orelse "") catch return error.OutOfMemory;
    const plain = pair.written();
    const out = try a.alloc(u8, 6 + std.base64.Base64Encoder.init(std.base64.standard_alphabet_chars, '=').calcSize(plain.len));
    @memcpy(out[0..6], "Basic ");
    _ = std.base64.Base64Encoder.init(std.base64.standard_alphabet_chars, '=').encode(out[6..], plain);
    return out;
}

pub const Token = struct {
    access: []const u8,
    /// Not always issued; when it comes with a refresh, it replaces
    /// the one held.
    refresh: ?[]const u8 = null,
    expires_in: ?u64 = null,
    scope: ?[]const u8 = null,
};

/// Token types that can't be sent as a bearer token: bound to a key (DPoP,
/// RFC 9449; PoP; MAC) or not an access token at all (N_A, RFC 8693). Any
/// other, such as Slack's `user`, is sent as Bearer, as MCP requires.
fn unsendable(kind: []const u8) bool {
    for ([_][]const u8{ "dpop", "pop", "mac", "n_a" }) |k| if (std.ascii.eqlIgnoreCase(kind, k)) return true;
    return false;
}

/// Whether `access` is an access token as RFC 6749 appendix A.12 spells one,
/// 1*VSCHAR (0x20..0x7E). It goes in the `Authorization` header, where any
/// other byte could break the request.
pub fn validToken(access: []const u8) bool {
    return access.len != 0 and http_headers.printable(access);
}

/// Reads a token response. Every token is sent as Bearer; a type that
/// can't be is refused, and so is an access token that isn't valid.
pub fn parseToken(a: Allocator, raw: []const u8) error{ OutOfMemory, Malformed }!Token {
    var f: [5]?[]const u8 = undefined;
    wire.objectFields(raw, &.{ "access_token", "token_type", "refresh_token", "expires_in", "scope" }, &f) catch return error.Malformed;
    const access = (try wire.decodeString(a, f[0] orelse return error.Malformed)) orelse return error.Malformed;
    const kind = (try wire.decodeString(a, f[1] orelse return error.Malformed)) orelse return error.Malformed;
    if (!validToken(access) or unsendable(kind)) return error.Malformed;
    var t: Token = .{ .access = access };
    if (f[2]) |v| t.refresh = try wire.decodeString(a, v);
    if (f[3]) |v| t.expires_in = std.fmt.parseInt(u64, v, 10) catch null;
    if (f[4]) |v| t.scope = try wire.decodeString(a, v);
    return t;
}

/// Why a token endpoint's answer gave no token, to show the person signing
/// in: its own `error` and `error_description` (RFC 6749 §5.2), at any
/// status since some answer 200 with one (Slack's `ok:false`), or what a
/// 200 answer lacked. Owned by `a`; never any part of a token.
pub fn tokenFailure(a: Allocator, status: u16, raw: []const u8) Allocator.Error![]const u8 {
    var f: [4]?[]const u8 = .{ null, null, null, null };
    const json = if (wire.objectFields(raw, &.{ "error", "error_description", "token_type", "access_token" }, &f)) true else |_| false;
    if (!json) f = .{ null, null, null, null };
    // The code is read without the ASCII whitespace around it, as `descriptionText` reads the description, so a
    // blank code falls through to the status and a padded one joins its description cleanly.
    if (f[0]) |raw_code| if (try wire.decodeString(a, raw_code)) |decoded| {
        const code = std.mem.trim(u8, decoded, &std.ascii.whitespace);
        if (code.len != 0 and printable(code)) {
            const text = if (f[1]) |v| try wire.decodeString(a, v) else null;
            if (text) |t| if (descriptionText(t)) |shown| return a.print("{s}: {s}", .{ code, shown });
            return a.dupe(u8, code);
        }
    };
    if (status != 200) return a.print("its token endpoint answered HTTP {d}", .{status});
    if (!json) return a.dupe(u8, "its token endpoint's answer isn't a JSON object");
    const raw_kind = f[2] orelse return a.dupe(u8, "its token response has no token_type");
    const kind = (try wire.decodeString(a, raw_kind)) orelse return a.dupe(u8, "its token_type isn't a string");
    if (unsendable(kind)) return a.print("its token is of type {s}, which can't be sent as a Bearer token", .{kind});
    if (f[3]) |v| {
        const access = (try wire.decodeString(a, v)) orelse return a.dupe(u8, "its access_token isn't a string");
        if (access.len != 0 and !validToken(access)) return a.dupe(u8, "its token has characters OAuth doesn't allow");
    }
    return a.dupe(u8, "its token response has no access_token");
}

/// An OAuth `error_description` with its surrounding ASCII whitespace
/// removed, or null when nothing but whitespace and dots is left: the words
/// fx shows drop both, so such a description would show as nothing.
pub fn descriptionText(description: []const u8) ?[]const u8 {
    const text = std.mem.trim(u8, description, &std.ascii.whitespace);
    if (std.mem.trim(u8, text, "." ++ std.ascii.whitespace).len == 0) return null;
    return text;
}

/// Whether a decoded error code is safe to show: an escape can spell a control byte, which a plain string never holds.
fn printable(text: []const u8) bool {
    for (text) |byte| if (byte < 0x20 or byte == 0x7f) return false;
    return true;
}

/// The errors that refuse a refresh for good: RFC 6749 §5.2's for a grant or
/// client the server no longer accepts, and Slack's for a dead refresh token.
pub const refresh_refusals = [_][]const u8{ "invalid_grant", "invalid_client", "unauthorized_client", "invalid_refresh_token" };
/// The length of the longest of them, which a code written with escapes can't fit into less than six times over.
const longest_refusal = blk: {
    var longest: usize = 0;
    for (refresh_refusals) |refusal| longest = @max(longest, refusal.len);
    break :blk longest;
};
/// The longest written form of that code: every byte as a six-byte escape, plus the two quotes.
const longest_written_refusal = longest_refusal * 6 + 2;
/// Room to decode any code up to `longest_written_refusal`, which is more than its decoded form needs.
const refusal_buffer_len = 4 * longest_written_refusal;

/// A refresh the token endpoint refused for good: its HTTP status and the
/// error it named. `code` is one of `refresh_refusals`, never the server's
/// own bytes, so it can be logged anywhere. `resent`: the refused refresh
/// token went out before in a refresh that got no answer (a timeout or a lost
/// connection), so the server may have taken it and rotated it then.
pub const Refusal = struct { status: u16, code: []const u8, resent: bool = false };

/// Whether a token endpoint's answer to a refresh refuses it for good, so
/// the refresh token is dropped: an answer at 200 or a 4xx other than 429
/// that names one of `refresh_refusals`. RFC 6749 sends its errors with 400
/// or 401, and Slack sends its own with 200 and `ok:false`. Any other error,
/// such as Slack's `internal_error`, a 429, a 5xx, or an answer naming no
/// error may pass on a retry, so the tokens stay: null.
pub fn refreshRefusal(status: u16, raw: []const u8) ?Refusal {
    if (status != 200 and (status < 400 or status >= 500 or status == 429)) return null;
    var f: [1]?[]const u8 = undefined;
    wire.objectFields(raw, &.{"error"}, &f) catch return null;
    // The code may be written with escapes: decoded into a small stack buffer, since a longer one is none of them.
    const written = f[0] orelse return null;
    if (written.len > longest_written_refusal) return null;
    var buffer: [refusal_buffer_len]u8 = undefined;
    var fixed: std.heap.FixedBufferAllocator = .init(&buffer);
    const code = (wire.decodeString(fixed.allocator(), written) catch return null) orelse return null;
    for (refresh_refusals) |refusal| if (std.mem.eql(u8, code, refusal)) return .{ .status = status, .code = refusal };
    return null;
}

// ---- Scopes ----

/// At most 31 scope names, so every mask fits TLC's integers in the traces;
/// more are dropped, and a step-up for a dropped one ends at the bound.
pub const max_scopes = 31;

/// Scope names, each a bit of the masks `core/auth.zig` keeps. The names are
/// copied into the set's allocator.
pub const ScopeSet = struct {
    names: [max_scopes][]const u8 = undefined,
    count: u8 = 0,

    pub fn bit(s: *ScopeSet, a: Allocator, name: []const u8) Allocator.Error!u32 {
        for (s.names[0..s.count], 0..) |n, i| if (std.mem.eql(u8, n, name)) return @as(u32, 1) << @intCast(i);
        if (s.count == s.names.len) return 0;
        s.names[s.count] = try a.dupe(u8, name);
        s.count += 1;
        return @as(u32, 1) << @intCast(s.count - 1);
    }

    /// The bits for a space-separated list.
    pub fn ofList(s: *ScopeSet, a: Allocator, names: []const u8) Allocator.Error!u32 {
        var mask: u32 = 0;
        var it = std.mem.tokenizeScalar(u8, names, ' ');
        while (it.next()) |name| mask |= try s.bit(a, name);
        return mask;
    }

    /// The bits for a JSON array of strings; others are skipped.
    pub fn ofArray(s: *ScopeSet, a: Allocator, raw: []const u8) Allocator.Error!u32 {
        var mask: u32 = 0;
        var elements: wire.Elements = undefined;
        elements.init(raw) catch return 0;
        while (elements.next() catch null) |e| {
            if (try wire.decodeString(a, e)) |name| mask |= try s.bit(a, name);
        }
        return mask;
    }

    /// The names in `mask`, kept in `buf`.
    pub fn namesOf(s: *const ScopeSet, mask: u32, buf: *[max_scopes][]const u8) []const []const u8 {
        var n: usize = 0;
        for (s.names[0..s.count], 0..) |name, i| if (mask & (@as(u32, 1) << @intCast(i)) != 0) {
            buf[n] = name;
            n += 1;
        };
        return buf[0..n];
    }

    /// The names in `mask`, space-separated, with `offline_access` added when
    /// `offline`. Null when that leaves none.
    pub fn list(s: *const ScopeSet, a: Allocator, mask: u32, offline: bool) Allocator.Error!?[]const u8 {
        var out: std.ArrayList(u8) = .empty;
        var has_offline = false;
        for (s.names[0..s.count], 0..) |n, i| if (mask & (@as(u32, 1) << @intCast(i)) != 0) {
            if (out.items.len > 0) try out.append(a, ' ');
            try out.appendSlice(a, n);
            has_offline = has_offline or std.mem.eql(u8, n, "offline_access");
        };
        if (offline and !has_offline) {
            if (out.items.len > 0) try out.append(a, ' ');
            try out.appendSlice(a, "offline_access");
        }
        return if (out.items.len == 0) null else out.items;
    }
};

// ---------------------------------------------------------------------------

const testing = std.testing;

test "PKCE S256 and the state (RFC 7636 appendix B)" {
    // The RFC's example: its verifier is the base64url of these 32 bytes.
    const random = [32]u8{ 116, 24, 223, 180, 151, 153, 224, 37, 79, 250, 96, 125, 216, 173, 187, 186, 22, 212, 37, 77, 105, 214, 191, 240, 91, 88, 5, 88, 83, 132, 141, 121 };
    const p: Pkce = .init(random);
    try testing.expectEqualStrings("dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk", &p.verifier);
    try testing.expectEqualStrings("E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM", &p.challenge);
    // As long as the verifier: a bridge such as fx.sh's takes no shorter one.
    try testing.expectEqual(@as(usize, 43), state(@splat(7)).len);
}

test "the authorization URL carries every parameter, encoded" {
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try writeAuthorizationUrl(&out.writer, .{
        .endpoint = "https://a.com/authorize?tenant=x",
        .client_id = "id 1",
        .redirect_uri = "http://127.0.0.1:5000/callback",
        .scope = "mcp:read offline_access",
        .state = "s",
        .challenge = "c",
        .resource = "https://mcp.example.com/mcp",
    });
    try testing.expectEqualStrings("https://a.com/authorize?tenant=x&response_type=code&client_id=id%201&redirect_uri=http%3A%2F%2F127.0.0.1%3A5000%2Fcallback&scope=mcp%3Aread%20offline_access&state=s&code_challenge=c&code_challenge_method=S256&resource=https%3A%2F%2Fmcp.example.com%2Fmcp", out.written());
    out.clearRetainingCapacity();
    try writeAuthorizationUrl(&out.writer, .{ .endpoint = "https://a/x", .client_id = "i", .redirect_uri = "r", .scope = null, .state = "s", .challenge = "c", .resource = "u" });
    try testing.expect(std.mem.find(u8, out.written(), "scope=") == null);
}

test "reads the authorization response and checks state and iss exactly" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const redirect = "http://127.0.0.1:5000/callback";
    const r = try parseResponse(a, "http://127.0.0.1:5000/callback?code=c%2B1&state=abc&iss=https%3A%2F%2Fauth.x.com", redirect);
    try testing.expectEqualStrings("c+1", r.code.?);
    const ok = checkResponse(r, "abc", "https://auth.x.com", true);
    try testing.expect(ok.state_ok and ok.iss == .match and !ok.err);
    // A trailing slash is another issuer; no normalization.
    try testing.expectEqual(core.Iss.wrong, checkResponse(r, "abc", "https://auth.x.com/", true).iss);
    try testing.expect(!checkResponse(r, "abd", "https://auth.x.com", true).state_ok);
    try testing.expect(!checkResponse(.{ .code = "c" }, "abc", "https://auth.x.com", false).state_ok);
    // Neither a code nor an error: nothing to redeem.
    try testing.expect(checkResponse(.{ .state = "abc" }, "abc", "https://auth.x.com", false).err);
    const e = try parseResponse(a, "http://127.0.0.1:5000/callback?error=access_denied&error_description=No+way&state=abc", redirect);
    const checked = checkResponse(e, "abc", "https://auth.x.com", false);
    try testing.expect(checked.err and checked.iss == .none);
    try testing.expectEqualStrings("No way", e.err_description.?);
    try testing.expectError(error.WrongRedirect, parseResponse(a, "http://127.0.0.1:5001/callback?code=c", redirect));
    try testing.expectError(error.WrongRedirect, parseResponse(a, "http://127.0.0.1:5000/other?code=c", redirect));
    try testing.expectError(error.Malformed, parseResponse(a, "http://127.0.0.1:5000/callback?code=a&code=b", redirect));
    try testing.expectError(error.Malformed, parseResponse(a, "http://127.0.0.1:5000/callback?code=%4", redirect));
}

test "registration, and the client authentication it leads to" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var out: std.Io.Writer.Allocating = .init(a);
    try writeRegistration(&out.writer, "fx", "http://127.0.0.1:5000/callback");
    try testing.expectEqualStrings("{\"client_name\":\"fx\",\"redirect_uris\":[\"http://127.0.0.1:5000/callback\"],\"grant_types\":[\"authorization_code\",\"refresh_token\"],\"response_types\":[\"code\"],\"token_endpoint_auth_method\":\"none\",\"application_type\":\"native\"}", out.written());
    const r = try parseRegistration(a, "{\"client_id\":\"c\",\"client_secret\":\"s\",\"token_endpoint_auth_method\":\"client_secret_post\"}");
    try testing.expectEqual(Method.client_secret_post, chooseMethod(r.method, true, "[\"client_secret_basic\"]"));
    try testing.expectEqual(Method.none, chooseMethod(null, false, "[\"client_secret_basic\"]"));
    try testing.expectEqual(Method.client_secret_basic, chooseMethod(null, true, null));
    try testing.expectEqual(Method.client_secret_post, chooseMethod(null, true, "[\"none\",\"client_secret_post\"]"));
    // A method the server writes with an escape is listed all the same; one with a broken escape lists nothing.
    try testing.expectEqual(Method.client_secret_post, chooseMethod(null, true, "[\"none\",\"client_secret_p\\u006fst\"]"));
    try testing.expectEqual(Method.client_secret_basic, chooseMethod(null, true, "[\"client_secret_p\\u006fst\",\"client_secret_b\\u0061sic\"]"));
    try testing.expectEqual(Method.client_secret_basic, chooseMethod(null, true, "[\"client_secret_p\\u006fst\",\"client_secret_basic\"]"));
    try testing.expectEqual(Method.client_secret_basic, chooseMethod(null, true, "[\"n\\u006fne\"]"));
    try testing.expectEqual(Method.client_secret_basic, chooseMethod(null, true, "[\"client_secret_p\\u00zzst\"]"));
    try testing.expectEqual(Method.none, chooseMethod(null, false, "[\"client_secret_p\\u006fst\"]"));
    try testing.expectError(error.Malformed, parseRegistration(a, "{\"client_secret\":\"s\"}"));
    try testing.expectError(error.Malformed, parseRegistration(a, "{\"client_id\":\"c\",\"token_endpoint_auth_method\":\"private_key_jwt\"}"));
}

test "token requests put the client where its method says" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var out: std.Io.Writer.Allocating = .init(a);
    try writeTokenRequest(&out.writer, .{ .code = .{ .code = "c", .verifier = "v", .redirect_uri = "http://127.0.0.1/cb" } }, "https://m/mcp", .{ .id = "i" });
    try testing.expectEqualStrings("grant_type=authorization_code&code=c&redirect_uri=http%3A%2F%2F127.0.0.1%2Fcb&code_verifier=v&resource=https%3A%2F%2Fm%2Fmcp&client_id=i", out.written());
    out.clearRetainingCapacity();
    const post: Client = .{ .id = "i", .secret = "s&", .method = .client_secret_post };
    try writeTokenRequest(&out.writer, .{ .refresh = "r" }, "https://m", post);
    try testing.expectEqualStrings("grant_type=refresh_token&refresh_token=r&resource=https%3A%2F%2Fm&client_id=i&client_secret=s%26", out.written());
    try testing.expectEqual(@as(?[]const u8, null), try basicAuthorization(a, post));
    const basic: Client = .{ .id = "a:b", .secret = "c", .method = .client_secret_basic };
    // "a%3Ab:c" in base64.
    try testing.expectEqualStrings("Basic YSUzQWI6Yw==", (try basicAuthorization(a, basic)).?);
    out.clearRetainingCapacity();
    try writeTokenRequest(&out.writer, .{ .refresh = "r" }, "https://m", basic);
    try testing.expect(std.mem.find(u8, out.written(), "client_id") == null);
}

test "a revocation names the token and its kind, and the client, but no resource (RFC 7009)" {
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try writeTokenRequest(&out.writer, .{ .revoke = .{ .token = "rt&1", .hint = "refresh_token" } }, "https://m", .{ .id = "i" });
    try testing.expectEqualStrings("token=rt%261&token_type_hint=refresh_token&client_id=i", out.written());
}

test "token responses: Bearer only, refresh and expiry optional" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const t = try parseToken(a, "{\"access_token\":\"at\",\"token_type\":\"bearer\",\"expires_in\":3600,\"refresh_token\":\"rt\",\"scope\":\"a b\"}");
    try testing.expectEqualStrings("rt", t.refresh.?);
    try testing.expectEqual(@as(?u64, 3600), t.expires_in);
    const bare = try parseToken(a, "{\"access_token\":\"at\",\"token_type\":\"Bearer\"}");
    try testing.expect(bare.refresh == null and bare.expires_in == null);
    try testing.expectError(error.Malformed, parseToken(a, "{\"access_token\":\"at\",\"token_type\":\"DPoP\"}"));
    try testing.expectError(error.Malformed, parseToken(a, "{\"access_token\":\"at\",\"token_type\":\"N_A\"}"));
    // Slack's user tokens are sent as Bearer.
    const slack = try parseToken(a, "{\"ok\":true,\"access_token\":\"xoxp-1\",\"token_type\":\"user\",\"scope\":\"search:read\"}");
    try testing.expectEqualStrings("xoxp-1", slack.access);
    try testing.expectError(error.Malformed, parseToken(a, "{\"token_type\":\"Bearer\"}"));
    // Only VSCHAR: a CR, LF, NUL, DEL or non-ASCII byte would break the header.
    for ([_][]const u8{ "at\\r\\n1", "at\\n1", "at\\u00001", "at\\u007f", "\\u00e9t", "" }) |bad| {
        const raw = try a.print("{{\"access_token\":\"{s}\",\"token_type\":\"Bearer\"}}", .{bad});
        try testing.expectError(error.Malformed, parseToken(a, raw));
    }
    try testing.expectEqualStrings("a b~", (try parseToken(a, "{\"access_token\":\"a b~\",\"token_type\":\"Bearer\"}")).access);
}

test "token_type written with a JSON escape is the string it spells" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][]const u8{ "Be\\u0061rer", "\\u0062EARER", "\\u0075ser", "bearer" }) |kind| {
        const raw = try a.print("{{\"access_token\":\"at\",\"token_type\":\"{s}\"}}", .{kind});
        try testing.expectEqualStrings("at", (try parseToken(a, raw)).access);
    }
    // Spelled with an escape, a type that can't be sent is still refused, and named.
    try testing.expectError(error.Malformed, parseToken(a, "{\"access_token\":\"at\",\"token_type\":\"DP\\u006fP\"}"));
    try testing.expectEqualStrings(
        "its token is of type DPoP, which can't be sent as a Bearer token",
        try tokenFailure(a, 200, "{\"access_token\":\"at\",\"token_type\":\"DP\\u006fP\"}"),
    );
}

test "a token_type that is not a string refuses the token, and the words say how" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const missing = "its token response has no token_type";
    const not_string = "its token_type isn't a string";
    const cases = [_]struct { kind: ?[]const u8, words: []const u8 }{
        .{ .kind = null, .words = missing },
        .{ .kind = "7", .words = not_string },
        .{ .kind = "null", .words = not_string },
        .{ .kind = "true", .words = not_string },
        .{ .kind = "[\"Bearer\"]", .words = not_string },
        .{ .kind = "{}", .words = not_string },
    };
    for (cases) |c| {
        const raw = if (c.kind) |k|
            try a.print("{{\"access_token\":\"at\",\"token_type\":{s}}}", .{k})
        else
            try a.dupe(u8, "{\"access_token\":\"at\"}");
        try testing.expectError(error.Malformed, parseToken(a, raw));
        try testing.expectEqualStrings(c.words, try tokenFailure(a, 200, raw));
    }
    // An escape that isn't JSON spoils the whole answer, which is said instead.
    for ([_][]const u8{ "\\q", "\\ud800" }) |bad| {
        const raw = try a.print("{{\"access_token\":\"at\",\"token_type\":\"{s}\"}}", .{bad});
        try testing.expectError(error.Malformed, parseToken(a, raw));
        try testing.expectEqualStrings("its token endpoint's answer isn't a JSON object", try tokenFailure(a, 200, raw));
    }
    // An unsendable type keeps its own words, and a good one with no token has none about the type.
    try testing.expectEqualStrings(
        "its token is of type N_A, which can't be sent as a Bearer token",
        try tokenFailure(a, 200, "{\"access_token\":\"at\",\"token_type\":\"N_A\"}"),
    );
    try testing.expectEqualStrings(
        "its token response has no access_token",
        try tokenFailure(a, 200, "{\"token_type\":\"Be\\u0061rer\"}"),
    );
}

test "a refresh answer refuses it only for a grant, client or token the server won't take, at 200 or a 4xx other than 429" {
    try testing.expect(refreshRefusal(400, "{\"error\":\"invalid_grant\"}") != null);
    try testing.expect(refreshRefusal(401, "{\"error\":\"invalid_client\"}") != null);
    try testing.expect(refreshRefusal(400, "{\"error\":\"unauthorized_client\"}") != null);
    // Slack's refusal: HTTP 200 with ok:false.
    try testing.expect(refreshRefusal(200, "{\"ok\":false,\"error\":\"invalid_refresh_token\"}") != null);
    // Slack's errors that pass on a retry keep the tokens.
    for ([_][]const u8{ "internal_error", "service_unavailable", "request_timeout", "fatal_error", "bad_client_secret" }) |code| {
        var buf: [96]u8 = undefined;
        const body = try std.mem.print(&buf, "{{\"ok\":false,\"error\":\"{s}\"}}", .{code});
        try testing.expect(refreshRefusal(200, body) == null);
    }
    try testing.expect(refreshRefusal(400, "{\"error\":\"invalid_request\"}") == null);
    try testing.expect(refreshRefusal(400, "{\"error\":\"temporarily_unavailable\"}") == null);
    // Passing: rate limited, unavailable, or nothing named.
    try testing.expect(refreshRefusal(429, "{\"error\":\"slow_down\"}") == null);
    // A 429 may pass later, whatever it names.
    try testing.expect(refreshRefusal(429, "{\"error\":\"invalid_grant\"}") == null);
    try testing.expect(refreshRefusal(503, "{\"error\":\"temporarily_unavailable\"}") == null);
    try testing.expect(refreshRefusal(302, "{\"error\":\"invalid_grant\"}") == null);
    try testing.expect(refreshRefusal(400, "not json") == null);
    try testing.expect(refreshRefusal(200, "{\"ok\":false}") == null);
    try testing.expect(refreshRefusal(400, "{\"error\":\"\"}") == null);
    try testing.expect(refreshRefusal(400, "{\"error\":7}") == null);
    // What it names is fx's own copy of the code, with the status: the
    // server's bytes never travel further.
    const body = "{\"error\":\"invalid_grant\",\"error_description\":\"Bearer at-secret\"}";
    const refusal = refreshRefusal(400, body) orelse return error.TestExpectedRefusal;
    try testing.expectEqual(@as(u16, 400), refusal.status);
    try testing.expectEqualStrings("invalid_grant", refusal.code);
    try testing.expect(@intFromPtr(refusal.code.ptr) < @intFromPtr(body.ptr) or @intFromPtr(refusal.code.ptr) >= @intFromPtr(body.ptr) + body.len);
}

/// The code of a refusal the answer must be, so that a miss fails the test instead of aborting it.
fn refusedWith(status: u16, raw: []const u8) ![]const u8 {
    const refusal = refreshRefusal(status, raw) orelse return error.TestExpectedRefusal;
    return refusal.code;
}

/// The method a registration names, which it must name.
fn registeredMethod(a: Allocator, raw: []const u8) !Method {
    return (try parseRegistration(a, raw)).method orelse error.TestExpectedMethod;
}

/// A JSON string token that spells `text` with an escape for every byte, six bytes each.
fn allEscaped(a: Allocator, text: []const u8) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(a);
    try out.writer.writeByte('"');
    for (text) |byte| try out.writer.print("\\u{x:0>4}", .{byte});
    try out.writer.writeByte('"');
    return try out.toOwnedSlice();
}

test "a control byte or DEL in an error code is no code to show, and the bytes either side of them are" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const status_words = "its token endpoint answered HTTP 400";
    // 0x7f and 0x1f are refused; 0x20 and 0x7e are kept, so neither edge of the rule moves.
    try testing.expectEqualStrings(status_words, try tokenFailure(a, 400, "{\"error\":\"bad\\u007f\"}"));
    try testing.expectEqualStrings(status_words, try tokenFailure(a, 400, "{\"error\":\"\\u007fbad\"}"));
    try testing.expectEqualStrings(status_words, try tokenFailure(a, 400, "{\"error\":\"bad\\u001f\"}"));
    try testing.expectEqualStrings("bad x", try tokenFailure(a, 400, "{\"error\":\"bad\\u0020x\"}"));
    try testing.expectEqualStrings("bad~", try tokenFailure(a, 400, "{\"error\":\"bad\\u007e\"}"));
}

test "a refusal is seen up to the longest code written as escapes, and not past it" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // The cut-off is `longest_refusal` six-byte escapes and the two quotes: 128 bytes today.
    var longest: usize = 0;
    for (refresh_refusals) |refusal| longest = @max(longest, refusal.len);
    try testing.expectEqual(longest, longest_refusal);
    try testing.expectEqual(@as(usize, 128), longest_written_refusal);
    for (refresh_refusals) |refusal| {
        const body = try a.print("{{\"error\":{s}}}", .{try allEscaped(a, refusal)});
        try testing.expectEqualStrings(refusal, try refusedWith(400, body));
    }
    // The longest one, with an escape for each byte, is exactly 128 bytes long: seen.
    const edge = try allEscaped(a, "invalid_refresh_token");
    try testing.expectEqual(longest_written_refusal, edge.len);
    try testing.expectEqualStrings("invalid_refresh_token", try refusedWith(400, try a.print("{{\"error\":{s}}}", .{edge})));
    // One byte more is 129 bytes: a code too long to be any of them, so the tokens stay.
    const past = try a.print("\"{s}x\"", .{edge[1 .. edge.len - 1]});
    try testing.expectEqual(longest_written_refusal + 1, past.len);
    try testing.expect(refreshRefusal(400, try a.print("{{\"error\":{s}}}", .{past})) == null);
}

/// Decodes a written code the way `refreshRefusal` does, into a buffer of its size: a decode that does not fit fails.
fn decodeInRefusalBuffer(written: []const u8) !void {
    var buffer: [refusal_buffer_len]u8 = undefined;
    var fixed: std.heap.FixedBufferAllocator = .init(&buffer);
    try testing.expect((try wire.decodeString(fixed.allocator(), written)) != null);
}

test "refreshRefusal's buffer decodes every code written up to its cut-off" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for (2..longest_written_refusal + 1) |len| {
        var written: std.Io.Writer.Allocating = .init(a);
        try written.writer.writeByte('"');
        for (0..(len - 2) / 6) |_| try written.writer.writeAll("\\u0061");
        for (0..(len - 2) % 6) |_| try written.writer.writeByte('a');
        try written.writer.writeByte('"');
        try testing.expectEqual(len, written.written().len);
        try decodeInRefusalBuffer(written.written());
    }
    // One short escape and plain bytes for the rest decode to the most bytes at the cut-off, so the buffer must hold them.
    var mixed: std.Io.Writer.Allocating = .init(a);
    try mixed.writer.writeAll("\"\\\\");
    for (0..longest_written_refusal - 4) |_| try mixed.writer.writeByte('a');
    try mixed.writer.writeByte('"');
    try testing.expectEqual(longest_written_refusal, mixed.written().len);
    try decodeInRefusalBuffer(mixed.written());
    for ([_][]const u8{ "\\n", "\\\\" }) |escape| {
        var full: std.Io.Writer.Allocating = .init(a);
        try full.writer.writeByte('"');
        for (0..(longest_written_refusal - 2) / escape.len) |_| try full.writer.writeAll(escape);
        try full.writer.writeByte('"');
        try testing.expectEqual(longest_written_refusal, full.written().len);
        try decodeInRefusalBuffer(full.written());
    }
}

test "an error code, and a registration's method, written with JSON escapes are read as they spell" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // A refresh the server refuses for good is seen as one however `error` is written.
    try testing.expectEqualStrings("invalid_grant", try refusedWith(400, "{\"error\":\"invalid_\\u0067rant\"}"));
    try testing.expectEqualStrings("invalid_refresh_token", try refusedWith(200, "{\"ok\":false,\"error\":\"\\u0069nvalid_refresh_t\\u006fken\"}"));
    try testing.expectEqualStrings("invalid_client", try refusedWith(401, "{\"er\\u0072or\":\"invalid_\\u0063lient\"}"));
    // Spelling is no part of the rule: an escaped code that is not a refusal, one that is too long to be one, a
    // bad escape and a lone surrogate keep the tokens.
    try testing.expect(refreshRefusal(400, "{\"error\":\"invalid_\\u0067rant!\"}") == null);
    try testing.expect(refreshRefusal(400, "{\"error\":\"invalid_\\u0067ran\"}") == null);
    try testing.expect(refreshRefusal(400, "{\"error\":\"invalid_\\q\"}") == null);
    try testing.expect(refreshRefusal(400, "{\"error\":\"\\ud800\"}") == null);
    var long: std.Io.Writer.Allocating = .init(a);
    try long.writer.writeAll("{\"error\":\"");
    for (0..40) |_| try long.writer.writeAll("\\u0069");
    try long.writer.writeAll("\"}");
    try testing.expect(refreshRefusal(400, long.written()) == null);
    try testing.expect(refreshRefusal(429, "{\"error\":\"invalid_\\u0067rant\"}") == null);
    // The code shown for a failed sign-in is the decoded one, with its description.
    try testing.expectEqualStrings("invalid_grant", try tokenFailure(a, 400, "{\"error\":\"invalid_\\u0067rant\"}"));
    try testing.expectEqualStrings("invalid_grant: expired", try tokenFailure(a, 400, "{\"error\":\"invalid_\\u0067rant\",\"error_description\":\"expired\"}"));
    try testing.expectEqualStrings("invalid_code", try tokenFailure(a, 200, "{\"ok\":false,\"error\":\"invalid_c\\u006fde\"}"));
    // An escape that spells a control byte is no code to show: the words stay the status's.
    try testing.expectEqualStrings("its token endpoint answered HTTP 400", try tokenFailure(a, 400, "{\"error\":\"bad\\u001b[31m\"}"));
    try testing.expectEqualStrings("its token endpoint answered HTTP 400", try tokenFailure(a, 400, "{\"error\":\"a\\nb\"}"));
    // The method a registration names may be written with an escape too, and a wrong one is still refused.
    try testing.expectEqual(Method.none, try registeredMethod(a, "{\"client_id\":\"c\",\"token_endpoint_auth_method\":\"n\\u006fne\"}"));
    try testing.expectEqual(Method.client_secret_basic, try registeredMethod(a, "{\"client_id\":\"c\",\"token_endpoint_auth_method\":\"client_secret_\\u0062asic\"}"));
    try testing.expectError(error.Malformed, parseRegistration(a, "{\"client_id\":\"c\",\"token_endpoint_auth_method\":\"private_\\u006bey_jwt\"}"));
    try testing.expectError(error.Malformed, parseRegistration(a, "{\"client_id\":\"c\",\"token_endpoint_auth_method\":7}"));
}

test "a token answer whose access_token is not a string says so, and only a missing one is said to be missing" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][]const u8{ "7", "null", "true", "[\"x\"]", "{}" }) |value| {
        var buf: [96]u8 = undefined;
        const body = try std.mem.print(&buf, "{{\"access_token\":{s},\"token_type\":\"Bearer\"}}", .{value});
        try testing.expectEqualStrings("its access_token isn't a string", try tokenFailure(a, 200, body));
    }
    try testing.expectEqualStrings("its token response has no access_token", try tokenFailure(a, 200, "{\"token_type\":\"Bearer\"}"));
    // An escaped one is a string, and the characters rule still applies to what it spells.
    try testing.expectEqualStrings("its token has characters OAuth doesn't allow", try tokenFailure(a, 200, "{\"access_token\":\"a\\u0007b\",\"token_type\":\"Bearer\"}"));
    try testing.expectEqualStrings("its token response has no access_token", try tokenFailure(a, 200, "{\"access_token\":\"\",\"token_type\":\"Bearer\"}"));
}

test "an empty error code is no code to show, at any status" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectEqualStrings("its token endpoint answered HTTP 400", try tokenFailure(a, 400, "{\"error\":\"\",\"error_description\":\"empty code desc\"}"));
    try testing.expectEqualStrings("its token endpoint answered HTTP 400", try tokenFailure(a, 400, "{\"error\":\"\"}"));
    // At 200 an empty code is as if there were none, so the words are those of an answer with no error field.
    try testing.expectEqualStrings("its token response has no token_type", try tokenFailure(a, 200, "{}"));
    try testing.expectEqualStrings("its token response has no token_type", try tokenFailure(a, 200, "{\"error\":\"\"}"));
    try testing.expectEqualStrings("its token response has no token_type", try tokenFailure(a, 200, "{\"error\":\"\",\"error_description\":\"d\"}"));
}

test "an empty error description is no description to show, at any status" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_]u16{ 400, 200 }) |status| {
        try testing.expectEqualStrings("invalid_grant", try tokenFailure(a, status, "{\"error\":\"invalid_grant\",\"error_description\":\"\"}"));
        try testing.expectEqualStrings("invalid_grant", try tokenFailure(a, status, "{\"error\":\"invalid_grant\",\"error_description\":\"  \"}"));
        try testing.expectEqualStrings("invalid_grant: expired", try tokenFailure(a, status, "{\"error\":\"invalid_grant\",\"error_description\":\"expired\"}"));
        for ([_][]const u8{ "\\t", "\\r\\n", "\\u000b", "\\u000c", ".", " . ", ". . ." }) |raw| {
            const body = try a.print("{{\"error\":\"invalid_grant\",\"error_description\":\"{s}\"}}", .{raw});
            try testing.expectEqualStrings("invalid_grant", try tokenFailure(a, status, body));
        }
        try testing.expectEqualStrings("invalid_grant: expired", try tokenFailure(a, status, "{\"error\":\"invalid_grant\",\"error_description\":\"  expired  \"}"));
        const pad: [320]u8 = @splat(' ');
        const padded = try std.mem.concat(a, u8, &.{ "{\"error\":\"invalid_grant\",\"error_description\":\"", &pad, "expired\"}" });
        try testing.expectEqualStrings("invalid_grant: expired", try tokenFailure(a, status, padded));
    }
}

test "descriptionText drops surrounding whitespace and is null when no word is left" {
    try testing.expectEqualStrings("expired", descriptionText("  expired\r\n").?);
    try testing.expectEqualStrings("a . b", descriptionText(" a . b ").?);
    try testing.expect(descriptionText("") == null);
    try testing.expect(descriptionText(" \t\x0b\x0c\r\n") == null);
    try testing.expect(descriptionText(" . . . ") == null);
    try testing.expect(descriptionText("..") == null);
}

test "scope sets as bits, with offline_access added once" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var s: ScopeSet = .{};
    const challenged = try s.ofList(a, "mcp:read  mcp:write");
    const supported = try s.ofArray(a, "[\"mcp:write\",\"mcp:admin\",3]");
    try testing.expectEqual(@as(u32, 3), challenged);
    try testing.expectEqual(@as(u32, 6), supported);
    try testing.expectEqualStrings("mcp:read mcp:write mcp:admin", (try s.list(a, challenged | supported, false)).?);
    try testing.expectEqualStrings("mcp:read offline_access", (try s.list(a, 1, true)).?);
    try testing.expectEqual(@as(?[]const u8, null), try s.list(a, 0, false));
    try testing.expectEqualStrings("offline_access", (try s.list(a, 0, true)).?);
    const offline = try s.ofList(a, "offline_access");
    try testing.expectEqualStrings("mcp:read offline_access", (try s.list(a, 1 | offline, true)).?);
}

test "a token endpoint's error code is read without the ASCII whitespace around it" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // A blank code is no code: the status says why.
    try std.testing.expectEqualStrings("its token endpoint answered HTTP 400", try tokenFailure(a, 400, "{\"error\":\"   \",\"error_description\":\"expired\"}"));
    try std.testing.expectEqualStrings("its token endpoint answered HTTP 400", try tokenFailure(a, 400, "{\"error\":\" \\t \"}"));
    try std.testing.expectEqualStrings("its token response has no token_type", try tokenFailure(a, 200, "{\"error\":\"\\u000b\"}"));
    // A padded code joins its description with no space before the colon.
    try std.testing.expectEqualStrings("invalid_grant: expired", try tokenFailure(a, 400, "{\"error\":\"invalid_grant  \",\"error_description\":\"expired\"}"));
    try std.testing.expectEqualStrings("invalid_grant", try tokenFailure(a, 400, "{\"error\":\"\\u000binvalid_grant\\u000c\"}"));
}

test "a token endpoint's refusal is said in its own words, and a token never" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings("invalid_grant: the code \"x\" expired", try tokenFailure(a, 400, "{\"error\":\"invalid_grant\",\"error_description\":\"the code \\\"x\\\" expired\"}"));
    try std.testing.expectEqualStrings("invalid_client", try tokenFailure(a, 401, "{\"error\":\"invalid_client\"}"));
    try std.testing.expectEqualStrings("its token endpoint answered HTTP 502", try tokenFailure(a, 502, "<html>bad gateway</html>"));
    try std.testing.expectEqualStrings("its token endpoint answered HTTP 400", try tokenFailure(a, 400, "{\"errors\":[\"nope\"]}"));
    try std.testing.expectEqualStrings("its token endpoint's answer isn't a JSON object", try tokenFailure(a, 200, "access_token=secret"));
    try std.testing.expectEqualStrings("its token is of type mac, which can't be sent as a Bearer token", try tokenFailure(a, 200, "{\"access_token\":\"secret\",\"token_type\":\"mac\"}"));
    // Slack answers 200 with its error.
    try std.testing.expectEqualStrings("invalid_code", try tokenFailure(a, 200, "{\"ok\":false,\"error\":\"invalid_code\"}"));
    try std.testing.expectEqualStrings("its token response has no token_type", try tokenFailure(a, 200, "{\"access_token\":\"secret\"}"));
    try std.testing.expectEqualStrings("its token response has no access_token", try tokenFailure(a, 200, "{\"token_type\":\"bearer\"}"));
    try std.testing.expectEqualStrings("its token response has no access_token", try tokenFailure(a, 200, "{\"access_token\":\"\",\"token_type\":\"bearer\"}"));
    try std.testing.expectEqualStrings("its token has characters OAuth doesn't allow", try tokenFailure(a, 200, "{\"access_token\":\"secret\\r\\nX: 1\",\"token_type\":\"bearer\"}"));
}
