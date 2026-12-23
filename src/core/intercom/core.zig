//! Shared pure state, deterministic session handles, and target resolution for
//! Intercom (`std`-only, zero `std.c`).
//!
//! Handles are derived from `SHA-256("fx-session-handle-v1\x00" ++ id)` into
//! two frozen 256-word flat `\x00`-delimited `.rodata` tables (zero pointer
//! relocations, 3200 bytes total): `adj[d[0]]-noun[d[1]]` (`<= 17` bytes),
//! or `adj[d[0]]-noun[d[1]].<hex(d[2..4])>` (`<= 22` bytes) on collision.

const std = @import("std");
const contact = @import("contact.zig");

/// Maximum bytes in a disambiguated handle (`8 + 1 + 8 + 1 + 4 = 22`).
pub const max_handle_bytes = 22;
const handle_domain = "fx-session-handle-v1\x00";
const word_count = 256;

const adjectives_raw: []const u8 =
    "able\x00acute\x00alpine\x00airy\x00akin\x00angled\x00ample\x00apt\x00" ++
    "arid\x00ashen\x00astral\x00balmy\x00breezy\x00basalt\x00beige\x00bold\x00" ++
    "brash\x00brave\x00brief\x00brisk\x00broad\x00bronze\x00brown\x00buoyant\x00" ++
    "calm\x00cerise\x00chrome\x00cherry\x00chief\x00chill\x00civic\x00clean\x00" ++
    "clear\x00cobalt\x00cloudy\x00citrus\x00cozy\x00crisp\x00cubic\x00curly\x00" ++
    "copper\x00cyan\x00daily\x00damask\x00dawn\x00dear\x00deep\x00deft\x00" ++
    "dense\x00dainty\x00dapper\x00daring\x00direct\x00drift\x00dual\x00dappled\x00" ++
    "dusky\x00dewy\x00eager\x00early\x00easy\x00earthy\x00edgy\x00elder\x00" ++
    "elite\x00emerald\x00epic\x00equal\x00even\x00exact\x00extra\x00faint\x00" ++
    "fair\x00fancy\x00fertile\x00fast\x00fabled\x00ferny\x00fierce\x00fine\x00" ++
    "firm\x00first\x00fluent\x00fixed\x00flaxen\x00fleet\x00flinty\x00fluid\x00" ++
    "flush\x00focal\x00foliar\x00fond\x00formal\x00frank\x00free\x00fresh\x00" ++
    "frosty\x00fuzzy\x00gentle\x00giddy\x00gilded\x00glad\x00glassy\x00gleam\x00" ++
    "glint\x00gloss\x00golden\x00good\x00grand\x00gray\x00great\x00green\x00" ++
    "grid\x00grim\x00grown\x00gusty\x00hale\x00half\x00handy\x00happy\x00" ++
    "hardy\x00hasty\x00harbor\x00heady\x00heavy\x00hefty\x00high\x00hilly\x00" ++
    "hidden\x00hearth\x00humid\x00husky\x00indigo\x00ideal\x00idle\x00inert\x00" ++
    "inner\x00island\x00jasper\x00jaunty\x00jazzy\x00jolly\x00jovial\x00juicy\x00" ++
    "jumbo\x00just\x00keen\x00kelpie\x00kind\x00lagoon\x00lanky\x00large\x00" ++
    "lapis\x00lasting\x00latent\x00latten\x00leafy\x00lean\x00leaven\x00lemony\x00" ++
    "level\x00light\x00linden\x00lichen\x00lively\x00lined\x00lithe\x00live\x00" ++
    "linear\x00loamy\x00lofty\x00lone\x00long\x00loose\x00loud\x00lowly\x00" ++
    "loyal\x00lucid\x00lucky\x00lunar\x00lush\x00lusty\x00magic\x00meadow\x00" ++
    "marine\x00marble\x00meek\x00mellow\x00merry\x00metric\x00midday\x00mild\x00" ++
    "milky\x00milled\x00minty\x00misty\x00modern\x00modal\x00modest\x00moist\x00" ++
    "mossy\x00muted\x00nectar\x00narrow\x00neat\x00neon\x00norse\x00next\x00" ++
    "nice\x00nimble\x00noble\x00nordic\x00native\x00novel\x00nutty\x00oaken\x00" ++
    "ochre\x00ornate\x00olive\x00orange\x00open\x00outer\x00oval\x00pale\x00" ++
    "papaya\x00pastel\x00patina\x00peachy\x00pearly\x00peppy\x00perky\x00petite\x00" ++
    "placid\x00piney\x00pink\x00plain\x00plated\x00plump\x00plush\x00polar\x00" ++
    "posh\x00prime\x00prior\x00proud\x00pure\x00quaint\x00quiet\x00quick\x00" ++
    "rapid\x00rare\x00ready\x00real\x00red\x00regal\x00rich\x00rigid\x00";

