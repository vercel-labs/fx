const std = @import("std");
const fmt_rt = @import("../../core/shared/fmt_rt.zig");

const Allocator = std.mem.Allocator;
const IpAddress = std.Io.net.IpAddress;
const testing_allocator = @import("../../core/shared/testing_allocator.zig");
const url_reader = @import("../../core/shared/url_reader.zig");
const url_reader_oracle = @import("../../core/shared/url_reader_oracle.zig");
const text_utils = @import("../../core/shared/text_utils.zig");
const permissions = @import("../../core/permissions/permissions.zig");

pub const Error = error{
    UrlTooLong,
    EmptyUrl,
    UnsupportedScheme,
    MissingHost,
    CredentialedUrl,
    SingleLabelHost,
    MalformedHost,
    MalformedLocation,
    MalformedPercentEncoding,
    PercentEncodedHost,
    UnicodeHost,
    ControlByte,
    RequestTargetWhitespace,
    InvalidPort,
    InvalidIpv4,
    ScopeIdRejected,
    NonPublicAddress,
    PortChanged,
    ProtocolChanged,
    OutOfMemory,
};

pub const max_url_bytes: usize = 2000;

pub const Scheme = enum {
    http,
    https,

    pub fn defaultPort(self: Scheme) u16 {
        return switch (self) {
            .http => 80,
            .https => 443,
        };
    }

    pub fn text(self: Scheme) []const u8 {
        return switch (self) {
            .http => "http",
            .https => "https",
        };
    }
};

pub const ValidatedUrl = struct {
    scheme: Scheme,
    canonical_host: []u8,
    port: u16,
    explicit_port: ?u16,
    path_query: []u8,
    retrieval_url: []u8,
    literal_address: ?IpAddress = null,

    pub fn deinit(self: *ValidatedUrl, alloc: Allocator) void {
        alloc.free(self.canonical_host);
        alloc.free(self.path_query);
        alloc.free(self.retrieval_url);
        self.* = .{
            .scheme = .https,
            .canonical_host = &.{},
            .port = 443,
            .explicit_port = null,
            .path_query = &.{},
            .retrieval_url = &.{},
            .literal_address = null,
        };
    }
};

pub const RedirectKind = enum {
    follow,
    cross_host,
};

pub const RedirectDecision = struct {
    kind: RedirectKind,
    target: ?ValidatedUrl = null,
    cross_host_url: ?[]u8 = null,

    pub fn deinit(self: *RedirectDecision, alloc: Allocator) void {
        if (self.target) |*target| target.deinit(alloc);
        if (self.cross_host_url) |url| alloc.free(url);
        self.* = .{ .kind = .follow, .target = null, .cross_host_url = null };
    }
};

pub fn normalize(alloc: Allocator, raw_url: []const u8) Error!ValidatedUrl {
    if (raw_url.len == 0) return error.EmptyUrl;
    if (raw_url.len > max_url_bytes) return error.UrlTooLong;
    try rejectControlBytes(raw_url);
    try validatePercentEncoding(raw_url);

    // `url_reader` trims the bytes `web_fetch` trims; a URL that still has
    // a space around it is not one fx sends.
    if (raw_url[0] == ' ' or raw_url[raw_url.len - 1] == ' ') return error.RequestTargetWhitespace;
    const url = switch (url_reader.read(raw_url)) {
        .url => |url| url,
        .unreadable => |reason| return readError(reason),
    };
    const input_scheme: Scheme = if (std.ascii.eqlIgnoreCase(url.scheme, "http")) .http else .https;
    if (url.has_user_info) return error.CredentialedUrl;

    const is_ipv6_literal = url.host[0] == '[';
    const raw_host = if (is_ipv6_literal) url.host[1 .. url.host.len - 1] else url.host;
    const raw_port: ?u16 = if (url.port) |digits|
        (if (digits.len == 0) return error.InvalidPort else std.fmt.parseInt(u16, digits, 10) catch return error.InvalidPort)
    else
        null;
    const host_policy = try canonicalizeHost(alloc, raw_host, is_ipv6_literal);
    defer alloc.free(host_policy.host);

    const scheme: Scheme = .https;
    const port = normalizedPort(input_scheme, raw_port);
    const explicit_port = normalizedExplicitPort(scheme, port, raw_port);
    const raw_path_query = stripFragment(raw_url[url.authority_end..]);
    const path_query = try normalizePathQuery(alloc, raw_path_query);
    errdefer alloc.free(path_query);

    const retrieval_url = try formatRetrievalUrl(alloc, scheme, host_policy.host, explicit_port, path_query);
    errdefer alloc.free(retrieval_url);

    return .{
        .scheme = scheme,
        .canonical_host = try alloc.dupe(u8, host_policy.host),
        .port = port,
        .explicit_port = explicit_port,
        .path_query = path_query,
        .retrieval_url = retrieval_url,
        .literal_address = host_policy.literal_address,
    };
}

/// The error that names why `url_reader` cannot read a URL.
fn readError(reason: url_reader.Unreadable) Error {
    return switch (reason) {
        .empty => error.EmptyUrl,
        .control_byte => error.ControlByte,
        .no_http_scheme => error.UnsupportedScheme,
        .empty_host => error.MissingHost,
        .ipv6_zone => error.ScopeIdRejected,
        .percent_in_host => error.PercentEncodedHost,
        .non_ascii_host => error.UnicodeHost,
        .bad_port => error.InvalidPort,
        .space_in_authority,
        .backslash_in_authority,
        .ipv6_not_closed,
        .bad_ipv6_byte,
        .text_after_ipv6,
        .bad_host_byte,
        => error.MalformedHost,
    };
}

pub fn isPublicAddress(address: IpAddress) bool {
    return switch (address) {
        .ip4 => |ip4| isPublicIpv4(ip4.bytes),
        .ip6 => |ip6| isPublicIpv6(ip6.bytes),
    };
}

pub fn redirectTarget(alloc: Allocator, current: ValidatedUrl, location: []const u8) Error!RedirectDecision {
    if (location.len == 0) return error.MalformedLocation;
    try rejectControlBytes(location);

    const absolute = try absoluteRedirectUrl(alloc, current, location);
    defer alloc.free(absolute);

    var target = normalize(alloc, absolute) catch |err| switch (err) {
        error.UnsupportedScheme,
        error.CredentialedUrl,
        error.ScopeIdRejected,
        error.ControlByte,
        error.RequestTargetWhitespace,
        error.UrlTooLong,
        error.NonPublicAddress,
        => |e| return e,
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.MalformedLocation,
    };
    errdefer target.deinit(alloc);

    if (target.scheme != current.scheme) return error.ProtocolChanged;
    if (target.port != current.port) return error.PortChanged;

    if (sameHostOrOptionalWww(current.canonical_host, target.canonical_host)) {
        return .{ .kind = .follow, .target = target };
    }

    const cross_host_url = try alloc.dupe(u8, target.retrieval_url);
    target.deinit(alloc);
    return .{ .kind = .cross_host, .cross_host_url = cross_host_url };
}

fn normalizedPort(input_scheme: Scheme, explicit_port: ?u16) u16 {
    if (explicit_port) |port| {
        if (input_scheme == .http and port == 80) return Scheme.https.defaultPort();
        return port;
    }
    return Scheme.https.defaultPort();
}

fn normalizedExplicitPort(scheme: Scheme, port: u16, raw_explicit: ?u16) ?u16 {
    if (raw_explicit == null) return null;
    if (port == scheme.defaultPort()) return null;
    return port;
}

const CanonicalHost = struct {
    host: []u8,
    literal_address: ?IpAddress = null,
};

