//! OAuth discovery, pure: the `WWW-Authenticate` challenge, the
//! server's canonical URI and the resource check, the
//! metadata URLs in order, which URLs may be fetched or
//! used, and reading both metadata documents with their
//! checks.

const std = @import("std");
const elicitation_url = @import("../protocol/elicitation_url.zig");
const wire = @import("../protocol/wire.zig");

const Allocator = std.mem.Allocator;

// ---- Challenge ----

/// The longest `error` a challenge keeps.
pub const max_error_bytes = 64;
/// The longest `error_description` a challenge keeps. A server chooses these
/// words, and fx shows them to the person, so they are cut where they are kept.
pub const max_description_bytes = 240;

pub const Challenge = struct {
    resource_metadata: ?[]const u8 = null,
    scope: ?[]const u8 = null,
    /// `error="insufficient_scope"`: a step-up.
    insufficient_scope: bool = false,
    /// The `error` the server names for a refused token, such as
    /// `invalid_token`, cut at `max_error_bytes`.
    error_code: ?[]const u8 = null,
    /// Its `error_description`, cut at `max_description_bytes`.
    description: ?[]const u8 = null,
};

/// Reads the Bearer challenge in a `WWW-Authenticate` value, which may hold
/// several challenges (RFC 9110 §11.6.1). Quoted values are unescaped into
/// `a`. Null when no challenge is Bearer.
pub fn parseChallenge(a: Allocator, value: []const u8) Allocator.Error!?Challenge {
    var c: Challenge = .{};
    var found = false;
    var bearer = false;
    var i: usize = 0;
    while (true) {
        while (i < value.len and (isSpace(value[i]) or value[i] == ',')) i += 1;
        if (i == value.len) break;
        const start = i;
        while (i < value.len and !isSeparator(value[i])) i += 1;
        const name = value[start..i];
        var j = i;
        while (j < value.len and isSpace(value[j])) j += 1;
        if (j < value.len and value[j] == '=' and name.len > 0) {
            j += 1;
            // token68, such as base64 ending in "=": not a parameter.
            if (j == value.len or value[j] == '=' or value[j] == ',') {
                while (j < value.len and value[j] == '=') j += 1;
                i = j;
                continue;
            }
            while (j < value.len and isSpace(value[j])) j += 1;
            var param: []const u8 = undefined;
            if (j < value.len and value[j] == '"') {
                var out: std.ArrayList(u8) = .empty;
                j += 1;
                while (j < value.len and value[j] != '"') : (j += 1) {
                    if (value[j] == '\\' and j + 1 < value.len) j += 1;
                    try out.append(a, value[j]);
                }
                if (j < value.len) j += 1;
                param = out.items;
            } else {
                const v = j;
                while (j < value.len and value[j] != ',' and !isSpace(value[j])) j += 1;
                param = value[v..j];
            }
            i = j;
            if (!bearer) continue;
            if (std.ascii.eqlIgnoreCase(name, "resource_metadata")) {
                c.resource_metadata = param;
            } else if (std.ascii.eqlIgnoreCase(name, "scope")) {
                c.scope = param;
            } else if (std.ascii.eqlIgnoreCase(name, "error")) {
                c.insufficient_scope = std.mem.eql(u8, param, "insufficient_scope");
                c.error_code = cut(param, max_error_bytes);
            } else if (std.ascii.eqlIgnoreCase(name, "error_description")) {
                c.description = cut(param, max_description_bytes);
            }
        } else {
            // A scheme name starts a challenge; only the first Bearer counts.
            bearer = !found and std.ascii.eqlIgnoreCase(name, "Bearer");
            found = found or bearer;
            if (name.len == 0) i += 1;
        }
    }
    return if (found) c else null;
}

/// `text` cut to at most `max` bytes, at the start of a character when it is
/// UTF-8.
fn cut(text: []const u8, max: usize) []const u8 {
    if (text.len <= max) return text;
    var end = max;
    while (end > 0 and text[end] & 0xC0 == 0x80) end -= 1;
    return text[0..end];
}

fn isSeparator(c: u8) bool {
    return isSpace(c) or c == ',' or c == '=' or c == '"';
}

/// Folded header lines count as whitespace too.
fn isSpace(c: u8) bool {
    return c == ' ' or c == '\t' or c == '\r' or c == '\n';
}

// ---- URLs ----

pub const Url = struct {
    scheme: []const u8,
    /// The host as written, without brackets for IPv6.
    host: []const u8,
    /// The port, the scheme's default when none is written.
    port: u16,
    /// Everything up to the path: scheme, "://", and authority.
    origin: []const u8,
    /// The path as written, "" for none.
    path: []const u8,
    /// The path and query, without the fragment.
    rest: []const u8,
};

/// Splits an absolute http or https URL. Null for anything else, and for one
/// with a space or control character in it, which a server's metadata may
/// hold and a request line must not.
pub fn parseUrl(url: []const u8) ?Url {
    if (elicitation_url.hasSpaceOrControl(url)) return null;
    const sep = std.mem.find(u8, url, "://") orelse return null;
    const scheme = url[0..sep];
    const default_port: u16 = if (std.ascii.eqlIgnoreCase(scheme, "https"))
        443
    else if (std.ascii.eqlIgnoreCase(scheme, "http"))
        80
    else
        return null;
    const after = url[sep + 3 ..];
    const authority_end = std.mem.findAny(u8, after, "/?#") orelse after.len;
    const authority = after[0..authority_end];
    if (authority.len == 0 or std.mem.findScalar(u8, authority, '@') != null) return null;
    var host = authority;
    var port = default_port;
    if (authority[0] == '[') {
        const close = std.mem.findScalar(u8, authority, ']') orelse return null;
        host = authority[1..close];
        const tail = authority[close + 1 ..];
        if (tail.len > 0) {
            if (tail[0] != ':') return null;
            if (!elicitation_url.portDigits(tail[1..])) return null;
            port = std.fmt.parseInt(u16, tail[1..], 10) catch return null;
        }
    } else if (std.mem.findScalarLast(u8, authority, ':')) |colon| {
        host = authority[0..colon];
        if (!elicitation_url.portDigits(authority[colon + 1 ..])) return null;
        port = std.fmt.parseInt(u16, authority[colon + 1 ..], 10) catch return null;
    }
    if (host.len == 0) return null;
    const origin = url[0 .. sep + 3 + authority_end];
    var rest = url[origin.len..];
    if (std.mem.findScalar(u8, rest, '#')) |hash| rest = rest[0..hash];
    const path = rest[0 .. std.mem.findScalar(u8, rest, '?') orelse rest.len];
    return .{ .scheme = scheme, .host = host, .port = port, .origin = origin, .path = path, .rest = rest };
}

