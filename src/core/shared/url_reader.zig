//! Reads an http or https URL into its parts, and writes it for display
//! with its secrets hidden. A URL that any reader that follows the URL specs
//! (RFC 3986 and WHATWG) could read in another way is `.unreadable`, and its
//! display shows nothing of it. Pure: no I/O, no allocation.
const std = @import("std");
const text_utils = @import("text_utils.zig");

/// The parts of a readable URL. Each is a slice of the text given to `read`.
pub const Url = struct {
    /// `http` or `https`, in the case it was written.
    scheme: []const u8,
    /// The authority holds user info before its last `@`.
    has_user_info: bool,
    /// A name, or an IPv6 address with its brackets.
    host: []const u8,
    /// The digits after the host's `:`, which can be empty. Null with no `:`.
    port: ?[]const u8,
    /// The host and its `:port` as written: the authority after its user info.
    host_and_port: []const u8,
    /// The index in the text given to `read` where the authority ends and
    /// the path, query and fragment start.
    authority_end: usize,
    /// From the end of the authority to the first `?` or `#`.
    path: []const u8,
    /// After the first `?` that follows the authority, up to the first `#`.
    query: ?[]const u8,
    /// After the first `#` that follows the authority.
    fragment: ?[]const u8,
};

/// Why `read` cannot read a text: the one check in it that failed.
pub const Unreadable = enum {
    /// Nothing is left after the trim.
    empty,
    /// A byte below 0x20, or 0x7f.
    control_byte,
    /// It does not start with `http://` or `https://`, in any case.
    no_http_scheme,
    space_in_authority,
    /// WHATWG ends the authority at a `\`, and fx does not.
    backslash_in_authority,
    /// No host after the scheme or the user info, or `[]`.
    empty_host,
    /// A `[` with no `]`.
    ipv6_not_closed,
    /// A `%` in the brackets, which starts an IPv6 zone.
    ipv6_zone,
    /// A byte in the brackets that is not a hex digit, `:` or `.`.
    bad_ipv6_byte,
    /// Text after the `]` that is not a `:` and a port.
    text_after_ipv6,
    /// A `%` in a name host, which percent decoding can change.
    percent_in_host,
    /// A byte in a name host that `isHostNameByte` refuses.
    bad_host_byte,
    /// A byte above 0x7f in a name host, which IDNA can change.
    non_ascii_host,
    /// A port that is not all digits, or is past `max_port`.
    bad_port,
};

pub const Reading = union(enum) {
    url: Url,
    unreadable: Unreadable,
};

/// The bytes that `web_fetch` trims from a URL.
const trimmed_bytes = " \t\r\n";
const redacted_text = "[redacted]";
/// What a text that does not read as a URL shows as.
pub const unreadable_text = "[redacted URL]";
const max_port: u32 = 65535;

/// Reads `text` as an http or https URL, or gives the reason it cannot.
pub fn read(text: []const u8) Reading {
    const lead = text.len - std.mem.trimStart(u8, text, trimmed_bytes).len;
    const url = std.mem.trim(u8, text, trimmed_bytes);
    if (url.len == 0) return .{ .unreadable = .empty };
    for (url) |byte| {
        if (byte < 0x20 or byte == 0x7f) return .{ .unreadable = .control_byte };
    }
    const scheme = schemeOf(url) orelse return .{ .unreadable = .no_http_scheme };
    const authority_start = scheme.len + "://".len;
    const authority_end = std.mem.findAnyPos(u8, url, authority_start, "/?#") orelse url.len;
    const authority = url[authority_start..authority_end];
    if (std.mem.findAny(u8, authority, " \\")) |at| {
        return .{ .unreadable = if (authority[at] == ' ') .space_in_authority else .backslash_in_authority };
    }

    const user_info_end = std.mem.findScalarLast(u8, authority, '@');
    const host_and_port = if (user_info_end) |at| authority[at + 1 ..] else authority;
    const host_end = switch (hostEnd(host_and_port)) {
        .end => |end| end,
        .unreadable => |reason| return .{ .unreadable = reason },
    };
    const host = host_and_port[0..host_end];
    const after_host = host_and_port[host_end..];
    const port: ?[]const u8 = if (after_host.len == 0) null else after_host[1..];
    if (port) |digits| {
        if (!isPort(digits)) return .{ .unreadable = .bad_port };
    }

    const rest = url[authority_end..];
    const query_start = std.mem.findScalar(u8, rest, '?');
    const fragment_start = std.mem.findScalar(u8, rest, '#');
    const path_end = std.mem.findAny(u8, rest, "?#") orelse rest.len;
    const query: ?[]const u8 = if (query_start) |start| query: {
        if (fragment_start) |hash| {
            if (hash < start) break :query null;
        }
        break :query rest[start + 1 .. fragment_start orelse rest.len];
    } else null;

    return .{ .url = .{
        .scheme = scheme,
        .has_user_info = user_info_end != null,
        .host = host,
        .port = port,
        .host_and_port = host_and_port,
        .authority_end = lead + authority_end,
        .path = rest[0..path_end],
        .query = query,
        .fragment = if (fragment_start) |hash| rest[hash + 1 ..] else null,
    } };
}

/// Writes `text` for display: a readable URL with its user info, its
/// credential values, and its path segments that hold a known token, whole or
/// ended by a cut marker, shown as `[redacted]`, and anything else, a URL
/// whose host holds such a token too, as `[redacted URL]`. A URL inside the
/// path, a query or a fragment shows by the same rule (`writeNestedUrl`).
/// Writing its own output again gives the same output.
pub fn writeDisplay(writer: *std.Io.Writer, text: []const u8) std.Io.Writer.Error!void {
    _ = try writeDisplayAt(writer, text, false, 0);
}

/// How many URLs deep, each inside the path, a query or a fragment of the
/// one before, `writeDisplay` shows. A URL nested deeper shows as
/// `[redacted]`.
const max_nested_url_depth = 3;

/// `writeDisplay` of a URL nested `depth` URLs deep; returns whether an open authority reaches its end when `at_after` is true.
fn writeDisplayAt(writer: *std.Io.Writer, text: []const u8, at_after: bool, depth: usize) std.Io.Writer.Error!bool {
    // A host that holds a key hides as a URL that does not read does: no
    // part of it shows, as a nested URL with such a host shows none.
    const url = switch (read(text)) {
        .url => |url| if (text_utils.hostHoldsKey(url.host_and_port)) null else url,
        .unreadable => null,
    } orelse {
        try writer.writeAll(unreadable_text);
        return at_after;
    };
    try writer.writeAll(url.scheme);
    try writer.writeAll("://");
    if (url.has_user_info) try writer.writeAll(redacted_text ++ "@");
    try writer.writeAll(url.host);
    if (url.port) |port| {
        try writer.writeByte(':');
        try writer.writeAll(port);
    }
    // A URL inside the path runs from its scheme to the end of the path and
    // shows as `writeNestedUrl` shows it. When it does not read, that part
    // alone shows as `[redacted]`. In the path of a nested URL, the rest of
    // the path after a credential `;` parameter's `=` also hides. The path of
    // the URL itself shows as written (design 3.3).
    //
    // A path that starts with `//` reads as the authority of a URL with no
    // scheme (RFC 3986 4.2), such as the `//user:pw@b.com/y` that the empty
    // port of `http://https://user:pw@b.com/y`, or the port of
    // `https://a.com:443//user:pw@b.com/y`, leaves. It shows as written, as
    // `//docs?page=2` does, only when it would show as written as a nested
    // URL with no user info: its authority reads as a host and a port with
    // no known token and no URL nested inside it, and no credential parameter
    // in it hides. Otherwise, and when an `@` follows anywhere after the
    // authority, since user info ends at an `@` and can run past a `?` or a
    // `#`, all of it hides, query and fragment too. A part of it that hid alone could take the `/` that ends
    // that authority, which `segmentEnd` reads when the URL shows again.
    const network_path = std.mem.startsWith(u8, url.path, "//");
    const nested_start = nestedUrlStart(url.path);
    const shown_path = url.path[0 .. nested_start orelse url.path.len];
    const hidden_start = if (depth == 0 and !network_path) null else credentialParameterValueStart(shown_path);
    if (network_path) {
        const user_info_after = at_after or std.mem.findScalar(u8, text[url.authority_end..], '@') != null;
        if (user_info_after or hidden_start != null or !networkPathAuthorityShows(url.path, nested_start)) {
            try writer.writeAll("/" ++ redacted_text);
            return at_after;
        }
    }
    var segments = std.mem.splitScalar(u8, shown_path[0 .. hidden_start orelse shown_path.len], '/');
    var first = true;
    while (segments.next()) |segment| {
        if (!first) try writer.writeByte('/');
        first = false;
        try writer.writeAll(shownSegment(segment));
    }
    if (hidden_start != null) try writer.writeAll(redacted_text);
    if (nested_start) |start| {
        const after_path_has_at = at_after or std.mem.findScalar(u8, text[url.authority_end + url.path.len ..], '@') != null;
        const nested = url.path[start..];
        const path_open = if (hidden_start != null) try nestedEndsOpen(nested, after_path_has_at, depth) else try writeNestedUrl(writer, nested, after_path_has_at, depth);
        if (path_open) return at_after;
    }
    const query_open = if (url.query) |query| blk: {
        try writer.writeByte('?');
        const fragment_has_at = at_after or (if (url.fragment) |fragment| std.mem.findScalar(u8, fragment, '@') != null else false);
        break :blk try writePairs(writer, query, fragment_has_at, depth, max_compared_key_bytes);
    } else false;
    if (url.fragment) |fragment| {
        if (query_open and at_after) return true;
        const cut = if (query_open) std.mem.findScalarLast(u8, fragment, '@') orelse return false else 0;
        try writer.writeByte('#');
        if (cut > 0) try writer.writeAll(redacted_text);
        return writePairs(writer, fragment[cut..], at_after, depth, max_compared_key_bytes - if (cut > 0) redacted_text.len else 0);
    }
    return query_open;
}

/// Whether the authority after the `//` that starts `path` reads as a host
/// and a port, as `read` reads one, and holds no known token, so it shows
/// as written as the authority of a nested URL does (`writeNestedUrl`).
/// A URL nested in `path` at `nested_start` must start after that
/// authority: one that starts inside it, as in `//https://user:pw`, shows
/// by its own rule, which can hide part of the authority, and the shown
/// text would then read another way.
fn networkPathAuthorityShows(path: []const u8, nested_start: ?usize) bool {
    const rest = path["//".len..];
    const authority = rest[0 .. std.mem.findScalar(u8, rest, '/') orelse rest.len];
    if (nested_start) |start| {
        if (start < "//".len + authority.len) return false;
    }
    const host_end = switch (hostEnd(authority)) {
        .end => |end| end,
        .unreadable => return false,
    };
    const after_host = authority[host_end..];
    if (after_host.len > 0 and !isPort(after_host[1..])) return false;
    return !text_utils.hostHoldsKey(authority);
}

/// Where the hidden part of a nested URL's path starts: after the `=` of a
/// `;` parameter whose key is a credential key, such as the `token=` of
/// `/x;token=abc`. A `;` written as `%3B` starts a parameter too, as
/// `isCredentialKey` decodes it in a key, but the whole name before it is
/// still a key, so `;access_token%3Bv=abc` hides as `access_token%3Bv`.
/// Each `=` after a `;` in a segment ends a key: the text since that `;` or
/// the previous `=`. Null when it all shows.
fn credentialParameterValueStart(path: []const u8) ?usize {
    var key_start: ?usize = null;
    var name_start: ?usize = null;
    for (path, 0..) |byte, index| switch (byte) {
        '/' => {
            key_start = null;
            name_start = null;
        },
        ';' => {
            key_start = index + 1;
            name_start = null;
        },
        '%' => if (std.ascii.startsWithIgnoreCase(path[index..], "%3b")) {
            if (name_start == null) name_start = key_start;
            key_start = index + "%3b".len;
        },
        '=' => if (key_start) |start| {
            if (isCredentialKey(path[start..index], max_compared_key_bytes)) return index + 1;
            if (name_start) |name| if (isCredentialKey(path[name..index], max_compared_key_bytes)) return index + 1;
            key_start = index + 1;
            name_start = null;
        },
        else => {},
    };
    return null;
}

/// A path segment, the text between two `/`, as every surface shows it:
/// `[redacted]` when it holds a known token shape, such as a GitHub token or
/// an API key in a webhook path, whole or ended by a cut marker
/// (`text_utils.hasSecretTokenCutShort`), and as written otherwise. A secret
/// in a path with no known token shape still shows.
pub fn shownSegment(segment: []const u8) []const u8 {
    return if (text_utils.hasSecretTokenCutShort(segment)) redacted_text else segment;
}

/// `writeDisplay` into memory that the caller owns.
pub fn displayAlloc(alloc: std.mem.Allocator, text: []const u8) std.mem.Allocator.Error![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();
    writeDisplay(&out.writer, text) catch return error.OutOfMemory;
    return out.toOwnedSlice();
}

/// `text_utils.maskSecretsCutShort` over `text`, except that each http or
/// https URL in it that already reads as `writeDisplay` shows it stays as it
/// is: a second mask would cut its tail after a credential key it already
/// hides. A URL whose host holds a key reads as `[redacted URL]`, as it
/// shows. A URL runs as `urlSpanEnd` reads it. Other
/// text keeps its mask. The result lives in `arena`, or is `text` itself.
pub fn maskSecretsKeepingShownUrls(arena: std.mem.Allocator, text: []const u8) std.mem.Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var masked_from: usize = 0;
    var kept_any = false;
    var index: usize = 0;
    while (index < text.len) {
        const start = nextUrlStart(text, index) orelse break;
        const end = urlSpanEnd(text, start);
        const span = text[start..end];
        index = end;
        const shown = try displayAlloc(arena, span);
        // A URL whose host holds a key reads as it shows, since the text
        // rules miss a key that a `.` starts or ends.
        const host_hidden = urlHostHoldsKey(span);
        if (!host_hidden and !std.mem.eql(u8, shown, span)) continue;
        // A URL that is the value of a sensitive assignment, such as
        // `API_KEY=https://...`, is masked with it, as `maskSecrets` masks
        // it. No secret value runs past a line break.
        const line_start = if (std.mem.findLastAny(u8, text[0..start], "\r\n")) |at| at + 1 else 0;
        if (text_utils.secretValueCovers(text[line_start..], start - line_start)) continue;
        try out.appendSlice(arena, try maskForDisplay(arena, text[masked_from..start]));
        try out.appendSlice(arena, if (host_hidden) try shownHidingKeyHosts(arena, span) else span);
        masked_from = end;
        kept_any = true;
    }
    if (!kept_any) return maskForDisplay(arena, text);
    try out.appendSlice(arena, try maskForDisplay(arena, text[masked_from..]));
    return out.items;
}

/// `text` with each http or https URL that holds a host with a key
/// (`urlHostHoldsKey`) shown as `shownHidingKeyHosts` shows it, and the rest
/// as it is. The text rules miss a key that a `.` starts, so a mask of free
/// text runs this first. A URL runs to whitespace, a quote, `<`, `>` or a
/// backtick, and the backslashes before it stay (`urlSpanEnd`). The result
/// lives in `arena`, or is `text` itself.
pub fn hideUrlsWithKeyHosts(arena: std.mem.Allocator, text: []const u8) std.mem.Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var copied: usize = 0;
    var index: usize = 0;
    while (index < text.len) {
        const start = nextUrlStart(text, index) orelse break;
        const end = urlSpanEnd(text, start);
        index = end;
        if (!urlHostHoldsKey(text[start..end])) continue;
        try out.appendSlice(arena, text[copied..start]);
        try out.appendSlice(arena, try shownHidingKeyHosts(arena, text[start..end]));
        copied = end;
    }
    if (copied == 0) return text;
    try out.appendSlice(arena, text[copied..]);
    return out.items;
}

/// `maskForDisplay` in memory that the caller owns and frees with `alloc`,
/// which need not be an arena.
pub fn maskForDisplayOwned(alloc: std.mem.Allocator, text: []const u8) std.mem.Allocator.Error![]u8 {
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    return alloc.dupe(u8, try maskForDisplay(arena_state.allocator(), text));
}

/// `text_utils.maskSecretsCutShort` over `text` after `hideUrlsWithKeyHosts`,
/// for text that a display shows: a URL whose host holds a key shows as
/// `writeDisplay` shows it, and a URL that is an assignment's value hides
/// with it, key host or not. The result lives in `arena`, or is `text`
/// itself.
pub fn maskForDisplay(arena: std.mem.Allocator, text: []const u8) std.mem.Allocator.Error![]const u8 {
    return text_utils.maskSecretsCutShort(arena, try hideUrlsWithKeyHosts(arena, text));
}