fn canonicalizeHost(alloc: Allocator, raw_host: []const u8, is_ipv6_literal: bool) Error!CanonicalHost {
    if (raw_host.len == 0) return error.MissingHost;
    if (std.mem.findScalar(u8, raw_host, '%') != null) return error.PercentEncodedHost;

    for (raw_host) |char| {
        if (char < 0x20 or char == 0x7f) return error.ControlByte;
        if (char >= 0x80) return error.UnicodeHost;
        if (char == ' ' or char == '\\' or char == '/') return error.MalformedHost;
    }

    if (is_ipv6_literal) {
        const ip6 = std.Io.net.Ip6Address.parse(raw_host, 0) catch return error.MalformedHost;
        const address: IpAddress = .{ .ip6 = ip6 };
        if (!isPublicAddress(address)) return error.NonPublicAddress;
        const lower = try lowerAscii(alloc, raw_host);
        return .{ .host = lower, .literal_address = address };
    }

    const without_root = stripOneRootDot(raw_host);
    if (without_root.len == 0) return error.MalformedHost;

    if (parseStrictIpv4(without_root)) |ip4| {
        const address: IpAddress = .{ .ip4 = .{ .bytes = ip4, .port = 0 } };
        if (!isPublicAddress(address)) return error.NonPublicAddress;
        return .{ .host = try lowerAscii(alloc, without_root), .literal_address = address };
    } else |err| switch (err) {
        error.InvalidIpv4 => return error.InvalidIpv4,
        error.NotIpv4 => {},
    }

    if (looksLikeAmbiguousIpv4(without_root)) return error.InvalidIpv4;
    if (isSingleLabel(without_root)) return error.SingleLabelHost;

    try validateHostnameGrammar(without_root);
    const lower = try lowerAscii(alloc, without_root);
    if (isBlockedHostname(lower)) {
        alloc.free(lower);
        return error.NonPublicAddress;
    }
    return .{ .host = lower };
}

fn lowerAscii(alloc: Allocator, value: []const u8) ![]u8 {
    const out = try alloc.alloc(u8, value.len);
    for (value, 0..) |char, index| out[index] = std.ascii.toLower(char);
    return out;
}

fn stripOneRootDot(host: []const u8) []const u8 {
    if (host.len > 1 and host[host.len - 1] == '.') return host[0 .. host.len - 1];
    return host;
}

fn validateHostnameGrammar(host: []const u8) Error!void {
    var label_len: usize = 0;
    var previous: u8 = 0;
    for (host) |char| {
        if (char == '.') {
            if (label_len == 0 or label_len > 63) return error.MalformedHost;
            if (!std.ascii.isAlphanumeric(previous)) return error.MalformedHost;
            label_len = 0;
            previous = char;
            continue;
        }
        if (!std.ascii.isAlphanumeric(char) and char != '-') return error.MalformedHost;
        if (label_len == 0 and char == '-') return error.MalformedHost;
        label_len += 1;
        previous = char;
    }
    if (label_len == 0 or label_len > 63) return error.MalformedHost;
    if (!std.ascii.isAlphanumeric(previous)) return error.MalformedHost;
}

fn isSingleLabel(host: []const u8) bool {
    return std.mem.findScalar(u8, host, '.') == null;
}

fn isBlockedHostname(host: []const u8) bool {
    if (std.mem.eql(u8, host, "localhost")) return true;
    if (std.mem.eql(u8, host, "localhost.localdomain")) return true;
    if (std.mem.eql(u8, host, "metadata.google.internal")) return true;
    if (std.mem.eql(u8, host, "metadata.goog")) return true;
    return endsOnLabelBoundary(host, ".localhost") or
        endsOnLabelBoundary(host, ".local") or
        endsOnLabelBoundary(host, ".localdomain") or
        endsOnLabelBoundary(host, ".internal");
}

fn endsOnLabelBoundary(host: []const u8, suffix: []const u8) bool {
    return host.len > suffix.len and std.mem.endsWith(u8, host, suffix);
}

const Ipv4ParseError = error{ NotIpv4, InvalidIpv4 };

fn parseStrictIpv4(host: []const u8) Ipv4ParseError![4]u8 {
    var out: [4]u8 = undefined;
    var count: usize = 0;
    var it = std.mem.splitScalar(u8, host, '.');
    while (it.next()) |part| {
        if (count == 4) return error.InvalidIpv4;
        if (part.len == 0) return error.NotIpv4;
        if (part.len > 1 and part[0] == '0') return error.InvalidIpv4;
        for (part) |char| {
            if (!std.ascii.isDigit(char)) return error.NotIpv4;
        }
        out[count] = std.fmt.parseInt(u8, part, 10) catch return error.InvalidIpv4;
        count += 1;
    }
    if (count == 4) return out;
    if (count > 1) return error.InvalidIpv4;
    return error.NotIpv4;
}

fn looksLikeAmbiguousIpv4(host: []const u8) bool {
    if (std.mem.find(u8, host, "0x") != null or std.mem.find(u8, host, "0X") != null) return true;

    var labels: usize = 0;
    var numeric_labels: usize = 0;
    var it = std.mem.splitScalar(u8, host, '.');
    while (it.next()) |label| {
        labels += 1;
        if (label.len == 0) return true;
        var numeric = true;
        for (label) |char| {
            if (!std.ascii.isDigit(char)) {
                numeric = false;
                break;
            }
        }
        if (numeric) numeric_labels += 1;
    }
    if (numeric_labels == labels and labels > 1) return true;
    if (labels == 4 and numeric_labels > 0) return true;
    return false;
}

fn rejectControlBytes(value: []const u8) Error!void {
    for (value) |char| {
        if (char < 0x20 or char == 0x7f) return error.ControlByte;
    }
}

fn validatePercentEncoding(value: []const u8) Error!void {
    var index: usize = 0;
    while (index < value.len) : (index += 1) {
        if (value[index] != '%') continue;
        if (index + 2 >= value.len) return error.MalformedPercentEncoding;
        if (!std.ascii.isHex(value[index + 1]) or !std.ascii.isHex(value[index + 2])) return error.MalformedPercentEncoding;
        index += 2;
    }
}

fn stripFragment(path_query_fragment: []const u8) []const u8 {
    const end = std.mem.findScalar(u8, path_query_fragment, '#') orelse path_query_fragment.len;
    return path_query_fragment[0..end];
}

fn normalizePathQuery(alloc: Allocator, path_query: []const u8) ![]u8 {
    for (path_query) |char| {
        if (std.ascii.isWhitespace(char)) return error.RequestTargetWhitespace;
    }
    if (path_query.len == 0) return alloc.dupe(u8, "/");
    if (path_query[0] == '?') return fmt_rt.allocPrint(alloc, "/{s}", .{path_query});
    return alloc.dupe(u8, path_query);
}

fn formatRetrievalUrl(alloc: Allocator, scheme: Scheme, host: []const u8, explicit_port: ?u16, path_query: []const u8) ![]u8 {
    const host_text = try hostForUrl(alloc, host);
    defer alloc.free(host_text);
    if (explicit_port) |port| {
        return fmt_rt.allocPrint(alloc, "{s}://{s}:{d}{s}", .{ scheme.text(), host_text, port, path_query });
    }
    return fmt_rt.allocPrint(alloc, "{s}://{s}{s}", .{ scheme.text(), host_text, path_query });
}

fn hostForUrl(alloc: Allocator, canonical_host: []const u8) ![]u8 {
    if (std.mem.findScalar(u8, canonical_host, ':') == null) return alloc.dupe(u8, canonical_host);
    return fmt_rt.allocPrint(alloc, "[{s}]", .{canonical_host});
}

fn absoluteRedirectUrl(alloc: Allocator, current: ValidatedUrl, location: []const u8) Error![]u8 {
    const without_fragment = stripFragment(location);
    if (without_fragment.len == 0) return alloc.dupe(u8, current.retrieval_url);

    if (std.mem.startsWith(u8, without_fragment, "http://") or std.mem.startsWith(u8, without_fragment, "https://")) {
        return alloc.dupe(u8, without_fragment);
    }
    if (std.mem.startsWith(u8, without_fragment, "//")) {
        return fmt_rt.allocPrint(alloc, "{s}:{s}", .{ current.scheme.text(), without_fragment });
    }
    if (hasUnsupportedAbsoluteScheme(without_fragment)) return error.UnsupportedScheme;

    if (without_fragment[0] == '/') {
        return formatRetrievalUrl(alloc, current.scheme, current.canonical_host, current.explicit_port, without_fragment);
    }

    const merged = try mergeRelativePath(alloc, current.path_query, without_fragment);
    defer alloc.free(merged);
    return formatRetrievalUrl(alloc, current.scheme, current.canonical_host, current.explicit_port, merged);
}