pub fn sameOrigin(x: Url, y: Url) bool {
    return std.ascii.eqlIgnoreCase(x.scheme, y.scheme) and std.ascii.eqlIgnoreCase(x.host, y.host) and x.port == y.port;
}

/// RFC 9728 §3.3: the resource metadata's `resource` names this server:
/// the same origin, and its path the server's or a whole-segment prefix of it.
fn resourceAllowed(server_url: []const u8, resource: []const u8) bool {
    const s = parseUrl(server_url) orelse return false;
    const r = parseUrl(resource) orelse return false;
    if (!sameOrigin(s, r)) return false;
    const rp = std.mem.trimEnd(u8, r.path, "/");
    const sp = std.mem.trimEnd(u8, s.path, "/");
    if (!std.mem.startsWith(u8, sp, rp)) return false;
    return sp.len == rp.len or sp[rp.len] == '/';
}

/// Where to look for the resource metadata, in order: the
/// challenge's `resource_metadata`, resolved against the server URL and only
/// on its origin; then the well-known URI with the server's path,
/// unless it is at the root; then the root one.
pub fn resourceMetadataUrls(a: Allocator, server_url: []const u8, from_challenge: ?[]const u8) (Allocator.Error || error{InvalidUrl})![]const []const u8 {
    const s = parseUrl(server_url) orelse return error.InvalidUrl;
    var urls: std.ArrayList([]const u8) = .empty;
    if (from_challenge) |given| {
        const resolved = if (given.len > 0 and given[0] == '/') try std.mem.concat(a, u8, &.{ s.origin, given }) else given;
        if (parseUrl(resolved)) |u| if (sameOrigin(s, u)) try urls.append(a, resolved);
    }
    const path = std.mem.trimEnd(u8, s.path, "/");
    const root = try std.mem.concat(a, u8, &.{ s.origin, "/.well-known/oauth-protected-resource" });
    if (path.len > 0) try urls.append(a, try std.mem.concat(a, u8, &.{ root, path }));
    try urls.append(a, root);
    return urls.items;
}

/// The authorization server metadata URLs for `issuer`, in order.
pub fn serverMetadataUrls(a: Allocator, issuer: []const u8) (Allocator.Error || error{InvalidUrl})![]const []const u8 {
    const u = parseUrl(issuer) orelse return error.InvalidUrl;
    const path = std.mem.trimEnd(u8, u.path, "/");
    var urls: std.ArrayList([]const u8) = .empty;
    if (path.len == 0) {
        try urls.append(a, try std.mem.concat(a, u8, &.{ u.origin, "/.well-known/oauth-authorization-server" }));
        try urls.append(a, try std.mem.concat(a, u8, &.{ u.origin, "/.well-known/openid-configuration" }));
    } else {
        try urls.append(a, try std.mem.concat(a, u8, &.{ u.origin, "/.well-known/oauth-authorization-server", path }));
        try urls.append(a, try std.mem.concat(a, u8, &.{ u.origin, "/.well-known/openid-configuration", path }));
        try urls.append(a, try std.mem.concat(a, u8, &.{ u.origin, path, "/.well-known/openid-configuration" }));
    }
    return urls.items;
}

/// HTTPS, or HTTP to a loopback host.
pub fn secureOrLoopback(url: []const u8) bool {
    const u = parseUrl(url) orelse return false;
    return std.ascii.eqlIgnoreCase(u.scheme, "https") or isLoopback(u);
}

/// Why fx won't contact a URL for an MCP server.
pub const Refusal = enum { insecure, internal };

/// Why `url` may not be contacted for the MCP server at `server_url`, or null
/// when it may. Requires `https://` unless the host is canonical loopback;
/// only a canonical loopback host is allowed for non-public targets, and only
/// when `server_url` is itself canonical loopback. Malformed, percent-encoded,
/// non-canonical IPv4, trailing-dot IPv4, blocked-suffix, and non-public
/// IPv4/IPv6 hosts return `.internal`.
pub fn refusal(url: []const u8, server_url: []const u8) ?Refusal {
    const u = parseUrl(url) orelse return .insecure;
    const kind = classifyHost(u.host, isBracketed(u));
    if (!std.ascii.eqlIgnoreCase(u.scheme, "https") and kind != .loopback) return .insecure;
    return switch (kind) {
        .public => null,
        .loopback => blk: {
            const s = parseUrl(server_url) orelse break :blk .internal;
            break :blk if (isLoopback(s)) null else .internal;
        },
        else => .internal,
    };
}

/// An authorization server's metadata may be fetched, and the endpoints fx
/// itself contacts used, only where `refusal` finds nothing.
pub fn fetchable(url: []const u8, server_url: []const u8) bool {
    return refusal(url, server_url) == null;
}

/// How many redirects one metadata fetch follows: enough for a well-known
/// URL that moved once and was then renamed.
pub const max_redirects: u8 = 3;

/// Why fx stops at a metadata redirect instead of following it.
pub const RedirectRefusal = enum {
    /// It points at another origin: only the origin that was asked may answer
    /// for its own metadata.
    another_origin,
    insecure,
    internal,
    too_many,
    /// It names no URL fx can fetch.
    malformed,
};

/// Where a metadata answer sends discovery, or why fx won't follow it.
pub const Redirect = union(enum) {
    /// Fetch `to` instead. It borrows `location` or `a`.
    to: []const u8,
    refused: RedirectRefusal,
};

/// A metadata fetch of `from` was answered with a redirect to `location`:
/// follow it to the same origin, to a URL discovery may fetch, and `hops`
/// redirects deep at most, or refuse it with the reason (RFC 8414 §3.1's
/// document, fetched as a GET). `a` holds a resolved address.
pub fn redirect(a: Allocator, from: []const u8, location: []const u8, hops: u8, server_url: []const u8) Allocator.Error!Redirect {
    const base = parseUrl(from) orelse return .{ .refused = .malformed };
    const to = (try resolve(a, base, location)) orelse return .{ .refused = .malformed };
    const moved = parseUrl(to) orelse return .{ .refused = .malformed };
    if (refusal(to, server_url)) |r| return .{ .refused = switch (r) {
        .insecure => .insecure,
        .internal => .internal,
    } };
    if (!sameOrigin(base, moved)) return .{ .refused = .another_origin };
    if (hops >= max_redirects) return .{ .refused = .too_many };
    return .{ .to = to };
}

