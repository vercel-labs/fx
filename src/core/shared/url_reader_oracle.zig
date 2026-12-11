//! The reader-set oracle of the `url_reader` fuzz target: four small models
//! of how other readers split a URL, each giving the byte ranges it takes as
//! secret. A marker inside any model's secret range must never show in
//! `url_reader.writeDisplay`'s output, since some reader would read it as a
//! secret there. The models are the spec; keep them small and obvious.
//! Test only: `src/tools/web/url_policy.zig` calls it from the fuzz test.
const std = @import("std");
const url_reader = @import("url_reader.zig");
const text_utils = @import("text_utils.zig");

pub const Range = struct { start: usize, end: usize };
pub const Ranges = std.ArrayList(Range);

pub const Model = enum {
    /// Authority to the first `/`, `?` or `#`; user info before its last
    /// `@`; path segments on `/` with `;key=value` parameters; query and
    /// fragment pairs on `&`.
    rfc3986,
    /// For `http` and `https`: `\` is `/`, and any run of `/` and `\` after
    /// the scheme, also none, starts the authority. Other schemes as RFC 3986.
    whatwg,
    /// User info from after the `//` (or the slashes WHATWG skips) to the
    /// last `@` in the whole text, past `/`, `?` and `#`.
    lax,
    /// As RFC 3986, but query and fragment pairs split on `&` and `;`.
    pairs,
};

/// The text that starts each marker a test plants.
pub const marker_prefix = "tok_test_";

/// Appends the ranges of `text` that `model` takes as secret, in the URL at
/// its start and in every URL nested in it, to any depth. Nested URLs are
/// also found after one percent-decode of the text.
pub fn secretRanges(alloc: std.mem.Allocator, model: Model, text: []const u8, out: *Ranges) std.mem.Allocator.Error!void {
    try readEveryUrl(alloc, model, text, true, out);
    const decoded = try percentDecode(alloc, text);
    defer alloc.free(decoded.bytes);
    defer alloc.free(decoded.from);
    if (decoded.bytes.len == text.len) return;
    var inner: Ranges = .empty;
    defer inner.deinit(alloc);
    try readEveryUrl(alloc, model, decoded.bytes, false, &inner);
    for (inner.items) |range| {
        if (range.end <= range.start) continue;
        const last = range.end - 1;
        try out.append(alloc, .{ .start = decoded.from[range.start], .end = decoded.from[last] + decoded.width(last) });
    }
}

/// Reads every URL start in `text`: a scheme run before a `:` that a `/` or
/// `\` follows, or `http` or `https` in any case before a `:`. With
/// `with_outer` false, the URL at the start of the text is left out.
fn readEveryUrl(alloc: std.mem.Allocator, model: Model, text: []const u8, with_outer: bool, out: *Ranges) !void {
    const last_at = std.mem.findScalarLast(u8, text, '@');
    var colon: usize = 0;
    while (std.mem.findScalarPos(u8, text, colon, ':')) |at| : (colon = at + 1) {
        const slash_after = at + 1 < text.len and (text[at + 1] == '/' or text[at + 1] == '\\');
        var run_start = at;
        while (run_start > 0 and isSchemeByte(text[run_start - 1])) run_start -= 1;
        while (run_start < at and !std.ascii.isAlphabetic(text[run_start])) run_start += 1;
        if (slash_after and run_start < at) try readUrlAt(alloc, model, text, run_start, at, last_at, with_outer, out);
        for ([_][]const u8{ "http", "https" }) |name| {
            if (at < name.len or !std.ascii.eqlIgnoreCase(text[at - name.len .. at], name)) continue;
            if (at - name.len == run_start and slash_after) continue;
            try readUrlAt(alloc, model, text, at - name.len, at, last_at, with_outer, out);
        }
    }
}

fn isSchemeByte(byte: u8) bool {
    return std.ascii.isAlphanumeric(byte) or byte == '+' or byte == '-' or byte == '.';
}

