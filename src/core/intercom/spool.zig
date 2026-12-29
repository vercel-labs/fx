//! Crash-safe filesystem spool for Intercom peer messages (zero direct
//! `std.c` imports; `std.os.linux` on Linux, `std.posix.system` on macOS).
//!
//! Layout under `<fx home>/intercom/v2/<scope>/` (scoped to the local boot +
//! PID namespace so shared homes with non-coherent `flock` cannot cross-retire
//! live inboxes):
//!   `inbox/.retire.lock`              (non-unlinked flock: EX enqueue and audit)
//!   `inbox/<hash64>/drain.lock`       (non-unlinked exclusive receiver flock)
//!   `inbox/<hash64>/{tmp,new,ack}/`   (0o700 private directories)
//!   `.gc/<hash64>.<rand16>/`          (staging area swept by TTL / doctor)
//!
//! `<hash64>` is `hex(SHA-256("fx-intercom-inbox-v1\x00" ++ session_id))`,
//! eliminating case-sensitivity aliasing on APFS while staying 64 bytes wide.
//!
//! Enqueued files are named `<sent_hex16>-<msg_id32>-<sender_hex16>.json`
//! (71 bytes total), so lexicographical sorting matches send order.
//! Ack files are scoped by sender as `<sender_hex16>-<msg_id32>.json`
//! (54 bytes total), preventing cross-sender idempotency collisions.
//! Durability matches fx's repository-wide RULES D1 `fsync` contract.
//!
//! Wire schemas follow the canonical walkie-talkie contract verbatim:
//! - `SpoolMessage` (15 fields, `<= 64 KiB` encoded JSON):
//!   `version`, `msg_id`, `source` (`"intercom"|"cli"`), `from_id`, `from_name`,
//!   `from_mode` (`"ask"|"auto"|"full-access"`), `to_id`, `sent_ms`,
//!   `hop` (`0..=16`), `reply_to?` (`1..=128 B`), `host` (`1..=255 B`), `body`,
//!   `notify_when_idle?`, `user_intent?` (`<= 4 KiB`), `from_started_ms?` (`>= 0`).
//! - `AckRecord` (7 fields, `<= 1 KiB` encoded JSON):
//!   `version`, `msg_id`, `status` (`"delivered"|"denied"|"rejected"|"expired"`),
//!   `reason?` (`1..=32 B [a-z0-9_]`), `seq?`, `at_ms`, `body_hash?` (`64 hex`).

const std = @import("std");
const contact = @import("contact.zig");
const contacts = @import("contacts.zig");
const core = @import("core.zig");
const sys = @import("sys.zig");

const Allocator = std.mem.Allocator;
const Io = std.Io;

const DirStamp = sys.DirStamp;
const StrictString = contact.StrictString;
const StrictInt = contact.StrictInt;

const version: i64 = 1;
const inbox_domain = "fx-intercom-inbox-v1\x00";
const inbox_dir_name = "inbox";
const gc_dir_name = ".gc";
const retire_lock_name = ".retire.lock";
const drain_lock_name = "drain.lock";
const tmp_dir_name = "tmp";
const new_dir_name = "new";
const ack_dir_name = "ack";
const watches_file_name = "watches.json";

pub const max_message_bytes = 64 * 1024;
const max_ack_bytes = 1024;
const max_watches_bytes = 16_384;
const max_name_bytes = 128;
pub const max_reply_to_bytes = 128;
pub const max_user_intent_bytes = 4 * 1024;
const max_reason_bytes = 32;
pub const max_hop: u8 = core.max_hop;
pub const msg_id_bytes = 32;
const inbox_hash_bytes = 64;
pub const file_name_bytes = 16 + 1 + 32 + 1 + 16 + 5; // 71
const legacy_ack_file_name_bytes = msg_id_bytes + 5; // 37 (`<msg_id32>.json`)
const ack_file_name_bytes = 16 + 1 + msg_id_bytes + 5; // 54 (`<sender_hex16>-<msg_id32>.json`)
const tmp_file_name_bytes = 16 + 1 + msg_id_bytes + 1 + 16 + 8; // 74 (`<sender_hex16>-<msg_id32>-<rand16>.ack.tmp`)

pub const max_total_pending = 32;
pub const max_sender_pending = 8;
const max_new_dir_bytes: u64 = 2 * 1024 * 1024;
pub const max_scan_entries = 256;
const max_ack_entries = 1024;
const max_sweep_scan_entries = 4096;
const max_gc_delete_depth = 4;
const max_gc_delete_entries = 1024;
const enqueue_lock_budget_ms: i64 = 200;
const enqueue_lock_initial_backoff_ms: i64 = 1;
const enqueue_lock_max_backoff_ms: i64 = 16;

const tmp_ttl_ns: i128 = std.time.ns_per_hour;
const new_ttl_ns: i128 = 24 * std.time.ns_per_hour;
const ack_ttl_ns: i128 = 24 * std.time.ns_per_hour;
const gc_ttl_ns: i128 = 7 * 24 * std.time.ns_per_hour;
// Maximum forward clock skew (24 hours, matching `new_ttl_ns`) inherited from
// a pending `new/` entry when computing `enqueue`'s monotonic `sent_ms`. Any
// pending entry strictly beyond `now_ms +| max_clock_skew_ms` is ignored so a
// single `i64::MAX` timestamp cannot pin subsequent filenames.
const max_clock_skew_ms: i64 = 24 * std.time.ms_per_hour;

pub const SenderMode = enum {
    ask,
    auto,
    full_access,

    pub fn label(self: SenderMode) []const u8 {
        return switch (self) {
            .ask => "ask",
            .auto => "auto",
            .full_access => "full-access",
        };
    }

    pub fn parse(raw: []const u8) ?SenderMode {
        if (std.mem.eql(u8, raw, "ask")) return .ask;
        if (std.mem.eql(u8, raw, "auto")) return .auto;
        if (std.mem.eql(u8, raw, "full-access")) return .full_access;
        return null;
    }
};

pub const Source = enum { intercom, cli };

pub const SpoolMessage = struct {
    msg_id: []const u8,
    source: Source,
    from_id: []const u8,
    from_name: []const u8,
    from_mode: SenderMode,
    to_id: []const u8,
    sent_ms: i64,
    hop: u8,
    reply_to: ?[]const u8 = null,
    host: []const u8,
    body: []const u8,
    notify_when_idle: bool = false,
    /// Optional host-authored canonical root-user intent from a clean
    /// hop-0, same-workspace, same-class sending turn (`<= 4 KiB`).
    user_intent: ?[]const u8 = null,
    /// Optional sender launch timestamp binding `user_intent` to a live
    /// instance when a session ID is resumed.
    from_started_ms: ?i64 = null,
};

pub const AckStatus = enum { delivered, denied, rejected, expired };

const AckRecord = struct {
    msg_id: []const u8,
    status: AckStatus,
    reason: ?[]const u8 = null,
    seq: ?u64 = null,
    at_ms: i64,
    /// Optional lowercase hex SHA-256 of the acknowledged message body for
    /// post-ack idempotency-key conflict detection.
    body_hash: ?[64]u8 = null,
};

const ReadMessageResult = union(enum) {
    ok: SpoolMessage,
    invalid,
    hop_limit,
    read_error,
};

const ReadAckResult = union(enum) {
    found: AckRecord,
    not_found,
    invalid,
    read_error,
};

const PendingBodyMatch = enum {
    match,
    mismatch,
    not_found,
    invalid,
    read_error,
};

const DecodeError = error{ Invalid, Incompatible, OutOfMemory };

const WireMessage = struct {
    version: i64,
    msg_id: []const u8,
    source: []const u8,
    from_id: []const u8,
    from_name: []const u8,
    from_mode: []const u8,
    to_id: []const u8,
    sent_ms: i64,
    hop: u8,
    reply_to: ?[]const u8 = null,
    host: []const u8,
    body: []const u8,
    notify_when_idle: ?bool = null,
    user_intent: ?[]const u8 = null,
    from_started_ms: ?i64 = null,
};

const WireAck = struct {
    version: i64,
    msg_id: []const u8,
    status: []const u8,
    reason: ?[]const u8 = null,
    seq: ?u64 = null,
    at_ms: i64,
    body_hash: ?[]const u8 = null,
};

const WireMessageDecode = struct {
    version: StrictInt(i64),
    msg_id: StrictString,
    source: StrictString,
    from_id: StrictString,
    from_name: StrictString,
    from_mode: StrictString,
    to_id: StrictString,
    sent_ms: StrictInt(i64),
    hop: StrictInt(u8),
    reply_to: ?StrictString = null,
    host: StrictString,
    body: StrictString,
    notify_when_idle: ?bool = null,
    user_intent: ?StrictString = null,
    from_started_ms: ?StrictInt(i64) = null,
};

const WireAckDecode = struct {
    version: StrictInt(i64),
    msg_id: StrictString,
    status: StrictString,
    reason: ?StrictString = null,
    seq: ?StrictInt(u64) = null,
    at_ms: StrictInt(i64),
    body_hash: ?StrictString = null,
};

fn validMsgId(id: []const u8) bool {
    return id.len == msg_id_bytes and sys.validHexLower(id);
}

fn validSessionId(id: []const u8) bool {
    return contact.validId(id) and !std.mem.eql(u8, id, "cli");
}

fn validSenderId(id: []const u8) bool {
    return std.mem.eql(u8, id, "cli") or validSessionId(id);
}

fn isDisallowedControl(cp: u21, allow_whitespace: bool) bool {
    if (allow_whitespace and (cp == '\t' or cp == '\n' or cp == '\r')) return false;
    return cp < 0x20 or (cp >= 0x7f and cp < 0xa0);
}

fn validUtf8Text(text: []const u8, max_len: usize, allow_whitespace: bool) bool {
    if (text.len == 0 or text.len > max_len) return false;
    var view = std.unicode.Utf8View.init(text) catch return false;
    var it = view.iterator();
    while (it.nextCodepoint()) |cp| {
        if (isDisallowedControl(cp, allow_whitespace)) return false;
    }
    return true;
}

fn validReason(reason: []const u8) bool {
    if (reason.len == 0 or reason.len > max_reason_bytes) return false;
    for (reason) |c| {
        const ok = (c >= 'a' and c <= 'z') or (c >= '0' and c <= '9') or c == '_';
        if (!ok) return false;
    }
    return true;
}

fn validMessageEnvelope(msg: SpoolMessage) bool {
    if (!validMsgId(msg.msg_id)) return false;
    const is_cli = msg.source == .cli;
    const from_is_cli = std.mem.eql(u8, msg.from_id, "cli");
    if (is_cli != from_is_cli) return false;
    if (!is_cli and !validSessionId(msg.from_id)) return false;
    if (!validSessionId(msg.to_id)) return false;
    if (std.mem.eql(u8, msg.from_id, msg.to_id)) return false;
    if (!validUtf8Text(msg.from_name, max_name_bytes, false)) return false;
    if (msg.sent_ms < 0) return false;
    if (msg.reply_to) |rt| if (!validUtf8Text(rt, max_reply_to_bytes, false)) return false;
    if (!validUtf8Text(msg.host, contact.max_host_bytes, false)) return false;
    if (!validUtf8Text(msg.body, max_message_bytes, true)) return false;
    if (msg.user_intent) |ui| if (!validUtf8Text(ui, max_user_intent_bytes, true)) return false;
    if (msg.from_started_ms) |s| if (s < 0) return false;
    return true;
}

fn validMessage(msg: SpoolMessage) bool {
    return validMessageEnvelope(msg) and msg.hop <= max_hop;
}

fn validAck(ack: AckRecord) bool {
    if (!validMsgId(ack.msg_id)) return false;
    if (ack.at_ms < 0) return false;
    if (ack.reason) |r| if (!validReason(r)) return false;
    if (ack.body_hash) |*h| if (!sys.validHexLower(h)) return false;
    return true;
}

/// Returns the lowercase hexadecimal SHA-256 digest of a spool message `body`.
fn computeBodyHash(body: []const u8) [64]u8 {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(body, &digest, .{});
    return std.fmt.bytesToHex(digest, .lower);
}

/// Whether `ack` carries a `body_hash` matching `SHA-256(body)`. Fails closed
/// (`false`) when `ack.body_hash` is absent so legacy or unhashed acks cannot
/// silently satisfy a post-ack idempotency-key body check.
pub fn ackBodyHashMatches(ack: AckRecord, body: []const u8) bool {
    const expected = ack.body_hash orelse return false;
    const actual = computeBodyHash(body);
    return std.mem.eql(u8, &expected, &actual);
}

fn encodeMessageFixed(msg: SpoolMessage, buf: *[max_message_bytes]u8) error{ Invalid, MessageTooLarge }![]const u8 {
    if (!validMessage(msg)) return error.Invalid;
    var w: Io.Writer = .fixed(buf);
    std.json.Stringify.value(WireMessage{
        .version = version,
        .msg_id = msg.msg_id,
        .source = @tagName(msg.source),
        .from_id = msg.from_id,
        .from_name = msg.from_name,
        .from_mode = msg.from_mode.label(),
        .to_id = msg.to_id,
        .sent_ms = msg.sent_ms,
        .hop = msg.hop,
        .reply_to = msg.reply_to,
        .host = msg.host,
        .body = msg.body,
        .notify_when_idle = if (msg.notify_when_idle) true else null,
        .user_intent = msg.user_intent,
        .from_started_ms = msg.from_started_ms,
    }, .{ .emit_null_optional_fields = false }, &w) catch |err| switch (err) {
        error.WriteFailed => return error.MessageTooLarge,
    };
    return w.buffered();
}

fn decodeMessageEnvelope(arena: Allocator, bytes: []const u8) DecodeError!SpoolMessage {
    if (bytes.len > max_message_bytes or !std.unicode.utf8ValidateSlice(bytes)) return error.Invalid;
    try checkVersion(arena, bytes, max_message_bytes);
    const wire = std.json.parseFromSliceLeaky(WireMessageDecode, arena, bytes, .{
        .ignore_unknown_fields = true,
        .max_value_len = max_message_bytes,
        .allocate = .alloc_always,
        .duplicate_field_behavior = .@"error",
    }) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else error.Invalid;
    const source = std.meta.stringToEnum(Source, wire.source.value) orelse return error.Invalid;
    const mode = SenderMode.parse(wire.from_mode.value) orelse return error.Invalid;
    const msg: SpoolMessage = .{
        .msg_id = wire.msg_id.value,
        .source = source,
        .from_id = wire.from_id.value,
        .from_name = wire.from_name.value,
        .from_mode = mode,
        .to_id = wire.to_id.value,
        .sent_ms = wire.sent_ms.value,
        .hop = wire.hop.value,
        .reply_to = if (wire.reply_to) |rt| rt.value else null,
        .host = wire.host.value,
        .body = wire.body.value,
        .notify_when_idle = wire.notify_when_idle orelse false,
        .user_intent = if (wire.user_intent) |ui| ui.value else null,
        .from_started_ms = if (wire.from_started_ms) |s| s.value else null,
    };
    if (!validMessageEnvelope(msg)) return error.Invalid;
    return msg;
}

fn decodeMessage(arena: Allocator, bytes: []const u8) DecodeError!SpoolMessage {
    const msg = try decodeMessageEnvelope(arena, bytes);
    if (msg.hop > max_hop) return error.Invalid;
    return msg;
}

fn encodeAck(ack: AckRecord, writer: *Io.Writer) (Io.Writer.Error || error{Invalid})!void {
    if (!validAck(ack)) return error.Invalid;
    const body_hash: ?[]const u8 = if (ack.body_hash) |*h| h else null;
    try std.json.Stringify.value(WireAck{
        .version = version,
        .msg_id = ack.msg_id,
        .status = @tagName(ack.status),
        .reason = ack.reason,
        .seq = ack.seq,
        .at_ms = ack.at_ms,
        .body_hash = body_hash,
    }, .{ .emit_null_optional_fields = false }, writer);
}

fn decodeAck(arena: Allocator, bytes: []const u8) DecodeError!AckRecord {
    if (bytes.len > max_ack_bytes or !std.unicode.utf8ValidateSlice(bytes)) return error.Invalid;
    try checkVersion(arena, bytes, max_ack_bytes);
    const wire = std.json.parseFromSliceLeaky(WireAckDecode, arena, bytes, .{
        .ignore_unknown_fields = true,
        .max_value_len = max_ack_bytes,
        .allocate = .alloc_always,
        .duplicate_field_behavior = .@"error",
    }) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else error.Invalid;
    const status = std.meta.stringToEnum(AckStatus, wire.status.value) orelse return error.Invalid;
    var body_hash: ?[64]u8 = null;
    if (wire.body_hash) |bh| {
        if (bh.value.len != 64 or !sys.validHexLower(bh.value)) return error.Invalid;
        body_hash = bh.value[0..64].*;
    }
    const ack: AckRecord = .{
        .msg_id = wire.msg_id.value,
        .status = status,
        .reason = if (wire.reason) |r| r.value else null,
        .seq = if (wire.seq) |s| s.value else null,
        .at_ms = wire.at_ms.value,
        .body_hash = body_hash,
    };
    if (!validAck(ack)) return error.Invalid;
    return ack;
}

fn checkVersion(arena: Allocator, bytes: []const u8, max_len: usize) DecodeError!void {
    const Versioned = struct { version: ?StrictInt(i64) = null };
    const head = std.json.parseFromSliceLeaky(Versioned, arena, bytes, .{
        .ignore_unknown_fields = true,
        .max_value_len = max_len,
        .duplicate_field_behavior = .@"error",
    }) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else error.Invalid;
    const found = (head.version orelse return error.Invalid).value;
    if (found != version) return error.Incompatible;
}

fn inboxDirHash(session_id: []const u8, out: *[inbox_hash_bytes]u8) []const u8 {
    var hasher = std.crypto.hash.sha2.Sha256.init(.{});
    hasher.update(inbox_domain);
    hasher.update(session_id);
    var digest: [32]u8 = undefined;
    hasher.final(&digest);
    out.* = std.fmt.bytesToHex(digest, .lower);
    return out[0..];
}

fn senderHash16(from_id: []const u8, out: *[16]u8) void {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(from_id, &digest, .{});
    out.* = std.fmt.bytesToHex(digest[0..8].*, .lower);
}

fn formatFileName(buf: *[file_name_bytes]u8, sent_ms: i64, msg_id: []const u8, sender_hex: *const [16]u8) ?[]const u8 {
    if (sent_ms < 0 or !validMsgId(msg_id)) return null;
    const ts: u64 = @intCast(sent_ms);
    return std.mem.print(buf, "{x:0>16}-{s}-{s}.json", .{ ts, msg_id, sender_hex }) catch unreachable;
}

const ParsedFileName = struct {
    sent_ms: i64,
    msg_id: [msg_id_bytes]u8,
    sender_hex: [16]u8,
};

pub const PendingEntry = struct {
    name_buf: [file_name_bytes]u8,
    parsed: ParsedFileName,

    pub fn name(self: *const PendingEntry) []const u8 {
        return &self.name_buf;
    }

    fn lessThan(_: void, a: PendingEntry, b: PendingEntry) bool {
        return std.mem.order(u8, &a.name_buf, &b.name_buf) == .lt;
    }
};

fn parseFileName(name: []const u8) ?ParsedFileName {
    if (name.len != file_name_bytes) return null;
    if (name[16] != '-' or name[49] != '-' or !std.mem.eql(u8, name[66..71], ".json")) return null;
    if (!sys.validHexLower(name[0..16]) or !sys.validHexLower(name[17..49]) or !sys.validHexLower(name[50..66])) return null;
    const ts = std.fmt.parseUnsigned(u64, name[0..16], 16) catch return null;
    if (ts > std.math.maxInt(i64)) return null;
    return .{
        .sent_ms = @intCast(ts),
        .msg_id = name[17..49].*,
        .sender_hex = name[50..66].*,
    };
}

fn formatAckName(buf: *[ack_file_name_bytes]u8, sender_hex: *const [16]u8, msg_id: []const u8) ?[]const u8 {
    if (!sys.validHexLower(sender_hex) or !validMsgId(msg_id)) return null;
    return sys.concatBuf(buf, &.{ sender_hex, "-", msg_id, ".json" }) catch unreachable;
}

fn formatLegacyAckName(buf: *[legacy_ack_file_name_bytes]u8, msg_id: []const u8) ?[]const u8 {
    if (!validMsgId(msg_id)) return null;
    return sys.concatBuf(buf, &.{ msg_id, ".json" }) catch unreachable;
}

const ParsedAckFileName = struct {
    sender_hex: ?[16]u8,
    msg_id: [msg_id_bytes]u8,
};

fn parseAckFileName(name: []const u8) ?ParsedAckFileName {
    if (name.len == ack_file_name_bytes) {
        if (name[16] != '-' or !std.mem.eql(u8, name[49..54], ".json")) return null;
        if (!sys.validHexLower(name[0..16]) or !validMsgId(name[17..49])) return null;
        return .{ .sender_hex = name[0..16].*, .msg_id = name[17..49].* };
    }
    if (name.len == legacy_ack_file_name_bytes) {
        if (!std.mem.eql(u8, name[32..37], ".json") or !validMsgId(name[0..32])) return null;
        return .{ .sender_hex = null, .msg_id = name[0..32].* };
    }
    return null;
}

const InboxLock = struct {
    file: Io.File,

    fn acquire(io: Io, inbox_root: Io.Dir, inbox_dir: Io.Dir, dir_name: []const u8) !?InboxLock {
        const file = try sys.openOrCreateRegularAt(inbox_dir, drain_lock_name, 0o600);
        errdefer file.close(io);
        switch (try sys.tryLock(file, true)) {
            .acquired => {},
            .busy => {
                file.close(io);
                return null;
            },
            .unsupported => return error.FileLocksUnsupported,
        }
        if (!sys.stillAt(inbox_dir, file, drain_lock_name) or !sys.dirStillAt(inbox_root, inbox_dir, dir_name)) {
            file.close(io);
            return null;
        }
        return .{ .file = file };
    }

    fn release(self: *InboxLock, io: Io) void {
        self.file.close(io);
        self.* = undefined;
    }
};

/// Zero-allocation directory stamp poll of `<scope_dir>/inbox/<hash64>/new/`.
/// Returns `null` when the inbox does not exist, fails private-dir checks, or
/// cannot be statted.
pub fn pollInboxStamp(io: Io, scope_dir: Io.Dir, session_id: []const u8) ?DirStamp {
    if (comptime !sys.supported) return null;
    if (!validSessionId(session_id)) return null;
    var hash_buf: [inbox_hash_bytes]u8 = undefined;
    const hash_name = inboxDirHash(session_id, &hash_buf);
    var inbox_root = sys.openPrivateDirAt(scope_dir, inbox_dir_name) catch return null;
    defer inbox_root.close(io);
    var inbox = sys.openPrivateDirAt(inbox_root, hash_name) catch return null;
    defer inbox.close(io);
    var new_dir = sys.openPrivateDirAt(inbox, new_dir_name) catch return null;
    defer new_dir.close(io);
    return sys.dirStamp(new_dir);
}

/// Read-only check for at least one valid pending 71-byte spool entry in
/// `<scope_dir>/inbox/<hash64>/new/`. Returns `false` when absent or on error.
pub fn hasPendingMail(io: Io, scope_dir: Io.Dir, session_id: []const u8) bool {
    if (comptime !sys.supported) return false;
    if (!validSessionId(session_id)) return false;
    var hash_buf: [inbox_hash_bytes]u8 = undefined;
    const hash_name = inboxDirHash(session_id, &hash_buf);
    var inbox_root = sys.openPrivateDirAt(scope_dir, inbox_dir_name) catch return false;
    defer inbox_root.close(io);
    var inbox = sys.openPrivateDirAt(inbox_root, hash_name) catch return false;
    defer inbox.close(io);
    var new_dir = sys.openPrivateDirAt(inbox, new_dir_name) catch return false;
    defer new_dir.close(io);
    var it = new_dir.iterate();
    var scanned: usize = 0;
    while (it.next(io) catch return false) |entry| {
        if (scanned == max_scan_entries) break;
        scanned += 1;
        if (parseFileName(entry.name) != null) return true;
    }
    return false;
}

