//! Reads an http or https URL into its parts, and writes it for display
//! with its secrets hidden. A URL that any reader that follows the URL specs
//! (RFC 3986 and WHATWG) could read in another way is `.unreadable`, and its
//! display shows nothing of it. Pure: no I/O, no allocation.
const std = @import("std");
const text_utils = @import("text_utils.zig");
const leak_corpus = @import("url_reader_leak_corpus.zig");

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

/// Writes `text` for display, door 1 of secret masking (design: one URL
/// shows only its plain parts). A text that does not read, a host and port
/// with a known token shape, or any `@` after the authority, where a lax
/// reader ends user info, shows as `[redacted URL]`. Otherwise the scheme,
/// `[redacted]@` for user info, the host and the port show, then the path
/// segments, the query pairs and the fragment pairs, left to right. A part
/// shows only when it is plain (`isPlainPart`), since every reader puts its
/// edges in the same place: a plain part with a known token shape shows as
/// `[redacted]` and a plain pair under a credential key as `key=[redacted]`,
/// and the walk goes on. The first part that is not plain shows as
/// `[redacted]`, or `key=[redacted]` when only its value is not plain, and
/// nothing after it shows, so a nested URL, user info that `&`, `;` or `,`
/// cuts, and a query that spills into the fragment all hide. The output
/// holds only bytes of `text`, `[redacted]` and `[redacted URL]`, so it holds
/// no control byte, and writing it again gives the same output. It
/// allocates nothing, so the crash handler may call it.
pub fn writeDisplay(writer: *std.Io.Writer, text: []const u8) std.Io.Writer.Error!void {
    _ = try writeDisplayHiding(writer, text);
}

/// Whether `writeDisplay` shows `text` exactly as written, hiding nothing.
pub fn showsAsWritten(text: []const u8) bool {
    var discard: std.Io.Writer.Discarding = .init(&.{});
    // A discarding writer never fails; were it to, the URL counts as hidden.
    const hid = writeDisplayHiding(&discard.writer, text) catch return false;
    return !hid and std.mem.trim(u8, text, trimmed_bytes).len == text.len;
}

/// `writeDisplay`, which also gives whether it hid any part of `text`.
fn writeDisplayHiding(writer: *std.Io.Writer, text: []const u8) std.Io.Writer.Error!bool {
    const url = switch (read(text)) {
        .url => |url| url,
        .unreadable => {
            try writer.writeAll(unreadable_text);
            return true;
        },
    };
    if (holdsTokenShape(url.host_and_port) or holdsAtSign(text[url.authority_end..])) {
        try writer.writeAll(unreadable_text);
        return true;
    }
    try writer.writeAll(url.scheme);
    try writer.writeAll("://");
    if (url.has_user_info) try writer.writeAll(redacted_text ++ "@");
    try writer.writeAll(url.host_and_port);
    var walk: PartWalk = .{ .writer = writer, .hid = url.has_user_info };
    if (url.path.len > 0) {
        try writer.writeByte('/');
        if (!try walk.parts(url.path[1..], '/', .segment)) return true;
    }
    if (url.query) |query| {
        try writer.writeByte('?');
        if (!try walk.parts(query, '&', .pair)) return true;
    }
    if (url.fragment) |fragment| {
        try writer.writeByte('#');
        if (!try walk.parts(fragment, '&', .pair)) return true;
    }
    return walk.hid;
}

/// Whether `text` holds an `@`, also as `%40`: a reader that decodes once
/// before it reads a URL nested there ends its user info at either.
fn holdsAtSign(text: []const u8) bool {
    if (std.mem.findScalar(u8, text, '@') != null) return true;
    var from: usize = 0;
    while (std.mem.findScalarPos(u8, text, from, '%')) |at| : (from = at + 1) {
        if (std.ascii.startsWithIgnoreCase(text[at..], "%40")) return true;
    }
    return false;
}

/// The longest part that `holdsTokenShape` decodes. It decodes into a
/// buffer on the stack, since the crash handler's mask calls door 1.
const max_decoded_part_bytes = 1024;

