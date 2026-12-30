const std = @import("std");
const file_links = @import("../../file_links/file_links.zig");
const builtin = @import("builtin");
const display_width = @import("../../shared/display_width.zig");
const Allocator = std.mem.Allocator;
const ansi = @import("ansi.zig");
const tu = @import("text_util.zig");
const text_utils = @import("../../shared/text_utils.zig");
const unicode_classes = @import("../../shared/unicode_classes.zig");
const payload = @import("payload.zig");
const shared_theme = @import("../../shared/theme.zig");
const sort_utils = @import("../../shared/sort_utils.zig");
const build_options = @import("build_options");
const host_target = @import("../../hosts/target.zig");
const testing_allocator = @import("../../shared/testing_allocator.zig");

/// Renders heading content: emphasis is resolved normally, but bold tags are
/// suppressed because the heading style already owns bold.
/// `level_open` is the level's attributes, such as its bold and underline,
/// and `heading_open` is the heading's color, both already written.
pub fn writeInlineNoBold(
    alloc: Allocator,
    text: []const u8,
    out: *std.ArrayList(u8),
    level_open: []const u8,
    heading_open: []const u8,
    footnotes: ?*const payload.FootnoteSink,
    link_id: *u32,
    mode: Mode,
) !void {
    try renderInline(alloc, text, out, .{
        .suppress_bold = true,
        .context_open = level_open,
        .restore_after_close = heading_open,
        .mode = mode,
    }, footnotes, link_id);
}

pub fn writeInline(
    alloc: Allocator,
    text: []const u8,
    out: *std.ArrayList(u8),
    footnotes: ?*const payload.FootnoteSink,
    link_id: *u32,
    mode: Mode,
) !void {
    try renderInline(alloc, text, out, .{ .mode = mode }, footnotes, link_id);
}

/// Renders one table cell, where a `<br>` tag starts a new line of the cell
/// (`payload.table_cell_line_break`): a GFM row holds no newline, so models
/// write one, and GitHub draws it as a line break. A header cell is drawn in
/// the header's bold (`block_render.writeTableHeaderCell`), so it draws no
/// bold of its own.
pub fn writeTableCellInline(
    alloc: Allocator,
    text: []const u8,
    out: *std.ArrayList(u8),
    is_header: bool,
    footnotes: ?*const payload.FootnoteSink,
    link_id: *u32,
    mode: Mode,
) !void {
    try renderInline(alloc, text, out, .{
        .suppress_bold = is_header,
        .context_open = if (is_header) ansi.bold_open else "",
        .mode = mode,
        .table_cell = true,
    }, footnotes, link_id);
}

/// The headless wasm core has no screen, so it never builds a provisional preview, and its open-end code compiles out.
pub const builds_previews = !(host_target.is_wasm and build_options.wasm_surface == .core);

/// open_end shows an unfinished line as if the stream ended now, so no raw mark shows.
pub const Mode = enum {
    committed,
    open_end,

    pub fn isOpenEnd(self: Mode) bool {
        if (comptime !builds_previews) return false;
        return self == .open_end;
    }
};

/// Where an inline run renders. A terminal link cannot hold another link, so
/// a link label shows a nested link or URL as its text, and an image
/// description shows as plain text, as CommonMark's alt text does. A label
/// holds the run around its link, which draws again the styles that a close
/// in the label ends.
const Nesting = union(enum) { top, link_label: *const LinkAround, image_description };

/// The run around a link: its options and the styles it drew on its base.
const LinkAround = struct {
    options: InlineOptions,
    drawn: *DrawnStyles,
};

const InlineOptions = struct {
    file_targets: ?*const file_links.Targets = null,
    suppress_bold: bool = false,
    /// The attributes the line is drawn in, such as a heading level's bold
    /// and underline. A close of a code span, a link, or a footnote marker
    /// can end them too, so each one it ends is drawn again after it.
    context_open: []const u8 = "",
    /// Re-emitted after a code span, a link, or a footnote marker resets the foreground.
    restore_after_close: []const u8 = "",
    mode: Mode = .committed,
    nesting: Nesting = .top,
    table_cell: bool = false,
};

/// Inline rendering runs in three passes over one line:
///
/// 1. Tokenize. Escapes, entities, code spans, links, images, autolinks,
///    footnotes, and bare URLs become atomic tokens; runs of `*`, `_`, and
///    `~~` become delimiter tokens whose ability to open or close is decided
///    once from the bytes around them.
/// 2. Match delimiters with the CommonMark delimiter stack, so every span is
///    a real pair and unmatched runs fall out as literal text without any
///    lookahead or state dependent rescanning.
/// 3. Emit ANSI, tracking nesting depth so closing an inner span re-opens an
///    outer span of the same style.
fn renderInline(
    alloc: Allocator,
    text: []const u8,
    out: *std.ArrayList(u8),
    options: InlineOptions,
    footnotes: ?*const payload.FootnoteSink,
    link_id: *u32,
) !void {
    var tokens: std.ArrayList(Token) = .empty;
    defer tokens.deinit(alloc);
    const scan = try tokenize(alloc, text, &tokens, footnotes, options.mode, options.table_cell, null);

    var matches: std.ArrayList(Match) = .empty;
    defer matches.deinit(alloc);
    var end_closes: std.ArrayList(u32) = .empty;
    defer end_closes.deinit(alloc);
    try matchDelimiters(alloc, tokens.items, &matches, &end_closes, options.mode);

    const matched: Matched = .{ .matches = matches.items, .end_closes = end_closes.items, .end = scan.end };
    var drawing = options;
    if (footnotes) |context| drawing.file_targets = context.file_links;
    try emitTokens(alloc, text, tokens.items, matched, out, drawing, .{ 0, 0, 0 }, link_id);
}

const label_scratch_bytes = 4096;

/// Renders a complete link's label as its own inline run, so emphasis pairs
/// only inside it, as CommonMark's does. `outer_depth` is the styles open
/// around the link, which a style that closes inside the label keeps on. It
/// names its error set because it and `emitTokens` call each other.
fn renderLinkLabel(
    alloc: Allocator,
    label: []const u8,
    out: *std.ArrayList(u8),
    options: InlineOptions,
    outer_depth: [3]usize,
    link_id: *u32,
) anyerror!void {
    // A label is short, so its lists usually fit here and take no heap allocation.
    var scratch_buffer: [label_scratch_bytes]u8 = undefined;
    var scratch_state = std.heap.BufferFirstAllocator.init(&scratch_buffer, alloc);
    const scratch = scratch_state.allocator();
    var tokens: std.ArrayList(Token) = .empty;
    defer tokens.deinit(scratch);
    const scan = try tokenize(scratch, label, &tokens, null, .committed, false, null);
    var matches: std.ArrayList(Match) = .empty;
    defer matches.deinit(scratch);
    var end_closes: std.ArrayList(u32) = .empty;
    defer end_closes.deinit(scratch);
    try matchDelimiters(scratch, tokens.items, &matches, &end_closes, .committed);
    const matched: Matched = .{ .matches = matches.items, .end_closes = end_closes.items, .end = scan.end };
    try emitTokens(alloc, label, tokens.items, matched, out, options, outer_depth, link_id);
}

const Style = enum { bold, italic, strike };

const Delimiter = struct {
    marker: u8,
    start: usize,
    orig_len: usize,
    remaining: usize,
    can_open: bool,
    can_close: bool,
    /// Matches this run opens, newest first, so emission in list order puts
    /// the outermost span first.
    open_head: ?u32 = null,
    /// Matches this run closes, oldest first, so the innermost span closes
    /// first.
    close_head: ?u32 = null,
    close_tail: ?u32 = null,
};

const Token = union(enum) {
    /// Literal bytes copied from the source line, including the character
    /// produced by a backslash escape.
    text: []const u8,
    entity: DecodedEntity,
    code: []const u8,
    link: struct { link: InlineLink, visible_prefix: ?[]const u8 },
    footnote: usize,
    delimiter: Delimiter,
    /// A `<br>` in a table cell (`writeTableCellInline`).
    line_break,
};

const Match = struct {
    style: Style,
    next_open: ?u32 = null,
    next_close: ?u32 = null,
};

const Scan = struct {
    /// Index just past the last byte the tokens cover.
    end: usize,
    /// True when an open-end rule changed the tokens.
    rule_fired: bool,
    /// Committed mode: the first backtick run, bracket, angle bracket, or
    /// final backslash that later bytes can still turn into markup.
    first_unfinished: ?usize = null,
};

const Matched = struct {
    matches: []const Match,
    /// Open-end matches that close at the end of the text, innermost first.
    end_closes: []const u32,
    end: usize,
};

const StackEntry = struct { token: u32, seq: u32 };

/// Bytes `tokenize` has read, in test builds, so a test can check that a
/// caller reads a line a fixed number of times and not once per word.
var tokenized_bytes_for_test: usize = 0;

/// The bytes where links stay text: a malformed link, or an escaped `<` or
/// `[`, claims them up to its end.
const LinkGate = struct {
    /// Start of the claim that reaches `until`.
    start: usize = 0,
    until: usize = 0,

    fn admits(self: LinkGate, i: usize) bool {
        return i >= self.until;
    }

    fn extend(self: *LinkGate, i: usize, end: usize) void {
        if (end <= self.until) return;
        if (self.until <= i) self.start = i;
        self.until = end;
    }
};

/// Adds the current claim of `gate` to `turned_off`, or widens the last one when it is the same claim.
fn noteTurnedOff(alloc: Allocator, turned_off: ?*std.ArrayList(PairSpan), gate: LinkGate) !void {
    const spans = turned_off orelse return;
    if (spans.items.len > 0 and spans.items[spans.items.len - 1].start == gate.start) {
        spans.items[spans.items.len - 1].end = gate.until;
    } else {
        try spans.append(alloc, .{ .start = gate.start, .end = gate.until });
    }
}

/// True when a link, an image, an autolink, or a bare URL parses at `i`.
fn linkStartsAt(text: []const u8, i: usize, after_opening_delimiter: bool) bool {
    return switch (text[i]) {
        '[' => parseInlineLink(text, i) != null,
        '!' => parseInlineImage(text, i) != null,
        '<' => parseAngleAutolink(text, i) != null,
        else => parseBareUrl(text, i, after_opening_delimiter) != null,
    };
}