/// `location` as an absolute URL: its own when it names a scheme and host,
/// else on `base`'s origin when it is a path, else under `base`'s last
/// directory. Null when it names no URL.
fn resolve(a: Allocator, base: Url, location: []const u8) Allocator.Error!?[]const u8 {
    if (parseUrl(location) != null) return location;
    // A scheme fx doesn't fetch is no path on this origin.
    if (std.mem.find(u8, location, "://") != null) return null;
    if (location.len == 0 or elicitation_url.hasSpaceOrControl(location)) return null;
    // A query or fragment alone names no document, and `//host` names another.
    if (location[0] == '?' or location[0] == '#') return null;
    if (location.len > 1 and location[0] == '/' and location[1] == '/')
        return try std.mem.concat(a, u8, &.{ base.scheme, ":", location });
    if (location[0] == '/') return try std.mem.concat(a, u8, &.{ base.origin, location });
    const dir = base.path[0 .. std.mem.findScalarLast(u8, base.path, '/') orelse 0];
    return try std.mem.concat(a, u8, &.{ base.origin, dir, "/", location });
}

const HostKind = enum {
    public,
    loopback,
    invalid_host,
    invalid_ipv6,
    non_canonical_ipv4,
    non_public_ip,
    blocked_host,
};

fn isBracketed(u: Url) bool {
    return u.origin.len > u.scheme.len + 3 and u.origin[u.scheme.len + 3] == '[';
}

fn isLoopback(u: Url) bool {
    return classifyHost(u.host, isBracketed(u)) == .loopback;
}

fn classifyHost(host: []const u8, bracketed: bool) HostKind {
    if (bracketed) {
        const ip6 = std.Io.net.Ip6Address.parse(host, 0) catch return .invalid_ipv6;
        if (std.mem.eql(u8, host, "::1")) return .loopback;
        return if (isPublicIpv6(ip6.bytes)) .public else .non_public_ip;
    }
    std.Io.net.HostName.validate(host) catch return .invalid_host;
    const had_dot = host[host.len - 1] == '.';
    const trimmed = if (had_dot) host[0 .. host.len - 1] else host;
    if (std.Io.net.Ip4Address.parse(trimmed, 0)) |ip4| {
        if (had_dot) return .non_canonical_ipv4;
        if (ip4.bytes[0] == 127) return .loopback;
        return if (isPublicIpv4(ip4.bytes)) .public else .non_public_ip;
    } else |_| {}
    if (endsInNumber(trimmed)) return .non_canonical_ipv4;
    if (isBlockedHostname(trimmed)) {
        const is_local = std.ascii.eqlIgnoreCase(trimmed, "localhost") or
            std.ascii.endsWithIgnoreCase(trimmed, ".localhost");
        return if (!had_dot and is_local) .loopback else .blocked_host;
    }
    return .public;
}

fn endsInNumber(host: []const u8) bool {
    const last = if (std.mem.findScalarLast(u8, host, '.')) |dot| host[dot + 1 ..] else host;
    if (last.len == 0) return false;
    var all_digits = true;
    for (last) |c| {
        if (!std.ascii.isDigit(c)) {
            all_digits = false;
            break;
        }
    }
    if (all_digits) return true;
    if (last.len >= 2 and last[0] == '0' and (last[1] == 'x' or last[1] == 'X')) {
        for (last[2..]) |c| if (!std.ascii.isHex(c)) return false;
        return true;
    }
    return false;
}

fn isBlockedHostname(host: []const u8) bool {
    const exact = [_][]const u8{
        "localhost",
        "metadata",
        "metadata.goog",
        "local",
        "localdomain",
        "internal",
        "broadcasthost",
        "ip6-localhost",
        "ip6-loopback",
        "localhost4",
        "localhost6",
        "localhost4.localdomain4",
        "localhost6.localdomain6",
        "home.arpa",
    };
    for (exact) |name| {
        if (std.ascii.eqlIgnoreCase(host, name)) return true;
    }
    const suffixes = [_][]const u8{ ".localhost", ".local", ".localdomain", ".internal", ".home.arpa" };
    for (suffixes) |suffix| {
        if (host.len > suffix.len and std.ascii.endsWithIgnoreCase(host, suffix)) return true;
    }
    return false;
}

/// Whether `address` is a globally routable public IP address. Shared by
/// `src/tools/web/url_policy.zig` (`tests/tla/web/FetchAdmission.tla`).
pub fn isPublicAddress(address: std.Io.net.IpAddress) bool {
    return switch (address) {
        .ip4 => |ip4| isPublicIpv4(ip4.bytes),
        .ip6 => |ip6| isPublicIpv6(ip6.bytes),
    };
}

fn isPublicIpv4(bytes: [4]u8) bool {
    const ranges = [_]struct {
        prefix: [4]u8,
        bits: u6,
    }{
        .{ .prefix = .{ 0, 0, 0, 0 }, .bits = 8 },
        .{ .prefix = .{ 10, 0, 0, 0 }, .bits = 8 },
        .{ .prefix = .{ 100, 64, 0, 0 }, .bits = 10 },
        .{ .prefix = .{ 127, 0, 0, 0 }, .bits = 8 },
        .{ .prefix = .{ 169, 254, 0, 0 }, .bits = 16 },
        .{ .prefix = .{ 172, 16, 0, 0 }, .bits = 12 },
        .{ .prefix = .{ 192, 0, 0, 0 }, .bits = 24 },
        .{ .prefix = .{ 192, 0, 2, 0 }, .bits = 24 },
        .{ .prefix = .{ 192, 88, 99, 0 }, .bits = 24 },
        .{ .prefix = .{ 192, 168, 0, 0 }, .bits = 16 },
        .{ .prefix = .{ 198, 18, 0, 0 }, .bits = 15 },
        .{ .prefix = .{ 198, 51, 100, 0 }, .bits = 24 },
        .{ .prefix = .{ 203, 0, 113, 0 }, .bits = 24 },
        .{ .prefix = .{ 224, 0, 0, 0 }, .bits = 4 },
        .{ .prefix = .{ 240, 0, 0, 0 }, .bits = 4 },
    };
    for (ranges) |range| {
        if (ipv4InCidr(bytes, range.prefix, range.bits)) return false;
    }
    return true;
}

fn ipv4InCidr(bytes: [4]u8, prefix: [4]u8, bits: u6) bool {
    const value = std.mem.readInt(u32, &bytes, .big);
    const prefix_value = std.mem.readInt(u32, &prefix, .big);
    const mask: u32 = if (bits == 0) 0 else blk: {
        const shift: u8 = @intCast(32 - bits);
        break :blk std.math.shl(u32, std.math.maxInt(u32), shift);
    };
    return (value & mask) == (prefix_value & mask);
}

/// The RFC 6052 well-known NAT64 prefix, 64:ff9b::/96.
const nat64_well_known_prefix = [12]u8{ 0x00, 0x64, 0xff, 0x9b, 0, 0, 0, 0, 0, 0, 0, 0 };