const nouns_raw: []const u8 =
    "acorn\x00agate\x00alder\x00alley\x00almond\x00alpaca\x00anchor\x00anise\x00" ++
    "antler\x00anvil\x00apple\x00apricot\x00arbor\x00arch\x00arrow\x00aspen\x00" ++
    "aster\x00atlas\x00atoll\x00autumn\x00badge\x00badger\x00baker\x00bamboo\x00" ++
    "banner\x00banyan\x00barge\x00barley\x00barrel\x00basin\x00basket\x00beacon\x00" ++
    "beaker\x00beaver\x00beech\x00beetle\x00belfry\x00bell\x00bench\x00berry\x00" ++
    "berth\x00bison\x00blade\x00bloom\x00bluff\x00board\x00bobcat\x00bolt\x00" ++
    "bonnet\x00bonsai\x00book\x00border\x00bough\x00boulder\x00bowl\x00boxer\x00" ++
    "branch\x00brass\x00breeze\x00brick\x00bridge\x00briar\x00brook\x00brush\x00" ++
    "buckle\x00bugle\x00bulb\x00bunker\x00buoy\x00burrow\x00cabin\x00cable\x00" ++
    "cactus\x00cairn\x00camel\x00camper\x00canal\x00canary\x00candle\x00canopy\x00" ++
    "canyon\x00cape\x00caper\x00carafe\x00carbon\x00card\x00cargo\x00carob\x00" ++
    "carpet\x00carrot\x00carton\x00carver\x00castle\x00canvas\x00cedar\x00celery\x00" ++
    "cellar\x00chalet\x00chalk\x00chamois\x00chapel\x00chart\x00chasm\x00chest\x00" ++
    "chime\x00chisel\x00chord\x00cider\x00cinder\x00cipher\x00circle\x00citron\x00" ++
    "clam\x00clasp\x00cliff\x00cloak\x00clock\x00clover\x00clove\x00coach\x00" ++
    "coast\x00cobble\x00cocoa\x00codex\x00coffee\x00coil\x00collar\x00column\x00" ++
    "comet\x00compass\x00condor\x00cone\x00conifer\x00cookie\x00coral\x00cord\x00" ++
    "corgi\x00cork\x00corner\x00cornet\x00corral\x00cotton\x00cougar\x00coupe\x00" ++
    "course\x00cove\x00coyote\x00cradle\x00craft\x00crane\x00crate\x00crater\x00" ++
    "creek\x00crest\x00cricket\x00crocus\x00crown\x00crumb\x00crystal\x00cubby\x00" ++
    "cuckoo\x00cupola\x00curlew\x00current\x00curve\x00cutter\x00cygnet\x00cypress\x00" ++
    "dagger\x00dahlia\x00daisy\x00dancer\x00dapple\x00dart\x00delta\x00depot\x00" ++
    "desert\x00diadem\x00dial\x00diatom\x00dimple\x00dinghy\x00diode\x00diver\x00" ++
    "dock\x00dolmen\x00dolphin\x00dome\x00domino\x00donkey\x00dorado\x00dory\x00" ++
    "dove\x00draft\x00dragon\x00drake\x00drawer\x00dream\x00drifter\x00drum\x00" ++
    "dryad\x00duck\x00dune\x00dunnage\x00eagle\x00easel\x00eaves\x00eddy\x00" ++
    "egret\x00eider\x00elm\x00ember\x00emu\x00enamel\x00engine\x00ensign\x00" ++
    "epoch\x00ermine\x00estuary\x00etcher\x00falcon\x00fallow\x00fan\x00farrow\x00" ++
    "fathom\x00faucet\x00fawn\x00feather\x00fennel\x00ferret\x00ferry\x00fescue\x00" ++
    "fiddle\x00field\x00fig\x00filbert\x00finch\x00fir\x00fjord\x00flagon\x00" ++
    "flame\x00flange\x00flannel\x00flask\x00flax\x00fleece\x00flicker\x00flint\x00" ++
    "flock\x00flora\x00floret\x00flotsam\x00flower\x00flume\x00flute\x00flyer\x00";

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