fn readUrlAt(alloc: std.mem.Allocator, model: Model, text: []const u8, start: usize, colon: usize, last_at: ?usize, with_outer: bool, out: *Ranges) !void {
    if (start == 0 and !with_outer) return;
    const scheme = text[start..colon];
    const special = std.ascii.eqlIgnoreCase(scheme, "http") or std.ascii.eqlIgnoreCase(scheme, "https");
    const whatwg = model == .whatwg and special;
    // Where the authority starts, or null when the reader sees none.
    const authority_start: ?usize = switch (model) {
        .rfc3986, .pairs => if (std.mem.startsWith(u8, text[colon + 1 ..], "//")) colon + 3 else null,
        .whatwg, .lax => if (special) skipSlashes(text, colon + 1) else if (std.mem.startsWith(u8, text[colon + 1 ..], "//")) colon + 3 else null,
    };
    const path_ends: []const u8 = if (whatwg) "/\\?#" else "/?#";
    var rest = colon + 1;
    if (authority_start) |a| {
        const authority_end = std.mem.findAnyPos(u8, text, a, path_ends) orelse text.len;
        if (model == .lax) {
            if (last_at) |at| if (at > a) try out.append(alloc, .{ .start = a, .end = at });
            return;
        }
        const host_start = if (std.mem.findScalarLast(u8, text[a..authority_end], '@')) |at| a + at + 1 else a;
        if (host_start > a) try out.append(alloc, .{ .start = a, .end = host_start - 1 });
        if (text_utils.hasSecretToken(text[host_start..authority_end])) try out.append(alloc, .{ .start = host_start, .end = authority_end });
        rest = authority_end;
    } else if (model == .lax) return;

    const query_start = std.mem.findScalarPos(u8, text, rest, '?');
    const fragment_start = std.mem.findScalarPos(u8, text, rest, '#');
    const path_end = @min(query_start orelse text.len, fragment_start orelse text.len);
    try pathRanges(alloc, text, rest, path_end, if (whatwg) "/\\" else "/", out);
    const pair_seps: []const u8 = if (model == .pairs) "&;" else "&";
    if (query_start) |q| if (q < (fragment_start orelse text.len)) try pairRanges(alloc, text, q + 1, fragment_start orelse text.len, pair_seps, out);
    if (fragment_start) |f| try pairRanges(alloc, text, f + 1, text.len, pair_seps, out);
}

fn skipSlashes(text: []const u8, from: usize) usize {
    var at = from;
    while (at < text.len and (text[at] == '/' or text[at] == '\\')) at += 1;
    return at;
}

/// Path segments that hold a known token shape, and the value of each
/// `;key=value` parameter whose key is a credential key.
fn pathRanges(alloc: std.mem.Allocator, text: []const u8, start: usize, end: usize, seps: []const u8, out: *Ranges) !void {
    var seg_start = start;
    while (seg_start <= end) {
        const seg_end = std.mem.findAnyPos(u8, text[0..end], seg_start, seps) orelse end;
        const segment = text[seg_start..seg_end];
        if (text_utils.hasSecretToken(segment)) try out.append(alloc, .{ .start = seg_start, .end = seg_end });
        if (std.mem.findScalar(u8, segment, ';')) |first| try pairRanges(alloc, text, seg_start + first + 1, seg_end, ";", out);
        seg_start = seg_end + 1;
    }
}

/// Pairs split on `seps`: the value of a credential key, and a whole pair
/// that holds a known token shape.
fn pairRanges(alloc: std.mem.Allocator, text: []const u8, start: usize, end: usize, seps: []const u8, out: *Ranges) !void {
    var pair_start = start;
    while (pair_start <= end) {
        const pair_end = std.mem.findAnyPos(u8, text[0..end], pair_start, seps) orelse end;
        const pair = text[pair_start..pair_end];
        if (std.mem.findScalar(u8, pair, '=')) |eq| {
            if (url_reader.isCredentialKey(pair[0..eq])) try out.append(alloc, .{ .start = pair_start + eq + 1, .end = pair_end });
        }
        if (text_utils.hasSecretToken(pair)) try out.append(alloc, .{ .start = pair_start, .end = pair_end });
        pair_start = pair_end + 1;
    }
}

const Decoded = struct {
    bytes: []u8,
    /// The index in the text of each decoded byte.
    from: []usize,
    text_len: usize,

    /// How many bytes of the text the decoded byte at `index` came from.
    fn width(self: Decoded, index: usize) usize {
        const next = if (index + 1 < self.from.len) self.from[index + 1] else self.text_len;
        return next - self.from[index];
    }
};

