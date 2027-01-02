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

const Reading = union(enum) {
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

const Cut = struct { ui_start: usize = 0, ui_end: usize = 0, tail: usize, whole: bool = false };
const Trim = struct { end: usize, glued: bool = false };
pub const Found = struct { end: usize, first: ?[2]usize = null, tail: ?usize = null, ui: bool = false };
const Slot = struct { pos: usize = 1, end: usize = 0, hit: bool = false };
pub const SpanCache = struct {
    ws: Slot = .{},
    at: Slot = .{},
    bad: Slot = .{},
    colon: Slot = .{},
    sep: Slot = .{},
    cut: Slot = .{},
    nsc: Slot = .{},
    no_at: Slot = .{},
    skip_start: usize = 0,
    skip_end: usize = 0,
    skip_limit: usize = 0,
};
const plain_ascii = "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789+-._~";

/// Whether `raw[at..limit]` starts a `1//0` token (not preceded by a token byte)
/// up to the next `/` so tokens containing `//` are not split across segments.
fn isSlashTokenAt(raw: []const u8, at: usize, limit: usize) bool {
    if (at + 4 > limit or !std.mem.startsWith(u8, raw[at..limit], "1//0")) return false;
    const prev = raw[at - 1];
    if (std.ascii.isAlphanumeric(prev) or prev == '-' or prev == '_' or prev == '.') return false;
    const end = std.mem.findScalarPos(u8, raw[0..limit], at + 3, '/') orelse limit;
    return text_utils.hasSecretTokenCutShort(raw[at..end]);
}

/// Returns the byte ranges in `raw` to redact for display or free-text masking.
fn inspect(raw: []const u8, depth: u8) Cut {
    const lead = raw.len - std.mem.trimStart(u8, raw, trimmed_bytes).len;
    const trimmed_end = lead + std.mem.trim(u8, raw, trimmed_bytes).len;
    const url = switch (read(raw)) {
        .url => |u| u,
        .unreadable => return .{ .tail = lead, .whole = true },
    };
    if (text_utils.hostHoldsKey(url.host_and_port)) return .{ .tail = lead, .whole = true };
    const path_end = url.authority_end + url.path.len;
    if (url.authority_end > lead + url.scheme.len + 3 and isSlashTokenAt(raw, url.authority_end - 1, path_end)) {
        return .{ .tail = lead, .whole = true };
    }
    var allow_at = false;
    if (std.mem.findScalar(u8, raw[url.authority_end..trimmed_end], '@') != null) {
        const odd_host = url.has_user_info or url.port != null or
            url.host[0] == '[' or url.host[0] == '.' or url.host[url.host.len - 1] == '.' or
            std.mem.findScalar(u8, url.host, '.') == null or std.mem.find(u8, url.host, "..") != null;
        if (odd_host) return .{ .tail = lead, .whole = true };
        if (std.mem.findScalar(u8, raw[path_end..trimmed_end], '@') != null) {
            return .{ .tail = @min(url.authority_end + 1, trimmed_end) };
        }
        allow_at = true;
    }
    const ui_s = lead + url.scheme.len + 3;
    const ui_e = if (url.has_user_info) std.mem.findScalarLast(u8, raw[0..url.authority_end], '@').? else ui_s;
    const keep_ui = ui_e > ui_s and !std.mem.eql(u8, raw[ui_s..ui_e], redacted_text);
    var cut = trimmed_end;
    var pos = url.authority_end;
    var prev_s = url.authority_end;
    while (pos < path_end) {
        const s = pos + 1;
        pos = std.mem.findScalarPos(u8, raw[0..path_end], s, '/') orelse path_end;
        if (s < path_end and raw[s] == '/') {
            cut = if (s >= url.authority_end + 3 and isSlashTokenAt(raw, s - 2, path_end)) prev_s else s;
            break;
        }
        if (text_utils.hasSecretTokenCutShort(raw[s..pos]) or !isSafePath(raw[s..pos], allow_at)) {
            cut = s;
            break;
        }
        prev_s = s;
    }
    if (cut < path_end and allow_at and std.mem.findScalar(u8, raw[cut..path_end], '@') != null) {
        cut = url.authority_end + 1;
    }
    var qpos = path_end;
    if (cut == trimmed_end and url.query != null) {
        cut = scanPairs(raw, qpos + 1, qpos + 1 + url.query.?.len, trimmed_end, depth);
        qpos += 1 + url.query.?.len;
    }
    if (cut == trimmed_end and url.fragment != null and !isSemver(url.fragment.?)) {
        cut = scanPairs(raw, qpos + 1, qpos + 1 + url.fragment.?.len, trimmed_end, depth);
    }
    return .{ .ui_start = if (keep_ui) ui_s else 0, .ui_end = if (keep_ui) ui_e else 0, .tail = cut };
}

/// Writes `text` for display using `inspect`, masking unreadable or key-host URLs whole.
pub fn writeDisplay(writer: *std.Io.Writer, text: []const u8) std.Io.Writer.Error!void {
    const t = std.mem.trim(u8, text, trimmed_bytes);
    const c = inspect(t, 0);
    if (c.whole) return writer.writeAll(unreadable_text);
    var pos: usize = 0;
    if (c.ui_end > c.ui_start) {
        try writer.writeAll(t[0..c.ui_start]);
        try writer.writeAll(redacted_text);
        pos = c.ui_end;
    }
    try writer.writeAll(t[pos..c.tail]);
    if (c.tail < t.len) try writer.writeAll(redacted_text);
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

/// `maskForDisplay` in memory that the caller owns and frees with `alloc`,
/// which need not be an arena.
pub fn maskForDisplayOwned(alloc: std.mem.Allocator, text: []const u8) std.mem.Allocator.Error![]u8 {
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    return alloc.dupe(u8, try maskForDisplay(arena_state.allocator(), text));
}

pub const maskForDisplay = text_utils.maskSecretsCutShort;

pub fn hasSchemeAt(s: []const u8, at: usize) bool {
    return std.ascii.startsWithIgnoreCase(s[at..], "https:") or std.ascii.startsWithIgnoreCase(s[at..], "http:");
}

fn afterEsc(text: []const u8, seg_start: usize, start: usize) bool {
    if (start < seg_start + 2 or std.mem.findScalar(u8, "nrt", text[start - 1]) == null) return false;
    var bs: usize = 0;
    while (start - 2 >= seg_start + bs and text[start - 2 - bs] == '\\') bs += 1;
    return bs % 2 == 1;
}

noinline fn findCached(
    slice: []const u8,
    from: usize,
    slot: *Slot,
    needle: []const u8,
    mode: enum { any, none, cut },
) usize {
    if (from < slot.pos or from > slot.end or (!slot.hit and slot.end < slice.len)) {
        const back: usize = if (mode == .cut) 2 else 0;
        const s = if (from >= slot.pos and !slot.hit and slot.end < slice.len)
            @max(from, slot.end -| back)
        else
            from;
        const found = switch (mode) {
            .cut => text_utils.findCutMarkerPos(slice, s),
            .none => std.mem.findNonePos(u8, slice, s, needle),
            .any => std.mem.findAnyPos(u8, slice, s, needle),
        };
        slot.* = .{ .pos = from, .end = found orelse slice.len, .hit = found != null };
    }
    return @min(slot.end, slice.len);
}

fn spanEnd(slice: []const u8, start: usize, auth_s: usize, is_json: bool, cache: *SpanCache) [2]usize {
    var i = start;
    while (i < slice.len) {
        const b = slice[i];
        if (std.mem.findScalar(u8, trimmed_bytes, b) != null) break;
        const esc = is_json and b == '\\';
        const skip = if (esc)
            i + 1 >= slice.len or std.mem.findScalar(u8, "nrt\"", slice[i + 1]) == null
        else
            std.mem.findScalar(u8, "\"'<>`", b) == null;
        if (skip) {
            i += if (esc) @min(2, slice.len - i) else 1;
            continue;
        }
        if (esc and slice[i + 1] != '"') break;
        const ws = findCached(slice, i, &cache.ws, trimmed_bytes, .any);
        const at = findCached(slice[0..ws], i, &cache.at, "@", .any);
        if (at < ws) {
            i += if (esc) 2 else 1;
        } else if ((!esc or slice[i + 1] == '"') and
            findCached(slice, auth_s, &cache.colon, ":", .any) < i and
            findCached(slice, auth_s, &cache.sep, "/?@#", .any) >= i and
            findCached(slice[0..ws], i, &cache.cut, "", .cut) < ws)
        {
            i += if (esc) 2 else 1;
        } else break;
    }
    const full = i;
    var excess: isize = 0;
    for (slice[start..full]) |b| excess += if (b == ')') @as(isize, 1) else if (b == '(') -1 else 0;
    while (i > start) {
        const b = slice[i - 1];
        const trailing = std.mem.findScalar(u8, "\"'<>`\\},;!?", b) != null or (b == ')' and excess > 0) or
            (b == ']' and !std.mem.endsWith(u8, slice[start..i], redacted_text)) or
            (b == '.' and (i - start < 2 or slice[i - 2] != '.'));
        if (trailing) i -= 1 else break;
        excess -= @intFromBool(b == ')');
    }
    return .{ i, full };
}

fn trimTrailingRule(text: []const u8, start: usize, end: usize, seg_end: usize, http: bool) Trim {
    if (end >= seg_end) return .{ .end = end };
    if (text[end] == ' ' and end - start >= 6 and std.mem.endsWith(u8, text[start..end], "Bearer")) {
        if (end - start == 6 or std.mem.findScalar(u8, "/?&=#", text[end - 7]) != null) return .{ .end = end - 6 };
        const prev = text[end - 7];
        const glued = !std.ascii.isAlphanumeric(prev) and std.mem.findScalar(u8, "-_.", prev) == null;
        return .{ .end = end, .glued = glued };
    }
    const q = std.mem.findNonePos(u8, text[0..seg_end], end, "\\") orelse seg_end;
    if (!http or q >= seg_end) return .{ .end = end };
    const has_quote = if (q == end)
        std.mem.findScalar(u8, "\"'<>`", text[q]) != null
    else
        (q - end) % 2 == 1 and (text[q] == '"' or text[q] == '\'');
    if (!has_quote) return .{ .end = end };
    var pos = start + (std.mem.findAny(u8, text[start..end], "?#") orelse return .{ .end = end }) + 1;
    while (std.mem.findScalarPos(u8, text[0..end], pos, '=')) |eq| {
        const k = if (eq > pos and isAssignmentNameByte(text[eq - 1]))
            lastRun(text[pos..eq], isAssignmentNameByte)
        else
            "";
        if (k.len > 0 and text_utils.isSecretKey(k) and !std.mem.eql(u8, text[eq + 1 .. end], redacted_text)) {
            return .{ .end = eq - k.len };
        }
        pos = @min((std.mem.findAnyPos(u8, text[0..end], eq + 1, "&#?") orelse end) + 1, end);
    }
    return .{ .end = end };
}

fn endsWithSecretParam(s: []const u8) bool {
    const q = std.mem.findAny(u8, s, "?#") orelse return false;
    const tail = s[q + 1 ..];
    const ps = if (std.mem.findLastAny(u8, tail, "&#?")) |j| j + 1 else 0;
    const eq = std.mem.findScalarPos(u8, tail, ps, '=') orelse return false;
    return isCredentialKey(tail[ps..eq]) and !std.mem.eql(u8, tail[eq + 1 ..], redacted_text);
}

fn httpSpan(text: []const u8, start: usize, after: usize, seg_end: usize, is_json: bool, cache: *SpanCache) ?Found {
    if (after >= seg_end or std.mem.findScalar(u8, trimmed_bytes, text[after]) != null) return null;
    const bounds = spanEnd(text[0..seg_end], start, after, is_json, cache);
    const raw_end = bounds[0];
    if (raw_end <= after) return null;
    const tr = trimTrailingRule(text, start, raw_end, seg_end, true);
    const keep = tr.end == raw_end and bounds[1] > raw_end and endsWithSecretParam(text[start..raw_end]);
    const tr_end = if (keep) bounds[1] else tr.end;
    const p = inspect(text[start..tr_end], 0);
    const end = if (tr_end > after and tr_end < raw_end and (p.whole or start + p.tail < tr_end)) raw_end else tr_end;
    var c = if (end != tr_end) inspect(text[start..end], 0) else p;
    if (p.whole) c.whole = true else c.tail = @min(c.tail, p.tail);
    const g = if (tr.glued) std.mem.findLastAny(u8, text[after .. raw_end - 6], "/?&=#") else null;
    if (tr.glued and g == null) c.whole = true else if (g) |j| c.tail = @min(c.tail, after + j + 1 - start);
    if (c.whole) return .{ .end = end, .first = .{ start, end } };
    if (c.ui_end > c.ui_start) {
        const tail = if (start + c.tail < end) start + c.tail else null;
        return .{ .end = end, .first = .{ start + c.ui_start, start + c.ui_end }, .tail = tail, .ui = true };
    }
    return .{ .end = end, .first = if (start + c.tail < end) .{ start + c.tail, end } else null };
}

pub noinline fn spanAt(
    text: []const u8,
    seg_start: usize,
    seg_end: usize,
    start: usize,
    is_json: bool,
    cache: *SpanCache,
) ?Found {
    const skipped = cache.skip_limit == seg_end and start > cache.skip_start and start < cache.skip_end;
    if (start >= seg_end or skipped) return null;
    if (cache.skip_limit != seg_end) {
        cache.skip_start = 0;
        cache.skip_end = 0;
        cache.skip_limit = seg_end;
    }
    var next_end: usize = 0;
    const out: ?Found = blk: {
        const slice = text[0..seg_end];
        if (schemeOf(slice[start..])) |sc| {
            break :blk httpSpan(text, start, start + sc.len + 3, seg_end, is_json, cache);
        }
        if (std.mem.startsWith(u8, slice[start..], "//")) {
            if (start > seg_start and (text[start - 1] == ':' or text[start - 1] == '/')) break :blk null;
            if (start >= cache.no_at.pos and start < cache.no_at.end) break :blk null;
            const ws = findCached(slice, start, &cache.ws, trimmed_bytes, .any);
            if (findCached(slice[0..ws], start, &cache.at, "@", .any) >= ws) break :blk null;
            const end = spanEnd(slice, start, start + 2, is_json, cache)[0];
            if (end > start + 2 and findCached(slice[0..end], start, &cache.at, "@", .any) < end) {
                break :blk .{ .end = end, .first = .{ start, end } };
            }
            cache.no_at = .{ .pos = start, .end = end };
            break :blk null;
        }
        if (start > seg_start and std.ascii.isAlphanumeric(text[start - 1]) and !afterEsc(text, seg_start, start)) {
            break :blk null;
        }
        if (hasSchemeAt(slice, start)) {
            const after = start + if (std.ascii.toLower(slice[start + 4]) == 's') @as(usize, 6) else 5;
            break :blk httpSpan(text, start, after, seg_end, is_json, cache);
        }
        const bad_at = findCached(slice, start, &cache.bad, trimmed_bytes ++ "\"'<>`=,;()[]{}/?#", .any);
        if (bad_at <= start + 1 or bad_at + 2 >= seg_end or
            !std.mem.eql(u8, slice[bad_at - 1 .. bad_at + 2], "://") or
            std.mem.findScalar(u8, trimmed_bytes, slice[bad_at + 2]) != null)
        {
            break :blk null;
        }
        const scheme = slice[start .. bad_at - 1];
        const after = bad_at + 2;
        const scheme_chars = plain_ascii[0 .. plain_ascii.len - 2];
        const is_uri = std.ascii.isAlphabetic(scheme[0]) and
            findCached(slice[0 .. bad_at - 1], start, &cache.nsc, scheme_chars, .none) >= bad_at - 1;
        if (!is_uri) {
            const ws = findCached(slice, after, &cache.ws, trimmed_bytes, .any);
            const skip_non_uri = findCached(slice[0..ws], after, &cache.at, "@", .any) >= ws or
                std.ascii.endsWithIgnoreCase(scheme, ":http") or std.ascii.endsWithIgnoreCase(scheme, ":https") or
                findCached(slice[0 .. bad_at - 1], start, &cache.colon, ":", .any) >= bad_at - 1;
            if (skip_non_uri) break :blk null;
        }
        const raw_end = spanEnd(slice, after, after, is_json, cache)[0];
        if (raw_end <= after) {
            next_end = after;
            break :blk null;
        }
        const tr = trimTrailingRule(text, start, raw_end, seg_end, false);
        const body = slice[after..tr.end];
        const ends_redacted = std.mem.endsWith(u8, body, redacted_text) and
            (body.len == redacted_text.len or body[body.len - redacted_text.len - 1] == '/');
        const b_end = if (ends_redacted) body.len - redacted_text.len else body.len;
        const host = body[0 .. std.mem.findAny(u8, body, "/?#") orelse body.len];
        const mask_whole = !is_uri or tr.glued or tr.end <= after or
            std.mem.find(u8, body, "//") != null or
            (b_end > 0 and !isPlainUri(body[host.len..b_end], host)) or
            text_utils.hostHoldsKey(host) or hasSecret(slice[start..tr.end]);
        break :blk if (mask_whole) .{ .end = raw_end, .first = .{ start, raw_end } } else .{ .end = tr.end };
    };
    if (out) |f| next_end = f.end;
    if (next_end > cache.skip_end) cache.skip_start = start;
    cache.skip_end = @max(cache.skip_end, next_end);
    return out;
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

fn scanPairs(raw: []const u8, start: usize, end: usize, fallback: usize, depth: u8) usize {
    var s = start;
    while (s < end) {
        const e = std.mem.findScalarPos(u8, raw[0..end], s, '&') orelse end;
        const pair = raw[s..e];
        if (hasSecret(pair)) return s;
        const eq = std.mem.findScalar(u8, pair, '=') orelse pair.len;
        if (!isPlain(pair[0..eq], false, false)) return s;
        if (eq < pair.len) {
            const val = pair[eq + 1 ..];
            const cred = isCredentialKey(pair[0..eq]) and !std.mem.eql(u8, val, redacted_text);
            if (cred) return s + eq + 1;
            if (!isPlain(val, false, false)) if (nestedCut(val, depth)) |k| return s + eq + 1 + k;
        }
        s = @min(e + 1, end);
    }
    return fallback;
}

noinline fn nestedCut(val: []const u8, depth: u8) ?usize {
    var buf: [2048]u8 = undefined;
    const pct = std.mem.findScalar(u8, val, '%') != null;
    if (depth >= 2 or std.mem.trimEnd(u8, val, trimmed_bytes).len < val.len or (pct and val.len > buf.len)) return 0;
    var n: usize = 0;
    var i: usize = 0;
    const d = std.fmt.charToDigit;
    while (pct and i < val.len) : (n += 1) {
        const e = val[i] == '%';
        if (e and i + 2 >= val.len) return 0;
        buf[n] = if (e) (d(val[i + 1], 16) catch return 0) * 16 + (d(val[i + 2], 16) catch return 0) else val[i];
        i += if (e) 3 else 1;
    }
    const sub = if (pct) buf[0..n] else val;
    const c = if (schemeOf(sub) != null and !(pct and sub[sub.len - 1] == '=')) inspect(sub, depth + 1) else return 0;
    return if (c.whole or c.ui_end > 0) 0 else if (c.tail < sub.len) (if (pct) 0 else c.tail) else null;
}

/// Whether a non-http(s) URI's host/port (or empty host for `scheme:///path`) and remaining
/// path/query/fragment (trimmed of trailing `/[redacted]`) are all plain and safe.
noinline fn isPlainUri(rest: []const u8, host: []const u8) bool {
    const ok_host = host.len == 0 or switch (hostEnd(host)) {
        .end => |he| he == host.len or (he + 1 < host.len and isPort(host[he + 1 ..])),
        .unreadable => false,
    };
    const p = std.mem.findAny(u8, rest, "?#") orelse rest.len;
    const h = std.mem.findScalarPos(u8, rest, p, '#') orelse rest.len;
    return ok_host and std.mem.findNone(u8, rest[0..p], "/" ++ plain_ascii) == null and
        (p == h or scanPairs(rest, p + 1, h, rest.len + 1, 2) > rest.len) and
        (h == rest.len or isSemver(rest[h + 1 ..]) or scanPairs(rest, h + 1, rest.len, rest.len + 1, 2) > rest.len);
}

/// Whether a fragment is a tight `semver:` constraint (`0-9A-Za-z.+-^~`) with no secret token.
noinline fn isSemver(f: []const u8) bool {
    return f.len > 7 and std.mem.startsWith(u8, f, "semver:") and
        std.mem.findNone(u8, f[7..], plain_ascii[0..65] ++ "^~") == null and !text_utils.hasSecretTokenCutShort(f);
}

/// Whether an http(s) path segment is plain with balanced parens and at most `%20`/`%28`/`%29`
/// or valid safe percent-encoded UTF-8, with no secret token before or after decoding.
noinline fn isSafePath(part: []const u8, allow_at: bool) bool {
    if (std.mem.findAny(u8, part, "%()") == null) return isPlain(part, false, allow_at);
    var buf: [2048]u8 = undefined;
    if (part.len > buf.len or std.mem.findScalar(u8, part, ' ') != null) return false;
    var n: usize, var i: usize = .{ 0, 0 };
    while (i < part.len) : (n += 1) {
        const e = part[i] == '%';
        if (e and i + 2 >= part.len) return false;
        buf[n] = if (e) (std.fmt.charToDigit(part[i + 1], 16) catch return false) * 16 + (std.fmt.charToDigit(part[i + 2], 16) catch return false) else part[i];
        if (e and buf[n] < 0x80 and std.mem.findScalar(u8, " ()", buf[n]) == null) return false;
        i += if (e) 3 else 1;
    }
    return isPlain(buf[0..n], true, allow_at) and !text_utils.hasSecretTokenCutShort(buf[0..n]);
}

// `allow_space` is true only from `isSafePath` (after rejecting raw `' '`), enabling decoded `%20` and balanced parens.
noinline fn isPlain(part: []const u8, allow_space: bool, allow_at: bool) bool {
    if (std.mem.eql(u8, part, redacted_text)) return true;
    var has_hi = false;
    var parens: usize = 0;
    var i: usize = 0;
    while (i < part.len) {
        const b = part[i];
        if (b < 0x80) {
            i += 1;
            if (std.mem.findScalar(u8, plain_ascii, b) != null or (allow_at and b == '@') or (allow_space and b == ' ')) continue;
            if (!allow_space or (b != '(' and (b != ')' or parens == 0))) return false;
            parens = if (b == '(') parens + 1 else parens - 1;
        } else {
            const len = std.unicode.utf8ByteSequenceLength(b) catch return false;
            if (i + len > part.len) return false;
            const cp = switch (len) {
                2 => std.unicode.utf8Decode2(part[i..][0..2].*),
                3 => std.unicode.utf8Decode3(part[i..][0..3].*),
                4 => std.unicode.utf8Decode4(part[i..][0..4].*),
                else => return false,
            } catch return false;
            switch (cp) {
                0x00a0, 0x1680, 0x2000...0x200a, 0x202f, 0x205f, 0x3000 => return false,
                0x034f, 0x115f...0x1160, 0x2800, 0x3164 => return false,
                0xfe00...0xfe0f, 0xfe50...0xfe6f, 0xff00...0xffef, 0xfffd => return false,
                else => {},
            }
            has_hi = true;
            i += len;
        }
    }
    return parens == 0 and (!has_hi or text_utils.isLinkAddressText(part));
}

fn hasSecret(part: []const u8) bool {
    if (text_utils.hasSecretTokenCutShort(part)) return true;
    if (std.mem.find(u8, part, "%20") == null) return false;
    var buf: [256]u8 = undefined;
    var n: usize = 0;
    var i: usize = 0;
    while (i < part.len) : (n += 1) {
        if (n == buf.len) return true;
        const sp = std.mem.startsWith(u8, part[i..], "%20");
        buf[n] = if (sp) ' ' else part[i];
        i += if (sp) 3 else 1;
    }
    return text_utils.hasSecretTokenCutShort(buf[0..n]);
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

/// Whether a query or fragment key names a credential, compared in any case.
fn isCredentialKey(raw_key: []const u8) bool {
    if (raw_key.len > max_compared_key_bytes) return true;
    if (text_utils.isSecretKey(raw_key) or text_utils.isSecretKey(lastRun(raw_key, isAssignmentNameByte))) return true;
    const word = lastRun(raw_key, std.ascii.isAlphanumeric);
    for (url_credential_words) |exact| {
        if (std.ascii.eqlIgnoreCase(word, exact)) return true;
    }
    for (url_credential_key_parts) |part| {
        if (text_utils.containsIgnoreCase(raw_key, part)) return true;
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
    .{ .input = "https://example.com/x;token=tok_test_TOP1", .hidden = &.{"tok_test_TOP1"}, .known_limit = false },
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
        "https://example.com/p?keyword=x&sigma=y&design=z#monkey=w",
        "https://example.com/caf\u{e9}?q=\u{65e5}",
    };
    for (urls) |url| try expectDisplay(url, url);
    try expectDisplay("https://example.com/docs", " \t https://example.com/docs\r\n");
}

test "url_reader hides user info and credential values and keeps the rest" {
    try expectDisplay(
        "https://[redacted]@example.com:8080/p?q=zig&token=[redacted]",
        "https://user:pw@example.com:8080/p?q=zig&token=tok_test_1#access_token=tok_test_2&x=1",
    );
    try expectDisplay("https://[redacted]@example.com/", "https://a@b@example.com/");
    try expectDisplay("https://[redacted]@[2606:4700::1]:443/x", "https://u:p@[2606:4700::1]:443/x");
    try expectDisplay(
        "https://example.com/p?key=[redacted]",
        "https://example.com/p?key=a&sig=b&X-Amz-Signature=c&%74oken=d&Api_Key=e",
    );
    try expectDisplay("https://example.com/p?sig=[redacted]", "https://example.com/p?sig=b");
    try expectDisplay("https://example.com/p?X-Amz-Signature=[redacted]", "https://example.com/p?X-Amz-Signature=c");
    try expectDisplay("https://example.com/p?[redacted]", "https://example.com/p?%74oken=d");
    try expectDisplay("https://example.com/p?Api_Key=[redacted]", "https://example.com/p?Api_Key=e");
    try expectDisplay("https://example.com/p?[redacted]", "https://example.com/p?a?sig=x&b=1");
    try expectDisplay("https://example.com/p#[redacted]", "https://example.com/p#/cb?sig=x&state=x");
    try expectDisplay("https://example.com/p?[redacted]", "https://example.com/p?q=sk-abcdefghijklmnopqrstuvwxyz123456");
    try expectDisplay("https://example.com/p?flag&=x&a=&token=", "https://example.com/p?flag&=x&a=&token=");
    try expectDisplay("https://example.com/p?token=[redacted]", "https://example.com/p?token=x=y");
    try expectDisplay("https://example.com/p?sig=[redacted]", "https://example.com/p?sig=x=HOSTILE");
    try expectDisplay(
        "https://example.com/p?next=https://other.example/cb?token=[redacted]",
        "https://example.com/p?next=https://other.example/cb?token=abc&q=a=b",
    );
    try expectDisplay("https://example.com/p#=[redacted]", "https://example.com/p#=#/cb?X-Amz-Signature=v");
    try expectDisplay("https://example.com/p?a=1&[redacted]", "https://example.com/p?a=1&ghp_" ++ fake_github_token_body ++ "&b=2");
    try expectDisplay("https://example.com/p?[redacted]", "https://example.com/p?ghp_" ++ fake_github_token_body ++ "=1");
    try expectDisplay("https://example.com/p#[redacted]", "https://example.com/p#sk-" ++ fake_api_key_body);
    try expectDisplay("https://example.com/p#[redacted]", "https://example.com/p#frag?a=1#b");
    try expectDisplay("https://example.com/p?" ++ text_utils.repeat("k", 300) ++ "=[redacted]", "https://example.com/p?" ++ text_utils.repeat("k", 300) ++ "=v");
}

test "url_reader hides nested URLs in a query or fragment value" {
    try expectDisplay("https://example.com/[redacted]", "https://example.com/p?next=https://user:tok_test_N1@other.com/x");
    try expectDisplay("https://example.com/[redacted]", "https://example.com/p#https://user:tok_test_N2@other.com/x");
    try expectDisplay("https://example.com/[redacted]", "https://example.com/p?cb=http://user:tok_test_N3@other.com/x");
    try expectDisplay("https://example.com/[redacted]", "https://example.com/p?next=HTTPS://user:tok_test_N4@other.com/x&q=zig");
    try expectDisplay("https://example.com/[redacted]", "https://example.com/p?next=https://user:tok_test_N5@other.com/cb?token=tok_test_N6");
    try expectDisplay("https://example.com/[redacted]", "https://example.com/p?db=postgres://user:tok_test_N7@db/prod");
    try expectDisplay("https://example.com/[redacted]", "https://example.com/p?next=https://user:pw@host:tok_test_N8/x&q=zig");
    try expectDisplay("https://example.com/[redacted]", "https://example.com/p?a=1;DATABASE_URL=postgres://user:SECRET@db/prod");
    try expectDisplay(
        "https://a.example/?n=https://b.example/?n=https://c.example/?n=[redacted]",
        "https://a.example/?n=https://b.example/?n=https://c.example/?n=https://d.example/?n=https://e.example/x",
    );
    try expectDisplay("https://example.com/p?next=https://other.com/docs?q=zig&page=2", "https://example.com/p?next=https://other.com/docs?q=zig&page=2");
    try expectDisplay("https://example.com/p#[redacted]", "https://example.com/p#https://other.com/x");
    try expectDisplay("https://example.com/login?redirect=http://localhost:3000/cb", "https://example.com/login?redirect=http://localhost:3000/cb");
    try expectDisplay("https://example.com/p?q=[redacted]", "https://example.com/p?q=see+https://other.com/a");
    try expectStableDisplay("https://example.com/p?next=https://user:tok_test_N9@other.com/x#https://u:p@o.com/?n=https://u:p@d.com/");
}

test "url_reader hides a URL inside the path" {
    try expectDisplay("https://example.com/[redacted]", "https://example.com/r/https://user:tok_test_P1@other.com/x");
    try expectDisplay("https://example.com/[redacted]", "https://example.com/r/HTTP://user:tok_test_P2@other.com");
    try expectDisplay("https://example.com/[redacted]", "https://example.com/r/https://user:tok_test_P3@other.com/cb?token=tok_test_P4");
    try expectDisplay("https://example.com/[redacted]", "https://example.com/r/https://user:pw@host:tok_test_P5/x?q=zig");
    try expectDisplay("https://example.com/[redacted]", "https://example.com/files/s3://user:tok_test_P6@bucket/key#top");
    try expectDisplay(
        "https://a.example/r/[redacted]",
        "https://a.example/r/https://b.example/r/https://c.example/r/https://d.example/r/https://e.example/x",
    );
    try expectDisplay("https://web.archive.org/web/2020/[redacted]", "https://web.archive.org/web/2020/https://example.com/docs");
    try expectDisplay("https://example.com/r/[redacted]", "https://example.com/r/http://localhost:3000/cb?q=zig");
    try expectStableDisplay("https://example.com/r/https://user:tok_test_P7@other.com/x/https://u:p@o.com:x/y");
}

test "url_reader hides the value of every key that maskSecrets hides" {
    try expectDisplay("https://example.com/p?DATABASE_URL=[redacted]", "https://example.com/p?DATABASE_URL=prod-db&a=1");
    try expectDisplay("https://example.com/p?a=[redacted]", "https://example.com/p?a=1;database_url=prod-db");
    try expectDisplay("https://example.com/p#[redacted]", "https://example.com/p#x;passwd=hunter2");
}

test "url_reader hides a URL whose name host holds a sub-delim, such as a URL joined to the next one by `;` or `,`" {
    try expectDisplay("https://example.com/p?a=[redacted]", "https://example.com/p?a=https://a.com;token=tok_test_REG1");
    try expectDisplay("https://example.com/[redacted]", "https://example.com/p?a=https://a.com;b=https://user:tok_test_ADV1@b.com/y");
    try expectDisplay("https://example.com/[redacted]", "https://example.com/p?list=https://a.com,https://user:tok_test_ADV2@b.com/y");
    try expectDisplay("https://example.com/[redacted]", "https://example.com/p?a=https://a.com;DATABASE_URL=postgres://user:tok_test_ADV3@db/prod");
    try expectDisplay("https://example.com/[redacted]", "https://example.com/r/https://a.com,https://user:tok_test_ADV6@b.com/x");
    try expectDisplay("[redacted URL]", "https://a.com;b=https://user:tok_test_ADV7@b.com/y");
    inline for ("!$&'()*+,;=") |byte| {
        try std.testing.expect(read("https://a" ++ [_]u8{byte} ++ "b.com/x") == .unreadable);
        try std.testing.expect(read("https://user@a" ++ [_]u8{byte} ++ "b.com:443/x") == .unreadable);
    }
}

test "url_reader hides `;` parameters in paths and nested URLs" {
    try expectDisplay("https://example.com/p?a=https://a.com/[redacted]", "https://example.com/p?a=https://a.com/x;token=tok_test_REG2");
    try expectDisplay("https://example.com/p?a=https://a.com/[redacted]", "https://example.com/p?a=https://a.com/x;token=tok_test_P8/y&q=zig");
    try expectDisplay("https://example.com/r/[redacted]", "https://example.com/r/https://a.com/x;v=1;Api_Key=tok_test_P9/y?q=zig");
    try expectDisplay("https://example.com/p#[redacted]", "https://example.com/p#https://a.com/x;%74oken=tok_test_P10");
    try expectDisplay("https://example.com/[redacted]", "https://example.com/x;token=y");
}

test "url_reader hides URLs with `@` in query or fragment" {
    for ([_][]const u8{
        "https://example.com/p?next=https://user:1234&tok_test_ADV4@other.com/x",
        "https://example.com/p#https://user:pw&tok_test_ADV5@other.com/x",
        "https://example.com/p?next=https://u:p&tok_test_A1&x@other.com/x&token=tok_test_A2&q=zig",
        "https://example.com/p#https://user:pw&tok_test_A3?@other.com/x",
        "https://example.com/p?a=https://x.com/r/https://u:p&tok_test_A5@o.com/y",
        "https://example.com/p#https://o.com;token=tok_test_A6 &k=v@&xhttps://user:pw&tok_test_A7?@other.com/x",
        "https://example.com/p?next=https://a.com&email=me@x.com",
    }) |url| try expectDisplay("https://example.com/[redacted]", url);
    try expectDisplay("https://example.com/p?next=[redacted]", "https://example.com/p?next=https://user:pw&tok_test_A4?x&q=zig");
    try expectDisplay("https://example.com/p?a=[redacted]", "https://example.com/p?a=https://a.com;b=1&c=2");
}

test "url_reader hides a URL whose name host holds a byte that no host name holds, such as a URL joined to the next one by `}` or `_`" {
    try expectDisplay("[redacted URL]", "https://a.com}https://user:tok_test_BYP1@b.com/y");
    inline for ("}{\"_~`") |byte| {
        const joined = "https://a.com" ++ [_]u8{byte} ++ "https://user:tok_test_J1@b.com/y";
        try expectDisplay("[redacted URL]", joined);
        try expectDisplay("https://example.com/[redacted]", "https://example.com/p?a=" ++ joined);
        try expectDisplay("https://example.com/[redacted]", "https://example.com/r/" ++ joined);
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

test "url_reader hides a path that starts with `//` or has an `@` in its tail" {
    for ([_][]const u8{
        "http://https://user:tok_test_BYP7@b.com/y",
        "https://a.com-https://user:tok_test_BYP8@b.com/y",
        "https://[::1]://user:tok_test_BYP9@b.com/y",
        "https://a.com:443//user:tok_test_RP1@b.com/y",
        "https://[::1]:443//user:tok_test_RP2@b.com/y",
    }) |url| try expectDisplay("[redacted URL]", url);
    for ([_][]const u8{
        "https://example.com/p?a=http://https://user:tok_test_BYP10@b.com/y",
        "https://example.com/p?a=https://a.com-https://user:tok_test_BYP11@b.com/y",
        "https://example.com/r/https://a.com-https://user:tok_test_BYP12@b.com/y",
    }) |url| try expectDisplay("https://example.com/[redacted]", url);
    try expectDisplay("https://a.com/[redacted]", "https://a.com//user:pw?tok_test_RP3@b.com/y");
    try expectDisplay("https://a.com/[redacted]", "https://a.com//user:pw#tok_test_RP4@b.com/y");
    const joined_parameter = "https://example.com/p?next=http://a.comhttps://other.com%3Btoken=tok_test_RP5/&v=1";
    try expectDisplay("https://example.com/p?next=[redacted]", joined_parameter);
    try expectStableDisplay(joined_parameter);
    try expectDisplay("http://a.com-hTtP:/[redacted]", "http://a.com-hTtP://other.com;token=tok_test_RP6");
    try expectDisplay("http://https:/[redacted]", "http://https://host:tok_test_RP7/x");
    try expectDisplay("http://https:/[redacted]", "http://https://other.com/x;token=tok_test_RP8");
    try expectDisplay("https://example.com/[redacted]", "https://example.com//sk-" ++ fake_api_key_body ++ "/x");
    try expectStableDisplay("https://example.com//sk-" ++ fake_api_key_body ++ "/x");
    for ([_][2][]const u8{
        .{ "https://ttps:/[redacted]", "https://ttps://https://user:pas" },
        .{ "https://example.com/[redacted]", "https://example.com//a.https://user:pas" },
    }) |case| {
        try expectDisplay(case[0], case[1]);
        try expectStableDisplay(case[1]);
    }
    try expectDisplay("https://host:/x", "https://host:/x");
    try expectDisplay("https://example.com/a/[redacted]", "https://example.com/a//b/");
    try expectDisplay("https://example.com/[redacted]", "https://example.com//docs?page=2");
}

test "url_reader hides `%3B` and `@` in nested paths, queries, and fragments" {
    try expectDisplay("https://example.com/p?a=[redacted]", "https://example.com/p?a=https://a.com/x%3Btoken=tok_test_BYP13");
    try expectDisplay("https://example.com/r/[redacted]", "https://example.com/r/https://a.com/x%3bApi_Key=tok_test_P11/y?q=zig");
    try expectDisplay("https://example.com/[redacted]", "https://example.com/x%3Btoken=y");
    for ([_][]const u8{
        "https://example.com/p#https://user:1234&tok_test_BYP14?@other.com/x",
        "https://example.com/p?next=https://user:1234&tok_test_F3A/@other.com/x&q=zig",
        "https://example.com/p?next=https://user:1234&tok_test_F3B#@other.com/x",
        "https://example.com/p?next=https://user:1234&a/b&tok_test_LEAK1#@other.com/x",
        "https://example.com/p?next=https://user:1234&a?b&tok_test_LEAK2#@other.com/x",
        "https://example.com/p?next=https://user:pw&a/b&tok_test_LEAK3#@other.com/x",
        "https://example.com/p?next=HTTPS://user:1234&a/b&tok_test_LEAK4&q=zig#@other.com/x",
        "https://example.com/p?next=https://user:1234&a@/b&tok_test_LEAK5@other.com/x",
        "https://example.com/p?next=https://user:1234&a@?b&tok_test_LEAK6@other.com/x",
        "https://example.com/p#https://user:1234&a@/b&tok_test_LEAK7@other.com/x",
        "https://example.com/p?next=https://user:1234&a@/b&tok_test_LEAK8@other.com/x&q=zig",
        "https://example.com/p?next=https://user:1234&a%40/b&tok_test_LEAK9@other.com/x",
        "https://example.com/p?next=https://user:pw&tok_test_R1@other.com/x&token=tok_test_R2&e=me@y.com",
        "https://example.com/p?next=https://user:pw&tok_test_R3[@other.com/x&%74oken=tok_test_R4#@other.com/x",
    }) |url| try expectDisplay("https://example.com/[redacted]", url);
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

test "maskSecretsCutShort shows no secret of a joined URL, `//` path, `%3B` parameter, or `&` after a numeric password" {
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
            try std.testing.expect(std.mem.find(u8, try text_utils.maskSecretsCutShort(arena, text), "tok_test_") == null);
        }
        const shown = try displayAlloc(arena, url);
        try std.testing.expect(std.mem.find(u8, shown, "tok_test_") == null);
        try std.testing.expectEqualStrings(shown, try displayAlloc(arena, shown));
    }
}

test "a URL shows a key that a cut marker ends as it shows a whole one, and no surface keeps the key" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for ([_]struct { url: []const u8, shown: []const u8, secret: []const u8 }{
        .{ .url = "https://example.com/hooks/ghp_SplitSecret123456...", .shown = "https://example.com/hooks/[redacted]", .secret = "SplitSecret" },
        .{ .url = "https://example.com/p?x=sk-proj-abc...", .shown = "https://example.com/p?[redacted]", .secret = "sk-proj" },
        .{ .url = "https://example.com/p?token=[redacted]&x=ghp_SplitSecret123456...", .shown = "https://example.com/p?token=[redacted]&[redacted]", .secret = "SplitSecret" },
        .{ .url = "https://example.com/p#ghp_SplitSecret123456\u{2026}", .shown = "https://example.com/p#[redacted]", .secret = "SplitSecret" },
        .{ .url = "https://example.com/r?next=https://sk-proj-abc.../x", .shown = "https://example.com/r?[redacted]", .secret = "sk-proj" },
    }) |case| {
        const shown = try displayAlloc(arena, case.url);
        try std.testing.expectEqualStrings(case.shown, shown);
        try std.testing.expectEqualStrings(shown, try displayAlloc(arena, shown));

        const text = try std.mem.concat(arena, u8, &.{ "web_fetch failed: ", case.url, " rejected" });
        const masked = try text_utils.maskSecretsCutShort(arena, text);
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
        const masked = try text_utils.maskSecretsCutShort(arena, text);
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
        const masked = try text_utils.maskSecretsCutShort(arena, text);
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
        const masked = try maskForDisplay(arena, text);
        for ([_][]const u8{ "opaqueSuffix", "IOSFODNN7", "sk-proj" }) |secret| {
            if (std.mem.find(u8, masked, secret) != null) {
                std.debug.print("\nmasked: {s}\n", .{masked});
                return error.SecretShown;
            }
        }
    }
    // A URL that ends at a quote with no backslash before it reads as before.
    try std.testing.expectEqualStrings(
        "upstream refused \"[redacted]\" here",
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
    // Non-plain nested paths and `//` paths cut at the non-plain segment.
    try expectDisplay("https://example.com/p/[redacted]", "https://example.com/p/https://docs.example.com/x");
    try expectDisplay("https://example.com/[redacted]", "https://example.com//docs.example.com/x");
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
        "https://api.example.com/v1/[redacted]",
        "https://api.example.com/v1/ghp_" ++ fake_github_token_body ++ "/x",
    );
    try expectDisplay(
        "https://hooks.example.com/services/[redacted]",
        "https://hooks.example.com/services/sk-" ++ fake_api_key_body ++ "?q=zig",
    );
    try expectDisplay("https://example.com/[redacted]", "https://example.com/xoxb-" ++ fake_api_key_body);
    try expectDisplay("https://example.com/a/[redacted]", "https://example.com/a//b/");
    for ([_][]const u8{
        "https://example.com/docs/v1/api-key-rotation",
        "https://medium.com/@writer/post",
        "https://example.com/sk-short/x",
        "https://example.com/tok_test_123/x",
    }) |url| try expectDisplay(url, url);
    try expectStableDisplay("https://api.example.com/v1/ghp_" ++ fake_github_token_body ++ "/x/sk-" ++ fake_api_key_body);
    try std.testing.expectEqualStrings("[redacted]", shownSegment("ghp_" ++ fake_github_token_body));
    try std.testing.expectEqualStrings("api-key-rotation", shownSegment("api-key-rotation"));
}

test "single_url_rule: known corpus hidden in display and free text" {
    const alloc = std.testing.allocator;
    const url_cases = @import("url_reader_cases.zig");
    const rows: []const url_cases.LeakCase = &url_cases.cases;
    try std.testing.expectEqual(@as(usize, 166), rows.len);
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    var in_scope: usize = 0;
    for (rows) |row| {
        errdefer std.debug.print("case {s}: {f}\n", .{ row.id, std.zig.fmtString(row.input) });
        const shown = try displayAlloc(alloc, row.input);
        defer alloc.free(shown);
        for (row.secrets) |s| try std.testing.expect(std.mem.find(u8, shown, s) == null);
        for (shown) |b| try std.testing.expect(b >= 0x20 and b != 0x7f);
        try expectDisplay(shown, shown);
        if (!row.free_text_out_of_scope) {
            in_scope += 1;
            _ = arena.reset(.retain_capacity);
            const masked = try text_utils.maskSecretsCutShort(arena.allocator(), row.input);
            for (row.secrets) |s| try std.testing.expect(std.mem.find(u8, masked, s) == null);
            try std.testing.expectEqualStrings(masked, try text_utils.maskSecretsCutShort(arena.allocator(), masked));
        }
    }
    try std.testing.expectEqual(@as(usize, 158), in_scope);
}

test "single_url_rule: twelve everyday harmless links stay unchanged" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const both = [_][]const u8{
        "https://www.npmjs.com/package/@types/node",
        "https://unpkg.com/react@18/index.js",
        "https://medium.com/@writer/post",
        "https://github.com/a/b/blob/main/My%20File.md",
        "https://github.com/a/b/blob/main/README.md#L10-L20",
        "https://example.com/search?q=zig+uri",
        "http://localhost:3000/api/health",
        "http://[::1]:8080/status",
        "https://docs.example.com/guide#install",
        "https://example.com/caf\u{e9}/menu",
        "https://github.com/org/repo.git",
        "https://unpkg.com/@scope/pkg@1.2.3/index.js",
    };
    for (both) |u| {
        errdefer std.debug.print("url: {s}\n", .{u});
        try expectDisplay(u, u);
        _ = arena.reset(.retain_capacity);
        try std.testing.expectEqualStrings(u, try text_utils.maskSecretsCutShort(arena.allocator(), u));
    }
    for ([_][]const u8{ "[docs](https://example.com/docs)", "git@github.com:org/repo.git" }) |t| {
        _ = arena.reset(.retain_capacity);
        try std.testing.expectEqualStrings(t, try text_utils.maskSecretsCutShort(arena.allocator(), t));
    }
}

test "single_url_rule: documented path-at limit and normal-host checks" {
    const alloc = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    // A plain path segment containing @ on a normal dotted host without userinfo, port, or query/fragment @ is kept as written.
    const kept = "https://user.name/pw@1.2.3.4";
    try expectDisplay(kept, kept);
    try std.testing.expectEqualStrings(kept, try text_utils.maskSecretsCutShort(arena.allocator(), kept));
    const Case = struct { in: []const u8, secret: ?[]const u8 = null, exact: ?[]const u8 = null };
    const cases = [_]Case{
        .{ .in = "https://user:1234/tok_test_1@evil.com", .secret = "tok_test_1" },
        .{ .in = "https://tok-test-a./@writer", .secret = "tok-test-a" },
        .{ .in = "https://.tok-test-a/@writer", .secret = "tok-test-a" },
        .{ .in = "https://../@writer" },
        .{ .in = "https://example.com/u:tok_test_AT1/@b.com/x", .secret = "tok_test_AT1" },
        .{ .in = "https://example.com/search?email=alice@example.com", .exact = "https://example.com/[redacted]" },
        .{ .in = "https://example.com/@sk-1234567890123456", .secret = "sk-1234567890123456" },
        .{ .in = "https://example.com/sk-1234567890123456@18", .secret = "sk-1234567890123456" },
    };
    for (cases) |c| {
        errdefer std.debug.print("in: {s}\n", .{c.in});
        const shown = try displayAlloc(alloc, c.in);
        defer alloc.free(shown);
        _ = arena.reset(.retain_capacity);
        const masked = try text_utils.maskSecretsCutShort(arena.allocator(), c.in);
        for ([_][]const u8{ shown, masked }) |out| {
            if (c.exact) |want| {
                try std.testing.expectEqualStrings(want, out);
            } else {
                try std.testing.expect(!std.mem.eql(u8, c.in, out));
                try std.testing.expect(std.mem.find(u8, out, "[redacted") != null);
                if (c.secret) |s| try std.testing.expect(std.mem.find(u8, out, s) == null);
            }
        }
    }
    for ([_]struct { in: []const u8, disp: []const u8, free: []const u8 }{
        .{ .in = "https://h/r/https://a.com/p?email=a@b.com", .disp = "[redacted URL]", .free = "[redacted]" },
        .{ .in = "https://h/?next=https://a.com#section", .disp = "https://h/?next=https://a.com#section", .free = "https://h/?next=https://a.com#section" },
        .{ .in = "https://h/?next=https://a.com/x#section@1", .disp = "[redacted URL]", .free = "[redacted]" },
    }) |n| {
        const disp = try displayAlloc(alloc, n.in);
        defer alloc.free(disp);
        _ = arena.reset(.retain_capacity);
        const free = try text_utils.maskSecretsCutShort(arena.allocator(), n.in);
        errdefer std.debug.print("nested {s}: disp={s} free={s}\n", .{ n.in, disp, free });
        try std.testing.expectEqualStrings(n.disp, disp);
        try std.testing.expectEqualStrings(n.free, free);
    }
}

test "single_url_rule: space escape, unicode, fragment, and edge cases" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const Pair = struct { in: []const u8, want: []const u8 };
    const display_cases = [_]Pair{
        .{ .in = "https://example.com/p/foo%20sk-1234567890123456", .want = "https://example.com/p/[redacted]" },
        .{ .in = "https://example.com/p/Bearer%20secret1234567890123456", .want = "https://example.com/p/[redacted]" },
        .{ .in = "https://example.com/p?sig%20=tok_test_S1", .want = "https://example.com/p?[redacted]" },
        .{ .in = "https://example.com/p?key%20=tok_test_K1", .want = "https://example.com/p?[redacted]" },
        .{ .in = "https://example.com/p/a%20" ++ text_utils.repeat("b", 2050), .want = "https://example.com/p/[redacted]" },
        .{ .in = "https://example.com/caf%C3%A9/menu", .want = "https://example.com/caf%C3%A9/menu" },
        .{ .in = "https://example.com/#token=#tok_test_M1", .want = "https://example.com/#token=[redacted]" },
        .{ .in = "https://example.com/p?token=#tok_test_M1", .want = "https://example.com/p?token=[redacted]" },
        .{ .in = "https://example.com/p?tok_test_M1=sk-1234567890123456", .want = "https://example.com/p?[redacted]" },
        .{ .in = "https://example.com/p?token=", .want = "https://example.com/p?token=" },
        .{ .in = "https://example.com/x;token=tok_test_TOP1", .want = "https://example.com/[redacted]" },
    };
    for (display_cases) |c| {
        errdefer std.debug.print("in: {s}\n", .{c.in});
        try expectDisplay(c.want, c.in);
    }
    for ([_][]const u8{ "\u{202e}", "\u{009b}", "\u{00a0}", "\u{ff20}", "\u{fe6b}", "\u{034f}" }) |ch| {
        _ = arena.reset(.retain_capacity);
        const u = try std.mem.concat(arena.allocator(), u8, &.{ "https://example.com/p", ch, "x" });
        try expectDisplay("https://example.com/[redacted]", u);
    }
    for ([_]Pair{
        .{ .in = "API_KEY=[redacted URL]tok_test_TAIL", .want = "API_KEY=[redacted]" },
        .{ .in = "API_KEY=https://u:p\"@example.com/p?sig=tok_test_C", .want = "API_KEY=[redacted]" },
        .{ .in = "https://TOKEN=1@example.com", .want = "[redacted]" },
        .{ .in = "https://user:password=1@example.com", .want = "[redacted]" },
        .{ .in = "[docs](https://example.com/docs).", .want = "[docs](https://example.com/docs)." },
        .{ .in = "postgres://bob:tok_test_P4@db/prod", .want = "[redacted]" },
        .{ .in = "postgresql://bob:tok_test_PG@db:5432/prod", .want = "[redacted]" },
        .{ .in = "mysql://bob:tok_test_MY@db:3306/prod", .want = "[redacted]" },
        .{ .in = "redis://:tok_test_RD@cache:6379/0", .want = "[redacted]" },
        .{ .in = "rediss://:tok_test_RDS@cache:6380/0", .want = "[redacted]" },
        .{ .in = "amqp://bob:tok_test_AQ@mq:5672/vhost", .want = "[redacted]" },
        .{ .in = "amqps://bob:tok_test_AQS@mq:5671/vhost", .want = "[redacted]" },
        .{ .in = "mongodb://bob:tok_test_MG@db:27017/prod", .want = "[redacted]" },
        .{ .in = "mongodb+srv://bob:tok_test_MGS@cluster.example/prod", .want = "[redacted]" },
        .{ .in = "estimated_tokens=279466", .want = "estimated_tokens=279466" },
        .{ .in = "prior_input_tokens=12", .want = "prior_input_tokens=12" },
        .{ .in = "max_output_tokens=4096", .want = "max_output_tokens=4096" },
        .{ .in = "prior_input_tokens=null", .want = "prior_input_tokens=null" },
        .{ .in = "estimated_tokens=null", .want = "estimated_tokens=null" },
        .{ .in = "{\"url\":\"https://example.com/p?token=\"}", .want = "{\"url\":\"https://example.com/p?token=\"}" },
        .{ .in = "{\"url\":\"https://\"}", .want = "{\"url\":\"https://\"}" },
        .{ .in = "\"http:\"", .want = "\"http:\"" },
        .{ .in = "file:///etc/passwd", .want = "file:///etc/passwd" },
        .{ .in = "https://a-Bearer 1234567890abcdef", .want = "https://a-Bearer 1234567890abcdef" },
        .{ .in = "https://a_Bearer 1234567890abcdef", .want = "[redacted] 1234567890abcdef" },
        .{ .in = "https://example.com/a_Bearer 1234567890abcdef", .want = "https://example.com/a_Bearer 1234567890abcdef" },
        .{ .in = "https://a.Bearer 1234567890abcdef", .want = "https://a.Bearer 1234567890abcdef" },
        .{ .in = "https://example.com/p?a=token=x\"", .want = "https://example.com/p?a=[redacted]\"" },
    }) |c| {
        _ = arena.reset(.retain_capacity);
        const m = try text_utils.maskSecretsCutShort(arena.allocator(), c.in);
        errdefer std.debug.print("in={s} got={s}\n", .{ c.in, m });
        try std.testing.expectEqualStrings(c.want, m);
        try std.testing.expectEqualStrings(c.want, try text_utils.maskSecretsCutShort(arena.allocator(), m));
    }
    for ([_]Pair{
        .{ .in = "err: {\"s\":\"ok\\npostgres://u:tok_test_E1@h/x\"}", .want = "tok_test_E1" },
        .{ .in = "err: {\"s\":\"ok\\nhttps:/u:tok_test_E2@h/x\"}", .want = "tok_test_E2" },
        .{ .in = "postgres://[::1]:tok_test_P4/prod", .want = "tok_test_P4" },
        .{ .in = "/postgres://u:tok_test_P4@h", .want = "tok_test_P4" },
        .{ .in = "//user:tok_test_N1@h/x", .want = "tok_test_N1" },
        .{ .in = ":443//user:tok_test_N2@h/x", .want = "tok_test_N2" },
        .{ .in = "https://user:\"tok_test_Q1\"@host", .want = "tok_test_Q1" },
        .{ .in = "https://user:12'tok_test_Q2@example.com/path", .want = "tok_test_Q2" },
        .{ .in = "token=123456", .want = "123456" },
        .{ .in = "max_tokens=123456789:AAHxxx", .want = "AAHxxx" },
        .{ .in = "max_tokens=123456...", .want = "123456" },
        .{ .in = "max_tokens=\"123456\"", .want = "123456" },
        .{ .in = "max_tokens=123456789012345678901", .want = "123456789012345678901" },
        .{ .in = "max_tokens=\"null\"", .want = "null" },
        .{ .in = "token=null", .want = "null" },
        .{ .in = "max_tokens=null123", .want = "null123" },
        .{ .in = "max_tokens=null...", .want = "null" },
        .{ .in = "see \"https://example.com/p?token-id=tok_test_S\"", .want = "tok_test_S" },
        .{ .in = "see \"https://example.com/p?token%=tok_test_S\"", .want = "tok_test_S" },
        .{ .in = "https://example.com/p?a.passwd=\"tok_test_Q\"", .want = "tok_test_Q" },
        .{ .in = "https://example.com/p?token=a&b=\"tok_test_Q\"", .want = "tok_test_Q" },
        .{ .in = "https://example.com/p?token=\\'tok_test_Q\\'", .want = "tok_test_Q" },
        .{ .in = "https://example.com/p?token=\\\\\\\"tok_test_Q\\\\\\\"", .want = "tok_test_Q" },
        .{ .in = "see \"https://example.com/p?a:tok_test_1;token=2\"", .want = "tok_test_1" },
        .{ .in = "https://example.com/p+Bearer 1234567890abcdef", .want = "1234567890abcdef" },
        .{ .in = "ftp://example.com/p+Bearer 1234567890abcdef", .want = "1234567890abcdef" },
        .{ .in = "https://example.com/p/caf\u{e9}Bearer 1234567890abcdef", .want = "1234567890abcdef" },
        .{ .in = "https://a+Bearer 1234567890abcdef", .want = "1234567890abcdef" },
        .{ .in = "https://example.com:Bearer 1234567890abcdef", .want = "1234567890abcdef" },
        .{ .in = "https://example.com/p/a:Bearer 1234567890abcdef", .want = "1234567890abcdef" },
        .{ .in = "ftp://example.com/p:Bearer 1234567890abcdef", .want = "1234567890abcdef" },
        .{ .in = "https://example.com/p?a=token=\"tok_test_Q\"", .want = "tok_test_Q" },
        .{ .in = "https://example.com/p?a=token=1#token=\"tok_test_Q\"", .want = "tok_test_Q" },
        .{ .in = "https://example.com/p?token=\"tok_test_Q\"", .want = "tok_test_Q" },
        .{ .in = "https://example.com/p?token='tok_test_Q'", .want = "tok_test_Q" },
        .{ .in = "https://example.com/p?token=<tok_test_Q>", .want = "tok_test_Q" },
        .{ .in = "https://example.com/p?token=`tok_test_Q`", .want = "tok_test_Q" },
        .{ .in = "https://example.com/p?token=\\\"tok_test_Q\\\"", .want = "tok_test_Q" },
        .{ .in = "{\"u\":\"https://example.com/p?token=\\\"tok_test_JSONQ\\\"\"}", .want = "tok_test_JSONQ" },
        .{ .in = "https://u:p@example.com/p?token=\"tok_test_Q\"", .want = "tok_test_Q" },
        .{ .in = "https://example.com/p?token=x=\"tok_test_Y z\"", .want = "tok_test_Y" },
        .{ .in = "https://example.com/p?sig=a&token=\"tok_test_Q\"", .want = "tok_test_Q" },
        .{ .in = "https://example.com/p/Bearer 1234567890abcdef", .want = "1234567890abcdef" },
        .{ .in = "ftp://example.com/p/Bearer 1234567890abcdef", .want = "1234567890abcdef" },
        .{ .in = "https://Bearer 1234567890abcdef", .want = "1234567890abcdef" },
        .{ .in = "https://u:pw\"tok_test_LEAK...", .want = "tok_test_LEAK" },
        .{ .in = "https://u:TOKEN=\"x\"tok_test_LEAK...", .want = "tok_test_LEAK" },
        .{ .in = "{\"s\":\"https://u:pw\\\"tok_test_LEAK...\"}", .want = "tok_test_LEAK" },
        .{ .in = "postgres://u:pw\"tok_test_LEAK...", .want = "tok_test_LEAK" },
        .{ .in = "https://\"user:tok_test_S\"@host", .want = "tok_test_S" },
        .{ .in = "https://'user:tok_test_S'@host", .want = "tok_test_S" },
        .{ .in = "postgres://\"user:tok_test_S\"@host", .want = "tok_test_S" },
        .{ .in = "https:=user:tok_test_S@host", .want = "tok_test_S" },
        .{ .in = "ftp://example.com//api.sk-proj-abc.../x", .want = "sk-proj" },
    }) |c| {
        _ = arena.reset(.retain_capacity);
        const m = try text_utils.maskSecretsCutShort(arena.allocator(), c.in);
        errdefer std.debug.print("in={s} got={s}\n", .{ c.in, m });
        try std.testing.expect(std.mem.find(u8, m, c.want) == null);
        try std.testing.expectEqualStrings(m, try text_utils.maskSecretsCutShort(arena.allocator(), m));
    }
    {
        _ = arena.reset(.retain_capacity);
        const m = try text_utils.maskSecretsCutShort(arena.allocator(), "{\"u\":\"https://example.com/p?token=abc\\nhello\"}");
        try std.testing.expect(std.mem.find(u8, m, "abc") == null and std.mem.find(u8, m, "hello") != null);
        try std.testing.expectEqualStrings(m, try text_utils.maskSecretsCutShort(arena.allocator(), m));
    }
    for ([_][]const u8{ "a//", "1://", "<https://a>" }) |unit| {
        _ = arena.reset(.retain_capacity);
        const many = try arena.allocator().alloc(u8, unit.len * 4000);
        for (0..4000) |i| @memcpy(many[i * unit.len ..][0..unit.len], unit);
        try std.testing.expectEqualStrings(many, try text_utils.maskSecretsCutShort(arena.allocator(), many));
    }
    {
        _ = arena.reset(.retain_capacity);
        const colons = try arena.allocator().alloc(u8, 4000 + 3 + 4000);
        @memset(colons[0..4000], ':');
        @memcpy(colons[4000..4003], "://");
        @memset(colons[4003..], 'x');
        try std.testing.expectEqualStrings(colons, try text_utils.maskSecretsCutShort(arena.allocator(), colons));
    }
    {
        _ = arena.reset(.retain_capacity);
        const a = arena.allocator();
        const dots = try a.alloc(u8, 8000);
        for (0..4000) |i| @memcpy(dots[i * 2 ..][0..2], "a.");
        const parens = try a.alloc(u8, 4000);
        @memset(parens, ')');
        const dp = try std.mem.concat(a, u8, &.{ dots, "://", parens });
        try std.testing.expectEqualStrings(dp, try text_utils.maskSecretsCutShort(a, dp));
        const bs = try a.alloc(u8, 4000);
        @memset(bs, 'b');
        const tq = try std.mem.concat(a, u8, &.{ "TOKEN='", dots, "://", bs, "'" });
        const tqm = try text_utils.maskSecretsCutShort(a, tq);
        try std.testing.expect(std.mem.find(u8, tqm, "bbbb") == null);
        try std.testing.expectEqualStrings(tqm, try text_utils.maskSecretsCutShort(a, tqm));
        const https = try a.alloc(u8, 20000);
        for (0..4000) |i| @memcpy(https[i * 5 ..][0..5], "http:");
        const ts = try std.mem.concat(a, u8, &.{ "TOKEN=x\n", https });
        try std.testing.expectEqualStrings("TOKEN=[redacted]\n[redacted]", try text_utils.maskToolSecrets(a, ts));
        for ([_][]const u8{
            "TOKEN=x\nabc\nhttps://u:TOKEN='tok_1'tok_test_LEAK",
            "TOKEN=x\nabc\npostgres://u:TOKEN='tok_1'tok_test_LEAK\nz",
        }) |in| {
            const tm = try text_utils.maskToolSecrets(a, in);
            errdefer std.debug.print("tool in={s} got={s}\n", .{ in, tm });
            try std.testing.expect(std.mem.find(u8, tm, "tok_test_LEAK") == null);
            try std.testing.expectEqualStrings(tm, try text_utils.maskToolSecrets(a, tm));
        }
        const r3c = try std.mem.concat(a, u8, &.{ "sk-", text_utils.repeat("A", 40), "\n", dots, "://", bs, "\"\nx" });
        const r3cm = try text_utils.maskToolSecrets(a, r3c);
        try std.testing.expect(std.mem.find(u8, r3cm, "AAAA") == null);
        try std.testing.expectEqualStrings(r3cm, try text_utils.maskToolSecrets(a, r3cm));
    }
}

test "single_url_rule: trace emits secret_redacted_v1 for URL masking" {
    const debug_trace = @import("debug_trace.zig");
    const alloc = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const cases = [_]struct { in: []const u8, secret: []const u8, fields: bool }{
        .{ .in = "https://user:tok_test_CTRL@example.com/x", .secret = "tok_test_CTRL", .fields = false },
        .{ .in = "https://tok_test_P2@example.com/y", .secret = "tok_test_P2", .fields = true },
        .{ .in = "postgres://bob:tok_test_P4@db/prod", .secret = "tok_test_P4", .fields = true },
    };
    for (cases) |c| {
        var tf = try debug_trace.TestTraceFile.start(alloc, "trace.log", "core");
        defer tf.deinit(alloc);
        _ = arena.reset(.retain_capacity);
        _ = try text_utils.maskSecretsCutShort(arena.allocator(), c.in);
        const log = try tf.finish(alloc, 16384);
        defer alloc.free(log);
        errdefer std.debug.print("in={s} log={s}\n", .{ c.in, log });
        try std.testing.expect(std.mem.find(u8, log, "event=secret_redacted_v1") != null);
        if (c.fields) {
            try std.testing.expect(std.mem.find(u8, log, "kind=") != null);
            try std.testing.expect(std.mem.find(u8, log, "bytes=") != null);
        }
        try std.testing.expect(std.mem.find(u8, log, c.secret) == null);
    }
}

test "single_url_rule: slash token across port or path boundary hides full token" {
    const alloc = std.testing.allocator;
    const suffix = text_utils.repeat("Fk0a", 14) ++ "Bc";
    comptime std.debug.assert(suffix.len == 58);
    const tok = "1//0" ++ suffix;
    const cases = [_][]const u8{
        "https://example.com:" ++ tok,
        "https://example.com/" ++ tok,
        "https://example.com/p+" ++ tok,
        "https://example.com:" ++ tok ++ "\"",
    };
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    for (cases) |input| {
        _ = arena_state.reset(.retain_capacity);
        const arena = arena_state.allocator();

        const shown = try displayAlloc(alloc, input);
        defer alloc.free(shown);
        const shown2 = try displayAlloc(alloc, shown);
        defer alloc.free(shown2);
        errdefer std.debug.print("displayAlloc in={s}\nout={s}\n", .{ input, shown });
        try std.testing.expect(std.mem.find(u8, shown, "1/") == null);
        try std.testing.expect(std.mem.find(u8, shown, "1//0") == null);
        try std.testing.expect(std.mem.find(u8, shown, "Fk0a") == null);
        try std.testing.expectEqualStrings(shown, shown2);

        const masked = try text_utils.maskSecrets(arena, input);
        const masked2 = try text_utils.maskSecrets(arena, masked);
        try std.testing.expect(std.mem.find(u8, masked, "1/") == null);
        try std.testing.expect(std.mem.find(u8, masked, "1//0") == null);
        try std.testing.expect(std.mem.find(u8, masked, "Fk0a") == null);
        try std.testing.expectEqualStrings(masked, masked2);

        const cut = try text_utils.maskSecretsCutShort(arena, input);
        const cut2 = try text_utils.maskSecretsCutShort(arena, cut);
        try std.testing.expect(std.mem.find(u8, cut, "1/") == null);
        try std.testing.expect(std.mem.find(u8, cut, "1//0") == null);
        try std.testing.expect(std.mem.find(u8, cut, "Fk0a") == null);
        try std.testing.expectEqualStrings(cut, cut2);
    }
}

test "single_url_rule: nested links without secrets stay visible up to depth 2" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const Case = struct { in: []const u8, want: []const u8, secret: ?[]const u8 = null };
    const cases = [_]Case{
        .{ .in = "https://login.example.com/?next=https://a.com/x", .want = "https://login.example.com/?next=https://a.com/x" },
        .{
            .in = "https://login.example.com/cb?next=https%3A%2F%2Fevil.com%2F%3Ftoken%3Dtok_test_ENC1",
            .want = "https://login.example.com/cb?next=[redacted]",
            .secret = "tok_test_ENC1",
        },
        .{
            .in = "https://cdn.example.com/file.zip?X-Amz-Signature=tok_test_SIG1&X-Amz-Expires=60",
            .want = "https://cdn.example.com/file.zip?X-Amz-Signature=[redacted]",
            .secret = "tok_test_SIG1",
        },
        .{
            .in = "https://docs.example.com/page?token=tok_test_T1&page=2",
            .want = "https://docs.example.com/page?token=[redacted]",
            .secret = "tok_test_T1",
        },
        .{ .in = "https://login.example.com/?next=https%3A%2F%2Fa.com%2Fx", .want = "https://login.example.com/?next=https%3A%2F%2Fa.com%2Fx" },
        .{ .in = "https://login.example.com/?next=https%253A%252F%252Fa.com%252Fx", .want = "https://login.example.com/?next=[redacted]" },
        .{ .in = "https://a.com/?next=https://b.com/?next=https://c.com/x", .want = "https://a.com/?next=https://b.com/?next=https://c.com/x" },
        .{
            .in = "https://a.com/?next=https%3A%2F%2Fb.com%2F%3Fnext%3Dhttps%253A%252F%252Fc.com%252Fx",
            .want = "https://a.com/?next=https%3A%2F%2Fb.com%2F%3Fnext%3Dhttps%253A%252F%252Fc.com%252Fx",
        },
        .{
            .in = "https://a.com/?next=https://b.com/?next=https://c.com/?token=tok_test_D2",
            .want = "https://a.com/?next=https://b.com/?next=https://c.com/?token=[redacted]",
            .secret = "tok_test_D2",
        },
        .{
            .in = "https://a.com/?next=https%3A%2F%2Fb.com%2F%3Fnext%3Dhttps%253A%252F%252Fc.com%252F%253Ftoken%253Dtok_test_D2E",
            .want = "https://a.com/?next=[redacted]",
            .secret = "tok_test_D2E",
        },
        .{
            .in = "https://a.com/?next=https://b.com/?next=https%3A%2F%2Fc.com%2F%3Ftoken%3Dtok_test_D2M",
            .want = "https://a.com/?next=[redacted]",
            .secret = "tok_test_D2M",
        },
        .{
            .in = "https://a.com/?next=https://b.com/?next=https://c.com/?next=https://d.com/x",
            .want = "https://a.com/?next=https://b.com/?next=https://c.com/?next=[redacted]",
        },
        .{
            .in = "https://a.com/?next=https%3A%2F%2Fb.com%2F%3Fnext%3Dhttps%253A%252F%252Fc.com%252F%253Fnext%253Dhttps%25253A%25252F%25252Fd.com%25252Fx",
            .want = "https://a.com/?next=[redacted]",
        },
        .{
            .in = "https://login.example.com/?next=https://evil.com/cb?token=tok_test_1",
            .want = "https://login.example.com/?next=https://evil.com/cb?token=[redacted]",
            .secret = "tok_test_1",
        },
        .{
            .in = "https://login.example.com/?next=https://evil.com/cb?token=tok_test_1&page=2",
            .want = "https://login.example.com/?next=https://evil.com/cb?token=[redacted]",
            .secret = "tok_test_1",
        },
        .{ .in = "https://login.example.com/?next=https%3A%2F%2Fa.com%2F%2", .want = "https://login.example.com/?next=[redacted]" },
        .{ .in = "https://login.example.com/?next=https%3A%2F%2Fa.com%2F%ZZ", .want = "https://login.example.com/?next=[redacted]" },
        .{ .in = "https://login.example.com/?next=https%3A%2F%2Fa.com%2F%+1", .want = "https://login.example.com/?next=[redacted]" },
        .{ .in = "https://login.example.com/?next=https%3A%2F%2Fa.com%2F%_1", .want = "https://login.example.com/?next=[redacted]" },
        .{ .in = "https://login.example.com/?next=https%3A%2F%2Fa.com%2F%00", .want = "https://login.example.com/?next=[redacted]" },
        .{
            .in = "https://login.example.com/?next=https%3A%2F%2Fuser%3Apw%40evil.com%2Fx",
            .want = "https://login.example.com/?next=[redacted]",
            .secret = "pw",
        },
        .{
            .in = "https://login.example.com/?next=https%3A%2F%2Fa.com%2F%3Femail%3Dx%40y.com",
            .want = "https://login.example.com/?next=[redacted]",
            .secret = "email",
        },
        .{ .in = "https://login.example.com/?token=https://a.com/x", .want = "https://login.example.com/?token=[redacted]" },
        .{ .in = "https://a.com/p?next=https%3A%2F%2Fb.com%2Fq%3Fauth-token%3D", .want = "https://a.com/p?next=[redacted]" },
    };
    const checkF4 = struct {
        fn run(a: std.mem.Allocator, scratch: std.mem.Allocator, in: []const u8) !struct { disp: []u8, free: []const u8 } {
            const disp = try displayAlloc(a, in);
            errdefer a.free(disp);
            const disp2 = try displayAlloc(a, disp);
            defer a.free(disp2);
            try std.testing.expectEqualStrings(disp, disp2);
            const free = try text_utils.maskSecretsCutShort(scratch, in);
            const free2 = try text_utils.maskSecretsCutShort(scratch, free);
            try std.testing.expectEqualStrings(free, free2);
            return .{ .disp = disp, .free = free };
        }
    }.run;
    for (cases) |c| {
        _ = arena_state.reset(.retain_capacity);
        const r = try checkF4(alloc, arena_state.allocator(), c.in);
        defer alloc.free(r.disp);
        errdefer std.debug.print("in={s}\ndisp={s}\nfree={s}\n", .{ c.in, r.disp, r.free });
        try std.testing.expectEqualStrings(c.want, r.disp);
        if (c.secret) |s| {
            try std.testing.expect(std.mem.find(u8, r.disp, s) == null);
            try std.testing.expect(std.mem.find(u8, r.free, s) == null);
        }
    }
    // Percent-encoded nested value over the 2048-byte decode cap is redacted.
    {
        _ = arena_state.reset(.retain_capacity);
        const a = arena_state.allocator();
        const outer = "https://login.example.com/?next=";
        const enc_prefix = "https%3A%2F%2Fa.com%2F";
        const pad_over = try a.alloc(u8, 2049 - enc_prefix.len);
        @memset(pad_over, 'a');
        const over = try std.mem.concat(a, u8, &.{ outer, enc_prefix, pad_over });
        const r = try checkF4(alloc, a, over);
        defer alloc.free(r.disp);
        try std.testing.expectEqualStrings("https://login.example.com/?next=[redacted]", r.disp);
    }
    // Slash tokens (raw and percent-encoded) inside nested links stay hidden.
    const suffix = text_utils.repeat("Fk0a", 14) ++ "Bc";
    for ([_][]const u8{
        "https://login.example.com/?next=https://a.com/1//0" ++ suffix,
        "https://login.example.com/?next=https://a.com:1//0" ++ suffix,
        "https://login.example.com/?next=https%3A%2F%2Fa.com%2F1%2F%2F0" ++ suffix,
        "https://login.example.com/?next=https://a.com/1%2F%2F0" ++ suffix,
    }) |in| {
        _ = arena_state.reset(.retain_capacity);
        const r = try checkF4(alloc, arena_state.allocator(), in);
        defer alloc.free(r.disp);
        errdefer std.debug.print("slash in={s}\ndisp={s}\nfree={s}\n", .{ in, r.disp, r.free });
        for ([_][]const u8{ r.disp, r.free }) |out| {
            try std.testing.expect(std.mem.find(u8, out, "1//0") == null);
            try std.testing.expect(std.mem.find(u8, out, "1%2F%2F0") == null);
            try std.testing.expect(std.mem.find(u8, out, "Fk0a") == null);
        }
    }
    // Trailing whitespace stays F4 idempotent.
    for ([_][]const u8{
        "https://login.example.com/?next=https://a.com/x ",
        "https://login.example.com/?next=https://a.com/x\t",
    }) |in| {
        _ = arena_state.reset(.retain_capacity);
        const r = try checkF4(alloc, arena_state.allocator(), in);
        defer alloc.free(r.disp);
    }
    // Free-text and JSON quoted nested token stays hidden and F4 idempotent.
    for ([_][]const u8{
        "https://login.example.com/?next=https://a.com/p?token=\"tok_test_Q1\"",
        "{\"u\":\"https://login.example.com/?next=https://a.com/p?token=\\\"tok_test_Q1\\\"\"}",
    }) |in| {
        _ = arena_state.reset(.retain_capacity);
        const r = try checkF4(alloc, arena_state.allocator(), in);
        defer alloc.free(r.disp);
        errdefer std.debug.print("quoted in={s}\ndisp={s}\nfree={s}\n", .{ in, r.disp, r.free });
        try std.testing.expect(std.mem.find(u8, r.disp, "tok_test_Q1") == null);
        try std.testing.expect(std.mem.find(u8, r.free, "tok_test_Q1") == null);
    }
    // Percent-encoded delimiters before a quoted nested credential key stay hidden and idempotent.
    for ([_][]const u8{
        "https://a.com/p?next=https%3A%2F%2Fb.com%2Fq%3Fauth-token=\"tok_test_E1\"",
        "{\"u\":\"https://a.com/p?next=https%3A%2F%2Fb.com%2Fq%3Fauth-token=\\\"tok_test_E1\\\"\"}",
        "https://a.com/p?next=https://b.com/q?a=1%26auth-token='tok_test_E1'",
    }) |in| {
        _ = arena_state.reset(.retain_capacity);
        const a = arena_state.allocator();
        const r = try checkF4(alloc, a, in);
        defer alloc.free(r.disp);
        const md = try maskForDisplay(a, in);
        const md2 = try maskForDisplay(a, md);
        errdefer std.debug.print("encoded quoted in={s}\ndisp={s}\nfree={s}\nmd={s}\n", .{ in, r.disp, r.free, md });
        try std.testing.expectEqualStrings(md, md2);
        try std.testing.expect(std.mem.find(u8, r.disp, "tok_test_E1") == null);
        try std.testing.expect(std.mem.find(u8, r.free, "tok_test_E1") == null);
        try std.testing.expect(std.mem.find(u8, md, "tok_test_E1") == null);
    }
    // Nested links followed by a Bearer token stay hidden in free text and idempotent everywhere.
    for ([_][]const u8{
        "https://a.com/p?next=https%3A%2F%2Fb.com%2Fq%3Fx=Bearer 1234567890abcdef",
        "https://a.com/p?next=https://Bearer 1234567890abcdef",
        "https://a.com/p?next=https://b.com/p?next=https://Bearer 1234567890abcdef",
        "https://u:p@a.com/p?next=https://Bearer 1234567890abcdef",
    }) |in| {
        _ = arena_state.reset(.retain_capacity);
        const a = arena_state.allocator();
        const r = try checkF4(alloc, a, in);
        defer alloc.free(r.disp);
        const md = try maskForDisplay(a, in);
        const md2 = try maskForDisplay(a, md);
        errdefer std.debug.print("bearer in={s}\ndisp={s}\nfree={s}\nmd={s}\n", .{ in, r.disp, r.free, md });
        try std.testing.expectEqualStrings(md, md2);
        try std.testing.expect(std.mem.find(u8, r.free, "1234567890abcdef") == null);
        try std.testing.expect(std.mem.find(u8, md, "1234567890abcdef") == null);
    }
}

test "single_url_rule: trailing punctuation query password is masked in free text" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const MaskFn = *const fn (std.mem.Allocator, []const u8) std.mem.Allocator.Error![]const u8;
    const fns = [_]struct { name: []const u8, f: MaskFn }{
        .{ .name = "maskSecretsCutShort", .f = text_utils.maskSecretsCutShort },
        .{ .name = "maskSecrets", .f = text_utils.maskSecrets },
        .{ .name = "maskForDisplay", .f = maskForDisplay },
    };
    const exact_cases = [_]struct { in: []const u8, want: []const u8 }{
        .{ .in = "https://example.com/p?password=!!!", .want = "https://example.com/p?password=[redacted]" },
        .{ .in = "https://example.com/p?password=abc!!!", .want = "https://example.com/p?password=[redacted]" },
        .{ .in = "https://example.com/p?a=1&password=!!!", .want = "https://example.com/p?a=1&password=[redacted]" },
        .{ .in = "https://example.com/p?token=abc&page=2)", .want = "https://example.com/p?token=[redacted])" },
        .{ .in = "https://example.com/p?password=abc\\\\", .want = "https://example.com/p?password=[redacted]" },
        .{ .in = "https://example.com/p?x-api-key=!!!", .want = "https://example.com/p?x-api-key=[redacted]" },
        .{ .in = "{\"u\":\"https://example.com/p?password=!!!\\nnext\"}", .want = "{\"u\":\"https://example.com/p?password=[redacted]\\nnext\"}" },
        .{ .in = "{\"u\":\"https://example.com/p?password=abc.\\nnext\"}", .want = "{\"u\":\"https://example.com/p?password=[redacted]\\nnext\"}" },
        .{ .in = "{\"u\":\"https://example.com/p?password=abc\\\"next\"}", .want = "{\"u\":\"https://example.com/p?password=[redacted]\\\"next\"}" },
        .{ .in = "[docs](https://example.com/docs)", .want = "[docs](https://example.com/docs)" },
    };
    const absent_cases = [_]struct { in: []const u8, absent: []const u8 }{
        .{ .in = "https://example.com/p?next=https://a.com/p?password=!!!", .absent = "!!!" },
        .{ .in = "https://example.com/p?password=abc...", .absent = "abc" },
    };
    const json_in = "{\"u\":\"https://example.com/p?password=abc\\\\\"}";
    const idem_in = "https://example.com/p?password=[redacted]!";
    for (fns) |entry| {
        for (exact_cases) |c| {
            _ = arena_state.reset(.retain_capacity);
            const a = arena_state.allocator();
            const out = try entry.f(a, c.in);
            const out2 = try entry.f(a, out);
            errdefer std.debug.print("{s} exact in={s}\ngot={s}\nagain={s}\n", .{ entry.name, c.in, out, out2 });
            try std.testing.expectEqualStrings(c.want, out);
            try std.testing.expectEqualStrings(out, out2);
        }
        for (absent_cases) |c| {
            _ = arena_state.reset(.retain_capacity);
            const a = arena_state.allocator();
            const out = try entry.f(a, c.in);
            const out2 = try entry.f(a, out);
            errdefer std.debug.print("{s} absent in={s}\ngot={s}\nagain={s}\n", .{ entry.name, c.in, out, out2 });
            try std.testing.expect(std.mem.find(u8, out, c.absent) == null);
            try std.testing.expectEqualStrings(out, out2);
        }
        {
            _ = arena_state.reset(.retain_capacity);
            const a = arena_state.allocator();
            const out = try entry.f(a, json_in);
            const out2 = try entry.f(a, out);
            errdefer std.debug.print("{s} json in={s}\ngot={s}\nagain={s}\n", .{ entry.name, json_in, out, out2 });
            try std.testing.expect(std.mem.find(u8, out, "abc") == null);
            try std.testing.expectEqualStrings(out, out2);
            const parsed = try std.json.parseFromSlice(std.json.Value, a, out, .{});
            defer parsed.deinit();
        }
        {
            _ = arena_state.reset(.retain_capacity);
            const a = arena_state.allocator();
            const out = try entry.f(a, idem_in);
            const out2 = try entry.f(a, out);
            errdefer std.debug.print("{s} idem in={s}\ngot={s}\nagain={s}\n", .{ entry.name, idem_in, out, out2 });
            try std.testing.expectEqualStrings(out, out2);
        }
    }
}