/// `turned_off`, when given, gets each claim of a `LinkGate` that keeps a link
/// as text, in order. A cut inside one would drop the claim's end, and the
/// link would show.
fn tokenize(
    alloc: Allocator,
    text: []const u8,
    tokens: *std.ArrayList(Token),
    footnotes: ?*const payload.FootnoteSink,
    mode: Mode,
    table_cell: bool,
    turned_off: ?*std.ArrayList(PairSpan),
) !Scan {
    if (builtin.is_test) tokenized_bytes_for_test += text.len;
    var i: usize = 0;
    var literal_start: usize = 0;
    var link_gate = LinkGate{};
    var limit = text.len;
    var rule_fired = false;
    var first_unfinished: ?usize = null;
    // Every bracket construct starting at `i` ends at the first `]` at or
    // after `i`, so that position is found once and shared: a `[` whose `]`
    // is not followed by `(` cannot be a link or image, and a footnote label
    // ends there too. Without this every `[` in a long run rescans to the
    // same `]`.
    const last_close_bracket = std.mem.findScalarLast(u8, text, ']');
    var next_close_bracket: ?usize = null;
    // End of the most recent delimiter run that can open emphasis. A bare URL
    // may follow such a run directly, and the tokenizer owns that decision
    // rather than a second flanking rule inside the URL parser.
    var opening_delimiter_end: usize = 0;

    while (i < limit) {
        const c = text[i];
        const after_opening_delimiter = i > 0 and opening_delimiter_end == i;
        if (last_close_bracket != null and i <= last_close_bracket.? and (next_close_bracket == null or next_close_bracket.? < i)) {
            next_close_bracket = std.mem.findScalarPos(u8, text, i, ']');
        }
        const bracket_link_possible = next_close_bracket != null and next_close_bracket.? >= i and
            next_close_bracket.? + 1 < text.len and text[next_close_bracket.? + 1] == '(';

        if (c == '`') {
            if (codeSpanAt(text, i)) |span| {
                try flushLiteral(alloc, text, tokens, literal_start, i);
                try tokens.append(alloc, .{ .code = text[span.content_start..span.content_end] });
                i = span.end;
                literal_start = i;
                continue;
            }
            const run = backtickRunLength(text, i);
            if (mode.isOpenEnd()) {
                // An unpartnered run opens a code span that runs to the end
                // of the text. In a table cell, a shorter run that ends the
                // text may still grow into its closer, and once it closes
                // `codeSpanAt` strips one leading and one trailing space when
                // the content is not all spaces. Hide both while open so a
                // cell never gets narrower and brings back a layout the table
                // had left (`expectOpenCellNeverNarrows`).
                var content_start = i + run;
                var content_end = limit;
                if (table_cell) {
                    while (content_end > content_start and text[content_end - 1] == '`') content_end -= 1;
                    if (limit - content_end >= run) content_end = limit;
                    const tentative = text[content_start..content_end];
                    if (tentative.len >= 1 and tentative[0] == ' ' and
                        std.mem.trim(u8, tentative, " ").len > 0)
                    {
                        content_start += 1;
                        if (tentative.len >= 2 and tentative[tentative.len - 1] == ' ') {
                            content_end -= 1;
                        }
                    }
                }
                try flushLiteral(alloc, text, tokens, literal_start, i);
                try tokens.append(alloc, .{ .code = text[content_start..content_end] });
                literal_start = limit;
                i = limit;
                rule_fired = true;
                continue;
            }
            // A backtick run without a partner is literal text, until a partner arrives.
            if (first_unfinished == null) first_unfinished = i;
            i += run;
            continue;
        }

        if (c == '&') {
            if (decodeEntity(text, i)) |entity| {
                try flushLiteral(alloc, text, tokens, literal_start, i);
                try tokens.append(alloc, .{ .entity = entity });
                i = entity.end;
                literal_start = i;
                continue;
            }
            // In a table cell, the last bytes may still become one
            // character, so they show nothing yet (`expectOpenCellNeverNarrows`).
            if (mode.isOpenEnd() and table_cell and entityStillOpen(text[0..limit], i)) {
                try flushLiteral(alloc, text, tokens, literal_start, i);
                literal_start = limit;
                i = limit;
                rule_fired = true;
                continue;
            }
        }

        if (c == '\\' and i + 1 == text.len and first_unfinished == null) first_unfinished = i;
        if (c == '\\' and i + 1 == limit and mode.isOpenEnd()) {
            // A lone backslash at the end would escape the next byte, so it shows nothing yet.
            try flushLiteral(alloc, text, tokens, literal_start, i);
            literal_start = limit;
            i = limit;
            rule_fired = true;
            continue;
        }
        if (c == '!' and i + 1 == text.len and mode.isOpenEnd() and table_cell) {
            // In a table cell, a `[` after a final `!` would open an image,
            // so it shows nothing yet (`expectOpenCellNeverNarrows`).
            try flushLiteral(alloc, text, tokens, literal_start, i);
            literal_start = limit;
            i = limit;
            rule_fired = true;
            continue;
        }

        if (c == '\\' and i + 1 < text.len and tu.isEscapedPunctuationAt(text, i + 1)) {
            // An escaped `[` is no link, but a `](` after it still turns off
            // the links up to the next `)`, so it waits for its `]` and the byte after it.
            if (first_unfinished == null and !mode.isOpenEnd() and text[i + 1] == '[' and escapedBracketStillOpen(text, i + 1, next_close_bracket)) {
                first_unfinished = i;
            }
            try flushLiteral(alloc, text, tokens, literal_start, i);
            if (text[i + 1] == '<') {
                link_gate.extend(i, angleAutolinkCandidateEnd(text, i + 1));
            }
            if (bracket_link_possible and text[i + 1] == '!' and i + 2 < text.len and text[i + 2] == '[') {
                if (malformedInlineLinkCandidateEnd(text, i + 2)) |candidate_end| {
                    try tokens.append(alloc, .{ .text = text[i + 1 .. candidate_end] });
                    link_gate.extend(i, candidate_end);
                    // The scan skips these bytes, so a link in them is not
                    // seen; the whole claim counts as one that keeps links as text.
                    try noteTurnedOff(alloc, turned_off, link_gate);
                    i = candidate_end;
                    literal_start = i;
                    continue;
                }
            }
            if (bracket_link_possible and text[i + 1] == '[') {
                if (malformedInlineLinkCandidateEnd(text, i + 1)) |candidate_end| {
                    link_gate.extend(i, candidate_end);
                }
            }
            try tokens.append(alloc, .{ .text = text[i + 1 .. i + 2] });
            i += 2;
            literal_start = i;
            continue;
        }

        if (bracket_link_possible and link_gate.admits(i) and c == '!' and i + 1 < text.len and text[i + 1] == '[') {
            if (parseInlineImage(text, i)) |image| {
                try flushLiteral(alloc, text, tokens, literal_start, i);
                try tokens.append(alloc, .{ .link = .{ .link = image, .visible_prefix = "▧ " } });
                i = image.end;
                literal_start = i;
                continue;
            }
            if (malformedInlineLinkCandidateEnd(text, i + 1)) |candidate_end| {
                link_gate.extend(i, candidate_end);
            }
        }

        if (c == '[' and next_close_bracket != null) {
            if (footnotes) |sink| {
                if (parseFootnoteReference(text, i, next_close_bracket.?)) |reference| {
                    try flushLiteral(alloc, text, tokens, literal_start, i);
                    const number = try sink.register(sink.ctx, alloc, reference.label);
                    try tokens.append(alloc, .{ .footnote = number });
                    i = reference.end;
                    literal_start = i;
                    continue;
                }
            }
        }

        if (bracket_link_possible and link_gate.admits(i) and c == '[') {
            if (parseInlineLink(text, i)) |link| {
                try flushLiteral(alloc, text, tokens, literal_start, i);
                try tokens.append(alloc, .{ .link = .{ .link = link, .visible_prefix = null } });
                i = link.end;
                literal_start = i;
                continue;
            }
            if (malformedInlineLinkCandidateEnd(text, i)) |candidate_end| {
                link_gate.extend(i, candidate_end);
            }
        }

        if (first_unfinished == null and !mode.isOpenEnd() and bracketStillOpen(text, i, next_close_bracket)) first_unfinished = i;
        if (mode.isOpenEnd()) {
            if (openEndLinkOpener(text, i, next_close_bracket, table_cell)) |opener| {
                try flushLiteral(alloc, text, tokens, literal_start, i);
                i = opener.end;
                literal_start = i;
                if (opener.limit) |close| limit = close;
                rule_fired = true;
                continue;
            }
        }

        if (table_cell and c == '<') {
            switch (lineBreakTagAt(text[0..limit], i)) {
                .none => {},
                .complete => |end| {
                    try flushLiteral(alloc, text, tokens, literal_start, i);
                    try tokens.append(alloc, .line_break);
                    i = end;
                    literal_start = i;
                    continue;
                },
                // The cell's last bytes may still become a `<br>`, so they show nothing yet.
                .partial => if (mode.isOpenEnd()) {
                    try flushLiteral(alloc, text, tokens, literal_start, i);
                    literal_start = limit;
                    i = limit;
                    rule_fired = true;
                    continue;
                },
            }
        }

        if (link_gate.admits(i) and c == '<') {
            if (parseAngleAutolink(text, i)) |link| {
                try flushLiteral(alloc, text, tokens, literal_start, i);
                try tokens.append(alloc, .{ .link = .{ .link = link, .visible_prefix = null } });
                i = link.end;
                literal_start = i;
                continue;
            }
            // In a table cell, an unfinished angle autolink that already has
            // its `:` or `@` would drop `<` when `>` arrives, narrowing the
            // cell (`expectOpenCellNeverNarrows`). Skip `<` now, just as
            // `openEndLinkOpener` skips `[`.
            if (mode.isOpenEnd() and table_cell and limit == text.len and angleAutolinkHasDelimiter(text[0..limit], i)) {
                try flushLiteral(alloc, text, tokens, literal_start, i);
                i += 1;
                literal_start = i;
                rule_fired = true;
                continue;
            }
            if (first_unfinished == null and angleBracketStillOpen(text, i)) first_unfinished = i;
            link_gate.extend(i, angleAutolinkCandidateEnd(text, i));
        }

        if (turned_off != null and !link_gate.admits(i) and linkStartsAt(text, i, after_opening_delimiter)) {
            try noteTurnedOff(alloc, turned_off, link_gate);
        }

        if (link_gate.admits(i)) {
            if (parseBareUrl(text, i, after_opening_delimiter)) |link| {
                try flushLiteral(alloc, text, tokens, literal_start, i);
                try tokens.append(alloc, .{ .link = .{ .link = link, .visible_prefix = null } });
                i = link.end;
                literal_start = i;
                continue;
            }
        }

        if (c == '*' or c == '_' or c == '~') {
            const run_end = markerRunEnd(text, i);
            if (delimiterAt(text, i, run_end)) |delimiter| {
                try flushLiteral(alloc, text, tokens, literal_start, i);
                try tokens.append(alloc, .{ .delimiter = delimiter });
                literal_start = run_end;
                if (delimiter.can_open) opening_delimiter_end = run_end;
            } else if (mode.isOpenEnd() and run_end == limit) {
                // A final run that cannot be classified yet shows nothing.
                try flushLiteral(alloc, text, tokens, literal_start, i);
                literal_start = run_end;
                rule_fired = true;
            }
            i = run_end;
            continue;
        }

        i += 1;
    }
    try flushLiteral(alloc, text, tokens, literal_start, limit);
    return .{ .end = limit, .rule_fired = rule_fired, .first_unfinished = first_unfinished };
}

const LineBreakTag = union(enum) {
    none,
    /// The text ends inside what can still become the tag.
    partial,
    /// The tag ends before this index.
    complete: usize,
};

/// Reads a `<br>` tag at `start` as GFM reads an open tag with no attributes
/// (spec 6.10): any letter case, then optional spaces and an optional `/`,
/// so `<br>`, `<br/>`, `<br />`, and `<BR>`.
fn lineBreakTagAt(text: []const u8, start: usize) LineBreakTag {
    var i = start;
    for ("<br") |want| {
        if (i == text.len) return .partial;
        if (std.ascii.toLower(text[i]) != want) return .none;
        i += 1;
    }
    while (i < text.len and (text[i] == ' ' or text[i] == '\t')) i += 1;
    if (i < text.len and text[i] == '/') i += 1;
    if (i == text.len) return .partial;
    return if (text[i] == '>') .{ .complete = i + 1 } else .none;
}

/// How much of an open line, the line a stream has not finished, already
/// shows in its final form: the whole words before the first mark that has no
/// partner yet. An unpaired backtick run, `**`, `_`, `~~`, `[`, or `<` may
/// still pair with later bytes, so it and everything after it wait. The last
/// word waits too, since later bytes can still join it, and so does a wide
/// character at the very end, which a skin tone or a combining mark can still
/// join. `text` is the line as it renders, its terminal-safe copy:
/// a control byte that the copy escapes can change which marks pair.
pub fn decidedOpenLength(alloc: Allocator, text: []const u8) !usize {
    var tokens: std.ArrayList(Token) = .empty;
    defer tokens.deinit(alloc);
    var matches: std.ArrayList(Match) = .empty;
    defer matches.deinit(alloc);
    var end_closes: std.ArrayList(u32) = .empty;
    defer end_closes.deinit(alloc);
    // The committed render turns every footnote reference into one marker, so
    // the label shows as one unit here too, whatever marks it holds.
    var no_note: u8 = 0;
    const any_note = anyNoteSink(&no_note);
    var turned_off: std.ArrayList(PairSpan) = .empty;
    defer turned_off.deinit(alloc);
    const scan = try tokenize(alloc, text, &tokens, &any_note, .committed, false, &turned_off);
    try matchDelimiters(alloc, tokens.items, &matches, &end_closes, .committed);
    var cut = scan.first_unfinished orelse text.len;
    if (firstUnpairedOpener(tokens.items)) |start| cut = @min(cut, start);
    const pairs = try pairSpans(alloc, tokens.items, matches.items);
    defer alloc.free(pairs);
    const spans = try mergeSpans(alloc, pairs, turned_off.items);
    defer alloc.free(spans);
    return wholeWordsEnd(text, cut, tokens.items, spans);
}

/// `a` and `b` in one slice, in order of start, when each is. The caller owns the returned slice.
fn mergeSpans(alloc: Allocator, a: []const PairSpan, b: []const PairSpan) ![]PairSpan {
    const merged = try alloc.alloc(PairSpan, a.len + b.len);
    var ia: usize = 0;
    var ib: usize = 0;
    for (merged) |*slot| {
        const take_a = ib == b.len or (ia < a.len and a[ia].start <= b[ib].start);
        if (take_a) {
            slot.* = a[ia];
            ia += 1;
        } else {
            slot.* = b[ib];
            ib += 1;
        }
    }
    return merged;
}

/// A footnote sink that takes every reference and numbers none.
fn anyNoteSink(ctx: *u8) payload.FootnoteSink {
    return .{ .ctx = ctx, .register = registerAnyNote };
}

fn registerAnyNote(_: *anyopaque, _: Allocator, _: []const u8) anyerror!usize {
    return 0;
}

/// Start of the first emphasis run that can open and still holds marks after
/// matching, so later bytes may still close it.
fn firstUnpairedOpener(tokens: []const Token) ?usize {
    for (tokens) |token| switch (token) {
        .delimiter => |delimiter| if (delimiter.can_open and delimiter.remaining > 0) return delimiter.start,
        else => {},
    };
    return null;
}

/// The bytes from the opening run of an emphasis pair to the end of its closing run.
const PairSpan = struct { start: usize, end: usize };

/// Every matched emphasis pair, in the order of its opening run. The caller
/// owns the returned slice.
fn pairSpans(alloc: Allocator, tokens: []const Token, matches: []const Match) ![]PairSpan {
    const close_end = try alloc.alloc(usize, matches.len);
    defer alloc.free(close_end);
    for (tokens) |token| switch (token) {
        .delimiter => |delimiter| {
            var next = delimiter.close_head;
            while (next) |index| : (next = matches[index].next_close) close_end[index] = delimiter.start + delimiter.orig_len;
        },
        else => {},
    };
    const spans = try alloc.alloc(PairSpan, matches.len);
    var count: usize = 0;
    for (tokens) |token| switch (token) {
        .delimiter => |delimiter| {
            var next = delimiter.open_head;
            while (next) |index| : (next = matches[index].next_open) {
                spans[count] = .{ .start = delimiter.start, .end = close_end[index] };
                count += 1;
            }
        },
        else => {},
    };
    std.debug.assert(count == matches.len);
    return spans;
}

/// End of the whole words in `text[0..cut]`, with no trailing blanks. A cut
/// before the end of a line keeps every token before it as it is: later bytes
/// only add closers after the cut, so only a pair that spans the cut changes,
/// and its opener would show as text. So a word end inside a pair's `spans`
/// is no end, nor is one inside a link or a code span, which shows as one. A
/// last word with nothing after it is not whole, since later bytes can join
/// it, nor is a word end that the next code point joins, such as a ZWJ, a
/// skin tone, or a combining mark.
fn wholeWordsEnd(text: []const u8, cut: usize, tokens: []const Token, spans: []const PairSpan) usize {
    var atomic = AtomicTokens{ .text = text, .tokens = tokens };
    var next_span: usize = 0;
    var spanned_until: usize = 0;
    var shown: usize = 0;
    var pos: usize = 0;
    while (pos < cut) {
        const end = display_width.nextWordPieceEnd(text, pos);
        if (end <= pos or end > cut) break;
        pos = end;
        const blank_after = text[end - 1] == ' ' or text[end - 1] == '\t';
        if (end == text.len and !blank_after) break;
        if (!blank_after and display_width.joinsPrevious(text, end)) continue;
        while (next_span < spans.len and spans[next_span].start < end) : (next_span += 1) {
            spanned_until = @max(spanned_until, spans[next_span].end);
        }
        if (spanned_until > end) continue;
        if (!atomic.inside(end)) shown = end;
    }
    while (shown > 0 and (text[shown - 1] == ' ' or text[shown - 1] == '\t')) shown -= 1;
    return shown;
}

/// Finds the tokens that show as one unit: a link, a code span, an entity, a
/// footnote, or an escape. The tokens cover the text in order, so those are
/// the bytes no text or delimiter token holds. Positions are asked in rising
/// order, so one walk over the tokens answers them all.
const AtomicTokens = struct {
    text: []const u8,
    tokens: []const Token,
    index: usize = 0,
    covered_end: usize = 0,

    fn inside(self: *AtomicTokens, pos: usize) bool {
        while (self.index < self.tokens.len) : (self.index += 1) {
            const own = self.coveredRange(self.tokens[self.index]) orelse continue;
            if (own[1] > pos) return pos > self.covered_end and pos < own[0];
            self.covered_end = own[1];
        }
        return pos > self.covered_end and pos < self.text.len;
    }

    fn coveredRange(self: *const AtomicTokens, token: Token) ?[2]usize {
        return switch (token) {
            .text => |literal| blk: {
                const start = @intFromPtr(literal.ptr) - @intFromPtr(self.text.ptr);
                break :blk .{ start, start + literal.len };
            },
            .delimiter => |delimiter| .{ delimiter.start, delimiter.start + delimiter.orig_len },
            else => null,
        };
    }
};

/// True when the `[` or `![` at `i` can still become a link, an image, or a
/// footnote reference: its `]` has not come, its `(` may come next, or its
/// destination is still open. `close` is the first `]` at or after `i`.
fn bracketStillOpen(text: []const u8, i: usize, close: ?usize) bool {
    const bracket = if (text[i] == '!') i + 1 else i;
    if (bracket >= text.len or text[bracket] != '[') return false;
    const close_at = close orelse return true;
    if (close_at < bracket or close_at + 1 == text.len) return true;
    return text[close_at + 1] == '(' and destinationStillOpen(text, close_at + 1);
}

/// True when later bytes can still decide whether a `(` follows the `]` of the
/// escaped `[` at `bracket`. `close` is the first `]` at or after it.
fn escapedBracketStillOpen(text: []const u8, bracket: usize, close: ?usize) bool {
    const close_at = close orelse return true;
    return close_at < bracket or close_at + 1 == text.len;
}

