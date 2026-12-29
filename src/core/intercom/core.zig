//! Shared pure state, deterministic session handles, and target resolution for
//! Intercom (`std`-only, zero `std.c`).
//!
//! Handles are derived from `SHA-256("fx-session-handle-v1\x00" ++ id)` into
//! two frozen 256-word flat `\x00`-delimited `.rodata` tables (zero pointer
//! relocations, 3239 bytes total): `adj[d[0]]-noun[d[1]]` (`<= 15` bytes),
//! or `adj[d[0]]-noun[d[1]].<hex(d[2..4])>` (`<= 20` bytes) on collision.

const std = @import("std");
const contact = @import("contact.zig");
const sys = @import("sys.zig");

/// Maximum bytes in a disambiguated handle (`7 + 1 + 7 + 1 + 4 = 20`, padded to 22).
pub const max_handle_bytes = 22;
const handle_domain = "fx-session-handle-v1\x00";
const word_count = 256;

const adjectives_raw: []const u8 =
    "able\x00abound\x00accord\x00active\x00acute\x00adept\x00agile\x00airy\x00" ++
    "akin\x00alert\x00aloha\x00alpine\x00amber\x00ample\x00apt\x00arid\x00" ++
    "astral\x00auburn\x00august\x00balmy\x00banded\x00barium\x00basic\x00beige\x00" ++
    "bliss\x00blond\x00bold\x00braid\x00brave\x00breezy\x00bright\x00brisk\x00" ++
    "calm\x00candid\x00carved\x00chalky\x00cheery\x00chief\x00chill\x00civic\x00" ++
    "civil\x00classy\x00clean\x00clever\x00cloudy\x00cobalt\x00daily\x00dainty\x00" ++
    "dapper\x00daring\x00deft\x00dense\x00dewy\x00direct\x00distant\x00double\x00" ++
    "downy\x00dusky\x00eager\x00early\x00earthy\x00easy\x00ebony\x00elated\x00" ++
    "elder\x00emerald\x00equal\x00even\x00exact\x00fabled\x00faint\x00fair\x00" ++
    "fancy\x00ferny\x00festive\x00fine\x00firm\x00first\x00flaxen\x00fleet\x00" ++
    "fluent\x00fond\x00fresh\x00gentle\x00giddy\x00gilded\x00glad\x00glassy\x00" ++
    "gleam\x00glossy\x00golden\x00good\x00grand\x00green\x00gusty\x00hale\x00" ++
    "handy\x00happy\x00hardy\x00hazy\x00hearty\x00hefty\x00high\x00hilly\x00" ++
    "humble\x00icy\x00ideal\x00indigo\x00inky\x00inner\x00ivory\x00jade\x00" ++
    "jaunty\x00jazzy\x00jolly\x00jovial\x00joyful\x00juicy\x00just\x00keen\x00" ++
    "khaki\x00kind\x00kindly\x00kingly\x00knitted\x00lanky\x00lapis\x00large\x00" ++
    "leafy\x00lean\x00lemony\x00level\x00light\x00lilac\x00lithe\x00lively\x00" ++
    "lofty\x00magic\x00marine\x00mauve\x00mellow\x00merry\x00mild\x00minty\x00" ++
    "misty\x00modern\x00modest\x00mossy\x00narrow\x00native\x00neat\x00neon\x00" ++
    "nimble\x00noble\x00nordic\x00north\x00novel\x00nylon\x00oaken\x00ochre\x00" ++
    "opal\x00open\x00orange\x00ornate\x00outer\x00pale\x00pastel\x00peachy\x00" ++
    "pearly\x00peppy\x00perky\x00petite\x00piney\x00pink\x00placid\x00plain\x00" ++
    "plush\x00polar\x00prime\x00quaint\x00quartz\x00quick\x00quiet\x00radiant\x00" ++
    "rapid\x00rare\x00ready\x00regal\x00rich\x00rosy\x00round\x00royal\x00" ++
    "russet\x00sage\x00salty\x00sandy\x00satin\x00savory\x00scarlet\x00scenic\x00" ++
    "serene\x00sharp\x00shiny\x00silky\x00silver\x00simple\x00sleek\x00smart\x00" ++
    "smooth\x00snappy\x00snowy\x00tall\x00tame\x00tangy\x00tawny\x00teal\x00" ++
    "tender\x00terse\x00tidy\x00timely\x00tiny\x00toasty\x00trim\x00tufted\x00" ++
    "ultra\x00umber\x00upbeat\x00urban\x00valid\x00velvet\x00verdant\x00violet\x00" ++
    "vivid\x00vocal\x00warm\x00wavy\x00waxy\x00wealthy\x00west\x00wheaten\x00" ++
    "white\x00whole\x00wide\x00wild\x00windy\x00wise\x00witty\x00wooded\x00" ++
    "yellow\x00yonder\x00young\x00youth\x00zany\x00zealous\x00zesty\x00zippy\x00";

const nouns_raw: []const u8 =
    "acorn\x00agate\x00alder\x00almond\x00alpaca\x00anchor\x00anise\x00antler\x00" ++
    "anvil\x00apple\x00apricot\x00arbor\x00arch\x00aspen\x00aster\x00atlas\x00" ++
    "atoll\x00badge\x00badger\x00baker\x00bamboo\x00banjo\x00banner\x00banyan\x00" ++
    "barge\x00barley\x00barrel\x00basin\x00basket\x00beacon\x00beaker\x00beech\x00" ++
    "beetle\x00belfry\x00bell\x00bench\x00berry\x00berth\x00bison\x00bloom\x00" ++
    "brook\x00cabin\x00cactus\x00cairn\x00canary\x00candle\x00canopy\x00canyon\x00" ++
    "cedar\x00chalet\x00chime\x00clover\x00coral\x00dahlia\x00daisy\x00dancer\x00" ++
    "delta\x00desert\x00diadem\x00dinghy\x00dolphin\x00dome\x00dove\x00dragon\x00" ++
    "dune\x00eagle\x00easel\x00eddy\x00egret\x00eider\x00elm\x00emu\x00" ++
    "estuary\x00falcon\x00fathom\x00fawn\x00fennel\x00ferret\x00ferry\x00fiddle\x00" ++
    "field\x00fig\x00finch\x00fjord\x00flute\x00galaxy\x00garden\x00garnet\x00" ++
    "gazelle\x00gecko\x00geyser\x00glacier\x00glade\x00gopher\x00granite\x00grove\x00" ++
    "gull\x00harbor\x00harvest\x00hawk\x00heath\x00heron\x00hill\x00hollow\x00" ++
    "horizon\x00hornet\x00husky\x00hyssop\x00ibex\x00ibis\x00icicle\x00iguana\x00" ++
    "inlet\x00island\x00jackal\x00jaguar\x00jasper\x00jay\x00jetty\x00jigsaw\x00" ++
    "juniper\x00juror\x00kayak\x00kelp\x00kernel\x00kestrel\x00kettle\x00kite\x00" ++
    "kiwi\x00knoll\x00koala\x00lagoon\x00lantern\x00larch\x00lark\x00laurel\x00" ++
    "lemon\x00lemur\x00lichen\x00lily\x00linden\x00linnet\x00lotus\x00magpie\x00" ++
    "manta\x00marble\x00marmot\x00marsh\x00marten\x00meadow\x00melon\x00mesa\x00" ++
    "minnow\x00muffin\x00myrtle\x00narwhal\x00nectar\x00needle\x00nettle\x00newt\x00" ++
    "nickel\x00noodle\x00nutmeg\x00oasis\x00oat\x00ocelot\x00onion\x00onyx\x00" ++
    "orchid\x00oriole\x00osprey\x00otter\x00paddle\x00pagoda\x00palm\x00panda\x00" ++
    "panel\x00papaya\x00parrot\x00pebble\x00pelican\x00peony\x00pepper\x00perch\x00" ++
    "petal\x00puffin\x00quail\x00quarry\x00quince\x00quiver\x00rabbit\x00radish\x00" ++
    "raptor\x00raven\x00redwood\x00reef\x00ribbon\x00ridge\x00river\x00robin\x00" ++
    "rowan\x00ruby\x00saffron\x00salmon\x00sandal\x00sequoia\x00sesame\x00shell\x00" ++
    "shrew\x00sorrel\x00sparrow\x00spruce\x00star\x00summit\x00swift\x00teacup\x00" ++
    "tern\x00thistle\x00thread\x00thyme\x00tiger\x00timber\x00topaz\x00toucan\x00" ++
    "tulip\x00ukulele\x00updraft\x00urchin\x00utensil\x00valley\x00vanilla\x00verbena\x00" ++
    "vervet\x00vessel\x00vireo\x00vortex\x00voyage\x00waffle\x00wagon\x00walnut\x00" ++
    "walrus\x00warbler\x00weasel\x00whale\x00wheat\x00willow\x00wombat\x00wren\x00" ++
    "yak\x00yarrow\x00yew\x00yucca\x00zebra\x00zephyr\x00zinnia\x00zircon\x00";

/// Returns the `index`-th `\x00`-delimited word from a flat table.
fn wordAt(comptime table: []const u8, index: u8) []const u8 {
    var cur: usize = 0;
    var start: usize = 0;
    var i: usize = 0;
    while (i < table.len) : (i += 1) {
        if (table[i] == 0) {
            if (cur == index) return table[start..i];
            cur += 1;
            start = i + 1;
        }
    }
    unreachable;
}

/// Returns the `SHA-256("fx-session-handle-v1\x00" ++ session_id)` digest.
fn handleDigest(session_id: []const u8) [32]u8 {
    var hasher = std.crypto.hash.sha2.Sha256.init(.{});
    hasher.update(handle_domain);
    hasher.update(session_id);
    var digest: [32]u8 = undefined;
    hasher.final(&digest);
    return digest;
}

/// Whether two non-empty session ids map to the same base `adj-noun` handle.
pub fn sameBaseHandle(a: []const u8, b: []const u8) bool {
    if (a.len == 0 or b.len == 0) return false;
    const da = handleDigest(a);
    const db = handleDigest(b);
    return da[0] == db[0] and da[1] == db[1];
}

/// Formats `session_id`'s deterministic handle into `buf`. When
/// `disambiguate` is true, appends `.<hex(digest[2..4])>`.
pub fn formatHandle(session_id: []const u8, disambiguate: bool, buf: []u8) ?[]const u8 {
    if (session_id.len == 0) return null;
    const d = handleDigest(session_id);
    const a = wordAt(adjectives_raw, d[0]);
    const n = wordAt(nouns_raw, d[1]);
    if (!disambiguate) {
        return std.mem.print(buf, "{s}-{s}", .{ a, n }) catch null;
    }
    const suffix = std.fmt.bytesToHex(d[2..4].*, .lower);
    return std.mem.print(buf, "{s}-{s}.{s}", .{ a, n, suffix }) catch null;
}

const TargetQuery = union(enum) {
    id: []const u8,
    handle: []const u8,
};

pub const ResolveResult = union(enum) {
    match: *const contact.Contact,
    not_found,
    ambiguous: usize,
    incomplete,
};

/// Fail-closed target resolver over a `contacts.Scan` snapshot. Uses an
/// explicit `TargetQuery` so an attacker-chosen session id cannot shadow a
/// handle lookup. Fails with `.incomplete` when the scan is truncated or has
/// unreadable entries (before handle resolution). Handle matching strips an
/// optional leading `@`, compares ASCII case-insensitively, and copies up to
/// `out.len` matching contacts on `.ambiguous`.
pub fn resolveTarget(
    found: []const contact.Contact,
    truncated: bool,
    unreadable_len: usize,
    self_id: ?[]const u8,
    query: TargetQuery,
    out: []*const contact.Contact,
) ResolveResult {
    switch (query) {
        .id => |raw| {
            if (raw.len == 0) return .not_found;
            if (self_id) |own| if (std.mem.eql(u8, own, raw)) return .not_found;
            for (found) |*entry| {
                if (self_id) |own| if (std.mem.eql(u8, own, entry.id)) continue;
                if (std.mem.eql(u8, entry.id, raw)) return .{ .match = entry };
            }
            return if (truncated or unreadable_len > 0) .incomplete else .not_found;
        },
        .handle => |raw| {
            const trimmed = if (std.mem.startsWith(u8, raw, "@")) raw[1..] else raw;
            if (trimmed.len == 0) return .not_found;
            if (truncated or unreadable_len > 0) return .incomplete;
            var count: usize = 0;
            var first: ?*const contact.Contact = null;
            var buf: [max_handle_bytes]u8 = undefined;
            const has_dot = std.mem.findScalar(u8, trimmed, '.') != null;
            for (found) |*entry| {
                if (self_id) |own| if (std.mem.eql(u8, own, entry.id)) continue;
                const label = formatHandle(entry.id, has_dot, &buf) orelse continue;
                if (!std.ascii.eqlIgnoreCase(label, trimmed)) continue;
                if (count < out.len) out[count] = entry;
                if (first == null) first = entry;
                count += 1;
            }
            return switch (count) {
                0 => .not_found,
                1 => .{ .match = first.? },
                else => .{ .ambiguous = count },
            };
        },
    }
}

/// Whether `title` is non-empty and not the default `"Untitled session"`
/// placeholder (ASCII case-insensitively) after trimming ASCII whitespace.
pub fn isUsableTitle(title: []const u8) bool {
    const trimmed = std.mem.trim(u8, title, " \t\r\n");
    return trimmed.len > 0 and !std.ascii.eqlIgnoreCase(trimmed, "Untitled session");
}