test "single_url_rule: balanced path parens, UTF-8 escapes, and plain non-http URIs stay visible while secrets stay hidden" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const MaskFn = *const fn (std.mem.Allocator, []const u8) std.mem.Allocator.Error![]const u8;
    const fns = [_]struct { name: []const u8, f: MaskFn }{
        .{ .name = "maskSecrets", .f = text_utils.maskSecrets },
        .{ .name = "maskSecretsCutShort", .f = text_utils.maskSecretsCutShort },
        .{ .name = "maskForDisplay", .f = maskForDisplay },
    };

    // http(s) URLs that must stay visible in both displayAlloc and free-text masking.
    const visible_http = [_][]const u8{
        "https://en.wikipedia.org/wiki/Zig_(programming_language)",
        "https://de.wikipedia.org/wiki/K%C3%A4se",
        "https://de.wikipedia.org/wiki/K%c3%a4se",
        "https://de.wikipedia.org/wiki/K%C3%a4se",
        "https://ja.wikipedia.org/wiki/%E3%83%86%E3%82%B9%E3%83%88",
        "https://ja.wikipedia.org/wiki/%E6%9D%B1%E4%BA%AC",
        "https://en.wikipedia.org/wiki/Caf%C3%A9_(disambiguation)",
        "https://en.wikipedia.org/wiki/Zig_%28programming_language%29",
        "https://en.wikipedia.org/wiki/A_(b_(c))",
        "https://github.com/user/repo.git#semver:^5.0",
        "https://github.com/vercel/next.js/tree/canary?ref=main",
        "https://example.com/?page=2&sort=asc",
        "https://example.com/search?q=token+limits&page=2",
        "https://example.com/cb?code=summer&state=open",
        "https://registry.npmjs.org/left-pad/-/left-pad-1.3.0.tgz#0123456789abcdef0123456789abcdef01234567",
        "https://example.com/p?next=https%3A%2F%2Fde.wikipedia.org%2Fwiki%2FK%25C3%25A4se",
        "https://example.com/p/a%20" ++ text_utils.repeat("b", 260),
        "https://example.com/wiki/foo-sk-programming-guide_(1)",
        // Parity with raw UTF-8 and plain ASCII paths under text_utils.startsToken (`-` and `_` are token bytes).
        "https://example.com/wiki/K%C3%A4se-sk-proj-0123456789abcdef",
        "https://example.com/wiki/K%C3%A4se_vck_0123456789abcdef0123",
    };
    for (visible_http) |u| {
        errdefer std.debug.print("visible_http: {s}\n", .{u});
        try expectDisplay(u, u);
        try expectStableDisplay(u);
        for (fns) |entry| {
            _ = arena_state.reset(.retain_capacity);
            const out = try entry.f(arena_state.allocator(), u);
            try std.testing.expectEqualStrings(u, out);
        }
    }

    // Free-text wrappers and plain non-http(s) URIs that must stay visible.
    const visible_free = [_][]const u8{
        "[Zig](https://en.wikipedia.org/wiki/Zig_(programming_language))",
        "(https://en.wikipedia.org/wiki/Zig_(programming_language))",
        "[Zig](https://en.wikipedia.org/wiki/Zig_(programming_language)).",
        "https://en.wikipedia.org/wiki/Zig_(programming_language).",
        "[Zig](https://en.wikipedia.org/wiki/Zig_%28programming_language%29)",
        "[A](https://en.wikipedia.org/wiki/A_(b_(c)))",
        "[docs](https://example.com/docs)",
        "(https://example.com/p)",
        "REDIS_URL=redis://localhost:6379",
        "redis://localhost:6379/0",
        "redis://[::1]:6379/0",
        "postgres://localhost/db",
        "postgres://localhost:5432/mydb",
        "amqp://mq:5672/vhost",
        "mongodb+srv://cluster.example/prod",
        "s3://bucket/path?versionId=abc",
        "s3://bucket/path/to/file?versionId=abc",
        "s3://bucket/path?versionId=abc&partNumber=1",
        "s3://bucket/path?versionId=abc#top",
        "s3://bucket/path?versionId=abc#semver:^5.0",
        "git+https://github.com/user/repo.git#semver:^5.0",
        "git+https://github.com/user/repo.git#v1.2.3",
        "git+https://github.com/user/repo.git#semver:~1.2.3-alpha.1+build.4",
        "file:///etc/passwd",
        "unix:///tmp/rex.sock",
        "sqlite:///tmp/test.db",
        "postgres:///mydb",
        "s3://bucket/[redacted]",
        "redis://localhost:6379/[redacted]",
        "s3://[redacted]",
        "s3://bucket/path?token=[redacted]",
        "s3://bucket/path?",
        "s3://bucket/path#",
    };
    for (visible_free) |t| {
        for (fns) |entry| {
            _ = arena_state.reset(.retain_capacity);
            const out = try entry.f(arena_state.allocator(), t);
            errdefer std.debug.print("{s} visible_free in={s}\ngot={s}\n", .{ entry.name, t, out });
            try std.testing.expectEqualStrings(t, out);
            const again = try entry.f(arena_state.allocator(), out);
            try std.testing.expectEqualStrings(out, again);
        }
    }

    // Exact displayAlloc redactions (ASCII percent-escapes, forbidden UTF-8, unbalanced parens, key/sig, query/frag scope).
    const masked_http_exact = [_]struct { in: []const u8, want: []const u8 }{
        .{ .in = "https://example.com/wiki/%73k-proj-0123456789abcdef", .want = "https://example.com/wiki/[redacted]" },
        .{ .in = "https://example.com/wiki/%76ck_0123456789abcdef0123", .want = "https://example.com/wiki/[redacted]" },
        .{ .in = "https://example.com/wiki/sk%2dproj-0123456789abcdef", .want = "https://example.com/wiki/[redacted]" },
        .{ .in = "https://example.com/wiki/sk-proj-%31%32%33%34%35%36%37%38%39%30", .want = "https://example.com/wiki/[redacted]" },
        .{ .in = "https://example.com/wiki/a%2Fb", .want = "https://example.com/wiki/[redacted]" },
        .{ .in = "https://example.com/wiki/a%3Bb", .want = "https://example.com/wiki/[redacted]" },
        .{ .in = "https://example.com/wiki/a%40b", .want = "https://example.com/wiki/[redacted]" },
        .{ .in = "https://example.com/wiki/a%3Fb", .want = "https://example.com/wiki/[redacted]" },
        .{ .in = "https://example.com/wiki/a%23b", .want = "https://example.com/wiki/[redacted]" },
        .{ .in = "https://example.com/wiki/a%3Db", .want = "https://example.com/wiki/[redacted]" },
        .{ .in = "https://example.com/wiki/%25C3%25A4", .want = "https://example.com/wiki/[redacted]" },
        .{ .in = "https://example.com/wiki/%2573k-proj-0123456789abcdef", .want = "https://example.com/wiki/[redacted]" },
        .{ .in = "https://example.com/wiki/a%00b", .want = "https://example.com/wiki/[redacted]" },
        .{ .in = "https://example.com/wiki/a%1Fb", .want = "https://example.com/wiki/[redacted]" },
        .{ .in = "https://example.com/wiki/a%7Fb", .want = "https://example.com/wiki/[redacted]" },
        .{ .in = "https://example.com/wiki/a%5Cb", .want = "https://example.com/wiki/[redacted]" },
        .{ .in = "https://example.com/wiki/a%22b", .want = "https://example.com/wiki/[redacted]" },
        .{ .in = "https://example.com/wiki/a%27b", .want = "https://example.com/wiki/[redacted]" },
        .{ .in = "https://example.com/wiki/a%3Cb", .want = "https://example.com/wiki/[redacted]" },
        .{ .in = "https://example.com/wiki/a%3Eb", .want = "https://example.com/wiki/[redacted]" },
        .{ .in = "https://example.com/wiki/a%60b", .want = "https://example.com/wiki/[redacted]" },
        .{ .in = "https://example.com/wiki/a%5Bb%5D", .want = "https://example.com/wiki/[redacted]" },
        .{ .in = "https://example.com/wiki/a[b]", .want = "https://example.com/wiki/[redacted]" },
        .{ .in = "https://example.com/wiki/a%C2%A0b", .want = "https://example.com/wiki/[redacted]" },
        .{ .in = "https://example.com/wiki/a%C2%80b", .want = "https://example.com/wiki/[redacted]" },
        .{ .in = "https://example.com/wiki/a%C2%9Bb", .want = "https://example.com/wiki/[redacted]" },
        .{ .in = "https://example.com/wiki/a%C2%ADb", .want = "https://example.com/wiki/[redacted]" },
        .{ .in = "https://example.com/wiki/a%E2%80%AEb", .want = "https://example.com/wiki/[redacted]" },
        .{ .in = "https://example.com/wiki/a%E2%80%8Bb", .want = "https://example.com/wiki/[redacted]" },
        .{ .in = "https://example.com/wiki/a%EF%BF%BDb", .want = "https://example.com/wiki/[redacted]" },
        .{ .in = "https://example.com/wiki/a%C0%AFb", .want = "https://example.com/wiki/[redacted]" },
        .{ .in = "https://example.com/wiki/a%E0%80%AFb", .want = "https://example.com/wiki/[redacted]" },
        .{ .in = "https://example.com/wiki/a%ED%A0%80b", .want = "https://example.com/wiki/[redacted]" },
        .{ .in = "https://example.com/wiki/a%C3", .want = "https://example.com/wiki/[redacted]" },
        .{ .in = "https://example.com/wiki/a%C", .want = "https://example.com/wiki/[redacted]" },
        .{ .in = "https://example.com/wiki/a%", .want = "https://example.com/wiki/[redacted]" },
        .{ .in = "https://example.com/wiki/a%FFb", .want = "https://example.com/wiki/[redacted]" },
        .{ .in = "https://example.com/wiki/a%ZZb", .want = "https://example.com/wiki/[redacted]" },
        .{ .in = "https://example.com/wiki/a %C3%A4", .want = "https://example.com/wiki/[redacted]" },
        .{ .in = "https://example.com/wiki/a b", .want = "https://example.com/wiki/[redacted]" },
        .{ .in = "https://example.com/wiki/a(sk-proj-0123456789abcdef)", .want = "https://example.com/wiki/[redacted]" },
        .{ .in = "https://example.com/wiki/a%28sk-proj-0123456789abcdef%29", .want = "https://example.com/wiki/[redacted]" },
        .{ .in = "https://example.com/wiki/a(Bearer%20sk-proj-0123456789abcdef)", .want = "https://example.com/wiki/[redacted]" },
        .{ .in = "https://example.com/wiki/K%C3%A4se(sk-proj-0123456789abcdef)", .want = "https://example.com/wiki/[redacted]" },
        .{ .in = "https://example.com/wiki/K%C3%A4se%20sk-proj-0123456789abcdef", .want = "https://example.com/wiki/[redacted]" },
        .{ .in = "https://example.com/wiki/sk-proj-0123%E2%80%A6", .want = "https://example.com/wiki/[redacted]" },
        .{ .in = "https://example.com/wiki/a(b;token=x)", .want = "https://example.com/wiki/[redacted]" },
        .{ .in = "https://example.com/wiki/a(password=foo)", .want = "https://example.com/wiki/[redacted]" },
        .{ .in = "https://example.com/wiki/Bearer%20eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiIxIn0.c2ln", .want = "https://example.com/wiki/[redacted]" },
        .{ .in = "https://example.com/wiki/a(b", .want = "https://example.com/wiki/[redacted]" },
        .{ .in = "https://example.com/wiki/a)b", .want = "https://example.com/wiki/[redacted]" },
        .{ .in = "https://example.com/wiki/a)b(", .want = "https://example.com/wiki/[redacted]" },
        .{ .in = "https://example.com/wiki/a%28b", .want = "https://example.com/wiki/[redacted]" },
        .{ .in = "https://example.com/wiki/a%29b%28", .want = "https://example.com/wiki/[redacted]" },
        .{ .in = "https://example.com/a(b/c)", .want = "https://example.com/[redacted]" },
        .{ .in = "https://example.com/p?a=(1)", .want = "https://example.com/p?a=[redacted]" },
        .{ .in = "https://example.com/p?a=%C3%A4", .want = "https://example.com/p?a=[redacted]" },
        .{ .in = "https://example.com/p#a(1)", .want = "https://example.com/p#[redacted]" },
        .{ .in = "https://example.com/p#%C3%A4", .want = "https://example.com/p#[redacted]" },
        .{ .in = "https://example.com/p#semver:", .want = "https://example.com/p#[redacted]" },
        .{ .in = "https://example.com/p#semver:sk-proj-0123456789abcdef", .want = "https://example.com/p#[redacted]" },
        .{ .in = "https://example.com/p#semver:a=b", .want = "https://example.com/p#[redacted]" },
        .{ .in = "https://example.com/p#other:secret", .want = "https://example.com/p#[redacted]" },
        .{ .in = "https://example.com/p?key=name&sort=asc", .want = "https://example.com/p?key=[redacted]" },
        .{ .in = "https://example.com/p?sig=none", .want = "https://example.com/p?sig=[redacted]" },
        .{ .in = "https://example.com/p?ref=\\u0061bc&x=1", .want = "https://example.com/p?ref=[redacted]" },
        .{ .in = "https://example.com/p?next=https%3A%2F%2Fa.com%2Fwiki%2F%2573k-proj-0123456789abcdef", .want = "https://example.com/p?next=[redacted]" },
        .{ .in = "https://example.com/login?next=/home&token_type=bearer", .want = "https://example.com/login?next=[redacted]" },
        .{ .in = "https://h/wiki/A_(b)?token=tok_test_S1", .want = "https://h/wiki/A_(b)?token=[redacted]" },
        .{ .in = "https://h/wiki/%E6%9D%B1?token=tok_test_S2", .want = "https://h/wiki/%E6%9D%B1?token=[redacted]" },
    };
    for (masked_http_exact) |c| {
        errdefer std.debug.print("masked_http_exact in={s}\n", .{c.in});
        try expectDisplay(c.want, c.in);
        try expectStableDisplay(c.in);
    }

    // Free-text query password with parens, and full hidden-secret matrix.
    const free_exact = [_]struct { in: []const u8, want: []const u8 }{
        .{ .in = "https://example.com/p?password=abc(1)", .want = "https://example.com/p?password=[redacted]" },
        .{ .in = "https://example.com/p?password=abc)", .want = "https://example.com/p?password=[redacted]" },
        .{ .in = "https://example.com/a(b)?password=abc)", .want = "https://example.com/a(b)?password=[redacted]" },
        .{ .in = "https://example.com/a(b)?token=abc&page=2)", .want = "https://example.com/a(b)?token=[redacted])" },
        .{ .in = "https://example.com/wiki/a(b", .want = "https://example.com/wiki/[redacted]" },
        .{ .in = "https://example.com/wiki/a)b", .want = "https://example.com/wiki/[redacted]" },
        .{ .in = "https://example.com/wiki/a)b(", .want = "https://example.com/wiki/[redacted]" },
        .{ .in = "https://example.com/wiki/a%28b)", .want = "https://example.com/wiki/[redacted])" },
        .{ .in = "redis://:6379", .want = "[redacted]" },
        .{ .in = "redis://localhost:99999", .want = "[redacted]" },
        .{ .in = "postgres://user:", .want = "[redacted]" },
        .{ .in = "redis://localhost:", .want = "[redacted]" },
        .{ .in = "postgres://@h/db", .want = "[redacted]" },
        .{ .in = "file://:80/etc/passwd", .want = "[redacted]" },
        .{ .in = "s3://bucket//path", .want = "[redacted]" },
        .{ .in = "s3://my_bucket/path", .want = "[redacted]" },
        .{ .in = "s3://bucket/path(1)", .want = "[redacted]" },
        .{ .in = "s3://bucket/K%C3%A4se", .want = "[redacted]" },
        .{ .in = "s3://bucket/path?next=https://a.com/x", .want = "[redacted]" },
        .{ .in = "s3://bucket?a=1/[redacted]", .want = "[redacted]" },
        .{ .in = "s3://bucket/path?password=!!!", .want = "[redacted]" },
        .{ .in = "s3://bucket/path?password=\\\\", .want = "[redacted]" },
        .{ .in = "s3://bucket/path?password=)))", .want = "[redacted]" },
        .{ .in = "redis://localhost:6379?password=!!!", .want = "[redacted]" },
        .{ .in = "s3://bucket/p#password=!!!", .want = "[redacted]" },
        .{ .in = "s3://bucket/path?token=#top", .want = "[redacted]" },
    };
    for (free_exact) |c| {
        for (fns) |entry| {
            _ = arena_state.reset(.retain_capacity);
            const out = try entry.f(arena_state.allocator(), c.in);
            errdefer std.debug.print("{s} free_exact in={s}\ngot={s}\n", .{ entry.name, c.in, out });
            try std.testing.expectEqualStrings(c.want, out);
            try std.testing.expectEqualStrings(out, try entry.f(arena_state.allocator(), out));
        }
    }

    const ghp = "ghp_tok_test_" ++ text_utils.repeat("Z", 27);
    const jwt = "eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiJ0b2tfdGVzdF9qd3QifQ.c2lnbmF0dXJlMTIzNDU";
    const k39 = "tok_test_" ++ text_utils.repeat("k", 30);
    const s43 = "tok_test_" ++ text_utils.repeat("s", 34);
    const hex64 = text_utils.repeat("ab12", 16);
    const hidden_cases = [_]struct { in: []const u8, secret: []const u8 }{
        .{ .in = "https://sam:tok_test_H1@h/p", .secret = "tok_test_H1" },
        .{ .in = "HTTPS://sam:tok_test_H2@h", .secret = "tok_test_H2" },
        .{ .in = "https://tok_test_H3@github.com/u/r.git", .secret = "tok_test_H3" },
        .{ .in = "https://x-access-token:tok_test_H4@github.com/u/r.git", .secret = "tok_test_H4" },
        .{ .in = "git+https://sam:tok_test_H5@h/r.git#semver:^5.0", .secret = "tok_test_H5" },
        .{ .in = "git+https://tok_test_GH@github.com/user/repo.git#semver:^5.0", .secret = "tok_test_GH" },
        .{ .in = "postgres://app:tok_test_D1@h:1/db", .secret = "tok_test_D1" },
        .{ .in = "postgres://app:tok_test_D1s@h:1/db?sslmode=require", .secret = "tok_test_D1s" },
        .{ .in = "postgres://app:tok_test_D1p%40x@h:1/db", .secret = "tok_test_D1p" },
        .{ .in = "DATABASE_URL=postgres://app:tok_test_D1e@h:1/db", .secret = "tok_test_D1e" },
        .{ .in = "DATABASE_URL=postgres://localhost:5432/mydb", .secret = "localhost" },
        .{ .in = "postgresql://app:tok_test_D2@h:1/db", .secret = "tok_test_D2" },
        .{ .in = "mysql://app:tok_test_D3@h:1/db", .secret = "tok_test_D3" },
        .{ .in = "amqp://app:tok_test_D4@h:1/db", .secret = "tok_test_D4" },
        .{ .in = "mongodb+srv://app:tok_test_D5@h:1/db", .secret = "tok_test_D5" },
        .{ .in = "rediss://app:tok_test_D6@h:1/db", .secret = "tok_test_D6" },
        .{ .in = "redis://:tok_test_D7@h:6379", .secret = "tok_test_D7" },
        .{ .in = "redis://:tok_test_RD@cache:6379/0", .secret = "tok_test_RD" },
        .{ .in = "postgres://bob:tok_test_P4@db/prod", .secret = "tok_test_P4" },
        .{ .in = "postgres://bob:tok_test_PG@db:5432/prod", .secret = "tok_test_PG" },
        .{ .in = "postgres://u:pw\"tok_test_LEAK...", .secret = "tok_test_LEAK" },
        .{ .in = "postgres://[::1]:tok_test_P4/prod", .secret = "tok_test_P4" },
        .{ .in = "https://h/p?token=tok_test_Q1", .secret = "tok_test_Q1" },
        .{ .in = "https://h/p?access_token=tok_test_Q2&x=1", .secret = "tok_test_Q2" },
        .{ .in = "https://h/p?page=2&api_key=tok_test_Q3", .secret = "tok_test_Q3" },
        .{ .in = "https://h/p?key=" ++ k39, .secret = "tok_test_" },
        .{ .in = "https://h/p?sig=" ++ s43 ++ "%3D", .secret = "tok_test_" },
        .{ .in = "https://h/p?X-Amz-Credential=x&X-Amz-Signature=" ++ hex64, .secret = hex64 },
        .{ .in = "s3://bucket/path?X-Amz-Credential=x&X-Amz-Signature=" ++ hex64, .secret = hex64 },
        .{ .in = "s3://bucket/path?X-Amz-Signature=tok_test_S1", .secret = "tok_test_S1" },
        .{ .in = "s3://bucket/path?a=1&token=tok_test_S2", .secret = "tok_test_S2" },
        .{ .in = "s3://bucket/path?key=tok_test_S3", .secret = "tok_test_S3" },
        .{ .in = "s3://bucket/path?sig=tok_test_S4", .secret = "tok_test_S4" },
        .{ .in = "s3://bucket/path?ref=%61tok_test_S5", .secret = "tok_test_S5" },
        .{ .in = "s3://bucket/path?ref=\\u0061tok_test_S6", .secret = "tok_test_S6" },
        .{ .in = "s3://bucket/path?a=1;DATABASE_URL=postgres://u:tok_test_S7@h", .secret = "tok_test_S7" },
        .{ .in = "s3://bucket/path?v=sk-proj-0123456789abcdef", .secret = "sk-proj" },
        .{ .in = "s3://api.sk-proj-0123456789abcdef/path", .secret = "sk-proj" },
        .{ .in = "https://h/p?password=tok_test_Q4", .secret = "tok_test_Q4" },
        .{ .in = "https://h/p?client_id=a&client_secret=tok_test_Q5", .secret = "tok_test_Q5" },
        .{ .in = "https://h/p#access_token=tok_test_Q6&token_type=bearer", .secret = "tok_test_Q6" },
        .{ .in = "redis://localhost:6379?password=tok_test_Q7", .secret = "tok_test_Q7" },
        .{ .in = "https://h/p?%74oken=tok_test_Q8", .secret = "tok_test_Q8" },
        .{ .in = "https://h/p?tok\\u0065n=tok_test_Q9", .secret = "tok_test_Q9" },
        .{ .in = "https://h/p?t=" ++ jwt, .secret = "t2tfdGVzd" },
        .{ .in = "https://h/p?ref=\\u0061bc&x=1", .secret = "\\u0061bc" },
        .{ .in = "https://h/wiki/A_(b)?token=tok_test_P1", .secret = "tok_test_P1" },
        .{ .in = "https://h/wiki/%E6%9D%B1?token=tok_test_P2", .secret = "tok_test_P2" },
        .{ .in = "https://h/x/(" ++ ghp ++ ")", .secret = "tok_test_" },
        .{ .in = "https://h/x/%67hp_tok_test_" ++ text_utils.repeat("Z", 27), .secret = "tok_test_" },
        .{ .in = "git+https://github.com/user/repo.git#token=tok_test_G1", .secret = "tok_test_G1" },
        .{ .in = "git+https://github.com/user/repo.git#semver:sk-proj-0123456789abcdef", .secret = "sk-proj" },
        .{ .in = "git+https://github.com/user/repo.git#semver:tok_test_G2@bar", .secret = "tok_test_G2" },
        .{ .in = "git+https://github.com/user/repo.git#semver:a=tok_test_G3", .secret = "tok_test_G3" },
        .{ .in = "git+https://github.com/user/repo.git#other:tok_test_G4", .secret = "tok_test_G4" },
        .{ .in = "git+https://h/r.git#semver:^5.0&token=tok_test_G5", .secret = "tok_test_G5" },
        .{ .in = "redis://localhost:6379/" ++ ghp, .secret = "tok_test_" },
        .{ .in = "https://h/x/" ++ ghp ++ "/y", .secret = "tok_test_" },
        .{ .in = "https://h/x/sk-proj-0123456789abcdef", .secret = "0123456789abcdef" },
        .{ .in = "https://h/verify/" ++ jwt, .secret = "t2tfdGVzd" },
        .{ .in = "https://api.telegram.org/bot123456:tok_test_TG/send", .secret = "tok_test_TG" },
        .{ .in = "https://example.com/wiki/a(Bearer 1234567890abcdef)", .secret = "1234567890abcdef" },
        .{ .in = "s3://bucket/path?token=\"tok_test_LEAK1\"", .secret = "tok_test_LEAK1" },
        .{ .in = "s3://bucket/path?token='tok_test_LEAK2'", .secret = "tok_test_LEAK2" },
        .{ .in = "s3://bucket/path?password=\"tok_test_LEAK3\"", .secret = "tok_test_LEAK3" },
        .{ .in = "s3://bucket/path?api_key=\"tok_test_LEAK4\"", .secret = "tok_test_LEAK4" },
        .{ .in = "s3://bucket/path?token=<tok_test_LEAK8>", .secret = "tok_test_LEAK8" },
        .{ .in = "s3://bucket/path?token=`tok_test_LEAK9`", .secret = "tok_test_LEAK9" },
        .{ .in = "s3://bucket/path?token=\\\"tok_test_LEAK10\\\"", .secret = "tok_test_LEAK10" },
        .{ .in = "{\"u\":\"s3://bucket/path?token=\\\"tok_test_LEAK11\\\"\"}", .secret = "tok_test_LEAK11" },
        .{ .in = "redis://localhost:6379?password=\"tok_test_LEAK12\"", .secret = "tok_test_LEAK12" },
        .{ .in = "postgres://localhost:5432/db?password=\"tok_test_LEAK13\"", .secret = "tok_test_LEAK13" },
        .{ .in = "git+https://github.com/user/repo.git#token=\"tok_test_LEAK14\"", .secret = "tok_test_LEAK14" },
        .{ .in = "file:///tmp/a?token=\"tok_test_LEAK15\"", .secret = "tok_test_LEAK15" },
    };
    for (hidden_cases) |c| {
        const shown = try displayAlloc(alloc, c.in);
        defer alloc.free(shown);
        try std.testing.expect(std.mem.find(u8, shown, c.secret) == null);
        for (fns) |entry| {
            _ = arena_state.reset(.retain_capacity);
            const out = try entry.f(arena_state.allocator(), c.in);
            errdefer std.debug.print("{s} leaked {s} in {s} -> {s}\n", .{ entry.name, c.secret, c.in, out });
            try std.testing.expect(std.mem.find(u8, out, c.secret) == null);
            try std.testing.expectEqualStrings(out, try entry.f(arena_state.allocator(), out));
        }
    }
}