/// Locked drain handle for one session's inbox (`inbox/<hash64>/{tmp,new,ack}`).
/// Caller must call `close` to release `drain.lock` and all directory descriptors.
pub const DrainSession = struct {
    io: Io,
    inbox_root: Io.Dir,
    inbox: Io.Dir,
    tmp_dir: Io.Dir,
    new_dir: Io.Dir,
    ack_dir: Io.Dir,
    lock: InboxLock,

    /// Opens an existing private inbox for `session_id` and acquires its
    /// exclusive `drain.lock`. Returns `null` if absent, unsafe, or busy.
    pub fn open(io: Io, scope_dir: Io.Dir, session_id: []const u8) ?DrainSession {
        return openImpl(io, scope_dir, session_id) catch null;
    }

    fn openImpl(io: Io, scope_dir: Io.Dir, session_id: []const u8) !DrainSession {
        if (comptime !sys.supported) return error.Unsupported;
        if (!validSessionId(session_id)) return error.InvalidId;
        var hash_buf: [inbox_hash_bytes]u8 = undefined;
        const hash_name = inboxDirHash(session_id, &hash_buf);
        const inbox_root = try sys.openPrivateDirAt(scope_dir, inbox_dir_name);
        errdefer inbox_root.close(io);
        const inbox = try sys.openPrivateDirAt(inbox_root, hash_name);
        errdefer inbox.close(io);
        var lock = (try InboxLock.acquire(io, inbox_root, inbox, hash_name)) orelse return error.Busy;
        errdefer lock.release(io);
        const tmp_dir = try sys.openPrivateDirAt(inbox, tmp_dir_name);
        errdefer tmp_dir.close(io);
        const new_dir = try sys.openPrivateDirAt(inbox, new_dir_name);
        errdefer new_dir.close(io);
        const ack_dir = try sys.openPrivateDirAt(inbox, ack_dir_name);
        return .{
            .io = io,
            .inbox_root = inbox_root,
            .inbox = inbox,
            .tmp_dir = tmp_dir,
            .new_dir = new_dir,
            .ack_dir = ack_dir,
            .lock = lock,
        };
    }

    pub fn close(self: *DrainSession, io: Io) void {
        self.lock.release(io);
        self.ack_dir.close(io);
        self.new_dir.close(io);
        self.tmp_dir.close(io);
        self.inbox.close(io);
        self.inbox_root.close(io);
        self.* = undefined;
    }

    /// Scans up to `max_scan_entries` entries in `ack/` and inserts valid
    /// `<sender_hex16>-<msg_id32>.json` (or legacy `<msg_id32>.json`) IDs into `ring`.
    pub fn seedDedup(self: *const DrainSession, io: Io, ring: *core.DedupRing) void {
        var it = self.ack_dir.iterate();
        var scanned: usize = 0;
        while (it.next(io) catch null) |entry| {
            if (scanned == max_scan_entries) break;
            scanned += 1;
            const parsed = parseAckFileName(entry.name) orelse continue;
            const id16 = core.DedupRing.parseHex16(&parsed.msg_id) orelse continue;
            ring.insert(id16);
        }
    }

    /// Scans up to `max_scan_entries` entries in `new/`, collects valid 71-byte
    /// spool entries into `buf`, and sorts them lexicographically by `name()`.
    pub fn listPending(self: *const DrainSession, io: Io, buf: *[max_scan_entries]PendingEntry) usize {
        var it = self.new_dir.iterate();
        var scanned: usize = 0;
        var count: usize = 0;
        while (it.next(io) catch null) |entry| {
            if (scanned == max_scan_entries) break;
            scanned += 1;
            const parsed = parseFileName(entry.name) orelse continue;
            buf[count] = .{
                .name_buf = entry.name[0..file_name_bytes].*,
                .parsed = parsed,
            };
            count += 1;
        }
        std.mem.sort(PendingEntry, buf[0..count], {}, PendingEntry.lessThan);
        return count;
    }

    /// Sender-scoped O(1) check for `<sender_hex16>-<msg_id32>.json` in `ack/`.
    pub fn hasAckForSender(self: *const DrainSession, sender_hex: *const [16]u8, msg_id: []const u8) bool {
        return ackExistsForSender(self.ack_dir, sender_hex, msg_id) catch false;
    }

    /// Reads and validates `entry` from `new/` using `O_NOFOLLOW` and
    /// single-link UID ownership checks (`sys.openRegularAt`). Returned string
    /// slices inside `.ok` are owned by `arena`.
    pub fn readMessage(self: *const DrainSession, arena: Allocator, io: Io, entry: *const PendingEntry) ReadMessageResult {
        const file = sys.openRegularAt(self.new_dir, entry.name(), false) catch return .read_error;
        defer file.close(io);
        var raw_buf: [max_message_bytes + 1]u8 = undefined;
        const raw = sys.readFileLimited(file, &raw_buf, max_message_bytes) catch |err| switch (err) {
            error.StreamTooLong => return .invalid,
            error.ReadFailed => return .read_error,
        };
        const msg = decodeMessageEnvelope(arena, raw) catch |err| switch (err) {
            error.OutOfMemory => return .read_error,
            error.Invalid, error.Incompatible => return .invalid,
        };
        if (!std.mem.eql(u8, msg.msg_id, &entry.parsed.msg_id)) return .invalid;
        var sender_hex: [16]u8 = undefined;
        senderHash16(msg.from_id, &sender_hex);
        if (!std.mem.eql(u8, &sender_hex, &entry.parsed.sender_hex)) return .invalid;
        if (msg.hop > max_hop) return .hop_limit;
        return .{ .ok = msg };
    }

    /// Durably writes sender-scoped `ack` (write-once, auto-populating
    /// `body_hash` from the pending `new/` file when `ack.body_hash == null`)
    /// before unlinking `file_name` from `new/`.
    pub fn ackAndUnlink(self: *const DrainSession, io: Io, file_name: []const u8, ack: AckRecord) !AckWriteResult {
        const parsed = parseFileName(file_name) orelse return error.Invalid;
        if (!std.mem.eql(u8, &parsed.msg_id, ack.msg_id)) return error.Invalid;
        var stamped = ack;
        if (stamped.body_hash == null) {
            var hash: [64]u8 = undefined;
            if (readBodyHashFromPending(io, self.new_dir, file_name, &hash)) {
                stamped.body_hash = hash;
            }
        }
        const result = try writeAckOnce(io, self.tmp_dir, self.ack_dir, &parsed.sender_hex, stamped);
        sys.unlinkAt(self.new_dir, file_name);
        return result;
    }

    /// Unlinks an already-acknowledged duplicate `file_name` from `new/`.
    pub fn unlinkDuplicate(self: *const DrainSession, file_name: []const u8) void {
        sys.unlinkAt(self.new_dir, file_name);
    }

    /// Sweeps `.gc/`, `tmp/`, `ack/`, and expired `new/` entries while already
    /// holding `self.lock`.
    pub fn sweepExpired(self: *const DrainSession, io: Io, scope_dir: Io.Dir, now_ms: i64) void {
        const now_ns = @as(i128, now_ms) * std.time.ns_per_ms;
        sweepGc(io, scope_dir, now_ns);
        sweepLockedInbox(io, self.tmp_dir, self.new_dir, self.ack_dir, now_ms, now_ns);
    }
};

pub const EnqueueResult = enum { queued, duplicate, queue_full };

const AckWriteResult = enum { written, already_exists };

fn ackExistsForSender(ack_dir: Io.Dir, sender_hex: *const [16]u8, msg_id: []const u8) !bool {
    var name_buf: [ack_file_name_bytes]u8 = undefined;
    const name = formatAckName(&name_buf, sender_hex, msg_id) orelse return false;
    _ = sys.statAtNoFollow(ack_dir.handle, name) catch |err| switch (err) {
        error.FileNotFound => return false,
        else => return err,
    };
    return true;
}

const OpenedSubdir = union(enum) {
    dir: Io.Dir,
    not_found,
    read_error,
};

fn openInboxSubdir(io: Io, scope_dir: Io.Dir, session_id: []const u8, sub_name: []const u8) OpenedSubdir {
    var hash_buf: [inbox_hash_bytes]u8 = undefined;
    const hash_name = inboxDirHash(session_id, &hash_buf);
    const inbox_root = sys.openPrivateDirAt(scope_dir, inbox_dir_name) catch |err| return switch (err) {
        error.FileNotFound => .not_found,
        else => .read_error,
    };
    defer inbox_root.close(io);
    const inbox = sys.openPrivateDirAt(inbox_root, hash_name) catch |err| return switch (err) {
        error.FileNotFound => .not_found,
        else => .read_error,
    };
    defer inbox.close(io);
    const sub = sys.openPrivateDirAt(inbox, sub_name) catch |err| return switch (err) {
        error.FileNotFound => .not_found,
        else => .read_error,
    };
    return .{ .dir = sub };
}

fn readAckFile(arena: Allocator, io: Io, ack_dir: Io.Dir, ack_name: []const u8, msg_id: []const u8) Allocator.Error!ReadAckResult {
    const file = sys.openRegularAt(ack_dir, ack_name, false) catch |err| return switch (err) {
        error.FileNotFound => .not_found,
        else => .read_error,
    };
    defer file.close(io);
    var raw_buf: [max_ack_bytes + 1]u8 = undefined;
    const raw = sys.readFileLimited(file, &raw_buf, max_ack_bytes) catch |err| return switch (err) {
        error.StreamTooLong => .invalid,
        error.ReadFailed => .read_error,
    };
    const ack = decodeAck(arena, raw) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.Invalid, error.Incompatible => .invalid,
    };
    if (!std.mem.eql(u8, ack.msg_id, msg_id)) return .invalid;
    return .{ .found = ack };
}

/// Sender-scoped read of `<scope_dir>/inbox/<hash64>/ack/<sender_hex16>-<msg_id32>.json`
/// using `O_NOFOLLOW` and single-link UID ownership checks. Returned slices
/// inside `.found` are owned by `arena`.
pub fn readAckForSender(
    arena: Allocator,
    io: Io,
    scope_dir: Io.Dir,
    session_id: []const u8,
    from_id: []const u8,
    msg_id: []const u8,
) Allocator.Error!ReadAckResult {
    if (comptime !sys.supported) return .read_error;
    if (!validSessionId(session_id) or !validSenderId(from_id) or !validMsgId(msg_id)) return .invalid;
    const ack_dir = switch (openInboxSubdir(io, scope_dir, session_id, ack_dir_name)) {
        .dir => |d| d,
        .not_found => return .not_found,
        .read_error => return .read_error,
    };
    defer ack_dir.close(io);
    var sender_hex: [16]u8 = undefined;
    senderHash16(from_id, &sender_hex);
    var name_buf: [ack_file_name_bytes]u8 = undefined;
    const ack_name = formatAckName(&name_buf, &sender_hex, msg_id) orelse return .invalid;
    return readAckFile(arena, io, ack_dir, ack_name, msg_id);
}

/// Safely reads and decodes `msg_id`'s acknowledgment from
/// `<scope_dir>/inbox/<hash64>/ack/` (checking legacy `<msg_id32>.json`, then
/// a unique sender-scoped `<sender_hex16>-<msg_id32>.json`, failing closed with
/// `.read_error` if multiple senders share `msg_id` or the scan caps out).
/// Prefer `readAckForSender` whenever the sender identity is known.
fn readAck(
    arena: Allocator,
    io: Io,
    scope_dir: Io.Dir,
    session_id: []const u8,
    msg_id: []const u8,
) Allocator.Error!ReadAckResult {
    if (comptime !sys.supported) return .read_error;
    if (!validSessionId(session_id) or !validMsgId(msg_id)) return .invalid;
    const ack_dir = switch (openInboxSubdir(io, scope_dir, session_id, ack_dir_name)) {
        .dir => |d| d,
        .not_found => return .not_found,
        .read_error => return .read_error,
    };
    defer ack_dir.close(io);
    var legacy_buf: [legacy_ack_file_name_bytes]u8 = undefined;
    const legacy_name = formatLegacyAckName(&legacy_buf, msg_id) orelse return .invalid;
    const legacy_res = try readAckFile(arena, io, ack_dir, legacy_name, msg_id);
    if (legacy_res != .not_found) return legacy_res;

    var match_buf: [ack_file_name_bytes]u8 = undefined;
    var matches: usize = 0;
    var scanned: usize = 0;
    var it = ack_dir.iterate();
    while (it.next(io) catch return .read_error) |entry| {
        if (scanned == max_sweep_scan_entries) return .read_error;
        scanned += 1;
        const parsed = parseAckFileName(entry.name) orelse continue;
        if (parsed.sender_hex == null or !std.mem.eql(u8, &parsed.msg_id, msg_id)) continue;
        matches += 1;
        if (matches > 1) return .read_error;
        @memcpy(&match_buf, entry.name);
    }
    if (matches == 0) return .not_found;
    return readAckFile(arena, io, ack_dir, &match_buf, msg_id);
}

/// Sender-scoped check of whether a pending `<scope_dir>/inbox/<hash64>/new/`
/// entry for `(from_id, msg_id)` has the expected `source` and `expected_body`.
pub fn matchPendingBodyForSender(
    arena: Allocator,
    io: Io,
    scope_dir: Io.Dir,
    session_id: []const u8,
    from_id: []const u8,
    msg_id: []const u8,
    source: Source,
    expected_body: []const u8,
) Allocator.Error!PendingBodyMatch {
    if (comptime !sys.supported) return .read_error;
    if (!validSessionId(session_id) or !validSenderId(from_id) or !validMsgId(msg_id)) return .invalid;
    var sender_hex: [16]u8 = undefined;
    senderHash16(from_id, &sender_hex);
    const new_dir = switch (openInboxSubdir(io, scope_dir, session_id, new_dir_name)) {
        .dir => |d| d,
        .not_found => return .not_found,
        .read_error => return .read_error,
    };
    defer new_dir.close(io);
    var it = new_dir.iterate();
    var scanned: usize = 0;
    while (it.next(io) catch return .read_error) |entry| {
        if (scanned == max_scan_entries) return .read_error;
        scanned += 1;
        const parsed = parseFileName(entry.name) orelse continue;
        if (!std.mem.eql(u8, &parsed.msg_id, msg_id)) continue;
        if (!std.mem.eql(u8, &parsed.sender_hex, &sender_hex)) continue;
        const file = sys.openRegularAt(new_dir, entry.name, false) catch |err| switch (err) {
            error.FileNotFound => continue,
            else => return .read_error,
        };
        defer file.close(io);
        var raw_buf: [max_message_bytes + 1]u8 = undefined;
        const raw = sys.readFileLimited(file, &raw_buf, max_message_bytes) catch |err| return switch (err) {
            error.StreamTooLong => .invalid,
            error.ReadFailed => .read_error,
        };
        const msg = decodeMessageEnvelope(arena, raw) catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.Invalid, error.Incompatible => .invalid,
        };
        if (!std.mem.eql(u8, msg.msg_id, msg_id)) return .invalid;
        if (!std.mem.eql(u8, msg.from_id, from_id)) continue;
        return if (msg.source == source and std.mem.eql(u8, msg.body, expected_body)) .match else .mismatch;
    }
    return .not_found;
}

fn evictOldestAcksIfFull(io: Io, ack_dir: Io.Dir, max_keep: usize) void {
    var count: usize = 0;
    {
        var it = ack_dir.iterate();
        while (it.next(io) catch return) |entry| {
            if (parseAckFileName(entry.name) == null) continue;
            count += 1;
            if (count == max_sweep_scan_entries) break;
        }
    }
    if (count <= max_keep) return;
    const to_remove = @min(count - max_keep, 64);
    const Victim = struct {
        stamp_ns: i128,
        name_buf: [ack_file_name_bytes]u8,
        name_len: u8,
    };
    var victims: [64]Victim = undefined;
    var victim_len: usize = 0;
    var it = ack_dir.iterate();
    var scanned: usize = 0;
    while (it.next(io) catch null) |entry| {
        if (scanned == max_sweep_scan_entries) break;
        scanned += 1;
        if (parseAckFileName(entry.name) == null or entry.name.len > ack_file_name_bytes) continue;
        const info = sys.statAtNoFollow(ack_dir.handle, entry.name) catch continue;
        if (!sys.isRegularOwnedSingleLink(info)) continue;
        const stamp_ns = @max(info.mtime_ns, info.ctime_ns);
        if (victim_len < to_remove) {
            victims[victim_len] = .{
                .stamp_ns = stamp_ns,
                .name_buf = undefined,
                .name_len = @intCast(entry.name.len),
            };
            @memcpy(victims[victim_len].name_buf[0..entry.name.len], entry.name);
            victim_len += 1;
        } else {
            var newest_idx: usize = 0;
            for (victims[1..victim_len], 1..) |v, idx| {
                if (v.stamp_ns > victims[newest_idx].stamp_ns) newest_idx = idx;
            }
            if (stamp_ns < victims[newest_idx].stamp_ns) {
                victims[newest_idx].stamp_ns = stamp_ns;
                victims[newest_idx].name_len = @intCast(entry.name.len);
                @memcpy(victims[newest_idx].name_buf[0..entry.name.len], entry.name);
            }
        }
    }
    for (victims[0..victim_len]) |*v| {
        sys.unlinkAt(ack_dir, v.name_buf[0..v.name_len]);
    }
}

fn writeAckOnce(io: Io, tmp_dir: Io.Dir, ack_dir: Io.Dir, sender_hex: *const [16]u8, ack: AckRecord) !AckWriteResult {
    var payload_buf: [max_ack_bytes]u8 = undefined;
    var w: Io.Writer = .fixed(&payload_buf);
    try encodeAck(ack, &w);
    const payload = w.buffered();

    var ack_buf: [ack_file_name_bytes]u8 = undefined;
    const ack_name = formatAckName(&ack_buf, sender_hex, ack.msg_id) orelse return error.Invalid;
    if (try ackExistsForSender(ack_dir, sender_hex, ack.msg_id)) {
        try sys.trySyncDir(ack_dir);
        return .already_exists;
    }
    evictOldestAcksIfFull(io, ack_dir, max_ack_entries - 1);

    var rand16: [16]u8 = undefined;
    sys.randomHex16(io, &rand16);
    var tmp_buf: [tmp_file_name_bytes]u8 = undefined;
    const tmp_name = sys.concatBuf(&tmp_buf, &.{ sender_hex, "-", ack.msg_id, "-", &rand16, ".ack.tmp" }) catch unreachable;
    var tmp_created = false;
    errdefer if (tmp_created) sys.unlinkAt(tmp_dir, tmp_name);
    {
        const f = try sys.createExclusiveAt(tmp_dir, tmp_name, false, 0o600);
        tmp_created = true;
        defer f.close(io);
        try sys.writeAll(f, payload);
        try sys.syncFile(f);
    }
    sys.renameNoReplaceAt(tmp_dir, tmp_name, ack_dir, ack_name) catch |err| switch (err) {
        error.PathAlreadyExists => {
            sys.unlinkAt(tmp_dir, tmp_name);
            try sys.trySyncDir(ack_dir);
            return .already_exists;
        },
        else => return err,
    };
    tmp_created = false;
    try sys.trySyncDir(ack_dir);
    try sys.trySyncDir(tmp_dir);
    return .written;
}

fn acquireRetireLock(io: Io, inbox_root: Io.Dir) !Io.File {
    const started_ms = Io.Clock.awake.now(io).toMilliseconds();
    var backoff_ms: i64 = enqueue_lock_initial_backoff_ms;
    var lock: ?Io.File = null;
    errdefer if (lock) |f| f.close(io);
    while (true) {
        const f = lock orelse blk: {
            const opened = try sys.openOrCreateRegularAt(inbox_root, retire_lock_name, 0o600);
            lock = opened;
            break :blk opened;
        };
        switch (try sys.tryLock(f, true)) {
            .acquired => {
                if (sys.stillAt(inbox_root, f, retire_lock_name)) return f;
                f.close(io);
                lock = null;
            },
            .busy => {},
            .unsupported => return error.FileLocksUnsupported,
        }
        const elapsed_ms = @max(Io.Clock.awake.now(io).toMilliseconds() -| started_ms, 0);
        if (elapsed_ms >= enqueue_lock_budget_ms) return error.Busy;
        const wait_ms = @min(backoff_ms, enqueue_lock_budget_ms - elapsed_ms);
        io.sleep(.fromMilliseconds(wait_ms), .awake) catch return error.Busy;
        backoff_ms = @min(backoff_ms * 2, enqueue_lock_max_backoff_ms);
    }
}

/// Validates and publishes `msg` into `to_id`'s `new/` queue while holding an
/// exclusive lock on `.retire.lock` (retrying boundedly on contention) across
/// sender-scoped deduplication, quota checks, and publish. `effective_sent_ms`
/// starts at `now_ms` and advances to the largest pending `new/` timestamp
/// within `now_ms +| max_clock_skew_ms` (ignoring extreme future outliers such
/// as `i64::MAX`) before serializing the published JSON so the filename prefix
/// and JSON `sent_ms` always match.
pub fn enqueue(io: Io, scope_dir: Io.Dir, msg: SpoolMessage, now_ms: i64) !EnqueueResult {
    var stamped = msg;
    stamped.sent_ms = now_ms;
    var payload_buf: [max_message_bytes]u8 = undefined;
    var payload = try encodeMessageFixed(stamped, &payload_buf);

    var inbox_root = try sys.openOrCreatePrivateDirAt(scope_dir, inbox_dir_name);
    defer inbox_root.close(io);
    const retire_lock = try acquireRetireLock(io, inbox_root);
    defer retire_lock.close(io);

    var hash_buf: [inbox_hash_bytes]u8 = undefined;
    const hash_name = inboxDirHash(stamped.to_id, &hash_buf);
    var inbox = try sys.openOrCreatePrivateDirAt(inbox_root, hash_name);
    defer inbox.close(io);
    if (!sys.dirStillAt(inbox_root, inbox, hash_name)) return error.Busy;
    var tmp_dir = try sys.openOrCreatePrivateDirAt(inbox, tmp_dir_name);
    defer tmp_dir.close(io);
    var new_dir = try sys.openOrCreatePrivateDirAt(inbox, new_dir_name);
    defer new_dir.close(io);
    var ack_dir = try sys.openOrCreatePrivateDirAt(inbox, ack_dir_name);
    defer ack_dir.close(io);

    var sender_hex: [16]u8 = undefined;
    senderHash16(stamped.from_id, &sender_hex);
    if (try ackExistsForSender(ack_dir, &sender_hex, stamped.msg_id)) return .duplicate;

    var total_pending: usize = 0;
    var sender_pending: usize = 0;
    var total_bytes: u64 = 0;
    var scanned: usize = 0;
    const max_allowed_sent_ms = now_ms +| max_clock_skew_ms;
    var effective_sent_ms: i64 = now_ms;
    var it = new_dir.iterate();
    while (try it.next(io)) |entry| {
        if (scanned == max_scan_entries) return .queue_full;
        scanned += 1;
        const parsed = parseFileName(entry.name) orelse continue;
        if (std.mem.eql(u8, &parsed.msg_id, stamped.msg_id) and std.mem.eql(u8, &parsed.sender_hex, &sender_hex)) return .duplicate;
        total_pending += 1;
        if (std.mem.eql(u8, &parsed.sender_hex, &sender_hex)) sender_pending += 1;
        if (sys.statAtNoFollow(new_dir.handle, entry.name)) |info| {
            total_bytes +|= info.size;
        } else |_| {
            // Concurrent drain may unlink the entry while counting.
        }
        if (parsed.sent_ms <= max_allowed_sent_ms and parsed.sent_ms > effective_sent_ms) {
            effective_sent_ms = parsed.sent_ms;
        }
    }
    // Re-check `ack/` in case a concurrent drain acked and unlinked `(sender_hex, msg_id)`.
    if (try ackExistsForSender(ack_dir, &sender_hex, stamped.msg_id)) return .duplicate;
    if (effective_sent_ms != now_ms) {
        stamped.sent_ms = effective_sent_ms;
        payload = try encodeMessageFixed(stamped, &payload_buf);
    }
    if (total_pending >= max_total_pending or sender_pending >= max_sender_pending or total_bytes +| @as(u64, payload.len) > max_new_dir_bytes) {
        // Leave `ack/` empty on `queue_full` so the sender can retry after drain.
        return .queue_full;
    }

    var rand16: [16]u8 = undefined;
    sys.randomHex16(io, &rand16);
    var tmp_buf: [tmp_file_name_bytes]u8 = undefined;
    const tmp_name = sys.concatBuf(&tmp_buf, &.{ stamped.msg_id, "-", &rand16, ".tmp" }) catch unreachable;
    var tmp_created = false;
    errdefer if (tmp_created) sys.unlinkAt(tmp_dir, tmp_name);
    {
        const f = try sys.createExclusiveAt(tmp_dir, tmp_name, false, 0o600);
        tmp_created = true;
        defer f.close(io);
        try sys.writeAll(f, payload);
        try sys.syncFile(f);
    }
    // Check `ack/` immediately before publish (never after: once rename succeeds,
    // a concurrent drain may immediately ack the newly published message).
    if (try ackExistsForSender(ack_dir, &sender_hex, stamped.msg_id)) {
        sys.unlinkAt(tmp_dir, tmp_name);
        tmp_created = false;
        return .duplicate;
    }
    var final_buf: [file_name_bytes]u8 = undefined;
    const final_name = formatFileName(&final_buf, effective_sent_ms, stamped.msg_id, &sender_hex) orelse return error.Invalid;
    sys.renameNoReplaceAt(tmp_dir, tmp_name, new_dir, final_name) catch |err| switch (err) {
        error.PathAlreadyExists => {
            sys.unlinkAt(tmp_dir, tmp_name);
            return .duplicate;
        },
        else => return err,
    };
    tmp_created = false;
    try sys.trySyncDir(new_dir);
    try sys.trySyncDir(tmp_dir);
    return .queued;
}

fn readBodyHashFromPending(io: Io, new_dir: Io.Dir, file_name: []const u8, out: *[64]u8) bool {
    const file = sys.openRegularAt(new_dir, file_name, false) catch return false;
    defer file.close(io);
    var raw_buf: [max_message_bytes + 1]u8 = undefined;
    const raw = sys.readFileLimited(file, &raw_buf, max_message_bytes) catch return false;
    if (!std.unicode.utf8ValidateSlice(raw)) return false;
    return extractBodyHashFromJson(raw, out);
}

fn extractBodyHashFromJson(raw: []const u8, out: *[64]u8) bool {
    var scan_buf: [4096]u8 = undefined;
    var fba: std.heap.FixedBufferAllocator = .init(&scan_buf);
    var scanner: std.json.Scanner = .initCompleteInput(fba.allocator(), raw);
    defer scanner.deinit();
    if ((scanner.next() catch return false) != .object_begin) return false;
    var found = false;
    while (true) {
        const peek = scanner.peekNextTokenType() catch return false;
        if (peek == .object_end) {
            _ = scanner.next() catch return false;
            break;
        }
        if (peek != .string) return false;
        var key_buf: [24]u8 = undefined;
        const key = readJsonStringFixed(&scanner, &key_buf) catch return false;
        if (key != null and std.mem.eql(u8, key.?, "body")) {
            if (found) return false;
            if ((scanner.peekNextTokenType() catch return false) != .string) return false;
            var hasher = std.crypto.hash.sha2.Sha256.init(.{});
            while (true) {
                const tok = scanner.next() catch return false;
                const chunk: []const u8 = switch (tok) {
                    .string => |s| s,
                    .partial_string => |s| s,
                    .partial_string_escaped_1 => |*a| a[0..],
                    .partial_string_escaped_2 => |*a| a[0..],
                    .partial_string_escaped_3 => |*a| a[0..],
                    .partial_string_escaped_4 => |*a| a[0..],
                    else => return false,
                };
                hasher.update(chunk);
                if (tok == .string) break;
            }
            var digest: [32]u8 = undefined;
            hasher.final(&digest);
            out.* = std.fmt.bytesToHex(digest, .lower);
            found = true;
        } else {
            const skip_tok = scanner.peekNextTokenType() catch return false;
            skipJsonValueSafe(&scanner, skip_tok) catch return false;
        }
    }
    if (!found) return false;
    return (scanner.next() catch return false) == .end_of_document;
}

fn sweepAckDir(io: Io, ack_dir: Io.Dir, now_ns: i128) void {
    var it = ack_dir.iterate();
    var scanned: usize = 0;
    var unlinked: usize = 0;
    while (it.next(io) catch null) |entry| {
        if (scanned == max_sweep_scan_entries or unlinked == max_ack_entries) break;
        scanned += 1;
        const info = sys.statAtNoFollow(ack_dir.handle, entry.name) catch continue;
        if (!sys.isRegularOwnedSingleLink(info)) continue;
        const stamp_ns = @max(info.mtime_ns, info.ctime_ns);
        if (now_ns -| stamp_ns < ack_ttl_ns) continue;
        if (sys.tryUnlinkAt(ack_dir, entry.name)) unlinked += 1;
    }
    evictOldestAcksIfFull(io, ack_dir, max_ack_entries);
}