/// Whether `part` holds a known token shape (`text_utils.hasSecretToken`) as
/// written or after one `%XX` decode, as `isPlainPart` reads it: a reader
/// that decodes once reads the shape in `%3Ask-...` too. A part longer than
/// `max_decoded_part_bytes` that holds a `%` counts as holding one, so it
/// hides.
fn holdsTokenShape(part: []const u8) bool {
    if (text_utils.hasSecretToken(part)) return true;
    if (std.mem.findScalar(u8, part, '%') == null) return false;
    if (part.len > max_decoded_part_bytes) return true;
    var buffer: [max_decoded_part_bytes]u8 = undefined;
    return text_utils.hasSecretToken(decodeOnce(part, &buffer));
}

/// `part` with each `%XX` decoded once into `buffer`; a `%` without two hex
/// digits after it stays as written.
fn decodeOnce(part: []const u8, buffer: *[max_decoded_part_bytes]u8) []const u8 {
    var len: usize = 0;
    var index: usize = 0;
    while (index < part.len) : (len += 1) {
        if (part[index] == '%') {
            if (hexByte(part[index + 1 ..])) |byte| {
                buffer[len] = byte;
                index += 3;
                continue;
            }
        }
        buffer[len] = part[index];
        index += 1;
    }
    return buffer[0..len];
}

const PartKind = enum { segment, pair };

/// The left-to-right walk over the parts after a URL's authority.
const PartWalk = struct {
    writer: *std.Io.Writer,
    /// Whether a part, or the user info, was hidden.
    hid: bool,

    /// Writes the parts of `text` split on `separator`, with the separator
    /// between them. Returns false when a part that is not plain ended the
    /// walk: it showed as `[redacted]`, and nothing after it may show.
    fn parts(self: *PartWalk, text: []const u8, separator: u8, kind: PartKind) std.Io.Writer.Error!bool {
        var pieces = std.mem.splitScalar(u8, text, separator);
        var first = true;
        while (pieces.next()) |part| {
            if (!first) try self.writer.writeByte(separator);
            first = false;
            const goes_on = switch (kind) {
                .segment => try self.segment(part),
                .pair => try self.pair(part),
            };
            if (!goes_on) return false;
        }
        return true;
    }

    fn segment(self: *PartWalk, part: []const u8) std.Io.Writer.Error!bool {
        if (!isPlainPart(part, .segment)) return self.hide();
        if (holdsTokenShape(part)) {
            _ = try self.hide();
            return true;
        }
        try self.writer.writeAll(part);
        return true;
    }

    fn pair(self: *PartWalk, part: []const u8) std.Io.Writer.Error!bool {
        const equals = std.mem.findScalar(u8, part, '=');
        const key = part[0 .. equals orelse part.len];
        const value: ?[]const u8 = if (equals) |at| part[at + 1 ..] else null;
        if (!isPlainPart(key, .pair)) return self.hide();
        const value_plain = if (value) |v| isPlainPart(v, .pair) else true;
        // A part that holds a known token shape hides whole, its key too: a
        // token scanner reads the shape in the part, not in its value alone.
        if (holdsSecretToken(part, key, value)) {
            _ = try self.hide();
            return value_plain;
        }
        if (!value_plain) return self.hideValue(key);
        if (value) |v| {
            if (isCredentialKey(key) and !std.mem.eql(u8, v, redacted_text)) {
                _ = try self.hideValue(key);
                return true;
            }
        }
        try self.writer.writeAll(part);
        return true;
    }

    fn holdsSecretToken(part: []const u8, key: []const u8, value: ?[]const u8) bool {
        if (holdsTokenShape(part) or holdsTokenShape(key)) return true;
        return if (value) |v| holdsTokenShape(v) else false;
    }

    /// Writes `[redacted]` in a part's place, and gives false, which ends
    /// the walk when the caller passes it on.
    fn hide(self: *PartWalk) std.Io.Writer.Error!bool {
        try self.writer.writeAll(redacted_text);
        self.hid = true;
        return false;
    }

    /// Writes `key=[redacted]`, and gives false as `hide` does.
    fn hideValue(self: *PartWalk, key: []const u8) std.Io.Writer.Error!bool {
        try self.writer.writeAll(key);
        try self.writer.writeAll("=" ++ redacted_text);
        self.hid = true;
        return false;
    }
};

