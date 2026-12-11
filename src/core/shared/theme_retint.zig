//! Rewrites text that fx already drew in one theme into another theme's
//! colors, by escape bytes. A loaded theme gives each slot that its file sets
//! its own escape, within the padding limits of `theme.parse`, so each of those
//! slots maps to its own new color. Slots left to the builtin variant, and
//! repeats past the limits, share an escape: the first slot that has it
//! decides its new color. The close after each span it rewrites becomes the
//! close of the span's new open (`rewrite`).

const std = @import("std");
const shared_theme = @import("theme.zig");
const debug_trace = @import("debug_trace.zig");
const io_mod = @import("io.zig");

const Allocator = std.mem.Allocator;
const Theme = shared_theme.Theme;

pub const Token = struct {
    from: []const u8,
    to: []const u8,
};

pub const max_tokens = shared_theme.style_slot_count;

// The builtin themes share escapes between slots that change to different
// colors, so their flips keep a hand-pinned map.
const dark_to_light_builtin = [_]Token{
    .{ .from = "\x1b[1;38;5;255m", .to = "\x1b[1;38;5;235m" },
    .{ .from = "\x1b[38;5;255m", .to = "\x1b[38;5;235m" },
    .{ .from = "\x1b[1;38;5;252m", .to = "\x1b[1;38;5;238m" },
    .{ .from = "\x1b[38;5;252m", .to = "\x1b[38;5;238m" },
    .{ .from = "\x1b[38;5;250m", .to = "\x1b[38;5;241m" },
    .{ .from = "\x1b[38;5;245m", .to = "\x1b[38;5;247m" },
    .{ .from = shared_theme.fx_dark.link_style, .to = shared_theme.fx_light.link_style },
};

const light_to_dark_builtin = [_]Token{
    .{ .from = "\x1b[1;38;5;235m", .to = "\x1b[1;38;5;255m" },
    .{ .from = "\x1b[38;5;235m", .to = "\x1b[38;5;255m" },
    .{ .from = "\x1b[1;38;5;238m", .to = "\x1b[1;38;5;252m" },
    .{ .from = "\x1b[38;5;238m", .to = "\x1b[38;5;252m" },
    .{ .from = "\x1b[38;5;241m", .to = "\x1b[38;5;250m" },
    .{ .from = "\x1b[38;5;247m", .to = "\x1b[38;5;245m" },
    .{ .from = shared_theme.fx_light.link_style, .to = shared_theme.fx_dark.link_style },
};

/// True only for a builtin variant itself: its name and every escape slot
/// match, so a loaded theme that kept a builtin's name still gets a map.
fn isBuiltin(theme: Theme) bool {
    const base = shared_theme.builtin(theme.light);
    if (!std.mem.eql(u8, theme.name, base.name)) return false;
    for (0..shared_theme.style_slot_count) |index| {
        if (!std.mem.eql(u8, shared_theme.styleSlot(theme, index), shared_theme.styleSlot(base, index))) return false;
    }
    return true;
}

/// The escape rewrite map from `from` to `to`, built in `buf` or pinned for a
/// builtin-to-builtin flip. Empty when both are the same builtin or no slot
/// changes. Any custom theme involved gets a map pairing each slot's old
/// escape with its new one, the first slot winning when slots share an
/// escape, longest first so combined forms match before their fg-only
/// equivalents.
pub fn tokens(from: Theme, to: Theme, buf: *[max_tokens]Token) []const Token {
    if (isBuiltin(from) and isBuiltin(to)) {
        if (from.light == to.light) return &.{};
        return if (to.light) dark_to_light_builtin[0..] else light_to_dark_builtin[0..];
    }
    // Any other pair, same variant or not (a `/theme` switch between two dark
    // themes included), maps slot by slot; identical slots map to nothing.

    var n: usize = 0;
    for (0..max_tokens) |index| {
        n = appendPair(buf, n, shared_theme.styleSlot(from, index), shared_theme.styleSlot(to, index));
    }
    sortLongestFirst(buf[0..n]);
    return buf[0..n];
}

fn appendPair(buf: *[max_tokens]Token, n: usize, from: []const u8, to: []const u8) usize {
    // Text holds a close after every span, so a map from one would recolor
    // the text after each of them.
    if (from.len == 0 or shared_theme.isPlainClose(from) or std.mem.eql(u8, from, to) or n >= buf.len) return n;
    for (buf[0..n]) |existing| {
        if (std.mem.eql(u8, existing.from, from)) return n;
    }
    buf[n] = .{ .from = from, .to = to };
    return n + 1;
}

fn sortLongestFirst(map: []Token) void {
    if (map.len < 2) return;
    // The list is bounded by the theme's slots; a local insertion sort avoids
    // pulling a general block-sort implementation into this cold path.
    for (map[1..], 1..) |token, index| {
        var insert_at = index;
        while (insert_at > 0 and token.from.len > map[insert_at - 1].from.len) : (insert_at -= 1) {
            map[insert_at] = map[insert_at - 1];
        }
        map[insert_at] = token;
    }
}

/// `bytes` with each escape of `map` rewritten in one left-to-right pass, so
/// a rewritten escape is never rewritten again, and with the close after
/// each rewritten span made the new open's. Null when nothing changed.
/// Caller owns the returned slice.
pub fn rewrite(alloc: Allocator, bytes: []const u8, map: []const Token) !?[]u8 {
    if (map.len == 0) return null;
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();
    var retint: Retint = .{};
    // An allocating writer fails only when it runs out of memory.
    if (!(retint.feed(&out.writer, bytes, map) catch return error.OutOfMemory)) {
        out.deinit();
        return null;
    }
    return try out.toOwnedSlice();
}

/// The most spans `Retint` keeps open on one line. Past it, the oldest
/// span leaves the stack, so its close stays as it is, and the closes of
/// the spans after it are still rewritten.
const max_open_spans = 16;

/// A span that `Retint` saw open.
const OpenSpan = struct {
    /// A hash of its open as the text drew it, so the same style drawn again
    /// on top of it is no new span: fx draws an outer style again after each
    /// inner span, as a heading after inline code, without closing it.
    open_hash: u64,
    /// The close fx draws after it, `closingFor` of its open, when that
    /// close ends something the open set; null when it ends nothing of it,
    /// as `ESC[39m` ends nothing of an underline.
    from_close: ?[]const u8,
    /// What `from_close` becomes: `closingFor` of the span's new open, or
    /// `from_close` for a span the map leaves alone.
    to_close: []const u8,
    /// The off code of a span that sets one attribute and no color, as
    /// `ESC[24m` for `ESC[4m`, which fx draws after an attribute it opens on
    /// its own. It stays as it is.
    attribute_close: ?[]const u8,

    /// The close at the start of `rest` that ends this span, and what the
    /// retint writes for it, or null.
    fn closeAt(self: OpenSpan, rest: []const u8) ?Close {
        if (self.from_close) |close| {
            if (std.mem.startsWith(u8, rest, close)) return .{ .from = close, .to = self.to_close };
        }
        if (self.attribute_close) |close| {
            if (std.mem.startsWith(u8, rest, close)) return .{ .from = close, .to = close };
        }
        return null;
    }
};