test "single_url_rule: seeded fuzz checks path parens, percent escapes, secrets, non-http URIs, and idempotence" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    var prng = std.Random.DefaultPrng.init(0x20261231);
    const rng = prng.random();
    const secrets = [_][]const u8{
        "sk-proj-0123456789abcdef",
        "ghp_tok_test_" ++ text_utils.repeat("Q", 27),
        "vck_0123456789abcdef0123",
    };
    const bad_utf8 = [_][]const u8{ "%C2%A0", "%C2%85", "%C2%9B", "%C2%AD", "%E2%80%AE", "%E2%80%8B", "%EF%BF%BD", "%C0%AF", "%ED%A0%80", "%C3", "%C", "%", "%FF", "%ZZ", "%25C3%25A4", "%2F", "%3B", "%40", "%3D", "%00", "%1B", "%7F", "%5C" };
    const good_utf8 = [_][]const u8{ "%C3%A4", "%c3%a4", "%E6%9D%B1", "%E3%83%86", "%20", "%28", "%29", "a", "Z", "9", "_", "-", "(", ")" };
    const schemes = [_][]const u8{ "redis", "postgres", "s3", "amqp", "mongodb+srv", "git+https", "file" };
    for (0..800) |iter| {
        _ = arena_state.reset(.retain_capacity);
        const a = arena_state.allocator();
        var buf: std.ArrayList(u8) = .empty;
        const kind = iter % 5;
        if (kind == 0) {
            // Random http(s) path segment with mixed parens and UTF-8 / ASCII percent escapes.
            try buf.appendSlice(a, "https://example.com/wiki/");
            const n = 1 + rng.uintLessThan(usize, 10);
            for (0..n) |_| try buf.appendSlice(a, good_utf8[rng.uintLessThan(usize, good_utf8.len)]);
            const url = buf.items;
            const shown = try displayAlloc(a, url);
            try std.testing.expectEqualStrings(shown, try displayAlloc(a, shown));
            // Kept unmasked iff decoded parens are balanced.
            const seg = url["https://example.com/wiki/".len..];
            var depth: isize = 0;
            var balanced = true;
            var i: usize = 0;
            while (i < seg.len) {
                if (seg[i] == '(' or std.mem.startsWith(u8, seg[i..], "%28")) {
                    depth += 1;
                } else if (seg[i] == ')' or std.mem.startsWith(u8, seg[i..], "%29")) {
                    depth -= 1;
                    if (depth < 0) balanced = false;
                }
                i += if (seg[i] == '%') 3 else 1;
            }
            if (depth != 0) balanced = false;
            try std.testing.expectEqual(balanced, std.mem.eql(u8, shown, url));
        } else if (kind == 1) {
            // Forbidden UTF-8 or percent-encoded ASCII must always be masked.
            const b = bad_utf8[rng.uintLessThan(usize, bad_utf8.len)];
            try buf.appendSlice(a, "https://example.com/wiki/pre_");
            try buf.appendSlice(a, b);
            try buf.appendSlice(a, "_post");
            const shown = try displayAlloc(a, buf.items);
            try std.testing.expectEqualStrings("https://example.com/wiki/[redacted]", shown);
            try std.testing.expectEqualStrings(shown, try displayAlloc(a, shown));
            const m = try maskForDisplay(a, buf.items);
            try std.testing.expect(std.mem.find(u8, m, b) == null);
            try std.testing.expectEqualStrings(m, try maskForDisplay(a, m));
        } else if (kind == 2) {
            // Random ASCII byte (< 0x80) percent-encoded in path: only %20, %28, %29 allowed.
            const byte: u8 = rng.uintLessThan(u8, 0x80);
            if (byte == ' ' or byte == '(' or byte == ')') continue;
            var hex: [3]u8 = undefined;
            _ = std.mem.print(&hex, "%{X:0>2}", .{byte}) catch unreachable;
            const url = try std.mem.concat(a, u8, &.{ "https://example.com/wiki/x", &hex, "y" });
            const shown = try displayAlloc(a, url);
            try std.testing.expectEqualStrings("https://example.com/wiki/[redacted]", shown);
        } else if (kind == 3) {
            // Embedded raw or percent-prefixed secret in http(s) path must never survive.
            const sec = secrets[rng.uintLessThan(usize, secrets.len)];
            const wrap = rng.uintLessThan(usize, 4);
            const url = switch (wrap) {
                0 => try std.mem.concat(a, u8, &.{ "https://example.com/wiki/a(", sec, ")" }),
                1 => try std.mem.concat(a, u8, &.{ "https://example.com/wiki/K%C3%A4se(", sec, ")" }),
                2 => try std.mem.concat(a, u8, &.{ "https://example.com/wiki/K%C3%A4se%20", sec }),
                else => try std.mem.concat(a, u8, &.{ "https://example.com/wiki/", sec[0..12], "%E2%80%A6" }),
            };
            const shown = try displayAlloc(a, url);
            const masked = try maskForDisplay(a, url);
            const needle = sec[0..8];
            errdefer std.debug.print("fuzz secret leaked url={s}\nshown={s}\nmasked={s}\n", .{ url, shown, masked });
            try std.testing.expect(std.mem.find(u8, shown, needle) == null);
            try std.testing.expect(std.mem.find(u8, masked, needle) == null);
            try std.testing.expectEqualStrings(shown, try displayAlloc(a, shown));
            try std.testing.expectEqualStrings(masked, try maskForDisplay(a, masked));
        } else {
            // Random non-http(s) URIs with credentials/bad ports/secret params must hide tag.
            const sc = schemes[rng.uintLessThan(usize, schemes.len)];
            const tag = "tok_test_FZ";
            const shape = rng.uintLessThan(usize, 6);
            const url = switch (shape) {
                0 => try std.mem.concat(a, u8, &.{ sc, "://u:", tag, "@host:6379/db" }),
                1 => try std.mem.concat(a, u8, &.{ sc, "://host:", tag, "/db" }),
                2 => try std.mem.concat(a, u8, &.{ sc, "://host/p?token=", tag }),
                3 => try std.mem.concat(a, u8, &.{ sc, "://host/p#semver:^1.0&sig=", tag }),
                4 => try std.mem.concat(a, u8, &.{ sc, "://host/p?token=\"", tag, "\"" }),
                else => try std.mem.concat(a, u8, &.{ sc, "://host/p?ref=%61", tag }),
            };
            const masked = try maskForDisplay(a, url);
            errdefer std.debug.print("fuzz uri leaked url={s} -> {s}\n", .{ url, masked });
            try std.testing.expect(std.mem.find(u8, masked, tag) == null);
            try std.testing.expectEqualStrings(masked, try maskForDisplay(a, masked));
        }
    }
}