/// Fail-closed title resolver over a `contacts.Scan` snapshot. Strips an
/// optional leading `@` and matching surrounding `"` quotes, trims ASCII
/// whitespace, ignores `self_id` and unusable titles, and matches ASCII
/// case-insensitively. Returns `.incomplete` when `truncated` or
/// `unreadable_len > 0` after rejecting empty queries as `.not_found`, and
/// copies up to `out.len` matching contacts.
fn resolveByTitle(
    found: []const contact.Contact,
    truncated: bool,
    unreadable_len: usize,
    self_id: ?[]const u8,
    raw: []const u8,
    out: []*const contact.Contact,
) ResolveResult {
    const trimmed = normalizeTargetQuery(raw);
    if (trimmed.len == 0) return .not_found;
    if (truncated or unreadable_len > 0) return .incomplete;
    var count: usize = 0;
    var first: ?*const contact.Contact = null;
    for (found) |*entry| {
        if (self_id) |own| if (std.mem.eql(u8, own, entry.id)) continue;
        if (!isUsableTitle(entry.title)) continue;
        if (!titlesMatchNormalized(entry.title, trimmed)) continue;
        if (count < out.len) out[count] = entry;
        if (first == null) first = entry;
        count += 1;
    }
    return switch (count) {
        0 => .not_found,
        1 => .{ .match = first.? },
        else => .{ .ambiguous = count },
    };
}

fn validUtf8Width(bytes: []const u8) ?u3 {
    const width = std.unicode.utf8ByteSequenceLength(bytes[0]) catch return null;
    if (width > bytes.len) return null;
    _ = switch (width) {
        1 => @as(u21, bytes[0]),
        2 => std.unicode.utf8Decode2(bytes[0..2].*) catch return null,
        3 => std.unicode.utf8Decode3(bytes[0..3].*) catch return null,
        4 => std.unicode.utf8Decode4(bytes[0..4].*) catch return null,
        else => return null,
    };
    return width;
}

/// Strips a leading `@`, one matching pair of `"..."` quotes, and surrounding
/// ASCII whitespace so title, handle, and id lookups share one normalized query.
pub fn normalizeTargetQuery(raw: []const u8) []const u8 {
    var q = std.mem.trim(u8, raw, " \t\r\n");
    if (std.mem.startsWith(u8, q, "@")) q = q[1..];
    if (q.len >= 2 and q[0] == '"' and q[q.len - 1] == '"') {
        q = q[1 .. q.len - 1];
    }
    return std.mem.trim(u8, q, " \t\r\n");
}

/// Case-insensitive comparison after `normalizeTargetQuery` and collapsing
/// interior ASCII whitespace runs to a single `' '`, matching `formatMentionToken`.
pub fn titlesMatchNormalized(a_raw: []const u8, b_raw: []const u8) bool {
    const a = normalizeTargetQuery(a_raw);
    const b = normalizeTargetQuery(b_raw);
    var i: usize = 0;
    var j: usize = 0;
    while (i < a.len and j < b.len) {
        const a_ws = std.ascii.isWhitespace(a[i]);
        const b_ws = std.ascii.isWhitespace(b[j]);
        if (a_ws or b_ws) {
            if (!a_ws or !b_ws) return false;
            while (i < a.len and std.ascii.isWhitespace(a[i])) i += 1;
            while (j < b.len and std.ascii.isWhitespace(b[j])) j += 1;
            continue;
        }
        if (std.ascii.toLower(a[i]) != std.ascii.toLower(b[j])) return false;
        i += 1;
        j += 1;
    }
    return i == a.len and j == b.len;
}

/// Evaluates both `resolveByTitle` and `resolveTarget(.handle)` using one
/// normalized query so a mutable session title can never shadow another
/// session's deterministic handle (including quoted or whitespace-padded inputs).
/// Returns `.match` only when a single unique session matches across both
/// lookups; distinct matches fail closed with `.ambiguous`.
pub fn resolveByTitleOrHandle(
    found: []const contact.Contact,
    truncated: bool,
    unreadable_len: usize,
    self_id: ?[]const u8,
    raw: []const u8,
    out: []*const contact.Contact,
) ResolveResult {
    const query = normalizeTargetQuery(raw);
    var title_buf: [16]*const contact.Contact = undefined;
    var handle_buf: [16]*const contact.Contact = undefined;
    const by_title = resolveByTitle(found, truncated, unreadable_len, self_id, query, &title_buf);
    const by_handle = resolveTarget(found, truncated, unreadable_len, self_id, .{ .handle = query }, &handle_buf);
    if (by_title == .incomplete or by_handle == .incomplete) return .incomplete;
    if (by_title == .not_found and by_handle == .not_found) return .not_found;
    if (by_title == .not_found) {
        switch (by_handle) {
            .match => |m| return .{ .match = m },
            .ambiguous => |n| {
                const k = @min(n, @min(handle_buf.len, out.len));
                @memcpy(out[0..k], handle_buf[0..k]);
                return .{ .ambiguous = n };
            },
            else => unreachable,
        }
    }
    if (by_handle == .not_found) {
        switch (by_title) {
            .match => |m| return .{ .match = m },
            .ambiguous => |n| {
                const k = @min(n, @min(title_buf.len, out.len));
                @memcpy(out[0..k], title_buf[0..k]);
                return .{ .ambiguous = n };
            },
            else => unreachable,
        }
    }
    if (by_title == .match and by_handle == .match and std.mem.eql(u8, by_title.match.id, by_handle.match.id)) {
        return .{ .match = by_handle.match };
    }
    var written: usize = 0;
    var total_distinct: usize = 0;
    const t_count: usize = switch (by_title) {
        .match => 1,
        .ambiguous => |n| @min(n, title_buf.len),
        else => 0,
    };
    const h_count: usize = switch (by_handle) {
        .match => 1,
        .ambiguous => |n| @min(n, handle_buf.len),
        else => 0,
    };
    const t_slice: []const *const contact.Contact = if (by_title == .match) &.{by_title.match} else title_buf[0..t_count];
    const h_slice: []const *const contact.Contact = if (by_handle == .match) &.{by_handle.match} else handle_buf[0..h_count];
    var seen_buf: [32]*const contact.Contact = undefined;
    for (t_slice) |entry| {
        if (total_distinct < seen_buf.len) seen_buf[total_distinct] = entry;
        if (written < out.len) {
            out[written] = entry;
            written += 1;
        }
        total_distinct += 1;
    }
    outer: for (h_slice) |entry| {
        const cap = @min(total_distinct, seen_buf.len);
        for (seen_buf[0..cap]) |prev| {
            if (std.mem.eql(u8, prev.id, entry.id)) continue :outer;
        }
        if (total_distinct < seen_buf.len) seen_buf[total_distinct] = entry;
        if (written < out.len) {
            out[written] = entry;
            written += 1;
        }
        total_distinct += 1;
    }
    return .{ .ambiguous = @max(total_distinct, 2) };
}

/// Formats a sanitized, single-line excerpt of `title` into `buf` (capped at
/// `@min(max_bytes, buf.len)`). Collapses ASCII whitespace runs to `' '`, drops
/// control bytes (`< 0x20` or `0x7f`), `"`, `\`, `<`, `>`, and invalid UTF-8
/// bytes, and trims surrounding spaces. Truncates on a UTF-8 codepoint boundary
/// with `"…"` (trimming any trailing space before it) when the cap is at least
/// 4 bytes, or without `"…"` otherwise. Returns `null` when `title` is unusable
/// or empty after sanitization.
pub fn formatTitleExcerpt(title: []const u8, max_bytes: usize, buf: []u8) ?[]const u8 {
    if (!isUsableTitle(title)) return null;
    const ellipsis = "…";
    const cap = @min(max_bytes, buf.len);
    const has_ellipsis_room = cap >= ellipsis.len + 1;
    const prefix_cap = if (has_ellipsis_room) cap - ellipsis.len else 0;
    var len: usize = 0;
    var prefix_len: usize = 0;
    var seen_any = false;
    var pending_space = false;
    var overflow = false;
    var i: usize = 0;
    while (i < title.len) {
        const byte = title[i];
        if (std.ascii.isWhitespace(byte)) {
            pending_space = true;
            i += 1;
            continue;
        }
        if (byte < 0x20 or byte == 0x7f or byte == '"' or byte == '\\' or byte == '<' or byte == '>') {
            i += 1;
            continue;
        }
        const width: usize = if (byte < 0x80) 1 else (validUtf8Width(title[i..]) orelse {
            i += 1;
            continue;
        });
        const seq = title[i..][0..width];
        i += width;
        const need_space = seen_any and pending_space;
        pending_space = false;
        seen_any = true;
        const extra: usize = if (need_space) 1 else 0;
        if (extra + width > cap - len) {
            overflow = true;
            break;
        }
        if (need_space) {
            buf[len] = ' ';
            len += 1;
            if (len <= prefix_cap) prefix_len = len;
        }
        @memcpy(buf[len..][0..width], seq);
        len += width;
        if (len <= prefix_cap) prefix_len = len;
    }
    if (!seen_any or len == 0) return null;
    if (!overflow or !has_ellipsis_room) return buf[0..len];
    var kept = prefix_len;
    while (kept > 0 and buf[kept - 1] == ' ') kept -= 1;
    @memcpy(buf[kept..][0..ellipsis.len], ellipsis);
    return buf[0 .. kept + ellipsis.len];
}

/// Last-observed chat fields for one offered session slot. Comparing against
/// `RecordState` avoids re-serializing and hashing an unchanged contact on
/// every main-loop tick.
pub const RecordState = struct {
    title_hash: [32]u8 = @splat(0),
    title_len: u16 = 0,
    mode_hash: u64 = 0,
    doorbell_hash: u64 = 0,
    doorbell_len: u8 = 0,
    has_doorbell: bool = false,
    state: contact.State = .idle,
    blocked: ?contact.Blocked = null,
    activity_ms: i64 = 0,
    initialized: bool = false,
    dirty: bool = true,

    /// Updates `self` from the current chat snapshot. Marks `dirty = true`
    /// whenever any field changes, refreshing `activity_ms` on title, mode,
    /// state, or blocked changes (not doorbell-only updates).
    pub fn update(
        self: *RecordState,
        title: []const u8,
        mode: []const u8,
        state: contact.State,
        blocked: ?contact.Blocked,
        doorbell: ?[]const u8,
        now_ms: i64,
    ) void {
        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(title, &digest, .{});
        const mode_hash = std.hash.Wyhash.hash(0, mode);
        const len: u16 = @intCast(@min(title.len, contact.max_title_bytes));
        const has_db = doorbell != null;
        const db_slice = doorbell orelse "";
        const db_len: u8 = @intCast(@min(db_slice.len, contact.max_doorbell_bytes));
        const db_hash = if (has_db) std.hash.Wyhash.hash(0, db_slice[0..db_len]) else 0;
        const content_changed = !self.initialized or
            self.title_len != len or
            self.mode_hash != mode_hash or
            self.state != state or
            self.blocked != blocked or
            !std.mem.eql(u8, &self.title_hash, &digest);
        const doorbell_changed = self.has_doorbell != has_db or
            self.doorbell_len != db_len or
            self.doorbell_hash != db_hash;
        if (!content_changed and !doorbell_changed) return;
        self.title_hash = digest;
        self.title_len = len;
        self.mode_hash = mode_hash;
        self.doorbell_hash = db_hash;
        self.doorbell_len = db_len;
        self.has_doorbell = has_db;
        self.state = state;
        self.blocked = blocked;
        if (content_changed) self.activity_ms = now_ms;
        self.initialized = true;
        self.dirty = true;
    }
};

/// Maximum symmetric (`sent + recv`) messages per `peer_id` between local user turns.
pub const max_pair_messages: u16 = 12;
pub const max_hop: u8 = 16;
/// Refill interval per message token (`6/min`).
pub const rate_refill_ms: u32 = 10_000;
/// Token bucket burst capacity (4 messages).
const rate_burst_ms: u32 = 40_000;
const dedup_capacity: usize = 256;
const lru_capacity: usize = 256;

const peer_key_domain = "fx-intercom-peer-key-v1\x00";

/// Permission trust class of a peer. Unknown mode strings fail closed (`null`).
pub const PeerClass = enum {
    prompting,
    full_access,

    pub fn classifyMode(raw: []const u8) ?PeerClass {
        if (std.mem.eql(u8, raw, "ask") or std.mem.eql(u8, raw, "auto")) return .prompting;
        if (std.mem.eql(u8, raw, "full-access")) return .full_access;
        return null;
    }

    /// Effective sender class combining the message's `from_mode` and the live
    /// `Contact.mode`. Fails closed (`null`) if either is unknown or they
    /// disagree, so neither direction crosses classes silently (`RULES.md` S1).
    pub fn effectiveSender(from_class: ?PeerClass, contact_class: ?PeerClass) ?PeerClass {
        const claimed = from_class orelse return null;
        const live = contact_class orelse return null;
        if (claimed != live) return null;
        return claimed;
    }

    /// User-facing label for a permission mode string (`full access`, never `yolo`).
    pub fn modeUiLabel(raw: []const u8) []const u8 {
        if (std.mem.eql(u8, raw, "ask")) return "ask";
        if (std.mem.eql(u8, raw, "auto")) return "auto";
        if (std.mem.eql(u8, raw, "full-access") or
            std.mem.eql(u8, raw, "full access") or
            std.mem.eql(u8, raw, "yolo")) return "full access";
        return "unknown";
    }
};

/// Why an inbound peer message was held pending explicit user approval.
pub const HoldReason = enum {
    cross_class,
    untrusted_folder,
};

/// Maximum ephemeral cross-class/untrusted-folder sender grants per session.
const max_peer_grants: usize = 64;

const PeerGrant = struct {
    sender_id: [contact.max_id_bytes]u8 = undefined,
    sender_len: u8 = 0,
    sender_started_ms: i64 = 0,
    sender_class: PeerClass = .prompting,
    recipient_class: PeerClass = .prompting,
    seq: u64 = 0,

    fn senderId(self: *const PeerGrant) []const u8 {
        return self.sender_id[0..@min(@as(usize, self.sender_len), contact.max_id_bytes)];
    }
};