/// True when the `<` at `i` can still become an autolink: no `>` and no blank after it yet.
fn angleBracketStillOpen(text: []const u8, i: usize) bool {
    return std.mem.findAnyPos(u8, text, i + 1, "> \t") == null;
}

fn flushLiteral(alloc: Allocator, text: []const u8, tokens: *std.ArrayList(Token), start: usize, end: usize) !void {
    if (end > start) try tokens.append(alloc, .{ .text = text[start..end] });
}

const OpenEndOpener = struct {
    /// Index just past the `[` (or `![`) that is dropped.
    end: usize,
    /// Set when the destination is unfinished: the text stops at its `]`.
    limit: ?usize = null,
};

/// Open-end mode: a `[` or `![` whose link is still unfinished shows only its
/// text. `close` is the first `]` at or after `i`.
fn openEndLinkOpener(text: []const u8, i: usize, close: ?usize, table_cell: bool) ?OpenEndOpener {
    const bracket = if (text[i] == '!') i + 1 else i;
    if (bracket >= text.len or text[bracket] != '[') return null;
    const end = bracket + 1;
    if (close == null or close.? < bracket) return .{ .end = end };
    const close_at = close.?;
    // In a table cell, a `(` may still follow the `]` that ends the text
    // (`expectOpenCellNeverNarrows`).
    if (close_at + 1 == text.len) return if (table_cell) .{ .end = end, .limit = close_at } else null;
    if (text[close_at + 1] != '(') return null;
    if (!destinationStillOpen(text, close_at + 1)) return null;
    return .{ .end = end, .limit = close_at };
}

/// True when later bytes can still make the destination after the `(` at
/// `open_paren` parse: `parseLinkDestination` neither found its `)` nor failed
/// before the text ran out. A `)` inside a quoted title or a `<...>`
/// destination does not end it. Once the parse fails, the link stays text,
/// and the committed rules decide.
fn destinationStillOpen(text: []const u8, open_paren: usize) bool {
    var k = skipInlineSpaces(text, open_paren + 1);
    if (k >= text.len) return true;
    if (text[k] == '<') {
        const close = std.mem.findScalarPos(u8, text, k + 1, '>') orelse
            return std.mem.findScalarPos(u8, text, k + 1, '<') == null;
        if (std.mem.findScalar(u8, text[k + 1 .. close], '<') != null) return false;
        k = close + 1;
    } else {
        const url_start = k;
        var depth: usize = 0;
        while (k < text.len) : (k += 1) {
            const byte = text[k];
            if (byte == '\\') {
                if (k + 1 == text.len) return true;
                k += 1;
                continue;
            }
            if (byte <= ' ' or byte == 0x7f) break;
            if (byte == '(') {
                depth += 1;
            } else if (byte == ')') {
                if (depth == 0) break;
                depth -= 1;
            }
        }
        if (k == text.len) return true;
        if (depth != 0 or k == url_start) return false;
    }
    const after_url = k;
    k = skipInlineSpaces(text, k);
    if (k >= text.len) return true;
    if (k > after_url and text[k] != ')') {
        k = titleEndOrOpen(text, k) orelse return false;
        if (k == text.len) return true;
        k = skipInlineSpaces(text, k);
        if (k >= text.len) return true;
    }
    return false;
}

/// Like `linkTitleEnd`, but returns `text.len` when the title is still open
/// at the end of the text, and null when no title starts at `start`.
fn titleEndOrOpen(text: []const u8, start: usize) ?usize {
    switch (text[start]) {
        '"', '\'', '(' => {},
        else => return null,
    }
    return linkTitleEnd(text, start) orelse text.len;
}

/// End of the run of `text[i]` bytes starting at `i`.
fn markerRunEnd(text: []const u8, i: usize) usize {
    const marker = text[i];
    var end = i;
    while (end < text.len and text[end] == marker) : (end += 1) {}
    return end;
}

/// Classifies the marker run `text[start..end]` with the CommonMark flanking
/// rules. Returns null for a run that can neither open nor close, or for a
/// tilde run that is not exactly two long, so it stays literal text.
fn delimiterAt(text: []const u8, start: usize, end: usize) ?Delimiter {
    const marker = text[start];
    const len = end - start;
    if (marker == '~' and len != 2) return null;

    const before = codepointBefore(text, start);
    const after = codepointAt(text, end);
    const before_space = isFlankingWhitespace(before);
    const after_space = isFlankingWhitespace(after);
    const before_punct = isFlankingPunctuation(before);
    const after_punct = isFlankingPunctuation(after);

    const left_flanking = !after_space and (!after_punct or before_space or before_punct);
    const right_flanking = !before_space and (!before_punct or after_space or after_punct);

    var can_open = left_flanking;
    var can_close = right_flanking;
    if (marker == '_') {
        // Intraword underscores never delimit, so snake_case stays literal.
        can_open = left_flanking and (!right_flanking or before_punct);
        can_close = right_flanking and (!left_flanking or after_punct);
    }
    if (!can_open and !can_close) return null;
    return .{
        .marker = marker,
        .start = start,
        .orig_len = len,
        .remaining = len,
        .can_open = can_open,
        .can_close = can_close,
    };
}

/// Code point ending just before `index`, or a space at the line start.
fn codepointBefore(text: []const u8, index: usize) u21 {
    if (index == 0) return ' ';
    var start = index - 1;
    var steps: usize = 0;
    while (start > 0 and steps < 3 and text[start] & 0xC0 == 0x80) : (steps += 1) start -= 1;
    return display_width.decodeUtf8Sequence(text[start..index]) catch text[index - 1];
}

/// Code point starting at `index`, or a space at the line end.
fn codepointAt(text: []const u8, index: usize) u21 {
    if (index >= text.len) return ' ';
    const len = std.unicode.utf8ByteSequenceLength(text[index]) catch return text[index];
    if (index + len > text.len) return text[index];
    return display_width.decodeUtf8Sequence(text[index .. index + len]) catch text[index];
}

fn isFlankingWhitespace(cp: u21) bool {
    return unicode_classes.isWhitespace(cp);
}

fn isFlankingPunctuation(cp: u21) bool {
    return unicode_classes.isPunctuationOrSymbol(cp);
}

/// CommonMark "process emphasis" over an explicit stack of open delimiters.
/// A closer searches the stack from the top for a compatible opener; the pair
/// is recorded and every entry above the opener is popped, since a run
/// between a matched pair can no longer open anything. Each entry is pushed
/// and popped at most once, and `openers_bottom` records, per closer kind,
/// how deep a failed search reached so the same entries are never rescanned
/// for that kind, which keeps the pass linear.
fn matchDelimiters(
    alloc: Allocator,
    tokens: []Token,
    matches: *std.ArrayList(Match),
    end_closes: *std.ArrayList(u32),
    mode: Mode,
) !void {
    var stack: std.ArrayList(StackEntry) = .empty;
    defer stack.deinit(alloc);
    // Open-end mode only: openers a closer pops while they still hold marks.
    var unspent: std.ArrayList(u32) = .empty;
    defer unspent.deinit(alloc);
    var next_seq: u32 = 1;
    // Sequence number of the top entry when a search for this closer kind
    // last failed; entries at or below it stay unusable for that kind.
    var openers_bottom: [3][2][3]u32 = @splat(@splat(@splat(0)));

    for (tokens, 0..) |*token, token_index| {
        const closer = switch (token.*) {
            .delimiter => |*d| d,
            else => continue,
        };

        if (closer.can_close) {
            const bottom = &openers_bottom[markerSlot(closer.marker)][@intFromBool(closer.can_open)][closer.orig_len % 3];
            // Each part of the closer runs its own search: once a match pops
            // the stack, the remainder searches again from the new top, and a
            // failed remainder is cached like any other failed search.
            var matched_in_search = false;
            var depth = stack.items.len;
            while (closer.remaining > 0 and depth > 0) {
                depth -= 1;
                const entry = stack.items[depth];
                if (entry.seq <= bottom.*) break;
                const opener = &tokens[entry.token].delimiter;
                if (opener.marker != closer.marker) continue;
                if (opener.marker != '~' and violatesRuleOfThree(opener.*, closer.*)) continue;

                const use_len = spanLength(opener.marker, opener.remaining, closer.remaining);
                const style = styleFor(opener.marker, use_len);
                const match_index: u32 = @intCast(matches.items.len);
                try matches.append(alloc, .{ .style = style, .next_open = opener.open_head });
                opener.open_head = match_index;
                if (closer.close_tail) |tail| {
                    matches.items[tail].next_close = match_index;
                } else {
                    closer.close_head = match_index;
                }
                closer.close_tail = match_index;
                opener.remaining -= use_len;
                closer.remaining -= use_len;

                // Everything above the opener sat between the pair.
                const keep = if (opener.remaining == 0) depth else depth + 1;
                if (mode.isOpenEnd()) try keepUnspent(alloc, tokens, stack.items[keep..], &unspent);
                stack.shrinkRetainingCapacity(keep);
                depth = stack.items.len;
                matched_in_search = closer.remaining == 0;
            }
            if (!matched_in_search and stack.items.len > 0) bottom.* = stack.items[stack.items.len - 1].seq;
        }

        if (closer.can_open and closer.remaining > 0) {
            try stack.append(alloc, .{ .token = @intCast(token_index), .seq = next_seq });
            next_seq += 1;
        }
    }
    if (mode.isOpenEnd()) {
        try closeLeftOpeners(alloc, tokens, stack.items, unspent.items, matches, end_closes);
    }
}

/// Open-end mode: records the popped openers that still hold marks, so they close at the end too.
fn keepUnspent(alloc: Allocator, tokens: []const Token, popped: []const StackEntry, unspent: *std.ArrayList(u32)) !void {
    for (popped) |entry| {
        if (tokens[entry.token].delimiter.remaining > 0) try unspent.append(alloc, entry.token);
    }
}

/// Open-end mode: every opener left open at the end of the text closes there,
/// innermost first, and the marks it still holds become part of that span.
fn closeLeftOpeners(
    alloc: Allocator,
    tokens: []Token,
    stack: []const StackEntry,
    unspent: []const u32,
    matches: *std.ArrayList(Match),
    end_closes: *std.ArrayList(u32),
) !void {
    var left: std.ArrayList(u32) = .empty;
    defer left.deinit(alloc);
    try left.appendSlice(alloc, unspent);
    for (stack) |entry| try left.append(alloc, entry.token);
    sort_utils.sort(u32, left.items, {}, laterTokenFirst);
    for (left.items) |token_index| {
        const opener = &tokens[token_index].delimiter;
        while (opener.remaining > 0) {
            const use_len = spanLength(opener.marker, opener.remaining, opener.remaining);
            const match_index: u32 = @intCast(matches.items.len);
            try matches.append(alloc, .{ .style = styleFor(opener.marker, use_len), .next_open = opener.open_head });
            opener.open_head = match_index;
            try end_closes.append(alloc, match_index);
            opener.remaining -= use_len;
        }
    }
}

fn laterTokenFirst(_: void, a: u32, b: u32) bool {
    return a > b;
}

/// Marks one span takes from its opener: two when both sides still have two.
fn spanLength(marker: u8, opener_remaining: usize, closer_remaining: usize) usize {
    return if (marker == '~' or (opener_remaining >= 2 and closer_remaining >= 2)) 2 else 1;
}

fn styleFor(marker: u8, use_len: usize) Style {
    return switch (marker) {
        '~' => .strike,
        else => if (use_len == 2) .bold else .italic,
    };
}

fn markerSlot(marker: u8) usize {
    return switch (marker) {
        '*' => 0,
        '_' => 1,
        else => 2,
    };
}

/// A run that can both open and close only pairs with another run when their
/// combined length is not a multiple of three, unless both lengths are.
fn violatesRuleOfThree(opener: Delimiter, closer: Delimiter) bool {
    if (!opener.can_close and !closer.can_open) return false;
    const sum = opener.orig_len + closer.orig_len;
    if (sum % 3 != 0) return false;
    return opener.orig_len % 3 != 0 or closer.orig_len % 3 != 0;
}

fn emitTokens(
    alloc: Allocator,
    text: []const u8,
    tokens: []const Token,
    matched: Matched,
    out: *std.ArrayList(u8),
    options: InlineOptions,
    depth_start: [3]usize,
    link_id: *u32,
) !void {
    var depth = depth_start;
    const base = options.restore_after_close;
    const in_order = drawsInOrder(options);
    var drawn: DrawnStyles = .{};
    for (tokens) |token| switch (token) {
        .text => |slice| try out.appendSlice(alloc, slice),
        .entity => |entity| try out.appendSlice(alloc, entity.utf8[0..entity.len]),
        .code => |content| switch (options.nesting) {
            .top => {
                try emitCodeSpan(alloc, out, content, link_id);
                try restoreAfterSpan(alloc, out, code_close_ends, &drawn, depth, options);
            },
            .link_label => |around| {
                const code = ansi.inlineCodeMark();
                try out.appendSlice(alloc, code.open);
                try out.appendSlice(alloc, content);
                try out.appendSlice(alloc, code.close);
                try restoreInLinkLabel(alloc, out, &drawn, depth_start, base, around);
            },
            .image_description => try out.appendSlice(alloc, content),
        },
        .link => |item| switch (options.nesting) {
            .top => {
                try emitInlineLink(alloc, out, item.link, .{ .options = options, .drawn = &drawn }, item.visible_prefix, depth, link_id);
                try restoreAfterSpan(alloc, out, link_close_ends, &drawn, depth, options);
            },
            .link_label, .image_description => try appendLinkText(alloc, out, item.link),
        },
        .footnote => |number| {
            try writeFootnoteMarker(alloc, out, number);
            try restoreAfterSpan(alloc, out, footnote_close_ends, &drawn, depth, options);
        },
        .line_break => if (in_order) {
            try drawn.breakLine(alloc, out);
        } else {
            try emitLineBreak(alloc, out, depth, options);
        },
        .delimiter => |delimiter| {
            var close = delimiter.close_head;
            while (close) |index| : (close = matched.matches[index].next_close) {
                if (in_order) {
                    depth[@backingInt(matched.matches[index].style)] -= 1;
                } else {
                    try emitStyle(alloc, out, matched.matches[index].style, false, &depth, options);
                }
            }
            if (in_order) try drawn.draw(alloc, out, wantedStyles(depth, depth_start, options), depth_start, options);
            if (!hidesFinalRun(delimiter, matched.end, options.mode)) {
                try out.appendSlice(alloc, text[delimiter.start .. delimiter.start + delimiter.remaining]);
            }
            var open = delimiter.open_head;
            while (open) |index| : (open = matched.matches[index].next_open) {
                if (in_order) {
                    depth[@backingInt(matched.matches[index].style)] += 1;
                } else {
                    try emitStyle(alloc, out, matched.matches[index].style, true, &depth, options);
                }
            }
            if (in_order) try drawn.draw(alloc, out, wantedStyles(depth, depth_start, options), depth_start, options);
        },
    };
    if (in_order) {
        try drawn.closeAll(alloc, out);
    } else {
        for (matched.end_closes) |index| {
            try emitStyle(alloc, out, matched.matches[index].style, false, &depth, options);
        }
    }
}