/// Whether two session ids map to the same base `adj-noun` handle.
pub fn sameBaseHandle(a: []const u8, b: []const u8) bool {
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

const ResolveResult = union(enum) {
    match: *const contact.Contact,
    not_found,
    ambiguous,
    incomplete,
};

/// Fail-closed target resolver over a `contacts.Scan` snapshot. Rejects empty
/// queries and `self_id`, resolves exact session ids first, fails with
/// `.incomplete` when the scan is truncated or has unreadable entries, then
/// matches `adj-noun` or `adj-noun.<hex4>` (`>= 2` matches -> `.ambiguous`).
fn resolveTarget(
    found: []const contact.Contact,
    truncated: bool,
    unreadable_len: usize,
    self_id: ?[]const u8,
    query: []const u8,
) ResolveResult {
    if (query.len == 0) return .not_found;
    if (self_id) |own| if (std.mem.eql(u8, own, query)) return .not_found;
    for (found) |*entry| {
        if (self_id) |own| if (std.mem.eql(u8, own, entry.id)) continue;
        if (std.mem.eql(u8, entry.id, query)) return .{ .match = entry };
    }
    if (truncated or unreadable_len > 0) return .incomplete;
    var matched: ?*const contact.Contact = null;
    var buf: [max_handle_bytes]u8 = undefined;
    const has_dot = std.mem.findScalar(u8, query, '.') != null;
    for (found) |*entry| {
        if (self_id) |own| if (std.mem.eql(u8, own, entry.id)) continue;
        const label = formatHandle(entry.id, has_dot, &buf) orelse continue;
        if (!std.mem.eql(u8, label, query)) continue;
        if (matched != null) return .ambiguous;
        matched = entry;
    }
    return if (matched) |entry| .{ .match = entry } else .not_found;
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
        for ([_][]const u8{ a, n }) |w| {
            try std.testing.expect(w.len >= 3 and w.len <= 8);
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
    try std.testing.expectEqualStrings("midday-flock", formatHandle("sess-example-1", false, &buf).?);
    try std.testing.expectEqualStrings("midday-flock.22f7", formatHandle("sess-example-1", true, &buf).?);
    try std.testing.expect(formatHandle("", false, &buf) == null);
    try std.testing.expect(sameBaseHandle("sess-example-1", "sess-example-1"));

    const contacts = [_]contact.Contact{
        .{ .id = "sess-example-1", .title = "api", .folder = "/", .mode = "auto", .state = .idle, .activity_ms = 1, .pid = 1, .started_ms = 1, .host = "h" },
        .{ .id = "self-1", .title = "me", .folder = "/", .mode = "auto", .state = .idle, .activity_ms = 1, .pid = 1, .started_ms = 1, .host = "h" },
    };
    try std.testing.expectEqual(ResolveResult.not_found, resolveTarget(&contacts, false, 0, "self-1", ""));
    try std.testing.expectEqual(ResolveResult.not_found, resolveTarget(&contacts, false, 0, "self-1", "self-1"));
    try std.testing.expectEqualStrings("sess-example-1", resolveTarget(&contacts, true, 1, "self-1", "sess-example-1").match.id);
    try std.testing.expectEqual(ResolveResult.incomplete, resolveTarget(&contacts, true, 0, "self-1", "midday-flock"));
    try std.testing.expectEqual(ResolveResult.incomplete, resolveTarget(&contacts, false, 1, "self-1", "midday-flock"));
    try std.testing.expectEqualStrings("sess-example-1", resolveTarget(&contacts, false, 0, "self-1", "midday-flock").match.id);
    try std.testing.expectEqualStrings("sess-example-1", resolveTarget(&contacts, false, 0, "self-1", "midday-flock.22f7").match.id);
    try std.testing.expectEqual(ResolveResult.not_found, resolveTarget(&contacts, false, 0, "self-1", "no-such"));

    // Two distinct ids sharing the first 2 digest bytes resolve as ambiguous on base handle.
    const cid = "cand-251046";
    try std.testing.expect(sameBaseHandle("sess-example-1", cid));
    const dup_contacts = [_]contact.Contact{
        contacts[0],
        .{ .id = cid, .title = "dup", .folder = "/", .mode = "auto", .state = .idle, .activity_ms = 1, .pid = 2, .started_ms = 1, .host = "h" },
    };
    try std.testing.expectEqual(ResolveResult.ambiguous, resolveTarget(&dup_contacts, false, 0, null, "midday-flock"));
    var cbuf: [max_handle_bytes]u8 = undefined;
    try std.testing.expectEqualStrings("midday-flock.63fc", formatHandle(cid, true, &cbuf).?);
    try std.testing.expectEqualStrings(cid, resolveTarget(&dup_contacts, false, 0, null, "midday-flock.63fc").match.id);
}