/// `text` with each `%XX` decoded once. The caller frees both slices.
fn percentDecode(alloc: std.mem.Allocator, text: []const u8) !Decoded {
    var bytes: std.ArrayList(u8) = .empty;
    errdefer bytes.deinit(alloc);
    var from: std.ArrayList(usize) = .empty;
    errdefer from.deinit(alloc);
    var index: usize = 0;
    while (index < text.len) {
        try from.append(alloc, index);
        if (text[index] == '%' and index + 2 < text.len and std.ascii.isHex(text[index + 1]) and std.ascii.isHex(text[index + 2])) {
            try bytes.append(alloc, hexValue(text[index + 1]) * 16 + hexValue(text[index + 2]));
            index += 3;
        } else {
            try bytes.append(alloc, text[index]);
            index += 1;
        }
    }
    return .{ .bytes = try bytes.toOwnedSlice(alloc), .from = try from.toOwnedSlice(alloc), .text_len = text.len };
}

/// The value of a hex digit that `std.ascii.isHex` accepts.
fn hexValue(digit: u8) u8 {
    return switch (digit) {
        '0'...'9' => digit - '0',
        'a'...'f' => digit - 'a' + 10,
        else => digit - 'A' + 10,
    };
}

/// Fails when a marker that a model takes as secret shows in `shown`, the
/// display of `text`. A marker is `marker_prefix` and the letters, digits
/// and `_` after it.
pub fn expectMarkersHidden(alloc: std.mem.Allocator, text: []const u8, shown: []const u8) !void {
    if (std.mem.find(u8, text, marker_prefix) == null) return;
    const models = std.enums.values(Model);
    var ranges: [models.len]Ranges = @splat(Ranges.empty);
    defer for (&ranges) |*list| list.deinit(alloc);
    for (models, &ranges) |model, *list| try secretRanges(alloc, model, text, list);
    var from: usize = 0;
    while (std.mem.findPos(u8, text, from, marker_prefix)) |start| {
        const end = markerEnd(text, start);
        from = end;
        const marker = text[start..end];
        if (!showsMarker(shown, marker)) continue;
        for (models, ranges) |model, list| {
            for (list.items) |range| {
                if (range.start >= end or range.end <= start) continue;
                std.debug.print("shows \"{s}\", which the {t} reader takes as secret: {s}\n  from: {s}\n", .{ marker, model, shown, text });
                return error.TestUnexpectedResult;
            }
        }
    }
}

fn markerEnd(text: []const u8, start: usize) usize {
    var end = start + marker_prefix.len;
    while (end < text.len and (std.ascii.isAlphanumeric(text[end]) or text[end] == '_')) end += 1;
    return end;
}

/// Whether `shown` holds `marker` as a whole marker, so that `tok_test_M1`
/// is not found inside `tok_test_M12`.
fn showsMarker(shown: []const u8, marker: []const u8) bool {
    var from: usize = 0;
    while (std.mem.findPos(u8, shown, from, marker)) |start| {
        if (markerEnd(shown, start) == start + marker.len) return true;
        from = start + 1;
    }
    return false;
}

/// Fails when `shown`, the display of a `text` that reads, names another
/// host than the one `url_reader.read` reads, unless it hides the whole URL.
pub fn expectShownHost(text: []const u8, shown: []const u8) !void {
    const url = switch (url_reader.read(text)) {
        .url => |url| url,
        .unreadable => return,
    };
    if (std.mem.eql(u8, shown, url_reader.unreadable_text)) return;
    const shown_url = switch (url_reader.read(shown)) {
        .url => |shown_url| shown_url,
        .unreadable => {
            std.debug.print("the display does not read as a URL: {s}\n  from: {s}\n", .{ shown, text });
            return error.TestUnexpectedResult;
        },
    };
    if (!std.mem.eql(u8, url.host, shown_url.host)) {
        std.debug.print("the display shows host \"{s}\", not \"{s}\": {s}\n  from: {s}\n", .{ shown_url.host, url.host, shown, text });
        return error.TestUnexpectedResult;
    }
}