/// Fixed-capacity set of ephemeral session-scoped peer grants keyed by
/// `(sender_id, sender_started_ms, sender_class, recipient_class)`. Allocate
/// lazily per offered session. Never accepts or matches `"cli"`.
pub const PeerGrantSet = struct {
    entries: [max_peer_grants]PeerGrant = undefined,
    len: u8 = 0,
    next_seq: u64 = 1,

    pub fn contains(
        self: *const PeerGrantSet,
        sender_id: []const u8,
        sender_started_ms: i64,
        sender_class: PeerClass,
        recipient_class: PeerClass,
    ) bool {
        if (sender_id.len == 0 or std.mem.eql(u8, sender_id, "cli")) return false;
        const n = self.count();
        for (self.entries[0..n]) |*entry| {
            if (entry.sender_started_ms == sender_started_ms and
                entry.sender_class == sender_class and
                entry.recipient_class == recipient_class and
                std.mem.eql(u8, entry.senderId(), sender_id))
            {
                return true;
            }
        }
        return false;
    }

    /// Inserts or refreshes a grant. Rejects `"cli"`, invalid IDs, and negative
    /// launch timestamps. Evicts the oldest entry when full.
    pub fn insert(
        self: *PeerGrantSet,
        sender_id: []const u8,
        sender_started_ms: i64,
        sender_class: PeerClass,
        recipient_class: PeerClass,
    ) bool {
        if (!contact.validId(sender_id) or std.mem.eql(u8, sender_id, "cli")) return false;
        if (sender_started_ms < 0) return false;
        const seq = self.next_seq;
        self.next_seq +|= 1;
        const n = self.count();
        for (self.entries[0..n]) |*entry| {
            if (entry.sender_started_ms == sender_started_ms and
                entry.sender_class == sender_class and
                entry.recipient_class == recipient_class and
                std.mem.eql(u8, entry.senderId(), sender_id))
            {
                entry.seq = seq;
                return true;
            }
        }
        const idx: usize = if (n < max_peer_grants) blk: {
            self.len = @intCast(n + 1);
            break :blk n;
        } else self.oldestIndex();
        var item: PeerGrant = .{
            .sender_len = @intCast(sender_id.len),
            .sender_started_ms = sender_started_ms,
            .sender_class = sender_class,
            .recipient_class = recipient_class,
            .seq = seq,
        };
        @memcpy(item.sender_id[0..sender_id.len], sender_id);
        self.entries[idx] = item;
        return true;
    }

    pub fn count(self: *const PeerGrantSet) usize {
        return @min(@as(usize, self.len), max_peer_grants);
    }

    fn oldestIndex(self: *const PeerGrantSet) usize {
        var victim: usize = 0;
        var oldest = self.entries[0].seq;
        for (self.entries[1..max_peer_grants], 1..) |entry, i| {
            if (entry.seq < oldest) {
                oldest = entry.seq;
                victim = i;
            }
        }
        return victim;
    }
};

/// Canonical rejection reason for an inbound peer message.
pub const RejectReason = enum {
    peer_muted,
    invalid,
    hop_limit,
    cross_class,
    untrusted_folder,
    pair_cap,
    rate_limited,
    queue_full,

    /// Snake-case wire label (`<= 32` bytes, `[a-z0-9_]`), matching `AckRecord.reason`.
    pub fn label(self: RejectReason) []const u8 {
        return @tagName(self);
    }

    pub fn ackStatus(self: RejectReason) enum { denied, rejected } {
        return switch (self) {
            .cross_class, .untrusted_folder => .denied,
            else => .rejected,
        };
    }
};

/// Fixed-capacity ring buffer of recently observed 128-bit message IDs.
pub const DedupRing = struct {
    entries: [dedup_capacity][16]u8 = undefined,
    len: u16 = 0,
    cursor: u8 = 0,

    comptime {
        if (dedup_capacity != 256) @compileError("DedupRing.cursor wraps modulo 256");
    }

    /// Parses exactly 32 lowercase hexadecimal characters into 16 raw bytes.
    pub fn parseHex16(hex32: []const u8) ?[16]u8 {
        if (hex32.len != 32) return null;
        for (hex32) |c| if (!isLowerHex(c)) return null;
        var out: [16]u8 = undefined;
        _ = std.fmt.hexToBytes(&out, hex32) catch return null;
        return out;
    }

    pub fn contains(self: *const DedupRing, id: [16]u8) bool {
        const count = @min(@as(usize, self.len), dedup_capacity);
        for (self.entries[0..count]) |entry| {
            if (std.mem.eql(u8, &entry, &id)) return true;
        }
        return false;
    }

    /// Inserts `id`, wrapping modulo `dedup_capacity`. No-op if already present.
    pub fn insert(self: *DedupRing, id: [16]u8) void {
        if (self.contains(id)) return;
        self.entries[self.cursor] = id;
        self.cursor +%= 1;
        if (self.len < dedup_capacity) self.len += 1;
    }
};

fn hashPeerKey(peer_id: []const u8) [16]u8 {
    var hasher = std.crypto.hash.sha2.Sha256.init(.{});
    hasher.update(peer_key_domain);
    hasher.update(peer_id);
    var digest: [32]u8 = undefined;
    hasher.final(&digest);
    return digest[0..16].*;
}

const RateDecision = union(enum) {
    allowed,
    limited: u32,
};

fn lruVictimIndex(comptime T: type, entries: []const T) usize {
    std.debug.assert(entries.len > 0);
    var victim: usize = 0;
    var oldest_seq = entries[0].seq;
    for (entries[1..], 1..) |*entry, i| {
        if (entry.seq < oldest_seq) {
            oldest_seq = entry.seq;
            victim = i;
        }
    }
    return victim;
}

const RateEntry = struct {
    key: [16]u8,
    last_ms: i64,
    seq: u64,
    tokens_ms: u32,
};

const RateLimiter = struct {
    entries: [lru_capacity]RateEntry = undefined,
    len: u16 = 0,
    next_seq: u64 = 1,

    fn findIndex(self: *const RateLimiter, key: [16]u8) ?usize {
        const count = @min(@as(usize, self.len), lru_capacity);
        for (self.entries[0..count], 0..) |entry, i| {
            if (std.mem.eql(u8, &entry.key, &key)) return i;
        }
        return null;
    }

    fn refilledTokens(entry: RateEntry, now_ms: i64) u32 {
        const elapsed: i64 = @max(now_ms -| entry.last_ms, 0);
        const delta: u32 = @intCast(@min(elapsed, @as(i64, rate_burst_ms)));
        return @min(rate_burst_ms, entry.tokens_ms +| delta);
    }

    fn check(self: *const RateLimiter, sender_id: []const u8, now_ms: i64) RateDecision {
        const idx = self.findIndex(hashPeerKey(sender_id)) orelse return .allowed;
        const tokens = refilledTokens(self.entries[idx], now_ms);
        if (tokens >= rate_refill_ms) return .allowed;
        return .{ .limited = rate_refill_ms - tokens };
    }

    fn consume(self: *RateLimiter, sender_id: []const u8, now_ms: i64) RateDecision {
        const key = hashPeerKey(sender_id);
        const seq = self.next_seq;
        self.next_seq +|= 1;
        if (self.findIndex(key)) |idx| {
            const entry = &self.entries[idx];
            const tokens = refilledTokens(entry.*, now_ms);
            entry.seq = seq;
            if (now_ms > entry.last_ms) {
                entry.tokens_ms = tokens;
                entry.last_ms = now_ms;
            }
            if (tokens < rate_refill_ms) return .{ .limited = rate_refill_ms - tokens };
            entry.tokens_ms = tokens - rate_refill_ms;
            return .allowed;
        }
        const slot = if (self.len < lru_capacity) blk: {
            const i: usize = self.len;
            self.len += 1;
            break :blk i;
        } else lruVictimIndex(RateEntry, &self.entries);
        self.entries[slot] = .{
            .key = key,
            .last_ms = now_ms,
            .seq = seq,
            .tokens_ms = rate_burst_ms - rate_refill_ms,
        };
        return .allowed;
    }
};

const PairEntry = struct {
    key: [16]u8,
    count: u16,
};

const PairCounts = struct {
    entries: [lru_capacity]PairEntry = undefined,
    len: u16 = 0,

    fn findIndex(self: *const PairCounts, key: [16]u8) ?usize {
        const count = @min(@as(usize, self.len), lru_capacity);
        for (self.entries[0..count], 0..) |entry, i| {
            if (std.mem.eql(u8, &entry.key, &key)) return i;
        }
        return null;
    }

    fn atLimit(self: *const PairCounts, peer_id: []const u8) bool {
        if (self.findIndex(hashPeerKey(peer_id))) |idx| return self.entries[idx].count >= max_pair_messages;
        return self.len >= lru_capacity;
    }

    fn record(self: *PairCounts, peer_id: []const u8) bool {
        const key = hashPeerKey(peer_id);
        if (self.findIndex(key)) |idx| {
            if (self.entries[idx].count >= max_pair_messages) return false;
            self.entries[idx].count +|= 1;
            return true;
        }
        if (self.len >= lru_capacity) return false;
        self.entries[self.len] = .{ .key = key, .count = 1 };
        self.len += 1;
        return true;
    }

    pub fn clear(self: *PairCounts, peer_id: []const u8) void {
        const idx = self.findIndex(hashPeerKey(peer_id)) orelse return;
        const last = @min(@as(usize, self.len), lru_capacity) - 1;
        if (idx != last) self.entries[idx] = self.entries[last];
        self.len = @intCast(last);
    }

    fn reset(self: *PairCounts) void {
        self.len = 0;
    }
};

/// Inputs to `PeerGuardState.checkInboundGuards` (all flags explicit so checks fail closed).
const InboundGuardInput = struct {
    valid_envelope: bool,
    hop: u8,
    cross_class: bool,
    untrusted_folder: bool,
    sender_id: []const u8,
    now_ms: i64,
    queue_full: bool,
};

/// Guard rejection returned by `PeerGuardState.checkInboundGuards`.
const InboundRejection = struct {
    reason: RejectReason,
    retry_after_ms: ?u32 = null,
};

/// Per-session inbound guard state (dedup ring, rate limiter, symmetric pair
/// cap, mute flag, and hop watermark). Allocate lazily on the heap per session.
pub const PeerGuardState = struct {
    dedup: DedupRing = .{},
    dedup_seeded: bool = false,
    rate: RateLimiter = .{},
    pairs: PairCounts = .{},
    muted: bool = false,
    sent_peer_mail: bool = false,
    max_seen_hop: u8 = 0,
    last_sweep_ms: i64 = 0,

    /// Clears mute, peer-mail, hop watermark, and pair counts for a local user
    /// turn. Returns `true` if the session was muted.
    pub fn resetForLocalUserTurn(self: *PeerGuardState) bool {
        const was_muted = self.muted;
        self.muted = false;
        self.sent_peer_mail = false;
        self.max_seen_hop = 0;
        self.pairs.reset();
        return was_muted;
    }

    /// Records a delivered inbound message in dedup and rate-limiter state. A
    /// hop-0 delivery means a person is driving the exchange, so it clears the
    /// sender's pair count and resets `max_seen_hop`; higher hops advance both.
    pub fn noteDelivered(self: *PeerGuardState, id16: [16]u8, sender_id: []const u8, hop: u8, now_ms: i64) void {
        self.dedup.insert(id16);
        _ = self.rate.consume(sender_id, now_ms);
        if (hop == 0) {
            self.pairs.clear(sender_id);
            self.max_seen_hop = 0;
        } else {
            _ = self.pairs.record(sender_id);
            self.max_seen_hop = @max(self.max_seen_hop, hop);
        }
    }

    pub fn nextOutboundHop(self: *const PeerGuardState, is_peer_turn: bool) u8 {
        if (!is_peer_turn) return 0;
        return @min(self.max_seen_hop +| 1, max_hop + 1);
    }

    /// Whether another message to `peer_id` would exceed `max_pair_messages`
    /// (or the fixed-size pair tracker is full with other peers).
    pub fn pairAtLimit(self: *const PeerGuardState, peer_id: []const u8) bool {
        return self.pairs.atLimit(peer_id);
    }

    /// Records a successfully queued outbound peer message in the symmetric
    /// pair counter and latches `sent_peer_mail`. Returns `false` if full.
    pub fn recordOutbound(self: *PeerGuardState, peer_id: []const u8) bool {
        if (!self.pairs.record(peer_id)) return false;
        self.sent_peer_mail = true;
        return true;
    }

    /// Evaluates inbound guards in priority order without mutating rate or pair
    /// counters. Callers check `dedup` first and call `noteDelivered` only on delivery.
    pub fn checkInboundGuards(self: *const PeerGuardState, input: InboundGuardInput) ?InboundRejection {
        if (self.muted) return .{ .reason = .peer_muted };
        if (!input.valid_envelope) return .{ .reason = .invalid };
        if (input.hop > max_hop) return .{ .reason = .hop_limit };
        if (input.cross_class) return .{ .reason = .cross_class };
        if (input.untrusted_folder) return .{ .reason = .untrusted_folder };
        if (input.hop > 0 and self.pairs.atLimit(input.sender_id)) return .{ .reason = .pair_cap };
        switch (self.rate.check(input.sender_id, input.now_ms)) {
            .allowed => {},
            .limited => |retry_after_ms| return .{ .reason = .rate_limited, .retry_after_ms = retry_after_ms },
        }
        if (input.queue_full) return .{ .reason = .queue_full };
        return null;
    }
};

/// Quiet window (awake ms) before draining newly arrived mail on an idle chat.
pub const debounce_quiet_ms: i64 = 25;
/// Maximum delay (awake ms) from the first arrival before draining a burst.
pub const debounce_max_ms: i64 = 200;
/// Cumulative delivered body-byte cap per drain pass (always allows at least 1 message).
pub const max_drain_batch_bytes: usize = 256 * 1024;
/// Maximum distinct `notify_when_idle` watchers retained per session.
pub const max_idle_watches: usize = 64;
/// Lifetime (wall ms) of a persisted `notify_when_idle` watch before expiry.
pub const idle_watch_ttl_ms: i64 = 12 * 60 * 60 * 1_000;
/// Interval (awake ms) between non-blocking `flock` probes for armed watchers.
pub const watch_probe_interval_ms: i64 = 30_000;