fn hasInboxTwin(io: Io, new_dir: ?Io.Dir, ack_dir: ?Io.Dir, tmp_name: []const u8, dev: u64, ino: u64) bool {
    const ack_suffix = ".ack.tmp";
    if (std.mem.endsWith(u8, tmp_name, ack_suffix)) {
        const ad = ack_dir orelse return false;
        const stem = tmp_name[0 .. tmp_name.len - ack_suffix.len];
        // Sender-scoped `<sender_hex16>-<msg_id32>-<rand16>.ack.tmp` (66-byte stem).
        if (stem.len == 16 + 1 + msg_id_bytes + 1 + 16 and stem[16] == '-' and stem[16 + 1 + msg_id_bytes] == '-') {
            const sender_slice = stem[0..16];
            const msg_id = stem[17 .. 17 + msg_id_bytes];
            const rand16 = stem[17 + msg_id_bytes + 1 ..];
            if (!sys.validHexLower(sender_slice) or !validMsgId(msg_id) or !sys.validHexLower(rand16)) return false;
            var ack_buf: [ack_file_name_bytes]u8 = undefined;
            const ack_name = formatAckName(&ack_buf, sender_slice, msg_id) orelse return false;
            const twin = sys.statAtNoFollow(ad.handle, ack_name) catch return false;
            return twin.dev == dev and twin.ino == ino;
        }
        // Legacy `<msg_id32>-<rand16>.ack.tmp` (49-byte stem).
        if (stem.len == msg_id_bytes + 1 + 16 and stem[msg_id_bytes] == '-') {
            const msg_id = stem[0..msg_id_bytes];
            const rand16 = stem[msg_id_bytes + 1 ..];
            if (!validMsgId(msg_id) or !sys.validHexLower(rand16)) return false;
            var legacy_buf: [legacy_ack_file_name_bytes]u8 = undefined;
            const legacy_name = formatLegacyAckName(&legacy_buf, msg_id) orelse return false;
            const twin = sys.statAtNoFollow(ad.handle, legacy_name) catch return false;
            return twin.dev == dev and twin.ino == ino;
        }
        return false;
    }
    const prefix_len = msg_id_bytes + 1 + 16;
    if (tmp_name.len <= prefix_len or tmp_name[msg_id_bytes] != '-') return false;
    const msg_id = tmp_name[0..msg_id_bytes];
    if (!validMsgId(msg_id) or !sys.validHexLower(tmp_name[msg_id_bytes + 1 .. prefix_len])) return false;
    if (std.mem.eql(u8, tmp_name[prefix_len..], ".tmp")) {
        const nd = new_dir orelse return false;
        var it = nd.iterate();
        var scanned: usize = 0;
        while (it.next(io) catch null) |entry| {
            if (scanned == max_scan_entries) break;
            scanned += 1;
            const parsed = parseFileName(entry.name) orelse continue;
            if (!std.mem.eql(u8, &parsed.msg_id, msg_id)) continue;
            const twin = sys.statAtNoFollow(nd.handle, entry.name) catch continue;
            if (twin.dev == dev and twin.ino == ino) return true;
        }
    }
    return false;
}

fn isInboxTwin(io: Io, info: sys.FileInfo, new_dir: ?Io.Dir, ack_dir: ?Io.Dir, name: []const u8) bool {
    return info.nlink == 2 and sys.isRegularOwned(info) and hasInboxTwin(io, new_dir, ack_dir, name, info.dev, info.ino);
}

fn sweepTmpDir(io: Io, tmp_dir: Io.Dir, new_dir: ?Io.Dir, ack_dir: Io.Dir, now_ns: i128) void {
    var it = tmp_dir.iterate();
    var scanned: usize = 0;
    var unlinked: usize = 0;
    while (it.next(io) catch null) |entry| {
        if (scanned == max_sweep_scan_entries or unlinked == max_scan_entries) break;
        scanned += 1;
        const info = sys.statAtNoFollow(tmp_dir.handle, entry.name) catch continue;
        // Reclaim `nlink == 2` staging twins immediately once published in `new/` or `ack/`.
        if (isInboxTwin(io, info, new_dir, ack_dir, entry.name)) {
            if (sys.tryUnlinkAt(tmp_dir, entry.name)) unlinked += 1;
            continue;
        }
        if (!sys.isRegularOwnedSingleLink(info)) continue;
        const stamp_ns = @max(info.mtime_ns, info.ctime_ns);
        if (now_ns -| stamp_ns < tmp_ttl_ns) continue;
        if (sys.tryUnlinkAt(tmp_dir, entry.name)) unlinked += 1;
    }
}

const ReconcileStats = struct {
    orphans: usize = 0,
    removed: usize = 0,
    complete: bool = true,
};

fn reconcileAckedPending(io: Io, new_dir: Io.Dir, ack_dir: Io.Dir, unlink: bool) ReconcileStats {
    var stats: ReconcileStats = .{};
    var synced_ack = false;
    var it = new_dir.iterate();
    var scanned: usize = 0;
    while (true) {
        const entry = (it.next(io) catch {
            stats.complete = false;
            break;
        }) orelse break;
        if (scanned == max_scan_entries) {
            stats.complete = false;
            break;
        }
        scanned += 1;
        const parsed = parseFileName(entry.name) orelse continue;
        const has_existing = ackExistsForSender(ack_dir, &parsed.sender_hex, &parsed.msg_id) catch {
            stats.complete = false;
            continue;
        };
        if (!has_existing) continue;
        stats.orphans += 1;
        if (!unlink) continue;
        if (!synced_ack) {
            sys.trySyncDir(ack_dir) catch {
                stats.complete = false;
                break;
            };
            synced_ack = true;
        }
        if (sys.tryUnlinkAt(new_dir, entry.name)) {
            stats.removed += 1;
        } else {
            stats.complete = false;
        }
    }
    return stats;
}

fn sweepLockedInbox(io: Io, tmp_dir: Io.Dir, new_dir_opt: ?Io.Dir, ack_dir: Io.Dir, now_ms: i64, now_ns: i128) void {
    sweepTmpDir(io, tmp_dir, new_dir_opt, ack_dir, now_ns);

    // Unlink any `new/` entry whose ack is already present (e.g. crash between
    // `writeAckOnce` and `unlinkAt`) before sweeping `ack/`, so write-once acks
    // are never aged out and replaced by `.expired`.
    if (new_dir_opt) |new_dir| {
        _ = reconcileAckedPending(io, new_dir, ack_dir, true);
    }

    sweepAckDir(io, ack_dir, now_ns);

    if (new_dir_opt) |new_dir| {
        var it = new_dir.iterate();
        var scanned: usize = 0;
        while (it.next(io) catch null) |entry| {
            if (scanned == max_scan_entries) break;
            scanned += 1;
            const parsed = parseFileName(entry.name) orelse continue;
            const info = sys.statAtNoFollow(new_dir.handle, entry.name) catch continue;
            if (!sys.isRegularOwnedSingleLink(info)) continue;
            if (now_ns -| @max(info.mtime_ns, info.ctime_ns) < new_ttl_ns) continue;
            var body_hash: ?[64]u8 = null;
            var hash_buf: [64]u8 = undefined;
            if (readBodyHashFromPending(io, new_dir, entry.name, &hash_buf)) {
                body_hash = hash_buf;
            }
            _ = writeAckOnce(io, tmp_dir, ack_dir, &parsed.sender_hex, .{
                .msg_id = &parsed.msg_id,
                .status = .expired,
                .reason = "ttl_expired",
                .at_ms = now_ms,
                .body_hash = body_hash,
            }) catch continue;
            sys.unlinkAt(new_dir, entry.name);
        }
    }
}

fn isRetiredGcDirName(name: []const u8) bool {
    return name.len == inbox_hash_bytes + 1 + 16 and
        name[inbox_hash_bytes] == '.' and
        sys.validHexLower(name[0..inbox_hash_bytes]) and
        sys.validHexLower(name[inbox_hash_bytes + 1 ..]);
}

/// Bounded post-order removal of a private directory tree on `expected_dev`.
/// Verifies `O_NOFOLLOW`, ownership, and `0o077 == 0` on every visited
/// directory, never follows symlinks, never retries `DirNotEmpty`, and caps
/// both recursion depth (`max_gc_delete_depth`) and visited entries (`budget`).
fn removePrivateDirTreeBounded(
    io: Io,
    parent: Io.Dir,
    name: []const u8,
    expected_dev: u64,
    depth: usize,
    budget: *usize,
    bad_permissions: ?*usize,
) bool {
    if (depth > max_gc_delete_depth or budget.* == 0) return false;
    budget.* -= 1;
    const dir = sys.openPrivateDirAt(parent, name) catch |err| {
        if (err == error.FileNotFound) return true;
        if (bad_permissions) |bp| bp.* += 1;
        return false;
    };
    const dir_info = sys.statFd(dir.handle) catch {
        dir.close(io);
        if (bad_permissions) |bp| bp.* += 1;
        return false;
    };
    if (dir_info.dev != expected_dev or !sys.isDirPrivate(dir_info)) {
        dir.close(io);
        if (bad_permissions) |bp| bp.* += 1;
        return false;
    }
    var complete = true;
    {
        defer dir.close(io);
        var it = dir.iterate();
        while (true) {
            const entry = (it.next(io) catch {
                complete = false;
                break;
            }) orelse break;
            if (budget.* == 0) {
                complete = false;
                break;
            }
            const info = sys.statAtNoFollow(dir.handle, entry.name) catch |err| {
                if (err != error.FileNotFound) complete = false;
                continue;
            };
            if (info.dev != expected_dev) {
                if (bad_permissions) |bp| bp.* += 1;
                complete = false;
                continue;
            }
            if (sys.isRegularOwnedSingleLink(info) or sys.isSymlinkOwned(info)) {
                budget.* -= 1;
                if (!sys.tryUnlinkAt(dir, entry.name)) complete = false;
            } else if (sys.isDirPrivate(info)) {
                if (!removePrivateDirTreeBounded(io, dir, entry.name, expected_dev, depth + 1, budget, bad_permissions)) {
                    complete = false;
                }
            } else {
                if (bad_permissions) |bp| bp.* += 1;
                complete = false;
            }
        }
    }
    if (!complete) return false;
    return sys.removeDirAt(parent, name);
}

fn sweepGc(io: Io, scope_dir: Io.Dir, now_ns: i128) void {
    const gc_dir = sys.openPrivateDirAt(scope_dir, gc_dir_name) catch return;
    defer gc_dir.close(io);
    const gc_info = sys.statFd(gc_dir.handle) catch return;
    var it = gc_dir.iterate();
    var scanned: usize = 0;
    var removed: usize = 0;
    while (it.next(io) catch null) |entry| {
        if (scanned == max_sweep_scan_entries or removed == max_scan_entries) break;
        scanned += 1;
        if (!isRetiredGcDirName(entry.name)) continue;
        const info = sys.statAtNoFollow(gc_dir.handle, entry.name) catch continue;
        if (info.dev != gc_info.dev or !sys.isDirPrivate(info)) continue;
        if (now_ns -| @max(info.mtime_ns, info.ctime_ns) < gc_ttl_ns) continue;
        var budget: usize = max_gc_delete_entries;
        if (removePrivateDirTreeBounded(io, gc_dir, entry.name, gc_info.dev, 0, &budget, null)) {
            removed += 1;
        }
    }
}

const AuditResult = struct {
    bad_permissions: usize = 0,
    orphans: usize = 0,
    removed: usize = 0,
};

fn tryLockExisting(io: Io, dir: Io.Dir, name: []const u8, can_repair: *bool, bad_permissions: *usize) ?Io.File {
    const f = sys.openRegularAt(dir, name, true) catch |err| {
        can_repair.* = false;
        switch (err) {
            error.FileNotFound => {},
            error.SymLinkLoop, error.NotRegular, error.IsDir, error.AccessDenied => bad_permissions.* += 1,
            else => {},
        }
        return null;
    };
    const state = sys.tryLock(f, true) catch .unsupported;
    if (state != .acquired or !sys.stillAt(dir, f, name)) {
        f.close(io);
        can_repair.* = false;
        return null;
    }
    return f;
}

/// Counts (and when `repair` is true and required locks are held, removes)
/// aged owned orphan entries in `<scope_dir>/inbox/<hash64>/tmp/`, already-acked
/// `new/` leftovers, expired `ack/` entries, and `<scope_dir>/.gc/` trees
/// (bounded post-order removal). Never creates directories, never counts or
/// deletes unread `new/` messages, and never unlinks `drain.lock` or
/// `.retire.lock` in place.
pub fn auditOrRepairScope(io: Io, scope_dir: Io.Dir, repair: bool, now_ns: i128) AuditResult {
    var result: AuditResult = .{};
    if (comptime !sys.supported) return result;
    auditInboxRoot(io, scope_dir, repair, now_ns, &result);
    auditGcDir(io, scope_dir, repair, &result);
    return result;
}

fn auditInboxRoot(io: Io, scope_dir: Io.Dir, repair: bool, now_ns: i128, result: *AuditResult) void {
    const inbox_entry = sys.openInspectedDirAt(scope_dir, inbox_dir_name, &result.bad_permissions) orelse return;
    const inbox_root = inbox_entry.dir;
    defer inbox_root.close(io);

    var root_repair = repair and inbox_entry.private;
    const retire_lock = if (root_repair)
        tryLockExisting(io, inbox_root, retire_lock_name, &root_repair, &result.bad_permissions)
    else
        null;
    defer if (retire_lock) |f| f.close(io);

    var it = inbox_root.iterate();
    var scanned: usize = 0;
    while (it.next(io) catch null) |entry| {
        if (scanned == max_scan_entries) break;
        scanned += 1;
        if (entry.name.len != inbox_hash_bytes or !sys.validHexLower(entry.name)) continue;
        auditInboxEntry(io, inbox_root, entry.name, root_repair, now_ns, result);
    }
}

fn auditInboxEntry(io: Io, inbox_root: Io.Dir, hash_name: []const u8, repair: bool, now_ns: i128, result: *AuditResult) void {
    const inbox_entry = sys.openInspectedDirAt(inbox_root, hash_name, &result.bad_permissions) orelse return;
    const inbox = inbox_entry.dir;
    defer inbox.close(io);

    var inbox_repair = repair and inbox_entry.private;
    const bad_before_subs = result.bad_permissions;
    const new_entry = sys.openInspectedDirAt(inbox, new_dir_name, &result.bad_permissions);
    defer if (new_entry) |e| e.dir.close(io);
    const ack_entry = sys.openInspectedDirAt(inbox, ack_dir_name, &result.bad_permissions);
    defer if (ack_entry) |e| e.dir.close(io);
    const tmp_entry = sys.openInspectedDirAt(inbox, tmp_dir_name, &result.bad_permissions);
    defer if (tmp_entry) |e| e.dir.close(io);
    if (result.bad_permissions != bad_before_subs) inbox_repair = false;

    const new_dir: ?Io.Dir = if (new_entry) |e| if (e.private) e.dir else null else null;
    const ack_dir: ?Io.Dir = if (ack_entry) |e| if (e.private) e.dir else null else null;
    if (tmp_entry == null and ack_dir == null) return;

    var drain_lock: ?Io.File = null;
    defer if (drain_lock) |f| f.close(io);
    if (inbox_repair) {
        drain_lock = tryLockExisting(io, inbox, drain_lock_name, &inbox_repair, &result.bad_permissions);
        if (drain_lock) |f| {
            if (!sys.dirStillAt(inbox_root, inbox, hash_name)) {
                f.close(io);
                drain_lock = null;
                inbox_repair = false;
            }
        }
    }

    if (tmp_entry) |te| {
        var it = te.dir.iterate();
        var scanned: usize = 0;
        var removed: usize = 0;
        while (it.next(io) catch null) |entry| {
            if (scanned == max_sweep_scan_entries) break;
            scanned += 1;
            const info = sys.statAtNoFollow(te.dir.handle, entry.name) catch continue;
            const reclaimable = isInboxTwin(io, info, new_dir, ack_dir, entry.name) or
                (sys.isRegularOwnedSingleLink(info) and now_ns -| @max(info.mtime_ns, info.ctime_ns) >= tmp_ttl_ns);
            if (!reclaimable) continue;
            result.orphans += 1;
            if (inbox_repair and removed < max_scan_entries and sys.tryUnlinkAt(te.dir, entry.name)) {
                result.removed += 1;
                removed += 1;
            }
        }
    }

    if (ack_dir) |ad| {
        const ack_reconciled = if (new_dir) |nd| blk: {
            const rec = reconcileAckedPending(io, nd, ad, inbox_repair);
            result.orphans += rec.orphans;
            result.removed += rec.removed;
            break :blk rec.complete;
        } else true;
        const can_unlink_ack = inbox_repair and ack_reconciled;
        var it = ad.iterate();
        var scanned: usize = 0;
        var removed: usize = 0;
        while (it.next(io) catch null) |entry| {
            if (scanned == max_sweep_scan_entries) break;
            scanned += 1;
            const info = sys.statAtNoFollow(ad.handle, entry.name) catch continue;
            if (!sys.isRegularOwnedSingleLink(info)) continue;
            if (now_ns -| @max(info.mtime_ns, info.ctime_ns) < ack_ttl_ns) continue;
            result.orphans += 1;
            if (can_unlink_ack and removed < max_ack_entries and sys.tryUnlinkAt(ad, entry.name)) {
                result.removed += 1;
                removed += 1;
            }
        }
    }
}

fn auditGcDir(io: Io, scope_dir: Io.Dir, repair: bool, result: *AuditResult) void {
    const gc_entry = sys.openInspectedDirAt(scope_dir, gc_dir_name, &result.bad_permissions) orelse return;
    const gc_dir = gc_entry.dir;
    defer gc_dir.close(io);
    const gc_info = sys.statFd(gc_dir.handle) catch {
        result.bad_permissions += 1;
        return;
    };
    const gc_repair = repair and gc_entry.private;

    var it = gc_dir.iterate();
    var scanned: usize = 0;
    while (it.next(io) catch null) |entry| {
        if (scanned == max_sweep_scan_entries) break;
        scanned += 1;
        const info = sys.statAtNoFollow(gc_dir.handle, entry.name) catch continue;
        if (sys.isRegularOwnedSingleLink(info) or sys.isSymlinkOwned(info)) {
            result.orphans += 1;
            if (gc_repair and sys.tryUnlinkAt(gc_dir, entry.name)) {
                result.removed += 1;
            }
        } else if (sys.isDirOwned(info)) {
            result.orphans += 1;
            if (!sys.isDirPrivate(info) or info.dev != gc_info.dev) {
                result.bad_permissions += 1;
                continue;
            }
            if (gc_repair) {
                var budget: usize = max_gc_delete_entries;
                // Best-effort bounded GC cleanup; retry on next fix (RULES S6).
                if (removePrivateDirTreeBounded(io, gc_dir, entry.name, gc_info.dev, 0, &budget, &result.bad_permissions)) {
                    result.removed += 1;
                }
            }
        } else {
            result.bad_permissions += 1;
        }
    }
}

const WireWatch = struct {
    watcher_id: []const u8,
    armed_ms: i64,
    expires_ms: i64,
};

/// Atomically persists `watches` to `<scope_dir>/inbox/<hash64>/watches.json`
/// via `tmp/` + `O_EXCL` + `fsync` + `rename` + `trySyncDir`. Unlinks
/// `watches.json` when no valid watches remain (without creating a missing inbox).
pub fn saveWatches(io: Io, scope_dir: Io.Dir, session_id: []const u8, watches: []const core.IdleWatch) !void {
    if (comptime !sys.supported) return error.Unsupported;
    if (!validSessionId(session_id)) return error.InvalidId;

    var wire_buf: [core.max_idle_watches]WireWatch = undefined;
    var count: usize = 0;
    for (watches) |*entry| {
        if (count == core.max_idle_watches) break;
        const id = entry.watcherId();
        if (!validSessionId(id) or std.mem.eql(u8, id, session_id)) continue;
        wire_buf[count] = .{
            .watcher_id = id,
            .armed_ms = entry.armed_ms,
            .expires_ms = entry.expires_ms,
        };
        count += 1;
    }

    var hash_buf: [inbox_hash_bytes]u8 = undefined;
    const hash_name = inboxDirHash(session_id, &hash_buf);
    if (count == 0) {
        const inbox_root = sys.openPrivateDirAt(scope_dir, inbox_dir_name) catch |err| switch (err) {
            error.FileNotFound => return,
            else => return err,
        };
        defer inbox_root.close(io);
        const inbox = sys.openPrivateDirAt(inbox_root, hash_name) catch |err| switch (err) {
            error.FileNotFound => return,
            else => return err,
        };
        defer inbox.close(io);
        sys.unlinkAt(inbox, watches_file_name);
        try sys.trySyncDir(inbox);
        return;
    }

    var payload_buf: [max_watches_bytes]u8 = undefined;
    var w: Io.Writer = .fixed(&payload_buf);
    std.json.Stringify.value(wire_buf[0..count], .{}, &w) catch return error.WatchesTooLarge;
    const payload = w.buffered();

    const inbox_root = try sys.openOrCreatePrivateDirAt(scope_dir, inbox_dir_name);
    defer inbox_root.close(io);
    const inbox = try sys.openOrCreatePrivateDirAt(inbox_root, hash_name);
    defer inbox.close(io);
    const tmp_dir = try sys.openOrCreatePrivateDirAt(inbox, tmp_dir_name);
    defer tmp_dir.close(io);

    var rand16: [16]u8 = undefined;
    sys.randomHex16(io, &rand16);
    var tmp_buf: ["watches-".len + 16 + ".tmp".len]u8 = undefined;
    const tmp_name = sys.concatBuf(&tmp_buf, &.{ "watches-", &rand16, ".tmp" }) catch unreachable;
    var tmp_created = false;
    errdefer if (tmp_created) sys.unlinkAt(tmp_dir, tmp_name);
    {
        const f = try sys.createExclusiveAt(tmp_dir, tmp_name, false, 0o600);
        tmp_created = true;
        defer f.close(io);
        try sys.writeAll(f, payload);
        try sys.syncFile(f);
    }
    try sys.renameAt(tmp_dir, tmp_name, inbox, watches_file_name);
    tmp_created = false;
    try sys.trySyncDir(inbox);
    try sys.trySyncDir(tmp_dir);
}

/// Safely reads `<scope_dir>/inbox/<hash64>/watches.json` (at most 16,384 bytes
/// via `openRegularAt` and `readFileLimited`), skipping malformed, duplicate-older,
/// and expired entries. Returns the number of entries written into `out`.
pub fn loadWatches(io: Io, scope_dir: Io.Dir, session_id: []const u8, out: *[core.max_idle_watches]core.IdleWatch, now_ms: i64) usize {
    if (comptime !sys.supported) return 0;
    if (!validSessionId(session_id)) return 0;
    var hash_buf: [inbox_hash_bytes]u8 = undefined;
    const hash_name = inboxDirHash(session_id, &hash_buf);
    const inbox_root = sys.openPrivateDirAt(scope_dir, inbox_dir_name) catch return 0;
    defer inbox_root.close(io);
    const inbox = sys.openPrivateDirAt(inbox_root, hash_name) catch return 0;
    defer inbox.close(io);
    const file = sys.openRegularAt(inbox, watches_file_name, false) catch return 0;
    defer file.close(io);
    var raw_buf: [max_watches_bytes + 1]u8 = undefined;
    const raw = sys.readFileLimited(file, &raw_buf, max_watches_bytes) catch return 0;
    return parseWatchesJson(raw, session_id, out, now_ms);
}

/// Non-blocking `flock(LOCK_SH | LOCK_NB)` probe on any contact lock matching
/// `<watcher_id>.<nonce16>.lock` in `scope_dir`. Returns `true` only if a
/// matching lock is `.busy`; `false` otherwise so crashed watchers are pruned.
pub fn watcherAlive(io: Io, scope_dir: Io.Dir, watcher_id: []const u8) bool {
    if (comptime !sys.supported) return false;
    if (!validSessionId(watcher_id)) return false;
    return contacts.hasBusyLockForId(io, scope_dir, watcher_id);
}

fn parseWatchesJson(raw: []const u8, session_id: []const u8, out: *[core.max_idle_watches]core.IdleWatch, now_ms: i64) usize {
    if (raw.len == 0 or raw.len > max_watches_bytes or !std.unicode.utf8ValidateSlice(raw)) return 0;
    var scan_buf: [4096]u8 = undefined;
    var fba: std.heap.FixedBufferAllocator = .init(&scan_buf);
    var scanner: std.json.Scanner = .initCompleteInput(fba.allocator(), raw);
    defer scanner.deinit();
    if ((scanner.next() catch return 0) != .array_begin) return 0;

    var count: usize = 0;
    while (true) {
        const peek = scanner.peekNextTokenType() catch return count;
        if (peek == .array_end) {
            _ = scanner.next() catch return count;
            break;
        }
        if (peek != .object_begin) {
            skipJsonValueSafe(&scanner, peek) catch return 0;
            continue;
        }
        const entry = (parseWatchObject(&scanner) catch return count) orelse continue;
        const id = entry.watcherId();
        if (!validSessionId(id) or std.mem.eql(u8, id, session_id)) continue;
        if (entry.armed_ms < 0) continue;
        const capped_expires = @min(
            entry.expires_ms,
            @min(entry.armed_ms +| core.idle_watch_ttl_ms, now_ms +| core.idle_watch_ttl_ms),
        );
        if (now_ms >= capped_expires) continue;
        var normalized = entry;
        normalized.expires_ms = capped_expires;

        var replaced = false;
        for (out[0..count]) |*existing| {
            if (std.mem.eql(u8, existing.watcherId(), id)) {
                if (normalized.armed_ms >= existing.armed_ms) existing.* = normalized;
                replaced = true;
                break;
            }
        }
        if (!replaced and count < core.max_idle_watches) {
            out[count] = normalized;
            count += 1;
        }
    }
    if ((scanner.next() catch return 0) != .end_of_document) return 0;
    return count;
}