/// Whether a host in the URL `span` holds a key (`text_utils.hostHoldsKey`):
/// the authority after each `//` in it, which is its own, that of a URL in
/// its path, query, or fragment, and that of a path that starts with `//`.
/// Each authority runs to the next `/`, `?`, or `#`, after its last `@`, so
/// the text is read as it reads when it does not read as a URL too. Each
/// authority ends at or before the next `//`, so the work stays linear.
fn urlHostHoldsKey(span: []const u8) bool {
    var at: usize = 0;
    while (std.mem.findPos(u8, span, at, "//")) |slashes| {
        const rest = span[slashes + "//".len ..];
        const authority = rest[0 .. std.mem.findAny(u8, rest, "/?#") orelse rest.len];
        const host = if (std.mem.findScalarLast(u8, authority, '@')) |user_end| authority[user_end + 1 ..] else authority;
        if (text_utils.hostHoldsKey(host)) return true;
        at = slashes + "//".len;
    }
    return false;
}

/// The URL `span`, one that holds a host with a key, as `writeDisplay` shows
/// it when that hides every such host, and as `[redacted URL]` otherwise.
fn shownHidingKeyHosts(arena: std.mem.Allocator, span: []const u8) std.mem.Allocator.Error![]const u8 {
    const shown = try displayAlloc(arena, span);
    return if (urlHostHoldsKey(shown)) unreadable_text else shown;
}

/// The bytes that end a URL in free text.
const url_span_ends = " \t\r\n\"'<>`";

/// Where the URL that starts at `start` in free text ends: at the first of
/// `url_span_ends`, before the backslashes right in front of it. Such a
/// backslash escapes the quote that ends the URL, as `\"` in a JSON string,
/// so a URL shown in place of the span keeps it, and the string's value
/// still runs past the URL for a mask that reads it.
fn urlSpanEnd(text: []const u8, start: usize) usize {
    var end = std.mem.findAnyPos(u8, text, start, url_span_ends) orelse text.len;
    while (end > start and text[end - 1] == '\\') end -= 1;
    return end;
}

/// Where the next `http://` or `https://`, in any case, starts at or after `from`.
fn nextUrlStart(text: []const u8, from: usize) ?usize {
    var index = from;
    while (index < text.len) : (index += 1) {
        if (schemeOf(text[index..]) != null) return index;
    }
    return null;
}

/// The scheme of `url` when it starts with `http://` or `https://` in any case.
fn schemeOf(url: []const u8) ?[]const u8 {
    if (std.ascii.startsWithIgnoreCase(url, "https://")) return url[0.."https".len];
    if (std.ascii.startsWithIgnoreCase(url, "http://")) return url[0.."http".len];
    return null;
}

const HostEnd = union(enum) {
    end: usize,
    unreadable: Unreadable,
};

/// The end of the host at the start of `host_and_port`. What follows it is
/// nothing or a `:`. Unreadable when the host is empty or has no single
/// reading.
fn hostEnd(host_and_port: []const u8) HostEnd {
    if (host_and_port.len > 0 and host_and_port[0] == '[') {
        const close = std.mem.findScalar(u8, host_and_port, ']') orelse return .{ .unreadable = .ipv6_not_closed };
        const address = host_and_port[1..close];
        if (address.len == 0) return .{ .unreadable = .empty_host };
        for (address) |byte| {
            if (byte == '%') return .{ .unreadable = .ipv6_zone };
            if (!std.ascii.isHex(byte) and byte != ':' and byte != '.') return .{ .unreadable = .bad_ipv6_byte };
        }
        const end = close + 1;
        if (end < host_and_port.len and host_and_port[end] != ':') return .{ .unreadable = .text_after_ipv6 };
        return .{ .end = end };
    }
    const end = std.mem.findScalar(u8, host_and_port, ':') orelse host_and_port.len;
    if (end == 0) return .{ .unreadable = .empty_host };
    for (host_and_port[0..end]) |byte| {
        if (byte == '%') return .{ .unreadable = .percent_in_host };
        if (byte > 0x7f) return .{ .unreadable = .non_ascii_host };
        if (!isHostNameByte(byte)) return .{ .unreadable = .bad_host_byte };
    }
    return .{ .end = end };
}

/// An ASCII letter, a digit, `-` or `.`: the bytes `url_policy` allows in a
/// host name, so a host it refuses never reads and none of it shows (T1).
/// The specs allow more, such as `_`, `~` and `;`, but read as a host, the
/// `a.com}https` of `https://a.com}https://user:pw@b.com` would leave the
/// second URL's user info in the path, which shows as written.
fn isHostNameByte(byte: u8) bool {
    return std.ascii.isAlphanumeric(byte) or byte == '-' or byte == '.';
}

/// All digits and at most `max_port`. Empty is a port, as the specs allow.
fn isPort(digits: []const u8) bool {
    var value: u32 = 0;
    for (digits) |byte| {
        if (!std.ascii.isDigit(byte)) return false;
        value = value * 10 + (byte - '0');
        if (value > max_port) return false;
    }
    return true;
}

/// Writes `pairs`, a query or a fragment, split on `&` (`segmentEnd`). In each segment,
/// every `=` before a nested URL ends a key: the text since the segment
/// start or the previous `=`. After the first `=` whose key is a credential
/// key, the rest of the segment shows as `[redacted]`. A nested URL, such as
/// `next=https://other.example/cb?token=abc`, shows by its own keys
/// (`writeSegment`). A first key, or a segment with no `=`, that holds a known token shows as
/// one `[redacted]`, and so does a value after the first `=` that holds one. Outside a skipped
/// span, everything else shows as written, so a search URL stays readable, and a secret under
/// another key with no known token shape shows. `at_after` is true when an `@` follows `pairs`
/// in the fragment or an enclosing URL; `first_key_limit` applies only to the first segment's
/// first key (`start == 0`) so a caller-prefixed `[redacted]` counts toward
/// `max_compared_key_bytes`. When a segment ends in an open or unreadable nested authority
/// with an `@` ahead, returns `true` immediately if `at_after` is true (dropping the rest), or
/// skips past the last `@` in `pairs` via `segmentEnd(pairs, end + 1, last_at, false, &scan)`
/// otherwise (omitting skipped segments); returns `false` at the end of `pairs`.
fn writePairs(writer: *std.Io.Writer, pairs: []const u8, at_after: bool, depth: usize, first_key_limit: usize) std.Io.Writer.Error!bool {
    const last_at = std.mem.findScalarLast(u8, pairs, '@') orelse 0;
    var scan: PairsScan = .{};
    var start: usize = 0;
    while (true) {
        var end = segmentEnd(pairs, start, start, at_after, &scan);
        const limit = if (start == 0) first_key_limit else max_compared_key_bytes;
        if (try writeSegment(writer, pairs[start..end], at_after or last_at > end, depth, limit)) {
            if (at_after) return true;
            end = segmentEnd(pairs, end + 1, last_at, false, &scan);
        }
        if (end == pairs.len) return false;
        try writer.writeByte('&');
        start = end + 1;
    }
}

/// Positions `segmentEnd` caches in one query or fragment: kept because it asks
/// from places that only grow, so each byte is scanned once.
const PairsScan = struct {
    /// The first `/`, `?` or `#` at or after the last authority start asked.
    authority_end: ?usize = null,
    /// The first `@` at or after the last `&` asked.
    at_sign: ?usize = null,
};

/// Where the `&` segment of `pairs` that begins at `start` ends, at or after
/// `min_end` (`start <= min_end <= pairs.len`): at a `&` outside the authority
/// of the last nested URL that starts before it. That authority runs to the
/// first `/`, `?` or `#`, or the end of `pairs`. A `&` inside it ends the
/// segment only when no `@` follows it, in `pairs` or after them (`at_after`),
/// and the nested text before it reads: the `&` of `https://user:pw&secret?`,
/// `https://user:1&secret@host` or `https://user:1&secret?@host` does not.
/// Otherwise the segment advances past that authority and the first `@` after
/// the `&`; `writePairs` passes `start = end + 1` and `min_end = last_at` when
/// a nested URL ends open with user info ahead inside `pairs` (`at_after == false`).
fn segmentEnd(pairs: []const u8, start: usize, min_end: usize, at_after: bool, scan: *PairsScan) usize {
    var end = std.mem.findScalarPos(u8, pairs, min_end, '&') orelse return pairs.len;
    var search_start = start;
    while (true) {
        const scheme_end = search_start + (std.mem.findLast(u8, pairs[search_start..end], "://") orelse return end);
        const authority_start = scheme_end + "://".len;
        const authority_end = nextAnyCached(pairs, authority_start, "/?#", &scan.authority_end);
        if (authority_end <= end) return end;
        const at_sign = nextAnyCached(pairs, end, "@", &scan.at_sign);
        const nested_start = start + schemeStart(pairs[start..scheme_end]);
        if (at_sign == pairs.len and !at_after and read(pairs[nested_start..end]) == .url) return end;
        const user_info_end = if (at_sign < pairs.len) @max(authority_end, at_sign) else authority_end;
        end = std.mem.findScalarPos(u8, pairs, user_info_end, '&') orelse return pairs.len;
        search_start = scheme_end + 1;
    }
}

/// The first index at or after `from` in `text` that holds one of `bytes`,
/// or `text.len`. `cache` holds the answer for an earlier `from` no larger
/// than this one, which is still the answer while it is at or after `from`.
fn nextAnyCached(text: []const u8, from: usize, bytes: []const u8, cache: *?usize) usize {
    if (cache.*) |known| {
        if (known >= from) return known;
    }
    const found = std.mem.findAnyPos(u8, text, from, bytes) orelse text.len;
    cache.* = found;
    return found;
}

/// Writes one `&` segment of a query or fragment of a URL nested `depth`
/// URLs deep. A URL in it, of any scheme, runs from the scheme before its
/// first `://` to the segment end, and shows as `writeNestedUrl` shows it:
/// its keys are its own, so only the text before it can hide it whole.
fn writeSegment(writer: *std.Io.Writer, segment: []const u8, at_after: bool, depth: usize, first_key_limit: usize) std.Io.Writer.Error!bool {
    const nested_start = nestedUrlStart(segment);
    const head_len = nested_start orelse segment.len;
    if (redactedValueStart(segment, head_len, first_key_limit)) |value_start| {
        try writer.writeAll(segment[0..value_start]);
        try writer.writeAll(redacted_text);
        return if (nested_start) |start| nestedEndsOpen(segment[start..], at_after, depth) else false;
    }
    try writer.writeAll(segment[0..head_len]);
    return if (nested_start) |start| writeNestedUrl(writer, segment[start..], at_after, depth) else false;
}

/// Writes `nested`, a URL inside the path, a query or a fragment of a URL
/// nested `depth` URLs deep, as `writeDisplay` shows it. One that does not
/// read, one past `max_nested_url_depth`, one whose host holds a known token,
/// or a readable URL with no `/` ending its authority (`path.len == 0`) when
/// `at_after` or a trailing `@` follows shows as `[redacted]`, so a nested
/// `postgres://user:pw@db` never shows. Returns `true` only when hidden or ending in an open
/// or unreadable authority with `at_after` true (omitting trailing trimmed spaces).
fn writeNestedUrl(writer: *std.Io.Writer, nested: []const u8, at_after: bool, depth: usize) std.Io.Writer.Error!bool {
    const hide = depth == max_nested_url_depth or switch (read(nested)) {
        .unreadable => true,
        .url => |url| text_utils.hostHoldsKey(url.host_and_port) or
            (url.path.len == 0 and (at_after or std.mem.findScalar(u8, nested[url.authority_end..], '@') != null)),
    };
    if (hide) {
        try writer.writeAll(redacted_text);
        return at_after;
    }
    // `read` trims spaces at the end, which are part of the text around it.
    const url = std.mem.trimEnd(u8, nested, trimmed_bytes);
    if (try writeDisplayAt(writer, url, at_after, depth + 1)) return true;
    try writer.writeAll(nested[url.len..]);
    return false;
}

/// Whether a hidden nested URL ends inside an open or unreadable authority
/// when `at_after` is true, reusing `writeNestedUrl` without emitting bytes.
fn nestedEndsOpen(nested: []const u8, at_after: bool, depth: usize) std.Io.Writer.Error!bool {
    if (!at_after) return false;
    var discard: std.Io.Writer.Discarding = .init(&.{});
    return writeNestedUrl(&discard.writer, nested, true, depth);
}

/// Where a URL in `text` starts: at the run of letters and digits before
/// its first `://`. A scheme that holds another byte, such as `svn+ssh`,
/// starts after it and does not read, so it still hides.
fn nestedUrlStart(text: []const u8) ?usize {
    return schemeStart(text[0 .. std.mem.find(u8, text, "://") orelse return null]);
}

/// Where the run of letters and digits at the end of `text` starts: the
/// scheme of a URL whose `://` follows `text`.
fn schemeStart(text: []const u8) usize {
    var start = text.len;
    while (start > 0 and std.ascii.isAlphanumeric(text[start - 1])) start -= 1;
    return start;
}

/// Where the hidden part of a `&` segment starts: at its start when its first
/// key holds a known token, or after the `=` that follows a credential key or
/// comes before a known token. Null when it all shows. Only the `=` before
/// `head_len` end keys: a nested URL from there holds its own keys. A token
/// past `head_len` hides from `head_len` on.
fn redactedValueStart(segment: []const u8, head_len: usize, first_key_limit: usize) ?usize {
    const first_equals = std.mem.findScalar(u8, segment, '=') orelse segment.len;
    if (text_utils.hasSecretTokenCutShort(segment[0..first_equals])) return 0;
    if (first_equals == segment.len) return null;
    if (text_utils.hasSecretTokenCutShort(segment[first_equals + 1 ..])) return @min(first_equals + 1, head_len);
    var key_start: usize = 0;
    var equals = first_equals;
    while (equals < head_len) {
        if (isCredentialKey(segment[key_start..equals], if (key_start == 0) first_key_limit else max_compared_key_bytes)) return equals + 1;
        key_start = equals + 1;
        equals = std.mem.findScalarPos(u8, segment, key_start, '=') orelse return null;
    }
    return null;
}

/// Parts and words of query and fragment keys that name a credential in a
/// URL, on top of `text_utils.isSecretKey`, which `maskSecrets` also uses.
/// They are kept here because a `KEY=` in free text with one of them, such
/// as `SORT_KEY=` or `COOKIE=`, often holds no secret, and `maskSecrets`
/// takes `passwd` only as a whole key. A key matches when it
/// holds one of `url_credential_key_parts` anywhere, or when its last word,
/// a run of letters and digits, is one of `url_credential_words`: so
/// `api-key`, `#key`, `a?sig` and `X-Goog-Sig` match, and `monkey`,
/// `keyword` and `sigma` do not.
const url_credential_key_parts = [_][]const u8{ "passwd", "signature", "authorization", "cookie", "credential" };
/// Short keys that would match too many other keys as a part.
const url_credential_words = [_][]const u8{ "key", "sig" };
/// A longer key is taken as a credential key, since it is not compared.
const max_compared_key_bytes = 256;

/// Whether a query or fragment key names a credential. The key is
/// percent-decoded and compared in any case. It matches `text_utils.isSecretKey`
/// whole, or by its last name, a run of the bytes a `KEY=` in free text
/// holds, so `a=1;DATABASE_URL=` matches as `maskSecrets` would match it.
fn isCredentialKey(raw_key: []const u8, limit: usize) bool {
    var buffer: [max_compared_key_bytes]u8 = undefined;
    const key = percentDecodedLower(raw_key, buffer[0..limit]) orelse return true;
    if (text_utils.isSecretKey(key) or text_utils.isSecretKey(lastRun(key, isAssignmentNameByte))) return true;
    const word = lastRun(key, std.ascii.isAlphanumeric);
    for (url_credential_words) |exact| {
        if (std.mem.eql(u8, word, exact)) return true;
    }
    for (url_credential_key_parts) |part| {
        if (std.mem.find(u8, key, part) != null) return true;
    }
    return false;
}

/// A byte of a `KEY` that `maskSecrets` reads before an `=`.
fn isAssignmentNameByte(byte: u8) bool {
    return std.ascii.isAlphanumeric(byte) or byte == '_';
}

/// The last run of bytes in `text` for which `inRun` holds.
fn lastRun(text: []const u8, comptime inRun: fn (u8) bool) []const u8 {
    var end = text.len;
    while (end > 0 and !inRun(text[end - 1])) end -= 1;
    var start = end;
    while (start > 0 and inRun(text[start - 1])) start -= 1;
    return text[start..end];
}