/// A run drawn over a base, the link style in a label or the heading color
/// in a heading, or over a context, a heading level's attributes or a header
/// cell's bold, draws its styles through `DrawnStyles`. Its escapes are then
/// the same in every theme, and each redraw of the base or the context
/// first closes the styles drawn on top of it, the last one first, so a live
/// switch closes each in its own span (`block_render.zig` "a live switch
/// retints a heading or a link drawn with inline styles as a render in the
/// new theme draws it", "a table header cell stays bold around links and
/// emphasis"). Other runs keep their own escapes.
fn drawsInOrder(options: InlineOptions) bool {
    return options.restore_after_close.len != 0 or options.context_open.len != 0;
}

const all_styles = [_]Style{ .bold, .italic, .strike };

/// The inner styles a run with a base should show: those its own spans open
/// and draw. A style the spans around the run opened is already on.
fn wantedStyles(depth: [3]usize, depth_start: [3]usize, options: InlineOptions) [3]bool {
    var wanted: [3]bool = @splat(false);
    for (all_styles) |style| {
        const slot = @backingInt(style);
        wanted[slot] = styleVisible(style, options) and depth[slot] > 0 and depth_start[slot] == 0;
    }
    return wanted;
}

/// The inner styles a run has drawn on top of its base, in the order drawn,
/// so they close in reverse order and a live theme switch closes each with
/// its own span.
const DrawnStyles = struct {
    styles: [all_styles.len]Style = undefined,
    len: usize = 0,

    fn has(self: *const DrawnStyles, style: Style) bool {
        return std.mem.findScalar(Style, self.styles[0..self.len], style) != null;
    }

    fn open(self: *DrawnStyles, alloc: Allocator, out: *std.ArrayList(u8), style: Style) !void {
        try out.appendSlice(alloc, styleOpen(style));
        self.styles[self.len] = style;
        self.len += 1;
    }

    fn closeAll(self: *DrawnStyles, alloc: Allocator, out: *std.ArrayList(u8)) !void {
        while (self.len > 0) {
            self.len -= 1;
            try out.appendSlice(alloc, styleClose(self.styles[self.len]));
        }
    }

    /// Draws `wanted`. A style that turns off closes every drawn style,
    /// since its close also ends the base's own bold or italic, then draws
    /// the base again and opens the styles that stay. `outer_depth` is the
    /// styles open around the run.
    fn draw(
        self: *DrawnStyles,
        alloc: Allocator,
        out: *std.ArrayList(u8),
        wanted: [3]bool,
        outer_depth: [3]usize,
        options: InlineOptions,
    ) !void {
        for (self.styles[0..self.len]) |style| {
            if (wanted[@backingInt(style)]) continue;
            try self.closeAll(alloc, out);
            try drawBaseAgain(alloc, out, outer_depth, options);
            break;
        }
        for (all_styles) |style| {
            if (wanted[@backingInt(style)] and !self.has(style)) try self.open(alloc, out, style);
        }
    }

    /// Writes a table cell's line break with the drawn styles closed before
    /// it and opened again after it, so each line of the cell stands on its
    /// own, as `emitLineBreak` does for a run with no base or context.
    fn breakLine(self: *DrawnStyles, alloc: Allocator, out: *std.ArrayList(u8)) !void {
        const kept = self.*;
        try self.closeAll(alloc, out);
        try out.append(alloc, payload.table_cell_line_break);
        for (kept.styles[0..kept.len]) |style| try self.open(alloc, out, style);
    }

    /// Draws `context` and the base again after a code span or link reset
    /// them, with the drawn styles closed before them and opened again
    /// after them, so the base stays right under them.
    fn redrawBase(self: *DrawnStyles, alloc: Allocator, out: *std.ArrayList(u8), context: []const u8, base: []const u8) !void {
        const kept = self.*;
        try self.closeAll(alloc, out);
        try out.appendSlice(alloc, context);
        try out.appendSlice(alloc, base);
        for (kept.styles[0..kept.len]) |style| try self.open(alloc, out, style);
    }
};

/// The closes a theme slot's close can hold besides its colors
/// (`shared_theme.closingFor`), as a bold or italic link style's does.
const themed_close_ends = ansi.bold_close ++ ansi.italic_close;
const code_close_ends = themed_close_ends;
const link_close_ends = themed_close_ends ++ ansi.underline_close;
const footnote_close_ends = ansi.dim_close;

/// Draws again, after a span whose close can hold `close_ends`, each style of
/// the line that close can end: in a run drawn in order (`drawsInOrder`), the
/// context, then the base, with the drawn styles closed before them and
/// opened again after them, or, in another run, each open emphasis. It reads
/// what the close can hold in any theme, not in the current one, so a live
/// switch to another theme draws the line as a render in it does
/// (`block_render.zig` "a link in an underlined heading or inside emphasis
/// leaves the heading and the emphasis on after it").
fn restoreAfterSpan(
    alloc: Allocator,
    out: *std.ArrayList(u8),
    close_ends: []const u8,
    drawn: *DrawnStyles,
    depth: [3]usize,
    options: InlineOptions,
) !void {
    if (drawsInOrder(options)) {
        const context = if (endsAttributeOf(close_ends, options.context_open)) options.context_open else "";
        return drawn.redrawBase(alloc, out, context, options.restore_after_close);
    }
    for (all_styles) |style| {
        const slot = @backingInt(style);
        if (depth[slot] > 0 and styleVisible(style, options) and endsAttributeOf(close_ends, styleOpen(style))) {
            try out.appendSlice(alloc, styleOpen(style));
        }
    }
}

/// Draws a run's base again after the close of a style drawn on it, which
/// can end the base's own bold or italic. In a link label, that close can
/// also end the base of the run around the link, a heading color, so that
/// run draws it again under the link style (`block_render.zig` "emphasis in
/// a link label keeps an italic heading's italic on the label after it").
/// It cannot end the context or the emphasis around the link: a label draws
/// a style only when none of it is open around the link, a run with a
/// context hides bold, and no context sets italic or strikethrough.
fn drawBaseAgain(alloc: Allocator, out: *std.ArrayList(u8), outer_depth: [3]usize, options: InlineOptions) !void {
    const base = options.restore_after_close;
    switch (options.nesting) {
        .link_label => |around| if (around.options.restore_after_close.len != 0) {
            try drawLinkStyleAgain(alloc, out, outer_depth, base, around);
        } else {
            try out.appendSlice(alloc, base);
        },
        .top, .image_description => try out.appendSlice(alloc, base),
    }
}

/// After a code span in a link label, whose close can end the styles around
/// the link too: closes the label's drawn styles and the link's, lets the
/// run around the link draw again what a link's close can end, then opens
/// the link's styles and the drawn ones again. `outer_depth` is the styles
/// open around the link (`block_render.zig` "a code span in a link label
/// keeps the emphasis and the heading around the link on after it").
fn restoreInLinkLabel(
    alloc: Allocator,
    out: *std.ArrayList(u8),
    drawn: *DrawnStyles,
    outer_depth: [3]usize,
    link_style: []const u8,
    around: *const LinkAround,
) !void {
    const kept = drawn.*;
    try drawn.closeAll(alloc, out);
    try drawLinkStyleAgain(alloc, out, outer_depth, link_style, around);
    for (kept.styles[0..kept.len]) |style| try drawn.open(alloc, out, style);
}

/// Closes the link style, lets the run around the link draw again what a
/// link's close can end, then opens the link style again. A drawn style's
/// close in the label is a bold or italic close, which `link_close_ends`
/// holds, or a strikethrough close, and a label draws strikethrough only
/// when none is open around it.
fn drawLinkStyleAgain(
    alloc: Allocator,
    out: *std.ArrayList(u8),
    outer_depth: [3]usize,
    link_style: []const u8,
    around: *const LinkAround,
) !void {
    try closeLinkStyle(alloc, out, link_style);
    try restoreAfterSpan(alloc, out, link_close_ends, around.drawn, outer_depth, around.options);
    try openLinkStyle(alloc, out, link_style);
}

/// The link color opens inside the underline, so drawing it again after a
/// code span in the label stays the innermost span, as a live theme switch
/// reads spans (`theme_retint.OpenSpans`).
fn openLinkStyle(alloc: Allocator, out: *std.ArrayList(u8), link_style: []const u8) !void {
    try out.appendSlice(alloc, ansi.underline_open);
    try out.appendSlice(alloc, link_style);
}

fn closeLinkStyle(alloc: Allocator, out: *std.ArrayList(u8), link_style: []const u8) !void {
    try out.appendSlice(alloc, shared_theme.closingFor(link_style));
    try out.appendSlice(alloc, ansi.underline_close);
}

const Attribute = struct { open: []const u8, close: []const u8 };

/// Each attribute fx opens on its own, with its close. Bold and dim share theirs.
const attributes = [_]Attribute{
    .{ .open = ansi.bold_open, .close = ansi.bold_close },
    .{ .open = ansi.dim_open, .close = ansi.dim_close },
    .{ .open = ansi.italic_open, .close = ansi.italic_close },
    .{ .open = ansi.underline_open, .close = ansi.underline_close },
    .{ .open = ansi.strike_open, .close = ansi.strike_close },
};

/// True when `closes` holds the close of an attribute that `open` sets.
fn endsAttributeOf(closes: []const u8, open: []const u8) bool {
    for (attributes) |attribute| {
        if (std.mem.find(u8, open, attribute.open) != null and std.mem.find(u8, closes, attribute.close) != null) return true;
    }
    return false;
}

/// A code span at the top level, linked when it holds only a URL.
fn emitCodeSpan(alloc: Allocator, out: *std.ArrayList(u8), content: []const u8, link_id: *u32) !void {
    const code = ansi.inlineCodeMark();
    try out.appendSlice(alloc, code.open);
    if (codeSpanUrlEnd(content)) |url_end| {
        const id = link_id.*;
        link_id.* +%= 1;
        var id_buf: [32]u8 = undefined;
        const open = try std.mem.print(&id_buf, "\x1b]8;id=fx-{d};", .{id});
        try out.appendSlice(alloc, open);
        try out.appendSlice(alloc, content[0..url_end]);
        try out.appendSlice(alloc, "\x1b\\");
        try out.appendSlice(alloc, content[0..url_end]);
        try out.appendSlice(alloc, "\x1b]8;;\x1b\\");
        try out.appendSlice(alloc, content[url_end..]);
    } else {
        try out.appendSlice(alloc, content);
    }
    try out.appendSlice(alloc, code.close);
}

/// A link inside a link label or an image description, as the text it shows.
fn appendLinkText(alloc: Allocator, out: *std.ArrayList(u8), link: InlineLink) !void {
    switch (link.label_mode) {
        .markdown, .escaped => try tu.appendEscapedPunctuation(alloc, out, link.text),
        .literal => try out.appendSlice(alloc, link.text),
    }
}

/// True when the final run of the line keeps marks that open-end hides.
/// An open line's final run may still become a mark, so it shows nothing.
fn hidesFinalRun(delimiter: Delimiter, end: usize, mode: Mode) bool {
    return mode.isOpenEnd() and delimiter.start + delimiter.orig_len == end;
}

fn emitStyle(alloc: Allocator, out: *std.ArrayList(u8), style: Style, opening: bool, depth: *[3]usize, options: InlineOptions) !void {
    const slot = @backingInt(style);
    const open_seq = styleOpen(style);
    const close_seq = styleClose(style);
    const visible = styleVisible(style, options);
    if (opening) {
        depth[slot] += 1;
        if (visible) try out.appendSlice(alloc, open_seq);
        return;
    }
    depth[slot] -= 1;
    if (!visible) return;
    try out.appendSlice(alloc, close_seq);
    // Closing an inner span must not switch off an enclosing span of the
    // same style.
    if (depth[slot] > 0) try out.appendSlice(alloc, open_seq);
}

fn styleOpen(style: Style) []const u8 {
    return switch (style) {
        .bold => ansi.bold_open,
        .italic => ansi.italic_open,
        .strike => ansi.strike_open,
    };
}

fn styleClose(style: Style) []const u8 {
    return switch (style) {
        .bold => ansi.bold_close,
        .italic => ansi.italic_close,
        .strike => ansi.strike_close,
    };
}

fn styleVisible(style: Style, options: InlineOptions) bool {
    return options.nesting != .image_description and !(style == .bold and options.suppress_bold);
}

/// Writes a cell's line break with the styles open across it closed before it
/// and opened again after it, so each line of the cell stands on its own and a
/// drawer needs no style from earlier lines. That keeps the drawn table linear
/// in the reply, however many spans and breaks it holds.
fn emitLineBreak(alloc: Allocator, out: *std.ArrayList(u8), depth: [3]usize, options: InlineOptions) !void {
    for (all_styles) |style| {
        if (depth[@backingInt(style)] > 0 and styleVisible(style, options)) try out.appendSlice(alloc, styleClose(style));
    }
    try out.append(alloc, payload.table_cell_line_break);
    for (all_styles) |style| {
        if (depth[@backingInt(style)] > 0 and styleVisible(style, options)) try out.appendSlice(alloc, styleOpen(style));
    }
}

const ParsedFootnoteReference = struct {
    label: []const u8,
    end: usize,
};

/// `close` is the first `]` at or after `start`, found by the tokenizer.
fn parseFootnoteReference(text: []const u8, start: usize, close: usize) ?ParsedFootnoteReference {
    if (start + 4 > text.len or text[start] != '[' or text[start + 1] != '^') return null;
    if (close <= start + 2 or close >= text.len or text[close] != ']') return null;
    if (close + 1 < text.len and text[close + 1] == ':') return null;
    return .{ .label = text[start + 2 .. close], .end = close + 1 };
}

fn writeFootnoteMarker(alloc: Allocator, out: *std.ArrayList(u8), number: usize) !void {
    var marker: [32]u8 = undefined;
    const bytes = try std.mem.print(&marker, "[{d}]", .{number});
    try ansi.writeDim(alloc, out, bytes);
}

const InlineLink = struct {
    text: []const u8,
    url: []const u8,
    end: usize,
    destination_prefix: []const u8 = "",
    /// How the label shows: Markdown for a `[label](url)` link or an image,
    /// with backslash escapes resolved for a bare URL, as written for an angle autolink.
    label_mode: enum { markdown, escaped, literal } = .escaped,
};

fn needsFileTarget(link: InlineLink) bool {
    if (link.label_mode == .markdown) return !file_links.web(link.url) and !std.ascii.startsWithIgnoreCase(link.url, "mailto:");
    return std.ascii.startsWithIgnoreCase(link.url, "file:");
}

/// Only the stream worker and session loaders resolve files. A closing byte
/// can finish a destination that started in a previous chunk.
pub fn prepareFileLinks(targets: *file_links.Targets, alloc: Allocator, root: []const u8, text: []const u8, start: usize) void {
    if (root.len == 0 or std.mem.findAny(u8, text[start..], ")>") == null) return;
    const window = ansi.max_link_url_bytes + 2;
    var i = start -| window;
    if (std.mem.findScalarLast(u8, text[i..start], '\n')) |lf| i += lf + 1;
    while (std.mem.findAny(u8, text[i..], "]<")) |offset| {
        i += offset;
        const candidate = text[i..][0..@min(window + 2, text.len - i)];
        if (std.mem.startsWith(u8, candidate, "](")) {
            if (parseLinkDestination(candidate, 2)) |dest| {
                if (i + dest.end > start and isValidLinkUrl(dest.url)) targets.prepare(alloc, root, dest.url);
                i += dest.end;
                continue;
            }
        } else if (std.ascii.startsWithIgnoreCase(candidate, "<file:")) {
            if (parseAngleAutolink(candidate, 0)) |link| {
                if (i + link.end > start) targets.prepare(alloc, root, link.url);
            }
        }
        i += 1;
    }
}