/// Whether every byte of `part` is in the plain set of its kind, also after
/// one `%XX` decode, so every reader puts the part's edges in the same place.
/// A path segment holds `A-Z a-z 0-9 - . _ ~ + , ! * ( ) :`; a pair's key and
/// value hold the same but `:`, and at most one `=` sits between them. A
/// space is plain only decoded (`%20`) or as `+`. The exact text `[redacted]`
/// is plain, so the display reads again the same.
fn isPlainPart(part: []const u8, kind: PartKind) bool {
    if (std.mem.eql(u8, part, redacted_text)) return true;
    var index: usize = 0;
    while (index < part.len) {
        var byte = part[index];
        var decoded = false;
        if (byte == '%') {
            byte = hexByte(part[index + 1 ..]) orelse return false;
            decoded = true;
            index += 3;
        } else index += 1;
        if (decoded and byte == ' ') continue;
        if (!isPlainByte(byte, kind)) return false;
    }
    return true;
}

fn isPlainByte(byte: u8, kind: PartKind) bool {
    if (std.ascii.isAlphanumeric(byte)) return true;
    return switch (byte) {
        '-', '.', '_', '~', '+', ',', '!', '*', '(', ')' => true,
        ':' => kind == .segment,
        else => false,
    };
}

/// `writeDisplay` into memory that the caller owns.
pub fn displayAlloc(alloc: std.mem.Allocator, text: []const u8) std.mem.Allocator.Error![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();
    writeDisplay(&out.writer, text) catch return error.OutOfMemory;
    return out.toOwnedSlice();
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
pub fn isCredentialKey(raw_key: []const u8) bool {
    var buffer: [max_compared_key_bytes]u8 = undefined;
    const key = percentDecodedLower(raw_key, &buffer) orelse return true;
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
    // The #4487 review's nested URLs (FXC-3349).
    .{ .input = "https://example.com/p?next=https://user:tok_test_N1@other.com/x", .hidden = &.{"tok_test_N1"} },
    .{ .input = "https://example.com/p#https://user:tok_test_N2@other.com/x", .hidden = &.{"tok_test_N2"} },
    .{ .input = "https://example.com/p?cb=http://user:tok_test_N3@other.com/x", .hidden = &.{"tok_test_N3"} },
    .{ .input = "https://example.com/p?next=HTTPS://user:tok_test_N4@other.com/x&q=zig", .hidden = &.{"tok_test_N4"} },
    .{ .input = "https://example.com/p?next=https://other.com/cb?token=tok_test_N5", .hidden = &.{"tok_test_N5"} },
    .{ .input = "https://example.com/p?a=1;DATABASE_URL=postgres://user:tok_test_N6@db/prod", .hidden = &.{"tok_test_N6"} },
    .{ .input = "https://example.com/v1?next=https://user:tok_test_WN1@other.com/x", .hidden = &.{"tok_test_WN1"} },
    .{ .input = "https://example.com/r/https://user:tok_test_P1@other.com/x", .hidden = &.{"tok_test_P1"} },
    .{ .input = "https://example.com/r/https://user:pw@host:tok_test_P5/x?q=zig", .hidden = &.{ "user:pw", "tok_test_P5" } },
    // The #4654 review's nested URLs (FXC-3429).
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
    .{ .input = "https://example.com/x;token=tok_test_TOP1", .hidden = &.{"tok_test_TOP1"} },
    // The #4756 review's joined URLs (FXC-3553).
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
    // A port that is not a number, in a `//` path: no reader takes a port as a
    // secret, and door 1 shows a plain path segment.
    .{ .input = "http://https://host:tok_test_RP7/x", .known_limit = true },
    .{ .input = "http://https://other.com/x;token=tok_test_RP8", .hidden = &.{"tok_test_RP8"} },
    .{ .input = "https://ttps://https://user:tok_test_RP9", .known_limit = true },
    // The #5114 review's nested user info past a `/`, `?` or `@` (FXC-3596).
    .{ .input = "https://example.com/p?next=https://user:1234&a/b&tok_test_LEAK1#@other.com/x", .hidden = &.{"tok_test_LEAK1"} },
    .{ .input = "https://example.com/p?next=https://user:1234&a?b&tok_test_LEAK2#@other.com/x", .hidden = &.{"tok_test_LEAK2"} },
    .{ .input = "https://example.com/p?next=https://user:pw&a/b&tok_test_LEAK3#@other.com/x", .hidden = &.{"tok_test_LEAK3"} },
    .{ .input = "https://example.com/p?next=https://user:1234&a@/b&tok_test_LEAK5@other.com/x", .hidden = &.{"tok_test_LEAK5"} },
    .{ .input = "https://example.com/p?next=https://user:1234&a@?b&tok_test_LEAK6@other.com/x", .hidden = &.{"tok_test_LEAK6"} },
    .{ .input = "https://example.com/p#https://user:1234&a@/b&tok_test_LEAK7@other.com/x&q=zig", .hidden = &.{"tok_test_LEAK7"} },
    .{ .input = "https://example.com/p?next=https://user:pw&tok_test_R1@other.com/x&token=tok_test_R2&e=me@y.com", .hidden = &.{ "tok_test_R1", "tok_test_R2" } },
    .{ .input = "https://example.com/p?next=https://user:pw&tok_test_R3[@other.com/x&%74oken=tok_test_R4#@other.com/x", .hidden = &.{ "tok_test_R3", "tok_test_R4" } },
};

test "url_reader display shows no hidden part of any corpus URL" {
    for (corpus_cases) |case| {
        const shown = try displayAlloc(std.testing.allocator, case.input);
        defer std.testing.allocator.free(shown);
        if (case.known_limit) {
            // The FXC-3024 query rule hides only user info, credential keys and known token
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

test "url_reader shows no secret of a leak corpus input, as a URL field or in free text" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const Door = struct { name: []const u8, show: *const fn (std.mem.Allocator, []const u8) std.mem.Allocator.Error![]const u8 };
    const doors = [_]Door{
        .{ .name = "writeDisplay", .show = displayShown },
        .{ .name = "maskSecrets", .show = text_utils.maskSecrets },
    };
    var leaking: usize = 0;
    for (leak_corpus.cases) |case| {
        var leaked = false;
        const url_field_only = for (free_text_out_of_scope) |id| {
            if (std.mem.eql(u8, id, case.id)) break true;
        } else false;
        for (doors[0..if (url_field_only) 1 else doors.len]) |door| {
            const shown = try door.show(arena, case.input);
            for (case.secrets) |secret| {
                if (std.mem.find(u8, shown, secret) == null) continue;
                std.debug.print("leak {s} via {s}: shows \"{s}\": {s}\n", .{ case.id, door.name, secret, shown });
                leaked = true;
                break;
            }
        }
        if (leaked) leaking += 1;
    }
    if (leaking != 0) {
        std.debug.print("{d} of {d} leak corpus inputs show a secret\n", .{ leaking, leak_corpus.cases.len });
        return error.TestUnexpectedResult;
    }
}

/// Leak corpus inputs that door 2 does not read as a URL in free text, so
/// only door 1, the URL field where each one leaked, must hide them. Door 2
/// starts a URL at its scheme, and these have none (`user:pw@host`): they
/// leaked as web_fetch `url` fields, which door 1 shows as `[redacted URL]`.
/// `probe-atk16-space` holds a space, which ends every URL in free text, and
/// its secret is after that space.
const free_text_out_of_scope = [_][]const u8{
    "3907-alpha",       "3907-f1-noscheme", "3907-f2-permission", "4045-pw-two",
    "fxc2972-noscheme", "4187-b2",          "4187-b5",            "probe-atk16-space",
};

fn displayShown(alloc: std.mem.Allocator, text: []const u8) std.mem.Allocator.Error![]const u8 {
    return displayAlloc(alloc, text);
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
        "https://host:/x",
        "http://localhost:3000/",
        "https://Example.COM./a",
        "HTTPS://example.com",
        "https://example.com/p?q=zig&page=2#section",
        "https://example.com/p?keyword=x&sigma=y&design=z#monkey=w",
        "https://example.com/search?q=hello%20world+again&page=2",
        "https://example.com:#x",
        "https://example.com/a//b/",
        "https://example.com//docs?page=2",
        "https://example.com//docs#top",
        "https://en.wikipedia.org/wiki/Talk:Main_Page",
        // A URL in the path shows while every part of it is plain.
        "https://web.archive.org/web/2020/https://example.com/docs",
        "https://example.com/r/http://localhost:3000/cb?q=zig",
        "https://a.example/r/https://b.example/r/https://c.example/r/https://d.example/r/https://e.example/x",
        // `[redacted]` is plain, so a shown URL shows again the same.
        "https://example.com/p?a&token=[redacted]&b=1#x&y",
        "https://[redacted]@example.com/p",
    };
    for (urls) |url| try expectDisplay(url, url);
    try expectDisplay("https://example.com/docs", " \t https://example.com/docs\r\n");
}

test "url_reader hides the first part that is not plain, and nothing after it shows" {
    for ([_][2][]const u8{
        .{ "https://example.com/p#[redacted]", "https://example.com/p#a b" },
        .{ "https://example.com/p?monkey=x&keys=y&design=blue#[redacted]", "https://example.com/p?monkey=x&keys=y&design=blue#/route?page=2" },
        .{ "https://example.com/p?q=[redacted]", "https://example.com/p?q=a=b&a=b=c&cb=https://other.com" },
        .{ "https://example.com/[redacted]", "https://example.com/caf\u{e9}?q=\u{65e5}" },
        .{ "https://example.com/p#[redacted]", "https://example.com/p#frag?a=1#b" },
        .{ "https://example.com/p?[redacted]", "https://example.com/p?a?sig=x&b=1" },
        .{ "https://example.com/p#[redacted]", "https://example.com/p#/cb?sig=x&state=x" },
        .{ "https://example.com/p#=[redacted]", "https://example.com/p#=#/cb?X-Amz-Signature=v" },
        // A `;` path parameter, also in the URL itself, and a `%3B` one.
        .{ "https://example.com/[redacted]", "https://example.com/x;token=y" },
        .{ "https://example.com/[redacted]", "https://example.com/x%3Btoken=y" },
        .{ "https://example.com/r/https://a.com/[redacted]", "https://example.com/r/https://a.com/x;v=1;Api_Key=tok_test_P9/y?q=zig" },
        .{ "https://example.com/r/https://a.com/[redacted]", "https://example.com/r/https://a.com/x%3bApi_Key=tok_test_P11/y?q=zig" },
        // A backslash, which WHATWG reads as `/`.
        .{ "https://example.com/r/[redacted]", "https://example.com/r/https:\\\\b.com/x" },
        // A credential `;` pair in a query or fragment.
        .{ "https://example.com/p?a=[redacted]", "https://example.com/p?a=1;database_url=prod-db" },
        .{ "https://example.com/p#[redacted]", "https://example.com/p#x;passwd=hunter2" },
    }) |case| {
        try expectDisplay(case[0], case[1]);
        try expectStableDisplay(case[1]);
    }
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
    try expectDisplay("https://example.com/p?[redacted]", "https://example.com/p?q=sk-abcdefghijklmnopqrstuvwxyz123456");
    try expectDisplay("https://example.com/p?flag&=x&a=&token=[redacted]", "https://example.com/p?flag&=x&a=&token=");
    try expectDisplay("https://example.com/p?token=[redacted]", "https://example.com/p?token=x=y");
    try expectDisplay("https://example.com/p?sig=[redacted]", "https://example.com/p?sig=x=HOSTILE");
    try expectDisplay("https://example.com/p?DATABASE_URL=[redacted]&a=1", "https://example.com/p?DATABASE_URL=prod-db&a=1");
    // A plain part of a known token shape hides alone, and the walk goes on.
    try expectDisplay("https://example.com/p?a=1&[redacted]&b=2", "https://example.com/p?a=1&ghp_" ++ fake_github_token_body ++ "&b=2");
    try expectDisplay("https://example.com/p?[redacted]", "https://example.com/p?ghp_" ++ fake_github_token_body ++ "=1");
    try expectDisplay("https://example.com/p#[redacted]", "https://example.com/p#sk-" ++ fake_api_key_body);
    try expectDisplay("https://example.com/p?" ++ text_utils.repeat("k", 300) ++ "=[redacted]", "https://example.com/p?" ++ text_utils.repeat("k", 300) ++ "=v");
}

// A reader that scans for token shapes reads them in the whole pair, not in
// its value alone, so the key of such a pair is part of what hides.
test "url_reader hides the whole pair that holds a known token shape, its key too" {
    // A plain pair hides alone, and the walk goes on.
    try expectDisplay("https://example.com/p?[redacted]&b=2", "https://example.com/p?note=sk-" ++ fake_api_key_body ++ "&b=2");
    // A pair whose value is not plain hides, and nothing after it shows.
    try expectDisplay("https://example.com/p?[redacted]", "https://example.com/p?redirect_uri=x/sk-" ++ fake_api_key_body ++ "&b=2");
    try expectDisplay("https://example.com/p#[redacted]", "https://example.com/p#next=https://%3A;sk-" ++ fake_api_key_body ++ "&b=2");
    try expectStableDisplay("https://example.com/p?redirect_uri=x/sk-" ++ fake_api_key_body ++ "&b=2");
}

// A reader that decodes once reads a token shape that a `%XX` byte joins to
// the bytes before it, such as the port of a URL nested in a path.
test "url_reader reads a part's token shape after one percent decode too" {
    try expectDisplay("https://example.com/r/https://[redacted]/x", "https://example.com/r/https://u%3Ask-" ++ fake_api_key_body ++ "/x");
    try expectDisplay("https://example.com/p?[redacted]&b=2", "https://example.com/p?note=a%20sk-" ++ fake_api_key_body ++ "&b=2");
    try expectStableDisplay("https://example.com/r/https://u%3Ask-" ++ fake_api_key_body ++ "/x");
    // A part too long to decode here hides when it holds a `%`.
    try expectDisplay("https://example.com/[redacted]/x", "https://example.com/" ++ text_utils.repeat("a", max_decoded_part_bytes) ++ "%41/x");
    try expectDisplay("https://example.com/" ++ text_utils.repeat("a", max_decoded_part_bytes) ++ "/x", "https://example.com/" ++ text_utils.repeat("a", max_decoded_part_bytes) ++ "/x");
}

test "maskSecrets keeps a shown URL whole and masks the text around it" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const shown = "https://example.com/p?a&token=[redacted]&b=1#x&y";
    const text = "{\"url\":\"" ++ shown ++ "\",\"note\":\"MY_NOTE_" ++ "TOKEN=abcdefgh\"}";
    const masked = try text_utils.maskSecrets(arena, text);
    try std.testing.expect(std.mem.find(u8, masked, "\"" ++ shown ++ "\"") != null);
    try std.testing.expect(std.mem.find(u8, masked, "abcdefgh") == null);
    // A URL as written shows as `writeDisplay` shows it.
    const raw = "see https://example.com/p?a&token=tok_test_123&b=1#x&y now";
    try std.testing.expectEqualStrings("see " ++ shown ++ " now", try text_utils.maskSecrets(arena, raw));
}

test "url_reader hides a URL nested in a query or fragment value, and all of the URL after it" {
    for ([_][2][]const u8{
        .{ "https://example.com/p?next=[redacted]", "https://example.com/p?next=https://other.com/docs?q=zig&page=2" },
        .{ "https://example.com/p#[redacted]", "https://example.com/p#https://other.com/x" },
        .{ "https://example.com/login?redirect=[redacted]", "https://example.com/login?redirect=http://localhost:3000/cb" },
        .{ "https://example.com/p?q=[redacted]", "https://example.com/p?q=see+https://other.com/a" },
        .{ "https://a.example/?n=[redacted]", "https://a.example/?n=https://b.example/?n=https://c.example/?n=https://d.example/?n=https://e.example/x" },
        // Escaped, with a backslash, or with no slash: `:` hides it.
        .{ "https://example.com/p?next=[redacted]", "https://example.com/p?next=https%3A%2F%2Fother.example%2Fcb%3Ftoken%3Dtok_test_ENC1" },
        .{ "https://example.com/p?next=[redacted]", "https://example.com/p?next=https:\\\\user:tok_test_BS2" },
        .{ "https://example.com/p?next=[redacted]", "https://example.com/p?next=https:user:tok_test_BS3" },
        // URLs joined by a sub-delim, or nested in a credential `;` parameter.
        .{ "https://example.com/p?a=[redacted]", "https://example.com/p?a=https://a.com;token=tok_test_REG1" },
        .{ "https://example.com/p?a=[redacted]", "https://example.com/p?a=https://a.com/x;token=tok_test_REG2" },
        .{ "https://example.com/p?a=[redacted]", "https://example.com/p?a=https://a.com/x%3Btoken=tok_test_BYP13" },
        .{ "https://example.com/p?a=[redacted]", "https://example.com/p?a=https://a.com;b=1&c=2" },
        // User info that a `&` cuts: the walk stops before the `&`.
        .{ "https://example.com/p?next=[redacted]", "https://example.com/p?next=https://user:pw&tok_test_A4?x&q=zig" },
        .{ "https://example.com/p?next=[redacted]", "https://example.com/p?next=https://a.com&q=zig" },
        .{ "https://example.com/p?next=[redacted]", "https://example.com/p?next=https://a.com:8080&q=zig/x" },
    }) |case| {
        try expectDisplay(case[0], case[1]);
        try expectStableDisplay(case[1]);
    }
}

test "url_reader hides a URL whole when an `@` follows its authority, where a lax reader ends user info" {
    for ([_][]const u8{
        "https://medium.com/@writer/post",
        "https://example.com/p?email=me@x.com",
        "https://example.com/p?next=https://user:tok_test_N1@other.com/x",
        "https://example.com/p#https://user:tok_test_N2@other.com/x",
        "https://example.com/p?cb=http://user:tok_test_N3@other.com/x",
        "https://example.com/p?db=postgres://user:tok_test_N7@db/prod",
        "https://example.com/r/https://user:tok_test_P1@other.com/x",
        "https://example.com/files/s3://user:tok_test_P6@bucket/key#top",
        "https://example.com/p?a=https://a.com;b=https://user:tok_test_ADV1@b.com/y",
        "https://example.com/p?list=https://a.com,https://user:tok_test_ADV2@b.com/y",
        "https://example.com/r/https://a.com,https://user:tok_test_ADV6@b.com/x",
        "https://example.com/p?next=https://user:1234&tok_test_ADV4@other.com/x",
        "https://example.com/p#https://user:pw&tok_test_ADV5@other.com/x",
        "https://example.com/p?next=https://user:1234&a/b&tok_test_LEAK1#@other.com/x",
        "https://example.com/p?next=https://user:1234&a@/b&tok_test_LEAK5@other.com/x",
        "https://example.com/p?next=https://user:1234&a%40/b&tok_test_LEAK9@other.com/x",
        "https://example.com/p?next=https://user:pw&tok_test_R1@other.com/x&token=tok_test_R2&e=me@y.com",
        // A path that starts with `//`, as an empty port or a port before it leaves.
        "http://https://user:tok_test_BYP7@b.com/y",
        "https://a.com-https://user:tok_test_BYP8@b.com/y",
        "https://[::1]://user:tok_test_BYP9@b.com/y",
        "https://a.com:443//user:tok_test_RP1@b.com/y",
        "https://a.com//user:pw?tok_test_RP3@b.com/y",
        "https://a.com//user:pw#tok_test_RP4@b.com/y",
        // FXC-3605 and FXC-3724: user info past the end of the path or the query.
        "https://example.com/r/http://user:pw&a?b&tok_test_PQ1@other.com/x",
        "https://example.com/r/https://user:pw?x=tok_test_PQ2@o.com",
        "https://example.com/p?next=https://user:pw#x=tok_test_Z1@other.com/x",
    }) |url| {
        try expectDisplay(unreadable_text, url);
        try expectStableDisplay(url);
    }
}

test "url_reader shows a URL joined to a host by a byte that no host name holds as unreadable" {
    // Read as a host, `a.com}https` would leave the next URL's user info in the path.
    inline for ("}{\"_~`;,") |byte| {
        try expectDisplay(unreadable_text, "https://a.com" ++ [_]u8{byte} ++ "https://user:tok_test_J1@b.com/y");
    }
    inline for ("!$&'()*+,;=") |byte| {
        try std.testing.expect(read("https://a" ++ [_]u8{byte} ++ "b.com/x") == .unreadable);
        try std.testing.expect(read("https://user@a" ++ [_]u8{byte} ++ "b.com:443/x") == .unreadable);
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

test "maskSecrets shows no secret of a URL joined by `;` or `,`, of a nested path parameter, or of nested user info that holds a `&`" {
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
            try std.testing.expect(std.mem.find(u8, try text_utils.maskSecrets(arena, text), "tok_test_") == null);
        }
        // The shown URL stays whole.
        const shown = try displayAlloc(arena, url);
        try std.testing.expectEqualStrings(shown, try text_utils.maskSecrets(arena, shown));
    }
}

test "url_reader shows a host and port of a known token shape, or any host that does not read, as unreadable" {
    for ([_][]const u8{
        "https://sk-" ++ fake_api_key_body ++ "/x",
        "https://example.com:sk-" ++ fake_api_key_body ++ "/x",
        "https://user:pw@host:tok_test_B4/x",
        "https://example.com/p\x00",
    }) |url| try expectDisplay(unreadable_text, url);
    // A `//` path with no `@` shows by the same walk: its authority is a
    // plain path segment, and a token in it hides alone.
    try expectDisplay("https://example.com//[redacted]/x", "https://example.com//sk-" ++ fake_api_key_body ++ "/x");
    try expectStableDisplay("https://example.com//sk-" ++ fake_api_key_body ++ "/x");
    try expectDisplay("http://https://other.com/[redacted]", "http://https://other.com/x;token=tok_test_RP8");
}

test "maskSecrets reads a line of many URLs, quotes and `@` in linear time" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const max_elapsed_ms = 2000;
    // One JSON line with no space: each URL's run reads on to the next `"`,
    // or to the end of the line when an `@` follows its end byte.
    for ([_][]const u8{ "\"u\":\"https://user:pw@h.com/x\",", "\"u\":\"https://h.com/x?a=b\",", "'https://h.com/x'@", "https://a.com/p?q=1&" }) |piece| {
        var text: std.ArrayList(u8) = .empty;
        try text.append(arena, '{');
        for (0..5000) |_| try text.appendSlice(arena, piece);
        try text.append(arena, '}');
        const started = std.Io.Timestamp.now(std.testing.io, .awake);
        const masked = try text_utils.maskSecrets(arena, text.items);
        try std.testing.expectEqualStrings(masked, try text_utils.maskSecrets(arena, masked));
        try std.testing.expect(started.untilNow(std.testing.io, .awake).toMilliseconds() < max_elapsed_ms);
    }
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

test "maskSecrets shows no secret of a URL joined by a byte no host name holds, a path that starts with `//`, a `%3B` parameter, or a `&` after a numeric password" {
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
        for ([_][]const u8{ url, "{\"url\":\"" ++ url ++ "\"}", "see " ++ url ++ " now" }) |text| {
            try std.testing.expect(std.mem.find(u8, try text_utils.maskSecrets(arena, text), "tok_test_") == null);
        }
        // The shown URL holds no secret and stays whole.
        const shown = try displayAlloc(arena, url);
        try std.testing.expect(std.mem.find(u8, shown, "tok_test_") == null);
        try std.testing.expectEqualStrings(shown, try text_utils.maskSecrets(arena, shown));
    }
}

test "maskSecrets masks a URL that is the value of a sensitive assignment whole" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for ([_][]const u8{
        "API_KEY=https://example.com/secret",
        "{\"note\":\"API_KEY=https://example.com/secret\"}",
        "run DATABASE_URL=https://db.example/prod now",
        "PASSWORD=\"x https://example.com/secret\"",
    }) |text| {
        const masked = try text_utils.maskSecrets(arena, text);
        try std.testing.expect(std.mem.find(u8, masked, "example") == null);
    }
    // A shown URL after an assignment that is not sensitive stays whole.
    const plain = "NEXT=https://example.com/p?token=[redacted]&b=1";
    try std.testing.expectEqualStrings(plain, try text_utils.maskSecrets(arena, plain));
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
        "https://example.com/a//b/",
        "https://example.com/sk-short/x",
        "https://example.com/tok_test_123/x",
    }) |url| try expectDisplay(url, url);
    try expectStableDisplay("https://api.example.com/v1/ghp_" ++ fake_github_token_body ++ "/x/sk-" ++ fake_api_key_body);
}