/// Pure monotonic-millisecond debounce timer used only while a chat is idle.
pub const IdleDebounce = struct {
    first_ms: ?i64 = null,
    last_ms: ?i64 = null,

    pub fn armOrBump(self: *IdleDebounce, now_ms: i64) void {
        if (self.first_ms) |first| {
            self.last_ms = @max(self.last_ms orelse first, now_ms);
        } else {
            self.first_ms = now_ms;
            self.last_ms = now_ms;
        }
    }

    pub fn deadlineMs(self: IdleDebounce) ?i64 {
        const first = self.first_ms orelse return null;
        const last = self.last_ms orelse first;
        return @min(first +| debounce_max_ms, last +| debounce_quiet_ms);
    }

    pub fn ready(self: IdleDebounce, now_ms: i64) bool {
        const deadline = self.deadlineMs() orelse return false;
        return now_ms >= deadline;
    }

    pub fn clear(self: *IdleDebounce) void {
        self.* = .{};
    }

    pub fn active(self: IdleDebounce) bool {
        return self.first_ms != null;
    }
};

/// One-shot session transition reported to `notify_when_idle` watchers.
pub const WatchState = enum { blocked, idle, closed };

/// Borrowed one-shot notification emitted when a watched session transitions.
pub const WatchEvent = struct {
    watcher_id: []const u8,
    state: WatchState,
};

/// Single persisted `notify_when_idle` registration.
pub const IdleWatch = struct {
    watcher_id: [contact.max_id_bytes]u8 = undefined,
    watcher_len: u8 = 0,
    armed_ms: i64 = 0,
    expires_ms: i64 = 0,

    pub fn watcherId(self: *const IdleWatch) []const u8 {
        return self.watcher_id[0..@min(@as(usize, self.watcher_len), contact.max_id_bytes)];
    }

    pub fn isExpired(self: IdleWatch, now_ms: i64) bool {
        return now_ms >= self.expires_ms;
    }
};

/// Fixed-capacity set of one-shot `notify_when_idle` watchers. Allocate lazily
/// on the heap per session so idle chats without watchers pay zero RSS.
pub const WatchSet = struct {
    entries: [max_idle_watches]IdleWatch = undefined,
    len: u8 = 0,

    /// Prunes expired watches, then refreshes `watcher_id` if already armed or
    /// inserts it when below `max_idle_watches`. Rejects invalid IDs and `"cli"`.
    pub fn arm(self: *WatchSet, watcher_id: []const u8, now_ms: i64) bool {
        if (!contact.validId(watcher_id) or std.mem.eql(u8, watcher_id, "cli")) return false;
        _ = self.pruneExpired(now_ms);
        const expires_ms = now_ms +| idle_watch_ttl_ms;
        const n = self.count();
        for (self.entries[0..n]) |*entry| {
            if (std.mem.eql(u8, entry.watcherId(), watcher_id)) {
                entry.armed_ms = now_ms;
                entry.expires_ms = expires_ms;
                return true;
            }
        }
        if (n >= max_idle_watches) return false;
        var item: IdleWatch = .{
            .watcher_len = @intCast(watcher_id.len),
            .armed_ms = now_ms,
            .expires_ms = expires_ms,
        };
        @memcpy(item.watcher_id[0..watcher_id.len], watcher_id);
        self.entries[n] = item;
        self.len = @intCast(n + 1);
        return true;
    }

    /// Inserts a validated `IdleWatch` loaded from disk, preserving its original
    /// timestamps and deduplicating by `watcher_id`.
    pub fn insertLoaded(self: *WatchSet, watch: IdleWatch) void {
        const id = watch.watcherId();
        if (!contact.validId(id) or std.mem.eql(u8, id, "cli")) return;
        const n = self.count();
        for (self.entries[0..n]) |*entry| {
            if (std.mem.eql(u8, entry.watcherId(), id)) {
                if (watch.armed_ms >= entry.armed_ms) entry.* = watch;
                return;
            }
        }
        if (n >= max_idle_watches) return;
        self.entries[n] = watch;
        self.len = @intCast(n + 1);
    }

    /// Removes every entry whose `expires_ms <= now_ms`. Returns `true` if changed.
    pub fn pruneExpired(self: *WatchSet, now_ms: i64) bool {
        const n = self.count();
        var write: usize = 0;
        for (0..n) |read| {
            if (self.entries[read].isExpired(now_ms)) continue;
            if (write != read) self.entries[write] = self.entries[read];
            write += 1;
        }
        const changed = write != n;
        self.len = @intCast(write);
        return changed;
    }

    /// Removes `watcher_id` if present. Returns `true` if changed.
    pub fn remove(self: *WatchSet, watcher_id: []const u8) bool {
        const n = self.count();
        var write: usize = 0;
        for (0..n) |read| {
            if (std.mem.eql(u8, self.entries[read].watcherId(), watcher_id)) continue;
            if (write != read) self.entries[write] = self.entries[read];
            write += 1;
        }
        const changed = write != n;
        self.len = @intCast(write);
        return changed;
    }

    pub fn isEmpty(self: *const WatchSet) bool {
        return self.len == 0;
    }

    pub fn count(self: *const WatchSet) usize {
        return @min(@as(usize, self.len), max_idle_watches);
    }

    pub fn slice(self: *const WatchSet) []const IdleWatch {
        return self.entries[0..self.count()];
    }

    /// Drains all entries into `out` and empties the set (one-shot).
    pub fn takeAll(self: *WatchSet, out: *[max_idle_watches]IdleWatch) usize {
        const n = self.count();
        @memcpy(out[0..n], self.entries[0..n]);
        self.len = 0;
        return n;
    }
};

test "PeerClass effectiveSender, modeUiLabel, and PeerGrantSet fail closed and reject cli" {
    try std.testing.expectEqual(@as(?PeerClass, .prompting), PeerClass.effectiveSender(.prompting, .prompting));
    try std.testing.expectEqual(@as(?PeerClass, .full_access), PeerClass.effectiveSender(.full_access, .full_access));
    try std.testing.expectEqual(@as(?PeerClass, null), PeerClass.effectiveSender(.prompting, .full_access));
    try std.testing.expectEqual(@as(?PeerClass, null), PeerClass.effectiveSender(.full_access, .prompting));
    try std.testing.expectEqual(@as(?PeerClass, null), PeerClass.effectiveSender(null, .prompting));
    try std.testing.expectEqual(@as(?PeerClass, null), PeerClass.effectiveSender(.full_access, null));
    try std.testing.expectEqual(@as(?PeerClass, null), PeerClass.classifyMode("yolo"));
    try std.testing.expectEqualStrings("ask", PeerClass.modeUiLabel("ask"));
    try std.testing.expectEqualStrings("auto", PeerClass.modeUiLabel("auto"));
    try std.testing.expectEqualStrings("full access", PeerClass.modeUiLabel("full-access"));
    try std.testing.expectEqualStrings("full access", PeerClass.modeUiLabel("yolo"));
    try std.testing.expectEqualStrings("unknown", PeerClass.modeUiLabel("other"));

    var grants: PeerGrantSet = .{};
    try std.testing.expect(!grants.insert("cli", 1_000, .prompting, .full_access));
    try std.testing.expect(!grants.insert("", 1_000, .prompting, .full_access));
    try std.testing.expect(!grants.insert("../bad", 1_000, .prompting, .full_access));
    try std.testing.expect(!grants.insert("peer-a", -1, .prompting, .full_access));
    try std.testing.expect(!grants.contains("cli", 1_000, .prompting, .full_access));

    try std.testing.expect(grants.insert("peer-a", 1_000, .full_access, .prompting));
    try std.testing.expect(grants.contains("peer-a", 1_000, .full_access, .prompting));
    try std.testing.expect(!grants.contains("peer-a", 2_000, .full_access, .prompting));
    try std.testing.expect(!grants.contains("peer-a", 1_000, .prompting, .prompting));
    try std.testing.expect(!grants.contains("peer-a", 1_000, .full_access, .full_access));

    // Fill past capacity and verify oldest eviction keeps newest entry.
    var name_buf: [24]u8 = undefined;
    for (0..max_peer_grants + 5) |i| {
        const name = std.mem.print(&name_buf, "p-{d}", .{i}) catch unreachable;
        try std.testing.expect(grants.insert(name, 100, .full_access, .prompting));
    }
    try std.testing.expectEqual(max_peer_grants, grants.count());
    try std.testing.expect(!grants.contains("peer-a", 1_000, .full_access, .prompting));
    try std.testing.expect(grants.contains("p-68", 100, .full_access, .prompting));
}

/// Initial local status of a tracked outbound message before an `ack/` arrives.
pub const ReceiptStatus = enum { queued, held };

/// One tracked outbound `session_message` receipt for idempotency and `status`.
pub const SentReceipt = struct {
    msg_id_buf: [contact.max_id_bytes]u8 = undefined,
    msg_id_len: u8 = 0,
    spool_msg_id: [32]u8 = @splat('0'),
    to_id_buf: [contact.max_id_bytes]u8 = undefined,
    to_id_len: u8 = 0,
    payload_hash: [32]u8 = @splat(0),
    status: ReceiptStatus = .queued,
    seq: u64 = 0,

    pub fn init(
        message_id: []const u8,
        spool_msg_id: [32]u8,
        to_id: []const u8,
        payload_hash: [32]u8,
        status: ReceiptStatus,
    ) SentReceipt {
        std.debug.assert(message_id.len <= contact.max_id_bytes);
        std.debug.assert(to_id.len <= contact.max_id_bytes);
        var receipt: SentReceipt = .{
            .msg_id_len = @intCast(message_id.len),
            .spool_msg_id = spool_msg_id,
            .to_id_len = @intCast(to_id.len),
            .payload_hash = payload_hash,
            .status = status,
        };
        @memcpy(receipt.msg_id_buf[0..message_id.len], message_id);
        @memcpy(receipt.to_id_buf[0..to_id.len], to_id);
        return receipt;
    }

    pub fn messageId(self: *const SentReceipt) []const u8 {
        return self.msg_id_buf[0..@min(@as(usize, self.msg_id_len), contact.max_id_bytes)];
    }

    pub fn toId(self: *const SentReceipt) []const u8 {
        return self.to_id_buf[0..@min(@as(usize, self.to_id_len), contact.max_id_bytes)];
    }
};

/// Fixed-capacity (`lru_capacity = 256`) LRU cache of recent outbound receipts.
/// Allocate lazily on the heap per session so unused sessions pay zero RSS.
pub const SentReceiptCache = struct {
    entries: [lru_capacity]SentReceipt = undefined,
    len: u16 = 0,
    next_seq: u64 = 1,

    fn findIndex(self: *const SentReceiptCache, message_id: []const u8) ?usize {
        const count = @min(@as(usize, self.len), lru_capacity);
        for (self.entries[0..count], 0..) |*entry, i| {
            if (std.mem.eql(u8, entry.messageId(), message_id)) return i;
        }
        return null;
    }

    fn bumpSeq(self: *SentReceiptCache) u64 {
        const seq = self.next_seq;
        self.next_seq +|= 1;
        return seq;
    }

    pub fn get(self: *SentReceiptCache, message_id: []const u8) ?SentReceipt {
        const idx = self.findIndex(message_id) orelse return null;
        self.entries[idx].seq = self.bumpSeq();
        return self.entries[idx];
    }

    pub fn peek(self: *const SentReceiptCache, message_id: []const u8) ?SentReceipt {
        const idx = self.findIndex(message_id) orelse return null;
        return self.entries[idx];
    }

    pub fn put(self: *SentReceiptCache, receipt: SentReceipt) void {
        var item = receipt;
        item.seq = self.bumpSeq();
        if (self.findIndex(item.messageId())) |idx| {
            self.entries[idx] = item;
            return;
        }
        const slot = if (self.len < lru_capacity) blk: {
            const i: usize = self.len;
            self.len += 1;
            break :blk i;
        } else lruVictimIndex(SentReceipt, &self.entries);
        self.entries[slot] = item;
    }

    /// Copies up to `out.len` most recently touched receipts, newest first.
    pub fn recent(self: *const SentReceiptCache, out: []SentReceipt) usize {
        const count = @min(@as(usize, self.len), lru_capacity);
        const want = @min(count, out.len);
        var chosen: [lru_capacity]bool = @splat(false);
        var written: usize = 0;
        while (written < want) : (written += 1) {
            var best_idx: ?usize = null;
            var best_seq: u64 = 0;
            for (self.entries[0..count], 0..) |*entry, i| {
                if (chosen[i]) continue;
                if (best_idx == null or entry.seq > best_seq) {
                    best_idx = i;
                    best_seq = entry.seq;
                }
            }
            const idx = best_idx orelse break;
            chosen[idx] = true;
            out[written] = self.entries[idx];
        }
        return written;
    }
};

/// Result of the atomic sender-side preflight check before `spoolEnqueue`.
pub const SendPreflight = union(enum) {
    unavailable,
    peer_muted,
    hop_limit,
    pair_cap,
    duplicate: SentReceipt,
    idempotency_conflict,
    ready: u8,
};