/// `outer_depth` is the styles open around the link.
fn emitInlineLink(
    alloc: Allocator,
    out: *std.ArrayList(u8),
    link: InlineLink,
    around: LinkAround,
    visible_prefix: ?[]const u8,
    outer_depth: [3]usize,
    link_id: *u32,
) !void {
    const id = link_id.*;
    link_id.* +%= 1;
    var id_buf: [32]u8 = undefined;
    const open = try std.mem.print(&id_buf, "\x1b]8;id=fx-{d};", .{id});
    var uri_buf: file_links.AddressBuffer = undefined;
    var destination = link.url;
    if (needsFileTarget(link)) {
        const params = open["\x1b]8;".len .. open.len - 1];
        const uri = if (around.options.file_targets) |targets| targets.get(link.url, params, &uri_buf) else null;
        destination = uri orelse {
            if (visible_prefix != null) try out.append(alloc, '!');
            if (link.label_mode == .literal) return out.appendSlice(alloc, link.text);
            try out.append(alloc, '[');
            try out.appendSlice(alloc, link.text);
            try out.appendSlice(alloc, "](");
            try out.appendSlice(alloc, link.url);
            return out.append(alloc, ')');
        };
    }
    try out.appendSlice(alloc, open);
    try out.appendSlice(alloc, link.destination_prefix);
    try out.appendSlice(alloc, destination);
    try out.appendSlice(alloc, "\x1b\\");
    const link_style = shared_theme.current().link_style;
    try openLinkStyle(alloc, out, link_style);
    if (visible_prefix) |prefix| try out.appendSlice(alloc, prefix);
    const visible_text = if (link.text.len == 0 and visible_prefix != null) "image" else link.text;
    switch (link.label_mode) {
        .markdown => try renderLinkLabel(alloc, visible_text, out, .{
            .suppress_bold = around.options.suppress_bold,
            .restore_after_close = link_style,
            .nesting = if (visible_prefix == null) .{ .link_label = &around } else .image_description,
        }, outer_depth, link_id),
        .escaped => try tu.appendEscapedPunctuation(alloc, out, visible_text),
        .literal => try out.appendSlice(alloc, visible_text),
    }
    try closeLinkStyle(alloc, out, link_style);
    try out.appendSlice(alloc, "\x1b]8;;\x1b\\");
}

/// Rejects control bytes so a URL cannot terminate its OSC 8 wrapper.
fn parseInlineLink(text: []const u8, start: usize) ?InlineLink {
    return parseInlineBracketDestination(text, start, false);
}

fn parseInlineImage(text: []const u8, start: usize) ?InlineLink {
    if (start + 1 >= text.len or text[start] != '!' or text[start + 1] != '[') return null;
    return parseInlineBracketDestination(text, start + 1, true);
}

fn parseInlineBracketDestination(text: []const u8, start: usize, allow_empty_text: bool) ?InlineLink {
    if (start >= text.len or text[start] != '[') return null;
    var j = start + 1;
    while (j < text.len and text[j] != ']' and text[j] != '\n') : (j += 1) {}
    if (j >= text.len or text[j] != ']') return null;
    const text_end = j;
    if (!allow_empty_text and text_end == start + 1) return null;
    if (text_end + 1 >= text.len or text[text_end + 1] != '(') return null;
    const destination = parseLinkDestination(text, text_end + 2) orelse return null;
    if (!isValidLinkUrl(destination.url)) return null;
    return .{
        .text = text[start + 1 .. text_end],
        .url = destination.url,
        .end = destination.end,
        .label_mode = .markdown,
    };
}

const LinkDestination = struct {
    url: []const u8,
    /// Index just past the closing `)`.
    end: usize,
};

/// Parses `(destination "optional title")` starting just after the `(`.
/// The destination is either `<...>` or a run without spaces whose
/// parentheses balance; the title is validated and dropped.
fn parseLinkDestination(text: []const u8, start: usize) ?LinkDestination {
    var k = skipInlineSpaces(text, start);
    if (k >= text.len) return null;

    var url: []const u8 = undefined;
    if (text[k] == '<') {
        const close = std.mem.findScalarPos(u8, text, k + 1, '>') orelse return null;
        url = text[k + 1 .. close];
        for (url) |byte| if (byte == '<' or byte == '\n') return null;
        k = close + 1;
    } else {
        const url_start = k;
        var depth: usize = 0;
        while (k < text.len) : (k += 1) {
            const byte = text[k];
            if (byte == '\\' and k + 1 < text.len) {
                k += 1;
                continue;
            }
            if (byte <= ' ' or byte == 0x7f) break;
            if (byte == '(') {
                depth += 1;
            } else if (byte == ')') {
                if (depth == 0) break;
                depth -= 1;
            }
        }
        if (depth != 0 or k == url_start) return null;
        url = text[url_start..k];
    }

    const after_url = k;
    k = skipInlineSpaces(text, k);
    if (k > after_url and k < text.len and text[k] != ')') {
        k = linkTitleEnd(text, k) orelse return null;
        k = skipInlineSpaces(text, k);
    }
    if (k >= text.len or text[k] != ')') return null;
    return .{ .url = url, .end = k + 1 };
}

fn skipInlineSpaces(text: []const u8, start: usize) usize {
    var k = start;
    while (k < text.len and (text[k] == ' ' or text[k] == '\t')) : (k += 1) {}
    return k;
}

/// Returns the index just past a `"..."`, `'...'`, or `(...)` link title.
fn linkTitleEnd(text: []const u8, start: usize) ?usize {
    if (start >= text.len) return null;
    const closer: u8 = switch (text[start]) {
        '"' => '"',
        '\'' => '\'',
        '(' => ')',
        else => return null,
    };
    var k = start + 1;
    while (k < text.len) : (k += 1) {
        if (text[k] == '\\' and k + 1 < text.len) {
            k += 1;
            continue;
        }
        if (text[k] == '\n') return null;
        if (text[k] == closer) return k + 1;
    }
    return null;
}

const CodeSpan = struct {
    content_start: usize,
    content_end: usize,
    /// Index just past the closing backtick run.
    end: usize,
};

fn backtickRunLength(text: []const u8, start: usize) usize {
    var end = start;
    while (end < text.len and text[end] == '`') : (end += 1) {}
    return end - start;
}

/// Finds the code span opened by the backtick run at `start`: the content
/// ends at the next run of exactly the same length. One leading and one
/// trailing space are stripped when both are present and the content is
/// not all spaces.
fn codeSpanAt(text: []const u8, start: usize) ?CodeSpan {
    const run = backtickRunLength(text, start);
    if (run == 0) return null;
    var k = start + run;
    while (k < text.len) {
        if (text[k] != '`') {
            k += 1;
            continue;
        }
        const candidate = backtickRunLength(text, k);
        if (candidate == run) {
            var content_start = start + run;
            var content_end = k;
            const content = text[content_start..content_end];
            if (content.len >= 2 and content[0] == ' ' and content[content.len - 1] == ' ' and
                std.mem.trim(u8, content, " ").len > 0)
            {
                content_start += 1;
                content_end -= 1;
            }
            return .{ .content_start = content_start, .content_end = content_end, .end = k + run };
        }
        k += candidate;
    }
    return null;
}

const DecodedEntity = struct {
    utf8: [4]u8,
    len: usize,
    /// Index just past the terminating `;`.
    end: usize,
};

/// Longest reference body accepted between `&` and `;`: the numeric form
/// `#x10FFFF` is eight characters and every named entity in the table is
/// shorter, so the terminator search never needs to look further.
const max_entity_name_len = 8;

/// The named HTML entities models commonly emit.
const named_entities = [_]struct { name: []const u8, codepoint: u21 }{
    .{ .name = "amp", .codepoint = '&' },
    .{ .name = "lt", .codepoint = '<' },
    .{ .name = "gt", .codepoint = '>' },
    .{ .name = "quot", .codepoint = '"' },
    .{ .name = "apos", .codepoint = '\'' },
    .{ .name = "nbsp", .codepoint = 0xA0 },
    .{ .name = "copy", .codepoint = 0xA9 },
    .{ .name = "reg", .codepoint = 0xAE },
    .{ .name = "hellip", .codepoint = 0x2026 },
    .{ .name = "mdash", .codepoint = 0x2014 },
    .{ .name = "ndash", .codepoint = 0x2013 },
    .{ .name = "larr", .codepoint = 0x2190 },
    .{ .name = "rarr", .codepoint = 0x2192 },
};

/// True when the `&` at `start` and every byte after it to the end of `text`
/// can still become a reference `decodeEntity` decodes: no `;` yet, and the
/// name so far starts a named entity or is a numeric reference's start.
fn entityStillOpen(text: []const u8, start: usize) bool {
    const name = text[start + 1 ..];
    if (name.len > max_entity_name_len) return false;
    if (name.len == 0) return true;
    if (name[0] == '#') {
        var digits = name[1..];
        const hex = digits.len > 0 and (digits[0] == 'x' or digits[0] == 'X');
        if (hex) digits = digits[1..];
        for (digits) |byte| {
            if (!(if (hex) std.ascii.isHex(byte) else std.ascii.isDigit(byte))) return false;
        }
        return true;
    }
    for (named_entities) |entry| {
        if (std.mem.startsWith(u8, entry.name, name)) return true;
    }
    return false;
}

/// Decodes the HTML entities models commonly emit plus numeric references.
fn decodeEntity(text: []const u8, start: usize) ?DecodedEntity {
    if (start >= text.len or text[start] != '&') return null;
    // Bound the terminator search so a line full of ampersands stays linear.
    const window_end = @min(text.len, start + 1 + max_entity_name_len + 1);
    const semicolon = std.mem.findScalarPos(u8, text[0..window_end], start + 1, ';') orelse return null;
    const name = text[start + 1 .. semicolon];
    if (name.len == 0) return null;

    var codepoint: u21 = undefined;
    if (name[0] == '#') {
        const hex = name.len > 1 and (name[1] == 'x' or name[1] == 'X');
        const digits = if (hex) name[2..] else name[1..];
        if (digits.len == 0) return null;
        const value = std.fmt.parseInt(u21, digits, if (hex) 16 else 10) catch return null;
        // Control and bidirectional formatting control characters would reach
        // the terminal unescaped, so the reference stays literal instead of decoding.
        if (value != 0 and (value < 0x20 or (value >= 0x7F and value <= 0x9F) or text_utils.isBidiFormattingControl(value))) return null;
        codepoint = if (value == 0 or (value >= 0xD800 and value <= 0xDFFF)) 0xFFFD else value;
    } else {
        codepoint = for (named_entities) |entry| {
            if (std.mem.eql(u8, entry.name, name)) break entry.codepoint;
        } else return null;
    }

    var decoded: DecodedEntity = .{ .utf8 = undefined, .len = 0, .end = semicolon + 1 };
    decoded.len = std.unicode.utf8Encode(codepoint, &decoded.utf8) catch return null;
    return decoded;
}

fn parseAngleAutolink(text: []const u8, start: usize) ?InlineLink {
    if (start >= text.len or text[start] != '<') return null;

    const end = angleAutolinkCandidateEnd(text, start);
    if (end <= start + 1 or end > text.len or text[end - 1] != '>') return null;

    const value = text[start + 1 .. end - 1];
    if (isValidAngleAutolinkUri(value) and isValidLinkUrl(value)) {
        return .{
            .text = value,
            .url = value,
            .end = end,
            .label_mode = .literal,
        };
    }
    if (isValidAngleAutolinkEmail(value) and isValidLinkUrlWithPrefix("mailto:", value)) {
        return .{
            .text = value,
            .url = value,
            .end = end,
            .destination_prefix = "mailto:",
            .label_mode = .literal,
        };
    }
    return null;
}

fn angleAutolinkCandidateEnd(text: []const u8, start: usize) usize {
    if (start >= text.len or text[start] != '<') return start;

    var end = start + 1;
    while (end < text.len and text[end] != '>' and text[end] != '\n') : (end += 1) {}
    return if (end < text.len and text[end] == '>') end + 1 else end;
}

fn isValidAngleAutolinkUri(value: []const u8) bool {
    var colon: usize = 0;
    while (colon < value.len and value[colon] != ':') : (colon += 1) {}
    if (colon < 2 or colon > 32 or colon == value.len or !tu.isAsciiAlpha(value[0])) return false;

    for (value[1..colon]) |byte| {
        if (!tu.isAsciiAlphaNumeric(byte) and byte != '+' and byte != '-' and byte != '.') return false;
    }
    for (value[colon + 1 ..]) |byte| {
        if (byte <= ' ' or byte == '<' or byte == '>') return false;
    }
    return true;
}

fn isValidAngleAutolinkEmail(value: []const u8) bool {
    var at_index: ?usize = null;
    for (value, 0..) |byte, index| {
        if (byte == '@') {
            if (at_index != null) return false;
            at_index = index;
        }
    }

    const at = at_index orelse return false;
    if (at == 0 or at + 1 >= value.len) return false;
    for (value[0..at]) |byte| if (!isAngleAutolinkEmailLocalByte(byte)) return false;

    var label_start = at + 1;
    var index = label_start;
    while (index <= value.len) : (index += 1) {
        if (index != value.len and value[index] != '.') continue;
        if (!isValidAngleAutolinkEmailDomainLabel(value[label_start..index])) return false;
        label_start = index + 1;
    }
    return true;
}

fn isAngleAutolinkEmailLocalByte(byte: u8) bool {
    return tu.isAsciiAlphaNumeric(byte) or switch (byte) {
        '.', '!', '#', '$', '%', '&', '\'', '*', '+', '/', '=', '?', '^', '_', '`', '{', '|', '}', '~', '-' => true,
        else => false,
    };
}

fn isValidAngleAutolinkEmailDomainLabel(label: []const u8) bool {
    if (label.len == 0 or label.len > 63) return false;
    for (label, 0..) |byte, index| {
        if (index == 0 or index + 1 == label.len) {
            if (!tu.isAsciiAlphaNumeric(byte)) return false;
        } else if (!tu.isAsciiAlphaNumeric(byte) and byte != '-') {
            return false;
        }
    }
    return true;
}

const AngleAutolinkUriPrefix = enum { invalid, ascii, non_ascii };

/// True when `text[i..]` starts with `<`, already holds its URI `:` or email
/// `@`, and can still finish as a valid angle autolink (`parseAngleAutolink`)
/// once a closing `>` arrives.
fn angleAutolinkHasDelimiter(text: []const u8, i: usize) bool {
    if (i >= text.len or text[i] != '<') return false;
    const value = text[i + 1 ..];
    if (value.len == 0 or value.len > ansi.max_link_url_bytes) return false;
    return switch (isValidAngleAutolinkUriPrefixWithColon(value)) {
        .ascii => true,
        .non_ascii => text_utils.isLinkAddressText(value),
        .invalid => value.len + "mailto:".len <= ansi.max_link_url_bytes and isValidAngleAutolinkEmailPrefixWithAt(value),
    };
}