fn isPublicIpv6(bytes: [16]u8) bool {
    // DNS64 puts a host's IPv4 address in the last 32 bits of the well-known
    // prefix, and a NAT64 gateway forwards the packet there, so the IPv4 rule
    // decides. The local-use prefix 64:ff9b:1::/48 stays non-public: the
    // network chooses where it translates (`tests/tla/web/FetchAdmission.tla`
    // NoUnsafeDial, PublicHostAdmitted).
    if (std.mem.eql(u8, bytes[0..12], &nat64_well_known_prefix)) return isPublicIpv4(bytes[12..16].*);

    const in_ipv6_global_unicast = (bytes[0] & 0xe0) == 0x20;
    if (std.Io.net.Ip4Address.fromIp6(.{ .bytes = bytes, .port = 0 })) |ip4| {
        return isPublicIpv4(ip4.bytes) and in_ipv6_global_unicast;
    }

    if (!in_ipv6_global_unicast) return false;
    if (bytes[0] == 0x20 and bytes[1] == 0x01 and (bytes[2] & 0xfe) == 0x00) return false;
    if (bytes[0] == 0x20 and bytes[1] == 0x01 and bytes[2] == 0x0d and bytes[3] == 0xb8) return false;
    if (bytes[0] == 0x20 and bytes[1] == 0x02) return false;
    // 3ff0::/12 (superset of RFC 9637 3fff::/20).
    if (bytes[0] == 0x3f and (bytes[1] & 0xf0) == 0xf0) return false;
    return true;
}

// ---- Documents ----

pub const ResourceMetadata = struct {
    resource: []const u8,
    /// The first authorization server listed.
    issuer: []const u8,
    /// `scopes_supported`, a raw JSON array, when listed.
    scopes: ?[]const u8,
};

const DocumentError = Allocator.Error || error{ Malformed, NoAuthorizationServer, ResourceMismatch, IssuerMismatch, NoPkce, InsecureEndpoint, InternalEndpoint };

/// Reads protected resource metadata for `server_url`.
pub fn parseResourceMetadata(a: Allocator, raw: []const u8, server_url: []const u8) DocumentError!ResourceMetadata {
    var found: [3]?[]const u8 = undefined;
    wire.objectFields(raw, &.{ "resource", "authorization_servers", "scopes_supported" }, &found) catch return error.Malformed;
    const resource = (try wire.decodeString(a, found[0] orelse return error.Malformed)) orelse return error.Malformed;
    if (!resourceAllowed(server_url, resource)) return error.ResourceMismatch;
    var servers: wire.Elements = undefined;
    servers.init(found[1] orelse return error.NoAuthorizationServer) catch return error.Malformed;
    const first = (servers.next() catch return error.Malformed) orelse return error.NoAuthorizationServer;
    const issuer = (try wire.decodeString(a, first)) orelse return error.Malformed;
    if (parseUrl(issuer) == null) return error.Malformed;
    return .{ .resource = resource, .issuer = issuer, .scopes = found[2] };
}

pub const ServerMetadata = struct {
    issuer: []const u8,
    authorization_endpoint: []const u8,
    token_endpoint: []const u8,
    registration_endpoint: ?[]const u8,
    revocation_endpoint: ?[]const u8,
    /// `authorization_response_iss_parameter_supported` (RFC 9207 §2.3).
    iss_supported: bool,
    /// `client_id_metadata_document_supported`.
    cimd_supported: bool,
    /// `token_endpoint_auth_methods_supported`, a raw JSON array, when listed.
    auth_methods: ?[]const u8,
    /// `scopes_supported`, a raw JSON array, when listed.
    scopes: ?[]const u8,
};

/// Reads authorization server metadata fetched for `issuer`: its issuer must
/// be the same string, it must list S256, `authorization_endpoint` must be
/// HTTPS or loopback, and endpoints fx contacts must pass `refusal`.
pub fn parseServerMetadata(a: Allocator, raw: []const u8, issuer: []const u8, server_url: []const u8) DocumentError!ServerMetadata {
    const names = [_][]const u8{
        "issuer",                                         "authorization_endpoint",                "token_endpoint",
        "registration_endpoint",                          "revocation_endpoint",                   "code_challenge_methods_supported",
        "authorization_response_iss_parameter_supported", "client_id_metadata_document_supported", "token_endpoint_auth_methods_supported",
        "scopes_supported",
    };
    var f: [names.len]?[]const u8 = undefined;
    wire.objectFields(raw, &names, &f) catch return error.Malformed;
    const got = (try wire.decodeString(a, f[0] orelse return error.Malformed)) orelse return error.Malformed;
    if (!std.mem.eql(u8, got, issuer)) return error.IssuerMismatch;
    const pkce = f[5] orelse return error.NoPkce;
    if (!(wire.arrayHasString(pkce, "S256") catch return error.Malformed)) return error.NoPkce;
    var m: ServerMetadata = .{
        .issuer = got,
        // The browser opens it; fx itself never contacts it.
        .authorization_endpoint = try endpoint(a, f[1] orelse return error.Malformed),
        .token_endpoint = try contacted(a, f[2] orelse return error.Malformed, server_url),
        .registration_endpoint = null,
        .revocation_endpoint = null,
        .iss_supported = if (f[6]) |v| std.mem.eql(u8, v, "true") else false,
        .cimd_supported = if (f[7]) |v| std.mem.eql(u8, v, "true") else false,
        .auth_methods = f[8],
        .scopes = f[9],
    };
    if (f[3]) |v| m.registration_endpoint = try contacted(a, v, server_url);
    if (f[4]) |v| m.revocation_endpoint = try contacted(a, v, server_url);
    return m;
}

fn endpoint(a: Allocator, raw: []const u8) DocumentError![]const u8 {
    const url = (try wire.decodeString(a, raw)) orelse return error.Malformed;
    if (!secureOrLoopback(url)) return error.InsecureEndpoint;
    return url;
}

/// An endpoint fx itself contacts, where `refusal` must find nothing.
fn contacted(a: Allocator, raw: []const u8, server_url: []const u8) DocumentError![]const u8 {
    const url = (try wire.decodeString(a, raw)) orelse return error.Malformed;
    return switch (refusal(url, server_url) orelse return url) {
        .insecure => error.InsecureEndpoint,
        .internal => error.InternalEndpoint,
    };
}

// ---------------------------------------------------------------------------

const testing = std.testing;