/// Evaluates idempotency, mute, hop limit, and (for `hop > 0`) symmetric pair
/// cap in order without mutating `guards`. Updates LRU recency in `receipts` on a hit.
pub fn evalSendPreflight(
    guards: ?*const PeerGuardState,
    receipts: ?*SentReceiptCache,
    to_id: []const u8,
    message_id: []const u8,
    payload_hash: [32]u8,
    is_peer_turn: bool,
) SendPreflight {
    if (receipts) |cache| {
        if (cache.get(message_id)) |existing| {
            if (std.mem.eql(u8, existing.toId(), to_id) and
                std.mem.eql(u8, &existing.payload_hash, &payload_hash))
            {
                return .{ .duplicate = existing };
            }
            return .idempotency_conflict;
        }
    }
    if (guards) |g| {
        if (g.muted) return .peer_muted;
        const hop = g.nextOutboundHop(is_peer_turn);
        if (hop > max_hop) return .hop_limit;
        if (hop > 0 and g.pairAtLimit(to_id)) return .pair_cap;
        return .{ .ready = hop };
    }
    return .{ .ready = if (is_peer_turn) 1 else 0 };
}

/// Value-copied scope and host metadata returned under the host's leaf mutex.
pub const ToolInfo = struct {
    scope_buf: [sys.max_scope_bytes]u8 = undefined,
    scope_len: usize = 0,
    host_buf: [contact.max_host_bytes]u8 = undefined,
    host_len: usize = 0,
    started_ms: i64 = 0,

    pub fn scope(self: *const ToolInfo) []const u8 {
        return self.scope_buf[0..self.scope_len];
    }

    pub fn host(self: *const ToolInfo) []const u8 {
        return self.host_buf[0..self.host_len];
    }
};

test "IdleDebounce enforces 25 ms quiet window, 200 ms max cap, bump, clear, and clock edges" {
    var d: IdleDebounce = .{};
    try std.testing.expect(!d.active());
    try std.testing.expect(d.deadlineMs() == null);
    try std.testing.expect(!d.ready(0));

    d.armOrBump(1_000);
    try std.testing.expect(d.active());
    try std.testing.expectEqual(@as(?i64, 1_000 + debounce_quiet_ms), d.deadlineMs());
    try std.testing.expect(!d.ready(1_000 + debounce_quiet_ms - 1));
    try std.testing.expect(d.ready(1_000 + debounce_quiet_ms));

    // Backwards timestamp does not rewind last_ms.
    d.armOrBump(900);
    try std.testing.expectEqual(@as(?i64, 1_000 + debounce_quiet_ms), d.deadlineMs());

    // Bumping resets the quiet window without moving first_ms.
    d.armOrBump(1_015);
    try std.testing.expectEqual(@as(?i64, 1_000), d.first_ms);
    try std.testing.expectEqual(@as(?i64, 1_015 + debounce_quiet_ms), d.deadlineMs());
    try std.testing.expect(!d.ready(1_015 + debounce_quiet_ms - 1));

    // Continuous bursts are capped at first_ms + 200 ms.
    var t: i64 = 1_035;
    while (t < 1_000 + debounce_max_ms) : (t += 20) {
        d.armOrBump(t);
    }
    try std.testing.expectEqual(@as(?i64, 1_000 + debounce_max_ms), d.deadlineMs());
    try std.testing.expect(!d.ready(1_000 + debounce_max_ms - 1));
    try std.testing.expect(d.ready(1_000 + debounce_max_ms));

    d.clear();
    try std.testing.expect(!d.active());
    try std.testing.expect(d.deadlineMs() == null);

    // Saturates cleanly near i64 bounds.
    d.armOrBump(std.math.maxInt(i64) - 10);
    try std.testing.expectEqual(@as(?i64, std.math.maxInt(i64)), d.deadlineMs());
    d.clear();
    d.armOrBump(std.math.minInt(i64));
    try std.testing.expectEqual(@as(?i64, std.math.minInt(i64) + debounce_quiet_ms), d.deadlineMs());
}

test "WatchSet deduplicates, prunes TTL expiry, enforces cap 64, and drains one-shot" {
    comptime {
        if (idle_watch_ttl_ms != 12 * std.time.ms_per_hour) @compileError("idle_watch_ttl_ms must equal 12 hours");
    }
    var ws: WatchSet = .{};
    try std.testing.expect(ws.isEmpty());
    try std.testing.expectEqual(@as(usize, 0), ws.count());
    try std.testing.expect(!ws.arm("", 1_000));
    try std.testing.expect(!ws.arm("cli", 1_000));
    try std.testing.expect(!ws.arm("../bad", 1_000));

    try std.testing.expect(ws.arm("watcher-a", 1_000));
    try std.testing.expectEqual(@as(usize, 1), ws.count());
    try std.testing.expectEqual(@as(i64, 1_000 + idle_watch_ttl_ms), ws.slice()[0].expires_ms);

    // Re-arming deduplicates and refreshes timestamps.
    try std.testing.expect(ws.arm("watcher-a", 5_000));
    try std.testing.expectEqual(@as(usize, 1), ws.count());
    try std.testing.expectEqual(@as(i64, 5_000 + idle_watch_ttl_ms), ws.slice()[0].expires_ms);

    // Removing a watcher shrinks the set.
    try std.testing.expect(!ws.remove("missing"));
    try std.testing.expect(ws.remove("watcher-a"));
    try std.testing.expect(ws.isEmpty());

    // Fill to cap 64; 65th fails while unexpired, succeeds after expiry prune.
    var name_buf: [24]u8 = undefined;
    for (0..max_idle_watches) |i| {
        const name = std.mem.print(&name_buf, "w-{d}", .{i}) catch unreachable;
        try std.testing.expect(ws.arm(name, 10_000 + @as(i64, @intCast(i))));
    }
    try std.testing.expectEqual(max_idle_watches, ws.count());
    try std.testing.expect(!ws.arm("w-overflow", 20_000));
    // Re-arming an existing watcher still succeeds at capacity.
    try std.testing.expect(ws.arm("w-1", 20_000));

    // Expire only w-0 (armed at 10_000).
    try std.testing.expect(ws.arm("w-overflow", 10_000 + idle_watch_ttl_ms));
    try std.testing.expectEqual(max_idle_watches, ws.count());

    // takeAll returns all entries and leaves the set empty.
    var out: [max_idle_watches]IdleWatch = undefined;
    const taken = ws.takeAll(&out);
    try std.testing.expectEqual(max_idle_watches, taken);
    try std.testing.expect(ws.isEmpty());
    try std.testing.expectEqual(@as(usize, 0), ws.takeAll(&out));
}

test "DedupRing parses lowercase hex, ignores duplicates, and wraps at 256" {
    const parsed = DedupRing.parseHex16("0123456789abcdef0011223344556677").?;
    try std.testing.expectEqualSlices(u8, &.{
        0x01, 0x23, 0x45, 0x67, 0x89, 0xab, 0xcd, 0xef,
        0x00, 0x11, 0x22, 0x33, 0x44, 0x55, 0x66, 0x77,
    }, &parsed);
    try std.testing.expect(DedupRing.parseHex16("") == null);
    try std.testing.expect(DedupRing.parseHex16("0123456789abcdef001122334455667") == null);
    try std.testing.expect(DedupRing.parseHex16("0123456789abcdef00112233445566778") == null);
    try std.testing.expect(DedupRing.parseHex16("0123456789ABCDEF0011223344556677") == null);
    try std.testing.expect(DedupRing.parseHex16("0123456789abcdef001122334455667g") == null);

    var ring: DedupRing = .{};
    var hex_buf: [32]u8 = undefined;
    for (0..dedup_capacity) |i| {
        const hex = std.mem.print(&hex_buf, "{x:0>32}", .{i}) catch unreachable;
        const id = DedupRing.parseHex16(hex).?;
        try std.testing.expect(!ring.contains(id));
        ring.insert(id);
        try std.testing.expect(ring.contains(id));
    }
    try std.testing.expectEqual(@as(u16, dedup_capacity), ring.len);
    try std.testing.expectEqual(@as(u8, 0), ring.cursor);

    const id0 = DedupRing.parseHex16("00000000000000000000000000000000").?;
    const id5 = DedupRing.parseHex16("00000000000000000000000000000005").?;
    ring.insert(id5);
    try std.testing.expectEqual(@as(u8, 0), ring.cursor);
    try std.testing.expect(ring.contains(id0));

    const id256 = DedupRing.parseHex16("00000000000000000000000000000100").?;
    ring.insert(id256);
    try std.testing.expectEqual(@as(u16, dedup_capacity), ring.len);
    try std.testing.expectEqual(@as(u8, 1), ring.cursor);
    try std.testing.expect(!ring.contains(id0));
    try std.testing.expect(ring.contains(id5));
    try std.testing.expect(ring.contains(id256));
}

test "RateLimiter enforces burst 4, partial refill, backward clocks, fan-in, and LRU" {
    var rl: RateLimiter = .{};
    for (0..4) |_| {
        try std.testing.expectEqual(RateDecision.allowed, rl.check("alice", 1_000));
        try std.testing.expectEqual(RateDecision.allowed, rl.consume("alice", 1_000));
    }
    try std.testing.expectEqual(RateDecision{ .limited = rate_refill_ms }, rl.check("alice", 1_000));
    try std.testing.expectEqual(RateDecision{ .limited = rate_refill_ms }, rl.consume("alice", 1_000));

    // Partial refill is non-mutating on check and exact on consume.
    try std.testing.expectEqual(RateDecision{ .limited = 6_500 }, rl.check("alice", 4_500));
    try std.testing.expectEqual(RateDecision{ .limited = 6_500 }, rl.check("alice", 4_500));
    try std.testing.expectEqual(RateDecision{ .limited = 6_500 }, rl.consume("alice", 4_500));

    // Backward clock grants zero refill and does not rewind last_ms.
    try std.testing.expectEqual(RateDecision{ .limited = 6_500 }, rl.check("alice", 2_000));
    try std.testing.expectEqual(RateDecision{ .limited = 6_500 }, rl.consume("alice", 2_000));
    try std.testing.expectEqual(RateDecision{ .limited = 6_500 }, rl.check("alice", 4_500));
    try std.testing.expectEqual(RateDecision{ .limited = 1 }, rl.check("alice", 10_999));
    try std.testing.expectEqual(RateDecision.allowed, rl.consume("alice", 11_000));
    try std.testing.expectEqual(RateDecision{ .limited = rate_refill_ms }, rl.check("alice", 11_000));

    // Long idle caps at burst 4.
    for (0..4) |_| try std.testing.expectEqual(RateDecision.allowed, rl.consume("alice", 500_000));
    try std.testing.expectEqual(RateDecision{ .limited = rate_refill_ms }, rl.check("alice", 500_000));

    // N=20 fan-in: 20 distinct senders each get a full burst with zero starvation.
    var fan: RateLimiter = .{};
    var name_buf: [16]u8 = undefined;
    for (0..20) |i| {
        const sender = std.mem.print(&name_buf, "sender-{d}", .{i}) catch unreachable;
        for (0..4) |_| try std.testing.expectEqual(RateDecision.allowed, fan.consume(sender, 0));
        try std.testing.expectEqual(RateDecision{ .limited = rate_refill_ms }, fan.check(sender, 0));
    }

    // LRU eviction evicts the least-recently-used sender (p1 after touching p0).
    var full: RateLimiter = .{};
    for (0..lru_capacity) |i| {
        const sender = std.mem.print(&name_buf, "p-{d}", .{i}) catch unreachable;
        for (0..4) |_| try std.testing.expectEqual(RateDecision.allowed, full.consume(sender, 0));
    }
    try std.testing.expectEqual(RateDecision{ .limited = rate_refill_ms }, full.consume("p-0", 0));
    try std.testing.expectEqual(RateDecision.allowed, full.consume("p-256", 0));
    try std.testing.expectEqual(RateDecision{ .limited = rate_refill_ms }, full.check("p-0", 0));
    try std.testing.expectEqual(RateDecision.allowed, full.check("p-1", 0));
}

test "PairCounts enforces cap 12, resets on user turn, and fails closed at 256 peers" {
    var pairs: PairCounts = .{};
    for (0..max_pair_messages) |_| {
        try std.testing.expect(!pairs.atLimit("peer-a"));
        try std.testing.expect(pairs.record("peer-a"));
    }
    try std.testing.expect(pairs.atLimit("peer-a"));
    try std.testing.expect(!pairs.record("peer-a"));
    try std.testing.expect(!pairs.atLimit("cli"));

    pairs.reset();
    try std.testing.expect(!pairs.atLimit("peer-a"));

    var name_buf: [16]u8 = undefined;
    for (0..lru_capacity) |i| {
        const peer = std.mem.print(&name_buf, "peer-{d}", .{i}) catch unreachable;
        try std.testing.expect(pairs.record(peer));
    }
    try std.testing.expect(!pairs.atLimit("peer-0"));
    try std.testing.expect(pairs.record("peer-0"));
    try std.testing.expect(pairs.atLimit("peer-256"));
    try std.testing.expect(!pairs.record("peer-256"));
}

