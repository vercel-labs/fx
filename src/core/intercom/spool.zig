//! Crash-safe filesystem spool for Intercom peer messages (zero direct
//! `std.c` imports; `std.os.linux` on Linux, `std.posix.system` on macOS).
//!
//! Layout under `<fx home>/intercom/v2/<scope>/` (scoped to the local boot +
//! PID namespace so shared homes with non-coherent `flock` cannot cross-retire
//! live inboxes):
//!   `inbox/.retire.lock`              (non-unlinked flock: SH enqueue, EX retire)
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

const max_message_bytes = 64 * 1024;
const max_ack_bytes = 1024;
const max_name_bytes = 128;
const max_reply_to_bytes = 128;
const max_reason_bytes = 32;
const max_hop: u8 = 16;
const msg_id_bytes = 32;
const inbox_hash_bytes = 64;
const file_name_bytes = 16 + 1 + 32 + 1 + 16 + 5; // 71
const ack_file_name_bytes = 32 + 5; // 37
const tmp_file_name_bytes = 32 + 1 + 16 + 8; // 57 (`<msg_id32>-<rand16>.ack.tmp`)

const max_total_pending = 32;
const max_sender_pending = 8;
const max_new_dir_bytes: u64 = 2 * 1024 * 1024;
const max_scan_entries = 256;

const tmp_ttl_ns: i128 = std.time.ns_per_hour;
const new_ttl_ns: i128 = 24 * std.time.ns_per_hour;
const ack_ttl_ns: i128 = 24 * std.time.ns_per_hour;
const gc_ttl_ns: i128 = 7 * 24 * std.time.ns_per_hour;

const SenderMode = enum {
    ask,
    auto,
    full_access,

    fn label(self: SenderMode) []const u8 {
        return switch (self) {
            .ask => "ask",
            .auto => "auto",
            .full_access => "full-access",
        };
    }

    fn parse(raw: []const u8) ?SenderMode {
        if (std.mem.eql(u8, raw, "ask")) return .ask;
        if (std.mem.eql(u8, raw, "auto")) return .auto;
        if (std.mem.eql(u8, raw, "full-access")) return .full_access;
        return null;
    }
};

const Source = enum { intercom, cli };