test "reads the Bearer challenge among others, quoted or not" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const c = (try parseChallenge(a, "Basic realm=\"x\", Bearer error=\"insufficient_scope\", scope=\"files:read files:write\",\n resource_metadata=\"https://mcp.example.com/.well-known/oauth-protected-resource\"")).?;
    try testing.expect(c.insufficient_scope);
    try testing.expectEqualStrings("files:read files:write", c.scope.?);
    try testing.expectEqualStrings("https://mcp.example.com/.well-known/oauth-protected-resource", c.resource_metadata.?);
    const t = (try parseChallenge(a, "Basic dXNlcjpwYXNz==, bearer scope=read error=invalid_token, resource_metadata=\"a\\\"b\"")).?;
    try testing.expectEqualStrings("read", t.scope.?);
    try testing.expect(!t.insufficient_scope);
    try testing.expectEqualStrings("a\"b", t.resource_metadata.?);
    try testing.expectEqual(@as(?Challenge, null), try parseChallenge(a, "Basic realm=\"x\""));
    const bare = (try parseChallenge(a, "Bearer")).?;
    try testing.expectEqual(@as(?[]const u8, null), bare.scope);
    // Parameters of a later scheme aren't the Bearer challenge's.
    const later = (try parseChallenge(a, "Bearer scope=\"a\", DPoP scope=\"b\"")).?;
    try testing.expectEqualStrings("a", later.scope.?);
}

fn repeated(a: Allocator, text: []const u8, n: usize) ![]u8 {
    const out = try a.alloc(u8, text.len * n);
    for (0..n) |k| @memcpy(out[k * text.len ..][0..text.len], text);
    return out;
}

test "a challenge keeps the error and description a server names, cut at their bounds" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const named = (try parseChallenge(a, "Bearer error=\"invalid_token\", error_description=\"No authorization provided\", resource_metadata=\"https://x.example/prm\"")).?;
    try testing.expectEqualStrings("invalid_token", named.error_code.?);
    try testing.expectEqualStrings("No authorization provided", named.description.?);
    try testing.expect(!named.insufficient_scope);
    // A step-up still names its error, and is one.
    const step = (try parseChallenge(a, "Bearer error=\"insufficient_scope\", scope=\"a\"")).?;
    try testing.expect(step.insufficient_scope);
    try testing.expectEqualStrings("insufficient_scope", step.error_code.?);
    try testing.expectEqual(@as(?[]const u8, null), step.description);
    // The error alone, the description alone, neither, and another scheme's.
    try testing.expectEqual(@as(?[]const u8, null), (try parseChallenge(a, "Bearer error=\"invalid_token\"")).?.description);
    try testing.expectEqual(@as(?[]const u8, null), (try parseChallenge(a, "Bearer error_description=\"x\"")).?.error_code);
    try testing.expectEqual(@as(?[]const u8, null), (try parseChallenge(a, "Bearer resource_metadata=\"u\"")).?.error_code);
    try testing.expectEqual(@as(?[]const u8, null), (try parseChallenge(a, "Basic realm=\"x\", Bearer scope=\"a\", DPoP error=\"nope\"")).?.error_code);
    // The Bearer challenge's, after another scheme's, with escapes unwrapped.
    const later = (try parseChallenge(a, "Basic realm=\"x\", Bearer error=\"invalid_token\", error_description=\"a \\\"b\\\" c\"")).?;
    try testing.expectEqualStrings("a \"b\" c", later.description.?);
    // Cut at the bounds, never inside a character.
    const long = try a.print("Bearer error=\"{s}\", error_description=\"{s}\"", .{ try repeated(a, "e", 200), try repeated(a, "d", 1000) });
    const cutoff = (try parseChallenge(a, long)).?;
    try testing.expectEqual(@as(usize, max_error_bytes), cutoff.error_code.?.len);
    try testing.expectEqual(@as(usize, max_description_bytes), cutoff.description.?.len);
    const wide = try a.print("Bearer error_description=\"{s}\"", .{try repeated(a, "é", 200)});
    const wide_cut = (try parseChallenge(a, wide)).?.description.?;
    try testing.expectEqual(@as(usize, max_description_bytes), wide_cut.len);
    try testing.expect(std.unicode.utf8ValidateSlice(wide_cut));
    const odd = try a.print("Bearer error_description=\"x{s}\"", .{try repeated(a, "é", 200)});
    try testing.expect(std.unicode.utf8ValidateSlice((try parseChallenge(a, odd)).?.description.?));
}

test "an error written with escapes is read as the word it spells" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // A quoted-pair escape in the name: the same word, so the same step-up (a fuzzer found this, after
    // a first challenge that was not one).
    const spelled = (try parseChallenge(a, "Bearer error=\"insuffic\\ient_scope\", scope=\"a\"")).?;
    try testing.expect(spelled.insufficient_scope);
    try testing.expectEqualStrings("insufficient_scope", spelled.error_code.?);
    const after_broken = (try parseChallenge(a, "\"alm=\"a\", Bearer error=\"insuffic\\ient_scope\",Q=")).?;
    try testing.expect(after_broken.insufficient_scope);
    // An escaped quote stays part of the value: it is kept as written, no step-up, and the words fx
    // shows leave a code like it out (`login_words.isLogSafeCode`).
    const quoted = (try parseChallenge(a, "Bearer error=\"inv\\\"alid\"")).?;
    try testing.expect(!quoted.insufficient_scope);
    try testing.expectEqualStrings("inv\"alid", quoted.error_code.?);
    // An escaped backslash is a backslash in the value, and outside quotes a backslash is part of it:
    // neither spells the name.
    const escaped = (try parseChallenge(a, "Bearer error=\"insuffic\\\\ient_scope\"")).?;
    try testing.expect(!escaped.insufficient_scope);
    try testing.expectEqualStrings("insuffic\\ient_scope", escaped.error_code.?);
    const unquoted = (try parseChallenge(a, "Bearer error=insuffic\\ient_scope")).?;
    try testing.expect(!unquoted.insufficient_scope);
    try testing.expectEqualStrings("insuffic\\ient_scope", unquoted.error_code.?);
}

test "canonical URIs and the resource check" {
    try testing.expect(resourceAllowed("https://x.com/mcp", "https://X.com/mcp"));
    try testing.expect(resourceAllowed("https://x.com/mcp", "https://x.com"));
    try testing.expect(resourceAllowed("https://x.com:443/a/mcp", "https://x.com/a/"));
    try testing.expect(!resourceAllowed("https://x.com/mcp", "https://x.com/mc"));
    try testing.expect(!resourceAllowed("https://x.com/mcp", "https://evil.example.com/mcp"));
    try testing.expect(!resourceAllowed("https://x.com/mcp", "http://x.com/mcp"));
    try testing.expect(!resourceAllowed("https://x.com/mcp", "https://x.com:8443/mcp"));
}