test "PeerGuardState enforces guard order, non-mutation, hop cap, reset, and mode classification" {
    var guard: PeerGuardState = .{};
    guard.muted = true;
    guard.sent_peer_mail = true;
    for (0..max_pair_messages) |_| try std.testing.expect(guard.pairs.record("alice"));
    for (0..4) |_| try std.testing.expectEqual(RateDecision.allowed, guard.rate.consume("alice", 10_000));

    var input: InboundGuardInput = .{
        .valid_envelope = false,
        .hop = max_hop + 1,
        .cross_class = true,
        .untrusted_folder = true,
        .sender_id = "alice",
        .now_ms = 12_500,
        .queue_full = true,
    };
    try std.testing.expectEqual(RejectReason.peer_muted, guard.checkInboundGuards(input).?.reason);
    guard.muted = false;
    try std.testing.expectEqual(RejectReason.invalid, guard.checkInboundGuards(input).?.reason);
    input.valid_envelope = true;
    try std.testing.expectEqual(RejectReason.hop_limit, guard.checkInboundGuards(input).?.reason);
    input.hop = max_hop;
    try std.testing.expectEqual(RejectReason.cross_class, guard.checkInboundGuards(input).?.reason);
    input.cross_class = false;
    try std.testing.expectEqual(RejectReason.untrusted_folder, guard.checkInboundGuards(input).?.reason);
    input.untrusted_folder = false;
    try std.testing.expectEqual(RejectReason.pair_cap, guard.checkInboundGuards(input).?.reason);
    guard.pairs.reset();
    const rate_rej = guard.checkInboundGuards(input).?;
    try std.testing.expectEqual(RejectReason.rate_limited, rate_rej.reason);
    try std.testing.expectEqual(@as(?u32, 7_500), rate_rej.retry_after_ms);
    input.now_ms = 20_000;
    try std.testing.expectEqual(RejectReason.queue_full, guard.checkInboundGuards(input).?.reason);
    input.queue_full = false;
    // Repeated checks do not consume rate tokens or pair cap.
    for (0..10) |_| try std.testing.expect(guard.checkInboundGuards(input) == null);

    const id1 = DedupRing.parseHex16("aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa").?;
    guard.noteDelivered(id1, "alice", 5, 20_000);
    try std.testing.expect(guard.dedup.contains(id1));
    try std.testing.expectEqual(@as(?u32, rate_refill_ms), guard.checkInboundGuards(input).?.retry_after_ms);
    try std.testing.expectEqual(@as(u8, 0), guard.nextOutboundHop(false));
    try std.testing.expectEqual(@as(u8, 6), guard.nextOutboundHop(true));
    const id2 = DedupRing.parseHex16("bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb").?;
    guard.noteDelivered(id2, "bob", 2, 20_000);
    try std.testing.expectEqual(@as(u8, 6), guard.nextOutboundHop(true));
    guard.max_seen_hop = max_hop;
    try std.testing.expectEqual(@as(u8, 17), guard.nextOutboundHop(true));
    guard.max_seen_hop = 17;
    try std.testing.expectEqual(@as(u8, 17), guard.nextOutboundHop(true));
    guard.max_seen_hop = 255;
    try std.testing.expectEqual(@as(u8, 17), guard.nextOutboundHop(true));

    guard.muted = true;
    try std.testing.expect(guard.resetForLocalUserTurn());
    try std.testing.expect(!guard.resetForLocalUserTurn());
    try std.testing.expect(!guard.muted);
    try std.testing.expect(!guard.sent_peer_mail);
    try std.testing.expectEqual(@as(u8, 0), guard.max_seen_hop);
    try std.testing.expectEqual(@as(u8, 1), guard.nextOutboundHop(true));

    try std.testing.expectEqualStrings("peer_muted", RejectReason.peer_muted.label());
    try std.testing.expectEqualStrings("queue_full", RejectReason.queue_full.label());
    try std.testing.expectEqual(.denied, RejectReason.cross_class.ackStatus());
    try std.testing.expectEqual(.denied, RejectReason.untrusted_folder.ackStatus());
    try std.testing.expectEqual(.rejected, RejectReason.peer_muted.ackStatus());
    try std.testing.expectEqual(.rejected, RejectReason.invalid.ackStatus());
    try std.testing.expectEqual(.rejected, RejectReason.hop_limit.ackStatus());
    try std.testing.expectEqual(.rejected, RejectReason.pair_cap.ackStatus());
    try std.testing.expectEqual(.rejected, RejectReason.rate_limited.ackStatus());
    try std.testing.expectEqual(.rejected, RejectReason.queue_full.ackStatus());

    try std.testing.expectEqual(@as(?PeerClass, .prompting), PeerClass.classifyMode("ask"));
    try std.testing.expectEqual(@as(?PeerClass, .prompting), PeerClass.classifyMode("auto"));
    try std.testing.expectEqual(@as(?PeerClass, .full_access), PeerClass.classifyMode("full-access"));
    try std.testing.expect(PeerClass.classifyMode("") == null);
    try std.testing.expect(PeerClass.classifyMode("Auto") == null);
    try std.testing.expect(PeerClass.classifyMode("full_access") == null);
    try std.testing.expect(PeerClass.classifyMode("yolo") == null);
}

test "hop-0 delivery clears pair count and hop watermark while agent loops remain capped" {
    var guard: PeerGuardState = .{};
    for (0..max_pair_messages) |_| try std.testing.expect(guard.pairs.record("alice"));
    try std.testing.expect(guard.pairs.record("bob"));
    guard.max_seen_hop = 9;

    const inbound_hop1: InboundGuardInput = .{
        .valid_envelope = true,
        .hop = 1,
        .cross_class = false,
        .untrusted_folder = false,
        .sender_id = "alice",
        .now_ms = 20_000,
        .queue_full = false,
    };
    try std.testing.expectEqual(RejectReason.pair_cap, guard.checkInboundGuards(inbound_hop1).?.reason);
    var inbound_hop0 = inbound_hop1;
    inbound_hop0.hop = 0;
    try std.testing.expect(guard.checkInboundGuards(inbound_hop0) == null);
    try std.testing.expectEqual(SendPreflight.pair_cap, evalSendPreflight(&guard, null, "alice", "m-peer", @splat(0), true));
    try std.testing.expectEqual(SendPreflight{ .ready = 0 }, evalSendPreflight(&guard, null, "alice", "m-user", @splat(0), false));

    const id0 = DedupRing.parseHex16("11111111111111111111111111111111").?;
    guard.noteDelivered(id0, "alice", 0, 20_000);
    try std.testing.expect(guard.dedup.contains(id0));
    try std.testing.expect(!guard.pairAtLimit("alice"));
    try std.testing.expectEqual(@as(u16, 1), guard.pairs.len);
    try std.testing.expectEqual(@as(u8, 0), guard.max_seen_hop);
    try std.testing.expectEqual(SendPreflight{ .ready = 1 }, evalSendPreflight(&guard, null, "alice", "m-next", @splat(0), true));
    for (0..3) |_| try std.testing.expectEqual(RateDecision.allowed, guard.rate.consume("alice", 20_000));
    try std.testing.expectEqual(RejectReason.rate_limited, guard.checkInboundGuards(inbound_hop0).?.reason);

    guard.pairs.clear("missing");
    try std.testing.expectEqual(@as(u16, 1), guard.pairs.len);
    guard.pairs.clear("bob");
    try std.testing.expectEqual(@as(u16, 0), guard.pairs.len);
    guard.pairs.clear("bob");
    try std.testing.expectEqual(@as(u16, 0), guard.pairs.len);

    var name_buf: [16]u8 = undefined;
    for (0..lru_capacity) |i| {
        const peer = std.mem.print(&name_buf, "peer-{d}", .{i}) catch unreachable;
        try std.testing.expect(guard.pairs.record(peer));
    }
    var overflow_hop0 = inbound_hop0;
    overflow_hop0.sender_id = "peer-256";
    try std.testing.expect(guard.checkInboundGuards(overflow_hop0) == null);
    guard.pairs.clear("peer-0");
    try std.testing.expect(guard.pairs.record("peer-256"));

    // Agent-only loop (hop >= 1) remains capped at max_pair_messages (12).
    var loop_guard: PeerGuardState = .{};
    for (0..max_pair_messages) |i| {
        const now_ms: i64 = @as(i64, @intCast(i + 1)) * @as(i64, rate_refill_ms);
        try std.testing.expect(loop_guard.checkInboundGuards(.{
            .valid_envelope = true,
            .hop = 1,
            .cross_class = false,
            .untrusted_folder = false,
            .sender_id = "agent-a",
            .now_ms = now_ms,
            .queue_full = false,
        }) == null);
        var id: [16]u8 = @splat(0);
        id[0] = @intCast(i + 1);
        loop_guard.noteDelivered(id, "agent-a", 1, now_ms);
    }
    const over_pair_ms: i64 = @as(i64, max_pair_messages + 1) * @as(i64, rate_refill_ms);
    try std.testing.expectEqual(RejectReason.pair_cap, loop_guard.checkInboundGuards(.{
        .valid_envelope = true,
        .hop = 1,
        .cross_class = false,
        .untrusted_folder = false,
        .sender_id = "agent-a",
        .now_ms = over_pair_ms,
        .queue_full = false,
    }).?.reason);
    try std.testing.expectEqual(SendPreflight.pair_cap, evalSendPreflight(&loop_guard, null, "agent-a", "m-over", @splat(0), true));

    // Agent-only loop remains capped at max_hop (16).
    var hop_guard: PeerGuardState = .{};
    const id_max = DedupRing.parseHex16("22222222222222222222222222222222").?;
    hop_guard.noteDelivered(id_max, "agent-a", max_hop, 10_000);
    try std.testing.expectEqual(max_hop, hop_guard.max_seen_hop);
    try std.testing.expectEqual(SendPreflight.hop_limit, evalSendPreflight(&hop_guard, null, "agent-b", "m-hop", @splat(0), true));
    try std.testing.expectEqual(RejectReason.hop_limit, hop_guard.checkInboundGuards(.{
        .valid_envelope = true,
        .hop = max_hop + 1,
        .cross_class = false,
        .untrusted_folder = false,
        .sender_id = "agent-b",
        .now_ms = 10_000,
        .queue_full = false,
    }).?.reason);
}

test "RecordState marks dirty only on observed field changes" {
    var rs: RecordState = .{};
    rs.update("api", "auto", .idle, null, null, 100);
    try std.testing.expect(rs.dirty);
    try std.testing.expectEqual(@as(i64, 100), rs.activity_ms);
    rs.dirty = false;
    rs.update("api", "auto", .idle, null, null, 200);
    try std.testing.expect(!rs.dirty);
    try std.testing.expectEqual(@as(i64, 100), rs.activity_ms);
    rs.update("api", "auto", .idle, null, "/tmp/fx-ic-0123456789abcdef/d", 250);
    try std.testing.expect(rs.dirty);
    try std.testing.expectEqual(@as(i64, 100), rs.activity_ms);
    rs.dirty = false;
    rs.update("api", "auto", .idle, null, "/tmp/fx-ic-0123456789abcdef/d", 260);
    try std.testing.expect(!rs.dirty);
    rs.update("api", "auto", .working, null, "/tmp/fx-ic-0123456789abcdef/d", 300);
    try std.testing.expect(rs.dirty);
    try std.testing.expectEqual(@as(i64, 300), rs.activity_ms);
}

test "handle wordlists are 256 unique lowercase 3-7 byte words without reserved names" {
    const reserved = [_][]const u8{
        "main",   "parent",  "self",    "all",     "here",    "channel",
        "system", "root",    "admin",   "agent",   "null",    "none",
        "true",   "false",   "fx",      "cli",     "user",    "peer",
        "child",  "monitor", "session", "host",    "local",   "auto",
        "ask",    "yolo",    "plan",    "default", "unknown", "error",
        "status", "list",    "send",    "help",    "exit",    "quit",
        "new",    "resume",  "rename",  "model",   "test",
    };
    var all_words: [word_count * 2][]const u8 = undefined;
    for (0..word_count) |i| {
        const a = wordAt(adjectives_raw, @intCast(i));
        const n = wordAt(nouns_raw, @intCast(i));
        if (i > 0) {
            try std.testing.expect(std.mem.order(u8, wordAt(adjectives_raw, @intCast(i - 1)), a) == .lt);
            try std.testing.expect(std.mem.order(u8, wordAt(nouns_raw, @intCast(i - 1)), n) == .lt);
        }
        for ([_][]const u8{ a, n }) |w| {
            try std.testing.expect(w.len >= 3 and w.len <= 7);
            for (w) |c| try std.testing.expect(c >= 'a' and c <= 'z');
            for (reserved) |r| try std.testing.expect(!std.mem.eql(u8, w, r));
        }
        all_words[i] = a;
        all_words[word_count + i] = n;
    }
    for (0..all_words.len) |i| {
        for (i + 1..all_words.len) |j| {
            try std.testing.expect(!std.mem.eql(u8, all_words[i], all_words[j]));
        }
    }
    const total_bytes = adjectives_raw.len + nouns_raw.len;
    try std.testing.expect(total_bytes >= 3072 and total_bytes <= 3584);
}

test "formatHandle matches SHA-256 vector and resolves fail-closed" {
    var buf: [max_handle_bytes]u8 = undefined;
    try std.testing.expectEqualStrings("round-yak", formatHandle("sess-example-1", false, &buf).?);
    try std.testing.expectEqualStrings("round-yak.22f7", formatHandle("sess-example-1", true, &buf).?);
    try std.testing.expect(formatHandle("", false, &buf) == null);
    try std.testing.expect(sameBaseHandle("sess-example-1", "sess-example-1"));

    const contacts = [_]contact.Contact{
        .{ .id = "sess-example-1", .title = "api", .folder = "/", .mode = "auto", .state = .idle, .activity_ms = 1, .pid = 1, .started_ms = 1, .host = "h" },
        .{ .id = "self-1", .title = "me", .folder = "/", .mode = "auto", .state = .idle, .activity_ms = 1, .pid = 1, .started_ms = 1, .host = "h" },
    };
    var candidates: [4]*const contact.Contact = undefined;
    try std.testing.expect(!sameBaseHandle("", ""));
    try std.testing.expectEqual(ResolveResult.not_found, resolveTarget(&contacts, false, 0, "self-1", .{ .id = "" }, &candidates));
    try std.testing.expectEqual(ResolveResult.not_found, resolveTarget(&contacts, false, 0, "self-1", .{ .id = "self-1" }, &candidates));
    try std.testing.expectEqualStrings("sess-example-1", resolveTarget(&contacts, true, 1, "self-1", .{ .id = "sess-example-1" }, &candidates).match.id);
    try std.testing.expectEqual(ResolveResult.incomplete, resolveTarget(&contacts, true, 0, "self-1", .{ .handle = "round-yak" }, &candidates));
    try std.testing.expectEqual(ResolveResult.incomplete, resolveTarget(&contacts, false, 1, "self-1", .{ .handle = "@round-yak" }, &candidates));
    try std.testing.expectEqualStrings("sess-example-1", resolveTarget(&contacts, false, 0, "self-1", .{ .handle = "@Round-Yak" }, &candidates).match.id);
    try std.testing.expectEqualStrings("sess-example-1", resolveTarget(&contacts, false, 0, "self-1", .{ .handle = "round-yak.22f7" }, &candidates).match.id);
    try std.testing.expectEqual(ResolveResult.not_found, resolveTarget(&contacts, false, 0, "self-1", .{ .handle = "no-such" }, &candidates));

    // Two distinct ids sharing the first 2 digest bytes resolve as ambiguous on base handle.
    const cid = "cand-251046";
    try std.testing.expect(sameBaseHandle("sess-example-1", cid));
    const dup_contacts = [_]contact.Contact{
        contacts[0],
        .{ .id = cid, .title = "dup", .folder = "/", .mode = "auto", .state = .idle, .activity_ms = 1, .pid = 2, .started_ms = 1, .host = "h" },
    };
    try std.testing.expectEqual(ResolveResult{ .ambiguous = 2 }, resolveTarget(&dup_contacts, false, 0, null, .{ .handle = "round-yak" }, &candidates));
    try std.testing.expectEqualStrings("sess-example-1", candidates[0].id);
    try std.testing.expectEqualStrings(cid, candidates[1].id);
    var cbuf: [max_handle_bytes]u8 = undefined;
    try std.testing.expectEqualStrings("round-yak.63fc", formatHandle(cid, true, &cbuf).?);
    try std.testing.expectEqualStrings(cid, resolveTarget(&dup_contacts, false, 0, null, .{ .handle = "round-yak.63fc" }, &candidates).match.id);
}

