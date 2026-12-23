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