/// `text` with each `%XX` decoded and ASCII letters in lowercase, in
/// `buffer`. Null when it does not fit.
fn percentDecodedLower(text: []const u8, buffer: []u8) ?[]const u8 {
    var len: usize = 0;
    var index: usize = 0;
    while (index < text.len) : (len += 1) {
        if (len == buffer.len) return null;
        var byte = text[index];
        index += 1;
        if (byte == '%') {
            if (hexByte(text[index..])) |decoded| {
                byte = decoded;
                index += 2;
            }
        }
        buffer[len] = std.ascii.toLower(byte);
    }
    return buffer[0..len];
}

/// The byte that the two hex digits at the start of `text` encode.
fn hexByte(text: []const u8) ?u8 {
    if (text.len < 2) return null;
    const high = std.fmt.charToDigit(text[0], 16) catch return null;
    const low = std.fmt.charToDigit(text[1], 16) catch return null;
    return high * 16 + low;
}

fn expectDisplay(expected: []const u8, text: []const u8) !void {
    const shown = try displayAlloc(std.testing.allocator, text);
    defer std.testing.allocator.free(shown);
    try std.testing.expectEqualStrings(expected, shown);
}

fn expectStableDisplay(text: []const u8) !void {
    const shown = try displayAlloc(std.testing.allocator, text);
    defer std.testing.allocator.free(shown);
    const again = try displayAlloc(std.testing.allocator, shown);
    defer std.testing.allocator.free(again);
    try std.testing.expectEqualStrings(shown, again);
}

/// "f0&f1&...&f<count - 1>&", for the long query of a corpus input.
fn numberedFlags(comptime count: usize) []const u8 {
    comptime {
        @setEvalBranchQuota(count * 1000);
        var text: []const u8 = "";
        for (0..count) |n| text = text ++ std.fmt.comptimePrint("f{d}&", .{n});
        return text;
    }
}

/// Fake token bodies with no real credential in them.
const fake_github_token_body = "tok_test_" ++ text_utils.repeat("A", 27);
const fake_api_key_body = "tok_test_" ++ text_utils.repeat("b", 24);

const CorpusCase = struct {
    input: []const u8,
    /// Parts of the input that must not show.
    hidden: []const []const u8 = &.{},
    /// A known limit of the display rule: the secret shows as written.
    known_limit: bool = false,
};