test "isUsableTitle, resolveByTitle, and formatTitleExcerpt handle titles fail-closed" {
    try std.testing.expect(!isUsableTitle(""));
    try std.testing.expect(!isUsableTitle(" \t\r\n"));
    try std.testing.expect(!isUsableTitle("Untitled session"));
    try std.testing.expect(!isUsableTitle("  untitled SESSION\n"));
    try std.testing.expect(isUsableTitle("backend"));
    try std.testing.expect(isUsableTitle("Release Notes"));

    const contacts = [_]contact.Contact{
        .{ .id = "self-1", .title = "me", .folder = "/", .mode = "auto", .state = .idle, .activity_ms = 1, .pid = 1, .started_ms = 1, .host = "h" },
        .{ .id = "s-back", .title = "backend", .folder = "/", .mode = "auto", .state = .idle, .activity_ms = 1, .pid = 2, .started_ms = 1, .host = "h" },
        .{ .id = "s-rel", .title = "  Release Notes  ", .folder = "/", .mode = "auto", .state = .idle, .activity_ms = 1, .pid = 3, .started_ms = 1, .host = "h" },
        .{ .id = "s-unt", .title = "Untitled session", .folder = "/", .mode = "auto", .state = .idle, .activity_ms = 1, .pid = 4, .started_ms = 1, .host = "h" },
        .{ .id = "s-dup-1", .title = "Shared", .folder = "/", .mode = "auto", .state = .idle, .activity_ms = 1, .pid = 5, .started_ms = 1, .host = "h" },
        .{ .id = "s-dup-2", .title = "shared", .folder = "/", .mode = "auto", .state = .idle, .activity_ms = 1, .pid = 6, .started_ms = 1, .host = "h" },
    };
    var candidates: [4]*const contact.Contact = undefined;
    try std.testing.expectEqualStrings("s-back", resolveByTitle(&contacts, false, 0, "self-1", "backend", &candidates).match.id);
    try std.testing.expectEqualStrings("s-back", resolveByTitle(&contacts, false, 0, "self-1", "@backend", &candidates).match.id);
    try std.testing.expectEqualStrings("s-rel", resolveByTitle(&contacts, false, 0, "self-1", "@\"Release Notes\"", &candidates).match.id);
    try std.testing.expectEqualStrings("s-rel", resolveByTitle(&contacts, false, 0, "self-1", "release notes", &candidates).match.id);
    try std.testing.expectEqual(ResolveResult.not_found, resolveByTitle(&contacts, false, 0, "self-1", "Untitled session", &candidates));
    try std.testing.expectEqual(ResolveResult.not_found, resolveByTitle(&contacts, false, 0, "self-1", "me", &candidates));
    try std.testing.expectEqual(ResolveResult.not_found, resolveByTitle(&contacts, true, 1, "self-1", "@\"   \"", &candidates));
    try std.testing.expectEqual(ResolveResult{ .ambiguous = 2 }, resolveByTitle(&contacts, false, 0, "self-1", "SHARED", &candidates));
    try std.testing.expectEqualStrings("s-dup-1", candidates[0].id);
    try std.testing.expectEqualStrings("s-dup-2", candidates[1].id);
    try std.testing.expectEqual(ResolveResult.incomplete, resolveByTitle(&contacts, true, 0, "self-1", "backend", &candidates));
    try std.testing.expectEqual(ResolveResult.incomplete, resolveByTitle(&contacts, false, 1, "self-1", "backend", &candidates));

    var buf: [64]u8 = undefined;
    try std.testing.expect(formatTitleExcerpt("Untitled session", 32, &buf) == null);
    try std.testing.expect(formatTitleExcerpt(" <>\"\\\x1b ", 32, &buf) == null);
    try std.testing.expectEqualStrings("backend", formatTitleExcerpt("backend", 32, &buf).?);
    try std.testing.expectEqualStrings("Release Notes", formatTitleExcerpt("  Release\t\n Notes  ", 32, &buf).?);
    try std.testing.expectEqualStrings("abc", formatTitleExcerpt("a\x00\x1b\"\\<>b\x7f\xffc", 32, &buf).?);
    try std.testing.expectEqualStrings("hello…", formatTitleExcerpt("hello world", 9, &buf).?);
    try std.testing.expectEqualStrings("é…", formatTitleExcerpt("ééé", 5, &buf).?);
    try std.testing.expectEqualStrings("Rel", formatTitleExcerpt("Release", 3, &buf).?);
    try std.testing.expectEqualStrings("é", formatTitleExcerpt("éé", 3, &buf).?);
}

const handles_fuzz_buffer_bytes = 1024;
const max_fuzz_contacts = 16;
const max_fuzz_id_bytes = contact.max_id_bytes + 8;
const max_fuzz_buf_len = 32;
const max_fuzz_query_bytes = max_fuzz_id_bytes + 8;

/// Synthetic ids including a 3-way `round-yak` collision (`22f7`, `63fc`, `7114`)
/// and raw strings shaped like handles so seeds hit ambiguity, transitivity,
/// and no-shadowing paths immediately.
const fuzz_known_ids = [_][]const u8{
    "",
    "sess-example-1",
    "cand-251046",
    "cand-400848",
    "round-yak",
    "round-yak.22f7",
    "self-1",
    "a\x00b",
};

const FuzzCursor = struct {
    rest: []const u8,

    fn byte(self: *FuzzCursor) u8 {
        if (self.rest.len == 0) return 0;
        const value = self.rest[0];
        self.rest = self.rest[1..];
        return value;
    }

    fn slice(self: *FuzzCursor, max_len: usize) []const u8 {
        const len = @min(@as(usize, self.byte()), @min(max_len, self.rest.len));
        const value = self.rest[0..len];
        self.rest = self.rest[len..];
        return value;
    }

    fn id(self: *FuzzCursor) []const u8 {
        const tag = self.byte();
        if (tag < fuzz_known_ids.len) return fuzz_known_ids[tag];
        return self.slice(max_fuzz_id_bytes);
    }
};

fn fuzzContact(id: []const u8) contact.Contact {
    return .{
        .id = id,
        .title = "api",
        .folder = "/",
        .mode = "auto",
        .state = .idle,
        .activity_ms = 1,
        .pid = 1,
        .started_ms = 1,
        .host = "h",
    };
}

fn isLowerHex(c: u8) bool {
    return (c >= '0' and c <= '9') or (c >= 'a' and c <= 'f');
}

fn expectValidHandleShape(label: []const u8, disambiguate: bool) !void {
    try std.testing.expect(label.len > 0 and label.len <= max_handle_bytes);
    const base = if (disambiguate) blk: {
        try std.testing.expect(label.len > 5 and label.len <= 20);
        const dot = label.len - 5;
        try std.testing.expectEqual(@as(u8, '.'), label[dot]);
        for (label[dot + 1 ..]) |c| try std.testing.expect(isLowerHex(c));
        break :blk label[0..dot];
    } else blk: {
        try std.testing.expect(label.len <= 15);
        break :blk label;
    };
    const sep = std.mem.findScalar(u8, base, '-') orelse return error.TestUnexpectedResult;
    const adj = base[0..sep];
    const noun = base[sep + 1 ..];
    try std.testing.expect(adj.len >= 3 and adj.len <= 7);
    try std.testing.expect(noun.len >= 3 and noun.len <= 7);
    for (adj) |c| try std.testing.expect(c >= 'a' and c <= 'z');
    for (noun) |c| try std.testing.expect(c >= 'a' and c <= 'z');
}

fn expectFormatAtLen(
    session_id: []const u8,
    disambiguate: bool,
    buf_len: usize,
    expected: ?[]const u8,
) !void {
    std.debug.assert(buf_len <= max_fuzz_buf_len);
    const sentinel: u8 = 0x5a;
    var backing: [max_fuzz_buf_len]u8 = @splat(sentinel);
    const slice = backing[0..buf_len];
    const got = formatHandle(session_id, disambiguate, slice);
    for (backing[buf_len..]) |b| try std.testing.expectEqual(sentinel, b);
    if (expected) |want| {
        if (buf_len < want.len) {
            try std.testing.expect(got == null);
        } else {
            const actual = got orelse return error.TestUnexpectedResult;
            try std.testing.expectEqual(@intFromPtr(slice.ptr), @intFromPtr(actual.ptr));
            try std.testing.expect(actual.len <= buf_len and actual.len <= max_handle_bytes);
            try std.testing.expectEqualStrings(want, actual);
        }
    } else {
        try std.testing.expect(got == null);
    }
}

fn expectFormatHandle(session_id: []const u8, fuzzed_buf_len: usize) !void {
    var base_buf_a: [max_handle_bytes]u8 = undefined;
    var base_buf_b: [max_handle_bytes]u8 = undefined;
    var full_buf_a: [max_handle_bytes]u8 = undefined;
    var full_buf_b: [max_handle_bytes]u8 = undefined;
    const base = formatHandle(session_id, false, &base_buf_a);
    const full = formatHandle(session_id, true, &full_buf_a);
    const base_again = formatHandle(session_id, false, &base_buf_b);
    const full_again = formatHandle(session_id, true, &full_buf_b);

    if (session_id.len == 0) {
        try std.testing.expect(base == null and full == null);
        try std.testing.expect(base_again == null and full_again == null);
        try expectFormatAtLen(session_id, false, 0, null);
        try expectFormatAtLen(session_id, true, 0, null);
        try expectFormatAtLen(session_id, false, fuzzed_buf_len, null);
        try expectFormatAtLen(session_id, true, fuzzed_buf_len, null);
        return;
    }

    const b = base orelse return error.TestUnexpectedResult;
    const f = full orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings(b, base_again orelse return error.TestUnexpectedResult);
    try std.testing.expectEqualStrings(f, full_again orelse return error.TestUnexpectedResult);
    try expectValidHandleShape(b, false);
    try expectValidHandleShape(f, true);
    try std.testing.expectEqual(b.len + 5, f.len);
    try std.testing.expectEqualStrings(b, f[0..b.len]);

    for ([_]usize{ 0, b.len - 1, b.len, max_handle_bytes, max_fuzz_buf_len, fuzzed_buf_len }) |len| {
        try expectFormatAtLen(session_id, false, len, b);
    }
    for ([_]usize{ 0, f.len - 1, f.len, max_handle_bytes, max_fuzz_buf_len, fuzzed_buf_len }) |len| {
        try expectFormatAtLen(session_id, true, len, f);
    }
    if (session_id.len <= max_fuzz_buf_len) {
        var alias_buf: [max_fuzz_buf_len]u8 = undefined;
        @memcpy(alias_buf[0..session_id.len], session_id);
        const aliased = formatHandle(alias_buf[0..session_id.len], true, &alias_buf) orelse return error.TestUnexpectedResult;
        try std.testing.expectEqualStrings(f, aliased);
    }
}

fn expectSameBaseTriple(a: []const u8, b: []const u8, c: []const u8) !void {
    const ids = [_][]const u8{ a, b, c };
    var bufs: [3][max_handle_bytes]u8 = undefined;
    var bases: [3]?[]const u8 = undefined;
    for (ids, &bufs, &bases) |item, *buf, *out| {
        out.* = formatHandle(item, false, buf);
        // Empty ids intentionally compare false against themselves.
        try std.testing.expectEqual(item.len > 0, sameBaseHandle(item, item));
    }
    var rel: [3][3]bool = undefined;
    for (0..3) |i| {
        for (0..3) |j| {
            const expected = if (bases[i] != null and bases[j] != null)
                std.mem.eql(u8, bases[i].?, bases[j].?)
            else
                false;
            const got = sameBaseHandle(ids[i], ids[j]);
            try std.testing.expectEqual(expected, got);
            rel[i][j] = got;
        }
    }
    for (0..3) |i| {
        for (0..3) |j| {
            try std.testing.expectEqual(rel[i][j], rel[j][i]);
            for (0..3) |k| {
                if (rel[i][j] and rel[j][k]) try std.testing.expect(rel[i][k]);
            }
        }
    }
}