/// A close in the text, and what the retint writes for it.
const Close = struct {
    from: []const u8,
    to: []const u8,
};

/// The spans open at a point in the text, innermost last.
const OpenSpans = struct {
    spans: [max_open_spans]OpenSpan = undefined,
    len: usize = 0,
    /// The stack dropped a span on this line, which the trace said once.
    dropped: bool = false,

    fn push(self: *OpenSpans, span: OpenSpan) void {
        if (self.len > 0 and self.spans[self.len - 1].open_hash == span.open_hash) return;
        if (self.len == self.spans.len) {
            if (!self.dropped) {
                self.dropped = true;
                debug_trace.logf("theme", "theme_retint_span_dropped open_spans={d} reason=limit", .{self.len});
            }
            @memmove(self.spans[0 .. self.len - 1], self.spans[1..self.len]);
            self.len -= 1;
        }
        self.spans[self.len] = span;
        self.len += 1;
    }

    /// The close at the start of `rest` that ends the innermost span, when
    /// there is one.
    fn closing(self: *const OpenSpans, rest: []const u8) ?Close {
        if (self.len == 0) return null;
        return self.spans[self.len - 1].closeAt(rest);
    }

    fn clear(self: *OpenSpans) void {
        self.len = 0;
        self.dropped = false;
    }
};

/// `rewrite`'s pass, kept open between calls, for text that is retinted in
/// parts: a paced reply's restore log, and then the tail after it, whose
/// closes end the spans the log opened (`tests/tla/assistant_stream/RestoreReplay.tla`
/// `RestoreMatchesRetint`).
///
/// fx draws a span as its open, its text, and its close: `closingFor(open)`
/// after a theme's style, or the attribute's own off code after an
/// attribute it opens on its own, as `ESC[24m` after a link's `ESC[4m`. A
/// new open that sets bold, italic, or a background the old one did not
/// would carry it past the span, and one that drops them would end them for
/// an outer span, so the close after a span that the map rewrites becomes
/// `closingFor` of its new open. Every SGR that sets something opens a span
/// here, rewritten or not, and a close ends the innermost span only when it
/// ends something that span set. A line break or a full reset ends them all,
/// so a close that matches no open of its line stays as it is.
pub const Retint = struct {
    spans: OpenSpans = .{},

    /// Whether every span this pass saw open since the last line break or
    /// reset ended at its close: none is still open, and none left the
    /// stack at its bound, whose close would stay as it is.
    pub fn closedEverySpan(self: *const Retint) bool {
        return self.spans.len == 0 and !self.spans.dropped;
    }

    /// Writes `bytes` to `out` with each escape of `map` rewritten, as
    /// `rewrite` does, going on from the spans earlier calls left open.
    /// Returns whether anything changed.
    pub fn feed(self: *Retint, out: *std.Io.Writer, bytes: []const u8, map: []const Token) !bool {
        var changed = false;
        var index: usize = 0;
        while (index < bytes.len) {
            const rest = bytes[index..];
            if (rest[0] == '\n') {
                self.spans.clear();
                try out.writeByte('\n');
                index += 1;
                continue;
            }
            if (rest[0] != 0x1b) {
                const next = std.mem.findAnyPos(u8, bytes, index, "\x1b\n") orelse bytes.len;
                try out.writeAll(bytes[index..next]);
                index = next;
                continue;
            }
            if (self.spans.closing(rest)) |close| {
                try out.writeAll(close.to);
                if (!std.mem.eql(u8, close.from, close.to)) changed = true;
                index += close.from.len;
                self.spans.len -= 1;
                continue;
            }
            const token = for (map) |token| {
                if (std.mem.startsWith(u8, rest, token.from)) break token;
            } else null;
            if (token) |hit| {
                try out.writeAll(hit.to);
                self.spans.push(.{
                    .open_hash = std.hash.Wyhash.hash(0, hit.from),
                    .from_close = shared_theme.closingFor(hit.from),
                    .to_close = shared_theme.closingFor(hit.to),
                    .attribute_close = null,
                });
                index += hit.from.len;
                changed = true;
                continue;
            }
            const len = sgrLen(rest) orelse 1;
            const escape = rest[0..len];
            if (len > 1) self.noteUnmapped(escape);
            try out.writeAll(escape);
            index += len;
        }
        return changed;
    }

    /// Notes an SGR the map leaves alone: a reset ends every span, and one
    /// that sets something after its last reset opens a span.
    fn noteUnmapped(self: *Retint, escape: []const u8) void {
        const parameters = sgrParameters(escape);
        switch (parameters.reset) {
            .none => {},
            .reset_only => {
                self.spans.clear();
                return;
            },
            .reset_then_sets => self.spans.clear(),
        }
        if (shared_theme.isPlainClose(escape)) return;
        const closing = shared_theme.closingFor(escape);
        const from_close: ?[]const u8 = if (parameters.sets_closed_by_closing_for) closing else null;
        const attribute_close = attributeClose(escape);
        if (from_close == null and attribute_close == null) return;
        self.spans.push(.{
            .open_hash = std.hash.Wyhash.hash(0, escape),
            .from_close = from_close,
            .to_close = closing,
            .attribute_close = attribute_close,
        });
    }
};

/// Where an SGR resets every style.
pub const Reset = enum {
    none,
    /// A parameter resets, and nothing after it sets a style, as in
    /// `ESC[0m`, `ESC[00m`, or `ESC[1;0m`.
    reset_only,
    /// A parameter resets, and a later one sets a style, as in `ESC[0;1m`.
    reset_then_sets,
};

/// What `sgrParameters` reads from an SGR.
const SgrParameters = struct {
    reset: Reset = .none,
    /// After its last reset, it sets a foreground, a background through 48,
    /// bold, or italic, which `closingFor` ends.
    sets_closed_by_closing_for: bool = false,
};