test "metadata URLs in the spec's order" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const prm = try resourceMetadataUrls(a, "https://x.com/public/mcp", "/custom/meta.json");
    try testing.expectEqual(@as(usize, 3), prm.len);
    try testing.expectEqualStrings("https://x.com/custom/meta.json", prm[0]);
    try testing.expectEqualStrings("https://x.com/.well-known/oauth-protected-resource/public/mcp", prm[1]);
    try testing.expectEqualStrings("https://x.com/.well-known/oauth-protected-resource", prm[2]);
    // Another origin's metadata URL is ignored; a server at the root has one candidate.
    const root = try resourceMetadataUrls(a, "https://x.com/", "https://evil.example.com/meta");
    try testing.expectEqual(@as(usize, 1), root.len);
    const pathed = try serverMetadataUrls(a, "https://auth.example.com/tenant1");
    try testing.expectEqualStrings("https://auth.example.com/.well-known/oauth-authorization-server/tenant1", pathed[0]);
    try testing.expectEqualStrings("https://auth.example.com/.well-known/openid-configuration/tenant1", pathed[1]);
    try testing.expectEqualStrings("https://auth.example.com/tenant1/.well-known/openid-configuration", pathed[2]);
    const plain = try serverMetadataUrls(a, "https://auth.example.com");
    try testing.expectEqual(@as(usize, 2), plain.len);
    try testing.expectEqualStrings("https://auth.example.com/.well-known/openid-configuration", plain[1]);
}

test "which URLs may be used or fetched" {
    try testing.expect(secureOrLoopback("https://auth.example.com/token"));
    try testing.expect(secureOrLoopback("http://127.0.0.1:9000/token"));
    try testing.expect(secureOrLoopback("http://localhost/token"));
    try testing.expect(secureOrLoopback("http://[::1]:80/token"));
    try testing.expect(!secureOrLoopback("http://auth.example.com/token"));
    try testing.expect(!secureOrLoopback("ftp://auth.example.com/token"));
    try testing.expect(fetchable("https://auth.example.com/.well-known/x", "https://mcp.example.com/mcp"));
    for ([_][]const u8{ "https://10.0.0.1/x", "https://192.168.1.1/x", "https://169.254.169.254/x", "https://metadata.google.internal/x", "https://[fd00::1]/x", "https://[fe80::1]/x", "https://[::ffff:10.0.0.1]/x", "http://localhost/x" }) |url| {
        try testing.expect(!fetchable(url, "https://mcp.example.com/mcp"));
    }
    try testing.expect(fetchable("http://localhost:9000/x", "http://127.0.0.1:8000/mcp"));
    try testing.expect(!fetchable("https://10.0.0.1/x", "http://127.0.0.1:8000/mcp"));
    try testing.expectEqual(@as(?Refusal, null), refusal("https://auth.example.com/x", "https://mcp.example.com/mcp"));
    try testing.expectEqual(@as(?Refusal, .insecure), refusal("http://auth.example.com/x", "https://mcp.example.com/mcp"));
    try testing.expectEqual(@as(?Refusal, .internal), refusal("https://10.0.0.1/x", "https://mcp.example.com/mcp"));
}

test "a metadata redirect is followed on the same origin only, so many times, and nowhere else" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const server = "https://mcp.example.com/plugin/mcp";
    const from = "https://mcp.example.com/.well-known/oauth-authorization-server/plugin/mcp";
    // Its own address as written, a path on the origin, and a sibling.
    const cases = [_]struct { []const u8, []const u8 }{
        .{ "https://mcp.example.com/as/metadata", "https://mcp.example.com/as/metadata" },
        .{ "/as/metadata", "https://mcp.example.com/as/metadata" },
        .{ "metadata", "https://mcp.example.com/.well-known/oauth-authorization-server/plugin/metadata" },
    };
    for (cases) |case| {
        const moved = try redirect(a, from, case[0], 0, server);
        try testing.expectEqualStrings(case[1], switch (moved) {
            .to => |to| to,
            .refused => return error.TestUnexpectedRefusal,
        });
    }
    // Another origin, plain HTTP, an internal address, a broken value, and
    // the hop past the limit are refused, each with its reason.
    const refusals = [_]struct { []const u8, u8, RedirectRefusal }{
        .{ "https://auth.example.com/metadata", 0, .another_origin },
        .{ "//auth.example.com/metadata", 0, .another_origin },
        .{ "http://mcp.example.com/metadata", 0, .insecure },
        .{ "https://10.0.0.1/metadata", 0, .internal },
        .{ "?x=1", 0, .malformed },
        .{ "", 0, .malformed },
        .{ "ftp://mcp.example.com/metadata", 0, .malformed },
        .{ "/as/metadata", max_redirects, .too_many },
    };
    for (refusals) |case| {
        const moved = try redirect(a, from, case[0], case[1], server);
        try testing.expectEqual(case[2], switch (moved) {
            .refused => |why| why,
            .to => return error.TestUnexpectedRedirect,
        });
    }
    const deepest = try redirect(a, from, "/as/metadata", max_redirects - 1, server);
    try testing.expectEqualStrings("https://mcp.example.com/as/metadata", switch (deepest) {
        .to => |to| to,
        .refused => return error.TestUnexpectedRefusal,
    });
}