/// The URLs of the earlier URL display fixes, their reviews and their gates,
/// with each password value replaced by a fake one. `tests/fuzz/corpus/url_reader/`
/// holds the same inputs as saved fuzz inputs.
const corpus_cases = [_]CorpusCase{
    .{ .input = "user:pw_test_456@example.com/v1?cb=https://other.com", .hidden = &.{ "user:pw_test_456", "pw_test_456" } },
    .{ .input = "https:/example.com/v1?token=pw_test_456&next=https://other.com", .hidden = &.{"pw_test_456"} },
    .{ .input = "user:pw_test_456://ss@example.com/v1", .hidden = &.{ "user:pw_test_456", "pw_test_456", "ss" } },
    .{ .input = "" },
    .{ .input = "http://127.0.0.1:8080" },
    .{ .input = "http://user:pw@127.0.0.1", .hidden = &.{"user:pw"} },
    .{ .input = "http://user:pw@127.0.0.1:8080", .hidden = &.{"user:pw"} },
    .{ .input = "user:pw@host?next=https://x", .hidden = &.{"user:pw"} },
    .{ .input = "https:/example.com/v1?token=abc&next=https://other.com", .hidden = &.{"token=abc"} },
    .{ .input = "http://127.0.0.1:8080/v1\x0d\x0aX-Injected: 1" },
    .{ .input = "https://mcp.slack.com/mcp" },
    .{ .input = "a:b://host" },
    .{ .input = "user:pw@x://host", .hidden = &.{"user:pw"} },
    .{ .input = "ftp://host" },
    .{ .input = "https://host" },
    .{ .input = "HTTP://Host/x" },
    .{ .input = "https://user:pass?token=x@host/", .hidden = &.{ "pass", "token=x" } },
    .{ .input = "user:pass?sig=x@host/", .hidden = &.{ "pass", "sig=x" } },
    .{ .input = "https://example.com/docs?design=blue&sig=pw_test_456", .hidden = &.{"pw_test_456"} },
    .{ .input = "https://example.com/@user/post" },
    .{ .input = "user:pw_test_456PW?x=@host", .hidden = &.{"pw_test_456PW"} },
    .{ .input = "https://user:pw@example.com/docs?token=abc&page=2", .hidden = &.{ "user:pw", "abc" } },
    .{ .input = "https://example.com:8080/a@b" },
    .{ .input = "https://evil.com:443?x=a@good.com" },
    .{ .input = "https://user:pw@host/?email=a@b.com", .hidden = &.{"user:pw"} },
    .{ .input = "https://[::1]:8080/x" },
    .{ .input = "https://host:/x" },
    .{ .input = "mailto:me@example.com", .hidden = &.{"me@"} },
    .{ .input = "localhost:8080/x" },
    .{ .input = "https://user:pa:ss/x", .hidden = &.{"pa:ss"} },
    .{ .input = "user:pa:ss/x", .hidden = &.{"pa:ss"} },
    .{ .input = "https://user:pa]ss?x=1", .hidden = &.{"pa]ss"} },
    .{ .input = "https://user:pa:ss]x", .hidden = &.{"pa:ss]x"} },
    .{ .input = "user:pa]ss?x=1", .hidden = &.{"pa]ss"} },
    .{ .input = "https://[::1]:abc/x", .hidden = &.{"abc"} },
    .{ .input = "https://evil.test\\@example.com/spoof", .hidden = &.{"evil.test"} },
    .{ .input = "https://agentclientprotocol.com:abc/x", .hidden = &.{"abc"} },
    .{ .input = "https://agent\x00client.com/x" },
    .{ .input = "file://srv/share/x" },
    .{ .input = "javascript://agentclientprotocol.com/%0aalert(1)" },
    .{ .input = "https://host:pass/x", .hidden = &.{"pass"} },
    .{ .input = "https://host/p?a&b=1" },
    .{ .input = "https://host/p?flag&token=pw_test_456", .hidden = &.{"pw_test_456"} },
    .{ .input = "https://host/p?a=1#x&y" },
    .{ .input = "https://host/p?token=pw_test_456#frag&x=1", .hidden = &.{"pw_test_456"} },
    .{ .input = "https://host/p?a&b&c" },
    .{ .input = "https://example.com/p?a&token=tok_test_123&b=1#x&y", .hidden = &.{"tok_test_123"} },
    .{ .input = "https://user:tok_test_123@example.com/p", .hidden = &.{"tok_test_123"} },
    .{ .input = "https://user:tok/test_123@example.com/p", .hidden = &.{ "tok", "test_123" } },
    .{ .input = "https://medium.com/@writer/post" },
    .{ .input = "https://example.com:8443/p?email=a@b.example&token=tok_test_123", .hidden = &.{"tok_test_123"} },
    .{ .input = "https://[::1]:8080/@writer?token=tok_test_123", .hidden = &.{"tok_test_123"} },
    .{ .input = "https://user:p@ss@127.0.0.1/x?token=tok_test_123", .hidden = &.{ "p@ss", "tok_test_123" } },
    .{ .input = "https://user:tok?test_123@example.com/p", .hidden = &.{ "tok", "test_123" } },
    .{ .input = "https://user:tok#test_123@example.com/p", .hidden = &.{ "tok", "test_123" } },
    .{ .input = "https://:tok/test_123@example.com/p", .hidden = &.{ "tok", "test_123" } },
    .{ .input = "https://example.com:tok/p", .hidden = &.{"tok"} },
    .{ .input = "user:tok_test_123@example.com/docs", .hidden = &.{"tok_test_123"} },
    .{ .input = "https://user:tok_test_123@docs.example.org/p", .hidden = &.{"tok_test_123"} },
    .{ .input = "https://example.com/p?a&token=<token>&b=1#x&y", .hidden = &.{"<token>"} },
    .{ .input = "https://user:p@ss@example.com/docs?token=abc", .hidden = &.{ "p@ss", "abc" } },
    .{ .input = "user:pw_test_456@example.com/v1?cb=https://allowed.com", .hidden = &.{ "user:pw_test_456", "pw_test_456" } },
    .{ .input = "https://user:pass?token=x@host/?api_key=pw_test_456", .hidden = &.{ "pass", "token=x", "pw_test_456" } },
    .{ .input = "https://alice@corp.invalid:pw_test_456_B1?token=x@host/", .hidden = &.{ "alice", "pw_test_456_B1" } },
    .{ .input = "alice@corp.invalid:pw_test_456_B2?x=@host", .hidden = &.{ "alice", "pw_test_456_B2" } },
    .{ .input = "https://user:p@ss:pw_test_456_B3?x=@host/", .hidden = &.{"pw_test_456_B3"} },
    .{ .input = "https://user:pw@host:pw_test_456_B4/x", .hidden = &.{ "user:pw", "pw_test_456_B4" } },
    .{ .input = "user@host:pw_test_456_B5/x", .hidden = &.{"pw_test_456_B5"} },
    .{ .input = "https://user:pw@host:pw_test_456_T3/x", .hidden = &.{ "user:pw", "pw_test_456_T3" } },
    .{ .input = "https:/example.com/v1?token=pw_test_456", .hidden = &.{"pw_test_456"} },
    .{ .input = "https://agentclientprotocol.com:pw_test_456_T1/x", .hidden = &.{"pw_test_456_T1"} },
    .{ .input = "https://[user:pw_test_456_BR]foo?x=@host/", .hidden = &.{"pw_test_456_BR"} },
    .{ .input = "https://example.com/p?a&b=1" },
    .{ .input = "https:/noslash.invalid/p?a&b=1&sig=TUIpw_test_456#x&y", .hidden = &.{"TUIpw_test_456"} },
    .{ .input = "?&" },
    .{ .input = "?a&#x&y" },
    .{ .input = "?#x&y" },
    .{ .input = "?a&b=1" },
    .{ .input = "?flag&token=pw_test_456", .hidden = &.{"pw_test_456"} },
    .{ .input = "?a=1#x&y" },
    .{ .input = "?sig=pw_test_456#frag&x=1", .hidden = &.{"pw_test_456"} },
    .{ .input = "?&b=1" },
    .{ .input = "?a&&b=1" },
    .{ .input = "?a&" },
    .{ .input = "user:pw_test_456_ALPHA@example.com/v1?cb=https://other.com", .hidden = &.{"pw_test_456_ALPHA"} },
    .{ .input = "https:/example.com/v1?sig=pw_test_456_BETA&next=https://other.com", .hidden = &.{"pw_test_456_BETA"} },
    .{ .input = "user:pw_test_456_GAMMA://ss@example.com/v1", .hidden = &.{"pw_test_456_GAMMA"} },
    .{ .input = "https://user:pw_test_456_DELTA@example.com/docs?sig=pw_test_456_EPSILON&page=2", .hidden = &.{ "pw_test_456_DELTA", "pw_test_456_EPSILON" } },
    .{ .input = "https:/example.com/v1?token=pw_test_456_ZETA&next=https://other.com", .hidden = &.{"pw_test_456_ZETA"} },
    .{ .input = "user:pw_test_456_GW1@example.com/v1?cb=https://other.com", .hidden = &.{"pw_test_456_GW1"} },
    .{ .input = "Svn+SSH.v-2://user:pw_test_456_GW2@example.com/x?k=pw_test_456_GW3", .hidden = &.{ "pw_test_456_GW2", "pw_test_456_GW3" } },
    .{ .input = "://" },
    .{ .input = "1http://user:pw_test_456_NUM@example.com/v1?sig=pw_test_456_NUM2&next=https://other.com", .hidden = &.{ "pw_test_456_NUM", "pw_test_456_NUM2" } },
    .{ .input = "a@b@c://user:pw_test_456_MULTI@example.com/v1?cb=https://other.com", .hidden = &.{"pw_test_456_MULTI"} },
    .{ .input = "user:pw_test_456_HASH@example.com#frag?sig=pw_test_456_H2&next=https://other.com", .hidden = &.{ "pw_test_456_HASH", "pw_test_456_H2" } },
    .{ .input = "user:pw_test_456_UNI_😀\x1b[31m@example.com/v1?cb=https://other.com", .hidden = &.{"pw_test_456_UNI"} },
    .{ .input = "héttp://user:pw_test_456_UTF8@example.com/v1?cb=https://other.com", .hidden = &.{"pw_test_456_UTF8"} },
    .{ .input = "a://user:pw_test_456_ONE@example.com/x", .hidden = &.{"pw_test_456_ONE"} },
    .{ .input = "a+b-c.9://user:pw_test_456_RFC@example.com/x", .hidden = &.{"pw_test_456_RFC"} },
    .{ .input = "https:/example.com/v1?%73%69%67=pw_test_456_PCT&next=https://other.com", .hidden = &.{"pw_test_456_PCT"} },
    .{ .input = "user:" ++ text_utils.repeat("A", 16000) ++ "pw_test_456_HUGE@example.com/v1?cb=https://other.com", .hidden = &.{ "pw_test_456_HUGE", text_utils.repeat("A", 100) } },
    .{ .input = "user:" ++ text_utils.repeat("X", 65000) ++ "pw_test_456_GW_HUGE\x0d\x0a\x1b[31m@example.com/v1?cb=https://other.com", .hidden = &.{"pw_test_456_GW_HUGE"} },
    .{ .input = "user:pw_test_456_KILL@example.com/v1?cb=https://other.com", .hidden = &.{"pw_test_456_KILL"} },
    .{ .input = "user:pw_test_456_TUI_1@example.com/v1?cb=https://other.com", .hidden = &.{"pw_test_456_TUI_1"} },
    .{ .input = "user:pw_test_456_TUI_2://ss@example.com/v1", .hidden = &.{"pw_test_456_TUI_2"} },
    .{ .input = "https:/example.com/v1?sig=pw_test_456_TUI_3&next=https://other.com", .hidden = &.{"pw_test_456_TUI_3"} },
    .{ .input = "user:pw_test_456_TRACE_99\x1b[31m@example.com/v1?cb=https://other.com", .hidden = &.{"pw_test_456_TRACE_99"} },
    .{ .input = "https://user:pw_test_456PW_ONE?token=x@host/", .hidden = &.{"pw_test_456PW_ONE"} },
    .{ .input = "user:pw_test_456PW_TWO?sig=x@host/", .hidden = &.{"pw_test_456PW_TWO"} },
    .{ .input = "https://user:pw_test_456PW_THREE?token=x@host/?api_key=pw_test_456_QUERY", .hidden = &.{ "pw_test_456PW_THREE", "pw_test_456_QUERY" } },
    .{ .input = "HTTP://Example.com/x" },
    .{ .input = "https://example.com" },
    .{ .input = "@" },
    .{ .input = "https://@host" },
    .{ .input = "https://user:pw_test_456_HUGE_" ++ text_utils.repeat("A", 16000) ++ "?token=x@host/", .hidden = &.{"pw_test_456_HUGE_"} },
    .{ .input = "https://user:pw_test_456_ANSI\x1b[31m?token=x@host/", .hidden = &.{"pw_test_456_ANSI"} },
    .{ .input = "https://u:pw_test_456_HASH#frag@mid?token=x@host/?sig=pw_test_456_TAIL", .hidden = &.{ "pw_test_456_HASH", "pw_test_456_TAIL" } },
    .{ .input = " https://host" },
    .{ .input = "http\x0a://host" },
    .{ .input = "javascript://host" },
    .{ .input = "1http://host" },
    .{ .input = "https://user:日本語pw_test_456_UNI?key=v@host/", .hidden = &.{"pw_test_456_UNI"} },
    .{ .input = "http://user:pw_test_456_GW\x0d\x0a\x1b[31m?token=x@" ++ text_utils.repeat("a", 64000) ++ ".example:8080/v1", .hidden = &.{"pw_test_456_GW"} },
    .{ .input = "http://user:THREAT_pw_test_456_8A\\x1b[31m?token=THREAT_QUERY_8A@example.com:8080/v1", .hidden = &.{ "THREAT_pw_test_456_8A", "THREAT_QUERY_8A" } },
    .{ .input = "https://user:pw_test_456_P1?token=x@host/", .hidden = &.{"pw_test_456_P1"} },
    .{ .input = "user:pw_test_456_P2?x=@host", .hidden = &.{"pw_test_456_P2"} },
    .{ .input = "https://user:pa]pw_test_456_P3?x=1", .hidden = &.{"pw_test_456_P3"} },
    .{ .input = "https://user:pa:pw_test_456_P4/x", .hidden = &.{"pw_test_456_P4"} },
    .{ .input = "https://[::1]:pw_test_456_P5/x", .hidden = &.{"pw_test_456_P5"} },
    .{ .input = "https://user:pw_test_456_P6@host/?email=a@b.com", .hidden = &.{"pw_test_456_P6"} },
    .{ .input = "https://user:pässpw_test_456_E1?token=x@host/", .hidden = &.{"pässpw_test_456_E1"} },
    .{ .input = "https://user:" ++ text_utils.repeat("X", 2048) ++ "pw_test_456_E2?token=x@host/", .hidden = &.{"pw_test_456_E2"} },
    .{ .input = "https://user:pw\x1b[31mpw_test_456_E3?x=1", .hidden = &.{"pw_test_456_E3"} },
    .{ .input = "https://user:pw_test_456_T2?token=x@host/", .hidden = &.{"pw_test_456_T2"} },
    .{ .input = "https://user:pw_test_456_W1?token=x@host/", .hidden = &.{"pw_test_456_W1"} },
    .{ .input = "https://alice@corp.invalid:pw_test_456_W2?token=x@host/", .hidden = &.{"pw_test_456_W2"} },
    .{ .input = "user:pw_test_456_W3?x=@host", .hidden = &.{"pw_test_456_W3"} },
    .{ .input = "https://user:" ++ text_utils.repeat("Z", 65536) ++ "HOSTILE_BIG?token=x@host/", .hidden = &.{"HOSTILE_BIG"} },
    .{ .input = "https://user:pw\x00\x07\x1b]8;;https://evil.test\x07HOSTILE_CTRL?x=1", .hidden = &.{"HOSTILE_CTRL"} },
    .{ .input = "https://[[[[::::]]]]HOSTILE_BR?x=1" },
    .{ .input = "https://[user:HOSTILE_OPEN?x=1", .hidden = &.{"HOSTILE_OPEN"} },
    .{ .input = "https://üser:🔒HOSTILE_U8?token=s@host/", .hidden = &.{"HOSTILE_U8"} },
    .{ .input = ":" },
    .{ .input = ":HOSTILE_EMPTYU?x=1", .hidden = &.{"HOSTILE_EMPTYU"} },
    .{ .input = "https://" },
    .{ .input = "https://u" ++ text_utils.repeat(":", 501) ++ "HOSTILE_COL/x", .hidden = &.{"HOSTILE_COL"} },
    .{ .input = "https://user:pw_test_456_CANCEL?token=x@host/", .hidden = &.{"pw_test_456_CANCEL"} },
    .{ .input = "https://user:pw_test_456_KILL?token=x@host/", .hidden = &.{"pw_test_456_KILL"} },
    .{ .input = "https://example.com/p?flag&token=TOPpw_test_4561", .hidden = &.{"TOPpw_test_4561"} },
    .{ .input = "https://example.com/p?a=1#x&y" },
    .{ .input = "https://example.com/p?sig=TOPpw_test_4562#frag&x=1", .hidden = &.{"TOPpw_test_4562"} },
    .{ .input = "https://example.com/p?flag&sig=TOPpw_test_4563", .hidden = &.{"TOPpw_test_4563"} },
    .{ .input = "https://example.com/p?a&b&c" },
    .{ .input = "https://example.com/p?&flag&%74oken=TOPpw_test_4564&tail=#f&g=2", .hidden = &.{"TOPpw_test_4564"} },
    .{ .input = "https://example.com/p?a&#x&y" },
    .{ .input = "https://example.com/p?#x&y=1" },
    .{ .input = "https://example.com/p?a&b=1&sig=CANCELpw_test_456#x&y", .hidden = &.{"CANCELpw_test_456"} },
    .{ .input = "https://example.com/p?" ++ numberedFlags(2000) ++ "sig=HOSTILEpw_test_4561#frag&x=1", .hidden = &.{"HOSTILEpw_test_4561"} },
    .{ .input = "https://example.com/p?&&&&&====&#&&&&====" },
    .{ .input = "https://example.com/p?" },
    .{ .input = "https://example.com/p?#&=" },
    .{ .input = "https://example.com/p?a&b=1=2=3&sig=x=HOSTILEpw_test_4562#d=5&e=6#f&g", .hidden = &.{"HOSTILEpw_test_4562"} },
    .{ .input = "https://example.com/p?日本語&clé=val&%73ig=HOSTILEpw_test_4563#é&z=1", .hidden = &.{"HOSTILEpw_test_4563"} },
    .{ .input = "https://example.com/p?flag\x1b[31m&a\x07&sig=HOSTILEpw_test_4564#\x1b[2J&y=1", .hidden = &.{"HOSTILEpw_test_4564"} },
    .{ .input = "https://example.com/p?flag&sig=KILLpw_test_456#x&y", .hidden = &.{"KILLpw_test_456"} },
    .{ .input = "https:/example.com/p?a&b=1#x&y" },
    .{ .input = "https://user:pa:ss/p?flag&sig=S1#x&y", .hidden = &.{ "pa:ss", "S1" } },
    .{ .input = "https://example.com/p#frag?a&b=1#tail&z=2" },
    .{ .input = "not-a-url?a&b=1&sig=S2#x&y", .hidden = &.{"S2"} },
    .{ .input = "a@b@c://d@e?token=pw_test_456#frag", .hidden = &.{"pw_test_456"} },
    .{ .input = "https://example.com/docs?page=2" },
    .{ .input = "https://user:pw@example.com/x", .hidden = &.{"user:pw"} },
    .{ .input = "HTTPS://Example.com/" },
    .{ .input = "https://[:pass]:x", .hidden = &.{"x"} },
    .{ .input = "https://[::1:pass", .hidden = &.{"pass"} },
    .{ .input = "https://user:pw@host/\x0d\x0a?x=1", .hidden = &.{"user:pw"} },
    .{ .input = "?a#b&token=pw_test_456" },
    .{ .input = "?a=1#x&y=2" },
    .{ .input = "?flag&token=S", .hidden = &.{"token=S"} },
    .{ .input = "?flag&api_key=S", .hidden = &.{"api_key=S"} },
    .{ .input = "?a&b&password=S", .hidden = &.{"password=S"} },
    .{ .input = "?&token=S#x", .hidden = &.{"token=S"} },
    .{ .input = "?a#x&token=S", .hidden = &.{"token=S"} },
    .{ .input = "?=" },
    .{ .input = "?=x" },
    .{ .input = "?a=1#token=pw_test_456", .hidden = &.{"pw_test_456"} },
    .{ .input = "https://example.com/p?a&token=pw_test_456&b=1#x&y", .hidden = &.{"pw_test_456"} },
    .{ .input = "http://127.0.0.1:<port>/p?a&token=tok_test_123&b=1#x&y", .hidden = &.{"tok_test_123"} },
    .{ .input = "https://user:tok_test_123@127.0.0.1:<port>/p", .hidden = &.{"tok_test_123"} },
    .{ .input = "https://example.com:8443/p?email=a@b.example" },
    .{ .input = "https://example.com/docs/page" },
    .{ .input = "https://example.com/p#access_token=tok_test_123", .hidden = &.{"tok_test_123"} },
    .{ .input = "https://example.com/tok_test_123/x", .known_limit = true },
    .{ .input = "https://example.com/p?a=tok_test_123&b=1", .known_limit = true },
    .{ .input = "https://user:pass?x@host/", .hidden = &.{"pass"} },
    .{ .input = "https://user:pa/ss@127.0.0.1/x", .hidden = &.{ "pa/ss", "ss@" } },
    .{ .input = "https://user:pa#ss@host/", .hidden = &.{"pa#ss"} },
    .{ .input = "https://user:p@ss@127.0.0.1/x?token=abc", .hidden = &.{ "p@ss", "abc" } },
    .{ .input = "https://user:pw_test_456@/docs", .hidden = &.{"user:pw_test_456"} },
    .{ .input = "user:pw_test_456@agentclientprotocol.com/docs", .hidden = &.{"user:pw_test_456"} },
    .{ .input = "user:tok_test_123?x=@host", .hidden = &.{"tok_test_123"} },
    .{ .input = "https://host/p?flag&token=tok_test_123", .hidden = &.{"tok_test_123"} },
    .{ .input = "https://host/p?token=tok_test_123#frag&x=1", .hidden = &.{"tok_test_123"} },
    .{ .input = "https://host/p?&b=1" },
    .{ .input = "https://host/p?a&&b=1" },
    .{ .input = "https://host/p?a&" },
    .{ .input = "https://host/p?&" },
    .{ .input = "https://host/p?a&#x&y" },
    .{ .input = "https://host/p?#x&y" },
    .{ .input = "https://host/p?" },
    .{ .input = "https://host/p?a=1=2&b==3" },
    .{ .input = "https://host/p?token=tok_test_123=x&next=a=b", .hidden = &.{"tok_test_123"} },
    .{ .input = "https://host/p?a=1#token=tok_test_123", .hidden = &.{"tok_test_123"} },
    .{ .input = "https://host/p#access_token=tok_test_123&state=x", .hidden = &.{"tok_test_123"} },
    .{ .input = "https://host/p#state=x&sig=tok_test_123", .hidden = &.{"tok_test_123"} },
    .{ .input = "https://host/p#%74oken=tok_test_123", .hidden = &.{"tok_test_123"} },
    .{ .input = "https://host/p?a=1#/callback?access_token=tok_test_123&state=x", .hidden = &.{"tok_test_123"} },
    .{ .input = "https://host/p#id_token=tok_test_123?x=1", .hidden = &.{"tok_test_123"} },
    .{ .input = "https://user:pw@host/p#token=tok_test_123", .hidden = &.{ "tok_test_123", "user:pw" } },
    .{ .input = "https:/host/p#token=tok_test_123", .hidden = &.{"tok_test_123"} },
    .{ .input = "host/p#token=tok_test_123", .hidden = &.{"tok_test_123"} },
    .{ .input = "https://host/p#/callback?sig=tok_test_123", .hidden = &.{"tok_test_123"} },
    .{ .input = "https://host/p#/tokens?page=2" },
    .{ .input = "https://host/p#section" },
    .{ .input = "https://host/p#/route" },
    .{ .input = "https://host/p#" },
    .{ .input = "https://host/p?a=1#" },
    .{ .input = "https://host/p#x&y" },
    .{ .input = "https://host/p#a=1&b&" },
    .{ .input = "https://user:pw@host/p?a&&token=tok_test_123&b=1=2#x&y", .hidden = &.{ "user:pw", "tok_test_123" } },
    .{ .input = "https://host/p?a=1#/callback?sig=tok_test_123&state=x", .hidden = &.{"tok_test_123"} },
    .{ .input = "user:pa:ss@[::1]:x/p?#token=tok_test_123?", .hidden = &.{ "pa:ss", "tok_test_123" } },
    .{ .input = "https://example.com/p?flag&token=tok_test_123", .hidden = &.{"tok_test_123"} },
    .{ .input = "https://example.com/p?sig=tok_test_123#frag&x=1", .hidden = &.{"tok_test_123"} },
    .{ .input = "https://example.com/p?a=1#sig=tok_test_123&state=x", .hidden = &.{"tok_test_123"} },
    .{ .input = "https://example.com/p#a b" },
    .{ .input = "https://example.com/p?a?sig=tok_test_123", .hidden = &.{"tok_test_123"} },
    .{ .input = "https://example.com/p#/cb?sig=tok_test_123", .hidden = &.{"tok_test_123"} },
    .{ .input = "https://example.com/p?q=sk-tok_test_ABCDEFGH", .hidden = &.{"tok_test_"} },
    .{ .input = "https://user:tok_test_P]@a-b.example:443/?v=sk-tok_test_ABCDEFGH##key=tok_test_V&", .hidden = &.{"tok_test_"} },
    .{ .input = "https://example.com/p#/key=tok_test_123", .hidden = &.{"tok_test_123"} },
    .{ .input = "https://example.com/p?;sig=tok_test_123", .hidden = &.{"tok_test_123"} },
    .{ .input = "https://example.com/p?a%3Fsig=tok_test_123", .hidden = &.{"tok_test_123"} },
    .{ .input = "https://example.com/p?api-key=tok_test_123&x_key=tok_test_123", .hidden = &.{"tok_test_123"} },
    .{ .input = "https://example.com/p?my-sig=tok_test_123&X-Goog-Sig=tok_test_123", .hidden = &.{"tok_test_123"} },
    .{ .input = "https://example.com/p?next=https://other.example/cb?token=tok_test_123", .hidden = &.{"tok_test_123"} },
    .{ .input = "https://example.com/p?ghp_" ++ fake_github_token_body, .hidden = &.{fake_github_token_body} },
    .{ .input = "https://example.com/p?ghp_" ++ fake_github_token_body ++ "=1", .hidden = &.{fake_github_token_body} },
    .{ .input = "https://example.com/p#sk-" ++ fake_api_key_body, .hidden = &.{fake_api_key_body} },
    .{ .input = "https://api.example.com/v1/ghp_" ++ fake_github_token_body ++ "/x", .hidden = &.{fake_github_token_body} },
    .{ .input = "https://hooks.example.com/services/sk-" ++ fake_api_key_body, .hidden = &.{fake_api_key_body} },
    .{ .input = "https://example.com/p?next=https://other.example/cb?sig=tok_test_123", .hidden = &.{"tok_test_123"} },
    .{ .input = "https://8.8.8.8:/a b?v=1#&=#/cb?X-Amz-Signature=tok_test_V%40&flag", .hidden = &.{"tok_test_"} },
    // Nested URLs.
    .{ .input = "https://example.com/p?next=https://user:tok_test_N1@other.com/x", .hidden = &.{"tok_test_N1"} },
    .{ .input = "https://example.com/p#https://user:tok_test_N2@other.com/x", .hidden = &.{"tok_test_N2"} },
    .{ .input = "https://example.com/p?cb=http://user:tok_test_N3@other.com/x", .hidden = &.{"tok_test_N3"} },
    .{ .input = "https://example.com/p?next=HTTPS://user:tok_test_N4@other.com/x&q=zig", .hidden = &.{"tok_test_N4"} },
    .{ .input = "https://example.com/p?next=https://other.com/cb?token=tok_test_N5", .hidden = &.{"tok_test_N5"} },
    .{ .input = "https://example.com/p?a=1;DATABASE_URL=postgres://user:tok_test_N6@db/prod", .hidden = &.{"tok_test_N6"} },
    .{ .input = "https://example.com/v1?next=https://user:tok_test_WN1@other.com/x", .hidden = &.{"tok_test_WN1"} },
    .{ .input = "https://example.com/r/https://user:tok_test_P1@other.com/x", .hidden = &.{"tok_test_P1"} },
    .{ .input = "https://example.com/r/https://user:pw@host:tok_test_P5/x?q=zig", .hidden = &.{ "user:pw", "tok_test_P5" } },
    // More nested URLs.
    .{ .input = "https://example.com/p?a=https://a.com;token=tok_test_REG1", .hidden = &.{"tok_test_REG1"} },
    .{ .input = "https://example.com/p?a=https://a.com/x;token=tok_test_REG2", .hidden = &.{"tok_test_REG2"} },
    .{ .input = "https://example.com/p?a=https://a.com;b=https://user:tok_test_ADV1@b.com/y", .hidden = &.{"tok_test_ADV1"} },
    .{ .input = "https://example.com/p?list=https://a.com,https://user:tok_test_ADV2@b.com/y", .hidden = &.{"tok_test_ADV2"} },
    .{ .input = "https://example.com/p?a=https://a.com;DATABASE_URL=postgres://user:tok_test_ADV3@db/prod", .hidden = &.{"tok_test_ADV3"} },
    .{ .input = "https://example.com/p?next=https://user:1234&tok_test_ADV4@other.com/x", .hidden = &.{"tok_test_ADV4"} },
    .{ .input = "https://example.com/p#https://user:pw&tok_test_ADV5@other.com/x", .hidden = &.{"tok_test_ADV5"} },
    .{ .input = "https://example.com/r/https://a.com,https://user:tok_test_ADV6@b.com/x", .hidden = &.{"tok_test_ADV6"} },
    .{ .input = "https://a.com;b=https://user:tok_test_ADV7@b.com/y", .hidden = &.{"tok_test_ADV7"} },
    .{ .input = "https://example.com/p#https://user:pw&tok_test_A3?@other.com/x", .hidden = &.{"tok_test_A3"} },
    .{ .input = "https://example.com/p#https://o.com;token=tok_test_A6 &k=v@&xhttps://user:pw&tok_test_A7?@other.com/x", .hidden = &.{"tok_test_A"} },
    .{ .input = "https://example.com/x;token=tok_test_TOP1", .known_limit = true },
    // Joined URLs.
    .{ .input = "https://a.com}https://user:tok_test_BYP1@b.com/y", .hidden = &.{"tok_test_BYP1"} },
    .{ .input = "https://example.com/p?a=https://a.com}https://user:tok_test_BYP2@b.com/y", .hidden = &.{"tok_test_BYP2"} },
    .{ .input = "https://example.com/p?a=https://a.com\"https://user:tok_test_BYP3@b.com/y", .hidden = &.{"tok_test_BYP3"} },
    .{ .input = "https://example.com/p?a=https://a.com_https://user:tok_test_BYP4@b.com/y", .hidden = &.{"tok_test_BYP4"} },
    .{ .input = "https://example.com/p?a=https://a.com~https://user:tok_test_BYP5@b.com/y", .hidden = &.{"tok_test_BYP5"} },
    .{ .input = "https://example.com/p?a=https://a.com`https://user:tok_test_BYP6@b.com/y", .hidden = &.{"tok_test_BYP6"} },
    .{ .input = "http://https://user:tok_test_BYP7@b.com/y", .hidden = &.{"tok_test_BYP7"} },
    .{ .input = "https://a.com-https://user:tok_test_BYP8@b.com/y", .hidden = &.{"tok_test_BYP8"} },
    .{ .input = "https://[::1]://user:tok_test_BYP9@b.com/y", .hidden = &.{"tok_test_BYP9"} },
    .{ .input = "https://example.com/p?a=http://https://user:tok_test_BYP10@b.com/y", .hidden = &.{"tok_test_BYP10"} },
    .{ .input = "https://example.com/p?a=https://a.com-https://user:tok_test_BYP11@b.com/y", .hidden = &.{"tok_test_BYP11"} },
    .{ .input = "https://example.com/r/https://a.com-https://user:tok_test_BYP12@b.com/y", .hidden = &.{"tok_test_BYP12"} },
    .{ .input = "https://example.com/p?a=https://a.com/x%3Btoken=tok_test_BYP13", .hidden = &.{"tok_test_BYP13"} },
    .{ .input = "https://example.com/p#https://user:1234&tok_test_BYP14?@other.com/x", .hidden = &.{"tok_test_BYP14"} },
    .{ .input = "https://a.com:443//user:tok_test_RP1@b.com/y", .hidden = &.{"tok_test_RP1"} },
    .{ .input = "https://[::1]:443//user:tok_test_RP2@b.com/y", .hidden = &.{"tok_test_RP2"} },
    .{ .input = "https://example.com/p?next=https://user:1234&tok_test_F3B#@other.com/x", .hidden = &.{"tok_test_F3B"} },
    .{ .input = "https://example.com/p?next=http://a.comhttps://other.com%3Btoken=tok_test_RP5/&v=1", .hidden = &.{"tok_test_RP5"} },
    .{ .input = "http://a.com-hTtP://other.com;token=tok_test_RP6", .hidden = &.{"tok_test_RP6"} },
    .{ .input = "http://https://host:tok_test_RP7/x", .hidden = &.{"tok_test_RP7"} },
    .{ .input = "http://https://other.com/x;token=tok_test_RP8", .hidden = &.{"tok_test_RP8"} },
    .{ .input = "https://ttps://https://user:tok_test_RP9", .hidden = &.{"tok_test_RP9"} },
    // Nested user info past a `/`, `?` or `@`.
    .{ .input = "https://example.com/p?next=https://user:1234&a/b&tok_test_LEAK1#@other.com/x", .hidden = &.{"tok_test_LEAK1"} },
    .{ .input = "https://example.com/p?next=https://user:1234&a?b&tok_test_LEAK2#@other.com/x", .hidden = &.{"tok_test_LEAK2"} },
    .{ .input = "https://example.com/p?next=https://user:pw&a/b&tok_test_LEAK3#@other.com/x", .hidden = &.{"tok_test_LEAK3"} },
    .{ .input = "https://example.com/p?next=https://user:1234&a@/b&tok_test_LEAK5@other.com/x", .hidden = &.{"tok_test_LEAK5"} },
    .{ .input = "https://example.com/p?next=https://user:1234&a@?b&tok_test_LEAK6@other.com/x", .hidden = &.{"tok_test_LEAK6"} },
    .{ .input = "https://example.com/p#https://user:1234&a@/b&tok_test_LEAK7@other.com/x&q=zig", .hidden = &.{"tok_test_LEAK7"} },
    .{ .input = "https://example.com/p?next=https://user:pw&tok_test_R1@other.com/x&token=tok_test_R2&e=me@y.com", .hidden = &.{ "tok_test_R1", "tok_test_R2" } },
    .{ .input = "https://example.com/p?next=https://user:pw&tok_test_R3[@other.com/x&%74oken=tok_test_R4#@other.com/x", .hidden = &.{ "tok_test_R3", "tok_test_R4" } },
    // Open nested user info across path, query and fragment boundaries.
    .{ .input = "https://example.com/p?next=http://user:pw#tok_test_QF1@other.com/x", .hidden = &.{ "pw", "tok_test_QF1" } },
    .{ .input = "https://example.com/p?next=http://user:1234#tok_test_QF2@other.com/x", .hidden = &.{"tok_test_QF2"} },
    .{ .input = "https://example.com/p?token=http://user:pw#tok_test_QF3@other.com/x", .hidden = &.{"tok_test_QF3"} },
    .{ .input = "https://example.com/p?next=https://user:pw/x&tok_test_QF4#tok_test_QF5@other.com/x", .hidden = &.{ "tok_test_QF4", "tok_test_QF5" } },
    .{ .input = "https://example.com/p?next=https://user:pw/r/https://a.com/x&tok_test_QF6#tok_test_QF7@other.com/x", .hidden = &.{ "tok_test_QF6", "tok_test_QF7" } },
    .{ .input = "https://example.com/r/https://user:1234?x=tok_test_PQ1@other.com/x", .hidden = &.{"tok_test_PQ1"} },
    .{ .input = "https://example.com/r/https://user:pw#tok_test_PF1@other.com/x", .hidden = &.{"tok_test_PF1"} },
    .{ .input = "https://tok_test_U@@[::1]:8080/r/http://user:pw&a?b&tok_test_P%40@other.com/x", .hidden = &.{ "tok_test_U", "tok_test_P" } },
    .{ .input = "https://ex.com/#a=https://b.com/p?x=https://c.com//u:1#y@tok_test_S1&tok_test_S2@f.com", .hidden = &.{ "tok_test_S1", "tok_test_S2" } },
    .{ .input = "https://example.com/p?next=https://user:1234?x=tok_test_Q0@other.com/x", .hidden = &.{"tok_test_Q0"} },
};