/// Reads the parameters of the SGR `escape` as the pacer's SGR tracker does
/// (`SgrState` in src/ui/assistant/pacer.zig), so the restore log that reads
/// resets here and the state agree: each by value; the operands of an
/// extended color only when all of them follow
/// (`shared_theme.semicolonColorOperands`), so the 0 of `38;05;0` is an
/// operand and the 0 of `38;0` resets; and a parameter with a colon as its
/// own subparameters (`shared_theme.colonParameter`), which never reset. An empty parameter,
/// or one of only zeros, resets every style (ECMA-48 8.3.117). Anything but
/// a whole SGR reads as nothing.
fn sgrParameters(escape: []const u8) SgrParameters {
    var result: SgrParameters = .{};
    const len = sgrLen(escape) orelse return result;
    if (len != escape.len) return result;
    var sets_after_reset = false;
    var reset_seen = false;
    var parameters = std.mem.splitScalar(u8, escape[2 .. escape.len - 1], ';');
    while (parameters.next()) |parameter| {
        if (std.mem.findScalar(u8, parameter, ':') != null) {
            switch (shared_theme.colonParameter(parameter)) {
                .nothing, .underline_off => {},
                .underline_on, .underline_color => sets_after_reset = true,
                .foreground, .background => {
                    sets_after_reset = true;
                    result.sets_closed_by_closing_for = true;
                },
            }
            continue;
        }
        const value = if (parameter.len == 0) 0 else std.fmt.parseUnsigned(u16, parameter, 10) catch std.math.maxInt(u16);
        switch (value) {
            0 => {
                reset_seen = true;
                sets_after_reset = false;
                result.sets_closed_by_closing_for = false;
            },
            38, 48, 58 => {
                // The introducer alone sets no color, and the parameters
                // after it count on their own.
                const operands = shared_theme.semicolonColorOperands(parameters.rest());
                if (operands == 0) continue;
                for (0..operands) |_| _ = parameters.next();
                sets_after_reset = true;
                if (value != 58) result.sets_closed_by_closing_for = true;
            },
            1, 3, 30...37, 90...97 => {
                sets_after_reset = true;
                result.sets_closed_by_closing_for = true;
            },
            22, 23, 24, 25, 27, 28, 29, 39, 49, 55, 59 => {},
            else => sets_after_reset = true,
        }
    }
    if (reset_seen) result.reset = if (sets_after_reset) .reset_then_sets else .reset_only;
    return result;
}

/// Whether the SGR `escape` resets every style, and whether it sets one
/// after that, for a reader that keeps the SGRs since the last reset. Bytes
/// that are not one whole SGR reset nothing.
pub fn resetOf(escape: []const u8) Reset {
    return sgrParameters(escape).reset;
}

/// Whether the span stack pairs the closes after `escape`, one whole SGR,
/// alike whether a flip's map rewrites it or leaves it alone: a map's open
/// ends at `closingFor` of itself, and an SGR the map leaves alone ends there
/// only when it sets something `closingFor` ends, or at its own off code when
/// it sets one attribute alone (`Retint.noteUnmapped`). A reader that runs
/// the stack with no map has the stack of any flip only when every slot
/// escape it read pairs alike. A plain close is in no map.
pub fn pairsAlikeMappedOrNot(escape: []const u8) bool {
    const len = sgrLen(escape) orelse return false;
    if (len != escape.len) return false;
    if (shared_theme.isPlainClose(escape)) return true;
    const parameters = sgrParameters(escape);
    return parameters.reset == .none and parameters.sets_closed_by_closing_for and attributeClose(escape) == null;
}

/// The off code of an SGR that sets exactly one attribute and no color, as
/// fx closes an attribute it opens on its own, or null. `escape` is a whole
/// SGR (`sgrLen`).
fn attributeClose(escape: []const u8) ?[]const u8 {
    const parameters = escape[2 .. escape.len - 1];
    if (std.mem.findScalar(u8, parameters, ';') != null) return null;
    if (std.mem.findScalar(u8, parameters, ':') != null) {
        return if (shared_theme.colonParameter(parameters) == .underline_on) "\x1b[24m" else null;
    }
    const value = std.fmt.parseUnsigned(u16, parameters, 10) catch return null;
    return switch (value) {
        1, 2 => "\x1b[22m",
        3 => "\x1b[23m",
        4 => "\x1b[24m",
        5, 6 => "\x1b[25m",
        7 => "\x1b[27m",
        8 => "\x1b[28m",
        9 => "\x1b[29m",
        53 => "\x1b[55m",
        else => null,
    };
}

/// The length of the SGR that `rest` starts with, or null when it starts
/// with another escape or an SGR without its end.
fn sgrLen(rest: []const u8) ?usize {
    if (!std.mem.startsWith(u8, rest, "\x1b[")) return null;
    for (rest[2..], 2..) |byte, at| {
        if (byte == 'm') return at + 1;
        if (!std.ascii.isDigit(byte) and byte != ';' and byte != ':') return null;
    }
    return null;
}

/// The escape `escape` maps to, or null when the map does not rewrite it.
pub fn mapped(escape: []const u8, map: []const Token) ?[]const u8 {
    for (map) |token| {
        if (std.mem.eql(u8, token.from, escape)) return token.to;
    }
    return null;
}

test "custom flip maps each slot to its own color" {
    var dark = shared_theme.fx_dark;
    dark.name = "probe-dark";
    dark.inline_code_open = "\x1b[38;2;136;192;208m";
    dark.link_style = "\x1b[38;2;129;161;193m";
    var light = shared_theme.fx_light;
    light.name = "probe-light";
    light.inline_code_open = "\x1b[38;2;23;108;116m";
    light.link_style = "\x1b[38;2;0;100;176m";

    var buf: [max_tokens]Token = undefined;
    const map = tokens(dark, light, &buf);
    try std.testing.expectEqualStrings("\x1b[38;2;23;108;116m", mapped(dark.inline_code_open, map).?);
    try std.testing.expectEqualStrings("\x1b[38;2;0;100;176m", mapped(dark.link_style, map).?);

    const alloc = std.testing.allocator;
    const out = (try rewrite(alloc, "a \x1b[38;2;136;192;208mcode\x1b[39m and \x1b[38;2;129;161;193mlink\x1b[39m", map)).?;
    defer alloc.free(out);
    try std.testing.expectEqualStrings("a \x1b[38;2;23;108;116mcode\x1b[39m and \x1b[38;2;0;100;176mlink\x1b[39m", out);
}

test "slots that share a color in one loaded theme still map to their own colors" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    // As in many editor theme pairs: the light one shares colors the dark one keeps apart.
    const light = try shared_theme.parse(alloc,
        \\{ "type": "light", "name": "probe-light",
        \\  "colors": { "hint": "#141414", "red": "#BE1744", "diff_removed": "#BE1744" },
        \\  "syntax": { "variable": "#141414", "operator": "#141414" } }
    , .{ .truecolor = true });
    const dark = try shared_theme.parse(alloc,
        \\{ "type": "dark", "name": "probe-dark",
        \\  "colors": { "hint": "#F0F0F0", "red": "#FC6B83", "diff_removed": "#E34671" },
        \\  "syntax": { "variable": "#D6D6DD", "operator": "#D6D6DD" } }
    , .{ .truecolor = true });

    var buf: [max_tokens]Token = undefined;
    const map = tokens(light, dark, &buf);
    try std.testing.expectEqualStrings(dark.red_style, mapped(light.red_style, map).?);
    try std.testing.expectEqualStrings(dark.diff_removed_style, mapped(light.diff_removed_style, map).?);
    try std.testing.expectEqualStrings(dark.hint_style, mapped(light.hint_style, map).?);
    try std.testing.expectEqualStrings(dark.syntax.variable_style, mapped(light.syntax.variable_style, map).?);
    try std.testing.expectEqualStrings(dark.syntax.operator_style, mapped(light.syntax.operator_style, map).?);

    // And back: every slot returns to its own light color.
    const back = tokens(dark, light, &buf);
    try std.testing.expectEqualStrings(light.diff_removed_style, mapped(dark.diff_removed_style, back).?);
    try std.testing.expectEqualStrings(light.syntax.operator_style, mapped(dark.syntax.operator_style, back).?);
}

