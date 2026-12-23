//! Crash-safe filesystem spool for Intercom peer messages (zero direct
//! `std.c` imports; `std.os.linux` on Linux, `std.posix.system` on macOS).
//!
//! Layout under `<fx home>/intercom/v2/<scope>/` (scoped to the local boot +
//! PID namespace so shared homes with non-coherent `flock` cannot cross-retire
//! live inboxes):
//!   `inbox/.retire.lock`              (non-unlinked flock: EX enqueue and retire)
//!   `inbox/<hash64>/drain.lock`       (non-unlinked exclusive receiver flock)
//!   `inbox/<hash64>/{tmp,new,ack}/`   (0o700 private directories)
//!   `.gc/<hash64>.<rand16>/`          (staging area for retired inboxes)
//!
//! `<hash64>` is `hex(SHA-256("fx-intercom-inbox-v1\x00" ++ session_id))`,
//! eliminating case-sensitivity aliasing on APFS while staying 64 bytes wide.
//!
//! Enqueued files are named `<sent_hex16>-<msg_id32>-<sender_hex16>.json`
//! (71 bytes total), so lexicographical sorting matches send order.
//! Durability matches fx's repository-wide D3 `fsync` contract.
//!
//! Wire schemas follow the canonical walkie-talkie contract verbatim:
//! - `SpoolMessage` (13 fields, `<= 64 KiB` encoded JSON):
//!   `version`, `msg_id`, `source` (`"intercom"|"cli"`), `from_id`, `from_name`,
//!   `from_mode` (`"ask"|"auto"|"full-access"`), `to_id`, `sent_ms`,
//!   `hop` (`0..=16`), `reply_to?` (`1..=128 B`), `host` (`1..=255 B`), `body`,
//!   `notify_when_idle?`.
//! - `AckRecord` (6 fields, `<= 1 KiB` encoded JSON):
//!   `version`, `msg_id`, `status` (`"delivered"|"denied"|"rejected"|"expired"`),
//!   `reason?` (`1..=32 B [a-z0-9_]`), `seq?`, `at_ms`.
//!
//! Helpers used only by upcoming drain/tool PRs remain file-private until
//! their first caller lands (`scripts/check-declaration-use.sh`).

const std = @import("std");
const contact = @import("contact.zig");
const contacts = @import("contacts.zig");
const core = @import("core.zig");
const sys = @import("sys.zig");

const Allocator = std.mem.Allocator;
const Io = std.Io;

pub const DirStamp = sys.DirStamp;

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
const max_reason_bytes = 32;
pub const max_hop: u8 = core.max_hop;
pub const msg_id_bytes = 32;
const inbox_hash_bytes = 64;
pub const file_name_bytes = 16 + 1 + 32 + 1 + 16 + 5; // 71
const ack_file_name_bytes = 32 + 5; // 37
const tmp_file_name_bytes = 32 + 1 + 16 + 8; // 57 (`<msg_id32>-<rand16>.ack.tmp`)

pub const max_total_pending = 32;
pub const max_sender_pending = 8;
const max_new_dir_bytes: u64 = 2 * 1024 * 1024;
pub const max_scan_entries = 256;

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
};

pub const AckStatus = enum { delivered, denied, rejected, expired };

pub const AckRecord = struct {
    msg_id: []const u8,
    status: AckStatus,
    reason: ?[]const u8 = null,
    seq: ?u64 = null,
    at_ms: i64,
};

pub const ReadMessageResult = union(enum) {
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
};

const WireAck = struct {
    version: i64,
    msg_id: []const u8,
    status: []const u8,
    reason: ?[]const u8 = null,
    seq: ?u64 = null,
    at_ms: i64,
};

/// JSON string only (rejects `std.json`'s byte-array coercion for `[]const u8`,
/// keeping `core/intercom/` `std`-only).
const StrictString = struct {
    value: []const u8,

    pub fn jsonParse(
        allocator: Allocator,
        source: anytype,
        options: std.json.ParseOptions,
    ) std.json.ParseError(@TypeOf(source.*))!StrictString {
        if (try source.peekNextTokenType() != .string) return error.UnexpectedToken;
        return switch (try source.nextAllocMax(allocator, options.allocate.?, options.max_value_len.?)) {
            inline .string, .allocated_string => |s| .{ .value = s },
            else => error.UnexpectedToken,
        };
    }
};

/// JSON integer number only (rejects quoted strings, `-0`, `+`, `_`, floats,
/// scientific notation, hex literals, and `f128` rounding).
fn StrictInt(comptime T: type) type {
    return struct {
        value: T,

        pub fn jsonParse(
            allocator: Allocator,
            source: anytype,
            options: std.json.ParseOptions,
        ) std.json.ParseError(@TypeOf(source.*))!@This() {
            if (try source.peekNextTokenType() != .number) return error.UnexpectedToken;
            const token = try source.nextAllocMax(allocator, .alloc_if_needed, options.max_value_len.?);
            defer switch (token) {
                .allocated_number => |s| allocator.free(s),
                else => {},
            };
            const slice = switch (token) {
                inline .number, .allocated_number => |s| s,
                else => return error.UnexpectedToken,
            };
            if (!std.json.isNumberFormattedLikeAnInteger(slice)) return error.InvalidNumber;
            return .{ .value = try std.fmt.parseInt(T, slice, 10) };
        }
    };
}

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
};

const WireAckDecode = struct {
    version: StrictInt(i64),
    msg_id: StrictString,
    status: StrictString,
    reason: ?StrictString = null,
    seq: ?StrictInt(u64) = null,
    at_ms: StrictInt(i64),
};

pub fn validMsgId(id: []const u8) bool {
    return id.len == msg_id_bytes and sys.validHexLower(id);
}

fn validSessionId(id: []const u8) bool {
    return contact.validId(id) and !std.mem.eql(u8, id, "cli");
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
    return true;
}

fn validMessage(msg: SpoolMessage) bool {
    return validMessageEnvelope(msg) and msg.hop <= max_hop;
}

fn validAck(ack: AckRecord) bool {
    if (!validMsgId(ack.msg_id)) return false;
    if (ack.at_ms < 0) return false;
    if (ack.reason) |r| if (!validReason(r)) return false;
    return true;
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
    }, .{ .emit_null_optional_fields = false }, &w) catch |err| switch (err) {
        error.WriteFailed => return error.MessageTooLarge,
    };
    return w.buffered();
}