fn parseWatchObject(scanner: *std.json.Scanner) error{Invalid}!?core.IdleWatch {
    if ((scanner.next() catch return error.Invalid) != .object_begin) return error.Invalid;
    var id_buf: [contact.max_id_bytes]u8 = undefined;
    var id_len: usize = 0;
    var armed_ms: i64 = 0;
    var expires_ms: i64 = 0;
    var seen_id = false;
    var seen_armed = false;
    var seen_expires = false;
    var valid = true;

    while (true) {
        const peek = scanner.peekNextTokenType() catch return error.Invalid;
        if (peek == .object_end) {
            _ = scanner.next() catch return error.Invalid;
            break;
        }
        if (peek != .string) return error.Invalid;
        var key_buf: [16]u8 = undefined;
        const key = try readJsonStringFixed(scanner, &key_buf);
        const val_type = scanner.peekNextTokenType() catch return error.Invalid;
        if (key) |k| {
            if (std.mem.eql(u8, k, "watcher_id")) {
                if (seen_id or val_type != .string) {
                    valid = false;
                    try skipJsonValueSafe(scanner, val_type);
                } else {
                    seen_id = true;
                    if (try readJsonStringFixed(scanner, &id_buf)) |s| {
                        id_len = s.len;
                    } else {
                        valid = false;
                    }
                }
            } else if (std.mem.eql(u8, k, "armed_ms")) {
                if (seen_armed or val_type != .number) {
                    valid = false;
                    try skipJsonValueSafe(scanner, val_type);
                } else {
                    seen_armed = true;
                    if (try readJsonInt64(scanner)) |v| {
                        armed_ms = v;
                    } else {
                        valid = false;
                    }
                }
            } else if (std.mem.eql(u8, k, "expires_ms")) {
                if (seen_expires or val_type != .number) {
                    valid = false;
                    try skipJsonValueSafe(scanner, val_type);
                } else {
                    seen_expires = true;
                    if (try readJsonInt64(scanner)) |v| {
                        expires_ms = v;
                    } else {
                        valid = false;
                    }
                }
            } else {
                try skipJsonValueSafe(scanner, val_type);
            }
        } else {
            try skipJsonValueSafe(scanner, val_type);
        }
    }

    if (!valid or !seen_id or !seen_armed or !seen_expires or id_len == 0 or id_len > contact.max_id_bytes) return null;
    var item: core.IdleWatch = .{
        .watcher_len = @intCast(id_len),
        .armed_ms = armed_ms,
        .expires_ms = expires_ms,
    };
    @memcpy(item.watcher_id[0..id_len], id_buf[0..id_len]);
    return item;
}

fn skipJsonValueSafe(scanner: *std.json.Scanner, tok_type: std.json.TokenType) error{Invalid}!void {
    switch (tok_type) {
        .array_end, .object_end, .end_of_document => return error.Invalid,
        else => scanner.skipValue() catch return error.Invalid,
    }
}

fn readJsonStringFixed(scanner: *std.json.Scanner, buf: []u8) error{Invalid}!?[]const u8 {
    var len: usize = 0;
    var overflow = false;
    while (true) {
        const tok = scanner.next() catch return error.Invalid;
        const chunk: []const u8 = switch (tok) {
            .string => |s| s,
            .partial_string => |s| s,
            .partial_string_escaped_1 => |*a| a[0..],
            .partial_string_escaped_2 => |*a| a[0..],
            .partial_string_escaped_3 => |*a| a[0..],
            .partial_string_escaped_4 => |*a| a[0..],
            else => return error.Invalid,
        };
        if (!overflow) {
            if (chunk.len <= buf.len - len) {
                @memcpy(buf[len..][0..chunk.len], chunk);
                len += chunk.len;
            } else {
                overflow = true;
            }
        }
        if (tok == .string) return if (overflow) null else buf[0..len];
    }
}

fn readJsonInt64(scanner: *std.json.Scanner) error{Invalid}!?i64 {
    var buf: [32]u8 = undefined;
    var len: usize = 0;
    var overflow = false;
    while (true) {
        const tok = scanner.next() catch return error.Invalid;
        const chunk: []const u8 = switch (tok) {
            .number => |s| s,
            .partial_number => |s| s,
            else => return error.Invalid,
        };
        if (!overflow) {
            if (chunk.len <= buf.len - len) {
                @memcpy(buf[len..][0..chunk.len], chunk);
                len += chunk.len;
            } else {
                overflow = true;
            }
        }
        if (tok == .number) {
            if (overflow) return null;
            const slice = buf[0..len];
            if (!std.json.isNumberFormattedLikeAnInteger(slice)) return null;
            return std.fmt.parseInt(i64, slice, 10) catch null;
        }
    }
}

const testing = std.testing;

fn sampleMsg(msg_id: []const u8) SpoolMessage {
    return .{
        .msg_id = msg_id,
        .source = .intercom,
        .from_id = "sender-a",
        .from_name = "round-yak",
        .from_mode = .auto,
        .to_id = "target-b",
        .sent_ms = 1_000,
        .hop = 0,
        .host = "studio",
        .body = "hello\nworld",
    };
}

test "spool enqueue dedupes per sender, enforces 8 per sender, and tracks DirStamp" {
    if (comptime !sys.supported) return error.SkipZigTest;
    const io = testing.io;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    const m0 = "00000000000000000000000000000001";
    try testing.expectEqual(EnqueueResult.queued, try enqueue(io, tmp.dir, sampleMsg(m0), 1_000));
    try testing.expectEqual(EnqueueResult.duplicate, try enqueue(io, tmp.dir, sampleMsg(m0), 1_001));

    // A distinct sender (or CLI) using the same msg_id is isolated and not deduplicated.
    var other_sender = sampleMsg(m0);
    other_sender.from_id = "sender-b";
    other_sender.body = "from b";
    try testing.expectEqual(EnqueueResult.queued, try enqueue(io, tmp.dir, other_sender, 1_002));
    var cli_msg = sampleMsg(m0);
    cli_msg.source = .cli;
    cli_msg.from_id = "cli";
    cli_msg.from_name = "cli";
    cli_msg.from_mode = .ask;
    cli_msg.body = "from cli";
    try testing.expectEqual(EnqueueResult.queued, try enqueue(io, tmp.dir, cli_msg, 1_003));

    var id_buf: [32]u8 = undefined;
    for (2..max_sender_pending + 1) |i| {
        const id = std.mem.print(&id_buf, "{x:0>32}", .{i}) catch unreachable;
        try testing.expectEqual(EnqueueResult.queued, try enqueue(io, tmp.dir, sampleMsg(id), 1_000 + @as(i64, @intCast(i))));
    }
    const over = "000000000000000000000000000000ff";
    try testing.expectEqual(EnqueueResult.queue_full, try enqueue(io, tmp.dir, sampleMsg(over), 2_000));

    // DirStamp is present and stable without changes.
    const s1 = pollInboxStamp(io, tmp.dir, "target-b").?;
    const s2 = pollInboxStamp(io, tmp.dir, "target-b").?;
    try testing.expect(s1.eql(s2));

    // matchPendingBodyForSender keeps distinct senders separate.
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try testing.expectEqual(PendingBodyMatch.match, try matchPendingBodyForSender(arena, io, tmp.dir, "target-b", "sender-a", m0, .intercom, "hello\nworld"));
    try testing.expectEqual(PendingBodyMatch.match, try matchPendingBodyForSender(arena, io, tmp.dir, "target-b", "sender-b", m0, .intercom, "from b"));
    try testing.expectEqual(PendingBodyMatch.mismatch, try matchPendingBodyForSender(arena, io, tmp.dir, "target-b", "sender-b", m0, .intercom, "hello\nworld"));
    try testing.expectEqual(PendingBodyMatch.match, try matchPendingBodyForSender(arena, io, tmp.dir, "target-b", "cli", m0, .cli, "from cli"));

    // Acking m0 for sender-a does not block or expose m0 for cli; readAck fails closed when ambiguous.
    var drain = DrainSession.open(io, tmp.dir, "target-b") orelse return error.TestUnexpectedResult;
    defer drain.close(io);
    var entries: [max_scan_entries]PendingEntry = undefined;
    const n = drain.listPending(io, &entries);
    var sh_a: [16]u8 = undefined;
    var sh_cli: [16]u8 = undefined;
    senderHash16("sender-a", &sh_a);
    senderHash16("cli", &sh_cli);
    for (entries[0..n]) |*entry| {
        if (std.mem.eql(u8, &entry.parsed.msg_id, m0) and std.mem.eql(u8, &entry.parsed.sender_hex, &sh_a)) {
            try testing.expectEqual(AckWriteResult.written, try drain.ackAndUnlink(io, entry.name(), .{
                .msg_id = m0,
                .status = .denied,
                .reason = "cross_class",
                .at_ms = 3_000,
            }));
        }
    }
    try testing.expect(drain.hasAckForSender(&sh_a, m0));
    try testing.expect(!drain.hasAckForSender(&sh_cli, m0));
    try testing.expect((try readAckForSender(arena, io, tmp.dir, "target-b", "cli", m0)) == .not_found);
    const ack_a = (try readAckForSender(arena, io, tmp.dir, "target-b", "sender-a", m0)).found;
    try testing.expectEqual(AckStatus.denied, ack_a.status);
    try testing.expect(ackBodyHashMatches(ack_a, "hello\nworld"));
    try testing.expect(!ackBodyHashMatches(ack_a, "different"));
    try testing.expect(!ackBodyHashMatches(.{ .msg_id = m0, .status = .delivered, .at_ms = 1 }, "hello\nworld"));

    for (entries[0..n]) |*entry| {
        if (std.mem.eql(u8, &entry.parsed.msg_id, m0) and std.mem.eql(u8, &entry.parsed.sender_hex, &sh_cli)) {
            try testing.expectEqual(AckWriteResult.written, try drain.ackAndUnlink(io, entry.name(), .{
                .msg_id = m0,
                .status = .delivered,
                .at_ms = 3_001,
            }));
        }
    }
    const ack_cli = (try readAckForSender(arena, io, tmp.dir, "target-b", "cli", m0)).found;
    try testing.expectEqual(AckStatus.delivered, ack_cli.status);
    try testing.expect(ackBodyHashMatches(ack_cli, "from cli"));
    // Unscoped readAck fails closed when two senders both hold acks for m0.
    try testing.expect((try readAck(arena, io, tmp.dir, "target-b", m0)) == .read_error);

    try testing.expect(DrainSession.open(io, tmp.dir, "missing") == null);
}

test "saveWatches and loadWatches write atomically, skip expired or malformed, unlink when empty, and watcherAlive probes flock" {
    if (comptime !sys.supported) return error.SkipZigTest;
    const io = testing.io;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    // Saving empty watches on a missing inbox succeeds without creating `inbox/`.
    try saveWatches(io, tmp.dir, "target-w", &.{});
    try testing.expectError(error.FileNotFound, sys.statAtNoFollow(tmp.dir.handle, inbox_dir_name));

    var w_expired: core.IdleWatch = .{ .watcher_len = "w-old".len, .armed_ms = 1_000, .expires_ms = 5_000 };
    @memcpy(w_expired.watcher_id[0.."w-old".len], "w-old");
    var w_live: core.IdleWatch = .{ .watcher_len = "w-live".len, .armed_ms = 2_000, .expires_ms = 100_000 };
    @memcpy(w_live.watcher_id[0.."w-live".len], "w-live");
    try saveWatches(io, tmp.dir, "target-w", &.{ w_expired, w_live });

    var hash_buf: [inbox_hash_bytes]u8 = undefined;
    const hash_name = inboxDirHash("target-w", &hash_buf);
    const inbox_root = try sys.openPrivateDirAt(tmp.dir, inbox_dir_name);
    defer inbox_root.close(io);
    const inbox = try sys.openPrivateDirAt(inbox_root, hash_name);
    defer inbox.close(io);
    _ = try sys.statAtNoFollow(inbox.handle, watches_file_name);
    const tmp_dir = try sys.openPrivateDirAt(inbox, tmp_dir_name);
    defer tmp_dir.close(io);
    var tmp_it = tmp_dir.iterate();
    try testing.expect((try tmp_it.next(io)) == null);

    var loaded: [core.max_idle_watches]core.IdleWatch = undefined;
    const n1 = loadWatches(io, tmp.dir, "target-w", &loaded, 10_000);
    try testing.expectEqual(@as(usize, 1), n1);
    try testing.expectEqualStrings("w-live", loaded[0].watcherId());
    try testing.expectEqual(@as(i64, 2_000), loaded[0].armed_ms);
    try testing.expectEqual(@as(i64, 100_000), loaded[0].expires_ms);

    // Malformed, wrong-type, invalid-id, cli, and self entries are skipped.
    sys.unlinkAt(inbox, watches_file_name);
    try writeRawSpoolFile(
        io,
        inbox,
        watches_file_name,
        "[123,{\"watcher_id\":42,\"armed_ms\":1,\"expires_ms\":99999}," ++
            "{\"watcher_id\":\"cli\",\"armed_ms\":1,\"expires_ms\":99999}," ++
            "{\"watcher_id\":\"../x\",\"armed_ms\":1,\"expires_ms\":99999}," ++
            "{\"watcher_id\":\"target-w\",\"armed_ms\":1,\"expires_ms\":99999}," ++
            "{\"watcher_id\":\"w-bad-ts\",\"armed_ms\":-1,\"expires_ms\":99999}," ++
            "{\"watcher_id\":\"w-good\",\"armed_ms\":1,\"expires_ms\":99999,\"extra\":[true]}]",
    );
    const n2 = loadWatches(io, tmp.dir, "target-w", &loaded, 10);
    try testing.expectEqual(@as(usize, 1), n2);
    try testing.expectEqualStrings("w-good", loaded[0].watcherId());

    // Saving an empty slice unlinks watches.json.
    try saveWatches(io, tmp.dir, "target-w", &.{});
    try testing.expectError(error.FileNotFound, sys.statAtNoFollow(inbox.handle, watches_file_name));
    try testing.expectEqual(@as(usize, 0), loadWatches(io, tmp.dir, "target-w", &loaded, 10));

    // watcherAlive checks LOCK_SH|LOCK_NB on <id>.<nonce16>.lock.
    var live_offer = try contacts.Offer.take(io, tmp.dir, "watcher-live");
    defer live_offer.withdraw(io, tmp.dir);
    try testing.expect(watcherAlive(io, tmp.dir, "watcher-live"));
    try testing.expect(!watcherAlive(io, tmp.dir, "watcher-absent"));
    try testing.expect(!watcherAlive(io, tmp.dir, "cli"));

    const dead_offer = try contacts.Offer.take(io, tmp.dir, "watcher-dead");
    dead_offer.lock.close(io);
    try testing.expect(!watcherAlive(io, tmp.dir, "watcher-dead"));
}

fn writeRawSpoolFile(io: Io, dir: Io.Dir, name: []const u8, bytes: []const u8) !void {
    const f = try sys.createExclusiveAt(dir, name, false, 0o600);
    defer f.close(io);
    try sys.writeAll(f, bytes);
}

test "DrainSession open, listPending, readMessage, ackAndUnlink, seedDedup, sweep, and hasPendingMail" {
    if (comptime !sys.supported) return error.SkipZigTest;
    const io = testing.io;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    try testing.expect(!hasPendingMail(io, tmp.dir, "target-b"));
    try testing.expect(DrainSession.open(io, tmp.dir, "target-b") == null);
    try testing.expect(DrainSession.open(io, tmp.dir, "cli") == null);
    try testing.expect(DrainSession.open(io, tmp.dir, "../escape") == null);

    const m1 = "00000000000000000000000000000001";
    const m2 = "00000000000000000000000000000002";
    const m3 = "00000000000000000000000000000003";
    try testing.expectEqual(EnqueueResult.queued, try enqueue(io, tmp.dir, sampleMsg(m2), 2_000));
    try testing.expectEqual(EnqueueResult.queued, try enqueue(io, tmp.dir, sampleMsg(m3), 3_000));
    try testing.expectEqual(EnqueueResult.queued, try enqueue(io, tmp.dir, sampleMsg(m1), 1_000));
    try testing.expect(hasPendingMail(io, tmp.dir, "target-b"));

    // Open succeeds and blocks a second concurrent DrainSession.
    var session = DrainSession.open(io, tmp.dir, "target-b") orelse return error.TestUnexpectedResult;
    defer session.close(io);
    try testing.expect(DrainSession.open(io, tmp.dir, "target-b") == null);

    // Stray files in new/ are ignored by listPending.
    try writeRawSpoolFile(io, session.new_dir, "stray.txt", "ignored");

    // m1 was clamped to 3_000 by enqueue skew rules, so sort order is m2 (2000), m1 (3000), m3 (3000).
    var entries: [max_scan_entries]PendingEntry = undefined;
    const count = session.listPending(io, &entries);
    try testing.expectEqual(@as(usize, 3), count);
    try testing.expectEqualStrings(m2, &entries[0].parsed.msg_id);
    try testing.expectEqualStrings(m1, &entries[1].parsed.msg_id);
    try testing.expectEqualStrings(m3, &entries[2].parsed.msg_id);
    try testing.expect(std.mem.order(u8, entries[0].name(), entries[1].name()) == .lt);
    try testing.expect(std.mem.order(u8, entries[1].name(), entries[2].name()) == .lt);

    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // Valid readMessage returns .ok with matching fields.
    switch (session.readMessage(arena, io, &entries[0])) {
        .ok => |msg| {
            try testing.expectEqualStrings(m2, msg.msg_id);
            try testing.expectEqualStrings("sender-a", msg.from_id);
            try testing.expectEqualStrings("hello\nworld", msg.body);
        },
        else => return error.TestUnexpectedResult,
    }

    // Craft hop=17 (hop_limit), corrupt JSON, msg_id mismatch, sender_hex mismatch, and hop=17 + msg_id mismatch.
    var sender_hex: [16]u8 = undefined;
    senderHash16("sender-a", &sender_hex);
    var wrong_sender_hex: [16]u8 = undefined;
    senderHash16("sender-other", &wrong_sender_hex);

    const id_hop = "00000000000000000000000000000010";
    const id_bad = "00000000000000000000000000000011";
    const id_mid = "00000000000000000000000000000012";
    const id_snd = "00000000000000000000000000000013";
    const id_both = "00000000000000000000000000000014";
    var nb: [file_name_bytes]u8 = undefined;

    const hop_json = "{\"version\":1,\"msg_id\":\"" ++ id_hop ++ "\",\"source\":\"intercom\",\"from_id\":\"sender-a\",\"from_name\":\"round-yak\",\"from_mode\":\"auto\",\"to_id\":\"target-b\",\"sent_ms\":4000,\"hop\":17,\"host\":\"studio\",\"body\":\"ok\"}";
    try testing.expectError(error.Invalid, decodeMessage(arena, hop_json));
    const hop_name = formatFileName(&nb, 4_000, id_hop, &sender_hex).?;
    try writeRawSpoolFile(io, session.new_dir, hop_name, hop_json);
    const hop_entry: PendingEntry = .{ .name_buf = nb, .parsed = parseFileName(hop_name).? };
    try testing.expectEqual(ReadMessageResult.hop_limit, session.readMessage(arena, io, &hop_entry));

    const bad_name = formatFileName(&nb, 4_001, id_bad, &sender_hex).?;
    try writeRawSpoolFile(io, session.new_dir, bad_name, "{not-json");
    const bad_entry: PendingEntry = .{ .name_buf = nb, .parsed = parseFileName(bad_name).? };
    try testing.expectEqual(ReadMessageResult.invalid, session.readMessage(arena, io, &bad_entry));

    const mid_json = "{\"version\":1,\"msg_id\":\"" ++ id_hop ++ "\",\"source\":\"intercom\",\"from_id\":\"sender-a\",\"from_name\":\"round-yak\",\"from_mode\":\"auto\",\"to_id\":\"target-b\",\"sent_ms\":4002,\"hop\":0,\"host\":\"studio\",\"body\":\"ok\"}";
    const mid_name = formatFileName(&nb, 4_002, id_mid, &sender_hex).?;
    try writeRawSpoolFile(io, session.new_dir, mid_name, mid_json);
    const mid_entry: PendingEntry = .{ .name_buf = nb, .parsed = parseFileName(mid_name).? };
    try testing.expectEqual(ReadMessageResult.invalid, session.readMessage(arena, io, &mid_entry));

    const snd_json = "{\"version\":1,\"msg_id\":\"" ++ id_snd ++ "\",\"source\":\"intercom\",\"from_id\":\"sender-a\",\"from_name\":\"round-yak\",\"from_mode\":\"auto\",\"to_id\":\"target-b\",\"sent_ms\":4003,\"hop\":0,\"host\":\"studio\",\"body\":\"ok\"}";
    const snd_name = formatFileName(&nb, 4_003, id_snd, &wrong_sender_hex).?;
    try writeRawSpoolFile(io, session.new_dir, snd_name, snd_json);
    const snd_entry: PendingEntry = .{ .name_buf = nb, .parsed = parseFileName(snd_name).? };
    try testing.expectEqual(ReadMessageResult.invalid, session.readMessage(arena, io, &snd_entry));

    const both_name = formatFileName(&nb, 4_004, id_both, &sender_hex).?;
    try writeRawSpoolFile(io, session.new_dir, both_name, hop_json);
    const both_entry: PendingEntry = .{ .name_buf = nb, .parsed = parseFileName(both_name).? };
    try testing.expectEqual(ReadMessageResult.invalid, session.readMessage(arena, io, &both_entry));

    // ackAndUnlink writes once before unlinking and rejects overwrite on retry.
    try testing.expect(!session.hasAckForSender(&sender_hex, m2));
    try testing.expectEqual(AckWriteResult.written, try session.ackAndUnlink(io, entries[0].name(), .{
        .msg_id = m2,
        .status = .delivered,
        .seq = 7,
        .at_ms = 5_000,
    }));
    try testing.expect(session.hasAckForSender(&sender_hex, m2));
    try testing.expect(!session.hasAckForSender(&wrong_sender_hex, m2));
    try testing.expectError(error.FileNotFound, sys.statAtNoFollow(session.new_dir.handle, entries[0].name()));

    try writeRawSpoolFile(io, session.new_dir, entries[0].name(), "dup");
    try testing.expectEqual(AckWriteResult.already_exists, try session.ackAndUnlink(io, entries[0].name(), .{
        .msg_id = m2,
        .status = .rejected,
        .reason = "invalid",
        .at_ms = 6_000,
    }));
    try testing.expectError(error.FileNotFound, sys.statAtNoFollow(session.new_dir.handle, entries[0].name()));
    var m2_ack_buf: [ack_file_name_bytes]u8 = undefined;
    const m2_ack_name = formatAckName(&m2_ack_buf, &sender_hex, m2).?;
    const ack_file = try sys.openRegularAt(session.ack_dir, m2_ack_name, false);
    defer ack_file.close(io);
    var ack_raw: [max_ack_bytes + 1]u8 = undefined;
    const saved_ack = try decodeAck(arena, try sys.readFileLimited(ack_file, &ack_raw, max_ack_bytes));
    try testing.expectEqual(AckStatus.delivered, saved_ack.status);
    try testing.expectEqual(@as(?u64, 7), saved_ack.seq);
    try testing.expect(ackBodyHashMatches(saved_ack, "hello\nworld"));

    // unlinkDuplicate removes the file without creating an ack.
    session.unlinkDuplicate(entries[1].name());
    try testing.expect(!session.hasAckForSender(&sender_hex, m1));
    try testing.expectError(error.FileNotFound, sys.statAtNoFollow(session.new_dir.handle, entries[1].name()));

    // Clean out crafted entries.
    for ([_]*const PendingEntry{ &hop_entry, &bad_entry, &mid_entry, &snd_entry, &both_entry }) |e| {
        session.unlinkDuplicate(e.name());
    }

    // seedDedup reads only valid lowercase 32-hex .json files from ack/.
    try writeRawSpoolFile(io, session.ack_dir, "000000000000000000000000000000AA.json", "{}");
    try writeRawSpoolFile(io, session.ack_dir, "000000000000000000000000000000bb.txt", "{}");
    var ring: core.DedupRing = .{};
    session.seedDedup(io, &ring);
    try testing.expect(ring.contains(core.DedupRing.parseHex16(m2).?));
    try testing.expectEqual(@as(u16, 1), ring.len);

    // sweepExpired expires remaining m3 while holding DrainSession's lock.
    const future_ms = Io.Clock.real.now(io).toMilliseconds() +| (25 * std.time.ms_per_hour);
    session.sweepExpired(io, tmp.dir, future_ms);
    try testing.expect(session.hasAckForSender(&sender_hex, m3));
    try testing.expect(!hasPendingMail(io, tmp.dir, "target-b"));
}

test "spool message enforces canonical 13-field contract and cli invariant" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const id = "0123456789abcdef0123456789abcdef";
    // Missing required source/hop/to_id/from_name/host is rejected.
    try testing.expectError(error.Invalid, decodeMessage(a, "{\"version\":1,\"msg_id\":\"" ++ id ++ "\",\"from_id\":\"a\",\"from_mode\":\"ask\",\"sent_ms\":1,\"body\":\"ok\"}"));
    // CLI invariant: source == cli iff from_id == "cli".
    var bad_cli = sampleMsg(id);
    bad_cli.from_id = "cli";
    try testing.expect(!validMessage(bad_cli));
    bad_cli.source = .cli;
    try testing.expect(validMessage(bad_cli));
    var bad_intercom = sampleMsg(id);
    bad_intercom.source = .cli;
    try testing.expect(!validMessage(bad_intercom));
    // Self-send rejected; hop > 16 rejected; hop == 16 accepted.
    var self_msg = sampleMsg(id);
    self_msg.to_id = self_msg.from_id;
    try testing.expect(!validMessage(self_msg));
    var hop16 = sampleMsg(id);
    hop16.hop = 16;
    try testing.expect(validMessage(hop16));
    hop16.hop = 17;
    try testing.expect(!validMessage(hop16));
    // Ack reason enforces <= 32B [a-z0-9_].
    try testing.expect(validReason("queue_full"));
    try testing.expect(!validReason("Queue-Full"));
    try testing.expect(!validReason(""));
    try testing.expectError(error.Incompatible, decodeMessage(a, "{\"version\":2}"));
    var r32: [32]u8 = undefined;
    sys.randomHex32(testing.io, &r32);
    try testing.expect(validMsgId(&r32));
}