test "a slot with the bytes of a close maps to nothing, so the closes after spans stay" {
    var from = shared_theme.fx_dark;
    from.name = "probe-close";
    from.hint_style = "\x1b[39m";
    from.inline_code_open = "\x1b[38;5;1m";
    var to = shared_theme.fx_dark;
    to.name = "probe-after";
    to.hint_style = "\x1b[38;5;2m";
    to.inline_code_open = "\x1b[38;5;3m";

    var buf: [max_tokens]Token = undefined;
    const map = tokens(from, to, &buf);
    try std.testing.expect(mapped("\x1b[39m", map) == null);
    try std.testing.expectEqualStrings(to.inline_code_open, mapped(from.inline_code_open, map).?);

    const alloc = std.testing.allocator;
    const out = (try rewrite(alloc, "\x1b[38;5;1mcode\x1b[39m after", map)).?;
    defer alloc.free(out);
    try std.testing.expectEqualStrings("\x1b[38;5;3mcode\x1b[39m after", out);
}

test "same variant needs no map and rewrites nothing" {
    var buf: [max_tokens]Token = undefined;
    try std.testing.expectEqual(@as(usize, 0), tokens(shared_theme.fx_dark, shared_theme.fx_dark, &buf).len);
    try std.testing.expect(try rewrite(std.testing.allocator, "\x1b[38;5;255mx", &.{}) == null);
}

test "builtin flip rewrites links both ways" {
    var buf: [max_tokens]Token = undefined;
    const to_light = tokens(shared_theme.fx_dark, shared_theme.fx_light, &buf);
    try std.testing.expectEqualStrings(shared_theme.fx_light.link_style, mapped(shared_theme.fx_dark.link_style, to_light).?);
    const to_dark = tokens(shared_theme.fx_light, shared_theme.fx_dark, &buf);
    try std.testing.expectEqualStrings(shared_theme.fx_dark.link_style, mapped(shared_theme.fx_light.link_style, to_dark).?);
}

test "a rewritten escape is not rewritten again in the same pass" {
    const map = [_]Token{
        .{ .from = "\x1b[38;5;1m", .to = "\x1b[38;5;2m" },
        .{ .from = "\x1b[38;5;2m", .to = "\x1b[38;5;3m" },
    };
    const alloc = std.testing.allocator;
    const out = (try rewrite(alloc, "\x1b[38;5;1mA\x1b[38;5;2mB", &map)).?;
    defer alloc.free(out);
    try std.testing.expectEqualStrings("\x1b[38;5;2mA\x1b[38;5;3mB", out);
}

test "switching between two themes of the same variant maps their colors" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const dotmatrix = try shared_theme.parse(alloc, shared_theme.namedTheme("dotmatrix").?.bytes(false), .{ .truecolor = true });
    const breadbin = try shared_theme.parse(alloc, shared_theme.namedTheme("breadbin").?.bytes(false), .{ .truecolor = true });
    var buf: [max_tokens]Token = undefined;
    const map = tokens(dotmatrix, breadbin, &buf);
    try std.testing.expectEqualStrings(breadbin.hint_style, mapped(dotmatrix.hint_style, map).?);
    try std.testing.expectEqual(@as(usize, 0), tokens(dotmatrix, dotmatrix, &buf).len);
    try std.testing.expectEqual(@as(usize, 0), tokens(shared_theme.fx_dark, shared_theme.fx_dark, &buf).len);
}

test "a live switch between shipped themes maps each slot a theme sets to its own new escape, in 256 colors too" {
    // From FXC-3660: in 256 colors a shipped theme drew several slots in one
    // escape, so the first of them decided the new color of all.
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    for ([_]bool{ true, false }) |truecolor| {
        var themes: std.ArrayList(Theme) = .empty;
        for ([_]bool{ false, true }) |light| {
            try themes.append(alloc, shared_theme.off(light));
            for (shared_theme.named_themes) |named| {
                try themes.append(alloc, try shared_theme.parse(alloc, named.bytes(light), .{ .truecolor = truecolor }));
            }
        }
        // Shipped theme files keep the builtin's name, so a pair is told
        // apart by its place in the list.
        for (themes.items, 0..) |from, from_index| {
            for (themes.items, 0..) |to, to_index| {
                if (from_index == to_index) continue;
                var buf: [max_tokens]Token = undefined;
                const map = tokens(from, to, &buf);
                for (0..shared_theme.style_slot_count) |index| {
                    const old = shared_theme.styleSlot(from, index);
                    // An empty slot has no escape to map.
                    if (old.len == 0) continue;
                    errdefer std.debug.print("truecolor={} theme {d} -> {d}: slot {d}\n", .{ truecolor, from_index, to_index, index });
                    const new = mapped(old, map) orelse old;
                    // Slots a file leaves to the builtin share its bytes, so
                    // the first of them that changes decides their new
                    // escape (FXC-3677).
                    if (!from.palette_only and std.mem.eql(u8, old, shared_theme.styleSlot(shared_theme.builtin(from.light), index))) {
                        try std.testing.expectEqualStrings(firstChangedSlot(from, to, old), new);
                        continue;
                    }
                    try std.testing.expectEqualStrings(shared_theme.styleSlot(to, index), new);
                }
            }
        }
    }
    // The terminal's mode flips geist from light to dark in 256 colors:
    // inline code takes dark's inline code color, not another slot's.
    const light = try shared_theme.parse(alloc, shared_theme.namedTheme("geist").?.bytes(true), .{ .truecolor = false });
    const dark = try shared_theme.parse(alloc, shared_theme.namedTheme("geist").?.bytes(false), .{ .truecolor = false });
    var buf: [max_tokens]Token = undefined;
    try std.testing.expectEqualStrings(dark.inline_code_open, mapped(light.inline_code_open, tokens(light, dark, &buf)).?);
}