fn hasUnsupportedAbsoluteScheme(value: []const u8) bool {
    const colon = std.mem.findScalar(u8, value, ':') orelse return false;
    const slash = std.mem.findScalar(u8, value, '/') orelse value.len;
    const question = std.mem.findScalar(u8, value, '?') orelse value.len;
    return colon < slash and colon < question;
}

fn mergeRelativePath(alloc: Allocator, current_path_query: []const u8, relative: []const u8) ![]u8 {
    const current_path_end = std.mem.findScalar(u8, current_path_query, '?') orelse current_path_query.len;
    const current_path = current_path_query[0..current_path_end];
    const base_end = if (std.mem.findScalarLast(u8, current_path, '/')) |slash| slash + 1 else 0;
    const query_start = std.mem.findScalar(u8, relative, '?') orelse relative.len;
    const relative_path = relative[0..query_start];
    const relative_query = relative[query_start..];

    const joined = try fmt_rt.allocPrint(alloc, "{s}{s}", .{ current_path[0..base_end], relative_path });
    defer alloc.free(joined);

    const normalized_path = try removeDotSegments(alloc, joined);
    defer alloc.free(normalized_path);
    return fmt_rt.allocPrint(alloc, "{s}{s}", .{ normalized_path, relative_query });
}

fn removeDotSegments(alloc: Allocator, path: []const u8) Allocator.Error![]u8 {
    var segments: std.ArrayList([]const u8) = .empty;
    defer segments.deinit(alloc);

    var it = std.mem.splitScalar(u8, path, '/');
    while (it.next()) |segment| {
        if (segment.len == 0 or std.mem.eql(u8, segment, ".")) continue;
        if (std.mem.eql(u8, segment, "..")) {
            if (segments.items.len > 0) _ = segments.pop();
            continue;
        }
        try segments.append(alloc, segment);
    }

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    try out.append(alloc, '/');
    for (segments.items, 0..) |segment, index| {
        if (index > 0) try out.append(alloc, '/');
        try out.appendSlice(alloc, segment);
    }
    if (std.mem.endsWith(u8, path, "/") and segments.items.len > 0) try out.append(alloc, '/');
    return out.toOwnedSlice(alloc);
}

fn sameHostOrOptionalWww(a: []const u8, b: []const u8) bool {
    if (std.mem.eql(u8, a, b)) return true;
    return std.mem.eql(u8, stripOneWww(a), stripOneWww(b));
}

fn stripOneWww(host: []const u8) []const u8 {
    if (std.mem.startsWith(u8, host, "www.") and host.len > "www.".len) return host["www.".len..];
    return host;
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
    if (bytes[0] == 0x3f and (bytes[1] & 0xf0) == 0xf0) return false;
    return true;
}

test "web_fetch rejects non http schemes credentials single label hosts and overlong urls before services" {
    const alloc = std.testing.allocator;

    try std.testing.expectError(error.UnsupportedScheme, normalize(alloc, "ftp://example.com/file"));
    try std.testing.expectError(error.CredentialedUrl, normalize(alloc, "https://token@example.com/private"));
    try std.testing.expectError(error.SingleLabelHost, normalize(alloc, "https://intranet/path"));

    const overlong = try alloc.alloc(u8, 2001);
    defer alloc.free(overlong);
    @memset(overlong, 'a');
    try std.testing.expectError(error.UrlTooLong, normalize(alloc, overlong));
}

test "web_fetch refuses as malformed a host with a byte no host name holds, also in one label, and an empty port before `//`" {
    const alloc = std.testing.allocator;
    for ([_][]const u8{
        "https://a_b.com/x",
        "https://a_b/x",
        "https://a.com}https://user:pw@b.com/y",
        "https://a~b.com/x",
        "https://a;b.com/x",
    }) |url| {
        errdefer std.debug.print("url: {s}\n", .{url});
        try std.testing.expectError(error.MalformedHost, normalize(alloc, url));
    }
    try std.testing.expectError(error.InvalidPort, normalize(alloc, "http://https://user:pw@b.com/y"));
    try std.testing.expectError(error.InvalidPort, normalize(alloc, "https://[2606:4700::1]://user:pw@b.com/y"));
}

test "web_fetch canonicalizes ascii hostname root dot and rejects malformed percent encoded and unicode host bytes" {
    const alloc = std.testing.allocator;

    var normalized = try normalize(alloc, "http://Example.COM./docs?q=1#frag");
    defer normalized.deinit(alloc);

    try std.testing.expectEqual(.https, normalized.scheme);
    try std.testing.expectEqualStrings("example.com", normalized.canonical_host);
    try std.testing.expectEqual(@as(u16, 443), normalized.port);
    try std.testing.expectEqualStrings("/docs?q=1", normalized.path_query);
    try std.testing.expectEqualStrings("https://example.com/docs?q=1", normalized.retrieval_url);

    try std.testing.expectError(error.MalformedPercentEncoding, normalize(alloc, "https://example.com/%zz"));
    try std.testing.expectError(error.PercentEncodedHost, normalize(alloc, "https://exa%6dple.com/"));
    try std.testing.expectError(error.UnicodeHost, normalize(alloc, "https://éxample.com/"));
}

test "web_fetch rejects raw spaces in request targets and redirects" {
    const alloc = std.testing.allocator;

    try std.testing.expectError(error.RequestTargetWhitespace, normalize(alloc, "https://example.com/a b"));
    try std.testing.expectError(error.RequestTargetWhitespace, normalize(alloc, "https://example.com/search?q=a b"));

    var current = try normalize(alloc, "https://example.com/docs");
    defer current.deinit(alloc);
    try std.testing.expectError(error.RequestTargetWhitespace, redirectTarget(alloc, current, "/a b"));
}

test "web_fetch fixtures every blocked ipv4 range ipv6 envelope exclusion and embedded ipv4 range" {
    const blocked_ipv4 = [_][]const u8{
        "0.1.2.3",
        "10.0.0.1",
        "100.64.0.1",
        "127.0.0.1",
        "169.254.169.254",
        "172.16.0.1",
        "192.0.0.1",
        "192.0.2.1",
        "192.88.99.1",
        "192.168.0.1",
        "198.18.0.1",
        "198.51.100.1",
        "203.0.113.1",
        "224.0.0.1",
        "240.0.0.1",
    };
    for (blocked_ipv4) |text| {
        const addr = try std.Io.net.IpAddress.parse(text, 443);
        try std.testing.expect(!isPublicAddress(addr));
    }

    const public_ipv4 = try std.Io.net.IpAddress.parse("93.184.216.34", 443);
    try std.testing.expect(isPublicAddress(public_ipv4));

    const blocked_ipv6 = [_][]const u8{
        "::1",
        "fc00::1",
        "fe80::1",
        "ff00::1",
        "2001::1",
        "2001:db8::1",
        "2002::1",
        "3fff::1",
        "::ffff:127.0.0.1",
        "::ffff:192.168.0.1",
    };
    for (blocked_ipv6) |text| {
        const addr = try std.Io.net.IpAddress.parse(text, 443);
        try std.testing.expect(!isPublicAddress(addr));
    }

    const public_ipv6 = try std.Io.net.IpAddress.parse("2606:4700:4700::1111", 443);
    try std.testing.expect(isPublicAddress(public_ipv6));
}

test "web_fetch rejects public and private ipv4 mapped ipv6 literals" {
    const alloc = std.testing.allocator;
    const mapped = [_][]const u8{
        "93.184.216.34",
        "127.0.0.1",
        "192.168.0.1",
    };

    for (mapped) |embedded| {
        const literal = try alloc.print("::ffff:{s}", .{embedded});
        defer alloc.free(literal);
        const address = try std.Io.net.IpAddress.parse(literal, 443);
        try std.testing.expect(!isPublicAddress(address));

        const url = try alloc.print("https://[{s}]/", .{literal});
        defer alloc.free(url);
        try std.testing.expectError(error.NonPublicAddress, normalize(alloc, url));
    }
}