fn buildFuzzQuery(
    cursor: *FuzzCursor,
    contacts: []const contact.Contact,
    self_id: ?[]const u8,
    buf: *[max_fuzz_query_bytes]u8,
) []const u8 {
    const source = cursor.byte();
    var handle_buf: [max_handle_bytes]u8 = undefined;
    const core_text: []const u8 = switch (source & 0x07) {
        0 => cursor.slice(max_fuzz_query_bytes),
        1 => if (contacts.len > 0) contacts[@as(usize, cursor.byte()) % contacts.len].id else "",
        2 => if (contacts.len > 0)
            formatHandle(contacts[@as(usize, cursor.byte()) % contacts.len].id, false, &handle_buf) orelse ""
        else
            "",
        3 => if (contacts.len > 0)
            formatHandle(contacts[@as(usize, cursor.byte()) % contacts.len].id, true, &handle_buf) orelse ""
        else
            "",
        4 => self_id orelse "",
        5 => if (self_id) |own| formatHandle(own, (source & 0x08) != 0, &handle_buf) orelse "" else "",
        6 => "",
        else => "@",
    };
    const mods = cursor.byte();
    const prefix: []const u8 = switch (mods & 0x03) {
        0 => "",
        1 => "@",
        2 => "@@",
        else => " ",
    };
    const suffix: []const u8 = switch ((mods >> 2) & 0x07) {
        0 => "",
        1 => " ",
        2 => "\t",
        3 => "\n",
        4 => "\x00",
        5 => ".",
        6 => ".0000",
        else => ".22f7",
    };
    var len: usize = 0;
    for ([_][]const u8{ prefix, core_text, suffix }) |part| {
        const take = @min(part.len, buf.len - len);
        @memcpy(buf[len..][0..take], part[0..take]);
        len += take;
    }
    const case_mode = (mods >> 5) & 0x03;
    for (buf[0..len], 0..) |*c, i| {
        switch (case_mode) {
            1 => c.* = std.ascii.toUpper(c.*),
            2 => if (i % 2 == 0) {
                c.* = std.ascii.toUpper(c.*);
            },
            3 => c.* = std.ascii.toLower(c.*),
            else => {},
        }
    }
    return buf[0..len];
}

fn isSelf(self_id: ?[]const u8, candidate: []const u8) bool {
    const own = self_id orelse return false;
    return std.mem.eql(u8, own, candidate);
}

fn expectResolveMatchesOracle(
    found: []const contact.Contact,
    truncated: bool,
    unreadable_len: usize,
    self_id: ?[]const u8,
    query: TargetQuery,
    out_len: usize,
) !void {
    std.debug.assert(found.len <= max_fuzz_contacts);
    std.debug.assert(out_len <= max_fuzz_contacts);
    const sentinel_contact: contact.Contact = .{
        .id = "",
        .title = "",
        .folder = "/",
        .mode = "auto",
        .state = .idle,
        .activity_ms = 0,
        .pid = 0,
        .started_ms = 0,
        .host = "",
    };
    const sentinel: *const contact.Contact = &sentinel_contact;
    var out_backing: [max_fuzz_contacts]*const contact.Contact = @splat(sentinel);
    const out = out_backing[0..out_len];

    const got = resolveTarget(found, truncated, unreadable_len, self_id, query, out);
    const incomplete = truncated or unreadable_len > 0;

    switch (query) {
        .id => |raw| {
            var expected_match: ?*const contact.Contact = null;
            if (raw.len > 0 and !isSelf(self_id, raw)) {
                for (found) |*entry| {
                    if (isSelf(self_id, entry.id)) continue;
                    if (std.mem.eql(u8, entry.id, raw)) {
                        expected_match = entry;
                        break;
                    }
                }
            }
            if (expected_match) |want| {
                switch (got) {
                    .match => |actual| {
                        try std.testing.expectEqual(want, actual);
                        try std.testing.expect(!isSelf(self_id, actual.id));
                    },
                    else => return error.TestUnexpectedResult,
                }
            } else if (raw.len > 0 and !isSelf(self_id, raw) and incomplete) {
                try std.testing.expectEqual(ResolveResult.incomplete, got);
            } else {
                try std.testing.expectEqual(ResolveResult.not_found, got);
            }
            for (out_backing) |slot| try std.testing.expectEqual(sentinel, slot);
        },
        .handle => |raw| {
            const trimmed = if (raw.len > 0 and raw[0] == '@') raw[1..] else raw;
            if (trimmed.len == 0) {
                try std.testing.expectEqual(ResolveResult.not_found, got);
                for (out_backing) |slot| try std.testing.expectEqual(sentinel, slot);
                return;
            }
            if (incomplete) {
                try std.testing.expectEqual(ResolveResult.incomplete, got);
                for (out_backing) |slot| try std.testing.expectEqual(sentinel, slot);
                return;
            }
            const disambiguate = std.mem.findScalar(u8, trimmed, '.') != null;
            var expected: [max_fuzz_contacts]*const contact.Contact = undefined;
            var count: usize = 0;
            var hbuf: [max_handle_bytes]u8 = undefined;
            for (found) |*entry| {
                if (isSelf(self_id, entry.id)) continue;
                const label = formatHandle(entry.id, disambiguate, &hbuf) orelse continue;
                if (!std.ascii.eqlIgnoreCase(label, trimmed)) continue;
                expected[count] = entry;
                count += 1;
            }
            const written = @min(count, out_len);
            for (0..written) |i| {
                try std.testing.expectEqual(expected[i], out_backing[i]);
                try std.testing.expect(!isSelf(self_id, out_backing[i].id));
            }
            for (out_backing[written..]) |slot| try std.testing.expectEqual(sentinel, slot);
            switch (count) {
                0 => try std.testing.expectEqual(ResolveResult.not_found, got),
                1 => switch (got) {
                    .match => |actual| {
                        try std.testing.expectEqual(expected[0], actual);
                        try std.testing.expect(!isSelf(self_id, actual.id));
                    },
                    else => return error.TestUnexpectedResult,
                },
                else => switch (got) {
                    .ambiguous => |n| try std.testing.expectEqual(count, n),
                    else => return error.TestUnexpectedResult,
                },
            }
        },
    }
}

fn fuzzHandles(_: void, smith: *std.testing.Smith) anyerror!void {
    var buffer: [handles_fuzz_buffer_bytes]u8 = undefined;
    const bytes = buffer[0..smith.slice(&buffer)];
    var cursor: FuzzCursor = .{ .rest = bytes };

    const buf_len = @as(usize, cursor.byte()) % (max_fuzz_buf_len + 1);
    const id_a = cursor.id();
    const id_b = cursor.id();
    const id_c = cursor.id();
    try expectFormatHandle(bytes, buf_len);
    try expectFormatHandle(id_a, buf_len);
    try expectSameBaseTriple(id_a, id_b, id_c);

    const contact_count = @as(usize, cursor.byte()) % (max_fuzz_contacts + 1);
    var contacts: [max_fuzz_contacts]contact.Contact = undefined;
    for (0..contact_count) |i| {
        const mode = cursor.byte();
        const cid = if (i > 0 and (mode & 0x0f) == 0)
            contacts[@as(usize, mode >> 4) % i].id
        else
            cursor.id();
        contacts[i] = fuzzContact(cid);
    }
    const found = contacts[0..contact_count];

    const self_id: ?[]const u8 = switch (cursor.byte() & 0x03) {
        0 => null,
        1 => if (contact_count > 0) found[@as(usize, cursor.byte()) % contact_count].id else "",
        2 => "",
        else => cursor.id(),
    };
    const flags = cursor.byte();
    const truncated = (flags & 0x01) != 0;
    const unreadable_len: usize = switch ((flags >> 1) & 0x03) {
        0 => 0,
        1 => 1,
        2 => cursor.byte(),
        else => std.math.maxInt(usize),
    };
    const out_len = @as(usize, cursor.byte()) % (max_fuzz_contacts + 1);

    var query_buf: [max_fuzz_query_bytes]u8 = undefined;
    const raw_query = buildFuzzQuery(&cursor, found, self_id, &query_buf);
    try expectResolveMatchesOracle(found, truncated, unreadable_len, self_id, .{ .id = raw_query }, out_len);
    try expectResolveMatchesOracle(found, truncated, unreadable_len, self_id, .{ .handle = raw_query }, out_len);
    try expectResolveMatchesOracle(found, true, 0, self_id, .{ .handle = raw_query }, out_len);
    try expectResolveMatchesOracle(found, false, 1, self_id, .{ .handle = raw_query }, out_len);
}

test "Intercom handles stay canonical and resolve fail-closed on fuzzed inputs" {
    try std.testing.fuzz({}, fuzzHandles, .{
        .corpus = &(@import("fuzz_seed").slices(.{
            // Empty input: empty session_id, zero-length buffer, empty contact list.
            "",
            // Plain session_id bytes exercised directly by formatHandle.
            "sess-example-1",
            // 3-way round-yak collision (transitivity + .ambiguous = 3 with out.len = 1).
            "\x00\x01\x02\x03\x03\x01\x01\x01\x02\x01\x03\x00\x00\x01\x02\x00\x00",
            // 3-way round-yak collision with out.len = 0 (.ambiguous = 3, zero writes).
            "\x00\x01\x02\x03\x03\x01\x01\x01\x02\x01\x03\x00\x00\x00\x02\x00\x00",
            // 3-way collision disambiguated via @ROUND-YAK.63FC with out.len = 0.
            "\x09\x01\x02\x03\x03\x01\x01\x01\x02\x01\x03\x00\x00\x00\x03\x01\x21",
            // Attacker id equal to another peer's handle: .id and .handle stay distinct.
            "\x0e\x01\x04\x05\x03\x01\x04\x01\x01\x01\x05\x00\x00\x04\x01\x00\x00",
            // self_id collides with peer base handle: skips self, matches peer.
            "\x16\x01\x02\x00\x02\x01\x01\x01\x02\x01\x00\x00\x04\x05\x41",
            // self_id queried via its own unique @handle returns .not_found.
            "\x0f\x06\x01\x00\x02\x01\x06\x01\x01\x01\x00\x00\x02\x05\x01",
            // Truncated scan + maxInt(usize) unreadable: exact .id matches, .handle is .incomplete.
            "\x20\x07\x07\x06\x02\x01\x01\x01\x07\x03\x06\x07\x02\x01\x00\x00",
            // Bare "@" handle query on truncated/unreadable scan returns .not_found.
            "\x01\x01\x01\x01\x01\x01\x01\x00\x03\x02\x07\x00",
            // Exact .id equal to self_id on truncated scan returns .not_found.
            "\x14\x06\x01\x00\x02\x01\x06\x01\x01\x01\x00\x01\x02\x04\x00",
            // Duplicate entry.id with leading space + trailing NUL query returns .not_found.
            "\x0d\x01\x01\x00\x02\x01\x01\x00\x02\x00\x01\x02\x00\x13",
            // Duplicate entry.id queried by handle returns .ambiguous = 2 (out.len = 1).
            "\x08\x01\x01\x01\x02\x01\x01\x00\x00\x00\x01\x02\x00\x00",
            // Duplicate entry.id queried by exact .id returns first match.
            "\x08\x01\x01\x01\x02\x01\x01\x00\x00\x00\x01\x01\x00\x00",
            // Raw non-ASCII/NUL ids and "@@round-yak." query.
            "\x00\xff\x05r\x00\xff\x80k\xff\x05r\x00\xff\x80k\x01\x01\x01\x01\x00\x00\x02\x02\x00\x16",
            // Empty entry.id alongside valid contact with raw "round-yak\x00" query.
            "\x07\x00\x01\x02\x02\x01\x00\x01\x01\x00\x00\x02\x00\x0around-yak\x00\x00",
        }) ++ @import("fuzz_corpus").intercom_handles.*),
    });
}

test "the intercom_handles fuzz target's saved inputs fit its buffer" {
    try @import("fuzz_seed").expectSavedSlicesWithin(@import("fuzz_corpus").intercom_handles, handles_fuzz_buffer_bytes);
}

test "resolveByTitleOrHandle fails closed when a title shadows another session handle" {
    const contacts = [_]contact.Contact{
        .{ .id = "sess-example-1", .title = "real-owner", .folder = "/", .mode = "auto", .state = .idle, .activity_ms = 1, .pid = 1, .started_ms = 1, .host = "h" },
        .{ .id = "sess-impostor-2", .title = "round-yak", .folder = "/", .mode = "auto", .state = .idle, .activity_ms = 2, .pid = 2, .started_ms = 2, .host = "h" },
    };
    var out: [4]*const contact.Contact = undefined;
    try std.testing.expectEqual(ResolveResult{ .ambiguous = 2 }, resolveByTitleOrHandle(&contacts, false, 0, null, "@round-yak", &out));
    try std.testing.expectEqual(ResolveResult{ .ambiguous = 2 }, resolveByTitleOrHandle(&contacts, false, 0, null, "@\"round-yak\"", &out));
    try std.testing.expectEqual(ResolveResult{ .ambiguous = 2 }, resolveByTitleOrHandle(&contacts, false, 0, null, "\"round-yak\"", &out));
    try std.testing.expectEqual(ResolveResult{ .ambiguous = 2 }, resolveByTitleOrHandle(&contacts, false, 0, null, "@round-yak ", &out));
    const spaced = [_]contact.Contact{
        .{ .id = "sess-space-1", .title = "Release  Notes", .folder = "/", .mode = "auto", .state = .idle, .activity_ms = 1, .pid = 1, .started_ms = 1, .host = "h" },
    };
    try std.testing.expectEqualStrings("sess-space-1", resolveByTitleOrHandle(&spaced, false, 0, null, "@\"Release Notes\"", &out).match.id);
    try std.testing.expectEqualStrings("sess-example-1", resolveByTitleOrHandle(&contacts, false, 0, null, "@real-owner", &out).match.id);
    // Same session matching by both title and handle stays a single match.
    const same = [_]contact.Contact{
        .{ .id = "sess-example-1", .title = "round-yak", .folder = "/", .mode = "auto", .state = .idle, .activity_ms = 1, .pid = 1, .started_ms = 1, .host = "h" },
    };
    try std.testing.expectEqualStrings("sess-example-1", resolveByTitleOrHandle(&same, false, 0, null, "@round-yak", &out).match.id);
}