test "url_reader display shows no hidden part of any corpus URL" {
    for (corpus_cases) |case| {
        const shown = try displayAlloc(std.testing.allocator, case.input);
        defer std.testing.allocator.free(shown);
        if (case.known_limit) {
            // The query rule hides only user info, credential keys and known token
            // shapes, so a secret in the path, or under another key with no known token
            // shape, shows as written.
            try std.testing.expectEqualStrings(case.input, shown);
            continue;
        }
        for (case.hidden) |part| {
            if (std.mem.find(u8, shown, part) != null) {
                std.debug.print("shows \"{s}\": {s}\n", .{ part, shown });
                return error.TestUnexpectedResult;
            }
        }
    }
}

test "url_reader display of its own output gives the same output" {
    for (corpus_cases) |case| try expectStableDisplay(case.input);
    try expectStableDisplay("https://user:pw@example.com:8080/a b?q=a b&token=x#k=v w");
    try expectStableDisplay("https://example.com/p?next=https://other.example/cb?sig=abc&q=a=b#a=b=token=c");
}

test "url_reader shows normal URLs as written" {
    const urls = [_][]const u8{
        "https://example.com/docs",
        "https://example.com:8443/p",
        "https://[::1]:8080/x",
        "https://medium.com/@writer/post",
        "https://host:/x",
        "http://localhost:3000/",
        "https://Example.COM./a",
        "HTTPS://example.com",
        "https://example.com/p?q=zig&page=2#section",
        "https://example.com/p?monkey=x&keys=y&design=blue#/route?page=2",
        "https://example.com/p?keyword=x&sigma=y&design=z#monkey=w",
        "https://example.com/p?q=a=b&a=b=c&cb=https://other.com",
        "https://example.com/p#a b",
        "https://example.com/caf\u{e9}?q=\u{65e5}",
    };
    for (urls) |url| try expectDisplay(url, url);
    try expectDisplay("https://example.com/docs", " \t https://example.com/docs\r\n");
}

test "url_reader hides user info and credential values and keeps the rest" {
    try expectDisplay(
        "https://[redacted]@example.com:8080/p?q=zig&token=[redacted]#access_token=[redacted]&x=1",
        "https://user:pw@example.com:8080/p?q=zig&token=tok_test_1#access_token=tok_test_2&x=1",
    );
    try expectDisplay("https://[redacted]@example.com/", "https://a@b@example.com/");
    try expectDisplay("https://[redacted]@[2606:4700::1]:443/x", "https://u:p@[2606:4700::1]:443/x");
    try expectDisplay(
        "https://example.com/p?key=[redacted]&sig=[redacted]&X-Amz-Signature=[redacted]&%74oken=[redacted]&Api_Key=[redacted]",
        "https://example.com/p?key=a&sig=b&X-Amz-Signature=c&%74oken=d&Api_Key=e",
    );
    try expectDisplay("https://example.com/p?a?sig=[redacted]&b=1", "https://example.com/p?a?sig=x&b=1");
    try expectDisplay("https://example.com/p#/cb?sig=[redacted]&state=x", "https://example.com/p#/cb?sig=x&state=x");
    try expectDisplay("https://example.com/p?q=[redacted]", "https://example.com/p?q=sk-abcdefghijklmnopqrstuvwxyz123456");
    try expectDisplay("https://example.com/p?flag&=x&a=&token=[redacted]", "https://example.com/p?flag&=x&a=&token=");
    try expectDisplay("https://example.com/p?token=[redacted]", "https://example.com/p?token=x=y");
    try expectDisplay("https://example.com/p?sig=[redacted]", "https://example.com/p?sig=x=HOSTILE");
    try expectDisplay(
        "https://example.com/p?next=https://other.example/cb?token=[redacted]&q=a=b",
        "https://example.com/p?next=https://other.example/cb?token=abc&q=a=b",
    );
    try expectDisplay("https://example.com/p#=#/cb?X-Amz-Signature=[redacted]", "https://example.com/p#=#/cb?X-Amz-Signature=v");
    try expectDisplay("https://example.com/p?a=1&[redacted]&b=2", "https://example.com/p?a=1&ghp_" ++ fake_github_token_body ++ "&b=2");
    try expectDisplay("https://example.com/p?[redacted]", "https://example.com/p?ghp_" ++ fake_github_token_body ++ "=1");
    try expectDisplay("https://example.com/p#[redacted]", "https://example.com/p#sk-" ++ fake_api_key_body);
    try expectDisplay("https://example.com/p#frag?a=1#b", "https://example.com/p#frag?a=1#b");
    try expectDisplay("https://example.com/p?" ++ text_utils.repeat("k", 300) ++ "=[redacted]", "https://example.com/p?" ++ text_utils.repeat("k", 300) ++ "=v");
}

test "maskSecretsKeepingShownUrls keeps a shown URL whole and masks the text around it" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const shown = "https://example.com/p?a&token=[redacted]&b=1#x&y";
    const text = "{\"url\":\"" ++ shown ++ "\",\"note\":\"MY_NOTE_" ++ "TOKEN=abcdefgh\"}";
    const masked = try maskSecretsKeepingShownUrls(arena, text);
    try std.testing.expect(std.mem.find(u8, masked, "\"" ++ shown ++ "\"") != null);
    try std.testing.expect(std.mem.find(u8, masked, "abcdefgh") == null);
    // A URL that does not yet read as shown is masked as before.
    const raw = "see https://example.com/p?token=tok_test_123&b=1 now";
    try std.testing.expectEqualStrings(try text_utils.maskSecrets(arena, raw), try maskSecretsKeepingShownUrls(arena, raw));
    // Text with no URL is masked as before.
    const plain = "MY_NOTE_" ++ "TOKEN=abcdefgh";
    try std.testing.expectEqualStrings(try text_utils.maskSecrets(arena, plain), try maskSecretsKeepingShownUrls(arena, plain));
}

test "url_reader shows a URL inside a query or fragment value by its own rule, so its user info and credentials stay hidden" {
    try expectDisplay("https://example.com/p?next=https://[redacted]@other.com/x", "https://example.com/p?next=https://user:tok_test_N1@other.com/x");
    try expectDisplay("https://example.com/p#https://[redacted]@other.com/x", "https://example.com/p#https://user:tok_test_N2@other.com/x");
    try expectDisplay("https://example.com/p?cb=http://[redacted]@other.com/x", "https://example.com/p?cb=http://user:tok_test_N3@other.com/x");
    try expectDisplay("https://example.com/p?next=HTTPS://[redacted]@other.com/x&q=zig", "https://example.com/p?next=HTTPS://user:tok_test_N4@other.com/x&q=zig");
    // The nested URL's own credential values, after its user info.
    try expectDisplay(
        "https://example.com/p?next=https://[redacted]@other.com/cb?token=[redacted]",
        "https://example.com/p?next=https://user:tok_test_N5@other.com/cb?token=tok_test_N6",
    );
    // A nested URL that no reader reads one way, such as one of another scheme, hides whole.
    try expectDisplay("https://example.com/p?db=[redacted]", "https://example.com/p?db=postgres://user:tok_test_N7@db/prod");
    try expectDisplay("https://example.com/p?next=[redacted]&q=zig", "https://example.com/p?next=https://user:pw@host:tok_test_N8/x&q=zig");
    try expectDisplay("https://example.com/p?a=1;DATABASE_URL=[redacted]", "https://example.com/p?a=1;DATABASE_URL=postgres://user:SECRET@db/prod");
    // A URL nested past `max_nested_url_depth` hides whole.
    try expectDisplay(
        "https://a.example/?n=https://b.example/?n=https://c.example/?n=https://d.example/?n=[redacted]",
        "https://a.example/?n=https://b.example/?n=https://c.example/?n=https://d.example/?n=https://e.example/x",
    );
    // Normal nested URLs show as written.
    for ([_][]const u8{
        "https://example.com/p?next=https://other.com/docs?q=zig&page=2",
        "https://example.com/p#https://other.com/x",
        "https://example.com/login?redirect=http://localhost:3000/cb",
        "https://example.com/p?q=see+https://other.com/a",
    }) |url| try expectDisplay(url, url);
    try expectStableDisplay("https://example.com/p?next=https://user:tok_test_N9@other.com/x#https://u:p@o.com/?n=https://u:p@d.com/");
}

test "url_reader shows a URL inside the path by its own rule, and hides only that part when it does not read" {
    try expectDisplay("https://example.com/r/https://[redacted]@other.com/x", "https://example.com/r/https://user:tok_test_P1@other.com/x");
    try expectDisplay("https://example.com/r/HTTP://[redacted]@other.com", "https://example.com/r/HTTP://user:tok_test_P2@other.com");
    // The nested URL's query is the outer query, so its credentials hide by the outer rule.
    try expectDisplay(
        "https://example.com/r/https://[redacted]@other.com/cb?token=[redacted]",
        "https://example.com/r/https://user:tok_test_P3@other.com/cb?token=tok_test_P4",
    );
    // A nested URL that does not read hides from its scheme to the end of the path; the rest shows.
    try expectDisplay("https://example.com/r/[redacted]?q=zig", "https://example.com/r/https://user:pw@host:tok_test_P5/x?q=zig");
    try expectDisplay("https://example.com/files/[redacted]#top", "https://example.com/files/s3://user:tok_test_P6@bucket/key#top");
    try expectDisplay(
        "https://a.example/r/https://b.example/r/https://c.example/r/https://d.example/r/[redacted]",
        "https://a.example/r/https://b.example/r/https://c.example/r/https://d.example/r/https://e.example/x",
    );
    for ([_][]const u8{
        "https://web.archive.org/web/2020/https://example.com/docs",
        "https://example.com/r/http://localhost:3000/cb?q=zig",
    }) |url| try expectDisplay(url, url);
    try expectStableDisplay("https://example.com/r/https://user:tok_test_P7@other.com/x/https://u:p@o.com:x/y");
}

test "url_reader hides the value of every key that maskSecrets hides" {
    try expectDisplay("https://example.com/p?DATABASE_URL=[redacted]&a=1", "https://example.com/p?DATABASE_URL=prod-db&a=1");
    try expectDisplay("https://example.com/p?a=1;database_url=[redacted]", "https://example.com/p?a=1;database_url=prod-db");
    try expectDisplay("https://example.com/p#x;passwd=[redacted]", "https://example.com/p#x;passwd=hunter2");
}