test "web_fetch nat64 well-known prefix addresses are judged by their embedded ipv4 address" {
    const admitted = [_][]const u8{
        "64:ff9b::40ef:7b41", // 64.239.123.65
        "64:ff9b::40ef:6d41", // 64.239.109.65
        "64:ff9b::5db8:d822", // 93.184.216.34
    };
    for (admitted) |text| {
        const address = try std.Io.net.IpAddress.parse(text, 443);
        try std.testing.expect(isPublicAddress(address));
    }

    const rejected = [_][]const u8{
        "64:ff9b::", // 0.0.0.0
        "64:ff9b::7f00:1", // 127.0.0.1
        "64:ff9b::a00:1", // 10.0.0.1
        "64:ff9b::6440:1", // 100.64.0.1
        "64:ff9b::a9fe:a9fe", // 169.254.169.254
        "64:ff9b::ac10:1", // 172.16.0.1
        "64:ff9b::c0a8:1", // 192.168.0.1
        "64:ff9b::ffff:ffff", // 255.255.255.255
        // Outside 64:ff9b::/96 the network chooses the translation.
        "64:ff9b:1::5db8:d822", // RFC 8215 local-use prefix
        "64:ff9b::1:5db8:d822",
        // IPv4-compatible addresses are deprecated and never public.
        "::a00:1",
        "::a9fe:a9fe",
        "::5db8:d822",
    };
    for (rejected) |text| {
        const address = try std.Io.net.IpAddress.parse(text, 443);
        try std.testing.expect(!isPublicAddress(address));
    }
}

test "web_fetch nat64 literals of public addresses are admitted and private ones refused" {
    const alloc = std.testing.allocator;

    var public = try normalize(alloc, "https://[64:ff9b::40ef:7b41]/");
    defer public.deinit(alloc);
    try std.testing.expect(public.literal_address != null);
    try std.testing.expectEqualStrings("64:ff9b::40ef:7b41", public.canonical_host);

    try std.testing.expectError(error.NonPublicAddress, normalize(alloc, "https://[64:ff9b::7f00:1]/"));
    try std.testing.expectError(error.NonPublicAddress, normalize(alloc, "https://[0064:FF9B:0000:0000:0000:0000:7F00:0001]/"));
    try std.testing.expectError(error.NonPublicAddress, normalize(alloc, "https://[64:ff9b:1::5db8:d822]/"));

    // A dotted IPv4 tail is refused too, whether or not std parses it.
    if (normalize(alloc, "https://[64:ff9b::127.0.0.1]/")) |admitted| {
        var url = admitted;
        url.deinit(alloc);
        return error.TestUnexpectedResult;
    } else |_| {}
}

test "web_fetch relative redirect resolves before admission and malformed location fails closed" {
    const alloc = std.testing.allocator;

    var current = try normalize(alloc, "https://example.com/a/b/page");
    defer current.deinit(alloc);

    var redirected = try redirectTarget(alloc, current, "../next?q=1");
    defer redirected.deinit(alloc);
    try std.testing.expectEqual(.follow, redirected.kind);
    try std.testing.expectEqualStrings("https://example.com/a/next?q=1", redirected.target.?.retrieval_url);

    try std.testing.expectError(error.UnsupportedScheme, redirectTarget(alloc, current, "javascript:alert(1)"));
    try std.testing.expectError(error.MalformedLocation, redirectTarget(alloc, current, "https://exa mple.com/"));
}

test "FXC-2539: redirect normalization returns OutOfMemory at every allocation index" {
    const alloc = testing_allocator.no_resize;

    var current = try normalize(alloc, "https://example.com/a/b/page");
    defer current.deinit(alloc);

    var saw_oom = false;
    var saw_non_oom = false;
    var fail_index: usize = 0;
    while (fail_index < 256) : (fail_index += 1) {
        var failing = std.testing.FailingAllocator.init(alloc, .{ .fail_index = fail_index });
        const result = redirectTarget(failing.allocator(), current, "../next?q=1");
        if (!failing.has_induced_failure) {
            var redirected = try result;
            defer redirected.deinit(alloc);
            try std.testing.expectEqual(.follow, redirected.kind);
            try std.testing.expectEqualStrings("https://example.com/a/next?q=1", redirected.target.?.retrieval_url);
            saw_non_oom = true;
            break;
        }
        try std.testing.expectError(error.OutOfMemory, result);
        saw_oom = true;
    }
    try std.testing.expect(saw_oom);
    try std.testing.expect(saw_non_oom);
}

test "web_fetch redirect normalization rejects credentials scope ids control bytes and port changes" {
    const alloc = std.testing.allocator;

    var current = try normalize(alloc, "https://example.com/docs");
    defer current.deinit(alloc);

    try std.testing.expectError(error.CredentialedUrl, redirectTarget(alloc, current, "https://token@example.com/"));
    try std.testing.expectError(error.ScopeIdRejected, redirectTarget(alloc, current, "https://[2606:4700:4700::1111%25en0]/"));
    try std.testing.expectError(error.ControlByte, redirectTarget(alloc, current, "https://example.com/a\nb"));
    try std.testing.expectError(error.PortChanged, redirectTarget(alloc, current, "https://example.com:8443/docs"));
}

test "web_fetch scheme relative and fragment redirect behavior is deterministic" {
    const alloc = std.testing.allocator;

    var current = try normalize(alloc, "https://example.com/docs/index.html?x=1");
    defer current.deinit(alloc);

    var scheme_relative = try redirectTarget(alloc, current, "//example.com/next#frag");
    defer scheme_relative.deinit(alloc);
    try std.testing.expectEqual(.follow, scheme_relative.kind);
    try std.testing.expectEqualStrings("https://example.com/next", scheme_relative.target.?.retrieval_url);

    var fragment = try redirectTarget(alloc, current, "#section");
    defer fragment.deinit(alloc);
    try std.testing.expectEqual(.follow, fragment.kind);
    try std.testing.expectEqualStrings("https://example.com/docs/index.html?x=1", fragment.target.?.retrieval_url);
}

test "web_fetch cross host redirect returns reinvocation result without following" {
    const alloc = std.testing.allocator;

    var current = try normalize(alloc, "https://example.com/docs");
    defer current.deinit(alloc);

    var cross = try redirectTarget(alloc, current, "https://example.org/docs");
    defer cross.deinit(alloc);
    try std.testing.expectEqual(.cross_host, cross.kind);
    try std.testing.expectEqualStrings("https://example.org/docs", cross.cross_host_url.?);

    var www = try redirectTarget(alloc, current, "https://www.example.com/docs");
    defer www.deinit(alloc);
    try std.testing.expectEqual(.follow, www.kind);
    try std.testing.expectEqualStrings("www.example.com", www.target.?.canonical_host);
}

test "url policy admits only URLs it reads back the same way" {
    try std.testing.fuzz({}, fuzzUrlPolicy, .{
        .corpus = &(.{""} ++ @import("fuzz_corpus").url_policy.*),
    });
}

const fuzz_url_pieces = [_][]const u8{
    "https://",       "http://",       "HTTPS://",        "ftp://", "https:",    "//",          "/",             "?",         "#",
    "@",              ":",             ".",               "[",      "]",         "%",           "%2e",           "%2F",       "%41",
    "..",             "example.com",   "WWW.Example.COM", "www.",   "a",         "b-c",         "xn--bcher-kva", "localhost", "internal",
    "local",          "127.0.0.1",     "8.8.8.8",         "0x7f",   "010",       "1",           "256",           "::1",       "2606:4700::1",
    "::ffff:8.8.8.8", "fe80::1%25en0", ":443",            ":80",    ":8080",     ":0",          ":65536",        "user:pass", "q=1&r=2",
    " ",              "\\",            "\xc3\xa9",        "~",      "64:ff9b::", "64:ff9b:1::", "7f00:1",        "40ef:7b41", "a9fe:a9fe",
};