test "spool strict codec, encodeMessageFixed cap, filename guards, skew clamp, and twin sweep" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // StrictInt and StrictString reject JSON coercions in checkVersion, decodeMessage, and decodeAck.
    for ([_][]const u8{
        "{\"version\":\"2\"}",
        "{\"version\":2.0}",
        "{\"version\":\"1\",\"msg_id\":\"" ++ fuzz_msg_id ++ "\",\"status\":\"denied\",\"at_ms\":1}",
        "{\"version\":1,\"msg_id\":\"" ++ fuzz_msg_id ++ "\",\"status\":\"denied\",\"seq\":\"1_0\",\"at_ms\":1}",
        "{\"version\":1,\"msg_id\":\"" ++ fuzz_msg_id ++ "\",\"status\":\"denied\",\"at_ms\":\"+1\"}",
        "{\"version\":1,\"msg_id\":\"" ++ fuzz_msg_id ++ "\",\"status\":\"denied\",\"at_ms\":\"0x1\"}",
        "{\"version\":1,\"msg_id\":\"" ++ fuzz_msg_id ++ "\",\"status\":\"denied\",\"at_ms\":-0}",
        "{\"version\":1,\"msg_id\":\"" ++ fuzz_msg_id ++ "\",\"status\":\"denied\",\"at_ms\":9e18}",
        "{\"version\":1,\"msg_id\":\"" ++ fuzz_msg_id ++ "\",\"status\":[100,101,110,105,101,100],\"at_ms\":1}",
        "{\"version\":1,\"msg_id\":\"" ++ fuzz_msg_id ++ "\",\"status\":\"denied\",\"reason\":[111,107],\"at_ms\":1}",
    }) |bad_ack| {
        try testing.expectError(error.Invalid, decodeAck(a, bad_ack));
    }
    try testing.expectError(error.Invalid, decodeMessage(a, "{\"version\":\"2\"}"));
    try testing.expectError(error.Invalid, decodeMessage(a, fuzz_msg_base ++ ",\"reply_to\":[97]}"));
    try testing.expectError(error.Invalid, decodeMessage(a, "{\"version\":1,\"msg_id\":\"" ++ fuzz_msg_id ++ "\",\"source\":\"cli\",\"from_id\":\"cli\",\"from_name\":\"cli\",\"from_mode\":\"ask\",\"to_id\":\"target-1\",\"sent_ms\":1.0,\"hop\":0,\"host\":\"studio\",\"body\":\"ok\"}"));
    try testing.expectError(error.Invalid, decodeMessage(a, "{\"version\":1,\"msg_id\":\"" ++ fuzz_msg_id ++ "\",\"source\":\"cli\",\"from_id\":\"cli\",\"from_name\":\"cli\",\"from_mode\":\"ask\",\"to_id\":\"target-1\",\"sent_ms\":1,\"hop\":0,\"host\":\"studio\",\"body\":[111,107]}"));

    // encodeMessageFixed enforces max_message_bytes.
    const big_body: [max_message_bytes]u8 = @splat('a');
    var big = sampleMsg(fuzz_msg_id);
    big.body = &big_body;
    var enc_buf: [max_message_bytes]u8 = undefined;
    try testing.expectError(error.MessageTooLarge, encodeMessageFixed(big, &enc_buf));

    // formatFileName, formatAckName, and parseFileName enforce msg_id and i64 timestamp bounds.
    var fbuf: [file_name_bytes]u8 = undefined;
    var abuf: [ack_file_name_bytes]u8 = undefined;
    const sh: [16]u8 = "fedcba9876543210".*;
    try testing.expect(formatFileName(&fbuf, 0, "short", &sh) == null);
    try testing.expect(formatFileName(&fbuf, 0, fuzz_msg_id ++ "0", &sh) == null);
    try testing.expect(formatFileName(&fbuf, 0, "0123456789ABCDEF0123456789abcdef", &sh) == null);
    try testing.expect(formatFileName(&fbuf, -1, fuzz_msg_id, &sh) == null);
    try testing.expect(formatFileName(&fbuf, std.math.minInt(i64), fuzz_msg_id, &sh) == null);
    try testing.expect(formatAckName(&abuf, &sh, "short") == null);
    try testing.expect(formatAckName(&abuf, &sh, fuzz_msg_id ++ "0") == null);
    try testing.expect(parseFileName("8000000000000000-" ++ fuzz_msg_id ++ "-fedcba9876543210.json") == null);
    try testing.expectEqual(std.math.maxInt(i64), parseFileName("7fffffffffffffff-" ++ fuzz_msg_id ++ "-fedcba9876543210.json").?.sent_ms);

    if (comptime !sys.supported) return;
    const io = testing.io;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    const m1 = "00000000000000000000000000000011";
    const m2 = "00000000000000000000000000000012";
    const m3 = "00000000000000000000000000000013";
    const m4 = "00000000000000000000000000000014";
    const m_old = "00000000000000000000000000000099";
    try testing.expectEqual(EnqueueResult.queued, try enqueue(io, tmp.dir, sampleMsg(m1), 1_000));
    try testing.expectEqual(EnqueueResult.queued, try enqueue(io, tmp.dir, sampleMsg(m2), 900));
    try testing.expectEqual(EnqueueResult.queued, try enqueue(io, tmp.dir, sampleMsg(m3), std.math.maxInt(i64)));
    try testing.expectEqual(EnqueueResult.queued, try enqueue(io, tmp.dir, sampleMsg(m4), 1_500));

    var sender_hex: [16]u8 = undefined;
    senderHash16("sender-a", &sender_hex);
    var m1_buf: [file_name_bytes]u8 = undefined;
    var m2_buf: [file_name_bytes]u8 = undefined;
    var m4_buf: [file_name_bytes]u8 = undefined;
    const m1_name = formatFileName(&m1_buf, 1_000, m1, &sender_hex).?;
    const m2_name = formatFileName(&m2_buf, 1_000, m2, &sender_hex).?;
    const m4_name = formatFileName(&m4_buf, 1_500, m4, &sender_hex).?;

    var old_ack_tmp_buf: [tmp_file_name_bytes]u8 = undefined;
    const old_ack_tmp = std.mem.print(&old_ack_tmp_buf, "{s}-{s}-0123456789abcdef.ack.tmp", .{ &sender_hex, m_old }) catch unreachable;
    {
        const dirs = try openInboxDirs(io, tmp.dir, "target-b");
        defer dirs.close(io);
        try testing.expect(!(try ackExistsForSender(dirs.ack, &sender_hex, "short")));

        var raw: [max_message_bytes + 1]u8 = undefined;
        const f2 = try sys.openRegularAt(dirs.new, m2_name, false);
        defer f2.close(io);
        try testing.expectEqual(@as(i64, 1_000), (try decodeMessage(a, try sys.readFileLimited(f2, &raw, max_message_bytes))).sent_ms);
        const f4 = try sys.openRegularAt(dirs.new, m4_name, false);
        defer f4.close(io);
        try testing.expectEqual(@as(i64, 1_500), (try decodeMessage(a, try sys.readFileLimited(f4, &raw, max_message_bytes))).sent_ms);

        // Simulate crashed hardLinkAt fallback twins plus an unrelated external hard link.
        try testing.expectEqual(AckWriteResult.written, try writeAckOnce(io, dirs.tmp, dirs.ack, &sender_hex, .{ .msg_id = m_old, .status = .delivered, .at_ms = 1_000 }));
        const old_ack_name = formatAckName(&abuf, &sender_hex, m_old).?;
        try dirs.new.hardLink(m1_name, dirs.tmp, m1 ++ "-0123456789abcdef.tmp", io, .{ .follow_symlinks = false });
        try dirs.ack.hardLink(old_ack_name, dirs.tmp, old_ack_tmp, io, .{ .follow_symlinks = false });
        const ext = try sys.createExclusiveAt(tmp.dir, "outside", false, 0o600);
        ext.close(io);
        try tmp.dir.hardLink("outside", dirs.tmp, "000000000000000000000000000000aa-0123456789abcdef.tmp", io, .{ .follow_symlinks = false });
    }

    const future_ms = Io.Clock.real.now(io).toMilliseconds() +| (25 * std.time.ms_per_hour);
    {
        var session = DrainSession.open(io, tmp.dir, "target-b") orelse return error.TestUnexpectedResult;
        defer session.close(io);
        session.sweepExpired(io, tmp.dir, future_ms);
    }
    {
        const dirs = try openInboxDirs(io, tmp.dir, "target-b");
        defer dirs.close(io);
        try testing.expect(!(try ackExistsForSender(dirs.ack, &sender_hex, m_old)));
        try testing.expect(try ackExistsForSender(dirs.ack, &sender_hex, m1));
        try testing.expectError(error.FileNotFound, sys.statAtNoFollow(dirs.tmp.handle, m1 ++ "-0123456789abcdef.tmp"));
        try testing.expectError(error.FileNotFound, sys.statAtNoFollow(dirs.tmp.handle, old_ack_tmp));
        _ = try sys.statAtNoFollow(dirs.tmp.handle, "000000000000000000000000000000aa-0123456789abcdef.tmp");
    }
}

const spool_fuzz_buffer_bytes = max_message_bytes + 1;
const ack_fuzz_buffer_bytes = max_ack_bytes + 1;
const spool_filename_fuzz_buffer_bytes = contact.max_host_bytes + 1;
const watches_fuzz_buffer_bytes = max_watches_bytes + 1;
// `{"version":1,"msg_id":"<32>","status":"delivered","reason":"<32>","seq":<20>,"at_ms":<19>,"body_hash":"<64>"}`
const max_encoded_ack_bytes = 256;

const fuzz_msg_id = "0123456789abcdef0123456789abcdef";
const fuzz_msg_base = "{\"version\":1,\"msg_id\":\"" ++ fuzz_msg_id ++ "\",\"source\":\"intercom\",\"from_id\":\"sender-1\",\"from_name\":\"round-yak\",\"from_mode\":\"auto\",\"to_id\":\"target-1\",\"sent_ms\":1,\"hop\":0,\"host\":\"studio\",\"body\":\"ok\"";
const fuzz_ack_valid = "{\"version\":1,\"msg_id\":\"" ++ fuzz_msg_id ++ "\",\"status\":\"denied\",\"at_ms\":0}";

inline fn fuzzRepeat(comptime text: []const u8, comptime count: usize) *const [text.len * count:0]u8 {
    return comptime blk: {
        @setEvalBranchQuota(2_000_000);
        var bytes: [text.len * count:0]u8 = undefined;
        for (0..count) |i| {
            @memcpy(bytes[i * text.len ..][0..text.len], text);
        }
        bytes[text.len * count] = 0;
        const final = bytes;
        break :blk &final;
    };
}

fn fuzzSpool(_: void, smith: *std.testing.Smith) anyerror!void {
    const fuzz_seed = @import("fuzz_seed");
    var buffer: [spool_fuzz_buffer_bytes]u8 = undefined;
    const len: usize = @intCast(smith.slice(&buffer));
    const bytes = buffer[0..len];
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const msg = decodeMessage(arena.allocator(), bytes) catch |err| switch (err) {
        error.OutOfMemory => return err,
        error.Invalid, error.Incompatible => return,
    };
    try testing.expect(len <= max_message_bytes);
    try testing.expect(std.unicode.utf8ValidateSlice(bytes));
    // Verify `.allocate = .alloc_always`: clobbering `bytes` never corrupts `msg`.
    @memset(bytes, 0xff);
    try testing.expect(validMessage(msg));

    var dir_hash_buf: [inbox_hash_bytes]u8 = undefined;
    try testing.expect(sys.validHexLower(inboxDirHash(msg.to_id, &dir_hash_buf)));
    var sender_hex: [16]u8 = undefined;
    senderHash16(msg.from_id, &sender_hex);
    try testing.expect(sys.validHexLower(&sender_hex));
    var name_buf: [file_name_bytes]u8 = undefined;
    const file_name = formatFileName(&name_buf, msg.sent_ms, msg.msg_id, &sender_hex) orelse return error.TestUnexpectedResult;
    const parsed_name = parseFileName(file_name) orelse return error.TestUnexpectedResult;
    try testing.expectEqual(msg.sent_ms, parsed_name.sent_ms);
    try fuzz_seed.expectEqualEscaped(msg.msg_id, &parsed_name.msg_id);
    try fuzz_seed.expectEqualEscaped(&sender_hex, &parsed_name.sender_hex);

    var out: [max_message_bytes]u8 = undefined;
    const encoded = try encodeMessageFixed(msg, &out);
    try testing.expect(encoded.len <= len);
    try testing.expect(std.unicode.utf8ValidateSlice(encoded));
    const decoded = try decodeMessage(arena.allocator(), encoded);
    try testing.expectEqualDeep(msg, decoded);

    var out2: [max_message_bytes]u8 = undefined;
    const encoded2 = try encodeMessageFixed(decoded, &out2);
    try fuzz_seed.expectEqualEscaped(encoded, encoded2);
}

fn fuzzAck(_: void, smith: *std.testing.Smith) anyerror!void {
    const fuzz_seed = @import("fuzz_seed");
    var buffer: [ack_fuzz_buffer_bytes]u8 = undefined;
    const len: usize = @intCast(smith.slice(&buffer));
    const bytes = buffer[0..len];
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const ack = decodeAck(arena.allocator(), bytes) catch |err| switch (err) {
        error.OutOfMemory => return err,
        error.Invalid, error.Incompatible => return,
    };
    try testing.expect(len <= max_ack_bytes);
    try testing.expect(std.unicode.utf8ValidateSlice(bytes));
    @memset(bytes, 0xff);
    try testing.expect(validAck(ack));

    const fuzz_sender_hex: [16]u8 = "0123456789abcdef".*;
    var ack_name_buf: [ack_file_name_bytes]u8 = undefined;
    const ack_name = formatAckName(&ack_name_buf, &fuzz_sender_hex, ack.msg_id) orelse return error.TestUnexpectedResult;
    try testing.expectEqual(@as(usize, ack_file_name_bytes), ack_name.len);
    try testing.expectEqualStrings(&fuzz_sender_hex, ack_name[0..16]);
    try testing.expectEqual(@as(u8, '-'), ack_name[16]);
    try fuzz_seed.expectEqualEscaped(ack.msg_id, ack_name[17..49]);
    try testing.expectEqualStrings(".json", ack_name[49..]);

    var out: [max_ack_bytes]u8 = undefined;
    var w: Io.Writer = .fixed(&out);
    try encodeAck(ack, &w);
    const encoded = w.buffered();
    try testing.expect(encoded.len <= max_encoded_ack_bytes);
    try testing.expect(std.unicode.utf8ValidateSlice(encoded));
    const decoded = try decodeAck(arena.allocator(), encoded);
    try testing.expectEqualDeep(ack, decoded);

    var out2: [max_ack_bytes]u8 = undefined;
    var w2: Io.Writer = .fixed(&out2);
    try encodeAck(decoded, &w2);
    try fuzz_seed.expectEqualEscaped(encoded, w2.buffered());
}

fn fuzzSpoolFilename(_: void, smith: *std.testing.Smith) anyerror!void {
    const fuzz_seed = @import("fuzz_seed");
    var buffer: [spool_filename_fuzz_buffer_bytes]u8 = undefined;
    const len: usize = @intCast(smith.slice(&buffer));
    const bytes = buffer[0..len];

    if (parseFileName(bytes)) |parsed| {
        try testing.expectEqual(@as(usize, file_name_bytes), len);
        try testing.expect(parsed.sent_ms >= 0);
        try testing.expectEqual(@as(u8, '-'), bytes[16]);
        try testing.expectEqual(@as(u8, '-'), bytes[49]);
        try testing.expectEqualStrings(".json", bytes[66..71]);
        try testing.expect(sys.validHexLower(bytes[0..16]));
        try testing.expect(validMsgId(&parsed.msg_id));
        try testing.expect(sys.validHexLower(&parsed.sender_hex));
        var formatted_buf: [file_name_bytes]u8 = undefined;
        const formatted = formatFileName(&formatted_buf, parsed.sent_ms, &parsed.msg_id, &parsed.sender_hex) orelse return error.TestUnexpectedResult;
        try fuzz_seed.expectEqualEscaped(bytes, formatted);
        var mutated: [file_name_bytes]u8 = bytes[0..file_name_bytes].*;
        mutated[16] = '_';
        try testing.expect(parseFileName(&mutated) == null);
        mutated[16] = '-';
        mutated[49] = '_';
        try testing.expect(parseFileName(&mutated) == null);
        mutated[49] = '-';
        mutated[67] = 'J';
        try testing.expect(parseFileName(&mutated) == null);
        mutated[67] = 'j';
        for (bytes, 0..) |c, i| {
            if (i < 66 and c >= 'a' and c <= 'f') {
                mutated[i] = c - 'a' + 'A';
                try testing.expect(parseFileName(&mutated) == null);
                mutated[i] = c;
                break;
            }
        }
    }

    var dir_hash_buf: [inbox_hash_bytes]u8 = undefined;
    const dir_hash = inboxDirHash(bytes, &dir_hash_buf);
    try testing.expectEqual(@as(usize, inbox_hash_bytes), dir_hash.len);
    try testing.expect(sys.validHexLower(dir_hash));

    var sender_hex: [16]u8 = undefined;
    senderHash16(bytes, &sender_hex);
    try testing.expect(sys.validHexLower(&sender_hex));

    var raw_file_buf: [file_name_bytes]u8 = undefined;
    try testing.expectEqual(validMsgId(bytes), formatFileName(&raw_file_buf, 0, bytes, &sender_hex) != null);
    var raw_ack_buf: [ack_file_name_bytes]u8 = undefined;
    try testing.expectEqual(validMsgId(bytes), formatAckName(&raw_ack_buf, &sender_hex, bytes) != null);

    const derived_msg_id = dir_hash[0..msg_id_bytes];
    try testing.expect(validMsgId(derived_msg_id));

    const extra_sent_ms = smith.value(i64);
    var zero_buf: [file_name_bytes]u8 = undefined;
    const zero_name = formatFileName(&zero_buf, 0, derived_msg_id, &sender_hex) orelse return error.TestUnexpectedResult;
    for ([_]i64{ std.math.minInt(i64), -1, 0, 1, std.math.maxInt(i64), extra_sent_ms }) |sent_ms| {
        var name_buf: [file_name_bytes]u8 = undefined;
        if (sent_ms < 0) {
            try testing.expect(formatFileName(&name_buf, sent_ms, derived_msg_id, &sender_hex) == null);
            continue;
        }
        const name = formatFileName(&name_buf, sent_ms, derived_msg_id, &sender_hex) orelse return error.TestUnexpectedResult;
        try testing.expectEqual(@as(usize, file_name_bytes), name.len);
        const reparsed = parseFileName(name) orelse return error.TestUnexpectedResult;
        try testing.expectEqual(sent_ms, reparsed.sent_ms);
        try fuzz_seed.expectEqualEscaped(derived_msg_id, &reparsed.msg_id);
        try fuzz_seed.expectEqualEscaped(&sender_hex, &reparsed.sender_hex);
        if (sent_ms == 0) {
            try fuzz_seed.expectEqualEscaped(zero_name, name);
        } else {
            try testing.expectEqual(std.math.Order.lt, std.mem.order(u8, zero_name, name));
        }
    }

    var ack_buf: [ack_file_name_bytes]u8 = undefined;
    const ack_name = formatAckName(&ack_buf, &sender_hex, derived_msg_id) orelse return error.TestUnexpectedResult;
    try testing.expectEqual(@as(usize, ack_file_name_bytes), ack_name.len);
    try testing.expectEqualStrings(&sender_hex, ack_name[0..16]);
    try testing.expectEqual(@as(u8, '-'), ack_name[16]);
    try fuzz_seed.expectEqualEscaped(derived_msg_id, ack_name[17..49]);
    try testing.expectEqualStrings(".json", ack_name[49..]);

    if (validMsgId(bytes)) {
        try testing.expectEqual(@as(usize, msg_id_bytes), len);
        try testing.expect(sys.validHexLower(bytes));
        try testing.expect(validReason(bytes));
        try testing.expect(validSessionId(bytes));
        try testing.expect(validUtf8Text(bytes, msg_id_bytes, false));
    } else if (len == msg_id_bytes) {
        try testing.expect(!sys.validHexLower(bytes));
    }

    if (validSessionId(bytes)) {
        try testing.expect(len >= 1 and len <= contact.max_id_bytes);
        try testing.expect(bytes[0] != '.');
        try testing.expect(!std.mem.eql(u8, bytes, "cli"));
        try testing.expect(validUtf8Text(bytes, contact.max_id_bytes, false));
        for (bytes) |c| {
            try testing.expect(std.ascii.isAlphanumeric(c) or c == '.' or c == '_' or c == '-');
        }
    }

    if (validReason(bytes)) {
        try testing.expect(len >= 1 and len <= max_reason_bytes);
        try testing.expect(validUtf8Text(bytes, max_reason_bytes, false));
        try testing.expect(validSessionId(bytes) or std.mem.eql(u8, bytes, "cli"));
        for (bytes) |c| {
            try testing.expect((c >= 'a' and c <= 'z') or (c >= '0' and c <= '9') or c == '_');
        }
    }

    try testing.expect(!validUtf8Text(bytes, 0, false));
    try testing.expect(!validUtf8Text(bytes, 0, true));
    if (len > 0) {
        try testing.expect(!validUtf8Text(bytes, len - 1, true));
    }
    const is_utf8 = std.unicode.utf8ValidateSlice(bytes);
    const strict_ok = validUtf8Text(bytes, spool_filename_fuzz_buffer_bytes, false);
    const ws_ok = validUtf8Text(bytes, spool_filename_fuzz_buffer_bytes, true);
    if (strict_ok) try testing.expect(ws_ok);
    if (!is_utf8 or len == 0) {
        try testing.expect(!ws_ok);
    } else {
        var has_strict_ctrl = false;
        var has_ws_ctrl = false;
        var it = std.unicode.Utf8View.initUnchecked(bytes).iterator();
        while (it.nextCodepoint()) |cp| {
            const is_ctrl = cp < 0x20 or (cp >= 0x7f and cp <= 0x9f);
            const is_allowed_ws = cp == '\t' or cp == '\n' or cp == '\r';
            try testing.expectEqual(is_ctrl, isDisallowedControl(cp, false));
            try testing.expectEqual(is_ctrl and !is_allowed_ws, isDisallowedControl(cp, true));
            if (is_ctrl) has_strict_ctrl = true;
            if (is_ctrl and !is_allowed_ws) has_ws_ctrl = true;
        }
        try testing.expectEqual(!has_strict_ctrl, strict_ok);
        try testing.expectEqual(!has_ws_ctrl, ws_ok);
    }
    for ([_]usize{ max_reason_bytes, max_name_bytes, contact.max_host_bytes }) |cap| {
        try testing.expectEqual(strict_ok and len <= cap, validUtf8Text(bytes, cap, false));
        try testing.expectEqual(ws_ok and len <= cap, validUtf8Text(bytes, cap, true));
    }
}

fn fuzzWatches(_: void, smith: *std.testing.Smith) anyerror!void {
    var buffer: [watches_fuzz_buffer_bytes]u8 = undefined;
    const len: usize = @intCast(smith.slice(&buffer));
    const bytes = buffer[0..len];
    const session_id = "self-session";
    const now_ms: i64 = 1_000_000;

    var out: [core.max_idle_watches]core.IdleWatch = undefined;
    const count = parseWatchesJson(bytes, session_id, &out, now_ms);
    try testing.expect(count <= core.max_idle_watches);
    if (len == 0 or len > max_watches_bytes or !std.unicode.utf8ValidateSlice(bytes)) {
        try testing.expectEqual(@as(usize, 0), count);
        return;
    }

    var wire_buf: [core.max_idle_watches]WireWatch = undefined;
    for (out[0..count], 0..) |*watch, i| {
        try testing.expect(watch.watcher_len >= 1 and watch.watcher_len <= contact.max_id_bytes);
        const id = watch.watcherId();
        try testing.expect(validSessionId(id));
        try testing.expect(!std.mem.eql(u8, id, session_id));
        try testing.expect(watch.armed_ms >= 0);
        try testing.expect(watch.expires_ms > now_ms);
        try testing.expect(watch.expires_ms <= watch.armed_ms +| core.idle_watch_ttl_ms);
        try testing.expect(watch.expires_ms <= now_ms +| core.idle_watch_ttl_ms);
        for (out[0..i]) |*prev| {
            try testing.expect(!std.mem.eql(u8, prev.watcherId(), id));
        }
        wire_buf[i] = .{
            .watcher_id = id,
            .armed_ms = watch.armed_ms,
            .expires_ms = watch.expires_ms,
        };
    }

    var encoded_buf: [max_watches_bytes]u8 = undefined;
    var w: Io.Writer = .fixed(&encoded_buf);
    try std.json.Stringify.value(wire_buf[0..count], .{}, &w);
    var reparsed: [core.max_idle_watches]core.IdleWatch = undefined;
    const reparsed_count = parseWatchesJson(w.buffered(), session_id, &reparsed, now_ms);
    try testing.expectEqual(count, reparsed_count);
    for (out[0..count], reparsed[0..reparsed_count]) |*want, *got| {
        try testing.expectEqualStrings(want.watcherId(), got.watcherId());
        try testing.expectEqual(want.armed_ms, got.armed_ms);
        try testing.expectEqual(want.expires_ms, got.expires_ms);
    }
}

