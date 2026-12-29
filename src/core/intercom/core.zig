//! Shared pure state and target resolution for Intercom (`std`-only, zero
//! `std.c`).
//!
//! Sessions are addressed strictly by session title (`resolveByTitle`) or
//! immutable `session_id` (`resolveTarget`).

const std = @import("std");
const contact = @import("contact.zig");
const sys = @import("sys.zig");

const TargetQuery = union(enum) {
    id: []const u8,
};

pub const ResolveResult = union(enum) {
    match: *const contact.Contact,
    not_found,
    ambiguous: usize,
    incomplete,
};

/// Fail-closed target resolver over a `contacts.Scan` snapshot. Resolves an
/// exact `TargetQuery.id` (ignoring empty queries and `self_id`), returning
/// `.match` when found even on partial scans, or `.incomplete` when absent and
/// `truncated` or `unreadable_len > 0` (otherwise `.not_found`).
pub fn resolveTarget(
    found: []const contact.Contact,
    truncated: bool,
    unreadable_len: usize,
    self_id: ?[]const u8,
    query: TargetQuery,
    out: []*const contact.Contact,
) ResolveResult {
    _ = out;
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
pub fn resolveByTitle(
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
/// ASCII whitespace so title and id lookups share one normalized query.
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

test "resolveTarget resolves exact session_id fail-closed" {
    const contacts = [_]contact.Contact{
        .{ .id = "sess-example-1", .title = "api", .folder = "/", .mode = "auto", .state = .idle, .activity_ms = 1, .pid = 1, .started_ms = 1, .host = "h" },
        .{ .id = "self-1", .title = "me", .folder = "/", .mode = "auto", .state = .idle, .activity_ms = 1, .pid = 1, .started_ms = 1, .host = "h" },
    };
    var candidates: [4]*const contact.Contact = undefined;
    try std.testing.expectEqual(ResolveResult.not_found, resolveTarget(&contacts, false, 0, "self-1", .{ .id = "" }, &candidates));
    try std.testing.expectEqual(ResolveResult.not_found, resolveTarget(&contacts, false, 0, "self-1", .{ .id = "self-1" }, &candidates));
    try std.testing.expectEqual(ResolveResult.not_found, resolveTarget(&contacts, true, 1, "self-1", .{ .id = "self-1" }, &candidates));
    try std.testing.expectEqualStrings("sess-example-1", resolveTarget(&contacts, true, 1, "self-1", .{ .id = "sess-example-1" }, &candidates).match.id);
    try std.testing.expectEqual(ResolveResult.not_found, resolveTarget(&contacts, false, 0, "self-1", .{ .id = "no-such" }, &candidates));
    try std.testing.expectEqual(ResolveResult.incomplete, resolveTarget(&contacts, true, 0, "self-1", .{ .id = "no-such" }, &candidates));
    try std.testing.expectEqual(ResolveResult.incomplete, resolveTarget(&contacts, false, 1, "self-1", .{ .id = "no-such" }, &candidates));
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

fn isLowerHex(c: u8) bool {
    return (c >= '0' and c <= '9') or (c >= 'a' and c <= 'f');
}

test "resolveByTitle matches quoted and collapsed-whitespace titles and flags duplicates" {
    const contacts = [_]contact.Contact{
        .{ .id = "sess-rel-1", .title = "Release  Notes", .folder = "/", .mode = "auto", .state = .idle, .activity_ms = 1, .pid = 1, .started_ms = 1, .host = "h" },
        .{ .id = "sess-dup-1", .title = "API Server", .folder = "/", .mode = "auto", .state = .idle, .activity_ms = 2, .pid = 2, .started_ms = 2, .host = "h" },
        .{ .id = "sess-dup-2", .title = "api  server", .folder = "/", .mode = "auto", .state = .idle, .activity_ms = 3, .pid = 3, .started_ms = 3, .host = "h" },
    };
    var out: [4]*const contact.Contact = undefined;
    try std.testing.expectEqualStrings("Release Notes", normalizeTargetQuery(" @\"Release Notes\" "));
    try std.testing.expect(titlesMatchNormalized("Release  Notes", "@\"release notes\""));
    try std.testing.expectEqualStrings("sess-rel-1", resolveByTitle(&contacts, false, 0, null, "@\"Release Notes\"", &out).match.id);
    try std.testing.expectEqualStrings("sess-rel-1", resolveByTitle(&contacts, false, 0, null, "Release  Notes", &out).match.id);
    try std.testing.expectEqual(ResolveResult{ .ambiguous = 2 }, resolveByTitle(&contacts, false, 0, null, "@\"API Server\"", &out));
    try std.testing.expectEqualStrings("sess-dup-1", out[0].id);
    try std.testing.expectEqualStrings("sess-dup-2", out[1].id);
}
