//! Shared pure state, deterministic session handles, and target resolution for
//! Intercom (`std`-only, zero `std.c`).
//!
//! Handles are derived from `SHA-256("fx-session-handle-v1\x00" ++ id)` into
//! two frozen 256-word flat `\x00`-delimited `.rodata` tables (zero pointer
//! relocations, 3239 bytes total): `adj[d[0]]-noun[d[1]]` (`<= 15` bytes),
//! or `adj[d[0]]-noun[d[1]].<hex(d[2..4])>` (`<= 20` bytes) on collision.

const std = @import("std");
const contact = @import("contact.zig");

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
    "pansy\x00papaya\x00parrot\x00pebble\x00pelican\x00peony\x00pepper\x00perch\x00" ++
    "petal\x00puffin\x00quail\x00quarry\x00quince\x00quiver\x00rabbit\x00radish\x00" ++
    "raptor\x00raven\x00redwood\x00reef\x00ribbon\x00ridge\x00river\x00robin\x00" ++
    "rowan\x00ruby\x00saffron\x00salmon\x00sandal\x00sequoia\x00sesame\x00shell\x00" ++
    "shrew\x00sorrel\x00sparrow\x00spruce\x00star\x00summit\x00swift\x00teacup\x00" ++
    "tern\x00thistle\x00thrush\x00thyme\x00tiger\x00timber\x00topaz\x00toucan\x00" ++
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

const ResolveResult = union(enum) {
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
fn resolveTarget(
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

/// Last-observed chat fields for one offered session slot. Comparing against
/// `RecordState` avoids re-serializing and hashing an unchanged contact on
/// every main-loop tick.
pub const RecordState = struct {
    title_hash: [32]u8 = @splat(0),
    title_len: u16 = 0,
    mode_hash: u64 = 0,
    state: contact.State = .idle,
    blocked: ?contact.Blocked = null,
    activity_ms: i64 = 0,
    initialized: bool = false,
    dirty: bool = true,

    /// Updates `self` from the current chat snapshot. Marks `dirty = true` and
    /// refreshes `activity_ms` whenever title, mode, state, or blocked changes.
    pub fn update(
        self: *RecordState,
        title: []const u8,
        mode: []const u8,
        state: contact.State,
        blocked: ?contact.Blocked,
        now_ms: i64,
    ) void {
        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(title, &digest, .{});
        const mode_hash = std.hash.Wyhash.hash(0, mode);
        const len: u16 = @intCast(@min(title.len, contact.max_title_bytes));
        const changed = !self.initialized or
            self.title_len != len or
            self.mode_hash != mode_hash or
            self.state != state or
            self.blocked != blocked or
            !std.mem.eql(u8, &self.title_hash, &digest);
        if (!changed) return;
        self.title_hash = digest;
        self.title_len = len;
        self.mode_hash = mode_hash;
        self.state = state;
        self.blocked = blocked;
        self.activity_ms = now_ms;
        self.initialized = true;
        self.dirty = true;
    }
};

test "RecordState marks dirty only on observed field changes" {
    var rs: RecordState = .{};
    rs.update("api", "auto", .idle, null, 100);
    try std.testing.expect(rs.dirty);
    try std.testing.expectEqual(@as(i64, 100), rs.activity_ms);
    rs.dirty = false;
    rs.update("api", "auto", .idle, null, 200);
    try std.testing.expect(!rs.dirty);
    try std.testing.expectEqual(@as(i64, 100), rs.activity_ms);
    rs.update("api", "auto", .working, null, 300);
    try std.testing.expect(rs.dirty);
    try std.testing.expectEqual(@as(i64, 300), rs.activity_ms);
}

test "handle wordlists are 256 unique lowercase 3-8 byte words without reserved names" {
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