fn isValidAngleAutolinkUriPrefixWithColon(value: []const u8) AngleAutolinkUriPrefix {
    if (value.len < 3 or !tu.isAsciiAlpha(value[0])) return .invalid;
    const max_colon = @min(value.len, 33);
    var colon: usize = 1;
    while (colon < max_colon) : (colon += 1) {
        const byte = value[colon];
        if (byte == ':') break;
        if (!tu.isAsciiAlphaNumeric(byte) and byte != '+' and byte != '-' and byte != '.') return .invalid;
    }
    if (colon < 2 or colon == max_colon or value[colon] != ':') return .invalid;
    var non_ascii = false;
    for (value[colon + 1 ..]) |byte| {
        if (byte <= ' ' or byte == '<' or byte == '>' or byte == 0x7f) return .invalid;
        if (byte >= 0x80) non_ascii = true;
    }
    return if (non_ascii) .non_ascii else .ascii;
}

fn isValidAngleAutolinkEmailPrefixWithAt(value: []const u8) bool {
    var index: usize = 0;
    while (index < value.len) : (index += 1) {
        const byte = value[index];
        if (byte == '@') break;
        if (!isAngleAutolinkEmailLocalByte(byte)) return false;
    }
    if (index == 0 or index == value.len) return false;

    var label_len: usize = 0;
    var prev_byte: u8 = 0;
    for (value[index + 1 ..]) |byte| {
        if (byte == '.') {
            if (label_len == 0 or prev_byte == '-') return false;
            label_len = 0;
            prev_byte = '.';
            continue;
        }
        if (label_len == 0) {
            if (!tu.isAsciiAlphaNumeric(byte)) return false;
        } else if (!tu.isAsciiAlphaNumeric(byte) and byte != '-') {
            return false;
        }
        label_len += 1;
        if (label_len > 63) return false;
        prev_byte = byte;
    }
    return true;
}

fn codeSpanUrlEnd(content: []const u8) ?usize {
    const scheme_len: usize = if (std.mem.startsWith(u8, content, "https://"))
        "https://".len
    else if (std.mem.startsWith(u8, content, "http://"))
        "http://".len
    else
        return null;

    // Only a sentence-final period is excluded; other suffixes can be URI bytes
    // in literal code, including _, *, ~, !, ?, ;, :, and ,.
    const end = if (content.len > scheme_len and content[content.len - 1] == '.')
        content.len - 1
    else
        content.len;
    if (end == scheme_len or !isValidLinkUrl(content[0..end])) return null;
    for (content) |byte| if (byte <= ' ' or byte == 0x7f) return null;
    return end;
}

/// End of the bare http(s) URL that starts at `start`, or null, by the rules assistant text links bare URLs with.
pub fn bareUrlEnd(text: []const u8, start: usize) ?usize {
    const link = parseBareUrl(text, start, false) orelse return null;
    return link.end;
}

/// Bare URL starting at `start`, or null. The extent does not depend on any
/// emphasis state: it ends at whitespace or a closing bracket, and trailing
/// punctuation, including `*`, `_`, and `~`, is left outside the link the
/// way GFM autolinks do, so a delimiter that follows a URL can still close
/// the span that contains it.
fn parseBareUrl(text: []const u8, start: usize, after_opening_delimiter: bool) ?InlineLink {
    if (!isBareUrlBoundary(text, start, after_opening_delimiter)) return null;
    const scheme_len: usize = if (std.mem.startsWith(u8, text[start..], "https://"))
        "https://".len
    else if (std.mem.startsWith(u8, text[start..], "http://"))
        "http://".len
    else
        return null;

    var end = start + scheme_len;
    while (end < text.len and !isBareUrlTerminator(text[end])) : (end += 1) {}
    while (end > start + scheme_len and isTrailingBareUrlByte(text[end - 1])) : (end -= 1) {}

    const url = text[start..end];
    if (!isValidLinkUrl(url)) return null;
    return .{
        .text = url,
        .url = url,
        .end = end,
    };
}

fn malformedInlineLinkCandidateEnd(text: []const u8, start: usize) ?usize {
    if (start >= text.len or text[start] != '[') return null;

    var label_end = start + 1;
    while (label_end < text.len and text[label_end] != ']' and text[label_end] != '\n') : (label_end += 1) {}
    if (label_end >= text.len or text[label_end] != ']') return null;
    if (label_end + 1 >= text.len or text[label_end + 1] != '(') return null;

    var candidate_end = label_end + 2;
    while (candidate_end < text.len and text[candidate_end] != ')' and text[candidate_end] != '\n') : (candidate_end += 1) {}
    if (candidate_end < text.len and text[candidate_end] == ')') return candidate_end + 1;
    return candidate_end;
}

/// A link's address must be text that hides none of itself from the reader
/// (`text_utils.isLinkAddressText`), so one that holds a control or a
/// character that draws nothing or turns text around makes no link.
fn isValidLinkUrl(url: []const u8) bool {
    if (url.len == 0 or url.len > ansi.max_link_url_bytes) return false;
    return text_utils.isLinkAddressText(url);
}

fn isValidLinkUrlWithPrefix(prefix: []const u8, url: []const u8) bool {
    if (prefix.len + url.len > ansi.max_link_url_bytes) return false;
    if (!text_utils.isLinkAddressText(prefix)) return false;
    return isValidLinkUrl(url);
}

/// A bare URL may start at the line start, directly after a delimiter run
/// that can open emphasis, or after a non word byte other than `<`.
fn isBareUrlBoundary(text: []const u8, start: usize, after_opening_delimiter: bool) bool {
    if (start == 0 or after_opening_delimiter) return true;
    const previous = text[start - 1];
    return !tu.isAsciiWordByte(previous) and previous != '<';
}

fn isBareUrlTerminator(c: u8) bool {
    return tu.isAsciiWhitespace(c) or c == ')' or c == ']' or c == '}' or c == '>';
}

fn isTrailingBareUrlByte(c: u8) bool {
    return tu.isTrailingUrlPunctuation(c) or c == '*' or c == '_' or c == '~';
}

test "emphasis after a truncated UTF-8 sequence renders instead of panicking" {
    const alloc = std.testing.allocator;
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);
    var link_id: u32 = 0;
    // The delimiter follows a three-byte lead with only one continuation
    // byte, so the code point before the run has a mismatched length.
    try writeInline(alloc, "\xe4\x80*bold*", &out, null, &link_id, .committed);
    try std.testing.expect(std.mem.find(u8, out.items, "bold") != null);
}

fn renderMode(alloc: Allocator, text: []const u8, open: bool) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    var link_id: u32 = 1;
    const mode: Mode = if (open) .open_end else .committed;
    try writeInline(alloc, text, &out, null, &link_id, mode);
    return out.toOwnedSlice(alloc);
}

test "the decided length of an open line reads the line once, however many spans a cut splits" {
    const alloc = std.testing.allocator;
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(alloc);
    // Each span holds a blank, and the spans touch, so every word end is
    // inside a span: a cut there splits a pair and exposes the opener before it.
    for (0..600) |index| try text.appendSlice(alloc, if (index % 2 == 0) "*a b*" else "~~c d~~");
    try text.appendSlice(alloc, "~~open");
    tokenized_bytes_for_test = 0;
    try std.testing.expectEqual(@as(usize, 0), try decidedOpenLength(alloc, text.items));
    try std.testing.expect(tokenized_bytes_for_test <= 2 * text.items.len);
}

test "open end closes an open span at the end of the text" {
    const alloc = std.testing.allocator;
    const out = try renderMode(alloc, "Text with **bold", true);
    defer alloc.free(out);
    try std.testing.expect(std.mem.find(u8, out, ansi.bold_open ++ "bold" ++ ansi.bold_close) != null);
}

test "open end closes nested open spans innermost first" {
    const alloc = std.testing.allocator;
    const out = try renderMode(alloc, "*a **b", true);
    defer alloc.free(out);
    try std.testing.expect(std.mem.find(u8, out, "b" ++ ansi.bold_close ++ ansi.italic_close) != null);
}

test "open end opens a triple mark as bold and italic to the end" {
    const alloc = std.testing.allocator;
    const out = try renderMode(alloc, "***x", true);
    defer alloc.free(out);
    try std.testing.expect(std.mem.find(u8, out, ansi.bold_open ++ "x") != null);
    try std.testing.expect(std.mem.find(u8, out, "x" ++ ansi.bold_close) != null);
}

test "open end hides a final run that cannot be classified yet" {
    const alloc = std.testing.allocator;
    const cases = [_][2][]const u8{
        .{ "word**", "word" },
        .{ "hello~", "hello" },
        .{ "trailing mark *", "trailing mark " },
        .{ "Text with **", "Text with " },
    };
    for (cases) |case| {
        const out = try renderMode(alloc, case[0], true);
        defer alloc.free(out);
        try std.testing.expectEqualStrings(case[1], out);
    }
}

test "open end runs an unpartnered backtick run to the end of the text" {
    const alloc = std.testing.allocator;
    const out = try renderMode(alloc, "a `b *c", true);
    defer alloc.free(out);
    try std.testing.expect(std.mem.find(u8, out, ansi.inlineCodeMark().open) != null);
    try std.testing.expect(std.mem.find(u8, out, "b *c") != null);
}

test "open end shows an unclosed link or image as its text only" {
    const alloc = std.testing.allocator;
    const cases = [_][2][]const u8{
        .{ "Check [this lin", "Check this lin" },
        .{ "![alt", "alt" },
        .{ "[w](https://en.wikipedia.org/wiki/Foo_(bar", "w" },
    };
    for (cases) |case| {
        const out = try renderMode(alloc, case[0], true);
        defer alloc.free(out);
        try std.testing.expectEqualStrings(case[1], out);
    }
}

test "an open table cell holds what the next bytes can still turn into narrower markup" {
    const alloc = std.testing.allocator;
    // `prose` is what an open line shows, `cell` what an open table cell shows.
    const cases = [_]struct { in: []const u8, prose: []const u8, cell: []const u8 }{
        .{ .in = "Check [docs]", .prose = "Check [docs]", .cell = "Check docs" },
        .{ .in = "[docs] then", .prose = "[docs] then", .cell = "[docs] then" },
        .{ .in = "![alt]", .prose = "![alt]", .cell = "alt" },
        .{ .in = "Wow!", .prose = "Wow!", .cell = "Wow" },
        .{ .in = "Wow! ", .prose = "Wow! ", .cell = "Wow! " },
        .{ .in = "AT&", .prose = "AT&", .cell = "AT" },
        .{ .in = "AT&amp", .prose = "AT&amp", .cell = "AT" },
        .{ .in = "a &mda", .prose = "a &mda", .cell = "a " },
        .{ .in = "x &#x219", .prose = "x &#x219", .cell = "x " },
        .{ .in = "x &#8594", .prose = "x &#8594", .cell = "x " },
        .{ .in = "AT&amp;T", .prose = "AT&T", .cell = "AT&T" },
        .{ .in = "R&D", .prose = "R&D", .cell = "R&D" },
        .{ .in = "&ampx", .prose = "&ampx", .cell = "&ampx" },
        .{ .in = "&#xZ", .prose = "&#xZ", .cell = "&#xZ" },
        .{ .in = "&#123456789", .prose = "&#123456789", .cell = "&#123456789" },
        .{ .in = "a ``b`", .prose = "a b`", .cell = "a b" },
        .{ .in = "a ``b``", .prose = "a b", .cell = "a b" },
        .{ .in = "a ``b```", .prose = "a b```", .cell = "a b```" },
        .{ .in = "see <https://fx.sh", .prose = "see <https://fx.sh", .cell = "see https://fx.sh" },
        .{ .in = "see <https://fx.sh>", .prose = "see https://fx.sh", .cell = "see https://fx.sh" },
        .{ .in = "see <user@example.com", .prose = "see <user@example.com", .cell = "see user@example.com" },
        .{ .in = "see <user@example.com>", .prose = "see user@example.com", .cell = "see user@example.com" },
        .{ .in = "x < y", .prose = "x < y", .cell = "x < y" },
        .{ .in = "x <a:b", .prose = "x <a:b", .cell = "x <a:b" },
    };
    for (cases) |case| for ([_]bool{ false, true }) |table_cell| {
        const out = if (table_cell) try renderCellMode(alloc, case.in, true) else try renderMode(alloc, case.in, true);
        defer alloc.free(out);
        const shown = try shownTextForTest(alloc, out);
        defer alloc.free(shown);
        std.testing.expectEqualStrings(if (table_cell) case.cell else case.prose, shown) catch |err| {
            std.debug.print("input: {s} table_cell={}\n", .{ case.in, table_cell });
            return err;
        };
    };
}

test "open table cell never narrows when a closing angle bracket finishes an autolink" {
    const alloc = std.testing.allocator;
    for ([_][]const u8{
        "see <https://fx.sh>",
        "see <user@example.com>",
        "<ab:cd>",
        "<TW:x>",
    }) |cell| {
        try expectOpenCellNeverNarrows(alloc, cell);
    }
}