test "url_reader hides a URL whose name host holds a sub-delim, such as a URL joined to the next one by `;` or `,`" {
    // Read as a host, `a.com;b=https` would leave the next URL's user info in the path.
    try expectDisplay("https://example.com/p?a=[redacted]", "https://example.com/p?a=https://a.com;token=tok_test_REG1");
    try expectDisplay("https://example.com/p?a=[redacted]", "https://example.com/p?a=https://a.com;b=https://user:tok_test_ADV1@b.com/y");
    try expectDisplay("https://example.com/p?list=[redacted]", "https://example.com/p?list=https://a.com,https://user:tok_test_ADV2@b.com/y");
    try expectDisplay("https://example.com/p?a=[redacted]", "https://example.com/p?a=https://a.com;DATABASE_URL=postgres://user:tok_test_ADV3@db/prod");
    try expectDisplay("https://example.com/r/[redacted]", "https://example.com/r/https://a.com,https://user:tok_test_ADV6@b.com/x");
    try expectDisplay("[redacted URL]", "https://a.com;b=https://user:tok_test_ADV7@b.com/y");
    inline for ("!$&'()*+,;=") |byte| {
        try std.testing.expect(read("https://a" ++ [_]u8{byte} ++ "b.com/x") == .unreadable);
        try std.testing.expect(read("https://user@a" ++ [_]u8{byte} ++ "b.com:443/x") == .unreadable);
    }
}

test "url_reader hides the value of a credential `;` parameter in the path of a nested URL" {
    try expectDisplay("https://example.com/p?a=https://a.com/x;token=[redacted]", "https://example.com/p?a=https://a.com/x;token=tok_test_REG2");
    try expectDisplay("https://example.com/p?a=https://a.com/x;token=[redacted]&q=zig", "https://example.com/p?a=https://a.com/x;token=tok_test_P8/y&q=zig");
    try expectDisplay("https://example.com/r/https://a.com/x;v=1;Api_Key=[redacted]?q=zig", "https://example.com/r/https://a.com/x;v=1;Api_Key=tok_test_P9/y?q=zig");
    try expectDisplay("https://example.com/p#https://a.com/x;%74oken=[redacted]", "https://example.com/p#https://a.com/x;%74oken=tok_test_P10");
    // A parameter that names no credential shows, and so does a parameter in
    // the path of the URL itself, which is not nested (design 3.3).
    for ([_][]const u8{
        "https://example.com/p?a=https://a.com/x;v=1&b=2",
        "https://example.com/r/https://a.com/x;type=a;v=1/y?q=zig",
        "https://example.com/p?a=https://a.com/token=x",
        "https://example.com/x;token=y",
    }) |url| try expectDisplay(url, url);
}

test "url_reader reads a nested URL's authority past a `&`, so user info that holds one stays hidden" {
    try expectDisplay("https://example.com/p?next=https://[redacted]@other.com/x", "https://example.com/p?next=https://user:1234&tok_test_ADV4@other.com/x");
    try expectDisplay("https://example.com/p#https://[redacted]@other.com/x", "https://example.com/p#https://user:pw&tok_test_ADV5@other.com/x");
    try expectDisplay(
        "https://example.com/p?next=https://[redacted]@other.com/x&token=[redacted]&q=zig",
        "https://example.com/p?next=https://u:p&tok_test_A1&x@other.com/x&token=tok_test_A2&q=zig",
    );
    // A `&` after nested text that does not read can also be inside its
    // authority, so the nested URL hides to the end of that authority.
    try expectDisplay("https://example.com/p#[redacted]", "https://example.com/p#https://user:pw&tok_test_A3?@other.com/x");
    try expectDisplay("https://example.com/p?next=[redacted]&q=zig", "https://example.com/p?next=https://user:pw&tok_test_A4?x&q=zig");
    // The `&` is checked against the last nested URL before it, also after a
    // segment grew past an earlier one.
    try expectDisplay(
        "https://example.com/p?a=https://x.com/r/https://[redacted]@o.com/y",
        "https://example.com/p?a=https://x.com/r/https://u:p&tok_test_A5@o.com/y",
    );
    try expectDisplay(
        "https://example.com/p#[redacted]",
        "https://example.com/p#https://o.com;token=tok_test_A6 &k=v@&xhttps://user:pw&tok_test_A7?@other.com/x",
    );
    // An `@` later in the query, before any `/`, `?` or `#`, also ends such an
    // authority, so the text before it hides, and so does the rest of an
    // authority after nested text that does not read: more than must, never less.
    try expectDisplay("https://example.com/p?next=https://[redacted]@x.com", "https://example.com/p?next=https://a.com&email=me@x.com");
    try expectDisplay("https://example.com/p?a=[redacted]", "https://example.com/p?a=https://a.com;b=1&c=2");
    // With no `@` in the authority, the `&` splits as before.
    for ([_][]const u8{
        "https://example.com/p?next=https://a.com&q=zig",
        "https://example.com/p?next=https://a.com/x&email=me@x.com",
        "https://example.com/p?q=zig&email=me@x.com",
    }) |url| try expectDisplay(url, url);
}

test "maskSecretsKeepingShownUrls shows no secret of a URL joined by `;` or `,`, of a nested path parameter, or of nested user info that holds a `&`" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    inline for ([_][]const u8{
        "https://example.com/p?a=https://a.com;token=tok_test_REG1",
        "https://example.com/p?a=https://a.com/x;token=tok_test_REG2",
        "https://example.com/p?a=https://a.com;b=https://user:tok_test_ADV1@b.com/y",
        "https://example.com/p?list=https://a.com,https://user:tok_test_ADV2@b.com/y",
        "https://example.com/p?a=https://a.com;DATABASE_URL=postgres://user:tok_test_ADV3@db/prod",
        "https://example.com/p?next=https://user:1234&tok_test_ADV4@other.com/x",
        "https://example.com/p#https://user:pw&tok_test_ADV5@other.com/x",
        "https://example.com/r/https://a.com,https://user:tok_test_ADV6@b.com/x",
        "https://a.com;b=https://user:tok_test_ADV7@b.com/y",
    }) |url| {
        errdefer std.debug.print("url: {s}\n", .{url});
        for ([_][]const u8{ url, "{\"url\":\"" ++ url ++ "\"}", "see " ++ url ++ " now" }) |text| {
            try std.testing.expect(std.mem.find(u8, try maskSecretsKeepingShownUrls(arena, text), "tok_test_") == null);
        }
        // The shown URL stays whole.
        const shown = try displayAlloc(arena, url);
        try std.testing.expectEqualStrings(shown, try maskSecretsKeepingShownUrls(arena, shown));
    }
}

test "url_reader hides a URL whose name host holds a byte that no host name holds, such as a URL joined to the next one by `}` or `_`" {
    // Read as a host, `a.com}https` would leave the next URL's user info in the path.
    try expectDisplay("[redacted URL]", "https://a.com}https://user:tok_test_BYP1@b.com/y");
    inline for ("}{\"_~`") |byte| {
        const joined = "https://a.com" ++ [_]u8{byte} ++ "https://user:tok_test_J1@b.com/y";
        try expectDisplay("[redacted URL]", joined);
        try expectDisplay("https://example.com/p?a=[redacted]", "https://example.com/p?a=" ++ joined);
        try expectDisplay("https://example.com/r/[redacted]", "https://example.com/r/" ++ joined);
    }
    // A name host reads only when each byte is one `url_policy` allows in a
    // host name (T1). `/`, `?`, `#`, `@` and `:` end the host or come before it.
    var byte: u8 = '!';
    while (byte <= '~') : (byte += 1) {
        if (std.mem.findScalar(u8, "/?#@:", byte) != null) continue;
        const text = [_]u8{ 'h', 't', 't', 'p', 's', ':', '/', '/', 'a', byte, 'b', '.', 'c', 'o', 'm', '/', 'x' };
        errdefer std.debug.print("host byte: {c}\n", .{byte});
        try std.testing.expectEqual(std.ascii.isAlphanumeric(byte) or byte == '-' or byte == '.', read(&text) == .url);
    }
}

test "url_reader hides a path that starts with `//` when an `@` follows, where an empty port or a port before `//` leaves another URL's user info" {
    try expectDisplay("http://https:/[redacted]", "http://https://user:tok_test_BYP7@b.com/y");
    try expectDisplay("https://a.com-https:/[redacted]", "https://a.com-https://user:tok_test_BYP8@b.com/y");
    try expectDisplay("https://[::1]:/[redacted]", "https://[::1]://user:tok_test_BYP9@b.com/y");
    try expectDisplay("https://example.com/p?a=http://https:/[redacted]", "https://example.com/p?a=http://https://user:tok_test_BYP10@b.com/y");
    try expectDisplay("https://example.com/p?a=https://a.com-https:/[redacted]", "https://example.com/p?a=https://a.com-https://user:tok_test_BYP11@b.com/y");
    try expectDisplay("https://example.com/r/https://a.com-https:/[redacted]", "https://example.com/r/https://a.com-https://user:tok_test_BYP12@b.com/y");
    // A port before the `//` leaves the same path.
    try expectDisplay("https://a.com:443/[redacted]", "https://a.com:443//user:tok_test_RP1@b.com/y");
    try expectDisplay("https://[::1]:443/[redacted]", "https://[::1]:443//user:tok_test_RP2@b.com/y");
    // User info can run past a `?` or a `#`, so the query and the fragment hide too.
    try expectDisplay("https://a.com/[redacted]", "https://a.com//user:pw?tok_test_RP3@b.com/y");
    try expectDisplay("https://a.com/[redacted]", "https://a.com//user:pw#tok_test_RP4@b.com/y");
    // A credential parameter in a nested `//` path hides all of it, so the `/`
    // after the hidden value never goes and a second display gives the same text.
    const joined_parameter = "https://example.com/p?next=http://a.comhttps://other.com%3Btoken=tok_test_RP5/&v=1";
    try expectDisplay("https://example.com/p?next=http://a.comhttps:/[redacted]&v=1", joined_parameter);
    try expectStableDisplay(joined_parameter);
    // With no `@`, a `//` path that would not show as written as a nested URL
    // hides too: a host that does not read, a port that is not a number, a
    // known token in its authority, and a credential parameter, also in the
    // URL itself.
    try expectDisplay("http://a.com-hTtP:/[redacted]", "http://a.com-hTtP://other.com;token=tok_test_RP6");
    try expectDisplay("http://https:/[redacted]", "http://https://host:tok_test_RP7/x");
    try expectDisplay("http://https:/[redacted]", "http://https://other.com/x;token=tok_test_RP8");
    try expectDisplay("https://example.com/[redacted]", "https://example.com//sk-" ++ fake_api_key_body ++ "/x");
    try expectStableDisplay("https://example.com//sk-" ++ fake_api_key_body ++ "/x");
    // A URL nested inside the authority shows by its own rule, which can hide
    // part of that authority, so all of the path hides.
    for ([_][2][]const u8{
        .{ "https://ttps:/[redacted]", "https://ttps://https://user:pas" },
        .{ "https://example.com/[redacted]", "https://example.com//a.https://user:pas" },
    }) |case| {
        try expectDisplay(case[0], case[1]);
        try expectStableDisplay(case[1]);
    }
    // An empty port before anything but `//`, a `//` later in the path, and a
    // leading `//` with no `@` after it, which holds no user info, show as written.
    for ([_][]const u8{
        "https://host:/x",
        "https://example.com:#x?y",
        "https://example.com/a//b/",
        "https://web.archive.org/web/2020/https://example.com/docs",
        "https://example.com//docs?page=2",
        "https://example.com//docs#top",
        "https://example.com:8443//docs/v1/x;v=1?q=zig",
        "https://example.com//docs/https://other.com/x",
    }) |url| try expectDisplay(url, url);
}

test "url_reader hides the value of a credential parameter after a `%3B` in the path of a nested URL" {
    try expectDisplay("https://example.com/p?a=https://a.com/x%3Btoken=[redacted]", "https://example.com/p?a=https://a.com/x%3Btoken=tok_test_BYP13");
    try expectDisplay("https://example.com/r/https://a.com/x%3bApi_Key=[redacted]?q=zig", "https://example.com/r/https://a.com/x%3bApi_Key=tok_test_P11/y?q=zig");
    // A `%3B` inside a credential key's name leaves the whole name a key, so a
    // value with no known token shape stays hidden after it.
    try expectDisplay("https://example.com/p?a=https://a.com/x;access_token%3Bv=[redacted]", "https://example.com/p?a=https://a.com/x;access_token%3Bv=opaque_value_42");
    try expectDisplay("https://example.com/r/https://a.com/x;session_token%3bv=[redacted]?q=zig", "https://example.com/r/https://a.com/x;session_token%3bv=opaque_value_42/y?q=zig");
    // As after a `;`, a parameter that names no credential shows, and so does
    // the path of the URL itself (design 3.3).
    for ([_][]const u8{
        "https://example.com/p?a=https://a.com/x%3Bv=1&b=2",
        "https://example.com/p?a=https://a.com/x;a%3Bv=1&b=2",
        "https://example.com/x%3Btoken=y",
    }) |url| try expectDisplay(url, url);
}

test "url_reader hides nested user info that a `&` cuts after a numeric password, when an `@` follows past the authority" {
    try expectDisplay("https://example.com/p#[redacted]", "https://example.com/p#https://user:1234&tok_test_BYP14?@other.com/x");
    try expectDisplay("https://example.com/p?next=[redacted]&q=zig", "https://example.com/p?next=https://user:1234&tok_test_F3A/@other.com/x&q=zig");
    // An `@` in the fragment can end user info that a `&` in the query cuts.
    try expectDisplay("https://example.com/p?next=[redacted]#@other.com/x", "https://example.com/p?next=https://user:1234&tok_test_F3B#@other.com/x");
    // With no `@` after the `&`, it splits as before.
    for ([_][]const u8{
        "https://example.com/p?next=https://a.com&q=zig#section",
        "https://example.com/p?next=https://a.com:8080&q=zig/x",
    }) |url| try expectDisplay(url, url);
}

test "url_reader hides nested user info that a `&` cuts, up to an `@` in the fragment or the last `@` after it" {
    // User info that a `&` cuts can run past a `/` or `?` in the query to an
    // `@` in the fragment, so the rest of the query hides with it.
    try expectDisplay("https://example.com/p?next=[redacted]#@other.com/x", "https://example.com/p?next=https://user:1234&a/b&tok_test_LEAK1#@other.com/x");
    try expectDisplay("https://example.com/p?next=[redacted]#@other.com/x", "https://example.com/p?next=https://user:1234&a?b&tok_test_LEAK2#@other.com/x");
    try expectDisplay("https://example.com/p?next=[redacted]#@other.com/x", "https://example.com/p?next=https://user:pw&a/b&tok_test_LEAK3#@other.com/x");
    try expectDisplay("https://example.com/p?next=[redacted]#@other.com/x", "https://example.com/p?next=HTTPS://user:1234&a/b&tok_test_LEAK4&q=zig#@other.com/x");
    // It can also run past an earlier `@` to the last one.
    try expectDisplay("https://example.com/p?next=[redacted]", "https://example.com/p?next=https://user:1234&a@/b&tok_test_LEAK5@other.com/x");
    try expectDisplay("https://example.com/p?next=[redacted]", "https://example.com/p?next=https://user:1234&a@?b&tok_test_LEAK6@other.com/x");
    try expectDisplay("https://example.com/p#[redacted]", "https://example.com/p#https://user:1234&a@/b&tok_test_LEAK7@other.com/x");
    try expectDisplay("https://example.com/p?next=[redacted]&q=zig", "https://example.com/p?next=https://user:1234&a@/b&tok_test_LEAK8@other.com/x&q=zig");
    // A `%40` is no `@`: before the last `@` the nested URL hides as one, and
    // in the fragment it ends no user info, so the `&` splits as before.
    try expectDisplay("https://example.com/p?next=[redacted]", "https://example.com/p?next=https://user:1234&a%40/b&tok_test_LEAK9@other.com/x");
    // A nested authority that reads ends the segment after it as before, so
    // a credential key after it hides its value and does not show as its path.
    try expectDisplay(
        "https://example.com/p?next=https://[redacted]@other.com/x&token=[redacted]&e=me@y.com",
        "https://example.com/p?next=https://user:pw&tok_test_R1@other.com/x&token=tok_test_R2&e=me@y.com",
    );
    try expectDisplay(
        "https://example.com/p?next=https://[redacted]@other.com/x&%74oken=[redacted]#@other.com/x",
        "https://example.com/p?next=https://user:pw&tok_test_R3[@other.com/x&%74oken=tok_test_R4#@other.com/x",
    );
    // With no `&` inside the nested authority, every `&` splits as before.
    for ([_][]const u8{
        "https://example.com/p?next=https://user:1234&a/b&q=zig#%40other.com/x",
        "https://example.com/p?next=https://a.com/x&q=zig#@other.com/x",
        "https://example.com/p?next=https://a.com/x&email=me@x.com&cc=you@y.com",
    }) |url| try expectDisplay(url, url);
}