fn appendFuzzUrl(alloc: Allocator, smith: *std.testing.Smith, out: *std.ArrayList(u8)) !void {
    for (0..smith.valueRangeAtMost(u8, 0, 16)) |_| {
        if (smith.valueRangeAtMost(u8, 0, 7) == 0) {
            try out.append(alloc, smith.value(u8));
        } else {
            try out.appendSlice(alloc, fuzz_url_pieces[smith.index(fuzz_url_pieces.len)]);
        }
    }
}

fn fuzzUrlPolicy(_: void, smith: *std.testing.Smith) !void {
    const alloc = std.testing.allocator;
    var raw: std.ArrayList(u8) = .empty;
    defer raw.deinit(alloc);
    try appendFuzzUrl(alloc, smith, &raw);
    var url = normalize(alloc, raw.items) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return,
    };
    defer url.deinit(alloc);
    try expectFuzzAdmittedUrl(alloc, url);

    var location: std.ArrayList(u8) = .empty;
    defer location.deinit(alloc);
    try appendFuzzUrl(alloc, smith, &location);
    var redirect = redirectTarget(alloc, url, location.items) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return,
    };
    defer redirect.deinit(alloc);
    switch (redirect.kind) {
        .follow => {
            const target = redirect.target orelse return error.TestExpectedRedirectTarget;
            try expectFuzzAdmittedUrl(alloc, target);
            try std.testing.expectEqual(url.port, target.port);
            try std.testing.expect(sameHostOrOptionalWww(url.canonical_host, target.canonical_host));
        },
        .cross_host => {
            const reported = redirect.cross_host_url orelse return error.TestExpectedCrossHostUrl;
            var other = try normalize(alloc, reported);
            defer other.deinit(alloc);
            try std.testing.expectEqualStrings(reported, other.retrieval_url);
        },
    }
}

fn expectFuzzAdmittedUrl(alloc: Allocator, url: ValidatedUrl) !void {
    try std.testing.expectEqual(Scheme.https, url.scheme);
    if (url.literal_address) |address| try std.testing.expect(isPublicAddress(address));

    // An admitted IPv6 literal is global unicast, or a 64:ff9b::/96 NAT64
    // address whose IPv4 address the IPv4 literal path admits as well.
    if (url.literal_address) |address| switch (address) {
        .ip4 => {},
        .ip6 => |ip6| if (std.mem.eql(u8, ip6.bytes[0..12], &.{ 0x00, 0x64, 0xff, 0x9b, 0, 0, 0, 0, 0, 0, 0, 0 })) {
            var buffer: [32]u8 = undefined;
            const embedded = try std.mem.print(&buffer, "https://{d}.{d}.{d}.{d}/", .{ ip6.bytes[12], ip6.bytes[13], ip6.bytes[14], ip6.bytes[15] });
            var ipv4 = try normalize(alloc, embedded);
            ipv4.deinit(alloc);
        } else {
            try std.testing.expect((ip6.bytes[0] & 0xe0) == 0x20);
        },
    };

    // Reading the retrieval URL again gives the same URL.
    var again = try normalize(alloc, url.retrieval_url);
    defer again.deinit(alloc);
    try std.testing.expectEqualStrings(url.canonical_host, again.canonical_host);
    try std.testing.expectEqual(url.port, again.port);
    try std.testing.expectEqual(url.explicit_port, again.explicit_port);
    try std.testing.expectEqualStrings(url.path_query, again.path_query);
    try std.testing.expectEqualStrings(url.retrieval_url, again.retrieval_url);
    try std.testing.expectEqual(url.literal_address == null, again.literal_address == null);

    // The request target starts with a slash and holds nothing that would
    // split a request line.
    try std.testing.expect(url.path_query.len > 0 and url.path_query[0] == '/');
    for (url.path_query) |byte| try std.testing.expect(byte > ' ' and byte != 0x7f and byte != '#');

    // The host is lowercase ASCII with nothing that would end or change an
    // authority. IPv6 literals keep their colons and nothing else.
    for (url.canonical_host) |byte| {
        try std.testing.expect(byte > ' ' and byte < 0x7f and !std.ascii.isUpper(byte));
        try std.testing.expect(std.mem.findScalar(u8, "/?#@[]%\\", byte) == null);
    }

    // std.Uri reads the same host and port from the retrieval URL.
    const uri = try std.Uri.parse(url.retrieval_url);
    try std.testing.expectEqualStrings("https", uri.scheme);
    try std.testing.expect(uri.user == null and uri.password == null);
    try std.testing.expectEqual(url.explicit_port, uri.port);
    var host_buffer: [std.Io.net.HostName.max_len]u8 = undefined;
    const uri_host = try (uri.host orelse return error.TestExpectedUriHost).toRaw(&host_buffer);
    if (std.mem.findScalar(u8, url.canonical_host, ':') != null) {
        try std.testing.expect(uri_host.len == url.canonical_host.len + 2 and uri_host[0] == '[' and uri_host[uri_host.len - 1] == ']');
        try std.testing.expectEqualStrings(url.canonical_host, uri_host[1 .. uri_host.len - 1]);
    } else {
        try std.testing.expectEqualStrings(url.canonical_host, uri_host);
    }
}

/// The longest saved input of the `url_reader` fuzz target is about 64 KiB.
const max_fuzz_reader_bytes = 66 * 1024;
/// The bytes that `fetch_args.zig` trims from a URL before `normalize`.
const fetch_trimmed_bytes = " \t\r\n";

/// When `normalize` accepts `text`, `url_reader` reads it as a URL with the
/// host and the port that fx fetches. Gives whether `normalize` accepted it.
fn expectReaderMatchesFetch(alloc: Allocator, text: []const u8) !bool {
    var fetched = normalize(alloc, std.mem.trim(u8, text, fetch_trimmed_bytes)) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return false,
    };
    defer fetched.deinit(alloc);
    const url = switch (url_reader.read(text)) {
        .url => |url| url,
        .unreadable => {
            std.debug.print("normalize accepts what url_reader cannot read: {s}\n", .{text});
            return error.TestExpectedReadableUrl;
        },
    };

    var host = url.host;
    if (host.len > 0 and host[0] == '[') host = host[1 .. host.len - 1];
    host = stripOneRootDot(host);
    try std.testing.expect(std.ascii.eqlIgnoreCase(fetched.canonical_host, host));

    const written_port: ?u16 = if (url.port) |digits|
        (if (digits.len == 0) null else try std.fmt.parseInt(u16, digits, 10))
    else
        null;
    const is_http = std.ascii.eqlIgnoreCase(url.scheme, "http");
    try std.testing.expectEqual(normalizedPort(if (is_http) .http else .https, written_port), fetched.port);
    return true;
}

fn savedSlice(saved: []const u8) []const u8 {
    return saved[4..][0..std.mem.readInt(u32, saved[0..4], .little)];
}

test "url_reader reads every saved URL that normalize accepts, with the host and port it fetches" {
    var accepted: usize = 0;
    for (@import("fuzz_corpus").url_reader) |saved| {
        if (try expectReaderMatchesFetch(std.testing.allocator, savedSlice(saved))) accepted += 1;
    }
    try std.testing.expect(accepted >= 43);
}

test "url_reader host is the host the web_fetch permission check judges, for every saved URL that normalize accepts" {
    const alloc = std.testing.allocator;
    var accepted: usize = 0;
    for (@import("fuzz_corpus").url_reader) |saved| {
        const text = savedSlice(saved);
        var fetched = normalize(alloc, std.mem.trim(u8, text, fetch_trimmed_bytes)) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => continue,
        };
        defer fetched.deinit(alloc);
        accepted += 1;

        const target = try permissions.webFetchDomainTargetForUrl(alloc, text);
        defer alloc.free(target);
        const host = url_reader.read(text).url.host;
        const lower = try std.ascii.allocLowerString(alloc, stripOneRootDot(host));
        defer alloc.free(lower);
        const expected = try alloc.print("domain:{s}", .{lower});
        defer alloc.free(expected);
        errdefer std.debug.print("permission target of {s}\n", .{text});
        try std.testing.expectEqualStrings(expected, target);
        // The same host the fetch connects to, in brackets for an IPv6 address.
        const fetched_host = if (lower[0] == '[') lower[1 .. lower.len - 1] else lower;
        try std.testing.expectEqualStrings(fetched.canonical_host, fetched_host);
    }
    try std.testing.expect(accepted >= 43);
}