/// The new escape of the first slot of `from` with the bytes `old` that
/// changes in `to`, or `old` when none does or `old` is a close. Test helper.
fn firstChangedSlot(from: Theme, to: Theme, old: []const u8) []const u8 {
    if (shared_theme.isPlainClose(old)) return old;
    for (0..shared_theme.style_slot_count) |index| {
        const next = shared_theme.styleSlot(to, index);
        if (std.mem.eql(u8, shared_theme.styleSlot(from, index), old) and !std.mem.eql(u8, next, old)) return next;
    }
    return old;
}

test "the close after a rewritten span is the new open's, so bold and italic end with the span" {
    // From #5311's gate: in 256 colors beige-dark's comment color became
    // breadbin's bold one, and the old close after it, ESC[39m, left the
    // rest of the row bold.
    const alloc = std.testing.allocator;
    const map = [_]Token{
        .{ .from = "\x1b[38;5;1m", .to = "\x1b[1;38;5;2m" },
        .{ .from = "\x1b[1;38;5;3m", .to = "\x1b[38;5;4m" },
        .{ .from = "\x1b[1;38;5;5m", .to = "\x1b[1;3;38;5;6m" },
    };
    const Case = struct { name: []const u8, text: []const u8, want: []const u8 };
    for ([_]Case{
        .{ .name = "a new open that adds bold", .text = "a \x1b[38;5;1mx\x1b[39m b", .want = "a \x1b[1;38;5;2mx\x1b[39m\x1b[22m b" },
        .{ .name = "a new open that drops bold", .text = "\x1b[1;38;5;3mx\x1b[39m\x1b[22m y", .want = "\x1b[38;5;4mx\x1b[39m y" },
        .{
            .name = "a heading around code, with the heading drawn again after it",
            .text = "\x1b[1;38;5;5mT \x1b[38;5;1mc\x1b[39m\x1b[1;38;5;5m u\x1b[39m\x1b[22m",
            .want = "\x1b[1;3;38;5;6mT \x1b[1;38;5;2mc\x1b[39m\x1b[22m\x1b[1;3;38;5;6m u\x1b[39m\x1b[22m\x1b[23m",
        },
        .{
            .name = "a span the map leaves alone, inside one it rewrites, keeps its own close",
            .text = "\x1b[38;5;1ma \x1b[38;5;9mb\x1b[39m c\x1b[39m",
            .want = "\x1b[1;38;5;2ma \x1b[38;5;9mb\x1b[39m c\x1b[39m\x1b[22m",
        },
        .{ .name = "a line break ends the spans", .text = "\x1b[38;5;1mspan\ntail\x1b[39m", .want = "\x1b[1;38;5;2mspan\ntail\x1b[39m" },
        .{ .name = "a full reset ends the spans", .text = "\x1b[38;5;1ma\x1b[0m b\x1b[39m", .want = "\x1b[1;38;5;2ma\x1b[0m b\x1b[39m" },
        // From #5311's deep review: an attribute fx opens on its own, as a
        // link's underline, ends with its own off code.
        .{
            .name = "an underline inside a span ends with ESC[24m, and the span's close is still rewritten",
            .text = "\x1b[38;5;1m\x1b[4mx\x1b[24m\x1b[39m b",
            .want = "\x1b[1;38;5;2m\x1b[4mx\x1b[24m\x1b[39m\x1b[22m b",
        },
        .{
            .name = "an emphasis inside a heading ends with ESC[23m",
            .text = "\x1b[1;38;5;5mH \x1b[3mem\x1b[23m t\x1b[39m\x1b[22m",
            .want = "\x1b[1;3;38;5;6mH \x1b[3mem\x1b[23m t\x1b[39m\x1b[22m\x1b[23m",
        },
        .{ .name = "a reset in a later parameter ends the spans", .text = "\x1b[38;5;1ma\x1b[22;0m b\x1b[39m", .want = "\x1b[1;38;5;2ma\x1b[22;0m b\x1b[39m" },
    }) |case| {
        errdefer std.debug.print("case {s}\n", .{case.name});
        const out = (try rewrite(alloc, case.text, &map)).?;
        defer alloc.free(out);
        try std.testing.expectEqualStrings(case.want, out);
    }

    // Fed in two parts, as a paced reply's restore log and then its tail,
    // the close in the second part ends the span the first part opened.
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    var retint: Retint = .{};
    try std.testing.expect(try retint.feed(&out.writer, "a \x1b[38;5;1mx", &map));
    try std.testing.expect(try retint.feed(&out.writer, "y\x1b[39m b", &map));
    try std.testing.expectEqualStrings("a \x1b[1;38;5;2mxy\x1b[39m\x1b[22m b", out.written());
    // A span the map leaves alone changes nothing.
    try std.testing.expect(try rewrite(alloc, "\x1b[38;5;9mx\x1b[39m", &map) == null);
}

test "an outer style drawn again after each inner span is one span, so a long line keeps rewriting closes" {
    // From #5311's deep review: a heading drawn again after each of its
    // inline code spans pushed a span each time, and the sixteenth turned
    // close rewriting off for the rest of the line.
    const alloc = std.testing.allocator;
    const map = [_]Token{
        .{ .from = "\x1b[38;5;1m", .to = "\x1b[1;38;5;2m" },
        .{ .from = "\x1b[38;5;3m", .to = "\x1b[3;38;5;4m" },
    };
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(alloc);
    var want: std.ArrayList(u8) = .empty;
    defer want.deinit(alloc);
    try text.appendSlice(alloc, "\x1b[38;5;1mH");
    try want.appendSlice(alloc, "\x1b[1;38;5;2mH");
    for (0..20) |_| {
        try text.appendSlice(alloc, " \x1b[38;5;3mc\x1b[39m\x1b[38;5;1m t");
        try want.appendSlice(alloc, " \x1b[3;38;5;4mc\x1b[39m\x1b[23m\x1b[1;38;5;2m t");
    }
    try text.appendSlice(alloc, "\x1b[39m end");
    try want.appendSlice(alloc, "\x1b[39m\x1b[22m end");
    const out = (try rewrite(alloc, text.items, &map)).?;
    defer alloc.free(out);
    try std.testing.expectEqualStrings(want.items, out);
}

test "a line with more open spans than the stack holds drops the oldest, says so once in the trace, and keeps rewriting" {
    // From #5311's deep review: past sixteen open spans, close rewriting
    // stopped for the rest of the line with no trace.
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const trace_path = try std.Io.Dir.path.join(alloc, &.{ root, "trace.log" });
    defer alloc.free(trace_path);
    debug_trace.resetForTest();
    try debug_trace.configureForTest(alloc, trace_path);
    defer debug_trace.resetForTest();

    const map = [_]Token{.{ .from = "\x1b[38;5;1m", .to = "\x1b[1;38;5;2m" }};
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(alloc);
    for (0..max_open_spans + 2) |index| try text.print(alloc, "\x1b[38;5;{d}m", .{100 + index});
    try text.appendSlice(alloc, "\x1b[38;5;1mx\x1b[39m y");
    const out = (try rewrite(alloc, text.items, &map)).?;
    defer alloc.free(out);
    try std.testing.expect(std.mem.endsWith(u8, out, "\x1b[1;38;5;2mx\x1b[39m\x1b[22m y"));

    var file = try std.Io.Dir.openFileAbsolute(std.testing.io, trace_path, .{});
    defer file.close(std.testing.io);
    var read_buf: [1024]u8 = undefined;
    var reader = file.reader(std.testing.io, &read_buf);
    const trace = try reader.interface.allocRemaining(alloc, .limited(64 * 1024));
    defer alloc.free(trace);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, trace, "theme_retint_span_dropped open_spans=16 reason=limit"));
}