test "url_reader hides open nested user info across path, query and fragment boundaries" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const cases = [_][2][]const u8{
        .{ "https://h/?next=[redacted]#[redacted]@other.com", "https://h/?next=http://user:pw#frag@other.com" },
        .{ "https://h/?next=[redacted]#[redacted]@o.com/x", "https://h/?next=http://user:1234#tok_test_F@o.com/x" },
        .{ "https://h/?next=[redacted]#@o.com/x", "https://h/?next=http://user:pw#@o.com/x" },
        .{ "https://h/?next=[redacted]#[redacted]@", "https://h/?next=http://user:pw#tok_test_F@" },
        .{ "https://h/?next=[redacted]#[redacted]@o.com/x&token=[redacted]&q=1", "https://h/?next=http://user:pw#a@b&c@o.com/x&token=tok_test_T&q=1" },
        .{ "https://h/?next=[redacted]#[redacted]@token=[redacted]", "https://h/?next=http://user:pw#tok_test_F@token=tok_test_T" },
        .{ "https://h/?next=[redacted]#[redacted]@o.com", "https://h/?next=https://user:pw/x&tok_test_1#tok_test_F@o.com" },
        .{ "https://h/?next=[redacted]#[redacted]@o.com", "https://h/?next=https://user:pw/r/https://a.com/x&tok_test_1#tok_test_F@o.com" },
        .{ "https://h/?token=[redacted]#[redacted]@o.com", "https://h/?token=http://user:pw#tok_test_F@o.com" },
        .{ "https://h/?token=[redacted]#e=a@b.com", "https://h/?token=https://a.com/x#e=a@b.com" },
        .{ "https://h/?v=[redacted]#[redacted]@o.com", "https://h/?v=ghp_" ++ fake_github_token_body ++ ",https://user:1234#tok_test_F@o.com" },
        .{ "https://h/?next=https://a.com/x;token=[redacted]#[redacted]@o.com", "https://h/?next=https://a.com/x;token=https://user:1234#tok_test_F@o.com" },
        .{ "https://h/r/https://a.com/x;token=[redacted]", "https://h/r/https://a.com/x;token=https://user:1234?tok_test_Q@o.com" },
        .{ "https://h/?a=https://b.com:443/[redacted]&q=zig", "https://h/?a=https://b.com:443//user:1234&tok_test_1@o.com&q=zig" },
        .{ "https://h/?a=https://b.com:443/[redacted]", "https://h/?a=https://b.com:443//user:1234&tok_test_1@o.com" },
        .{ "https://h/?a=https://b.com:443/[redacted]#[redacted]@o.com", "https://h/?a=https://b.com:443//user:1234#tok_test_F@o.com" },
        .{ "https://ex.com/#a=https://b.com/p?x=https://c.com/[redacted]", "https://ex.com/#a=https://b.com/p?x=https://c.com//u:1#y@tok_test_S1&tok_test_S2@f.com" },
        .{ "https://h/?next=[redacted]", "https://h/?next=https://user:1234?x=tok_test_Q@o.com" },
        .{ "https://h/?a=[redacted]", "https://h/?a=https://u:1?b=1&c=https://v:2@d.com:bad&tok_test_L" },
        .{ "https://h/#next=[redacted]", "https://h/#next=https://user:1234#tok_test_F@o.com" },
        .{ "https://h/r/[redacted]", "https://h/r/http://user:pw&a?b&tok_test_P@other.com/x" },
        .{ "https://h/r/[redacted]", "https://h/r/https://user:pw?tok_test_P@o.com" },
        .{ "https://h/r/[redacted]", "https://h/r/https://user:1234?x=tok_test_P@o.com" },
        .{ "https://h/r/[redacted]", "https://h/r/https://user:pw#tok_test_F@o.com" },
        .{ "https://h/r/https://a.com/r/[redacted]", "https://h/r/https://a.com/r/https://user:1234 ?tok_test_1@o.com" },
        .{ "https://h/?next=https://b.com:443/[redacted]", "https://h/?next=https://b.com:443//user:1234 &tok_test_1@o.com" },
        .{ "https://h/r/https://a.com/r/https://b.com/r/https://c.com/r/[redacted]", "https://h/r/https://a.com/r/https://b.com/r/https://c.com/r/https://d.com/x?tok_test_D@o.com" },
        .{ "https://h/?next=[redacted]#@" ++ text_utils.repeat("k", 256) ++ "=[redacted]", "https://h/?next=http://user:pw#@" ++ text_utils.repeat("k", 256) ++ "=1" },
        .{ "https://h/?next=[redacted]#[redacted]@" ++ text_utils.repeat("k", 246) ++ "=[redacted]", "https://h/?next=http://user:pw#x@" ++ text_utils.repeat("k", 246) ++ "=1" },
        .{ "https://h/?next=[redacted]#[redacted]@" ++ text_utils.repeat("k", 245) ++ "=1", "https://h/?next=http://user:pw#x@" ++ text_utils.repeat("k", 245) ++ "=1" },
        .{ "https://h/r/https://a.com/p?email=a@b.com", "https://h/r/https://a.com/p?email=a@b.com" },
        .{ "https://h/?next=https://a.com#section", "https://h/?next=https://a.com#section" },
        .{ "https://h/?next=https://a.com/x#section@1", "https://h/?next=https://a.com/x#section@1" },
        .{ "https://h/r/[redacted]", "https://h/r/https://a.com?email=a@b.com" },
        .{ "https://h/?next=[redacted]#[redacted]@1", "https://h/?next=https://a.com#section@1" },
        .{ "https://h/?db=[redacted]", "https://h/?db=postgres://u:p/prod&email=a@b.com" },
        .{ "https://h/?next=[redacted]", "https://h/?next=https://a.com?email=a@b.com" },
    };
    for (cases) |case| {
        try expectDisplay(case[0], case[1]);
        try expectStableDisplay(case[1]);
        try std.testing.expectEqualStrings(case[0], try maskSecretsKeepingShownUrls(arena, case[0]));
    }
}

test "url_reader nested masking keeps laws on seeded random inputs" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var prng = std.Random.DefaultPrng.init(0x2026_1228);
    const rng = prng.random();
    const places = [_][]const u8{ "/r/", "/?next=", "/?token=", "/#next=" };
    const heads = [_][]const u8{ "http://user:1234", "https://a.com/x;token=https://user:1234", "https://user:pw", "https://b.com:443//user:1234" };
    const breaks = [_][]const u8{ "", "&", "?", "#", "/r/" };
    const mids = [_][]const u8{ "", "&a=1&", "#tok_test_F", "?x=1&", " " };
    const tails = [_][]const u8{ "", "&q=1", "#s", " " };
    for (0..2000) |_| {
        _ = arena_state.reset(.retain_capacity);
        const arena = arena_state.allocator();
        const hi = rng.uintLessThan(usize, heads.len);
        const has_at = rng.boolean();
        const input = try std.fmt.allocPrint(arena, "https://h{s}{s}{s}{s}{s}{s}{s}", .{ places[rng.uintLessThan(usize, 4)], heads[hi], if (rng.boolean()) " " else "", breaks[rng.uintLessThan(usize, if (hi < 2) 4 else 5)], if (has_at) "tok_test_P" else "plain", if (has_at) mids[rng.uintLessThan(usize, 5)] else "", if (has_at) "@o.com/x" else tails[rng.uintLessThan(usize, 4)] });
        const shown = try displayAlloc(arena, input);
        if (has_at) try std.testing.expect(std.mem.find(u8, shown, "tok_test_") == null);
        for (shown) |b| try std.testing.expect(b >= 0x20 and b != 0x7f);
        try std.testing.expect(shown.len <= input.len + std.mem.count(u8, shown, redacted_text) * redacted_text.len);
        try std.testing.expectEqualStrings(shown, try displayAlloc(arena, shown));
        try std.testing.expectEqualStrings(shown, try maskSecretsKeepingShownUrls(arena, shown));
    }
}

test "url_reader helpers report open-authority state and segment boundaries" {
    var d: std.Io.Writer.Discarding = .init(&.{});
    var buf: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer buf.deinit();
    const eq = std.testing.expectEqual;
    for ([_]struct { []const u8, bool, usize, bool }{ .{ "https://h/r/https://user:1234", true, 1, true }, .{ "https://h/r/https://user:1234", false, 1, false }, .{ "https://h/r/https://a.com/x", true, 1, false }, .{ "https://h/r/https://user:1234?tok@o.com", false, 0, false }, .{ "https://h/?a=https://user:1234#tok@o.com", false, 0, false }, .{ "https://b.com:443//user:pw@o.com", false, 0, false }, .{ "https://a.com/x?n=https://user:1234", true, 1, true }, .{ "https://a.com/x#n=https://user:1234", true, 1, true } }) |c| try eq(c[3], try writeDisplayAt(&d.writer, c[0], c[1], c[2]));
    try eq(true, try writeDisplayAt(&buf.writer, "https://a.com/x?n=https://user:1234#tok_F@tok_MID", true, 1));
    try eq(@as(?usize, null), std.mem.find(u8, buf.written(), "tok_MID"));
    const s1 = "a=https://u:1?b=1&c=https://v:2@d.com:bad&tok";
    var scan: PairsScan = .{};
    try eq(@as(usize, 17), segmentEnd(s1, 0, 0, false, &scan));
    try eq(s1.len, segmentEnd(s1, 18, 31, false, &scan));
    for ([_]struct { []const u8, bool, usize }{ .{ "a=https://x.com/r/https://u:p&tok@o.com/y&q=1", false, 41 }, .{ "next=https://user:1234&a/b&tok", true, 26 } }) |c| {
        var sc: PairsScan = .{};
        try eq(c[2], segmentEnd(c[0], 0, 0, c[1], &sc));
    }
    for ([_]struct { []const u8, bool, bool }{ .{ "next=https://user:1234&a/b&tok", true, true }, .{ "a=https://user:1234?x=1&b@o.com", false, false } }) |c| try eq(c[2], try writePairs(&d.writer, c[0], c[1], 0, max_compared_key_bytes));
    try expectDisplay("https://example.com/p?e=a@b.com&a=https://user:1234?x=1&q=zig", "https://example.com/p?e=a@b.com&a=https://user:1234?x=1&q=zig");
    buf.clearRetainingCapacity();
    try eq(true, try writeNestedUrl(&buf.writer, "https://a.com/r/https://user:1234 ", true, 0));
    try std.testing.expectEqualStrings("https://a.com/r/[redacted]", buf.written());
    for ([_]struct { []const u8, bool, usize, bool }{ .{ "https://user:1234", true, max_nested_url_depth, true }, .{ "https://a.com?x=1@o.com", false, 0, false }, .{ "https://a.com?x=1@o.com", true, 0, true } }) |c| try eq(c[3], try writeNestedUrl(&d.writer, c[0], c[1], c[2]));
}

test "url_reader reads a query of many `@`, `&` and nested URLs in linear time" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // Each piece puts a `&` inside a nested authority, with or without an
    // `@` after it, in the query or in the fragment. Reading each segment's
    // text again from its start would cost seconds here; reading it once
    // costs milliseconds.
    const max_elapsed_ms = 2000;
    const piece_count = 5000;
    for ([_][]const u8{ "&a=https://u:1&x@/b", "&a=https://u:1&x/b", "&a=https://u:x&y/", "@", "&", "&https://u:1&@?" }) |piece| {
        for ([_][]const u8{ "", "#@" }) |fragment| {
            var text: std.ArrayList(u8) = .empty;
            try text.appendSlice(arena, "https://example.com/p?next=https://user:1234&b");
            for (0..piece_count) |_| try text.appendSlice(arena, piece);
            try text.appendSlice(arena, fragment);
            const started = std.Io.Timestamp.now(std.testing.io, .awake);
            const shown = try displayAlloc(arena, text.items);
            try std.testing.expectEqualStrings(shown, try displayAlloc(arena, shown));
            try std.testing.expect(started.untilNow(std.testing.io, .awake).toMilliseconds() < max_elapsed_ms);
        }
    }
}

test "maskSecretsKeepingShownUrls shows no secret of a URL joined by a byte no host name holds, a path that starts with `//`, a `%3B` parameter, or a `&` after a numeric password" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    inline for ([_][]const u8{
        "https://a.com}https://user:tok_test_BYP1@b.com/y",
        "https://example.com/p?a=https://a.com}https://user:tok_test_BYP2@b.com/y",
        "https://example.com/p?a=https://a.com_https://user:tok_test_BYP4@b.com/y",
        "https://example.com/p?a=https://a.com~https://user:tok_test_BYP5@b.com/y",
        "http://https://user:tok_test_BYP7@b.com/y",
        "https://a.com-https://user:tok_test_BYP8@b.com/y",
        "https://[::1]://user:tok_test_BYP9@b.com/y",
        "https://example.com/p?a=http://https://user:tok_test_BYP10@b.com/y",
        "https://example.com/r/https://a.com-https://user:tok_test_BYP12@b.com/y",
        "https://example.com/p?a=https://a.com/x%3Btoken=tok_test_BYP13",
        "https://example.com/p#https://user:1234&tok_test_BYP14?@other.com/x",
        "https://a.com:443//user:tok_test_RP1@b.com/y",
        "https://example.com/p?next=https://user:1234&a/b&tok_test_LEAK1#@other.com/x",
        "https://example.com/p?next=https://user:1234&a?b&tok_test_LEAK2#@other.com/x",
        "https://example.com/p?next=https://user:pw&a/b&tok_test_LEAK3#@other.com/x",
        "https://example.com/p?next=https://user:1234&a@/b&tok_test_LEAK5@other.com/x",
        "https://example.com/p?next=https://user:1234&a@?b&tok_test_LEAK6@other.com/x",
    }) |url| {
        errdefer std.debug.print("url: {s}\n", .{url});
        // The URL as written never stays as if shown: it is masked as
        // `maskSecrets` masks free text, whose own rule finds
        // user info only after an `https://` and before any `/`, `?` or `#`.
        for ([_][]const u8{ url, "{\"url\":\"" ++ url ++ "\"}", "see " ++ url ++ " now" }) |text| {
            try std.testing.expectEqualStrings(try text_utils.maskSecrets(arena, text), try maskSecretsKeepingShownUrls(arena, text));
        }
        // The shown URL holds no secret and stays whole.
        const shown = try displayAlloc(arena, url);
        try std.testing.expect(std.mem.find(u8, shown, "tok_test_") == null);
        try std.testing.expectEqualStrings(shown, try maskSecretsKeepingShownUrls(arena, shown));
    }
}

test "maskSecretsKeepingShownUrls masks a URL that is the value of a sensitive assignment as maskSecrets does" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for ([_][]const u8{
        "API_KEY=https://example.com/secret",
        "{\"note\":\"API_KEY=https://example.com/secret\"}",
        "run DATABASE_URL=https://db.example/prod now",
        "PASSWORD=\"x https://example.com/secret\"",
    }) |text| {
        const masked = try maskSecretsKeepingShownUrls(arena, text);
        try std.testing.expectEqualStrings(try text_utils.maskSecrets(arena, text), masked);
        try std.testing.expect(std.mem.find(u8, masked, "example") == null);
    }
    // A shown URL after an assignment that is not sensitive stays whole.
    const plain = "NEXT=https://example.com/p?token=[redacted]&b=1";
    try std.testing.expectEqualStrings(plain, try maskSecretsKeepingShownUrls(arena, plain));
}

test "maskSecretsKeepingShownUrls masks a key or a URL credential that a cut marker ends" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const shown = "https://example.com/p?a&token=[redacted]&b=1";
    for ([_]struct { text: []const u8, secret: []const u8 }{
        .{ .text = "web_fetch failed: key ghp_SplitSecret123456... was rejected", .secret = "ghp_Sp" },
        .{ .text = "fetched " ++ shown ++ " then key ghp_SplitSecret123456\u{2026} failed", .secret = "ghp_Sp" },
        .{ .text = "key sk-proj-abc... then " ++ shown, .secret = "sk-proj" },
        .{ .text = "fetch https://alice:S3cretPass... failed", .secret = "S3cret" },
    }) |case| {
        const masked = try maskSecretsKeepingShownUrls(arena, case.text);
        try std.testing.expect(std.mem.find(u8, masked, case.secret) == null);
        try std.testing.expect(std.mem.find(u8, masked, "[redacted]") != null);
        if (std.mem.find(u8, case.text, shown) != null) try std.testing.expect(std.mem.find(u8, masked, shown) != null);
    }
}