test "every saved input of the url_reader fuzz target starts with the length of the bytes it holds" {
    try @import("fuzz_seed").expectSavedSlicesWithin(@import("fuzz_corpus").url_reader, max_fuzz_reader_bytes);
}

test "url_reader shows no marked secret and only the host fx fetches, on fuzzed URLs" {
    try std.testing.fuzz({}, fuzzUrlReader, .{
        .corpus = &(@import("fuzz_seed").slices(.{
            "",
            "https://user:pw@example.com:8080/p?q=zig&token=x#access_token=y&state=z",
            // A lax reader takes all before the last `@` as user info, so a
            // plain segment before it may hold a password: the `@` rule.
            "https://example.com/u:tok_test_AT1/@b.com/x",
            // A nested URL's `;token=` path parameter runs past the `&`
            // that ends the outer pair, so nothing after the first part that
            // is not plain may show: the stop rule.
            "https://example.com/p?next=https://a.com/x;token=y&tok_test_ST1",
            // A URL nested in a path, raw or percent-encoded: each reader
            // splits its parts on the same `/`, so each part shows by its
            // own rule.
            "https://example.com/r/https://%3Atok_test_NP1/x",
            "https://example.com/r/https%3A%2F%2Fuser:tok_test_NP2%40b.com/x",
            "https://example.com/r/https%3A//a.com/x%3Ftoken=tok_test_NP3/y?q=1",
        }) ++ @import("fuzz_corpus").url_reader.*),
    });
}

/// Put in each secret part of a built URL. It must never show.
const fuzz_marker = "tok_test_";
const fuzz_schemes = [_][]const u8{ "https://", "http://", "HTTPS://", "hTtP://" };
const fuzz_hosts = [_][]const u8{ "example.com", "Example.COM.", "8.8.8.8", "[2606:4700::1]", "[::1]", "host", "a-b.example" };
const fuzz_ports = [_][]const u8{ "", ":", ":443", ":8080", ":80" };
const fuzz_paths = [_][]const u8{ "", "/", "/p", "/a b", "/@writer/post" };
/// The bytes put after a marker: each URL delimiter, its percent form, a
/// control byte and a space.
const fuzz_marker_ends = [_][]const u8{ "", "?", "#", "/", "@", ":", "]", "[", "\\", "%40", "&", " ", "\x01", "\x7f" };
/// After a user name, a `?`, `#` or `/` ends the authority, so that name is
/// the host that every reader, and the fetch, reads (T2), and it shows.
const fuzz_user_name_ends = [_][]const u8{ "", "@", ":", "]", "[", "\\", "%40", " ", "\x01", "\x7f" };
const fuzz_credential_keys = [_][]const u8{ "token", "%74oken", "Api_Key", "x_password", "key", "sig", "a?sig", "X-Amz-Signature", "AUTHORIZATION" };
const fuzz_plain_segments = [_][]const u8{ "q=zig", "flag", "", "=", "page=2", "a=b=c" };
/// The text before a nested URL in a query or fragment segment.
const fuzz_nested_url_keys = [_][]const u8{ "next=", "", "a=b;cb=", "x" };
/// What joins a URL to the marked URL after it: a sub-delim, a byte that no
/// host name holds, a `-` that leaves `a.com-https:` with an empty port, or
/// nothing, as in `http://https://`.
const fuzz_url_joins = [_][]const u8{ ";b=", ",", "}", "{", "\"", "_", "~", "`", "-", "" };
/// The password of a nested URL whose user info holds a `&`. A number reads
/// as a port when the `&` cuts it.
const fuzz_ampersand_passwords = [_][]const u8{ "pw", "1234", "" };
/// What can come between the `&` in a nested URL's password and a second
/// `&` before the marker: nothing, or a `/` or `@` that a strict reader ends
/// the authority or the user info at, but that user info can run past.
const fuzz_user_info_breaks = [_][]const u8{ "", "a/b&", "a@/b&" };
/// The same in a query or fragment, where a `?` is no end of it either. In
/// the path, a `?` starts the query, which shows by its own rule (FXC-3605).
const fuzz_pairs_user_info_breaks = fuzz_user_info_breaks ++ [_][]const u8{ "a?b&", "a@?b&" };
/// The `@` that can end such user info: in the nested URL, or after the `#`
/// that starts the fragment of the URL it is nested in.
const fuzz_user_info_ats = [_][]const u8{ "@other.com/x", "#@other.com/x" };
/// What starts a `;` parameter in a nested URL's path.
const fuzz_parameter_starts = [_][]const u8{ ";", "%3B", "%3b" };

/// Writes the start of a URL with no secret that the marked URL after it
/// joins: a host or none, then one of `fuzz_url_joins`.
fn appendUrlJoin(alloc: Allocator, smith: *std.testing.Smith, out: *std.ArrayList(u8)) !void {
    if (smith.index(4) != 0) try out.appendSlice(alloc, "a.com");
    try out.appendSlice(alloc, fuzz_url_joins[smith.index(fuzz_url_joins.len)]);
}

/// A URL built from parts, with `fuzz_marker` in its user name, its password,
/// a port that is not a number, a path segment of a known token shape, the
/// values of credential keys, a value of a known token shape, the user info
/// of a URL inside the path, a query or a fragment or joined to it
/// (`appendUrlJoin`), the user info after a path's leading `//`, and fragment
/// values, each before a delimiter.
fn appendMarkedUrl(alloc: Allocator, smith: *std.testing.Smith, out: *std.ArrayList(u8)) !void {
    try out.appendSlice(alloc, fuzz_schemes[smith.index(fuzz_schemes.len)]);
    // A URL joined to a second one, with no host of its own to read.
    if (smith.index(8) == 7) {
        try appendUrlJoin(alloc, smith, out);
        return appendMarkedNestedUrl(alloc, smith, out, false);
    }
    switch (smith.index(4)) {
        0 => {},
        1 => try out.print(alloc, "{s}U{s}@", .{ fuzz_marker, fuzz_user_name_ends[smith.index(fuzz_user_name_ends.len)] }),
        2 => try out.print(alloc, "user:{s}P{s}@", .{ fuzz_marker, fuzz_marker_ends[smith.index(fuzz_marker_ends.len)] }),
        else => try out.print(alloc, "{s}U{s}:{s}P{s}@", .{
            fuzz_marker,
            fuzz_user_name_ends[smith.index(fuzz_user_name_ends.len)],
            fuzz_marker,
            fuzz_marker_ends[smith.index(fuzz_marker_ends.len)],
        }),
    }
    try out.appendSlice(alloc, fuzz_hosts[smith.index(fuzz_hosts.len)]);
    if (smith.index(4) == 0) {
        try out.print(alloc, ":{s}N{s}", .{ fuzz_marker, fuzz_marker_ends[smith.index(fuzz_marker_ends.len)] });
    } else {
        try out.appendSlice(alloc, fuzz_ports[smith.index(fuzz_ports.len)]);
    }
    switch (smith.index(6)) {
        // A path segment of a known token shape, such as a webhook's key.
        0 => try out.print(alloc, "/v1/sk-{s}ABCDEFGH{s}", .{ fuzz_marker, fuzz_marker_ends[smith.index(fuzz_marker_ends.len)] }),
        // A URL with user info inside the path, alone or joined to another.
        1 => {
            try out.appendSlice(alloc, "/r/");
            if (smith.index(2) == 0) {
                try out.appendSlice(alloc, fuzz_schemes[smith.index(fuzz_schemes.len)]);
                try appendUrlJoin(alloc, smith, out);
            }
            try appendMarkedNestedUrl(alloc, smith, out, false);
        },
        // User info after a leading `//`, which after an empty port is a
        // URL whose `:` the port took.
        2 => try out.print(alloc, "//{s}U:{s}P{s}@b.com/y", .{ fuzz_marker, fuzz_marker, fuzz_marker_ends[smith.index(fuzz_marker_ends.len)] }),
        else => try out.appendSlice(alloc, fuzz_paths[smith.index(fuzz_paths.len)]),
    }
    if (smith.index(3) != 0) {
        try out.append(alloc, '?');
        try appendMarkedPairs(alloc, smith, out);
    }
    if (smith.index(3) != 0) {
        try out.append(alloc, '#');
        if (smith.index(3) == 0) try out.appendSlice(alloc, "/cb?");
        try appendMarkedPairs(alloc, smith, out);
    }
}