test "optimized angle autolink prefix check matches legacy multi-pass logic" {
    const Legacy = struct {
        fn hasDelimiter(text: []const u8, i: usize) bool {
            if (i >= text.len or text[i] != '<') return false;
            const value = text[i + 1 ..];
            if (value.len == 0 or value.len > ansi.max_link_url_bytes) return false;
            const uri_ok = uriPrefix(value);
            const email_ok = value.len + "mailto:".len <= ansi.max_link_url_bytes and emailPrefix(value);
            if (!uri_ok and !email_ok) return false;
            return text_utils.isLinkAddressText(value);
        }

        fn uriPrefix(value: []const u8) bool {
            var colon: usize = 0;
            while (colon < value.len and value[colon] != ':') : (colon += 1) {}
            if (colon < 2 or colon > 32 or colon == value.len or !tu.isAsciiAlpha(value[0])) return false;
            for (value[1..colon]) |byte| {
                if (!tu.isAsciiAlphaNumeric(byte) and byte != '+' and byte != '-' and byte != '.') return false;
            }
            for (value[colon + 1 ..]) |byte| {
                if (byte <= ' ' or byte == '<' or byte == '>') return false;
            }
            return true;
        }

        fn emailPrefix(value: []const u8) bool {
            var at_index: ?usize = null;
            for (value, 0..) |byte, index| {
                if (byte == '@') {
                    if (at_index != null) return false;
                    at_index = index;
                }
            }
            const at = at_index orelse return false;
            if (at == 0) return false;
            for (value[0..at]) |byte| if (!isAngleAutolinkEmailLocalByte(byte)) return false;

            const domain = value[at + 1 ..];
            var label_start: usize = 0;
            for (domain, 0..) |byte, index| {
                if (byte == '.') {
                    if (!isValidAngleAutolinkEmailDomainLabel(domain[label_start..index])) return false;
                    label_start = index + 1;
                }
            }
            const tail = domain[label_start..];
            if (tail.len == 0) return true;
            if (tail.len > 63 or !tu.isAsciiAlphaNumeric(tail[0])) return false;
            for (tail[1..]) |byte| {
                if (!tu.isAsciiAlphaNumeric(byte) and byte != '-') return false;
            }
            return true;
        }
    };

    const alloc = std.testing.allocator;
    const cases = [_][]const u8{
        "",
        "<",
        "<a",
        "<a:",
        "<ab:",
        "<ab:cd",
        "<ab:cd>",
        "<ab:cd ",
        "<ab:cd<x",
        "<ab:cd\x7f",
        "<ab:cd\x00",
        "<ab:cd\u{200b}",
        "<ab:cd\u{00ad}",
        "<ab:cd/例え",
        "<ab:cd\xff",
        "<a+b-c.1:x/y?z=1#f",
        "<1b:cd",
        "<a_b:cd",
        "<" ++ text_utils.repeat("a", 32) ++ ":ok",
        "<" ++ text_utils.repeat("a", 33) ++ ":too-long",
        "<@example.com",
        "<user@",
        "<user@example",
        "<user@example.",
        "<user@example..",
        "<user@example-",
        "<user@example-.com",
        "<user@-example.com",
        "<user@@example.com",
        "<user!#$%&'*+/=?^_`{|}~.-@a-b.example.com",
        "<a:b@example.com",
        "<user@a" ++ text_utils.repeat("b", 62) ++ ".com",
        "<user@a" ++ text_utils.repeat("b", 63) ++ ".com",
        "<user@example.com\x7f",
        "<user@example.com\u{200b}",
        "<user@例え.jp",
        "< https://fx.sh",
        "x < y",
        "<a:<a:<a:",
    };
    for (cases) |case| {
        for (0..case.len + 1) |prefix_len| {
            const prefix = case[0..prefix_len];
            try std.testing.expectEqual(
                Legacy.hasDelimiter(prefix, 0),
                angleAutolinkHasDelimiter(prefix, 0),
            );
        }
    }

    // Boundary lengths around `ansi.max_link_url_bytes` for both URI and mailto:.
    const long_uri = try alloc.alloc(u8, 1 + ansi.max_link_url_bytes + 2);
    defer alloc.free(long_uri);
    long_uri[0] = '<';
    @memcpy(long_uri[1..10], "https://a");
    @memset(long_uri[10..], 'x');
    for ([_]usize{
        1 + ansi.max_link_url_bytes - 1,
        1 + ansi.max_link_url_bytes,
        1 + ansi.max_link_url_bytes + 1,
    }) |len| {
        try std.testing.expectEqual(
            Legacy.hasDelimiter(long_uri[0..len], 0),
            angleAutolinkHasDelimiter(long_uri[0..len], 0),
        );
    }

    const mailto_cap = ansi.max_link_url_bytes - "mailto:".len;
    const long_email = try alloc.alloc(u8, 1 + mailto_cap + 2);
    defer alloc.free(long_email);
    long_email[0] = '<';
    @memset(long_email[1 .. 1 + mailto_cap - 4], 'a');
    @memcpy(long_email[1 + mailto_cap - 4 .. 1 + mailto_cap + 2], "@b.com");
    for ([_]usize{
        1 + mailto_cap - 1,
        1 + mailto_cap,
        1 + mailto_cap + 1,
    }) |len| {
        try std.testing.expectEqual(
            Legacy.hasDelimiter(long_email[0..len], 0),
            angleAutolinkHasDelimiter(long_email[0..len], 0),
        );
    }

    // Generated prefixes over a representative byte alphabet (all 1..3-byte values after `<`).
    const alphabet = [_]u8{ 'a', '1', ':', '@', '.', '-', '+', ' ', '<', '>', '\x7f', 0xc3 };
    var buf: [4]u8 = undefined;
    buf[0] = '<';
    for (alphabet) |b1| {
        buf[1] = b1;
        try std.testing.expectEqual(Legacy.hasDelimiter(buf[0..2], 0), angleAutolinkHasDelimiter(buf[0..2], 0));
        for (alphabet) |b2| {
            buf[2] = b2;
            try std.testing.expectEqual(Legacy.hasDelimiter(buf[0..3], 0), angleAutolinkHasDelimiter(buf[0..3], 0));
            for (alphabet) |b3| {
                buf[3] = b3;
                try std.testing.expectEqual(Legacy.hasDelimiter(buf[0..4], 0), angleAutolinkHasDelimiter(buf[0..4], 0));
            }
        }
    }
}

test "committed mode keeps unclosed marks, brackets, and backticks as text" {
    const alloc = std.testing.allocator;
    const cases = [_][]const u8{ "Text with **bold", "Text with `code", "Check [this lin" };
    for (cases) |input| {
        const out = try renderMode(alloc, input, false);
        defer alloc.free(out);
        try std.testing.expectEqualStrings(input, out);
    }
}

test "numeric entities for bidirectional formatting controls stay literal while directional marks decode" {
    const alloc = std.testing.allocator;
    const bidi_entities = [_][]const u8{
        "&#x202a;",  "&#8234;",  "&#x202b;",   "&#8235;",
        "&#x202c;",  "&#8236;",  "&#x202d;",   "&#8237;",
        "&#x202e;",  "&#X202E;", "&#x00202e;", "&#8238;",
        "&#008238;", "&#x2066;", "&#8294;",    "&#x2067;",
        "&#8295;",   "&#x2068;", "&#8296;",    "&#x2069;",
        "&#8297;",
    };
    for (bidi_entities) |entity| {
        try std.testing.expect(decodeEntity(entity, 0) == null);
    }
    const mark_cases = [_]struct { entity: []const u8, expected: []const u8 }{
        .{ .entity = "&#x061c;", .expected = "\u{061c}" },
        .{ .entity = "&#X61C;", .expected = "\u{061c}" },
        .{ .entity = "&#1564;", .expected = "\u{061c}" },
        .{ .entity = "&#x200e;", .expected = "\u{200e}" },
        .{ .entity = "&#8206;", .expected = "\u{200e}" },
        .{ .entity = "&#x200f;", .expected = "\u{200f}" },
        .{ .entity = "&#8207;", .expected = "\u{200f}" },
    };
    for (mark_cases) |case| {
        const decoded = decodeEntity(case.entity, 0) orelse return error.TestUnexpectedResult;
        try std.testing.expectEqualStrings(case.expected, decoded.utf8[0..decoded.len]);
    }
    for (named_entities) |entry| {
        try std.testing.expect(!text_utils.isBidiFormattingControl(entry.codepoint));
    }

    const literal = "&#x202e; &#8238; &#x2066; &#8294; &#x2069;";
    var safe: std.ArrayList(u8) = .empty;
    defer safe.deinit(alloc);
    try text_utils.appendTerminalSafeText(alloc, &safe, literal);
    const rendered = try renderMode(alloc, safe.items, false);
    defer alloc.free(rendered);
    try std.testing.expectEqualStrings(literal, rendered);

    const marks_rendered = try renderMode(alloc, "ent&#x200f;m dec&#8207;k lrm&#x200e;a alm&#x061c;b", false);
    defer alloc.free(marks_rendered);
    try std.testing.expectEqualStrings("ent\u{200f}m dec\u{200f}k lrm\u{200e}a alm\u{061c}b", marks_rendered);

    const link_rendered = try renderMode(alloc, "[&#x202e;name](https://example.com)", false);
    defer alloc.free(link_rendered);
    const link_shown = try shownTextForTest(alloc, link_rendered);
    defer alloc.free(link_shown);
    try std.testing.expectEqualStrings("&#x202e;name", link_shown);

    const allowed = try renderMode(alloc, "&#x41; &amp; &#0; &#x200c; &#x200d; &#8205;", false);
    defer alloc.free(allowed);
    try std.testing.expectEqualStrings("A & \u{fffd} \u{200c} \u{200d} \u{200d}", allowed);
}

test "open end keeps a complete link the same as committed text" {
    const alloc = std.testing.allocator;
    const input = "[a](https://x.com) b";
    const committed = try renderMode(alloc, input, false);
    defer alloc.free(committed);
    const open = try renderMode(alloc, input, true);
    defer alloc.free(open);
    try std.testing.expectEqualStrings(committed, open);
}

/// `rendered` without its SGR and OSC 8 sequences: the text a reader sees.
/// The caller owns the returned slice.
fn shownTextForTest(alloc: Allocator, rendered: []const u8) ![]u8 {
    var shown: std.ArrayList(u8) = .empty;
    errdefer shown.deinit(alloc);
    var i: usize = 0;
    while (i < rendered.len) {
        if (std.mem.startsWith(u8, rendered[i..], "\x1b[")) {
            i += 2;
            while (i < rendered.len and (rendered[i] < 0x40 or rendered[i] > 0x7e)) : (i += 1) {}
            i += 1;
        } else if (std.mem.startsWith(u8, rendered[i..], "\x1b]")) {
            const end = std.mem.findPos(u8, rendered, i, "\x1b\\") orelse return error.UnterminatedOsc;
            i = end + 2;
        } else {
            try shown.append(alloc, rendered[i]);
            i += 1;
        }
    }
    return shown.toOwnedSlice(alloc);
}

const link_open_for_test = "\x1b]8;id=fx-";

test "a link label shows the emphasis and code inside it as styles, inside one link" {
    const alloc = std.testing.allocator;
    const link_style = shared_theme.current().link_style;
    const Case = struct { input: []const u8, shown: []const u8, styled: []const u8 };
    const cases = [_]Case{
        .{ .input = "Opened [**PR #536**](https://example.com/536) end", .shown = "Opened PR #536 end", .styled = ansi.bold_open ++ "PR #536" ++ ansi.bold_close },
        .{ .input = "[__PR #536__](https://example.com/536)", .shown = "PR #536", .styled = ansi.bold_open ++ "PR #536" ++ ansi.bold_close },
        .{ .input = "[*PR #536*](https://example.com/536)", .shown = "PR #536", .styled = ansi.italic_open ++ "PR #536" ++ ansi.italic_close },
        .{ .input = "[~~old~~](https://example.com/536)", .shown = "old", .styled = ansi.strike_open ++ "old" ++ ansi.strike_close },
        .{ .input = "[PR **#536** here](https://example.com/536)", .shown = "PR #536 here", .styled = "PR " ++ ansi.bold_open ++ "#536" ++ ansi.bold_close },
        .{ .input = "[a \\* b &amp; c](https://example.com/536)", .shown = "a * b & c", .styled = "a * b & c" },
    };
    for (cases) |case| {
        const out = try renderMode(alloc, case.input, false);
        defer alloc.free(out);
        const shown = try shownTextForTest(alloc, out);
        defer alloc.free(shown);
        try std.testing.expectEqualStrings(case.shown, shown);
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, out, link_open_for_test));
        const label_start = std.mem.find(u8, out, link_style).? + link_style.len;
        try std.testing.expect(std.mem.findPos(u8, out, label_start, case.styled) != null);
    }
}

test "a code span in a link label shows as code, and the link color comes back after it" {
    const alloc = std.testing.allocator;
    const link_style = shared_theme.current().link_style;
    const out = try renderMode(alloc, "[`PR #536` merged](https://example.com/536)", false);
    defer alloc.free(out);
    const shown = try shownTextForTest(alloc, out);
    defer alloc.free(shown);
    try std.testing.expectEqualStrings("PR #536 merged", shown);
    const code_mark = ansi.inlineCodeMark();
    const code = try std.mem.concat(alloc, u8, &.{
        code_mark.open,
        "PR #536",
        code_mark.close,
        shared_theme.closingFor(link_style),
        ansi.underline_close,
        ansi.underline_open,
        link_style,
        " merged",
    });
    defer alloc.free(code);
    try std.testing.expect(std.mem.find(u8, out, code) != null);
}

test "emphasis does not pair across the edge of a link label" {
    const alloc = std.testing.allocator;
    const out = try renderMode(alloc, "[**a](https://example.com/536)**", false);
    defer alloc.free(out);
    const shown = try shownTextForTest(alloc, out);
    defer alloc.free(shown);
    try std.testing.expectEqualStrings("**a**", shown);
    try std.testing.expect(std.mem.find(u8, out, ansi.bold_open) == null);
}

test "closing a bold span inside a link label keeps the bold span around the link on" {
    const alloc = std.testing.allocator;
    const out = try renderMode(alloc, "**a [**b**](https://example.com/536) c**", false);
    defer alloc.free(out);
    const shown = try shownTextForTest(alloc, out);
    defer alloc.free(shown);
    try std.testing.expectEqualStrings("a b c", shown);
    // Bold ends only once, after " c": the label's own bold span changes nothing while the outer one is open.
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, out, ansi.bold_close));
    try std.testing.expect(std.mem.endsWith(u8, out, " c" ++ ansi.bold_close));
}

test "a URL inside a link label opens no second link" {
    const alloc = std.testing.allocator;
    const Case = struct { input: []const u8, shown: []const u8 };
    const cases = [_]Case{
        .{ .input = "[see https://x.com now](https://example.com/536)", .shown = "see https://x.com now" },
        .{ .input = "[a <https://x.com> b](https://example.com/536)", .shown = "a https://x.com b" },
        .{ .input = "[`https://x.com`](https://example.com/536)", .shown = "https://x.com" },
    };
    for (cases) |case| {
        const out = try renderMode(alloc, case.input, false);
        defer alloc.free(out);
        const shown = try shownTextForTest(alloc, out);
        defer alloc.free(shown);
        try std.testing.expectEqualStrings(case.shown, shown);
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, out, link_open_for_test));
    }
}

test "a link label in a heading shows its emphasis without bold" {
    const alloc = std.testing.allocator;
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);
    var link_id: u32 = 1;
    try writeInlineNoBold(alloc, "See [**PR #536**](https://example.com/536)", &out, "", "", null, &link_id, .committed);
    const shown = try shownTextForTest(alloc, out.items);
    defer alloc.free(shown);
    try std.testing.expectEqualStrings("See PR #536", shown);
    try std.testing.expect(std.mem.find(u8, out.items, ansi.bold_open) == null);
}

test "an image shows its description as plain text" {
    const alloc = std.testing.allocator;
    const out = try renderMode(alloc, "![**alt** `c`](https://example.com/a.png)", false);
    defer alloc.free(out);
    const shown = try shownTextForTest(alloc, out);
    defer alloc.free(shown);
    try std.testing.expectEqualStrings("▧ alt c", shown);
    try std.testing.expect(std.mem.find(u8, out, ansi.bold_open) == null);
    try std.testing.expect(std.mem.find(u8, out, ansi.inlineCodeMark().open) == null);
}

test "a bare URL keeps its underscores and stars as text" {
    const alloc = std.testing.allocator;
    const out = try renderMode(alloc, "see https://x.com/a_b_c/*d*", false);
    defer alloc.free(out);
    const shown = try shownTextForTest(alloc, out);
    defer alloc.free(shown);
    try std.testing.expectEqualStrings("see https://x.com/a_b_c/*d*", shown);
    try std.testing.expect(std.mem.find(u8, out, ansi.italic_open) == null);
}

test "a span that closes inside a link label draws the link style again, whatever style the theme gives links" {
    const alloc = std.testing.allocator;
    defer shared_theme.activate(shared_theme.fx_dark);
    const Case = struct { input: []const u8, close: []const u8 };
    for ([_][]const u8{ shared_theme.fx_dark.link_style, "\x1b[1;38;5;75m", "\x1b[3;38;5;75m" }) |link_style| {
        for ([_]Case{
            .{ .input = "[**PR** #536](https://example.com/536)", .close = ansi.bold_close },
            .{ .input = "[*PR* #536](https://example.com/536)", .close = ansi.italic_close },
        }) |case| {
            var theme = shared_theme.fx_dark;
            theme.link_style = link_style;
            shared_theme.activate(theme);
            const out = try renderMode(alloc, case.input, false);
            defer alloc.free(out);
            const label = try std.mem.concat(alloc, u8, &.{ "PR", case.close, link_style, " #536" });
            defer alloc.free(label);
            try std.testing.expect(std.mem.find(u8, out, label) != null);
        }
    }
}