test "an Intercom spool message decodes or is refused on fuzzed bytes" {
    comptime @setEvalBranchQuota(2_000_000);
    try std.testing.fuzz({}, fuzzSpool, .{
        .corpus = &(@import("fuzz_seed").slices(.{
            // Canonical valid forms (cli, intercom with optionals, full-access with unknown field).
            "{\"version\":1,\"msg_id\":\"" ++ fuzz_msg_id ++ "\",\"source\":\"cli\",\"from_id\":\"cli\",\"from_name\":\"cli\",\"from_mode\":\"ask\",\"to_id\":\"target-1\",\"sent_ms\":1,\"hop\":0,\"host\":\"studio\",\"body\":\"hi\\n\"}",
            "{\"version\":1,\"msg_id\":\"" ++ fuzz_msg_id ++ "\",\"source\":\"intercom\",\"from_id\":\"sender-1\",\"from_name\":\"round-yak\",\"from_mode\":\"auto\",\"to_id\":\"target-1\",\"sent_ms\":42,\"hop\":3,\"reply_to\":\"req-abc\",\"host\":\"studio\",\"body\":\"ok\",\"notify_when_idle\":true}",
            "{\"version\":1,\"msg_id\":\"" ++ fuzz_msg_id ++ "\",\"source\":\"intercom\",\"from_id\":\"sender-1\",\"from_name\":\"round-yak\",\"from_mode\":\"full-access\",\"to_id\":\"target-1\",\"sent_ms\":0,\"hop\":16,\"host\":\"studio\",\"body\":\"x\",\"notify_when_idle\":false,\"extra\":1}",
            // Malformed, non-UTF-8, BOM, trailing bytes, and version boundaries.
            "",
            "{}",
            "{",
            "null",
            "[]",
            "\xff\xfe{",
            "\xef\xbb\xbf{\"version\":1}",
            "{\"version\":1}x",
            "{\"version\":0}",
            "{\"version\":-1}",
            "{\"version\":2}",
            "{\"version\":null}",
            "{\"version\":true}",
            "{\"version\":9223372036854775808}",
            "{\"version\":\"2\"}",
            "{\"version\":1,\"version\":2}",
            "{\"version\":1,\"v\\u0065rsion\":1}",
            "{\"version\":2,\"version\":2}",
            "{\"version\":2,\"body\":\"a\",\"body\":\"b\"}",
            // Duplicate keys (known, escaped, optional, unknown top-level, nested).
            fuzz_msg_base ++ ",\"body\":\"second\"}",
            fuzz_msg_base ++ ",\"\\u0062ody\":\"second\"}",
            fuzz_msg_base ++ ",\"reply_to\":\"r1\",\"reply_to\":null}",
            fuzz_msg_base ++ ",\"extra\":1,\"extra\":2}",
            fuzz_msg_base ++ ",\"extra\":{\"a\":1,\"a\":2}}",
            // Deeply nested unknown values.
            fuzz_msg_base ++ ",\"extra\":" ++ fuzzRepeat("[", 130) ++ fuzzRepeat("]", 130) ++ "}",
            fuzz_msg_base ++ ",\"extra\":" ++ fuzzRepeat("{\"a\":", 64) ++ "1" ++ fuzzRepeat("}", 64) ++ "}",
            // Optional field and reply_to boundaries.
            fuzz_msg_base ++ ",\"reply_to\":null,\"notify_when_idle\":null}",
            fuzz_msg_base ++ ",\"reply_to\":\"\"}",
            fuzz_msg_base ++ ",\"reply_to\":\"" ++ fuzzRepeat("r", max_reply_to_bytes) ++ "\"}",
            fuzz_msg_base ++ ",\"reply_to\":\"" ++ fuzzRepeat("r", max_reply_to_bytes + 1) ++ "\"}",
            fuzz_msg_base ++ ",\"reply_to\":\"line\\nbreak\"}",
            fuzz_msg_base ++ ",\"reply_to\":\"r\\u202ex\"}",
            fuzz_msg_base ++ ",\"notify_when_idle\":\"true\"}",
            fuzz_msg_base ++ "} trailing",
            // CLI invariant, self-send, and session id boundaries.
            "{\"version\":1,\"msg_id\":\"" ++ fuzz_msg_id ++ "\",\"source\":\"cli\",\"from_id\":\"sender-1\",\"from_name\":\"cli\",\"from_mode\":\"ask\",\"to_id\":\"target-1\",\"sent_ms\":1,\"hop\":0,\"host\":\"studio\",\"body\":\"ok\"}",
            "{\"version\":1,\"msg_id\":\"" ++ fuzz_msg_id ++ "\",\"source\":\"intercom\",\"from_id\":\"cli\",\"from_name\":\"cli\",\"from_mode\":\"ask\",\"to_id\":\"target-1\",\"sent_ms\":1,\"hop\":0,\"host\":\"studio\",\"body\":\"ok\"}",
            "{\"version\":1,\"msg_id\":\"" ++ fuzz_msg_id ++ "\",\"source\":\"intercom\",\"from_id\":\"CLI\",\"from_name\":\"round-yak\",\"from_mode\":\"ask\",\"to_id\":\"target-1\",\"sent_ms\":1,\"hop\":0,\"host\":\"studio\",\"body\":\"ok\"}",
            "{\"version\":1,\"msg_id\":\"" ++ fuzz_msg_id ++ "\",\"source\":\"intercom\",\"from_id\":\"sender-1\",\"from_name\":\"round-yak\",\"from_mode\":\"ask\",\"to_id\":\"cli\",\"sent_ms\":1,\"hop\":0,\"host\":\"studio\",\"body\":\"ok\"}",
            "{\"version\":1,\"msg_id\":\"" ++ fuzz_msg_id ++ "\",\"source\":\"intercom\",\"from_id\":\"sender-1\",\"from_name\":\"round-yak\",\"from_mode\":\"ask\",\"to_id\":\"sender-1\",\"sent_ms\":1,\"hop\":0,\"host\":\"studio\",\"body\":\"ok\"}",
            "{\"version\":1,\"msg_id\":\"" ++ fuzz_msg_id ++ "\",\"source\":\"intercom\",\"from_id\":\".hidden\",\"from_name\":\"round-yak\",\"from_mode\":\"ask\",\"to_id\":\"target-1\",\"sent_ms\":1,\"hop\":0,\"host\":\"studio\",\"body\":\"ok\"}",
            "{\"version\":1,\"msg_id\":\"" ++ fuzz_msg_id ++ "\",\"source\":\"intercom\",\"from_id\":\"" ++ fuzzRepeat("s", contact.max_id_bytes) ++ "\",\"from_name\":\"round-yak\",\"from_mode\":\"ask\",\"to_id\":\"target-1\",\"sent_ms\":1,\"hop\":0,\"host\":\"studio\",\"body\":\"ok\"}",
            "{\"version\":1,\"msg_id\":\"" ++ fuzz_msg_id ++ "\",\"source\":\"intercom\",\"from_id\":\"" ++ fuzzRepeat("s", contact.max_id_bytes + 1) ++ "\",\"from_name\":\"round-yak\",\"from_mode\":\"ask\",\"to_id\":\"target-1\",\"sent_ms\":1,\"hop\":0,\"host\":\"studio\",\"body\":\"ok\"}",
            // msg_id, source, and from_mode edge cases.
            "{\"version\":1,\"msg_id\":\"" ++ fuzz_msg_id[0 .. msg_id_bytes - 1] ++ "\",\"source\":\"cli\",\"from_id\":\"cli\",\"from_name\":\"cli\",\"from_mode\":\"ask\",\"to_id\":\"target-1\",\"sent_ms\":1,\"hop\":0,\"host\":\"studio\",\"body\":\"ok\"}",
            "{\"version\":1,\"msg_id\":\"" ++ fuzz_msg_id ++ "0\",\"source\":\"cli\",\"from_id\":\"cli\",\"from_name\":\"cli\",\"from_mode\":\"ask\",\"to_id\":\"target-1\",\"sent_ms\":1,\"hop\":0,\"host\":\"studio\",\"body\":\"ok\"}",
            "{\"version\":1,\"msg_id\":\"0123456789ABCDEF0123456789abcdef\",\"source\":\"cli\",\"from_id\":\"cli\",\"from_name\":\"cli\",\"from_mode\":\"ask\",\"to_id\":\"target-1\",\"sent_ms\":1,\"hop\":0,\"host\":\"studio\",\"body\":\"ok\"}",
            "{\"version\":1,\"msg_id\":\"" ++ fuzz_msg_id ++ "\",\"source\":\"CLI\",\"from_id\":\"cli\",\"from_name\":\"cli\",\"from_mode\":\"ask\",\"to_id\":\"target-1\",\"sent_ms\":1,\"hop\":0,\"host\":\"studio\",\"body\":\"ok\"}",
            "{\"version\":1,\"msg_id\":\"" ++ fuzz_msg_id ++ "\",\"source\":\"cli\",\"from_id\":\"cli\",\"from_name\":\"cli\",\"from_mode\":\"full_access\",\"to_id\":\"target-1\",\"sent_ms\":1,\"hop\":0,\"host\":\"studio\",\"body\":\"ok\"}",
            // hop and sent_ms boundaries.
            "{\"version\":1,\"msg_id\":\"" ++ fuzz_msg_id ++ "\",\"source\":\"cli\",\"from_id\":\"cli\",\"from_name\":\"cli\",\"from_mode\":\"ask\",\"to_id\":\"target-1\",\"sent_ms\":1,\"hop\":17,\"host\":\"studio\",\"body\":\"ok\"}",
            "{\"version\":1,\"msg_id\":\"" ++ fuzz_msg_id ++ "\",\"source\":\"cli\",\"from_id\":\"cli\",\"from_name\":\"cli\",\"from_mode\":\"ask\",\"to_id\":\"target-1\",\"sent_ms\":1,\"hop\":256,\"host\":\"studio\",\"body\":\"ok\"}",
            "{\"version\":1,\"msg_id\":\"" ++ fuzz_msg_id ++ "\",\"source\":\"cli\",\"from_id\":\"cli\",\"from_name\":\"cli\",\"from_mode\":\"ask\",\"to_id\":\"target-1\",\"sent_ms\":-1,\"hop\":0,\"host\":\"studio\",\"body\":\"ok\"}",
            "{\"version\":1,\"msg_id\":\"" ++ fuzz_msg_id ++ "\",\"source\":\"cli\",\"from_id\":\"cli\",\"from_name\":\"cli\",\"from_mode\":\"ask\",\"to_id\":\"target-1\",\"sent_ms\":-9223372036854775808,\"hop\":0,\"host\":\"studio\",\"body\":\"ok\"}",
            "{\"version\":1,\"msg_id\":\"" ++ fuzz_msg_id ++ "\",\"source\":\"cli\",\"from_id\":\"cli\",\"from_name\":\"cli\",\"from_mode\":\"ask\",\"to_id\":\"target-1\",\"sent_ms\":9223372036854775807,\"hop\":0,\"host\":\"studio\",\"body\":\"ok\"}",
            "{\"version\":1,\"msg_id\":\"" ++ fuzz_msg_id ++ "\",\"source\":\"cli\",\"from_id\":\"cli\",\"from_name\":\"cli\",\"from_mode\":\"ask\",\"to_id\":\"target-1\",\"sent_ms\":9223372036854775808,\"hop\":0,\"host\":\"studio\",\"body\":\"ok\"}",
            "{\"version\":1,\"msg_id\":\"" ++ fuzz_msg_id ++ "\",\"source\":\"cli\",\"from_id\":\"cli\",\"from_name\":\"cli\",\"from_mode\":\"ask\",\"to_id\":\"target-1\",\"sent_ms\":-0,\"hop\":0,\"host\":\"studio\",\"body\":\"ok\"}",
            "{\"version\":1,\"msg_id\":\"" ++ fuzz_msg_id ++ "\",\"source\":\"cli\",\"from_id\":\"cli\",\"from_name\":\"cli\",\"from_mode\":\"ask\",\"to_id\":\"target-1\",\"sent_ms\":1.5,\"hop\":0,\"host\":\"studio\",\"body\":\"ok\"}",
            // from_name and host lengths, C0/C1, and bidi/line separators.
            "{\"version\":1,\"msg_id\":\"" ++ fuzz_msg_id ++ "\",\"source\":\"cli\",\"from_id\":\"cli\",\"from_name\":\"" ++ fuzzRepeat("n", max_name_bytes) ++ "\",\"from_mode\":\"ask\",\"to_id\":\"target-1\",\"sent_ms\":1,\"hop\":0,\"host\":\"studio\",\"body\":\"ok\"}",
            "{\"version\":1,\"msg_id\":\"" ++ fuzz_msg_id ++ "\",\"source\":\"cli\",\"from_id\":\"cli\",\"from_name\":\"" ++ fuzzRepeat("n", max_name_bytes + 1) ++ "\",\"from_mode\":\"ask\",\"to_id\":\"target-1\",\"sent_ms\":1,\"hop\":0,\"host\":\"studio\",\"body\":\"ok\"}",
            "{\"version\":1,\"msg_id\":\"" ++ fuzz_msg_id ++ "\",\"source\":\"cli\",\"from_id\":\"cli\",\"from_name\":\"a\\tb\",\"from_mode\":\"ask\",\"to_id\":\"target-1\",\"sent_ms\":1,\"hop\":0,\"host\":\"studio\",\"body\":\"ok\"}",
            "{\"version\":1,\"msg_id\":\"" ++ fuzz_msg_id ++ "\",\"source\":\"cli\",\"from_id\":\"cli\",\"from_name\":\"a\\u009bb\",\"from_mode\":\"ask\",\"to_id\":\"target-1\",\"sent_ms\":1,\"hop\":0,\"host\":\"studio\",\"body\":\"ok\"}",
            "{\"version\":1,\"msg_id\":\"" ++ fuzz_msg_id ++ "\",\"source\":\"cli\",\"from_id\":\"cli\",\"from_name\":\"a\\u202eb\",\"from_mode\":\"ask\",\"to_id\":\"target-1\",\"sent_ms\":1,\"hop\":0,\"host\":\"studio\",\"body\":\"ok\"}",
            "{\"version\":1,\"msg_id\":\"" ++ fuzz_msg_id ++ "\",\"source\":\"cli\",\"from_id\":\"cli\",\"from_name\":\"cli\",\"from_mode\":\"ask\",\"to_id\":\"target-1\",\"sent_ms\":1,\"hop\":0,\"host\":\"" ++ fuzzRepeat("h", contact.max_host_bytes) ++ "\",\"body\":\"ok\"}",
            "{\"version\":1,\"msg_id\":\"" ++ fuzz_msg_id ++ "\",\"source\":\"cli\",\"from_id\":\"cli\",\"from_name\":\"cli\",\"from_mode\":\"ask\",\"to_id\":\"target-1\",\"sent_ms\":1,\"hop\":0,\"host\":\"" ++ fuzzRepeat("h", contact.max_host_bytes + 1) ++ "\",\"body\":\"ok\"}",
            "{\"version\":1,\"msg_id\":\"" ++ fuzz_msg_id ++ "\",\"source\":\"cli\",\"from_id\":\"cli\",\"from_name\":\"cli\",\"from_mode\":\"ask\",\"to_id\":\"target-1\",\"sent_ms\":1,\"hop\":0,\"host\":\"h\\u2028x\",\"body\":\"ok\"}",
            // body controls (C0, DEL, C1), allowed whitespace, escapes, bidi, and surrogates.
            "{\"version\":1,\"msg_id\":\"" ++ fuzz_msg_id ++ "\",\"source\":\"cli\",\"from_id\":\"cli\",\"from_name\":\"cli\",\"from_mode\":\"ask\",\"to_id\":\"target-1\",\"sent_ms\":1,\"hop\":0,\"host\":\"studio\",\"body\":\"\"}",
            "{\"version\":1,\"msg_id\":\"" ++ fuzz_msg_id ++ "\",\"source\":\"cli\",\"from_id\":\"cli\",\"from_name\":\"cli\",\"from_mode\":\"ask\",\"to_id\":\"target-1\",\"sent_ms\":1,\"hop\":0,\"host\":\"studio\",\"body\":\"a\\tb\\nc\\rd\\\"\\\\/\"}",
            "{\"version\":1,\"msg_id\":\"" ++ fuzz_msg_id ++ "\",\"source\":\"cli\",\"from_id\":\"cli\",\"from_name\":\"cli\",\"from_mode\":\"ask\",\"to_id\":\"target-1\",\"sent_ms\":1,\"hop\":0,\"host\":\"studio\",\"body\":\"a\\u0000b\"}",
            "{\"version\":1,\"msg_id\":\"" ++ fuzz_msg_id ++ "\",\"source\":\"cli\",\"from_id\":\"cli\",\"from_name\":\"cli\",\"from_mode\":\"ask\",\"to_id\":\"target-1\",\"sent_ms\":1,\"hop\":0,\"host\":\"studio\",\"body\":\"a\\u000bb\"}",
            "{\"version\":1,\"msg_id\":\"" ++ fuzz_msg_id ++ "\",\"source\":\"cli\",\"from_id\":\"cli\",\"from_name\":\"cli\",\"from_mode\":\"ask\",\"to_id\":\"target-1\",\"sent_ms\":1,\"hop\":0,\"host\":\"studio\",\"body\":\"a\\u000cb\"}",
            "{\"version\":1,\"msg_id\":\"" ++ fuzz_msg_id ++ "\",\"source\":\"cli\",\"from_id\":\"cli\",\"from_name\":\"cli\",\"from_mode\":\"ask\",\"to_id\":\"target-1\",\"sent_ms\":1,\"hop\":0,\"host\":\"studio\",\"body\":\"a\\u001b[31m\"}",
            "{\"version\":1,\"msg_id\":\"" ++ fuzz_msg_id ++ "\",\"source\":\"cli\",\"from_id\":\"cli\",\"from_name\":\"cli\",\"from_mode\":\"ask\",\"to_id\":\"target-1\",\"sent_ms\":1,\"hop\":0,\"host\":\"studio\",\"body\":\"a\\u007fb\"}",
            "{\"version\":1,\"msg_id\":\"" ++ fuzz_msg_id ++ "\",\"source\":\"cli\",\"from_id\":\"cli\",\"from_name\":\"cli\",\"from_mode\":\"ask\",\"to_id\":\"target-1\",\"sent_ms\":1,\"hop\":0,\"host\":\"studio\",\"body\":\"a\\u0080b\"}",
            "{\"version\":1,\"msg_id\":\"" ++ fuzz_msg_id ++ "\",\"source\":\"cli\",\"from_id\":\"cli\",\"from_name\":\"cli\",\"from_mode\":\"ask\",\"to_id\":\"target-1\",\"sent_ms\":1,\"hop\":0,\"host\":\"studio\",\"body\":\"a\\u0085b\"}",
            "{\"version\":1,\"msg_id\":\"" ++ fuzz_msg_id ++ "\",\"source\":\"cli\",\"from_id\":\"cli\",\"from_name\":\"cli\",\"from_mode\":\"ask\",\"to_id\":\"target-1\",\"sent_ms\":1,\"hop\":0,\"host\":\"studio\",\"body\":\"a\\u009bb\"}",
            "{\"version\":1,\"msg_id\":\"" ++ fuzz_msg_id ++ "\",\"source\":\"cli\",\"from_id\":\"cli\",\"from_name\":\"cli\",\"from_mode\":\"ask\",\"to_id\":\"target-1\",\"sent_ms\":1,\"hop\":0,\"host\":\"studio\",\"body\":\"a\\u009fb\"}",
            "{\"version\":1,\"msg_id\":\"" ++ fuzz_msg_id ++ "\",\"source\":\"cli\",\"from_id\":\"cli\",\"from_name\":\"cli\",\"from_mode\":\"ask\",\"to_id\":\"target-1\",\"sent_ms\":1,\"hop\":0,\"host\":\"studio\",\"body\":\"a\\u00a0b\"}",
            "{\"version\":1,\"msg_id\":\"" ++ fuzz_msg_id ++ "\",\"source\":\"cli\",\"from_id\":\"cli\",\"from_name\":\"cli\",\"from_mode\":\"ask\",\"to_id\":\"target-1\",\"sent_ms\":1,\"hop\":0,\"host\":\"studio\",\"body\":\"a\\u202eb\"}",
            "{\"version\":1,\"msg_id\":\"" ++ fuzz_msg_id ++ "\",\"source\":\"cli\",\"from_id\":\"cli\",\"from_name\":\"cli\",\"from_mode\":\"ask\",\"to_id\":\"target-1\",\"sent_ms\":1,\"hop\":0,\"host\":\"studio\",\"body\":\"a\\ud83d\\ude00b\"}",
            "{\"version\":1,\"msg_id\":\"" ++ fuzz_msg_id ++ "\",\"source\":\"cli\",\"from_id\":\"cli\",\"from_name\":\"cli\",\"from_mode\":\"ask\",\"to_id\":\"target-1\",\"sent_ms\":1,\"hop\":0,\"host\":\"studio\",\"body\":\"a\\ud800b\"}",
            "{\"version\":1,\"msg_id\":\"" ++ fuzz_msg_id ++ "\",\"source\":\"cli\",\"from_id\":\"cli\",\"from_name\":\"cli\",\"from_mode\":\"ask\",\"to_id\":\"target-1\",\"sent_ms\":1,\"hop\":0,\"host\":\"studio\",\"body\":\"a\\udc00b\"}",
            // std.json type-coercion, expansion, and escaped-key cases.
            "{\"version\":\"1\",\"msg_id\":\"" ++ fuzz_msg_id ++ "\",\"source\":\"cli\",\"from_id\":\"cli\",\"from_name\":\"cli\",\"from_mode\":\"ask\",\"to_id\":\"target-1\",\"sent_ms\":\"1_000\",\"hop\":\"1_6\",\"host\":\"studio\",\"body\":\"ok\"}",
            "{\"version\":1.0,\"msg_id\":\"" ++ fuzz_msg_id ++ "\",\"source\":\"cli\",\"from_id\":\"cli\",\"from_name\":\"cli\",\"from_mode\":\"ask\",\"to_id\":\"target-1\",\"sent_ms\":9e18,\"hop\":16.0,\"host\":\"studio\",\"body\":[9]}",
            "{\"version\":1,\"msg_id\":\"" ++ fuzz_msg_id ++ "\",\"source\":[99,108,105],\"from_id\":[99,108,105],\"from_name\":\"cli\",\"from_mode\":\"ask\",\"to_id\":\"target-1\",\"sent_ms\":1,\"hop\":0,\"host\":\"studio\",\"\\u0062ody\":[104,105]}",
        }) ++ @import("fuzz_corpus").intercom_spool.*),
    });
}

test "an Intercom ack record decodes or is refused on fuzzed bytes" {
    try std.testing.fuzz({}, fuzzAck, .{
        .corpus = &(@import("fuzz_seed").slices(.{
            // Canonical valid forms across all four statuses and maximum 177-byte record.
            "{\"version\":1,\"msg_id\":\"" ++ fuzz_msg_id ++ "\",\"status\":\"delivered\",\"seq\":7,\"at_ms\":1}",
            "{\"version\":1,\"msg_id\":\"" ++ fuzz_msg_id ++ "\",\"status\":\"rejected\",\"reason\":\"queue_full\",\"at_ms\":2}",
            "{\"version\":1,\"msg_id\":\"" ++ fuzz_msg_id ++ "\",\"status\":\"denied\",\"at_ms\":3}",
            "{\"version\":1,\"msg_id\":\"" ++ fuzz_msg_id ++ "\",\"status\":\"expired\",\"reason\":\"ttl_expired\",\"at_ms\":4}",
            "{\"version\":1,\"msg_id\":\"" ++ fuzz_msg_id ++ "\",\"status\":\"delivered\",\"reason\":\"" ++ fuzzRepeat("a", max_reason_bytes) ++ "\",\"seq\":18446744073709551615,\"at_ms\":9223372036854775807,\"body_hash\":\"" ++ fuzzRepeat("a", 64) ++ "\"}",
            "{\"version\":1,\"msg_id\":\"" ++ fuzz_msg_id ++ "\",\"status\":\"delivered\",\"at_ms\":1,\"body_hash\":\"short\"}",
            "{\"version\":1,\"msg_id\":\"" ++ fuzz_msg_id ++ "\",\"status\":\"delivered\",\"at_ms\":1,\"body_hash\":\"" ++ fuzzRepeat("A", 64) ++ "\"}",
            // Exact max_ack_bytes (1024) and one-past (1025) boundaries.
            fuzz_ack_valid ++ fuzzRepeat(" ", max_ack_bytes - fuzz_ack_valid.len),
            fuzz_ack_valid ++ fuzzRepeat(" ", ack_fuzz_buffer_bytes - fuzz_ack_valid.len),
            // Malformed, non-UTF-8, BOM, trailing bytes, and version boundaries.
            "",
            "{}",
            "{",
            "null",
            "[]",
            "\xff\xfe{",
            "\xef\xbb\xbf{\"version\":1}",
            "{\"version\":1}x",
            "{\"version\":0}",
            "{\"version\":-1}",
            "{\"version\":2}",
            "{\"version\":null}",
            "{\"version\":true}",
            "{\"version\":9223372036854775808}",
            "{\"version\":\"2\"}",
            "{\"version\":1,\"version\":2}",
            "{\"version\":1,\"v\\u0065rsion\":1}",
            // Duplicate keys and deep nesting.
            "{\"version\":1,\"msg_id\":\"" ++ fuzz_msg_id ++ "\",\"status\":\"denied\",\"status\":\"delivered\",\"at_ms\":1}",
            "{\"version\":1,\"msg_id\":\"" ++ fuzz_msg_id ++ "\",\"status\":\"denied\",\"\\u0073tatus\":\"delivered\",\"at_ms\":1}",
            "{\"version\":1,\"msg_id\":\"" ++ fuzz_msg_id ++ "\",\"status\":\"denied\",\"reason\":\"ok\",\"reason\":null,\"at_ms\":1}",
            "{\"version\":1,\"msg_id\":\"" ++ fuzz_msg_id ++ "\",\"status\":\"denied\",\"at_ms\":1,\"extra\":1,\"extra\":2}",
            "{\"version\":1,\"msg_id\":\"" ++ fuzz_msg_id ++ "\",\"status\":\"denied\",\"at_ms\":1,\"extra\":{\"a\":1,\"a\":2}}",
            "{\"version\":1,\"msg_id\":\"" ++ fuzz_msg_id ++ "\",\"status\":\"denied\",\"at_ms\":1,\"extra\":" ++ fuzzRepeat("[", 130) ++ fuzzRepeat("]", 130) ++ "}",
            // reason, seq, at_ms, msg_id, and status boundaries.
            "{\"version\":1,\"msg_id\":\"" ++ fuzz_msg_id ++ "\",\"status\":\"denied\",\"reason\":null,\"seq\":null,\"at_ms\":0}",
            "{\"version\":1,\"msg_id\":\"" ++ fuzz_msg_id ++ "\",\"status\":\"denied\",\"reason\":\"\",\"at_ms\":1}",
            "{\"version\":1,\"msg_id\":\"" ++ fuzz_msg_id ++ "\",\"status\":\"denied\",\"reason\":\"" ++ fuzzRepeat("a", max_reason_bytes + 1) ++ "\",\"at_ms\":1}",
            "{\"version\":1,\"msg_id\":\"" ++ fuzz_msg_id ++ "\",\"status\":\"denied\",\"reason\":\"Queue_Full\",\"at_ms\":1}",
            "{\"version\":1,\"msg_id\":\"" ++ fuzz_msg_id ++ "\",\"status\":\"denied\",\"reason\":\"queue-full\",\"at_ms\":1}",
            "{\"version\":1,\"msg_id\":\"" ++ fuzz_msg_id ++ "\",\"status\":\"denied\",\"reason\":\"a\\u0000b\",\"at_ms\":1}",
            "{\"version\":1,\"msg_id\":\"" ++ fuzz_msg_id ++ "\",\"status\":\"denied\",\"reason\":\"a\\u009bb\",\"at_ms\":1}",
            "{\"version\":1,\"msg_id\":\"" ++ fuzz_msg_id ++ "\",\"status\":\"denied\",\"reason\":\"a\\u202eb\",\"at_ms\":1}",
            "{\"version\":1,\"msg_id\":\"" ++ fuzz_msg_id ++ "\",\"status\":\"denied\",\"reason\":\"a\\ud800b\",\"at_ms\":1}",
            "{\"version\":1,\"msg_id\":\"" ++ fuzz_msg_id ++ "\",\"status\":\"delivered\",\"seq\":0,\"at_ms\":0}",
            "{\"version\":1,\"msg_id\":\"" ++ fuzz_msg_id ++ "\",\"status\":\"delivered\",\"seq\":18446744073709551616,\"at_ms\":1}",
            "{\"version\":1,\"msg_id\":\"" ++ fuzz_msg_id ++ "\",\"status\":\"delivered\",\"seq\":-1,\"at_ms\":1}",
            "{\"version\":1,\"msg_id\":\"" ++ fuzz_msg_id ++ "\",\"status\":\"delivered\",\"seq\":-0,\"at_ms\":1}",
            "{\"version\":1,\"msg_id\":\"" ++ fuzz_msg_id ++ "\",\"status\":\"delivered\",\"at_ms\":-1}",
            "{\"version\":1,\"msg_id\":\"" ++ fuzz_msg_id ++ "\",\"status\":\"delivered\",\"at_ms\":-9223372036854775808}",
            "{\"version\":1,\"msg_id\":\"" ++ fuzz_msg_id ++ "\",\"status\":\"delivered\",\"at_ms\":9223372036854775808}",
            "{\"version\":1,\"msg_id\":\"" ++ fuzz_msg_id ++ "\",\"status\":\"delivered\",\"at_ms\":1.5}",
            "{\"version\":1,\"msg_id\":\"" ++ fuzz_msg_id[0 .. msg_id_bytes - 1] ++ "\",\"status\":\"denied\",\"at_ms\":1}",
            "{\"version\":1,\"msg_id\":\"" ++ fuzz_msg_id ++ "0\",\"status\":\"denied\",\"at_ms\":1}",
            "{\"version\":1,\"msg_id\":\"0123456789ABCDEF0123456789abcdef\",\"status\":\"denied\",\"at_ms\":1}",
            "{\"version\":1,\"msg_id\":\"0123456789abcdef0123456789abcdeg\",\"status\":\"denied\",\"at_ms\":1}",
            "{\"version\":1,\"msg_id\":\"" ++ fuzz_msg_id ++ "\",\"status\":\"DELIVERED\",\"at_ms\":1}",
            "{\"version\":1,\"msg_id\":\"" ++ fuzz_msg_id ++ "\",\"status\":\"pending\",\"at_ms\":1}",
            "{\"version\":1,\"msg_id\":\"" ++ fuzz_msg_id ++ "\",\"status\":\"\",\"at_ms\":1}",
            "{\"version\":1,\"msg_id\":\"" ++ fuzz_msg_id ++ "\",\"status\":0,\"at_ms\":1}",
            // std.json type-coercion cases.
            "{\"version\":\"1\",\"msg_id\":\"" ++ fuzz_msg_id ++ "\",\"status\":\"denied\",\"seq\":\"1_0\",\"at_ms\":\"+1\"}",
            "{\"version\":1,\"msg_id\":\"" ++ fuzz_msg_id ++ "\",\"status\":[100,101,110,105,101,100],\"reason\":[111,107],\"seq\":1e19,\"at_ms\":9e18}",
        }) ++ @import("fuzz_corpus").intercom_ack.*),
    });
}