test "a reset in any parameter of an SGR is a reset, and an extended color's zero operand is not" {
    // From #5311's deep review: only the first parameter counted, and
    // `ESC[00m` reset the spans and then opened one.
    for ([_][]const u8{ "\x1b[m", "\x1b[0m", "\x1b[00m", "\x1b[1;0m", "\x1b[22;0m", "\x1b[38;5;1;0m" }) |escape| {
        errdefer std.debug.print("{f}\n", .{std.ascii.hexEscape(escape, .lower)});
        try std.testing.expectEqual(Reset.reset_only, resetOf(escape));
    }
    for ([_][]const u8{ "\x1b[0;1m", "\x1b[1;0;3m", "\x1b[;38;5;2m" }) |escape| {
        errdefer std.debug.print("{f}\n", .{std.ascii.hexEscape(escape, .lower)});
        try std.testing.expectEqual(Reset.reset_then_sets, resetOf(escape));
    }
    for ([_][]const u8{ "\x1b[1m", "\x1b[38;5;0m", "\x1b[48;2;0;0;0m", "\x1b[38:5:0m", "\x1b[22m" }) |escape| {
        errdefer std.debug.print("{f}\n", .{std.ascii.hexEscape(escape, .lower)});
        try std.testing.expectEqual(Reset.none, resetOf(escape));
    }
}

test "an SGR resets as the pacer's SGR tracker reads it: by value, with a color's operands only when they all follow, and never in a colon form" {
    // From #5375's deep review: the mode `05` of `ESC[38;05;0m` missed the
    // `5` of an indexed color, so its 0 operand read as a reset; a color cut
    // short swallowed the 0 after it; and an empty part before a colon read
    // as a reset. `SgrState` in src/ui/assistant/pacer.zig and the terminal
    // engine read these as the cases below say; the pacer's tests hold them
    // to the engine.
    for ([_][]const u8{ "\x1b[38;0m", "\x1b[48;0m", "\x1b[38;2;0m", "\x1b[38;5:1;0m", "\x1b[38;2;1:2;0;0m", "\x1b[1;38;0m" }) |escape| {
        errdefer std.debug.print("{f}\n", .{std.ascii.hexEscape(escape, .lower)});
        try std.testing.expectEqual(Reset.reset_only, resetOf(escape));
    }
    for ([_][]const u8{ "\x1b[38;0;1m", "\x1b[38;2;0;3m" }) |escape| {
        errdefer std.debug.print("{f}\n", .{std.ascii.hexEscape(escape, .lower)});
        try std.testing.expectEqual(Reset.reset_then_sets, resetOf(escape));
    }
    for ([_][]const u8{ "\x1b[38;05;0m", "\x1b[48;02;0;0;0m", "\x1b[:1m", "\x1b[0:1m", "\x1b[4:0m", "\x1b[38m" }) |escape| {
        errdefer std.debug.print("{f}\n", .{std.ascii.hexEscape(escape, .lower)});
        try std.testing.expectEqual(Reset.none, resetOf(escape));
    }
}

test "resetOf reads only a whole SGR, and anything else as no reset" {
    for ([_][]const u8{ "", "\x1b", "\x1b[", "\x1b[0", "m", "[0m", "\x1b[0mx", "\x1b]0m", "\x1b[>0m" }) |bytes| {
        errdefer std.debug.print("{f}\n", .{std.ascii.hexEscape(bytes, .lower)});
        try std.testing.expectEqual(Reset.none, resetOf(bytes));
    }
}

test "an SGR pairs its closes alike mapped or not only when it sets a color or bold or italic, with no reset and no lone attribute" {
    for ([_][]const u8{ "\x1b[38;5;1m", "\x1b[1;38;5;2m", "\x1b[48;5;3m", "\x1b[3;4m", "\x1b[39m" }) |escape| {
        errdefer std.debug.print("{f}\n", .{std.ascii.hexEscape(escape, .lower)});
        try std.testing.expect(pairsAlikeMappedOrNot(escape));
    }
    // A lone attribute, a style closingFor does not end, a reset, two SGRs,
    // or no SGR at all.
    for ([_][]const u8{ "\x1b[1m", "\x1b[4m", "\x1b[2;4m", "\x1b[0;38;5;1m", "\x1b[38;5;1m\x1b[1m", "", "\x1b[38;5;1" }) |escape| {
        errdefer std.debug.print("{f}\n", .{std.ascii.hexEscape(escape, .lower)});
        try std.testing.expect(!pairsAlikeMappedOrNot(escape));
    }
}

test "an SGR the terminal reads as a reset ends the spans, and one it reads as none leaves them open" {
    // From #5375's deep review: the retint read these as the terminal does
    // not, so the close after them ended the wrong span or none.
    const alloc = std.testing.allocator;
    const map = [_]Token{.{ .from = "\x1b[38;5;1m", .to = "\x1b[1;38;5;2m" }};
    const Case = struct { name: []const u8, text: []const u8, want: []const u8 };
    for ([_]Case{
        .{ .name = "a color cut short resets", .text = "\x1b[38;5;1ma\x1b[38;0m b\x1b[39m", .want = "\x1b[1;38;5;2ma\x1b[38;0m b\x1b[39m" },
        .{ .name = "an RGB color cut short resets", .text = "\x1b[38;5;1ma\x1b[38;2;0m b\x1b[39m", .want = "\x1b[1;38;5;2ma\x1b[38;2;0m b\x1b[39m" },
        .{
            .name = "an indexed color with a padded mode is a span of its own",
            .text = "\x1b[38;5;1ma \x1b[38;05;0mb\x1b[39m c\x1b[39m",
            .want = "\x1b[1;38;5;2ma \x1b[38;05;0mb\x1b[39m c\x1b[39m\x1b[22m",
        },
        .{ .name = "an underline's colon off code opens no span", .text = "\x1b[38;5;1ma\x1b[4:0m b\x1b[39m", .want = "\x1b[1;38;5;2ma\x1b[4:0m b\x1b[39m\x1b[22m" },
        .{ .name = "an empty part before a colon is no reset", .text = "\x1b[38;5;1ma\x1b[:1m b\x1b[39m", .want = "\x1b[1;38;5;2ma\x1b[:1m b\x1b[39m\x1b[22m" },
        .{ .name = "a bare introducer sets no color", .text = "\x1b[38;5;1ma\x1b[38m b\x1b[39m", .want = "\x1b[1;38;5;2ma\x1b[38m b\x1b[39m\x1b[22m" },
        .{
            .name = "an underline style in a colon form ends with ESC[24m",
            .text = "\x1b[38;5;1m\x1b[4:3mx\x1b[24m\x1b[39m b",
            .want = "\x1b[1;38;5;2m\x1b[4:3mx\x1b[24m\x1b[39m\x1b[22m b",
        },
    }) |case| {
        errdefer std.debug.print("case {s}\n", .{case.name});
        const out = (try rewrite(alloc, case.text, &map)).?;
        defer alloc.free(out);
        try std.testing.expectEqualStrings(case.want, out);
    }
}