test "single_url_rule: JSON escaped whitespace ends URL spans without hiding later lines or leaking same-line credentials" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const Pair = struct { in: []const u8, want: []const u8 };

    // Lockfile hashes and escaped-quote URLs followed by JSON-escaped whitespace
    // must not swallow `@scope/pkg` or later lines.
    const preserved = [_][]const u8{
        \\{"output_delta":"foo@^1.0.0:\n  version \"1.0.0\"\n  integrity sha512-AAAA//BBBB==\n\n\"@scope/pkg@^2.0.0\":\n  version \"2.0.0\"\n\nbar@^1.0.0:\n  integrity \"sha512-CCCC//DDDD==\"\n\n\"@scope/pkg2@^3.0.0\":\n  version \"3.0.0\"\n"}
        ,
        \\{"s":"//AAAA//BBBB==\n\n\"@scope/pkg\""}
        ,
        \\{"s":"\"sha512-CCCC//DDDD==\"\n\n\"@scope/pkg2\""}
        ,
        \\{"s":"//AAAA//BBBB==\r\n\"@scope/pkg\""}
        ,
        \\{"s":"//AAAA//BBBB==\t\"@scope/pkg\""}
        ,
        \\{"s":"'sha512-EEEE//FFFF=='\n'@scope/pkg3'"}
        ,
        \\{"s":"https://example.com/p\"\nbar@baz"}
        ,
        \\{"s":"\"https://example.com/p\""}
        ,
        \\{"s":"//u:tok_test_5\nfoo@example.com"}
        ,
    };
    for (preserved) |input| {
        _ = arena_state.reset(.retain_capacity);
        const a = arena_state.allocator();
        const got = try maskForDisplay(a, input);
        errdefer std.debug.print("unexpected mask:\n in={s}\ngot={s}\n", .{ input, got });
        try std.testing.expectEqualStrings(input, got);
        try std.testing.expectEqualStrings(input, try text_utils.maskSecrets(a, input));
    }

    // Direct spanAt check: JSON string with escaped newline returns null for `//` hash.
    {
        const s = "//AAAA//BBBB==\\n\\n\\\"@scope/pkg\\\"";
        var cache: SpanCache = .{};
        try std.testing.expect(spanAt(s, 0, s.len, 0, true, &cache) == null);
    }
    {
        const s = "//DDDD==\\\"\\n\\n\\\"@scope/pkg2\\\"";
        var cache: SpanCache = .{};
        try std.testing.expect(spanAt(s, 0, s.len, 0, true, &cache) == null);
    }

    // Raw text with literal newline matches JSON with escaped newline for `//`.
    {
        _ = arena_state.reset(.retain_capacity);
        const raw = "//u:tok_test_5\nfoo@example.com";
        try std.testing.expectEqualStrings(raw, try maskForDisplay(arena_state.allocator(), raw));
    }

    // Same-line credentials and escaped quotes without an intervening line break stay masked.
    const masked_cases = [_]Pair{
        .{ .in = "{\"s\":\"//u:tok_test_1@host/path\"}", .want = "tok_test_1" },
        .{ .in = "{\"s\":\"//u:tok_test_1\\\\n@host/path\"}", .want = "tok_test_1" },
        .{ .in = "{\"s\":\"postgres://\\\"user:tok_test_S\\\"@host\"}", .want = "tok_test_S" },
        .{ .in = "{\"s\":\"https://u:tok_test_2\\\"@example.com/p\"}", .want = "tok_test_2" },
        .{ .in = "{\"s\":\"https://u:tok_test_3\\n@example.com\"}", .want = "tok_test_3" },
        .{ .in = "https://u:tok_test_4\"foo@example.com", .want = "tok_test_4" },
    };
    for (masked_cases) |c| {
        _ = arena_state.reset(.retain_capacity);
        const a = arena_state.allocator();
        const got = try maskForDisplay(a, c.in);
        errdefer std.debug.print("leaked {s}:\n in={s}\ngot={s}\n", .{ c.want, c.in, got });
        try std.testing.expect(std.mem.find(u8, got, c.want) == null);
        try std.testing.expectEqualStrings(got, try maskForDisplay(a, got));
        if (c.in[0] == '{') try std.testing.expect(try std.json.validate(a, got));
    }

    // Newline after bad-port http URL keeps the next line's `@example.com` visible.
    {
        _ = arena_state.reset(.retain_capacity);
        const a = arena_state.allocator();
        const got = try maskForDisplay(a, "{\"s\":\"https://u:tok_test_3\\n@example.com\"}");
        try std.testing.expectEqualStrings("{\"s\":\"[redacted]\\n@example.com\"}", got);
    }

    // Non-URI scheme stops at JSON escaped newline without swallowing `@scope`.
    {
        _ = arena_state.reset(.retain_capacity);
        const a = arena_state.allocator();
        const got = try maskForDisplay(a, "{\"s\":\"foo:bar://baz\\n@scope\"}");
        try std.testing.expect(std.mem.find(u8, got, "\\n@scope") != null);
        try std.testing.expect(try std.json.validate(a, got));
    }

    // Quoted URL with non-trailing char before escaped newline still stops at `\n`.
    {
        _ = arena_state.reset(.retain_capacity);
        const a = arena_state.allocator();
        const got = try maskForDisplay(a, "{\"s\":\"https://example.com/p\\\"a\\nb@c\"}");
        try std.testing.expect(std.mem.find(u8, got, "\\nb@c") != null);
        try std.testing.expect(try std.json.validate(a, got));
    }

    // Skipping repeated `//` runs inside `no_at` must not hide embedded URLs or credentials.
    for ([_]Pair{
        .{ .in = "{\"s\":\"//a;https://example.com/p?sig=tok_test\\n@host\"}", .want = "tok_test" },
        .{ .in = "{\"s\":\"//a;https://u:tok_test\\n@host\"}", .want = "tok_test" },
        .{ .in = "{\"s\":\"//a;foo:bar://u:tok_test@h\"}", .want = "tok_test" },
        .{ .in = "{\"s\":\"//a;foo:bar://u:tok_test\\n@h\"}", .want = "tok_test" },
    }) |c| {
        _ = arena_state.reset(.retain_capacity);
        const a = arena_state.allocator();
        const got = try maskForDisplay(a, c.in);
        errdefer std.debug.print("leaked {s} after //:\n in={s}\ngot={s}\n", .{ c.want, c.in, got });
        try std.testing.expect(std.mem.find(u8, got, c.want) == null);
        try std.testing.expectEqualStrings(got, try maskForDisplay(a, got));
        try std.testing.expect(try std.json.validate(a, got));
    }
    // `//a;` prefix stays consistent with standalone non-URI masking before `\n@scope`.
    {
        _ = arena_state.reset(.retain_capacity);
        const a = arena_state.allocator();
        const standalone = try maskForDisplay(a, "{\"s\":\"foo:bar://baz\\n@scope\"}");
        const prefixed = try maskForDisplay(a, "{\"s\":\"//a;foo:bar://baz\\n@scope\"}");
        const body = standalone["{\"s\":\"".len .. standalone.len - 2];
        const want = try std.mem.concat(a, u8, &.{ "{\"s\":\"//a;", body, "\"}" });
        try std.testing.expectEqualStrings(want, prefixed);
        try std.testing.expect(std.mem.find(u8, prefixed, "\\n@scope") != null);
    }

    // O(n) scan when many escaped quotes or repeated `//` runs precede escaped whitespace and `@`.
    {
        _ = arena_state.reset(.retain_capacity);
        const a = arena_state.allocator();
        var many_q: std.ArrayList(u8) = .empty;
        try many_q.appendSlice(a, "{\"s\":\"//");
        for (0..2000) |_| try many_q.appendSlice(a, "\\\"");
        try many_q.appendSlice(a, "\\n@scope\"}");
        try std.testing.expectEqualStrings(many_q.items, try maskForDisplay(a, many_q.items));

        var many_sec: std.ArrayList(u8) = .empty;
        try many_sec.appendSlice(a, "{\"s\":\"https://u:tok_test_LIN");
        for (0..2000) |_| try many_sec.appendSlice(a, "\\\"");
        try many_sec.appendSlice(a, "@host/p\"}");
        const masked = try maskForDisplay(a, many_sec.items);
        try std.testing.expect(std.mem.find(u8, masked, "tok_test_LIN") == null);

        const Run = struct { unit: []const u8, count: usize, tail: []const u8 };
        for ([_]Run{
            .{ .unit = "//a", .count = 21000, .tail = "\\n@host\"}" },
            .{ .unit = "//\\\"", .count = 16000, .tail = "\\n@host\"}" },
            .{ .unit = "//'", .count = 16000, .tail = "\\n@host\"}" },
            .{ .unit = "//\\n", .count = 40000, .tail = "@host\"}" },
            .{ .unit = "//a", .count = 1000, .tail = "\\r@host\"}" },
            .{ .unit = "//a", .count = 1000, .tail = "\\t@host\"}" },
        }) |run| {
            _ = arena_state.reset(.retain_capacity);
            const ra = arena_state.allocator();
            var buf: std.ArrayList(u8) = .empty;
            try buf.ensureTotalCapacity(ra, 6 + run.unit.len * run.count + run.tail.len);
            try buf.appendSlice(ra, "{\"s\":\"");
            for (0..run.count) |_| try buf.appendSlice(ra, run.unit);
            try buf.appendSlice(ra, run.tail);
            try std.testing.expectEqualStrings(buf.items, try maskForDisplay(ra, buf.items));
            try std.testing.expect(try std.json.validate(ra, buf.items));
        }
    }

    // Seeded fuzz: random JSON-escaped whitespace/quotes around `//` hashes and credentials.
    var prng = std.Random.DefaultPrng.init(0x20261232);
    const rng = prng.random();
    const breaks = [_][]const u8{ "\\n", "\\r", "\\t", "\\r\\n", "\\n\\n" };
    const quotes = [_][]const u8{ "", "\\\"", "'", "`", "\\\"\\\"", "'," };
    for (0..400) |iter| {
        _ = arena_state.reset(.retain_capacity);
        const a = arena_state.allocator();
        const brk = breaks[rng.uintLessThan(usize, breaks.len)];
        const q = quotes[rng.uintLessThan(usize, quotes.len)];
        const tag = "tok_test_JLZ";
        if (iter % 2 == 0) {
            const payload = try std.mem.concat(a, u8, &.{
                "{\"s\":\"sha512-AA//BB==",
                q,
                brk,
                "\\\"@scope/pkg\\\"\"}",
            });
            const got = try maskForDisplay(a, payload);
            errdefer std.debug.print("fuzz keep failed: in={s} got={s}\n", .{ payload, got });
            try std.testing.expectEqualStrings(payload, got);
            try std.testing.expect(try std.json.validate(a, got));
        } else {
            const sep = if (iter % 4 == 1) "\\\\n" else "\\\"";
            const payload = try std.mem.concat(a, u8, &.{
                "{\"s\":\"https://u:",
                tag,
                sep,
                "@host/p",
                brk,
                "@scope/after\"}",
            });
            const got = try maskForDisplay(a, payload);
            errdefer std.debug.print("fuzz mask failed: in={s} got={s}\n", .{ payload, got });
            try std.testing.expect(std.mem.find(u8, got, tag) == null);
            try std.testing.expect(std.mem.find(u8, got, "@scope/after") != null);
            try std.testing.expectEqualStrings(got, try maskForDisplay(a, got));
            try std.testing.expect(try std.json.validate(a, got));
        }
    }
}