test "a URL shows a key that a cut marker ends as it shows a whole one, and no surface keeps the key" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for ([_]struct { url: []const u8, shown: []const u8, secret: []const u8 }{
        .{ .url = "https://example.com/hooks/ghp_SplitSecret123456...", .shown = "https://example.com/hooks/[redacted]", .secret = "SplitSecret" },
        .{ .url = "https://example.com/p?x=sk-proj-abc...", .shown = "https://example.com/p?x=[redacted]", .secret = "sk-proj" },
        .{ .url = "https://example.com/p?token=[redacted]&x=ghp_SplitSecret123456...", .shown = "https://example.com/p?token=[redacted]&x=[redacted]", .secret = "SplitSecret" },
        .{ .url = "https://example.com/p#ghp_SplitSecret123456\u{2026}", .shown = "https://example.com/p#[redacted]", .secret = "SplitSecret" },
        .{ .url = "https://example.com/r?next=https://sk-proj-abc.../x", .shown = "https://example.com/r?next=[redacted]", .secret = "sk-proj" },
    }) |case| {
        const shown = try displayAlloc(arena, case.url);
        try std.testing.expectEqualStrings(case.shown, shown);
        try std.testing.expectEqualStrings(shown, try displayAlloc(arena, shown));

        const text = try std.mem.concat(arena, u8, &.{ "web_fetch failed: ", case.url, " rejected" });
        const masked = try maskSecretsKeepingShownUrls(arena, text);
        try std.testing.expect(std.mem.find(u8, masked, case.secret) == null);
        try std.testing.expect(std.mem.startsWith(u8, masked, "web_fetch failed: https://example.com/"));
    }
}

test "a URL whose host holds a key, whole or ended by a cut marker, shows as a redacted URL, and no surface keeps the key" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for ([_]struct { url: []const u8, secret: []const u8 }{
        .{ .url = "https://sk-proj-abc.../x", .secret = "sk-proj" },
        .{ .url = "https://ghp_SplitSecret123456\u{2026}/x?q=1", .secret = "SplitSecret" },
        .{ .url = "https://ghp_" ++ text_utils.repeat("A", 36) ++ ".example.com:8443/x", .secret = "AAAAAAAA" },
        // A key in a later label, or one that a `.` ends, is found in its own
        // label, also when the host was lowered, as web_fetch shows it.
        .{ .url = "https://api.sk-proj-abc.../v1", .secret = "sk-proj" },
        .{ .url = "https://AKIAIOSFODNN7EXAMPLE.example.com/v1", .secret = "IOSFODNN7" },
        .{ .url = "https://akiaiosfodnn7example.invalid:443/x", .secret = "iosfodnn7" },
        .{ .url = "https://api.sk-proj-abcdefghijklmnopqrstuvwxyz0123.example.com/v1", .secret = "sk-proj" },
        .{ .url = "https://a.b.AKIAIOSFODNN7EXAMPLE:8443/v1", .secret = "IOSFODNN7" },
        // A Google access token's body holds dots, so it runs across labels.
        .{ .url = "https://ya29.a0AfBfakeAccessToken0123456789.example.com/x", .secret = "fakeAccess" },
        .{ .url = "https://api.ya29.c.a0AfBfakeAccessToken0123456789/x", .secret = "fakeAccess" },
        .{ .url = "https://api.ya29.a0AfBfake...", .secret = "a0AfB" },
        // A host's case does not matter, and web_fetch shows it lowered.
        .{ .url = "https://aizasydfake0fake1fake2fake3fake4fake56.invalid/x", .secret = "fake0fake1" },
        .{ .url = "https://ya29.aafbfakeaccesstokenabcdefgh.invalid/x", .secret = "fakeaccess" },
        .{ .url = "https://YA29.a0AfBfakeAccessToken0123456789.example.com/v1", .secret = "fakeAccess" },
        .{ .url = "https://SK-PROJ-ABC.../v1", .secret = "PROJ-ABC" },
        .{ .url = "https://api.akiaiosfod...:443/v1", .secret = "iosfod" },
        .{ .url = "https://api.AIzaSyDfake.../x", .secret = "SyDfake" },
        .{ .url = "https://YA29.a0AfBfake....example.com/v1", .secret = "a0AfBfake" },
        // A host with `_` or a `…` does not read, and its key still hides.
        .{ .url = "https://api.ghp_SplitValue123456.../v1", .secret = "SplitValue" },
        .{ .url = "https://api.ghp_SplitValue123456\u{2026}/v1", .secret = "SplitValue" },
        .{ .url = "https://api.sk-proj-abc\u{2026}/v1", .secret = "sk-proj" },
        .{ .url = "https://api.ghp_" ++ text_utils.repeat("A", 36) ++ ".example.com/v1", .secret = "AAAAAAAA" },
        .{ .url = "https://user@api.vck_FakeKey0123456789abcdef.example.com/v1", .secret = "FakeKey" },
    }) |case| {
        const shown = try displayAlloc(arena, case.url);
        try std.testing.expectEqualStrings(unreadable_text, shown);
        try std.testing.expectEqualStrings(shown, try displayAlloc(arena, shown));

        const text = try std.mem.concat(arena, u8, &.{ "web_fetch failed: ", case.url, " rejected" });
        const masked = try maskSecretsKeepingShownUrls(arena, text);
        try std.testing.expect(std.mem.find(u8, masked, case.secret) == null);
        try std.testing.expect(std.mem.startsWith(u8, masked, "web_fetch failed: "));
        try std.testing.expect(std.mem.endsWith(u8, masked, " rejected"));
    }
    // A host with no key still shows as written, labels that start like a
    // key or end in dots included.
    for ([_][]const u8{ "https://docs.example.com/x", "https://akamai.example.com/x", "https://sk-docs.example.com/x", "https://a.example.com.../x", "https://ya29.docs.example.com/x" }) |url| {
        try std.testing.expectEqualStrings(url, try displayAlloc(arena, url));
    }
}

test "a URL that is the value of a sensitive assignment is masked with it, also when it holds a key host" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for ([_][]const u8{
        "no such path: API_KEY=https://cred.example.com/abc123/https://api.sk-proj-abc.../x",
        "no such path: PASSWORD=https://cred.example.com//AKIAIOSFODNN7EXAMPLE.example.com/x",
        "no such path: API_KEY=https://api.sk-proj-abc.../x",
    }) |text| {
        const masked = try maskSecretsKeepingShownUrls(arena, text);
        for ([_][]const u8{ "cred.example.com", "abc123", "sk-proj", "IOSFODNN7" }) |secret| {
            if (std.mem.find(u8, masked, secret) != null) {
                std.debug.print("\nmasked: {s}\n", .{masked});
                return error.SecretShown;
            }
        }
        try std.testing.expect(std.mem.startsWith(u8, masked, "no such path: "));
    }
}

test "a URL whose host holds a key keeps the backslash of an escaped quote after it, so a JSON password or cookie value stays masked whole" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for ([_][]const u8{
        \\{"password":"https://AKIAIOSFODNN7EXAMPLE.example.com/x\"opaqueSuffix9876"}
        ,
        \\{"password":"pre https://api.sk-proj-abc.../v1\"opaqueSuffix9876"}
        ,
        \\{"password":"https://AKIAIOSFODNN7EXAMPLE.example.com/x\\\"opaqueSuffix9876"}
        ,
        \\{"cookie":"session=https://AKIAIOSFODNN7EXAMPLE.example.com/x\"opaqueSuffix9876"}
        ,
    }) |text| {
        for ([_][]const u8{ try maskForDisplay(arena, text), try maskSecretsKeepingShownUrls(arena, text) }) |masked| {
            for ([_][]const u8{ "opaqueSuffix", "IOSFODNN7", "sk-proj" }) |secret| {
                if (std.mem.find(u8, masked, secret) != null) {
                    std.debug.print("\nmasked: {s}\n", .{masked});
                    return error.SecretShown;
                }
            }
        }
    }
    // A URL that ends at a quote with no backslash before it reads as before.
    try std.testing.expectEqualStrings(
        "upstream refused \"[redacted URL]\" here",
        try maskForDisplay(arena, "upstream refused \"https://api.sk-proj-abc.../v1\" here"),
    );
}

test "a URL in a path or after a path's `//` hides a host that holds a key, whole or ended by a cut marker" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for ([_]struct { url: []const u8, shown: []const u8 }{
        .{ .url = "https://example.com/p/https://sk-proj-abc.../x", .shown = "https://example.com/p/[redacted]" },
        .{ .url = "https://example.com/p/https://ghp_SplitSecret123456\u{2026}/x", .shown = "https://example.com/p/[redacted]" },
        .{ .url = "https://example.com//sk-proj-abc.../x", .shown = "https://example.com/[redacted]" },
        .{ .url = "https://example.com//ghp_SplitSecret123456\u{2026}:443/x", .shown = "https://example.com/[redacted]" },
        .{ .url = "https://example.com/p/https://api.sk-proj-abc.../x", .shown = "https://example.com/p/[redacted]" },
        .{ .url = "https://example.com//AKIAIOSFODNN7EXAMPLE.invalid/x", .shown = "https://example.com/[redacted]" },
        .{ .url = "https://example.com/p/https://ya29.a0AfBfakeAccessToken0123456789.example.com/x", .shown = "https://example.com/p/[redacted]" },
        .{ .url = "https://example.com//ya29.a0AfBfakeAccessToken0123456789.example.com/x", .shown = "https://example.com/[redacted]" },
        .{ .url = "https://example.com/p/https://YA29.a0AfBfake....example.com/x", .shown = "https://example.com/p/[redacted]" },
        .{ .url = "https://example.com//YA29.a0AfBfake....example.com/x?q=1", .shown = "https://example.com/[redacted]" },
    }) |case| {
        const shown = try displayAlloc(arena, case.url);
        try std.testing.expectEqualStrings(case.shown, shown);
        try std.testing.expectEqualStrings(shown, try displayAlloc(arena, shown));
    }
    // The same paths without a key show as written.
    for ([_][]const u8{ "https://example.com/p/https://docs.example.com/x", "https://example.com//docs.example.com/x" }) |url| {
        try std.testing.expectEqualStrings(url, try displayAlloc(arena, url));
    }
}

test "url_reader reads the parts of a URL as slices of it" {
    const text = "https://u:p@Example.com:8080/a/b?q=1&r=2#f=3";
    const url = read(text).url;
    try std.testing.expectEqualStrings("https", url.scheme);
    try std.testing.expect(url.has_user_info);
    try std.testing.expectEqualStrings("Example.com", url.host);
    try std.testing.expectEqualStrings("8080", url.port.?);
    try std.testing.expectEqualStrings("Example.com:8080", url.host_and_port);
    try std.testing.expectEqualStrings("/a/b", url.path);
    try std.testing.expectEqualStrings("q=1&r=2", url.query.?);
    try std.testing.expectEqualStrings("f=3", url.fragment.?);

    const bare = read("http://example.com").url;
    try std.testing.expect(!bare.has_user_info);
    try std.testing.expect(bare.port == null);
    try std.testing.expectEqualStrings("", bare.path);
    try std.testing.expect(bare.query == null and bare.fragment == null);

    const empty_port = read("https://example.com:#x?y").url;
    try std.testing.expectEqualStrings("", empty_port.port.?);
    try std.testing.expect(empty_port.query == null);
    try std.testing.expectEqualStrings("x?y", empty_port.fragment.?);
}

test "url_reader calls a URL unreadable by each rule, with the reason of the check that fails" {
    const Case = struct { text: []const u8, reason: Unreadable };
    const cases = [_]Case{
        .{ .text = "", .reason = .empty },
        .{ .text = " \t\r\n", .reason = .empty },
        .{ .text = "https://example.com/p\x00", .reason = .control_byte },
        .{ .text = "https://example.com/a\tb", .reason = .control_byte },
        .{ .text = "https://example.com/p?\x1b[31m", .reason = .control_byte },
        .{ .text = "https://example.com/p#\x7f", .reason = .control_byte },
        .{ .text = "ftp://example.com/", .reason = .no_http_scheme },
        .{ .text = "https:/example.com/", .reason = .no_http_scheme },
        .{ .text = "https:example.com", .reason = .no_http_scheme },
        .{ .text = "example.com/p", .reason = .no_http_scheme },
        .{ .text = "xhttps://example.com/", .reason = .no_http_scheme },
        .{ .text = "https://exa mple.com/", .reason = .space_in_authority },
        .{ .text = "https://user name@example.com/", .reason = .space_in_authority },
        .{ .text = "https://evil.test\\@example.com/", .reason = .backslash_in_authority },
        .{ .text = "https://example.com\\x/", .reason = .backslash_in_authority },
        .{ .text = "https://", .reason = .empty_host },
        .{ .text = "https:///p", .reason = .empty_host },
        .{ .text = "https://user@/p", .reason = .empty_host },
        .{ .text = "https://:443/p", .reason = .empty_host },
        .{ .text = "https://[]/p", .reason = .empty_host },
        .{ .text = "https://[::1/", .reason = .ipv6_not_closed },
        .{ .text = "https://[::1%25en0]/", .reason = .ipv6_zone },
        .{ .text = "https://[user:pw]foo?x=@host/", .reason = .bad_ipv6_byte },
        .{ .text = "https://[::1]x/", .reason = .text_after_ipv6 },
        .{ .text = "https://[::1]]:80/", .reason = .text_after_ipv6 },
        .{ .text = "https://exa%6dple.com/", .reason = .percent_in_host },
        .{ .text = "https://a<b.com/", .reason = .bad_host_byte },
        .{ .text = "https://a>b.com/", .reason = .bad_host_byte },
        .{ .text = "https://a^b.com/", .reason = .bad_host_byte },
        .{ .text = "https://a|b.com/", .reason = .bad_host_byte },
        .{ .text = "https://a[b.com/", .reason = .bad_host_byte },
        .{ .text = "https://a]b.com/", .reason = .bad_host_byte },
        .{ .text = "https://a;b.com/", .reason = .bad_host_byte },
        .{ .text = "https://a,b.com/", .reason = .bad_host_byte },
        .{ .text = "https://a=b.com/", .reason = .bad_host_byte },
        .{ .text = "https://u@a&b.com:443/", .reason = .bad_host_byte },
        .{ .text = "https://a.com;b=https://user:pw@b.com/y", .reason = .bad_host_byte },
        .{ .text = "https://a_b.com/", .reason = .bad_host_byte },
        .{ .text = "https://a~b.com/", .reason = .bad_host_byte },
        .{ .text = "https://a.com}https://user:pw@b.com/y", .reason = .bad_host_byte },
        .{ .text = "https://\u{e9}xample.com/", .reason = .non_ascii_host },
        .{ .text = "https://example.com:pw/", .reason = .bad_port },
        .{ .text = "https://example.com:+80/", .reason = .bad_port },
        .{ .text = "https://example.com:8_0/", .reason = .bad_port },
        .{ .text = "https://example.com:80:80/", .reason = .bad_port },
        .{ .text = "https://example.com:65536/", .reason = .bad_port },
        .{ .text = "https://example.com:99999999999999999999/", .reason = .bad_port },
        .{ .text = "https://[::1]:x/", .reason = .bad_port },
    };
    for (cases) |case| {
        errdefer std.debug.print("text: {f}\n", .{std.zig.fmtString(case.text)});
        switch (read(case.text)) {
            .url => return error.TestExpectedUnreadable,
            .unreadable => |reason| try std.testing.expectEqual(case.reason, reason),
        }
        try expectDisplay("[redacted URL]", case.text);
    }
    try std.testing.expect(read("https://example.com:65535/") == .url);
    try std.testing.expect(read("https://example.com:00080/") == .url);
}

test "url_reader gives the authority end as an index in the text it was given" {
    const text = "  https://u@example.com:8080/p?q#f";
    const url = read(text).url;
    try std.testing.expectEqualStrings("/p?q#f", text[url.authority_end..]);
    try std.testing.expectEqual(@as(usize, "http://example.com".len), read("http://example.com").url.authority_end);
}

test "url_reader hides a path segment that holds a known token, and shows every other segment" {
    try expectDisplay(
        "https://api.example.com/v1/[redacted]/x",
        "https://api.example.com/v1/ghp_" ++ fake_github_token_body ++ "/x",
    );
    try expectDisplay(
        "https://hooks.example.com/services/[redacted]?q=zig",
        "https://hooks.example.com/services/sk-" ++ fake_api_key_body ++ "?q=zig",
    );
    try expectDisplay("https://example.com/[redacted]", "https://example.com/xoxb-" ++ fake_api_key_body);
    for ([_][]const u8{
        "https://example.com/docs/v1/api-key-rotation",
        "https://medium.com/@writer/post",
        "https://example.com/a//b/",
        "https://example.com/sk-short/x",
        "https://example.com/tok_test_123/x",
    }) |url| try expectDisplay(url, url);
    try expectStableDisplay("https://api.example.com/v1/ghp_" ++ fake_github_token_body ++ "/x/sk-" ++ fake_api_key_body);
    try std.testing.expectEqualStrings("[redacted]", shownSegment("ghp_" ++ fake_github_token_body));
    try std.testing.expectEqualStrings("api-key-rotation", shownSegment("api-key-rotation"));
}