const SpoolMessage = struct {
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

const AckStatus = enum { delivered, denied, rejected, expired };

const AckRecord = struct {
    msg_id: []const u8,
    status: AckStatus,
    reason: ?[]const u8 = null,
    seq: ?u64 = null,
    at_ms: i64,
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

fn validMsgId(id: []const u8) bool {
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

fn validMessage(msg: SpoolMessage) bool {
    if (!validMsgId(msg.msg_id)) return false;
    const is_cli = msg.source == .cli;
    const from_is_cli = std.mem.eql(u8, msg.from_id, "cli");
    if (is_cli != from_is_cli) return false;
    if (!is_cli and !validSessionId(msg.from_id)) return false;
    if (!validSessionId(msg.to_id)) return false;
    if (std.mem.eql(u8, msg.from_id, msg.to_id)) return false;
    if (!validUtf8Text(msg.from_name, max_name_bytes, false)) return false;
    if (msg.sent_ms < 0 or msg.hop > max_hop) return false;
    if (msg.reply_to) |rt| if (!validUtf8Text(rt, max_reply_to_bytes, false)) return false;
    if (!validUtf8Text(msg.host, contact.max_host_bytes, false)) return false;
    if (!validUtf8Text(msg.body, max_message_bytes, true)) return false;
    return true;
}

fn validAck(ack: AckRecord) bool {
    if (!validMsgId(ack.msg_id)) return false;
    if (ack.at_ms < 0) return false;
    if (ack.reason) |r| if (!validReason(r)) return false;
    return true;
}

fn encodeMessage(msg: SpoolMessage, writer: *Io.Writer) (Io.Writer.Error || error{Invalid})!void {
    if (!validMessage(msg)) return error.Invalid;
    try std.json.Stringify.value(WireMessage{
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
    }, .{ .emit_null_optional_fields = false }, writer);
}

fn decodeMessage(arena: Allocator, bytes: []const u8) DecodeError!SpoolMessage {
    if (bytes.len > max_message_bytes or !std.unicode.utf8ValidateSlice(bytes)) return error.Invalid;
    try checkVersion(arena, bytes, max_message_bytes);
    const wire = std.json.parseFromSliceLeaky(WireMessage, arena, bytes, .{
        .ignore_unknown_fields = true,
        .max_value_len = max_message_bytes,
        .allocate = .alloc_always,
        .duplicate_field_behavior = .@"error",
    }) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else error.Invalid;
    const source = std.meta.stringToEnum(Source, wire.source) orelse return error.Invalid;
    const mode = SenderMode.parse(wire.from_mode) orelse return error.Invalid;
    const msg: SpoolMessage = .{
        .msg_id = wire.msg_id,
        .source = source,
        .from_id = wire.from_id,
        .from_name = wire.from_name,
        .from_mode = mode,
        .to_id = wire.to_id,
        .sent_ms = wire.sent_ms,
        .hop = wire.hop,
        .reply_to = wire.reply_to,
        .host = wire.host,
        .body = wire.body,
        .notify_when_idle = wire.notify_when_idle orelse false,
    };
    if (!validMessage(msg)) return error.Invalid;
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
    const wire = std.json.parseFromSliceLeaky(WireAck, arena, bytes, .{
        .ignore_unknown_fields = true,
        .max_value_len = max_ack_bytes,
        .allocate = .alloc_always,
        .duplicate_field_behavior = .@"error",
    }) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else error.Invalid;
    const status = std.meta.stringToEnum(AckStatus, wire.status) orelse return error.Invalid;
    const ack: AckRecord = .{
        .msg_id = wire.msg_id,
        .status = status,
        .reason = wire.reason,
        .seq = wire.seq,
        .at_ms = wire.at_ms,
    };
    if (!validAck(ack)) return error.Invalid;
    return ack;
}

fn checkVersion(arena: Allocator, bytes: []const u8, max_len: usize) DecodeError!void {
    const Versioned = struct { version: ?i64 = null };
    const head = std.json.parseFromSliceLeaky(Versioned, arena, bytes, .{
        .ignore_unknown_fields = true,
        .max_value_len = max_len,
        .duplicate_field_behavior = .@"error",
    }) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else error.Invalid;
    const found = head.version orelse return error.Invalid;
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

fn formatFileName(buf: *[file_name_bytes]u8, sent_ms: i64, msg_id: []const u8, sender_hex: *const [16]u8) []const u8 {
    const ts: u64 = @intCast(@max(sent_ms, 0));
    return std.mem.print(buf, "{x:0>16}-{s}-{s}.json", .{ ts, msg_id[0..msg_id_bytes], sender_hex }) catch unreachable;
}

const ParsedFileName = struct {
    sent_ms: u64,
    msg_id: [msg_id_bytes]u8,
    sender_hex: [16]u8,
};

fn parseFileName(name: []const u8) ?ParsedFileName {
    if (name.len != file_name_bytes) return null;
    if (name[16] != '-' or name[49] != '-' or !std.mem.eql(u8, name[66..71], ".json")) return null;
    if (!sys.validHexLower(name[0..16]) or !sys.validHexLower(name[17..49]) or !sys.validHexLower(name[50..66])) return null;
    const ts = std.fmt.parseUnsigned(u64, name[0..16], 16) catch return null;
    return .{
        .sent_ms = ts,
        .msg_id = name[17..49].*,
        .sender_hex = name[50..66].*,
    };
}

fn formatAckName(buf: *[ack_file_name_bytes]u8, msg_id: []const u8) []const u8 {
    return std.mem.print(buf, "{s}.json", .{msg_id[0..msg_id_bytes]}) catch unreachable;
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

const EnqueueResult = enum { queued, duplicate, queue_full };

const AckWriteResult = enum { written, already_exists };

fn ackExists(ack_dir: Io.Dir, msg_id: []const u8) bool {
    var name_buf: [ack_file_name_bytes]u8 = undefined;
    _ = sys.statAtNoFollow(ack_dir.handle, formatAckName(&name_buf, msg_id)) catch return false;
    return true;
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
    errdefer sys.unlinkAt(tmp_dir, tmp_name);
    {
        const f = try sys.createExclusiveAt(tmp_dir, tmp_name, false, 0o600);
        defer f.close(io);
        try sys.writeAll(f, payload);
        try sys.syncFile(f);
    }
    var ack_buf: [ack_file_name_bytes]u8 = undefined;
    const ack_name = formatAckName(&ack_buf, ack.msg_id);
    sys.renameNoReplaceAt(tmp_dir, tmp_name, ack_dir, ack_name) catch |err| switch (err) {
        error.PathAlreadyExists => {
            sys.unlinkAt(tmp_dir, tmp_name);
            return .already_exists;
        },
        else => return err,
    };
    sys.syncDir(ack_dir);
    sys.syncDir(tmp_dir);
    return .written;
}

fn enqueue(io: Io, scope_dir: Io.Dir, msg: SpoolMessage, now_ms: i64) !EnqueueResult {
    var stamped = msg;
    stamped.sent_ms = now_ms;
    var payload_buf: [max_message_bytes]u8 = undefined;
    var w: Io.Writer = .fixed(&payload_buf);
    encodeMessage(stamped, &w) catch |err| return switch (err) {
        error.WriteFailed => error.MessageTooLarge,
        error.Invalid => error.Invalid,
    };
    const payload = w.buffered();

    var inbox_root = try sys.openOrCreatePrivateDirAt(scope_dir, inbox_dir_name);
    defer inbox_root.close(io);
    const retire_lock = try sys.openOrCreateRegularAt(inbox_root, retire_lock_name, 0o600);
    defer retire_lock.close(io);
    switch (try sys.tryLock(retire_lock, false)) {
        .acquired => {},
        .busy => return error.Busy,
        .unsupported => return error.FileLocksUnsupported,
    }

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
    var max_sent_ms: i64 = now_ms;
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
        if (parsed.sent_ms <= std.math.maxInt(i64)) {
            const seen: i64 = @intCast(parsed.sent_ms);
            if (seen > max_sent_ms) max_sent_ms = seen;
        }
    }
    if (total_pending >= max_total_pending or sender_pending >= max_sender_pending or total_bytes + payload.len > max_new_dir_bytes) {
        // Leave `ack/` empty on `queue_full` so the sender can retry after drain.
        return .queue_full;
    }

    var rand16: [16]u8 = undefined;
    sys.randomHex16(io, &rand16);
    var tmp_buf: [tmp_file_name_bytes]u8 = undefined;
    const tmp_name = std.mem.print(&tmp_buf, "{s}-{s}.tmp", .{ stamped.msg_id, &rand16 }) catch unreachable;
    errdefer sys.unlinkAt(tmp_dir, tmp_name);
    {
        const f = try sys.createExclusiveAt(tmp_dir, tmp_name, false, 0o600);
        defer f.close(io);
        try sys.writeAll(f, payload);
        try sys.syncFile(f);
    }
    var final_buf: [file_name_bytes]u8 = undefined;
    const final_name = formatFileName(&final_buf, max_sent_ms, stamped.msg_id, &sender_hex);
    sys.renameNoReplaceAt(tmp_dir, tmp_name, new_dir, final_name) catch |err| switch (err) {
        error.PathAlreadyExists => {
            sys.unlinkAt(tmp_dir, tmp_name);
            return .duplicate;
        },
        else => return err,
    };
    sys.syncDir(new_dir);
    return .queued;
}

fn dirHasSpoolEntries(io: Io, dir: Io.Dir) bool {
    var it = dir.iterate();
    while (it.next(io) catch null) |entry| {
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
        sys.syncDir(inbox_root);
        sys.syncDir(gc_dir);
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

/// Expires stale `tmp/`, `new/` (only while holding `InboxLock`, writing an
/// `.expired` ack first), and `ack/` entries for `session_id`, plus decoupled
/// bounded `.gc/` cleanup.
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
    sweepDirByTtl(io, tmp_dir, now_ns, tmp_ttl_ns);

    const ack_dir = sys.openPrivateDirAt(inbox, ack_dir_name) catch return;
    defer ack_dir.close(io);
    if (sys.openPrivateDirAt(inbox, new_dir_name)) |new_dir| {
        defer new_dir.close(io);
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
    } else |_| {
        // Missing `new/` leaves nothing to expire.
    }
    sweepDirByTtl(io, ack_dir, now_ns, ack_ttl_ns);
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

const spool_fuzz_buffer_bytes = max_message_bytes + 1;
const ack_fuzz_buffer_bytes = max_ack_bytes + 1;

fn fuzzSpool(_: void, smith: *std.testing.Smith) anyerror!void {
    var buffer: [spool_fuzz_buffer_bytes]u8 = undefined;
    const bytes = buffer[0..@intCast(smith.slice(&buffer))];
    _ = parseFileName(bytes);
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const msg = decodeMessage(arena.allocator(), bytes) catch return;
    try testing.expect(validMessage(msg));
    var out: [max_message_bytes]u8 = undefined;
    var w: Io.Writer = .fixed(&out);
    // Near-64 KiB inputs may expand slightly past max_message_bytes when canonicalized.
    encodeMessage(msg, &w) catch |err| switch (err) {
        error.WriteFailed => return,
        error.Invalid => return err,
    };
    try testing.expectEqualDeep(msg, try decodeMessage(arena.allocator(), w.buffered()));
}

fn fuzzAck(_: void, smith: *std.testing.Smith) anyerror!void {
    var buffer: [ack_fuzz_buffer_bytes]u8 = undefined;
    const bytes = buffer[0..@intCast(smith.slice(&buffer))];
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const ack = decodeAck(arena.allocator(), bytes) catch return;
    try testing.expect(validAck(ack));
    var out: [max_ack_bytes]u8 = undefined;
    var w: Io.Writer = .fixed(&out);
    try encodeAck(ack, &w);
    try testing.expectEqualDeep(ack, try decodeAck(arena.allocator(), w.buffered()));
}

test "an Intercom spool message decodes or is refused on fuzzed bytes" {
    try std.testing.fuzz({}, fuzzSpool, .{
        .corpus = &(@import("fuzz_seed").slices(.{
            "{\"version\":1,\"msg_id\":\"0123456789abcdef0123456789abcdef\",\"source\":\"cli\",\"from_id\":\"cli\",\"from_name\":\"cli\",\"from_mode\":\"ask\",\"to_id\":\"target-1\",\"sent_ms\":1,\"hop\":0,\"host\":\"studio\",\"body\":\"hi\\n\"}",
            "{\"version\":1,\"msg_id\":\"0123456789abcdef0123456789abcdef\",\"source\":\"intercom\",\"from_id\":\"sender-1\",\"from_name\":\"round-yak\",\"from_mode\":\"auto\",\"to_id\":\"target-1\",\"sent_ms\":42,\"hop\":3,\"reply_to\":\"req-abc\",\"host\":\"studio\",\"body\":\"ok\",\"notify_when_idle\":true}",
            "{\"version\":1,\"msg_id\":\"0123456789abcdef0123456789abcdef\",\"source\":\"intercom\",\"from_id\":\"sender-1\",\"from_name\":\"round-yak\",\"from_mode\":\"full-access\",\"to_id\":\"target-1\",\"sent_ms\":0,\"hop\":16,\"host\":\"studio\",\"body\":\"x\",\"notify_when_idle\":false,\"extra\":1}",
            "{\"version\":2}",
            "[]",
        }) ++ @import("fuzz_corpus").intercom_spool.*),
    });
}

test "an Intercom ack record decodes or is refused on fuzzed bytes" {
    try std.testing.fuzz({}, fuzzAck, .{
        .corpus = &(@import("fuzz_seed").slices(.{
            "{\"version\":1,\"msg_id\":\"0123456789abcdef0123456789abcdef\",\"status\":\"delivered\",\"seq\":7,\"at_ms\":1}",
            "{\"version\":1,\"msg_id\":\"0123456789abcdef0123456789abcdef\",\"status\":\"rejected\",\"reason\":\"queue_full\",\"at_ms\":2}",
            "{\"version\":1,\"msg_id\":\"0123456789abcdef0123456789abcdef\",\"status\":\"denied\",\"at_ms\":3}",
            "{\"version\":1,\"msg_id\":\"0123456789abcdef0123456789abcdef\",\"status\":\"expired\",\"reason\":\"ttl_expired\",\"at_ms\":4}",
            "{\"version\":2}",
            "[]",
        }) ++ @import("fuzz_corpus").intercom_ack.*),
    });
}

test "the intercom_spool and intercom_ack fuzz targets' saved inputs fit their buffers" {
    try @import("fuzz_seed").expectSavedSlicesWithin(@import("fuzz_corpus").intercom_spool, spool_fuzz_buffer_bytes);
    try @import("fuzz_seed").expectSavedSlicesWithin(@import("fuzz_corpus").intercom_ack, ack_fuzz_buffer_bytes);
}