test "reads and checks both metadata documents" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const prm = try parseResourceMetadata(a, "{\"resource\":\"https:\\/\\/x.com\\/mcp\",\"authorization_servers\":[\"https://auth.x.com\",\"https://other\"],\"scopes_supported\":[\"a\",\"b\"]}", "https://x.com/mcp");
    try testing.expectEqualStrings("https://auth.x.com", prm.issuer);
    try testing.expectEqualStrings("[\"a\",\"b\"]", prm.scopes.?);
    try testing.expectError(error.ResourceMismatch, parseResourceMetadata(a, "{\"resource\":\"https://evil.example.com/mcp\",\"authorization_servers\":[\"https://a\"]}", "https://x.com/mcp"));
    try testing.expectError(error.NoAuthorizationServer, parseResourceMetadata(a, "{\"resource\":\"https://x.com/mcp\",\"authorization_servers\":[]}", "https://x.com/mcp"));
    try testing.expectError(error.Malformed, parseResourceMetadata(a, "{\"authorization_servers\":[\"https://a\"]}", "https://x.com/mcp"));

    const ok = "{\"issuer\":\"https://auth.x.com\",\"authorization_endpoint\":\"https://auth.x.com/authorize\",\"token_endpoint\":\"https://auth.x.com/token\",\"code_challenge_methods_supported\":[\"plain\",\"S256\"],\"authorization_response_iss_parameter_supported\":true,\"registration_endpoint\":\"https://auth.x.com/register\"}";
    const m = try parseServerMetadata(a, ok, "https://auth.x.com", "https://mcp.x.com/mcp");
    try testing.expect(m.iss_supported and !m.cimd_supported);
    try testing.expectEqualStrings("https://auth.x.com/register", m.registration_endpoint.?);
    // The issuer is compared as a string: a trailing slash is another issuer.
    try testing.expectError(error.IssuerMismatch, parseServerMetadata(a, ok, "https://auth.x.com/", "https://mcp.x.com/mcp"));
    try testing.expectError(error.NoPkce, parseServerMetadata(a, "{\"issuer\":\"https://a\",\"authorization_endpoint\":\"https://a/x\",\"token_endpoint\":\"https://a/t\"}", "https://a", "https://mcp.x.com/mcp"));
    try testing.expectError(error.NoPkce, parseServerMetadata(a, "{\"issuer\":\"https://a\",\"authorization_endpoint\":\"https://a/x\",\"token_endpoint\":\"https://a/t\",\"code_challenge_methods_supported\":[\"plain\"]}", "https://a", "https://mcp.x.com/mcp"));
    // S256 written with escapes is listed; a broken escape is a document that is not valid; a spelling of another method lists nothing.
    const pkce = [_]struct { []const u8, ?anyerror }{
        .{ "[\"S\\u0032\\u0035\\u0036\"]", null },
        .{ "[\"plain\",\"\\u0053256\"]", null },
        .{ "[\"S\\u0032\\u0035\"]", error.NoPkce },
        .{ "[\"pl\\u0061in\"]", error.NoPkce },
        .{ "[\"S\\u00zz56\"]", error.Malformed },
        .{ "[\"S\\ud800256\"]", error.Malformed },
    };
    for (pkce) |case| {
        const doc = try a.print("{{\"issuer\":\"https://a\",\"authorization_endpoint\":\"https://a/x\",\"token_endpoint\":\"https://a/t\",\"code_challenge_methods_supported\":{s}}}", .{case[0]});
        if (case[1]) |want| {
            try testing.expectError(want, parseServerMetadata(a, doc, "https://a", "https://mcp.x.com/mcp"));
        } else {
            _ = try parseServerMetadata(a, doc, "https://a", "https://mcp.x.com/mcp");
        }
    }
    try testing.expectError(error.InsecureEndpoint, parseServerMetadata(a, "{\"issuer\":\"https://a\",\"authorization_endpoint\":\"http://a/x\",\"token_endpoint\":\"https://a/t\",\"code_challenge_methods_supported\":[\"S256\"]}", "https://a", "https://mcp.x.com/mcp"));
}

test "a URL with a space or control character is no URL, so discovery never fetches or uses one a server's metadata names" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const remote = "https://mcp.x.com/mcp";
    var bytes: [0x22]u8 = undefined;
    for (bytes[0..0x21], 0..) |*byte, b| byte.* = @intCast(b);
    bytes[0x21] = 0x7f;
    for (bytes) |byte| {
        const url = try a.print("https://auth.x.com/token{c}X-Injected:1", .{byte});
        try testing.expect(parseUrl(url) == null);
        try testing.expectEqual(@as(?Refusal, .insecure), refusal(url, remote));
        try testing.expect(!secureOrLoopback(url));
    }
    try testing.expect(parseUrl("https://auth.x.com/token~X-Injected:1") != null);
    // A token endpoint, an issuer and a challenge's metadata URL, each with a CR LF from the server and no space.
    const doc = "{\"issuer\":\"https://auth.x.com\",\"authorization_endpoint\":\"https://auth.x.com/a\",\"token_endpoint\":\"https://auth.x.com/t\\r\\nX-Injected:1\",\"code_challenge_methods_supported\":[\"S256\"]}";
    try testing.expectError(error.InsecureEndpoint, parseServerMetadata(a, doc, "https://auth.x.com", remote));
    try testing.expectError(error.Malformed, parseResourceMetadata(a, "{\"resource\":\"https://mcp.x.com/mcp\",\"authorization_servers\":[\"https://auth.x.com/\\r\\nX-Injected:1\"]}", remote));
    const urls = try resourceMetadataUrls(a, remote, "https://mcp.x.com/prm\r\nX-Injected:1");
    try testing.expectEqual(@as(usize, 2), urls.len);
    for (urls) |u| try testing.expect(std.mem.findScalar(u8, u, '\n') == null);
    try testing.expectError(error.InvalidUrl, serverMetadataUrls(a, "https://auth.x.com/\r\nX-Injected:1"));
}

test "the endpoints fx contacts follow the fetch rule; the browser's needs only HTTPS" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const remote = "https://mcp.x.com/mcp";
    const doc = "{{\"issuer\":\"https://auth.x.com\",\"authorization_endpoint\":\"{s}\",\"token_endpoint\":\"{s}\",\"code_challenge_methods_supported\":[\"S256\"]{s}}}";
    const internal = [_][]const u8{ "https://10.0.0.5/t", "https://127.0.0.1/t", "http://localhost:9/t", "https://0.0.0.0:1/t", "https://169.254.169.254/t", "https://metadata.google.internal/t", "https://[::1]/t", "https://[fd00::1]/t" };
    for (internal) |url| {
        // As the token endpoint, the registration endpoint, or the revocation endpoint.
        try testing.expectError(error.InternalEndpoint, parseServerMetadata(a, try a.print(doc, .{ "https://auth.x.com/a", url, "" }), "https://auth.x.com", remote));
        const registration = try a.print(",\"registration_endpoint\":\"{s}\"", .{url});
        try testing.expectError(error.InternalEndpoint, parseServerMetadata(a, try a.print(doc, .{ "https://auth.x.com/a", "https://auth.x.com/t", registration }), "https://auth.x.com", remote));
        const revocation = try a.print(",\"revocation_endpoint\":\"{s}\"", .{url});
        try testing.expectError(error.InternalEndpoint, parseServerMetadata(a, try a.print(doc, .{ "https://auth.x.com/a", "https://auth.x.com/t", revocation }), "https://auth.x.com", remote));
    }
    // Plain HTTP to another host is insecure, wherever it is.
    try testing.expectError(error.InsecureEndpoint, parseServerMetadata(a, try a.print(doc, .{ "https://auth.x.com/a", "http://auth.x.com/t", "" }), "https://auth.x.com", remote));
    // The browser opens the authorization endpoint; fx never contacts it.
    _ = try parseServerMetadata(a, try a.print(doc, .{ "https://10.0.0.5/a", "https://auth.x.com/t", "" }), "https://auth.x.com", remote);
    // A loopback MCP server may use a loopback authorization server, but no other internal host.
    const loopback = "http://127.0.0.1:8000/mcp";
    _ = try parseServerMetadata(a, try a.print(doc, .{ "http://127.0.0.1:9/a", "http://127.0.0.1:9/t", ",\"registration_endpoint\":\"http://localhost:9/r\"" }), "https://auth.x.com", loopback);
    try testing.expectError(error.InternalEndpoint, parseServerMetadata(a, try a.print(doc, .{ "http://127.0.0.1:9/a", "https://10.0.0.5/t", "" }), "https://auth.x.com", loopback));
}