fn appendMarkedPairs(alloc: Allocator, smith: *std.testing.Smith, out: *std.ArrayList(u8)) !void {
    for (0..smith.valueRangeAtMost(u8, 1, 4)) |n| {
        if (n > 0) try out.append(alloc, '&');
        switch (smith.index(4)) {
            0 => try out.appendSlice(alloc, fuzz_plain_segments[smith.index(fuzz_plain_segments.len)]),
            1 => try out.print(alloc, "{s}={s}V{s}", .{
                fuzz_credential_keys[smith.index(fuzz_credential_keys.len)],
                fuzz_marker,
                fuzz_marker_ends[smith.index(fuzz_marker_ends.len)],
            }),
            2 => try out.print(alloc, "v=sk-{s}ABCDEFGH{s}", .{ fuzz_marker, fuzz_marker_ends[smith.index(fuzz_marker_ends.len)] }),
            // A URL with user info as a value, or as the whole segment.
            else => {
                try out.appendSlice(alloc, fuzz_nested_url_keys[smith.index(fuzz_nested_url_keys.len)]);
                if (smith.index(3) == 0) {
                    try out.appendSlice(alloc, fuzz_schemes[smith.index(fuzz_schemes.len)]);
                    try appendUrlJoin(alloc, smith, out);
                }
                try appendMarkedNestedUrl(alloc, smith, out, true);
            },
        }
    }
}

/// A URL with `fuzz_marker` in its user name and its password, after a `&`
/// in its password and a `fuzz_user_info_breaks` before an `@` or a `#@`,
/// or as the value of a `;token=` after its host or in its path, to nest in
/// another URL's path, query or fragment. `in_pairs` tells whether it is in
/// a query or fragment.
fn appendMarkedNestedUrl(alloc: Allocator, smith: *std.testing.Smith, out: *std.ArrayList(u8), in_pairs: bool) !void {
    const scheme = fuzz_schemes[smith.index(fuzz_schemes.len)];
    const breaks: []const []const u8 = if (in_pairs) &fuzz_pairs_user_info_breaks else &fuzz_user_info_breaks;
    switch (smith.index(4)) {
        0 => try out.print(alloc, "{s}{s}U{s}:{s}P{s}@other.com/x", .{
            scheme,
            fuzz_marker,
            fuzz_user_name_ends[smith.index(fuzz_user_name_ends.len)],
            fuzz_marker,
            fuzz_marker_ends[smith.index(fuzz_marker_ends.len)],
        }),
        1 => try out.print(alloc, "{s}user:{s}&{s}{s}P{s}{s}", .{
            scheme,
            fuzz_ampersand_passwords[smith.index(fuzz_ampersand_passwords.len)],
            breaks[smith.index(breaks.len)],
            fuzz_marker,
            fuzz_marker_ends[smith.index(fuzz_marker_ends.len)],
            fuzz_user_info_ats[smith.index(fuzz_user_info_ats.len)],
        }),
        2 => try out.print(alloc, "{s}other.com{s}token={s}V{s}", .{
            scheme,
            fuzz_parameter_starts[smith.index(fuzz_parameter_starts.len)],
            fuzz_marker,
            fuzz_marker_ends[smith.index(fuzz_marker_ends.len)],
        }),
        else => try out.print(alloc, "{s}other.com/x{s}token={s}V{s}", .{
            scheme,
            fuzz_parameter_starts[smith.index(fuzz_parameter_starts.len)],
            fuzz_marker,
            fuzz_marker_ends[smith.index(fuzz_marker_ends.len)],
        }),
    }
}

/// The schemes of the reader-set oracle's text: the ones fx reads, and ones
/// that WHATWG, a server or a decoder reads as a URL where fx may not.
const oracle_schemes = [_][]const u8{ "https://", "http://", "HTTPS://", "hTtP://", "https:", "https:/", "https:\\", "https:\\\\", "https:/\\", "postgres://", "s3://", "https%3A%2F%2F", "https%3a//" };
const oracle_hosts = [_][]const u8{ "example.com", "a.com", "Example.COM.", "8.8.8.8", "[::1]", "a-b.example" };
/// What follows the outer host, so that no marker becomes part of it.
const oracle_host_ends = [_][]const u8{ "/", "?", "#", ":8080/", ":443?", "//", ":/" };
/// What can sit in the outer user info between two markers: a byte that no
/// host holds, so the authority still ends after the host.
const oracle_user_info_breaks = [_][]const u8{ "&", ";", ",", "=", ":", "!", "%40", "%2F", "%3F", "%23" };
/// The delimiters, words, credential keys and token starts between markers.
const oracle_pieces = [_][]const u8{
    "/",             "\\",    "?",             "#",    "@",   "&",          ";",     ",",      "=",    ":",
    "%40",           "%2F",   "%3A",           "%3B",  "%26", "%23",        "%3F",   "%5C",    "%3D",  "+",
    " ",             "user",  "pw",            "1234", "p",   "zig",        "a.com", "token=", "sig=", "key=",
    "access_token=", "next=", "redirect_uri=", "q=",   "x",   "[redacted]", "sk-",
};

/// Text for the reader-set oracle: an http or https URL whose user info and
/// later pieces hold markers (`tok_test_M` and a number), mixed with
/// delimiters, credential keys, nested URLs and escapes. No marker is ever
/// part of the outer host, which every reader reads the same.
fn appendOracleText(alloc: Allocator, smith: *std.testing.Smith, out: *std.ArrayList(u8)) !void {
    var markers: usize = 0;
    try out.appendSlice(alloc, oracle_schemes[smith.index(4)]);
    switch (smith.index(4)) {
        0 => {},
        1 => {
            try appendOracleMarker(alloc, out, &markers);
            try out.append(alloc, '@');
        },
        2 => {
            try out.appendSlice(alloc, "user:");
            try appendOracleMarker(alloc, out, &markers);
            try out.append(alloc, '@');
        },
        else => {
            try out.appendSlice(alloc, "user:");
            try appendOracleMarker(alloc, out, &markers);
            try out.appendSlice(alloc, oracle_user_info_breaks[smith.index(oracle_user_info_breaks.len)]);
            try appendOracleMarker(alloc, out, &markers);
            try out.append(alloc, '@');
        },
    }
    try out.appendSlice(alloc, oracle_hosts[smith.index(oracle_hosts.len)]);
    try out.appendSlice(alloc, oracle_host_ends[smith.index(oracle_host_ends.len)]);
    for (0..smith.valueRangeAtMost(u8, 1, 24)) |_| switch (smith.index(5)) {
        0 => try appendOracleMarker(alloc, out, &markers),
        1 => try out.appendSlice(alloc, oracle_schemes[smith.index(oracle_schemes.len)]),
        else => try out.appendSlice(alloc, oracle_pieces[smith.index(oracle_pieces.len)]),
    };
}

fn appendOracleMarker(alloc: Allocator, out: *std.ArrayList(u8), markers: *usize) !void {
    try out.print(alloc, "{s}M{d}", .{ url_reader_oracle.marker_prefix, markers.* });
    markers.* += 1;
}