test "a colon color form without its mode or all its parts opens no span and is no style after a reset" {
    // From #5444's deep review (FXC-3798, B2): any 38, 48, or 58 colon form
    // read as a color, so it opened a span that the close of the span
    // around it ended, and that close stayed the old one, leaving the new
    // open's bold on. tmux 3.6 and the pacer's SGR tracker read these as
    // nothing (`shared_theme.colonParameter`).
    const alloc = std.testing.allocator;
    const map = [_]Token{.{ .from = "\x1b[38;5;1m", .to = "\x1b[1;38;5;2m" }};
    for ([_][]const u8{ "38:5", "38:", "38:2:1:2", "38:7:1", "48:5", "58:2:1:2", "38:2:1:2:3:4:5:6", "38:2:1:256:3" }) |form| {
        errdefer std.debug.print("form {s}\n", .{form});
        const text = try std.mem.concat(alloc, u8, &.{ "\x1b[38;5;1ma\x1b[", form, "mb\x1b[39m" });
        defer alloc.free(text);
        const want = try std.mem.concat(alloc, u8, &.{ "\x1b[1;38;5;2ma\x1b[", form, "mb\x1b[39m\x1b[22m" });
        defer alloc.free(want);
        const out = (try rewrite(alloc, text, &map)).?;
        defer alloc.free(out);
        try std.testing.expectEqualStrings(want, out);
        const after_reset = try std.mem.concat(alloc, u8, &.{ "\x1b[0;", form, "m" });
        defer alloc.free(after_reset);
        try std.testing.expectEqual(Reset.reset_only, resetOf(after_reset));
    }
    // A whole colon color is a style after a reset.
    for ([_][]const u8{ "\x1b[0;38:5:1m", "\x1b[0;48:2::1:2:3m", "\x1b[0;38:2:1:2:3m", "\x1b[0;58:5:1m", "\x1b[0;4:3m" }) |escape| {
        errdefer std.debug.print("{f}\n", .{std.ascii.hexEscape(escape, .lower)});
        try std.testing.expectEqual(Reset.reset_then_sets, resetOf(escape));
    }
}

test "rewrite says it ran out of memory, not that its writer failed" {
    // From #5444's deep review (FXC-3798, follow-up 2): an allocating
    // writer that cannot grow fails with `error.WriteFailed`, which reached
    // the caller in place of `error.OutOfMemory`.
    const map = [_]Token{.{ .from = "\x1b[38;5;1m", .to = "\x1b[1;38;5;2m" }};
    try std.testing.expectError(error.OutOfMemory, rewrite(std.testing.failing_allocator, "\x1b[38;5;1mword\x1b[39m", &map));
}

test "every span a live switch between shipped themes rewrites closes as a render in the new theme does" {
    // From #5311's gate: the close after a span stayed the old theme's.
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    for ([_]bool{ true, false }) |truecolor| {
        var themes: std.ArrayList(Theme) = .empty;
        for ([_]bool{ false, true }) |light| {
            try themes.append(alloc, shared_theme.builtin(light));
            try themes.append(alloc, shared_theme.off(light));
            for (shared_theme.named_themes) |named| {
                try themes.append(alloc, try shared_theme.parse(alloc, named.bytes(light), .{ .truecolor = truecolor }));
            }
        }
        for (themes.items, 0..) |from, from_index| {
            for (themes.items, 0..) |to, to_index| {
                if (from_index == to_index) continue;
                var buf: [max_tokens]Token = undefined;
                const map = tokens(from, to, &buf);
                for (0..shared_theme.style_slot_count) |index| {
                    const old = shared_theme.styleSlot(from, index);
                    if (old.len == 0 or shared_theme.isPlainClose(old)) continue;
                    // What the open becomes: a builtin flip's map can rewrite
                    // a part of a slot of two SGRs, such as its foreground.
                    const new = (try rewrite(alloc, old, map)) orelse old;
                    const text = try std.mem.concat(alloc, u8, &.{ "a ", old, "word", shared_theme.closingFor(old), " b" });
                    const want = try std.mem.concat(alloc, u8, &.{ "a ", new, "word", shared_theme.closingFor(new), " b" });
                    errdefer std.debug.print("truecolor={} theme {d} -> {d}: slot {d}\n", .{ truecolor, from_index, to_index, index });
                    const out = (try rewrite(alloc, text, map)) orelse text;
                    try std.testing.expectEqualStrings(want, out);
                }
            }
        }
    }
}

test "a loaded theme that kept a builtin name still retints on a flip" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    // No "name", so the parse keeps fx-dark's name.
    const nameless = try shared_theme.parse(alloc, "{ \"colors\": { \"hint\": \"#00ff00\" } }", .{ .truecolor = true });
    try std.testing.expectEqualStrings(shared_theme.fx_dark.name, nameless.name);
    var buf: [max_tokens]Token = undefined;
    const map = tokens(nameless, shared_theme.fx_light, &buf);
    try std.testing.expectEqualStrings(shared_theme.fx_light.hint_style, mapped(nameless.hint_style, map).?);
}

/// The most bytes one fuzzed text holds.
const max_rewrite_fuzz_bytes = 256;

test "a retint rewrites only SGRs of fuzzed text, and its closes after spans" {
    try std.testing.fuzz({}, fuzzRewrite, .{
        .corpus = &(@import("fuzz_seed").slices(.{
            "",
            "a \x1b[38;5;1mx\x1b[39m b",
            "\x1b[1;38;5;3mx\x1b[39m\x1b[22m y",
            "\x1b[1;38;5;5mT \x1b[38;5;1mc\x1b[39m\x1b[1;38;5;5m u\x1b[39m\x1b[22m",
            "\x1b[38;5;1ma\nb\x1b[39m",
            "\x1b[38;5;1m\x1b[1m\x1b[2m\x1b[3m\x1b[4m\x1b[5m\x1b[7m\x1b[8m\x1b[9m\x1b[31m\x1b[32m\x1b[33m\x1b[34m\x1b[35m\x1b[36m\x1b[37mx\x1b[39m\x1b[39m",
            "\x1b[0;1m\x1b[m\x1b[",
            "\x1b[38;5;1",
            "\x1b[38:5:1m\x1b[39m",
            "\x1b[38;5;1ma\x1b[38;0m\x1b[38;5;1m\x1b[4:0m\x1b[:1m\x1b[38;05;0mb\x1b[39m\x1b[39m",
            "\x1b]8;;\x1b\\",
        }) ++ @import("fuzz_corpus").theme_retint_rewrite.*),
    });
}