test "an Intercom spool filename and text validators keep their invariants on fuzzed bytes" {
    try std.testing.fuzz({}, fuzzSpoolFilename, .{
        .corpus = &(@import("fuzz_seed").slices(.{
            // Valid 71-byte filenames, including i64 max, and rejected u64 > maxInt(i64).
            "0000000000000000-" ++ fuzz_msg_id ++ "-fedcba9876543210.json",
            "7fffffffffffffff-00000000000000000000000000000000-ffffffffffffffff.json",
            "8000000000000000-abcdef0123456789abcdef0123456789-0000000000000000.json",
            "ffffffffffffffff-ffffffffffffffffffffffffffffffff-ffffffffffffffff.json",
            // Near-miss invalid filenames (length, trailing byte, uppercase, separators, non-hex).
            "0000000000000000-" ++ fuzz_msg_id ++ "-fedcba9876543210.jso",
            "0000000000000000-" ++ fuzz_msg_id ++ "-fedcba9876543210.jsonx",
            "0000000000000000-" ++ fuzz_msg_id ++ "-fedcba9876543210.json\x00",
            "7FFFFFFFFFFFFFFF-" ++ fuzz_msg_id ++ "-fedcba9876543210.json",
            "0000000000000000-0123456789ABCDEF0123456789abcdef-fedcba9876543210.json",
            "0000000000000000-" ++ fuzz_msg_id ++ "-FEDCBA9876543210.json",
            "0000000000000000-" ++ fuzz_msg_id ++ "-fedcba9876543210.JSON",
            "0000000000000000_" ++ fuzz_msg_id ++ "-fedcba9876543210.json",
            "0000000000000000-" ++ fuzz_msg_id ++ "_fedcba9876543210.json",
            "000000000000000-" ++ fuzz_msg_id ++ "0-fedcba9876543210.json",
            "000000000000000g-" ++ fuzz_msg_id ++ "-fedcba9876543210.json",
            // msg_id, session_id, and reason boundaries.
            "",
            "cli",
            "CLI",
            "Cli",
            ".",
            "..",
            ".hidden",
            "a..b",
            "a-b_c.1",
            "a/b",
            "a\x00b",
            "queue_full",
            "Queue-Full",
            fuzz_msg_id[0 .. msg_id_bytes - 1],
            fuzz_msg_id,
            fuzz_msg_id ++ "0",
            "0123456789ABCDEF0123456789abcdef",
            fuzzRepeat("z", max_reason_bytes),
            fuzzRepeat("z", max_reason_bytes + 1),
            fuzzRepeat("a", contact.max_id_bytes),
            fuzzRepeat("a", contact.max_id_bytes + 1),
            fuzzRepeat("x", contact.max_host_bytes),
            fuzzRepeat("x", contact.max_host_bytes + 1),
            // C0, DEL, C1, bidi, line separators, BOM, supplementary UTF-8, and invalid UTF-8.
            "\x00",
            "\x07",
            "\t\n\r",
            "\x0b",
            "\x0c",
            "\x1b[31m",
            "\x1f",
            " ",
            "~",
            "\x7f",
            "\xc2\x80",
            "\xc2\x85",
            "\xc2\x9b31m",
            "\xc2\x9f",
            "\xc2\xa0",
            "ok\xe2\x80\xaeexe",
            "a\xe2\x80\xa8b",
            "a\xe2\x80\xa9b",
            "\xef\xbb\xbfok",
            "\xf0\x9f\x98\x80",
            "\xf4\x8f\xbf\xbf",
            "\x80",
            "\xc0\xaf",
            "\xc3",
            "\xe0\x80\x80",
            "\xe2\x82",
            "\xed\xa0\x80",
            "\xf0\x9f\x98",
            "\xf4\x90\x80\x80",
            "\xfe",
            "\xff",
        }) ++ @import("fuzz_corpus").intercom_spool_filename.*),
    });
}

test "the intercom_spool, intercom_ack, and intercom_spool_filename fuzz targets' saved inputs fit their buffers" {
    try @import("fuzz_seed").expectSavedSlicesWithin(@import("fuzz_corpus").intercom_spool, spool_fuzz_buffer_bytes);
    try @import("fuzz_seed").expectSavedSlicesWithin(@import("fuzz_corpus").intercom_ack, ack_fuzz_buffer_bytes);
    try @import("fuzz_seed").expectSavedSlicesWithin(@import("fuzz_corpus").intercom_spool_filename, spool_filename_fuzz_buffer_bytes);
}

test "an Intercom watches.json record parses safely on fuzzed bytes" {
    try std.testing.fuzz({}, fuzzWatches, .{
        .corpus = &(@import("fuzz_seed").slices(.{
            // Empty, canonical active, and extra-field arrays.
            "[]",
            "[{\"watcher_id\":\"peer-1\",\"armed_ms\":999000,\"expires_ms\":2000000}]",
            "[{\"watcher_id\":\"peer-1\",\"armed_ms\":0,\"expires_ms\":1000001,\"extra\":{\"nested\":[1,true,null]}}]",
            // Expired, exact now_ms boundary, TTL-capped, and negative armed_ms.
            "[{\"watcher_id\":\"peer-1\",\"armed_ms\":0,\"expires_ms\":1000000}]",
            "[{\"watcher_id\":\"peer-1\",\"armed_ms\":0,\"expires_ms\":999999}]",
            "[{\"watcher_id\":\"peer-1\",\"armed_ms\":999000,\"expires_ms\":9223372036854775807}]",
            "[{\"watcher_id\":\"peer-1\",\"armed_ms\":-1,\"expires_ms\":2000000}]",
            // Duplicate watcher deduplication (newer replaces older; older ignored).
            "[{\"watcher_id\":\"peer-1\",\"armed_ms\":100,\"expires_ms\":2000000},{\"watcher_id\":\"peer-1\",\"armed_ms\":200,\"expires_ms\":3000000},{\"watcher_id\":\"peer-1\",\"armed_ms\":50,\"expires_ms\":4000000}]",
            // Self-watch, reserved "cli", invalid IDs, and max_id_bytes boundary.
            "[{\"watcher_id\":\"self-session\",\"armed_ms\":100,\"expires_ms\":2000000}]",
            "[{\"watcher_id\":\"cli\",\"armed_ms\":100,\"expires_ms\":2000000}]",
            "[{\"watcher_id\":\"../bad\",\"armed_ms\":100,\"expires_ms\":2000000}]",
            "[{\"watcher_id\":\".hidden\",\"armed_ms\":100,\"expires_ms\":2000000}]",
            "[{\"watcher_id\":\"\",\"armed_ms\":100,\"expires_ms\":2000000}]",
            "[{\"watcher_id\":\"" ++ fuzzRepeat("w", contact.max_id_bytes) ++ "\",\"armed_ms\":100,\"expires_ms\":2000000}]",
            "[{\"watcher_id\":\"" ++ fuzzRepeat("w", contact.max_id_bytes + 1) ++ "\",\"armed_ms\":100,\"expires_ms\":2000000}]",
            // Duplicate keys, escaped keys, wrong types, non-integer numbers, and missing fields.
            "[{\"watcher_id\":\"peer-1\",\"watcher_id\":\"peer-2\",\"armed_ms\":100,\"expires_ms\":2000000}]",
            "[{\"w\\u0061tcher_id\":\"peer-1\",\"armed_ms\":100,\"expires_ms\":2000000}]",
            "[{\"watcher_id\":\"peer-1\",\"armed_ms\":100.5,\"expires_ms\":2000000}]",
            "[{\"watcher_id\":\"peer-1\",\"armed_ms\":\"100\",\"expires_ms\":2000000}]",
            "[{\"watcher_id\":\"peer-1\",\"armed_ms\":9223372036854775808,\"expires_ms\":2000000}]",
            "[{\"watcher_id\":\"peer-1\",\"armed_ms\":100}]",
            "[1,\"x\",null,true,{},{\"watcher_id\":\"peer-2\",\"armed_ms\":100,\"expires_ms\":2000000}]",
            // Malformed, non-array, truncated, trailing bytes, non-UTF-8, and deep nesting.
            "",
            "{}",
            "null",
            "[",
            "[{\"watcher_id\":\"peer-1\",\"armed_ms\":100,\"expires_ms\":2000000}",
            "[]x",
            "[{\"watcher_id\":\"peer-1\",\"armed_ms\":100,\"expires_ms\":2000000},{\"watcher_id\":\"peer-1\",\"armed_ms\":200,\"expires_ms\":3000000},{\"watcher_id\":\"peer-1\",\"armed_ms\":50,\"expires_ms\":4000000}}",
            "[{\"watcher_id\":]",
            "\xff\xfe[]",
            fuzzRepeat("[", 130) ++ fuzzRepeat("]", 130),
        }) ++ @import("fuzz_corpus").intercom_watches.*),
    });
}

test "the intercom_watches fuzz target's saved inputs fit its buffer" {
    try @import("fuzz_seed").expectSavedSlicesWithin(@import("fuzz_corpus").intercom_watches, watches_fuzz_buffer_bytes);
}

const spool_state_max_ops: u8 = 32;

const SpoolStateSender = struct {
    id: []const u8,
    source: Source,
    name: []const u8,
    mode: SenderMode,
};

const spool_state_senders = [_]SpoolStateSender{
    .{ .id = "sender-a", .source = .intercom, .name = "amber-otter", .mode = .auto },
    .{ .id = "cli", .source = .cli, .name = "cli", .mode = .ask },
};

const spool_state_targets = [_][]const u8{ "target-a", "target-b" };

const spool_state_msg_ids = [_][]const u8{
    "00000000000000000000000000000000",
    "00000000000000000000000000000001",
    "00000000000000000000000000000002",
    "00000000000000000000000000000003",
    "00000000000000000000000000000004",
    "00000000000000000000000000000005",
    "00000000000000000000000000000006",
    "00000000000000000000000000000007",
};

const spool_state_overflow_msg_id = "000000000000000000000000000000ff";
const spool_state_statuses = [_]AckStatus{ .delivered, .denied, .rejected, .expired };
const spool_state_reasons = [_]?[]const u8{ null, "ok", "denied_by_user", "queue_full", "ttl_expired" };

const SpoolStateContext = struct {
    strict_stamp: bool,
};

const SpoolPendingModel = struct {
    sender: u1,
    file_name: [file_name_bytes]u8,
    sent_ms: i64,
    hop: u8,
};

const SpoolAckModel = struct {
    status: AckStatus,
    reason: ?[]const u8,
    seq: ?u64,
    at_ms: i64,
    body_hash: ?[64]u8 = null,
};

const SpoolTargetModel = struct {
    exists: bool = false,
    stray_tmp: bool = false,
    pending: [spool_state_senders.len][spool_state_msg_ids.len]?SpoolPendingModel = @splat(@splat(null)),
    acks: [spool_state_senders.len][spool_state_msg_ids.len]?SpoolAckModel = @splat(@splat(null)),
    last_stamp: ?DirStamp = null,
    held_lock: ?InboxLock = null,

    fn totalPending(self: *const SpoolTargetModel) usize {
        var n: usize = 0;
        for (self.pending) |row| {
            for (row) |entry| {
                if (entry != null) n += 1;
            }
        }
        return n;
    }

    fn senderPending(self: *const SpoolTargetModel, sender: usize) usize {
        var n: usize = 0;
        for (self.pending[sender]) |entry| {
            if (entry != null) n += 1;
        }
        return n;
    }

    fn maxPendingSentMs(self: *const SpoolTargetModel, now_ms: i64) i64 {
        const max_allowed = now_ms +| max_clock_skew_ms;
        var best = now_ms;
        for (self.pending) |row| {
            for (row) |entry| {
                if (entry) |p| {
                    const parsed = parseFileName(&p.file_name).?;
                    if (parsed.sent_ms <= max_allowed and parsed.sent_ms > best) best = parsed.sent_ms;
                }
            }
        }
        return best;
    }
};

const InboxDirs = struct {
    root: Io.Dir,
    inbox: Io.Dir,
    tmp: Io.Dir,
    new: Io.Dir,
    ack: Io.Dir,

    fn close(self: InboxDirs, io: Io) void {
        self.ack.close(io);
        self.new.close(io);
        self.tmp.close(io);
        self.inbox.close(io);
        self.root.close(io);
    }
};

fn openInboxDirs(io: Io, scope_dir: Io.Dir, target: []const u8) !InboxDirs {
    var hash_buf: [inbox_hash_bytes]u8 = undefined;
    const hash_name = inboxDirHash(target, &hash_buf);
    const root = try sys.openPrivateDirAt(scope_dir, inbox_dir_name);
    errdefer root.close(io);
    const inbox = try sys.openPrivateDirAt(root, hash_name);
    errdefer inbox.close(io);
    const tmp = try sys.openPrivateDirAt(inbox, tmp_dir_name);
    errdefer tmp.close(io);
    const new = try sys.openPrivateDirAt(inbox, new_dir_name);
    errdefer new.close(io);
    const ack = try sys.openPrivateDirAt(inbox, ack_dir_name);
    return .{ .root = root, .inbox = inbox, .tmp = tmp, .new = new, .ack = ack };
}

fn probeStrictStamp(io: Io) bool {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const probe = sys.openOrCreatePrivateDirAt(tmp.dir, "probe") catch return false;
    defer probe.close(io);
    const s0 = sys.dirStamp(probe) orelse return false;
    {
        const f1 = sys.createExclusiveAt(probe, "a", false, 0o600) catch return false;
        f1.close(io);
    }
    const s1 = sys.dirStamp(probe) orelse return false;
    {
        const f2 = sys.createExclusiveAt(probe, "b", false, 0o600) catch return false;
        f2.close(io);
    }
    const s2 = sys.dirStamp(probe) orelse return false;
    if (s0.size != s1.size and s1.size != s2.size) return true;
    const fine_1 = s1.ctime_ns > s0.ctime_ns and (s1.ctime_ns - s0.ctime_ns) < 500_000;
    const fine_2 = s2.ctime_ns > s1.ctime_ns and (s2.ctime_ns - s1.ctime_ns) < 500_000;
    return fine_1 and fine_2;
}

fn expectDirCount(io: Io, dir: Io.Dir, expected: usize) !void {
    var it = dir.iterate();
    var count: usize = 0;
    while (try it.next(io)) |_| count += 1;
    try testing.expectEqual(expected, count);
}

fn expectOptionalStrings(expected: ?[]const u8, actual: ?[]const u8) !void {
    if (expected) |exp| {
        try testing.expectEqualStrings(exp, actual orelse return error.TestExpectedEqual);
    } else {
        try testing.expect(actual == null);
    }
}

fn findMsgIndex(msg_id: []const u8) ?usize {
    for (spool_state_msg_ids, 0..) |id, i| {
        if (std.mem.eql(u8, id, msg_id)) return i;
    }
    return null;
}

fn findSenderIndex(sender_hex: *const [16]u8) ?usize {
    for (spool_state_senders, 0..) |sender, i| {
        var buf: [16]u8 = undefined;
        senderHash16(sender.id, &buf);
        if (std.mem.eql(u8, &buf, sender_hex)) return i;
    }
    return null;
}

fn readAndExpectMessage(
    io: Io,
    arena: Allocator,
    new_dir: Io.Dir,
    target: []const u8,
    msg_id: []const u8,
    p: SpoolPendingModel,
) !void {
    const f = try sys.openRegularAt(new_dir, &p.file_name, false);
    defer f.close(io);
    var raw: [max_message_bytes + 1]u8 = undefined;
    const bytes = try sys.readFileLimited(f, &raw, max_message_bytes);
    const decoded = try decodeMessage(arena, bytes);
    const sender = spool_state_senders[p.sender];
    try testing.expectEqualStrings(msg_id, decoded.msg_id);
    try testing.expectEqual(sender.source, decoded.source);
    try testing.expectEqualStrings(sender.id, decoded.from_id);
    try testing.expectEqualStrings(sender.name, decoded.from_name);
    try testing.expectEqual(sender.mode, decoded.from_mode);
    try testing.expectEqualStrings(target, decoded.to_id);
    try testing.expectEqual(p.sent_ms, decoded.sent_ms);
    try testing.expectEqual(p.hop, decoded.hop);
    try testing.expectEqualStrings("studio", decoded.host);
    try testing.expectEqualStrings("ping", decoded.body);
}

fn readAndExpectAck(
    io: Io,
    arena: Allocator,
    ack_dir: Io.Dir,
    sender_hex: *const [16]u8,
    msg_id: []const u8,
    exp: SpoolAckModel,
) !void {
    var name_buf: [ack_file_name_bytes]u8 = undefined;
    const name = formatAckName(&name_buf, sender_hex, msg_id) orelse return error.TestUnexpectedResult;
    const f = try sys.openRegularAt(ack_dir, name, false);
    defer f.close(io);
    var raw: [max_ack_bytes + 1]u8 = undefined;
    const bytes = try sys.readFileLimited(f, &raw, max_ack_bytes);
    const decoded = try decodeAck(arena, bytes);
    try testing.expectEqualStrings(msg_id, decoded.msg_id);
    try testing.expectEqual(exp.status, decoded.status);
    try expectOptionalStrings(exp.reason, decoded.reason);
    try testing.expectEqual(exp.seq, decoded.seq);
    try testing.expectEqual(exp.at_ms, decoded.at_ms);
    try testing.expectEqualDeep(exp.body_hash, decoded.body_hash);
}

fn verifySpoolModel(
    io: Io,
    arena_state: *std.heap.ArenaAllocator,
    scope_dir: Io.Dir,
    targets: *const [spool_state_targets.len]SpoolTargetModel,
) !void {
    for (spool_state_targets, targets) |target, *tm| {
        try testing.expect(tm.totalPending() <= max_total_pending);
        for (0..spool_state_senders.len) |s| {
            try testing.expect(tm.senderPending(s) <= max_sender_pending);
        }
        var hash_buf: [inbox_hash_bytes]u8 = undefined;
        const hash_name = inboxDirHash(target, &hash_buf);
        if (!tm.exists) {
            try testing.expect(pollInboxStamp(io, scope_dir, target) == null);
            if (sys.openPrivateDirAt(scope_dir, inbox_dir_name)) |root| {
                defer root.close(io);
                try testing.expectError(error.FileNotFound, sys.openPrivateDirAt(root, hash_name));
            } else |err| {
                if (err != error.FileNotFound) return err;
            }
            continue;
        }
        const stamp = pollInboxStamp(io, scope_dir, target) orelse return error.TestUnexpectedResult;
        try testing.expect(tm.last_stamp.?.eql(stamp));

        const dirs = try openInboxDirs(io, scope_dir, target);
        defer dirs.close(io);
        try expectDirCount(io, dirs.tmp, @intFromBool(tm.stray_tmp));

        var seen_pending: [spool_state_senders.len][spool_state_msg_ids.len]bool = @splat(@splat(false));
        var new_it = dirs.new.iterate();
        while (try new_it.next(io)) |entry| {
            const parsed = parseFileName(entry.name) orelse return error.TestUnexpectedResult;
            const s = findSenderIndex(&parsed.sender_hex) orelse return error.TestUnexpectedResult;
            const m = findMsgIndex(&parsed.msg_id) orelse return error.TestUnexpectedResult;
            try testing.expect(!seen_pending[s][m]);
            seen_pending[s][m] = true;
            const p = tm.pending[s][m] orelse return error.TestUnexpectedResult;
            try testing.expectEqualStrings(&p.file_name, entry.name);
            _ = arena_state.reset(.retain_capacity);
            try readAndExpectMessage(io, arena_state.allocator(), dirs.new, target, spool_state_msg_ids[m], p);
        }
        for (0..spool_state_senders.len) |s| {
            for (tm.pending[s], seen_pending[s]) |p, seen| try testing.expectEqual(p != null, seen);
        }

        var seen_acks: [spool_state_senders.len][spool_state_msg_ids.len]bool = @splat(@splat(false));
        var ack_it = dirs.ack.iterate();
        while (try ack_it.next(io)) |entry| {
            const parsed = parseAckFileName(entry.name) orelse return error.TestUnexpectedResult;
            const sh = parsed.sender_hex orelse return error.TestUnexpectedResult;
            const s = findSenderIndex(&sh) orelse return error.TestUnexpectedResult;
            const m = findMsgIndex(&parsed.msg_id) orelse return error.TestUnexpectedResult;
            try testing.expect(!seen_acks[s][m]);
            seen_acks[s][m] = true;
            const exp = tm.acks[s][m] orelse return error.TestUnexpectedResult;
            _ = arena_state.reset(.retain_capacity);
            try readAndExpectAck(io, arena_state.allocator(), dirs.ack, &sh, spool_state_msg_ids[m], exp);
        }
        for (0..spool_state_senders.len) |s| {
            for (tm.acks[s], seen_acks[s]) |a, seen| try testing.expectEqual(a != null, seen);
        }
    }

    if (sys.openPrivateDirAt(scope_dir, gc_dir_name)) |gc_dir| {
        defer gc_dir.close(io);
        try expectDirCount(io, gc_dir, 0);
    } else |err| {
        if (err != error.FileNotFound) return err;
    }

    try testing.expect(pollInboxStamp(io, scope_dir, "cli") == null);
    try testing.expect(pollInboxStamp(io, scope_dir, "../escape") == null);
    try testing.expect(pollInboxStamp(io, scope_dir, "missing-target") == null);
}