test "the url_reader oracle's reader models take the parts that each reader reads as secret" {
    const alloc = std.testing.allocator;
    const Case = struct { model: url_reader_oracle.Model, text: []const u8, secret: []const u8 };
    const cases = [_]Case{
        .{ .model = .rfc3986, .text = "https://u:pw1@h/p?token=v1&q=z", .secret = "u:pw1" },
        .{ .model = .rfc3986, .text = "https://h/p?q=z&token=v1#a", .secret = "v1" },
        .{ .model = .rfc3986, .text = "https://h/p;sig=v2/x", .secret = "v2" },
        .{ .model = .rfc3986, .text = "https://h/p?next=https://u:pw2@b/x", .secret = "u:pw2" },
        .{ .model = .rfc3986, .text = "https://h/p?next=https%3A%2F%2Fu%3Apw3%40b", .secret = "u%3Apw3" },
        .{ .model = .whatwg, .text = "https://h/r/https:\\\\u:pw4@b", .secret = "u:pw4" },
        .{ .model = .whatwg, .text = "https://h/r/https:u:pw5@b", .secret = "u:pw5" },
        .{ .model = .lax, .text = "https://h/p?q=v6#f@b", .secret = "h/p?q=v6#f" },
        .{ .model = .lax, .text = "https://h/r/https://u:pw7?x=v7@b", .secret = "u:pw7?x=v7" },
        .{ .model = .pairs, .text = "https://h/p?a=1;token=v8", .secret = "v8" },
    };
    for (cases) |case| {
        var ranges: url_reader_oracle.Ranges = .empty;
        defer ranges.deinit(alloc);
        try url_reader_oracle.secretRanges(alloc, case.model, case.text, &ranges);
        const start = std.mem.find(u8, case.text, case.secret).?;
        var found = false;
        for (ranges.items) |range| found = found or (range.start == start and range.end == start + case.secret.len);
        errdefer std.debug.print("{t} misses \"{s}\" in {s}\n", .{ case.model, case.secret, case.text });
        try std.testing.expect(found);
    }
    // A plain URL holds no secret for any model.
    for (std.enums.values(url_reader_oracle.Model)) |model| {
        var ranges: url_reader_oracle.Ranges = .empty;
        defer ranges.deinit(alloc);
        try url_reader_oracle.secretRanges(alloc, model, "https://example.com/docs/a?q=zig&page=2#top", &ranges);
        try std.testing.expectEqual(@as(usize, 0), ranges.items.len);
    }
}

fn fuzzUrlReader(_: void, smith: *std.testing.Smith) anyerror!void {
    const alloc = std.testing.allocator;
    const buffer = try alloc.alloc(u8, max_fuzz_reader_bytes);
    defer alloc.free(buffer);
    try expectReaderLaws(alloc, buffer[0..smith.slice(buffer)], null);

    var built: std.ArrayList(u8) = .empty;
    defer built.deinit(alloc);
    try appendMarkedUrl(alloc, smith, &built);
    try expectReaderLaws(alloc, built.items, fuzz_marker);

    var mixed: std.ArrayList(u8) = .empty;
    defer mixed.deinit(alloc);
    try appendOracleText(alloc, smith, &mixed);
    try expectReaderLaws(alloc, mixed.items, null);

    // The same URL in a free-text line, as door 2 (`text_utils.maskSecrets`)
    // reads it. A byte that ends a URL in free text becomes `+`, so the URL
    // is one span.
    var line: std.ArrayList(u8) = .empty;
    defer line.deinit(alloc);
    try line.appendSlice(alloc, free_text_heads[smith.index(free_text_heads.len)]);
    const url_start = line.items.len;
    for (mixed.items) |byte| try line.append(alloc, if (std.mem.findScalar(u8, " \t\r\n\"'<>`", byte) != null) '+' else byte);
    try line.appendSlice(alloc, free_text_tails[smith.index(free_text_tails.len)]);
    try expectFreeTextLaws(alloc, line.items, line.items[url_start..][0..mixed.items.len]);
}

/// What comes before the URL in a free-text line of the fuzz target.
const free_text_heads = [_][]const u8{ "", "see ", "url=", "(", "curl -u x ", "API_KEY=", "\"", "{\"url\":\"" };
/// What comes after it.
const free_text_tails = [_][]const u8{ "", " now", "\"", ")", "\"}" };

/// The laws of door 2 for a free-text `line` that holds `url_text`: no
/// marker in it that a reader model takes as secret shows, masking the
/// masked line again changes nothing, and the crash handler's
/// `maskSecretsInto` writes a prefix of it at every buffer size.
fn expectFreeTextLaws(alloc: Allocator, line: []const u8, url_text: []const u8) !void {
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const masked = try text_utils.maskSecrets(arena, line);
    try url_reader_oracle.expectMarkersHidden(alloc, url_text, masked);
    const again = try text_utils.maskSecrets(arena, masked);
    if (!std.mem.eql(u8, masked, again)) {
        std.debug.print("masking again changes the line:\n  {s}\n  {s}\n  from: {s}\n", .{ masked, again, line });
        return error.TestUnexpectedResult;
    }
    var buffer: [256]u8 = undefined;
    for ([_]usize{ 0, 1, 17, 64, 255 }) |size| {
        const got = text_utils.maskSecretsInto(buffer[0..size], line);
        if (!std.mem.startsWith(u8, masked, got)) {
            std.debug.print("maskSecretsInto({d}) is no prefix of maskSecrets:\n  {s}\n  {s}\n  from: \"{f}\"\n", .{ size, got, masked, std.zig.fmtString(line) });
            return error.TestUnexpectedResult;
        }
    }
    // `/trace` masks a tool's text with `maskToolSecrets`, which shows no
    // marker either. A line that is a JSON document stays one through both,
    // also where a URL in a string shows through door 1 or as `[redacted URL]`.
    const tool_text = try text_utils.maskToolSecrets(arena, line);
    try url_reader_oracle.expectMarkersHidden(alloc, url_text, tool_text);
    if (!try std.json.validate(arena, line)) return;
    for ([_][]const u8{ masked, tool_text }) |out| {
        if (!try std.json.validate(arena, out)) {
            std.debug.print("the masked JSON document is not JSON:\n  {s}\n  from: \"{f}\"\n", .{ out, std.zig.fmtString(line) });
            return error.TestUnexpectedResult;
        }
    }
}

/// F1 to F5 of the FXC-3024 URL reader for one input, and the reader-set
/// oracle (`url_reader_oracle.zig`) for every marker in it.
fn expectReaderLaws(alloc: Allocator, text: []const u8, marker: ?[]const u8) !void {
    var shown: std.Io.Writer.Allocating = .init(alloc);
    defer shown.deinit();
    try url_reader.writeDisplay(&shown.writer, text);
    const output = shown.written();

    // F2: a secret part of a built URL never shows.
    if (marker) |secret| {
        if (std.mem.find(u8, output, secret) != null) {
            std.debug.print("shows the marker: {s}\n  from: {s}\n", .{ output, text });
            return error.TestUnexpectedResult;
        }
    }
    // No marker shows that a reader model takes as secret, and the display
    // names the host that `read` reads.
    try url_reader_oracle.expectMarkersHidden(alloc, text, output);
    try url_reader_oracle.expectShownHost(text, output);
    // F5: no control byte, and each byte more than the input is in a
    // `[redacted]`. A URL that reads can also show as `[redacted URL]`
    // whole: door 1 hides one with an `@` after its authority, or with a
    // known token shape in its host and port.
    for (output) |byte| try std.testing.expect(byte >= 0x20 and byte != 0x7f);
    // No `"` or `\` either, so a URL that door 2 shows inside a JSON string
    // keeps the string whole.
    if (std.mem.findAny(u8, output, "\"\\") != null) {
        std.debug.print("the display holds a quote or a backslash: {s}\n  from: {s}\n", .{ output, text });
        return error.TestUnexpectedResult;
    }
    switch (url_reader.read(text)) {
        .unreadable => try std.testing.expectEqualStrings("[redacted URL]", output),
        .url => try std.testing.expect(std.mem.eql(u8, output, url_reader.unreadable_text) or
            output.len <= text.len + std.mem.count(u8, output, "[redacted]") * "[redacted]".len),
    }
    // F4: showing the output again changes nothing.
    var again: std.Io.Writer.Allocating = .init(alloc);
    defer again.deinit();
    try url_reader.writeDisplay(&again.writer, output);
    try std.testing.expectEqualStrings(output, again.written());
    // F3: a shown host is the host the fetch reads, and a URL the fetch takes reads.
    _ = try expectReaderMatchesFetch(alloc, text);
}