fn renderForAllocationSweep(alloc: Allocator, text: []const u8) !void {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);
    var link_id: u32 = 1;
    try writeInline(alloc, text, &out, null, &link_id, .committed);
}

test "a link label too long for its stack buffer returns each failed allocation and frees what it took" {
    const alloc = std.testing.allocator;
    const repeats = 400;
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(alloc);
    try text.append(alloc, '[');
    for (0..repeats) |_| try text.appendSlice(alloc, "**a** `b` ");
    try text.appendSlice(alloc, "](https://example.com/long)");
    // Each repeat makes at least four tokens, so the label's tokens fall back to the heap.
    try std.testing.expect(repeats * 4 * @sizeOf(Token) > label_scratch_bytes);
    try testing_allocator.expectEachAllocationFailureReturned(renderForAllocationSweep, .{text.items});
}

test "open end shows a complete link with a styled label as committed text does" {
    const alloc = std.testing.allocator;
    const input = "[**a** `b`](https://x.com) c";
    const committed = try renderMode(alloc, input, false);
    defer alloc.free(committed);
    const open = try renderMode(alloc, input, true);
    defer alloc.free(open);
    try std.testing.expectEqualStrings(committed, open);
}

test "open end drops a lone trailing backslash, which would escape the next byte" {
    const alloc = std.testing.allocator;
    const out = try renderMode(alloc, "a \\", true);
    defer alloc.free(out);
    try std.testing.expectEqualStrings("a ", out);
}

test "open end keeps a double-mark closer with no opener as literal text" {
    const alloc = std.testing.allocator;
    const out = try renderMode(alloc, "word** end", true);
    defer alloc.free(out);
    try std.testing.expectEqualStrings("word** end", out);
}

fn renderCellMode(alloc: Allocator, text: []const u8, open: bool) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    var link_id: u32 = 1;
    const mode: Mode = if (open) .open_end else .committed;
    try writeTableCellInline(alloc, text, &out, false, null, &link_id, mode);
    return out.toOwnedSlice(alloc);
}

test "a table cell breaks its line at each form of <br> and keeps the rest literal" {
    const alloc = std.testing.allocator;
    const cases = [_]struct { in: []const u8, want: []const u8 }{
        .{ .in = "a<br>b", .want = "a\nb" },
        .{ .in = "a<br/>b", .want = "a\nb" },
        .{ .in = "a<br />b", .want = "a\nb" },
        .{ .in = "a<BR>b", .want = "a\nb" },
        .{ .in = "a<Br \t/>b", .want = "a\nb" },
        .{ .in = "a<br><br>b", .want = "a\n\nb" },
        .{ .in = "a\\<br>b", .want = "a<br>b" },
        .{ .in = "a<br class=\"x\">b", .want = "a<br class=\"x\">b" },
        .{ .in = "a<br/ >b", .want = "a<br/ >b" },
        .{ .in = "a</br>b", .want = "a</br>b" },
        .{ .in = "a<b>b", .want = "a<b>b" },
        .{ .in = "a<bra>b", .want = "a<bra>b" },
        .{ .in = "a &lt;br&gt; b", .want = "a <br> b" },
        .{ .in = "a<br", .want = "a<br" },
        .{ .in = "**a<br>b**", .want = ansi.bold_open ++ "a" ++ ansi.bold_close ++ "\n" ++ ansi.bold_open ++ "b" ++ ansi.bold_close },
        .{ .in = "***a<br>b***", .want = ansi.italic_open ++ ansi.bold_open ++ "a" ++ ansi.bold_close ++ ansi.italic_close ++ "\n" ++ ansi.bold_open ++ ansi.italic_open ++ "b" ++ ansi.bold_close ++ ansi.italic_close },
    };
    for (cases) |case| {
        const out = try renderCellMode(alloc, case.in, false);
        defer alloc.free(out);
        std.testing.expectEqualStrings(case.want, out) catch |err| {
            std.debug.print("input: {s}\n", .{case.in});
            return err;
        };
    }
    const code = try renderCellMode(alloc, "`a<br>b`", false);
    defer alloc.free(code);
    const code_mark = ansi.inlineCodeMark();
    const want_code = try std.mem.concat(alloc, u8, &.{ code_mark.open, "a<br>b", code_mark.close });
    defer alloc.free(want_code);
    try std.testing.expectEqualStrings(want_code, code);
    // A link label renders with table_cell off, so its <br> stays text and the link stays on one line.
    const label = try renderCellMode(alloc, "[a<br>b](https://example.com)", false);
    defer alloc.free(label);
    try std.testing.expect(std.mem.find(u8, label, "a<br>b") != null);
    try std.testing.expect(std.mem.findScalar(u8, label, payload.table_cell_line_break) == null);
}

test "a <br> outside a table cell stays literal" {
    const alloc = std.testing.allocator;
    const out = try renderMode(alloc, "a<br>b", false);
    defer alloc.free(out);
    try std.testing.expectEqualStrings("a<br>b", out);
}

test "an open table cell shows nothing of a <br> that has not ended yet" {
    const alloc = std.testing.allocator;
    for ([_][]const u8{ "one<", "one<b", "one<B", "one<br", "one<br ", "one<br /" }) |input| {
        const out = try renderCellMode(alloc, input, true);
        defer alloc.free(out);
        std.testing.expectEqualStrings("one", out) catch |err| {
            std.debug.print("input: {s}\n", .{input});
            return err;
        };
    }
    for ([_][]const u8{ "one<a", "one<bra", "one<br/x" }) |input| {
        const out = try renderCellMode(alloc, input, true);
        defer alloc.free(out);
        try std.testing.expectEqualStrings(input, out);
    }
    const ended = try renderCellMode(alloc, "one<br>two", true);
    defer alloc.free(ended);
    try std.testing.expectEqualStrings("one\ntwo", ended);
}

const max_fuzz_bytes = 256;

test "inline open end matches committed text when no open-end rule applies" {
    try std.testing.fuzz({}, fuzzInlineOpenEnd, .{
        .corpus = &(@import("fuzz_seed").slices(.{
            "",
            "**bold",
            "[a](b",
            "`code",
            "x ** y",
            "~~s",
            "snake_case *a* _b_",
            "```sh",
            "a<br>b",
            "**a<BR />b",
            "a<br",
            "see [docs](",
            "AT&amp;",
            "a``a``",
            "![",
        }) ++ @import("fuzz_corpus").inline_open_end.*),
    });
}

test "every saved input of the inline_open_end fuzz target starts with the length of the bytes it holds, within its buffer" {
    try @import("fuzz_seed").expectSavedSlicesWithin(@import("fuzz_corpus").inline_open_end, max_fuzz_bytes);
}

fn fuzzInlineOpenEnd(_: void, smith: *std.testing.Smith) !void {
    var input: [max_fuzz_bytes]u8 = undefined;
    const len = smith.slice(&input);
    try expectOpenEndProperties(std.testing.allocator, input[0..len]);
}

/// Checks the open-end promises for one line, as text and as a table cell.
/// (i) Rendering in both modes must not panic. (ii) When the committed matcher
/// leaves no opener open and no open-end rule fires, both modes render the
/// same bytes. (iii) After open-end matching, no opener keeps marks that would
/// show as text. (iv) One more character never narrows an open table cell
/// (`expectOpenCellNeverNarrows`).
fn expectOpenEndProperties(alloc: Allocator, text: []const u8) !void {
    try expectOpenCellNeverNarrows(alloc, text);
    for ([_]bool{ false, true }) |table_cell| {
        var committed_tokens: std.ArrayList(Token) = .empty;
        defer committed_tokens.deinit(alloc);
        _ = try tokenize(alloc, text, &committed_tokens, null, .committed, table_cell, null);
        const committed_left_open = try matchesLeaveOpener(alloc, committed_tokens.items, .committed);

        var open_tokens: std.ArrayList(Token) = .empty;
        defer open_tokens.deinit(alloc);
        const open_scan = try tokenize(alloc, text, &open_tokens, null, .open_end, table_cell, null);
        if (try matchesLeaveOpener(alloc, open_tokens.items, .open_end)) return error.OpenerLeftOpen;

        const committed_out = if (table_cell) try renderCellMode(alloc, text, false) else try renderMode(alloc, text, false);
        defer alloc.free(committed_out);
        const open_out = if (table_cell) try renderCellMode(alloc, text, true) else try renderMode(alloc, text, true);
        defer alloc.free(open_out);
        if (committed_left_open or open_scan.rule_fired or finalRunLeftLiteral(open_tokens.items, open_scan.end)) continue;
        try std.testing.expectEqualStrings(committed_out, open_out);
    }
}

/// A table picks its layout from the widths of its cells, so an open cell
/// that gets narrower can bring back a layout the table had left, and the
/// frame drops and comes back while the row streams. The cell is the
/// terminal-safe text that `handleModelLine` passes on, trimmed as
/// `block_render.splitCells` trims it; a pipe that is not escaped would end it.
fn expectOpenCellNeverNarrows(alloc: Allocator, text: []const u8) !void {
    var safe: std.ArrayList(u8) = .empty;
    defer safe.deinit(alloc);
    try text_utils.appendTerminalSafeText(alloc, &safe, text);
    for (safe.items, 0..) |byte, index| {
        if (byte == '|' and !tu.isEscapedPunctuationAt(safe.items, index)) return;
    }
    if (safe.items.len == 0) return;
    var last_start = safe.items.len - 1;
    while (last_start > 0 and safe.items[last_start] & 0xc0 == 0x80) last_start -= 1;
    const before = try widestOpenCellLine(alloc, safe.items[0..last_start]);
    const after = try widestOpenCellLine(alloc, safe.items);
    // The fuzz runner saves the input that fails.
    if (after < before) try std.testing.expectEqual(before, after);
}

fn widestOpenCellLine(alloc: Allocator, cell: []const u8) !usize {
    const out = try renderCellMode(alloc, std.mem.trim(u8, cell, " \t"), true);
    defer alloc.free(out);
    var widest: usize = 0;
    var lines = std.mem.splitScalar(u8, out, payload.table_cell_line_break);
    while (lines.next()) |line| widest = @max(widest, display_width.visibleWidthIgnoringAnsi(line));
    return widest;
}

test "open table cell never narrows when a space-padded code span closes" {
    const cases = [_][]const u8{
        "` a `",
        "prefix ` a `",
        "`` a ``",
        "`` a  ``",
        "``  ` ``",
        "```  ` ` ```",
    };
    for (cases) |full| {
        var prev: usize = 0;
        for (1..full.len + 1) |prefix_len| {
            try expectOpenCellNeverNarrows(std.testing.allocator, full[0..prefix_len]);
            const width = try widestOpenCellLine(std.testing.allocator, full[0..prefix_len]);
            try std.testing.expect(width >= prev);
            prev = width;
        }
    }
}

test "the decided part of an open line shows as the line does when it ends there" {
    try std.testing.fuzz({}, fuzzDecidedOpenLength, .{
        .corpus = &(@import("fuzz_seed").slices(.{
            "",
            "two words",
            "*a b*~~c d~~*e f*~~open",
            "a \\[see https://fx.sh ](bad) x",
            "[see https://fx.sh more](x y z) and",
            "See [docs](https://fx.sh \"a) b\") now",
            "See [docs](<https://fx.sh/a b>) now",
            "See [^a **b] text",
            "A \u{1F468}\u{200D}\u{1F469} \u{304B}\u{3099}\u{304D}",
        }) ++ @import("fuzz_corpus").decided_open_length.*),
    });
}

test "every saved input of the decided_open_length fuzz target starts with the length of the bytes it holds, within its buffer" {
    try @import("fuzz_seed").expectSavedSlicesWithin(@import("fuzz_corpus").decided_open_length, max_fuzz_bytes);
}

fn fuzzDecidedOpenLength(_: void, smith: *std.testing.Smith) !void {
    var input: [max_fuzz_bytes]u8 = undefined;
    const len = smith.slice(&input);
    // fx renders a line only as the terminal-safe copy that
    // `handleModelLine` makes, so no raw control byte reaches this file.
    // Rendered raw, an ESC would join the byte after it.
    var shown_line: std.ArrayList(u8) = .empty;
    defer shown_line.deinit(std.testing.allocator);
    try text_utils.appendTerminalSafeText(std.testing.allocator, &shown_line, input[0..len]);
    try expectDecidedIsShownPrefix(std.testing.allocator, shown_line.items);
}

/// The decided part of an open line shows the same text as the whole line
/// does if it ends now, which is one way the stream can go on, and finding
/// it reads the line at most twice.
fn expectDecidedIsShownPrefix(alloc: Allocator, text: []const u8) !void {
    tokenized_bytes_for_test = 0;
    const decided = try decidedOpenLength(alloc, text);
    if (decided > text.len) return error.DecidedPastEnd;
    if (tokenized_bytes_for_test > 2 * text.len) return error.DecidedReadsTooMuch;
    // Every committed line renders with a footnote sink, so these do too.
    const shown = try renderWithNotes(alloc, text[0..decided]);
    defer alloc.free(shown);
    const final = try renderWithNotes(alloc, text);
    defer alloc.free(final);
    var shown_text: std.ArrayList(u8) = .empty;
    defer shown_text.deinit(alloc);
    var final_text: std.ArrayList(u8) = .empty;
    defer final_text.deinit(alloc);
    try appendWithoutEscapes(alloc, &shown_text, shown);
    try appendWithoutEscapes(alloc, &final_text, final);
    if (!std.mem.startsWith(u8, final_text.items, shown_text.items)) return error.DecidedTextChanges;
}

fn renderWithNotes(alloc: Allocator, text: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    var link_id: u32 = 1;
    var no_note: u8 = 0;
    const any_note = anyNoteSink(&no_note);
    try writeInline(alloc, text, &out, &any_note, &link_id, .committed);
    return out.toOwnedSlice(alloc);
}

fn appendWithoutEscapes(alloc: Allocator, out: *std.ArrayList(u8), display: []const u8) !void {
    var i: usize = 0;
    while (i < display.len) {
        if (display[i] == 0x1b) {
            i = @max(display_width.ansiSequenceEnd(display, i), i + 1);
            continue;
        }
        try out.append(alloc, display[i]);
        i += 1;
    }
}

/// Runs the delimiter matcher on `tokens` and reports whether an opener keeps unspent marks.
fn matchesLeaveOpener(alloc: Allocator, tokens: []Token, mode: Mode) !bool {
    var matches: std.ArrayList(Match) = .empty;
    defer matches.deinit(alloc);
    var end_closes: std.ArrayList(u32) = .empty;
    defer end_closes.deinit(alloc);
    try matchDelimiters(alloc, tokens, &matches, &end_closes, mode);
    return firstUnpairedOpener(tokens) != null;
}

fn finalRunLeftLiteral(tokens: []const Token, end: usize) bool {
    for (tokens) |token| switch (token) {
        .delimiter => |delimiter| if (delimiter.start + delimiter.orig_len == end and delimiter.remaining > 0) return true,
        else => {},
    };
    return false;
}