fn fuzzSpoolState(ctx: SpoolStateContext, smith: *std.testing.Smith) anyerror!void {
    const io = testing.io;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const scope_dir = tmp.dir;

    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();

    var targets: [spool_state_targets.len]SpoolTargetModel = @splat(.{});
    defer for (&targets) |*tm| {
        if (tm.held_lock) |*lock| lock.release(io);
    };

    var logical_ms: i64 = 1_000_000;
    const op_count = smith.valueRangeAtMost(u8, 1, spool_state_max_ops);

    for (0..op_count) |step| {
        switch (smith.valueRangeAtMost(u8, 0, 5)) {
            0 => {
                const t = smith.index(spool_state_targets.len);
                const s = smith.index(spool_state_senders.len);
                const m = smith.index(spool_state_msg_ids.len);
                const clock_mode = smith.valueRangeAtMost(u8, 0, 3);
                const target = spool_state_targets[t];
                const tm = &targets[t];
                const sender = spool_state_senders[s];
                const msg: SpoolMessage = .{
                    .msg_id = spool_state_msg_ids[m],
                    .source = sender.source,
                    .from_id = sender.id,
                    .from_name = sender.name,
                    .from_mode = sender.mode,
                    .to_id = target,
                    .sent_ms = 0,
                    .hop = @intCast(step % (max_hop + 1)),
                    .host = "studio",
                    .body = "ping",
                    .notify_when_idle = (step & 1) == 1,
                };
                if (clock_mode == 3) {
                    try testing.expectError(error.Invalid, enqueue(io, scope_dir, msg, -1));
                    const after = pollInboxStamp(io, scope_dir, target);
                    if (tm.last_stamp) |prev| {
                        try testing.expect(prev.eql(after orelse return error.TestUnexpectedResult));
                    } else {
                        try testing.expect(after == null);
                    }
                    continue;
                }
                if (clock_mode == 0) logical_ms += 1;
                const now_ms: i64 = if (clock_mode == 2) @max(logical_ms - 500, 0) else logical_ms;
                const expected: EnqueueResult = if (tm.acks[s][m] != null or tm.pending[s][m] != null)
                    .duplicate
                else if (tm.totalPending() >= max_total_pending or tm.senderPending(s) >= max_sender_pending)
                    .queue_full
                else
                    .queued;

                const prev_stamp = tm.last_stamp;
                const res = try enqueue(io, scope_dir, msg, now_ms);
                try testing.expectEqual(expected, res);
                tm.exists = true;

                const after = pollInboxStamp(io, scope_dir, target) orelse return error.TestUnexpectedResult;
                if (res == .queued) {
                    const file_ts = tm.maxPendingSentMs(now_ms);
                    var sender_hex: [16]u8 = undefined;
                    senderHash16(sender.id, &sender_hex);
                    var file_name: [file_name_bytes]u8 = undefined;
                    _ = formatFileName(&file_name, file_ts, msg.msg_id, &sender_hex) orelse return error.TestUnexpectedResult;
                    tm.pending[s][m] = .{
                        .sender = @intCast(s),
                        .file_name = file_name,
                        .sent_ms = file_ts,
                        .hop = msg.hop,
                    };
                    if (prev_stamp) |prev| {
                        try testing.expectEqual(prev.dev, after.dev);
                        try testing.expectEqual(prev.ino, after.ino);
                        try testing.expect(after.size >= prev.size);
                        if (ctx.strict_stamp) try testing.expect(!prev.eql(after));
                    }
                    tm.last_stamp = after;

                    if (tm.senderPending(s) == max_sender_pending) {
                        var overflow_msg = msg;
                        overflow_msg.msg_id = spool_state_overflow_msg_id;
                        try testing.expectEqual(EnqueueResult.queue_full, try enqueue(io, scope_dir, overflow_msg, now_ms));
                        try testing.expectEqual(EnqueueResult.duplicate, try enqueue(io, scope_dir, msg, now_ms));
                        const probe_stamp = pollInboxStamp(io, scope_dir, target) orelse return error.TestUnexpectedResult;
                        try testing.expect(after.eql(probe_stamp));
                        const dirs = try openInboxDirs(io, scope_dir, target);
                        defer dirs.close(io);
                        try testing.expect(!(try ackExistsForSender(dirs.ack, &sender_hex, spool_state_overflow_msg_id)));
                        try expectDirCount(io, dirs.tmp, @intFromBool(tm.stray_tmp));
                    }
                } else {
                    if (prev_stamp) |prev| try testing.expect(prev.eql(after));
                    tm.last_stamp = after;
                }
            },
            1 => {
                const t = smith.index(spool_state_targets.len);
                const s = smith.index(spool_state_senders.len);
                const m = smith.index(spool_state_msg_ids.len);
                const status_idx = smith.index(spool_state_statuses.len);
                const target = spool_state_targets[t];
                const tm = &targets[t];
                if (!tm.exists) continue;
                const dirs = try openInboxDirs(io, scope_dir, target);
                defer dirs.close(io);
                var sender_hex: [16]u8 = undefined;
                senderHash16(spool_state_senders[s].id, &sender_hex);
                const ack: AckRecord = .{
                    .msg_id = spool_state_msg_ids[m],
                    .status = spool_state_statuses[status_idx],
                    .reason = spool_state_reasons[(step + status_idx) % spool_state_reasons.len],
                    .seq = if ((step & 2) != 0) @as(u64, step) else null,
                    .at_ms = logical_ms,
                };
                const res = try writeAckOnce(io, dirs.tmp, dirs.ack, &sender_hex, ack);
                if (tm.acks[s][m] == null) {
                    try testing.expectEqual(AckWriteResult.written, res);
                    tm.acks[s][m] = .{
                        .status = ack.status,
                        .reason = ack.reason,
                        .seq = ack.seq,
                        .at_ms = ack.at_ms,
                    };
                } else {
                    try testing.expectEqual(AckWriteResult.already_exists, res);
                }
                try expectDirCount(io, dirs.tmp, @intFromBool(tm.stray_tmp));
                _ = arena_state.reset(.retain_capacity);
                try readAndExpectAck(io, arena_state.allocator(), dirs.ack, &sender_hex, spool_state_msg_ids[m], tm.acks[s][m].?);
                const after = pollInboxStamp(io, scope_dir, target) orelse return error.TestUnexpectedResult;
                try testing.expect(tm.last_stamp.?.eql(after));
            },
            2 => {
                const t = smith.index(spool_state_targets.len);
                const s = smith.index(spool_state_senders.len);
                const m = smith.index(spool_state_msg_ids.len);
                const write_ack_first = smith.value(bool);
                const target = spool_state_targets[t];
                const tm = &targets[t];
                const p = tm.pending[s][m] orelse continue;
                const dirs = try openInboxDirs(io, scope_dir, target);
                defer dirs.close(io);
                _ = arena_state.reset(.retain_capacity);
                try readAndExpectMessage(io, arena_state.allocator(), dirs.new, target, spool_state_msg_ids[m], p);
                if (write_ack_first) {
                    var sender_hex: [16]u8 = undefined;
                    senderHash16(spool_state_senders[s].id, &sender_hex);
                    const ack: AckRecord = .{
                        .msg_id = spool_state_msg_ids[m],
                        .status = .delivered,
                        .reason = null,
                        .seq = @as(u64, step),
                        .at_ms = logical_ms,
                    };
                    const res = try writeAckOnce(io, dirs.tmp, dirs.ack, &sender_hex, ack);
                    if (tm.acks[s][m] == null) {
                        try testing.expectEqual(AckWriteResult.written, res);
                        tm.acks[s][m] = .{
                            .status = ack.status,
                            .reason = ack.reason,
                            .seq = ack.seq,
                            .at_ms = ack.at_ms,
                        };
                    } else {
                        try testing.expectEqual(AckWriteResult.already_exists, res);
                    }
                    try expectDirCount(io, dirs.tmp, @intFromBool(tm.stray_tmp));
                    _ = arena_state.reset(.retain_capacity);
                    try readAndExpectAck(io, arena_state.allocator(), dirs.ack, &sender_hex, spool_state_msg_ids[m], tm.acks[s][m].?);
                }
                sys.unlinkAt(dirs.new, &p.file_name);
                tm.pending[s][m] = null;
                tm.last_stamp = pollInboxStamp(io, scope_dir, target) orelse return error.TestUnexpectedResult;
            },
            3 => {
                const t = smith.index(spool_state_targets.len);
                const target = spool_state_targets[t];
                const tm = &targets[t];
                const s1 = pollInboxStamp(io, scope_dir, target);
                const s2 = pollInboxStamp(io, scope_dir, target);
                if (!tm.exists) {
                    try testing.expect(s1 == null and s2 == null);
                } else {
                    const first = s1 orelse return error.TestUnexpectedResult;
                    const second = s2 orelse return error.TestUnexpectedResult;
                    try testing.expect(first.eql(second));
                    try testing.expect(tm.last_stamp.?.eql(first));
                }
            },
            4 => {
                const t = smith.index(spool_state_targets.len);
                const target = spool_state_targets[t];
                const tm = &targets[t];
                if (!tm.exists) continue;
                var hash_buf: [inbox_hash_bytes]u8 = undefined;
                const hash_name = inboxDirHash(target, &hash_buf);
                const root = try sys.openPrivateDirAt(scope_dir, inbox_dir_name);
                defer root.close(io);
                const inbox = try sys.openPrivateDirAt(root, hash_name);
                defer inbox.close(io);
                if (tm.held_lock) |*lock| {
                    var dup = try InboxLock.acquire(io, root, inbox, hash_name);
                    if (dup) |*extra| {
                        extra.release(io);
                        return error.TestUnexpectedResult;
                    }
                    lock.release(io);
                    tm.held_lock = null;
                } else {
                    tm.held_lock = (try InboxLock.acquire(io, root, inbox, hash_name)) orelse return error.TestUnexpectedResult;
                }
                const after = pollInboxStamp(io, scope_dir, target) orelse return error.TestUnexpectedResult;
                try testing.expect(tm.last_stamp.?.eql(after));
            },
            else => {
                const t = smith.index(spool_state_targets.len);
                const time_mode = smith.valueRangeAtMost(u8, 0, 3);
                const target = spool_state_targets[t];
                const tm = &targets[t];
                if (time_mode == 2 and tm.exists and !tm.stray_tmp) {
                    const dirs = try openInboxDirs(io, scope_dir, target);
                    defer dirs.close(io);
                    const f = try sys.createExclusiveAt(dirs.tmp, "stray.tmp", false, 0o600);
                    f.close(io);
                    tm.stray_tmp = true;
                }
                const wall_now_ms = Io.Clock.real.now(io).toMilliseconds();
                const sweep_ms: i64 = switch (time_mode) {
                    0 => 0,
                    1 => std.math.minInt(i64),
                    2 => wall_now_ms +| (2 * std.time.ms_per_hour),
                    else => wall_now_ms +| (25 * std.time.ms_per_hour),
                };
                if (DrainSession.open(io, scope_dir, target)) |opened| {
                    var session = opened;
                    defer session.close(io);
                    session.sweepExpired(io, scope_dir, sweep_ms);
                }
                if (!tm.exists) {
                    try testing.expect(pollInboxStamp(io, scope_dir, target) == null);
                } else if (tm.held_lock != null) {
                    const after = pollInboxStamp(io, scope_dir, target) orelse return error.TestUnexpectedResult;
                    try testing.expect(tm.last_stamp.?.eql(after));
                } else {
                    var unlinked_acked = false;
                    for (0..spool_state_senders.len) |s| {
                        for (0..spool_state_msg_ids.len) |m| {
                            if (tm.pending[s][m] != null and tm.acks[s][m] != null) {
                                tm.pending[s][m] = null;
                                unlinked_acked = true;
                            }
                        }
                    }
                    if (time_mode < 2) {
                        const after = pollInboxStamp(io, scope_dir, target) orelse return error.TestUnexpectedResult;
                        if (unlinked_acked) tm.last_stamp = after else try testing.expect(tm.last_stamp.?.eql(after));
                    } else if (time_mode == 2) {
                        tm.stray_tmp = false;
                        const after = pollInboxStamp(io, scope_dir, target) orelse return error.TestUnexpectedResult;
                        if (unlinked_acked) tm.last_stamp = after else try testing.expect(tm.last_stamp.?.eql(after));
                        const dirs = try openInboxDirs(io, scope_dir, target);
                        defer dirs.close(io);
                        try expectDirCount(io, dirs.tmp, 0);
                    } else {
                        // Already-acked pending entries are unlinked before old acks age out;
                        // unacked expired messages receive a fresh `.expired` ack with `body_hash`.
                        tm.stray_tmp = false;
                        const prev_acks = tm.acks;
                        tm.acks = @splat(@splat(null));
                        for (0..spool_state_senders.len) |s| {
                            for (0..spool_state_msg_ids.len) |m| {
                                if (tm.pending[s][m] != null) {
                                    if (prev_acks[s][m] == null) {
                                        tm.acks[s][m] = .{
                                            .status = .expired,
                                            .reason = "ttl_expired",
                                            .seq = null,
                                            .at_ms = sweep_ms,
                                            .body_hash = computeBodyHash("ping"),
                                        };
                                    }
                                    tm.pending[s][m] = null;
                                }
                            }
                        }
                        tm.last_stamp = pollInboxStamp(io, scope_dir, target) orelse return error.TestUnexpectedResult;
                    }
                }
            },
        }
    }

    try verifySpoolModel(io, &arena_state, scope_dir, &targets);
}

test "matchPendingBodyForSender distinguishes matching, mismatched, and missing pending messages" {
    if (comptime !sys.supported) return error.SkipZigTest;
    const io = testing.io;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDir(io, "home", .fromMode(0o700));
    const home = try tmp.dir.openDir(io, "home", .{ .iterate = true });
    defer home.close(io);
    const dirs = try contacts.openScopeFolder(io, home, "scope1");
    defer dirs.close(io);

    const msg_id = "0123456789abcdef0123456789abcdef";
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try testing.expectEqual(PendingBodyMatch.not_found, try matchPendingBodyForSender(arena, io, dirs.scope, "recv-1", "cli", msg_id, .cli, "hello"));
    try testing.expectEqual(EnqueueResult.queued, try enqueue(io, dirs.scope, .{
        .msg_id = msg_id,
        .source = .cli,
        .from_id = "cli",
        .from_name = "cli",
        .from_mode = .ask,
        .to_id = "recv-1",
        .sent_ms = 100,
        .hop = 0,
        .host = "studio",
        .body = "hello",
    }, 100));
    try testing.expectEqual(PendingBodyMatch.match, try matchPendingBodyForSender(arena, io, dirs.scope, "recv-1", "cli", msg_id, .cli, "hello"));
    try testing.expectEqual(PendingBodyMatch.mismatch, try matchPendingBodyForSender(arena, io, dirs.scope, "recv-1", "cli", msg_id, .cli, "different"));
    try testing.expectEqual(PendingBodyMatch.mismatch, try matchPendingBodyForSender(arena, io, dirs.scope, "recv-1", "cli", msg_id, .intercom, "hello"));
}

test "auditOrRepairScope fails closed when locks are missing, respects tmp TTL, and bounds gc removal" {
    if (comptime !sys.supported) return error.SkipZigTest;
    const io = testing.io;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    const inbox_root = try sys.openOrCreatePrivateDirAt(tmp.dir, inbox_dir_name);
    defer inbox_root.close(io);
    var hash_buf: [inbox_hash_bytes]u8 = undefined;
    const hash_name = inboxDirHash("target-z", &hash_buf);
    const inbox = try sys.openOrCreatePrivateDirAt(inbox_root, hash_name);
    defer inbox.close(io);
    const tmp_dir = try sys.openOrCreatePrivateDirAt(inbox, tmp_dir_name);
    defer tmp_dir.close(io);
    const new_dir = try sys.openOrCreatePrivateDirAt(inbox, new_dir_name);
    defer new_dir.close(io);
    const ack_dir = try sys.openOrCreatePrivateDirAt(inbox, ack_dir_name);
    defer ack_dir.close(io);
    try writeRawSpoolFile(io, tmp_dir, "aged.tmp", "x");

    const now_ns: i128 = Io.Clock.real.now(io).toNanoseconds();
    const aged_ns: i128 = now_ns + 2 * std.time.ns_per_hour;

    // 0-age tmp file is neither counted nor removed.
    const fresh = auditOrRepairScope(io, tmp.dir, true, now_ns);
    try testing.expectEqual(@as(usize, 0), fresh.orphans);
    try testing.expectEqual(@as(usize, 0), fresh.removed);
    _ = try sys.statAtNoFollow(tmp_dir.handle, "aged.tmp");

    // Missing `.retire.lock` and `drain.lock` prevents unlinking even aged tmp files.
    const no_locks = auditOrRepairScope(io, tmp.dir, true, aged_ns);
    try testing.expectEqual(@as(usize, 1), no_locks.orphans);
    try testing.expectEqual(@as(usize, 0), no_locks.removed);
    _ = try sys.statAtNoFollow(tmp_dir.handle, "aged.tmp");

    // Adding `.retire.lock` without `drain.lock` still prevents unlinking.
    const retire_f = try sys.openOrCreateRegularAt(inbox_root, retire_lock_name, 0o600);
    retire_f.close(io);
    const no_drain = auditOrRepairScope(io, tmp.dir, true, aged_ns);
    try testing.expectEqual(@as(usize, 1), no_drain.orphans);
    try testing.expectEqual(@as(usize, 0), no_drain.removed);
    _ = try sys.statAtNoFollow(tmp_dir.handle, "aged.tmp");

    // Once `drain.lock` also exists and is unheld, aged tmp file is removed.
    const drain_f = try sys.openOrCreateRegularAt(inbox, drain_lock_name, 0o600);
    drain_f.close(io);
    const ok_res = auditOrRepairScope(io, tmp.dir, true, aged_ns);
    try testing.expectEqual(@as(usize, 1), ok_res.orphans);
    try testing.expectEqual(@as(usize, 1), ok_res.removed);
    try testing.expectError(error.FileNotFound, sys.statAtNoFollow(tmp_dir.handle, "aged.tmp"));

    // Bounded `.gc/` removal refuses depth > max_gc_delete_depth and non-private subdirs, and never follows symlinks.
    const gc_dir = try sys.openOrCreatePrivateDirAt(tmp.dir, gc_dir_name);
    defer gc_dir.close(io);
    try writeRawSpoolFile(io, tmp.dir, "keep-outside", "safe");
    const gc_sym_dir = try sys.openOrCreatePrivateDirAt(gc_dir, "symdir");
    try gc_sym_dir.symLink(io, "../../keep-outside", "link", .{});
    gc_sym_dir.close(io);

    const gc_wide = try sys.openOrCreatePrivateDirAt(gc_dir, "widedir");
    defer {
        gc_wide.setPermissions(io, .fromMode(0o700)) catch {};
        gc_wide.close(io);
    }
    try gc_wide.setPermissions(io, .fromMode(0o755));

    // Create depth 0..5 chain (`d0/d1/d2/d3/d4/d5`).
    const d0 = try sys.openOrCreatePrivateDirAt(gc_dir, "d0");
    defer d0.close(io);
    const d1 = try sys.openOrCreatePrivateDirAt(d0, "d1");
    defer d1.close(io);
    const d2 = try sys.openOrCreatePrivateDirAt(d1, "d2");
    defer d2.close(io);
    const d3 = try sys.openOrCreatePrivateDirAt(d2, "d3");
    defer d3.close(io);
    const d4 = try sys.openOrCreatePrivateDirAt(d3, "d4");
    defer d4.close(io);
    const d5 = try sys.openOrCreatePrivateDirAt(d4, "d5");
    d5.close(io);

    const gc_res = auditOrRepairScope(io, tmp.dir, true, now_ns);
    try testing.expectEqual(@as(usize, 1), gc_res.bad_permissions);
    try testing.expectEqual(@as(usize, 3), gc_res.orphans);
    try testing.expectEqual(@as(usize, 1), gc_res.removed);
    try testing.expectError(error.FileNotFound, sys.statAtNoFollow(gc_dir.handle, "symdir"));
    _ = try sys.statAtNoFollow(tmp.dir.handle, "keep-outside");
    _ = try sys.statAtNoFollow(gc_dir.handle, "widedir");
    _ = try sys.statAtNoFollow(gc_dir.handle, "d0");

    // sweepAckDir removes expired acks past max_scan_entries (no 256-entry starvation),
    // and evictOldestAcksIfFull shrinks excess acks to max_keep.
    const sh: [16]u8 = "0123456789abcdef".*;
    var id_buf: [msg_id_bytes]u8 = undefined;
    var name_buf: [ack_file_name_bytes]u8 = undefined;
    for (0..max_scan_entries + 4) |i| {
        const id = std.mem.print(&id_buf, "{x:0>32}", .{i}) catch unreachable;
        const name = formatAckName(&name_buf, &sh, id).?;
        try writeRawSpoolFile(io, ack_dir, name, "{}");
    }
    sweepAckDir(io, ack_dir, now_ns + 25 * std.time.ns_per_hour);
    try expectDirCount(io, ack_dir, 0);

    for (0..8) |i| {
        const id = std.mem.print(&id_buf, "{x:0>32}", .{i + 1000}) catch unreachable;
        const name = formatAckName(&name_buf, &sh, id).?;
        try writeRawSpoolFile(io, ack_dir, name, "{}");
    }
    evictOldestAcksIfFull(io, ack_dir, 4);
    try expectDirCount(io, ack_dir, 4);
}

test "auditOrRepairScope reconciles already-acked new leftovers before deleting expired acks" {
    if (comptime !sys.supported) return error.SkipZigTest;
    const io = testing.io;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    const inbox_root = try sys.openOrCreatePrivateDirAt(tmp.dir, inbox_dir_name);
    defer inbox_root.close(io);
    var hash_buf: [inbox_hash_bytes]u8 = undefined;
    const hash_name = inboxDirHash("target-r", &hash_buf);
    const inbox = try sys.openOrCreatePrivateDirAt(inbox_root, hash_name);
    defer inbox.close(io);
    const new_dir = try sys.openOrCreatePrivateDirAt(inbox, new_dir_name);
    defer new_dir.close(io);
    const ack_dir = try sys.openOrCreatePrivateDirAt(inbox, ack_dir_name);
    defer ack_dir.close(io);

    const msg_id = "0123456789abcdef0123456789abcdef";
    var sh_acked: [16]u8 = undefined;
    var sh_unread: [16]u8 = undefined;
    senderHash16("sender-a", &sh_acked);
    senderHash16("sender-b", &sh_unread);

    var acked_new_buf: [file_name_bytes]u8 = undefined;
    var unread_new_buf: [file_name_bytes]u8 = undefined;
    var ack_buf: [ack_file_name_bytes]u8 = undefined;
    const acked_new_name = formatFileName(&acked_new_buf, 1_000, msg_id, &sh_acked).?;
    const unread_new_name = formatFileName(&unread_new_buf, 1_001, msg_id, &sh_unread).?;
    const ack_name = formatAckName(&ack_buf, &sh_acked, msg_id).?;

    try writeRawSpoolFile(io, new_dir, acked_new_name, "{}");
    try writeRawSpoolFile(io, new_dir, unread_new_name, "{}");
    try writeRawSpoolFile(io, ack_dir, ack_name, "{}");

    const now_ns: i128 = Io.Clock.real.now(io).toNanoseconds();
    const expired_ns: i128 = now_ns + ack_ttl_ns + std.time.ns_per_hour;

    const ro = auditOrRepairScope(io, tmp.dir, false, expired_ns);
    try testing.expectEqual(@as(usize, 2), ro.orphans);
    try testing.expectEqual(@as(usize, 0), ro.removed);
    _ = try sys.statAtNoFollow(new_dir.handle, acked_new_name);
    _ = try sys.statAtNoFollow(ack_dir.handle, ack_name);

    const no_locks = auditOrRepairScope(io, tmp.dir, true, expired_ns);
    try testing.expectEqual(@as(usize, 2), no_locks.orphans);
    try testing.expectEqual(@as(usize, 0), no_locks.removed);
    _ = try sys.statAtNoFollow(new_dir.handle, acked_new_name);
    _ = try sys.statAtNoFollow(ack_dir.handle, ack_name);

    const retire_f = try sys.openOrCreateRegularAt(inbox_root, retire_lock_name, 0o600);
    retire_f.close(io);
    const drain_f = try sys.openOrCreateRegularAt(inbox, drain_lock_name, 0o600);
    drain_f.close(io);

    const repaired = auditOrRepairScope(io, tmp.dir, true, expired_ns);
    try testing.expectEqual(@as(usize, 2), repaired.orphans);
    try testing.expectEqual(@as(usize, 2), repaired.removed);
    try testing.expectError(error.FileNotFound, sys.statAtNoFollow(new_dir.handle, acked_new_name));
    try testing.expectError(error.FileNotFound, sys.statAtNoFollow(ack_dir.handle, ack_name));
    _ = try sys.statAtNoFollow(new_dir.handle, unread_new_name);
}

test "Intercom spool operations preserve queue caps, sender-scoped write-once acks, and stamps on fuzzed sequences" {
    if (comptime !sys.supported) return error.SkipZigTest;
    const fuzz_seed = @import("fuzz_seed");
    const ctx: SpoolStateContext = .{ .strict_stamp = probeStrictStamp(testing.io) };
    const seeds = [_][]const u8{
        // Enqueue, duplicate, cross-sender same msg_id, skew clamp, invalid clock, write-once ack, drain, ack dedupe, poll.
        comptime fuzz_seed.sequence(.{ 11, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1, 0, 0, 1, 0, 0, 0, 0, 0, 1, 2, 0, 0, 0, 2, 3, 1, 0, 0, 0, 0, 1, 0, 0, 0, 1, 2, 0, 0, 0, 1, 2, 0, 1, 0, 1, 0, 0, 0, 0, 0, 3, 0 }),
        // Fill sender-a to 8 pending messages (triggering the cap probe) and poll.
        comptime fuzz_seed.sequence(.{ 9, 0, 0, 0, 0, 0, 0, 0, 0, 1, 0, 0, 0, 0, 2, 0, 0, 0, 0, 3, 0, 0, 0, 0, 4, 0, 0, 0, 0, 5, 0, 0, 0, 0, 6, 0, 0, 0, 0, 7, 0, 3, 0 }),
        // Exercise InboxLock across enqueue, locked stray tmp sweep, minInt sweep, drain, release, and cleanup.
        comptime fuzz_seed.sequence(.{ 10, 0, 1, 1, 3, 0, 4, 1, 0, 1, 0, 4, 2, 5, 1, 2, 5, 1, 1, 2, 1, 0, 4, 0, 4, 1, 5, 1, 0, 5, 1, 2, 3, 1 }),
        // Expire pending at +25h, unlink already-acked pending entry without overwriting its ack as expired, and sweep missing target.
        comptime fuzz_seed.sequence(.{ 6, 0, 0, 0, 0, 0, 0, 0, 0, 1, 0, 1, 0, 0, 1, 0, 5, 0, 3, 0, 0, 0, 0, 0, 5, 1, 0 }),
    };
    try fuzz_seed.expectSeedsReadWhole(ctx, fuzzSpoolState, &seeds);
    try std.testing.fuzz(ctx, fuzzSpoolState, .{
        .corpus = &(seeds ++ @import("fuzz_corpus").intercom_spool_state.*),
    });
}

test "SpoolMessage user_intent round-trips when valid and rejects oversize or control chars" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var buf: [max_message_bytes]u8 = undefined;

    const base: SpoolMessage = .{
        .msg_id = "0123456789abcdef0123456789abcdef",
        .source = .intercom,
        .from_id = "sender-1",
        .from_name = "calm-fox",
        .from_mode = .auto,
        .to_id = "target-1",
        .sent_ms = 100,
        .hop = 0,
        .host = "studio",
        .body = "deploy please",
        .user_intent = "current_request: deploy landing page\n",
        .from_started_ms = 1_234,
    };
    const encoded = try encodeMessageFixed(base, &buf);
    const decoded = try decodeMessage(a, encoded);
    try std.testing.expectEqualStrings("current_request: deploy landing page\n", decoded.user_intent.?);
    try std.testing.expectEqual(@as(?i64, 1_234), decoded.from_started_ms);

    var no_intent = base;
    no_intent.user_intent = null;
    no_intent.from_started_ms = null;
    const encoded_plain = try encodeMessageFixed(no_intent, &buf);
    try std.testing.expect(std.mem.find(u8, encoded_plain, "user_intent") == null);
    try std.testing.expect(std.mem.find(u8, encoded_plain, "from_started_ms") == null);
    var bad_start = base;
    bad_start.from_started_ms = -1;
    try std.testing.expectError(error.Invalid, encodeMessageFixed(bad_start, &buf));
    try std.testing.expectEqual(@as(?[]const u8, null), (try decodeMessage(a, encoded_plain)).user_intent);

    var bad_ctrl = base;
    bad_ctrl.user_intent = "hi\x1b[31m";
    try std.testing.expectError(error.Invalid, encodeMessageFixed(bad_ctrl, &buf));

    const big: [max_user_intent_bytes + 1]u8 = @splat('a');
    var too_big = base;
    too_big.user_intent = &big;
    try std.testing.expectError(error.Invalid, encodeMessageFixed(too_big, &buf));
}