test "every saved input of the theme_retint_rewrite fuzz target starts with the length of the bytes it holds, within its buffer" {
    try @import("fuzz_seed").expectSavedSlicesWithin(@import("fuzz_corpus").theme_retint_rewrite, max_rewrite_fuzz_bytes);
}

/// The map the fuzz target rewrites with: it adds, drops, and keeps bold
/// and italic.
const fuzz_map = [_]Token{
    .{ .from = "\x1b[38;5;1m", .to = "\x1b[1;38;5;2m" },
    .{ .from = "\x1b[1;38;5;3m", .to = "\x1b[38;5;4m" },
    .{ .from = "\x1b[1;38;5;5m", .to = "\x1b[1;3;38;5;6m" },
};

/// A style the fuzz target draws spans with, as fx draws them: its open
/// and close in the theme before the switch and in the theme after it.
const FuzzStyle = struct { from: []const u8, to: []const u8, from_close: []const u8, to_close: []const u8 };

/// The map's slots, closed with `closingFor` of their opens, and styles
/// the map leaves alone: a color, a background, and the attributes fx opens
/// on its own and ends with their off codes.
const fuzz_styles = [_]FuzzStyle{
    .{ .from = fuzz_map[0].from, .to = fuzz_map[0].to, .from_close = "\x1b[39m", .to_close = "\x1b[39m\x1b[22m" },
    .{ .from = fuzz_map[1].from, .to = fuzz_map[1].to, .from_close = "\x1b[39m\x1b[22m", .to_close = "\x1b[39m" },
    .{ .from = fuzz_map[2].from, .to = fuzz_map[2].to, .from_close = "\x1b[39m\x1b[22m", .to_close = "\x1b[39m\x1b[22m\x1b[23m" },
    .{ .from = "\x1b[38;5;9m", .to = "\x1b[38;5;9m", .from_close = "\x1b[39m", .to_close = "\x1b[39m" },
    .{ .from = "\x1b[48;5;9m", .to = "\x1b[48;5;9m", .from_close = "\x1b[39m\x1b[49m", .to_close = "\x1b[39m\x1b[49m" },
    .{ .from = "\x1b[1m", .to = "\x1b[1m", .from_close = "\x1b[22m", .to_close = "\x1b[22m" },
    .{ .from = "\x1b[2m", .to = "\x1b[2m", .from_close = "\x1b[22m", .to_close = "\x1b[22m" },
    .{ .from = "\x1b[3m", .to = "\x1b[3m", .from_close = "\x1b[23m", .to_close = "\x1b[23m" },
    .{ .from = "\x1b[4m", .to = "\x1b[4m", .from_close = "\x1b[24m", .to_close = "\x1b[24m" },
    .{ .from = "\x1b[9m", .to = "\x1b[9m", .from_close = "\x1b[29m", .to_close = "\x1b[29m" },
};

/// Rewrites fuzzed text with `fuzz_map` and checks that the rewrite never
/// fails and that it changes only SGRs: the bytes outside them stay, in
/// order. Then it reads the same bytes as steps that draw nested spans as
/// fx does, in the theme before the switch and in the one after it, and
/// checks that the rewrite of the first is the second: every close is the
/// close of its span's new open.
fn fuzzRewrite(_: void, smith: *std.testing.Smith) !void {
    var input: [max_rewrite_fuzz_bytes]u8 = undefined;
    const bytes = input[0..smith.slice(&input)];
    const alloc = std.testing.allocator;
    if (try rewrite(alloc, bytes, &fuzz_map)) |out| {
        defer alloc.free(out);
        var in_text: std.ArrayList(u8) = .empty;
        defer in_text.deinit(alloc);
        try appendWithoutSgrs(alloc, &in_text, bytes);
        var out_text: std.ArrayList(u8) = .empty;
        defer out_text.deinit(alloc);
        try appendWithoutSgrs(alloc, &out_text, out);
        try std.testing.expectEqualStrings(in_text.items, out_text.items);
    }

    var before: std.ArrayList(u8) = .empty;
    defer before.deinit(alloc);
    var after: std.ArrayList(u8) = .empty;
    defer after.deinit(alloc);
    var open: [max_open_spans]usize = undefined;
    var depth: usize = 0;
    for (bytes) |byte| {
        switch (byte % 8) {
            0...3 => {
                const style = (byte / 8) % fuzz_styles.len;
                // The same style drawn on top of itself is a re-open.
                if (depth == open.len or (depth > 0 and open[depth - 1] == style)) continue;
                try before.appendSlice(alloc, fuzz_styles[style].from);
                try after.appendSlice(alloc, fuzz_styles[style].to);
                open[depth] = style;
                depth += 1;
            },
            4 => if (depth > 0) {
                depth -= 1;
                try before.appendSlice(alloc, fuzz_styles[open[depth]].from_close);
                try after.appendSlice(alloc, fuzz_styles[open[depth]].to_close);
            },
            5 => if (depth > 0) {
                try before.appendSlice(alloc, fuzz_styles[open[depth - 1]].from);
                try after.appendSlice(alloc, fuzz_styles[open[depth - 1]].to);
            },
            6 => {
                try before.append(alloc, 'a' + byte % 26);
                try after.append(alloc, 'a' + byte % 26);
            },
            else => {
                depth = 0;
                try before.append(alloc, '\n');
                try after.append(alloc, '\n');
            },
        }
    }
    while (depth > 0) {
        depth -= 1;
        try before.appendSlice(alloc, fuzz_styles[open[depth]].from_close);
        try after.appendSlice(alloc, fuzz_styles[open[depth]].to_close);
    }
    const retinted = try rewrite(alloc, before.items, &fuzz_map);
    defer if (retinted) |out| alloc.free(out);
    try std.testing.expectEqualStrings(after.items, retinted orelse before.items);
}

/// Appends `bytes` without the SGRs in them. Fuzz helper.
fn appendWithoutSgrs(alloc: Allocator, list: *std.ArrayList(u8), bytes: []const u8) !void {
    var index: usize = 0;
    while (index < bytes.len) {
        if (sgrLen(bytes[index..])) |len| {
            index += len;
            continue;
        }
        try list.append(alloc, bytes[index]);
        index += 1;
    }
}