test "refusal blocks non-canonical and non-public hosts" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const remote = "https://mcp.example.com/mcp";
    const blocked = [_][]const u8{
        "%6cocalhost",    "127.0.0.%31",   "0.0.0.%30",       "127.0.0.1%2e",      "localhost.",
        "foo.localhost.", "127.0.0.1.",    "93.184.216.34.",  "10.0.0.1.",         "metadata.",
        "a.internal.",    "localhost..",   ".",               "127.1",             "127.0.1",
        "10.1",           "0",             "0x",              "foo.0x",            "2130706433",
        "4294967296",     "0x7f000001",    "0X7f000001",      "0x17f000001",       "0x7f.0.0.1",
        "0177.0.0.1",     "0127.0.0.1",    "127.0.0.08",      "127.00.00.01",      "1.2.3.4.5",
        "256.0.0.1",      "192.0.0.1",     "192.0.2.1",       "192.88.99.1",       "198.51.100.1",
        "203.0.113.1",    "a.local",       "foo.LOCAL",       "a.localdomain",     "a.internal",
        "A.INTERNAL",     "metadata.goog", "METADATA.GOOG",   "local",             "localdomain",
        "internal",       "broadcasthost", "ip6-localhost",   "ip6-loopback",      "home.arpa",
        "a.home.arpa",    "[::0001]",      "[::ffff:7f00:1]", "[::ffff:8.8.8.8]",  "[::a00:1]",
        "[2001::1]",      "[2001:db8::1]", "[2002::1]",       "[3ff0::1]",         "[3fff::1]",
        "[ff00::1]",      "[localhost]",   "[127.0.0.1]",     "[8.8.8.8]",         "::1:80",
        "a_b.example",    "-a.example",    "a..example",      "169.254.169.25%34", "[fe80::1%25en0]",
    } ++ [_][]const u8{
        "[0:0:0:0:0:0:0:1]",          "[0:0:0:0:0:0:0:0]",       "[64:ff9b::7f00:1]",
        "localhost.localdomain",      "localhost4.localdomain4", "localhost6.localdomain6",
        "metadata.google.interna%6c", "[64:ff9b:1::5db8:d822]",  "example.com\\127.0.0.1",
        "[0:0:0:0:0:ffff:127.0.0.1]", "localhost4",              "localhost6",
    };
    const allowed = [_][]const u8{
        "auth.example.com",     "example.com.",         "0x.org",             "01.example.com",
        "0auth.example.com",    "2026.example.com",     "foo0xbar.com",       "a.b.1.com",
        "a",                    "as",                   "93.184.216.34",      "[2606:4700:4700::1111]",
        "[64:ff9b::5db8:d822]", "notlocalhost.example", "myinternal.example", "mylocal.example",
    };
    for (blocked) |host| {
        const url = try a.print("https://{s}/t", .{host});
        try testing.expectEqual(@as(?Refusal, .internal), refusal(url, remote));
        try testing.expect(!fetchable(url, remote));
    }
    for (allowed) |host| {
        const url = try a.print("https://{s}/t", .{host});
        try testing.expectEqual(@as(?Refusal, null), refusal(url, remote));
        try testing.expect(fetchable(url, remote));
    }
    const lb_ok = [_][]const u8{
        "http://localhost:9/x",     "http://127.0.0.1:9/x", "http://[::1]:9/x",
        "http://sub.localhost:9/x", "HTTP://LOCALHOST/x",
    };
    const lb_int = [_][]const u8{
        "https://10.0.0.1/x",          "https://0.0.0.0/x",    "https://localhost./x", "https://127.0.0.1./x",
        "https://[0:0:0:0:0:0:0:1]/x", "https://127.1/x",      "https://0127.0.0.1/x", "https://%6cocalhost/x",
        "https://192.0.2.1/x",         "https://a.internal/x",
    };
    const lb_ins = [_][]const u8{
        "http://127.1/x",       "http://0127.0.0.1/x", "http://0x7f000001/x", "http://%61.localhost/x",
        "http://.localhost/x",  "http://localhost./x", "http://127.0.0.1./x", "http://::1:80/x",
        "http://[localhost]/x", "http://[0::1]/x",
    };
    for ([_][]const u8{ "http://127.0.0.1:8000/mcp", "http://[::1]:8000/mcp" }) |srv| {
        for (lb_ok) |u| try testing.expectEqual(@as(?Refusal, null), refusal(u, srv));
        for (lb_int) |u| try testing.expectEqual(@as(?Refusal, .internal), refusal(u, srv));
        for (lb_ins) |u| {
            try testing.expectEqual(@as(?Refusal, .insecure), refusal(u, srv));
            try testing.expect(!secureOrLoopback(u));
        }
    }
    try testing.expectEqual(Refusal.internal, refusal("http://127.0.0.1/t", remote).?);
    try testing.expectEqual(Refusal.insecure, refusal("http://10.0.0.1/t", remote).?);
    try testing.expectEqual(Refusal.internal, refusal("https://127.0.0.1/t", "http://localhost./mcp").?);
    const kinds = [_]struct { []const u8, bool, HostKind }{
        .{ "%6cocalhost", false, .invalid_host },      .{ "::1", false, .invalid_host },
        .{ "fe80::1%25en0", true, .invalid_ipv6 },     .{ "example.com", true, .invalid_ipv6 },
        .{ "0x7f000001", false, .non_canonical_ipv4 }, .{ "93.184.216.34.", false, .non_canonical_ipv4 },
        .{ "192.0.2.1", false, .non_public_ip },       .{ "0:0:0:0:0:0:0:1", true, .non_public_ip },
        .{ "localhost.", false, .blocked_host },       .{ "a.internal", false, .blocked_host },
        .{ "127.0.0.1", false, .loopback },            .{ "::1", true, .loopback },
        .{ "0x.org", false, .public },                 .{ "64:ff9b::8.8.8.8", true, .public },
    };
    for (kinds) |k| try testing.expectEqual(k[2], classifyHost(k[0], k[1]));
    const iss = "https://auth.x.com";
    const meta = "{{\"issuer\":\"{s}\",\"authorization_endpoint\":\"{s}/a\"," ++
        "\"token_endpoint\":\"{s}\"{s},\"code_challenge_methods_supported\":[\"S256\"]}}";
    for ([_][]const u8{ "https://127.1/t", "https://%6cocalhost/t" }) |bad| {
        const reg = try a.print(",\"registration_endpoint\":\"{s}\"", .{bad});
        const rev = try a.print(",\"revocation_endpoint\":\"{s}\"", .{bad});
        for ([_][2][]const u8{ .{ bad, "" }, .{ iss ++ "/t", reg }, .{ iss ++ "/t", rev } }) |p| {
            const d = try a.print(meta, .{ iss, iss, p[0], p[1] });
            try testing.expectError(error.InternalEndpoint, parseServerMetadata(a, d, iss, remote));
        }
    }
}