/// Encodes `msg` into `writer`, enforcing the `max_message_bytes` wire cap
/// even when `writer` is unbounded (writing zero bytes on failure).
fn encodeMessage(msg: SpoolMessage, writer: *Io.Writer) (Io.Writer.Error || error{ Invalid, MessageTooLarge })!void {
    var buf: [max_message_bytes]u8 = undefined;
    const encoded = try encodeMessageFixed(msg, &buf);
    try writer.writeAll(encoded);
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
    try std.json.Stringify.value(WireAck{
        .version = version,
        .msg_id = ack.msg_id,
        .status = @tagName(ack.status),
        .reason = ack.reason,
        .seq = ack.seq,
        .at_ms = ack.at_ms,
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
    const ack: AckRecord = .{
        .msg_id = wire.msg_id.value,
        .status = status,
        .reason = if (wire.reason) |r| r.value else null,
        .seq = if (wire.seq) |s| s.value else null,
        .at_ms = wire.at_ms.value,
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

pub const ParsedFileName = struct {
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

fn formatAckName(buf: *[ack_file_name_bytes]u8, msg_id: []const u8) ?[]const u8 {
    if (!validMsgId(msg_id)) return null;
    return std.mem.print(buf, "{s}.json", .{msg_id}) catch unreachable;
}

const InboxLock = struct {
    file: Io.File,
    paused: bool = false,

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
    /// lowercase 32-hex `<msg_id32>.json` IDs into `ring`.
    pub fn seedDedup(self: *const DrainSession, io: Io, ring: *core.DedupRing) void {
        var it = self.ack_dir.iterate();
        var scanned: usize = 0;
        while (it.next(io) catch null) |entry| {
            if (scanned == max_scan_entries) break;
            scanned += 1;
            if (entry.name.len != ack_file_name_bytes) continue;
            if (!std.mem.eql(u8, entry.name[msg_id_bytes..ack_file_name_bytes], ".json")) continue;
            const id16 = core.DedupRing.parseHex16(entry.name[0..msg_id_bytes]) orelse continue;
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

    pub fn hasAck(self: *const DrainSession, msg_id: []const u8) bool {
        return ackExists(self.ack_dir, msg_id);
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

    /// Durably writes `ack` (write-once) before unlinking `file_name` from `new/`.
    pub fn ackAndUnlink(self: *const DrainSession, io: Io, file_name: []const u8, ack: AckRecord) !AckWriteResult {
        const result = try writeAckOnce(io, self.tmp_dir, self.ack_dir, ack);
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

pub const AckWriteResult = enum { written, already_exists };

fn ackExists(ack_dir: Io.Dir, msg_id: []const u8) bool {
    var name_buf: [ack_file_name_bytes]u8 = undefined;
    const name = formatAckName(&name_buf, msg_id) orelse return false;
    _ = sys.statAtNoFollow(ack_dir.handle, name) catch return false;
    return true;
}

/// Safely reads and decodes `<scope_dir>/inbox/<hash64>/ack/<msg_id32>.json`
/// using `O_NOFOLLOW` and single-link UID ownership checks. Returned slices
/// inside `.found` are owned by `arena`.
pub fn readAck(
    arena: Allocator,
    io: Io,
    scope_dir: Io.Dir,
    session_id: []const u8,
    msg_id: []const u8,
) Allocator.Error!ReadAckResult {
    if (comptime !sys.supported) return .read_error;
    if (!validSessionId(session_id) or !validMsgId(msg_id)) return .invalid;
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
    const ack_dir = sys.openPrivateDirAt(inbox, ack_dir_name) catch |err| return switch (err) {
        error.FileNotFound => .not_found,
        else => .read_error,
    };
    defer ack_dir.close(io);
    var name_buf: [ack_file_name_bytes]u8 = undefined;
    const ack_name = formatAckName(&name_buf, msg_id) orelse return .invalid;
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

/// Checks whether a pending `<scope_dir>/inbox/<hash64>/new/` entry for
/// `msg_id` has the expected `source` and `expected_body` (used to distinguish
/// idempotent retries from conflicting bodies without modifying the spool).
pub fn matchPendingBody(
    arena: Allocator,
    io: Io,
    scope_dir: Io.Dir,
    session_id: []const u8,
    msg_id: []const u8,
    source: Source,
    expected_body: []const u8,
) Allocator.Error!PendingBodyMatch {
    if (comptime !sys.supported) return .read_error;
    if (!validSessionId(session_id) or !validMsgId(msg_id)) return .invalid;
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
    const new_dir = sys.openPrivateDirAt(inbox, new_dir_name) catch |err| return switch (err) {
        error.FileNotFound => .not_found,
        else => .read_error,
    };
    defer new_dir.close(io);
    var it = new_dir.iterate();
    while (it.next(io) catch return .read_error) |entry| {
        const parsed = parseFileName(entry.name) orelse continue;
        if (!std.mem.eql(u8, &parsed.msg_id, msg_id)) continue;
        const file = sys.openRegularAt(new_dir, entry.name, false) catch |err| return switch (err) {
            error.FileNotFound => .not_found,
            else => .read_error,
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
        return if (msg.source == source and std.mem.eql(u8, msg.body, expected_body)) .match else .mismatch;
    }
    return .not_found;
}

fn writeAckOnce(io: Io, tmp_dir: Io.Dir, ack_dir: Io.Dir, ack: AckRecord) !AckWriteResult {
    var payload_buf: [max_ack_bytes]u8 = undefined;
    var w: Io.Writer = .fixed(&payload_buf);
    try encodeAck(ack, &w);
    const payload = w.buffered();

    var rand16: [16]u8 = undefined;
    sys.randomHex16(io, &rand16);
    var tmp_buf: [tmp_file_name_bytes]u8 = undefined;
    const tmp_name = std.mem.print(&tmp_buf, "{s}-{s}.ack.tmp", .{ ack.msg_id, &rand16 }) catch unreachable;
    var tmp_created = false;
    errdefer if (tmp_created) sys.unlinkAt(tmp_dir, tmp_name);
    {
        const f = try sys.createExclusiveAt(tmp_dir, tmp_name, false, 0o600);
        tmp_created = true;
        defer f.close(io);
        try sys.writeAll(f, payload);
        try sys.syncFile(f);
    }
    var ack_buf: [ack_file_name_bytes]u8 = undefined;
    const ack_name = formatAckName(&ack_buf, ack.msg_id) orelse return error.Invalid;
    sys.renameNoReplaceAt(tmp_dir, tmp_name, ack_dir, ack_name) catch |err| switch (err) {
        error.PathAlreadyExists => {
            sys.unlinkAt(tmp_dir, tmp_name);
            return .already_exists;
        },
        else => return err,
    };
    tmp_created = false;
    try sys.trySyncDir(ack_dir);
    try sys.trySyncDir(tmp_dir);
    return .written;
}

/// Validates and publishes `msg` into `to_id`'s `new/` queue while holding an
/// exclusive lock on `.retire.lock` across deduplication, quota checks, and
/// publish. `effective_sent_ms` starts at `now_ms` and advances to the largest
/// pending `new/` timestamp within `now_ms +| max_clock_skew_ms` (ignoring
/// extreme future outliers such as `i64::MAX`) before serializing the published
/// JSON so the filename prefix and JSON `sent_ms` always match.
pub fn enqueue(io: Io, scope_dir: Io.Dir, msg: SpoolMessage, now_ms: i64) !EnqueueResult {
    var stamped = msg;
    stamped.sent_ms = now_ms;
    var payload_buf: [max_message_bytes]u8 = undefined;
    var payload = try encodeMessageFixed(stamped, &payload_buf);

    var inbox_root = try sys.openOrCreatePrivateDirAt(scope_dir, inbox_dir_name);
    defer inbox_root.close(io);
    const retire_lock = try sys.openOrCreateRegularAt(inbox_root, retire_lock_name, 0o600);
    defer retire_lock.close(io);
    switch (try sys.tryLock(retire_lock, true)) {
        .acquired => {},
        .busy => return error.Busy,
        .unsupported => return error.FileLocksUnsupported,
    }
    if (!sys.stillAt(inbox_root, retire_lock, retire_lock_name)) return error.Busy;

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

    if (ackExists(ack_dir, stamped.msg_id)) return .duplicate;

    var sender_hex: [16]u8 = undefined;
    senderHash16(stamped.from_id, &sender_hex);
    var total_pending: usize = 0;
    var sender_pending: usize = 0;
    var total_bytes: u64 = 0;
    const max_allowed_sent_ms = now_ms +| max_clock_skew_ms;
    var effective_sent_ms: i64 = now_ms;
    var it = new_dir.iterate();
    while (try it.next(io)) |entry| {
        const parsed = parseFileName(entry.name) orelse continue;
        if (std.mem.eql(u8, &parsed.msg_id, stamped.msg_id)) return .duplicate;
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
    // Re-check `ack/` in case a concurrent drain acked and unlinked `msg_id`.
    if (ackExists(ack_dir, stamped.msg_id)) return .duplicate;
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
    const tmp_name = std.mem.print(&tmp_buf, "{s}-{s}.tmp", .{ stamped.msg_id, &rand16 }) catch unreachable;
    var tmp_created = false;
    errdefer if (tmp_created) sys.unlinkAt(tmp_dir, tmp_name);
    {
        const f = try sys.createExclusiveAt(tmp_dir, tmp_name, false, 0o600);
        tmp_created = true;
        defer f.close(io);
        try sys.writeAll(f, payload);
        try sys.syncFile(f);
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
    if (ackExists(ack_dir, stamped.msg_id)) {
        sys.unlinkAt(new_dir, final_name);
        try sys.trySyncDir(new_dir);
        try sys.trySyncDir(tmp_dir);
        return .duplicate;
    }
    try sys.trySyncDir(new_dir);
    try sys.trySyncDir(tmp_dir);
    return .queued;
}

fn dirHasSpoolEntries(io: Io, dir: Io.Dir) bool {
    var it = dir.iterate();
    while (true) {
        const entry = (it.next(io) catch return true) orelse break;
        if (parseFileName(entry.name) != null) return true;
    }
    return false;
}

/// Retires an empty, unlocked inbox by moving it atomically into `.gc/` while
/// holding `.retire.lock` and `drain.lock`, closing all inbox descriptors
/// before deleting the `.gc/` staging directory. Returns `false` if busy,
/// missing, or still holding unread `new/` messages.
fn retireInbox(io: Io, scope_dir: Io.Dir, session_id: []const u8) !bool {
    if (!validSessionId(session_id)) return error.InvalidId;
    var inbox_root = sys.openPrivateDirAt(scope_dir, inbox_dir_name) catch |err| return if (err == error.FileNotFound) false else err;
    defer inbox_root.close(io);
    const retire_lock = try sys.openOrCreateRegularAt(inbox_root, retire_lock_name, 0o600);
    defer retire_lock.close(io);
    switch (try sys.tryLock(retire_lock, true)) {
        .acquired => {},
        .busy => return false,
        .unsupported => return error.FileLocksUnsupported,
    }
    if (!sys.stillAt(inbox_root, retire_lock, retire_lock_name)) return false;

    var hash_buf: [inbox_hash_bytes]u8 = undefined;
    const hash_name = inboxDirHash(session_id, &hash_buf);
    var gc_name_buf: [inbox_hash_bytes + 1 + 16]u8 = undefined;
    var gc_name: []const u8 = "";
    var gc_dir = try sys.openOrCreatePrivateDirAt(scope_dir, gc_dir_name);
    defer gc_dir.close(io);
    {
        var inbox = sys.openPrivateDirAt(inbox_root, hash_name) catch |err| return if (err == error.FileNotFound) false else err;
        defer inbox.close(io);
        var lock = (try InboxLock.acquire(io, inbox_root, inbox, hash_name)) orelse return false;
        defer lock.release(io);
        if (sys.openPrivateDirAt(inbox, new_dir_name)) |new_dir| {
            defer new_dir.close(io);
            if (dirHasSpoolEntries(io, new_dir)) return false;
        } else |err| switch (err) {
            error.FileNotFound => {},
            else => return false,
        }
        var rand16: [16]u8 = undefined;
        sys.randomHex16(io, &rand16);
        gc_name = std.mem.print(&gc_name_buf, "{s}.{s}", .{ hash_name, &rand16 }) catch unreachable;
        try sys.renameAt(inbox_root, hash_name, gc_dir, gc_name);
        // Sync the two modified parent directories (`inbox/` and `.gc/`), not `scope_dir`.
        try sys.trySyncDir(inbox_root);
        try sys.trySyncDir(gc_dir);
    }
    // `lock` and `inbox` are now closed before removing the retired tree.
    gc_dir.deleteTree(io, gc_name) catch {
        // Best-effort cleanup; `sweepGc` reclaims leftover `.gc/` trees after `gc_ttl_ns`.
    };
    return true;
}

fn sweepDirByTtl(io: Io, dir: Io.Dir, now_ns: i128, ttl_ns: i128) void {
    var it = dir.iterate();
    var scanned: usize = 0;
    while (it.next(io) catch null) |entry| {
        if (scanned == max_scan_entries) break;
        scanned += 1;
        const info = sys.statAtNoFollow(dir.handle, entry.name) catch continue;
        if (!sys.isRegularOwnedSingleLink(info)) continue;
        const stamp_ns = @max(info.mtime_ns, info.ctime_ns);
        if (now_ns -| stamp_ns < ttl_ns) continue;
        sys.unlinkAt(dir, entry.name);
    }
}

fn hasInboxTwin(io: Io, new_dir: ?Io.Dir, ack_dir: ?Io.Dir, tmp_name: []const u8, dev: u64, ino: u64) bool {
    const prefix_len = msg_id_bytes + 1 + 16;
    if (tmp_name.len <= prefix_len or tmp_name[msg_id_bytes] != '-') return false;
    const msg_id = tmp_name[0..msg_id_bytes];
    if (!validMsgId(msg_id) or !sys.validHexLower(tmp_name[msg_id_bytes + 1 .. prefix_len])) return false;
    const suffix = tmp_name[prefix_len..];
    if (std.mem.eql(u8, suffix, ".ack.tmp")) {
        const ad = ack_dir orelse return false;
        var ack_buf: [ack_file_name_bytes]u8 = undefined;
        const ack_name = formatAckName(&ack_buf, msg_id) orelse return false;
        const twin = sys.statAtNoFollow(ad.handle, ack_name) catch return false;
        return twin.dev == dev and twin.ino == ino;
    }
    if (std.mem.eql(u8, suffix, ".tmp")) {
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

fn isReclaimableTmpEntry(io: Io, info: sys.FileInfo, new_dir: ?Io.Dir, ack_dir: ?Io.Dir, name: []const u8) bool {
    // Reclaim `nlink == 2` staging orphans only when their twin lives in this
    // inbox's `new/` or `ack/` (crashed `hardLinkAt` fallback).
    return sys.isRegularOwnedSingleLink(info) or
        (info.nlink == 2 and sys.isRegularOwned(info) and hasInboxTwin(io, new_dir, ack_dir, name, info.dev, info.ino));
}

fn sweepTmpDir(io: Io, tmp_dir: Io.Dir, new_dir: ?Io.Dir, ack_dir: Io.Dir, now_ns: i128) void {
    var it = tmp_dir.iterate();
    var scanned: usize = 0;
    while (it.next(io) catch null) |entry| {
        if (scanned == max_scan_entries) break;
        scanned += 1;
        const info = sys.statAtNoFollow(tmp_dir.handle, entry.name) catch continue;
        const stamp_ns = @max(info.mtime_ns, info.ctime_ns);
        if (now_ns -| stamp_ns < tmp_ttl_ns) continue;
        if (isReclaimableTmpEntry(io, info, new_dir, ack_dir, entry.name)) {
            sys.unlinkAt(tmp_dir, entry.name);
        }
    }
}

fn sweepLockedInbox(io: Io, tmp_dir: Io.Dir, new_dir_opt: ?Io.Dir, ack_dir: Io.Dir, now_ms: i64, now_ns: i128) void {
    sweepTmpDir(io, tmp_dir, new_dir_opt, ack_dir, now_ns);
    sweepDirByTtl(io, ack_dir, now_ns, ack_ttl_ns);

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
            _ = writeAckOnce(io, tmp_dir, ack_dir, .{
                .msg_id = &parsed.msg_id,
                .status = .expired,
                .reason = "ttl_expired",
                .at_ms = now_ms,
            }) catch continue;
            sys.unlinkAt(new_dir, entry.name);
        }
    }
}

/// Expires stale `tmp/`, `ack/`, and `new/` (only while holding `InboxLock`,
/// writing an `.expired` ack first) entries for `session_id`, plus decoupled
/// bounded `.gc/` cleanup. Sweeps `ack/` before expiring `new/` so newly
/// emitted `.expired` acks survive at least until the next sweep.
fn sweepExpired(io: Io, scope_dir: Io.Dir, session_id: []const u8, now_ms: i64) void {
    const now_ns = @as(i128, now_ms) * std.time.ns_per_ms;
    sweepGc(io, scope_dir, now_ns);
    if (!validSessionId(session_id)) return;
    var inbox_root = sys.openPrivateDirAt(scope_dir, inbox_dir_name) catch return;
    defer inbox_root.close(io);
    var hash_buf: [inbox_hash_bytes]u8 = undefined;
    const hash_name = inboxDirHash(session_id, &hash_buf);
    var inbox = sys.openPrivateDirAt(inbox_root, hash_name) catch return;
    defer inbox.close(io);
    var lock = (InboxLock.acquire(io, inbox_root, inbox, hash_name) catch null) orelse return;
    defer lock.release(io);

    const tmp_dir = sys.openPrivateDirAt(inbox, tmp_dir_name) catch return;
    defer tmp_dir.close(io);
    const ack_dir = sys.openPrivateDirAt(inbox, ack_dir_name) catch return;
    defer ack_dir.close(io);
    const new_dir_opt: ?Io.Dir = sys.openPrivateDirAt(inbox, new_dir_name) catch null;
    defer if (new_dir_opt) |d| d.close(io);

    sweepLockedInbox(io, tmp_dir, new_dir_opt, ack_dir, now_ms, now_ns);
}

fn sweepGc(io: Io, scope_dir: Io.Dir, now_ns: i128) void {
    var gc_dir = sys.openPrivateDirAt(scope_dir, gc_dir_name) catch return;
    defer gc_dir.close(io);
    var it = gc_dir.iterate();
    var scanned: usize = 0;
    while (it.next(io) catch null) |entry| {
        if (scanned == max_scan_entries) break;
        scanned += 1;
        const info = sys.statAtNoFollow(gc_dir.handle, entry.name) catch continue;
        if (now_ns -| @max(info.mtime_ns, info.ctime_ns) < gc_ttl_ns) continue;
        gc_dir.deleteTree(io, entry.name) catch {
            // Best-effort GC cleanup; retry on next sweep.
        };
    }
}

const AuditResult = struct {
    bad_permissions: usize = 0,
    orphans: usize = 0,
    removed: usize = 0,
};

/// Counts (and when `repair` is true, removes) owned orphan entries in
/// `<scope_dir>/inbox/<hash64>/tmp/` and `<scope_dir>/.gc/`. Never creates
/// directories, never counts or deletes unread `new/` messages, and never
/// unlinks `drain.lock` or `.retire.lock` in place.
pub fn auditOrRepairScope(io: Io, scope_dir: Io.Dir, repair: bool) AuditResult {
    var result: AuditResult = .{};
    if (comptime !sys.supported) return result;
    auditInboxRoot(io, scope_dir, repair, &result);
    auditGcDir(io, scope_dir, repair, &result);
    return result;
}

fn auditInboxRoot(io: Io, scope_dir: Io.Dir, repair: bool, result: *AuditResult) void {
    const inbox_entry = switch (sys.inspectDirAt(scope_dir, inbox_dir_name)) {
        .dir => |d| d,
        .unsafe => {
            result.bad_permissions += 1;
            return;
        },
        .missing, .other => return,
    };
    const inbox_root = inbox_entry.dir;
    defer inbox_root.close(io);
    if (inbox_entry.writable) result.bad_permissions += 1;

    var root_repair = repair and !inbox_entry.writable;
    var retire_lock: ?Io.File = null;
    defer if (retire_lock) |f| f.close(io);
    if (root_repair) {
        if (sys.openRegularAt(inbox_root, retire_lock_name, true)) |f| {
            const state = sys.tryLock(f, true) catch .unsupported;
            if (state == .acquired) {
                retire_lock = f;
            } else {
                f.close(io);
                root_repair = false;
            }
        } else |err| switch (err) {
            error.FileNotFound => {},
            else => root_repair = false,
        }
    }

    var it = inbox_root.iterate();
    var scanned: usize = 0;
    while (it.next(io) catch null) |entry| {
        if (scanned == max_scan_entries) break;
        scanned += 1;
        if (entry.name.len != inbox_hash_bytes or !sys.validHexLower(entry.name)) continue;
        auditInboxEntry(io, inbox_root, entry.name, root_repair, result);
    }
}

fn auditInboxEntry(io: Io, inbox_root: Io.Dir, hash_name: []const u8, repair: bool, result: *AuditResult) void {
    const inbox_entry = switch (sys.inspectDirAt(inbox_root, hash_name)) {
        .dir => |d| d,
        .unsafe => {
            result.bad_permissions += 1;
            return;
        },
        .missing, .other => return,
    };
    const inbox = inbox_entry.dir;
    defer inbox.close(io);
    if (inbox_entry.writable) result.bad_permissions += 1;

    const tmp_entry = switch (sys.inspectDirAt(inbox, tmp_dir_name)) {
        .dir => |d| d,
        .unsafe => {
            result.bad_permissions += 1;
            return;
        },
        .missing, .other => return,
    };
    const tmp_dir = tmp_entry.dir;
    defer tmp_dir.close(io);
    if (tmp_entry.writable) result.bad_permissions += 1;

    var inbox_repair = repair and !inbox_entry.writable and !tmp_entry.writable;
    var drain_lock: ?Io.File = null;
    defer if (drain_lock) |f| f.close(io);
    if (inbox_repair) {
        // Acquire an existing `drain.lock` without creating or unlinking it,
        // so an active drain writing `.ack.tmp` is never raced.
        if (sys.openRegularAt(inbox, drain_lock_name, true)) |f| {
            const state = sys.tryLock(f, true) catch .unsupported;
            if (state == .acquired) {
                drain_lock = f;
            } else {
                f.close(io);
                inbox_repair = false;
            }
        } else |err| switch (err) {
            error.FileNotFound => {},
            else => inbox_repair = false,
        }
    }

    const new_dir: ?Io.Dir = sys.openPrivateDirAt(inbox, new_dir_name) catch null;
    defer if (new_dir) |d| d.close(io);
    const ack_dir: ?Io.Dir = sys.openPrivateDirAt(inbox, ack_dir_name) catch null;
    defer if (ack_dir) |d| d.close(io);

    var it = tmp_dir.iterate();
    var scanned: usize = 0;
    while (it.next(io) catch null) |entry| {
        if (scanned == max_scan_entries) break;
        scanned += 1;
        const info = sys.statAtNoFollow(tmp_dir.handle, entry.name) catch continue;
        if (!isReclaimableTmpEntry(io, info, new_dir, ack_dir, entry.name)) continue;
        result.orphans += 1;
        if (inbox_repair and sys.tryUnlinkAt(tmp_dir, entry.name)) {
            result.removed += 1;
        }
    }
}

fn auditGcDir(io: Io, scope_dir: Io.Dir, repair: bool, result: *AuditResult) void {
    const gc_entry = switch (sys.inspectDirAt(scope_dir, gc_dir_name)) {
        .dir => |d| d,
        .unsafe => {
            result.bad_permissions += 1;
            return;
        },
        .missing, .other => return,
    };
    const gc_dir = gc_entry.dir;
    defer gc_dir.close(io);
    if (gc_entry.writable) result.bad_permissions += 1;
    const gc_repair = repair and !gc_entry.writable;

    var it = gc_dir.iterate();
    var scanned: usize = 0;
    while (it.next(io) catch null) |entry| {
        if (scanned == max_scan_entries) break;
        scanned += 1;
        const info = sys.statAtNoFollow(gc_dir.handle, entry.name) catch continue;
        if (sys.isRegularOwnedSingleLink(info) or sys.isSymlinkOwned(info)) {
            result.orphans += 1;
            if (gc_repair and sys.tryUnlinkAt(gc_dir, entry.name)) {
                result.removed += 1;
            }
        } else if (sys.isDirOwned(info)) {
            result.orphans += 1;
            if ((info.mode & 0o022) != 0) {
                result.bad_permissions += 1;
                continue;
            }
            if (gc_repair) {
                var deleted = true;
                gc_dir.deleteTree(io, entry.name) catch {
                    // Best-effort GC cleanup; retry on next fix (R3.1).
                    deleted = false;
                };
                if (deleted) result.removed += 1;
            }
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
    const tmp_name = std.mem.print(&tmp_buf, "watches-{s}.tmp", .{&rand16}) catch unreachable;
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
            scanner.skipValue() catch return count;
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
                    scanner.skipValue() catch return error.Invalid;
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
                    scanner.skipValue() catch return error.Invalid;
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
                    scanner.skipValue() catch return error.Invalid;
                } else {
                    seen_expires = true;
                    if (try readJsonInt64(scanner)) |v| {
                        expires_ms = v;
                    } else {
                        valid = false;
                    }
                }
            } else {
                scanner.skipValue() catch return error.Invalid;
            }
        } else {
            scanner.skipValue() catch return error.Invalid;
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

test "spool enqueue dedupes, enforces 8 per sender, rejects non-empty retire, and sweeps safely" {
    if (comptime !sys.supported) return error.SkipZigTest;
    const io = testing.io;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    const m0 = "00000000000000000000000000000001";
    try testing.expectEqual(EnqueueResult.queued, try enqueue(io, tmp.dir, sampleMsg(m0), 1_000));
    try testing.expectEqual(EnqueueResult.duplicate, try enqueue(io, tmp.dir, sampleMsg(m0), 1_001));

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

    // Retiring refuses while unread messages remain in `new/`.
    try testing.expect(!(try retireInbox(io, tmp.dir, "target-b")));

    // After unlinking unread messages, retire respects `drain.lock` then succeeds.
    var hash_buf: [inbox_hash_bytes]u8 = undefined;
    const hash_name = inboxDirHash("target-b", &hash_buf);
    var inbox_root = try sys.openPrivateDirAt(tmp.dir, inbox_dir_name);
    defer inbox_root.close(io);
    {
        var inbox = try sys.openPrivateDirAt(inbox_root, hash_name);
        defer inbox.close(io);
        var new_dir = try sys.openPrivateDirAt(inbox, new_dir_name);
        defer new_dir.close(io);
        var it = new_dir.iterate();
        while (try it.next(io)) |entry| sys.unlinkAt(new_dir, entry.name);
        var lock = (try InboxLock.acquire(io, inbox_root, inbox, hash_name)).?;
        try testing.expect(!(try retireInbox(io, tmp.dir, "target-b")));
        lock.release(io);
    }
    try testing.expect(try retireInbox(io, tmp.dir, "target-b"));
    try testing.expect(pollInboxStamp(io, tmp.dir, "target-b") == null);

    sweepExpired(io, tmp.dir, "missing", 9_999_999);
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
    try testing.expect(!session.hasAck(m2));
    try testing.expectEqual(AckWriteResult.written, try session.ackAndUnlink(io, entries[0].name(), .{
        .msg_id = m2,
        .status = .delivered,
        .seq = 7,
        .at_ms = 5_000,
    }));
    try testing.expect(session.hasAck(m2));
    try testing.expectError(error.FileNotFound, sys.statAtNoFollow(session.new_dir.handle, entries[0].name()));

    try writeRawSpoolFile(io, session.new_dir, entries[0].name(), "dup");
    try testing.expectEqual(AckWriteResult.already_exists, try session.ackAndUnlink(io, entries[0].name(), .{
        .msg_id = m2,
        .status = .rejected,
        .reason = "invalid",
        .at_ms = 6_000,
    }));
    try testing.expectError(error.FileNotFound, sys.statAtNoFollow(session.new_dir.handle, entries[0].name()));
    const ack_file = try sys.openRegularAt(session.ack_dir, m2 ++ ".json", false);
    defer ack_file.close(io);
    var ack_raw: [max_ack_bytes + 1]u8 = undefined;
    const saved_ack = try decodeAck(arena, try sys.readFileLimited(ack_file, &ack_raw, max_ack_bytes));
    try testing.expectEqual(AckStatus.delivered, saved_ack.status);
    try testing.expectEqual(@as(?u64, 7), saved_ack.seq);

    // unlinkDuplicate removes the file without creating an ack.
    session.unlinkDuplicate(entries[1].name());
    try testing.expect(!session.hasAck(m1));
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
    try testing.expect(session.hasAck(m3));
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

test "spool strict codec, encodeMessage cap, filename guards, skew clamp, and twin sweep" {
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

    // encodeMessage enforces max_message_bytes even on an allocating writer.
    const big_body: [max_message_bytes]u8 = @splat('a');
    var big = sampleMsg(fuzz_msg_id);
    big.body = &big_body;
    var alloc_out: Io.Writer.Allocating = .init(testing.allocator);
    defer alloc_out.deinit();
    try testing.expectError(error.MessageTooLarge, encodeMessage(big, &alloc_out.writer));
    try testing.expectEqual(@as(usize, 0), alloc_out.written().len);

    // formatFileName, formatAckName, and parseFileName enforce msg_id and i64 timestamp bounds.
    var fbuf: [file_name_bytes]u8 = undefined;
    var abuf: [ack_file_name_bytes]u8 = undefined;
    const sh: [16]u8 = "fedcba9876543210".*;
    try testing.expect(formatFileName(&fbuf, 0, "short", &sh) == null);
    try testing.expect(formatFileName(&fbuf, 0, fuzz_msg_id ++ "0", &sh) == null);
    try testing.expect(formatFileName(&fbuf, 0, "0123456789ABCDEF0123456789abcdef", &sh) == null);
    try testing.expect(formatFileName(&fbuf, -1, fuzz_msg_id, &sh) == null);
    try testing.expect(formatFileName(&fbuf, std.math.minInt(i64), fuzz_msg_id, &sh) == null);
    try testing.expect(formatAckName(&abuf, "short") == null);
    try testing.expect(formatAckName(&abuf, fuzz_msg_id ++ "0") == null);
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

    {
        const dirs = try openInboxDirs(io, tmp.dir, "target-b");
        defer dirs.close(io);
        try testing.expect(!ackExists(dirs.ack, "short"));

        var raw: [max_message_bytes + 1]u8 = undefined;
        const f2 = try sys.openRegularAt(dirs.new, m2_name, false);
        defer f2.close(io);
        try testing.expectEqual(@as(i64, 1_000), (try decodeMessage(a, try sys.readFileLimited(f2, &raw, max_message_bytes))).sent_ms);
        const f4 = try sys.openRegularAt(dirs.new, m4_name, false);
        defer f4.close(io);
        try testing.expectEqual(@as(i64, 1_500), (try decodeMessage(a, try sys.readFileLimited(f4, &raw, max_message_bytes))).sent_ms);

        // Simulate crashed hardLinkAt fallback twins plus an unrelated external hard link.
        try testing.expectEqual(AckWriteResult.written, try writeAckOnce(io, dirs.tmp, dirs.ack, .{ .msg_id = m_old, .status = .delivered, .at_ms = 1_000 }));
        const old_ack_name = formatAckName(&abuf, m_old).?;
        try dirs.new.hardLink(m1_name, dirs.tmp, m1 ++ "-0123456789abcdef.tmp", io, .{ .follow_symlinks = false });
        try dirs.ack.hardLink(old_ack_name, dirs.tmp, m_old ++ "-0123456789abcdef.ack.tmp", io, .{ .follow_symlinks = false });
        const ext = try sys.createExclusiveAt(tmp.dir, "outside", false, 0o600);
        ext.close(io);
        try tmp.dir.hardLink("outside", dirs.tmp, "000000000000000000000000000000aa-0123456789abcdef.tmp", io, .{ .follow_symlinks = false });
    }

    const future_ms = Io.Clock.real.now(io).toMilliseconds() +| (25 * std.time.ms_per_hour);
    sweepExpired(io, tmp.dir, "target-b", future_ms);
    {
        const dirs = try openInboxDirs(io, tmp.dir, "target-b");
        defer dirs.close(io);
        try testing.expect(!ackExists(dirs.ack, m_old));
        try testing.expect(ackExists(dirs.ack, m1));
        try testing.expectError(error.FileNotFound, sys.statAtNoFollow(dirs.tmp.handle, m1 ++ "-0123456789abcdef.tmp"));
        try testing.expectError(error.FileNotFound, sys.statAtNoFollow(dirs.tmp.handle, m_old ++ "-0123456789abcdef.ack.tmp"));
        _ = try sys.statAtNoFollow(dirs.tmp.handle, "000000000000000000000000000000aa-0123456789abcdef.tmp");
    }
    try testing.expect(try retireInbox(io, tmp.dir, "target-b"));
}

const spool_fuzz_buffer_bytes = max_message_bytes + 1;
const ack_fuzz_buffer_bytes = max_ack_bytes + 1;
const spool_filename_fuzz_buffer_bytes = contact.max_host_bytes + 1;
// `{"version":1,"msg_id":"<32>","status":"delivered","reason":"<32>","seq":<20>,"at_ms":<19>}`
const max_encoded_ack_bytes = 177;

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
    var w: Io.Writer = .fixed(&out);
    try encodeMessage(msg, &w);
    const encoded = w.buffered();
    try testing.expect(encoded.len <= len);
    try testing.expect(std.unicode.utf8ValidateSlice(encoded));
    const decoded = try decodeMessage(arena.allocator(), encoded);
    try testing.expectEqualDeep(msg, decoded);

    var out2: [max_message_bytes]u8 = undefined;
    var w2: Io.Writer = .fixed(&out2);
    try encodeMessage(decoded, &w2);
    try fuzz_seed.expectEqualEscaped(encoded, w2.buffered());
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

    var ack_name_buf: [ack_file_name_bytes]u8 = undefined;
    const ack_name = formatAckName(&ack_name_buf, ack.msg_id) orelse return error.TestUnexpectedResult;
    try testing.expectEqual(@as(usize, ack_file_name_bytes), ack_name.len);
    try fuzz_seed.expectEqualEscaped(ack.msg_id, ack_name[0..msg_id_bytes]);
    try testing.expectEqualStrings(".json", ack_name[msg_id_bytes..]);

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
    try testing.expectEqual(validMsgId(bytes), formatAckName(&raw_ack_buf, bytes) != null);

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
    const ack_name = formatAckName(&ack_buf, derived_msg_id) orelse return error.TestUnexpectedResult;
    try testing.expectEqual(@as(usize, ack_file_name_bytes), ack_name.len);
    try fuzz_seed.expectEqualEscaped(derived_msg_id, ack_name[0..msg_id_bytes]);
    try testing.expectEqualStrings(".json", ack_name[msg_id_bytes..]);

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
            "{\"version\":1,\"msg_id\":\"" ++ fuzz_msg_id ++ "\",\"status\":\"delivered\",\"reason\":\"" ++ fuzzRepeat("a", max_reason_bytes) ++ "\",\"seq\":18446744073709551615,\"at_ms\":9223372036854775807}",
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
};

const SpoolTargetModel = struct {
    exists: bool = false,
    stray_tmp: bool = false,
    pending: [spool_state_msg_ids.len]?SpoolPendingModel = @splat(null),
    acks: [spool_state_msg_ids.len]?SpoolAckModel = @splat(null),
    last_stamp: ?DirStamp = null,
    held_lock: ?InboxLock = null,

    fn totalPending(self: *const SpoolTargetModel) usize {
        var n: usize = 0;
        for (self.pending) |entry| {
            if (entry != null) n += 1;
        }
        return n;
    }

    fn senderPending(self: *const SpoolTargetModel, sender: usize) usize {
        var n: usize = 0;
        for (self.pending) |entry| {
            if (entry) |p| {
                if (@as(usize, p.sender) == sender) n += 1;
            }
        }
        return n;
    }

    fn maxPendingSentMs(self: *const SpoolTargetModel, now_ms: i64) i64 {
        const max_allowed = now_ms +| max_clock_skew_ms;
        var best = now_ms;
        for (self.pending) |entry| {
            if (entry) |p| {
                const parsed = parseFileName(&p.file_name).?;
                if (parsed.sent_ms <= max_allowed and parsed.sent_ms > best) best = parsed.sent_ms;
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
    msg_id: []const u8,
    exp: SpoolAckModel,
) !void {
    var name_buf: [ack_file_name_bytes]u8 = undefined;
    const name = formatAckName(&name_buf, msg_id) orelse return error.TestUnexpectedResult;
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

        var seen_pending: [spool_state_msg_ids.len]bool = @splat(false);
        var new_it = dirs.new.iterate();
        while (try new_it.next(io)) |entry| {
            const parsed = parseFileName(entry.name) orelse return error.TestUnexpectedResult;
            const m = findMsgIndex(&parsed.msg_id) orelse return error.TestUnexpectedResult;
            try testing.expect(!seen_pending[m]);
            seen_pending[m] = true;
            const p = tm.pending[m] orelse return error.TestUnexpectedResult;
            try testing.expectEqualStrings(&p.file_name, entry.name);
            _ = arena_state.reset(.retain_capacity);
            try readAndExpectMessage(io, arena_state.allocator(), dirs.new, target, spool_state_msg_ids[m], p);
        }
        for (tm.pending, seen_pending) |p, seen| try testing.expectEqual(p != null, seen);

        var seen_acks: [spool_state_msg_ids.len]bool = @splat(false);
        var ack_it = dirs.ack.iterate();
        while (try ack_it.next(io)) |entry| {
            if (entry.name.len != ack_file_name_bytes or !std.mem.eql(u8, entry.name[msg_id_bytes..], ".json")) {
                return error.TestUnexpectedResult;
            }
            const m = findMsgIndex(entry.name[0..msg_id_bytes]) orelse return error.TestUnexpectedResult;
            try testing.expect(!seen_acks[m]);
            seen_acks[m] = true;
            const exp = tm.acks[m] orelse return error.TestUnexpectedResult;
            _ = arena_state.reset(.retain_capacity);
            try readAndExpectAck(io, arena_state.allocator(), dirs.ack, spool_state_msg_ids[m], exp);
        }
        for (tm.acks, seen_acks) |a, seen| try testing.expectEqual(a != null, seen);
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
        switch (smith.valueRangeAtMost(u8, 0, 6)) {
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
                const expected: EnqueueResult = if (tm.acks[m] != null or tm.pending[m] != null)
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
                    tm.pending[m] = .{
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
                        try testing.expect(!ackExists(dirs.ack, spool_state_overflow_msg_id));
                        try expectDirCount(io, dirs.tmp, @intFromBool(tm.stray_tmp));
                    }
                } else {
                    if (prev_stamp) |prev| try testing.expect(prev.eql(after));
                    tm.last_stamp = after;
                }
            },
            1 => {
                const t = smith.index(spool_state_targets.len);
                const m = smith.index(spool_state_msg_ids.len);
                const status_idx = smith.index(spool_state_statuses.len);
                const target = spool_state_targets[t];
                const tm = &targets[t];
                if (!tm.exists) continue;
                const dirs = try openInboxDirs(io, scope_dir, target);
                defer dirs.close(io);
                const ack: AckRecord = .{
                    .msg_id = spool_state_msg_ids[m],
                    .status = spool_state_statuses[status_idx],
                    .reason = spool_state_reasons[(step + status_idx) % spool_state_reasons.len],
                    .seq = if ((step & 2) != 0) @as(u64, step) else null,
                    .at_ms = logical_ms,
                };
                const res = try writeAckOnce(io, dirs.tmp, dirs.ack, ack);
                if (tm.acks[m] == null) {
                    try testing.expectEqual(AckWriteResult.written, res);
                    tm.acks[m] = .{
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
                try readAndExpectAck(io, arena_state.allocator(), dirs.ack, spool_state_msg_ids[m], tm.acks[m].?);
                const after = pollInboxStamp(io, scope_dir, target) orelse return error.TestUnexpectedResult;
                try testing.expect(tm.last_stamp.?.eql(after));
            },
            2 => {
                const t = smith.index(spool_state_targets.len);
                const m = smith.index(spool_state_msg_ids.len);
                const write_ack_first = smith.value(bool);
                const target = spool_state_targets[t];
                const tm = &targets[t];
                const p = tm.pending[m] orelse continue;
                const dirs = try openInboxDirs(io, scope_dir, target);
                defer dirs.close(io);
                _ = arena_state.reset(.retain_capacity);
                try readAndExpectMessage(io, arena_state.allocator(), dirs.new, target, spool_state_msg_ids[m], p);
                if (write_ack_first) {
                    const ack: AckRecord = .{
                        .msg_id = spool_state_msg_ids[m],
                        .status = .delivered,
                        .reason = null,
                        .seq = @as(u64, step),
                        .at_ms = logical_ms,
                    };
                    const res = try writeAckOnce(io, dirs.tmp, dirs.ack, ack);
                    if (tm.acks[m] == null) {
                        try testing.expectEqual(AckWriteResult.written, res);
                        tm.acks[m] = .{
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
                    try readAndExpectAck(io, arena_state.allocator(), dirs.ack, spool_state_msg_ids[m], tm.acks[m].?);
                }
                sys.unlinkAt(dirs.new, &p.file_name);
                tm.pending[m] = null;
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
            5 => {
                const t = smith.index(spool_state_targets.len);
                const target = spool_state_targets[t];
                const tm = &targets[t];
                const should_retire = tm.exists and tm.held_lock == null and tm.totalPending() == 0;
                const retired = try retireInbox(io, scope_dir, target);
                try testing.expectEqual(should_retire, retired);
                if (retired) {
                    tm.* = .{};
                    try testing.expect(pollInboxStamp(io, scope_dir, target) == null);
                    const gc_dir = try sys.openPrivateDirAt(scope_dir, gc_dir_name);
                    defer gc_dir.close(io);
                    try expectDirCount(io, gc_dir, 0);
                } else if (tm.exists) {
                    const after = pollInboxStamp(io, scope_dir, target) orelse return error.TestUnexpectedResult;
                    try testing.expect(tm.last_stamp.?.eql(after));
                }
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
                sweepExpired(io, scope_dir, target, sweep_ms);
                if (!tm.exists) {
                    try testing.expect(pollInboxStamp(io, scope_dir, target) == null);
                } else if (tm.held_lock != null or time_mode < 2) {
                    const after = pollInboxStamp(io, scope_dir, target) orelse return error.TestUnexpectedResult;
                    try testing.expect(tm.last_stamp.?.eql(after));
                } else if (time_mode == 2) {
                    tm.stray_tmp = false;
                    const after = pollInboxStamp(io, scope_dir, target) orelse return error.TestUnexpectedResult;
                    try testing.expect(tm.last_stamp.?.eql(after));
                    const dirs = try openInboxDirs(io, scope_dir, target);
                    defer dirs.close(io);
                    try expectDirCount(io, dirs.tmp, 0);
                } else {
                    // Existing acks age out first; newly expired messages retain their expired ack.
                    tm.stray_tmp = false;
                    tm.acks = @splat(null);
                    for (&tm.pending, &tm.acks) |*slot, *ack_slot| {
                        if (slot.* != null) {
                            ack_slot.* = .{
                                .status = .expired,
                                .reason = "ttl_expired",
                                .seq = null,
                                .at_ms = sweep_ms,
                            };
                            slot.* = null;
                        }
                    }
                    tm.last_stamp = pollInboxStamp(io, scope_dir, target) orelse return error.TestUnexpectedResult;
                }
            },
        }
    }

    try verifySpoolModel(io, &arena_state, scope_dir, &targets);
}

test "matchPendingBody distinguishes matching, mismatched, and missing pending messages" {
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

    try testing.expectEqual(PendingBodyMatch.not_found, try matchPendingBody(arena, io, dirs.scope, "recv-1", msg_id, .cli, "hello"));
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
    try testing.expectEqual(PendingBodyMatch.match, try matchPendingBody(arena, io, dirs.scope, "recv-1", msg_id, .cli, "hello"));
    try testing.expectEqual(PendingBodyMatch.mismatch, try matchPendingBody(arena, io, dirs.scope, "recv-1", msg_id, .cli, "different"));
    try testing.expectEqual(PendingBodyMatch.mismatch, try matchPendingBody(arena, io, dirs.scope, "recv-1", msg_id, .intercom, "hello"));
}

test "Intercom spool operations preserve queue caps, write-once acks, stamps, and retirement on fuzzed sequences" {
    if (comptime !sys.supported) return error.SkipZigTest;
    const fuzz_seed = @import("fuzz_seed");
    const ctx: SpoolStateContext = .{ .strict_stamp = probeStrictStamp(testing.io) };
    const seeds = [_][]const u8{
        // Enqueue, duplicate with skew, poll, invalid clock, write-once ack, drain, ack dedupe, retire.
        comptime fuzz_seed.sequence(.{ 10, 0, 0, 0, 0, 0, 0, 0, 1, 0, 2, 3, 0, 0, 0, 0, 1, 3, 1, 0, 0, 0, 1, 0, 0, 2, 2, 0, 0, 1, 0, 0, 0, 0, 1, 5, 0, 3, 0 }),
        // Fill sender-a to 8 pending messages (triggering the cap probe) and refuse non-empty retire.
        comptime fuzz_seed.sequence(.{ 9, 0, 0, 0, 0, 0, 0, 0, 0, 1, 0, 0, 0, 0, 2, 0, 0, 0, 0, 3, 0, 0, 0, 0, 4, 0, 0, 0, 0, 5, 0, 0, 0, 0, 6, 0, 0, 0, 0, 7, 0, 5, 0 }),
        // Exercise InboxLock across enqueue, stray tmp sweep, minInt sweep, retire refusal, and cleanup.
        comptime fuzz_seed.sequence(.{ 11, 0, 1, 1, 3, 0, 4, 1, 0, 1, 0, 4, 2, 6, 1, 2, 6, 1, 1, 2, 1, 3, 0, 2, 1, 4, 0, 5, 1, 4, 1, 6, 1, 2, 5, 1 }),
        // Expire a pending message at +25h and confirm its expired ack remains for deduplication.
        comptime fuzz_seed.sequence(.{ 5, 0, 0, 0, 0, 0, 6, 0, 0, 6, 0, 3, 0, 0, 0, 0, 0, 5, 0 }),
    };
    try fuzz_seed.expectSeedsReadWhole(ctx, fuzzSpoolState, &seeds);
    try std.testing.fuzz(ctx, fuzzSpoolState, .{
        .corpus = &(seeds ++ @import("fuzz_corpus").intercom_spool_state.*),
    });
}
